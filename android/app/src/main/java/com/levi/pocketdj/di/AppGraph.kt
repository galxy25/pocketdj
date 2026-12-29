package com.levi.pocketdj.di

import android.content.Context
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.emptyPreferences
import com.levi.pocketdj.data.PdjJson
import com.levi.pocketdj.data.activity.ActivityKind
import com.levi.pocketdj.data.activity.CollectionActivityStore
import com.levi.pocketdj.data.store.VersionedJsonWriter
import com.levi.pocketdj.data.applemusic.AppleMusicPreviewResolver
import com.levi.pocketdj.data.applemusic.MusicKitAuth
import com.levi.pocketdj.data.applemusic.MusicKitDeveloperTokenClient
import com.levi.pocketdj.data.catalog.CatalogRepository
import com.levi.pocketdj.data.catalog.CatalogService
import com.levi.pocketdj.data.collections.CollectionsStore
import com.levi.pocketdj.data.config.RemoteEndpoints
import com.levi.pocketdj.data.credentials.EncryptedSecretStore
import com.levi.pocketdj.data.credentials.InMemorySecretStore
import com.levi.pocketdj.data.credentials.DeferredSecretStore
import com.levi.pocketdj.data.credentials.SecretMigration
import com.levi.pocketdj.data.credentials.SecretStore
import com.levi.pocketdj.data.history.PlayHistoryStore
import com.levi.pocketdj.data.rips.PresignCache
import com.levi.pocketdj.data.rips.RipJobTracker
import com.levi.pocketdj.data.rips.RipServerClient
import com.levi.pocketdj.data.rips.RipsRepository
import com.levi.pocketdj.data.settings.AppSettingsStore
import com.levi.pocketdj.data.storage.CoilArtworkCache
import com.levi.pocketdj.data.storage.StorageService
import com.levi.pocketdj.playback.PlayEventBus
import com.levi.pocketdj.playback.PlaybackController
import com.levi.pocketdj.screens.browse.BrowseSession
import com.levi.pocketdj.shell.FeatureModuleRegistry
import com.levi.pocketdj.shell.IntentSink
import com.levi.pocketdj.shell.LastSectionStore
import java.io.File
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient

/**
 * Hand-rolled process-wide object graph (no DI framework — matches the
 * skeleton's zero-magic style). Obtain it anywhere with
 * `AppGraph.get(context)`; everything inside is lazy singletons.
 *
 * Typical launch wiring (from any screen's LaunchedEffect or the activity):
 * ```
 * val graph = AppGraph.get(context)
 * graph.catalogRepository.loadIfNeeded()   // seed-from-cache + refresh
 * graph.ripsRepository.loadAtLaunch()      // rips manifest
 * ```
 */
class AppGraph private constructor(context: Context) {

    internal val appContext = context.applicationContext

    /** App-lifetime work scope (repositories, background polls). */
    val appScope: CoroutineScope = CoroutineScope(
        SupervisorJob() + Dispatchers.Default +
            kotlinx.coroutines.CoroutineExceptionHandler { _, t -> runCatching { android.util.Log.e("AppGraph", "uncaught in appScope", t) } },
    )

    val json = PdjJson.lenient

    /** Launch (force) + foreground (throttled 15 min) fetch of the remote endpoint config. */
    fun refreshEndpoints(force: Boolean = false) {
        appScope.launch(Dispatchers.IO) {
            val changed = RemoteEndpoints.refresh(httpClient, force = force)
            if (changed || force) {
                android.util.Log.i("PocketDJ", "[endpoints] ${if (changed) "changed" else "checked"} ${RemoteEndpoints.summary}")
            }
            // A flipped backend: re-read the rips manifest from the new bucket (the repository's
            // launchGate holds it until onboarding completes).
            if (changed) {
                runCatching { ripsRepository.refresh() }
            }
        }
    }

    /**
     * Shared OkHttp client. Read timeout 30 s = the iOS per-request doctrine for
     * the big catalog GETs (time without data, not total transfer time).
     */
    val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .build()

