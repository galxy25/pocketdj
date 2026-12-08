package com.levi.pocketdj.screens.mix

import kotlinx.coroutines.launch
import com.levi.pocketdj.mix.setMixVolumeGlide
import androidx.compose.ui.unit.sp

import androidx.compose.foundation.layout.size

import androidx.compose.material.icons.filled.PlayArrow

import androidx.compose.material.icons.filled.Pause

import android.app.Activity
import android.content.res.Configuration
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.levi.pocketdj.di.AppGraph
import com.levi.pocketdj.screens.browse.AlbumArt
import com.levi.pocketdj.mix.engine.onAirBuffering
import com.levi.pocketdj.mix.model.Deck
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map

/**
 * The Mix tab (iOS `MixView`): session header, optional recording slot, Auto setup bar / banner,
 * the decks, crossfader, master transport, Auto-only Skip, and the bottom-pinned download bar.
 *
 * Leaving the tab does NOT pause or tear down the engine (load-bearing; pause/pauseBoth would end
 * an Auto-DJ); only the download run is cancelled, and only when no mix is live.
 *
 * [recordingIndicator] / [recordAction] are the MIX-12 slots (the "● Recording m:ss + Stop" row and
 * the top-bar Record button).
 */
@Composable
fun MixScreen(
    graph: AppGraph,
    onOpenSessions: () -> Unit,
    modifier: Modifier = Modifier,
    recordingIndicator: @Composable () -> Unit = {},
    recordAction: @Composable () -> Unit = {},
) {
    val mix = graph.mixGraph
    val vm = mix.mixViewModel
    val engine = mix.mixEngine
    val sessions = mix.mixSessions
    val st by vm.state.collectAsState()
    val engineUi by mix.mixEngine.ui.collectAsState()
    // Only the lane-issue COPY is collected here (not the progress ticks), so the screen never recomposes on a byte count.
    val laneNote by remember(mix) {
        mix.collectionMixDownloader.state
            .map { com.levi.pocketdj.screens.mix.DownloadBarModel.issueLine(it.laneIssue) }
            .distinctUntilChanged()
    }.collectAsState(null)
    val askNotifications = com.levi.pocketdj.ui.rememberNotificationPermissionRequester()
    val settings by vm.settings.collectAsState()
    val auto by vm.autoUi.collectAsState()
    val sessionName by sessions.currentNameFlow.collectAsState()
    var confirmingReset by remember { mutableStateOf(false) }
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    // MIX-17: the slot whose modulation sheet is open (deck, slot index).
    var modTarget by remember { mutableStateOf<Pair<com.levi.pocketdj.mix.model.Deck, Int>?>(null) }

    // First composition: warm the graph, push the four settings, THEN materialize a parked restore;
    // afterwards each changed setting is pushed immediately. Lives as long as the screen.
    LaunchedEffect(vm) { vm.run() }

    // handleMixLeave ONLY on dispose (a tab switch), never on rotation.
    val activity = LocalContext.current as? Activity
    DisposableEffect(vm) {
        onDispose { if (activity?.isChangingConfigurations != true) vm.handleMixLeave() }
    }

    // Crate menu entries are remembered by the collections REVISION: nothing the download bar
    // ticks can rebuild them, so an open menu keeps its scroll position.
    val revision by remember { graph.collections.state.map { it.revision }.distinctUntilChanged() }
        .collectAsState(graph.collections.state.value.revision)
    val entries = remember(revision) {
        MixCrateEntries(MixCrateMenuState.entries(graph.collections.pockets, graph.collections.playlists, graph.collections.setlists))
    }
    val pickA = remember(vm) { { s: com.levi.pocketdj.mix.model.MixSource? -> vm.setAutoSource(s) } }
    val pickB = remember(vm) { { s: com.levi.pocketdj.mix.model.MixSource? -> vm.setAutoSourceB(s) } }

    val host = remember(engine) {
        val burns = graph.servicesGraph.burnStore
        DeckHost(
            engine = engine, stems = mix.mixDeckExtras.stems, loops = mix.mixDeckExtras.loops,
            streams = mix.mixStreamDecks, cues = graph.studioGraph.cuePoints,
            onMod = { d, i -> modTarget = d to i },
            isStemmed = { id -> burns.stemsBurned(id) || burns.stemsRemote(id) },
            peaksFor = { t ->
                // Bound an analog shared-album burn to the SONG (catalog length), not to the end of the whole side.
                val len = graph.catalogRepository.state.value.catalog?.songsById?.get(t.songId)?.length?.toInt()
                MixWaveform.peaksForSong(t.songId, len, burns) { st -> graph.ripsRepository.analogEndMs(t.songId, st, len?.toLong()) }
            },
            art = { albumId, m ->
                AlbumArt(albumId?.let { graph.catalogRepository.state.value.catalog?.albumsById?.get(it) }, m)
            },
        )
    }
    val landscape = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE

    // "Buffering…" on the banner: a cheap 4 Hz poll scoped to this one flag (and only while mixing).
    val buffering by produceState(false, auto.mixing) {
        if (!auto.mixing) { value = false; return@produceState }
        while (true) { value = mix.autoDj.onAirBuffering; delay(250) }
    }

    Column(modifier.fillMaxSize().background(androidx.compose.material3.MaterialTheme.colorScheme.background).testTag("mix-tab")) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            IconButton(onClick = onOpenSessions, modifier = Modifier.testTag("mix-sessions")) {
                Icon(Icons.Filled.History, "Mix sessions — replay & history", tint = DeckColors.fg)
            }
            IconButton(onClick = { confirmingReset = true }, modifier = Modifier.testTag("mix-reset")) {
                Icon(Icons.Filled.Close, "Start a new session", tint = DeckColors.fg)
            }
            // The shell top bar already titles this tab "Mix" (a second "Mix" here duplicated it).
            Spacer(Modifier.weight(1f))
            FilterChip(
                selected = st.autoEnabled, enabled = st.autoBlockedReason == null || st.autoEnabled,
                onClick = { vm.setAutoEnabled(!st.autoEnabled) },
                label = { Text(if (st.autoEnabled) "Auto" else "Manual") },
                modifier = Modifier.testTag("mix-auto-toggle").semantics { contentDescription = "Auto mode" },
            )
            MixBroadcastButton(graph)
            recordAction()
        }
        // P2-REM-13: "Mixing together" banner (renders only while a Mix Together session is live).
        MixTogetherBannerHost(graph)
        st.autoBlockedReason?.let {
            Text(it, color = DeckColors.fg, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp).testTag("mix-auto-blocked"))
        }
        Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally) {
            Column(
                Modifier.widthIn(max = 900.dp).fillMaxWidth().padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp),
            ) {
                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                    SessionHeader(
                        name = sessionName,
                        onRename = { sessions.rename(sessions.currentId, it) },
                        onNewSession = { confirmingReset = true },
                        onAllSessions = onOpenSessions,
                    )
                }
                MixRecordingControls(mix.mixRecorder)
                VolGlidePill(on = settings.mixVolumeGlide, onToggle = { scope.launch { graph.settings.setMixVolumeGlide(false) } })
                recordingIndicator()
                if (st.autoEnabled && !auto.mixing) {
                    AutoSetupBar(
                        entries = entries,
                        crateAName = vm.crateName(st.autoSource),
                        crateBName = vm.crateName(st.autoSourceB),
                        liveSourceLabel = auto.sourceLabel,
                        canPlay = st.autoSource != null,
                        error = st.autoStartError,
                        fxGlide = auto.fxGlide, mixGlide = auto.mixGlide,
                        onPickA = pickA, onPickB = pickB,
                        onPlay = { vm.startAuto(false) }, onShuffle = { vm.startAuto(true) },
                        onFxGlide = vm::setFXGlide, onMixGlide = vm::setMixGlide,
                    )
                }
                if (auto.mixing) {
                    AutoMixBanner(
                        auto = auto, buffering = buffering,
                        onPause = vm::pauseAuto, onResume = vm::resumeAuto, onStop = vm::stopAuto,
                        onFxGlide = vm::setFXGlide, onMixGlide = vm::setMixGlide,
                        laneNote = laneNote,
                    )
                }
                DeckArea(
                    host = host, layout = settings.mixDeckLayout, landscape = landscape,
                    onLoad = { vm.openLoader(it) },
                    beatPulseEnabled = settings.beatPulseEnabled,
                    scratchEnabled = settings.scratchEnabled,
                    readOnlyDecks = rememberMixReadOnlyDecks(graph),
                    sourceMenu = { d ->
                        val src = if (d == Deck.A) st.sourceA else st.sourceB
                        MixCrateMenu(
                            entries = entries,
                            // A deck loaded directly (restore / debug / Up Next) has a track but no crate:
                            // "Pick a source" read as if the deck were empty.
                            labelText = vm.crateName(src)
                                ?: if ((if (d == Deck.A) engineUi.a else engineUi.b).loaded != null) "Load next from…" else "Pick a source",
                            icon = Icons.Filled.Layers,
                            // Q14: a crate source starts the collection download (progress notification).
                            onPick = { s -> if (s != null) { askNotifications(); vm.setSource(d, s) } },
                            tag = "mix-deck-source-${d.label}",
                        )
                    },
                )
                if (auto.mixing) SkipButton(onSkip = vm::skip)
            }
        }
        // Crossfader + master transport pinned under the scrolling decks: on a phone the stacked
        // decks are ~3 screens tall, so a crossfader at the end of the scroll was out of reach.
        PinnedMixBar(engine)
        // Bottom-pinned; the ONLY collector of the downloader's progress.
        val dlScope = androidx.compose.runtime.rememberCoroutineScope()
        DownloadBar(
            state = mix.collectionMixDownloader.state,
            onCancel = { mix.collectionMixDownloader.cancel() },
            // Zero dead air: when the lanes CAN'T fetch audio (token rejected / no server), play the crates in Now Playing.
            onPlayInNowPlaying = {
                val srcs = mix.collectionMixDownloader.sources
                val names = srcs.mapNotNull { s ->
                    when (s) {
                        is com.levi.pocketdj.mix.model.MixSource.Pocket -> graph.collections.pocket(s.value)?.name
                        is com.levi.pocketdj.mix.model.MixSource.Playlist -> graph.collections.playlist(s.value)?.name
                        is com.levi.pocketdj.mix.model.MixSource.Setlist -> graph.collections.setlist(s.value)?.let { it.name ?: "Set list" }
                    }
                }
                val shell = srcs.map { s ->
                    when (s) {
                        is com.levi.pocketdj.mix.model.MixSource.Pocket -> com.levi.pocketdj.shell.MixSource.Pocket(s.value)
                        is com.levi.pocketdj.mix.model.MixSource.Playlist -> com.levi.pocketdj.shell.MixSource.Playlist(s.value)
                        is com.levi.pocketdj.mix.model.MixSource.Setlist -> com.levi.pocketdj.shell.MixSource.Setlist(s.value)
                    }
                }
                dlScope.launch { runCatching { graph.shellGraph.shellActions.playMixCratesInNowPlaying(shell, names) } }
            },
        )
    }

    st.loaderDeck?.let { deck ->
        val hide = settings.mixAutoHidePlayed
        val env = remember(entries, hide) {
            TrackLoaderEnv(
                entries = entries,
                crateName = vm::crateName,
                loadables = vm::loadables,
                album = { id -> id?.let { graph.catalogRepository.state.value.catalog?.albumsById?.get(it) } },
                hasPlayed = sessions::hasPlayed,
                playedRevision = sessions.playedRevisionFlow,
                autoHidePlayed = hide,
            )
        }
        TrackLoaderSheet(
            deck = deck,
            source = if (deck == Deck.A) st.sourceA else st.sourceB,
            env = env,
            onPickSource = { vm.setSource(deck, it) },
            onLoad = { engine.load(it, deck) },
            onDismiss = vm::closeLoader,
        )
    }
    modTarget?.let { (d, i) ->
        SlotModSheet(engine, d, i, "mix-deck-${d.label.lowercase()}-fx-slot-$i", onDismiss = { modTarget = null })
    }

    if (confirmingReset) ResetSessionDialog(
        onConfirm = { sessions.reset(); confirmingReset = false },
        onDismiss = { confirmingReset = false },
    )
}

