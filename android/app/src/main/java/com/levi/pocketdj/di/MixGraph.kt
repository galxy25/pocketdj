package com.levi.pocketdj.di

import android.content.Context
import android.media.AudioManager
import com.levi.pocketdj.mix.engine.autoQueueInsert
import com.levi.pocketdj.mix.engine.autoUpcoming
import com.levi.pocketdj.mix.engine.autoPlayed
import com.levi.pocketdj.mix.engine.onAirTrack
import com.levi.pocketdj.mix.engine.onAirBuffering
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import com.levi.pocketdj.audio.core.Mp3Decoder
import com.levi.pocketdj.audio.core.VoicePump
import com.levi.pocketdj.data.burns.BurnStore
import com.levi.pocketdj.data.store.VersionedJsonWriter
import com.levi.pocketdj.diag.NPLog
import com.levi.pocketdj.mix.engine.CoroutineTickDriver
import com.levi.pocketdj.mix.engine.BurnStemProvider
import com.levi.pocketdj.mix.engine.MixDeckExtras
import com.levi.pocketdj.mix.engine.MixEngine
import com.levi.pocketdj.mix.engine.MixSourceOpener
import com.levi.pocketdj.mix.engine.MixStreamLoaderPort
import com.levi.pocketdj.mix.engine.Mp3StreamSourceFactory
import com.levi.pocketdj.mix.engine.StreamDecks
import com.levi.pocketdj.mix.engine.MixTrackResolver
import com.levi.pocketdj.mix.engine.ResolvedTrack
import com.levi.pocketdj.mix.engine.VoiceRunner
import com.levi.pocketdj.mix.store.MixDeckSessionStore
import com.levi.pocketdj.mix.store.MixSessionStore
import com.levi.pocketdj.mix.recording.asRecordingSessions
import com.levi.pocketdj.mix.stream.BurnStoreAdopter
import com.levi.pocketdj.mix.stream.ConnectivityNetworkMonitor
import com.levi.pocketdj.mix.stream.MixStreamLoader
import com.levi.pocketdj.mix.stream.MixStreamRips
import com.levi.pocketdj.data.config.Endpoints
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.collections.CollectionCatalog
import com.levi.pocketdj.data.collections.Setlist
import com.levi.pocketdj.data.burns.BurnState
import com.levi.pocketdj.data.burns.BurnSong
import com.levi.pocketdj.mix.download.AutoMixHost
import com.levi.pocketdj.mix.mixSettingsFlow
import com.levi.pocketdj.mix.download.AutoPlacement
import com.levi.pocketdj.mix.download.CollectionMixDownloader
import com.levi.pocketdj.mix.download.MixBurnStatus
import com.levi.pocketdj.mix.download.MixDownloadBurns
import com.levi.pocketdj.mix.download.MixDownloadRips
import com.levi.pocketdj.mix.download.RipBatchOutcome
import com.levi.pocketdj.mix.download.MixResolver
import com.levi.pocketdj.mix.download.MixResolverSources
import com.levi.pocketdj.mix.model.AutoMixItem
import com.levi.pocketdj.shell.FeatureModule
import com.levi.pocketdj.shell.Flushable
import com.levi.pocketdj.shell.ResetHook
import java.io.File

/** MIX-18: how many upcoming rows the Stem Lock prefetch looks ahead (unmetered network). */
private const val STEM_LOCK_WINDOW = 3

/** MIX-18: a prefetch song step that has not completed in this long is marked failed (frees the lane). */
private const val STEM_LOCK_FETCH_TIMEOUT_MS = 10 * 60_000L

/**
 * Sidecar graph for the mix area (decision D3). Owns the two durable Mix documents
 * (`pocketdj-mix-decks.json`, `pocketdj-mix-sessions.json`) over the shared off-main
 * [VersionedJsonWriter]; packages in this area override the FeatureModule members they
 * contribute and add their own lazies here - never in AppGraph.
 */
class MixGraph(private val app: AppGraph) : FeatureModule {
    override val area: String = "mix"

    private val writerExecutor by lazy { VersionedJsonWriter.backgroundExecutor("pdj-mix-writer") }

    /** The live-mix snapshot (decks + crossfader + Auto-DJ). No disk I/O until load()/save(). */
    private val deckLazy = lazy {
        val f = File(app.appContext.filesDir, MixDeckSessionStore.FILE_NAME)
        MixDeckSessionStore(f, writer = VersionedJsonWriter(f, writerExecutor))
    }
    val mixDeckSession: MixDeckSessionStore get() = deckLazy.value

    /** The mix session action log (also the engine's recorder). */
    private val sessionsLazy = lazy {
        val f = File(app.appContext.filesDir, MixSessionStore.FILE_NAME)
        MixSessionStore(f, writer = VersionedJsonWriter(f, writerExecutor))
    }
    val mixSessions: MixSessionStore get() = sessionsLazy.value

    /** MIX-12: the persistent house tap, installed on the engine's graph at first take (start/stop only gates it); plain so launch-time orphan recovery never builds the engine. */
    val recordingTap: com.levi.pocketdj.mix.recording.RecordingTapSink by lazy {
        com.levi.pocketdj.mix.recording.RecordingTapSink()
    }