    private val settingsFile = File(appContext.filesDir, "pocketdj-settings.preferences_pb")

    /**
     * Whether a settings file already existed when the process built its graph (SURF-3): an
     * upgrade from a pre-onboarding build has one, a fresh install does not. Captured BEFORE
     * anything can write it; the onboarding decision tree reads it.
     */
    internal val hadPersistedSettingsAtLaunch: Boolean = settingsFile.exists()

    private val settingsDataStore = PreferenceDataStoreFactory.create(
        // A truncated .preferences_pb (power loss mid-write) must reset to
        // defaults, not throw CorruptionException out of every save forever.
        corruptionHandler = ReplaceFileCorruptionHandler { emptyPreferences() },
        scope = CoroutineScope(Dispatchers.IO + SupervisorJob()),
    ) {
        settingsFile
    }

    /**
     * Keystore-backed secrets (rip token, jukebox token, Music-User-Token, later more —
     * decision D6). Built off the settings DataStore's thread-safe path; the construction
     * touches the Keystore so it is created lazily on first (off-main) use, and failures degrade to the legacy
     * plaintext path rather than crashing launch.
     */
    val secrets: SecretStore = DeferredSecretStore { EncryptedSecretStore.createOrNull(appContext) }

    val settings: AppSettingsStore = AppSettingsStore(settingsDataStore, json, secrets)

    /** Last-visited shell section (History default). */
    val lastSection: LastSectionStore = LastSectionStore(settings)

    // ---- Feature modules (decision D3): the ONLY place the eight sidecars are listed ----
    // Aggregation order is area order and is stable; consumers read [features].
    val playbackGraph: PlaybackGraph by lazy { PlaybackGraph(this) }
    private val mixGraphLazy = lazy { MixGraph(this) }
    val mixGraph: MixGraph get() = mixGraphLazy.value
    /** The Mix graph only if something already built it (never constructs it): for per-tick housekeeping. */
    val mixGraphIfBuilt: MixGraph? get() = if (mixGraphLazy.isInitialized()) mixGraphLazy.value else null
    val studioGraph: StudioGraph by lazy { StudioGraph(this) }
    val gamesGraph: GamesGraph by lazy { GamesGraph(this) }
    val collectionsGraph: CollectionsGraph by lazy { CollectionsGraph(this) }
    val browseGraph: BrowseGraph by lazy { BrowseGraph(this) }
    val servicesGraph: ServicesGraph by lazy { ServicesGraph(this) }
    val shellGraph: ShellGraph by lazy { ShellGraph(this) }
    val pocketsGraph: PocketsGraph by lazy { PocketsGraph(this) } // P2-POC-5
    val remoteGraph: RemoteGraph by lazy { RemoteGraph(this) } // P2-REM-5

    /** Zero-to-hero first-run state (SURF-3); lives in the shell sidecar. */
    val onboarding: com.levi.pocketdj.onboarding.OnboardingStore get() = shellGraph.onboarding

    /** ON_STOP flush funnel (SURF-2). */
    val flushRegistry: com.levi.pocketdj.shell.FlushRegistry = com.levi.pocketdj.shell.FlushRegistry()

    private val flushLock = kotlinx.coroutines.sync.Mutex()

    /** Serialized (idempotent) flush of every registered + module flushable. */
    suspend fun flushNow() {
        flushLock.withLock { runCatching { flushRegistry.flushAll(features.flushables) } }
    }

    /** Fire-and-forget [flushNow]; safe to call from Activity onPause/onStop. */
    fun flushAsync() {
        appScope.launch { flushNow() }
    }

    val features: FeatureModuleRegistry by lazy {
        FeatureModuleRegistry(
            listOf(
                playbackGraph, mixGraph, studioGraph, gamesGraph,
                collectionsGraph, browseGraph, servicesGraph, shellGraph, pocketsGraph, remoteGraph,
            ),
        )
    }

    val catalogService: CatalogService = CatalogService(
        cacheDir = File(appContext.filesDir, "catalog-cache"),
        http = httpClient,
        json = json,
    )

