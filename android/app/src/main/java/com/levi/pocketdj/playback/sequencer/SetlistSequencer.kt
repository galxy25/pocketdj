package com.levi.pocketdj.playback.sequencer

import com.levi.pocketdj.data.collections.CollectionMembership
import com.levi.pocketdj.diag.NPLog
import com.levi.pocketdj.playback.PlayAdvancedAway
import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.playback.PlayEventBus
import com.levi.pocketdj.playback.PlayProgress
import com.levi.pocketdj.playback.PlayStarted
import com.levi.pocketdj.playback.PlayStopped
import com.levi.pocketdj.playback.PlaybackMode
import com.levi.pocketdj.playback.health.AutoAdvanceCascadeBreaker
import com.levi.pocketdj.playback.health.DeadAirMeter
import com.levi.pocketdj.playback.health.EngineProbe
import com.levi.pocketdj.playback.health.LiveBackstop
import com.levi.pocketdj.playback.health.PauseDiscriminator
import com.levi.pocketdj.playback.health.PlaybackRipWindow
import com.levi.pocketdj.playback.health.PlaybackRunway
import com.levi.pocketdj.playback.health.ResolveStallHop
import com.levi.pocketdj.playback.health.ResolveStallTimer
import com.levi.pocketdj.playback.health.RunwayLock
import com.levi.pocketdj.playback.health.StartWatchdog
import com.levi.pocketdj.playback.outcome.PlayOutcomeRegistry
import kotlin.coroutines.cancellation.CancellationException
import kotlin.random.Random
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import com.levi.pocketdj.playback.shuffle.ShuffleMode
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * The Android `SetlistPlayer` (decision D11): an app-scoped index-cursor queue. It owns
 * `queue[QueueItem(uid)]`, the cursor, repeat/shuffle and the captured history context; the
 * audio engine ([PlayerPort]) holds only the CURRENT row.
 *
 * Threading: every state mutation happens on the one dispatcher of [scope] (Main in production);
 * resolution I/O runs in [playJob], tied to [playGeneration].
 *
 * Hard-won invariants (iOS):
 *  - EVERY start funnels through [startPlayCurrent]: the previous job is cancelled; a job
 *    cancelled before it ran never claims a generation; post-await writes are guarded by the
 *    generation; a superseded resolve's error never advances the newer row.
 *  - Live edits touch only `queue[index+1...]`. Row identity is the uid, never a position.
 *  - Natural end, user skip and dead source are different causes ([AdvanceCause]); a dead source
 *    advances and NEVER replays.
 *  - Repeat mode is sticky across runs; live shuffle is per-run.
 */
