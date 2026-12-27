package com.levi.pocketdj.screens.playlists

import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.ui.dnd.DropHighlight
import com.levi.pocketdj.ui.dnd.acceptSongsInto
import com.levi.pocketdj.ui.dnd.clipboardHasSongs
import com.levi.pocketdj.ui.dnd.pasteSongsInto
import com.levi.pocketdj.ui.dnd.songDropTarget
import com.levi.pocketdj.data.collections.SongTransfer
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.QueueMusic
import androidx.compose.material.icons.filled.Album
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Shuffle
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import kotlinx.coroutines.launch
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.levi.pocketdj.screens.collections.RemoveDuplicatesResultAlert
import com.levi.pocketdj.data.collections.NOW_PLAYING_SETLIST_ID
import com.levi.pocketdj.data.collections.PlaylistNode
import androidx.compose.runtime.produceState
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import com.levi.pocketdj.data.rips.PlayResolver
import com.levi.pocketdj.ui.selection.SelectionBar
import com.levi.pocketdj.ui.selection.SelectionScope
import com.levi.pocketdj.ui.selection.selectableRow
import com.levi.pocketdj.di.AppGraph
import com.levi.pocketdj.screens.browse.Fmt
import com.levi.pocketdj.screens.browse.SongDetailSheet

/**
 * Playlist detail (specs/playlists-ui.md §5): stats row → one section per
 * chapter (node rows with move-up/down + remove, add-note / rename-chapter /
 * delete-chapter actions) → "Set lists" section (frozen takes) → action row
 * with ▶ Play / Shuffle (→ the reserved Now Playing setlist, autostarting) and
 * the ⋯ overflow (Make set list, Add chapter, Rename, Convert to pocket,
 * Delete). Export (zip + CSV) landed in ANS-COL-3; rip-burn / source-sync are P2-deferred (§13).
 */
