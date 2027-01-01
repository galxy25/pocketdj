import Foundation
import CryptoKit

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
    static let copyVersionPrefix = "copy:"

    /// The switch for merge, replace and undo of duplicate collections. While false, every write path that replaces a
    /// collection's contents or stores a version refuses and writes nothing, and the screens are hidden.
    static var versionActionsEnabled = true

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
                                     readable: isReadable(p, isPlaylist: true))
        case .pocket:
            guard let k = pocket(id) else { return nil }
            let children = Self.closure(of: k.childPocketIds) { self.pocket($0) }
            return CollectionVersion(id: Self.libraryVersionId, origin: .library, collectionId: id,
                                     content: VersionContent(pocket: k, pockets: children), changedAt: k.updatedAt,
                                     readable: isReadable(k, isPlaylist: false))
        }
    }

    /// The survivor: the library copy the group names (version id "library" with `collectionId == survivorId`).
    static func isSurvivor(_ version: CollectionVersion, _ survivorId: String) -> Bool {
        version.id == libraryVersionId && version.collectionId == survivorId
    }

    /// A live copy other than the survivor, as a version (id "copy:ID"), for a group of two live copies that share a name.
    func libraryCopyVersion(kind: CollectionImportKind, id: String) -> CollectionVersion? {
        guard let v = libraryVersion(kind: kind, id: id) else { return nil }
        return CollectionVersion(id: Self.copyVersionPrefix + id, origin: .library, collectionId: id,
                                 content: v.content, changedAt: v.changedAt, readable: v.readable)
    }

    static func isLibraryCopy(_ version: CollectionVersion) -> Bool {
        if case .library = version.origin { return true }
        return false
    }

    /// Merges, keeps or keeps both, in one save. Works for an import group (the other version is the file), a stored or
    /// clashing version (the other is the entry in `conflicts`, read again here) and two live copies (the other is the
    /// copy). Every version is chosen by its id: "library" is the survivor, the other version's id is the other. Refuses
    /// (nothing written) when either copy moved on since the group was built, when a newer build wrote the library copy,
    /// or when the action names a version the group does not have.
    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) async -> DuplicateOutcome {
        guard Self.versionActionsEnabled else { return .disabled }
        guard let survivorId = group.survivorId,
              let stored = group.versions.first(where: { Self.isSurvivor($0, survivorId) }),
              let current = libraryVersion(kind: group.kind, id: survivorId) else { return .changed }
        let others = group.versions.filter { $0.id != stored.id }
        guard others.count == 1, let other = others.first else { return .changed }
        let named: String
        switch action {
        case .merge(let base, _): named = base
        case .keep(let version): named = version
        case .keepAll: named = other.id
        }
        guard named == stored.id || named == other.id else { return .changed }
        guard current.contentKey == stored.contentKey else { return .changed }
        guard current.readable else { return .notReadable }
        // The other version as it is now. A file cannot change; a live copy, or a stored or clashing entry, is read again
        // and refused when its content is not the one the group was built from.
        guard let otherContent = currentContent(of: other, kind: group.kind), otherContent.contentKey == other.contentKey
        else { return .changed }

        let now = Date().timeIntervalSince1970 * 1000
        let libraryContent = current.content
        let name = libraryContent.playlist?.name ?? libraryContent.pocket?.name ?? ""
        let ref = CollectionRef(id: survivorId, kind: group.kind, name: name)
        let otherIsLibrary = Self.isLibraryCopy(other)
        // A sync clash (a conflict entry that is not a stored version) does not force its switches on the library copy:
        // the merge is not strictest-setting for it (`strictestSettings: !isClash`, spec §5.8), and it is settled here.
        // A stored version and an import keep the stricter switch (the OR of the two), and a stored version is already settled.
        var settleKey: String?
        if case .conflict(let key) = other.origin, !isStoredVersion(key) { settleKey = key }
        let isClash = settleKey != nil

        if case .keepAll = action {
            if otherIsLibrary, let otherId = other.collectionId {
                addDistinct(kind: group.kind, a: survivorId, b: otherId, at: now)
                save()
                return .done(ref, added: 0, removed: 0, leftOut: [], sameRecording: [], settingsKept: [], undo: nil)
            }
            if let parsed = group.importedFile {
                guard let newId = parsed.playlist?.id ?? parsed.pocket?.id else { return .changed }
                if let existing = existingImportCopy(of: parsed, excluding: survivorId) {
                    return .done(CollectionRef(id: existing, kind: group.kind, name: parsed.name), added: 0, removed: 0,
                                 leftOut: [], sameRecording: [], settingsKept: [], undo: nil)
                }
                stageImport(parsed)
                addDistinct(kind: group.kind, a: survivorId, b: newId, at: now)
                save()
                return .done(CollectionRef(id: newId, kind: group.kind, name: parsed.name), added: parsed.songIds.count,
                             removed: 0, leftOut: [], sameRecording: [], settingsKept: [], undo: nil)
            }
            // A clashing or stored version: the other version becomes a copy with a new id, named "NAME (other version)".
            let copyName = "\(name) (other version)"
            guard let newId = insertCopyRecords(kind: group.kind, content: otherContent, name: copyName, at: now) else {
                return .changed
            }
            materializeIfAny(otherContent.items)
            addDistinct(kind: group.kind, a: survivorId, b: newId, at: now)
            settleIfClash(settleKey, "separate", now)
            save()
            return .done(CollectionRef(id: newId, kind: group.kind, name: copyName), added: 0, removed: 0, leftOut: [],
                         sameRecording: [], settingsKept: [], undo: nil)
        }

        // Songs the library holds now are not removed, whatever an older removal record says.
        let removed = removedMemberKeys(kind: group.kind, id: survivorId)
            .subtracting(Set(VersionMerge.songIds(in: libraryContent).map { "song:" + $0 }))
        // The other version as the library object would hold it, and its pockets matched to the library's. A clashing
        // version keeps its own chapter ids and switches; an import or a live copy is put on the library's object.
        let libraryPockets = libraryContent.pockets + (libraryContent.pocket.map { [$0] } ?? [])
        let otherAligned = VersionMerge.alignPockets(otherContent, libraryPockets: libraryPockets)
        let (otherShelled, otherKept): (VersionContent, [String]) = isClash
            ? (otherAligned, [])
            : fileOnLibrary(otherAligned, library: libraryContent)
        let pool = libraryPockets + otherAligned.pockets

        switch action {
        case .merge(let baseVersion, let putBack):
            let fromOther = baseVersion != Self.libraryVersionId
            let base = fromOther ? otherShelled : libraryContent
            let others = [fromOther ? libraryContent : otherAligned]
            let facts = factsTable(for: [base] + others, items: otherContent.items)
            let options = VersionMerge.Options(putBackRemoved: putBack, strictestSettings: !isClash)
            let raw = await Task.detached(priority: .userInitiated) {
                VersionMerge.merge(base: base, others: others, removedKeys: removed,
                                   facts: { facts[$0] }, options: options)
            }.value
            guard let again = libraryVersion(kind: group.kind, id: survivorId),
                  again.contentKey == stored.contentKey,
                  currentContent(of: other, kind: group.kind)?.contentKey == other.contentKey else { return .changed }
            let (carried, carriedNames): (VersionContent, [String]) = isClash
                ? (raw.content, [])
                : VersionMerge.carryLibrarySwitches(raw.content, library: libraryContent)
            let after = withPockets(carried, pool: pool)
            let kept = orderedUnique(otherKept + raw.settingsKept + carriedNames)
            let changed = after.contentKey != libraryContent.contentKey
            var undo: String?
            var gone = 0
            if changed {
                undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "merged", at: now,
                                    foldPair: otherIsLibrary ? other.collectionId : nil)
                gone = replaceContents(kind: group.kind, id: survivorId, with: after, at: now)
            }
            // A live copy is always folded into the survivor by a merge, even when the survivor's own content did not change.
            var foldKey: String?
            if otherIsLibrary, let otherId = other.collectionId {
                foldKey = foldCopyRecords(kind: group.kind, folded: otherContent, foldedId: otherId, into: survivorId,
                                          resolution: "merged", at: now)
            }
            materializeIfAny(otherContent.items)
            settleIfClash(settleKey, "merged", now)
            save()
            return .done(ref, added: raw.added, removed: gone, leftOut: raw.leftOutAsRemoved,
                         sameRecording: raw.sameRecording, settingsKept: kept, undo: foldKey ?? undo)

        case .keep(let version):
            if version != Self.libraryVersionId {
                // Keep the other version: the library copy is stored, and the other's switches that are on stay on.
                let after = withPockets(otherShelled, pool: pool)
                let changed = after.contentKey != libraryContent.contentKey
                var undo: String?
                var gone = 0
                if changed {
                    undo = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "replaced", at: now,
                                        foldPair: otherIsLibrary ? other.collectionId : nil)
                    gone = replaceContents(kind: group.kind, id: survivorId, with: after, at: now)
                }
                var foldKey: String?
                if otherIsLibrary, let otherId = other.collectionId {
                    foldKey = foldCopyRecords(kind: group.kind, folded: otherContent, foldedId: otherId, into: survivorId,
                                              resolution: "replaced", at: now)
                }
                materializeIfAny(otherContent.items)
                settleIfClash(settleKey, "replaced", now)
                save()
                return .done(ref, added: 0, removed: gone, leftOut: [], sameRecording: [], settingsKept: otherKept,
                             undo: foldKey ?? undo)
            }
            // Keep the library copy. The other version is stored (or folded) so it can be brought back. A switch on in the
            // other and off here is turned on here, and the outcome says so (rule 8), except for a clashing version.
            let (carried, carriedNames): (VersionContent, [String]) = isClash
                ? (libraryContent, [])
                : VersionMerge.carryLibrarySwitches(libraryContent, library: otherAligned)
            // Undo of this decision is the library's own state before its switches changed, never the other version.
            var libraryState: String?
            if !carriedNames.isEmpty {
                libraryState = storeVersion(kind: group.kind, id: survivorId, content: libraryContent, resolution: "kept", at: now,
                                            foldPair: otherIsLibrary ? other.collectionId : nil)
            }
            // Before the fold, as in a merge: written after it, this content would bring back links to the folded copy.
            if !carriedNames.isEmpty {
                _ = replaceContents(kind: group.kind, id: survivorId, with: withPockets(carried, pool: pool), at: now)
            }
            var foldKey: String?
            if otherIsLibrary, let otherId = other.collectionId {
                foldKey = foldCopyRecords(kind: group.kind, folded: otherContent, foldedId: otherId, into: survivorId,
                                          resolution: "kept", at: now)
            } else {
                storeVersion(kind: group.kind, id: survivorId, content: otherContent, resolution: "kept", at: now)
            }
            settleIfClash(settleKey, "kept", now)
            save()
            return .done(ref, added: 0, removed: 0, leftOut: [], sameRecording: [], settingsKept: carriedNames,
                         undo: foldKey ?? libraryState)

        case .keepAll:
            return .changed   // handled above
        }
    }

    /// True when the conflict entry with this key is a stored version (reason "version"), not a sync clash.
    private func isStoredVersion(_ key: String) -> Bool {
        syncConflicts.first(where: { CollectionsSyncMerge.conflictKey($0) == key })?
            .objectValue?["reason"]?.stringValue == "version"
    }

    /// Records the other version's settlement (a clash only): `resolution` as the entry's resolution, at `now`.
    private func settleIfClash(_ key: String?, _ resolution: String, _ now: Double) {
        guard let key = key else { return }
        settle(keys: [key], resolution: resolution, at: now)
    }

    /// The content of the other version as it is now: the file's (fixed), a live copy's (read again), or a stored or
    /// clashing entry's (read again). Nil when the entry is gone, is not a collection of this kind, is not readable,
    /// or is a removal set (not a version of its own).
    private func currentContent(of version: CollectionVersion, kind: CollectionImportKind) -> VersionContent? {
        switch version.origin {
        case .importedFile:
            return version.content
        case .library:
            guard let id = version.collectionId, let live = libraryVersion(kind: kind, id: id), live.readable else { return nil }
            return live.content
        case .conflict(let key):
            guard let entry = syncConflicts.first(where: { CollectionsSyncMerge.conflictKey($0) == key }),
                  let stored = storedContent(entry), stored.kind == kind else { return nil }
            return stored.content
        case .removals:
            return nil
        }
    }

    /// The short undo handle the CLI prints: the first 12 hex characters of SHA-256 over the conflict key (48 bits).
    nonisolated static func undoHandle(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The conflict key that an undo handle names. Throws `.unknown` when no stored version has it, and `.ambiguous` when
    /// more than one does (the handle is short, so a collision is possible in principle).
    func undoKey(forHandle handle: String) throws -> String {
        let matches = Set(syncConflicts.map { CollectionsSyncMerge.conflictKey($0) }
            .filter { Self.undoHandle(for: $0) == handle.lowercased() })
        if matches.isEmpty { throw UndoHandleError.unknown }
        guard matches.count == 1, let only = matches.first else { throw UndoHandleError.ambiguous }
        return only
    }

    /// Brings a stored version back: its contents replace the collection's, with the same member records as a merge.
    /// The current contents are stored first, so the undo can itself be undone. A child pocket changed after the
    /// entry's `at` is kept as it is now (and not overwritten), and its id is returned. A fold entry (one with `from`)
    /// brings the folded copy back and restores the versions stored at the same stamp. Returns nil when nothing was
    /// restored (the entry is gone, the collection is gone, or version actions are off). The entry stays, as the record.
    @discardableResult
    func undoVersion(_ key: String) -> [String]? {
        guard Self.versionActionsEnabled else { return nil }
        guard let entry = syncConflicts.first(where: { CollectionsSyncMerge.conflictKey($0) == key }),
              entry.objectValue?["reason"]?.stringValue == "version",
              let stored = storedContent(entry) else { return nil }
        if entry.objectValue?["from"] != nil {
            return undoFold(entry, stored: stored)
        }
        let kind = stored.kind, id = stored.id, at = stored.at
        var content = stored.content
        guard let current = libraryVersion(kind: kind, id: id) else { return nil }
        let now = Date().timeIntervalSince1970 * 1000

        var kept: [String] = []
        content.pockets = content.pockets.map { (child: Pocket) -> Pocket in
            // Read from the store, not from what is referenced now: a pocket no longer referenced but edited since is kept.
            guard let live = pocket(child.id), live.updatedAt > at else { return child }
            kept.append(live.id)
            return live
        }
        guard content.contentKey != current.content.contentKey else { return kept }
        storeVersion(kind: kind, id: id, content: current.content, resolution: "replaced", at: now)
        replaceContents(kind: kind, id: id, with: content, at: now)
        save()
        return kept
    }

    /// Undo of a fold: the folded copy comes back under its own id (its setlists move back), and every version stored at
    /// the same stamp with no `from` (the survivor's pre-fold content, and any pocket the fold re-pointed) goes back to its
    /// stored content. The current content of each is stored first. Nil when the copy is live already, or cannot be restored.
    private func undoFold(_ entry: SyncJSON, stored: (kind: CollectionImportKind, id: String, content: VersionContent, at: Double)) -> [String]? {
        let setlistIds = entry.objectValue?["setlists"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        guard restoreFoldedCopyRecords(kind: stored.kind, content: stored.content, setlistIds: setlistIds) else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        // Every entry this fold stored (the survivor before the merge, and each playlist or pocket it re-pointed) carries the
        // copy's id as `foldPair` and the fold's stamp. Both must match: the stamp alone also matches an unrelated version,
        // and the marker alone also matches an earlier fold of the same copy. There is one entry per collection, so the
        // order of the list (a sync sorts it) does not matter.
        let folded = entry.objectValue?["from"]?.stringValue
        for sibling in syncConflicts {
            guard let object = sibling.objectValue, object["reason"]?.stringValue == "version", object["from"] == nil,
                  let folded, object["foldPair"]?.stringValue == folded,
                  object["at"]?.numberValue == stored.at, let s = storedContent(sibling),
                  let live = libraryVersion(kind: s.kind, id: s.id), live.content.contentKey != s.content.contentKey
            else { continue }
            storeVersion(kind: s.kind, id: s.id, content: live.content, resolution: "replaced", at: now)
            replaceContents(kind: s.kind, id: s.id, with: s.content, at: now)
        }
        save()
        return []
    }

    /// A stored entry's content: its kind, the collection it belongs to, the contents it holds, and its `at`.
    /// Nil when the payload does not decode (a newer build's shape).
    private func storedContent(_ entry: SyncJSON) -> (kind: CollectionImportKind, id: String, content: VersionContent, at: Double)? {
        guard let o = entry.objectValue, let kindName = o["kind"]?.stringValue, let id = o["id"]?.stringValue,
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
        return (kind, id, content, o["at"]?.numberValue ?? 0)
    }

    private func materializeIfAny(_ items: PortableItems.Payload) {
        if !items.isEmpty { materializePortableItems(items) }
    }

    // MARK: - Helpers

    /// Whether this build keeps everything in the collection: the round-trip check reads a whole collections document, so
    /// the one collection is wrapped in one (with the other list empty).
    private func isReadable<T: Encodable>(_ value: T, isPlaylist: Bool) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let json = try? SyncJSON.parse(data) else { return false }
        let wrapped: SyncJSON = .object([
            "playlists": .array(isPlaylist ? [json] : []),
            "pockets": .array(isPlaylist ? [] : [json]),
        ])
        return !CollectionsSyncMerge.typedRoundTripLoses(wrapped)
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

    /// The content's pockets: every pocket it references. The content's own copy of a pocket wins (a merge's result is
    /// not thrown away for the library's), then the pool (the library's, then the file's). A switch that is on in any copy
    /// of a pocket stays on (rule 8: only ever stricter).
    private func withPockets(_ content: VersionContent, pool: [Pocket]) -> VersionContent {
        func stricter(_ pocket: Pocket) -> Pocket {
            var out = pocket
            for copy in content.pockets + pool where copy.id == pocket.id {
                if copy.cleanOnly == true { out.cleanOnly = true }
                if copy.blackOnly == true { out.blackOnly = true }
            }
            return out
        }
        var byId: [String: Pocket] = [:]
        for p in content.pockets + pool where byId[p.id] == nil { byId[p.id] = p }
        byId = byId.mapValues(stricter)
        var out = content
        if let p = content.playlist {
            out.pockets = Self.closure(of: Self.pocketIds(in: p.sequences)) { byId[$0] }
        } else if let k = content.pocket {
            out.pocket = stricter(k)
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

    /// A live copy other than the survivor that came from this same file (same source id and fingerprint), so a second
    /// keep-both adds nothing. The survivor itself is excluded: a switch-only conflict leaves it with the file's fingerprint.
    private func existingImportCopy(of parsed: ParsedCollectionImport, excluding survivorId: String) -> String? {
        switch parsed.kind {
        case .playlist:
            return playlists.first { $0.id != survivorId && $0.importSourceId == parsed.sourceId
                && $0.importFingerprint == parsed.fingerprint }?.id
        case .pocket:
            return pockets.first { $0.id != survivorId && $0.importSourceId == parsed.sourceId
                && $0.importFingerprint == parsed.fingerprint }?.id
        }
    }

    private func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}

/// A CLI undo handle that names no stored version, or more than one.
enum UndoHandleError: Error, Equatable {
    case unknown, ambiguous
}