class SetlistSequencer(
    private val scope: CoroutineScope,
    private val port: PlayerPort,
    private val registry: RowResolverRegistry,
    private val modeProvider: () -> PlaybackMode = { PlaybackMode.CLOUD },
    initialRepeatMode: RepeatMode = RepeatMode.OFF,
    private val random: Random = Random.Default,
    private val log: (String) -> Unit = ::defaultLog,
    /** Wall clock (ms) for audible-time sampling and the runway; tests pass virtual time. */
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    /** Captured ONCE at [play]: the History context of the run (CollectionsStore.historyContext). */
    @Volatile var historyContextProvider: (String?) -> PlayContext? = { null }

    /** Captured ONCE at [play]: (source token, collection id) of the navigable origin. */
    @Volatile var originProvider: (String?) -> Pair<String, String>? = { null }

    /** Does the run's origin collection carry the clean-only flag? Feeds the [EditionDecider]. */
    @Volatile var cleanOnlyProvider: (String?) -> Boolean = { false }

    /** Does the run's origin collection carry the black-artists-only flag? Feeds the [EditionDecider] with [blackOnlySession]. */
    @Volatile var blackOnlyProvider: (String?) -> Boolean = { false }

    /**
     * The session-wide "Black artists only" switch (Now Playing ⋯). Persisted in the snapshot as an optional field.
     * ON = only eligible-black artists play; OFF = no effect. There is deliberately no inverse.
     */
    @Volatile var blackOnlySession: Boolean = false
        private set

    /** Persistence hook for the session switch (set by the graph; the value survives a restart via prefs). */
    @Volatile var onBlackOnlySessionChanged: (Boolean) -> Unit = {}

    /** Is the credit list loaded? Picks the not-loaded notice over the not-researched one. */
    @Volatile var blackOnlyListLoaded: () -> Boolean = { true }

    private fun blackOnlyNotice(): String =
        if (blackOnlyListLoaded()) BLACK_ONLY_SKIP_NOTICE else BLACK_ONLY_NOT_LOADED_NOTICE

    /** A one-shot user notice from a gate outside the sequencer (a refused single / stream). */
    fun postNotice(text: String) {
        notice = text
        publish()
    }

    /** A run is black-only when its origin collection OR the session switch says so. */
    fun blackOnlyRun(setlistId: String?): Boolean = blackOnlySession || blackOnlyProvider(setlistId)

    /**
     * Blind = the data a black verdict needs is not loaded: the catalog / edition decider OR the credit list. Blind
     * never stamps a black verdict (a song nobody can see reads as unknown); a black-only run holds instead.
     */
    val blackOnlyBlind: Boolean get() = !editionDecider.isReady() || !blackOnlyListLoaded()

    /** A held run whose current row had ENDED (blind natural end): ▶ advances instead of replaying the finished row. */
    private var endedHeld = false

    /** The blindness the preload window was last reconciled against. */
    private var blindSeen = false

    /** The black verdict applies to a run now: black-only AND not blind. */
    private fun blackOnlyVerdict(setlistId: String?): Boolean = blackOnlyRun(setlistId) && !blackOnlyBlind

    /**
     * THE start guard, one invariant for every path that makes row [i] the sounding row (startPlayCurrent, the
     * advance-without-load paths, the engine's preloaded roll, the stall rekick): while black-only is ON and blind no
     * row may start; otherwise the row must pass [rowAllowedNow]. False = the caller holds (blind) or skips.
     */
    private fun mayStartRow(i: Int): Boolean {
        if (!blackOnlyRun(sourceSetlistId)) return true
        if (blackOnlyBlind) return false
        return rowAllowedNow(i)
    }

    /** Pure twin of [mayStartRow] for the preloader: a row that may not start may not be pre-added either. */
    private fun rowMayPreload(q: QueueItem): Boolean {
        if (!blackOnlyRun(sourceSetlistId)) return true
        if (blackOnlyBlind) return false
        return !q.skipped && !editionDecider.blackSkip(q).blackOnlySkip
    }

    @Volatile var editionDecider: EditionDecider = EditionDecider.Unchanged

    /**
     * P2-MM-10 Stem Lock rule A: (row, run is clean-only) -> the BASE id this preference row plays instead of its
     * un-ripped wanted edition, or null. Consulted at the row's start; a hit is written into the row (sticky) and the
     * start resolves rip-first (never Apple Music first).
     */
    @Volatile var editionSubstituter: ((QueueItem, Boolean) -> String?)? = null

    /** Rows (uids) whose play took the rule-A substitution: they resolve rip-first. */
    /** uid -> the row's original resolveId (restored when the row is freshly re-entered). */
    private val substitutedUids = HashMap<String, String>()

    /** Fan-out target for natural-end / skip outcomes. */
    @Volatile var outcomes: PlayOutcomeRegistry? = null

    /** PB-5: the strict <50 % classifier. When set it owns advance-away verdicts; null = legacy path. */
    @Volatile var skipTracker: com.levi.pocketdj.playback.outcome.SkipTracker? = null

    /** Listened fraction of the current track right now (0..1), or null when unknown. */
    @Volatile var progressProvider: () -> Double? = { null }

    /** Persist the sticky repeat mode. */
    @Volatile var onRepeatModeChanged: (RepeatMode) -> Unit = {}

    /** The live shuffle mode a [play] of this source id starts in (the reserved Now Playing set carries `smart`). */
    @Volatile var playShuffleModeProvider: (String?) -> ShuffleMode = { ShuffleMode.OFF }

    /** The listener chose a shuffle mode (Now Playing / Auto / media button): persist it as the sticky `lastShuffleMode`. */
    @Volatile var onShuffleModeChosen: (ShuffleMode) -> Unit = {}

    /** What the boolean shuffle surfaces (lock screen, widget, voice) mean by "on": the last-chosen mode. */
    @Volatile var stickyShuffleMode: () -> ShuffleMode = { ShuffleMode.SHUFFLE }

    /** Cascade-breaker seam: return false to HALT an automatic ([AdvanceCause.isAuto]) advance. */
    @Volatile var autoAdvanceGate: () -> Boolean = { true }

    // ---- parity-2 extension seams (P2-PB-2) -----------------------------------------------------------

    /** Ordered listener bus: session / track / transition / queue / hold events (see [SequencerListener]). */
    val hooks = SequencerHooks { log(it) }

    /** Features' durable-session state (Mix Mode, FX Lock, DJ Mode): written by the session writer, restored HELD. */
    val sessionExtras = SessionExtras()

    /**
     * P2-ALB-4: the shared-album-file layout provider (null = album runs off: every analog row keeps its own window).
     * Bound by the controller to the rips manifest + the user's boundary edits.
     */
    @Volatile var albumTimelines: com.levi.pocketdj.playback.album.AlbumTimelineSource? = null

    /** The cause of the latest current-row change (null before any); the album run claims in-place skips only for non-natural ones. */
    @Volatile var lastTransitionCause: TransitionCause? = null
        private set

    /**
     * The album-run plan for the row at [pos] loading from [source] ([PlayRequest.albumRun]); null when runs are off or the
     * row is not a song of an in-order run.
     */
    fun albumPlanFor(pos: Int, source: RowSource, fresh: Boolean, resumeAtMs: Long?): com.levi.pocketdj.playback.album.AlbumRun.Plan? {
        val provider = albumTimelines ?: return null
        val item = queue.getOrNull(pos) ?: return null
        val startMs = when (source) {
            is LocalFileSource -> source.file.startMs
            is StreamSource -> source.action.clipStartMs
            else -> null
        } ?: return null
        val tl = provider.timeline(item.id) ?: return null
        return com.levi.pocketdj.playback.album.AlbumRun.plan(queue, pos, tl, startMs, effectiveRepeatMode == RepeatMode.ONE, fresh, resumeAtMs)
    }

    @Volatile private var startInterceptors: List<StartInterceptor> = emptyList()
    @Volatile private var advanceInterceptors: List<AdvanceInterceptor> = emptyList()

    /** Registered claimers, highest priority first (stable for ties). */
    fun addStartInterceptor(i: StartInterceptor) {
        startInterceptors = (startInterceptors + i).sortedByDescending { it.priority }
    }

    fun removeStartInterceptor(i: StartInterceptor) { startInterceptors = startInterceptors - i }

    fun addAdvanceInterceptor(i: AdvanceInterceptor) {
        advanceInterceptors = (advanceInterceptors + i).sortedByDescending { it.priority }
    }

    fun removeAdvanceInterceptor(i: AdvanceInterceptor) { advanceInterceptors = advanceInterceptors - i }

    /** Bumped on every current-row change; [lastUserTransitionSeq] is the seq of the latest [TransitionCause.USER] one. */
    @Volatile var transitionSeq = 0L
        private set
    @Volatile var lastUserTransitionSeq = 0L
        private set

    /** Bumped on every queue mutation (a new run, an edit, a hop, a shuffle, a clear). */
    @Volatile var queueGeneration = 0L
        private set

    private var causeOverride: TransitionCause? = null

    /**
     * Run [block] with every current-row change tagged [cause] instead of its natural cause (an external driver such
     * as Remote uses [TransitionCause.REMOTE]). While REMOTE, transports are not reported as listener intent.
     */
    fun <T> applyingCause(cause: TransitionCause, block: () -> T): T {
        val prev = causeOverride
        causeOverride = cause
        try {
            return block()
        } finally {
            causeOverride = prev
        }
    }

    // ---- P2-PB-3: external-driver seams (Remote is the first user; generic) ---------------------------------

    private var externalDepth = 0

    /**
     * Run [block] as an EXTERNAL-DRIVER apply (a Remote session): every current-row change inside it is tagged
     * [TransitionCause.REMOTE], ▶/⏸ inside it are not the listener's intent, and [transportGate] is bypassed.
     */
    fun <T> applyingExternal(block: () -> T): T {
        externalDepth++
        try {
            return applyingCause(TransitionCause.REMOTE, block)
        } finally {
            externalDepth--
        }
    }

    /**
     * Wired to the Remote session: returns true when this device is a Backseat CONTROLLER and the request was
     * forwarded to the session (the sequencer must not touch local audio). Null / false = every transport behaves
     * exactly as before. Consulted by every transport entry; bypassed inside [applyingExternal].
     */
    @Volatile var transportGate: ((TransportRedirect) -> Boolean)? = null

    /** True = [request] went to the Remote session; the caller must not touch local audio. */
    private fun redirected(request: TransportRedirect): Boolean {
        if (externalDepth > 0) return false
        val gate = transportGate ?: return false
        if (!gate(request)) return false
        log("[session] local transport -> session (controller) request=${request::class.simpleName}")
        return true
    }

    /** Bumped on every ▶/⏸ the LISTENER pressed (never by a cascade halt, an interruption, a stall or an external apply). */
    @Volatile var userPlayIntentSeq = 0L
        private set
    @Volatile var lastUserPlayIntent = false
        private set

    /** The listener pressed ▶ (`playing = true`) or ⏸ - recorded for the Remote session. Ignored inside [applyingExternal]. */
    fun noteListenerPlayIntent(playing: Boolean) {
        if (externalDepth > 0 || causeOverride == TransitionCause.REMOTE) return
        userPlayIntentSeq++
        lastUserPlayIntent = playing
    }

    /** The current HOLD was made by an external driver (start-paused / controller silence), not by a restore. */
    private var heldByRemote = false

    /** A start-paused hold: the first ▶ starts a genuinely NEW track at the cue (not a mid-song resume). */
    private var heldIsCuedStart = false

    val isHeldByRemote: Boolean get() = held && heldByRemote

    // ---- P2-PB-3: pocket-run seams -------------------------------------------------------------------------------

    /**
     * Does the run with this source id force repeat off? Pocket Wheel runs are exactly N played-through songs, so
     * playback ignores repeat while one owns the sequencer, WITHOUT touching the sticky [repeatMode]. Default: the
     * `pwr_` run tag; pocket runs may bind another predicate.
     */
    @Volatile var repeatForcedOff: (String?) -> Boolean = { it?.startsWith(POCKET_WHEEL_RUN_PREFIX) == true }

    val isRepeatForcedOff: Boolean get() = running && repeatForcedOff(sourceSetlistId)

    /** The repeat mode playback obeys (and every repeat surface shows): OFF while forced off, else the sticky mode. */
    val effectiveRepeatMode: RepeatMode get() = if (isRepeatForcedOff) RepeatMode.OFF else repeatMode

    /** DJ Mode is on (the next-up pick is then held: a random insert never lands ahead of it). Bound by DJ. */
    @Volatile var djModeEnabled: () -> Boolean = { false }

    // ---- PB-3 zero-dead-air seams ---------------------------------------------------------------

    /**
     * Engine facts + re-kick. Attaching one ARMS the machinery that needs real audio facts: the start
     * watchdog, the audible-time sampler and the auto-advance cascade breaker. Without it (unit tests of the
     * queue semantics) those stay inert, so a harness that never produces audio is not read as a cascade.
     */
    @Volatile var engine: EngineProbe? = null

    /** Who paused (listener vs interruption) - fed by the controller from Media3's playWhenReady reasons. */
    val discriminator = PauseDiscriminator()

    @Volatile var meter: DeadAirMeter? = null
    @Volatile var runwayLock: RunwayLock? = null

    /** Can this row play with NO network (burned / local file)? Drives the stall hop. */
    @Volatile var rowOnDevice: (QueueItem) -> Boolean = { false }

    /** Can this row start with no network round trip before play (a manifest rip)? The hop's fallback. */
    @Volatile var rowStartsInstantly: (QueueItem) -> Boolean = { false }

    /** `POST /rip-cancel` for ids that left the rip window (fire-and-forget; the graph supplies it). */
    @Volatile var cancelPlaybackRips: ((List<String>) -> Unit)? = null

    /** A user surface (collection Rip / Rip+Burn / recognizer) asked for this rip: never cancel it. */
    @Volatile var isUserRequestedRip: (String) -> Boolean = { false }

    /** Apple Music engine active? Picks the cascade notice variant. */
    @Volatile var appleMusicActive: () -> Boolean = { false }

    // ---- PB-10: gapless preload window ---------------------------------------------------------------

    /** Decision + bookkeeping for engine window slot 1. Disabled by default (= PB-3 behaviour); the controller arms it. */
    val preloader = NextRowPreloader(enabled = false)
    private var preloadJob: Job? = null
    private var preloadToken = 0L

    /** Feature flag: pre-add the next resolved local / rip row so the boundary is gapless. */
    var preloadEnabled: Boolean
        get() = preloader.enabled
        set(value) {
            if (preloader.enabled == value) return
            preloader.enabled = value
            reconcilePreload()
        }

    private val _state = MutableStateFlow(SequencerState(repeatMode = initialRepeatMode))
    val state: StateFlow<SequencerState> = _state.asStateFlow()

    // ---- mutable core (single-threaded by contract) ---------------------------------------
    private val queue = ArrayList<QueueItem>()
    private var index = 0
    private var running = false
    private var held = false
    /** PB-4: identity of ONE run (`pses_<uuid>`), fresh per [play], re-adopted by a restore. */
    @Volatile var sessionId: String? = null
        private set
    private var sourceSetlistId: String? = null
    private var capturedContext: PlayContext? = null
    private var capturedOrigin: Pair<String, String>? = null
    private var repeatMode = initialRepeatMode
    private var shuffleMode = ShuffleMode.OFF
    /** Any live shuffle (plain OR smart). */
    private val shuffleEnabled: Boolean get() = shuffleMode.isOn
    private var canonicalOrder: List<String>? = null
    private var notice: String? = null
    private var playGeneration = 0L
    private var playsRemaining = 1
    private var playJob: Job? = null
    private var startedAnyRow = false
    /** Id of the row the engine currently holds as the sequencer's own load (in-place replay gate). */
    private var lastLoadedId: String? = null
    private var deviceQueueUnplayable = false
    private var deviceUnplayableSourceId: String? = null
    private var pendingResumeMs: Long? = null
    private var unplayableStreak = 0
    private var memberIds: Set<String>? = null

    // PB-3 state
    private val breaker = AutoAdvanceCascadeBreaker()
    private var trackAudibleSeconds = 0.0
    private var lastAudibleSampleMs: Long? = null
    private var pausedByCascade = false
    private var waitingForLive = false
    private val ripWindow = PlaybackRipWindow()
    private var ripReconcileQueued = false
    private var firstAudioPending = false

    /** Q21: uid of the row whose start (resolve + load + first audio) is in flight; guards a duplicate load. */
    private var startingUid: String? = null

    private var currentBackend = "none"
    private var startWindow: StartWindow? = null
    private var startCapJob: Job? = null
    private var healthTicker: Job? = null
    private val startWatchdog = StartWatchdog(scope)
    private val stallTimer = ResolveStallTimer(scope)
    private val liveBackstop = LiveBackstop(scope)

    private class StartWindow(val gen: Long, val songId: String, val runway: PlaybackRunway, val beganMs: Long)

    val isRunning: Boolean get() = running

    /** A row's resolve/load is in flight (a remote idle ▶ must not double-start it). */
    /** True while the current row is a rip-on-demand placeholder still resolving (set by the controller). */
    @Volatile var ripWaitProbe: (() -> Boolean)? = null

    val isStartPending: Boolean
        get() = playJob?.isActive == true || startWindow != null ||
            (firstAudioPending && ripWaitProbe?.invoke() == true)

    /** The cascade breaker halted the run: the deck holds the current row paused until the listener acts. */
    val isPausedByCascade: Boolean get() = pausedByCascade

    /** The current row is a live capture with no natural end (the UI offers "Next"). */
    val isWaitingForLive: Boolean get() = waitingForLive

    /** Audible seconds the CURRENT track has produced (cascade breaker + rip window input). */
    val audibleSecondsOfCurrent: Double get() = trackAudibleSeconds

    /** The rip ids this session got queued and may still cancel (diagnostics + tests). */
    val trackedPlaybackRips: Set<String> get() = ripWindow.requested

    /** Running, not held, and no row has produced audio yet (cascade-halted / never-started deck). */
    val currentNeverSounded: Boolean get() = running && !held && !startedAnyRow && playJob?.isActive != true

    /** Fired after [restoreHeld] installed a held deck (PB-2: consumes a latched remote ▶). */
    @Volatile var onHeldRestored: () -> Unit = {}
    val isHeldForResume: Boolean get() = held

    /** Held-restore rows (uids) that lacked a persisted edition while the decider was blind: re-decided at resume. */
    private var pendingRedecideUids: Set<String> = emptySet()

    fun setPendingRedecide(uids: Set<String>) { pendingRedecideUids = uids }

    private fun redecidePending() {
        if (pendingRedecideUids.isEmpty()) return
        val decider = editionDecider
        // Keep the set until the data is there: a re-decide while blind would be wrong, not just late.
        if (!decider.isActive() || !decider.isReady()) return
        if (blackOnlyRun(sourceSetlistId) && blackOnlyBlind) return
        val uids = pendingRedecideUids
        pendingRedecideUids = emptySet()
        val cleanOnly = cleanOnlyProvider(sourceSetlistId)
        val blackOnly = blackOnlyVerdict(sourceSetlistId)
        for (i in queue.indices) {
            val q = queue[i]
            if (q.uid in uids && !q.editionLocked) queue[i] = redecideRow(decider, q, cleanOnly, blackOnly)
        }
    }

    /** PB-4: the offset the first ▶ of a held deck resumes at (song-relative ms), or null. */
    val resumeOffsetMs: Long? get() = pendingResumeMs

    /** PB-4: the offset [resumeFromHold] last consumed (null after any fresh play / clear). */
    @Volatile var lastResumeOffsetMs: Long? = null
        private set

    /** PB-4: the engine holds THIS cursor row (not the previous row still loaded mid-resolve). */
    val currentRowLoaded: Boolean get() = lastLoadedId != null && lastLoadedId == queue.getOrNull(index)?.id

    /** Cursor position (game runs read it before [appendRows]). */
    fun currentIndex(): Int = index

    /** `queue[index].id` while running. */
    val currentSongId: String? get() = if (running) queue.getOrNull(index)?.id else null

    /** Is [songId] (by song or storage id) a row of the running queue? Memoized per queue edit. */
    fun inRunningQueue(songId: String): Boolean {
        if (!running) return false
        val ids = memberIds ?: buildSet {
            for (q in queue) {
                add(q.id)
                add(q.resolveId)
            }
        }.also { memberIds = it }
        return songId in ids
    }

    // ---- publish ------------------------------------------------------------------------
    private fun publish() {
        _state.value = SequencerState(
            queue = queue.toList(),
            index = index,
            isRunning = running,
            isHeldForResume = held,
            sessionId = sessionId,
            sourceSetlistId = sourceSetlistId,
            capturedContext = capturedContext,
            capturedOrigin = capturedOrigin,
            repeatMode = repeatMode,
            shuffleEnabled = shuffleEnabled,
            shuffleMode = shuffleMode,
            repeatForcedOff = isRepeatForcedOff,
            playbackNotice = notice,
            waitingForLive = waitingForLive,
            pausedByCascade = pausedByCascade,
            playGeneration = playGeneration,
            deviceQueueUnplayable = deviceQueueUnplayable,
            deviceUnplayableSourceId = deviceUnplayableSourceId,
            queueGeneration = queueGeneration,
            transitionSeq = transitionSeq,
            blackOnlySession = blackOnlySession,
        )
    }

    private fun queueEdited() {
        memberIds = null
        val g = if (running) bumpQueueGeneration() else queueGeneration
        publish()
        if (running) announceQueue(g)
        reconcilePreload()
        scheduleRipWindowReconcile()
    }

    private fun bumpQueueGeneration(): Long {
        val g = ++queueGeneration
        log("[session] queueGen=$g size=${queue.size}")
        return g
    }

    private fun announceQueue(g: Long) = hooks.emit { it.onQueueChanged(g) }

    /** Public seam for user pause/seek/resume that the media-session player handles itself (REMOTE-cause suppressed). */
    fun reportUserTransport(kind: UserTransport) = fireUser(kind)

    private fun fireUser(kind: UserTransport) {
        if (causeOverride == TransitionCause.REMOTE || externalDepth > 0) return
        when (kind) {
            UserTransport.PLAY -> noteListenerPlayIntent(true)
            UserTransport.PAUSE -> noteListenerPlayIntent(false)
            else -> Unit
        }
        hooks.emit { it.onUserTransport(kind) }
    }

    /** A listener-driven queue edit: report the intent, then the mutation. */
    private fun userQueueEdited() {
        if (running) fireUser(UserTransport.EDIT)
        queueEdited()
    }

    /** The current row changed from [fromUid] (null = nothing was current): record + announce it. */
    private fun noteTransition(fromUid: String?, cause: TransitionCause) {
        val toUid = queue.getOrNull(index)?.uid
        if (fromUid == toUid) return
        val c = causeOverride ?: cause
        lastTransitionCause = c
        val seq = ++transitionSeq
        if (c == TransitionCause.USER) lastUserTransitionSeq = seq
        log("[session] transition cause=$c seq=$seq from=${fromUid ?: "-"} to=${toUid ?: "-"}")
        val t = Transition(fromUid, toUid, c, seq)
        hooks.emit { it.onTransition(t) }
    }

    private fun currentUid(): String? = if (running) queue.getOrNull(index)?.uid else null

    private fun pathFor(backend: String): StartPath = if (backend == "appleMusic") StartPath.AM else StartPath.EXO

    private fun fireTrackStarted(item: QueueItem, at: Int, gen: Long, path: StartPath, fresh: Boolean) {
        val ts = TrackStart(item, at, gen, path, fresh)
        hooks.emit { it.onTrackStarted(ts) }
    }

    /** The History play of a start no engine event will report (an advance or claim with no load). */
    private fun emitHistoryStart(item: QueueItem) {
        PlayEventBus.emit(
            PlayStarted(
                songId = item.id,
                title = item.title,
                artist = item.artist,
                context = requestContext(item),
                atMs = clockMs(),
                originCollectionId = originCollectionIdFor(),
            ),
        )
    }

    // ---- start / stop ---------------------------------------------------------------------

    /**
     * Start a run. Empty = no-op. A fresh play over a running set replaces it. The History context
     * and navigable origin are captured ONCE here (a later rename or playNow cannot retag rows).
     * Live shuffle resets per run; repeat mode is sticky.
     */
    fun play(
        items: List<QueueItem>,
        sourceSetlistId: String? = null,
        preStamped: Boolean = false,
        /** Explicit History context (wins over [historyContextProvider]). */
        context: PlayContext? = null,
        startIndex: Int = 0,
        /** External driver: cue the first row at this offset (ms) - the cue travels WITH the start. */
        atMs: Long? = null,
        /** External driver: park the new run on its row, HELD (the first ▶ starts it at [atMs]). */
        startPaused: Boolean = false,
        /**
         * The live shuffle mode the run starts in. Only [ShuffleMode.SMART] is honored (a plain one-shot Shuffle is the
         * caller pre-shuffling the rows and leaves the live mode OFF); null = ask [playShuffleModeProvider].
         */
        shuffleMode: ShuffleMode? = null,
    ) {
        if (items.isEmpty()) return
        if (redirected(TransportRedirect.Play(items, startIndex))) return
        log("[playback] set start count=${items.size} source=${sourceSetlistId ?: "-"}")
        val first = items.first()
        val replacing = running
        val fromUid = currentUid()
        if (running && !isRestartOfCurrent(first.id)) noteAdvanceAway()
        // The previous session's playback rips (minus the row that was sounding and anything heard) are
        // cancelled - a fresh run has its own window.
        if (running) endRipWindowSession("new-session")
        noteUserTransport()
        fireUser(UserTransport.PLAY)
        if (replacing) {
            sessionExtras.clearHeld()
            hooks.emit { it.onSessionEnded(SessionEndReason.REPLACED) }
        }
        this.sourceSetlistId = sourceSetlistId
        capturedContext = context ?: historyContextProvider(sourceSetlistId)
        capturedOrigin = originProvider(sourceSetlistId)
        queue.clear()
        substitutedUids.clear()
        queue.addAll(if (preStamped) items else stamp(items, sourceSetlistId))
        index = startIndex.coerceIn(0, items.lastIndex)
        // A SMART play starts on the (pre-shuffled) rows and plans the tail; a Pocket Wheel run never goes smart.
        val smartRun = (shuffleMode ?: playShuffleModeProvider(sourceSetlistId)) == ShuffleMode.SMART &&
            !repeatForcedOff(sourceSetlistId)
        this.shuffleMode = if (smartRun) ShuffleMode.SMART else ShuffleMode.OFF
        canonicalOrder = null
        running = true
        held = false
        endedHeld = false // a previous run's blind natural-end hold must never leak into this run
        heldByRemote = false
        heldIsCuedStart = false
        sessionId = "pses_" + java.util.UUID.randomUUID().toString().uppercase()
        pendingResumeMs = null
        lastResumeOffsetMs = null
        notice = null
        deviceQueueUnplayable = false
        deviceUnplayableSourceId = null
        startedAnyRow = false
        lastLoadedId = null
        unplayableStreak = 0
        memberIds = null
        endNotedUid = null
        val g = bumpQueueGeneration()
        publish()
        val sid = sessionId
        if (sid != null) {
            val src = SourceRef(capturedContext?.source ?: PlayContext.SOURCE_SETLIST, sourceSetlistId, capturedContext?.contextName)
            log("[session] started id=$sid source=${src.kind}")
            hooks.emit { it.onSessionStarted(sid, src) }
        }
        announceQueue(g)
        noteTransition(fromUid, TransitionCause.USER)
        if (smartRun) hooks.emit { it.onShuffleModeChanged(ShuffleMode.SMART) }
        val cue = atMs?.takeIf { it > 0 }
        if (startPaused) {
            // Whatever the previous run was sounding (or starting) goes quiet; the new run is parked on its row.
            cancelStartAndSilence("start-paused")
            playsRemaining = CollectionMembership.normalizedRepeat(queue.getOrNull(index)?.repeatCount)
            held = true
            heldByRemote = true
            heldIsCuedStart = true
            pendingResumeMs = cue
            publish()
            reconcilePreload()
            hooks.emit { it.onHeld() }
            return
        }
        startPlayCurrent(fresh = true, resumeAtMs = cue, cued = cue != null)
    }

    private fun stamp(items: List<QueueItem>, setlistId: String?): List<QueueItem> {
        val decider = editionDecider
        val cleanOnly = cleanOnlyProvider(setlistId)
        // Blind: rows stay unstamped for black; the hold gate keeps them silent and the readiness flip stamps them.
        val blackOnly = blackOnlyVerdict(setlistId)
        if (!decider.isActive() && !blackOnly) return items
        return items.map { stampRow(decider, it, cleanOnly, blackOnly) }
    }

    /**
     * One row under the run's policy. An edition-locked row keeps its edition (never substituted) but black-only
     * still drops it: the drop is decided before any edition work, so the locked row's id is never rewritten.
     */
    private fun stampRow(decider: EditionDecider, item: QueueItem, cleanOnly: Boolean, blackOnly: Boolean): QueueItem =
        if (item.editionLocked) {
            if (blackOnly) decider.blackSkip(item) else item
        } else {
            decider.decide(item, cleanOnly, blackOnly)
        }

    /**
     * Live inserts (iOS appendToQueue/insertNext/playNow insert unstamped): a clean-only OR black-only run stamps, so
     * the explicit-no-clean-cut skip, the clean substitution and the black-artist drop all hold; the global
     * Prefer-explicit stays play()-time only.
     */
    private fun stampInsert(items: List<QueueItem>): List<QueueItem> {
        val src = sourceSetlistId
        val cleanOnly = cleanOnlyProvider(src)
        val blackOnly = blackOnlyVerdict(src)
        if (!cleanOnly && !blackOnly) return items
        return items.map { stampRow(editionDecider, it, cleanOnly, blackOnly) }
    }

    /**
     * One upcoming row re-decided from a clean slate: the black verdict is recomputed (a row the switch dropped comes
     * back when it now passes) and the edition is re-stamped, so clean-only still applies after a toggle. Locked rows
     * keep their edition and only get the black verdict.
     */
    private fun redecideRow(decider: EditionDecider, q: QueueItem, cleanOnly: Boolean, blackOnly: Boolean): QueueItem {
        val cleared = q.copy(blackOnlySkip = false)
        return when {
            q.editionLocked -> if (blackOnly) decider.blackSkip(cleared) else cleared
            else -> decider.decide(cleared.copy(variant = null, resolveId = q.id), cleanOnly, blackOnly)
        }
    }

    /**
     * Session switch (Now Playing ⋯). ON stamps the upcoming rows so non-black ones are skipped (the current row
     * finishes). OFF clears the drops on upcoming rows whose origin collection is not black-only. Persisted by the
     * session writer through [SequencerState.blackOnlySession].
     */
    fun setBlackOnlySession(on: Boolean) {
        if (blackOnlySession == on) return
        blackOnlySession = on
        onBlackOnlySessionChanged(on)
        reapplyBlackOnlyUpcoming()
        reconcilePreload() // the window follows the switch: ON drops a failing slot 1, OFF may admit one
        publish()
    }

    /**
     * Re-decides every UPCOMING row against the current switches (session OR origin flag) and the current credit list.
     * Runs on a session toggle and when the credit list loads, so a row dropped while the list was unknown comes back.
     * Rows past the current one only; the current row finishes.
     */
    fun reapplyBlackOnlyUpcoming() {
        if (!running) return
        val src = sourceSetlistId
        val blind = blackOnlyBlind
        val black = blackOnlyRun(src)
        // Blindness changing re-targets the preload window (blind + ON empties slot 1).
        if (blind != blindSeen) { blindSeen = blind; reconcilePreload() }
        // Black-only while blind: no verdict can be computed. The readiness flip calls this again. OFF never waits.
        if (black && blind) return
        val cleanOnly = cleanOnlyProvider(src)
        val decider = editionDecider
        // Every row except the one actually sounding: played rows (Previous / rewind can reach them), the held
        // current row (a cold restore), and the upcoming tail. The sounding row finishes under the old verdict.
        val sounding = if (held) -1 else index
        val before = queue.toList()
        for (i in queue.indices) {
            if (i == sounding) {
                // The sounding row is never re-decided or interrupted; only its stale black FLAG is corrected.
                val q = queue[i]
                if (!blind) {
                    val want = black && decider.blackSkip(q).blackOnlySkip
                    if (q.blackOnlySkip != want) queue[i] = q.copy(blackOnlySkip = want)
                }
                continue
            }
            val q = queue[i]
            val next = when {
                black -> if (q.blackOnlySkip) redecideRow(decider, q, cleanOnly, true) else stampRow(decider, q, cleanOnly, true)
                // OFF while blind: the flag is cleared with no decider data; the edition is re-decided once ready.
                q.blackOnlySkip && blind -> q.copy(blackOnlySkip = false).also { pendingRedecideUids = pendingRedecideUids + q.uid }
                q.blackOnlySkip -> redecideRow(decider, q, cleanOnly, false)
                else -> q
            }
            if (next != q) queue[i] = next
        }
        if (!blind) redecidePending()
        // Any changed row is a queue edit: Auto Up Next, the rip window and the preload all re-read the queue.
        // Nothing changed = no publish (the catalog flow calls this on every emission).
        if (queue.toList() != before) queueEdited()
        // Blindness cleared: the not-loaded notice goes, even with no row changed. Nothing auto-resumes (▶ does).
        if (!blind && notice == BLACK_ONLY_NOT_LOADED_NOTICE) { notice = null; publish() }
    }

    /**
     * Belt and braces for a listener-chosen row (Previous, rewind): re-check the black verdict NOW against the live
     * credits, and flag the row if it fails. Returns whether the row may play.
     */
    private fun rowAllowedNow(i: Int): Boolean {
        val q = queue.getOrNull(i) ?: return false
        if (q.skipped) return false
        if (!blackOnlyRun(sourceSetlistId)) return true
        // Blind: no verdict can be computed. Refuse WITHOUT stamping (the readiness flip re-decides the row).
        if (blackOnlyBlind) return false
        val verdict = editionDecider.blackSkip(q)
        if (verdict.blackOnlySkip) {
            queue[i] = q.copy(blackOnlySkip = true)
            queueEdited()
            return false
        }
        return true
    }

    /** The edition policy every row of the CURRENT run gets (clean-only / prefer-explicit): Smart Shuffle's sprinkled recs use it. */
    fun stampForRun(items: List<QueueItem>): List<QueueItem> = stamp(items, sourceSetlistId)

    /** Tear the run down (natural end included): cancels any in-flight resolve, clears the queue. */
    fun stop() = stopRun(SessionEndReason.STOPPED)

    private fun stopRun(reason: SessionEndReason) {
        val wasRunning = running
        endRun(reason)
        if (wasRunning) scope.launch { runCatching { port.stop() } }
    }

    /**
     * A play that bypassed the sequencer (album queue, non-member single, full-track AM) took the
     * audio over. Monotonic; game run players compare it to the value at their own play to detect
     * a takeover even when the sequencer's run was merely kept (single) or abandoned (queue).
     */
    @Volatile var foreignPlayCount: Int = 0
        private set

    fun noteForeignPlay() { foreignPlayCount++ }

    /**
     * End the run WITHOUT touching the player - a foreign play (an album queue) has taken the
     * engine over and must keep sounding.
     */
    fun abandonRun() = endRun(SessionEndReason.REPLACED)

    private fun endRun(reason: SessionEndReason = SessionEndReason.STOPPED) {
        val wasRunning = running
        djSkip?.clearPending()
        endStallEpisode("stop")
        endNotedUid = null
        sessionExtras.clearHeld()
        pendingRedecideUids = emptySet()
        endedHeld = false
        if (running) {
            skipTracker?.checkpoint() // a stop / set end never advances away: still land the final fraction
            PlayEventBus.emit(PlayStopped(queue.getOrNull(index)?.id))
        }
        endRipWindowSession("stop") // before the queue is cleared: the playing row is exempt
        cancelHealthTimers()
        endStartWindow("stop")
        meter?.transitionAbandoned("stop")
        healthTicker?.cancel()
        healthTicker = null
        firstAudioPending = false
        waitingForLive = false
        pausedByCascade = false
        breaker.reset()
        trackAudibleSeconds = 0.0
        lastAudibleSampleMs = null
        playJob?.cancel()
        playJob = null
        playGeneration++ // a resolve past its last cancellation point must stand down
        resetPreload()
        running = false
        held = false
        heldByRemote = false
        heldIsCuedStart = false
        sessionId = null
        notice = null
        index = 0
        queue.clear()
        substitutedUids.clear()
        sourceSetlistId = null
        capturedContext = null
        capturedOrigin = null
        pendingResumeMs = null
        lastResumeOffsetMs = null
        unplayableStreak = 0
        lastLoadedId = null
        memberIds = null
        if (wasRunning) {
            val g = bumpQueueGeneration()
            publish()
            log("[session] ended reason=$reason")
            hooks.emit { it.onSessionEnded(reason) }
            announceQueue(g)
        } else {
            publish()
        }
    }

    /**
     * A foreign play (a Browse single that is not a row of this set, an AM take-over) owns the engine:
     * retire any in-flight start of the sequencer's own so it can never load over the user's pick.
     * The run itself is kept (cursor untouched).
     */
    fun retirePendingStart() {
        playJob?.cancel()
        playJob = null
        playGeneration++
        lastLoadedId = null
        cancelHealthTimers()
        endStartWindow("superseded")
        if (firstAudioPending) meter?.transitionAbandoned("superseded")
        firstAudioPending = false
        if (running) publish()
    }

    /**
     * P2-MM-8: put the CURRENT row (by [uid]) back through the start funnel at [atMs] without moving the cursor. A row the
     * NP DSP's growing file could not carry (a hold ran too long, its stream died) restarts the plain way, at the same
     * song position. False = not running / held / the cursor is on another row.
     */
    fun restartCurrentRow(uid: String, atMs: Long?): Boolean {
        if (!running || held || queue.getOrNull(index)?.uid != uid) return false
        startPlayCurrent(fresh = false, resumeAtMs = atMs?.takeIf { it > 0 })
        return true
    }

    /** Acknowledge the one-shot device-unplayable banner. */
    fun clearDeviceUnplayable() {
        deviceQueueUnplayable = false
        deviceUnplayableSourceId = null
        notice = null
        publish()
    }

    // ---- P2-ALB-5: album scrub APIs ------------------------------------------------------

    /** P2-ALB-6: the loaded album-run item (media id + absolute file position) while the run is live, else null (waveform playhead). */
    fun albumFileState(): AlbumFileState? = if (running) port.albumFileState() else null

    /** P2-ALB-6: the playhead as an absolute position in the shared side file, null when no run item is loaded. */
    fun albumFilePositionMs(): Long? = albumFileState()?.fileMs


    private val startCue = com.levi.pocketdj.playback.album.AlbumSeek.StartCue()

    /**
     * One-shot cue for the NEXT fresh start: when it lands on [songId] it starts [atMs] into the song instead of at its
     * top (the album waveform's scrub on an album that is not playing yet). Expires after 30 s.
     */
    fun cueNextStart(songId: String, atMs: Long) = startCue.arm(songId, atMs)

    /** A pending in-file scrub target (absolute file ms) for [songId]'s next start; the album engine glue claims it. */
    private var albumScrubSongId: String? = null
    private var albumScrubFileMs: Long = 0
    private var albumScrubAtMs: Long = 0

    /** One-shot: the file position the in-flight [seekAlbumFile] start of [songId] must land on (null = not a scrub). */
    fun takeAlbumScrub(songId: String): Long? {
        val id = albumScrubSongId ?: return null
        albumScrubSongId = null
        if (System.currentTimeMillis() - albumScrubAtMs > 5_000) return null // a stale unclaimed scrub never leaks
        return albumScrubFileMs.takeIf { com.levi.pocketdj.data.edition.SongVariant.baseId(id) == com.levi.pocketdj.data.edition.SongVariant.baseId(songId) }
    }

    /**
     * ALBUM WAVEFORM SCRUB (iOS `seekAlbumFile`): jump to absolute position [fileMs] of the shared album file the deck is
     * playing. The song under that position becomes current (title, card, History) and the audio seeks inside the same
     * file. False when the deck is not on a shared album file that holds that song (the caller then starts the album there
     * with [cueNextStart]).
     */
    fun seekAlbumFile(fileMs: Long): Boolean {
        if (!running || index >= queue.size || held || waitingForLive) return false
        val st = port.albumFileState() ?: return false
        val cur = queue[index]
        if (!cur.matches(st.mediaId) && com.levi.pocketdj.data.edition.SongVariant.baseId(cur.id) != com.levi.pocketdj.data.edition.SongVariant.baseId(st.mediaId)) return false
        val tl = albumTimelines?.timeline(st.mediaId) ?: return false
        val seg = tl.segmentAt(fileMs) ?: return false
        val ms = fileMs.coerceAtLeast(0L)
        log("[playback] album scrub song=${seg.songId} fileMs=$ms")
        val base = com.levi.pocketdj.data.edition.SongVariant.baseId(cur.id)
        if (base == seg.songId) { // same song: a plain seek, still a user seek for skip classification
            val ok = port.seekInFile(ms)
            if (ok) fireUser(UserTransport.SEEK)
            return ok
        }
        val pos = com.levi.pocketdj.playback.album.AlbumSeek.nearestOccurrence(queue.map { it.id }, seg.songId, index) ?: return false
        val fromUid = currentUid()
        noteAdvanceAway()
        noteUserTransport()
        fireUser(UserTransport.JUMP)
        waitingForLive = false
        index = pos
        publish() // the session writer persists the new row at its song-relative position
        noteTransition(fromUid, TransitionCause.USER)
        val rel = (ms - seg.startMs).coerceAtLeast(0L)
        // The engine glue seeks FIRST (the new song's end boundary must never meet the old position) then retargets;
        // when it declines (a DSP engaged, a held deck...) the normal load starts the song at [rel].
        albumScrubSongId = seg.songId
        albumScrubFileMs = ms
        albumScrubAtMs = System.currentTimeMillis()
        startPlayCurrent(fresh = true, resumeAtMs = rel.takeIf { it > 0 }, cued = rel > 0)
        return true
    }

    // ---- the ONE start funnel -----------------------------------------------------------

    private fun startPlayCurrent(
        fresh: Boolean = true,
        resumeAtMs: Long? = null,
        inPlace: Boolean = false,
        reResolve: Boolean = false,
        /** [resumeAtMs] is a start CUE of a new track (external driver), not a mid-song resume. */
        cued: Boolean = false,
    ) {
        // Black-only while blind: no row starts unverified (every entry - skip, jump, play-now, end - lands here).
        // A row that fails the verdict (not blind) is left to playCurrent's skip path.
        if (!mayStartRow(index) && refuseWhileBlind()) return
        // P2-ALB-5 (iOS pendingStartCue): the next FRESH start consumes the one-shot cue either way.
        var resumeAtMs = resumeAtMs
        var cued = cued
        if (resumeAtMs == null && fresh && albumScrubSongId == null) {
            val cue = startCue.consume(queue.getOrNull(index)?.id ?: "")
            if (cue != null && running) { resumeAtMs = cue; cued = true }
        }
        djSkip?.clearPending() // a (re)start supersedes any pending skip mix
        if (pausedByCascade) { pausedByCascade = false; publish() }
        spendCurrentUserNext()
        if (inPlace) queue.getOrNull(index)?.let { skipTracker?.noteTrackRestarted(it.id) }
        endNotedUid = null
        resetTrackAudible()
        reconcileRipWindow() // the playhead (may have) moved: rips outside the window go
        ensureHealthTicker()
        playJob?.cancel()
        // LAZY + assign + start: an inline-dispatching scope may run (and even recurse into) this
        // body before launch() returns; the handle must already be in place so a nested start
        // cancels THIS job, not a stale one.
        val job = scope.launch(start = CoroutineStart.LAZY) { playCurrent(fresh, resumeAtMs, inPlace, reResolve, cued) }
        playJob = job
        job.start()
    }

    /**
     * P2-MM-10 rule A for the row at [at]. [restoreFirst] (a fresh entry / replay) puts the original resolveId back and
     * re-evaluates, so the substitution lasts one play, as on iOS; retries and preloads keep it.
     */
    private fun applyEditionSubstitution(at: Int, row: QueueItem, restoreFirst: Boolean): QueueItem {
        var item = row
        if (restoreFirst) {
            val orig = substitutedUids.remove(item.uid)
            if (orig != null) { item = item.copy(resolveId = orig); queue[at] = item; memberIds = null }
        }
        if (!item.skipped && !item.editionLocked && item.uid !in substitutedUids) {
            val sub = try { editionSubstituter?.invoke(item, cleanOnlyProvider(sourceSetlistId)) } catch (e: Exception) { null }
            if (sub != null && sub != item.resolveId) {
                substitutedUids[item.uid] = item.resolveId
                item = item.copy(resolveId = sub)
                queue[at] = item
                memberIds = null
            }
        }
        return item
    }

    private suspend fun playCurrent(fresh: Boolean, resumeAtMs: Long?, inPlace: Boolean, reResolve: Boolean, cued: Boolean = false) {
        if (!running || index >= queue.size) return
        // A job cancelled BEFORE it ran must do nothing - above all it must not claim a generation.
        if (!currentCoroutineContext().isActive) return
        if (fresh) playsRemaining = CollectionMembership.normalizedRepeat(queue[index].repeatCount)
        val gen = ++playGeneration
        resetPreload() // a load replaces the whole engine playlist: slot 1 is gone with it
        var item = queue[index]
        val at = index
        // P2-MM-10 rule A (never for locked / clean-only-skip rows): decided at the start, written into the row, sticky.
        item = applyEditionSubstitution(at, item, restoreFirst = fresh)
        // A new generation retires the previous start's timers; the start window + resolve stall guard this one.
        cancelHealthTimers()
        if (item.skipped) {
            // Q94: BEFORE any resolve / load / start window. The row keeps its queue slot (no index shift).
            val reason = if (item.blackOnlySkip) UnplayableSource.Reason.BLACK_ONLY_NOT_BLACK else UnplayableSource.Reason.CLEAN_ONLY_EXPLICIT
            log("[playback] advance: unplayable song=${item.id} index=$at/${queue.size} reason=$reason")
            if (failureLapComplete()) return
            advanceToNext(AdvanceCause.UNPLAYABLE_HERE)
            return
        }
        waitingForLive = false
        firstAudioPending = true
        startingUid = item.uid
        meter?.transitionBegan("start") // no-op inside an open advance/skip: a hop stays ONE transition
        beginStartWindow(item, gen)
        armResolveStall(gen)
        publish()

        // Same row again (repeat-ONE / repeatCount pass / consecutive duplicate row): restart the
        // item the engine already holds. A fresh load would be a PLAYLIST_CHANGED transition and a
        // second History row; iOS records nothing for a replay.
        if (inPlace && resumeAtMs == null && lastLoadedId == item.id) {
            val restarted = try {
                port.replay(item.id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                false
            }
            if (!owns(gen)) return
            if (restarted) {
                log("[playback] replay in place song=${item.id} index=${at + 1}/${queue.size}")
                fireTrackStarted(item, at, gen, pathFor(currentBackend), fresh = false)
                handleFirstAudio("replay") // the engine already holds the row: audio is immediate
                return
            }
        }

        // P2-PB-2 seam: a registered interceptor may claim the start BEFORE the default resolve/load.
        val claimers = startInterceptors
        if (claimers.isNotEmpty()) {
            val attempt = StartAttempt(item, at, queue.size, gen, fresh, resumeAtMs, inPlace, reResolve)
            for (claimer in claimers) {
                val claimed = try {
                    claimer.tryClaim(attempt)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    log("[session] start interceptor ${claimer.javaClass.simpleName} threw ${e.javaClass.simpleName}: ${e.message}")
                    false
                }
                if (!owns(gen)) return // superseded while the interceptor worked
                if (claimed) {
                    log("[session] start claimed by ${claimer.javaClass.simpleName} song=${item.id} gen=$gen")
                    return
                }
            }
        }

        val mode = modeProvider()
        val source = try {
            registry.resolve(item, mode, reResolve, ripFirst = item.uid in substitutedUids)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            UnplayableSource(UnplayableSource.Reason.METADATA_ONLY)
        }
        if (!owns(gen)) return // superseded while resolving

        if (source is UnplayableSource) {
            log("[playback] advance: unplayable song=${item.id} index=$at/${queue.size} reason=${source.reason}")
            if (failureLapComplete()) return
            advanceToNext(AdvanceCause.UNPLAYABLE_HERE)
            return
        }
        val request = PlayRequest(
            item = item,
            source = source,
            context = requestContext(item),
            originCollectionId = originCollectionIdFor(),
            resumeAtMs = resumeAtMs,
            index = at,
            count = queue.size,
            reResolve = reResolve,
            generation = gen,
            albumRun = albumPlanFor(at, source, fresh, resumeAtMs),
        )
        log("[playback] track start song=${item.id} index=${at + 1}/${queue.size} backend=${source.backend}")
        currentBackend = source.backend
        meter?.trackStarting(source.backend)
        try {
            port.load(request)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // A superseded load's error must never advance the newer row.
            if (owns(gen)) {
                log("[playback] advance: load failed song=${item.id} index=$at/${queue.size} err=${e.message}")
                lastLoadedId = null
                if (failureLapComplete()) return
                advanceToNext(AdvanceCause.AUTO_SKIP)
            }
            return
        }
        if (owns(gen)) {
            startedAnyRow = true
            lastLoadedId = item.id
            fireTrackStarted(item, at, gen, pathFor(source.backend), cued || (fresh && !inPlace && resumeAtMs == null))
            if (source !is RipOnDemandSource) {
                // Loaded: the network resolve is over. The start watchdog owns it from here.
                stallTimer.cancel()
                // First audio may already have landed during load() (Apple Music confirms PLAYING inside
                // play()): the window is closed, and a stray watchdog would later hop a song already playing.
                if (firstAudioPending) armStartStall(gen, item.id)
            } // a rip-on-demand row stays under the resolve stall until noteSourceResolved()
        }
    }

    /**
     * Count one failed row (unplayable, load error, mid-song failure). A full lap of failures with
     * repeat ALL stops the run instead of spinning forever on a wrapped set (until PB-3's cascade
     * breaker). The streak resets only when a row plays through or the listener acts.
     */
    private fun failureLapComplete(): Boolean {
        if (++unplayableStreak >= queue.size.coerceAtLeast(1) && effectiveRepeatMode == RepeatMode.ALL) {
            finishRun()
            return true
        }
        return false
    }

    private fun owns(gen: Long): Boolean = running && gen == playGeneration

    /**
     * A [StartInterceptor] that claimed the start of generation [gen] reports its audio is installed. Runs the same
     * bookkeeping a normal load does (start window + stall watchdog stay armed from [playCurrent]; the backend is
     * noted for the dead-air meter; the History play is recorded unless [emitHistory] is false because an engine
     * event will report it) and announces `onTrackStarted`. False when [gen] is no longer current.
     */
    fun completeClaimedStart(
        gen: Long,
        path: StartPath,
        backend: String = path.name.lowercase(),
        emitHistory: Boolean = true,
        fresh: Boolean = true,
    ): Boolean {
        if (!owns(gen)) return false
        val item = queue.getOrNull(index) ?: return false
        startedAnyRow = true
        lastLoadedId = item.id
        currentBackend = backend
        meter?.trackStarting(backend)
        log("[playback] track start song=${item.id} index=${index + 1}/${queue.size} backend=$backend claimed=true")
        if (emitHistory) emitHistoryStart(item)
        stallTimer.cancel()
        if (firstAudioPending) armStartStall(gen, item.id)
        fireTrackStarted(item, index, gen, path, fresh)
        return true
    }

    /** Uid of the row whose natural end was already reported (outcome + skip tracker): never reported twice. */
    private var endNotedUid: String? = null

    private fun noteNaturalEndOf(item: QueueItem) {
        if (endNotedUid == item.uid) return
        endNotedUid = item.uid
        outcomes?.emit(item.id, false, 1.0)
        skipTracker?.noteNaturalEnd(item.id)
        unplayableStreak = 0
    }

    private class NoLoad(val path: StartPath, val backend: String, val rendering: Boolean, val meterCause: String? = null)

    /**
     * A normal advance minus [PlayerPort.load]: the cursor moves exactly as [advanceToNext] moves it (gate, cascade
     * breaker, repeat-ALL wrap, finish), with the repeat counter, skip tracker verdict, ONE History play, dead-air
     * meter, transition record and hooks - but the engine is NOT asked to load; the caller (album glide, DJ
     * conductor) has already put the next row's audio on air. [rendering] says the engine is already producing it
     * (closes the dead-air transition now); false leaves it to [onFirstAudio]. Returns false when nothing advanced
     * (not running, held, or halted by the gate/breaker).
     */
    fun advanceWithoutLoad(
        cause: AdvanceCause = AdvanceCause.NATURAL_END,
        path: StartPath = StartPath.ALBUM_GLIDE,
        backend: String = path.name.lowercase(),
        rendering: Boolean = true,
        meterCause: String? = null,
        /** A USER advance whose listen already ended at the press (the DJ skip mix reports it there): do not report it twice. */
        awayNoted: Boolean = false,
    ): Boolean {
        if (!running || held) return false
        val cur = queue.getOrNull(index) ?: return false
        // The audio of the next row is already on air on this path: refuse before anything moves (the caller puts the
        // outgoing row back; blind also holds).
        val next = nextStartIndex()
        if (next != null && !mayStartRow(next)) {
            refuseWhileBlind()
            return false
        }
        val genBefore = playGeneration
        when (cause) {
            AdvanceCause.USER -> { if (!awayNoted) noteAdvanceAway(); unplayableStreak = 0 }
            AdvanceCause.NATURAL_END -> noteNaturalEndOf(cur)
            else -> Unit
        }
        advanceToNext(cause, NoLoad(path, backend, rendering, meterCause))
        return playGeneration != genBefore || !running
    }

    /** Plays left of the CURRENT row (1 = the row ends after this pass); DJ Mode declines a repeating row. */
    val currentPlaysRemaining: Int get() = playsRemaining

    /**
     * DJ Mode's FADE START (P2-DJ-8): the advance onto the row the DSP already mixes in. Exactly a natural-end
     * [advanceWithoutLoad] (index, naturalEnd, repeat counter, generation / start-window / stall bookkeeping, ONE History
     * play, dead-air cause `dj` with first audio at once, hooks), tagged [StartPath.DJ] and NEVER auto-skip. The engine's
     * preload slot is forgotten (the DSP owns the audio); [PlayerPort.adoptDsp] then leaves ExoPlayer idle. Returns false
     * when nothing advanced (halted by the gate / breaker, or no longer running): the engine puts the outgoing back.
     */
    fun advanceAtDjFadeStart(skip: Boolean = false): Boolean {
        // A ⏭'s mix (P2-DJ-9) is the listener's skip: a USER transport (cause USER lifts the cascade halt and overrides repeat-one / a
        // repeat count, since the cursor just moves on), dead-air cause `skip`, the listen already ended at the press.
        val advanced = if (skip) {
            advanceWithoutLoad(AdvanceCause.USER, StartPath.DJ, "dj", rendering = true, meterCause = "skip", awayNoted = true)
        } else {
            advanceWithoutLoad(AdvanceCause.NATURAL_END, StartPath.DJ, "dj", rendering = true, meterCause = "dj")
        }
        if (!advanced) return false
        preloader.noteCleared()
        val item = queue.getOrNull(index) ?: return true
        val request = PlayRequest(
            item = item, source = DjAdoptedSource, context = requestContext(item), originCollectionId = originCollectionIdFor(),
            resumeAtMs = null, index = index, count = queue.size, generation = playGeneration,
        )
        val adoptGen = playGeneration
        scope.launch {
            // The listener may have skipped or tapped another row since the fade start: a stale adopt must not touch the player.
            if (!owns(adoptGen) || queue.getOrNull(index)?.uid != item.uid) return@launch
            val ok = try { port.adoptDsp(request) } catch (e: CancellationException) { throw e } catch (e: Exception) { false }
            if (!ok) djAdoptFailed(item.uid)
        }
        return true
    }

    /** The skip tracker's PRESS for a DJ skip mix (the listen ends when ⏭ is pressed, not when the fade lands). */
    fun noteDjSkipPress() = noteAdvanceAway()

    /**
     * A ⏭'s mix was refused at its fade start (the queue moved, Transitions went off ...): the listener still pressed ⏭, so the
     * immediate advance (the press was already reported away).
     */
    fun skipAfterRefusedDjMix() {
        if (!running || held) return
        log("[dj] skip mix refused -> immediate advance")
        exitHoldIfNeeded()
        unplayableStreak = 0
        advanceToNext(AdvanceCause.USER)
    }

    /** DJ: the engine could not take the adopted row (ExoPlayer would not go idle): called once per failed adopt. */
    @Volatile var onDjAdoptFailed: (uid: String) -> Unit = {}
    private fun djAdoptFailed(uid: String) { if (running && queue.getOrNull(index)?.uid == uid) onDjAdoptFailed(uid) }

    /**
     * An in-place engine retarget (album glide) failed after the cursor already moved: load the current row normally
     * (not a fresh start, so no interceptor re-claims it and no second History play is recorded).
     */
    fun reloadCurrentAfterFailedRetarget() {
        if (!running || held || index >= queue.size) return
        startPlayCurrent(fresh = false)
    }

    /** Ask the natural-end interceptors; true when one took the advance. */
    private fun offerNaturalEnd(): Boolean {
        val claimers = advanceInterceptors
        if (claimers.isEmpty()) return false
        val cur = queue.getOrNull(index) ?: return false
        val attempt = AdvanceAttempt(cur, index, queue.getOrNull(index + 1))
        for (c in claimers) {
            val claimed = try {
                c.onNaturalEnd(attempt)
            } catch (e: Exception) {
                log("[session] advance interceptor ${c.javaClass.simpleName} threw ${e.javaClass.simpleName}: ${e.message}")
                false
            }
            if (claimed) {
                log("[session] natural end claimed by ${c.javaClass.simpleName} song=${cur.id}")
                return true
            }
        }
        return false
    }

    /** The History / session context [item] plays under (P2-MM-8: the growing DSP card carries it like an ExoPlayer item). */
    fun contextFor(item: QueueItem): PlayContext = requestContext(item)

    private fun requestContext(item: QueueItem): PlayContext {
        val base = capturedContext ?: PlayContext(PlayContext.SOURCE_SETLIST)
        val tagged = if (item.runTag != null) base.copy(runTag = item.runTag) else base
        // P2-POC-8: a Pocket Wheel run row records its provenance (run, moment, row collection, slot) on its History play.
        val pocket = item.plan?.let { pocketRunTagFor?.invoke(it) }
        return if (pocket != null) tagged.copy(pocketRun = pocket) else tagged
    }

    /** P2-POC-8: maps a run row's [PlanTag] to the History tag (`PocketRunStore.tag(forPlan:)`); null = not a run row. */
    @Volatile var pocketRunTagFor: ((PlanTag) -> com.levi.pocketdj.data.history.PocketRunTag?)? = null

    private fun originCollectionIdFor(): String? =
        if (sourceSetlistId == com.levi.pocketdj.data.collections.NOW_PLAYING_SETLIST_ID) capturedOrigin?.second else null

    // ---- engine events ---------------------------------------------------------------------

    /**
     * The row [songId] played through (NATURAL end). Ignored unless it is the row under the cursor
     * (an ended foreign single must never advance the set). ONE replays; remaining plays loop;
     * otherwise advance.
     */
    fun handleEnded(songId: String) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        noteNaturalEndOf(queue[index])
        // Black-artists-only: a replay (repeat-ONE, a repeatCount pass) of a row the switch now fails never happens.
        // The row finished under the old verdict; the cursor moves on instead.
        if (!rowAllowedNow(index)) {
            advanceToNext(AdvanceCause.NATURAL_END)
            return
        }
        if (effectiveRepeatMode == RepeatMode.ONE) {
            startPlayCurrent(fresh = true, inPlace = true)
            return
        }
        if (playsRemaining > 1) {
            playsRemaining--
            startPlayCurrent(fresh = false, inPlace = true)
            return
        }
        if (offerNaturalEnd()) return
        advanceToNext(AdvanceCause.NATURAL_END)
    }

    // ---- PB-8: Apple Music rows (iOS handleAppleMusicEnded / handleAppleMusicRestarted) ------------

    /**
     * An Apple Music row ended. Ownership guard like [handleEnded]. [reason] decides repeat semantics:
     * NEVER_STARTED = dead source (advance, never replay under repeat-one); SYSTEM_SKIP = the listener's
     * lock-screen / Auto next, which the SDK handled itself (advance exactly like the in-app next, never a
     * cascade); NATURAL honours repeat-one / the per-track repeat count.
     */
    fun handleAppleMusicEnded(songId: String, reason: com.levi.pocketdj.playback.am.EndReason) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        when (reason) {
            com.levi.pocketdj.playback.am.EndReason.NEVER_STARTED -> {
                log("[playback] advance: AM never started song=${queue[index].id} index=$index/${queue.size}")
                lastLoadedId = null
                if (failureLapComplete()) return
                advanceToNext(AdvanceCause.AUTO_SKIP)
            }
            com.levi.pocketdj.playback.am.EndReason.SYSTEM_SKIP -> {
                log("[playback] setlist AM system-skip -> advance from index $index")
                noteAdvanceAway() // the live AM position reads ~0 here; SkipTracker's high-water samples carry the truth
                advanceToNext(AdvanceCause.USER)
            }
            com.levi.pocketdj.playback.am.EndReason.NATURAL -> handleEnded(songId)
        }
    }

    /** System previous during an AM stream (the SDK's one-song queue rewound): the in-app previous. */
    fun handleAppleMusicRestarted(songId: String) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        log("[playback] setlist AM restart -> skipPrevious from index $index")
        skipPrevious()
    }

    /**
     * Another player took over the AM stream (stopped far short of its length): HOLD - nothing advances,
     * the notice says why, ▶ resumes at the interruption point. Reading it as the end advanced the set,
     * whose next start queued another capture (iOS 2026-10-13 cascade).
     */
    fun noteAppleMusicInterrupted(songId: String) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        log("[playback] AM interrupted song=${queue[index].id} -> hold")
        notice = com.levi.pocketdj.playback.health.AutoAdvanceCascadeBreaker.APPLE_MUSIC_NOTICE
        publish()
    }

    /** The interrupted AM row is back on air: drop the hold notice. */
    fun noteAppleMusicResumed(songId: String) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        if (notice == com.levi.pocketdj.playback.health.AutoAdvanceCascadeBreaker.APPLE_MUSIC_NOTICE) {
            notice = null
            publish()
        }
    }

    /** The row failed mid-song (dead source): advance, never replay. */
    fun handleFailed(songId: String) {
        if (!running || index >= queue.size || !queue[index].matches(songId)) return
        log("[playback] advance: item failed mid-song song=${queue[index].id} index=$index/${queue.size}")
        lastLoadedId = null
        if (failureLapComplete()) return
        advanceToNext(AdvanceCause.AUTO_SKIP)
    }

    /**
     * A manual single-row play of [songId] (audio already started by the caller) that is IN the
     * running queue repositions the cursor to the NEAREST occurrence (forward preferred) so the set
     * keeps auto-advancing instead of silently ending. A non-member leaves the index untouched.
     * Returns whether the cursor was adopted.
     */
    fun adoptCursor(songId: String): Boolean {
        if (!running || index >= queue.size) return false
        if (queue[index].matches(songId)) {
            // The manual play of the current row owns the engine; a pending start must not load over it.
            retirePendingStart()
            return true
        }
        val pos = nearestOccurrence(songId, index) ?: return false
        val fromUid = currentUid()
        noteUserTransport()
        fireUser(UserTransport.JUMP)
        noteAdvanceAway()
        exitHoldIfNeeded()
        retirePendingStart() // the manual play owns the engine now; a pending resolve must not load over it
        index = pos
        playsRemaining = CollectionMembership.normalizedRepeat(queue[pos].repeatCount)
        log("[playback] adopt jump index=${pos + 1}/${queue.size} song=$songId")
        publish()
        noteTransition(fromUid, TransitionCause.USER)
        return true
    }

    private fun nearestOccurrence(id: String, ref: Int): Int? {
        var best: Int? = null
        for (i in queue.indices) {
            if (!queue[i].matches(id)) continue
            val b = best
            if (b == null) {
                best = i
                continue
            }
            val di = kotlin.math.abs(i - ref)
            val db = kotlin.math.abs(b - ref)
            if (di < db || (di == db && i >= ref)) best = i
        }
        return best
    }

    // ---- advancing --------------------------------------------------------------------------

    /** DJ Mode's skip mix (P2-DJ-9); null until DJ is first bound. */
    @Volatile var djSkip: com.levi.pocketdj.playback.dj.DjSkipHooks? = null

    /**
     * ⏭ (UI, lock screen, remote). With DJ Mode on it MIXES into the next row (P2-DJ-9) over the Skip fade, or the 5 s sweep
     * when [fast] (remote controllers, widget, Auto, headset; a second in-app tap inside the mix also upgrades to it). Anything
     * DJ cannot mix is today's immediate advance.
     */
    fun skipNext(fast: Boolean = false) {
        if (!running) return
        if (redirected(TransportRedirect.SkipNext)) return
        if (refuseWhileBlind()) return
        fireUser(UserTransport.SKIP)
        var awayNoted = false
        when (djSkip?.skip(fast)) {
            com.levi.pocketdj.playback.dj.DjSkipResult.HANDLED -> return
            com.levi.pocketdj.playback.dj.DjSkipResult.FALLBACK_AWAY_NOTED -> awayNoted = true
            else -> Unit
        }
        if (!awayNoted) noteAdvanceAway()
        exitHoldIfNeeded()
        unplayableStreak = 0
        advanceToNext(AdvanceCause.USER)
    }

    /** ⏮: never below 0; at the top it restarts (or wraps to the last row with repeat ALL). */
    fun skipPrevious() {
        if (!running) return
        if (redirected(TransportRedirect.SkipPrevious)) return
        if (refuseWhileBlind()) return
        val earlier = previousPlayableIndex()
        // Black-artists-only: no earlier row may play and the sounding row now fails the switch - it is never restarted.
        if (earlier == null && queue.getOrNull(index) != null && !rowAllowedNow(index) && queue[index].blackOnlySkip) {
            notice = blackOnlyNotice()
            publish()
            return
        }
        val fromUid = currentUid()
        djSkip?.clearPending()
        noteUserTransport()
        fireUser(UserTransport.PREV)
        exitHoldIfNeeded()
        if (earlier != null) index = earlier
        // Smart Shuffle: the song the listener just went back from is their next-up pick - hold it there, or the per-track
        // re-plan files it away (it was just played, so it scores last).
        if (shuffleMode == ShuffleMode.SMART && fromUid != null && queue.getOrNull(index + 1)?.uid == fromUid) setUserNext(index + 1)
        publish()
        noteTransition(fromUid, TransitionCause.USER)
        startPlayCurrent()
    }

    /** The row a natural advance / the next start lands on (after a repeat-ALL wrap: 0); null = the run ends. */
    private fun nextStartIndex(): Int? =
        if (index + 1 < queue.size) index + 1 else if (effectiveRepeatMode == RepeatMode.ALL && queue.size > 1) 0 else null

    /**
     * Would the next row be allowed to start now? The album glide asks before it moves the deck in place: a row that
     * fails the verdict declines the glide, and the normal skip path plays past it (never a stranded pause).
     */
    fun nextRowMayStart(): Boolean {
        val n = nextStartIndex() ?: return true
        return mayStartRow(n)
    }

    /**
     * A black-only flag changed (a collection flag, or the session switch): re-apply the upcoming verdicts and
     * re-target the preload window. Called by the graph for collection flag edits, the same way the switch is.
     */
    fun blackOnlyChanged() {
        reapplyBlackOnlyUpcoming()
        reconcilePreload()
    }

    /**
     * The nearest earlier row Previous may step to: clean-only and black-only skip rows are never played, so the
     * walk goes PAST them (iOS drops them, so previous always reaches the real previous song). Null = none (restart).
     */
    private fun previousPlayableIndex(): Int? {
        var i = index
        for (step in 0 until queue.size) {
            i = if (i == 0) {
                if (effectiveRepeatMode == RepeatMode.ALL && queue.size > 1) queue.size - 1 else return null
            } else {
                i - 1
            }
            if (i == index) return null
            if (rowAllowedNow(i)) return i
        }
        return null
    }

    private fun advanceToNext(cause: AdvanceCause, noLoad: NoLoad? = null) {
        if (!running) return
        if (blackOnlyRun(sourceSetlistId) && blackOnlyBlind) {
            // Blind: no advance at all. The cursor stays; a natural end is remembered so ▶ moves past the finished row.
            refuseWhileBlind(ended = cause == AdvanceCause.NATURAL_END)
            return
        }
        djSkip?.clearPending() // any pending skip mix is superseded by this advance
        when (cause) {
            AdvanceCause.USER -> noteUserTransport()
            AdvanceCause.UNPLAYABLE_HERE -> Unit
            AdvanceCause.NATURAL_END, AdvanceCause.AUTO_SKIP, AdvanceCause.STALL_HOP -> {
                endStallEpisode("advance")
                // Halted: nothing advances by itself until the listener acts.
                if (pausedByCascade) return
                if (!autoAdvanceGate()) {
                    // Gate halt: the deck sits on a stale/ended row until ▶ (same flag as the cascade breaker).
                    pausedByCascade = true
                    publish()
                    return
                }
                if (engine != null && breaker.shouldHalt(trackAudibleSeconds)) {
                    haltCascade()
                    return
                }
            }
        }
        // Dead-air clock: an auto-advance is the between-tracks gap; a skip is listener-driven.
        meter?.transitionBegan(noLoad?.meterCause ?: if (cause == AdvanceCause.USER) "skip" else "advance")
        waitingForLive = false
        log("[playback] advance from=${queue.getOrNull(index)?.id ?: "?"} index=$index/${queue.size} cause=$cause")
        val fromId = queue.getOrNull(index)?.id
        val fromUid = currentUid()
        val dupNext = cause.isAuto && fromId != null && queue.getOrNull(index + 1)?.id == fromId
        index += 1
        if (index >= queue.size) {
            if (effectiveRepeatMode == RepeatMode.ALL && queue.isNotEmpty()) {
                index = 0
                // Reshuffle the whole queue on a shuffle wrap so the next pass differs;
                // canonicalOrder is untouched so shuffle-OFF still restores.
                // Sprinkled recs are never part of the source list: a new pass drops them whatever the mode is NOW (smart was
                // turned off mid-run -> the played ones must not replay).
                dropUnplayedSmartRecs(all = true)
                if (shuffleEnabled) {
                    reshuffleEntireQueue()
                }
                queueEdited()
                if (shuffleMode == ShuffleMode.SMART) hooks.emit { it.onShuffleWrapped() }
                noteTransition(fromUid, cause.toTransitionCause())
                if (noLoad != null) {
                    startWithoutLoad(noLoad)
                } else {
                    startPlayCurrent(fresh = true, inPlace = cause.isAuto && fromId != null && queue.getOrNull(0)?.id == fromId)
                }
                return
            }
            finishRun()
        } else {
            publish()
            noteTransition(fromUid, cause.toTransitionCause())
            if (noLoad != null) startWithoutLoad(noLoad) else startPlayCurrent(fresh = true, inPlace = dupNext)
        }
    }

    /** The start bookkeeping of a row whose audio is already on air (see [advanceWithoutLoad]); no engine load. */
    private fun startWithoutLoad(noLoad: NoLoad) {
        if (!mayStartRow(index)) {
            // The audio is already on air (the glide / DSP mix): blind holds; a flagged row cuts to the skip path.
            if (!refuseWhileBlind()) startPlayCurrent(fresh = true)
            return
        }
        spendCurrentUserNext()
        val item = queue.getOrNull(index) ?: return
        val at = index
        endNotedUid = null
        playJob?.cancel()
        playJob = null
        cancelHealthTimers()
        playsRemaining = CollectionMembership.normalizedRepeat(item.repeatCount)
        val gen = ++playGeneration
        resetTrackAudible()
        reconcileRipWindow()
        ensureHealthTicker()
        startedAnyRow = true
        lastLoadedId = item.id
        firstAudioPending = true
        startingUid = item.uid
        waitingForLive = false
        currentBackend = noLoad.backend
        meter?.trackStarting(noLoad.backend)
        beginStartWindow(item, gen)
        emitHistoryStart(item)
        log("[playback] track start song=${item.id} index=${at + 1}/${queue.size} backend=${noLoad.backend} noLoad=true")
        publish()
        fireTrackStarted(item, at, gen, noLoad.path, true)
        if (noLoad.rendering) handleFirstAudio("advance") else armStartStall(gen, item.id)
    }

    /** Past the end: tear down; a device-mode run that loaded nothing raises the one-shot banner. */
    private fun finishRun() {
        val nothingStarted = !startedAnyRow
        val device = modeProvider() == PlaybackMode.DEVICE
        val raisedBy = sourceSetlistId
        val allCleanSkipped = queue.isNotEmpty() && queue.all { it.cleanOnlySkip }
        val allBlackSkipped = queue.isNotEmpty() && queue.all { it.blackOnlySkip }
        val blackNotice = blackOnlyNotice()
        stopRun(SessionEndReason.FINISHED)
        if (nothingStarted) {
            // Device mode keeps its banner signal; cloud mode (every row unplayable / failed) gets a
            // notice the UI surfaces so a dead set never ends in silence with no feedback.
            if (device) deviceQueueUnplayable = true
            deviceUnplayableSourceId = raisedBy
            notice = when {
                allBlackSkipped -> blackNotice
                allCleanSkipped -> "No clean versions in this set"
                device -> "Nothing in this set is on this device"
                else -> "None of these tracks are playable on this device yet"
            }
            publish()
        }
    }

    private fun isRestartOfCurrent(destinationId: String): Boolean =
        running && queue.getOrNull(index)?.matches(destinationId) == true

    /** The listener moved away from the current track by their own action (never a natural end). */
    private fun noteAdvanceAway() {
        // iOS guard: a "Next" off a live HLS capture is never a skip.
        if (waitingForLive) return
        val cur = queue.getOrNull(index) ?: return
        val tracker = skipTracker
        if (tracker != null) {
            val e = engine
            val pos = if (e != null && e.hasLoadedItem) e.positionMs else null
            // Catalog length first (growing-file / stream-through rips report no engine duration).
            val dur = cur.lengthMs?.takeIf { it > 0 } ?: if (e != null && e.hasLoadedItem) e.durationMs else null
            PlayEventBus.emit(PlayAdvancedAway(cur.id, pos, dur))
            tracker.noteAdvanceAway(cur.id, pos, dur)
            return
        }
        val f = progressProvider() ?: return
        outcomes?.emit(cur.id, f < 0.5, f)
    }

    // ---- held / resume ----------------------------------------------------------------------

    /** Load a restored session WITHOUT audio (durable-session restore): first ▶ resumes it. */
    fun restoreHeld(
        items: List<QueueItem>,
        index: Int,
        sourceSetlistId: String?,
        context: PlayContext?,
        origin: Pair<String, String>?,
        repeatMode: RepeatMode,
        shuffle: Boolean,
        resumeAtMs: Long?,
        canonicalOrder: List<String>? = null,
        /** The persisted three-state mode; null = the legacy boolean [shuffle] (a plain shuffle). */
        shuffleMode: ShuffleMode? = null,
        sessionId: String? = null,
        /** The persisted optional session state (Mix Mode / FX Lock / DJ Mode): delivered HELD to [sessionExtras]. */
        extras: com.levi.pocketdj.playback.durable.SnapshotExtras? = null,
    ) {
        if (items.isEmpty() || running) return
        // iOS parity (SetlistPlayer restore): a `puzzle_` run tag is a ghost after relaunch - the game
        // engine does not survive, so strip the tag from the source id, context and rows.
        val ghost = sourceSetlistId?.startsWith(GHOST_RUN_PREFIX) == true ||
            context?.runTag?.startsWith(GHOST_RUN_PREFIX) == true
        val items = if (ghost) items.map { if (it.runTag != null) it.copy(runTag = null) else it } else items
        val sourceSetlistId = if (ghost) null else sourceSetlistId
        val context = if (ghost) context?.copy(runTag = null, contextId = null) else context
        this.sessionId = sessionId ?: ("pses_" + java.util.UUID.randomUUID().toString().uppercase())
        queue.clear()
        substitutedUids.clear()
        queue.addAll(items)
        this.index = index.coerceIn(0, items.lastIndex)
        this.sourceSetlistId = sourceSetlistId
        capturedContext = context
        capturedOrigin = origin
        this.repeatMode = repeatMode
        this.shuffleMode = (shuffleMode ?: ShuffleMode.of(shuffle)).let {
            // Smart needs a non-Pocket-Wheel run; a stale smart snapshot of one restores as a plain shuffle.
            if (it == ShuffleMode.SMART && repeatForcedOff(sourceSetlistId)) ShuffleMode.SHUFFLE else it
        }
        val shuffle = this.shuffleMode.isOn
        this.canonicalOrder = if (shuffle) (canonicalOrder ?: items.map { it.uid }) else null
        startedAnyRow = false
        lastLoadedId = null
        running = true
        held = true
        heldByRemote = false
        heldIsCuedStart = false
        pendingResumeMs = resumeAtMs
        endNotedUid = null
        memberIds = null
        val g = bumpQueueGeneration()
        publish()
        val sid = this.sessionId
        if (sid != null) {
            val src = SourceRef(capturedContext?.source ?: PlayContext.SOURCE_SETLIST, sourceSetlistId, capturedContext?.contextName)
            hooks.emit { it.onSessionStarted(sid, src) }
        }
        announceQueue(g)
        reconcilePreload()
        scheduleRipWindowReconcile()
        // HELD: features receive their stored state but arm nothing until the first play (onResumedFromHold).
        if (extras != null) sessionExtras.restoreHeld(extras) { log(it) }
        log("[session] held restore id=${this.sessionId} rows=${queue.size} index=${this.index}")
        hooks.emit { it.onHeld() }
        onHeldRestored()
    }

    /**
     * Audio is sounding outside any run (album queue, browse single, AM, stream): fold it into a
     * one-row run resumed at [positionMs] so queue inserts land AFTER it instead of replacing it.
     * No-op when a run already exists.
     */
    fun adoptForeign(current: QueueItem, positionMs: Long, context: PlayContext?) {
        if (running) return
        restoreHeld(
            items = listOf(current),
            index = 0,
            sourceSetlistId = null,
            context = context,
            origin = null,
            repeatMode = repeatMode,
            shuffle = false,
            resumeAtMs = positionMs,
        )
        resumeFromHold()
    }

    /** First explicit ▶ on a held deck: start the current row, mid-song when a position was saved. */
    fun resumeFromHold() {
        if (!running || !held) return
        if (redirected(TransportRedirect.SetPlaying(true))) return
        if (refuseWhileBlind()) return
        val at = pendingResumeMs
        val cuedStart = heldByRemote && heldIsCuedStart
        val ended = endedHeld
        lastResumeOffsetMs = at
        noteUserTransport()
        fireUser(UserTransport.PLAY)
        leaveHold()
        redecidePending()
        playsRemaining = CollectionMembership.normalizedRepeat(queue.getOrNull(index)?.repeatCount)
        publish()
        // The held row had already ENDED (a blind natural end): ▶ moves past it, never replays it.
        if (ended) { advanceToNext(AdvanceCause.USER); return }
        startPlayCurrent(fresh = cuedStart, resumeAtMs = at, cued = cuedStart)
    }

    /** Start the current row from the top (cascade-halted deck, idle ▶). */
    fun startCurrent(): Boolean {
        if (!running || index >= queue.size) return false
        if (redirected(TransportRedirect.LocalStart)) return true // a Backseat controller never sounds
        if (refuseWhileBlind()) return true
        // Q21 (BEFORE noteUserTransport, which clears the cascade halt): ▶ while this very row's start is still
        // in flight must not load (and POST /rip) a second time.
        if (!held && !pausedByCascade && firstAudioPending && startingUid == queue[index].uid) {
            log("[playback] play during start - not reloading song=${queue[index].id}")
            noteUserTransport()
            discriminator.noteListenerIntent(true)
            return true
        }
        noteUserTransport()
        fireUser(UserTransport.PLAY)
        discriminator.noteListenerIntent(true)
        leaveHold(clearOffset = false)
        publish()
        startPlayCurrent()
        return true
    }

    /**
     * Black-only while blind (catalog or credit list not loaded): nothing unverified starts. The run is held at its
     * current row (a sounding start is silenced) and the not-loaded notice says why. The readiness flip re-applies the
     * verdict and a later ▶ plays the verified rows. True = refused.
     */
    private fun refuseWhileBlind(ended: Boolean = false): Boolean {
        if (!running || !blackOnlyRun(sourceSetlistId) || !blackOnlyBlind) return false
        meter?.transitionAbandoned("black-only-blind") // unconditional: a dead-air transition opened by the advance must close
        if (!held) {
            cancelStartAndSilence("black-only-blind")
            held = true
            heldByRemote = false
            heldIsCuedStart = false
            pendingResumeMs = null
            endedHeld = ended // a fresh hold carries exactly this refusal's ended-ness (F1: never a stale flag)
            hooks.emit { it.onHeld() }
        } else {
            if (ended) endedHeld = true
            scope.launch { runCatching { port.pause() } }
        }
        // A held run has no window: the engine's slot 1 goes too, so it cannot roll onto a row the gate refused.
        preloader.noteCleared()
        scope.launch { runCatching { port.preloadNext(null) } }
        notice = BLACK_ONLY_NOT_LOADED_NOTICE
        publish()
        return true
    }

    /** Leave the held state (if held) and announce it; the held offset is spent. */
    private fun leaveHold(clearOffset: Boolean = true) {
        if (!held) return
        endedHeld = false
        held = false
        heldByRemote = false
        heldIsCuedStart = false
        if (clearOffset) pendingResumeMs = null
        sessionExtras.clearHeld()
        hooks.emit { it.onResumedFromHold() }
    }

    private fun exitHoldIfNeeded() = leaveHold()

    // ---- repeat & shuffle -------------------------------------------------------------------

    fun cycleRepeatMode() = setRepeatMode(effectiveRepeatMode.next)

    /** No-op when unchanged. Safe while idle: the mode simply rides the next run. */
    fun setRepeatMode(mode: RepeatMode) {
        // A pocket run's repeat is off by contract: the listener's sticky mode rides through the run untouched
        // (never written), and the surfaces keep showing OFF.
        if (isRepeatForcedOff) {
            log("[session] setRepeatMode($mode) ignored: repeat forced off")
            return
        }
        if (mode == repeatMode) return
        fireUser(UserTransport.EDIT)
        repeatMode = mode
        onRepeatModeChanged(mode)
        publish()
        reconcilePreload()
    }

    fun toggleShuffle() = setShuffle(!shuffleEnabled)

    /** The live shuffle mode right now. */
    val liveShuffleMode: ShuffleMode get() = shuffleMode

    /**
     * Whether SMART shuffle can be chosen right now: a running set that is not a Pocket Wheel run (a run is exactly N
     * derived songs - plain shuffle only, like repeat).
     */
    val smartShuffleAvailable: Boolean get() = running && !isRepeatForcedOff

    /** The Now Playing / Auto / media-button shuffle control: off -> shuffle -> smart -> off. */
    fun cycleShuffleMode() = setShuffleMode(shuffleMode.next(smartShuffleAvailable))

    /**
     * The BOOLEAN shuffle surfaces (lock screen, widget, voice, Remote mirror). ON means the sticky mode (smart only when
     * available and [smartOK]); OFF restores the pre-shuffle order. A Remote mirror passes `smartOK = false`.
     */
    fun setShuffle(on: Boolean, smartOK: Boolean = true) {
        if (on == shuffleEnabled) return
        var m = ShuffleMode.OFF
        if (on) {
            m = if (smartOK) stickyShuffleMode() else ShuffleMode.SHUFFLE
            if (m == ShuffleMode.OFF) m = ShuffleMode.SHUFFLE
        }
        setShuffleMode(m)
    }

    /**
     * Set the live shuffle mode. SHUFFLE permutes the upcoming tail (remembering the pre-shuffle order the first
     * time); SMART does that instantly, then the planner plans the tail (spacing / flow / freshness / session / recs) off-main;
     * OFF restores the captured order and drops any not-yet-played recommendation. Never touches `queue[index]` or the head.
     */
    fun setShuffleMode(requested: ShuffleMode) {
        var mode = requested
        if (mode == ShuffleMode.SMART && !smartShuffleAvailable) mode = ShuffleMode.SHUFFLE
        if (mode == shuffleMode) return
        val was = shuffleMode
        shuffleMode = mode
        when (mode) {
            ShuffleMode.OFF -> {
                dropUnplayedSmartRecs()
                restoreUpcomingOrder()
            }
            ShuffleMode.SHUFFLE -> {
                dropUnplayedSmartRecs()
                if (was == ShuffleMode.OFF) {
                    if (canonicalOrder == null) canonicalOrder = queue.map { it.uid }
                    shuffleUpcomingTail()
                }
            }
            ShuffleMode.SMART -> {
                if (was == ShuffleMode.OFF) {
                    if (canonicalOrder == null) canonicalOrder = queue.map { it.uid }
                    shuffleUpcomingTail()
                }
            }
        }
        setUserNext(null, keepingCurrentPick = true) // the pick may have been shuffled away from next
        onShuffleModeChosen(mode)
        userQueueEdited()
        hooks.emit { it.onShuffleModeChanged(mode) }
    }

    /** Drop the sprinkled recommendations that have not played (`all`: every one, the wrap case). */
    private fun dropUnplayedSmartRecs(all: Boolean = false) {
        if (!running) return
        if (all) {
            if (queue.none { it.smartRec }) return
            val cur = queue.getOrNull(index)?.uid
            queue.removeAll { it.smartRec && it.uid != cur }
            index = if (cur == null) 0 else queue.indexOfFirst { it.uid == cur }.coerceAtLeast(0)
            return
        }
        val from = index + 1
        if (from >= queue.size || queue.subList(from, queue.size).none { it.smartRec }) return
        val tail = queue.subList(from, queue.size).filterNot { it.smartRec }
        replaceTail(tail)
    }

    /** The listener accepted the sprinkled rec [uid] into its origin: it becomes an ordinary row. */
    fun acceptSmartRec(uid: String): Boolean {
        val i = (index + 1 until queue.size).firstOrNull { queue[it].uid == uid && queue[it].smartRec } ?: return false
        queue[i] = queue[i].copy(smartRec = false)
        queueEdited()
        return true
    }

    private fun shuffleUpcomingTail() {
        if (!running || index + 1 >= queue.size) return
        val tail = queue.subList(index + 1, queue.size).toMutableList()
        tail.shuffle(random)
        replaceTail(tail)
    }

    private fun restoreUpcomingOrder() {
        val canon = canonicalOrder ?: return
        if (!running || index + 1 >= queue.size) return
        val rank = HashMap<String, Int>(canon.size)
        canon.forEachIndexed { i, uid -> rank.putIfAbsent(uid, i) }
        val tail = queue.subList(index + 1, queue.size).toMutableList()
        // sortedBy is stable: later-added rows (no rank) keep arrival order at the end.
        replaceTail(tail.sortedBy { rank[it.uid] ?: Int.MAX_VALUE })
    }

    private fun reshuffleEntireQueue() {
        if (queue.size > 1) queue.shuffle(random)
    }

    private fun replaceTail(tail: List<QueueItem>) {
        while (queue.size > index + 1) queue.removeAt(queue.size - 1)
        queue.addAll(tail)
    }

    // ---- live queue edits (ONLY queue[index+1...]) -------------------------------------------

    /** The uid of the upcoming row at 0-based OFFSET (0 = right after the current): position -> identity. */
    fun upcomingUid(atOffset: Int): String? {
        if (!running || atOffset < 0) return null
        return queue.getOrNull(index + 1 + atOffset)?.uid
    }

    /**
     * Mark the listener's NEXT-UP pick at [pos] (must be `index + 1`; null = none) and clear the mark everywhere
     * else: only the next slot is ever held. [keepingCurrentPick]: an edit elsewhere keeps the existing pick if it is
     * STILL next. Returns the uid of a NEWLY placed pick (null when none / kept) so the caller can announce it.
     */
    private fun setUserNext(pos: Int?, keepingCurrentPick: Boolean = false): String? {
        if (!running) return null
        val keep = keepingCurrentPick && queue.getOrNull(index + 1)?.djUserNext == true
        val target = if (keep) index + 1 else if (pos != null && pos == index + 1) pos else null
        for (i in index + 1 until queue.size) {
            val want = i == target
            if (queue[i].djUserNext != want) queue[i] = queue[i].copy(djUserNext = want)
        }
        return if (!keep && target != null) queue.getOrNull(target)?.uid else null
    }

    /** The listener's next-up pick is PLAYING now: its hold is spent at EVERY start. */
    private fun spendCurrentUserNext() {
        val cur = queue.getOrNull(index) ?: return
        if (running && cur.djUserNext) queue[index] = cur.copy(djUserNext = false)
    }

    /** A queue edit landed [uid] at `index + 1`: tell the listeners (DJ sets the pick). Call AFTER the edit is published. */
    private fun announceLandedNext(uid: String?) {
        if (uid == null) return
        log("[session] row landed next uid=$uid")
        hooks.emit { it.onRowLandedNext(uid) }
    }

    /**
     * Reorder within the tail (SwiftUI `.onMove` shape; offsets relative to the tail, 0 = right
     * after the current). Stale offsets are dropped and [toOffset] is CLAMPED to the live tail.
     * Moved run rows are PINNED (a re-plan never moves them again); a row dragged to the top is the next-up pick.
     */
    fun moveUpcoming(fromOffsets: Collection<Int>, toOffset: Int) {
        if (!running || index + 1 >= queue.size) return
        val tail = queue.subList(index + 1, queue.size).toMutableList()
        val src = fromOffsets.filter { it in tail.indices }.toSortedSet().toList()
        if (src.isEmpty()) return
        val dest = toOffset.coerceIn(0, tail.size)
        val remaining = tail.filterIndexed { i, _ -> i !in src }
        val insertAt = (dest - src.count { it < dest }).coerceIn(0, remaining.size)
        // A drop that changes nothing (same-position drag) is not an edit: no pins, no pick.
        if (remaining.toMutableList().also { r -> r.addAll(insertAt, src.map { tail[it] }) }.map { it.uid } == tail.map { it.uid }) return
        val moved = src.map { tail[it].pinnedCopy() }
        val out = remaining.toMutableList().also { it.addAll(insertAt, moved) }
        replaceTail(out)
        val toTop = dest == 0
        val landed = setUserNext(if (toTop) index + 1 else null, keepingCurrentPick = !toTop)
        userQueueEdited()
        announceLandedNext(landed)
    }

    /** Remove tail rows by IDENTITY (a stale position would delete whatever shifted into the slot). */
    fun removeUpcoming(uids: Set<String>) {
        if (!running || index + 1 >= queue.size || uids.isEmpty()) return
        val tail = queue.subList(index + 1, queue.size).filter { it.uid !in uids }
        if (tail.size == queue.size - index - 1) return
        replaceTail(tail)
        setUserNext(null, keepingCurrentPick = true) // the row that slid into next wasn't chosen
        userQueueEdited()
    }

    /** Append to the end of the running queue. No-op when idle (resurrecting is a fresh [play]). */
    fun appendToQueue(items: List<QueueItem>) {
        if (!running || items.isEmpty()) return
        queue.addAll(stampInsert(items.map { it.pinnedCopy() }))
        userQueueEdited()
    }

    /**
     * Game seam: append rows stamped with [runTag]; the tag rides into each row's
     * [PlayContext.runTag]. No-op when idle.
     */
    fun appendRows(items: List<QueueItem>, runTag: String) =
        appendToQueue(items.map { it.copy(runTag = runTag) })

    /**
     * A run's top-up rows (pocket runs, game runs): edition-stamped EXACTLY like the rows [play] stamped (clean-only
     * AND prefer-explicit), tagged [runTag], then appended. They are planner material, not the listener's edit:
     * not pinned, no EDIT intent. No-op when idle.
     */
    fun appendRunRows(items: List<QueueItem>, runTag: String? = null) {
        if (!running || items.isEmpty()) return
        val tagged = if (runTag == null) items else items.map { it.copy(runTag = runTag) }
        queue.addAll(stamp(tagged, sourceSetlistId))
        queueEdited()
    }

    /** "Add next": right AFTER the current one. */
    fun insertNextInQueue(items: List<QueueItem>) {
        if (!running || items.isEmpty()) return
        queue.addAll(minOf(index + 1, queue.size), stampInsert(items.map { it.pinnedCopy() }))
        val landed = setUserNext(index + 1) // Play Next: the first of them is the pick
        userQueueEdited()
        announceLandedNext(landed)
    }

    /** Before an upcoming row by identity; an unknown/played anchor falls back to append. */
    fun insertInQueue(items: List<QueueItem>, beforeUid: String) {
        if (!running || items.isEmpty()) return
        val pos = (index + 1 until queue.size).firstOrNull { queue[it].uid == beforeUid }
        if (pos == null) {
            appendToQueue(items)
            return
        }
        queue.addAll(pos, stampInsert(items.map { it.pinnedCopy() }))
        // Dropped into the next-up slot -> the listener's pick; mid-queue -> planner material.
        val landed = setUserNext(if (pos == index + 1) pos else null, keepingCurrentPick = pos != index + 1)
        userQueueEdited()
        announceLandedNext(landed)
    }

    /**
     * Jukebox "Surprise Slot": a random slot in the tail; [slot] is injectable for tests. With DJ Mode on, the
     * listener's held next-up pick keeps its place: the random row never lands ahead of it.
     */
    fun insertRandomInQueue(
        items: List<QueueItem>,
        slot: (IntRange) -> Int = { random.nextInt(it.first, it.last + 1) },
    ) {
        if (!running || items.isEmpty()) return
        val pickHeld = djModeEnabled() && queue.getOrNull(index + 1)?.djUserNext == true
        val lo = minOf(index + if (pickHeld) 2 else 1, queue.size)
        val at = slot(lo..queue.size).coerceIn(lo, queue.size)
        queue.addAll(at, stampInsert(items.map { it.pinnedCopy() }))
        // A request that lands NEXT is held there; a mid-queue one the DJ may re-order.
        val landed = setUserNext(if (at == index + 1) at else null, keepingCurrentPick = at != index + 1)
        userQueueEdited()
        announceLandedNext(landed)
    }

    /** "Play next". Unknown/played uids are ignored. */
    fun moveUpcomingNext(uid: String) {
        val pos = upcomingPos(uid) ?: return
        queue.add(index + 1, queue.removeAt(pos).pinnedCopy())
        val landed = setUserNext(index + 1) // "Play next": the listener's pick
        userQueueEdited()
        announceLandedNext(landed)
    }

    /** "Move to end". */
    fun moveUpcomingToEnd(uid: String) {
        val pos = upcomingPos(uid) ?: return
        queue.add(queue.removeAt(pos).pinnedCopy())
        setUserNext(null, keepingCurrentPick = true) // sent to the end: planner material
        userQueueEdited()
    }

    private fun upcomingPos(uid: String): Int? {
        if (!running || index + 1 >= queue.size) return null
        return (index + 1 until queue.size).firstOrNull { queue[it].uid == uid }
    }

    // ---- P2-PB-3: pocket-run re-plan -------------------------------------------------------------------------------

    /** Remaining seconds of the current track, or null when unknown (then `index + 1` is not replaceable). */
    private fun currentRunwaySeconds(): Double? {
        val cur = queue.getOrNull(index) ?: return null
        val e = engine?.takeIf { it.hasLoadedItem }
        val dur = e?.durationMs ?: cur.lengthMs ?: return null
        val pos = e?.positionMs ?: pendingResumeMs ?: 0L
        return (dur - pos) / 1000.0
    }

    /** May the row at absolute position [i] be replaced RIGHT NOW? (iOS `isReplaceablePosition`.) */
    private fun isReplaceablePosition(i: Int): Boolean {
        if (!running || i <= index || i >= queue.size) return false // never the playing / played rows
        val plan = queue[i].plan ?: return false // manual rows are the listener's
        if (plan.pinned) return false // moved rows too
        if (i == index + 1) {
            val remaining = currentRunwaySeconds() ?: return false
            if (remaining < REPLACE_NEXT_MIN_RUNWAY_SECONDS) return false
        }
        return true
    }

    private fun ripInFlight(it: QueueItem): Boolean = it.id in ripWindow.requested || it.resolveId in ripWindow.requested

    /** A playback rip for [item] is in flight (moving it out of the rip window would cancel the capture). DJ planner seam. */
    fun isRipInFlight(item: QueueItem): Boolean = ripInFlight(item)

    /** Seconds of the CURRENT row left, null when unknown. DJ planner seam (the next row's 30 s runway rule). */
    fun runwaySecondsOrNull(): Double? = currentRunwaySeconds()

    /**
     * DJ Mode's ONE re-order (iOS `applyDJOrder`): the window `[lo, lo + expected.size)` is rewritten as [order]
     * (uids) - only if it still holds exactly [expected] in that order (uid-verified, no duplicate uid) and every
     * [fixed] slot keeps its row. A row placed LATER than before counts one deferral (aging) when [countDeferrals].
     * One queue mutation; returns its queue generation (the planner ignores its own), or null when refused.
     */
    fun applyDjOrder(lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>, countDeferrals: Boolean = true): Long? =
        applyUpcomingOrder(lo, expected, order, fixed, countDeferrals = countDeferrals)

    /**
     * The shared uid-verified window re-order (DJ Mode and Smart Shuffle). [inserted] rows (smart recs, keyed by uid) may
     * appear in [order]; [dropped] uids (rejected recs) may be absent from it. Every other uid of the window appears
     * exactly once, and [fixed] rows keep their slot. One queue mutation; returns its queue generation, or null when refused.
     */
    fun applyUpcomingOrder(
        lo: Int,
        expected: List<String>,
        order: List<String>,
        fixed: List<Boolean>,
        inserted: Map<String, QueueItem> = emptyMap(),
        dropped: Set<String> = emptySet(),
        countDeferrals: Boolean = false,
    ): Long? {
        val hi = lo + expected.size
        if (!running || lo <= index || hi > queue.size || fixed.size != expected.size) return null
        if (expected.toSet().size != expected.size || order.toSet().size != order.size) return null
        for (k in expected.indices) if (queue[lo + k].uid != expected[k]) return null
        val kept = expected.toSet() - dropped
        if (order.toSet() - inserted.keys != kept || order.size != kept.size + inserted.size) return null
        for (k in expected.indices) if (fixed[k] && (k >= order.size || order[k] != expected[k])) return null
        val oldSlot = HashMap<String, Int>().also { m -> expected.forEachIndexed { k, u -> m[u] = k } }
        val byUid = HashMap<String, QueueItem>().also { m -> for (k in lo until hi) m[queue[k].uid] = queue[k] }
        val rows = order.mapIndexed { k, uid ->
            val row = byUid[uid] ?: inserted[uid] ?: return null
            if (countDeferrals && k > (oldSlot[uid] ?: k)) row.copy(djDeferrals = row.djDeferrals + 1) else row
        }
        for (k in hi - 1 downTo lo) queue.removeAt(k)
        queue.addAll(lo, rows)
        queueEdited()
        return queueGeneration
    }

    /** The upcoming rows of run [runId] a re-plan may touch NOW (re-checked again at apply time). */
    fun replaceableUpcomingRows(runId: String): List<ReplaceableRow> {
        if (!running || index + 1 >= queue.size) return emptyList()
        return (index + 1 until queue.size).mapNotNull { i ->
            val plan = queue[i].plan
            if (plan == null || plan.runId != runId || !isReplaceablePosition(i)) return@mapNotNull null
            ReplaceableRow(
                uid = queue[i].uid,
                songId = queue[i].id,
                slot = plan.slot,
                collectionId = plan.collectionId,
                requiresInstant = ripInFlight(queue[i]),
                prevSongId = queue[i - 1].id,
                nextSongId = queue.getOrNull(i + 1)?.id,
            )
        }
    }

    /**
     * Swap / drop upcoming rows by IDENTITY (uid; stale uids are ignored). The protection rules are evaluated HERE,
     * at apply time, because the queue may have advanced since the re-plan was computed: the playing row is never
     * touched, the next row only with >= 30 s of runway, manual (`plan == null`) and moved (`pinned`) rows never, and
     * a row whose rip is in flight only by a replacement that starts instantly (an in-flight capture is never traded
     * for another). A replacement takes the replaced row's `canonicalOrder` slot, so shuffle-off ordering stays
     * coherent; touching the prefetch window re-arms the preloader. Returns how many rows changed.
     */
    fun replaceUpcoming(replacements: Map<String, QueueItem>, removing: Set<String>): Int {
        if (!running || index + 1 >= queue.size || (replacements.isEmpty() && removing.isEmpty())) return 0
        val taken = HashSet<String>(queue.size * 2)
        queue.forEach { taken.add(it.uid) }
        var changed = 0
        var touchedWindow = false
        val dropped = ArrayList<Int>()
        var canon = canonicalOrder
        for (i in index + 1 until queue.size) {
            val row = queue[i]
            val raw = replacements[row.uid]
            if (raw != null) {
                if (!isReplaceablePosition(i)) continue
                // The same edition policy every queued row gets at play() (clean-only / prefer-explicit).
                var rep = stamp(listOf(raw), sourceSetlistId).firstOrNull() ?: raw
                if (ripInFlight(row) && !(rowOnDevice(rep) || rowStartsInstantly(rep))) continue
                // uids must stay unique: a replacement reusing a live uid becomes a fresh instance.
                if (rep.uid != row.uid && !taken.add(rep.uid)) rep = rep.freshInstance().also { taken.add(it.uid) }
                queue[i] = rep
                if (canon != null && rep.uid != row.uid) canon = canon.map { if (it == row.uid) rep.uid else it }
                changed++
                if (NextRowPreloader.inWindow(index, i)) touchedWindow = true
            } else if (row.uid in removing) {
                if (!isReplaceablePosition(i)) continue
                dropped.add(i)
                changed++
                if (NextRowPreloader.inWindow(index, i)) touchedWindow = true
            }
        }
        if (changed == 0) return 0
        for (i in dropped.asReversed()) queue.removeAt(i)
        canonicalOrder = canon
        if (touchedWindow) {
            // queueEdited() -> reconcilePreload() empties a stale slot 1 on the ENGINE and re-resolves the new next row.
            log("[session] replaceUpcoming touched prefetch window - re-arming preload")
        }
        setUserNext(null, keepingCurrentPick = true)
        queueEdited() // publishes, bumps queueGeneration (-> persisted) and re-arms preload + rip window
        return changed
    }

    /**
     * Replace the first [count] upcoming rows with [items] in ONE queue mutation (rows after them are kept): a
     * Remote speaker re-syncs the session's window without truncating the rest of a long local set.
     */
    fun replaceUpcomingSegment(count: Int, items: List<QueueItem>) {
        if (!running) return
        val lo = minOf(index + 1, queue.size)
        val hi = minOf(queue.size, lo + maxOf(0, count))
        val stamped = stampInsert(items)
        for (k in hi - 1 downTo lo) queue.removeAt(k)
        queue.addAll(lo, stamped)
        setUserNext(null, keepingCurrentPick = true)
        queueEdited()
    }

    /** External driver: insert [items] before the upcoming row [beforeUid] (null / unknown = append). Not the listener's edit. */
    fun insertUpcoming(items: List<QueueItem>, beforeUid: String?) {
        if (!running || items.isEmpty()) return
        applyingExternal {
            if (beforeUid == null) appendToQueue(items) else insertInQueue(items, beforeUid)
        }
    }

    /** While HELD, move the resume point (an external driver seeking a paused / held speaker). */
    fun setHeldResumePosition(ms: Long) {
        if (!held) return
        pendingResumeMs = ms.takeIf { it > 0 }
    }

    /** Cancel any start in flight and silence the engine (no notice, no cascade flag). */
    private fun cancelStartAndSilence(reason: String) {
        playJob?.cancel()
        playJob = null
        playGeneration++ // a resolve still in flight must not start audio now
        cancelHealthTimers()
        endStartWindow(reason)
        if (firstAudioPending) meter?.transitionAbandoned(reason)
        firstAudioPending = false
        waitingForLive = false
        scope.launch { runCatching { port.pause() } }
        discriminator.noteListenerIntent(false)
    }

    /**
     * A Remote session made this device a CONTROLLER: go silent and STAY silent. A start in flight is cancelled (a
     * plain pause raced it: the pause was a no-op while nothing sounded yet, then the start landed audibly), the
     * engine is paused, and the deck parks HELD at its position - so every later ▶ goes through [resumeFromHold] /
     * [transportGate], i.e. to the session. Idempotent.
     */
    fun silenceForController() {
        if (!running) return
        val sounding = engine?.isPlaying == true
        if (held && !isStartPending && !sounding) return
        val pos = if (held) (pendingResumeMs ?: 0L) else engine?.takeIf { it.hasLoadedItem }?.positionMs ?: 0L
        cancelStartAndSilence("remote-controller")
        val wasHeld = held
        held = true
        heldByRemote = true
        if (!wasHeld) heldIsCuedStart = false
        pendingResumeMs = pos.takeIf { it > 0 }
        publish()
        reconcilePreload()
        if (!wasHeld) hooks.emit { it.onHeld() }
    }

    /** Up Next "Play now": step the cursor onto EXACTLY this row (uid, not song id). */
    fun jumpToUpcoming(uid: String, atMs: Long? = null) {
        val pos = upcomingPos(uid) ?: return
        if (redirected(TransportRedirect.Jump(uid))) return
        if (refuseWhileBlind()) return
        // Black-artists-only: an upcoming row the switch now fails is refused, and the current row keeps playing.
        if (!rowAllowedNow(pos) && queue[pos].blackOnlySkip) {
            notice = blackOnlyNotice()
            publish()
            return
        }
        val fromUid = currentUid()
        if (!isRestartOfCurrent(queue[pos].id)) noteAdvanceAway()
        noteUserTransport()
        fireUser(UserTransport.JUMP)
        exitHoldIfNeeded()
        index = pos
        publish()
        noteTransition(fromUid, TransitionCause.USER)
        // The start cue travels WITH the jump: a seek after it would land on the old backend.
        val cue = atMs?.takeIf { it > 0 }
        startPlayCurrent(fresh = true, resumeAtMs = cue, cued = cue != null)
    }

    /**
     * "PLAY NOW" of a (fresh) item: splice it right after the current row and step onto it, so the
     * interrupted track stays in the played region and the tail is untouched. A duplicate uid is
     * refreshed - the uid-keyed edits rely on uniqueness.
     */
    fun playNow(item: QueueItem) {
        if (!running) return
        if (redirected(TransportRedirect.PlayNow(item))) return
        if (refuseWhileBlind()) return
        val fresh = if (queue.any { it.uid == item.uid }) item.freshInstance() else item
        val stamped = stampInsert(listOf(fresh)).single()
        if (stamped.skipped) {
            notice = if (stamped.blackOnlySkip) blackOnlyNotice() else "Explicit - skipped in this clean-only set"
            publish()
            return
        }
        val fromUid = currentUid()
        if (!isRestartOfCurrent(item.id)) noteAdvanceAway()
        noteUserTransport()
        fireUser(UserTransport.JUMP)
        exitHoldIfNeeded()
        val at = minOf(index + 1, queue.size)
        queue.add(at, stamped)
        index = at
        queueEdited()
        noteTransition(fromUid, TransitionCause.USER)
        startPlayCurrent()
    }

    /** "Rewind to here": the needle lands on a played row; rows between return to the tail. */
    fun jumpToPlayed(uid: String) {
        if (!running || index <= 0) return
        val pos = (0 until minOf(index, queue.size)).firstOrNull { queue[it].uid == uid } ?: return
        if (redirected(TransportRedirect.Jump(uid))) return
        if (refuseWhileBlind()) return
        // Black-artists-only: a played row that now fails the switch is refused, not replayed.
        if (!rowAllowedNow(pos)) {
            notice = blackOnlyNotice()
            publish()
            return
        }
        val fromUid = currentUid()
        if (!isRestartOfCurrent(queue[pos].id)) noteAdvanceAway()
        noteUserTransport()
        fireUser(UserTransport.JUMP)
        exitHoldIfNeeded()
        index = pos
        publish()
        noteTransition(fromUid, TransitionCause.USER)
        startPlayCurrent()
    }

    // ---- arbitrary stream (jukebox Tune-In) ---------------------------------------------------

    /**
     * Play an arbitrary stream at [seekMs]. A HELD (restored, unstarted) queue is left exactly as
     * it is; a running set is replaced (the audio engine is taken over, so its cursor must not
     * linger and advance on the stream's end).
     */
    suspend fun playUrl(title: String, artist: String?, url: String, seekMs: Long = 0) {
        if (running && !held) {
            playJob?.cancel()
            endRun(SessionEndReason.REPLACED)
        } else if (running) {
            playJob?.cancel()
            playGeneration++ // a held deck has no job; the bump just retires any straggler
        }
        lastLoadedId = null
        log("[playback] play url title=$title seek=${seekMs}ms")
        port.loadUrl(UrlRequest(title, artist, url, seekMs))
    }

    // ---- PB-3: start window, stall hop, watchdogs ----------------------------------------------------

    /**
     * Open the start window for generation [gen]: a runway (wake lock) held until the track actually renders,
     * capped at [PlaybackRunway.CAP_MS]. `isStartPending` is true for its whole life.
     */
    private fun beginStartWindow(item: QueueItem, gen: Long) {
        endStartWindow("superseded")
        val runway = PlaybackRunway("pocketdj-start-${item.id}", runwayLock, clockMs)
        startWindow = StartWindow(gen, item.id, runway, clockMs())
        startCapJob = scope.launch {
            kotlinx.coroutines.delay(PlaybackRunway.CAP_MS)
            if (startWindow?.gen == gen) endStartWindow("cap")
        }
    }

    private fun endStartWindow(reason: String) {
        val w = startWindow ?: return
        startWindow = null
        startCapJob?.cancel()
        startCapJob = null
        w.runway.end(reason)
    }

    private fun cancelHealthTimers() {
        startWatchdog.cancel()
        stallTimer.cancel()
        liveBackstop.cancel()
    }

    /**
     * The engine produced the row's FIRST audio (Media3 isPlaying with READY). Closes the dead-air transition,
     * the start window and the watchdogs. Idempotent per start; ignores a stale row's audio via [songId].
     */
    fun onFirstAudio(songId: String? = null, source: String = "player") {
        if (!running || held) return
        if (songId != null && queue.getOrNull(index)?.matches(songId) != true) return
        handleFirstAudio(source)
    }

    private fun handleFirstAudio(source: String) {
        // Steady-state audio of the current row also ends the episode (a mid-song rebuffer or a hop with no
        // start window must not leave earlier rows ineligible as hop targets for the rest of the session).
        endStallEpisode("first-audio")
        if (!firstAudioPending && startWindow == null) return
        firstAudioPending = false
        queue.getOrNull(index)?.let { cur -> hooks.emit { it.onFirstAudio(cur, source) } }
        meter?.firstAudio(currentBackend, clockMs())
        startWatchdog.cancel()
        stallTimer.cancel()
        startWindow?.let { log("[playback] start-ok song=${it.songId} after=${clockMs() - it.beganMs}ms") }
        endStartWindow("firstAudio.$source")
        reconcilePreload() // the current row is READY: now resolve + pre-add the next one
    }

    // ---- PB-10: preload window ------------------------------------------------------------------------

    private fun resetPreload() {
        preloadToken++
        preloadJob?.cancel()
        preloadJob = null
        preloader.noteCleared()
    }

    private fun preloadArmed(): Boolean =
        preloader.enabled && running && !held && !pausedByCascade && !waitingForLive && !firstAudioPending

    /**
     * Make engine window slot 1 hold exactly the row that plays next by natural end (or nothing).
     * A stale slot is emptied immediately (same dispatcher turn when the scope dispatches inline);
     * resolution of the new next row then runs under [preloadToken] + [playGeneration] guards.
     */
    fun reconcilePreload() {
        val token = ++preloadToken
        preloadJob?.cancel()
        preloadJob = null
        val armed = preloadArmed()
        if (!armed && preloader.slot == null) return
        val rawTarget = if (armed) {
            preloader.target(queue, index, effectiveRepeatMode, shuffleEnabled, playsRemaining, true, ::rowMayPreload)
        } else {
            null
        }
        if (rawTarget == null && preloader.slot == null) return
        val gen = playGeneration
        // P2-ALB-4: the next row of an in-order album run is the SAME file's next song - the run item moves onto it
        // in place, so it is never preloaded (a window slot would only duplicate the file).
        val target = rawTarget?.takeIf { t ->
            t.index != index + 1 || !com.levi.pocketdj.playback.album.AlbumRun.isRunContinuation(
                queue, index, albumTimelines?.timeline(queue[index].id), effectiveRepeatMode == RepeatMode.ONE,
            )
        }
        if (target == null && preloader.slot == null) return
        val job = scope.launch(start = CoroutineStart.LAZY) {
            if (preloader.isStale(target)) {
                try { port.preloadNext(null) } catch (e: CancellationException) { throw e } catch (e: Exception) { }
                preloader.noteCleared()
                log("[playback] preload cleared")
            }
            if (target == null) return@launch
            if (preloader.slot?.uid == target.item.uid) return@launch // already the next row
            val row = if (target.index in queue.indices && queue[target.index].uid == target.item.uid) {
                val before = queue[target.index]
                applyEditionSubstitution(target.index, before, restoreFirst = false).also { if (it !== before) publish() }
            } else target.item
            val source = try {
                registry.resolve(row, modeProvider(), ripFirst = row.uid in substitutedUids)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                null
            }
            if (token != preloadToken || !owns(gen)) return@launch
            val plan = preloader.decide(target, source)
            if (plan !is NextRowPreloader.Plan.Add && plan !is NextRowPreloader.Plan.Replace) {
                if (plan is NextRowPreloader.Plan.Remove) {
                    try { port.preloadNext(null) } catch (e: CancellationException) { throw e } catch (e: Exception) { }
                    preloader.noteCleared()
                }
                return@launch
            }
            val request = PlayRequest(
                item = row,
                source = source!!,
                context = requestContext(target.item),
                originCollectionId = originCollectionIdFor(),
                resumeAtMs = null,
                index = target.index,
                count = queue.size,
            )
            val ok = try {
                port.preloadNext(request)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                false
            }
            if (ok && (token != preloadToken || !owns(gen))) {
                // The engine now holds slot 1 but this pass was superseded: never leave it untracked.
                if (owns(gen)) {
                    preloader.noteInstalled(target.item, source) // a newer reconcile will keep or replace it
                } else {
                    try { port.preloadNext(null) } catch (e: CancellationException) { throw e } catch (e: Exception) { }
                    preloader.noteCleared()
                }
                return@launch
            }
            if (token != preloadToken || !owns(gen)) return@launch
            if (ok) {
                preloader.noteInstalled(target.item, source)
                log("[playback] preload song=${target.item.id} index=${target.index + 1}/${queue.size} backend=${source.backend}")
            }
        }
        preloadJob = job
        job.start()
    }

    /**
     * The engine rolled onto its window slot 1 by itself (MEDIA_ITEM_TRANSITION_REASON_AUTO). Advance the
     * cursor to the PRELOADED row's uid (never blindly +1: a live edit may have moved things), fire the
     * per-track start bookkeeping once, and close the dead-air transition at ~0. Returns false when
     * [songId] is not the preloaded row (the caller treats it as a stray engine event).
     */
    fun handlePreloadedTransition(songId: String, rendering: Boolean = true): Boolean {
        if (!running) return false
        if (held) {
            // OFF: exactly the old behaviour (a held run never consumes a roll). Black-only ON: the roll must not sound.
            if (!blackOnlyRun(sourceSetlistId)) return false
            preloader.noteCleared()
            scope.launch { runCatching { port.pause() }; runCatching { port.preloadNext(null) } }
            return true
        }
        // A skip/jump already moved the cursor and its load is pending: that load owns the engine, not this event.
        if (playJob?.isActive == true) return false
        val slot = preloader.consumeAutoTransition(songId) ?: return false
        val from = queue.getOrNull(index)
        val pos = queue.indexOfFirst { it.uid == slot.uid }
        preloadToken++
        preloadJob?.cancel()
        preloadJob = null
        var refused = false
        if (pos >= 0 && !mayStartRow(pos)) {
            // The engine already rolled onto slot 1: it must not sound. Blind holds (a roll is the natural end of the row it
            // followed, so ▶ then moves past that row).
            if (refuseWhileBlind(ended = true)) return true
            // ON and not blind: the rolled row may not sound, whatever the reason (a black refusal OR a clean-only skip).
            // Silence the engine and take the lost-row path, which moves past it. Never carry on with it.
            scope.launch { runCatching { port.pause() } }
            refused = true
        }
        if (from == null || pos < 0 || refused) {
            // The row left the queue after the engine had already committed to it: realign by reloading the cursor row.
            log("[playback] preload transition for song=$songId lost its row; advancing normally")
            if (from != null) {
                outcomes?.emit(from.id, false, 1.0)
                skipTracker?.noteNaturalEnd(from.id)
            }
            unplayableStreak = 0
            advanceToNext(AdvanceCause.NATURAL_END)
            return true
        }
        // Gate + breaker run BEFORE the cursor moves: a halt sits on the ENDED row (PB-3 / iOS), never the new one.
        if (!autoAdvanceGate()) {
            pausedByCascade = true
            scope.launch { runCatching { port.pause() } }
            publish()
            reconcilePreload()
            return true
        }
        if (engine != null && breaker.shouldHalt(trackAudibleSeconds)) {
            haltCascade()
            return true
        }
        outcomes?.emit(from.id, false, 1.0)
        skipTracker?.noteNaturalEnd(from.id)
        unplayableStreak = 0
        endNotedUid = null
        index = pos
        val item = queue[pos]
        meter?.transitionBegan("advance")
        log("[playback] advance from=${from.id} index=$pos/${queue.size} cause=${AdvanceCause.NATURAL_END} preloaded=true")
        waitingForLive = false
        cancelHealthTimers()
        playsRemaining = CollectionMembership.normalizedRepeat(item.repeatCount)
        val gen = ++playGeneration
        resetTrackAudible()
        reconcileRipWindow()
        startedAnyRow = true
        lastLoadedId = item.id
        firstAudioPending = true
        startingUid = item.uid
        currentBackend = slot.source.backend
        meter?.trackStarting(slot.source.backend)
        beginStartWindow(item, gen)
        log("[playback] track start song=${item.id} index=${pos + 1}/${queue.size} backend=${slot.source.backend} preloaded=true")
        publish()
        noteTransition(from.uid, TransitionCause.NATURAL_END)
        fireTrackStarted(item, pos, gen, StartPath.EXO, true)
        if (rendering) {
            handleFirstAudio("preload") // the engine is already rendering it: gap ~0
        } else {
            // Still buffering: the real gap closes on the first onIsPlayingChanged(true); the stall watchdog covers it.
            armStartStall(gen, item.id)
        }
        return true
    }

    /** A rip-on-demand row's url resolved (the data source is about to read it): the start watchdog takes over. */
    fun noteSourceResolved(songId: String) {
        if (!running || held) return
        val cur = queue.getOrNull(index) ?: return
        if (!cur.matches(songId) || !firstAudioPending) return
        stallTimer.cancel()
        armStartStall(playGeneration, cur.id)
    }

    /**
     * The current row switched to a live HLS capture: no natural end, scrubber disabled, "Next" offered.
     * Arms the [LiveBackstop] (known length + 45 s of un-paused play).
     */
    fun noteLive(songId: String) {
        if (!running || held) return
        val cur = queue.getOrNull(index) ?: return
        if (!cur.matches(songId)) return
        val gen = playGeneration
        waitingForLive = true
        currentBackend = "hls"
        meter?.trackStarting("hls")
        publish()
        liveBackstop.arm(
            lengthMs = cur.lengthMs,
            isPausedByListener = { discriminator.pausedByListener },
            stillWaiting = { running && playGeneration == gen && waitingForLive },
            onExpire = {
                log("[playback] advance: live capture past its length+grace song=${queue.getOrNull(index)?.id ?: "?"}")
                advanceToNext(AdvanceCause.NATURAL_END)
            },
        )
    }

    private fun armResolveStall(gen: Long) {
        stallTimer.arm(
            stillStalled = {
                running && playGeneration == gen && index < queue.size && firstAudioPending && !held && !pausedByCascade
            },
            onStall = { waited ->
                if (!hopToPlayableRow("resolve stalled ${waited}s")) {
                    log(
                        "[playback] resolve stalled ${waited}s song=${queue.getOrNull(index)?.id ?: "?"} " +
                            "\u2014 no on-device/instant row to hop to; waiting",
                    )
                }
            },
        )
    }

    /**
     * Play the next ON-DEVICE row now (else the next row that starts instantly) and DEFER the current
     * (stalled) row right behind it - reordered, never dropped. Shared by the resolve stall, the start
     * watchdog and the supervisor's L3. False when no such row is within the lookahead.
     */
    private fun hopToPlayableRow(reason: String): Boolean {
        if (index >= queue.size) return false
        val stalled = queue[index]
        val choice = ResolveStallHop.choose(
            queue, index, rowOnDevice, rowStartsInstantly, abandoned = stallEpisodeAbandoned,
        ) ?: return false
        stallEpisodeAbandoned = stallEpisodeAbandoned + stalled.uid
        val row = ResolveStallHop.apply(queue, index, choice)
        // DJ Mode: the deferred row stays RIGHT BEHIND the hop target (FR1): it becomes the pick, so the re-plan the hop
        // target's start triggers never carries the skipped song away.
        val pickLanded = if (djModeEnabled() && queue.getOrNull(index + 1)?.uid == stalled.uid) setUserNext(index + 1) else null
        log("[playback] $reason song=${stalled.id} \u2192 hop to ${choice.kind.label} ${row.id} (deferred stalled row)")
        queueEdited()
        announceLandedNext(pickLanded)
        noteTransition(stalled.uid, TransitionCause.STALL_HOP)
        startPlayCurrent()
        return true
    }

    /** Uids hopped away from since the last first audio / user transport / stop (one stall EPISODE). */
    private var stallEpisodeAbandoned: Set<String> = emptySet()

    /** First audio, any user transport, or stop ends the episode; logged only if a hop happened. */
    private fun endStallEpisode(reason: String) {
        if (stallEpisodeAbandoned.isEmpty()) return
        log("[playback] stall episode end reason=$reason abandoned=${stallEpisodeAbandoned.size}")
        stallEpisodeAbandoned = emptySet()
    }

    private fun armStartStall(gen: Long, songId: String) {
        if (engine == null) return
        startWatchdog.arm(
            stillOwed = { startStallStillOwed(gen) },
            onRekick = { waited ->
                logStartStall(songId, waited)
                if (mayStartRow(index)) engine?.rekick("player.startStall") else escalateStalledStart("black-only gate")
            },
            onEscalate = { waited ->
                logStartStall(songId, waited)
                escalateStalledStart("start-stall ${waited}s")
            },
        )
    }

    private fun startStallStillOwed(gen: Long): Boolean {
        val e = engine ?: return false
        return running && playGeneration == gen && !held && !pausedByCascade &&
            e.hasLoadedItem && !e.isPlaying && !e.trackEnded &&
            !discriminator.pausedByListener && !discriminator.interruptionOpen
    }

    private fun logStartStall(songId: String, waited: Int) {
        val pos = engine?.positionMs ?: 0
        log("[playback] start-stall song=$songId waited=$waited status=waiting pos=${pos}ms runway=${if (startWindow != null) 1 else 0}")
    }

    /**
     * The current row could not get to audio: hop to the next playable row (deferring this one right behind
     * it), else advance - through the cascade breaker (AUTO).
     */
    fun escalateStalledStart(reason: String) {
        if (!running || index >= queue.size || held || pausedByCascade) return
        if (hopToPlayableRow(reason)) return
        log("[playback] advance: $reason song=${queue[index].id} \u2014 no on-device row to hop to")
        advanceToNext(AdvanceCause.STALL_HOP)
    }

    // ---- supervisor hooks (only ever called while the listener intends to hear sound) ---------------

    /** L2: re-resolve + restart the CURRENT row at its current position. NOT a user transport. */
    fun supervisorRetryInPlace() {
        if (!running || index >= queue.size || held || pausedByCascade) return
        val at = engine?.positionMs ?: 0L
        NPLog.lane(NPLog.SUPERVISOR, "retry in place song=${queue[index].id} atMs=$at")
        startPlayCurrent(fresh = false, resumeAtMs = if (at > 1000) at else null, reResolve = true)
    }

    /** L3: hop / advance through the cascade breaker. */
    fun supervisorEscalate() = escalateStalledStart("supervisor L3")

    // ---- PB-3: audible time, cascade breaker, rip window ----------------------------------------------

    private fun resetTrackAudible() {
        trackAudibleSeconds = 0.0
        lastAudibleSampleMs = clockMs()
    }

    private fun ensureHealthTicker() {
        if (engine == null || healthTicker?.isActive == true) return
        healthTicker = scope.launch {
            while (isActive) {
                kotlinx.coroutines.delay(1_000)
                sampleAudible()
            }
        }
    }

    /** One 1 Hz sample: accumulate audible time while the engine is really rendering this run's row. */
    fun sampleAudible() {
        val now = clockMs()
        val dtMs = lastAudibleSampleMs?.let { now - it } ?: 0L
        lastAudibleSampleMs = now
        val e = engine ?: return
        if (!running || held) return
        if (e.hasLoadedItem && !pausedByCascade) {
            queue.getOrNull(index)?.let { cur ->
                val pos = e.positionMs
                val dur = cur.lengthMs?.takeIf { it > 0 } ?: e.durationMs
                skipTracker?.samplePosition(cur.id, pos, dur)
                PlayEventBus.emit(PlayProgress(cur.id, pos, dur))
            }
        }
        if (!(e.hasLoadedItem && e.isPlaying)) return
        addAudibleSeconds((dtMs / 1000.0).coerceIn(0.0, 5.0))
    }

    /**
     * Test seam + the ticker's sink. Once the track has really played the run is not a cascade (reset + clear
     * any stale notice); past [PlaybackRipWindow.HEARD_SECONDS] its rip is exempt from window cancellation.
     */
    fun addAudibleSeconds(seconds: Double) {
        val before = trackAudibleSeconds
        trackAudibleSeconds += seconds
        if (before < AutoAdvanceCascadeBreaker.MIN_AUDIBLE_SECONDS &&
            trackAudibleSeconds >= AutoAdvanceCascadeBreaker.MIN_AUDIBLE_SECONDS
        ) {
            breaker.reset()
            if (!pausedByCascade && notice != null) {
                notice = null
                publish()
            }
        }
        if (before < PlaybackRipWindow.HEARD_SECONDS && trackAudibleSeconds >= PlaybackRipWindow.HEARD_SECONDS &&
            running && index < queue.size
        ) {
            ripWindow.keep(setOf(queue[index].id, queue[index].resolveId))
        }
    }

    /** The listener acted: whatever happened before is not a cascade any more. */
    private fun noteUserTransport() {
        endStallEpisode("user")
        breaker.reset()
        pausedByCascade = false
        notice = null
    }

    /**
     * Stop auto-advancing: hold the CURRENT row (the queue position is kept), silence it, and say why.
     * Play retries this row ([startCurrent]); skip / previous / jump move on as usual.
     */
    private fun haltCascade() {
        val row = queue.getOrNull(index)?.id ?: "?"
        log(
            "[playback] cascade-stop song=$row index=$index/${queue.size} " +
                "quickAdvances=${AutoAdvanceCascadeBreaker.LIMIT} backend=$currentBackend audible=${trackAudibleSeconds.toInt()}s",
        )
        playJob?.cancel()
        playJob = null
        playGeneration++ // a resolve still in flight must not start audio now
        cancelHealthTimers()
        endStartWindow("cascade-halt")
        meter?.transitionAbandoned("cascade-halt")
        firstAudioPending = false
        waitingForLive = false
        scope.launch { runCatching { port.pause() } }
        discriminator.noteListenerIntent(false) // halted: nothing may "keep playing" it until play
        pausedByCascade = true
        notice = if (appleMusicActive()) {
            AutoAdvanceCascadeBreaker.APPLE_MUSIC_NOTICE
        } else {
            AutoAdvanceCascadeBreaker.GENERIC_NOTICE
        }
        publish()
        reconcilePreload() // disarmed: empties slot 1 so the engine cannot roll on past the halt
    }

    /** The ids inside the rip window: the playing row + the next [PlaybackRipWindow.AHEAD], base + resolve. */
    fun currentRipWindowIds(): Set<String> {
        if (!running || index >= queue.size) return emptySet()
        return PlaybackRipWindow.windowIds(queue.map { PlaybackRipWindow.Row(it.id, it.resolveId) }, index)
    }

    /** May a playback rip for [id] be requested right now? A song outside the running set is not this session's call. */
    fun playbackRipAllowed(id: String): Boolean {
        if (!running || held || !inRunningQueue(id)) return true
        return id in currentRipWindowIds()
    }

    /**
     * The server queued a playback rip. Track it when it is this session's (a member row inside the window);
     * one that landed after the playhead already left the window (a slow POST under a skip storm) is
     * cancelled at once.
     */
    fun notePlaybackRipQueued(id: String) {
        if (!running || !inRunningQueue(id) || isUserRequestedRip(id)) return
        if (id in currentRipWindowIds()) ripWindow.record(id) else cancelRipIds(listOf(id), "late-outside-window")
    }

    /** Cancel every tracked rip that is no longer inside the window. */
    fun reconcileRipWindow() {
        if (!running || ripWindow.requested.isEmpty()) return
        cancelRipIds(ripWindow.evict(currentRipWindowIds()), "outside-window")
    }

    /** Coalesce queue-edit reconciles (a reshuffle and a track start in one turn reconcile once). */
    private fun scheduleRipWindowReconcile() {
        if (ripWindow.requested.isEmpty() || ripReconcileQueued) return
        ripReconcileQueued = true
        scope.launch {
            ripReconcileQueued = false
            reconcileRipWindow()
        }
    }

    /** The session is ending (stop / replaced by a fresh play): cancel everything it queued except the sounding row. */
    private fun endRipWindowSession(reason: String) {
        if (ripWindow.requested.isEmpty()) return
        val cur = queue.getOrNull(index)
        val playing = if (running && cur != null) setOf(cur.id, cur.resolveId) else emptySet()
        cancelRipIds(ripWindow.endSession(playing), reason)
    }

    private fun cancelRipIds(ids: List<String>, reason: String) {
        // Belt and braces: a user surface may have asked for the same song since we tracked it.
        val toCancel = ids.filter { !isUserRequestedRip(it) }
        if (toCancel.isEmpty()) return
        NPLog.lane(NPLog.RIPREQ, "rip window cancel n=${toCancel.size} reason=$reason ids=${toCancel.joinToString(",")}")
        cancelPlaybackRips?.invoke(toCancel)
    }

    // ---- transport passthrough ---------------------------------------------------------------

    suspend fun pause() {
        if (redirected(TransportRedirect.SetPlaying(false))) return
        reportUserTransport(UserTransport.PAUSE)
        port.pause()
    }
    suspend fun resume() {
        if (redirected(TransportRedirect.SetPlaying(true))) return
        fireUser(UserTransport.PLAY)
        port.resume()
    }
    suspend fun seekTo(positionMs: Long) { fireUser(UserTransport.SEEK); port.seekTo(positionMs) }
}

/** `[session] ...` lines go to the `session` lane (adb logcat -s PocketDJ.session); the rest to `playback`. */
private fun defaultLog(line: String) {
    if (line.startsWith("[session] ")) {
        NPLog.lane(NPLog.SESSION, line.removePrefix("[session] "))
    } else {
        NPLog.lane(NPLog.PLAYBACK, line.removePrefix("[playback] "))
    }
}

private const val GHOST_RUN_PREFIX = "puzzle_"

/** The skip notice for a black-artists-only drop (docs/design/black-artists-only.md). */
const val BLACK_ONLY_SKIP_NOTICE = "Not a Black artist / not yet researched — skipped (Black artists only)"

/** The notice when the switch is ON but the credit list has not loaded (never the not-researched wording). */
const val BLACK_ONLY_NOT_LOADED_NOTICE = "Black-artist list not loaded"
