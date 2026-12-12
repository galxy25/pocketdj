package com.levi.pocketdj.playback

import android.app.PendingIntent
import android.content.Intent
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.session.MediaSession
import androidx.media3.session.LibraryResult
import androidx.media3.session.MediaLibraryService
import androidx.media3.session.MediaConstants
import com.google.common.collect.ImmutableList
import com.levi.pocketdj.auto.AutoLibraryCallback
import com.levi.pocketdj.auto.AutoNode
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import com.levi.pocketdj.playback.durable.HeldQueue
import com.levi.pocketdj.playback.sequencer.RepeatMode
import com.levi.pocketdj.playback.session.FavoriteCommand
import com.levi.pocketdj.playback.session.MediaButtonPrefs
import com.levi.pocketdj.playback.session.SequencerControl
import com.levi.pocketdj.playback.session.SequencerForwardingPlayer
import com.levi.pocketdj.playback.session.SessionSwitchboard
import com.levi.pocketdj.playback.session.TransportLog
import com.levi.pocketdj.playback.session.TransportOwner
import androidx.media3.session.SessionCommand
import androidx.media3.session.CommandButton
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.cancel
import androidx.media3.session.SessionCommands
import androidx.media3.session.SessionResult
import androidx.media3.session.SessionError

/**
 * The one audio owner (locked decision 4): Media3 ExoPlayer hosted in a
 * MediaSessionService — the media-style notification (art + transport) and
 * lock-screen controls come from the session for free.
 *
 * Also the single History recording site: `onMediaItemTransition` behind an
 * id-changed gate emits [PlayStarted] into [PlayEventBus] (specs/history.md §4)
 * — never `onIsPlayingChanged`, which would double-count pause/resume.
 */
/** Connection hint set by the in-app MediaController so its commands are not logged as remote `rc`. */
const val INTERNAL_HINT = "pdj.internal"

class PlaybackService : MediaLibraryService() {

    private var mediaSession: MediaLibrarySession? = null
    private val resumeExecutor: java.util.concurrent.ExecutorService by lazy { java.util.concurrent.Executors.newSingleThreadExecutor { r -> Thread(r, "pdj-resumption") } }
    private var autoScope: kotlinx.coroutines.CoroutineScope? = null
    /** Latest search only (one entry): a keystroke-per-query session must not accumulate results. */
    @Volatile private var autoSearchLatest: Pair<String, List<AutoNode>>? = null

