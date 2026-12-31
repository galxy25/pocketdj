import Foundation

/// What the person chose for a duplicate group. Import groups only in this step.
enum DuplicateAction: Equatable, Sendable {
    /// Merge unique, exactly, starting from `baseVersion` ("library" or "file").
    case merge(baseVersion: String, putBackRemoved: Bool)
    /// Keep one version as shown ("library" or "file"). The other is stored, so it can be brought back.
    case keep(version: String)
    /// Keep both: the file becomes a new copy and the two are recorded as distinct.
    case keepAll
}

enum DuplicateOutcome: Equatable {
    case done(CollectionRef, added: Int, removed: Int, leftOut: [String], sameRecording: [SameRecording],
              settingsKept: [String], undo: String?)
    /// A version moved on while the screen was open. Nothing was written.
    case changed
    /// The library copy was written by a newer build. Nothing was written.
    case notReadable
    /// Merge, replace and undo are off in this build. Nothing was written.
    case disabled
}

extension CollectionsStore {
    static let libraryVersionId = "library"
    static let fileVersionId = "file"

    /// Merge, replace and undo are not in this build: a review found they can lose data. While false, every write path
    /// that replaces a collection's contents or stores a version refuses and writes nothing. Tests set it true themselves.
    static var versionActionsEnabled = false

    /// The duplicate group for a file that conflicts with a library copy, or nil when the file does not conflict
    /// (no copy, an identical copy, or a native collections file, which has its own merge path).
    func importGroup(data: Data) throws -> DuplicateGroup? {
        if CollectionFileKind.of(data) == .collectionsJSON { return nil }
        let parsed = try CollectionImportParser.parse(data: data)
        let lib = importSnapshot()
        guard case .conflict(let conflict) = CollectionImportPlanner.plan(parsed, in: lib) else { return nil }
        let survivorId = conflict.existing.id
        guard let library = libraryVersion(kind: parsed.kind, id: survivorId) else { return nil }
        let file = CollectionVersion(
            id: Self.fileVersionId, origin: .importedFile, collectionId: nil,
            content: VersionContent(playlist: parsed.playlist, pocket: parsed.pocket, pockets: parsed.pockets, items: parsed.items))
        return DuplicateGroup(id: "import|\(survivorId)|\(file.contentKey)", kind: parsed.kind, reason: .importConflict,
                              survivorId: survivorId, versions: [library, file], importedFile: parsed)
    }

    /// The live copy as a version, with the pockets it references (a playlist's, or a pocket's children).
    /// Readable is false when a newer build wrote it in a shape this build would lose.
    func libraryVersion(kind: CollectionImportKind, id: String) -> CollectionVersion? {
        switch kind {
        case .playlist:
            guard let p = playlist(id) else { return nil }
            let refs = Self.closure(of: Self.pocketIds(in: p.sequences)) { self.pocket($0) }
            return CollectionVersion(id: Self.libraryVersionId, origin: .library, collectionId: id,
                                     content: VersionContent(playlist: p, pockets: refs), changedAt: p.updatedAt,
                                     readable: isReadable(p))
        case .pocket:
            guard let k = pocket(id) else { return nil }
            let children = Self.closure(of: k.childPocketIds) { self.pocket($0) }
            return CollectionVersion(id: Self.libraryVersionId, origin: .library, collectionId: id,
                                     content: VersionContent(pocket: k, pockets: children), changedAt: k.updatedAt,
                                     readable: isReadable(k))
        }
    }

