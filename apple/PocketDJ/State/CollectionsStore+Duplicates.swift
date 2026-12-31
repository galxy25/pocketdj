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

    /// The live copy as a version. Readable is false when a newer build wrote it in a shape this build would lose.
    func libraryVersion(kind: CollectionImportKind, id: String) -> CollectionVersion? {
        switch kind {
        case .playlist:
            guard let p = playlist(id) else { return nil }
            return CollectionVersion(id: Self.libraryVersionId, origin: .library, collectionId: id,
                                     content: VersionContent(playlist: p), changedAt: p.updatedAt,
                                     readable: isReadable(p))
        case .pocket:
            guard let k = pocket(id) else { return nil }
            let children = k.childPocketIds.compactMap { pocket($0) }
            return CollectionVersion(id: Self.libraryVersionId, origin: .library, collectionId: id,
                                     content: VersionContent(pocket: k, pockets: children), changedAt: k.updatedAt,
                                     readable: isReadable(k))
        }
    }

    /// Merges, keeps or keeps both, in one save. Refuses (nothing written) when the library copy moved on since the
    /// group was built, or when a newer build wrote it.
    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) -> DuplicateOutcome {
        guard Self.versionActionsEnabled else { return .disabled }
        guard let parsed = group.importedFile, let survivorId = group.survivorId,
              let stored = group.versions.first(where: { $0.origin == .library }),
              let file = group.versions.first(where: { $0.origin == .importedFile }),
              let current = libraryVersion(kind: group.kind, id: survivorId) else { return .changed }
        guard current.contentKey == stored.contentKey else { return .changed }
        guard current.readable else { return .notReadable }

        let now = Date().timeIntervalSince1970 * 1000
        let libraryContent = current.content
        let fileContent = file.content
        let name = libraryContent.playlist?.name ?? libraryContent.pocket?.name ?? ""
        let ref = CollectionRef(id: survivorId, kind: group.kind, name: name)

        switch action {
        case .merge(let baseVersion, let putBack):
            let fromFile = baseVersion == Self.fileVersionId
            let result = VersionMerge.merge(
                base: fromFile ? fileContent : libraryContent,
                others: [fromFile ? libraryContent : fileContent],
                removedKeys: removedMemberKeys(kind: group.kind, id: survivorId),
                facts: factsLookup(items: parsed.items),
                options: VersionMerge.Options(putBackRemoved: putBack))
            let undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "merged", at: now)
            let removed = replaceContents(kind: group.kind, id: survivorId, with: result.content, at: now)
            materializePortableItems(parsed.items)
            save()
            return .done(ref, added: result.added, removed: removed, leftOut: result.leftOutAsRemoved,
                         sameRecording: result.sameRecording, settingsKept: result.settingsKept,
                         undo: undo)

        case .keep(let version):
            if version == Self.fileVersionId {
                let undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "replaced", at: now)
                let removed = replaceContents(kind: group.kind, id: survivorId, with: fileContent, at: now)
                materializePortableItems(parsed.items)
                save()
                return .done(ref, added: 0, removed: removed, leftOut: [], sameRecording: [], settingsKept: [], undo: undo)
            }
            let undo = storeVersion(kind: group.kind, id: survivorId, content: fileContent, resolution: "kept", at: now)
            save()
            return .done(ref, added: 0, removed: 0, leftOut: [], sameRecording: [], settingsKept: [], undo: undo)

        case .keepAll:
            // The id is known before anything is staged, so a refusal here writes nothing.
            guard let newId = parsed.playlist?.id ?? parsed.pocket?.id else { return .changed }
            stageImport(parsed)
            addDistinct(kind: group.kind, a: survivorId, b: newId, at: now)
            save()
            let newRef = CollectionRef(id: newId, kind: group.kind, name: parsed.name)
            return .done(newRef, added: parsed.songIds.count, removed: 0, leftOut: [], sameRecording: [],
                         settingsKept: [], undo: nil)
        }
    }

    /// Brings a stored version back: its contents replace the collection's, with the same member records as a merge.
    /// Returns false when the entry is gone or the collection is gone. The entry stays, as the record of what it was.
    @discardableResult
    func undoVersion(_ key: String) -> Bool {
        guard Self.versionActionsEnabled else { return false }
        guard let entry = syncConflicts.first(where: { CollectionsSyncMerge.conflictKey($0) == key }),
              let o = entry.objectValue, o["reason"]?.stringValue == "version",
              let kindName = o["kind"]?.stringValue, let id = o["id"]?.stringValue,
              let payload = o["payload"] else { return false }
        let kind: CollectionImportKind = kindName == "pockets" ? .pocket : .playlist
        let decoder = JSONDecoder()
        var content = VersionContent()
        switch kind {
        case .playlist:
            guard let p = try? decoder.decode(Playlist.self, from: payload.canonicalData) else { return false }
            content.playlist = p
        case .pocket:
            guard let k = try? decoder.decode(Pocket.self, from: payload.canonicalData) else { return false }
            content.pocket = k
        }
        if let extras = o["pockets"]?.arrayValue {
            content.pockets = extras.compactMap { try? decoder.decode(Pocket.self, from: $0.canonicalData) }
        }
        guard libraryVersion(kind: kind, id: id) != nil else { return false }
        replaceContents(kind: kind, id: id, with: content, at: Date().timeIntervalSince1970 * 1000)
        save()
        return true
    }

    private func isReadable<T: Encodable>(_ value: T) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let json = try? SyncJSON.parse(data) else { return false }
        return !CollectionsSyncMerge.typedRoundTripLoses(json)
    }

    /// Judge facts for a song id: the live catalog first, then the file's own songs. A file song has no explicit flag,
    /// so it counts as clean; a clean and an explicit song are then kept apart, which is the safe side.
    private func factsLookup(items: PortableItems.Payload) -> (String) -> SongFacts? {
        var fromFile: [String: PortableItems.Song] = [:]
        for song in items.songs { fromFile[song.id] = song }
        return { id in
            if let song = self.app?.songsById[id] {
                return SongFacts(identity: SongDuplicateJudge.Identity(name: song.name, artist: song.artist,
                                                                       album: nil, appleMusicId: song.appleMusicId),
                                 explicit: song.explicit ?? false)
            }
            if let song = fromFile[id] {
                return SongFacts(identity: SongDuplicateJudge.Identity(name: song.name, artist: song.artist,
                                                                       album: nil, appleMusicId: song.appleMusicId),
                                 explicit: false)
            }
            return nil
        }
    }
}
