package com.levi.pocketdj.shell

import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.sp
import android.net.Uri
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.clickable
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.ui.platform.testTag
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import com.levi.pocketdj.ui.dnd.springLoadTarget
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteType
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.filterNotNull
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.navigation.NavController
import androidx.navigation.NavDestination.Companion.hierarchy
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.NavType
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import com.levi.pocketdj.data.collections.NOW_PLAYING_SETLIST_ID
import com.levi.pocketdj.di.AppGraph
import com.levi.pocketdj.navigation.PocketDjDestination
import com.levi.pocketdj.onboarding.OnboardingScreen
import com.levi.pocketdj.onboarding.OnboardingStore
import com.levi.pocketdj.screens.PlaceholderScreen
import com.levi.pocketdj.screens.browse.AlbumDetailScreen
import com.levi.pocketdj.screens.browse.ArtistDetailScreen
import com.levi.pocketdj.screens.browse.BrowseScreen
import com.levi.pocketdj.screens.browse.MiniPlayerBar
import com.levi.pocketdj.screens.nowplaying.NOW_PLAYING_ROUTE
import com.levi.pocketdj.screens.browse.SongDetailSheet
import com.levi.pocketdj.screens.history.HistoryScreen
import com.levi.pocketdj.screens.jukebox.JukeboxScreen
import com.levi.pocketdj.screens.playlists.PlaylistDetailScreen
import com.levi.pocketdj.screens.playlists.PlaylistsScreen
import com.levi.pocketdj.screens.playlists.PocketDetailScreen
import com.levi.pocketdj.screens.playlists.SetlistDetailScreen
import com.levi.pocketdj.screens.playlists.SourcePlaylistDetailScreen
import com.levi.pocketdj.screens.settings.MixingSettingsScreen
import com.levi.pocketdj.screens.settings.SettingsScreen
import com.levi.pocketdj.screens.settings.StorageScreen
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

const val SETTINGS_ROUTE = "settings"
const val SETTINGS_STORAGE_ROUTE = "settings/storage"
const val SETTINGS_MIXING_ROUTE = "settings/mixing"
const val ALBUM_ROUTE = "album/{albumId}"
const val ARTIST_ROUTE = "artist/{artistName}"
const val PLAYLIST_ROUTE = "playlist/{playlistId}"
const val POCKET_ROUTE = "pocket/{pocketId}"
const val SETLIST_ROUTE = "setlist/{setlistId}?autoplay={autoplay}"
const val JUKEBOX_JOIN_ROUTE = "jukebox/join/{jukeboxId}"
const val SOURCE_PLAYLIST_ROUTE = "sourcePlaylist/{playlistId}/{sourceName}"
/** In-app Apple Music store album page (P2-LIB-4): recognizer, For You releases and Discover albums land here. */
const val STORE_ALBUM_ROUTE = "storeAlbum/{storeId}?title={title}&artist={artist}&year={year}&art={art}&url={url}"

fun storeAlbumRoute(ref: com.levi.pocketdj.data.applemusic.AppleMusicAlbumRef): String =
    "storeAlbum/${Uri.encode(ref.storeId)}?title=${Uri.encode(ref.title)}&artist=${Uri.encode(ref.artist)}" +
        "&year=${ref.year ?: ""}&art=${Uri.encode(ref.artworkUrl.orEmpty())}&url=${Uri.encode(ref.url.orEmpty())}"

fun albumRoute(albumId: String): String = "album/${Uri.encode(albumId)}"
fun artistRoute(name: String): String = "artist/${Uri.encode(name)}"
fun playlistRoute(playlistId: String): String = "playlist/${Uri.encode(playlistId)}"
fun pocketRoute(pocketId: String): String = "pocket/${Uri.encode(pocketId)}"
fun setlistRoute(setlistId: String, autoplay: Boolean): String =
    "setlist/${Uri.encode(setlistId)}?autoplay=$autoplay"
fun jukeboxJoinRoute(jukeboxId: String): String = "jukebox/join/${Uri.encode(jukeboxId)}"
fun sourcePlaylistRoute(playlistId: String, sourceName: String): String =
    "sourcePlaylist/${Uri.encode(playlistId)}/${Uri.encode(sourceName)}"

