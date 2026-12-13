package com.levi.pocketdj.playback

import com.levi.pocketdj.remote.RemoteControllerGate
import com.levi.pocketdj.remote.RemoteRedirect
import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.Bundle
import com.levi.pocketdj.data.rips.RipPlayWait
import androidx.core.os.bundleOf
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.MoreExecutors
import com.levi.pocketdj.data.catalog.CatalogRepository
import com.levi.pocketdj.data.catalog.IndexAlbum
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.applemusic.AppleMusicPreviewResolver
import com.levi.pocketdj.data.applemusic.MusicKitDeveloperTokenClient
import com.levi.pocketdj.data.rips.PlayAction
import com.levi.pocketdj.data.rips.PlayResolver
import com.levi.pocketdj.data.rips.PresignCache
import com.levi.pocketdj.data.rips.RipJobTracker
import com.levi.pocketdj.data.rips.RipWaitOutcome
import com.levi.pocketdj.data.rips.RipServerClient
import com.levi.pocketdj.data.rips.RipsRepository
import com.levi.pocketdj.data.settings.AppSettingsStore
import com.levi.pocketdj.diag.NPLog
import com.levi.pocketdj.playback.am.AmEvent
import com.levi.pocketdj.playback.am.AmObservation
import com.levi.pocketdj.playback.am.AmTrack
import com.levi.pocketdj.playback.am.AppleMusicEndMonitor
import com.levi.pocketdj.playback.am.BackendAppleMusicController
import com.levi.pocketdj.playback.health.EngineProbe
import com.levi.pocketdj.playback.sequencer.AlbumFileState
import com.levi.pocketdj.playback.sequencer.AppleMusicRowResolver
import com.levi.pocketdj.playback.sequencer.AppleMusicSource
import com.levi.pocketdj.playback.session.AppleMusicPlayerAdapter
import com.levi.pocketdj.playback.session.AmPlayRoute
import com.levi.pocketdj.playback.session.amPlayRoute
import com.levi.pocketdj.playback.sequencer.CloudRowResolver
import com.levi.pocketdj.playback.sequencer.RipOnDemandSource
import com.levi.pocketdj.playback.session.RipOnDemandBridge
import com.levi.pocketdj.playback.session.RipOnDemandResolver
import com.levi.pocketdj.playback.session.RipOnDemandSession
import com.levi.pocketdj.playback.session.RipResolution
import com.levi.pocketdj.playback.sequencer.LocalFileResolver
import com.levi.pocketdj.playback.sequencer.LocalFileRowResolver
import com.levi.pocketdj.playback.sequencer.QueueItem
import com.levi.pocketdj.playback.sequencer.LocalFileSource
import com.levi.pocketdj.playback.sequencer.ManifestRowResolver
import com.levi.pocketdj.playback.sequencer.PlayRequest
import com.levi.pocketdj.playback.sequencer.PlayerPort
import com.levi.pocketdj.playback.sequencer.RepeatMode
import com.levi.pocketdj.playback.sequencer.RowResolverRegistry
import com.levi.pocketdj.playback.sequencer.SetlistSequencer
import com.levi.pocketdj.playback.sequencer.StreamSource
import com.levi.pocketdj.playback.sequencer.UrlRequest
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** Result of asking the controller to play something. */
sealed interface PlayOutcome {
    /** Audio is queued and starting. */
    data object Started : PlayOutcome

    /** A rip was triggered; playback starts automatically once it's ready. */
    data class Preparing(val songId: String, val jobId: String?) : PlayOutcome

    /** Metadata-only — no rip and no way to make one (specs/playback.md §3). */
    data class NotPlayable(val reason: PlayAction.MetadataOnly.Reason) : PlayOutcome

    data class Failed(val message: String) : PlayOutcome
}

/** Result of asking the controller to play a whole ordered queue (P2 setlists). */
sealed interface QueueOutcome {
    /**
     * The queue started. When [skippedEntryCount] > 0 the UI should surface
     * "Playing m of n — k not playable on Android" ([QueuePlan.Plan.skippedSummary]).
     */
    data class Started(
        val playableEntryCount: Int,
        val skippedEntryCount: Int,
        val requestedEntryCount: Int,
    ) : QueueOutcome

    /**
     * Every row was unplayable — the iOS "nothing playable" banner case: fail
     * with a message, never start silently.
     */
    data class NothingPlayable(val requestedEntryCount: Int) : QueueOutcome

    data class Failed(val message: String) : QueueOutcome
}

/**
 * The app-facing playback facade (specs/playback.md §3, §5): resolves songIds
 * through the rips manifest, builds the Media3 queue (album context with
 * per-song clip windows), and exposes now-playing state as a StateFlow.
 *
 * Play events for History are NOT emitted here — the service is the single
 * recording site (see [PlayEventBus]); tabs consume `PlayEventBus.events`.
 */