@Composable
fun PlaylistDetailScreen(
    playlistId: String,
    onOpenSetlist: (setlistId: String, autoplay: Boolean) -> Unit,
    onOpenPocket: (pocketId: String) -> Unit,
    onOpenAlbum: (albumId: String) -> Unit,
    onDeleted: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val graph = remember { AppGraph.get(context) }
    // "YouTube only" mode hides Apple Music linking, sync and force-sync.
    val appleMusicOn = androidx.compose.runtime.produceState(true, graph) {
        graph.settings.settings.collect { value = it.useAppleMusic }
    }.value
    val store = remember { graph.collections }
    val exporter = com.levi.pocketdj.screens.collections.rememberCollectionExporter()
    val snackbar = remember { SnackbarHostState() }
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    val forceScope = androidx.compose.runtime.rememberCoroutineScope()

    LaunchedEffect(Unit) {
        graph.catalogRepository.loadIfNeeded()
        graph.ripsRepository.loadAtLaunch()
        runCatching { graph.blackArtistCredits.refresh() }
    }

    val state by store.state.collectAsState()
    val catalogState by graph.catalogRepository.state.collectAsState()
    val manifest by graph.ripsRepository.manifest.collectAsState()
    val blackCredits by graph.blackArtistCredits.state.collectAsState()
    val catalog = catalogState.catalog

    val playlist = state.playlists.firstOrNull { it.id == playlistId }
    val unresearched = remember(playlist, blackCredits) {
        if (playlist?.blackOnly == true && blackCredits.loaded) store.unresearchedArtists(null, playlistId) else emptyList()
    }

    var detailSongId by remember { mutableStateOf<String?>(null) }
    var renameOpen by remember { mutableStateOf(false) }
    var deleteOpen by remember { mutableStateOf(false) }
    var dedupeResult by rememberSaveable { mutableStateOf<Int?>(null) }
    var syncMessage by remember { mutableStateOf<String?>(null) }
    var addChapterOpen by remember { mutableStateOf(false) }
    var noteChapterId by remember { mutableStateOf<String?>(null) }
    var renameChapter by remember { mutableStateOf<PlaylistNode?>(null) }
    var renameSetlist by remember { mutableStateOf<Pair<String, String?>?>(null) }
    var deleteSetlistId by remember { mutableStateOf<String?>(null) }
    // COL-13: per-playlist sort/filter (key pdj.collection.<id>); stored node order is never mutated.
    val sortState = rememberCollectionSortState(playlistId)
    val playCountOf = rememberPlayCountOf()
    var showSort by remember { mutableStateOf(false) }
    var showFilter by remember { mutableStateOf(false) }

    Box(modifier = modifier.fillMaxSize()) {
        if (playlist == null) {
            Text(
                "Playlist gone",
                style = MaterialTheme.typography.bodyLarge,
                modifier = Modifier.align(Alignment.Center),
            )
            SnackbarHost(hostState = snackbar, modifier = Modifier.align(Alignment.BottomCenter))
            return@Box
        }

        val stats = store.statsForPlaylist(playlistId)
        val sortInputs = sortState.inputs
        val defaultOrder = sortInputs.isDefaultOrder
        // chapter nodeId -> display children (song nodes sorted, non-song nodes last), off-main.
        val readTime = rememberCollectionReadTime(sortInputs)
        val resolvedChapters by produceState<Map<String, List<PlaylistNode>>?>(
            initialValue = null, playlist.sequences, sortInputs, catalog, state.revision, readTime,
        ) {
            value = if (defaultOrder || catalog == null) null else withContext(Dispatchers.Default) {
                playlist.sequences.associate {
                    it.nodeId to CollectionSortFilter.resolveChapterChildren(
                        it.children.orEmpty(), catalog, sortInputs, playCountOf, readTime = readTime,
                    )
                }
            }
        }
        val itemCount = playlist.sequences.sumOf { it.children?.size ?: 0 }
        val setlists = store.setlistsForPlaylist(playlistId)

        fun playNow(shuffle: Boolean, smart: Boolean = false) {
            // Literal resolved order (or shuffled), upserts the reserved Now
            // Playing setlist, stamps lastPlayedAt, opens NP autostarting (§5.4).
            val set = store.playNowPlaylist(playlistId, shuffle = shuffle, shuffleMode = if (smart) com.levi.pocketdj.playback.shuffle.ShuffleMode.SMART else null)
            if (set == null) {
                scope.launch { snackbar.showSnackbar("Catalog isn't ready yet") }
                return
            }
            onOpenSetlist(NOW_PLAYING_SETLIST_ID, true)
        }

        val burnController = rememberCollectionBurnController(playlistId)

        val rowSelection = remember { graph.collectionsGraph.rowSelection }
        val selScope = "playlist:$playlistId"
        // Chapters are keyed by NODE id (the same song may appear in several chapters); the
        // payload translates node ids -> song ids in display order.
        fun songNodes() = CollectionSortFilter.selectableSongNodes(playlist.sequences, resolvedChapters, defaultOrder, catalog)
        SelectionScope(
            selection = rowSelection,
            scope = selScope,
            onPaste = { t -> acceptSongsInto(store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.PLAYLIST, playlistId), t) },
            pruneKey = listOf(playlist.sequences, resolvedChapters),
            allIds = { songNodes().map { it.nodeId } },
            payload = {
                com.levi.pocketdj.ui.selection.playlistSelectionPayload(
                    nodes = songNodes().map { it.nodeId to it.songId },
                    selection = rowSelection,
                    songsById = catalog?.songsById.orEmpty(),
                    isStudioId = PlayResolver::isStudioId,
                )
            },
        )

        Column(
            Modifier
                .fillMaxSize()
                .songDropTarget(highlight = DropHighlight.LIST) { t -> acceptSongsInto(store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.PLAYLIST, playlistId), t) },
        ) {
        SelectionBar(rowSelection, selScope, store)
        LazyColumn(modifier = Modifier.weight(1f).fillMaxWidth()) {
            item(key = "burn-bar") {
                CollectionBurnBar(burnController, songIds = { store.songIdsForPlaylist(playlistId) }, noun = "playlist")
            }
            item(key = "actions") {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                ) {
                    Text(
                        playlist.name,
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.weight(1f),
                    )
                    Button(onClick = { playNow(false) }, enabled = itemCount > 0) {
                        Icon(Icons.Filled.PlayArrow, contentDescription = null)
                        Spacer(Modifier.width(4.dp))
                        Text("Play")
                    }
                    Spacer(Modifier.width(8.dp))
                    OutlinedButton(onClick = { playNow(true) }, enabled = itemCount > 0) {
                        Icon(Icons.Filled.Shuffle, contentDescription = null, modifier = Modifier.size(18.dp))
                    }
                    Spacer(Modifier.width(8.dp))
                    OutlinedButton(
                        onClick = { playNow(true, smart = true) },
                        enabled = itemCount > 0,
                        modifier = Modifier.testTag("playlist-smartshuffle"),
                    ) {
                        Icon(Icons.Filled.AutoAwesome, contentDescription = "Smart Shuffle", modifier = Modifier.size(18.dp))
                    }
                    Spacer(Modifier.width(8.dp))
                    // Black artists only, beside Smart Shuffle. Same store write as the overflow menu switch.
                    IconToggleButton(
                        checked = playlist.blackOnly == true,
                        onCheckedChange = { store.setBlackOnlyForPlaylist(it, playlistId) },
                        modifier = Modifier.testTag("playlist-black-only-button"),
                    ) {
                        Icon(
                            if (playlist.blackOnly == true) Icons.Filled.Person else Icons.Outlined.Person,
                            contentDescription = "Black artists only",
                            modifier = Modifier.size(18.dp),
                        )
                    }
                    OverflowMenu { dismiss ->
                        com.levi.pocketdj.shell.PinToHomeMenuItem(com.levi.pocketdj.shell.PlayKind.Playlist, playlistId, playlist.name, dismiss)
                        DropdownMenuItem(
                            text = { Text("Paste songs") },
                            enabled = clipboardHasSongs(context),
                            onClick = { dismiss(); pasteSongsInto(context, store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.PLAYLIST, playlistId)) },
                        )
                        CollectionSortFilterMenuItems(
                            sortState, dismiss,
                            onSort = { showSort = true },
                            onFilter = { showFilter = true },
                        )
                        BlackOnlyMenuItems(
                            prefix = "playlist",
                            on = playlist.blackOnly == true,
                            credits = blackCredits,
                            unresearched = unresearched,
                            dismiss = dismiss,
                            onToggle = { store.setBlackOnlyForPlaylist(it, playlistId) },
                            onResearch = { names ->
                                scope.launch {
                                    val msg = runCatching { graph.ripServerClient.descentResearch(names) }
                                        .fold({ descentResearchMessage(it.queued) }, { "Research failed: ${it.message}" })
                                    snackbar.showSnackbar(msg)
                                }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Make set list") },
                            enabled = itemCount > 0,
                            onClick = {
                                dismiss()
                                // Realize → frozen take, open WITHOUT autoplay (§11.2).
                                store.realize(playlistId)?.let { onOpenSetlist(it.id, false) }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Add chapter") },
                            onClick = { dismiss(); addChapterOpen = true },
                        )
                        DropdownMenuItem(
                            text = { Text("Rename…") },
                            onClick = { dismiss(); renameOpen = true },
                        )
                        DropdownMenuItem(
                            text = { Text("Convert to pocket") },
                            onClick = {
                                dismiss()
                                store.convertPlaylistToPocket(playlistId)?.let { onOpenPocket(it.id) }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Remove duplicates") },
                            onClick = { dismiss(); dedupeResult = store.removeDuplicatesInPlaylist(playlistId) },
                        )
                        playlist?.let { pl ->
                            SourceSyncMenuItems(
                                dismiss = dismiss,
                                hasSource = pl.hasSource,
                                syncEnabled = pl.syncsWithSource,
                                direction = pl.amSyncDir,
                                onToggle = { store.setPlaylistSourceSyncEnabled(it, playlistId) },
                                onSyncNow = {
                                    syncMessage = if (store.syncPlaylistFromSourceNow(playlistId)) {
                                        "Playlist updated from its source."
                                    } else {
                                        "Already in sync (or the source isn't available)."
                                    }
                                },
                                onDirection = { store.setAMSyncDirectionForPlaylist(it, playlistId) },
                                onLink = null,
                                prefix = "playlist",
                                linkedName = store.sourcePlaylistForPlaylist(playlistId)?.playlist?.name,
                                appleMusicOn = appleMusicOn,
                            )
                        }
                        DropdownMenuItem(
                            text = { Text("Export…") },
                            onClick = { dismiss(); exporter.export(com.levi.pocketdj.screens.collections.CollectionExportRequests.playlistZip(store, playlistId, playlist?.name ?: "Playlist")) },
                        )
                        DropdownMenuItem(
                            text = { Text("Export CSV") },
                            onClick = { dismiss(); exporter.export(com.levi.pocketdj.screens.collections.CollectionExportRequests.playlistCsv(store, playlistId, playlist?.name ?: "Playlist")) },
                        )
                        DropdownMenuItem(
                            text = { Text("Delete playlist") },
                            onClick = { dismiss(); deleteOpen = true },
                        )
                    }
                }
                // Stats row (§5.1).
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp),
                ) {
                    Icon(
                        Icons.AutoMirrored.Filled.QueueMusic,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.size(16.dp),
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        stats.summary,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                HorizontalDivider(Modifier.padding(top = 8.dp))
            }

            // One section per chapter (§5.1–§5.3).
            playlist.sequences.forEachIndexed { seqIndex, chapter ->
                item(key = "ch-${chapter.nodeId}") {
                    SectionHeader(
                        chapter.name ?: "Chapter",
                        trailing = store.statsForChapter(chapter).summary,
                    )
                }
                val stored = chapter.children.orEmpty()
                // Default order: stored children. Otherwise the resolved display order (empty until it lands).
                val children = if (defaultOrder) stored else resolvedChapters?.get(chapter.nodeId).orEmpty()
                if (!defaultOrder && resolvedChapters == null && stored.isNotEmpty()) {
                    item(key = "ch-resolving-${chapter.nodeId}") { SectionCaption("Sorting…") }
                } else if (!defaultOrder && children.isEmpty() && stored.isNotEmpty()) {
                    item(key = "ch-nomatch-${chapter.nodeId}") { SectionCaption("No songs match the filter.") }
                }
                if (stored.isEmpty()) {
                    item(key = "ch-empty-${chapter.nodeId}") {
                        SectionCaption("Empty chapter — add items from a song/album ▸ Add to…")
                    }
                }
                children.forEachIndexed { index, node ->
                    item(key = "nd-${node.nodeId}") {
                        NodeRow(
                            node = node,
                            catalog = catalog,
                            selection = rowSelection,
                            selectionScope = selScope,
                            pocketName = { store.pocket(it)?.name },
                            manifestHit = node.songId?.let { manifest.containsKey(it) } ?: false,
                            rowNote = rememberRowNote(node.songId, node.songId?.let { manifest.containsKey(it) } ?: false),
                            onTapSong = { detailSongId = it },
                            onTapStudio = { id ->
                                if (store.playNow(listOf(id), name = playlist.name, sourceToken = PlayContext.SOURCE_PLAYLIST, repeats = mapOf(id to (node.repeatCount ?: 1)), originId = playlistId) != null) onOpenSetlist(NOW_PLAYING_SETLIST_ID, true)
                                else scope.launch { snackbar.showSnackbar("Catalog isn't ready yet") }
                            },
                            cleanOnly = playlist.cleanOnly,
                            blackOnly = playlist.blackOnly,
                            blackCredits = blackCredits,
                            onOpenAlbum = onOpenAlbum,
                            onOpenPocket = onOpenPocket,
                            menu = { dismiss ->
                                // Reorder / remove only make sense on the stored order.
                                if (defaultOrder) {
                                DropdownMenuItem(
                                    text = { Text("Move up") },
                                    enabled = index > 0,
                                    onClick = { dismiss(); store.moveNodeUp(node.nodeId, playlistId) },
                                )
                                DropdownMenuItem(
                                    text = { Text("Move down") },
                                    enabled = index < children.lastIndex,
                                    onClick = { dismiss(); store.moveNodeDown(node.nodeId, playlistId) },
                                )
                                }
                                // COL-8: manual escape hatch for a stale source snapshot (iOS ForceSyncMenu).
                                val forceSongId = node.songId
                                if (appleMusicOn && node.kind == PlaylistNode.Kind.SONG && forceSongId != null &&
                                    !com.levi.pocketdj.data.rips.PlayResolver.isStudioId(forceSongId)
                                ) {
                                    DropdownMenuItem(
                                        text = { Text("Force Apple Music sync") },
                                        onClick = {
                                            dismiss()
                                            val wb = graph.collectionsGraph.writeBack
                                            val attempt = store.forceWriteBackSong(
                                                forceSongId, com.levi.pocketdj.data.collections.AddTarget.Kind.PLAYLIST, playlistId,
                                            )
                                            if (attempt == com.levi.pocketdj.data.collections.CollectionsStore.WriteBackAttempt.QUEUED ||
                                                attempt == com.levi.pocketdj.data.collections.CollectionsStore.WriteBackAttempt.DEDUPED
                                            ) wb.runSoon()
                                            forceScope.launch {
                                                snackbar.showSnackbar(
                                                    com.levi.pocketdj.data.applemusic.ForceSyncMessages.line(
                                                        attempt, wb.canWriteBack, wb.isUnsyncable(forceSongId),
                                                    ),
                                                )
                                            }
                                        },
                                    )
                                }
                                if (defaultOrder) {
                                DropdownMenuItem(
                                    text = { Text("Remove") },
                                    onClick = { dismiss(); store.removeNode(node.nodeId, playlistId) },
                                )
                                }
                            },
                        )
                    }
                }
                item(key = "ch-actions-${chapter.nodeId}") {
                    Row(modifier = Modifier.padding(horizontal = 8.dp)) {
                        TextButton(onClick = { noteChapterId = chapter.nodeId }) { Text("Add note") }
                        TextButton(onClick = { renameChapter = chapter }) { Text("Rename chapter") }
                        // The last chapter can't be deleted (§5.3).
                        if (playlist.sequences.size > 1) {
                            TextButton(
                                onClick = { store.removeSequence(chapter.nodeId, playlistId) },
                            ) { Text("Delete chapter", color = MaterialTheme.colorScheme.error) }
                        }
                    }
                    if (seqIndex < playlist.sequences.lastIndex) HorizontalDivider()
                }
            }

            // "Set lists" — hidden when none; NP setlist never listed (§5.1).
            if (setlists.isNotEmpty()) {
                item(key = "hdr-setlists") { SectionHeader("Set lists") }
                setlists.forEach { sl ->
                    item(key = "sl-${sl.id}") {
                        val trackCount = sl.tracks.count { it.isText != true }
                        CollectionRow(
                            icon = Icons.Filled.GraphicEq,
                            iconTint = MaterialTheme.colorScheme.tertiary,
                            name = sl.name ?: "Set list",
                            subtitle = "${plural(trackCount, "track")} · ${Fmt.duration(sl.totalMs)}" +
                                " · ${dateLabel(sl.generatedAt)}",
                            onClick = { onOpenSetlist(sl.id, false) },
                            trailing = {
                                OverflowMenu { dismiss ->
                                    DropdownMenuItem(
                                        text = { Text("Rename") },
                                        onClick = { dismiss(); renameSetlist = sl.id to sl.name },
                                    )
                                    DropdownMenuItem(
                                        text = { Text("Delete") },
                                        onClick = { dismiss(); deleteSetlistId = sl.id },
                                    )
                                }
                            },
                        )
                    }
                }
            }
        }
        }

        SnackbarHost(hostState = snackbar, modifier = Modifier.align(Alignment.BottomCenter))
    }

    // ---- dialogs -----------------------------------------------------------

    CollectionSortFilterSheets(
        state = sortState,
        catalog = catalog,
        songIds = playlist?.sequences.orEmpty().flatMap { ch ->
            ch.children.orEmpty().filter { it.kind == PlaylistNode.Kind.SONG }.mapNotNull { it.songId }
        },
        showSort = showSort,
        showFilter = showFilter,
        onDismissSort = { showSort = false },
        onDismissFilter = { showFilter = false },
    )

    detailSongId?.let { songId ->
        SongDetailSheet(
            songId = songId,
            onDismiss = { detailSongId = null },
            snackbar = snackbar,
            onOpenAlbum = onOpenAlbum,
        )
    }

    if (renameOpen) {
        NameDialog(
            title = "Rename playlist",
            confirmLabel = "Rename",
            initial = playlist?.name.orEmpty(),
            onDismiss = { renameOpen = false },
            onConfirm = { store.renamePlaylist(playlistId, it) },
        )
    }

    if (addChapterOpen) {
        NameDialog(
            title = "Add chapter",
            confirmLabel = "Add",
            onDismiss = { addChapterOpen = false },
            onConfirm = { store.addSequence(it, playlistId) },
        )
    }

    noteChapterId?.let { chapterId ->
        NameDialog(
            title = "Add note",
            confirmLabel = "Add",
            placeholder = "Note",
            onDismiss = { noteChapterId = null },
            onConfirm = { store.addTextToPlaylist(it, playlistId, chapterId) },
        )
    }

    renameChapter?.let { chapter ->
        NameDialog(
            title = "Rename chapter",
            confirmLabel = "Rename",
            initial = chapter.name.orEmpty(),
            onDismiss = { renameChapter = null },
            onConfirm = { store.renameSequence(chapter.nodeId, it, playlistId) },
        )
    }

    renameSetlist?.let { (id, current) ->
        NameDialog(
            title = "Rename set list",
            confirmLabel = "Rename",
            initial = current.orEmpty(),
            onDismiss = { renameSetlist = null },
            onConfirm = { store.renameSetlist(id, it) },
        )
    }

    deleteSetlistId?.let { id ->
        ConfirmDialog(
            title = "Delete this set list?",
            text = "This can't be undone.",
            confirmLabel = "Delete",
            onDismiss = { deleteSetlistId = null },
            onConfirm = { store.deleteSetlist(id) },
        )
    }

    RemoveDuplicatesResultAlert(dedupeResult) { dedupeResult = null }
    SourceSyncMessageAlert(syncMessage) { syncMessage = null }
    if (deleteOpen) {
        ConfirmDialog(
            title = "Delete this playlist?",
            text = "This also deletes its set lists. This can't be undone.",
            confirmLabel = "Delete",
            onDismiss = { deleteOpen = false },
            onConfirm = {
                store.deletePlaylist(playlistId)
                onDeleted()
            },
        )
    }
}

