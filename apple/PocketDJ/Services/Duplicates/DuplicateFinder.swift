import Foundation

// ============================================================================
// MARK: - Finds what the Duplicates list shows
// ============================================================================
//
// Spec: docs/design/playlist-duplicates.md §2 (situations C, D, H), §6 and §8. Pure: plain values in, plain values out.
// The screen calls these on a copy of the store's arrays, off the main actor, once per change of the store.
//
// Not found yet: E, F (one playlist imported on two devices, or an original and its returned export) and G (identical
// twins). They need the import source ids and fingerprints, which are read only inside an import. Import conflicts
// (A, B) come from the import flow, not from here.

enum DuplicateFinder {

    /// Open sync clashes (C), removals that have not been settled (D) and same-name copies (H).
    static func groups(playlists: [Playlist], pockets: [Pocket], conflicts: [SyncJSON], nowMs: Double) -> [DuplicateGroup] {
        var out: [DuplicateGroup] = []
        out += clashGroups(playlists: playlists, pockets: pockets, conflicts: conflicts)
        out += removalGroups(playlists: playlists, conflicts: conflicts, nowMs: nowMs)
        out += sameNameGroups(playlists: playlists, pockets: pockets, conflicts: conflicts)
        return out.sorted { $0.id < $1.id }
    }

    /// Stored versions the screen keeps for 180 days: versions a Keep or a Merge stored (`reason == "version"`) and
    /// whole deleted copies (`reason == "delete"`). Expired and unsettled-but-stale entries are left out.
    static func replaced(conflicts: [SyncJSON], nowMs: Double) -> [CollectionVersion] {
        var out: [CollectionVersion] = []
        for entry in conflicts {
            guard let o = entry.objectValue, !CollectionsSyncMerge.isExpired(o, nowMs: nowMs),
                  let id = o["id"]?.stringValue, let kind = o["kind"]?.stringValue,
                  let payload = o["payload"] else { continue }
            let reason = o["reason"]?.stringValue
            guard reason == "version" || reason == "delete" else { continue }
            let key = CollectionsSyncMerge.conflictKey(entry)
            guard let content = versionContent(kind: kind, payload: payload, pockets: o["pockets"]) else { continue }
            let changed = o["resolvedAt"]?.numberValue ?? o["at"]?.numberValue
            out.append(CollectionVersion(id: "stored|" + key, origin: .conflict(key: key), collectionId: id,
                                         content: content, changedAt: changed, readable: readable(payload),
                                         isStored: reason == "version"))
        }
        return out.sorted { $0.id < $1.id }
    }

    /// The survivor of a duplicate group: the oldest copy, then the smallest id. Every device picks the same one.
    static func survivor(_ ids: [(id: String, createdAt: Double)]) -> String? {
        ids.min { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }?.id
    }

    // MARK: Sync clashes (C)

    /// An open clash: the live copy and the losing copy the merge kept aside. A settled clash is not listed.
    private static func clashGroups(playlists: [Playlist], pockets: [Pocket], conflicts: [SyncJSON]) -> [DuplicateGroup] {
        var out: [DuplicateGroup] = []
        for entry in conflicts {
            guard let o = entry.objectValue, o["reason"] == nil, o["resolvedAt"] == nil,
                  let kindName = o["kind"]?.stringValue, let id = o["id"]?.stringValue,
                  let payload = o["payload"] else { continue }
            let kind: CollectionImportKind = kindName == "pockets" ? .pocket : .playlist
            guard let live = libraryVersion(kind: kind, id: id, playlists: playlists, pockets: pockets),
                  let content = versionContent(kind: kindName, payload: payload, pockets: o["pockets"]) else { continue }
            let key = CollectionsSyncMerge.conflictKey(entry)
            let stored = CollectionVersion(id: "stored", origin: .conflict(key: key), collectionId: id,
                                           content: content, changedAt: o["at"]?.numberValue, readable: readable(payload))
            out.append(DuplicateGroup(id: "clash|" + key, kind: kind, reason: .syncClash, survivorId: id,
                                      versions: [live, stored], importedFile: nil))
        }
        return out
    }

    // MARK: Removals (D)