    /// Merges, keeps or keeps both, in one save. Refuses (nothing written) when the library copy moved on since the
    /// group was built, or when a newer build wrote it. The merge itself runs off the main actor on precomputed facts;
    /// the library is checked again after it, so a change made meanwhile refuses too.
    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) async -> DuplicateOutcome {
        guard Self.versionActionsEnabled else { return .disabled }
        guard let parsed = group.importedFile, let survivorId = group.survivorId,
              let stored = group.versions.first(where: { $0.origin == .library }),
              let file = group.versions.first(where: { $0.origin == .importedFile }),
              let current = libraryVersion(kind: group.kind, id: survivorId) else { return .changed }
        guard current.contentKey == stored.contentKey else { return .changed }
        guard current.readable else { return .notReadable }

        let now = Date().timeIntervalSince1970 * 1000
        let libraryContent = current.content
        let name = libraryContent.playlist?.name ?? libraryContent.pocket?.name ?? ""
        let ref = CollectionRef(id: survivorId, kind: group.kind, name: name)
        let removed = removedMemberKeys(kind: group.kind, id: survivorId)

        if case .keepAll = action {
            // The id is known before anything is staged, so a refusal here writes nothing.
            guard let newId = parsed.playlist?.id ?? parsed.pocket?.id else { return .changed }
            if let existing = existingImportCopy(of: parsed) {
                return .done(CollectionRef(id: existing, kind: group.kind, name: parsed.name), added: 0, removed: 0,
                             leftOut: [], sameRecording: [], settingsKept: [], undo: nil)
            }
            stageImport(parsed)
            addDistinct(kind: group.kind, a: survivorId, b: newId, at: now)
            save()
            let newRef = CollectionRef(id: newId, kind: group.kind, name: parsed.name)
            return .done(newRef, added: parsed.songIds.count, removed: 0, leftOut: [], sameRecording: [],
                         settingsKept: [], undo: nil)
        }

        // The file as the library object would hold it, and its pockets matched to the library's.
        let libraryPockets = libraryContent.pockets + (libraryContent.pocket.map { [$0] } ?? [])
        let fileAligned = VersionMerge.alignPockets(file.content, libraryPockets: libraryPockets)
        let (fileShelled, fileKept) = fileOnLibrary(fileAligned, library: libraryContent)
        let pool = libraryPockets + fileAligned.pockets

        switch action {
        case .merge(let baseVersion, let putBack):
            let fromFile = baseVersion == Self.fileVersionId
            let base = fromFile ? fileShelled : libraryContent
            let others = [fromFile ? libraryContent : fileAligned]
            let facts = factsTable(for: [base] + others, items: parsed.items)
            let options = VersionMerge.Options(putBackRemoved: putBack)
            let raw = await Task.detached(priority: .userInitiated) {
                VersionMerge.merge(base: base, others: others, removedKeys: removed,
                                   facts: { facts[$0] }, options: options)
            }.value
            guard let again = libraryVersion(kind: group.kind, id: survivorId),
                  again.contentKey == stored.contentKey else { return .changed }
            let (carried, carriedNames) = VersionMerge.carryLibrarySwitches(raw.content, library: libraryContent)
            let after = withPockets(carried, pool: pool)
            let kept = orderedUnique(fileKept + raw.settingsKept + carriedNames)
            // A merge that changes nothing writes nothing (and so a second run of the same file is a no-op).
            guard after.contentKey != libraryContent.contentKey else {
                return .done(ref, added: 0, removed: 0, leftOut: raw.leftOutAsRemoved, sameRecording: raw.sameRecording,
                             settingsKept: kept, undo: nil)
            }
            let undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "merged", at: now)
            let gone = replaceContents(kind: group.kind, id: survivorId, with: after, at: now)
            materializePortableItems(parsed.items)
            save()
            return .done(ref, added: raw.added, removed: gone, leftOut: raw.leftOutAsRemoved,
                         sameRecording: raw.sameRecording, settingsKept: kept, undo: undo)

        case .keep(let version):
            if version == Self.fileVersionId {
                let after = withPockets(fileShelled, pool: pool)
                guard after.contentKey != libraryContent.contentKey else {
                    return .done(ref, added: 0, removed: 0, leftOut: [], sameRecording: [], settingsKept: fileKept, undo: nil)
                }
                let undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "replaced", at: now)
                let gone = replaceContents(kind: group.kind, id: survivorId, with: after, at: now)
                materializePortableItems(parsed.items)
                save()
                return .done(ref, added: 0, removed: gone, leftOut: [], sameRecording: [], settingsKept: fileKept, undo: undo)
            }
            // The library stays as it is; the file's version is stored so it can be brought back.
            let undo = storeVersion(kind: group.kind, id: survivorId, content: file.content, resolution: "kept", at: now)
            save()
            return .done(ref, added: 0, removed: 0, leftOut: [], sameRecording: [], settingsKept: [], undo: undo)

        case .keepAll:
            return .changed   // handled above; kept for exhaustiveness
        }
    }

    /// Brings a stored version back: its contents replace the collection's, with the same member records as a merge.
    /// The current contents are stored first, so the undo can itself be undone. A child pocket changed after the
    /// entry's `at` is kept as it is now, and its id is returned. Returns nil when nothing was restored (the entry is
    /// gone, the collection is gone, or version actions are off). The entry stays, as the record of what it was.
    @discardableResult
    func undoVersion(_ key: String) -> [String]? {
        guard Self.versionActionsEnabled else { return nil }
        guard let entry = syncConflicts.first(where: { CollectionsSyncMerge.conflictKey($0) == key }),
              let o = entry.objectValue, o["reason"]?.stringValue == "version",
              let kindName = o["kind"]?.stringValue, let id = o["id"]?.stringValue,
              let payload = o["payload"] else { return nil }
        let kind: CollectionImportKind = kindName == "pockets" ? .pocket : .playlist
        let decoder = JSONDecoder()
        var content = VersionContent()
        switch kind {
        case .playlist:
            guard let p = try? decoder.decode(Playlist.self, from: payload.canonicalData) else { return nil }
            content.playlist = p
        case .pocket:
            guard let k = try? decoder.decode(Pocket.self, from: payload.canonicalData) else { return nil }
            content.pocket = k
        }
        if let extras = o["pockets"]?.arrayValue {
            content.pockets = extras.compactMap { try? decoder.decode(Pocket.self, from: $0.canonicalData) }
        }
        guard let current = libraryVersion(kind: kind, id: id) else { return nil }
        let at = o["at"]?.numberValue ?? 0
        let now = Date().timeIntervalSince1970 * 1000

        var kept: [String] = []
        content.pockets = content.pockets.map { (child: Pocket) -> Pocket in
            guard let live = current.content.pockets.first(where: { $0.id == child.id }), live.updatedAt > at else {
                return child
            }
            kept.append(live.id)
            return live
        }
        guard content.contentKey != current.content.contentKey else { return kept }
        storeVersion(kind: kind, id: id, content: current.content, resolution: "replaced", at: now)
        replaceContents(kind: kind, id: id, with: content, at: now)
        save()
        return kept
    }

    // MARK: - Helpers

    private func isReadable<T: Encodable>(_ value: T) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let json = try? SyncJSON.parse(data) else { return false }
        return !CollectionsSyncMerge.typedRoundTripLoses(json)
    }

    /// The file's content on the library's object: the survivor's chapter ids, the library's own fields, and the
    /// switches that are on in either version (names of the ones kept from the library are returned).
    private func fileOnLibrary(_ aligned: VersionContent, library: VersionContent) -> (VersionContent, [String]) {
        var content = aligned
        if let p = aligned.playlist, let lp = library.playlist {
            content.playlist = VersionMerge.adoptIds(p, from: lp)
        }
        let shelled = VersionMerge.onLibraryShell(content, library: library)
        return VersionMerge.carryLibrarySwitches(shelled, library: library)
    }

    /// The content's pockets: every pocket it references, found in `pool` first (the library's, then the file's).
    private func withPockets(_ content: VersionContent, pool: [Pocket]) -> VersionContent {
        var byId: [String: Pocket] = [:]
        for p in pool where byId[p.id] == nil { byId[p.id] = p }
        var out = content
        if let p = content.playlist {
            out.pockets = Self.closure(of: Self.pocketIds(in: p.sequences)) { byId[$0] }
        } else if let k = content.pocket {
            out.pockets = Self.closure(of: k.childPocketIds) { byId[$0] }
        }
        return out
    }

    /// The pockets reachable from `roots` through child references, in first-seen order.
    static func closure(of roots: [String], lookup: (String) -> Pocket?) -> [Pocket] {
        var out: [Pocket] = []
        var seen = Set<String>()
        var queue = roots
        var next = 0
        while next < queue.count {
            let id = queue[next]
            next += 1
            guard seen.insert(id).inserted, let pocket = lookup(id) else { continue }
            out.append(pocket)
            queue.append(contentsOf: pocket.childPocketIds)
        }
        return out
    }

    /// The pocket ids a playlist's nodes point at, in order, at any depth.
    static func pocketIds(in nodes: [PlaylistNode]) -> [String] {
        var out: [String] = []
        for node in nodes {
            if let id = node.pocketId { out.append(id) }
            if let children = node.children { out.append(contentsOf: pocketIds(in: children)) }
        }
        return out
    }

    /// Judge facts for every song the contents name: the live catalog first (its explicit flag as it is, its album
    /// name), then the file's own songs (no explicit flag, so nil: only another unknown matches it).
    private func factsTable(for contents: [VersionContent], items: PortableItems.Payload) -> [String: SongFacts] {
        var fromFile: [String: PortableItems.Song] = [:]
        for song in items.songs where fromFile[song.id] == nil { fromFile[song.id] = song }
        var fileAlbums: [String: String] = [:]
        for album in items.albums where fileAlbums[album.id] == nil { fileAlbums[album.id] = album.name }
        var out: [String: SongFacts] = [:]
        for content in contents {
            for id in VersionMerge.songIds(in: content) where out[id] == nil {
                if let song = app?.songsById[id] {
                    let album = song.albumId.flatMap { app?.albumsById[$0]?.name }
                    out[id] = SongFacts(identity: SongDuplicateJudge.Identity(name: song.name, artist: song.artist,
                                                                              album: album, appleMusicId: song.appleMusicId),
                                        explicit: song.explicit)
                } else if let song = fromFile[id] {
                    let album = song.albumId.flatMap { fileAlbums[$0] }
                    out[id] = SongFacts(identity: SongDuplicateJudge.Identity(name: song.name, artist: song.artist,
                                                                              album: album, appleMusicId: song.appleMusicId),
                                        explicit: nil)
                }
            }
        }
        return out
    }

    /// A live copy that came from this same file (same source id and fingerprint), so a second keep-both adds nothing.
    private func existingImportCopy(of parsed: ParsedCollectionImport) -> String? {
        switch parsed.kind {
        case .playlist:
            return playlists.first { $0.importSourceId == parsed.sourceId && $0.importFingerprint == parsed.fingerprint }?.id
        case .pocket:
            return pockets.first { $0.importSourceId == parsed.sourceId && $0.importFingerprint == parsed.fingerprint }?.id
        }
    }

    private func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}
