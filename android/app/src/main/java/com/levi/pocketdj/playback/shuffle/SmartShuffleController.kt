package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.catalog.IndexAlbum
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.SongVariant
import com.levi.pocketdj.data.games.inthepocket.InThePocketAudio
import com.levi.pocketdj.data.recs.RecVersionIdentity
import com.levi.pocketdj.screens.browse.Genre
import java.util.UUID
import kotlin.random.Random
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Everything the smart-shuffle input builder reads off the catalog, as ONE plain value that is then read from a
 * background dispatcher (a 26k-row queue never builds on Main). iOS `SmartShuffleFacts`.
 */
class SmartShuffleFacts(
    val songs: Map<String, IndexSong> = emptyMap(),
    val albums: Map<String, IndexAlbum> = emptyMap(),
    val timbre: Map<String, Map<String, Double>> = emptyMap(),
    val lastPlayedMs: Map<String, Double> = emptyMap(),
    val plays: Map<String, Int> = emptyMap(),
    val skips: Map<String, Int> = emptyMap(),
    val availability: InThePocketAudio = InThePocketAudio(),
) {
    /** The [SmartShuffle.Track] for a queue row (features degrade to null / empty when unknown). */
    fun track(uid: String = UUID.randomUUID().toString(), songId: String, isRec: Boolean = false, fixed: Boolean = false): SmartShuffle.Track {
        val base = SongVariant.baseId(songId)
        val s = songs[base]
        val common = SmartShuffle.Track(
            uid = uid, songId = base, isRec = isRec, fixed = fixed,
            timbre = timbre[base], lastPlayedMs = lastPlayedMs[base], plays = plays[base] ?: 0, skips = skips[base] ?: 0,
        )
        if (s == null) return common
        val keys = RecVersionIdentity.creditArtistKeys(s.artist)
        val genre = s.albumId?.let { aid ->
            val cat = Genre.category(albums[aid]?.genre)
            if (cat == Genre.OTHER) null else cat.lowercase()
        }
        return common.copy(
            artistKeys = keys.ifEmpty { listOf(s.artist.lowercase()) },
            albumId = s.albumId,
            bpm = s.bpm?.takeIf { it > 0 },
            camelot = s.camelot,
            year = s.year,
            sentiment = s.sentimentKeywords ?: emptyList(),
            genre = genre,
        )
    }

    /** May the listener actually hear [id] right now (rip, burn, or a streamable Apple Music id)? */
    fun isPlayable(id: String): Boolean {
        val s = songs[id] ?: return false
        if (id in availability.ripIds || id in availability.burnedIds) return true
        return availability.canStreamAppleMusic && s.appleMusicId != null
    }
}

/**
 * The app-scoped owner of the LISTENING SESSION (outlives every run - the sequencer clears its durable snapshot on stop, so
 * the session cannot live there) and the builder of [SmartShuffle.Input]. Every time and place read goes through an
 * injected seam so the whole lifecycle is testable without a clock or a GPS. Main-thread, like the sequencer.
 */