    /** MIX-12: mix audio recorder. AppGraph calls recoverOrphans() off-main at launch. */
    @Volatile private var recorderBuilt = false
    val mixRecorder: com.levi.pocketdj.mix.recording.MixRecorder by lazy {
        recorderBuilt = true
        val tap = recordingTap
        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        com.levi.pocketdj.mix.recording.MixRecorder(
            root = com.levi.pocketdj.mix.recording.SessionFolders.root(app.appContext.filesDir),
            tap = tap,
            sessions = mixSessions.asRecordingSessions(),
            mixAudible = { mixEngine.isRunning },
            makeWriter = {
                mixEngine.graph.tapSink = tap   // idempotent install
                com.levi.pocketdj.mix.recording.AacAdtsWriter(it, tap, mixEngine.graph.sampleRate)
            },
            postMain = { r -> mainHandler.post(r) },
            scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.Main),
            runFinalize = { r -> Thread(r, "pdj-mix-rec-finalize").start() },
        )
    }

    /** MIX-12: Sessions-screen take playback; pauses the live mix first. */
    val recordingPlayer: com.levi.pocketdj.mix.recording.RecordingPlayer by lazy {
        com.levi.pocketdj.mix.recording.RecordingPlayer(pauseMix = { autoDj.remotePause() })  // suspends Auto-DJ (resumable), not pauseBoth
    }

    /**
     * MIX-6: growing-file song/stem streams. Built on first use; construction sweeps
     * `cacheDir/mixstream` (partials are never resumed across launches). Hooks fire on the main
     * thread. Adoption goes through the shared [com.levi.pocketdj.data.burns.BurnStore].
     */
    private val streamLoaderLazy = lazy {
        val ripsRepo = app.ripsRepository
        val client = app.ripServerClient
        val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        // hasServer is read synchronously on every canStream, but the real check is a suspend
        // settings read. Seed it ONCE before the loader exists (a one-off, tiny blocking read on
        // IO) so the first canStream after a cold start is already correct, then keep it current
        // with a throttled background refresh (not a coroutine per call).
        val flag = com.levi.pocketdj.mix.stream.SeededFlag(
            read = { client.isConfigured() }, scope = ioScope,
            initial = false,   // Final review: no runBlocking on the (main) thread that first touches the Mix; refreshed below
        ).also { it.refresh() }
        val authHoldFlag = com.levi.pocketdj.mix.stream.SeededFlag(
            read = { client.authHoldoff() }, scope = ioScope, initial = false, minIntervalMs = 1_000,
        ).also { it.refresh() }
        val authRejectedFlag = com.levi.pocketdj.mix.stream.SeededFlag(
            read = { client.isAuthRejected() }, scope = ioScope, initial = false, minIntervalMs = 1_000,
        ).also { it.refresh() }
        fun refreshAuthFlags() { authHoldFlag.refresh(); authRejectedFlag.refresh() }
        val rips = object : MixStreamRips {
            override fun hasServer(): Boolean = MixDebug.publicRips || flag.get()
            override fun authHoldoff(): Boolean = authHoldFlag.get()
            override fun isAuthRejected(): Boolean = authRejectedFlag.get()
            private val rejectedPresigns = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
            override fun consumePresignRejection(songId: String): Boolean = rejectedPresigns.remove(songId)
            override fun entry(songId: String) = ripsRepo.entry(songId)
            override fun effectiveStartMs(songId: String) = ripsRepo.effectiveStartMs(songId)
            override suspend fun presignedUrl(songId: String, ttlSeconds: Int): String? {
                if (MixDebug.publicRips) return ripsRepo.entry(songId)?.let { Endpoints.ripAudioUrl(it.key) }
                if (!client.isConfigured()) return null
                return try {
                    client.presign(songId, ttlSeconds)
                } catch (e: com.levi.pocketdj.data.rips.RipServerClient.RipUnauthorizedException) {
                    // The exception comes from THIS request's own status, i.e. the token it was sent with.
                    rejectedPresigns.add(songId)
                    refreshAuthFlags()
                    throw e
                }
            }
            override fun urlForKey(key: String) = Endpoints.ripAudioUrl(key)
            override fun stemUrls(songId: String) = ripsRepo.entry(songId)?.stemUrls(Endpoints.RIPS_BASE)
        }
        MixStreamLoader(
            rips = rips,
            adopter = BurnStoreAdopter(app.servicesGraph.burnStore),
            directory = File(app.appContext.cacheDir, "mixstream"),
            network = ConnectivityNetworkMonitor(app.appContext),
            http = app.httpClient.newBuilder().addInterceptor(MixDebug.failOnceInterceptor).build(), // plain client: never attaches the rip bearer to S3; interceptor is inert unless Debug arms it
            scope = ioScope,
            callbackExecutor = ContextCompat.getMainExecutor(app.appContext),
        )
    }
    val mixStreamLoader: MixStreamLoader get() = streamLoaderLazy.value

    /**
     * MIX-5: the app-scoped Mix engine. Built on first use, NEVER torn down on leaving the tab. The
     * sink is created lazily on the first real transport (a restore materializes inert). The caller
     * (Mix screen / launch task) invokes [MixEngine.restorePersistedMixIfIdle] and
     * [MixEngine.materializePendingRestoreIfNeeded]; they are not auto-run here.
     */
    private val restoreLaunched = java.util.concurrent.atomic.AtomicBoolean(false)
    /** The launch snapshot, held CHEAPLY (no engine) so Auto/summary surfaces can describe the parked mix at once. */
    @Volatile private var heldSnapshot: com.levi.pocketdj.mix.store.MixDeckSnapshot? = null
    @Volatile private var launchReadPending = false

    /**
     * Process-death recovery: read the persisted deck snapshot OFF Main, then park it on Main so the lock
     * screen / Auto row / Mix tab see the mix (decks stay unloaded until a Mix surface asks). Once per process;
     * called from PocketDjApplication's first-foreground hook (not MainActivity/AppGraph).
     */
    fun launchRestore() {
        if (!restoreLaunched.compareAndSet(false, true)) return
        launchReadPending = true   // a Mix tab that composes before the read lands waits for it (no disk on Main)
        app.appScope.launch(Dispatchers.IO) {
            val snap = runCatching { mixDeckSession.load() }.getOrNull()
            heldSnapshot = snap
            withContext(Dispatchers.Main.immediate) {
                launchReadPending = false
                if (engineLazy.isInitialized()) {
                    engineLazy.value.launchReadFinished(snap)
                    offerParkedToSession()
                } else if (snap != null) {
                    // The lock screen / Auto need the session owner, which is built with the engine: build it when
                    // Main is idle (not inside the launch frame), then hand it the snapshot.
                    android.os.Looper.myQueue().addIdleHandler {
                        mixEngine.launchReadFinished(snap); offerParkedToSession(); false
                    }
                }
            }
        }
    }

    /** A launch restore is parked and no Mix surface has materialized it yet (cheap, never builds the engine). */
    fun hasLaunchRestore(): Boolean =
        if (engineLazy.isInitialized()) engineLazy.value.hasParkedRestore else heldSnapshot != null

    /** What the parked mix shows on the Auto row, without building the engine. */
    fun parkedSummary(): com.levi.pocketdj.mix.engine.MixPersistence.ParkedSummary? =
        if (engineLazy.isInitialized()) engineLazy.value.parkedRestoreSummary
        else heldSnapshot?.let(com.levi.pocketdj.mix.engine.MixPersistence::parkedSummary)

    /**
     * Parked mix -> system surfaces: when nothing else owns the session, the Mix player is the preferred remote
     * target (the lock screen card + lock-screen play materialize it) and the media service publishes the card.
     */
    private fun offerParkedToSession() {
        val e = engineLazy.value
        val player = mixSessionPlayer
        com.levi.pocketdj.mix.service.ParkedMixSession.offer(
            com.levi.pocketdj.playback.session.SessionSwitchboard.shared, player, e.hasParkedRestore,
        ) { ensureMediaService() }
        player.refresh()
    }

    @Volatile private var deckExtras: MixDeckExtras? = null

    /** MIX-8: the stem / loop / beat-grid controllers (built with, and hooked into, [mixEngine]). */
    val mixDeckExtras: MixDeckExtras get() { mixEngine; return checkNotNull(deckExtras) }

    @Volatile private var modControllerInst: com.levi.pocketdj.mix.engine.ModController? = null

    /** MIX-17: the ~60 Hz slot-modulation tick (built with, and hooked into, [mixEngine]). */
    val modController: com.levi.pocketdj.mix.engine.ModController get() { mixEngine; return checkNotNull(modControllerInst) }

    /** Measured loudness per local file (`filesDir/loudness.json`); Volume Glide's source, shared with DJ Mode. */
    // TODO(P2-DJ-11): DJ Mode MUST reuse this instance (one writer for loudness.json); never construct a second LoudnessCache.
    val loudnessCache: com.levi.pocketdj.playback.dj.LoudnessCache by lazy {
        com.levi.pocketdj.playback.dj.LoudnessCache(File(app.appContext.filesDir, "loudness.json"), log = { NPLog.lane(NPLog.MIX, it) })
    }

    @Volatile private var autoDjInst: com.levi.pocketdj.mix.engine.AutoDj? = null

    /** MIX-9: the Auto-DJ machine (built with, and hooked into, [mixEngine]). */
    val autoDj: com.levi.pocketdj.mix.engine.AutoDj get() { mixEngine; return checkNotNull(autoDjInst) }

    @Volatile private var streamDecksRef: StreamDecks? = null

    /** MIX-10: growing-file decks + stem-stream feed, hooked into [mixEngine] and the stream loader. */
    val mixStreamDecks: StreamDecks get() { mixEngine; return checkNotNull(streamDecksRef) }

    private val engineLazy: Lazy<MixEngine> = lazy {
        val audio = app.appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        MixEngine(
            sinkFactory = { com.levi.pocketdj.studio.audio.StudioOutputs.createPlayback(audio) { NPLog.lane(NPLog.MIX, it) } },
            resolver = com.levi.pocketdj.data.profile.ProfileMixTrackResolver(app.studioGraph.profileAudio, BurnStoreTrackResolver(app.servicesGraph.burnStore)),
            opener = MixSourceOpener { f ->
                // Mp3Decoder is the only PcmSource today; a burn it cannot open (e.g. adopted .wav) is refused visibly.
                val d = runCatching { Mp3Decoder(f) }.getOrNull()
                if (d == null || d.totalFrames <= 0) {
                    NPLog.lane(NPLog.MIX, "opener refused ${f.name}")
                    runCatching { d?.close() }
                    null
                } else d
            },
            runner = VoiceRunner { v -> val p = VoicePump(v).start(); AutoCloseable { p.stopAndJoin() } },
            tickDriver = CoroutineTickDriver(CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)),
            deckStore = mixDeckSession,
            diagSink = { com.levi.pocketdj.mix.service.MixDiag.log(it) },
            levelDriver = CoroutineTickDriver(CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)),
            glideScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
        ).also {
            it.recorder = mixSessions
            // P2-MIX-2 Volume Glide: the shared loudness cache + the setting (followed even with the Mix tab off screen).
            it.loudnessCache = loudnessCache
            app.appScope.launch(Dispatchers.Main.immediate) {
                app.settings.mixSettingsFlow().map { s -> s.mixVolumeGlide }.distinctUntilChanged().collect { on -> it.setVolumeGlide(on) }
            }
            installOutcomeBridge(it)
            // SVC-6: Mix deck plays count for the LRP prune (iOS funnels MixEngine.setPlaying -> notePlayed).
            com.levi.pocketdj.data.stats.PlayStatsRecorder.attachMix(it.hooks) { id ->
                app.appScope.launch(Dispatchers.IO) { app.servicesGraph.playStats.notePlayed(id) }
            }
            autoDjInst = com.levi.pocketdj.mix.engine.AutoDj(it).also { dj ->
                it.autoDj = dj
                val b = app.servicesGraph.burnStore
                // Stream-gate-aware readiness: ripped-but-gated songs are deferred, never dropped.
                dj.seams = com.levi.pocketdj.mix.engine.LoaderAutoSeams(
                    burned = { id -> b.hasLocalFile(id) || app.studioGraph.profileAudio.hasLocalAsset(id) },
                    finishedStream = { id -> mixStreamLoader.stream(id)?.let { st -> st.isComplete && !st.failed } == true },
                    ripped = { id -> mixStreamLoader.isRipped(id) },
                    canStream = { id -> mixStreamLoader.canStream(id, forAuto = true) },
                    armProbe = { on -> mixStreamLoader.armAutoStartProbe(on) },
                )
                // Q103: a fresh start whose first slot the stream gate refuses keeps its queue and retries on Main.
                val retryHandler = android.os.Handler(android.os.Looper.getMainLooper())
                dj.startRetryScheduler = { ms, block -> retryHandler.postDelayed(block, ms) }
            }
            val main = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            // MIX-8: stems + loop + beat-grid controllers, hooked into the engine.
            val burns = app.servicesGraph.burnStore
            val extras = MixDeckExtras(
                engine = it,
                provider = BurnStemProvider(burns, mixStreamLoader).let { base ->
                    com.levi.pocketdj.data.profile.ProfileStemProvider(app.studioGraph.profileAudio, base) { f -> runCatching { Mp3Decoder(f) }.getOrNull() }
                },
                runner = VoiceRunner { v -> val p = VoicePump(v).start(); AutoCloseable { p.stopAndJoin() } },
                scope = main,
                localGrid = { id -> burns.localBeatGrid(id) },
                downloadGrid = { id -> burns.burnBeatGrid(id) },
            )
            deckExtras = extras
            modControllerInst = com.levi.pocketdj.mix.engine.ModController(
                engine = it, driver = com.levi.pocketdj.mix.engine.CoroutineTickDriver(main), hydrator = extras.hydrator,
            ).also { m -> m.diag = { l -> com.levi.pocketdj.mix.service.MixDiag.log(l) }; m.install() }
            mixStreamLoader.addStemListener { id -> extras.stems.streamProgressed(id) }
            // MIX-10: streaming decks. Progress events (main thread) pump every deck streaming the song;
            // the loader never evicts a stream a deck is playing.
            val loader = mixStreamLoader
            val decks = StreamDecks(
                engine = it, loader = MixStreamLoaderPort(loader), sources = Mp3StreamSourceFactory(),
                stems = extras.stems, hasLocalFile = { id -> burns.hasLocalFile(id) },
            )
            decks.install()
            // The Auto-DJ facts the stream machine needs: a live deck whose stream dies before audio skips ahead.
            autoDjInst?.let { dj ->
                decks.autoHooks = object : com.levi.pocketdj.mix.engine.AutoStreamHooks {
                    override fun isLiveDeck(deck: com.levi.pocketdj.mix.model.Deck) = dj.ui.value.mixing && dj.liveDeck == deck
                    override val isTransitioning: Boolean get() = dj.ui.value.transitioning
                    override fun skipToNext(fadeSeconds: Double) = dj.skipToNext(fadeSeconds)
                }
            }
            streamDecksRef = decks
            loader.onProgress = { id -> decks.streamProgressed(id) }
            loader.pinnedIds = { decks.streamingSongIds + app.playbackGraph.npMix.coordinator.pinnedStreamIds() } // P2-MM-5: NP current + next never evicted
            it.loadOffload = { work, commit ->
                main.launch {
                    val p = withContext(Dispatchers.IO) { work() }
                    commit(p)
                }
            }
            // Restore: both decks' resolve + open + window on IO, then ONE atomic commit on main.
            it.restoreOffload = { work, commit ->
                main.launch {
                    val prep = withContext(Dispatchers.IO) { work() }
                    commit(prep)
                }
            }
            it.scratchOffload = { work, commit ->
                main.launch {
                    val p = withContext(Dispatchers.IO) { work() }
                    commit(p)
                }
            }
            it.launchReadInFlight = { launchReadPending }
            autoDjInst?.let { dj -> installTransportOwner(it, dj, audio) }
        }
    }
    val mixEngine: MixEngine get() = engineLazy.value
    /** P2-SURF-9: the Mix engine exists already (Auto surfaces read live controls only then; never builds it). */
    fun engineBuilt(): Boolean = engineLazy.isInitialized()

    /**
     * A Remote CONTROLLER plays nothing here (P2-REM-6): stop whatever the Mix decks and the Now Playing DSP host are
     * sounding. Idempotent and cheap when already silent (re-run every session tick); never builds an unbuilt engine.
     */
    fun silenceForRemoteController() {
        if (engineLazy.isInitialized()) {
            engineLazy.value.silenceForRemoteController()
        }
        if (npHostLazy.isInitialized()) {
            val dsp = npHostLazy.value.engine
            if (dsp.isPlaying) dsp.pause()
        }
    }

    /** SURF-5 "this song": whether the Mix owns a running deck / auto mix, and the live deck's song. Never builds the engine. */
    class MixLiveSong(val active: Boolean, val songId: String?, val title: String?)

    fun mixLiveSong(): MixLiveSong {
        if (!engineLazy.isInitialized()) return MixLiveSong(false, null, null)
        val e = engineLazy.value
        val dj = autoDjInst
        val deck = (if (dj?.isMixing == true) dj.liveDeck else null)
            ?: e.leadDeck
            ?: com.levi.pocketdj.mix.model.Deck.entries.firstOrNull { e.deckState(it).isPlaying }
            ?: com.levi.pocketdj.mix.model.Deck.A
        val t = e.deckState(deck).loaded
        return MixLiveSong(e.isRunning || e.autoMixing, t?.songId, t?.title)
    }

    /** A Mix deck's title for [songId] (a studio / non-catalog track), else null. */
    fun mixDeckTitle(songId: String): String? {
        if (!engineLazy.isInitialized()) return null
        val e = engineLazy.value
        return com.levi.pocketdj.mix.model.Deck.entries.firstNotNullOfOrNull { d -> e.deckState(d).loaded?.takeIf { it.songId == songId }?.title }
    }

    @Volatile private var sessionPlayerRef: com.levi.pocketdj.mix.service.MixSessionPlayer? = null

    /** MIX-11: the Mix as a [com.levi.pocketdj.playback.session.TransportOwner] (built with [mixEngine]). */
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    val mixSessionPlayer: com.levi.pocketdj.mix.service.MixSessionPlayer get() { mixEngine; return checkNotNull(sessionPlayerRef) }

    private var serviceLink: com.google.common.util.concurrent.ListenableFuture<androidx.media3.session.MediaController>? = null

    /**
     * A Mix-only session (nothing played from Browse) has no [com.levi.pocketdj.playback.PlaybackService]
     * yet, so no notification / lock-screen card / foreground promotion. Binding a controller starts it
     * (media3 promotes it to foreground once the session player, the Mix, is playing). Idempotent; the
     * service seeds its MediaSession from the switchboard, so the Mix card is there from the first frame.
     */
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    private fun ensureMediaService() {
        if (serviceLink != null) return
        val ctx = app.appContext
        val token = androidx.media3.session.SessionToken(
            ctx, android.content.ComponentName(ctx, com.levi.pocketdj.playback.PlaybackService::class.java),
        )
        serviceLink = androidx.media3.session.MediaController.Builder(ctx, token)
            .setConnectionHints(android.os.Bundle().apply { putBoolean(com.levi.pocketdj.playback.INTERNAL_HINT, true) })
            .buildAsync()
    }

    /**
     * MIX-11 (decision D2, no MixService): the engine's system integration - the SimpleBasePlayer owner of
     * the ONE MediaSession, audio focus, becoming-noisy, routing recovery and the 1 Hz heartbeat hook.
     */
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    private fun installTransportOwner(e: MixEngine, dj: com.levi.pocketdj.mix.engine.AutoDj, audio: AudioManager) {
        val art = { albumId: String? ->
            albumId?.let { app.catalogRepository.state.value.catalog?.albumsById?.get(it)?.artCandidates()?.firstOrNull() }
        }
        lateinit var focus: com.levi.pocketdj.mix.service.MixFocusMachine
        // Final review: an idle / displaced Mix must stop its AudioTrack + urgent render thread (pauseEngineIfIdle had no
        // caller). A grace period keeps pause/resume taps from thrashing the HAL; the next play rebuilds the sink.
        val parkHandler = android.os.Handler(android.os.Looper.getMainLooper())
        // Q122: the idle park only stops the sink - a paused Mix KEEPS the session (remote play resumes what was
        // paused last); it resigns only when ejected (onNowPlayingChanged below).
        val parkRunnable = Runnable { e.pauseEngineIfIdle() }
        fun parkSinkSoon(delayMs: Long) { parkHandler.removeCallbacks(parkRunnable); parkHandler.postDelayed(parkRunnable, delayMs) }
        e.keepEngineAlive = { recorderBuilt && mixRecorder.isRecording }   // an open take keeps the sink (and the decks) alive
        e.setlistIsLive = { app.playbackGraph.sequencer.isRunning }       // never materialize a parked mix behind a live set list
        val player = com.levi.pocketdj.mix.service.MixSessionPlayer(
            android.os.Looper.getMainLooper(), com.levi.pocketdj.mix.service.EngineMixTransportPort(e, dj, art),
            onHandoff = { focus.onHandoff(); parkSinkSoon(1_000) },
        )
        sessionPlayerRef = player
        val transport = object : com.levi.pocketdj.mix.service.FocusTransport {
            override val isRunning get() = e.isRunning
            override val mixWantsAudio get() = e.mixWantsAudio
            override val deckAudible get() = com.levi.pocketdj.mix.model.Deck.entries.any {
                e.isPlaying(it) && e.position(it) < e.duration(it) - 0.25
            }
            override val isOwner get() = com.levi.pocketdj.playback.session.SessionSwitchboard.shared.isActive(player)
            override fun remotePause() = dj.remotePause()
            override fun remotePlay() = dj.remotePlay()
            override fun pauseBoth() { e.pauseBoth(); parkSinkSoon(1_000) }
        }
        focus = com.levi.pocketdj.mix.service.MixFocusMachine(
            com.levi.pocketdj.mix.service.AndroidFocusSystem(audio) { change -> focus.onFocusChange(change) }, transport,
        )
        val recovery = com.levi.pocketdj.mix.service.MixRecovery(com.levi.pocketdj.mix.service.EngineRecoveryPort(e, dj))
        val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
        ContextCompat.registerReceiver(
            app.appContext,
            object : android.content.BroadcastReceiver() {
                override fun onReceive(c: Context?, i: android.content.Intent?) = focus.onBecomingNoisy()
            },
            android.content.IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        e.onAudioStarted = { parkHandler.removeCallbacks(parkRunnable); ensureMediaService(); player.onAudioStarted(); focus.onAudioStarted() }
        e.onNowPlayingChanged = {
            // The parked mix was ejected / superseded before it ever sounded: stop being the preferred remote target.
            com.levi.pocketdj.mix.service.ParkedMixSession.withdrawIfGone(
                com.levi.pocketdj.playback.session.SessionSwitchboard.shared, player, e.hasParkedRestore, e.nowPlayingDeck != null,
            )
            // Q95/Q122: the Mix was ejected (no deck, nothing parked): nothing left to resume - stop being the session owner.
            com.levi.pocketdj.mix.service.MixSessionRetention.resignIfEjected(
                com.levi.pocketdj.playback.session.SessionSwitchboard.shared, player,
                hasLoadedDeck = e.nowPlayingDeck != null, hasParked = e.hasParkedRestore, mixWantsAudio = e.mixWantsAudio,
            )
            player.refresh(); focus.onTransportIdle()
            if (!e.mixWantsAudio) parkSinkSoon(15_000) else parkHandler.removeCallbacks(parkRunnable)
        }
        e.onSinkRouting = { ok -> mainHandler.post { recovery.onSinkRouting(ok) } }   // fires on the render thread
        e.onHeartbeat = { player.refresh(); recovery.silentPlayingCheck() }
        dj.onSkipCommandsEnabled = { player.refresh() }
    }

    // ======================================================================================
    // MIX-18: Now Playing Mix mini-panel (swap-on-touch ExoPlayer -> DSP) + Stem Lock
    // ======================================================================================

    private val npMain by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate) }
    @Volatile private var npInstalled = false

    /** ANS-SHELL-1: DSP engagement mirror (set from the engine's change hooks); one input of the heartbeat gate. */
    private val npEngaged = MutableStateFlow(false)
    /** Resign the npdsp MediaSession owner (set by [installNowPlayingDsp]). */
    @Volatile private var npReleaseSession: () -> Unit = {}
    /** Album/context extras + title/artist cached at engage (the controller's now-playing loses them once npdsp owns the session). */
    @Volatile private var npMeta: NpMeta? = null
    private class NpMeta(val songId: String, val title: String?, val artist: String?, val artworkUri: String?, val extras: android.os.Bundle)
    /** P2-MM-8: the metadata of a row the DSP is about to START on its growing file (consumed by the next engage). */
    @Volatile private var npMetaStaged: NpMeta? = null

    /** P2-MM-8: stage [item]'s card metadata + album/context extras for the growing-file engage that follows (the controller still mirrors another row). */
    fun stageGrowingMeta(item: com.levi.pocketdj.playback.sequencer.QueueItem, context: com.levi.pocketdj.playback.PlayContext) {
        val cat = app.catalogRepository.state.value.catalog
        val albumId = cat?.songsById?.get(item.id)?.albumId
        val album = albumId?.let { cat.albumsById[it] }
        val x = android.os.Bundle().apply {
            albumId?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_ALBUM_ID, it) }
            putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_SOURCE, context.source)
            context.contextId?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_CONTEXT_ID, it) }
            context.contextName?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_CONTEXT_NAME, it) }
        }
        npMetaStaged = NpMeta(item.id, item.title, item.artist, album?.artCandidates()?.firstOrNull(), x)
    }

    /** Drop staged growing metadata that no engage consumed (refused / superseded engage). */
    fun clearStagedGrowingMeta() { npMetaStaged = null }

    /**
     * P2-DJ-8: a DJ fade start advances the sequencer onto [item], which the DSP already plays. The DSP session player is the
     * ONE card writer, so its metadata + album/context extras become [item]'s NOW (the controller still mirrors the outgoing
     * row). Returns the undo for a refused advance (the outgoing's metadata comes back before the engine reverts).
     */
    fun djAdoptMeta(item: com.levi.pocketdj.playback.sequencer.QueueItem, context: com.levi.pocketdj.playback.PlayContext): () -> Unit {
        val before = npMeta
        stageGrowingMeta(item, context)
        npMeta = npMetaStaged
        npMetaStaged = null
        npDspEngine.onChanged?.invoke()
        return { npMeta = before; npDspEngine.onChanged?.invoke() }
    }

    /** The session-scoped Stem Lock carry; every change re-persists the durable session's `stemLock`. */
    val stemLockSession: com.levi.pocketdj.mix.nowplaying.StemLockSession by lazy {
        com.levi.pocketdj.mix.nowplaying.StemLockSession(onChanged = { persistStemLock() })
    }

    /** P2-FX-1: the session-scoped FX Lock carry; persisted through the sequencer's session extras (`fxLock`). */
    val fxLockSession: com.levi.pocketdj.mix.nowplaying.FxLockSession by lazy {
        val handler = android.os.Handler(android.os.Looper.getMainLooper())
        val persist = Runnable { app.playbackGraph.sequencer.sessionExtras.notifyChanged() }
        com.levi.pocketdj.mix.nowplaying.FxLockSession(onChanged = { debounced ->
            // A strength drag fires per tick: coalesce it (iOS 400 ms); a toggle persists at once.
            handler.removeCallbacks(persist)
            if (debounced) handler.postDelayed(persist, com.levi.pocketdj.mix.nowplaying.FxLock.PERSIST_DEBOUNCE_MS) else persist.run()
        })
    }

    /** Write the lock into the live durable-session snapshot (the SessionWriter supplier covers later saves). */
    private fun persistStemLock() {
        val store = app.playbackGraph.sessionStore
        val snap = store.currentSnapshot ?: return
        if (snap.sessionId != app.playbackGraph.sequencer.state.value.sessionId) return
        store.save(snap.copy(stemLock = stemLockSession.current.toSession()))
    }

    /** What the durable session writer persists (iOS omits the key when the lock is off). */
    fun stemLockForSession(): com.levi.pocketdj.playback.durable.SessionStemLock? =
        if (npInstalled) stemLockSession.current.toSession() else null

    private fun npNetwork(): com.levi.pocketdj.mix.nowplaying.NetworkClass =
        com.levi.pocketdj.mix.nowplaying.NetworkClass.current(
            app.appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? android.net.ConnectivityManager,
        )

    /**
     * DISK GUARD for every lane step (np-mix-mode §2.3): >= 1 GB free after the step and the temporary footprint
     * under the buffer cap; otherwise one `StorageManager.sweepForDiskGuard` frees temporary assets first.
     */
    private val npDiskGuard: com.levi.pocketdj.mix.nowplaying.DiskGuard by lazy {
        val storage = app.servicesGraph.storageManager
        val burns = app.servicesGraph.burnStore
        com.levi.pocketdj.mix.nowplaying.DiskGuard(
            freeBytes = { runCatching { app.appContext.filesDir.usableSpace }.getOrNull() },
            footprintBytes = { burns.temporaryFootprintBytes },
            capBytes = { app.playbackGraph.npMix.settings().bufferCapBytes },
            sweep = { target ->
                // A prune/sweep already running drops this pass (null): give it a moment, then ask once more.
                if (storage.sweepForDiskGuard(target) == null) {
                    kotlinx.coroutines.delay(1_500)
                    storage.sweepForDiskGuard(target)
                }
            },
        )
    }

    /** MIX-18: song-then-stems (V>D>O>B) prefetch lane over the shared stream loader + BurnStore. */
    val stemLockPrefetcher: com.levi.pocketdj.mix.nowplaying.StemLockPrefetcher by lazy {
        val burns = app.servicesGraph.burnStore
        com.levi.pocketdj.mix.nowplaying.StemLockPrefetcher(npMain).also { p ->
            p.network = { npNetwork() }
            p.diskGuard = { npDiskGuard.admit() }
            p.fetchSong = { step ->
                // A finished stream is adopted as an ordinary burn: the prefetch IS the download.
                val loader = mixStreamLoader
                val s = loader.open(step.id, step.title, step.artist, origin = com.levi.pocketdj.data.burns.AssetOrigin.Buffer)
                var ok = false
                if (s != null) {
                    // Bounded: a stalled rip must not park the single-lane prefetcher forever.
                    kotlinx.coroutines.withTimeoutOrNull(STEM_LOCK_FETCH_TIMEOUT_MS) {
                        while (true) {
                            if (s.isComplete) { ok = true; break }
                            if (s.failed || loader.stream(step.id) !== s) break
                            kotlinx.coroutines.delay(250)
                        }
                    }
                }
                ok
            }
            p.fetchStemPart = { id, part -> burns.burnStemPart(id, part, com.levi.pocketdj.data.burns.AssetOrigin.Buffer) }
            // An explicit Download of the same song in flight is never cancelled nor duplicated by the lane (P2-MM-5).
            p.pendingDownload = { step ->
                when (burns.items.value[step.id]?.state) {
                    com.levi.pocketdj.data.burns.BurnState.DOWNLOADING -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.PendingDownload.DOWNLOADING
                    com.levi.pocketdj.data.burns.BurnState.READY -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.PendingDownload.READY
                    else -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.PendingDownload.OTHER
                }
            }
            p.requestRip = { id -> requestRipAhead(id) }
            p.requestStemify = { id -> npMain.launch { runCatching { app.ripJobTracker.stemify(id) } } }
            // Posted (NOT Main.immediate): a step that finishes without suspending must never re-plan re-entrantly.
            val replanHandler = android.os.Handler(android.os.Looper.getMainLooper())
            p.onStepFinished = { step, ok ->
                replanHandler.post {
                    replanStemLock()
                    app.playbackGraph.npMix.coordinator.onStepFinished(step, ok) // P2-MM-5: the playing row's song landing hands off
                    app.playbackGraph.npMix.refreshAppleMusicHandOff() // P2-MM-9: an Apple Music row's local copy may have landed
                }
            }
        }
    }

    /** P2-MM-10: rule-A facts for [q] right now (unmemoized - the dot must agree with the start). */
    private fun ruleAFacts(q: com.levi.pocketdj.playback.sequencer.QueueItem): com.levi.pocketdj.playback.npmix.EditionSubstitution.Facts {
        val burns = app.servicesGraph.burnStore
        fun available(id: String) = burns.hasLocalFile(id) || app.ripsRepository.entry(id) != null
        return com.levi.pocketdj.playback.npmix.EditionSubstitution.Facts(
            wantedAvailable = available(q.resolveId),
            baseAvailable = available(q.id),
            baseHasStems = burns.stemPartsBurned(q.id).isNotEmpty() || burns.stemsRemote(q.id),
        )
    }

    /** The base id rule A substitutes for [q] now, or null. */
    private fun ruleASubstitute(q: com.levi.pocketdj.playback.sequencer.QueueItem, cleanOnly: Boolean): String? =
        com.levi.pocketdj.playback.npmix.EditionSubstitution.substitute(q, stemLockSession.current, cleanOnly, ruleAFacts(q))

    /** The Apple Music catalog id of [songId] (null = no Apple Music identity; off-catalog `amrec_` rows are CATALOG_ONLY, not here). */
    private fun appleMusicIdOf(songId: String): String? =
        app.catalogRepository.state.value.catalog?.songsById?.get(songId)?.appleMusicId?.takeIf { it.isNotBlank() }

    /**
     * P2-MM-9 rip-ahead: ask the user's rip server to capture an Apple-Music-only row (fire-and-forget; the plan
     * already limits it to the next [com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.RIP_AHEAD] rows). Never for
     * the playing row and never outside the playback rip window; the queued job is tracked in the window so a skip
     * cancels it ([com.levi.pocketdj.playback.sequencer.SetlistSequencer.notePlaybackRipQueued]).
     */
    private fun requestRipAhead(songId: String) {
        val seq = app.playbackGraph.sequencer
        val st = seq.state.value
        val rows = st.queue.map { com.levi.pocketdj.playback.health.PlaybackRipWindow.Row(it.id, it.resolveId) }
        if (!st.isRunning || !com.levi.pocketdj.playback.health.PlaybackRipWindow.allowsAhead(songId, rows, st.index)) return
        if (!app.playbackController.ripServerConfigured) return
        val row = st.queue.firstOrNull { it.id == songId || it.resolveId == songId } ?: return
        val amId = appleMusicIdOf(row.id) ?: return
        npMain.launch {
            runCatching {
                app.ripServerClient.requestRip(songId, row.title, row.artist.orEmpty(), amId, row.lengthMs?.toInt())
                seq.notePlaybackRipQueued(songId)
            }
        }
    }

    /**
     * Re-plan the prefetch lane from the live queue. Mix Mode OFF (or suspended / held): the Stem Lock plan, exactly
     * as before (lock on + stems carried + a running, non-held run). Mix Mode buffering (P2-MM-5): the generalised
     * [com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.plan] over the window `npMixBufferAhead`.
     */
    fun replanStemLock() {
        val pf = stemLockPrefetcher
        val seq = app.playbackGraph.sequencer
        val st = seq.state.value
        app.playbackGraph.npMix.refreshAppleMusicHandOff() // P2-MM-9: the row's backend / local copy may have changed
        val carry = stemLockSession.current
        val mix = app.playbackGraph.npMix
        val buffering = mix.coordinator.buffering
        val fxWants = fxLockSession.current.wantsFX
        if (!(carry.wantsStems || fxWants || buffering) || !st.isRunning || st.isHeldForResume || st.current == null) { pf.cancelAll(); return }
        val burns = app.servicesGraph.burnStore
        val loader = mixStreamLoader
        val net = npNetwork()
        fun isStudioOrProfile(id: String) = com.levi.pocketdj.data.rips.PlayResolver.isStudioId(id) || com.levi.pocketdj.data.profile.ProfileSourceStore.isProfileSongId(id)
        val cleanOnlyRun = seq.cleanOnlyProvider(st.sourceSetlistId)
        fun track(q0: com.levi.pocketdj.playback.sequencer.QueueItem, isCurrent: Boolean = false): com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track {
            // P2-MM-10 rule A: the lane fetches (and the dots key on) the file the row WILL play - the base cut when substituted.
            val audio = com.levi.pocketdj.playback.npmix.EditionSubstitution.laneAudioId(
                q0, isCurrent, if (isCurrent) null else ruleASubstitute(q0, cleanOnlyRun),
            )
            val q = if (audio == q0.resolveId) q0 else q0.copy(resolveId = audio)
            val local = burns.hasLocalFile(q.resolveId) || loader.stream(q.resolveId)?.isComplete == true
            // The PLAYING row is fetched when it can hand off: a presigned rip stream (no live capture). P2-MM-9: an Apple
            // Music row that is ripped fetches too - its local copy is what the first control touch hands off to.
            val fetchable = loader.canStream(q.resolveId)
            return com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track(
                songId = q.id, audioId = q.resolveId, title = q.title, artist = q.artist.orEmpty(),
                songLocal = local, songFetchable = fetchable,
                stemsLocal = burns.stemPartsBurned(q.id), stemsRemote = burns.stemsRemote(q.id),
                source = when {
                    isStudioOrProfile(q.id) -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.STUDIO_OR_PROFILE
                    local -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.LOCAL
                    com.levi.pocketdj.data.jukebox.JukeboxAppleMusicMatch.storeIdOf(q.id) != null ->
                        com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.CATALOG_ONLY
                    loader.canStream(q.resolveId) -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.RIPPED
                    // P2-MM-9: an Apple-Music-only row (an AM identity, no rip yet): rip-ahead asks the user's rip server for it.
                    appleMusicIdOf(q.id) != null -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.APPLE_MUSIC_ONLY
                    else -> com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Track.Source.UNAVAILABLE
                },
            )
        }
        val engaged = st.current?.takeIf { npDspEngine.isEngaged && npDspEngine.engagedSongId == it.id }
        if (!buffering) {
            // Mix Mode off: the Stem Lock plan (byte for byte); an FX Lock carrying an effect adds the next songs (no stems).
            pf.apply(
                com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.plan(
                    com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Input(
                        current = engaged?.let { track(it) },
                        upcoming = st.upcomingPlayable.take(STEM_LOCK_WINDOW).map { track(it) },
                        stemLock = carry, network = net, stemLockWindow = STEM_LOCK_WINDOW,
                        currentStemsPartial = engaged != null, fxLockSongs = fxWants,
                    ),
                ),
            )
            return
        }
        val cfg = mix.settings()
        val ahead = maxOf(STEM_LOCK_WINDOW, cfg.bufferAhead)
        val cur = st.current!!
        val plan = com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.plan(
            com.levi.pocketdj.mix.nowplaying.NowPlayingPrefetcher.Input(
                current = track(cur, isCurrent = true).takeIf { !isStudioOrProfile(cur.id) },
                upcoming = st.upcomingPlayable.filterNot { isStudioOrProfile(it.id) }.take(ahead).map { track(it) },
                stemLock = carry,
                mixMode = com.levi.pocketdj.mix.nowplaying.NpMixModeState(enabled = true),
                network = net,
                window = cfg.bufferAhead,
                stemLockWindow = STEM_LOCK_WINDOW,
                cellular = cfg.cellular,
                currentStemsPartial = engaged != null,
                currentStemsWanted = engaged != null && npDspEngine.stemMode,
                fxLockSongs = fxWants,
                // P2-MM-9: Android has no catalog-owner identity - rip-ahead / cloud stem requests are gated on "a rip server
                // is configured" (each user runs their own rip server; Settings > Import server has a URL + token).
                isRipServerConfigured = app.playbackController.ripServerConfigured,
            ),
        )
        pf.apply(plan)
        mix.coordinator.noteLanePlan(cur.id, plan.steps, net.raw)
    }

    /** MIX-18: the single-deck DSP engine over the shared Mix graph (its own sink; never the Mix tab's). */
    val npDspEngine: com.levi.pocketdj.mix.nowplaying.NowPlayingDspEngine by lazy {
        val audio = app.appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val burns = app.servicesGraph.burnStore
        com.levi.pocketdj.mix.nowplaying.NowPlayingDspEngine(
            sinkFactory = { com.levi.pocketdj.studio.audio.StudioOutputs.createPlayback(audio) { NPLog.lane(NPLog.MIX, it) } },
            opener = MixSourceOpener { f ->
                val d = runCatching { Mp3Decoder(f) }.getOrNull()
                if (d == null || d.totalFrames <= 0) { runCatching { d?.close() }; null } else d
            },
            runner = VoiceRunner { v -> val p = VoicePump(v, "pdj-npdsp").start(); AutoCloseable { p.stopAndJoin() } },
            stemSource = object : com.levi.pocketdj.mix.nowplaying.DspStemSource {
                override fun localParts(songId: String) = burns.localStemPartFiles(songId).orEmpty()
                override fun obtainable(songId: String) = burns.stemsRemote(songId)
                override suspend fun fetch(songId: String, parts: List<String>): Boolean =
                    parts.sortedBy { com.levi.pocketdj.mix.nowplaying.StemLock.partPriority.indexOf(it).let { i -> if (i < 0) Int.MAX_VALUE else i } }
                        .all { burns.burnStemPart(songId, it) }
            },
            scope = npMain,
        )
    }

    private val npHostLazy = lazy {
        val controller = app.playbackController
        val seq = app.playbackGraph.sequencer
        val resolver = com.levi.pocketdj.data.profile.ProfileMixTrackResolver(app.studioGraph.profileAudio, BurnStoreTrackResolver(app.servicesGraph.burnStore))
        val ports = object : com.levi.pocketdj.mix.nowplaying.DspHostPorts {
            override val currentSongId: String? get() = seq.state.value.let { if (it.isRunning) it.currentSongId else null }
            override val currentTitle: String? get() = controller.nowPlaying.value?.title
            override val currentArtist: String? get() = controller.nowPlaying.value?.artist
            override val currentArtworkUri: String? get() = null
            override val heldForResume: Boolean get() = seq.state.value.isHeldForResume
            override val mixSessionActive: Boolean get() = com.levi.pocketdj.screens.nowplaying.NowPlayingSeams.mixSessionActive
            override val appleMusicActive: Boolean get() = controller.isAppleMusicActive
            override fun resolve(songId: String) = resolver.resolve(songId)
            // The QUEUE row's clipped length (never the controller's now-playing, which may still be the previous row).
            override fun windowLengthMs(songId: String): Long {
                val len = seq.state.value.current?.takeIf { it.id == songId }?.lengthMs ?: 0L
                // An analog song ends at its end on the record (edited / detected + grace), not startMs + catalog length.
                val start = resolver.resolve(songId)?.takeIf { !it.isCut }?.startMs?.toLong() ?: return len
                val end = app.ripsRepository.analogEndMs(songId, start, len) ?: return len
                return if (end > start) end - start else len
            }
            override val loadedSongId: String? get() = controller.nowPlaying.value?.songId
            override val playWanted: Boolean get() = !seq.discriminator.pausedByListener
            override fun engineEnded() { npReleaseSession() }
            override suspend fun positionMs(): Long = controller.currentPositionMs()
            override val exoPlaying: Boolean get() = controller.nowPlaying.value?.isPlaying == true
            override fun advanceAfterEnd(songId: String) { seq.handleEnded(songId) }
            override fun log(line: String) = NPLog.lane(NPLog.NP, line)
            // P2-MM-8: Mix Mode's buffer covers the playing presigned stream -> the first touch moves it onto the growing file.
            override fun growingTouchReady(songId: String): Boolean =
                app.playbackGraph.npMix.growing.touchReady() && seq.state.value.current?.id == songId
            override suspend fun engageGrowingFromStream(songId: String, play: Boolean): Boolean =
                seq.state.value.current?.id == songId && app.playbackGraph.npMix.growing.engageFromStream(play)
            // P2-MM-9: an Apple Music row with a local copy hands off to the DSP on the first control touch.
            override fun appleMusicHandOffReady(songId: String): Boolean =
                app.playbackGraph.npMix.appleMusicHandOff.ready() && seq.state.value.current?.id == songId
            override suspend fun handOffFromAppleMusic(songId: String, play: Boolean): Boolean =
                seq.state.value.current?.id == songId && app.playbackGraph.npMix.appleMusicHandOff.handOff(play)
        }
        com.levi.pocketdj.mix.nowplaying.NowPlayingDspHost(npDspEngine, stemLockSession, ports, replan = { replanStemLock() }, fxLock = fxLockSession)
    }

    /** MIX-18: the panel's host (engage / stem-lock apply / ui state). */
    val npDspHost: com.levi.pocketdj.mix.nowplaying.NowPlayingDspHost get() = npHostLazy.value

    /**
     * MIX-18: install the Now Playing DSP: the panel into [com.levi.pocketdj.screens.nowplaying.NowPlayingSeams.dspSlot],
     * the session player (a TransportOwner `npdsp`: ONE MediaSession, never a second card), the sequencer
     * observers (track start -> Stem Lock apply, new session -> clear, held restore -> restore the lock) and
     * the 4 Hz heartbeat. Idempotent; called once at launch.
     */
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    fun installNowPlayingDsp() {
        if (npInstalled) return
        npInstalled = true
        try { installNowPlayingDspImpl() } catch (t: Throwable) { npInstalled = false; throw t }
    }

    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    private fun installNowPlayingDspImpl() {
        val host = npDspHost
        val engine = npDspEngine
        val controller = app.playbackController
        val seq = app.playbackGraph.sequencer
        val lock = stemLockSession
        val ctx = app.appContext
        seq.sessionExtras.register(fxLockSession)   // P2-FX-1: `fxLock` rides the durable session
        // P2-MM-10 Stem Lock rule A: a vocals-muted lock plays the base cut for an un-ripped preference edition.
        seq.editionSubstituter = { q, cleanOnly ->
            ruleASubstitute(q, cleanOnly)?.also {
                com.levi.pocketdj.mix.nowplaying.NpMixMode.log(com.levi.pocketdj.playback.npmix.EditionSubstitution.logLine(q, "start", it))
            }
        }

        val port = object : com.levi.pocketdj.mix.nowplaying.NowPlayingDspPort {
            override fun card(): com.levi.pocketdj.mix.service.MixCard? {
                val id = engine.engagedSongId ?: return null
                val meta = npMeta?.takeIf { it.songId == id }
                val dur = engine.durationSec
                return com.levi.pocketdj.mix.service.MixCard(
                    songId = id, title = meta?.title ?: id, artist = meta?.artist.orEmpty(),
                    artworkUri = meta?.artworkUri,
                    durationMs = if (dur > 0) (dur * 1000).toLong() else null,
                    positionMs = (engine.currentTimeSec * 1000).toLong(), rate = engine.rate.toFloat(),
                )
            }
            override val isPlaying get() = engine.isPlaying
            override val hasSounded get() = engine.hasStarted
            override val isBuffering get() = engine.isBuffering
            override fun play() = engine.play()
            override fun pause() = engine.pause()
            override fun skipNext() { npMain.launch { controller.next() } }
            override fun skipNextRemote() { npMain.launch { controller.next(fast = true) } }
            override fun skipPrevious() { npMain.launch { controller.previous() } }
            override fun release() { engine.disengage(); host.refresh() }
            override fun seekTo(positionMs: Long) { engine.seekTo(positionMs / 1000.0) }
            override fun extras(): android.os.Bundle? = npMeta?.takeIf { it.songId == engine.engagedSongId }?.extras
        }
        val player = com.levi.pocketdj.mix.nowplaying.NowPlayingDspSessionPlayer(android.os.Looper.getMainLooper(), port)
        npReleaseSession = { player.released() }
        // Final review: the DSP engine owns its own sink, so it needs the Mix's focus + becoming-noisy policy
        // (the paused ExoPlayer's focus callbacks reach a player that is already paused).
        val audio = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        lateinit var npFocus: com.levi.pocketdj.mix.service.MixFocusMachine
        val npTransport = object : com.levi.pocketdj.mix.service.FocusTransport {
            override val isRunning get() = engine.isPlaying
            override val isOwner get() = com.levi.pocketdj.playback.session.SessionSwitchboard.shared.isActive(player)
            override fun remotePause() = engine.pause()
            override fun remotePlay() = engine.play()
            override fun pauseBoth() = engine.pause()
        }
        npFocus = com.levi.pocketdj.mix.service.MixFocusMachine(
            com.levi.pocketdj.mix.service.AndroidFocusSystem(audio) { change -> npFocus.onFocusChange(change) }, npTransport,
        )
        ContextCompat.registerReceiver(
            ctx,
            object : android.content.BroadcastReceiver() {
                override fun onReceive(c: Context?, i: android.content.Intent?) = npFocus.onBecomingNoisy()
            },
            android.content.IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        // Snapshot the playing row's metadata while the controller still mirrors ExoPlayer, then claim the
        // session BEFORE the voice starts (ExoPlayer pauses silently; remote Play routes to the engine even
        // when the swap was made while paused).
        engine.onEngaged = {
            val np = controller.nowPlaying.value
            val id = np?.songId
            val staged = npMetaStaged
            if (staged != null) {
                // P2-MM-8: a growing start - the controller still mirrors the PREVIOUS row (or nothing); the row's own metadata was staged.
                npMetaStaged = null
                npMeta = staged
            } else if (np != null && id != null) {
                val x = android.os.Bundle().apply {
                    np.albumId?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_ALBUM_ID, it) }
                    putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_SOURCE, np.context.source)
                    np.context.contextId?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_CONTEXT_ID, it) }
                    np.context.contextName?.let { putString(com.levi.pocketdj.playback.PlaybackContract.EXTRA_CONTEXT_NAME, it) }
                }
                val art = np.albumId?.let { a -> app.catalogRepository.state.value.catalog?.albumsById?.get(a)?.artCandidates()?.firstOrNull() }
                npMeta = NpMeta(id, np.title, np.artist, art, x)
            }
            ensureMediaService(); player.claim()
        }
        engine.onDisengaged = { npEngaged.value = false; player.released(); npFocus.onTransportIdle() }
        engine.onAudioStarted = {
            ensureMediaService(); player.onAudioStarted(); npFocus.onAudioStarted()
            app.playbackGraph.npMix.growing.onDspAudioStarted() // P2-MM-8: first sound of a growing-file start / touch hand-off
            app.playbackGraph.npMix.appleMusicHandOff.onDspAudioStarted() // P2-MM-9: closes the Apple Music hand-off's dead-air transition
        }
        val chained = engine.onChanged
        // Final review recheck: onAudioStarted fires once per engagement, so a resume after a user pause (which
        // abandoned the focus) must re-request it here; idle otherwise.
        engine.onChanged = {
            chained?.invoke(); player.refresh()
            npEngaged.value = engine.isEngaged
            if (engine.isPlaying) npFocus.onAudioStarted() else npFocus.onTransportIdle()
        }

        com.levi.pocketdj.screens.nowplaying.NowPlayingSeams.dspSlot = {
            com.levi.pocketdj.screens.nowplaying.NowPlayingDspPanel(host)
        }

        npMain.launch {
            var prevSession: String? = null
            var lastCur: String? = null
            seq.state.collect { st ->
                val sid = st.sessionId
                if (!st.isRunning) {
                    if (prevSession != null) { host.sessionEnded(); persistStemLock() }
                    prevSession = null
                    if (lastCur != null) { lastCur = null; host.onTrackStarted(null) }
                    return@collect
                }
                if (sid != prevSession) {
                    // The FIRST observed session may be the restored one even when a latched remote play already
                    // un-held it: match on the persisted sessionId, held or not. Disk read stays off Main.
                    val persisted = if (prevSession == null) {
                        kotlinx.coroutines.withContext(Dispatchers.IO) {
                            app.playbackGraph.sessionStore.let { it.currentSnapshot ?: it.load() }
                        }?.takeIf { it.sessionId == sid }
                    } else null
                    if (persisted != null || st.isHeldForResume) {
                        lock.restore(persisted?.stemLock)
                        host.restoreFxStamp()
                    } else { host.sessionEnded(); persistStemLock() }   // a NEW session clears the lock
                    prevSession = sid
                }
                val cur = if (st.isHeldForResume) null else st.currentSongId
                if (cur != lastCur) { lastCur = cur; host.onTrackStarted(cur) } else replanStemLock()
            }
        }
        // ANS-SHELL-1: the 4 Hz heartbeat is flow-driven: it beats only while the DSP is engaged, a sequencer run
        // exists (a pending stem-lock carry is armed by a track start) or Mix is running; idle = zero wakeups.
        npMain.launch {
            var lastMix = false
            combine(npEngaged, seq.state.map { it.isRunning }.distinctUntilChanged(), mixEngine.ui.map { it.isRunning }.distinctUntilChanged()) { e, r, m ->
                NpHeartbeatGate.shouldBeat(engaged = e, runExists = r, mixRunning = m)
            }.distinctUntilChanged().collectLatest { beat ->
                if (!beat) {
                    // Settle the Mix flag once on the way down so the panel never keeps a stale "Mix active".
                    if (lastMix) { lastMix = false; com.levi.pocketdj.screens.nowplaying.NowPlayingSeams.mixSessionActive = false; host.refresh() }
                    return@collectLatest
                }
                while (true) {
                    val mixNow = deckExtras != null && mixEngine.isRunning
                    if (mixNow != lastMix) { lastMix = mixNow; com.levi.pocketdj.screens.nowplaying.NowPlayingSeams.mixSessionActive = mixNow; host.refresh() }
                    host.heartbeat()
                    host.carryIfReady()
                    kotlinx.coroutines.delay(250)
                }
            }
        }
        // A Mix session starting takes the audio from the DSP engine (one audio owner): the switchboard
        // pauses it via TransportOwner.pauseForHandoff; nothing else to do here.
        @Suppress("UNUSED_VARIABLE") val unused = ctx
    }

    /**
     * MIX-7: crate -> loadables. `streamable` is wired to the stream loader so a ripped-but-not-burned
     * song is loadable (STREAMING MODE).
     */
    val mixResolver: MixResolver by lazy {
        MixResolver(CatalogResolverSources(app), streamable = { mixStreamLoader.streamableInPrinciple(it) })
    }

    /** The Auto-DJ seam over the engine; the Auto-DJ package fills [EngineAutoMixHost]'s hooks. */
    val autoMixHost: EngineAutoMixHost by lazy {
        EngineAutoMixHost(mixEngine, mixStreamLoader).also { h ->
            val dj = autoDj
            h.insertHook = { item, placement ->
                dj.autoQueueInsert(
                    item,
                    if (placement == AutoPlacement.RANDOM) com.levi.pocketdj.data.jukebox.JukeboxDecisionAction.RANDOM
                    else com.levi.pocketdj.data.jukebox.JukeboxDecisionAction.END,
                )
            }
            h.startHook = { items, shuffled, lead, fade, label -> dj.startAutoMix(items, shuffled, lead, fade, label) }
            h.labelProvider = { dj.sourceLabel }
            h.upcomingProvider = { dj.autoUpcoming.map { it.songId } }
            h.startPendingProvider = { dj.startPending }
        }
    }

    /** MIX-7: app-scoped collection pull for the Mix tab (survives leaving the tab). */
    val collectionMixDownloader: CollectionMixDownloader get() = downloaderLazy.value

    /** The pull state if the downloader already exists; never builds it (car connect must not materialize Mix). */
    fun downloadStateIfBuilt(): com.levi.pocketdj.mix.download.MixDownloadState? =
        if (downloaderLazy.isInitialized()) downloaderLazy.value.state.value else null

    private val downloaderLazy = lazy {
        val burns = app.servicesGraph.burnStore
        val ripsRepo = app.ripsRepository
        val catalog = { app.catalogRepository.state.value.catalog }
        CollectionMixDownloader(
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
            burns = BurnStoreMixBurns(burns, app.servicesGraph.transfers) { id -> app.studioGraph.profileAudio.hasLocalAsset(id) },
            rips = RipsMixRips(ripsRepo, app.ripServerClient, app.servicesGraph.ripCoordinator),
            host = autoMixHost,
        ).also { d ->
            d.resolveRipIds = { mixResolver.memberIds(it) }
            d.resolveLoadables = { mixResolver.loadables(it) }
            d.resolveSourceName = { src ->
                when (src) {
                    is com.levi.pocketdj.mix.model.MixSource.Pocket -> app.collections.pocket(src.value)?.name
                    is com.levi.pocketdj.mix.model.MixSource.Playlist -> app.collections.playlist(src.value)?.name
                    is com.levi.pocketdj.mix.model.MixSource.Setlist -> app.collections.setlist(src.value)?.name
                }
            }
            d.declaredMemberCount = { declaredMemberCount(app, it) }
            d.catalogIsLoading = { app.catalogRepository.state.value.phase.let { p -> p == com.levi.pocketdj.data.catalog.CatalogRepository.Phase.Loading || p == com.levi.pocketdj.data.catalog.CatalogRepository.Phase.Idle } }
            // The one-audio-owner rule: a background landing / catalog event never starts a mix over Now Playing.
            d.otherAudioActive = { app.playbackController.nowPlaying.value?.isPlaying == true }
            d.catalogSongCount = { catalog()?.songsById?.size ?: 0 }
            d.songLengthSeconds = { id -> catalog()?.songsById?.get(id)?.length?.takeIf { it > 0 }?.let { it / 1000.0 } }
            d.songTitleArtist = { id -> catalog()?.songsById?.get(id)?.let { it.name to it.artist } ?: (id to "") }
            // Songs that landed while a fresh start was pending join the mix the moment it starts.
            autoDj.onDeferredStartFinished = { d.noteAutoStartFinished() }
            autoDj.otherAudioActive = { app.playbackController.nowPlaying.value?.isPlaying == true }
            // Catalog re-resolve: members that resolved late join the lanes (and a running mix) without a re-pick.
            app.appScope.launch(Dispatchers.Main.immediate) {
                app.catalogRepository.state.map { it.catalog }.distinctUntilChanged { x, y -> x === y }
                    .collect { if (it != null) d.catalogDidChange() }
            }
            // A new credits list changes which songs a crate (and a running auto-mix) may use: re-decide the crate
            // membership. The first emission is the list as it stands when this starts, so it is skipped.
            app.appScope.launch(Dispatchers.Main.immediate) {
                app.blackArtistCredits.state.map { it.credits }.distinctUntilChanged().drop(1)
                    .collect { d.catalogDidChange() }
            }
        }
    }

    /** The Mix shell's ports over the engine / downloader / collections (shared by the tab and [mixFacade]). */
    private val portsLazy = lazy {
        val engine = mixEngine
        val dj = autoDj
        val hydrator = mixDeckExtras.hydrator
        val enginePort = object : com.levi.pocketdj.screens.mix.MixEnginePort {
            override val autoMixing get() = engine.autoMixing
            override val isRunning get() = engine.isRunning
            override val autoStartPending get() = dj.startPending
            override var autoEnabled: Boolean
                get() = dj.enabled
                set(v) = dj.setAutoEnabled(v)
            override val autoUi get() = dj.ui
            override fun startAutoMix(items: List<AutoMixItem>, shuffled: Boolean, lead: Double, fade: Double, label: String?) =
                dj.startAutoMix(items, shuffled, lead, fade, label)
            override fun skipToNext(fadeSeconds: Double) = dj.skipToNext(fadeSeconds)
            override fun pauseAuto() = dj.pauseAuto()
            override fun resumeAuto() = dj.resumeAuto()
            override fun stopAutoMix() = dj.stopAutoMix()
            override fun setFXGlide(on: Boolean) = dj.setFXGlide(on)
            override fun setMixGlide(on: Boolean) = dj.setMixGlide(on)
            override fun prepare() = engine.prepare()
            override fun materializePendingRestore() = engine.materializePendingRestoreIfNeeded()
            override fun setCueOnRight(right: Boolean) = engine.setCueOnRight(right)
            override fun setBeatPulseEnabled(on: Boolean) = hydrator.setBeatPulseEnabled(on)
            override fun setMixGlideSeconds(seconds: Double) = dj.setMixGlideSeconds(seconds)
            override fun setSkipFadeSeconds(seconds: Double) = dj.setSkipFadeSeconds(seconds)
        }
        val downloader = collectionMixDownloader
        val downloadPort = object : com.levi.pocketdj.screens.mix.MixDownloadPort {
            override val isActive get() = downloader.isActive
            override fun begin(sources: List<com.levi.pocketdj.mix.model.MixSource>) = downloader.begin(sources)
            override fun noteAutoStarted(initialIds: Set<String>, lead: Double, fade: Double, label: String?, shuffled: Boolean) =
                downloader.noteAutoStarted(initialIds, lead, fade, label, shuffled)
            override fun handleMixLeave(engineActive: Boolean) = downloader.handleMixLeave(engineActive)
        }
        val resolver = mixResolver
        val cratePort = object : com.levi.pocketdj.screens.mix.MixCratePort {
            override fun loadables(source: com.levi.pocketdj.mix.model.MixSource) = resolver.loadables(source)
            override suspend fun ensureLoaded() {
                if (app.catalogRepository.state.value.catalog != null) return
                app.catalogRepository.loadIfNeeded()
                kotlinx.coroutines.withTimeoutOrNull(15_000) { app.catalogRepository.state.first { it.catalog != null } }
            }
            override fun name(source: com.levi.pocketdj.mix.model.MixSource): String? = when (source) {
                is com.levi.pocketdj.mix.model.MixSource.Pocket -> app.collections.pocket(source.value)?.name
                is com.levi.pocketdj.mix.model.MixSource.Playlist -> app.collections.playlist(source.value)?.name
                is com.levi.pocketdj.mix.model.MixSource.Setlist -> app.collections.setlist(source.value)?.let { it.name ?: "Set list" }
            }
        }
        Triple(enginePort, downloadPort, cratePort)
    }

    /** MIX-14: the Mix tab's state holder, app-scoped so crate selections survive tab switches and rotation. */
    val mixViewModel: com.levi.pocketdj.screens.mix.MixViewModel by lazy {
        val (enginePort, downloadPort, cratePort) = portsLazy.value
        com.levi.pocketdj.screens.mix.MixViewModel(
            engine = enginePort, downloads = downloadPort, crates = cratePort,
            settingsFlow = app.settings.mixSettingsFlow(),
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
        )
    }

    // ---- MIX-16: integrations ------------------------------------------------------------------

    private val mainScope by lazy { CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate) }

    /**
     * Mix plays -> History: `onSongPlayed` emits a `source = "mix"` [com.levi.pocketdj.playback.PlayStarted]
     * (contextName = the crate label) and maps deck -> event; `onDeckTrackEnded` writes the listened fraction
     * and the <50 % skip verdict (iOS `MixPlayOutcomeBridge`).
     */
    private fun installOutcomeBridge(e: MixEngine) {
        val history by lazy { com.levi.pocketdj.data.history.PlayHistoryStore.get(app.appContext) }
        val bridge = com.levi.pocketdj.mix.engine.MixPlayOutcomeBridge(
            emit = { ev -> com.levi.pocketdj.playback.PlayEventBus.emit(ev) },
            findEvent = { songId, atMs, final ->
                com.levi.pocketdj.mix.engine.MixPlayOutcomeBridge.pickEvent(
                    history.events, songId, atMs, final,
                    id = { ev -> ev.id }, song = { ev -> ev.songId }, playedAt = { ev -> ev.playedAt },
                    local = { ev -> !history.isFromAnotherDevice(ev) },
                )
            },
            noteListened = { id, f -> history.noteListened(id, f) },
            markSkipped = { id -> history.markSkipped(id) },
            wasSkipped = { id -> history.events.lastOrNull { ev -> ev.id == id }?.wasSkipped == true },
            noteSkip = { id ->
                app.appScope.launch(Dispatchers.IO) {
                    app.servicesGraph.playStats.noteSkipped(com.levi.pocketdj.data.edition.SongVariant.baseId(id))
                }
            },
            trackInfo = { d -> e.loaded(d)?.let { t -> t.title to t.artist } },
            contextLabel = { autoDjInst?.takeIf { it.isMixing }?.sourceLabel ?: mixSessions.currentName },
            contextId = { mixSessions.currentId },
            originOf = { id -> autoDjInst?.originCollectionIdFor(id) },
            pocketRunTag = { id, label -> app.pocketsGraph.runStore.mixTag(id, label) },
            // The store records off the bus asynchronously: poll briefly, then fall back to the collapsed row.
            resolveAsync = { attempt ->
                mainScope.launch {
                    repeat(RESOLVE_ATTEMPTS) { if (attempt(false)) return@launch; kotlinx.coroutines.delay(RESOLVE_STEP_MS) }
                    attempt(true)
                }
            },
        )
        e.onSongPlayed = bridge::onSongPlayed
        e.onDeckTrackEnded = bridge::onDeckTrackEnded
    }

    /** The running auto mix as the jukebox sees it; null until the engine exists (never builds it). */
    private val jukeboxPort = object : com.levi.pocketdj.data.jukebox.MixJukeboxPort {
        private val dj get() = autoDjInst
        override val autoMixing: Boolean get() = dj?.isMixing == true
        override val isRunning: Boolean get() = dj?.engine?.isRunning == true
        override val onAir: com.levi.pocketdj.data.jukebox.MixJukeboxPort.OnAir?
            get() {
                val d = dj ?: return null
                val track = d.onAirTrack ?: return null
                val deck = when {
                    d.isMixing -> d.liveDeck
                    d.engine.isPlaying(com.levi.pocketdj.mix.model.Deck.A) -> com.levi.pocketdj.mix.model.Deck.A
                    else -> com.levi.pocketdj.mix.model.Deck.B
                }
                val dur = d.engine.duration(deck)
                return com.levi.pocketdj.data.jukebox.MixJukeboxPort.OnAir(
                    songId = track.songId, title = track.title, artist = track.artist,
                    positionMs = (d.engine.position(deck) * 1000).toLong(),
                    durationMs = if (dur > 0) (dur * 1000).toLong() else null,
                    buffering = d.onAirBuffering,
                )
            }
        override val upcoming get() = dj?.autoUpcoming.orEmpty()
        override val played get() = dj?.autoPlayed.orEmpty()
        override fun insert(item: AutoMixItem, action: com.levi.pocketdj.data.jukebox.JukeboxDecisionAction) {
            dj?.autoQueueInsert(item, action)
        }
    }

    /** MIX-16: ShellActions' Mix seam (Assistant / shortcuts / deep links). Cheap: nothing builds until used. */
    val mixFacade: com.levi.pocketdj.mix.MixFacadeImpl by lazy {
        com.levi.pocketdj.mix.MixFacadeImpl(
            starter = {
                val (enginePort, downloadPort, cratePort) = portsLazy.value
                com.levi.pocketdj.screens.mix.MixAutoStarter(enginePort, downloadPort, cratePort, pushSettings = enginePort)
            },
            settings = { app.settings.mixSettingsFlow().first() },
            isAutoMixing = { autoDjInst?.isMixing == true },
            isAutoPaused = { autoDjInst?.isPaused == true },
            // Lock-screen seam, on Main (the engine is Main-confined; the caller may be any thread).
            remotePause = { mainScope.launch { autoDjInst?.remotePause() } },
            remotePlay = { mainScope.launch { autoDjInst?.remotePlay() } },
            songLoadables = { ids -> mixResolver.loadables(ids) },
            startItems = { items, lead, fade, label -> autoDj.startAutoMix(items, false, lead, fade, label) },
            autoLabel = { autoDjInst?.takeIf { it.isMixing }?.sourceLabel },
            pushSettings = { st -> com.levi.pocketdj.mix.MixSettingsPush.pushAll(st, portsLazy.value.first) },
            releaseForNowPlaying = {
                // Never builds the Mix just to tear it down.
                if (downloaderLazy.isInitialized()) downloaderLazy.value.cancel()
                val dj = autoDjInst
                if (dj != null) {
                    if (dj.isMixing) dj.stopAutoMix() else if (mixEngine.isRunning) mixEngine.pauseBoth()
                }
            },
        )
    }

    init {
        // Jukebox <-> Mix: the app-scoped repository finds the Mix through this process-wide seam.
        com.levi.pocketdj.data.jukebox.MixJukeboxSeam.source = com.levi.pocketdj.data.jukebox.MixJukeboxSource(
            port = { jukeboxPort },
            isLoadable = { id -> app.servicesGraph.burnStore.localUrl(id) != null || mixStreamLoader.canStream(id) },
            // Fire-and-forget (never awaited under BurnStore's runLock). A ripped song burns now; an un-ripped
            // one records the durable burn-when-ripped intent (AppGraph drains it once the rip lands).
            requestBurn = { song ->
                app.appScope.launch(Dispatchers.IO) {
                    runCatching {
                        val bs = app.servicesGraph.burnStore
                        if (app.ripsRepository.entry(song.id) != null) {
                            bs.burn(listOf(com.levi.pocketdj.data.burns.BurnSong(song.id, song.name, song.artist)))
                        } else {
                            bs.burnWhenRipped(song.id, song.name, song.artist)
                        }
                    }
                }
            },
        )
    }

    private companion object {
        const val RESOLVE_ATTEMPTS = 20
        const val RESOLVE_STEP_MS = 50L
    }

    override val navEntries: List<com.levi.pocketdj.shell.NavEntry> get() = com.levi.pocketdj.screens.mix.MixRoutes.entries

    override val settingsSections: List<com.levi.pocketdj.shell.SettingsSection>
        get() = listOf(com.levi.pocketdj.screens.settings.sections.mixSection())

    // ON_STOP: both documents are flushed on the writer thread (no main wait); encode happens off the store locks.
    override val flushables: List<Flushable> = listOf(
        Flushable {
            // ON_STOP hand-off: the snapshots are taken under the store locks and encoded + written on the
            // writer thread, so the main looper never waits on mix disk work (the writers' version floor
            // still drops any older queued write).
            writerExecutor.execute {
                if (deckLazy.isInitialized()) deckLazy.value.flush()
                if (sessionsLazy.isInitialized()) sessionsLazy.value.flush()
            }
        },
    )

    /** Final review: recorded Mix sessions (reload on pull) and the live deck snapshot (file-only), iOS keys. */
    override val syncEntries: List<com.levi.pocketdj.shell.SyncEntry> = listOf(
        com.levi.pocketdj.shell.SyncEntry("mix-sessions", com.levi.pocketdj.mix.store.MixSessionStore.FILE_NAME,
            onPulled = { if (sessionsLazy.isInitialized()) mixSessions.reloadFromDisk(); false }),
        com.levi.pocketdj.shell.SyncEntry("mix-decks", MixDeckSessionStore.FILE_NAME),
    )

    override val resetHooks: List<ResetHook> = listOf(
        ResetHook {
            if (deckLazy.isInitialized()) deckLazy.value.clear()
            else File(app.appContext.filesDir, MixDeckSessionStore.FILE_NAME).delete()
            if (sessionsLazy.isInitialized()) sessionsLazy.value.clear()
            else File(app.appContext.filesDir, MixSessionStore.FILE_NAME).delete()
        },
    )
}

