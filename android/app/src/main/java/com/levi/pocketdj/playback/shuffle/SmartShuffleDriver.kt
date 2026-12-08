package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.playback.sequencer.QueueItem
import com.levi.pocketdj.playback.sequencer.SequencerListener
import com.levi.pocketdj.playback.sequencer.SequencerState
import com.levi.pocketdj.playback.sequencer.SessionEndReason
import com.levi.pocketdj.playback.sequencer.SessionExtra
import com.levi.pocketdj.playback.sequencer.SessionExtraKey
import com.levi.pocketdj.shell.PlayOutcomeListener
import kotlin.random.Random
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Smart Shuffle's session side (iOS `SetlistPlayer.smartReplanNow` / `scheduleSmartReplan` / `acceptSmartRec` ...): with the
 * live mode SMART, the upcoming tail is planned by [SmartShuffle.order] off the main thread and applied as ONE uid-verified
 * window write ([Host.applyOrder]).
 *
 *  - Triggers: the mode turned smart / a smart play started ("mode" / "play": the WHOLE tail, may sprinkle recs), a
 *    repeat-all wrap ("wrap": whole tail, fresh seed) and every playback outcome (a skip / listen: the next
 *    [REPLAN_WINDOW] rows only, 1 s debounced so a burst of skips plans once). A pending FULL plan is never downgraded.
 *  - Fixed rows ([Host.rowFixed]) keep their slot: the next-up pick, rows mid-rip / buffering, the next row once local or
 *    with under 30 s of runway.
 *  - A stale plan (the queue moved while it ran) is dropped and re-planned (max twice).
 *
 * Main thread only, like the sequencer.
 */
