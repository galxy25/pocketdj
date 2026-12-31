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
        if CollectionFileKind.of(data) == .collectionsJSON {
            return try importNativeCollections(data: data)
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

    /// A native collections `.json`: refused when it holds no playlists, pockets or folders (a JSON object
    /// is not enough); merged by id; writes nothing when the merge changes nothing.
    private func importNativeCollections(data: Data) throws -> CollectionImportOutcome {
        let doc: CollectionsDocument
        do { doc = try CollectionsCodec.decode(data) } catch { throw CollectionImportError.notPocketDJFile }
        guard !doc.playlists.isEmpty || !doc.pockets.isEmpty || !doc.folders.isEmpty else {
            throw CollectionImportError.notPocketDJFile
        }
        let beforePlaylists = Set(playlists.map(\.id))
        let beforePockets = Set(pockets.map(\.id))
        try importCollection(data: data)
        let newPlaylists = playlists.filter { !beforePlaylists.contains($0.id) }
        let newPockets = pockets.filter { !beforePockets.contains($0.id) }
        let opened = newPlaylists.first.map { CollectionRef(id: $0.id, kind: .playlist, name: $0.name) }
            ?? newPockets.first.map { CollectionRef(id: $0.id, kind: .pocket, name: $0.name) }
        return .mergedCollectionsFile(playlists: newPlaylists.count, pockets: newPockets.count, opened: opened)
    }

    /// The collections' content as bytes, for "did this merge change anything". `updatedAt` is left out:
    /// a merge stamps it on existing items even when nothing else changed.
    func collectionsContentSignature() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        var out = Data()
        for var p in pockets { p.updatedAt = 0; out += (try? e.encode(p)) ?? Data() }
        for var pl in playlists { pl.updatedAt = 0; out += (try? e.encode(pl)) ?? Data() }
        for f in folders { out += (try? e.encode(f)) ?? Data() }
        return out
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