/** Resolves a song to its burned file (per-song cut preferred), analog window and beat grids. */
class BurnStoreTrackResolver(private val burns: BurnStore) : MixTrackResolver {
    override fun exists(songId: String): Boolean = burns.localUrlPreferringCut(songId) != null
    override fun resolve(songId: String): ResolvedTrack? {
        val h = burns.localUrlPreferringCut(songId) ?: return null
        val grid = burns.beatGrid(songId)
        val local = burns.localBeatGrid(songId)
        return ResolvedTrack(
            file = h.file, isCut = h.isCut,
            startMs = if (h.isCut) null else burns.startMs(songId)?.toInt(),
            gridBpm = grid?.bpm, firstDownbeatMs = grid?.firstDownbeatMs?.toInt(), steady = grid?.steady,
            beatsMs = local?.beatsMs?.takeIf { it.isNotEmpty() }, downbeatsMs = local?.downbeatsMs?.takeIf { it.isNotEmpty() },
        )
    }
}

/** Catalog + collections + burn-existence view for [MixResolver]. */
class CatalogResolverSources(private val app: AppGraph) : MixResolverSources {
    private fun catalog() = app.catalogRepository.state.value.catalog
    private fun cc(): CollectionCatalog? = catalog()?.let { c ->
        CollectionCatalog(c.songsById, c.albumsById, app.collections.pockets.associateBy { it.id })
    }
    override fun pocketSongIds(pocketId: String): List<String> =
        cc()?.resolvePocketSongs(pocketId, HashSet())?.map { it.id }.orEmpty()
    override fun playlistSongIds(playlistId: String): List<String> {
        val p = app.collections.playlist(playlistId) ?: return emptyList()
        return cc()?.songsInPlaylist(p)?.map { it.id }.orEmpty()
    }
    override fun setlist(setlistId: String): Setlist? = app.collections.setlist(setlistId)
    override fun song(songId: String): IndexSong? = catalog()?.songsById?.get(songId)
    override fun isOnDisk(songId: String): Boolean =
        app.servicesGraph.burnStore.localUrl(songId) != null || app.studioGraph.profileAudio.hasLocalAsset(songId)
    override fun cleanOnly(source: com.levi.pocketdj.mix.model.MixSource): Boolean = when (source) {
        is com.levi.pocketdj.mix.model.MixSource.Pocket -> app.collections.pocket(source.value)?.cleanOnly == true
        is com.levi.pocketdj.mix.model.MixSource.Playlist -> app.collections.playlist(source.value)?.cleanOnly == true
        is com.levi.pocketdj.mix.model.MixSource.Setlist -> false
    }
    override fun songsById(): Map<String, IndexSong> = catalog()?.songsById.orEmpty()
    override fun blackOnly(source: com.levi.pocketdj.mix.model.MixSource): Boolean = when (source) {
        is com.levi.pocketdj.mix.model.MixSource.Pocket -> app.collections.pocket(source.value)?.blackOnly == true
        is com.levi.pocketdj.mix.model.MixSource.Playlist -> app.collections.playlist(source.value)?.blackOnly == true
        is com.levi.pocketdj.mix.model.MixSource.Setlist -> app.collections.isCollectionBlack(source.value)
    }
    override fun blackCredits(): com.levi.pocketdj.data.edition.BlackArtistCredits = app.blackArtistCredits.state.value
    override fun blackOnlySession(): Boolean = app.playbackGraph.sequencer.blackOnlySession
}