/**
 * One compact row pinned under the decks: ▶/⏸ both decks + the A–B crossfader. (The full-size
 * crossfader card + wide "Play both decks" button took ~190 dp, half a phone's deck viewport.)
 */
@Composable
private fun PinnedMixBar(engine: com.levi.pocketdj.mix.engine.MixEngine) {
    val ui by engine.ui.collectAsState()
    val enabled = DeckLayoutRules.masterEnabled(ui.a.loaded != null, ui.b.loaded != null)
    Row(
        Modifier
            .fillMaxWidth()
            .background(androidx.compose.material3.MaterialTheme.colorScheme.surfaceContainer)
            .padding(horizontal = 12.dp, vertical = 4.dp)
            .testTag("mix-pinned-xfader"),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        androidx.compose.material3.FilledIconButton(
            onClick = { engine.toggleAll() },
            enabled = enabled,
            colors = androidx.compose.material3.IconButtonDefaults.filledIconButtonColors(
                containerColor = DeckColors.accent, contentColor = androidx.compose.ui.graphics.Color(0xFF07101F),
            ),
            modifier = Modifier.size(48.dp).testTag("mix-play")
                .semantics { contentDescription = DeckLayoutRules.masterLabel(ui.isRunning) },
        ) {
            Icon(if (ui.isRunning) Icons.Filled.Pause else Icons.Filled.PlayArrow, null)
        }
        Text("A", fontSize = 12.sp, fontWeight = androidx.compose.ui.text.font.FontWeight.Bold, color = DeckColors.accent)
        androidx.compose.material3.Slider(
            value = ui.crossfader.toFloat().coerceIn(0f, 1f),
            onValueChange = { engine.setCrossfader(it.toDouble()) },
            modifier = Modifier.weight(1f).testTag("crossfader").semantics { contentDescription = "Crossfader" },
            colors = androidx.compose.material3.SliderDefaults.colors(
                thumbColor = DeckColors.gold, activeTrackColor = DeckColors.gold, inactiveTrackColor = DeckColors.border,
            ),
        )
        Text("B", fontSize = 12.sp, fontWeight = androidx.compose.ui.text.font.FontWeight.Bold, color = DeckColors.accent)
    }
}