class PlaybackController(
    private val context: Context,
    private val catalog: CatalogRepository,
    private val rips: RipsRepository,
    private val ripServer: RipServerClient,
    private val settings: AppSettingsStore,
    private val scope: CoroutineScope,
    /**
     * Apple Music plumbing (specs/applemusic.md §6, §8). Null on builds/tests
     * without AM wired — the resolver adds the full-track + preview rungs, and
     * its absence keeps the classic manifest→rip→metadata ladder intact.
     */
    devTokenClient: MusicKitDeveloperTokenClient? = null,
    private val previewResolver: AppleMusicPreviewResolver? = null,
    /**
     * Presigned-URL cache (the rips bucket is private). Null = direct manifest URLs (tests,
     * serverless); also falls back to the direct URL when no server is configured.
     */
    private val presigns: PresignCache? = null,
    /** Watches a rip past the 20 s interactive wait and fires onRipReady. Null in tests. */
    private val ripTracker: RipJobTracker? = null,
) {
    /** Black-artists-only credits for the gates outside the sequencer (set by AppGraph; null in tests). */
    var blackCredits: com.levi.pocketdj.data.edition.BlackArtistCreditsStore? = null

    /** The verdict for a single / album / stream while the session switch is on; fail-closed without the store. */
    private suspend fun blackCreditsNow(): com.levi.pocketdj.data.edition.BlackArtistCredits =
        blackCredits?.ensureLoaded() ?: com.levi.pocketdj.data.edition.BlackArtistCredits.NOT_LOADED

    private fun blackCreditsSnapshot(): com.levi.pocketdj.data.edition.BlackArtistCredits =
        blackCredits?.state?.value ?: com.levi.pocketdj.data.edition.BlackArtistCredits.NOT_LOADED
    /**
     * Cover fallback for albums with no bundled art (AM-Local): the resolved
     * AlbumArtworkStore URL (memoized; asks for it when missing). Default: none.
     */
    var artFallback: (IndexAlbum) -> String? = { null }

    /** One immutable now-playing snapshot; null when nothing is loaded. */
    data class NowPlayingInfo(
        val songId: String,
        val title: String?,
        val artist: String?,
        val albumId: String?,
        val isPlaying: Boolean,
        /** Media duration when known (clipped duration for analog windows). */
        val durationMs: Long?,
        /** Live HLS (unseekable) — disable the scrubber. */
        val isLive: Boolean,
        /** 30-second Apple Music preview — badge it, cap the scrubber. */
        val isPreview: Boolean = false,
        val context: PlayContext,
    )

    /** Which engine owns audio right now (single-owner rule, §6.1). */
    internal enum class ActiveBackend { EXO, APPLE_MUSIC, YOUTUBE }

    /** YouTube's embedded player (docs/design/youtube-source.md): plays `yt_` rows while the app is open. Main thread. */
    val youtube: com.levi.pocketdj.playback.youtube.YouTubeEngine by lazy {
        com.levi.pocketdj.playback.youtube.YouTubeEngine(context.applicationContext).also { yt ->
            // A video's end (or a refusal to play) advances the run like any natural end.
            yt.onEnded = { songId, _ -> if (activeBackend == ActiveBackend.YOUTUBE && sequencerOwnsPlayer) sequencer.handleEnded(songId) }
        }
    }

    @Volatile
    private var activeBackend: ActiveBackend = ActiveBackend.EXO

    /**
     * The full-track AM engine (device-only). Owned here so single-owner
     * switching is local; its state feeds the SAME [_nowPlaying] flow so the UI
     * is backend-agnostic (§6.1 rule 2). Null when AM isn't wired.
     */
    private val appleMusicBackend: AppleMusicBackend? =
        devTokenClient?.let { dev ->
            AppleMusicBackend(
                context = context,
                settings = settings,
                devTokenClient = dev,
                onNowPlaying = { info -> _nowPlaying.value = info },
            )
        }

    /** True while the Apple Music engine owns audio (Now Playing transport ladder). */
    val isAppleMusicActive: Boolean get() = activeBackend == ActiveBackend.APPLE_MUSIC

    private val _nowPlaying = MutableStateFlow<NowPlayingInfo?>(null)
    val nowPlaying: StateFlow<NowPlayingInfo?> = _nowPlaying.asStateFlow()

    /** SongId currently being ripped on demand ("Preparing…" affordance). */
    private val _preparingSongId = MutableStateFlow<String?>(null)
    val preparingSongId: StateFlow<String?> = _preparingSongId.asStateFlow()

    /** Last user-visible playback error (rip failures land here). */
    private val _lastError = MutableStateFlow<String?>(null)
    val lastError: StateFlow<String?> = _lastError.asStateFlow()

    /** Acknowledge a shown [lastError] (the app-level snackbar collector). */
    fun clearLastError() {
        _lastError.value = null
    }

    private val urls = PlaybackUrlResolver(presigns)

    // ---- the sequencer (decision D11): owns the queue; ExoPlayer holds only the current row ----

    /** Burned / studio local-file seam (SVC-4 / STU-7 swap the real one in). */
    @Volatile
    var localFiles: LocalFileResolver = LocalFileResolver.None

    /** SVC-4 burned-first: the local file for a plain song id, via the same seam as the ladder. */
    /** File.exists()/dir.list() (analog heal) must not run on the main thread: callers are on Main. */
    private suspend fun burnedFile(songId: String) =
        withContext(Dispatchers.IO) { localFiles.localUrlForPlayback(QueueItem(id = songId)) }

    @Volatile private var cachedMode: PlaybackMode = PlaybackMode.CLOUD
    @Volatile private var cachedRipConfigured: Boolean = false

    /** A rip server is configured (Settings > Import server has a URL + token). Cached; safe on any thread. */
    val ripServerConfigured: Boolean get() = cachedRipConfigured

    /**
     * P2-MM-9 `preferLocalAudio` = Mix Mode is buffering. Wired by `NpMixWiring.install` (the controller is built before the
     * Mix Mode coordinator); false until then, so the ladder is the old one.
     */
    @Volatile var preferLocalAudioProvider: () -> Boolean = { false }

    /** P2-MM-9: the row has an Apple Music identity (catalog `appleMusicId`; off-catalog `amrec_` rows are Apple-Music-only). */
    private fun isAppleMusicSourcedRow(item: QueueItem): Boolean =
        catalog.state.value.catalog?.songsById?.get(item.id)?.appleMusicId?.isNotBlank() == true

    /** P2-MM-9: a rip that would start INSTANTLY: a device file, a url needing no presign (no rip server), or a cached presign. */
    private suspend fun ripCopyInstant(item: QueueItem): Boolean =
        !cachedRipConfigured || presigns?.cached(item.resolveId) != null ||
            withContext(Dispatchers.IO) { localFiles.localUrlForPlayback(item) } != null

    val youtubeMatcher by lazy {
        com.levi.pocketdj.data.youtube.YouTubeMatcher(
            file = java.io.File(context.filesDir, "youtube-matches.json"),
            base = { com.levi.pocketdj.data.config.RemoteEndpoints.youtubeSearchBase },
            deviceId = { settings.ensureInstallId() },
        )
    }

    /** The per-row resolve ladder; packages register their rung via [RowResolverRegistry.register]. */
    val rowResolvers = RowResolverRegistry(
        initial = listOf(
            LocalFileRowResolver { item -> localFiles.localUrlForPlayback(item) },
            ManifestRowResolver(startOf = { id, _ -> rips.effectiveStartMs(id) }, endOf = { id, st, len -> rips.analogEndMs(id, st, len) }, entry = { id -> rips.entry(id) }),
            CloudRowResolver(),
            com.levi.pocketdj.playback.sequencer.YouTubeRowResolver { settings.current().youtubeEnabled },
        ) + listOfNotNull(
            // PB-8: Apple Music rung. Null backend (AM not wired) / emulator (canPlayFullTrack=false) => falls through.
            appleMusicBackend?.let { backend ->
                AppleMusicRowResolver(
                    // Off-catalog `amrec_<storeId>` rows (jukebox AM-only accepts, Q113) carry their store id in
                    // the id itself - iOS streams the equivalent `am:<storeId>` row through MusicKit.
                    appleMusicIdFor = { item ->
                        catalog.state.value.catalog?.songsById?.get(item.id)?.appleMusicId
                            ?: com.levi.pocketdj.data.jukebox.JukeboxAppleMusicMatch.storeIdOf(item.id)
                    },
                    // Cached facts only on the resolve path (a token fetch here is dead air on every row);
                    // a cold token is warmed off-path so the next row sees it.
                    canPlayFullTrack = { canPlayFullTrackWarming() },
                    enabled = { settings.current().useAppleMusic },
                )
            },
            // Phase 5 (docs/design/youtube-source.md): the LAST resort for catalog rows - no Apple Music, no rip.
            com.levi.pocketdj.playback.sequencer.YouTubeMatchResolver(
                enabled = { settings.current().youtubeEnabled },
                videoIdFor = { item ->
                    val song = catalog.state.value.catalog?.songsById?.get(item.resolveId) ?: catalog.state.value.catalog?.songsById?.get(item.id)
                    youtubeMatcher.videoId(
                        item.id, song?.artist ?: item.artist.orEmpty(), song?.name ?: item.title,
                        song?.length ?: item.lengthMs, song?.youtubeUrl,
                    )
                },
            ),
        ),
        manifestHit = { id -> rips.entry(id) != null },
        ripServerConfigured = { cachedRipConfigured },
        preferLocalAudio = { preferLocalAudioProvider() },
        isAppleMusicSourced = { isAppleMusicSourcedRow(it) },
        localCopyInstant = { ripCopyInstant(it) },
    )

    private val sequencerScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    /** Q89c: samples/classifies audio the sequencer does not own (Browse singles, album queues); wired by PlaybackGraph. */
    @Volatile var directSampler: com.levi.pocketdj.playback.outcome.DirectPlaySampler? = null
    private var directSamplerJob: kotlinx.coroutines.Job? = null

    /** 1 Hz, Main: feed [directSampler] from the engine while a NON-sequencer row sounds on ExoPlayer. */
    private fun ensureDirectSampler() {
        val sampler = directSampler ?: return
        if (directSamplerJob?.isActive == true) return
        directSamplerJob = sequencerScope.launch {
            while (true) {
                val c = controller
                val direct = c != null && activeBackend == ActiveBackend.EXO && !sequencerOwnsPlayer && exoFronts()
                val id = if (direct) c?.currentMediaItem?.mediaId?.takeIf { !it.startsWith("url:") } else null
                if (id == null || c == null) {
                    sampler.noteStopped()
                } else {
                    val dur = c.duration.takeIf { it > 0 && it != androidx.media3.common.C.TIME_UNSET }
                    sampler.tick(id, c.currentPosition, dur, ended = c.playbackState == Player.STATE_ENDED)
                }
                kotlinx.coroutines.delay(1_000)
            }
        }
    }

    /** The sequencer's Main scope, shared with the supervisor ticker (PlaybackGraph). */
    val sequencerScopeForHealth: CoroutineScope get() = sequencerScope

    /** True while the sequencer's row is what ExoPlayer holds (end / error events feed it). */
    @Volatile private var ownsPlayerField = false
    private var sequencerOwnsPlayer: Boolean
        get() = ownsPlayerField
        set(v) {
            val changed = ownsPlayerField != v
            ownsPlayerField = v
            // The session's command gate depends on this flag, not only on sequencer state emissions.
            if (changed) RunTransportBus.stateChanged?.invoke()
        }

    /** The listener changed repeat mode before the persisted value finished loading. */
    @Volatile private var repeatTouched = false

    /**
     * Rip-on-demand for a rip-required row INSIDE a run (PB-3): one in-flight `POST /rip` per song, shared by
     * the service's data source (durable mp3) and the watcher that swaps a live HLS stream in.
     */
    private val ripSession = RipOnDemandSession(
        scope = scope,
        resolver = RipOnDemandResolver(
            requestRip = { id -> ripServer.requestRip(id) },
            awaitDurable = { job, capMs -> awaitDurableRip(job, capMs) },
            liveUrl = { path -> liveRipUrl(path) },
            onQueued = { id -> withContext(Dispatchers.Main) { sequencer.notePlaybackRipQueued(id) } },
            // Same as the interactive ▶ wait (RipPlayWait): play the presigned URL when a server can mint one.
            signDurable = { id, _ -> if (settings.current().hasRipServer) presigns?.urlFor(id) else null },
        ),
    ).also { RipOnDemandBridge.session = it }

    /** Poll a queued rip to its durable url, bounded at [capMs] = the row's length + 60 s (Q17; cancelled by a skip). */
    private suspend fun awaitDurableRip(job: com.levi.pocketdj.data.rips.RipJob, capMs: Long): String {
        val jobId = job.jobId ?: throw java.io.IOException(job.error ?: "Rip did not start")
        val deadline = System.currentTimeMillis() + capMs
        while (true) {
            when (val outcome = ripServer.awaitReadyInteractive(jobId)) {
                is RipWaitOutcome.Ready -> {
                    runCatching { rips.refresh() }
                    return outcome.url
                }
                is RipWaitOutcome.StillRipping ->
                    if (System.currentTimeMillis() > deadline) throw java.io.IOException("Still ripping")
            }
        }
    }

    /** `<serverUrl><streamPath>?token=<token>` (token omitted when empty) - the iOS `liveURL` builder. */
    private suspend fun liveRipUrl(streamPath: String): String {
        val cfg = settings.current()
        val base = cfg.ripServerUrl.trim().removeSuffix("/")
        val token = cfg.ripToken.trim()
        val url = if (streamPath.startsWith("http")) streamPath else base + "/" + streamPath.removePrefix("/")
        return if (token.isEmpty()) url else url + "?token=" + java.net.URLEncoder.encode(token, "UTF-8")
    }

    private fun exoFronts(): Boolean = com.levi.pocketdj.playback.session.SessionSwitchboard.shared.exoFrontsSession()

    /** Facts about the engine holding the sequencer's current row (arms the health machinery). */
    private val engineProbe = object : EngineProbe {
        private val c get() = controller
        override val hasLoadedItem: Boolean
            get() = sequencerOwnsPlayer && when (activeBackend) {
                // Final review: a Mix / npdsp owner makes the controller mirror THEIR playlist, not the setlist row.
                ActiveBackend.EXO -> exoFronts() && (c?.mediaItemCount ?: 0) > 0
                ActiveBackend.APPLE_MUSIC -> appleMusicBackend?.currentRow() != null
                ActiveBackend.YOUTUBE -> youtube.state.value.active
            }
        override val isPlaying: Boolean
            get() = if (activeBackend == ActiveBackend.YOUTUBE) {
                youtube.state.value.playing
            } else if (activeBackend == ActiveBackend.APPLE_MUSIC) {
                appleMusicBackend?.snapshot()?.status == com.levi.pocketdj.playback.am.AmStatus.PLAYING
            } else {
                exoFronts() && c?.isPlaying == true
            }
        override val positionMs: Long
            get() = when (activeBackend) {
                ActiveBackend.APPLE_MUSIC -> appleMusicBackend?.snapshot()?.positionMs ?: 0L
                ActiveBackend.YOUTUBE -> (youtube.state.value.positionS * 1000).toLong()
                ActiveBackend.EXO -> c?.currentPosition ?: 0L
            }
        override val durationMs: Long?
            get() = if (activeBackend == ActiveBackend.YOUTUBE) {
                youtube.state.value.durationS.takeIf { it > 0 }?.let { (it * 1000).toLong() }
            } else if (activeBackend == ActiveBackend.APPLE_MUSIC) {
                appleMusicBackend?.snapshot()?.durationMs
            } else {
                c?.duration?.takeIf { it > 0 && it != androidx.media3.common.C.TIME_UNSET }
            }
        override val trackEnded: Boolean
            get() = activeBackend == ActiveBackend.EXO && c?.playbackState == Player.STATE_ENDED
        override fun rekick(by: String) {
            // The Apple Music lane is detector-only: the SDK owns its own buffering, a re-kick would only fight it.
            if (activeBackend != ActiveBackend.EXO) return   // AM / YouTube own their own buffering
            val ctl = c ?: return
            NPLog.lane(NPLog.PLAYBACK, "rekick by=$by pos=${ctl.currentPosition}ms")
            ctl.seekTo(ctl.currentPosition)
            ctl.prepare()
            ctl.play()
        }
    }

    /** The sequencer's engine seam (also the album run's: boundaries, in-file seeks, in-place retitles). */
    private val enginePort: PlayerPort =
        com.levi.pocketdj.playback.sequencer.GamePreviewFallbackPort(Media3Port()) { id -> gamePreviewUrl?.invoke(id) }

    val sequencer: SetlistSequencer = SetlistSequencer(
        scope = sequencerScope,
        port = enginePort,
        registry = rowResolvers,
        modeProvider = { cachedMode },
    ).also { seq ->
        seq.progressProvider = { progressFraction() }
        seq.ripWaitProbe = { ripSession.isResolving() }
        seq.engine = engineProbe
        seq.preloadEnabled = true // PB-10: gapless window for local / manifest-rip boundaries
        // P2-ALB-4: a vinyl side plays as ONE engine item; song changes retarget it in place (no load).
        val albumTimelines = com.levi.pocketdj.playback.album.AlbumTimelineSource { id -> rips.albumTimeline(id) }
        seq.albumTimelines = albumTimelines
        val albumRun = com.levi.pocketdj.playback.album.AlbumRunPlayer(
            seq, enginePort, albumTimelines, sequencerScope,
            declines = { activeBackend != ActiveBackend.EXO || !sequencerOwnsPlayer || !exoFronts() || albumRunDeclines() },
        )
        seq.addAdvanceInterceptor(albumRun)
        seq.addStartInterceptor(albumRun)
        RunTransportBus.runClock = com.levi.pocketdj.playback.album.RunClockSource { currentRunClock() }
        RunTransportBus.albumBoundaryFired = { id ->
            if (activeBackend == ActiveBackend.EXO && sequencerOwnsPlayer) seq.handleEnded(id)
        }
        seq.appleMusicActive = { activeBackend == ActiveBackend.APPLE_MUSIC }
        seq.transportGate = { com.levi.pocketdj.remote.RemoteControllerGate.shared.intercept(it) }
        seq.rowOnDevice = { item -> localFiles.localUrlForPlayback(item) != null }
        seq.rowStartsInstantly = { item ->
            !com.levi.pocketdj.data.rips.PlayResolver.isStudioId(item.id) && rips.entry(item.resolveId) != null
        }
        seq.isUserRequestedRip = { id -> ripTracker?.isUserRequestedRip(id) == true }
        seq.cancelPlaybackRips = { ids ->
            scope.launch { runCatching { ripServer.cancelRips(ids) } }
        }
        seq.onRepeatModeChanged = { mode ->
            repeatTouched = true
            scope.launch { runCatching { settings.set(PlaybackPrefKeys.REPEAT_MODE, mode.token) } }
        }
        RunTransportBus.handler = object : RunTransportBus.Handler {
            override val isRunActive: Boolean get() = seq.isRunning && sequencerOwnsPlayer
            override fun next() = seq.skipNext(fast = true) // the bus is the session's (remote) transport
            override fun previous() = seq.skipPrevious()
        }
        val base = com.levi.pocketdj.playback.session.SetlistSequencerControl(seq)
        RunTransportBus.control = object : com.levi.pocketdj.playback.session.SequencerControl by base {
            // The session's next/prev/repeat/shuffle exist only while the sequencer's row is on ExoPlayer.
            override val isRunning: Boolean get() = base.isRunning && (sequencerOwnsPlayer || base.isHeldForResume)
        }
        seq.onHeldRestored = {
            RunTransportBus.stateChanged?.invoke()
            RunTransportBus.heldRestored?.invoke()
        }
        sequencerScope.launch { seq.state.collect { RunTransportBus.stateChanged?.invoke() } }
        scope.launch {
            runCatching {
                cachedMode = PlaybackMode.fromToken(settings.get(PlaybackPrefKeys.PLAYBACK_MODE))
                val saved = RepeatMode.fromToken(settings.get(PlaybackPrefKeys.REPEAT_MODE))
                withContext(Dispatchers.Main) {
                    // A cycle the user made before the saved value arrived wins and is persisted.
                    if (!repeatTouched && !(seq.isRunning && seq.isHeldForResume)) seq.setRepeatMode(saved)
                }
            }
        }
        scope.launch {
            runCatching {
                settings.flow(PlaybackPrefKeys.PLAYBACK_MODE).collect { cachedMode = PlaybackMode.fromToken(it) }
            }
        }
        scope.launch {
            runCatching { settings.settings.collect { cachedRipConfigured = it.hasRipServer } }
        }
    }

    /** Listened fraction of the current track from the live player position, or null when unknown. */
    private fun progressFraction(): Double? {
        val c = controller ?: return null
        val dur = c.duration
        if (dur <= 0 || dur == androidx.media3.common.C.TIME_UNSET) return null
        return (c.currentPosition.toDouble() / dur).coerceIn(0.0, 1.0)
    }

    /** Bumped at every play entry/commit; a background rip wait only plays if still the owner. */
    private val playGeneration = java.util.concurrent.atomic.AtomicLong()
    private var urlRetriedFor: String? = null

    private var controller: MediaController? = null
    private val controllerMutex = Mutex()

    private val playerListener = object : Player.Listener {
        override fun onEvents(player: Player, events: Player.Events) {
            // Single-owner guard (§6.1): while the Apple Music engine owns audio,
            // its state feeds _nowPlaying via onNowPlaying. The MediaController is a
            // separate (cross-process) service, so its stop()/clearMediaItems()/
            // pause() during an EXO→AM handover arrive as IPC-delayed events that
            // would otherwise clobber the AM now-playing card with a stale/null
            // snapshot (snapshot() returns null once the queue is cleared). Ignore
            // ExoPlayer events entirely unless ExoPlayer is the active backend.
            if (activeBackend == ActiveBackend.APPLE_MUSIC) return
            if (events.containsAny(
                    Player.EVENT_MEDIA_ITEM_TRANSITION,
                    Player.EVENT_IS_PLAYING_CHANGED,
                    Player.EVENT_PLAYBACK_STATE_CHANGED,
                    Player.EVENT_MEDIA_METADATA_CHANGED,
                    Player.EVENT_TIMELINE_CHANGED,
                )
            ) {
                _nowPlaying.value = snapshot(player)
            }
            // Final review: Mix / npdsp deck changes must not presign their placeholder uids or end the row.
            if (!exoFronts()) return
            if (events.contains(Player.EVENT_MEDIA_ITEM_TRANSITION)) refreshAhead()
            if (events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED)) {
                NPLog.lane(NPLog.PLAYBACK, "[playback] engine state=${player.playbackState} item=${player.currentMediaItem?.mediaId}")
            }
            if (sequencerOwnsPlayer &&
                events.contains(Player.EVENT_PLAYBACK_STATE_CHANGED) &&
                player.playbackState == Player.STATE_ENDED
            ) {
                // Natural end of the row the sequencer loaded -> advance (repeat / next / stop).
                player.currentMediaItem?.mediaId?.let(sequencer::handleEnded)
            }
        }

        override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
            // PB-10: the engine rolled onto the preloaded window slot by itself. The sequencer advances to
            // that row's uid; everything else (setMediaItems, seeks) is the sequencer's own load.
            if (reason != Player.MEDIA_ITEM_TRANSITION_REASON_AUTO || mediaItem == null) return
            if (activeBackend != ActiveBackend.EXO || !sequencerOwnsPlayer || !exoFronts()) return
            val rendering = controller?.let { it.isPlaying && it.playbackState == Player.STATE_READY } ?: false
            if (!sequencer.handlePreloadedTransition(mediaItem.mediaId, rendering)) return
            clearAlbumRun() // the engine rolled onto a preloaded row: the previous run item is gone
            urlRetriedFor = null
            playGeneration.incrementAndGet()
            scope.launch {
                withController { c ->
                    // Drop the finished row(s) so the window stays [current, next].
                    val cur = c.currentMediaItemIndex
                    if (cur > 0 && c.currentMediaItem?.mediaId == mediaItem.mediaId) c.removeMediaItems(0, cur)
                }
                val ahead = sequencer.state.value.upcomingPlayable.take(PlaybackUrlResolver.AHEAD).map { it.resolveId }
                urls.prefetch(ahead, settings.current().hasRipServer)
            }
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            if (!isPlaying || activeBackend != ActiveBackend.EXO || !sequencerOwnsPlayer || !exoFronts()) return
            handOffAudio?.complete(true) // P2-MM-5: sound after a swap-on-land reload
            // First proof of sound for the row the sequencer loaded: closes the start window + dead-air gap.
            sequencer.onFirstAudio(controller?.currentMediaItem?.mediaId)
        }

        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
            if (activeBackend == ActiveBackend.EXO && exoFronts()) sequencer.discriminator.onPlayWhenReadyChanged(playWhenReady, reason)
        }

        override fun onPlaybackSuppressionReasonChanged(playbackSuppressionReason: Int) {
            if (activeBackend == ActiveBackend.EXO && exoFronts()) sequencer.discriminator.onSuppressionChanged(playbackSuppressionReason)
        }

        override fun onPlayerError(error: androidx.media3.common.PlaybackException) {
            NPLog.lane(NPLog.PLAYBACK, "[playback] engine error ${error.errorCodeName} item=${controller?.currentMediaItem?.mediaId} cause=${error.cause?.javaClass?.simpleName}: ${error.cause?.message}")
            val c = controller ?: return
            val item = c.currentMediaItem ?: return
            val id = item.mediaId
            if (activeBackend != ActiveBackend.EXO) return
            // P2-MM-5: a swap-on-land local file that fails reverts ONCE onto the presigned stream (own stamp = URL + song).
            if (sequencerOwnsPlayer &&
                handOffFailed?.invoke(id, item.requestMetadata.extras?.getString(PlaybackContract.EXTRA_URL), c.currentPosition) == true
            ) return
            // A rip-on-demand placeholder that failed to resolve: there is no presigned url to retry with.
            if (item.requestMetadata.extras?.getString(PlaybackContract.EXTRA_URL)
                    ?.startsWith(RipOnDemandSource.SCHEME + "://") == true
            ) {
                failToSequencer(id)
                return
            }
            val isPreview = item.requestMetadata.extras?.getBoolean(PlaybackContract.EXTRA_IS_PREVIEW) == true
            val isStream = item.requestMetadata.extras?.getBoolean(PlaybackContract.EXTRA_IS_STREAM) == true
            // A presigned URL that expired (long pause) or 403'd: mint a fresh one once per song.
            // A raw stream (jukebox Tune-In) has no song id to presign.
            if (isStream) return
            if (urlRetriedFor == id || isPreview) {
                failToSequencer(id)
                return
            }
            urlRetriedFor = id
            presigns?.invalidate(id)
            scope.launch {
                val fresh = if (settings.current().hasRipServer) presigns?.urlFor(id) else null
                if (fresh == null) {
                    withContext(Dispatchers.Main) { failToSequencer(id) }
                    return@launch
                }
                withController { ctl ->
                    val idx = ctl.currentMediaItemIndex
                    val cur = ctl.currentMediaItem ?: return@withController
                    if (cur.mediaId != id) return@withController
                    val pos = ctl.currentPosition
                    ctl.replaceMediaItem(idx, withUrl(cur, fresh))
                    ctl.seekTo(idx, pos)
                    ctl.prepare()
                    ctl.play()
                }
            }
        }
    }

    /** A dead source in a sequencer run advances the set (never replays). */
    private fun failToSequencer(songId: String) {
        if (sequencerOwnsPlayer) sequencer.handleFailed(songId)
    }

    private fun withUrl(item: MediaItem, url: String): MediaItem {
        val extras = Bundle(item.requestMetadata.extras ?: Bundle()).apply {
            putString(PlaybackContract.EXTRA_URL, url)
        }
        return item.buildUpon()
            .setUri(url)
            .setRequestMetadata(
                MediaItem.RequestMetadata.Builder().setMediaUri(Uri.parse(url)).setExtras(extras).build(),
            )
            .build()
    }

    /**
     * Keep the next few queue items freshly presigned (iOS prefetch-3-ahead): resolved off the
     * critical path while the current song plays, swapped in only if the slot is unchanged.
     */
    private fun refreshAhead() {
        scope.launch {
            try {
                if (activeBackend != ActiveBackend.EXO || !settings.current().hasRipServer) return@launch
                val (from, ids) = withController { c ->
                    val range = PlaybackUrlResolver.aheadIndices(c.currentMediaItemIndex, c.mediaItemCount)
                    range.first to range.map { c.getMediaItemAt(it).mediaId }
                }
                for ((offset, id) in ids.withIndex()) {
                    // Burned-first: a local file item is never swapped back to a network URL.
                    val isLocal = withController { c ->
                        val idx = from + offset
                        idx < c.mediaItemCount && c.getMediaItemAt(idx).let {
                            PlaybackUrlResolver.isLocalItemUrl(
                                it.requestMetadata.extras?.getString(PlaybackContract.EXTRA_URL),
                                it.localConfiguration?.uri?.toString(),
                            )
                        }
                    }
                    if (isLocal) continue
                    val fresh = presigns?.urlFor(id) ?: continue
                    withController { c ->
                        val idx = from + offset
                        if (idx >= c.mediaItemCount || idx <= c.currentMediaItemIndex) return@withController
                        val item = c.getMediaItemAt(idx)
                        if (item.mediaId != id) return@withController
                        if (item.requestMetadata.extras?.getString(PlaybackContract.EXTRA_URL) == fresh) return@withController
                        c.replaceMediaItem(idx, withUrl(item, fresh))
                    }
                }
            } catch (error: Exception) {
                if (error is CancellationException) throw error
            }
        }
    }

    /**
     * Is a ▶ affordance honest for this song right now? Metadata-only rows must
     * not render a play control that can only fail (sources-reality rule).
     */
    fun isPlayable(songId: String): Boolean = rips.isPlayable(songId)

    /**
     * Play a song (specs/playback.md §3 ladder). When [queueAlbumContext] and
     * the song's album is known, the album's playable songs load as the queue
     * from this song's index — analog items get their own clip windows.
     *
     * History context: explicit [playContext] wins; otherwise album-queue plays
     * are tagged `album` (id+name captured now) and singles are `browser`
     * (specs/history.md §4).
     */
    suspend fun play(
        songId: String,
        queueAlbumContext: Boolean = true,
        playContext: PlayContext? = null,
        startMs: Long = 0L,
    ): PlayOutcome {
        // Studio mic capture owns the audio path: nothing may start sounding into the take.
        if (!com.levi.pocketdj.studio.engine.AudioFocusPolicy.gateStartRaw("nowplaying")) return PlayOutcome.Failed("Recording in progress")
        val merged = catalog.state.value.catalog
        val song = merged?.songsById?.get(songId)
        // Black-artists-only session switch: a non-black single is refused with the notice (fail-closed on unknown).
        // The verdict is computed only with the switch on; singleStartRoute orders the Black-only refusal BEFORE
        // the YouTube branch (a refused YouTube song never reaches youtube.load).
        val blackOnlySession = sequencer.blackOnlySession
        val verdict = if (blackOnlySession) com.levi.pocketdj.data.edition.BlackOnlyGate.single(true, song, blackCreditsNow()) else null
        val route = singleStartRoute(
            isYouTube = com.levi.pocketdj.data.youtube.YouTubeSongsStore.videoIdFromSongId(songId) != null,
            blackOnlySession = blackOnlySession,
            verdict = verdict,
        )
        if (route is SingleStartRoute.Refuse) return PlayOutcome.Failed(route.notice)
        val gen = playGeneration.incrementAndGet()
        lastStartHonored = false
        // A YouTube single (docs/design/youtube-source.md): the embedded player, not Exo / Apple Music.
        if (route == SingleStartRoute.YouTube) {
            if (!settings.current().youtubeEnabled) return PlayOutcome.Failed("YouTube is off in Settings")
            ripSession.cancel()
            stopAppleMusic()
            withController { it.stop(); it.clearMediaItems() }
            withContext(Dispatchers.Main) {
                sequencerOwnsPlayer = false
                activeBackend = ActiveBackend.YOUTUBE
                youtube.load(songId, startMs / 1000.0)
            }
            lastStartHonored = true
            return PlayOutcome.Started
        }
        val ripConfigured = settings.current().hasRipServer
        // A manual ▶ of a song IN the running queue repositions the cursor (it must not queue the
        // album behind it, which would orphan the set) - see setQueueAndPlay's adoption.
        // STU-6: a cue start is a SINGLE-item play (an album queue has no per-item start position).
        val queueAlbumContext = queueAlbumContext && startMs <= 0L &&
            !withContext(Dispatchers.Main) { sequencer.inRunningQueue(songId) }

        return when (val action = PlayResolver.resolveBurnedFirst(songId, rips.entry(songId), ripConfigured, burnedFile(songId), { id, _ -> rips.effectiveStartMs(id) }, { id, st, len -> rips.analogEndMs(id, st, len) })) {
            // AM ladder (specs/applemusic.md §6.0): a manifest hit (Stream) always
            // wins first; only for a non-manifest song with an appleMusicId do the
            // AM rungs (full-track → preview) sit BEFORE rip-on-demand / metadata.
            is PlayAction.MetadataOnly ->
                amWithSeek(songId, song, merged, playContext, startMs, gen)
                    ?: PlayOutcome.NotPlayable(action.reason)

            is PlayAction.RipRequired ->
                amWithSeek(songId, song, merged, playContext, startMs, gen)
                    ?: startRipAndPlay(songId, playContext ?: PlayContext.BROWSER)

            is PlayAction.Stream -> {
                val album = song?.albumId?.let { merged.albumsById[it] }
                if (queueAlbumContext && album != null) {
                    playAlbumQueue(
                        album = album,
                        startSongId = songId,
                        playContext = playContext ?: PlayContext.album(album.id, album.name),
                    )
                } else {
                    val item = mediaItem(
                        songId = songId,
                        action = urls.resolve(songId, action, ripConfigured),
                        song = song,
                        album = song?.albumId?.let { merged?.albumsById?.get(it) },
                        playContext = playContext ?: PlayContext.BROWSER,
                    )
                    // Cue start: ExoPlayer positions are relative to the item's ClippingConfiguration, so the
                    // seek is the song-relative cue ALONE (the shared-album clipStart is applied by the clip,
                    // never pre-added here — that would push the end boundary into the next song).
                    setQueueAndPlay(listOf(item), 0, adoptSongId = songId, startPositionMs = startMs.takeIf { it > 0 })
                    lastStartHonored = true
                    PlayOutcome.Started
                }
            }
        }
    }

    /** STU-6: would an Apple Music start offset be honoured (full-track engine ready)? Cached facts only. */
    /** Game-row preview fallback (set by GamesGraph): cached 30 s preview URL for a song id, or null. */
    @Volatile var gamePreviewUrl: (suspend (String) -> String?)? = null

    /**
     * THE single full-track capability check for ladder + game resolvers (cannot drift): cached facts
     * only; a cold token is warmed off-path so the next row sees it.
     */
    suspend fun canPlayFullTrackWarming(): Boolean {
        val backend = appleMusicBackend ?: return false
        val ok = runCatching { backend.canPlayFullTrackCached() }.getOrDefault(false)
        if (!ok) scope.launch { runCatching { backend.canPlayFullTrack() } }
        return ok
    }

    suspend fun canSeekAppleMusic(): Boolean = runCatching { appleMusicBackend?.canPlayFullTrackCached() == true }.getOrDefault(false)

    /** STU-6: did the most recent [play] apply its requested start offset (false = started from the top)? */
    @Volatile var lastStartHonored: Boolean = false
        private set

    /**
     * Apple Music ladder + play-then-seek (device-only): the SDK has no start offset, so once the FULL-TRACK engine
     * confirms playing we seek. A 30 s preview (rung 3) is never seeked, and a superseded play ([gen] moved on, or
     * AM no longer owns audio) never seeks a newer song.
     */
    private suspend fun amWithSeek(
        songId: String,
        song: IndexSong?,
        merged: com.levi.pocketdj.data.catalog.MergedCatalog?,
        playContext: PlayContext?,
        startMs: Long,
        gen: Long,
    ): PlayOutcome? {
        var fullTrack = false
        val out = tryAppleMusic(songId, song, merged, playContext) { fullTrack = true } ?: return null
        if (startMs > 0L && out is PlayOutcome.Started && fullTrack && com.levi.pocketdj.studio.cues.CueSeek.shouldSeekAfterAm(gen, playGeneration.get(), activeBackend == ActiveBackend.APPLE_MUSIC)) {
            runCatching { seekTo(startMs) }
            lastStartHonored = true
        }
        return out
    }

    /** Play a whole album from its first playable track (or [startSongId]). */
    suspend fun playAlbum(albumId: String, startSongId: String? = null): PlayOutcome {
        val merged = catalog.state.value.catalog
            ?: return PlayOutcome.Failed("Catalog not loaded yet")
        val album = merged.albumsById[albumId]
            ?: return PlayOutcome.Failed("Unknown album")
        return playAlbumQueue(
            album = album,
            startSongId = startSongId,
            playContext = PlayContext.album(album.id, album.name),
        )
    }

    /**
     * Play an ordered queue of song ids (a realized setlist / Now Playing run) through the
     * [SetlistSequencer]: nothing is resolved here - each row resolves FRESH at its turn through
     * the [rowResolvers] ladder, unplayable rows are skipped with a `[playback] advance` line, and
     * a per-row `repeatCount` loops on natural end.
     *
     * The History context + navigable origin are captured ONCE at start: [playContext] when given,
     * else from the sequencer's providers keyed by [sourceSetlistId]. [startEntryIndex] addresses
     * the ORIGINAL entry list (empty-id entries are dropped).
     */
    suspend fun playQueue(
        entries: List<QueuePlan.QueueEntry>,
        playContext: PlayContext? = null,
        startEntryIndex: Int = 0,
        sourceSetlistId: String? = null,
    ): QueueOutcome {
        val merged = catalog.state.value.catalog
        val items = QueuePlan.items(entries) { id ->
            val song = merged?.songsById?.get(id)
            Triple(song?.name, song?.artist, song?.length)
        }
        if (items.isEmpty()) return QueueOutcome.NothingPlayable(entries.size)
        val start = QueuePlan.queueIndexForEntry(entries, startEntryIndex)
        withContext(Dispatchers.Main) {
            // The engine is about to be driven by the sequencer.
            // A Backseat controller forwards the play to the session: it must not claim the engine.
            if (!com.levi.pocketdj.remote.RemoteControllerGate.shared.active) sequencerOwnsPlayer = true
            sequencer.play(items, sourceSetlistId, context = playContext, startIndex = start)
        }
        return QueueOutcome.Started(
            playableEntryCount = items.size,
            skippedEntryCount = 0,
            requestedEntryCount = entries.size,
        )
    }

    /** Convenience: queue a frozen setlist's rows in frozen order (context captured from the setlist id). */
    suspend fun playSetlist(
        setlist: com.levi.pocketdj.data.collections.Setlist,
        playContext: PlayContext? = null,
        startEntryIndex: Int = 0,
    ): QueueOutcome = playQueue(
        QueuePlan.entriesForSetlist(setlist),
        playContext,
        startEntryIndex,
        sourceSetlistId = setlist.id,
    )

    /** Play an arbitrary stream (jukebox Tune-In) without disturbing a held queue. */
    suspend fun playUrl(title: String, artist: String?, url: String, seekMs: Long = 0) {
        // Black-artists-only session: a stream plays only for an exact eligible-black artist (no artist = refused).
        if (sequencer.blackOnlySession) {
            val verdict = com.levi.pocketdj.data.edition.BlackOnlyGate.stream(true, artist, blackCreditsNow())
            if (verdict is com.levi.pocketdj.data.edition.BlackOnlyGate.Verdict.Refuse) {
                withContext(Dispatchers.Main) { sequencer.postNotice(verdict.notice) }
                return
            }
        }
        withContext(Dispatchers.Main) { sequencer.playUrl(title, artist, url, seekMs) }
    }

    /**
     * Stop the jukebox stream [url] ONLY if it is what the player currently holds. Never abandons a
     * run, so a HELD (restored, unstarted) queue survives; foreign audio is left alone.
     */
    suspend fun stopUrl(url: String) {
        withController { ctl ->
            if (isTuneInMediaId(ctl.currentMediaItem?.mediaId, url)) {
                ctl.stop()
                ctl.clearMediaItems()
            }
        }
    }

    // Transport routes to whichever engine owns audio (single-owner, §6.1).
    suspend fun pause() {
        if (activeBackend == ActiveBackend.YOUTUBE) { withContext(Dispatchers.Main) { youtube.pause() }; return }
        if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            withContext(Dispatchers.Main) { amController?.pause() ?: run { amMonitor.noteIntentionalPause(true) } }
            if (amController == null) appleMusicBackend?.pause()
        } else {
            withController { it.pause() }
        }
    }

    suspend fun resume() {
        if (RemoteControllerGate.shared.forward(RemoteRedirect.Play)) return
        if (!com.levi.pocketdj.studio.engine.AudioFocusPolicy.gateStartRaw("nowplaying.resume")) return
        if (activeBackend == ActiveBackend.YOUTUBE) { withContext(Dispatchers.Main) { youtube.play() }; return }
        if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            // A HELD run (restore / blind hold) resumes through the sequencer; the SDK's paused row never sounds behind it.
            if (amPlayRoute(sequencer.isHeldForResume) == AmPlayRoute.RESUME_HELD) {
                withContext(Dispatchers.Main) { sequencer.resumeFromHold() }
                return
            }
            withContext(Dispatchers.Main) { amController?.play() ?: run { amMonitor.noteIntentionalPause(false) } }
            if (amController == null) appleMusicBackend?.resume()
        } else {
            // Q95: an idle Mix must not swallow a play meant for a paused single - but npdsp/Studio/a playing Mix, or a
            // Mix with no single behind it, are what the user is resuming: play() goes to the owning session player.
            withController {
                com.levi.pocketdj.playback.session.SessionSwitchboard.shared.yieldIdleMixForResume()
                it.play()
            }
        }
    }

    suspend fun next(fast: Boolean = false) {
        if (RemoteControllerGate.shared.forward(RemoteRedirect.Next)) return
        if (withContext(Dispatchers.Main) { sequencer.isRunning.also { if (it) sequencer.skipNext(fast) } }) return
        if (activeBackend == ActiveBackend.APPLE_MUSIC) appleMusicBackend?.next()
        else withController { it.seekToNextMediaItem() }
    }

    suspend fun previous() {
        if (RemoteControllerGate.shared.forward(RemoteRedirect.Previous)) return
        if (withContext(Dispatchers.Main) { sequencer.isRunning.also { if (it) sequencer.skipPrevious() } }) return
        if (activeBackend == ActiveBackend.APPLE_MUSIC) appleMusicBackend?.previous()
        else withController { it.seekToPreviousMediaItem() }
    }

    suspend fun seekTo(positionMs: Long) {
        if (RemoteControllerGate.shared.forward(RemoteRedirect.Seek(positionMs))) return
        if (activeBackend == ActiveBackend.YOUTUBE) { withContext(Dispatchers.Main) { youtube.seek(positionMs / 1000.0) }; return }
        if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            // Through the controller so the monitor re-bases (our own backward scrub is not a system previous).
            withContext(Dispatchers.Main) {
                val ctl = amController
                if (ctl != null) ctl.seekTo(positionMs) else amMonitor.noteSeek(positionMs)
            }
            if (amController == null) appleMusicBackend?.seekTo(positionMs)
        } else {
            withController { it.seekTo(positionMs) }
        }
    }

    suspend fun stop() {
        withContext(Dispatchers.Main) {
            cancelRipOnDemand()
            directSampler?.noteStopped() // Q89c: checkpoint, never a skip
            sequencerOwnsPlayer = false
            sequencer.abandonRun() // the player teardown below is the stop
        }
        if (activeBackend == ActiveBackend.YOUTUBE) {
            withContext(Dispatchers.Main) { youtube.stop() }
            activeBackend = ActiveBackend.EXO
        } else if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            // Final review: release() resigns the switchboard -> MediaSession.setPlayer, which asserts the application looper.
            withContext(Dispatchers.Main) { disarmAppleMusic() }
            appleMusicBackend?.stop()
        } else {
            withController {
                it.stop()
                it.clearMediaItems()
            }
        }
    }

    /** Stop the AM engine without touching ExoPlayer — used before an ExoPlayer
     *  play so the two never sound at once (single-owner switching, §6.1). */
    private suspend fun stopAppleMusic() {
        // Every caller is about to give the audio to Exo: a YouTube video must go quiet too.
        if (activeBackend == ActiveBackend.YOUTUBE) withContext(Dispatchers.Main) { youtube.stop() }
        if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            // Final review: release() resigns the switchboard -> MediaSession.setPlayer, which asserts the application looper.
            withContext(Dispatchers.Main) { disarmAppleMusic() }
            appleMusicBackend?.stop()
        }
    }

    // ---- PB-8: Apple Music rows inside a run ----------------------------------------------------------

    private val amMonitor = AppleMusicEndMonitor().also { m -> m.trace = { NPLog.trace(it) } }
    private var amPollJob: kotlinx.coroutines.Job? = null
    private var amController: BackendAppleMusicController? = null
    private var amAdapter: AppleMusicPlayerAdapter? = null
    @Volatile private var amCurrentAmId: String? = null

    /** An interruption resume is re-queuing the song: the poll loop must not read the gap as a dead source. */
    @Volatile private var amResuming = false

    /** Stop watching the AM row (a foreign play / stop / the next load took over) and hand the session back. */
    private fun disarmAppleMusic() {
        amMonitor.disarm()
        amPollJob?.cancel()
        amPollJob = null
        amAdapter?.release()
    }

    /** Lazily build the Media3 adapter (Main). Only ever on a device whose AM engine actually plays. */
    @androidx.annotation.OptIn(androidx.media3.common.util.UnstableApi::class)
    private fun ensureAmAdapter(backend: AppleMusicBackend): AppleMusicPlayerAdapter {
        amAdapter?.let { return it }
        val ctl = BackendAppleMusicController(backend, amMonitor) { songId, title, artist, albumId ->
            val merged = catalog.state.value.catalog
            val album = albumId?.let { merged?.albumsById?.get(it) }
            AmTrack(songId, title, artist, album?.name, album?.artCandidates()?.firstOrNull() ?: album?.let { artFallback(it) })
        }
        ctl.onPlayIntent = { playing ->
            sequencer.discriminator.onPlayWhenReadyChanged(
                playing,
                Player.PLAY_WHEN_READY_CHANGE_REASON_REMOTE,
            )
        }
        ctl.onResumeFromInterruption = { atSeconds -> resumeAppleMusicAfterInterruption(backend, atSeconds) }
        amController = ctl
        return AppleMusicPlayerAdapter(
            looper = android.os.Looper.getMainLooper(),
            engineControl = ctl,
            onSkipNext = { sequencer.skipNext(fast = true) }, // the Apple Music session's next is a remote controller's
            onSkipPrevious = { sequencer.skipPrevious() },
            canSkip = { sequencer.isRunning },
            // A session stop is the full set stop (abandon the run + disarm), not a bare engine stop.
            onStop = { scope.launch { stop() } },
            isHeld = { sequencer.isHeldForResume },
            resumeHeld = { sequencer.resumeFromHold() },
        ).also { amAdapter = it }
    }

    /** ▶ after an interruption: re-queue the same song and seek back to where it was cut off (device-only). */
    private fun resumeAppleMusicAfterInterruption(backend: AppleMusicBackend, atSeconds: Double) {
        val row = backend.currentRow() ?: return
        val amId = amCurrentAmId ?: return
        amResuming = true
        sequencerScope.launch {
            try {
                val ok = runCatching {
                    backend.play(amId, row.songId, row.title, row.artist, row.albumId, PlayContext(PlayContext.SOURCE_SETLIST), resume = true)
                }.getOrDefault(false)
                if (ok) {
                    backend.seekNow((atSeconds * 1000).toLong())
                    amMonitor.noteSeek((atSeconds * 1000).toLong())
                }
                // else: it never came back - the interrupted hold (and its notice) stays; nothing advances.
            } finally {
                amResuming = false
            }
        }
    }

    private fun startAppleMusicMonitor(backend: AppleMusicBackend, songId: String, lengthMs: Long?) {
        amMonitor.arm(lengthMs)
        amPollJob?.cancel()
        backend.itemEndedListener = { amMonitor.onSdkItemEnded()?.let { dispatchAm(songId, it) } }
        amPollJob = sequencerScope.launch {
            while (this.isActive && !amMonitor.isFinished) {
                kotlinx.coroutines.delay(AppleMusicEndMonitor.POLL_MS)
                if (amResuming) continue
                val row = backend.currentRow()
                if (row == null) {
                    // The engine dropped the row without us stopping it: a steady-state SDK error => dead source.
                    amMonitor.disarm()
                    sequencer.handleFailed(songId)
                    break
                }
                if (row.songId != songId) { amMonitor.disarm(); break } // a foreign play took over
                val snap = backend.snapshot()
                amMonitor.tick(AmObservation(snap.status, snap.positionMs))?.let { dispatchAm(songId, it) }
            }
        }
    }

    /**
     * iOS `onNearEnd`: the AM track is in its last 8 s - presign the NEXT row's manifest URL now (the cache the start
     * path reads) so the hand-off pays no presign after the end. Best-effort: a failure is the same failure the real
     * start would meet, and is handled there.
     */
    private fun warmNextAfterAppleMusic(songId: String) {
        val next = sequencer.state.value.upcoming.firstOrNull() ?: return
        sequencerScope.launch {
            val mode = runCatching { PlaybackSettings(settings).mode() }.getOrDefault(PlaybackMode.CLOUD)
            val src = runCatching { rowResolvers.resolve(next, mode) }.getOrNull()
            val issued = urls.prefetchNextRow(next.resolveId, src, settings.current().hasRipServer)
            NPLog.lane(NPLog.PLAYBACK, "[playback] am near-end song=$songId next=${next.id} backend=${src?.backend ?: "none"} presignPrefetch=$issued")
        }
    }

    private fun dispatchAm(songId: String, ev: AmEvent) {
        when (ev) {
            AmEvent.FirstAudio -> Unit // play() already confirmed PLAYING and closed the start window
            is AmEvent.Ended -> sequencer.handleAppleMusicEnded(songId, ev.reason)
            AmEvent.Restarted -> sequencer.handleAppleMusicRestarted(songId)
            is AmEvent.Interrupted -> sequencer.noteAppleMusicInterrupted(songId)
            AmEvent.Resumed -> sequencer.noteAppleMusicResumed(songId)
            AmEvent.NearEnd -> warmNextAfterAppleMusic(songId)
        }
    }

    /** Monotonic id of the latest loadAppleMusic; a cancelled start only restores state if it is still the latest. */
    private val amStartSeq = java.util.concurrent.atomic.AtomicLong(0)

    /** Cancelled AM start (the SDK was already stopped by AppleMusicBackend.play): restore the prior backend, unconditionally unless superseded. */
    private suspend fun restoreCancelledAppleMusicStart(prior: ActiveBackend, seq: Long) {
        restoreAfterCancelledAmStart(
            stillOwner = amStartSeq.get() == seq,
            prior = prior,
            clearAmId = { amCurrentAmId = null },
            setBackend = { activeBackend = it },
            resumeExo = { withController { it.play() } },
        )
        NPLog.lane(NPLog.PLAYBACK, "am start cancelled: backend restored=$prior")
    }

    /** The sequencer's Apple Music row: SDK plays it, the adapter fronts the session, the monitor watches it. */
    /** A `yt_` row: Exo and Apple Music go quiet, the embedded player loads and is shown by the overlay. */
    private suspend fun loadYouTube(request: PlayRequest, src: com.levi.pocketdj.playback.sequencer.YouTubeSource) {
        val item = request.item
        val entryGeneration = sequencer.state.value.playGeneration
        ripWatchJob?.cancel()
        ripWatchJob = null
        ripSession.cancel()
        stopAppleMusic()
        withController {
            it.stop()
            it.clearMediaItems()
        }
        if (sequencer.state.value.playGeneration != entryGeneration) throw CancellationException("superseded by a foreign play")
        playGeneration.incrementAndGet()
        urlRetriedFor = null
        withContext(Dispatchers.Main) {
            activeBackend = ActiveBackend.YOUTUBE
            sequencerOwnsPlayer = true
            if (!youtube.load(src.songId, (request.resumeAtMs ?: 0L) / 1000.0, src.videoId)) {
                activeBackend = ActiveBackend.EXO
                throw IllegalStateException("not a YouTube row: ${src.songId}")
            }
            sequencer.onFirstAudio(item.id, "youtube")
        }
    }

    private suspend fun loadAppleMusic(request: PlayRequest, src: AppleMusicSource) {
        val backend = appleMusicBackend ?: throw IllegalStateException("Apple Music engine unavailable")
        val item = request.item
        val entryGeneration = sequencer.state.value.playGeneration
        val merged = catalog.state.value.catalog
        val song = merged?.songsById?.get(item.id)
        ripWatchJob?.cancel()
        ripWatchJob = null
        ripSession.cancel()
        amMonitor.disarm()
        amPollJob?.cancel()
        if (activeBackend == ActiveBackend.YOUTUBE) withContext(Dispatchers.Main) { youtube.stop() }
        val prior = activeBackend
        val startSeq = amStartSeq.incrementAndGet()
        // Claim ownership first so Exo's IPC-delayed pause/stop events cannot clobber the AM card.
        activeBackend = ActiveBackend.APPLE_MUSIC
        if (prior == ActiveBackend.EXO) withController { it.pause() }
        // Hold the session claim until the Exo teardown below is done: the SDK reaches PLAYING (and the
        // adapter would take the MediaSession) before play() returns, and a teardown stop() sent through
        // the session would then land on the adapter and kill the Apple Music audio just started.
        val adapter = withContext(Dispatchers.Main) { ensureAmAdapter(backend).also { it.holdClaims() } }
        try {
        amCurrentAmId = src.appleMusicId
        // FR1: a cancelled start rethrows after stopping the SDK (see runCancellableAppleMusicStart).
        val started = runCancellableAppleMusicStart(
            play = {
                backend.play(src.appleMusicId, item.id, song?.name ?: item.title, song?.artist ?: item.artist, song?.albumId, request.context)
            },
            abort = { restoreCancelledAppleMusicStart(prior, startSeq) },
        )
        if (!started) {
            activeBackend = prior
            if (prior == ActiveBackend.EXO) withController { it.play() }
            throw IllegalStateException("Apple Music did not start song=${item.id}")
        }
        if (sequencer.state.value.playGeneration != entryGeneration) {
            throw CancellationException("superseded by a foreign play")
        }
        playGeneration.incrementAndGet()
        urlRetriedFor = null
        withContext(Dispatchers.Main) { sequencerOwnsPlayer = true }
        withController {
            it.stop()
            it.clearMediaItems()
        }
        withContext(Dispatchers.Main) {
            adapter.releaseClaims()
            startAppleMusicMonitor(backend, item.id, item.lengthMs)
            amController?.let { amAdapter?.onEngineChanged() }
            sequencer.onFirstAudio(item.id, "am")
        }
        } finally {
            withContext(kotlinx.coroutines.NonCancellable + Dispatchers.Main) { adapter.releaseClaims() }
        }
    }

    /**
     * Poll-style position read for the scrubber composable ONLY — deliberately
     * not a hot StateFlow so ~4 Hz position ticks don't recompose the world
     * (specs/playback.md §5.5).
     */
    // ---- P2-MM-5: swap-on-land (np-mix-mode §4.2) ----------------------------------------------------

    /** Set by [com.levi.pocketdj.playback.npmix.NpMixWiring]: a failed hand-off file may revert once. True = handled. */
    @Volatile var handOffFailed: ((songId: String, url: String?, livePositionMs: Long) -> Boolean)? = null

    /** Completed by the first sound after a swap-on-land reload. */
    @Volatile private var handOffAudio: kotlinx.coroutines.CompletableDeferred<Boolean>? = null

    /** The engine's current item for the hand-off decision (null = nothing loaded / another backend). */
    suspend fun handOffPlaying(): com.levi.pocketdj.playback.npmix.SwapOnLand.Playing? = withContext(Dispatchers.Main) {
        if (activeBackend != ActiveBackend.EXO || !sequencerOwnsPlayer || !exoFronts()) return@withContext null
        val c = obtainController()
        val item = c.currentMediaItem ?: return@withContext null
        val extras = item.requestMetadata.extras
        val url = extras?.getString(PlaybackContract.EXTRA_URL) ?: item.requestMetadata.mediaUri?.toString() ?: return@withContext null
        val clipStart = extras?.getLong(PlaybackContract.EXTRA_CLIP_START_MS, -1L)?.takeIf { it >= 0 }
        val clipEnd = extras?.getLong(PlaybackContract.EXTRA_CLIP_END_MS, -1L)?.takeIf { it >= 0 }
        com.levi.pocketdj.playback.npmix.SwapOnLand.Playing(
            songId = item.mediaId,
            url = url,
            clipStartMs = clipStart,
            clipEndMs = clipEnd,
            positionMs = rawPositionMs(c),
            durationMs = (RunTransportBus.rawPlayer?.duration ?: c.duration).takeIf { it != androidx.media3.common.C.TIME_UNSET },
            isFile = url.startsWith("file:") || url.startsWith("content:") || url.startsWith("/"),
            live = extras?.getBoolean(PlaybackContract.EXTRA_IS_LIVE, false) == true || url.contains("/hls/"),
            hasLoadedItem = c.mediaItemCount > 0,
            trackEnded = c.playbackState == Player.STATE_ENDED,
        )
    }

    /** The engine is rendering or about to (playWhenReady): a hand-off may only continue sound, never start it. */
    suspend fun enginePlayWhenReady(): Boolean = withController { it.playWhenReady }

    /**
     * Replace the CURRENT item of [songId] with [url] (a clip per [clipStartMs]/[clipEndMs]) and resume at [atMs]
     * song-relative. playWhenReady is never touched (no pause event, so the discriminator never reads a listener
     * pause); replace + seek is queued in order on the player, so the top of the file never sounds. The preloaded
     * next row stays in the window. False = the engine no longer holds that row.
     */
    suspend fun swapCurrentItem(songId: String, url: String, clipStartMs: Long?, clipEndMs: Long?, atMs: Long): Boolean {
        val t0 = android.os.SystemClock.elapsedRealtime()
        val ok = withController { c ->
            val idx = c.currentMediaItemIndex
            val cur = c.currentMediaItem
            if (cur == null || cur.mediaId != songId || !sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO) return@withController false
            val wasRun = albumRunMediaId != null
            val extras = Bundle(cur.requestMetadata.extras ?: Bundle()).apply {
                // A swapped item has its own song window: it is no longer an album run item.
                remove(PlaybackContract.EXTRA_ALBUM_RUN)
                putString(PlaybackContract.EXTRA_URL, url)
                remove(PlaybackContract.EXTRA_CLIP_START_MS)
                remove(PlaybackContract.EXTRA_CLIP_END_MS)
                clipStartMs?.let { putLong(PlaybackContract.EXTRA_CLIP_START_MS, it) }
                clipEndMs?.let { putLong(PlaybackContract.EXTRA_CLIP_END_MS, it) }
            }
            val next = cur.buildUpon()
                .setUri(url)
                .setClippingConfiguration(MediaItem.ClippingConfiguration.UNSET)
                .setRequestMetadata(MediaItem.RequestMetadata.Builder().setMediaUri(Uri.parse(url)).setExtras(extras).build())
                .build()
            handOffAudio = kotlinx.coroutines.CompletableDeferred()
            if (wasRun) clearAlbumRun()
            c.replaceMediaItem(idx, next)
            // The hop onto the main thread took time while the stream kept playing: resume where it is NOW.
            val elapsed = if (c.playWhenReady) (android.os.SystemClock.elapsedRealtime() - t0).coerceAtLeast(0L) else 0L
            c.seekTo(idx, atMs + elapsed)
            c.prepare()
            true
        }
        if (!ok) handOffAudio = null
        return ok
    }

    /**
     * P2-MM-8: the NP DSP is about to START the sequencer's current row on its growing file. The outgoing source goes
     * quiet (Apple Music stops; a rip-on-demand wait ends) and the controller is the sequencer's again, exactly as a
     * normal load leaves it - the DSP's session player takes the MediaSession when the engine engages.
     */
    suspend fun claimForDsp() {
        ripWatchJob?.cancel()
        ripWatchJob = null
        ripSession.cancel()
        stopAppleMusic()
        activeBackend = ActiveBackend.EXO
        sequencerOwnsPlayer = true
    }

    /**
     * P2-MM-8: a touch hand-off left the presigned stream paused in ExoPlayer; the growing file could not carry the row,
     * so resume that stream at [atMs] (song-relative). False = ExoPlayer no longer holds [songId].
     */
    suspend fun resumeStreamAt(songId: String, atMs: Long): Boolean = withController { c ->
        if (c.currentMediaItem?.mediaId != songId || !sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO) return@withController false
        c.seekTo(atMs)
        c.prepare()
        c.play()
        true
    }

    /** Suspends until the first sound after the last [swapCurrentItem], or [timeoutMs]. */
    suspend fun awaitHandOffAudio(timeoutMs: Long): Boolean {
        val d = handOffAudio ?: return false
        val heard = kotlinx.coroutines.withTimeoutOrNull(timeoutMs) { d.await() } ?: false
        if (handOffAudio === d) handOffAudio = null // never hand a completed/expired signal to the next hand-off
        return heard
    }

    /** P2-MM-9: Apple Music is the active backend AND audibly playing (the hand-off's `wasPlaying`). */
    val appleMusicAudiblyPlaying: Boolean
        get() = activeBackend == ActiveBackend.APPLE_MUSIC &&
            appleMusicBackend?.snapshot()?.status == com.levi.pocketdj.playback.am.AmStatus.PLAYING

    /** P2-MM-9: the Apple Music engine's position, or null when it cannot be read (never a 0 stand-in). */
    fun appleMusicPositionMsOrNull(): Long? =
        if (activeBackend == ActiveBackend.APPLE_MUSIC) appleMusicBackend?.snapshot()?.positionMs else null

    suspend fun currentPositionMs(): Long =
        if (activeBackend == ActiveBackend.APPLE_MUSIC) {
            appleMusicBackend?.currentPositionMs() ?: 0L
        } else {
            withController { it.currentPosition }
        }

    /** Release the controller connection (the service keeps playing). */
    fun release() {
        val current = controller ?: return
        controller = null
        current.removeListener(playerListener)
        current.release()
    }

    // ---- internals ---------------------------------------------------------

    private suspend fun playAlbumQueue(
        album: IndexAlbum,
        startSongId: String?,
        playContext: PlayContext,
    ): PlayOutcome {
        val merged = catalog.state.value.catalog
            ?: return PlayOutcome.Failed("Catalog not loaded yet")
        val ripConfigured = settings.current().hasRipServer

        // Black-artists-only: a non-black START song is refused outright, never silently replaced by the first black track.
        if (sequencer.blackOnlySession && startSongId != null) {
            val verdict = com.levi.pocketdj.data.edition.BlackOnlyGate.single(true, merged.songsById[startSongId], blackCreditsNow())
            if (verdict is com.levi.pocketdj.data.edition.BlackOnlyGate.Verdict.Refuse) return PlayOutcome.Failed(verdict.notice)
        }

        // Manifest hits only — metadata-only tracks are skipped in queues.
        val playableAll = merged.tracks(album).mapNotNull { song ->
            val action = PlayResolver.resolveBurnedFirst(song.id, rips.entry(song.id), false, burnedFile(song.id), { id, _ -> rips.effectiveStartMs(id) }, { id, st, len -> rips.analogEndMs(id, st, len) })
            (action as? PlayAction.Stream)?.let { song to it }
        }
        // Black-artists-only session: the album queue keeps only black rows (the session flag is read once here).
        val playable = if (!sequencer.blackOnlySession) playableAll else {
            com.levi.pocketdj.data.edition.BlackOnlyGate.filterAlbum(true, playableAll, { it.first }, blackCreditsNow())
                .also { if (it.isEmpty() && playableAll.isNotEmpty()) return PlayOutcome.Failed(com.levi.pocketdj.playback.sequencer.BLACK_ONLY_SKIP_NOTICE) }
        }
        if (playable.isEmpty()) {
            // Fall back to the single-song ladder (may trigger a rip).
            return if (startSongId != null) {
                play(startSongId, queueAlbumContext = false, playContext = playContext)
            } else if (ripConfigured) {
                PlayOutcome.Failed("No ripped tracks on this album yet")
            } else {
                PlayOutcome.NotPlayable(PlayAction.MetadataOnly.Reason.NO_SERVER_CONFIGURED)
            }
        }

        var startIndex = playable.indexOfFirst { it.first.id == startSongId }
        if (startIndex < 0) startIndex = 0

        // Non-sequencer queue path (track tap / playAlbum): an unbounded analog item plays to the album file's
        // natural end, so queue items after it would double-play the album tail.
        val lastIndex = lastQueueIndex(playable.map { it.second.isUnboundedAnalog }, startIndex)

        val serverConfigured = ripConfigured
        val queueEntries = playable.subList(0, lastIndex + 1)
        // Presign ONLY the start item before playback begins (a hung presign must not hold ▶);
        // the rest start from the direct URL and are swapped to fresh presigned URLs by
        // refreshAhead() while the current song plays (and re-resolved again at each transition).
        val resolved = queueEntries.mapIndexed { index, (song, action) ->
            if (index == startIndex) urls.resolve(song.id, action, serverConfigured) else action
        }
        urls.prefetch(
            queueEntries.drop(startIndex + 1).take(PlaybackUrlResolver.AHEAD).map { it.first.id },
            serverConfigured,
        )
        val queue = queueEntries.mapIndexed { index, (song, _) ->
            val action = resolved[index]
            mediaItem(
                songId = song.id,
                action = action,
                song = song,
                album = album,
                playContext = playContext,
            )
        }
        setQueueAndPlay(queue, startIndex)
        refreshAhead()
        return PlayOutcome.Started
    }

    private suspend fun startRipAndPlay(songId: String, playContext: PlayContext): PlayOutcome {
        val job = try {
            ripServer.requestRip(songId)
        } catch (error: RipServerClient.RipServerException) {
            return PlayOutcome.Failed(error.message ?: "Rip failed")
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            return PlayOutcome.Failed(error.message ?: "Rip failed")
        }

        if (job.isReady) {
            playResolvedUrl(songId, job.url!!, playContext)
            return PlayOutcome.Started
        }
        val jobId = job.jobId
            ?: return PlayOutcome.Failed(job.error ?: "Rip did not start")

        // "Preparing…" path: bounded 20 s interactive wait. A queued rip that outlives it is
        // NOT a failure ("Still ripping…"): the tracker keeps polling and refreshes the manifest
        // + fires onRipReady when it lands, so the row flips playable without another tap.
        _preparingSongId.value = songId
        _lastError.value = null
        val gen = playGeneration.get()
        val wait = RipPlayWait(
            awaitReady = { ripServer.awaitReadyInteractive(it) },
            refreshManifest = { rips.refresh() },
            presignedUrl = { presigns?.urlFor(it) },
            tracker = ripTracker,
        )
        scope.launch {
            try {
                when (
                    val result = wait.run(songId, jobId) {
                        playGeneration.get() == gen && _preparingSongId.value == songId
                    }
                ) {
                    is RipPlayWait.Result.Play -> playResolvedUrl(songId, result.url, playContext)
                    RipPlayWait.Result.StillRipping ->
                        if (playGeneration.get() == gen) {
                            _lastError.value = "Still ripping — this track will be playable in a few minutes."
                        }
                    RipPlayWait.Result.Superseded -> Unit
                }
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                if (playGeneration.get() == gen) _lastError.value = error.message ?: "Rip failed"
            } finally {
                _preparingSongId.compareAndSet(songId, null)
            }
        }
        return PlayOutcome.Preparing(songId, jobId)
    }

    /**
     * The Apple Music rungs (specs/applemusic.md §6.0 rungs 2–3). Returns a
     * [PlayOutcome] when AM handled the song (full-track OR preview), or null so
     * the caller falls through to rip-on-demand / metadata-only. Fully guarded —
     * any AM failure returns null, never a crash (the classic ladder still runs).
     */
    private suspend fun tryAppleMusic(
        songId: String,
        song: IndexSong?,
        merged: com.levi.pocketdj.data.catalog.MergedCatalog?,
        playContext: PlayContext?,
        onFullTrackStarted: () -> Unit = {},
    ): PlayOutcome? {
        // "YouTube only" mode: no Apple Music full track or preview; the row falls through to rip / YouTube.
        if (!runCatching { settings.current().useAppleMusic }.getOrDefault(true)) return null
        val amId = song?.appleMusicId?.takeIf { it.isNotBlank() } ?: return null
        val resolver = previewResolver ?: return null
        val ctx = playContext ?: PlayContext.BROWSER
        val album = song.albumId?.let { merged?.albumsById?.get(it) }

        // Rung 2: full-track (device-only). Hand audio to the AM engine ONLY once
        // it CONFIRMS it is actually playing (backend.play awaits a real PLAYING /
        // error signal, not just the synchronous prepare()). The current ExoPlayer
        // track is PAUSED — not stopped/cleared — during the attempt, so a
        // full-track that can't play (region-locked, subscription hiccup, catalog
        // miss) resumes it instead of leaving silence, and falls through to the
        // preview rung below. Contrast startRipAndPlay, which likewise never
        // disrupts current playback until the new source is ready.
        val backend = appleMusicBackend
        var pausedExo = false
        if (backend != null && runCatching { backend.canPlayFullTrack() }.getOrDefault(false)) {
            // Claim ownership up-front so the ExoPlayer listener's IPC-delayed
            // pause/stop/clear events can't overwrite the AM now-playing card.
            val prior = activeBackend
            activeBackend = ActiveBackend.APPLE_MUSIC
            if (prior == ActiveBackend.EXO) {
                pausedExo = true
                withController { it.pause() }
            }
            // Hold the session claim across the Exo teardown (see loadAppleMusic).
            val adapter = withContext(Dispatchers.Main) { ensureAmAdapter(backend).also { it.holdClaims() } }
            val started = try { runCatching {
                backend.play(amId, songId, song.name, song.artist, song.albumId, ctx)
            }.getOrDefault(false) } catch (e: Throwable) {
                withContext(kotlinx.coroutines.NonCancellable + Dispatchers.Main) { adapter.releaseClaims() }
                throw e
            }
            if (started) {
                // AM truly owns audio now → release ExoPlayer for good (guarded
                // events are ignored because activeBackend == APPLE_MUSIC).
                withContext(Dispatchers.Main) {
                    sequencerOwnsPlayer = false
                    sequencer.noteForeignPlay()
                    sequencer.retirePendingStart()
                }
                try {
                    withController {
                        it.stop()
                        it.clearMediaItems()
                    }
                } finally {
                    // PB-8: front the session with the adapter so exactly one card exists (device only).
                    withContext(kotlinx.coroutines.NonCancellable + Dispatchers.Main) {
                        adapter.releaseClaims()
                        adapter.onEngineChanged()
                    }
                }
                onFullTrackStarted()
                return PlayOutcome.Started
            }
            withContext(Dispatchers.Main) { adapter.releaseClaims() }
            // Full-track failed to start → relinquish ownership to whatever owned
            // audio before, and fall through to the preview rung.
            activeBackend = prior
        }

        // Rung 3: 30-second preview via ExoPlayer (emulator-OK).
        val previewUrl = runCatching { resolver.previewUrl(amId) }.getOrNull()
        if (previewUrl == null) {
            // Nothing playable for this song. If we paused a live ExoPlayer track
            // for a failed full-track attempt, resume it so the attempt never
            // leaves silence; the caller then returns NotPlayable honestly.
            if (pausedExo) withController { it.play() }
            return null
        }
        val item = mediaItem(
            songId = songId,
            action = PlayAction.Stream(previewUrl),
            song = song,
            album = album,
            playContext = ctx,
            isPreview = true,
        )
        setQueueAndPlay(listOf(item), 0, adoptSongId = songId)
        return PlayOutcome.Started
    }

    private suspend fun playResolvedUrl(songId: String, url: String, playContext: PlayContext) {
        val merged = catalog.state.value.catalog
        val song = merged?.songsById?.get(songId)
        val album = song?.albumId?.let { merged.albumsById[it] }
        val item = mediaItem(
            songId = songId,
            action = PlayAction.Stream(url),
            song = song,
            album = album,
            playContext = playContext,
        )
        setQueueAndPlay(listOf(item), 0, adoptSongId = songId)
    }

    private fun mediaItem(
        songId: String,
        action: PlayAction.Stream,
        song: IndexSong?,
        album: IndexAlbum?,
        playContext: PlayContext,
        isPreview: Boolean = false,
        originCollectionId: String? = null,
        titleFallback: String? = null,
        artistFallback: String? = null,
        albumRun: Boolean = false,
    ): MediaItem {
        val artUri = album?.artCandidates()?.firstOrNull() ?: album?.let { artFallback(it) }
        val isLive = action.url.contains("/hls/")
        if (action.clipStartMs != null || action.clipEndMs != null) {
            NPLog.lane(NPLog.PLAYBACK, "clip song=${album?.id ?: "-"} start=${action.clipStartMs} end=${action.clipEndMs}")
        }
        val extras: Bundle = bundleOf(
            PlaybackContract.EXTRA_URL to action.url,
            PlaybackContract.EXTRA_SOURCE to playContext.source,
            PlaybackContract.EXTRA_IS_LIVE to isLive,
            PlaybackContract.EXTRA_IS_PREVIEW to isPreview,
        ).apply {
            action.clipStartMs?.let { putLong(PlaybackContract.EXTRA_CLIP_START_MS, it) }
            action.clipEndMs?.let { putLong(PlaybackContract.EXTRA_CLIP_END_MS, it) }
            playContext.contextId?.let { putString(PlaybackContract.EXTRA_CONTEXT_ID, it) }
            playContext.contextName?.let { putString(PlaybackContract.EXTRA_CONTEXT_NAME, it) }
            album?.id?.let { putString(PlaybackContract.EXTRA_ALBUM_ID, it) }
            playContext.runTag?.let { putString(PlaybackContract.EXTRA_RUN_TAG, it) }
            playContext.pocketRun?.let { pr ->
                runCatching { kotlinx.serialization.json.Json.encodeToString(com.levi.pocketdj.data.history.PocketRunTag.serializer(), pr) }
                    .getOrNull()?.let { putString(PlaybackContract.EXTRA_POCKET_RUN, it) }
            }
            originCollectionId?.let { putString(PlaybackContract.EXTRA_ORIGIN_COLLECTION_ID, it) }
            if (albumRun) putBoolean(PlaybackContract.EXTRA_ALBUM_RUN, true)
        }
        return MediaItem.Builder()
            .setMediaId(songId)
            .setRequestMetadata(
                MediaItem.RequestMetadata.Builder()
                    .setMediaUri(Uri.parse(action.url))
                    .setExtras(extras)
                    .build(),
            )
            .setMediaMetadata(
                MediaMetadata.Builder()
                    .setTitle(song?.name ?: titleFallback ?: songId)
                    .setArtist(song?.artist ?: artistFallback)
                    .setAlbumTitle(album?.name)
                    .apply { artUri?.let { setArtworkUri(Uri.parse(it)) } }
                    .build(),
            )
            .build()
    }

    /**
     * Hand audio to ExoPlayer for a NON-sequencer play. [adoptSongId] (a single-row ▶) that is IN the
     * running queue repositions the sequencer's cursor to the nearest occurrence so the set keeps
     * auto-advancing; a non-member single leaves the index untouched. A multi-item queue (album
     * up-next) replaces the run.
     */
    private suspend fun setQueueAndPlay(
        items: List<MediaItem>,
        startIndex: Int,
        adoptSongId: String? = null,
        startPositionMs: Long? = null,
    ) {
        // Single-owner: hand audio to ExoPlayer, stopping the AM engine first.
        cancelRipOnDemand() // a foreign play retires the run's rip-on-demand wait
        clearAlbumRun()
        directSampler?.noteReplacing() // Q89c: the direct row it replaces gets its verdict (<50 % = skipped)
        playGeneration.incrementAndGet()
        urlRetriedFor = null
        stopAppleMusic()
        activeBackend = ActiveBackend.EXO
        withContext(Dispatchers.Main) {
            sequencerOwnsPlayer = when {
                adoptSongId != null -> sequencer.adoptCursor(adoptSongId).also { if (!it) sequencer.noteForeignPlay() }
                items.size > 1 -> {
                    sequencer.noteForeignPlay()
                    sequencer.abandonRun()
                    false
                }
                else -> {
                    // A non-member single: the run is kept but its in-flight start must not load
                    // over the user's pick (slow presign window).
                    sequencer.noteForeignPlay()
                    sequencer.retirePendingStart()
                    false
                }
            }
        }
        withController {
            com.levi.pocketdj.playback.session.SessionSwitchboard.shared.yieldMixToExo()
            it.setMediaItems(items, startIndex, startPositionMs ?: androidx.media3.common.C.TIME_UNSET)
            it.prepare()
            it.play()
        }
        withContext(Dispatchers.Main) { ensureDirectSampler() }
    }

    /** The sequencer's engine: loads ONLY the current row into ExoPlayer. */
    private inner class Media3Port : PlayerPort {
        override suspend fun load(request: PlayRequest) {
            (request.source as? AppleMusicSource)?.let { clearAlbumRun(); loadAppleMusic(request, it); return }
            (request.source as? com.levi.pocketdj.playback.sequencer.YouTubeSource)?.let { clearAlbumRun(); loadYouTube(request, it); return }
            val item = request.item
            if (!sequencerOwnsPlayer) directSampler?.noteReplacing() // Q89c: a run's row replaces a direct single
            // A foreign play retires the sequencer's pending start (generation bump, published); if
            // that happens while we await the presign we must stand down, not load over it.
            val entryGeneration = sequencer.state.value.playGeneration
            val merged = catalog.state.value.catalog
            val song = merged?.songsById?.get(item.id)
            val album = song?.albumId?.let { merged.albumsById[it] }
            // Instant metadata (PB-2): the notification shows the new row before any network resolve.
            val instantMd = MediaMetadata.Builder()
                    .setTitle(song?.name ?: item.title ?: item.id)
                    .setArtist(song?.artist ?: item.artist)
                    .setAlbumTitle(album?.name)
                    .apply { (album?.artCandidates()?.firstOrNull() ?: album?.let { artFallback(it) })?.let { setArtworkUri(Uri.parse(it)) } }
                    .build()
            RunTransportBus.instantMetadata?.invoke(instantMd)
            val ripConfigured = settings.current().hasRipServer
            ripWatchJob?.cancel() // the previous row's live-swap watcher must not touch this one
            ripWatchJob = null
            try {
                val action = when (val src = request.source) {
                    is LocalFileSource -> PlayAction.Stream(src.file.url, src.file.startMs, src.file.endMs)
                    // Presign ONLY the row being started; the next few are warmed below.
                    is StreamSource -> urls.resolve(item.resolveId, src.action, ripConfigured)
                    // Rip-on-demand: the row loads NOW as a placeholder (metadata on the card, BUFFERING);
                    // the service's data source POSTs /rip and reads the durable mp3 when it lands.
                    is RipOnDemandSource -> PlayAction.Stream(RipOnDemandSource.uriFor(src.songId))
                    else -> throw IllegalStateException("No player path for source ${src.backend}")
                }
                if (request.source !is RipOnDemandSource) ripSession.cancel()
                // P2-ALB-4: a row of an in-order album run loads the whole side as ONE item (lead-in from 0:00 for a
                // fresh first song, else its own start; no clip end) - its end is the armed boundary below.
                val plan = request.albumRun?.takeIf { action is PlayAction.Stream && action.clipStartMs != null }
                val playAction = if (plan != null && action is PlayAction.Stream) {
                    action.copy(clipStartMs = plan.clipStartMs, clipEndMs = plan.clipEndMs)
                } else {
                    action
                }
                val mi = mediaItem(
                    songId = item.id,
                    action = playAction,
                    song = song,
                    album = album,
                    playContext = request.context,
                    originCollectionId = request.originCollectionId,
                    titleFallback = item.title,
                    artistFallback = item.artist,
                    albumRun = plan != null,
                )
                albumRunMediaId = if (plan != null) item.id else null
                if (sequencer.state.value.playGeneration != entryGeneration) throw CancellationException("superseded by a foreign play")
                playGeneration.incrementAndGet()
                urlRetriedFor = null
                stopAppleMusic()
                activeBackend = ActiveBackend.EXO
                sequencerOwnsPlayer = true
                val resume = request.resumeAtMs
                val rip = request.source as? RipOnDemandSource
                // Q21: BEFORE the load (the data source joins this one). Joins an in-flight resolution of the same
                // row (one POST per row); retry-in-place (request.reResolve) re-POSTs for a fresh url.
                if (rip != null) {
                    ripSession.begin(
                        rip.songId,
                        capMs = com.levi.pocketdj.playback.session.RipWaitCap.capMs(item.lengthMs, song?.length),
                        via = if (request.reResolve) "retry" else "load",
                        gen = request.generation,
                        reResolve = request.reResolve,
                    )
                }
                withController {
                    com.levi.pocketdj.playback.session.SessionSwitchboard.shared.yieldMixToExo()
                    it.setMediaItems(listOf(mi), 0, resume ?: androidx.media3.common.C.TIME_UNSET)
                    it.prepare()
                    it.play()
                }
                // Always re-armed (or disarmed) by a load: a previous run's boundary must never outlive its item.
                armRun(if (plan != null) item.id else "", plan?.boundaryFileMs, plan?.clipStartMs ?: 0L)
                if (rip != null) watchRipOnDemand(rip.songId, item.id, entryGeneration, mi)
            } catch (e: Throwable) {
                // A failed/superseded load must not leave this row's title over whatever is still loaded.
                RunTransportBus.clearInstantMetadata?.invoke(instantMd)
                throw e
            }
            val ahead = sequencer.state.value.upcomingPlayable.take(PlaybackUrlResolver.AHEAD).map { it.resolveId }
            urls.prefetch(ahead, ripConfigured)
        }

        /**
         * P2-DJ-8: the NP DSP owns [request]'s row (a DJ fade start advanced the sequencer onto it without a load). ExoPlayer
         * goes idle and cleared; the DSP session player keeps the MediaSession (one audio owner, one card writer); the
         * generation bump makes any late ExoPlayer event of the outgoing item stale.
         */
        override suspend fun adoptDsp(request: PlayRequest): Boolean {
            claimForDsp()
            clearAlbumRun()
            urlRetriedFor = null
            val outgoingId = sequencer.state.value.queue.getOrNull(request.index - 1)?.id
            return try {
                withController {
                    // Only the outgoing row is ours to stop: anything else loaded since the fade start belongs to a newer load.
                    val loaded = it.currentMediaItem?.mediaId
                    if (loaded == null || loaded == outgoingId) {
                        playGeneration.incrementAndGet()
                        it.stop()
                        it.clearMediaItems()
                    } else {
                        NPLog.lane(NPLog.PLAYBACK, "[playback] adoptDsp song=${request.item.id} left ExoPlayer alone (holds $loaded)")
                    }
                    true
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                NPLog.lane(NPLog.PLAYBACK, "[playback] adoptDsp song=${request.item.id} failed: ${e.message}")
                false
            }
        }

        override suspend fun loadUrl(request: UrlRequest) {
            val mi = MediaItem.Builder()
                .setMediaId("url:" + request.url)
                .setRequestMetadata(
                    MediaItem.RequestMetadata.Builder()
                        .setMediaUri(Uri.parse(request.url))
                        .setExtras(
                            bundleOf(
                                PlaybackContract.EXTRA_URL to request.url,
                                PlaybackContract.EXTRA_SOURCE to PlayContext.SOURCE_BROWSER,
                                PlaybackContract.EXTRA_IS_LIVE to request.url.contains("/hls/"),
                                PlaybackContract.EXTRA_IS_STREAM to true,
                            ),
                        )
                        .build(),
                )
                .setMediaMetadata(
                    MediaMetadata.Builder().setTitle(request.title).setArtist(request.artist).build(),
                )
                .build()
            playGeneration.incrementAndGet()
            clearAlbumRun()
            stopAppleMusic()
            activeBackend = ActiveBackend.EXO
            sequencerOwnsPlayer = false // the stream's end must never advance a (held) queue
            withController {
                com.levi.pocketdj.playback.session.SessionSwitchboard.shared.yieldMixToExo()
                it.setMediaItems(listOf(mi), 0, if (request.seekMs > 0) request.seekMs else androidx.media3.common.C.TIME_UNSET)
                it.prepare()
                it.play()
            }
        }

        override suspend fun replay(songId: String): Boolean {
            if (!sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO) return false
            // A run item has no clip end (its song end is an armed boundary): a replay needs a fresh, correctly clipped load.
            if (albumRunMediaId != null) return false
            return withController { c ->
                val cur = c.currentMediaItem
                if (cur == null || cur.mediaId != songId) {
                    false
                } else {
                    // Same item, no timeline change: no MEDIA_ITEM_TRANSITION, so no second History row.
                    c.seekTo(0)
                    c.prepare()
                    c.play()
                    true
                }
            }
        }

        override suspend fun preloadNext(request: PlayRequest?): Boolean {
            if (!sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO) return false
            if (request == null) {
                withController { c ->
                    val next = c.currentMediaItemIndex + 1
                    if (c.mediaItemCount > next) c.removeMediaItems(next, c.mediaItemCount)
                }
                return true
            }
            val item = request.item
            val merged = catalog.state.value.catalog
            val song = merged?.songsById?.get(item.id)
            val album = song?.albumId?.let { merged.albumsById[it] }
            val ripConfigured = settings.current().hasRipServer
            val action = when (val src = request.source) {
                is LocalFileSource -> PlayAction.Stream(src.file.url, src.file.startMs, src.file.endMs)
                is StreamSource -> urls.resolve(item.resolveId, src.action, ripConfigured)
                else -> return false // AM / rip-on-demand / unplayable never enter the window
            }
            val mi = mediaItem(
                songId = item.id,
                action = action,
                song = song,
                album = album,
                playContext = request.context,
                originCollectionId = request.originCollectionId,
                titleFallback = item.title,
                artistFallback = item.artist,
            )
            return withController { c ->
                if (c.mediaItemCount == 0) return@withController false
                val next = c.currentMediaItemIndex + 1
                if (c.mediaItemCount > next) c.removeMediaItems(next, c.mediaItemCount)
                c.addMediaItem(next, mi)
                true
            }
        }

        // ---- P2-ALB-4: album run (one engine item per vinyl side) ----

        override fun armBoundary(songId: String, fileMs: Long?, clipStartMs: Long) {
            armRun(songId, fileMs, clipStartMs)
        }

        override fun albumFileState(): AlbumFileState? {
            val c = controller ?: return null
            val runId = albumRunMediaId ?: return null
            if (!sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO || !exoFronts()) return null
            val item = c.currentMediaItem ?: return null
            val extras = item.requestMetadata.extras ?: return null
            if (!extras.getBoolean(PlaybackContract.EXTRA_ALBUM_RUN, false)) return null
            val clip = extras.getLong(PlaybackContract.EXTRA_CLIP_START_MS, -1L).takeIf { it >= 0 } ?: return null
            val dur = (RunTransportBus.rawPlayer?.duration ?: c.duration).takeIf { it > 0 && it != androidx.media3.common.C.TIME_UNSET }
            return AlbumFileState(runId, clip, clip + rawPositionMs(c).coerceAtLeast(0L), c.isPlaying, dur)
        }

        override fun seekInFile(fileMs: Long): Boolean {
            val c = controller ?: return false
            val st = albumFileState() ?: return false
            val itemMs = fileMs - st.clipStartMs
            if (itemMs < 0) return false
            // The RAW engine: the controller's seekTo is song-relative for a run item (and clamped to the song).
            (RunTransportBus.rawPlayer ?: c).seekTo(itemMs)
            // No clockChanged here: the caller arms/retargets next (which announces the NEW song's span).
            return true
        }

        override suspend fun retargetInPlace(item: QueueItem, startPlayback: Boolean): Boolean {
            if (!sequencerOwnsPlayer || activeBackend != ActiveBackend.EXO || albumRunMediaId == null) return false
            // The CURRENT catalog title (a rename made in the waveform editor shows at once), else the row's snapshot.
            val merged = catalog.state.value.catalog
            val song = merged?.songsById?.get(item.id)
            val album = song?.albumId?.let { merged.albumsById[it] }
            val md = MediaMetadata.Builder()
                .setTitle(song?.name ?: item.title)
                .setArtist(song?.artist ?: item.artist)
                .setAlbumTitle(album?.name)
                .apply { (album?.artCandidates()?.firstOrNull() ?: album?.let { artFallback(it) })?.let { setArtworkUri(Uri.parse(it)) } }
                .build()
            val moved = withController { c ->
                val cur = c.currentMediaItem ?: return@withController null
                if (cur.requestMetadata.extras?.getBoolean(PlaybackContract.EXTRA_ALBUM_RUN, false) != true) return@withController null
                // Same URI + clip (the extras ride along), new identity + metadata: Media3 updates it in place.
                val next = cur.buildUpon().setMediaId(item.id).setMediaMetadata(md).build()
                albumRunMediaId = item.id
                RunTransportBus.albumArmer?.expectRetarget(item.id)
                val before = rawPositionMs(c)
                c.replaceMediaItem(c.currentMediaItemIndex, next)
                if (startPlayback) c.play()
                before
            } ?: return false
            guardRetargetPosition(moved)
            RunTransportBus.clockChanged?.invoke() // the song-relative clock restarts at the new song
            val ahead = sequencer.state.value.upcomingPlayable.take(PlaybackUrlResolver.AHEAD).map { it.resolveId }
            urls.prefetch(ahead, settings.current().hasRipServer)
            return true
        }

        override suspend fun pause() = withController { it.pause() }
        override suspend fun resume() = withController { it.play() }
        override suspend fun seekTo(positionMs: Long) = withController { it.seekTo(positionMs) }
        override suspend fun stop() {
            // Only tear the engine down if the sequencer still owns it (a foreign single may be playing).
            if (!sequencerOwnsPlayer) return
            sequencerOwnsPlayer = false
            clearAlbumRun()
            cancelRipOnDemand()
            if (activeBackend == ActiveBackend.APPLE_MUSIC) {
                disarmAppleMusic()
                appleMusicBackend?.stop()
                return
            }
            withController {
                it.stop()
                it.clearMediaItems()
            }
        }
    }

    /** The song id the loaded album run item is currently retitled to (null = no run item loaded by the sequencer). */
    @Volatile private var albumRunMediaId: String? = null

    /** The song clock of the loaded run item: the armed song's span in the shared file + the item's clip start. */
    private class ArmedClock(val songId: String, val clock: com.levi.pocketdj.playback.album.RunClock)

    @Volatile private var armedClock: ArmedClock? = null

    /** Arm the engine's boundary AND publish the song clock the session player translates positions with (P2-ALB-5). */
    private fun armRun(songId: String, fileMs: Long?, clipStartMs: Long) {
        RunTransportBus.albumArmer?.arm(songId, fileMs, clipStartMs)
        val start = if (songId.isEmpty()) null else rips.albumTimeline(songId)?.segment(com.levi.pocketdj.data.edition.SongVariant.baseId(songId))?.startMs
        armedClock = if (start == null) null else ArmedClock(
            songId,
            com.levi.pocketdj.playback.album.RunClock(clipStartMs, com.levi.pocketdj.playback.album.SongSpan(start, fileMs)),
        )
    }

    /** What the session player reads: only while the armed song is the loaded run item's current identity. */
    private fun currentRunClock(): com.levi.pocketdj.playback.album.RunClock? {
        val a = armedClock ?: return null
        return a.clock.takeIf { albumRunMediaId != null && sequencerOwnsPlayer && activeBackend == ActiveBackend.EXO }
    }

    /** The engine's own (file-relative) position: the session controller's value is song-relative for a run item. */
    private fun rawPositionMs(c: MediaController): Long = RunTransportBus.rawPlayer?.currentPosition ?: c.currentPosition

    /** No run item is loaded (or its boundary must not fire): disarm the engine and forget the run identity. */
    private fun clearAlbumRun() {
        albumRunMediaId = null
        armRun("", null, 0L)
    }

    /**
     * Other owners of the audio (DJ tail deck, Stem Lock) bind here: while true an album run never moves in place.
     * ACCEPTANCE GAP: no Android DSP / Mix / DJ-tail / Stem Lock engagement signal exists yet in this package; the run
     * already declines whenever Exo does not front the session ([exoFronts]), which covers the engine hand-overs that
     * exist today. Bind the new signals here when they land.
     */
    @Volatile var albumRunDeclines: () -> Boolean = { false }

    /**
     * Safety net for a Media3 that re-prepared instead of updating the replaced run item in place: if the playhead fell
     * back well behind where it was, seek forward again (the emulator step verifies this never triggers).
     */
    private fun guardRetargetPosition(beforeMs: Long) {
        scope.launch {
            kotlinx.coroutines.delay(500)
            withController { c ->
                val expected = beforeMs + 500
                if (albumRunMediaId != null && rawPositionMs(c) + 1_500 < expected) {
                    NPLog.lane(NPLog.PLAYBACK, "album retarget re-seek from=${rawPositionMs(c)} to=$expected")
                    (RunTransportBus.rawPlayer ?: c).seekTo(expected)
                }
            }
        }
    }

    @Volatile private var ripWatchJob: kotlinx.coroutines.Job? = null

    private fun cancelRipOnDemand() {
        ripWatchJob?.cancel()
        ripWatchJob = null
        ripSession.cancel()
    }

    /**
     * Follow a rip-on-demand row: a LIVE result replaces the placeholder with the HLS stream (waitingForLive,
     * scrubber off, backstop armed); a DURABLE result lets the start watchdog take over while the data source
     * reads the mp3. A failed resolve is left to the data source (it throws -> onPlayerError -> dead source).
     */
    private fun watchRipOnDemand(songId: String, mediaId: String, entryGeneration: Long, placeholder: MediaItem) {
        ripWatchJob?.cancel()
        ripWatchJob = sequencerScope.launch {
            val result = try {
                // The load already began this row's resolution: join it, never start a second POST (Q21).
                (ripSession.join(songId) ?: ripSession.begin(songId, via = "watch", gen = entryGeneration)).await()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                return@launch
            }
            if (sequencer.state.value.playGeneration != entryGeneration) return@launch
            when (result) {
                is RipResolution.Durable -> sequencer.noteSourceResolved(songId)
                is RipResolution.Live -> {
                    val live = withUrl(placeholder, result.url)
                    val extras = Bundle(live.requestMetadata.extras ?: Bundle()).apply {
                        putBoolean(PlaybackContract.EXTRA_IS_LIVE, true)
                        remove(PlaybackContract.EXTRA_CLIP_START_MS)
                        remove(PlaybackContract.EXTRA_CLIP_END_MS)
                    }
                    val liveItem = live.buildUpon().setRequestMetadata(
                        MediaItem.RequestMetadata.Builder().setMediaUri(Uri.parse(result.url)).setExtras(extras).build(),
                    ).build()
                    var swapped = false
                    withController { c ->
                        if (c.currentMediaItem?.mediaId == mediaId) {
                            com.levi.pocketdj.playback.session.SessionSwitchboard.shared.yieldMixToExo()
                            c.setMediaItems(listOf(liveItem), 0, androidx.media3.common.C.TIME_UNSET)
                            c.prepare()
                            c.play()
                            swapped = true
                        }
                    }
                    if (swapped && sequencer.state.value.playGeneration == entryGeneration) {
                        sequencer.noteLive(songId)
                        sequencer.noteSourceResolved(songId)
                        result.jobId?.let { ripTracker?.pollToReady(songId, it) }
                    }
                }
            }
        }
    }

    /** Release the AM engine's native resources (sign-out / teardown). */
    fun releaseAppleMusic() {
        appleMusicBackend?.release()
    }

    private fun snapshot(player: Player): NowPlayingInfo? {
        val item = player.currentMediaItem ?: return null
        val extras = item.requestMetadata.extras
        return NowPlayingInfo(
            songId = item.mediaId,
            title = item.mediaMetadata.title?.toString(),
            artist = item.mediaMetadata.artist?.toString(),
            albumId = extras?.getString(PlaybackContract.EXTRA_ALBUM_ID),
            isPlaying = player.isPlaying,
            durationMs = player.duration.takeIf { it != androidx.media3.common.C.TIME_UNSET },
            isLive = extras?.getBoolean(PlaybackContract.EXTRA_IS_LIVE, false) ?: false,
            isPreview = extras?.getBoolean(PlaybackContract.EXTRA_IS_PREVIEW, false) ?: false,
            context = PlayContext(
                source = extras?.getString(PlaybackContract.EXTRA_SOURCE)
                    ?: PlayContext.SOURCE_BROWSER,
                contextId = extras?.getString(PlaybackContract.EXTRA_CONTEXT_ID),
                contextName = extras?.getString(PlaybackContract.EXTRA_CONTEXT_NAME),
            ),
        )
    }

    /** MediaController is main-thread confined; every touch hops to Main. */
    private suspend fun <T> withController(block: (MediaController) -> T): T =
        withContext(Dispatchers.Main) {
            block(obtainController())
        }

    private suspend fun obtainController(): MediaController {
        controller?.let { return it }
        return controllerMutex.withLock {
            controller ?: run {
                val token = SessionToken(context, ComponentName(context, PlaybackService::class.java))
                val built = MediaController.Builder(context, token)
                    .setConnectionHints(android.os.Bundle().apply { putBoolean(INTERNAL_HINT, true) })
                    .buildAsync().await()
                built.addListener(playerListener)
                _nowPlaying.value = snapshot(built)
                controller = built
                built
            }
        }
    }

}

private suspend fun <T> ListenableFuture<T>.await(): T =
    suspendCancellableCoroutine { continuation ->
        addListener(
            {
                try {
                    continuation.resumeWith(Result.success(get()))
                } catch (error: Exception) {
                    continuation.resumeWith(Result.failure(error))
                }
            },
            MoreExecutors.directExecutor(),
        )
        continuation.invokeOnCancellation { cancel(false) }
    }

/** True when [mediaId] is the Tune-In item for stream [url] (see `loadUrl`'s `"url:" + url` id). */
fun isTuneInMediaId(mediaId: String?, url: String): Boolean = mediaId == "url:$url"

/** Last queue index kept for the raw (non-sequencer) album queue: truncate after the first unbounded analog item at or past [startIndex]. */
internal fun lastQueueIndex(unbounded: List<Boolean>, startIndex: Int): Int =
    unbounded.withIndex().firstOrNull { (i, u) -> i >= startIndex && u }?.index ?: unbounded.lastIndex