/** iOS `CollectionsStore.declaredMemberCount(for:)`: members the collection declares, resolved or not. */
fun declaredMemberCount(app: AppGraph, src: com.levi.pocketdj.mix.model.MixSource): Int = when (src) {
    is com.levi.pocketdj.mix.model.MixSource.Pocket ->
        app.collections.pocket(src.value)?.let { it.songIds.size + it.albumIds.size + it.childPocketIds.size } ?: 0
    is com.levi.pocketdj.mix.model.MixSource.Playlist ->
        app.collections.playlist(src.value)?.let { p -> p.sequences.sumOf { countLeaves(it) } } ?: 0
    is com.levi.pocketdj.mix.model.MixSource.Setlist ->
        app.collections.setlist(src.value)?.tracks?.count { it.isText != true && it.songId.isNotEmpty() } ?: 0
}

private fun countLeaves(n: com.levi.pocketdj.data.collections.PlaylistNode): Int = when (n.kind) {
    com.levi.pocketdj.data.collections.PlaylistNode.Kind.SEQUENCE -> n.children.orEmpty().sumOf { countLeaves(it) }
    com.levi.pocketdj.data.collections.PlaylistNode.Kind.SONG,
    com.levi.pocketdj.data.collections.PlaylistNode.Kind.ALBUM,
    com.levi.pocketdj.data.collections.PlaylistNode.Kind.POCKET -> 1
    else -> 0
}

