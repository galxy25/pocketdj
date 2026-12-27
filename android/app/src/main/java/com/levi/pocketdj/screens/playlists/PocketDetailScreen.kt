package com.levi.pocketdj.screens.playlists

import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.ui.dnd.DropHighlight
import com.levi.pocketdj.ui.dnd.acceptSongsInto
import com.levi.pocketdj.ui.dnd.clipboardHasSongs
import com.levi.pocketdj.ui.dnd.pasteSongsInto
import com.levi.pocketdj.ui.dnd.songDropTarget
import com.levi.pocketdj.data.collections.SongTransfer
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.foundation.clickable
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
import androidx.compose.material.icons.filled.Album
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.filled.AutoAwesome
import androidx.compose.material.icons.filled.Shuffle
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.produceState
import kotlinx.coroutines.launch
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.levi.pocketdj.screens.collections.RemoveDuplicatesResultAlert
import com.levi.pocketdj.data.collections.NOW_PLAYING_SETLIST_ID
import com.levi.pocketdj.data.collections.PocketNote
import com.levi.pocketdj.data.rips.PlayResolver
import com.levi.pocketdj.ui.selection.SelectionBar
import com.levi.pocketdj.ui.selection.SelectionScope
import com.levi.pocketdj.ui.selection.selectableRow
import com.levi.pocketdj.di.AppGraph
import com.levi.pocketdj.screens.browse.SongDetailSheet

/**
 * Pocket detail (specs/playlists-ui.md §6): stats + resolution footer → Nested
 * pockets / Albums / Songs / Notes sections (move up/down + remove per row,
 * tap-to-edit notes) → ▶ Play / Shuffle over the DAG-resolved song order via
 * the reserved Now Playing setlist. Export (zip + CSV) landed in ANS-COL-3; source-sync / rip-burn deferred.
 */