/** The nav-graph route string for a pushed (detail) [ShellRoute]; null for non-pushes. */
fun pushRouteFor(route: ShellRoute): String? = when (route) {
    is ShellRoute.Album -> albumRoute(route.id)
    is ShellRoute.Artist -> artistRoute(route.name)
    is ShellRoute.Playlist -> playlistRoute(route.id)
    is ShellRoute.Pocket -> pocketRoute(route.id)
    is ShellRoute.Setlist -> setlistRoute(route.id, route.autoplay)
    is ShellRoute.SourcePlaylist -> sourcePlaylistRoute(route.id, route.sourceName)
    is ShellRoute.JukeboxJoin -> jukeboxJoinRoute(route.id)
    ShellRoute.Settings -> SETTINGS_ROUTE
    is ShellRoute.BrowseSearch, is ShellRoute.Tab -> null
}

/** Compact windows get the bottom bar, medium+ (>= 600 dp) a rail. Pure for tests. */
fun navLayoutFor(widthDp: Int): ShellNavLayout =
    if (widthDp >= RAIL_MIN_WIDTH_DP) ShellNavLayout.Rail else ShellNavLayout.Bar

enum class ShellNavLayout { Bar, Rail }

const val RAIL_MIN_WIDTH_DP = 600

/** The long tab-switch settle iOS uses before a staged push (sheet dismissal ≈ 400 ms). */
const val STAGED_PUSH_DELAY_MS = 450L

/** [RouteLookup] over the live graph. Catalog-dependent checks wait (bounded) for the catalog. */
private class GraphRouteLookup(private val graph: AppGraph) : RouteLookup {
    private val catalog get() = graph.catalogRepository.state.value.catalog

    override fun albumExists(id: String) = catalog?.albumsById?.containsKey(id) == true
    override fun playlistExists(id: String) = graph.collections.playlist(id) != null
    override fun pocketExists(id: String) = graph.collections.pocket(id) != null
    override fun setlistExists(id: String) = graph.collections.setlist(id) != null
    override fun sourcePlaylistExists(id: String) =
        catalog?.playlists?.any { it.playlist.id == id } == true

    override fun jukeboxSessionJoined(id: String) =
        com.levi.pocketdj.data.jukebox.JukeboxGraph.joinedSessions(graph.appContext).contains(id)
}

private suspend fun resolveOffMain(graph: AppGraph, route: ShellRoute): RouteResolution =
    withContext(Dispatchers.Default) {
        val needsCatalog = route is ShellRoute.Album || route is ShellRoute.SourcePlaylist
        if (needsCatalog && graph.catalogRepository.state.value.catalog == null) {
            graph.catalogRepository.loadIfNeeded()
            withTimeoutOrNull(5_000) { graph.catalogRepository.state.first { it.catalog != null } }
        }
        ShellRouteResolver.resolve(route, GraphRouteLookup(graph))
    }

/**
 * Long-lived NavRequestBus consumer. Each taken route is handled in its own child
 * coroutine so a slow resolve / staged-push delay / snackbar never blocks or is
 * cancelled by the signal clearing. Extracted from the composable so it is testable.
 */
suspend fun consumeNavRequests(
    resolve: suspend (ShellRoute) -> RouteResolution,
    switchTab: (PocketDjDestination) -> Unit,
    push: (String) -> Unit,
    showMessage: suspend (String) -> Unit,
    stagedDelayMs: Long = STAGED_PUSH_DELAY_MS,
    pushTarget: (ShellRoute) -> String? = ::pushRouteFor,
) = coroutineScope {
    NavRequestBus.signal.filterNotNull().collect {
        val route = NavRequestBus.take() ?: return@collect // another consumer won
        launch {
            when (val resolved = resolve(route)) {
                is RouteMessage -> {
                    // The section still lands (iOS sets `section` before checking the target).
                    route.homeTab()?.let(switchTab)
                    showMessage("${ShellRouteResolver.ALERT_TITLE} — ${resolved.text}")
                }
                is NavCommand -> {
                    resolved.pendingBrowseQuery?.let { NavRequestBus.setPendingBrowseQuery(it) }
                    switchTab(resolved.tab)
                    resolved.push?.let(pushTarget)?.let { target ->
                        delay(stagedDelayMs)
                        push(target)
                    }
                }
            }
        }
    }
}