    /** Q115 / COL-14: restored backup edits (`edits.json`), overlaid on every catalog merge like iOS `EditsStore`. */
    val catalogEdits: com.levi.pocketdj.data.catalog.CatalogEditsFile =
        com.levi.pocketdj.data.catalog.CatalogEditsFile(
            File(appContext.filesDir, com.levi.pocketdj.data.catalog.CatalogEditsFile.FILE_NAME),
        )

    val catalogRepository: CatalogRepository = CatalogRepository(
        service = catalogService,
        settings = settings,
        scope = appScope,
    ).also { repo -> repo.edits = { catalogEdits.current() } }

    /**
     * Black-artists-only credit list (docs/design/black-artists-only.md): disk cache first, then an interruptible
     * network fetch with a hard timeout. Never fails open.
     */
    val blackArtistCredits: com.levi.pocketdj.data.edition.BlackArtistCreditsStore by lazy {
        val creditsFile = { java.io.File(appContext.filesDir, "catalog-cache/black-artist-credits.json") }
        com.levi.pocketdj.data.edition.BlackArtistCreditsStore(
            cached = { creditsFile().takeIf { it.isFile }?.readBytes() },
            fetch = { timeoutMs ->
                kotlinx.coroutines.runInterruptible(kotlinx.coroutines.Dispatchers.IO) {
                    httpClient.newBuilder().callTimeout(timeoutMs, TimeUnit.MILLISECONDS).build()
                        .newCall(
                            okhttp3.Request.Builder()
                                .url(com.levi.pocketdj.data.config.Endpoints.BLACK_ARTIST_CREDITS_URL)
                                .cacheControl(okhttp3.CacheControl.FORCE_NETWORK)
                                .build(),
                        )
                        .execute()
                        .use { r -> if (r.isSuccessful) r.body?.bytes() else null }
                }
            },
            // Temp file then rename: a process death mid-write can never leave a truncated cache behind.
            save = { bytes ->
                runCatching {
                    val f = creditsFile().also { it.parentFile?.mkdirs() }
                    val tmp = java.io.File(f.parentFile, "${f.name}.${System.nanoTime()}.tmp")
                    tmp.writeBytes(bytes)
                    if (!tmp.renameTo(f)) { f.delete(); if (!tmp.renameTo(f)) tmp.delete() }
                }
            },
        )
    }