    /// Songs a sync removed from a playlist, one entry each. The version is the current copy with those songs put back
    /// after the member each entry names. Only songs are put back here; a removed note or chapter is not.
    private static func removalGroups(playlists: [Playlist], conflicts: [SyncJSON], nowMs: Double) -> [DuplicateGroup] {
        var byCollection: [String: [[String: SyncJSON]]] = [:]
        for entry in conflicts {
            guard let o = entry.objectValue, o["reason"]?.stringValue == "removal", o["resolvedAt"] == nil,
                  o["kind"]?.stringValue == "playlists", let id = o["id"]?.stringValue,
                  !CollectionsSyncMerge.isExpired(o, nowMs: nowMs) else { continue }
            byCollection[id, default: []].append(o)
        }
        var out: [DuplicateGroup] = []
        for id in byCollection.keys.sorted() {
            guard let live = playlists.first(where: { $0.id == id }) else { continue }
            var restored = live
            var keys: [String] = []
            for o in byCollection[id] ?? [] {
                guard let songId = o["key"]?.stringValue, songId.hasPrefix("sng_") else { continue }
                let after = o["after"]?.stringValue
                if put(songId, after: after, into: &restored) { keys.append(songId) }
            }
            guard !keys.isEmpty, let liveVersion = libraryVersion(kind: .playlist, id: id, playlists: playlists, pockets: []) else { continue }
            let removed = CollectionVersion(id: "removals", origin: .removals(keys: keys), collectionId: id,
                                            content: VersionContent(playlist: restored), readable: readableCodable(restored))
            out.append(DuplicateGroup(id: "removed|" + id, kind: .playlist, reason: .removed, survivorId: id,
                                      versions: [liveVersion, removed], importedFile: nil))
        }
        return out
    }

    /// Puts a song back after the song `after` (or at the top when there is none). Returns false when the song is
    /// already in the playlist, so nothing is added twice.
    private static func put(_ songId: String, after: String?, into playlist: inout Playlist) -> Bool {
        if allSongIds(playlist).contains(songId) { return false }
        let node = PlaylistNode(nodeId: "restored-" + songId, kind: .song, songId: songId)
        guard !playlist.sequences.isEmpty else { return false }
        if let after, let chapter = playlist.sequences.firstIndex(where: { ($0.children ?? []).contains { $0.songId == after } }),
           let position = playlist.sequences[chapter].children?.firstIndex(where: { $0.songId == after }) {
            playlist.sequences[chapter].children?.insert(node, at: position + 1)
        } else {
            if playlist.sequences[0].children == nil { playlist.sequences[0].children = [] }
            if after == nil {
                playlist.sequences[0].children?.insert(node, at: 0)
            } else {
                playlist.sequences[0].children?.append(node)
            }
        }
        return true
    }

    private static func allSongIds(_ playlist: Playlist) -> Set<String> {
        var out = Set<String>()
        var stack = playlist.sequences
        while let node = stack.popLast() {
            if let id = node.songId { out.insert(id) }
            stack += node.children ?? []
        }
        return out
    }

    // MARK: Same name (H)