class SmartShuffleController(
    /** Epoch ms (injectable). */
    var clock: () -> Double = { System.currentTimeMillis().toDouble() },
    /** The id of the known place the listener is at right now; null when unknown / off / on a trip. */
    var place: () -> String? = { null },
    /** Seeds new sessions (injectable for tests). */
    private val random: Random = Random.Default,
    /** Where the input is built (tests pass their own dispatcher). */
    private val computeContext: kotlin.coroutines.CoroutineContext = Dispatchers.Default,
) {
    /** One song's features, synchronously (events carry a snapshot of them). null = unknown song. */
    @Volatile var trackLookup: ((String) -> SmartShuffle.Track?)? = null

    /** The catalog / history snapshot the input builder reads. */
    @Volatile var factsProvider: (suspend () -> SmartShuffleFacts)? = null

    /**
     * Recommendation candidate ids for a run's origin collection (best first), already filtered for the user's rejects
     * and the collection's "recommendations on" switch - NOT yet for playability (that happens here, off-main).
     */
    @Volatile var recIdsProvider: ((originId: String?) -> List<String>)? = null

    /** Fired whenever the session changes (the sequencer persists it with the durable snapshot). */
    @Volatile var onSessionChanged: (() -> Unit)? = null

    var signalsConfig = SmartShuffleSignals.Config()

    /** The live session (null until the first activity / a restore). */
    @Volatile var session: SmartShuffleSession? = null
        private set

    /** Why the last session ended (tests / diagnostics). */
    var lastReset: SmartShuffleSignals.Reset? = null
        private set
    var resetCount = 0
        private set

    // ---- session lifecycle ---------------------------------------------------------------------------------------

    /**
     * Reset the session when it has expired (idle / new place), adopt a first-known place, and make sure one exists.
     * Every entry point runs this first.
     */
    fun ensureSession(): SmartShuffleSession {
        val now = clock()
        val pid = place()
        val s = session
        if (s != null) {
            val why = SmartShuffleSignals.expiry(s, now, pid, signalsConfig)
            if (why != null) {
                lastReset = why
                resetCount++
                session = fresh(now, pid)
                onSessionChanged?.invoke()
            } else if (s.placeId == null && pid != null) {
                session = SmartShuffleSignals.adopting(s, pid)
            }
        } else {
            session = fresh(now, pid)
        }
        return session!!
    }

    private fun fresh(now: Double, placeId: String?) = SmartShuffleSession(
        id = "sss_" + UUID.randomUUID().toString().uppercase(), startedAtMs = now, lastActiveAtMs = now,
        placeId = placeId, seed = random.nextLong().toULong(),
    )

    /** Adopt a restored session unless it is already over by the clock / place rules. */
    fun adopt(restored: SmartShuffleSession?) {
        if (restored == null) return
        if (SmartShuffleSignals.expiry(restored, clock(), place(), signalsConfig) != null) return
        session = SmartShuffleSignals.adopting(restored, place())
    }

    /** Music is playing - keep the idle clock fresh (~1 Hz; at most one write a second). */
    fun touch() {
        val s = session ?: return
        val now = clock()
        if (now - s.lastActiveAtMs < 1000) return
        // Music resuming after the idle window starts a NEW session (the place check is left to the signal / plan entry
        // points - a 1 Hz tick must not poll the location engine).
        if (now - s.lastActiveAtMs >= signalsConfig.idleResetMs) { ensureSession(); return }
        session = SmartShuffleSignals.touching(s, now)
    }

    // ---- signals -------------------------------------------------------------------------------------------------

    /** A playback finished (natural end, or advanced away). [skipped] is SkipTracker's verdict. */
    fun noteOutcome(songId: String, fraction: Double, skipped: Boolean) =
        record(songId, SmartShuffleSignals.strength(skipped, fraction, signalsConfig))

    fun noteLike(songId: String) = record(songId, signalsConfig.like)
    fun noteDislike(songId: String) = record(songId, signalsConfig.dislike)

    private fun record(songId: String, strength: Double) {
        if (strength == 0.0) { ensureSession(); touch(); return }
        val s = ensureSession()
        val base = SongVariant.baseId(songId)
        val t = trackLookup?.invoke(base)
        val e = SmartShuffleSession.Event(
            songId = base, atMs = clock(), strength = strength, artistKeys = t?.artistKeys ?: emptyList(),
            albumId = t?.albumId, genre = t?.genre, bpm = t?.bpm, camelot = t?.camelot, sentiment = t?.sentiment ?: emptyList(),
        )
        session = SmartShuffleSignals.recording(s, e)
        onSessionChanged?.invoke()
    }

    // ---- input ---------------------------------------------------------------------------------------------------

    /** A queue row as the builder needs it. */
    data class Row(val uid: String, val songId: String, val isRec: Boolean = false, val fixed: Boolean = false)

    /**
     * Build the pure input off the main thread from [context] (last played rows + current, oldest first) and [upcoming].
     * [allowRecs] turns the sprinkle candidates on (caller already checked the setting and the source kind); [salt]
     * varies the jitter per run / wrap.
     */
    suspend fun makeInput(
        context: List<Row>,
        upcoming: List<Row>,
        allowRecs: Boolean,
        originId: String?,
        config: SmartShuffle.Config,
        salt: ULong = 0uL,
        /** The first rows past the window (read-only right context). */
        after: List<Row> = emptyList(),
        /** Every row of the run (played ones too): a recommendation never repeats one of them. */
        runSongIds: List<String> = emptyList(),
    ): SmartShuffle.Input {
        val s = ensureSession()
        val now = clock()
        val facts = factsProvider?.invoke() ?: SmartShuffleFacts()
        val recIds = if (allowRecs) recIdsProvider?.invoke(originId).orEmpty() else emptyList()
        val signals = s.events.takeIf { it.isNotEmpty() }?.let { s }
        val seed = s.seed + salt
        return withContext(computeContext) {
            val ctx = context.map { facts.track(it.uid, it.songId, it.isRec) }
            val up = upcoming.map { facts.track(it.uid, it.songId, it.isRec, it.fixed) }
            val aft = after.map { facts.track(it.uid, it.songId, it.isRec) }
            val exclude = HashSet<String>()
            for (r in context) exclude.add(SongVariant.baseId(r.songId))
            for (r in upcoming) exclude.add(SongVariant.baseId(r.songId))
            for (r in after) exclude.add(SongVariant.baseId(r.songId))
            for (id in runSongIds) exclude.add(SongVariant.baseId(id))
            val recs = ArrayList<SmartShuffle.Track>()
            for (id in recIds) {
                if (id in exclude || !facts.isPlayable(id)) continue
                recs.add(facts.track(songId = id, isRec = true))
                if (recs.size >= 120) break
            }
            SmartShuffle.Input(ctx, up, recs, signals, config, now, seed, aft)
        }
    }
}
