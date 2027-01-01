package com.levi.pocketdj.di

import com.levi.pocketdj.assistant.IntentSongMatcher
import com.levi.pocketdj.assistant.MediaCandidate
import com.levi.pocketdj.assistant.MediaSearchHandler
import com.levi.pocketdj.assistant.MediaSearchIntentHandler
import com.levi.pocketdj.assistant.SearchPlayBridge
import com.levi.pocketdj.assistant.ShortcutCandidate
import com.levi.pocketdj.assistant.ShortcutManagerSink
import com.levi.pocketdj.assistant.ShortcutsPublisher
import com.levi.pocketdj.assistant.MediaSearchRequest
import com.levi.pocketdj.data.collections.NOW_PLAYING_PLAYLIST_ID
import com.levi.pocketdj.data.catalog.IndexAlbum
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.catalog.CatalogRepository
import com.levi.pocketdj.data.history.PlayHistoryStore
import com.levi.pocketdj.shell.NavRequestBus
import com.levi.pocketdj.shell.PlayKind
import com.levi.pocketdj.shell.ReadinessPort
import com.levi.pocketdj.shell.SetupGate
import com.levi.pocketdj.shell.ShellActionException
import com.levi.pocketdj.shell.ShellActions
import com.levi.pocketdj.shell.ShellCatalog
import com.levi.pocketdj.shell.ShellPlayer
import com.levi.pocketdj.shell.ShellRoute
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import com.levi.pocketdj.onboarding.DataStoreOnboardingMarkerStorage
import com.levi.pocketdj.onboarding.LinkDeviceProbe
import com.levi.pocketdj.onboarding.OnboardingStore
import com.levi.pocketdj.onboarding.StubLinkDeviceProbe
import com.levi.pocketdj.screens.settings.SettingsSections
import com.levi.pocketdj.shell.DeepLinkDispatcher
import com.levi.pocketdj.shell.DeepLinkHandler
import com.levi.pocketdj.shell.DeepLinkSeams
import com.levi.pocketdj.shell.FeatureModule
import com.levi.pocketdj.shell.OnboardingGate
import com.levi.pocketdj.shell.SettingsSection

/**
 * Sidecar graph for the shell area (decision D3). Empty today: packages in this area
 * override the FeatureModule members they contribute (nav entries, settings sections,
 * deep-link handlers, flushables, reset hooks, sync entries, row resolvers, play-outcome
 * listeners, periodic work) and add their own lazies here — never in AppGraph.
 */
class ShellGraph(private val app: AppGraph) : FeatureModule {
    override val area: String = "shell"

    /** The pre-existing Settings blocks (Data sources … About), in shipped order. */
    override val periodicWork = com.levi.pocketdj.work.ShellWork.specs

    override val settingsSections: List<SettingsSection> =
        SettingsSections.builtin() + com.levi.pocketdj.screens.settings.sections.jukeboxSection() +
            com.levi.pocketdj.screens.settings.sections.profileSection() +
            com.levi.pocketdj.screens.settings.sections.collectionsSection() +
            com.levi.pocketdj.screens.settings.sections.ripFromCloudSection()

    /** Stage-1 "Link a device" probe; SVC-9 swaps in the S3 cloud-doc implementation. */
    @Volatile var linkDeviceProbe: LinkDeviceProbe = StubLinkDeviceProbe

    /**
     * The zero-to-hero first-run state machine. The launch pipeline awaits
     * `onboarding.waitUntilComplete()`; mutating ShellActions calls run `vetoIfIncomplete()`.
     */
    val onboarding: OnboardingStore by lazy {
        OnboardingStore(
            storage = DataStoreOnboardingMarkerStorage(app.settings),
            hadPersistedSettings = app.hadPersistedSettingsAtLaunch,
            scope = app.appScope,
        ).also { store ->
            // "YouTube only" mode skips the Apple Music stage (a synchronous mirror of the setting).
            val amOff = java.util.concurrent.atomic.AtomicBoolean(false)
            store.skipAppleMusic = { amOff.get() }
            app.appScope.launch { app.settings.settings.collect { amOff.set(!it.useAppleMusic) } }
            // Completing triggers the catalog load with the chosen sources.
            store.onComplete = {
                val repo = app.catalogRepository
                if (repo.state.value.catalog == null) repo.loadIfNeeded() else repo.refresh()
            }
        }
    }

    /** Later packages (SURF-5 ShellActions, JBX-2, SET-2, Games) assign these seams. */
    val deepLinkSeams = DeepLinkSeams()

