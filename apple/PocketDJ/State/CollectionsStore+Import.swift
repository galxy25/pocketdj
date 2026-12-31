import Foundation

// ============================================================================
// MARK: - The one import path (app pickers, Open-in, and `pocketdj collections import`)
// ============================================================================
//
// `importCollectionFile` is the only place a playlist or pocket file is written on import. It parses
// (`CollectionImportParser`), decides (`CollectionImportPlanner.plan`), and commits only on `.create`
// (or on a conflict the person chose to keep both). An already-imported file writes NOTHING: no save(),
// so the document's modification time does not move (sync is newest-file-wins).

extension CollectionsStore {

    /// What the planner reads: the store's own collections (the hidden Now Playing set excluded) and the
    /// live catalog. Built per call, so it always reflects the current library.
    func importSnapshot() -> CollectionLibrarySnapshot {
        let songs = app?.songsById ?? [:]
        return CollectionLibrarySnapshot(
            playlists: playlists.filter { $0.id != nowPlayingPlaylistId },
            pockets: pockets,
            catalogContains: { songs[$0] != nil },
            catalogTitle: { songs[$0]?.name })
    }

    /// Import playlist or pocket file bytes. Throws a `CollectionImportError` for a file that cannot be
    /// used; returns the outcome otherwise. A conflict is returned, never written, unless `keepBoth`.
    @discardableResult
    func importCollectionFile(data: Data, keepBoth: Bool = false) throws -> CollectionImportOutcome {
        // A native collections `.json`: id-preserving and idempotent, so it keeps its own merge path.
        if CollectionsStore.detectKind(data: data) == .collectionsJSON {
            let before = (playlists.count, pockets.count)
            do { try importCollection(data: data) } catch { throw CollectionImportError.notPocketDJFile }
            return .mergedCollectionsFile(playlists: playlists.count - before.0, pockets: pockets.count - before.1)
        }

        let parsed = try CollectionImportParser.parse(data: data)
        let lib = importSnapshot()
        let keptBoth: Bool
        switch CollectionImportPlanner.plan(parsed, in: lib) {
        case .alreadyImported(let ref):
            return .alreadyImported(ref)                // nothing written
        case .conflict(let c):
            guard keepBoth else { return .conflict(c) }  // nothing written
            keptBoth = true
        case .create:
            keptBoth = false
        }

        commitImport(parsed)
        let unresolved = CollectionImportPlanner.unresolved(parsed, in: lib)
        return .imported(CollectionImported(
            ref: parsed.ref, songCount: parsed.songIds.count,
            unresolvedCount: unresolved.count,
            unresolved: Array(unresolved.prefix(CollectionImportPlanner.listLimit)),
            keptBoth: keptBoth))
    }

    /// Insert a parsed (already reminted and stamped) import. The only write in the import path.
    private func commitImport(_ parsed: ParsedCollectionImport) {
        switch parsed.kind {
        case .playlist:
            if let pl = parsed.playlist { insertImported(playlist: pl, pockets: parsed.pockets) }
        case .pocket:
            if let root = parsed.pocket { insertImportedPocket(root: root, children: parsed.pockets) }
        }
        materializePortableItems(parsed.items)
    }
}