private fun NavController.switchTab(dest: PocketDjDestination, fresh: Boolean) = switchTo(dest.route, fresh)

private fun NavController.switchTo(route: String, fresh: Boolean) {
    navigate(route) {
        popUpTo(graph.findStartDestination().id) { saveState = !fresh }
        launchSingleTop = true
        restoreState = !fresh
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PocketDjApp() {
    val context = LocalContext.current
    val graph = remember { AppGraph.get(context) }
    // Restore the last-visited section before the NavHost exists (its start destination is fixed).
    // rememberSaveable (token) so a re-created activity reuses the ORIGINAL start: the
    // restored NavController back stack is rooted there, and popUpTo(findStartDestination)
    // must keep pointing at that root.
    var startToken by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(graph) {
        if (startToken == null) startToken = graph.lastSection.restore().token
    }
    val resolvedStart = startToken?.let { PocketDjDestination.fromToken(it) }

    // Zero-to-hero gate (SURF-3): while the flow is incomplete the app proper is NOT composed,
    // so no screen starts the catalog load / rips manifest / jukebox bootstrap. The debug
    // intent extra forces the flow for emulator verification.
    val onboarding = graph.onboarding
    androidx.compose.runtime.saveable.rememberSaveable(onboarding) {
        val activity = context as? android.app.Activity
        val debuggable = (context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0
        if (debuggable && activity?.intent?.getBooleanExtra(OnboardingStore.SHOW_INTENT_EXTRA, false) == true) {
            onboarding.forceShow()
        }
        true
    }
    val onboardingState by onboarding.state.collectAsState()
    when {
        !onboardingState.loaded -> Box(Modifier.fillMaxSize())
        !onboardingState.complete -> OnboardingScreen(graph, onboarding)
        resolvedStart == null -> Box(Modifier.fillMaxSize())
        else -> ShellContent(graph, resolvedStart)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ShellContent(graph: AppGraph, startTab: PocketDjDestination) {
    val navController = rememberNavController()
    val backStackEntry by navController.currentBackStackEntryAsState()
    val currentDestination = backStackEntry?.destination
    val currentRoute = currentDestination?.route
    val appSnackbar = remember { SnackbarHostState() }
    // SURF-6: tell MainActivity.onProvideAssistContent whether Now Playing is on screen.
    androidx.compose.runtime.SideEffect {
        com.levi.pocketdj.assistant.AssistContent.currentRoute = currentRoute
    }

    // App-level snackbar: surfaces async playback errors (a failed rip-on-demand
    // finishes long after the tab that started it may be gone).
    val playbackError by graph.playbackController.lastError.collectAsState()
    LaunchedEffect(playbackError) {
        playbackError?.let { message ->
            appSnackbar.showSnackbar(message)
            graph.playbackController.clearLastError()
        }
    }

    // Persist the last-visited tab (token = iOS Section.rawValue).
    val currentTab = PocketDjDestination.bottomNav.firstOrNull { it.route == currentRoute }
    // The tab that OWNS the visible screen: the top-most tab entry on the back stack, so a pushed
    // screen (album, playlist, Now Playing) keeps its parent tab highlighted in the nav bar.
    val backStack by navController.currentBackStack.collectAsState()
    val backRoutes = backStack.map { it.destination.route }
    val owningItem = ShellTabs.owningBarItem(backRoutes)
    // A More-folded section pushed from the More hub (More -> Mix) gets a back arrow to the hub.
    val pushedFromMore = currentTab != null && backRoutes.dropLast(1).lastOrNull() == MORE_ROUTE
    LaunchedEffect(currentTab) { currentTab?.let { graph.lastSection.save(it) } }

    // NavRequestBus consumer: atomic take (clear first), tab switches NOW on a fresh stack,
    // the push is staged after the settle delay — RootView.consumeIntentRoute's discipline.
    // Keyed on Unit: take() clears the signal, so keying on it would cancel the very
    // coroutine that is mid-resolve / mid-delay / showing the snackbar.
    LaunchedEffect(Unit) {
        consumeNavRequests(
            resolve = { route -> resolveOffMain(graph, route) },
            switchTab = { navController.switchTab(it, fresh = true) },
            push = { navController.navigate(it) },
            showMessage = { appSnackbar.showSnackbar(it) },
        )
    }
    // Direct postMessage callers (deep links) must never be a silent no-op.
    LaunchedEffect(Unit) {
        NavRequestBus.routeMessage.filterNotNull().collect { text ->
            NavRequestBus.clearMessage()
            launch { appSnackbar.showSnackbar("${ShellRouteResolver.ALERT_TITLE} — $text") }
        }
    }

    LaunchedEffect(Unit) {
        NavRequestBus.notice.filterNotNull().collect { text ->
            NavRequestBus.clearNotice()
            launch { appSnackbar.showSnackbar(text) }
        }
    }

    val onDetail = (currentTab == null && currentRoute != null && currentRoute != MORE_ROUTE) || pushedFromMore
    val title = when (currentRoute) {
        SETTINGS_ROUTE -> "Settings"
        SETTINGS_STORAGE_ROUTE -> "Storage"
        SETTINGS_MIXING_ROUTE -> "Mixing"
        ALBUM_ROUTE -> "Album"
        ARTIST_ROUTE -> backStackEntry?.arguments?.getString("artistName") ?: "Artist"
        PLAYLIST_ROUTE -> "Playlist"
        POCKET_ROUTE -> "Pocket"
        SETLIST_ROUTE ->
            if (backStackEntry?.arguments?.getString("setlistId") == NOW_PLAYING_SETLIST_ID) {
                "Now Playing"
            } else {
                "Set list"
            }
        SOURCE_PLAYLIST_ROUTE -> "Source playlist"
        STORE_ALBUM_ROUTE -> "Album"
        JUKEBOX_JOIN_ROUTE -> "Jukebox"
        NOW_PLAYING_ROUTE -> "Now Playing"
        MORE_ROUTE -> "More"
        else -> currentTab?.label ?: "PocketDJ"
    }

    val widthDp = LocalConfiguration.current.screenWidthDp
    val layout = navLayoutFor(widthDp)

    // Composable context (the items lambda is not): one spring-load modifier per tab.
    val springMods = BarItem.entries.associateWith { item ->
        val sel = item == owningItem
        Modifier.springLoadTarget(sel) { navController.switchTo(ShellTabs.routeFor(item), fresh = false) }
    }

    val accentTint = MaterialTheme.colorScheme.primary
    val navItemColors = androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteDefaults.itemColors(
        navigationBarItemColors = androidx.compose.material3.NavigationBarItemDefaults.colors(
            indicatorColor = androidx.compose.ui.graphics.Color.Transparent,
            selectedIconColor = accentTint,
            selectedTextColor = accentTint,
        ),
    )
    NavigationSuiteScaffold(
        layoutType = if (layout == ShellNavLayout.Rail) {
            NavigationSuiteType.NavigationRail
        } else {
            NavigationSuiteType.NavigationBar
        },
        navigationSuiteItems = {
            BarItem.entries.forEach { item ->
                val selected = item == owningItem
                val rootRoute = ShellTabs.routeFor(item)
                item(
                    selected = selected,
                    onClick = {
                        // Re-tapping the owning slot from a pushed screen pops back to its root
                        // (for More: back to the hub, whichever folded section is showing).
                        if (selected && currentRoute != rootRoute && backRoutes.contains(rootRoute)) {
                            navController.popBackStack(rootRoute, inclusive = false)
                        } else if (selected && currentRoute != rootRoute) {
                            // A folded section opened directly (deep link / last section): More -> the hub.
                            navController.navigate(rootRoute) { launchSingleTop = true }
                        } else if (!selected) {
                            navController.switchTo(rootRoute, fresh = false)
                        }
                    },
                    // COL-6: a song drag hovering a tab switches to it, so a Browse selection can
                    // be dropped onto a Collections row.
                    modifier = springMods.getValue(item).testTag("nav-${item.name.lowercase()}"),
                    icon = { Icon(item.icon, contentDescription = item.label) },
                    // Q7: four slots, so every label fits and is always shown (iOS tab bar).
                    label = { Text(item.label, maxLines = 1, softWrap = false, fontSize = 11.sp) },
                    alwaysShowLabel = true,
                    // iOS tab bars mark the selection with the accent tint, not a pill.
                    colors = navItemColors,
                )
            }
        },
    ) {
        Scaffold(
            contentWindowInsets = WindowInsets(0, 0, 0, 0),
            snackbarHost = { SnackbarHost(hostState = appSnackbar) },
            topBar = {
                TopAppBar(
                    title = { Text(title) },
                    navigationIcon = {
                        if (onDetail) {
                            IconButton(onClick = { navController.popBackStack() }) {
                                Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                            }
                        }
                    },
                    actions = {
                        // Settings ships inside Browse (product decision): gear only there.
                        if (currentTab == PocketDjDestination.Browse) {
                            IconButton(onClick = { navController.navigate(SETTINGS_ROUTE) }) {
                                Icon(Icons.Filled.Settings, contentDescription = "Settings")
                            }
                        }
                    },
                )
            },
            // Renders nothing while idle; docks above the nav bar when playing.
            bottomBar = {
                MiniPlayerBar(
                    hidden = currentRoute == NOW_PLAYING_ROUTE,
                    onExpand = {
                        if (currentRoute != NOW_PLAYING_ROUTE) navController.navigate(NOW_PLAYING_ROUTE)
                    },
                )
            },
        ) { innerPadding ->
            ShellNavHost(navController, startTab, appSnackbar, graph, Modifier.padding(innerPadding))
            // COL-8: large-batch Apple Music write-back confirmation (renders nothing while idle).
            // "YouTube only" mode: never (the batch is also never parked while Apple Music is off).
            val amOn = androidx.compose.runtime.produceState(true, graph) { graph.settings.settings.collect { value = it.useAppleMusic } }.value
            if (amOn) com.levi.pocketdj.screens.collections.WriteBackConfirmDialog(graph.collections)
        }
    }
}

/** The tab a route's section lands on (also when the target is missing). */
private fun ShellRoute.homeTab(): PocketDjDestination? = when (this) {
    is ShellRoute.Tab -> destination
    is ShellRoute.Album, is ShellRoute.Artist, is ShellRoute.BrowseSearch -> PocketDjDestination.Browse
    is ShellRoute.Playlist, is ShellRoute.Pocket, is ShellRoute.Setlist,
    is ShellRoute.SourcePlaylist -> PocketDjDestination.Playlists
    is ShellRoute.JukeboxJoin -> PocketDjDestination.Jukebox
    ShellRoute.Settings -> null
}

@Composable
private fun ShellNavHost(
    navController: NavController,
    startTab: PocketDjDestination,
    appSnackbar: SnackbarHostState,
    graph: AppGraph,
    modifier: Modifier,
) {
    val nav = navController as androidx.navigation.NavHostController
    val actions = remember(nav) {
        object : ShellNavActions {
            override fun navigate(route: String) = nav.navigate(route)
            override fun pop() {
                nav.popBackStack()
            }
        }
    }
    // Recognizer / For You / Discover ask for a store album; push the in-app page (no open-the-AM-app fallback).
    androidx.compose.runtime.LaunchedEffect(nav) {
        com.levi.pocketdj.screens.discover.StoreAlbumRouter.events.collect { ref ->
            nav.navigate(storeAlbumRoute(ref)) { launchSingleTop = true }
        }
    }
    val funnelScope = androidx.compose.runtime.rememberCoroutineScope()
    // ▶/🔀 funnels target the reserved Now Playing setlist: start the run, then open the deck.
    val openSetlist: (String, Boolean) -> Unit = { id, autoplay ->
        if (id == NOW_PLAYING_SETLIST_ID && autoplay) {
            funnelScope.launch {
                val sl = graph.collections.setlist(id)
                when (val outcome = sl?.let { graph.playbackController.playSetlist(it) }) {
                    is com.levi.pocketdj.playback.QueueOutcome.NothingPlayable ->
                        appSnackbar.showSnackbar("None of these tracks are playable on this device yet")
                    is com.levi.pocketdj.playback.QueueOutcome.Failed -> appSnackbar.showSnackbar(outcome.message)
                    else -> Unit
                }
            }
            if (nav.currentDestination?.route != NOW_PLAYING_ROUTE) nav.navigate(NOW_PLAYING_ROUTE)
        } else {
            nav.navigate(setlistRoute(id, autoplay))
        }
    }
    NavHost(
        navController = nav,
        startDestination = startTab.route,
        modifier = modifier,
    ) {
        composable(MORE_ROUTE) {
            MoreHubScreen(onOpen = { dest -> nav.navigate(dest.route) { launchSingleTop = true } })
        }
        composable(PocketDjDestination.Browse.route) {
            BrowseScreen(
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
                onOpenArtist = { name -> nav.navigate(artistRoute(name)) },
            )
        }
        composable(PocketDjDestination.History.route) {
            // Row tap → song detail (specs/history.md §6); the sheet's album row navigates
            // on to album detail like Browse.
            var detailSongId by remember { mutableStateOf<String?>(null) }
            HistoryScreen(
                onSongClick = { detailSongId = it },
                onAlbumClick = { albumId -> nav.navigate(albumRoute(albumId)) },
                onOpenCollection = { kind, id ->
                    nav.navigate(if (kind == "pocket") pocketRoute(id) else playlistRoute(id))
                },
            )
            detailSongId?.let { songId ->
                // Off-catalog plays (amrec_ / removed / another device's library) still know their title + artist.
                val histCtx = LocalContext.current
                val offCatalog = remember(songId) {
                    runCatching {
                        com.levi.pocketdj.data.history.PlayHistoryStore.get(histCtx).events
                            .lastOrNull { it.songId == songId && !it.title.isNullOrBlank() }
                            ?.let { com.levi.pocketdj.screens.browse.MinimalSong(it.title.orEmpty(), it.artist.orEmpty(), null) }
                    }.getOrNull()
                }
                SongDetailSheet(
                    songId = songId,
                    onDismiss = { detailSongId = null },
                    snackbar = appSnackbar,
                    onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
                    fallback = offCatalog,
                )
            }
        }
        composable(PocketDjDestination.Jukebox.route) {
            com.levi.pocketdj.screens.jukebox.JukeboxHubScreen(onOpenJoin = { id -> nav.navigate(jukeboxJoinRoute(id)) })
        }
        composable(
            route = JUKEBOX_JOIN_ROUTE,
            arguments = listOf(navArgument("jukeboxId") { type = NavType.StringType }),
        ) { entry ->
            com.levi.pocketdj.screens.jukebox.JukeboxJoinScreen(
                jukeboxId = entry.arguments?.getString("jukeboxId").orEmpty(),
                onClose = { nav.popBackStack() },
            )
        }
        composable(PocketDjDestination.Playlists.route) {
            PlaylistsScreen(
                onOpenPlaylist = { id -> nav.navigate(playlistRoute(id)) },
                onOpenPocket = { id -> nav.navigate(pocketRoute(id)) },
                onOpenSourcePlaylist = { id, sourceName ->
                    nav.navigate(sourcePlaylistRoute(id, sourceName))
                },
                onOpenSetlist = { id -> openSetlist(id, false) },
            )
        }
        composable(PocketDjDestination.Producer.route) {
            com.levi.pocketdj.screens.producer.ProducerRoute(graph)
        }
        composable(PocketDjDestination.Games.route) {
            com.levi.pocketdj.screens.games.GamesRoute(graph)
        }
        composable(PocketDjDestination.Mix.route) {
            com.levi.pocketdj.screens.mix.MixRoute(
                graph,
                onOpenSessions = { nav.navigate(com.levi.pocketdj.screens.mix.MixRoutes.SESSIONS) },
            )
        }
        composable(
            route = PLAYLIST_ROUTE,
            arguments = listOf(navArgument("playlistId") { type = NavType.StringType }),
        ) { entry ->
            PlaylistDetailScreen(
                playlistId = entry.arguments?.getString("playlistId").orEmpty(),
                onOpenSetlist = openSetlist,
                onOpenPocket = { id -> nav.navigate(pocketRoute(id)) },
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
                onDeleted = { nav.popBackStack() },
            )
        }
        composable(
            route = POCKET_ROUTE,
            arguments = listOf(navArgument("pocketId") { type = NavType.StringType }),
        ) { entry ->
            PocketDetailScreen(
                pocketId = entry.arguments?.getString("pocketId").orEmpty(),
                onOpenPocket = { id -> nav.navigate(pocketRoute(id)) },
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
                onOpenSetlist = openSetlist,
                onDeleted = { nav.popBackStack() },
            )
        }
        composable(
            route = SETLIST_ROUTE,
            arguments = listOf(
                navArgument("setlistId") { type = NavType.StringType },
                navArgument("autoplay") {
                    type = NavType.BoolType
                    defaultValue = false
                },
            ),
        ) { entry ->
            SetlistDetailScreen(
                setlistId = entry.arguments?.getString("setlistId").orEmpty(),
                autoplay = entry.arguments?.getBoolean("autoplay") == true,
                onDeleted = { nav.popBackStack() },
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
            )
        }
        composable(
            route = SOURCE_PLAYLIST_ROUTE,
            arguments = listOf(
                navArgument("playlistId") { type = NavType.StringType },
                navArgument("sourceName") { type = NavType.StringType },
            ),
        ) { entry ->
            SourcePlaylistDetailScreen(
                playlistId = entry.arguments?.getString("playlistId").orEmpty(),
                sourceName = entry.arguments?.getString("sourceName").orEmpty(),
                onOpenSetlist = openSetlist,
                onOpenPlaylist = { id -> nav.navigate(playlistRoute(id)) },
                onOpenPocket = { id -> nav.navigate(pocketRoute(id)) },
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
            )
        }
        composable(
            route = ALBUM_ROUTE,
            arguments = listOf(navArgument("albumId") { type = NavType.StringType }),
        ) { entry ->
            AlbumDetailScreen(
                albumId = entry.arguments?.getString("albumId").orEmpty(),
                onOpenSetlist = openSetlist,
                onOpenArtist = { name -> nav.navigate(artistRoute(name)) },
            )
        }
        composable(
            route = STORE_ALBUM_ROUTE,
            arguments = listOf(
                navArgument("storeId") { type = NavType.StringType },
                navArgument("title") { type = NavType.StringType; defaultValue = "" },
                navArgument("artist") { type = NavType.StringType; defaultValue = "" },
                navArgument("year") { type = NavType.StringType; defaultValue = "" },
                navArgument("art") { type = NavType.StringType; defaultValue = "" },
                navArgument("url") { type = NavType.StringType; defaultValue = "" },
            ),
        ) { entry ->
            val a = entry.arguments
            com.levi.pocketdj.screens.discover.AlbumPreviewScreen(
                ref = com.levi.pocketdj.data.applemusic.AppleMusicAlbumRef(
                    storeId = a?.getString("storeId").orEmpty(),
                    title = a?.getString("title").orEmpty(),
                    artist = a?.getString("artist").orEmpty(),
                    year = a?.getString("year")?.toIntOrNull(),
                    artworkUrl = a?.getString("art")?.takeIf { it.isNotEmpty() },
                    url = a?.getString("url")?.takeIf { it.isNotEmpty() },
                ),
                onBack = { nav.popBackStack() },
                onOpenArtist = { name -> nav.navigate(artistRoute(name)) },
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
            )
        }
        composable(
            route = ARTIST_ROUTE,
            arguments = listOf(navArgument("artistName") { type = NavType.StringType }),
        ) { entry ->
            ArtistDetailScreen(
                artistName = entry.arguments?.getString("artistName").orEmpty(),
                onOpenAlbum = { albumId -> nav.navigate(albumRoute(albumId)) },
                onOpenSetlist = openSetlist,
            )
        }
        composable(SETTINGS_ROUTE) {
            SettingsScreen(
                onOpenStorage = { nav.navigate(SETTINGS_STORAGE_ROUTE) },
                onOpenMixing = { nav.navigate(SETTINGS_MIXING_ROUTE) },
            )
        }
        composable(SETTINGS_STORAGE_ROUTE) {
            StorageScreen()
        }
        composable(SETTINGS_MIXING_ROUTE) {
            MixingSettingsScreen()
        }
        // Area-contributed pushed routes (decision D3): no edit here per package.
        graph.features.navEntries.forEach { entry -> entry.register(this, actions) }
    }
}

/** The More hub route (Q7): lists Jukebox, Games, Mix and Producer. */
const val MORE_ROUTE = "more"

/** One bottom-bar slot (Q7): three tabs + More. */
enum class BarItem(val label: String, val icon: androidx.compose.ui.graphics.vector.ImageVector, val dest: PocketDjDestination?) {
    Browse("Browse", PocketDjDestination.Browse.icon, PocketDjDestination.Browse),
    History("History", PocketDjDestination.History.icon, PocketDjDestination.History),
    Collections("Collections", PocketDjDestination.Playlists.icon, PocketDjDestination.Playlists),
    More("More", Icons.Filled.MoreHoriz, null),
}

/** Pure nav-bar helpers (JVM-tested). */
object ShellTabs {
    /** The top-most top-level destination in [routes] (back stack, bottom to top); null when none. */
    fun owningTab(routes: List<String?>): PocketDjDestination? =
        routes.asReversed().firstNotNullOfOrNull { r -> PocketDjDestination.bottomNav.firstOrNull { it.route == r } }

    /** The bar slot that owns the visible screen: a More-folded tab (or the hub itself) lights More. */
    fun owningBarItem(routes: List<String?>): BarItem? {
        for (r in routes.asReversed()) {
            if (r == MORE_ROUTE) return BarItem.More
            val d = PocketDjDestination.bottomNav.firstOrNull { it.route == r } ?: continue
            return barItemFor(d)
        }
        return null
    }

    fun barItemFor(d: PocketDjDestination): BarItem = when (d) {
        PocketDjDestination.Browse -> BarItem.Browse
        PocketDjDestination.History -> BarItem.History
        PocketDjDestination.Playlists -> BarItem.Collections
        else -> BarItem.More
    }

    /** The route a bar slot switches to. */
    fun routeFor(item: BarItem): String = item.dest?.route ?: MORE_ROUTE
}

/** Q7 "More" hub: the four folded sections as rows (iOS More list). */
@Composable
private fun MoreHubScreen(onOpen: (PocketDjDestination) -> Unit) {
    val blurbs = mapOf(
        PocketDjDestination.Jukebox to "Take song requests from a QR code",
        PocketDjDestination.Games to "Gem Collector, In the Pocket, Music with Friends",
        PocketDjDestination.Mix to "Two decks, crossfader and Auto-DJ",
        PocketDjDestination.Producer to "Samples, loops, sequencer, instruments, stems",
    )
    androidx.compose.foundation.lazy.LazyColumn(Modifier.fillMaxSize().testTag("more-hub")) {
        items(PocketDjDestination.moreTabs.size) { i ->
            val d = PocketDjDestination.moreTabs[i]
            androidx.compose.material3.ListItem(
                headlineContent = { Text(d.label) },
                supportingContent = { Text(blurbs[d].orEmpty()) },
                leadingContent = { Icon(d.icon, contentDescription = null, tint = MaterialTheme.colorScheme.primary) },
                trailingContent = { Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, contentDescription = null) },
                colors = androidx.compose.material3.ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.background),
                modifier = Modifier
                    .clickable { onOpen(d) }
                    .testTag("more-${d.route}"),
            )
        }
    }
}