    /// Copies that share a name and nothing else are listed, never counted. A pair the user kept apart is not listed.
    private static func sameNameGroups(playlists: [Playlist], pockets: [Pocket], conflicts: [SyncJSON]) -> [DuplicateGroup] {
        var apart = Set<String>()
        for entry in conflicts {
            guard let o = entry.objectValue, o["reason"]?.stringValue == "distinct", let key = o["key"]?.stringValue else { continue }
            apart.insert(key)
        }
        var out: [DuplicateGroup] = []
        let byName = Dictionary(grouping: playlists, by: { normalizedName($0.name) })
        for name in byName.keys.sorted() where byName[name]!.count > 1 {
            let members = byName[name]!.sorted { $0.id < $1.id }
            guard let survivorId = survivor(members.map { (id: $0.id, createdAt: $0.createdAt) }) else { continue }
            let kept = members.filter { $0.id == survivorId || !apart.contains(pairKey($0.id, survivorId)) }
            guard kept.count > 1 else { continue }
            let versions = kept.sorted { ($0.id == survivorId ? 0 : 1, $0.id) < ($1.id == survivorId ? 0 : 1, $1.id) }
                .map { p in
                    CollectionVersion(id: versionId(p.id, survivorId), origin: .library, collectionId: p.id,
                                      content: VersionContent(playlist: p), changedAt: p.updatedAt, readable: readableCodable(p))
                }
            out.append(DuplicateGroup(id: "same|playlists|" + name, kind: .playlist, reason: .sameName,
                                      survivorId: survivorId, versions: versions, importedFile: nil))
        }
        let pocketsByName = Dictionary(grouping: pockets, by: { normalizedName($0.name) })
        for name in pocketsByName.keys.sorted() {
            let members = pocketsByName[name]!.sorted { $0.id < $1.id }
            guard members.count > 1, let survivorId = survivor(members.map { (id: $0.id, createdAt: $0.createdAt) }) else { continue }
            let kept = members.filter { $0.id == survivorId || !apart.contains(pairKey($0.id, survivorId)) }
            guard kept.count > 1 else { continue }
            let versions = kept.sorted { ($0.id == survivorId ? 0 : 1, $0.id) < ($1.id == survivorId ? 0 : 1, $1.id) }
                .map { k in
                    CollectionVersion(id: versionId(k.id, survivorId), origin: .library, collectionId: k.id,
                                      content: VersionContent(pocket: k), changedAt: k.updatedAt, readable: readableCodable(k))
                }
            out.append(DuplicateGroup(id: "same|pockets|" + name, kind: .pocket, reason: .sameName,
                                      survivorId: survivorId, versions: versions, importedFile: nil))
        }
        return out
    }

    // MARK: Helpers

    /// The survivor is "library"; every other live copy is "copy:ID", the id the store's `libraryCopyVersion` gives it.
    private static func versionId(_ id: String, _ survivorId: String) -> String {
        id == survivorId ? CollectionsStore.libraryVersionId : CollectionsStore.copyVersionPrefix + id
    }

    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// The key a "kept apart" entry uses: the two ids, smaller first.
    static func pairKey(_ a: String, _ b: String) -> String {
        a < b ? a + "|" + b : b + "|" + a
    }

    private static func libraryVersion(kind: CollectionImportKind, id: String,
                                       playlists: [Playlist], pockets: [Pocket]) -> CollectionVersion? {
        switch kind {
        case .playlist:
            guard let p = playlists.first(where: { $0.id == id }) else { return nil }
            return CollectionVersion(id: "library", origin: .library, collectionId: id, content: VersionContent(playlist: p),
                                     changedAt: p.updatedAt, readable: readableCodable(p))
        case .pocket:
            guard let k = pockets.first(where: { $0.id == id }) else { return nil }
            let children = k.childPocketIds.compactMap { child in pockets.first { $0.id == child } }
            return CollectionVersion(id: "library", origin: .library, collectionId: id,
                                     content: VersionContent(pocket: k, pockets: children),
                                     changedAt: k.updatedAt, readable: readableCodable(k))
        }
    }

    /// A stored payload as the content of its kind. Nil when this build cannot read it at all.
    /// The contents of a stored entry, read the way the store reads it: the payload, then `pockets` in the order they
    /// were stored (sorted by id when written), so a restored playlist keeps its pockets.
    private static func versionContent(kind: String, payload: SyncJSON, pockets: SyncJSON?) -> VersionContent? {
        let decoder = JSONDecoder()
        var content: VersionContent
        if kind == "pockets" {
            guard let pocket = try? decoder.decode(Pocket.self, from: payload.canonicalData) else { return nil }
            content = VersionContent(pocket: pocket)
        } else {
            guard let playlist = try? decoder.decode(Playlist.self, from: payload.canonicalData) else { return nil }
            content = VersionContent(playlist: playlist)
        }
        if let extras = pockets?.arrayValue {
            content.pockets = extras.compactMap { try? decoder.decode(Pocket.self, from: $0.canonicalData) }
        }
        return content
    }

    /// Same test the store uses: a copy is readable unless this build's round trip would lose something.
    private static func readable(_ json: SyncJSON) -> Bool {
        !CollectionsSyncMerge.typedRoundTripLoses(json)
    }

    private static func readableCodable<T: Encodable>(_ value: T) -> Bool {
        guard let data = try? JSONEncoder().encode(value), let json = try? SyncJSON.parse(data) else { return false }
        return readable(json)
    }
}