class BurnStoreMixBurns(
    private val burns: BurnStore,
    private val transfers: com.levi.pocketdj.data.transfers.TransferCoordinator,
    /** ANS-STU-7: `pdj_` profile items are on disk by definition (never burned/ripped). */
    private val profileOnDisk: (String) -> Boolean = { false },
) : MixDownloadBurns {
    override fun isOnDisk(songId: String) = burns.localUrl(songId) != null || profileOnDisk(songId)
    override val userBurnActive: Boolean get() = burns.loopActive
    override suspend fun burn(songId: String, title: String, artist: String) {
        burns.burn(listOf(BurnSong(songId, title, artist)))
    }
    override fun pin(songIds: Collection<String>, reason: String) { burns.pin(songIds, reason) }
    override fun status(songId: String): MixBurnStatus? =
        burns.items.value[songId]?.let { MixBurnStatus(it.state, it.error, it.bytes) }
    override fun requestStop() = burns.requestStop()
    override fun cancelTransfers(songIds: Collection<String>) = burns.cancelTransfers(songIds)
    override fun watchFinalized(cb: ((String) -> Unit)?) {
        burns.onAnyBurnFinalized = cb?.let { f -> { id: String, _: Long -> f(id) } }
    }
    override fun watchBytes(cb: ((String, Long) -> Unit)?) { transfers.onBytes = cb }
}