class SmartShuffleDriver(
    private val host: Host,
    private val controller: SmartShuffleController,
    private val scope: CoroutineScope,
    /** Where [SmartShuffle.order] runs (tests pass their own). */
    private val computeDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val random: Random = Random.Default,
    /** Skip / listen outcomes re-plan after this quiet period. */
    var debounceMs: Long = DEBOUNCE_MS,
) : SequencerListener, PlayOutcomeListener, SessionExtra<SmartShuffleSession> {

    interface Host {
        fun state(): SequencerState
        fun settings(): SmartShuffleSettings

        /** May the plan move the row at absolute queue position [index]? (Called for the first [FIXED_PROBE] upcoming rows only.) */
        fun rowFixed(index: Int, item: QueueItem): Boolean

        /** Title + artist of a catalog song (a sprinkled rec's row); null = unknown. */
        fun names(songId: String): Pair<String, String>?

        /** The edition policy every queued row gets (clean-only / prefer-explicit). */
        fun stamp(item: QueueItem): QueueItem = item

        /** The sequencer's uid-verified window re-order; the queue generation it wrote, or null when refused. */
        fun applyOrder(lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>, inserted: Map<String, QueueItem>, dropped: Set<String>): Long?
        fun removeUpcoming(uids: Set<String>)

        /** Clear the row's rec flag (it became an ordinary row). */
        fun acceptRow(uid: String): Boolean

        /** Add [songId] to the run's origin collection ([kind] is a PlayContext source token); true when it landed. */
        fun addToOrigin(kind: String, originId: String, songId: String): Boolean
        fun persist() {}
        fun log(line: String) {}
    }

    private var replanTask: Job? = null
    private var pendingReason: String? = null

    /** The reason of the plan that is RUNNING now (set when its debounce ends, cleared when it lands or is abandoned). */
    private var inflightReason: String? = null
    private var salt: ULong = 0uL
    private var retries = 0

    /** Smart plans landed so far (tests / diagnostics). */
    var replanCount = 0
        private set

    /** The reason of the last smart plan that landed (tests / diagnostics). */
    var lastAppliedReason: String? = null
        private set

    val replanPending: Boolean get() = replanTask != null

    init {
        controller.onSessionChanged = { sessionChanged() }
    }

    // ---- SequencerListener -------------------------------------------------------------------------------------------

    override fun onShuffleModeChanged(mode: ShuffleMode) {
        cancelReplan()
        if (mode != ShuffleMode.SMART) return
        salt = random.nextLong().toULong()
        scheduleReplan("mode", debounceMs = 0)
    }

    override fun onShuffleWrapped() {
        salt = random.nextLong().toULong()
        scheduleReplan("wrap", debounceMs = 0)
    }

    override fun onSessionEnded(reason: SessionEndReason) = cancelReplan()

    // ---- PlayOutcomeListener -----------------------------------------------------------------------------------------

    /** A playback ended (natural end, or an advance-away classified by the skip tracker): learn from it, then re-plan. */
    override fun onOutcome(songId: String, wasSkipped: Boolean, listenedFraction: Double) {
        controller.noteOutcome(songId, listenedFraction, wasSkipped)
        scheduleReplan("outcome")
    }

    // ---- SessionExtra (the durable listening session) ----------------------------------------------------------------

    override val key: SessionExtraKey<SmartShuffleSession> get() = SessionExtraKey.SMART_SHUFFLE

    /** The live session rides every snapshot; a restore adopts it only while the restored mode is smart. */
    override fun write(): SmartShuffleSession? = controller.session

    override fun restoreHeld(value: SmartShuffleSession) {
        if (host.state().shuffleMode == ShuffleMode.SMART) controller.adopt(value)
    }

    private fun sessionChanged() {
        val st = host.state()
        if (st.isRunning && st.shuffleMode == ShuffleMode.SMART) host.persist()
    }

    // ---- scheduling --------------------------------------------------------------------------------------------------

    private fun cancelReplan() {
        replanTask?.cancel(); replanTask = null
        pendingReason = null
        inflightReason = null
        retries = 0
    }

    /**
     * Re-plan the smart tail after [debounceMs] (a burst of skips plans once). Reasons "mode" / "play" / "wrap" plan the
     * WHOLE tail (and may sprinkle recs); anything else re-plans the next [REPLAN_WINDOW] rows only. No-op unless smart is live.
     *
     * A FULL plan is never downgraded by a later skip / listen outcome - neither while it debounces ([pendingReason]) nor
     * while it RUNS ([inflightReason]): the outcome cancels it, so the replacement carries the full reason forward.
     */
    fun scheduleReplan(reason: String, debounceMs: Long = this.debounceMs) {
        val st = host.state()
        if (st.shuffleMode != ShuffleMode.SMART || !st.isRunning) return
        val carried = pendingReason ?: inflightReason
        val why = if (carried != null && carried in FULL_REASONS && reason !in FULL_REASONS) carried else reason
        replanTask?.cancel()
        pendingReason = why
        inflightReason = null
        lateinit var self: Job
        self = scope.launch(start = CoroutineStart.LAZY) {
            if (debounceMs > 0) delay(debounceMs)
            pendingReason = null
            inflightReason = why
            replanNow(why)
            // Only the task that is still THE task clears the handles (a retry may have replaced it).
            if (replanTask === self) { replanTask = null; inflightReason = null }
        }
        replanTask = self
        self.start()
    }

    // ---- the plan ----------------------------------------------------------------------------------------------------

    /** Plan + apply now: one off-main [SmartShuffle.order], then ONE uid-verified queue write. */
    suspend fun replanNow(reason: String) {
        val st = host.state()
        if (st.shuffleMode != ShuffleMode.SMART || !st.isRunning || st.repeatForcedOff || st.index >= st.queue.size) return
        val queue = st.queue
        val index = st.index
        val full = reason in FULL_REASONS
        val lo = index + 1
        val hi = if (full) queue.size else minOf(queue.size, lo + REPLAN_WINDOW)
        if (lo >= hi) return
        val set = host.settings()
        val cfg = set.planConfig().copy(recEvery = maxOf(2, set.recEvery))
        val probeEnd = minOf(hi, lo + FIXED_PROBE)
        val fixed = (lo until probeEnd).map { host.rowFixed(it, queue[it]) }
        // Context = the rows the planner must honour on the LEFT: enough for both the artist window (artistSpacing - 1 rows
        // incl. the current one) and the album window (albumSpacing).
        val ctxLo = maxOf(0, index - maxOf(0, maxOf(cfg.artistSpacing - 1, cfg.albumSpacing) - 1))
        fun row(i: Int, fixedFlag: Boolean = false) = SmartShuffleController.Row(queue[i].uid, queue[i].id, queue[i].smartRec, fixedFlag)
        val context = (ctxLo..index).map { row(it) }
        val upcoming = (lo until hi).map { row(it, it - lo < fixed.size && fixed[it - lo]) }
        // ... and on the RIGHT: the first rows past the window (a 500-row skip window ends mid-queue).
        val reach = maxOf(cfg.artistSpacing - 1, cfg.albumSpacing)
        val after = (hi until minOf(queue.size, hi + maxOf(0, reach))).map { row(it) }
        val expected = upcoming.map { it.uid }
        val fixedFlags = upcoming.map { it.fixed }
        val origin = st.capturedOrigin
        val recsAllowed = full && set.recs && recSource(origin?.first)
        // A rec must not repeat ANY row of the run (history included), not just the planned window.
        val runSongIds = if (recsAllowed) queue.map { it.id } else emptyList()
        val input = controller.makeInput(context, upcoming, recsAllowed, origin?.second, cfg, salt, after, runSongIds)
        val out = withContext(computeDispatcher) { SmartShuffle.order(input) }
        // The mode / run may have changed while planning.
        val now = host.state()
        if (now.shuffleMode != ShuffleMode.SMART || !now.isRunning || now.index >= now.queue.size || hi > now.queue.size) return
        // The cursor moved while the plan ran (no outcome cancelled it): drop the plan and re-plan from the new position.
        if (now.index != index) { retry(reason); return }
        val inserted = HashMap<String, QueueItem>()
        if (out.insertedRecs.isNotEmpty()) {
            val songOf = input.recs.associate { it.uid to it.songId }
            for (uid in out.insertedRecs) {
                val sid = songOf[uid] ?: continue
                val names = host.names(sid)
                val item = QueueItem(id = sid, title = names?.first ?: sid, artist = names?.second?.ifEmpty { null }, uid = uid, smartRec = true)
                inserted[uid] = host.stamp(item).copy(smartRec = true, uid = uid)
            }
        }
        val gen = host.applyOrder(lo, expected, out.order, fixedFlags, inserted, out.droppedRecs.toSet())
        if (gen != null) {
            retries = 0
            replanCount++
            lastAppliedReason = reason
            host.log("smart replan reason=$reason rows=${expected.size} recs=${inserted.size} dropped=${out.droppedRecs.size}")
        } else {
            retry(reason)
        }
    }

    /** A stale / refused plan is re-planned after a beat (max twice per burst). */
    private fun retry(reason: String) {
        if (retries >= 2) return
        retries++
        replanTask = null
        scheduleReplan(reason, debounceMs = 500)
    }

    // ---- recommended rows (Up Next actions) --------------------------------------------------------------------------

    /** The origin collection a rec would be added to, as (PlayContext source token, id); null when the run has none to take it. */
    fun recOrigin(): Pair<String, String>? = host.state().capturedOrigin?.takeIf { recSource(it.first) }

    /** 👍-style accept: add the sprinkled rec to its origin collection and make it an ordinary row. */
    fun acceptRec(uid: String): Boolean {
        val st = host.state()
        val row = st.upcoming.firstOrNull { it.uid == uid && it.smartRec } ?: return false
        val origin = st.capturedOrigin?.takeIf { recSource(it.first) } ?: return false
        if (!host.addToOrigin(origin.first, origin.second, com.levi.pocketdj.data.edition.SongVariant.baseId(row.id))) return false
        if (!host.acceptRow(uid)) return false
        controller.noteLike(row.id)
        return true
    }

    /** Remove a sprinkled rec (a negative signal for similar songs). */
    fun rejectRec(uid: String) {
        val row = host.state().upcoming.firstOrNull { it.uid == uid && it.smartRec } ?: return
        host.removeUpcoming(setOf(uid))
        controller.noteDislike(row.id)
    }

    companion object {
        const val DEBOUNCE_MS = 1_000L

        /** Rows past `index` a skip re-plan covers. */
        const val REPLAN_WINDOW = 500

        /** How many leading upcoming rows get the (per-row costly) fixed-row check. */
        const val FIXED_PROBE = 12
        val FULL_REASONS = setOf("mode", "play", "wrap")

        /** Recs sprinkle into playlist / pocket sources only (a one-album or artist run is the listener asking for exactly that). */
        fun recSource(kind: String?): Boolean = kind == PlayContext.SOURCE_PLAYLIST || kind == PlayContext.SOURCE_POCKET
    }
}