    /** Cover-art fallback for albums with no bundled art (the whole AM-Local catalog): tokenless iTunes lookup, batched + memoized. */
    val albumArtworkStore: com.levi.pocketdj.data.catalog.AlbumArtworkStore by lazy {
        val artHttp = httpClient.newBuilder().callTimeout(15, TimeUnit.SECONDS).build()
        com.levi.pocketdj.data.catalog.AlbumArtworkStore(
            scope = appScope,
            fetch = { url ->
                kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                    runCatching {
                        artHttp.newCall(okhttp3.Request.Builder().url(url).get().build()).execute()
                            .use { if (it.isSuccessful) it.body?.string() else null }
                    }.getOrNull()
                }
            },
            songAppleMusicId = { id -> catalogRepository.state.value.catalog?.songsById?.get(id)?.appleMusicId },
            cacheFile = File(appContext.cacheDir, "album-art-fallback.json"),
        )
    }

    val ripsRepository: RipsRepository = RipsRepository(
        cacheDir = File(appContext.filesDir, "rips-cache"),
        http = httpClient,
        json = json,
        scope = appScope,
        segmentOverrides = { catalogRepository.segmentOverrides.value }, // P2-ALB-1: edited vinyl starts
    ).also {
        it.launchGate = { onboarding.waitUntilComplete() } // SURF-3 gate seam
    }

    /** Shared rip-server config used by both the rip client and the AM dev-token
     *  client (specs/applemusic.md §5, §8) — the AM token IS minted by the rip
     *  server the user already configured. */
    private val ripConfigProvider: suspend () -> RipServerClient.Config = {
        val current = settings.current()
        RipServerClient.Config(
            baseUrl = current.ripServerUrl,
            token = current.ripToken,
            installId = settings.ensureInstallId(),
            ripFromCloud = settings.get(com.levi.pocketdj.data.settings.ShellSettings.RIP_FROM_CLOUD), // SURF-6
            profileId = servicesGraph.enrolledProfileId(), // SVC-10 X-PocketDJ-Profile (only when enrolled)
        )
    }

    val ripServerClient: RipServerClient = RipServerClient(
        http = httpClient,
        json = json,
        configProvider = ripConfigProvider,
    )

    /** Presigned-URL cache + prefetch for the private rips bucket (SVC-1). */
    val presignCache: PresignCache = PresignCache(
        scope = appScope,
        isConfigured = { ripServerClient.isConfigured() },
        presigner = { songId, ttl -> ripServerClient.presign(songId, ttl) },
        authHoldoff = { ripServerClient.authHoldoff() },
    )

    /** Keeps polling rips that outlived the interactive wait; fires onRipReady (SVC-1). */
    val ripJobTracker: RipJobTracker = RipJobTracker(
        scope = appScope,
        fetchJob = { ripServerClient.job(it) },
        refreshManifest = { ripsRepository.refresh() },
        requestStemify = { ripServerClient.requestStemify(it) },
        fetchStemJob = { ripServerClient.stemJob(it) },
        isStemmed = { ripsRepository.entry(it)?.isStemmed == true },
        hasServer = { ripServerClient.isConfigured() },
    ).also { t ->
        // SVC-2: a rip that lands while the app is open drains burn-when-ripped intents.
        val prev = t.onRipReady
        t.onRipReady = { id ->
            prev?.invoke(id)
            appScope.launch(Dispatchers.IO) {
                runCatching { servicesGraph.burnStore.drainPendingAfterRip() }
            }
        }
    }

    /** Apple Music developer-token client (fetch + cache from the rip server). */
    val musicKitDevTokenClient: MusicKitDeveloperTokenClient = MusicKitDeveloperTokenClient(
        http = httpClient,
        json = json,
        configProvider = ripConfigProvider,
        settings = settings,
    )

    /** Apple Music Web API client (SVC-15): catalog with the dev token, library/favorites need a Music-User-Token. */
    val appleMusicApi: com.levi.pocketdj.data.applemusic.AppleMusicApi by lazy {
        com.levi.pocketdj.data.applemusic.AppleMusicApi(
            http = httpClient,
            tokens = com.levi.pocketdj.data.applemusic.DefaultAppleMusicTokens(musicKitDevTokenClient, settings),
        )
    }

    /** Resolves 30-second AM previews (dev-token API, else tokenless iTunes). */
    val appleMusicPreviewResolver: AppleMusicPreviewResolver = AppleMusicPreviewResolver(
        http = httpClient,
        json = json,
        developerTokenProvider = { musicKitDevTokenClient.cachedTokenOrNull() },
    )

    /** Apple Music sign-in wrapper (intent build + result decode + persist). */
    val musicKitAuth: MusicKitAuth by lazy {
        MusicKitAuth(appContext, settings, musicKitDevTokenClient)
    }

    val playbackController: PlaybackController = PlaybackController(
        context = appContext,
        catalog = catalogRepository,
        rips = ripsRepository,
        ripServer = ripServerClient,
        settings = settings,
        scope = appScope,
        devTokenClient = musicKitDevTokenClient,
        previewResolver = appleMusicPreviewResolver,
        presigns = presignCache,
        ripTracker = ripJobTracker,
    ).also { pc ->
        // Notification/lock-screen art for AM-Local albums (no bundled art): the memoized fallback.
        pc.artFallback = { album -> albumArtworkStore.cached(album.id) ?: run { albumArtworkStore.request(album); null } }
        // Black-artists-only gates for the entry points the sequencer does not cover (single ▶, album, stream).
        pc.blackCredits = blackArtistCredits
    }

    /**
     * Settings ▸ Storage measurement + clears (specs/storage.md §2). Clears are
     * wired to the REAL stores/caches and never touch settings/installId. Lazy —
     * the history/activity stores it clears read their docs from disk.
     */
    val storageService: StorageService by lazy {
        StorageService(
            catalogCacheDir = File(appContext.filesDir, "catalog-cache"),
            collectionsFile = File(appContext.filesDir, CollectionsStore.FILE_NAME),
            playHistoryFile = File(appContext.filesDir, PlayHistoryStore.FILE_NAME),
            activityFile = File(appContext.filesDir, CollectionActivityStore.FILE_NAME),
            artwork = CoilArtworkCache(appContext),
            clearCatalogCache = { catalogService.clearCache() },
            clearPlayHistory = { PlayHistoryStore.get(appContext).clear(); pocketsGraph.wheelClearLocal() }, // P2-POC-5: the wheel is derived from history
            clearActivity = { collectionActivity.clear() },
            favoritesFile = File(appContext.filesDir, com.levi.pocketdj.data.favorites.FavoritesStore.FILE_NAME),
            // SVC-2: burns/stems measure + clear (BURNS excludes stems so the total never double-counts).
            burnsUsageBytes = { (servicesGraph.burnStore.burnedUsageBytes() - servicesGraph.burnStore.stemUsageBytes()).coerceAtLeast(0L) },
            stemsUsageBytes = { servicesGraph.burnStore.stemUsageBytes() },
            clearBurns = { servicesGraph.burnStore.removeAllBurns() },
            clearStems = { servicesGraph.burnStore.removeAllStems() },
            // BRW-4: lyrics cache measure + clear.
            lyricsCacheDir = File(appContext.filesDir, com.levi.pocketdj.data.lyrics.LyricsStore.DIR_NAME),
            clearLyrics = { browseGraph.lyricsStore.clearDisk() },
            burnOps = servicesGraph.burnStorageOps,
            studioOps = studioGraph.storageOps,
            // MIX-12: recorded mix takes; delete-all never unlinks the in-flight take.
            mixSessionsDir = com.levi.pocketdj.mix.recording.SessionFolders.root(appContext.filesDir),
            clearMixSessions = { mixGraph.mixRecorder.deleteAllRecordings() },
            profileAudioBytes = { studioGraph.profileAudio.usageBytes() },
            clearProfileAudio = { studioGraph.profileAudio.deleteAll() },
        )
    }

    /** The History seam: collect `playEvents.events` and record each one. */
    val playEvents: PlayEventBus = PlayEventBus

    /**
     * The collection-activity log (History ▸ Activity). Lazy — construction
     * reads its JSON doc from disk; first touch should be off-main.
     */
    /** Single daemon thread shared by the collections + activity version-ordered writers (D6). */
    private val bgWriterExecutor by lazy { VersionedJsonWriter.backgroundExecutor() }

    val collectionActivity: CollectionActivityStore by lazy {
        File(appContext.filesDir, CollectionActivityStore.FILE_NAME).let { f ->
            CollectionActivityStore(f, writer = VersionedJsonWriter(f, bgWriterExecutor))
        }
    }

    /**
     * The collections store (pockets / playlists / setlists / folders). Lazy —
     * construction reads `pocketdj-collections.json`. The activity seam is
     * wired HERE (spec: the store fires its hook only from user-facing add/
     * remove choke points; this wiring just records what arrives).
     */
    val collections: CollectionsStore by lazy {
        File(appContext.filesDir, CollectionsStore.FILE_NAME).let { f ->
            CollectionsStore(f, writer = VersionedJsonWriter(f, bgWriterExecutor))
        }.also { store ->
            store.catalogProvider = { catalogRepository.state.value.catalog }
            store.blackCreditsProvider = { blackArtistCredits.state.value }
            // P2-SURF-1: a rec playback scope never outlives its queue (installed before any play can happen).
            store.onPlaybackReplaced = { browseGraph.endRecPlaybackScope() }
            // COL-8: Apple Music write-back seams (queue is lazy; nothing read until first use).
            collectionsGraph.wireWriteBack(store)
            // STU-7: studio items count/realize/play with their real lengths (lazy; never builds the studio store for catalog ids).
            store.studioLookup = studioGraph.collectionsLookup
            // Q50: studio rows/tracks carry the profile name as artist (fallback "Pocket DJ").
            com.levi.pocketdj.data.collections.wireStudioArtist(store) { servicesGraph.profile.name }
            // Warm the studio store on IO so statsForPocket/rows never do its first JSON read on main.
            appScope.launch(kotlinx.coroutines.Dispatchers.IO) { runCatching { if (store.hasStudioItems()) studioGraph.studioStore } }
            // STU-7 review: key detection + pre-bounce/render at ADD time (iOS StudioAnalyzer.prepare on Add-to).
            store.onStudioIdsAdded = { ids ->
                appScope.launch(kotlinx.coroutines.Dispatchers.IO) { ids.forEach { studioGraph.studioAnalyzer.prepare(it) } }
            }
            store.onActivityBatch = { hooks ->
                collectionActivity.recordAll(
                    ActivityKind.ADD.takeIf { hooks.first().kind == CollectionsStore.ActivityHook.Kind.ADD }
                        ?: ActivityKind.REMOVE,
                    hooks.map {
                        CollectionActivityStore.Entry(
                            it.itemId, it.itemTitle, it.itemArtist,
                            it.collectionId, it.collectionKind, it.collectionName,
                        )
                    },
                )
            }
            store.onActivity = { hook ->
                collectionActivity.record(
                    kind = when (hook.kind) {
                        CollectionsStore.ActivityHook.Kind.ADD -> ActivityKind.ADD
                        CollectionsStore.ActivityHook.Kind.REMOVE -> ActivityKind.REMOVE
                    },
                    itemId = hook.itemId,
                    itemTitle = hook.itemTitle,
                    itemArtist = hook.itemArtist,
                    collectionId = hook.collectionId,
                    collectionKind = hook.collectionKind,
                    collectionName = hook.collectionName,
                )
            }
        }
    }

    // ANS-SHELL-1 (Q98): process-start work is tiered. CORE runs on every start (workers/receivers included);
    // the loops live in PLAYBACK (service/Auto/widget) and INTERACTIVE (first foreground).
    private val startup = StartupLedger(
        onError = { step, t -> android.util.Log.e("PocketDJ", "[startup] $step failed", t) },
        run = { step ->
            // Tier evidence (SURF-2 emulator check): a worker/receiver wake must log CORE steps only.
            android.util.Log.i("PocketDJ", "[startup] ${step.tier} $step")
            runStartStep(step)
        },
    )

    private fun runStartStep(step: StartStep) {
        when (step) {
            StartStep.ENDPOINTS -> {
                // Remote endpoint config (docs/design/remote-endpoints.md): load the persisted last-good doc
                // synchronously (tiny file); the forced launch fetch is issued by the foreground hook.
                RemoteEndpoints.install(File(appContext.filesDir, "pocketdj-endpoints.json"))
                android.util.Log.i("PocketDJ", "[endpoints] launch ${RemoteEndpoints.summary}")
            }
            StartStep.BROWSE_SESSION -> BrowseSession.attach(settings, appScope)
            StartStep.SECRET_MIGRATION -> appScope.launch(Dispatchers.IO) {
                runCatching { SecretMigration.run(settingsDataStore, secrets) }
                    .onFailure { android.util.Log.e("PocketDJ", "[secrets] migration failed", it) }
            }
            StartStep.FAVORITE_SEAM ->
                // PB-2: the notification/lock-screen heart binds to the favorites store (lazy: touched on first use).
                com.levi.pocketdj.playback.session.FavoriteCommand.seam = object : com.levi.pocketdj.playback.session.FavoriteSeam {
                    override val isAvailable: Boolean get() = true // the service already hides it while Mix owns audio
                    override fun isFavorite(songId: String) = collectionsGraph.favoriteAccess.isFavorite(songId)
                    override fun toggle(songId: String) { collectionsGraph.favoriteAccess.toggle(songId) }
                }
            StartStep.BURN_RECONCILE -> appScope.launch(Dispatchers.IO) {
                // SVC-2: drop ledger items whose file vanished / were poisoned (after the onboarding gate).
                runCatching {
                    onboarding.waitUntilComplete()
                    servicesGraph.burnStore.reconcileOnLaunch()
                    // SVC-3: drop transfer records whose unique work is gone, then heal their ledger rows.
                    servicesGraph.transfers.reconcileOnLaunch()
                    servicesGraph.burnStore.healStrandedDownloads()
                    // A rip that finished while the app was closed still burns (iOS launch drain).
                    servicesGraph.burnStore.drainPendingAfterRip()
                }.onFailure { android.util.Log.e("PocketDJ", "[burns] reconcile failed", it) }
            }
            // MainActivity forwards every intent to IntentSink; the modules' handlers answer.
            StartStep.INTENT_SINK -> {
                appScope.launch { IntentSink.install(features.deepLinkHandlers) }
                appScope.launch(Dispatchers.IO) { runCatching { pocketsGraph.start() } } // P2-POC-5 wheel rebuild loop
            }

            StartStep.PLAYBACK_WIRE -> {
                playbackGraph.wire() // PB-1 seams + the run-gated 1 Hz session tick
                appScope.launch(Dispatchers.Main) { runCatching { remoteGraph.wire() } } // P2-REM-5: gate + DJ probe (Main, after djMode.install is queued)
            }
            // MIX-12: a kill mid-take leaves a playable .aac with no row; file it (off-main, streamed scan).
            StartStep.MIX_ORPHANS -> appScope.launch(Dispatchers.IO) { runCatching { mixGraph.mixRecorder.recoverOrphans() } }
            // MIX-18: Now Playing DSP panel + Stem Lock observers (after the sequencer exists).
            StartStep.NP_DSP -> appScope.launch(Dispatchers.Main) {
                // The engine/host lazies construct the BurnStore (ledger read + decode); build it on IO first.
                kotlinx.coroutines.withContext(Dispatchers.IO) { runCatching { servicesGraph.burnStore } }
                runCatching { mixGraph.installNowPlayingDsp() }
                    .onFailure { com.levi.pocketdj.diag.NPLog.lane(com.levi.pocketdj.diag.NPLog.NP, "npdsp install FAILED: ${it.message}") }
            }
            // STU-7: register the STUDIO_LOCAL row rung (after PLAYBACK_WIRE so the sequencer exists).
            StartStep.STUDIO_WIRE -> studioGraph.wire()
            // SVC-6: subscribe the play-stats recorder before any play (SharedFlow has no replay).
            StartStep.PLAY_STATS -> appScope.launch(Dispatchers.IO) { servicesGraph.startPlayStats() }
            // A hosted jukebox party resumes at launch (iOS resumePersistedSession).
            StartStep.JUKEBOX_BOOTSTRAP -> appScope.launch(Dispatchers.IO) {
                runCatching { com.levi.pocketdj.data.jukebox.JukeboxGraph.get(appContext).repository.bootstrap() }
            }
            StartStep.WIDGETS -> shellGraph.startWidgets()
            // BRW-13: the rec-engine auto-flush loop (+ release feed).
            StartStep.RECS -> browseGraph.startRecs()
        }
    }

    init { startup.ensure(StartTier.CORE) } // MUST stay the last initializer (reads lazies declared above)

    /** Service / Android Auto / widget-driven playback: the sequencer wiring and its observers. Idempotent. */
    fun startPlayback() = startup.ensure(StartTier.PLAYBACK)

    /** First foreground (MainActivity): playback + the interactive loops. Idempotent. */
    fun startInteractive() = startup.ensure(StartTier.INTERACTIVE)

    /** Steps that have run so far (diagnostics / tests). */
    val startedSteps: List<StartStep> get() = startup.ran()

    companion object {
        @Volatile
        private var instance: AppGraph? = null

        /** The graph if this process already built it (never builds one). */
        fun peek(): AppGraph? = instance

        fun get(context: Context): AppGraph =
            instance ?: synchronized(this) {
                instance ?: AppGraph(context).also { instance = it }
            }
    }
}