class RipsMixRips(
    private val repo: com.levi.pocketdj.data.rips.RipsRepository,
    private val client: com.levi.pocketdj.data.rips.RipServerClient,
    private val coordinator: com.levi.pocketdj.data.rips.RipCollectionCoordinator,
) : MixDownloadRips {
    // Cached: hasServer is read once per run on the rip lane (a suspend settings read in the client).
    override var hasServer: Boolean = true
        private set
    override fun isRipped(songId: String) = repo.entry(songId) != null
    override fun durationMs(songId: String) = repo.entry(songId)?.durationMs
    override val manifestCount: Int get() = repo.manifest.value.size
    override suspend fun prepare() { hasServer = client.isConfigured() }
    override suspend fun ripCollection(songIds: List<String>) { requestRips(songIds) }
    override suspend fun requestRips(songIds: List<String>): RipBatchOutcome {
        hasServer = client.isConfigured()
        // automatic = true: the lanes are not user taps, so the rejected-token hold applies (no guaranteed-401 traffic).
        val result = coordinator.ripCollection(songIds, { repo.entry(it) != null }, automatic = true)
        return RipBatchOutcome(result.refusedStatus)
    }
    override var isAuthRejected: Boolean = false
        private set
    override var authHoldoff: Boolean = false
        private set
    override suspend fun refreshAuth() {
        isAuthRejected = client.isAuthRejected()
        authHoldoff = client.authHoldoff()
    }
    override suspend fun cancelCollection(songIds: List<String>) { coordinator.cancelRips(songIds) }
    override suspend fun refreshManifest() { repo.refresh() }
}