    /** SURF-4: pocketdj:// links, jukebox/MwF App Links and collection file opens. */
    val deepLinks: DeepLinkDispatcher by lazy {
        DeepLinkDispatcher(
            scope = app.appScope,
            gate = object : OnboardingGate {
                override val isComplete: Boolean get() = onboarding.isComplete
                override suspend fun waitUntilComplete() = onboarding.waitUntilComplete()
            },
            seams = deepLinkSeams,
            displayName = DeepLinkDispatcher.contentDisplayName(app.appContext.contentResolver),
            wantsRemoteShowcase = { intent ->
                com.levi.pocketdj.remote.RemoteShowcaseSeed.wanted(
                    intent.getStringExtra(com.levi.pocketdj.remote.RemoteShowcaseSeed.EXTRA),
                    (app.appContext.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0,
                )
            },
        )
    }

    /**
     * SURF-5: the one façade for every out-of-UI surface (Assistant, shortcuts, deep links).
     * `mixFacade` is assigned by the Mix area when its engine can be driven headlessly.
     */
    val shellActions: ShellActions by lazy {
        ShellActions(
            collections = app.collections,
            catalog = object : ShellCatalog {
                override fun song(id: String): IndexSong? = app.catalogRepository.state.value.catalog?.songsById?.get(id)
                override fun album(id: String): IndexAlbum? = app.catalogRepository.state.value.catalog?.albumsById?.get(id)
            },
            audibleSongId = ::audibleSongId,
            fallbackSongTitle = { id ->
                app.playbackGraph.sequencer.state.value.queue.firstOrNull { it.id == id }?.title
                    ?: app.mixGraph.mixDeckTitle(id)
            },
            player = ShellPlayer { set, ctx -> app.playbackController.playSetlist(set, ctx) },
            setup = SetupGate {
                onboarding.awaitLoaded()
                !onboarding.isComplete
            },
            readiness = object : ReadinessPort {
                override fun kickManifestRefresh() {
                    app.appScope.launch { runCatching { app.ripsRepository.refresh() } }
                }

                override fun loadCatalog() = app.catalogRepository.loadIfNeeded()

                override suspend fun awaitCatalogSeeded() {
                    // Disk-cache seed only; a true first launch (nothing cached) is bounded, not awaited forever.
                    withTimeoutOrNull(SEED_WAIT_MS) {
                        app.catalogRepository.state.first {
                            it.catalog != null || it.phase == CatalogRepository.Phase.Failed
                        }
                    }
                }
            },
        ).also {
            it.mixFacade = app.mixGraph.mixFacade // MIX-16: the Mix drives Auto-Mix actions
            it.nowPlayingVoice = com.levi.pocketdj.shell.NowPlayingVoiceActions(com.levi.pocketdj.shell.AppNowPlayingVoicePort(app)) // P2-SURF-10
            it.pocketWheel = { app.pocketsGraph.wheelController } // P2-POC-16: "Play my pocket" / pocketdj://pocket/now
            it.pocketBuilder = pocketBuilder // P2-SURF-11: "Create a pocket of ..."
        }
    }

    /**
     * P2-SURF-11: the app-scoped "Create pocket" builder (banner state lives here). Deterministic grammar everywhere;
     * Gemini Nano is a runtime-only seam (no ML Kit dependency is linked yet, see the status file), so the provider
     * answers null.
     */
    val pocketBuilder: com.levi.pocketdj.data.pockets.PocketBuilderService by lazy {
        com.levi.pocketdj.data.pockets.PocketBuilderService(
            scope = app.appScope,
            catalog = {
                app.catalogRepository.state.value.catalog?.let {
                    com.levi.pocketdj.data.pockets.PocketCatalog(it.songs, it.albumsById)
                }
            },
            persist = { name, ids, description -> app.collections.createPocket(name, ids, description).id },
        )
    }

    /** "This song": the audible owner's track ([com.levi.pocketdj.shell.AudibleOwner]). */
    private fun audibleSongId(): String? {
        val seq = app.playbackGraph.sequencer.state.value
        val mix = app.mixGraph.mixLiveSong()
        return com.levi.pocketdj.shell.AudibleOwner.songId(
            sequencerRunning = seq.isRunning,
            mixActive = mix.active,
            mixSongId = mix.songId,
            sequencerSongId = seq.currentSongId,
        )
    }

    private fun mediaCandidates(kinds: Set<MediaCandidate.Kind>): List<MediaCandidate> {
        val out = ArrayList<MediaCandidate>()
        if (MediaCandidate.Kind.Playlist in kinds) {
            app.collections.playlists.filter { it.id != NOW_PLAYING_PLAYLIST_ID }.mapTo(out) {
                MediaCandidate(MediaCandidate.Kind.Playlist, it.id, it.name, it.lastPlayedAt)
            }
        }
        if (MediaCandidate.Kind.Pocket in kinds) {
            app.collections.pockets.mapTo(out) {
                MediaCandidate(MediaCandidate.Kind.Pocket, it.id, it.name, it.lastPlayedAt)
            }
        }
        val catalog = app.catalogRepository.state.value.catalog
        if (MediaCandidate.Kind.Album in kinds) {
            catalog?.albumsById?.values?.mapTo(out) { MediaCandidate(MediaCandidate.Kind.Album, it.id, it.name, artist = it.artist) }
        }
        if (MediaCandidate.Kind.Song in kinds) {
            catalog?.songsById?.values?.mapTo(out) { MediaCandidate(MediaCandidate.Kind.Song, it.id, it.name, artist = it.artist) }
        }
        return out
    }

    /** Pre-normalized song rows, cached per catalog identity (one rebuild per catalog revision). */
    @Volatile private var songRowCache: Pair<Any, List<IntentSongMatcher.Row>>? = null

    private fun songRows(): List<IntentSongMatcher.Row> {
        val catalog = app.catalogRepository.state.value.catalog ?: return emptyList()
        songRowCache?.let { if (it.first === catalog) return it.second }
        val rows = catalog.songsById.values.map { IntentSongMatcher.Row(it.id, it.name, it.artist) }
        songRowCache = catalog to rows
        return rows
    }

    private val mediaSearch: MediaSearchHandler by lazy {
        MediaSearchHandler(
            actions = shellActions,
            candidates = ::mediaCandidates,
            openRoute = NavRequestBus::post,
            message = NavRequestBus::postMessage,
            songRows = ::songRows,
            preferSong = ::preferSong,
        )
    }

    /** P2-SURF-12: the Gemini AppFunctions' adapter over [shellActions] (built on first Gemini call, API 36+). */
    fun appFunctionsAdapter(): com.levi.pocketdj.assistant.AppFunctionsAdapter =
        com.levi.pocketdj.assistant.AppFunctionsAdapter(
            target = com.levi.pocketdj.assistant.ShellActionsTarget(shellActions),
            candidates = ::mediaCandidates,
            songRows = ::songRows,
        )

    /** Tie-break for voice song matches: the audible song, or one already filed in a pocket / playlist. */
    private fun preferSong(songId: String): Boolean {
        val st = app.playbackGraph.sequencer.state.value
        if (st.isRunning && st.currentSongId == songId) return true
        if (app.collections.pockets.any { songId in it.songIds }) return true
        fun inNodes(nodes: List<com.levi.pocketdj.data.collections.PlaylistNode>): Boolean =
            nodes.any { it.songId == songId || (it.children?.let(::inNodes) ?: false) }
        return app.collections.playlists.any { it.id != NOW_PLAYING_PLAYLIST_ID && inNodes(it.sequences) }
    }

    /** Dynamic launcher shortcuts: most recently played playlists/pockets (iOS donations analogue). */
    private val shortcuts: ShortcutsPublisher by lazy {
        val history = PlayHistoryStore.get(app.appContext)
        ShortcutsPublisher(
            scope = app.appScope,
            source = merge(app.collections.state.map { }, history.state.map { }).map {
                val c = app.collections
                c.playlists.map { ShortcutCandidate(PlayKind.Playlist, it.id, it.name, it.lastPlayedAt) } +
                    c.pockets.map { ShortcutCandidate(PlayKind.Pocket, it.id, it.name, it.lastPlayedAt) }
            },
            sink = ShortcutManagerSink(app.appContext),
            cap = { ShortcutManagerSink.dynamicCap(app.appContext) },
            withAutoMix = true,
        )
    }

    /** SURF-7: Now Playing widget snapshot sync + command executor + offline drain. */
    private val widgets: com.levi.pocketdj.widget.WidgetBridge by lazy {
        com.levi.pocketdj.widget.WidgetBridge(app, app.appContext)
    }

    /** Starts the widget bridge (PLAYBACK tier); idempotent. Never from a worker wake. */
    fun startWidgets() = widgets.start()

    override val deepLinkHandlers: List<DeepLinkHandler> by lazy {
        // Cheap and side-effect-light: runs on the main thread during cold start. Nothing heavy
        // (history decode, catalog/collections graphs) is forced here.
        // JBX-2: a tapped/parked jukebox link joins as a guest and opens the join panel.
        deepLinkSeams.joinJukebox = { id, guestBase ->
            com.levi.pocketdj.data.jukebox.JukeboxLink.forEntry(id, guestBase)?.let { link ->
                com.levi.pocketdj.data.jukebox.JukeboxGraph.joinedSessions(app.appContext).addJoined(link)
                NavRequestBus.post(ShellRoute.JukeboxJoin(id))
            }
        }
        deepLinkSeams.addToCollection = com.levi.pocketdj.shell.addLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.autoMix = com.levi.pocketdj.shell.autoMixLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.createPocket = com.levi.pocketdj.shell.createPocketLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.pocketNow = com.levi.pocketdj.shell.pocketNowLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.nowPlayingMixMode = com.levi.pocketdj.shell.mixModeLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.nowPlayingStem = com.levi.pocketdj.shell.stemLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postNotice(it) })
        deepLinkSeams.playItem = com.levi.pocketdj.shell.playLinkSeam(shellActions, app.appScope, postMessage = { NavRequestBus.postMessage(it) })
        SearchPlayBridge.handler = { request ->
            app.appScope.launch { mediaSearch.handle(request) }
        }
        // Publisher construction reads the play-history log: build + start it off main.
        app.appScope.launch(Dispatchers.IO) { shortcuts.start() }
        listOf(deepLinks.intentHandler, MediaSearchIntentHandler(app.appScope, { mediaSearch }, NavRequestBus::post))
    }

    private companion object {
        const val SEED_WAIT_MS = 10_000L
    }
}