    /** SURF-8: the Android Auto browse/selection logic, built on the first library request (never on a plain start). */
    private val auto: AutoLibraryCallback by lazy {
        val app = com.levi.pocketdj.di.AppGraph.get(applicationContext)
        val scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.Main.immediate)
        autoScope = scope
        val data = com.levi.pocketdj.auto.AppAutoData(app)
        val forYouSource = com.levi.pocketdj.auto.AppAutoForYouSource(app)
        val pocketsSource = com.levi.pocketdj.auto.AppAutoPocketsSource(app)
        val main = android.os.Handler(android.os.Looper.getMainLooper())
        val cb = AutoLibraryCallback(
            tree = com.levi.pocketdj.auto.AutoBrowseTree(
                data,
                // SURF-9: the Mix tab appears once the Mix facade is wired (cheap: nothing builds until used).
                mix = app.shellGraph.shellActions.mixFacade?.let {
                    com.levi.pocketdj.auto.AutoMixTab(it, com.levi.pocketdj.auto.AppAutoMixExtras(app, it))
                },
                // SURF-7: the frozen For You tab (cached snapshot only; nothing refreshes or ranks on connect).
                forYou = com.levi.pocketdj.auto.AutoForYou(forYouSource, data::song),
                // P2-POC-16: "▶ Pocket for now" + "Pockets right now" on top of For You.
                pockets = com.levi.pocketdj.auto.AutoPockets(pocketsSource),
                // SURF-8: Up Next (unplayed sequencer rows keyed by uid); the sequencer owns the queue, no Timeline.
                upNext = com.levi.pocketdj.auto.AutoUpNext(com.levi.pocketdj.auto.AppAutoUpNextSource(app), data::song),
            ),
            addTargets = com.levi.pocketdj.auto.AutoAddTargets(com.levi.pocketdj.auto.AppAutoAddSink(app.collections)),
            player = com.levi.pocketdj.auto.AppAutoPlayer(app),
            scope = scope,
            toast = { msg -> main.post { android.widget.Toast.makeText(applicationContext, msg, android.widget.Toast.LENGTH_SHORT).show() } },
            // Phone toasts never reach the head unit: failures also go out as a session error the host displays.
            carError = { msg ->
                main.post {
                    mediaSession?.sendError(
                        androidx.media3.session.SessionError(androidx.media3.session.SessionError.ERROR_UNKNOWN, msg),
                    )
                }
            },
            notifyChildrenChanged = { parent, count -> mediaSession?.notifyChildrenChanged(parent, count, null) },
            recentTargets = {
                app.collections.recentAddTargets.mapNotNull {
                    val k = when (it.kind) {
                        com.levi.pocketdj.data.collections.AddTarget.Kind.POCKET -> com.levi.pocketdj.auto.AutoTargetKind.POCKET
                        com.levi.pocketdj.data.collections.AddTarget.Kind.PLAYLIST -> com.levi.pocketdj.auto.AutoTargetKind.PLAYLIST
                    }
                    k to it.id
                }
            },
            // Cache-first, single-flight, idempotent: the same load the app runs on every cold start.
            warmUp = { app.catalogRepository.loadIfNeeded() },
            catalogReady = { data.catalogReady },
            refreshPockets = { pocketsSource.refresh() },
        )
        data.onLibraryChanged = { main.post { cb.notifyLibraryChanged() } }
        if (com.levi.pocketdj.BuildConfig.DEBUG) debugSelect = { id -> main.post { cb.select(id) } }
        // SURF-8: every queue edit / advance re-notifies `upnext` (signature-filtered inside the callback).
        val upNextListener = object : com.levi.pocketdj.playback.sequencer.SequencerListener {
            override fun onQueueChanged(generation: Long) = cb.onUpNextChanged()
            override fun onTransition(t: com.levi.pocketdj.playback.sequencer.Transition) = cb.onUpNextChanged()
            override fun onSessionStarted(sessionId: String, source: com.levi.pocketdj.playback.sequencer.SourceRef) = cb.onUpNextChanged()
            override fun onSessionEnded(reason: com.levi.pocketdj.playback.sequencer.SessionEndReason) = cb.onUpNextChanged()
        }
        app.playbackController.sequencer.hooks.add(upNextListener)
        this.upNextListener = upNextListener
        // A phone-side refresh/commit of the cached feed re-notifies the open lists (the car itself never refreshes).
        // Feed commits, thumbs and the release feed all change the tiles/rows; open fy:<tile> drill-ins are re-notified
        // by the callback itself. Posted to main like every other library notification.
        scope.launch(kotlinx.coroutines.Dispatchers.Default) {
            forYouSource.changes.collect { main.post { cb.notifyLibraryChanged() } }
        }
        scope.launch {
            app.catalogRepository.state.first { it.catalog != null }
            cb.onCatalogReady()
            // New/renamed pockets & playlists, adds that change counts, catalog refreshes: keep open lists fresh.
            kotlinx.coroutines.flow.combine(
                app.collections.state.map { Triple(it.pockets, it.playlists, it.recentAddTargets.size) },
                app.catalogRepository.state.map { it.catalog },
            ) { a, b -> a to b }.drop(1).collect { cb.notifyLibraryChanged() }
        }
        cb
    }
    /** SURF-8: the three Up Next per-row buttons (shown only on rows whose metadata lists the command). */
    private fun upNextButtons(): List<CommandButton> = listOf(
        Triple(com.levi.pocketdj.auto.AutoUpNext.ACTION_PLAY_NEXT, com.levi.pocketdj.auto.AutoUpNext.LABEL_PLAY_NEXT, CommandButton.ICON_NEXT),
        Triple(com.levi.pocketdj.auto.AutoUpNext.ACTION_MOVE_TO_END, com.levi.pocketdj.auto.AutoUpNext.LABEL_MOVE_TO_END, CommandButton.ICON_QUEUE_NEXT),
        Triple(com.levi.pocketdj.auto.AutoUpNext.ACTION_REMOVE, com.levi.pocketdj.auto.AutoUpNext.LABEL_REMOVE, CommandButton.ICON_MINUS),
    ).map { (action, label, icon) ->
        CommandButton.Builder(icon).setDisplayName(label)
            .setSessionCommand(SessionCommand(action, android.os.Bundle.EMPTY)).build()
    }

    /** Q96: off-Main work for the Auto binder callbacks (graph build, tree reads, search scoring). */
    // Serialized: the Auto tree holds check-then-act state written for one thread; stays off Main.
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    private val autoDispatcher = kotlinx.coroutines.Dispatchers.Default.limitedParallelism(1)
    private val autoBg = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + autoDispatcher)
    private fun <T> autoAsync(block: () -> T) =
        com.levi.pocketdj.auto.AutoAsync.compute(autoBg, autoDispatcher, block)
    private var forwardingPlayer: SequencerForwardingPlayer? = null
    private var exoOwner: ExoOwner? = null
    private var exoPlayer: ExoPlayer? = null
    private var albumArmer: com.levi.pocketdj.playback.album.AlbumBoundaryArmer? = null

    /** Id-changed gate: a same-song restart/seek must not re-fire the play hook. */
    private var lastPlayEventSongId: String? = null

    override fun onCreate() {
        super.onCreate()
        // The PLAYBACK-tier graph (+ persisted-mix re-park) is started by the first controller that is NOT System UI's
        // boot-time media-resumption bind (see ensurePlaybackGraph / PlaybackStartGate): building it here would spin up
        // the whole graph, its loops and a hosted jukebox party on every device boot.
        // PB-3: `pdj-resolve://song/<id>` rows (rip-on-demand inside a run) load immediately and resolve their
        // real url on the loader thread; every other uri passes through the resolver untouched.
        val dataSources = com.levi.pocketdj.playback.session.ResolvingSongDataSource.wrap(
            androidx.media3.datasource.DefaultDataSource.Factory(this),
        )
        val player = ExoPlayer.Builder(this)
            .setMediaSourceFactory(androidx.media3.exoplayer.source.DefaultMediaSourceFactory(dataSources))
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                    .build(),
                /* handleAudioFocus = */ true,
            )
            .setHandleAudioBecomingNoisy(true)
            .setWakeMode(C.WAKE_MODE_NETWORK) // holds CPU+wifi while buffering a long rip-on-demand wait
            .build()
        exoPlayer = player
        albumArmer = com.levi.pocketdj.playback.album.AlbumBoundaryArmer(player, onBoundary = { id -> RunTransportBus.albumBoundaryFired?.invoke(id) })
            .also { RunTransportBus.albumArmer = it }

        player.addListener(object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                val songId = mediaItem?.mediaId
                if (songId.isNullOrEmpty()) {
                    lastPlayEventSongId = null
                    return
                }
                // The id gate absorbs same-song repeat/seek/auto transitions, but
                // a NEW queue (setMediaItems → PLAYLIST_CHANGED) is a deliberate
                // user play even when the song was the most recent one — e.g.
                // re-tapping yesterday's last track. Emit it; the store's 30 s
                // same-song window absorbs genuine quick restarts.
                if (songId == lastPlayEventSongId &&
                    reason != Player.MEDIA_ITEM_TRANSITION_REASON_PLAYLIST_CHANGED
                ) {
                    return
                }
                val extras = mediaItem.requestMetadata.extras
                // A raw stream (jukebox Tune-In) is not a song: never a History row.
                if (extras?.getBoolean(PlaybackContract.EXTRA_IS_STREAM, false) == true) {
                    lastPlayEventSongId = null
                    return
                }
                lastPlayEventSongId = songId
                // P2-ALB-4: an album run moving onto the next song in place is not a new play here: the sequencer
                // records the History row (advanceWithoutLoad / completeClaimedStart).
                if (reason == Player.MEDIA_ITEM_TRANSITION_REASON_PLAYLIST_CHANGED && albumArmer?.consumeRetarget(songId) == true) return
                // P2-MM-8: a row the growing DSP already recorded restarts on its plain stream: not a second History play.
                if (suppressHistoryFor == songId) {
                    suppressHistoryFor = null
                    if (android.os.SystemClock.elapsedRealtime() <= suppressHistoryUntilMs) return
                }
                PlayEventBus.emit(
                    PlayStarted(
                        songId = songId,
                        title = mediaItem.mediaMetadata.title?.toString(),
                        artist = mediaItem.mediaMetadata.artist?.toString(),
                        context = PlayContext(
                            source = extras?.getString(PlaybackContract.EXTRA_SOURCE)
                                ?: PlayContext.SOURCE_BROWSER,
                            contextId = extras?.getString(PlaybackContract.EXTRA_CONTEXT_ID),
                            contextName = extras?.getString(PlaybackContract.EXTRA_CONTEXT_NAME),
                            runTag = extras?.getString(PlaybackContract.EXTRA_RUN_TAG),
                            pocketRun = extras?.getString(PlaybackContract.EXTRA_POCKET_RUN)?.let { raw ->
                                runCatching {
                                    com.levi.pocketdj.data.history.PocketRunTagSerializer.parse(kotlinx.serialization.json.Json.parseToJsonElement(raw))
                                }.getOrNull()
                            },
                        ),
                        atMs = System.currentTimeMillis(),
                        originCollectionId = extras?.getString(PlaybackContract.EXTRA_ORIGIN_COLLECTION_ID),
                    ),
                )
            }
        })

        val sessionActivity = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(
                this,
                0,
                it,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
        }

        val forwarding = SequencerForwardingPlayer(
            player, DeferredControl, board = SessionSwitchboard.shared,
            restoreForResumption = { held ->
                ensurePlaybackGraph()
                runCatching { com.levi.pocketdj.di.AppGraph.get(applicationContext).playbackGraph.resumptionProvider.restore(held) }
            },
        )
        forwardingPlayer = forwarding
        val exo = ExoOwner(forwarding)
        exoOwner = exo
        val board = SessionSwitchboard.shared
        board.register(exo)
        player.addListener(object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (isPlaying) {
                    exo.hasSounded = true
                    board.setOwner(exo)
                }
                syncLocationFgsType()
            }

            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) = refreshCustomLayout()

            // P2-REM-3: classify system pauses (noisy / focus loss) for the Remote session's pausedHere.
            override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) =
                com.levi.pocketdj.remote.SystemPauseState.onPlayWhenReadyChanged(playWhenReady, reason)

            override fun onPlaybackSuppressionReasonChanged(playbackSuppressionReason: Int) =
                com.levi.pocketdj.remote.SystemPauseState.onSuppressionChanged(playbackSuppressionReason)
        })
        RunTransportBus.instantMetadata = { md -> forwarding.showInstantMetadata(md) }
        RunTransportBus.stateChanged = { forwarding.syncGate(); refreshOnMain() }
        RunTransportBus.heldRestored = { forwarding.onHeldRestored() }
        RunTransportBus.rawPlayer = player
        RunTransportBus.clockChanged = { forwarding.notifyClockChanged() }
        RunTransportBus.clearInstantMetadata = { md -> forwarding.clearInstantMetadata(md) }
        board.onChange = { o -> mediaSession?.let { s -> val p = (o ?: exo).sessionPlayer; if (s.player !== p) s.player = p }; refreshCustomLayout() }

        mediaSession = MediaLibrarySession.Builder(this, board.sessionPlayer(forwarding), SessionCallback())
            .setCommandButtonsForMediaItems(
                listOf(
                    CommandButton.Builder(CommandButton.ICON_PLAYLIST_ADD)
                        .setDisplayName(AutoLibraryCallback.ADD_TO_LABEL)
                        .setSessionCommand(SessionCommand(AutoLibraryCallback.ACTION_ADD_TO, android.os.Bundle.EMPTY))
                        .build(),
                ) + upNextButtons(),
            )
            .apply { sessionActivity?.let(::setSessionActivity) }
            .build()
        // The service can start AFTER the sequencer already runs (cold start from a first play): the
        // stateChanged events fired before this hook existed, so seed the gate now (else the first
        // row shows no next/prev/repeat/shuffle and media-session `next` is dropped).
        forwarding.syncGate()
    }

    private val graphStarted = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * Start the PLAYBACK tier (sequencer wiring, stats, widgets, recs) and re-park the persisted mix, once per service
     * instance. Android Auto can bind in a process with NO activity (post-death car connect), so a real controller's
     * connect is the trigger, not onCreate. Idempotent (StartupLedger + launchRestore are once-per-process).
     */
    private fun ensurePlaybackGraph() {
        if (!graphStarted.compareAndSet(false, true)) return
        runCatching { com.levi.pocketdj.di.AppGraph.get(applicationContext).let { it.startPlayback(); it.mixGraph.launchRestore() } }
        watchPlacesToggle()
    }

    override fun onGetSession(controllerInfo: MediaSession.ControllerInfo): MediaLibrarySession? {
        if (PlaybackStartGate.startsGraph(controllerInfo.packageName)) ensurePlaybackGraph()
        return mediaSession
    }

    /**
     * A widget / Bluetooth media button starts this service with startForegroundService(). Media3 only
     * promotes to the foreground once it has a notification to show, which an IDLE player (nothing queued,
     * the widget's "play" refused) never produces -> the OS kills the app 10 s later ("did not then call
     * startForeground()"). Promote with a placeholder on Media3's own notification id (so a real playback
     * notification replaces it in place), then drop it again if nothing started playing.
     */
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // A widget / headset / Bluetooth media button is a user action: wire playback before Media3 dispatches it.
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON) ensurePlaybackGraph()
        val result = super.onStartCommand(intent, flags, startId)
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON) {
            runCatching {
                val nm = getSystemService(android.app.NotificationManager::class.java)
                if (nm.getNotificationChannel(BOOT_CHANNEL) == null) {
                    nm.createNotificationChannel(
                        android.app.NotificationChannel(BOOT_CHANNEL, "Playback starting", android.app.NotificationManager.IMPORTANCE_LOW),
                    )
                }
                val n = androidx.core.app.NotificationCompat.Builder(this, BOOT_CHANNEL)
                    .setSmallIcon(com.levi.pocketdj.R.drawable.ic_widget_play)
                    .setContentTitle("PocketDJ")
                    .setOngoing(true)
                    .build()
                startForeground(BOOT_NOTIFICATION_ID, n)
            }
            val handler = android.os.Handler(android.os.Looper.getMainLooper())
            var checks = 0
            lateinit var check: Runnable
            check = Runnable {
                val player = mediaSession?.player
                // A cold resumption chain (graph build, row resolve, controller connect) can outlast 3 s:
                // keep the foreground state while a resumption is armed or a start is in flight (bounded).
                val settling = forwardingPlayer?.let { it.resumptionPending() || DeferredControl.isStartPending } == true
                if (settling && ++checks < MAX_SETTLE_CHECKS) {
                    handler.postDelayed(check, 1_000L)
                } else if (player == null || (!player.isPlaying && !player.playWhenReady)) {
                    runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                    stopSelf()
                }
            }
            handler.postDelayed(check, 3_000L)
        }
        return result
    }

    // ---- ANS-LOC-1: location FGS type while audio plays with places & trips on --------------------

    private val fgsTracker = com.levi.pocketdj.data.location.FgsTypeTracker()
    private var fgsRetries = 0
    private var lastPlacesEnabled: Boolean? = null
    private val fgsHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var placesRevisionJob: kotlinx.coroutines.Job? = null

    /**
     * Media3 promotes with mediaPlayback only. When [LocationFgsPolicy] says so, re-issue startForeground on
     * Media3's own notification with mediaPlayback|location; otherwise leave it (a pause lets Media3 drop the
     * foreground state, which drops every type; the next play re-evaluates). Never throws.
     */
    private fun syncLocationFgsType() {
        runCatching {
            val playing = mediaSession?.player?.isPlaying == true
            if (!playing) { fgsTracker.reset(); fgsRetries = 0; return }
            val placesOn = com.levi.pocketdj.di.AppGraph.get(applicationContext).collectionsGraph.locationStore.isEnabled
            val types = com.levi.pocketdj.data.location.LocationFgsPolicy.types(
                playing = true,
                placesOn = placesOn,
                whileInUseGranted = com.levi.pocketdj.data.location.LocationSettings.hasWhileInUse(this),
                sdk = android.os.Build.VERSION.SDK_INT,
            )
            if (!fgsTracker.shouldApply(types)) return
            val nm = getSystemService(android.app.NotificationManager::class.java)
            val n = nm.activeNotifications.firstOrNull { it.id == BOOT_NOTIFICATION_ID }?.notification
            if (n == null) {
                // Media3 posts its notification a beat after isPlaying flips: retry once.
                if (fgsRetries++ < MAX_FGS_RETRIES) {
                    fgsHandler.removeCallbacks(fgsRetry)
                    fgsHandler.postDelayed(fgsRetry, 1_500L)
                }
                return
            }
            fgsRetries = 0
            try {
                androidx.core.app.ServiceCompat.startForeground(this, BOOT_NOTIFICATION_ID, n, types)
                fgsTracker.applied(types)
            } catch (t: Throwable) {
                // Background-start restrictions (Android 11+/14+) can refuse the location type; best-effort.
                fgsTracker.applied(types)
                com.levi.pocketdj.diag.NPLog.lane(com.levi.pocketdj.diag.NPLog.PLAYBACK, "fgs location upgrade refused types=$types: ${t.javaClass.simpleName} ${t.message}")
            }
        }
    }

    /** Media3 re-promotes with mediaPlayback only on every notification update; re-apply ours afterwards. */
    override fun onUpdateNotification(session: MediaSession, startInForegroundRequired: Boolean) {
        super.onUpdateNotification(session, startInForegroundRequired)
        fgsTracker.onMedia3Promoted()
        syncLocationFgsType()
        // The provider may post asynchronously (artwork); re-assert shortly after.
        fgsHandler.removeCallbacks(fgsRetry)
        fgsHandler.postDelayed(fgsRetry, 400L)
    }

    private val fgsRetry = Runnable { syncLocationFgsType() }

    private fun watchPlacesToggle() {
        placesRevisionJob?.cancel()
        placesRevisionJob = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.Main).launch {
            runCatching {
                com.levi.pocketdj.di.AppGraph.get(applicationContext).collectionsGraph.locationStore.revisionFlow.collect {
                    val on = com.levi.pocketdj.di.AppGraph.get(applicationContext).collectionsGraph.locationStore.isEnabled
                    if (on != lastPlacesEnabled) {
                        lastPlacesEnabled = on
                        fgsTracker.reset()
                        syncLocationFgsType()
                    }
                }
            }
        }
    }

    companion object {
        /** DEBUG only: the emulator's Auto stand-in picks a row through the shell directly (see AutoBrowseDebug). */
        @Volatile var debugSelect: ((String) -> Unit)? = null
        /** P2-MM-8: the next load of this song id (a growing-file fallback restart) records no History play. One-shot. */
        @Volatile var suppressHistoryFor: String? = null
        @Volatile var suppressHistoryUntilMs: Long = 0L
        /** Arm the one-shot with a short expiry so a restart that never loads cannot swallow a later legitimate play. */
        fun armSuppressHistory(songId: String?) {
            suppressHistoryFor = songId
            suppressHistoryUntilMs = if (songId == null) 0L else android.os.SystemClock.elapsedRealtime() + 15_000L
        }

        private const val BOOT_CHANNEL = "pdj_playback_boot"
        private const val MAX_SETTLE_CHECKS = 12
        private const val MAX_FGS_RETRIES = 5
        /** Media3's DefaultMediaNotificationProvider.DEFAULT_NOTIFICATION_ID. */
        private const val BOOT_NOTIFICATION_ID = 1001
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        val player = mediaSession?.player
        if (player == null || !player.playWhenReady || player.mediaItemCount == 0) {
            stopSelf()
        }
    }

    private var upNextListener: com.levi.pocketdj.playback.sequencer.SequencerListener? = null

    override fun onDestroy() {
        upNextListener?.let { l -> runCatching { com.levi.pocketdj.di.AppGraph.get(applicationContext).playbackController.sequencer.hooks.remove(l) } }
        upNextListener = null
        placesRevisionJob?.cancel()
        fgsHandler.removeCallbacksAndMessages(null)
        runCatching { resumeExecutor.shutdown() }
        RunTransportBus.instantMetadata = null
        RunTransportBus.stateChanged = null
        RunTransportBus.heldRestored = null
        RunTransportBus.clearInstantMetadata = null
        RunTransportBus.albumArmer = null
        RunTransportBus.rawPlayer = null
        RunTransportBus.clockChanged = null
        albumArmer?.release()
        albumArmer = null
        SessionSwitchboard.shared.onChange = {}
        exoOwner?.let { SessionSwitchboard.shared.unregister(it) }
        forwardingPlayer = null
        // The session's player is the Apple Music adapter whenever it owns the session: releasing
        // `session.player` would leak ExoPlayer and kill the process-lived adapter. Release Exo directly
        // and hand the session back (the adapter stays valid for the next service instance).
        SessionSwitchboard.shared.current?.let { if (it !== exoOwner) SessionSwitchboard.shared.resign(it) }
        mediaSession?.release()
        exoPlayer?.release()
        exoPlayer = null
        exoOwner = null
        mediaSession = null
        autoScope?.cancel()
        autoScope = null
        autoBg.cancel()
        autoSearchLatest = null
        super.onDestroy()
    }

    /** The sequencer as seen from the service; inert until the controller registers [RunTransportBus.control]. */
    private object DeferredControl : SequencerControl {
        private val c get() = RunTransportBus.control
        override val isRunning get() = c?.isRunning == true
        override val isHeldForResume get() = c?.isHeldForResume == true
        override val isStartPending get() = c?.isStartPending == true
        override val isPausedByCascade get() = c?.isPausedByCascade == true
        override val currentNeverSounded get() = c?.currentNeverSounded == true
        override val hasRun get() = c?.hasRun == true
        override var repeatMode: RepeatMode
            get() = c?.repeatMode ?: RepeatMode.OFF
            set(v) { c?.repeatMode = v }
        override var shuffleEnabled: Boolean
            get() = c?.shuffleEnabled == true
            set(v) { c?.shuffleEnabled = v }
        override val shuffleMode get() = c?.shuffleMode ?: com.levi.pocketdj.playback.shuffle.ShuffleMode.OFF
        override fun cycleShuffleMode() { c?.cycleShuffleMode() }
        override fun skipNext() { c?.skipNext() }
        override fun skipNextRemote() { c?.skipNextRemote() }
        override fun skipPrevious() { c?.skipPrevious() }
        override fun resumeFromHold() { c?.resumeFromHold() }
        override fun startCurrent() = c?.startCurrent() == true
    }

    /** The standalone ExoPlayer as a [TransportOwner]. */
    private class ExoOwner(override val sessionPlayer: SequencerForwardingPlayer) : TransportOwner {
        override val engine = "exo"
        @Volatile override var hasSounded = false
        override fun pauseForHandoff() { sessionPlayer.silently { sessionPlayer.pause() } }
    }

    private val mainHandler by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }

    /** `stateChanged` can fire from the sequencer or a verdict on any thread; the session player is main-only. */
    private fun refreshOnMain() {
        if (android.os.Looper.myLooper() === android.os.Looper.getMainLooper()) refreshCustomLayout()
        else mainHandler.post { refreshCustomLayout() }
    }

    /** The shared 👍/👎 target, only if the rec stores are already built (never forces a store load from here). */
    private fun recFeedback() = com.levi.pocketdj.di.AppGraph.peek()?.browseGraph?.nowPlayingFeedbackIfReady()

    /** Last published button set; Spec is a data class so equal sets skip the session update. */
    private var lastButtonSpecs: List<MediaButtonPrefs.Spec>? = null

    /** P2-SURF-2: publish the ♥ / shuffle / repeat / 👍👎 set for the current state (replaces setCustomLayout). */
    private fun refreshCustomLayout() {
        val session = mediaSession ?: return
        val songId = session.player.currentMediaItem?.mediaId
        val owner = SessionSwitchboard.shared.current
        val seam = if (owner == null || owner.engine == "exo") FavoriteCommand.seam else null
        val run = DeferredControl.isRunning && (owner == null || owner.engine == "exo")
        val np = if (run) recFeedback() else null
        val target = np?.currentTarget()
        val input = MediaButtonPrefs.Input(
            favoriteVisible = FavoriteCommand.visible(seam, songId),
            favoriteFilled = FavoriteCommand.filled(seam, songId),
            runActive = run,
            repeat = DeferredControl.repeatMode,
            shuffle = DeferredControl.shuffleEnabled,
            shuffleMode = DeferredControl.shuffleMode,
            hasRecTarget = target != null,
            verdict = np?.currentVerdict(),
        )
        val specs = MediaButtonPrefs.specs(input)
        if (specs == lastButtonSpecs) return
        lastButtonSpecs = specs
        session.setMediaButtonPreferences(specs.map(MediaButtonPrefs::button))
    }

    /**
     * Rebuilds playable items from [PlaybackContract] request-metadata extras:
     * the URI and the clip window (analog songs share one album mp3;
     * ClippingConfiguration gives seek-to-start and the end boundary in one
     * shot, so auto-advance fires at `startMs + durationMs`, not file end).
     */
    private inner class SessionCallback : MediaLibrarySession.Callback {
        override fun onConnect(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): MediaSession.ConnectionResult {
            // Final review: the service is exported (Auto / system controllers need it), but the state-changing custom
            // commands (favorite, add-to-collection) go only to our own process and trusted system controllers.
            val trusted = controller.isTrusted || controller.packageName == packageName
            if (session.isAutomotiveController(controller) || session.isAutoCompanionController(controller)) {
                com.levi.pocketdj.auto.AutoSessionTracker.connected(controller)
            }
            val cmds = MediaSession.ConnectionResult.DEFAULT_SESSION_AND_LIBRARY_COMMANDS.buildUpon().apply {
                if (trusted) {
                    add(FavoriteCommand.sessionCommand)
                    MediaButtonPrefs.commands.forEach { add(it) }
                    add(SessionCommand(AutoLibraryCallback.ACTION_ADD_TO, android.os.Bundle.EMPTY))
                    com.levi.pocketdj.auto.AutoUpNext.ACTIONS.forEach { add(SessionCommand(it, android.os.Bundle.EMPTY)) }
                }
            }.build()
            return MediaSession.ConnectionResult.AcceptedResultBuilder(session)
                .setAvailableSessionCommands(cmds)
                .build()
        }

        override fun onDisconnected(session: MediaSession, controller: MediaSession.ControllerInfo) {
            com.levi.pocketdj.auto.AutoSessionTracker.disconnected(controller)
        }

        override fun onPlayerCommandRequest(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
            playerCommand: Int,
        ): Int {
            // The in-app MediaController is not a remote: its play/pause must not log as `rc`.
            // Media-button / legacy controllers report OUR package name too, so match the in-app
            // MediaController by its connection hint instead (else system `next` never logs an rc line).
            forwardingPlayer?.callerInternal = controller.connectionHints.getBoolean(INTERNAL_HINT, false)
            return super.onPlayerCommandRequest(session, controller, playerCommand)
        }

        override fun onMediaButtonEvent(
            session: MediaSession,
            controllerInfo: MediaSession.ControllerInfo,
            intent: Intent,
        ): Boolean {
            val ev = if (android.os.Build.VERSION.SDK_INT >= 33) {
                intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT, android.view.KeyEvent::class.java)
            } else {
                @Suppress("DEPRECATION") intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
            }
            if (ev != null && ev.action == android.view.KeyEvent.ACTION_DOWN && ev.repeatCount == 0 &&
                (ev.keyCode == android.view.KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE ||
                    ev.keyCode == android.view.KeyEvent.KEYCODE_HEADSETHOOK ||
                    ev.keyCode == android.view.KeyEvent.KEYCODE_MEDIA_PLAY)
            ) {
                forwardingPlayer?.callerInternal = false
                if (forwardingPlayer?.onMediaButtonPlayToggle() == true) return true
            }
            return super.onMediaButtonEvent(session, controllerInfo, intent)
        }

        /**
         * Media-button / Bluetooth resumption after the process was killed (PB-4 / ANS-PB-6).
         *
         * Flow: this callback answers with the held queue (read straight from the snapshot file on a worker
         * thread: ONE decode, NO AppGraph build) and ARMS the forwarding player. Media3 then calls
         * setMediaItems with that queue; the armed forwarding player swallows it (the sequencer, not the
         * session timeline, owns the queue), applies the mic/arbiter gates, restores the held deck
         * (graph built here, on that call, not at boot) and resumes at the saved offset. A set that does not
         * match, comes from the in-app controller, or arrives after the 2 s window is passed through.
         *
         * Note: with MediaButtonReceiver declared, Media3 itself answers System UI's boot-time `isRecent`
         * browse (root "androidx.media3.session.recent.root") and fetches its child through THIS callback
         * without ever calling setMediaItems; that is why the arm is one-shot and time-limited, and why this
         * path must stay cheap. Our own pdj.recent.root branch only serves other isRecent callers.
         */
        override fun onPlaybackResumption(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> {
            val out = com.google.common.util.concurrent.SettableFuture.create<MediaSession.MediaItemsWithStartPosition>()
            val file = java.io.File(filesDir, com.levi.pocketdj.playback.durable.PLAYBACK_SESSION_FILE)
            try {
                resumeExecutor.execute {
                    try {
                        val held = HeldQueue.load(file, recentArtFor())
                        if (held == null) {
                            out.setException(IllegalStateException("nothing to resume"))
                        } else {
                            forwardingPlayer?.armResumption(held)
                            out.set(held.toMediaItemsWithStartPosition())
                        }
                    } catch (t: Throwable) {
                        out.setException(t)
                    }
                }
            } catch (t: java.util.concurrent.RejectedExecutionException) {
                out.setException(t)
            }
            return out
        }

        /** Album art for the resume card when the process already has its catalog; none on a cold boot (no graph build). */
        private fun recentArtFor(): (String) -> android.net.Uri? {
            val g = com.levi.pocketdj.di.AppGraph.peek() ?: return { null }
            return { songId ->
                runCatching {
                    val album = g.catalogRepository.state.value.catalog?.let { c -> c.songsById[songId]?.albumId?.let { c.albumsById[it] } }
                    (album?.artCandidates()?.firstOrNull() ?: album?.let { g.albumArtworkStore.cached(it.id) })?.let(android.net.Uri::parse)
                }.getOrNull()
            }
        }

        override fun onPostConnect(session: MediaSession, controller: MediaSession.ControllerInfo) {
            refreshCustomLayout()
        }

        override fun onCustomCommand(
            session: MediaSession,
            controller: MediaSession.ControllerInfo,
            customCommand: SessionCommand,
            args: android.os.Bundle,
        ): ListenableFuture<SessionResult> {
            when (customCommand.customAction) {
                MediaButtonPrefs.ACTION_SHUFFLE, MediaButtonPrefs.ACTION_REPEAT -> {
                    val isShuffle = customCommand.customAction == MediaButtonPrefs.ACTION_SHUFFLE
                    val engine = SessionSwitchboard.shared.current?.engine ?: "exo"
                    val ok = DeferredControl.isRunning && engine == "exo"
                    if (ok) {
                        if (isShuffle) DeferredControl.cycleShuffleMode()
                        // Effective mode in, so a pocket run (forced off) stays inert: the sequencer refuses the set.
                        else DeferredControl.repeatMode = MediaButtonPrefs.nextRepeat(DeferredControl.repeatMode)
                    }
                    TransportLog.rc(
                        if (isShuffle) TransportLog.Cmd.SHUFFLE else TransportLog.Cmd.REPEAT, engine,
                        if (ok) TransportLog.Verdict.HANDLED else TransportLog.Verdict.NOT_RUNNING,
                    )
                    refreshCustomLayout()
                    return Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
                }
                MediaButtonPrefs.ACTION_REC_ACCEPT, MediaButtonPrefs.ACTION_REC_REJECT -> {
                    // Never touches the transport (no skip, no pause, even on a thumbs-down); a lit thumb's tap clears.
                    val verdict = MediaButtonPrefs.verdictFor(customCommand.customAction)
                    val np = recFeedback()
                    if (verdict != null && np != null) np.record(verdict, MediaButtonPrefs.surfaceFor(controller.packageName))
                    refreshCustomLayout()
                    return Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
                }
            }
            if (customCommand.customAction == FavoriteCommand.ACTION) {
                val songId = session.player.currentMediaItem?.mediaId
                val did = FavoriteCommand.press(FavoriteCommand.seam, songId)
                TransportLog.rc(
                    TransportLog.Cmd.FAVORITE,
                    SessionSwitchboard.shared.current?.engine ?: "exo",
                    if (did) TransportLog.Verdict.HANDLED else TransportLog.Verdict.NOT_RUNNING,
                )
                refreshCustomLayout()
                return Futures.immediateFuture(SessionResult(SessionResult.RESULT_SUCCESS))
            }
            if (customCommand.customAction in com.levi.pocketdj.auto.AutoUpNext.ACTIONS) {
                // SURF-8: Up Next per-row buttons; the sequencer edit runs on Main (this callback's thread).
                val mediaId = args.getString(MediaConstants.EXTRA_KEY_MEDIA_ID)
                val ok = mediaId != null && auto.upNextCommand(customCommand.customAction, mediaId)
                return Futures.immediateFuture(
                    if (ok) SessionResult(SessionResult.RESULT_SUCCESS)
                    else SessionResult(SessionError(SessionError.ERROR_BAD_VALUE, "That song is no longer up next")),
                )
            }
            if (customCommand.customAction == AutoLibraryCallback.ACTION_ADD_TO) {
                val mediaId = args.getString(MediaConstants.EXTRA_KEY_MEDIA_ID)
                val node = mediaId?.let(auto::addToChooserNode)
                // Open the chooser on the host (Android Auto honours the browse-node extra); a tap on a target adds.
                return Futures.immediateFuture(
                    if (node != null) {
                        SessionResult(
                            SessionResult.RESULT_SUCCESS,
                            android.os.Bundle().apply { putString(AutoLibraryCallback.KEY_RESULT_BROWSE_NODE, node) },
                        )
                    } else {
                        SessionResult(SessionError(SessionError.ERROR_BAD_VALUE, "Add to… isn't available for that row"))
                    },
                )
            }
            return Futures.immediateFuture(SessionResult(SessionResult.RESULT_ERROR_NOT_SUPPORTED))
        }

        // ---- SURF-8: Android Auto / MediaBrowser library ----

        private fun items(nodes: List<AutoNode>): ImmutableList<MediaItem> =
            ImmutableList.copyOf(nodes.map(AutoLibraryCallback::toMediaItem))

        override fun onGetLibraryRoot(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<MediaItem>> {
            // System-UI media resumption (Android 11+) binds at boot with isRecent: don't build the graph or
            // warm the catalog for that; resumption is the onPlaybackResumption path.
            if (params?.isRecent == true) {
                val root = MediaItem.Builder().setMediaId(HeldQueue.RECENT_ROOT_ID)
                    .setMediaMetadata(
                        androidx.media3.common.MediaMetadata.Builder().setTitle("PocketDJ")
                            .setIsBrowsable(true).setIsPlayable(false).build(),
                    ).build()
                return Futures.immediateFuture(LibraryResult.ofItem(root, params))
            }
            // Q96: the root is static; the auto graph (AppGraph, data, tree) is built off Main and warms the catalog.
            // SURF-7: the host's root-children cap (e.g. 4) decides whether Continue folds into Playlists.
            val rootLimit = params?.extras
                ?.getInt(AutoLibraryCallback.KEY_ROOT_CHILDREN_LIMIT, 0)
                ?.takeIf { it > 0 }
            autoBg.launch { runCatching { auto.setRootLimit(rootLimit); auto.onConnect() } }
            return Futures.immediateFuture(
                LibraryResult.ofItem(AutoLibraryCallback.toMediaItem(com.levi.pocketdj.auto.AutoAsync.STATIC_ROOT), params),
            )
        }

        override fun onGetItem(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            mediaId: String,
        ): ListenableFuture<LibraryResult<MediaItem>> {
            return Futures.transform(
                autoAsync { auto.getItem(mediaId) },
                { n ->
                    if (n == null) LibraryResult.ofError<MediaItem>(LibraryResult.RESULT_ERROR_BAD_VALUE)
                    else LibraryResult.ofItem(AutoLibraryCallback.toMediaItem(n), null)
                },
                com.google.common.util.concurrent.MoreExecutors.directExecutor(),
            )
        }

        override fun onGetChildren(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            parentId: String,
            page: Int,
            pageSize: Int,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> {
            if (parentId == HeldQueue.RECENT_ROOT_ID) {
                // Cheap recent child straight from the snapshot file: no AppGraph, no catalog warm-up.
                val out = com.google.common.util.concurrent.SettableFuture.create<LibraryResult<ImmutableList<MediaItem>>>()
                val file = java.io.File(filesDir, com.levi.pocketdj.playback.durable.PLAYBACK_SESSION_FILE)
                resumeExecutor.execute {
                    val held = HeldQueue.load(file, recentArtFor())
                    out.set(
                        if (held == null) LibraryResult.ofItemList(ImmutableList.of(), params)
                        else LibraryResult.ofItemList(ImmutableList.of(held.currentItem()), params),
                    )
                }
                return out
            }
            return Futures.transform(
                autoAsync { auto.getChildren(parentId, page, pageSize) },
                { nodes ->
                    if (nodes == null) LibraryResult.ofError<ImmutableList<MediaItem>>(LibraryResult.RESULT_ERROR_BAD_VALUE)
                    else LibraryResult.ofItemList(items(nodes), params)
                },
                com.google.common.util.concurrent.MoreExecutors.directExecutor(),
            )
        }

        override fun onSearch(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            query: String,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<Void>> {
            // Scoring scans the whole catalog: off the main thread, then notify.
            autoBg.launch {
                val found = auto.search(query)
                autoSearchLatest = query to found
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Main) {
                    session.notifySearchResultChanged(browser, query, found.size, params)
                }
            }
            return Futures.immediateFuture(LibraryResult.ofVoid())
        }

        override fun onGetSearchResult(
            session: MediaLibrarySession,
            browser: MediaSession.ControllerInfo,
            query: String,
            page: Int,
            pageSize: Int,
            params: LibraryParams?,
        ): ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> {
            fun page(all: List<AutoNode>): LibraryResult<ImmutableList<MediaItem>> {
                val from = (page.toLong() * pageSize).coerceAtMost(all.size.toLong()).toInt()
                val window = if (pageSize == Int.MAX_VALUE) all else all.subList(from, minOf(all.size, from + pageSize))
                return LibraryResult.ofItemList(items(window), params)
            }
            // Hit: the onSearch pass already scored it. Miss: score the catalog on Default, not on this Main callback.
            autoSearchLatest?.takeIf { it.first == query }?.second?.let { return Futures.immediateFuture(page(it)) }
            return Futures.transform(
                autoAsync { auto.search(query).also { autoSearchLatest = query to it } },
                { found -> page(found) },
                com.google.common.util.concurrent.MoreExecutors.directExecutor(),
            )
        }

        /**
         * Voice search through a MediaController (Assistant / Android Auto): the item carries only
         * `requestMetadata.searchQuery` (+ structured extras). The request is handed to
         * [com.levi.pocketdj.assistant.SearchPlayBridge] (the single search seam; SURF-8's
         * MediaLibraryService conversion MUST keep or absorb this hook, not add a second one).
         * The shell's sequencer owns the start, so the controller's set is REFUSED: echoing the
         * current queue would re-prepare the playing item, double-log History and resume the old
         * track before the query resolves. Device-only path.
         */
        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ): ListenableFuture<MediaSession.MediaItemsWithStartPosition> {
            // SURF-8: a row picked in the car carries one of our browse ids. The sequencer owns the start (the
            // collection queue, history tagged), so run it and refuse the controller's own set — same contract as
            // the voice-search path below (device-only: a refused set shows no queue change in the host).
            mediaItems.getOrNull(startIndex.coerceAtLeast(0))?.mediaId?.let { id ->
                if (com.levi.pocketdj.auto.AutoId.decode(id) != null && auto.select(id) != null) {
                    return Futures.immediateFailedFuture(
                        UnsupportedOperationException("auto selection handled by the shell; player untouched"),
                    )
                }
            }
            val item = mediaItems.singleOrNull()
                ?.takeIf { it.mediaId.isEmpty() || it.localConfiguration == null }
            val query = item?.requestMetadata?.searchQuery
            var handler = com.levi.pocketdj.assistant.SearchPlayBridge.handler
            if (item != null && !query.isNullOrBlank() && handler == null) {
                // Cold service start: the bridge is only assigned once the shell graph's deep-link handlers exist.
                runCatching { com.levi.pocketdj.di.AppGraph.get(applicationContext).features.deepLinkHandlers }
                handler = com.levi.pocketdj.assistant.SearchPlayBridge.handler
            }
            if (item != null && !query.isNullOrBlank() && handler == null) {
                return Futures.immediateFailedFuture(UnsupportedOperationException("search handler unavailable"))
            }
            if (item != null && !query.isNullOrBlank() && handler != null) {
                val extras = item.requestMetadata.extras
                val base = com.levi.pocketdj.assistant.MediaSearchRequest.from { extras?.getString(it) }
                handler(base.copy(query = query))
                return Futures.immediateFailedFuture(
                    UnsupportedOperationException("search handled by the shell; player untouched"),
                )
            }
            // Pass-through by design: a controller's own set reaches media3's default. Black-artists-only is enforced
            // one layer up, in the sequencer (every row, previous and jump included) and the PlaybackController gates
            // (single, album, stream). A set that reaches the engine here is not re-checked; do not add a second gate.
            return super.onSetMediaItems(mediaSession, controller, mediaItems, startIndex, startPositionMs)
        }

        override fun onAddMediaItems(
            mediaSession: MediaSession,
            controller: MediaSession.ControllerInfo,
            mediaItems: MutableList<MediaItem>,
        ): ListenableFuture<MutableList<MediaItem>> =
            Futures.immediateFuture(mediaItems.map(::resolve).toMutableList())

        private fun resolve(item: MediaItem): MediaItem {
            val extras = item.requestMetadata.extras
            val url = extras?.getString(PlaybackContract.EXTRA_URL)
                ?: item.requestMetadata.mediaUri?.toString()
                ?: item.localConfiguration?.uri?.toString()
                ?: return item
            val builder = item.buildUpon().setUri(url)
            val clipStart = extras?.getLong(PlaybackContract.EXTRA_CLIP_START_MS, -1L) ?: -1L
            val clipEnd = extras?.getLong(PlaybackContract.EXTRA_CLIP_END_MS, -1L) ?: -1L
            if (clipStart >= 0 || clipEnd >= 0) {
                val clipping = MediaItem.ClippingConfiguration.Builder()
                if (clipStart >= 0) clipping.setStartPositionMs(clipStart)
                if (clipEnd >= 0) clipping.setEndPositionMs(clipEnd)
                builder.setClippingConfiguration(clipping.build())
            }
            return builder.build()
        }
    }
}