/**
 * [AutoMixHost] over the real engine + stream loader. The engine-side facts exist today; the
 * Auto-DJ queue operations are owned by the Auto-DJ package, which assigns [insertHook],
 * [startHook], [labelProvider] and [upcomingProvider] when it lands. Until then they are inert,
 * so a downloader run still fetches and reports progress but never appends to a mix.
 */
class EngineAutoMixHost(
    private val engine: MixEngine,
    private val loader: MixStreamLoader,
) : AutoMixHost {
    var insertHook: ((AutoMixItem, AutoPlacement) -> Unit)? = null
    var startHook: ((List<AutoMixItem>, Boolean, Double, Double, String?) -> Unit)? = null
    var labelProvider: (() -> String?)? = null
    var upcomingProvider: (() -> List<String>)? = null
    var startPendingProvider: (() -> Boolean)? = null

    override val autoMixing get() = engine.autoMixing
    override val autoEndedExhausted get() = engine.autoEndedExhausted
    override val isRunning get() = engine.isRunning
    override val deckGestureGeneration get() = engine.deckGestureGeneration
    override val autoSourceLabel get() = labelProvider?.invoke()
    override val autoUpcomingSongIds get() = upcomingProvider?.invoke().orEmpty()
    override val autoStartPending get() = startPendingProvider?.invoke() == true
    override fun autoQueueInsert(item: AutoMixItem, placement: AutoPlacement) { insertHook?.invoke(item, placement) }
    override fun startAutoMix(items: List<AutoMixItem>, shuffled: Boolean, lead: Double, fade: Double, label: String?) {
        startHook?.invoke(items, shuffled, lead, fade, label)
    }
    override fun isStreaming(songId: String) = loader.isStreaming(songId)
    override fun cancelStreams(songIds: List<String>) = loader.cancel(songIds)
    override fun setStreamHooks(onBytes: ((String, Long) -> Unit)?, onFailed: ((String) -> Unit)?) {
        loader.onBytes = onBytes
        loader.onFailed = onFailed
    }
}


/** Debug-only (Settings > Debug): stream from the public rips object URL when no reachable rip server exists (emulator). */
object MixDebug {
    @Volatile var publicRips: Boolean = false

    /** ANS-MIX-1 probe: when armed, the first request per URL gets a synthetic HTTP 500. */
    @Volatile var failFirstPerUrl: Boolean = false
    private val failed = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    val failOnceInterceptor = okhttp3.Interceptor { chain ->
        val req = chain.request()
        if (failFirstPerUrl && failed.add(req.url.toString())) {
            Thread.sleep(300) // a real 5xx round trip, not an instantaneous local failure
            com.levi.pocketdj.diag.NPLog.lane(com.levi.pocketdj.diag.NPLog.MIX, "[mix] debug: injected HTTP 500 for ${req.url.encodedPath}")
            okhttp3.Response.Builder().request(req).protocol(okhttp3.Protocol.HTTP_1_1).code(500).message("injected")
                .body(okhttp3.ResponseBody.create(null, ByteArray(0))).build()
        } else chain.proceed(req)
    }
}