@Composable
fun PocketDetailScreen(
    pocketId: String,
    onOpenPocket: (pocketId: String) -> Unit,
    onOpenAlbum: (albumId: String) -> Unit,
    onOpenSetlist: (setlistId: String, autoplay: Boolean) -> Unit,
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

    val pocket = state.pockets.firstOrNull { it.id == pocketId }
    val unresearched = remember(pocket, blackCredits) {
        if (pocket?.blackOnly == true && blackCredits.loaded) store.unresearchedArtists(pocketId, null) else emptyList()
    }
    val linkable = remember(catalog) {
        com.levi.pocketdj.data.collections.SourceSyncSettings.linkableSources(catalog?.playlists.orEmpty())
    }

    var detailSongId by remember { mutableStateOf<String?>(null) }
    var forceSyncMessage by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(forceSyncMessage) {
        forceSyncMessage?.let { snackbar.showSnackbar(it); forceSyncMessage = null }
    }
    var renameOpen by remember { mutableStateOf(false) }
    var deleteOpen by remember { mutableStateOf(false) }
    var dedupeResult by rememberSaveable { mutableStateOf<Int?>(null) }
    var addNoteOpen by remember { mutableStateOf(false) }
    var linkOpen by remember { mutableStateOf(false) }
    var syncMessage by remember { mutableStateOf<String?>(null) }
    var syncIsLink by remember { mutableStateOf(false) }
    var editNote by remember { mutableStateOf<PocketNote?>(null) }
    // COL-13: per-pocket sort/filter (key pdj.collection.<id>); the stored order is never mutated.
    val sortState = rememberCollectionSortState(pocketId)
    val playCountOf = rememberPlayCountOf()
    var showSort by remember { mutableStateOf(false) }
    var showFilter by remember { mutableStateOf(false) }

    Box(modifier = modifier.fillMaxSize()) {
        if (pocket == null) {
            Text(
                "Pocket gone",
                style = MaterialTheme.typography.bodyLarge,
                modifier = Modifier.align(Alignment.Center),
            )
            SnackbarHost(hostState = snackbar, modifier = Modifier.align(Alignment.BottomCenter))
            return@Box
        }

        val stats = store.statsForPocket(pocketId)
        val sortInputs = sortState.inputs
        val defaultOrder = sortInputs.isDefaultOrder
        val readTime = rememberCollectionReadTime(sortInputs)
        val resolved by produceState<List<String>?>(
            initialValue = null, pocket.songIds, sortInputs, catalog, state.revision, readTime,
        ) {
            value = if (defaultOrder || catalog == null) null else withContext(Dispatchers.Default) {
                CollectionSortFilter.resolvePocketSongs(pocket.songIds, catalog, sortInputs, playCountOf, readTime = readTime)
            }
        }

        fun playNow(shuffle: Boolean, smart: Boolean = false) {
            val set = store.playNowPocket(pocketId, shuffle = shuffle, shuffleMode = if (smart) com.levi.pocketdj.playback.shuffle.ShuffleMode.SMART else null)
            if (set == null) { scope.launch { snackbar.showSnackbar("Catalog isn't ready yet") }; return }
            onOpenSetlist(NOW_PLAYING_SETLIST_ID, true)
        }

        fun playStudioItem(id: String) {
            if (store.playNow(listOf(id), name = pocket.name, sourceToken = PlayContext.SOURCE_POCKET, repeats = pocket.songRepeats.filterKeys { it == id }, originId = pocketId) != null) onOpenSetlist(NOW_PLAYING_SETLIST_ID, true)
            else scope.launch { snackbar.showSnackbar("Catalog isn't ready yet") }
        }

        val burnController = rememberCollectionBurnController(pocketId)

        val rowSelection = remember { graph.collectionsGraph.rowSelection }
        val selScope = "pocket:$pocketId"
        // Selection acts on what is DISPLAYED: the resolved order while a sort/filter is active.
        fun selectableIds() = CollectionSortFilter.selectableSongIds(pocket.songIds, resolved, defaultOrder, catalog)
        SelectionScope(
            selection = rowSelection,
            scope = selScope,
            onPaste = { t -> acceptSongsInto(store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.POCKET, pocketId), t) },
            pruneKey = listOf(pocket.songIds, resolved),
            allIds = { selectableIds() },
            payload = {
                SongTransfer.make(rowSelection.orderedSelection(selectableIds()), catalog?.songsById.orEmpty())
            },
        )

        Column(
            Modifier
                .fillMaxSize()
                .songDropTarget(highlight = DropHighlight.LIST) { t -> acceptSongsInto(store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.POCKET, pocketId), t) },
        ) {
        SelectionBar(rowSelection, selScope, store)
        LazyColumn(modifier = Modifier.weight(1f).fillMaxWidth()) {
            item(key = "burn-bar") {
                CollectionBurnBar(burnController, songIds = { store.songIdsForPocket(pocketId) }, noun = "pocket")
            }
            item(key = "actions") {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                ) {
                    Text(
                        pocket.name,
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.weight(1f),
                    )
                    Button(onClick = { playNow(false) }, enabled = stats.count > 0) {
                        Icon(Icons.Filled.PlayArrow, contentDescription = null)
                        Spacer(Modifier.width(4.dp))
                        Text("Play")
                    }
                    Spacer(Modifier.width(8.dp))
                    OutlinedButton(onClick = { playNow(true) }, enabled = stats.count > 0) {
                        Icon(Icons.Filled.Shuffle, contentDescription = null, modifier = Modifier.size(18.dp))
                    }
                    Spacer(Modifier.width(8.dp))
                    OutlinedButton(
                        onClick = { playNow(true, smart = true) },
                        enabled = stats.count > 0,
                        modifier = Modifier.testTag("pocket-smartshuffle"),
                    ) {
                        Icon(Icons.Filled.AutoAwesome, contentDescription = "Smart Shuffle", modifier = Modifier.size(18.dp))
                    }
                    Spacer(Modifier.width(8.dp))
                    // Black artists only, beside Smart Shuffle. Same store write as the overflow menu switch.
                    IconToggleButton(
                        checked = pocket.blackOnly == true,
                        onCheckedChange = { store.setBlackOnlyForPocket(it, pocketId) },
                        modifier = Modifier.testTag("pocket-black-only-button"),
                    ) {
                        Icon(
                            if (pocket.blackOnly == true) Icons.Filled.Person else Icons.Outlined.Person,
                            contentDescription = "Black artists only",
                            modifier = Modifier.size(18.dp),
                        )
                    }
                    OverflowMenu { dismiss ->
                        com.levi.pocketdj.shell.PinToHomeMenuItem(com.levi.pocketdj.shell.PlayKind.Pocket, pocketId, pocket.name, dismiss)
                        DropdownMenuItem(
                            text = { Text("Paste songs") },
                            enabled = clipboardHasSongs(context),
                            onClick = { dismiss(); pasteSongsInto(context, store, com.levi.pocketdj.data.collections.AddTarget(com.levi.pocketdj.data.collections.AddTarget.Kind.POCKET, pocketId)) },
                        )
                        CollectionSortFilterMenuItems(
                            sortState, dismiss,
                            onSort = { showSort = true },
                            onFilter = { showFilter = true },
                        )
                        BlackOnlyMenuItems(
                            prefix = "pocket",
                            on = pocket.blackOnly == true,
                            credits = blackCredits,
                            unresearched = unresearched,
                            dismiss = dismiss,
                            onToggle = { store.setBlackOnlyForPocket(it, pocketId) },
                            onResearch = { names ->
                                scope.launch {
                                    val msg = runCatching { graph.ripServerClient.descentResearch(names) }
                                        .fold({ descentResearchMessage(it.queued) }, { "Research failed: ${it.message}" })
                                    snackbar.showSnackbar(msg)
                                }
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Add note") },
                            onClick = { dismiss(); addNoteOpen = true },
                        )
                        DropdownMenuItem(
                            text = { Text("Export…") },
                            onClick = { dismiss(); exporter.export(com.levi.pocketdj.screens.collections.CollectionExportRequests.pocketZip(store, pocketId, pocket.name)) },
                        )
                        DropdownMenuItem(
                            text = { Text("Export CSV") },
                            onClick = { dismiss(); exporter.export(com.levi.pocketdj.screens.collections.CollectionExportRequests.pocketCsv(store, pocketId, pocket.name)) },
                        )
                        DropdownMenuItem(
                            text = { Text("Rename…") },
                            onClick = { dismiss(); renameOpen = true },
                        )
                        DropdownMenuItem(
                            text = { Text("Remove duplicates") },
                            onClick = { dismiss(); dedupeResult = store.removeDuplicatesInPocket(pocketId) },
                        )
                        SourceSyncMenuItems(
                            dismiss = dismiss,
                            hasSource = pocket.hasSource,
                            syncEnabled = pocket.syncsWithSource,
                            direction = pocket.amSyncDir,
                            onToggle = { store.setPocketSourceSyncEnabled(it, pocketId) },
                            onSyncNow = {
                                syncIsLink = false
                                syncMessage = if (store.syncPocketFromSourceNow(pocketId)) {
                                    "Pocket updated from its source."
                                } else {
                                    "Already in sync (or the source isn't available)."
                                }
                            },
                            onDirection = { store.setAMSyncDirectionForPocket(it, pocketId) },
                            onLink = if (linkable.isNotEmpty()) ({ linkOpen = true }) else null,
                            prefix = "pocket",
                            linkedName = store.sourcePlaylistForPocket(pocketId)?.playlist?.name,
                            appleMusicOn = appleMusicOn,
                        )
                        DropdownMenuItem(
                            text = { Text("Delete pocket") },
                            onClick = { dismiss(); deleteOpen = true },
                        )
                    }
                }
                // Stats + resolution footer (§6.1).
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp),
                ) {
                    Icon(
                        Icons.Filled.Layers,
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
                SectionCaption(
                    "Total resolved songs (own + album tracks + nested pockets, deduped). " +
                        "Runtime sums known track lengths.",
                )
                HorizontalDivider()
            }

            // Empty pocket (§6.1.6).
            if (pocket.isEmptyPocket) {
                item(key = "empty") {
                    SectionCaption(
                        "Empty. Add songs or albums from their detail view ▸ Add to…, " +
                            "or add a note below.",
                    )
                }
            }

            // 2. Nested pockets — hidden when none (§6.1.2).
            if (pocket.childPocketIds.isNotEmpty()) {
                item(key = "hdr-children") { SectionHeader("Nested pockets") }
                pocket.childPocketIds.forEachIndexed { index, childId ->
                    item(key = "child-$childId") {
                        val child = store.pocket(childId)
                        CollectionRow(
                            icon = Icons.Filled.Layers,
                            iconTint = MaterialTheme.colorScheme.primary,
                            name = child?.name ?: "(missing pocket)",
                            subtitle = child?.let { plural(it.memberCount, "item") },
                            onClick = { onOpenPocket(childId) },
                            trailing = {
                                OverflowMenu { dismiss ->
                                    DropdownMenuItem(
                                        text = { Text("Move up") },
                                        enabled = index > 0,
                                        onClick = {
                                            dismiss()
                                            store.movePocketChildren(pocketId, index, index - 1)
                                        },
                                    )
                                    DropdownMenuItem(
                                        text = { Text("Move down") },
                                        enabled = index < pocket.childPocketIds.lastIndex,
                                        onClick = {
                                            dismiss()
                                            store.movePocketChildren(pocketId, index, index + 1)
                                        },
                                    )
                                    // Removes the NESTING — the child pocket survives.
                                    DropdownMenuItem(
                                        text = { Text("Remove") },
                                        onClick = { dismiss(); store.removeChildPocket(childId, pocketId) },
                                    )
                                }
                            },
                        )
                    }
                }
            }

            // 3. Albums (n) (§6.1.3).
            if (pocket.albumIds.isNotEmpty()) {
                item(key = "hdr-albums") { SectionHeader("Albums (${pocket.albumIds.size})") }
                pocket.albumIds.forEachIndexed { index, albumId ->
                    item(key = "alb-$albumId") {
                        val album = catalog?.albumsById?.get(albumId)
                        CollectionRow(
                            icon = Icons.Filled.Album,
                            iconTint = MaterialTheme.colorScheme.secondary,
                            name = album?.name ?: "(missing album)",
                            subtitle = album?.artist,
                            onClick = { onOpenAlbum(albumId) },
                            trailing = {
                                OverflowMenu { dismiss ->
                                    DropdownMenuItem(
                                        text = { Text("Move up") },
                                        enabled = index > 0,
                                        onClick = {
                                            dismiss()
                                            store.movePocketAlbums(pocketId, index, index - 1)
                                        },
                                    )
                                    DropdownMenuItem(
                                        text = { Text("Move down") },
                                        enabled = index < pocket.albumIds.lastIndex,
                                        onClick = {
                                            dismiss()
                                            store.movePocketAlbums(pocketId, index, index + 1)
                                        },
                                    )
                                    DropdownMenuItem(
                                        text = { Text("Remove") },
                                        onClick = { dismiss(); store.removeAlbumFromPocket(albumId, pocketId) },
                                    )
                                }
                            },
                        )
                    }
                }
            }

            // 4. Songs (n) (§6.1.4) — Studio ids degrade to "(missing song)".
            if (pocket.songIds.isNotEmpty()) {
                item(key = "hdr-songs") { SectionHeader("Songs (${pocket.songIds.size})") }
                // Default order: stored ids (reorderable). Sorted/filtered: the off-main resolved order.
                val shownSongIds: List<String> = if (defaultOrder) pocket.songIds else resolved.orEmpty()
                if (!defaultOrder && resolved == null) {
                    item(key = "songs-resolving") { SectionCaption("Sorting…") }
                } else if (!defaultOrder && shownSongIds.isEmpty()) {
                    item(key = "songs-no-match") { SectionCaption("No songs match the filter.") }
                }
                shownSongIds.forEachIndexed { index, songId ->
                    item(key = "song-$songId") {
                        val song = catalog?.songsById?.get(songId)
                        val menu: @Composable androidx.compose.foundation.layout.ColumnScope.(() -> Unit) -> Unit =
                            { dismiss ->
                                // Reorder / remove only make sense on the stored order.
                                if (defaultOrder) {
                                DropdownMenuItem(
                                    text = { Text("Move up") },
                                    enabled = index > 0,
                                    onClick = {
                                        dismiss()
                                        store.movePocketSongs(pocketId, index, index - 1)
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text("Move down") },
                                    enabled = index < pocket.songIds.lastIndex,
                                    onClick = {
                                        dismiss()
                                        store.movePocketSongs(pocketId, index, index + 1)
                                    },
                                )
                                }
                                // COL-8: manual escape hatch when a song the user KNOWS isn't in the real
                                // Apple Music playlist reads as "already upstream" (stale snapshot).
                                // Shown on every catalog row (like iOS) so an unlinked pocket explains NOT_LINKED.
                                if (appleMusicOn && !PlayResolver.isStudioId(songId)) {
                                    DropdownMenuItem(
                                        text = { Text("Force Apple Music sync") },
                                        onClick = {
                                            dismiss()
                                            val wb = graph.collectionsGraph.writeBack
                                            val attempt = store.forceWriteBackSong(
                                                songId, com.levi.pocketdj.data.collections.AddTarget.Kind.POCKET, pocketId,
                                            )
                                            if (attempt == com.levi.pocketdj.data.collections.CollectionsStore.WriteBackAttempt.QUEUED ||
                                                attempt == com.levi.pocketdj.data.collections.CollectionsStore.WriteBackAttempt.DEDUPED
                                            ) wb.runSoon()
                                            forceSyncMessage = com.levi.pocketdj.data.applemusic.ForceSyncMessages.line(
                                                attempt, wb.canWriteBack, wb.isUnsyncable(songId),
                                            )
                                        },
                                    )
                                }
                                if (defaultOrder) {
                                DropdownMenuItem(
                                    text = { Text("Remove") },
                                    onClick = { dismiss(); store.removeSongFromPocket(songId, pocketId) },
                                )
                                }
                            }
                        val studio = rememberStudioInfo(songId)
                        if (studio != null) {
                            StudioItemRow(
                                info = studio,
                                artist = rememberStudioArtist(),
                                onClick = { playStudioItem(songId) },
                                badges = {
                                    pocket.songRepeats[songId]?.takeIf { it > 1 }?.let {
                                        Spacer(Modifier.width(6.dp))
                                        CapsuleBadge("×$it")
                                    }
                                },
                                trailing = { OverflowMenu(content = menu) },
                            )
                        } else if (song == null || PlayResolver.isStudioId(songId)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                MissingItemRow(modifier = Modifier.weight(1f))
                                OverflowMenu(content = menu)
                            }
                        } else {
                            CollectionTrackRow(
                                title = song.name,
                                subtitle = rememberRowNote(songId, manifest.containsKey(songId))
                                    ?.let { "${song.artist} · $it" } ?: song.artist,
                                album = song.albumId?.let { catalog.albumsById[it] },
                                bpm = song.bpm,
                                camelot = song.camelot,
                                lengthMs = song.length,
                                dimmed = !manifest.containsKey(songId) || com.levi.pocketdj.data.collections.isCleanOnlyDimmed(pocket.cleanOnly, song) ||
                                    com.levi.pocketdj.data.collections.isBlackOnlyDimmed(pocket.blackOnly, song, blackCredits),
                                modifier = Modifier.selectableRow(rowSelection, songId, selScope, { detailSongId = songId }, rowSongId = songId),
                                favoriteSongId = songId, favoriteAppleMusicId = song.appleMusicId,
                                badges = {
                                    pocket.songRepeats[songId]?.takeIf { it > 1 }?.let {
                                        Spacer(Modifier.width(6.dp))
                                        CapsuleBadge("×$it")
                                    }
                                },
                                trailing = { OverflowMenu(content = menu) },
                            )
                        }
                    }
                }
            }

            // 5. Notes (n) — tap opens the edit dialog (§6.1.5).
            if (pocket.notes.isNotEmpty()) {
                item(key = "hdr-notes") { SectionHeader("Notes (${pocket.notes.size})") }
                pocket.notes.forEachIndexed { index, note ->
                    item(key = "note-${note.id}") {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(
                                "“${note.text}”",
                                style = MaterialTheme.typography.bodyMedium,
                                fontStyle = FontStyle.Italic,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier
                                    .weight(1f)
                                    .clickable { editNote = note }
                                    .padding(horizontal = 16.dp, vertical = 8.dp),
                            )
                            OverflowMenu { dismiss ->
                                DropdownMenuItem(
                                    text = { Text("Move up") },
                                    enabled = index > 0,
                                    onClick = {
                                        dismiss()
                                        store.movePocketNotes(pocketId, index, index - 1)
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text("Move down") },
                                    enabled = index < pocket.notes.lastIndex,
                                    onClick = {
                                        dismiss()
                                        store.movePocketNotes(pocketId, index, index + 1)
                                    },
                                )
                                DropdownMenuItem(
                                    text = { Text("Remove") },
                                    onClick = { dismiss(); store.removeNoteFromPocket(note.id, pocketId) },
                                )
                            }
                        }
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
        songIds = pocket?.songIds.orEmpty(),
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
            title = "Rename pocket",
            confirmLabel = "Rename",
            initial = pocket?.name.orEmpty(),
            onDismiss = { renameOpen = false },
            onConfirm = { store.renamePocket(pocketId, it) },
        )
    }

    if (addNoteOpen) {
        NameDialog(
            title = "Add note",
            confirmLabel = "Add",
            placeholder = "Note",
            onDismiss = { addNoteOpen = false },
            onConfirm = { store.addNoteToPocket(it, pocketId) },
        )
    }

    editNote?.let { note ->
        // Edit-note dialog: Save / Remove / Cancel; saving empty removes (§6.1.5).
        NoteEditDialog(
            initial = note.text,
            onDismiss = { editNote = null },
            onSave = { text ->
                if (text.isBlank()) {
                    store.removeNoteFromPocket(note.id, pocketId)
                } else {
                    store.setNoteText(note.id, text.trim(), pocketId)
                }
            },
            onRemove = { store.removeNoteFromPocket(note.id, pocketId) },
        )
    }

    RemoveDuplicatesResultAlert(dedupeResult) { dedupeResult = null }
    SourceSyncMessageAlert(syncMessage, title = if (syncIsLink) "Linked" else "Sync from source") { syncMessage = null }
    if (linkOpen) {
        LinkSourceSheet(
            pocketName = pocket?.name,
            sources = linkable,
            onDismiss = { linkOpen = false },
            onPick = { sp ->
                linkOpen = false
                store.linkPocketToSource(pocketId, sp)
                syncIsLink = true
                syncMessage = "Linked to \u201c${sp.playlist.name}\u201d. Its songs now follow that playlist."
            },
        )
    }
    if (deleteOpen) {
        ConfirmDialog(
            title = "Delete this pocket?",
            text = "Removes the pocket and unnests it from any parent. Its items aren't deleted. " +
                "This can't be undone.",
            confirmLabel = "Delete",
            onDismiss = { deleteOpen = false },
            onConfirm = {
                store.deletePocket(pocketId)
                onDeleted()
            },
        )
    }
}

@Composable
private fun NoteEditDialog(
    initial: String,
    onDismiss: () -> Unit,
    onSave: (String) -> Unit,
    onRemove: () -> Unit,
) {
    var text by remember { mutableStateOf(initial) }
    androidx.compose.material3.AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Edit note") },
        text = {
            androidx.compose.material3.OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            androidx.compose.material3.TextButton(
                onClick = {
                    onDismiss()
                    onSave(text)
                },
            ) { Text("Save") }
        },
        dismissButton = {
            Row {
                androidx.compose.material3.TextButton(
                    onClick = {
                        onDismiss()
                        onRemove()
                    },
                ) { Text("Remove", color = MaterialTheme.colorScheme.error) }
                androidx.compose.material3.TextButton(onClick = onDismiss) { Text("Cancel") }
            }
        },
    )
}
