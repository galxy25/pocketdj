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
        var keptBesideId: String?
        switch CollectionImportPlanner.plan(parsed, in: lib) {
        case .alreadyImported(let ref):
            return .alreadyImported(ref)                // nothing written
        case .conflict(let c):
            guard keepBoth else { return .conflict(c) }  // nothing written
            keptBoth = true
            keptBesideId = c.existing.id
        case .create:
            keptBoth = false
        }

        // Keep both records the two as distinct on purpose (before the commit, which saves once).
        if let survivor = keptBesideId, Self.versionActionsEnabled, let newId = parsed.playlist?.id ?? parsed.pocket?.id {
            addDistinct(kind: parsed.kind, a: survivor, b: newId, at: Date().timeIntervalSince1970 * 1000)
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
        let beforeSignatures = itemSignatures()
        try importCollection(data: data)
        let newPlaylists = playlists.filter { !beforePlaylists.contains($0.id) }
        let newPockets = pockets.filter { !beforePockets.contains($0.id) }
        let opened = newPlaylists.first.map { CollectionRef(id: $0.id, kind: .playlist, name: $0.name) }
            ?? newPockets.first.map { CollectionRef(id: $0.id, kind: .pocket, name: $0.name) }
        return .mergedCollectionsFile(playlists: newPlaylists.count, pockets: newPockets.count,
                                      updated: updatedCount(since: beforeSignatures), opened: opened)
    }

    /// The outcome of a collections-only merge of a full backup, counted the same way as a native file.
    func mergeBackupCollectionsOutcome(pockets incPockets: [Pocket], playlists incPlaylists: [Playlist],
                                       setlists: [Setlist], folders incFolders: [PlaylistFolder]) -> CollectionImportOutcome {
        let before = itemSignatures()
        let n = mergeBackupCollections(pockets: incPockets, playlists: incPlaylists, setlists: setlists, folders: incFolders)
        return .mergedCollectionsFile(playlists: n.playlists, pockets: n.pockets,
                                      updated: updatedCount(since: before), opened: nil)
    }

    /// Each playlist and pocket's content as bytes, keyed by kind and id. `updatedAt` is left out, as in
    /// `collectionsContentSignature`, because a merge stamps it.
    func itemSignatures() -> [String: Data] {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        var out: [String: Data] = [:]
        for var p in pockets { p.updatedAt = 0; out["pocket:\(p.id)"] = (try? e.encode(p)) ?? Data() }
        for var pl in playlists { pl.updatedAt = 0; out["playlist:\(pl.id)"] = (try? e.encode(pl)) ?? Data() }
        return out
    }

    /// How many items that were already here before (`before`) have different content now.
    func updatedCount(since before: [String: Data]) -> Int {
        let after = itemSignatures()
        return before.filter { key, value in after[key] != nil && after[key] != value }.count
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