/** One template node row (§5.2) with the shared per-row actions menu. */
@Composable
private fun NodeRow(
    node: PlaylistNode,
    catalog: com.levi.pocketdj.data.catalog.MergedCatalog?,
    selection: com.levi.pocketdj.ui.selection.RowSelection,
    selectionScope: String,
    pocketName: (String) -> String?,
    manifestHit: Boolean,
    rowNote: String? = null,
    onTapSong: (String) -> Unit,
    onTapStudio: ((String) -> Unit)? = null,
    cleanOnly: Boolean? = null,
    blackOnly: Boolean? = null,
    blackCredits: com.levi.pocketdj.data.edition.BlackArtistCredits = com.levi.pocketdj.data.edition.BlackArtistCredits.NOT_LOADED,
    onOpenAlbum: (String) -> Unit,
    onOpenPocket: (String) -> Unit,
    menu: @Composable androidx.compose.foundation.layout.ColumnScope.(dismiss: () -> Unit) -> Unit,
) {
    when (node.kind) {
        PlaylistNode.Kind.SONG -> {
            val songId = node.songId
            val song = songId?.let { catalog?.songsById?.get(it) }
            val studio = rememberStudioInfo(songId)
            if (studio != null) {
                StudioItemRow(
                    info = studio,
                    artist = rememberStudioArtist(),
                    onClick = onTapStudio?.let { f -> { f(songId!!) } },
                    badges = {
                        node.repeatCount?.takeIf { it > 1 }?.let {
                            Spacer(Modifier.width(6.dp))
                            CapsuleBadge("×$it")
                        }
                    },
                    trailing = { OverflowMenu(content = menu) },
                )
            } else if (song == null || (songId != null && PlayResolver.isStudioId(songId))) {
                // Unresolvable + Studio ids degrade honestly (§5.2).
                Row(verticalAlignment = Alignment.CenterVertically) {
                    MissingItemRow(modifier = Modifier.weight(1f))
                    OverflowMenu(content = menu)
                }
            } else {
                Column {
                CollectionTrackRow(
                    title = song.name,
                    subtitle = if (rowNote != null) "${song.artist} · $rowNote" else song.artist,
                    album = song.albumId?.let { catalog?.albumsById?.get(it) },
                    bpm = song.bpm,
                    camelot = song.camelot,
                    lengthMs = song.length,
                    dimmed = !manifestHit || com.levi.pocketdj.data.collections.isCleanOnlyDimmed(cleanOnly, song) ||
                        com.levi.pocketdj.data.collections.isBlackOnlyDimmed(blackOnly, song, blackCredits),
                    modifier = Modifier.selectableRow(selection, node.nodeId, selectionScope, { onTapSong(song.id) }, rowSongId = song.id),
                    favoriteSongId = song.id, favoriteAppleMusicId = song.appleMusicId,
                    badges = {
                        node.repeatCount?.takeIf { it > 1 }?.let {
                            Spacer(Modifier.width(6.dp))
                            CapsuleBadge("×$it")
                        }
                    },
                    trailing = { OverflowMenu(content = menu) },
                )
                    com.levi.pocketdj.screens.browse.InlinePlayerSlot(song, song.albumId?.let { catalog?.albumsById?.get(it) })
                }
            }
        }

        PlaylistNode.Kind.ALBUM -> {
            val album = node.albumId?.let { catalog?.albumsById?.get(it) }
            CollectionRow(
                icon = Icons.Filled.Album,
                iconTint = MaterialTheme.colorScheme.secondary,
                name = album?.name ?: "(missing album)",
                subtitle = album?.artist,
                onClick = { node.albumId?.let(onOpenAlbum) },
                trailing = { OverflowMenu(content = menu) },
            )
        }

        PlaylistNode.Kind.POCKET -> {
            CollectionRow(
                icon = Icons.Filled.Layers,
                iconTint = MaterialTheme.colorScheme.primary,
                // Pocket names come from the collections doc, not the catalog.
                name = node.pocketId?.let(pocketName) ?: "(missing pocket)",
                subtitle = "Pocket",
                onClick = { node.pocketId?.let(onOpenPocket) },
                trailing = { OverflowMenu(content = menu) },
            )
        }

        PlaylistNode.Kind.TEXT -> {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    "“${node.text.orEmpty()}”",
                    style = MaterialTheme.typography.bodyMedium,
                    fontStyle = FontStyle.Italic,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier
                        .weight(1f)
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                )
                OverflowMenu(content = menu)
            }
        }

        PlaylistNode.Kind.SEQUENCE -> {
            // Display-only indented sub-chapter label (§5.2).
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    node.name ?: "Sub-chapter",
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier
                        .weight(1f)
                        .padding(start = 32.dp, top = 6.dp, bottom = 6.dp),
                )
                OverflowMenu(content = menu)
            }
        }
    }
}
