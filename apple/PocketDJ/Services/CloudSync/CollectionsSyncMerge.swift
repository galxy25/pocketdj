import Foundation

// ============================================================================
// Three-way merge for the collections cloud document. PURE: Foundation only, no store, no
// CloudKit, no main actor, so it can be type-checked and run on its own (see
// Tests/Unit/CollectionsSyncMergeTests.swift). The sync engine and the store call it; nothing
// in here reads a file or the clock.
//
// The whole collections document is handled as a generic JSON object (`SyncJSON`) rather than
// as `CollectionsDocument`. Two reasons: a document written by an OLDER build carries fewer
// fields, and a document written by a NEWER build may carry fields this build has never heard
// of. Working on raw JSON keeps every unknown field inside the entity it belongs to, so a merge
// never drops data it does not understand.
//
// Rules (see docs/design/playlist-sync-merge.md for the full reasoning):
//  • Entities (pockets, playlists, setlists, folders) are matched by `id`.
//  • "Changed" means the CONTENT differs from the base, where content excludes the bookkeeping
//    fields (`updatedAt`, `lastPlayedAt`, `sourceSyncedAt`). Play stats never count as an edit.
//  • Changed on one side only ⇒ that side wins. Present on one side only ⇒ kept, unless a
//    tombstone says it was deleted and the entity is unchanged since the base.
//  • Changed on both sides ⇒ CONFLICT: one version stays in place (the newer `updatedAt`, ties
//    broken by canonical bytes, so both devices pick the same one); the other is recorded in the
//    additive `conflicts` list. Nothing is discarded.
//  • A missing id WITHOUT a tombstone is never a deletion: old builds drop unknown fields and
//    write whole documents, so an absent id may just be an id they never knew about.
//  • Merge output is a pure function of (base, local, cloud), so A-merging-B and B-merging-A
//    produce identical bytes, and a converged document is a fixed point.
// ============================================================================

/// A JSON value with a deterministic canonical encoding (sorted keys). Plain Codable so the
/// document round-trips exactly, including fields this build does not model.
enum SyncJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([SyncJSON])
    case object([String: SyncJSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([SyncJSON].self) { self = .array(a); return }
        if let o = try? c.decode([String: SyncJSON].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    var objectValue: [String: SyncJSON]? { if case .object(let o) = self { return o }; return nil }
    var arrayValue: [SyncJSON]? { if case .array(let a) = self { return a }; return nil }
    var numberValue: Double? { if case .number(let n) = self { return n }; return nil }
    var stringValue: String? { if case .string(let s) = self { return s }; return nil }

    /// Canonical bytes: sorted keys, compact. Equal values give equal bytes.
    var canonicalData: Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return (try? e.encode(self)) ?? Data()
    }

    static func parse(_ data: Data) throws -> SyncJSON {
        try JSONDecoder().decode(SyncJSON.self, from: data)
    }
}

/// Which entity arrays the merge understands, and the fields that are bookkeeping.
enum CollectionsSyncMerge {

    /// The entity families that are matched by id and merged per entity.
    static let entityKinds = ["pockets", "playlists", "setlists", "folders"]

    /// Fields that change without a user edit. Excluded from the content comparison; the
    /// play/sync stamps are merged as the maximum of both sides.
    static let bookkeepingKeys: Set<String> = ["updatedAt", "lastPlayedAt", "sourceSyncedAt"]
    /// The subset of bookkeeping that is merged as a maximum (updatedAt is only a tie-break).
    static let maxedKeys = ["lastPlayedAt", "sourceSyncedAt"]
    /// Apple Music link: its own three-way rule (see mergeLink).
    static let linkKeys: Set<String> = ["amPlaylistId"]

    /// Whether each side's copy carries the writer marker (see writerMarkerKey). Removals are only trusted
    /// from a marked copy.
    struct Trust: Sendable {
        var local: Bool
        var cloud: Bool
    }

    /// Top-level writer marker. Written by this merge; an older build drops it when it re-saves the document.
    static let writerMarkerKey = "syncFormat"
    static let writerFormat = 2

    /// How long a tombstone is kept before it is pruned. A device offline for longer than this
    /// could in principle see a deleted playlist come back; the design accepts that trade-off.
    static let tombstoneRetentionMs: Double = 180 * 24 * 60 * 60 * 1000

    /// Top-level fields the merge owns. Anything else at the top level is carried through from
    /// the local side, then the cloud side, for fields this build does not know.
    static let ownedTopLevelKeys: Set<String> = [
        "schemaVersion", "pockets", "playlists", "setlists", "folders",
        "lastAddTarget", "recentAddTargets", "tombstones", "conflicts"
    ]

    struct Context: Sendable {
        /// Name of the device running the merge (the LOCAL side).
        var localDevice: String
        /// Name of the device that wrote the CLOUD document.
        var cloudDevice: String
        /// Modification time of the local file (epoch ms). Decides `lastAddTarget` when both
        /// sides changed it.
        var localModifiedAtMs: Double
        /// Modification time of the cloud document (epoch ms).
        var cloudModifiedAtMs: Double
        /// Epoch ms "now", used only to prune tombstones past retention.
        var nowMs: Double
    }

    struct Output: Sendable {
        var document: SyncJSON
        /// Conflicts that were newly recorded by this merge (already deduplicated).
        var newConflicts: Int
        /// Canonical bytes of the merged document differ from the cloud document's bytes.
        var differsFromCloud: Bool
    }

    // MARK: - Public entry point

    /// Merge `local` and `cloud` against `base` (the last bytes known to be in the cloud; nil on
    /// the first run after updating). Every argument is a JSON object document.
    static func merge(base: SyncJSON?, local: SyncJSON, cloud: SyncJSON?, context: Context) -> Output {
        let baseObj = base?.objectValue
        var localObj = local.objectValue ?? [:]
        var cloudObj = cloud?.objectValue ?? [:]
        // A copy written by a build that knows the writer marker carries it. An OLDER build re-saves the
        // whole document through its typed model and drops the marker, so an unmarked copy may be a stale
        // re-save: its removals are not trusted (see merge3). Trust is a property of each copy, so A-merging-B
        // and B-merging-A agree.
        let trust = Trust(local: localObj[writerMarkerKey] != nil, cloud: cloudObj[writerMarkerKey] != nil)
        // Now Playing is device-local playback state. Its playlist and setlist are stripped from both sides,
        // so a copy that carries them can never put them into the cloud document.
        localObj = withoutNowPlaying(localObj)
        cloudObj = withoutNowPlaying(cloudObj)
        // Fields an OLDER build does not know (import identity) are restored from the other side or
        // the base before anything is compared, so a re-save that dropped them is not an edit.
        for kind in entityKinds {
            let l0 = localObj[kind], c0 = cloudObj[kind], b0 = baseObj?[kind]
            if let l0 { localObj[kind] = backfilledArray(l0, donors: [c0, b0]) }
            if let c0 { cloudObj[kind] = backfilledArray(c0, donors: [l0, b0]) }
        }

        // Tombstones: union of both sides, the later deletion wins, then pruned.
        var tombs = mergedTombstones(local: localObj["tombstones"], cloud: cloudObj["tombstones"])
        let cutoff = context.nowMs - tombstoneRetentionMs
        for kind in tombs.keys {
            tombs[kind] = (tombs[kind] ?? [:]).filter { $0.value >= cutoff }
        }

        var out: [String: SyncJSON] = [:]

        // Carry through fields this build does not know: local first, then cloud fills gaps.
        for (k, v) in cloudObj where !ownedTopLevelKeys.contains(k) { out[k] = v }
        for (k, v) in localObj where !ownedTopLevelKeys.contains(k) { out[k] = v }

        out[writerMarkerKey] = .number(Double(writerFormat))
        out["schemaVersion"] = .number(max(numberOf(localObj["schemaVersion"]) ?? 0,
                                           numberOf(cloudObj["schemaVersion"]) ?? 0))

        // Union of both sides' conflict lists, deduplicated: the same losing version recorded on
        // both devices is one conflict, not two.
        var conflicts: [SyncJSON] = []
        // Dedupe by key; each key is computed once (it encodes the payload).
        var conflictKeys = Set<String>()
        for entry in conflictList(localObj["conflicts"]) + conflictList(cloudObj["conflicts"]) {
            if conflictKeys.insert(conflictKey(entry)).inserted { conflicts.append(entry) }
        }
        var newConflicts = 0

        for kind in entityKinds {
            let localById = indexById(localObj[kind])
            let cloudById = indexById(cloudObj[kind])
            let baseById = baseObj.flatMap { indexById($0[kind]) }
            let kindTombs = tombs[kind] ?? [:]

            var merged: [SyncJSON] = []
            var mergedTombs = kindTombs
            var ids = Set(localById.keys).union(cloudById.keys)
            if let baseById { ids.formUnion(baseById.keys) }

            for id in ids.sorted() {
                let l = localById[id], c = cloudById[id]
                let b = baseById?[id]
                let tomb = kindTombs[id]
                var keep: SyncJSON?

                switch (l, c) {
                case (nil, nil):
                    keep = nil

                case (let x?, nil), (nil, let x?):
                    // One side only. A tombstone turns it into a deletion ONLY when the entity is
                    // unchanged since the base (or, with no base, was last edited before the
                    // deletion). Otherwise the edited/added copy survives and the tombstone goes.
                    if let tomb {
                        let edited: Bool
                        // Without a base, a copy from a current build counts as edited (kept): a re-add or
                        // restore after a deletion must survive, and setlists carry no updatedAt to tell them
                        // apart. An unmarked (older build) copy cannot be told from a stale one: not an edit.
                        if let b { edited = contentKey(x) != contentKey(b) }
                        else { edited = (l != nil ? trust.local : trust.cloud) }
                        if edited {
                            keep = x
                            mergedTombs[id] = nil
                        } else {
                            keep = nil
                        }
                    } else {
                        keep = x
                    }

                case (let x?, let y?):
                    mergedTombs[id] = nil
                    let (merged, loser, loserDevice) = resolveBoth(
                        base: b, local: x, cloud: y, localDevice: context.localDevice,
                        cloudDevice: context.cloudDevice, trust: trust)
                    keep = withMaxedBookkeeping(merged, x, y)
                    if let loser, let loserDevice {
                        // The losing version is not discarded — it becomes a conflict entry,
                        // unless an identical one is already recorded.
                        let entry = conflictEntry(kind: kind, id: id, device: loserDevice,
                                                  payload: loser)
                        if conflictKeys.insert(conflictKey(entry)).inserted {
                            conflicts.append(entry)
                            newConflicts += 1
                        }
                    }
                }

                if let keep {
                    merged.append(keep)
                    mergedTombs[id] = nil
                }
            }

            // Drop conflicts that now say the same thing as the in-place version.
            // One content key per merged entity, looked up by id.
            var currentContent: [String: String] = [:]
            for item in merged {
                if let id = item.objectValue?["id"]?.stringValue { currentContent[id] = contentKey(item) }
            }
            conflicts = conflicts.filter { entry in
                guard entry.objectValue?["kind"]?.stringValue == kind,
                      let id = entry.objectValue?["id"]?.stringValue,
                      let payload = entry.objectValue?["payload"] else { return true }
                guard let current = currentContent[id] else { return true }
                return current != contentKey(payload)
            }

            merged = merged.map { (sortKey($0), $0) }.sorted { $0.0 < $1.0 }.map { $0.1 }
            out[kind] = .array(merged)
            if !mergedTombs.isEmpty { tombs[kind] = mergedTombs } else { tombs[kind] = nil }
        }

        // A playlist or pocket whose folder no longer exists goes to the top level. Otherwise a folder deleted on
        // one device would hide its contents on every device. (Folders carry no parent link, so nothing else to clear.)
        let liveFolders = Set((out["folders"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
        for kind in ["playlists", "pockets"] {
            guard let items = out[kind]?.arrayValue else { continue }
            out[kind] = .array(items.map { item in
                guard var o = item.objectValue, let folder = o["folderId"]?.stringValue,
                      !liveFolders.contains(folder) else { return item }
                o["folderId"] = nil
                return .object(o)
            })
        }

        // Single-value fields: the side that changed wins; if both changed, the newer file.
        out["lastAddTarget"] = pickSingle(base: baseObj?["lastAddTarget"],
                                          local: localObj["lastAddTarget"],
                                          cloud: cloudObj["lastAddTarget"], context: context)
        out["recentAddTargets"] = pickSingle(base: baseObj?["recentAddTargets"],
                                             local: localObj["recentAddTargets"],
                                             cloud: cloudObj["recentAddTargets"], context: context)

        let tombObject = tombstoneObject(tombs)
        if !tombObject.isEmpty { out["tombstones"] = .object(tombObject) } else { out["tombstones"] = nil }
        if !conflicts.isEmpty {
            out["conflicts"] = .array(conflicts.map { (conflictKey($0), $0) }.sorted { $0.0 < $1.0 }.map { $0.1 })
        } else {
            out["conflicts"] = nil
        }

        let merged = SyncJSON.object(out)
        let differs = merged.canonicalData != (cloud?.canonicalData ?? Data())
        return Output(document: merged, newConflicts: newConflicts, differsFromCloud: differs)
    }

    /// Canonical bytes of one cloud or local copy for the merge. Parsed and re-serialized (key order and
    /// formatting never count as edits), but nothing is dropped: fields and node kinds this build does not
    /// recognize survive the merge. A typed decode/encode here would strip them.
    /// A document written by a NEWER schema returns nil: this build does not merge or push a shape it does not
    /// know, so the sync pass defers it.
    static func canonicalBytes(_ data: Data) -> Data? {
        guard let json = try? SyncJSON.parse(data) else { return nil }
        if let v = json.objectValue?["schemaVersion"]?.numberValue, v > Double(collectionsSchemaVersion) { return nil }
        return json.canonicalData
    }

    /// The document with the Now Playing playlist and its setlist removed.
    private static func withoutNowPlaying(_ obj: [String: SyncJSON]) -> [String: SyncJSON] {
        var out = obj
        if let conflicts = obj["conflicts"]?.arrayValue {
            out["conflicts"] = .array(conflicts.filter { entry in
                let id = entry.objectValue?["id"]?.stringValue
                return id != nowPlayingPlaylistId && id != nowPlayingSetlistId
            })
        }
        if let playlists = obj["playlists"]?.arrayValue {
            out["playlists"] = .array(playlists.filter { $0.objectValue?["id"]?.stringValue != nowPlayingPlaylistId })
        }
        if let setlists = obj["setlists"]?.arrayValue {
            out["setlists"] = .array(setlists.filter { v in
                let o = v.objectValue
                return o?["id"]?.stringValue != nowPlayingSetlistId
                    && o?["playlistId"]?.stringValue != nowPlayingPlaylistId
            })
        }
        return out
    }

    // MARK: - Per-entity resolution

    /// Both sides have the id. Returns the merged version, and the losing version when two different
    /// scalar values clashed (then the loser is recorded as a conflict, nothing is discarded).
    private static func resolveBoth(base: SyncJSON?, local: SyncJSON, cloud: SyncJSON,
                                    localDevice: String, cloudDevice: String, trust: Trust)
        -> (merged: SyncJSON, loser: SyncJSON?, loserDevice: String?) {
        if contentEqual(local, cloud) {
            return (isNewer(local, than: cloud) ? local : cloud, nil, nil)
        }
        let localWins = isNewer(local, than: cloud)
        if let base {
            let localChanged = !contentEqual(local, base), cloudChanged = !contentEqual(cloud, base)
            // A side that changed the entity but whose clock is older than the base's is stale: it cannot be the
            // newer edit. Its scalar changes and removals are ignored, its additions are kept, and the copy is
            // recorded as a conflict so nothing is lost. This does not depend on the writer marker: an old build's
            // stale save, once a new build has re-marked it, must not turn its missing members into removals.
            // It is symmetric in local and cloud, so A-merging-B and B-merging-A agree.
            let staleCloud = cloudChanged && updatedAt(cloud) < updatedAt(base)
            let staleLocal = localChanged && updatedAt(local) < updatedAt(base)
            if staleCloud && !staleLocal {
                let (fields, _) = mergeObjects(base: base.objectValue, local: local.objectValue ?? [:],
                                               cloud: keepingBaseScalars(cloud, base: base).objectValue ?? [:],
                                               localWins: true, trust: Trust(local: trust.local, cloud: false))
                return (.object(fields), cloud, cloudDevice)
            }
            if staleLocal && !staleCloud {
                let (fields, _) = mergeObjects(base: base.objectValue, local: keepingBaseScalars(local, base: base).objectValue ?? [:],
                                               cloud: cloud.objectValue ?? [:],
                                               localWins: false, trust: Trust(local: false, cloud: trust.cloud))
                return (.object(fields), local, localDevice)
            }
        }
        // Three-way merge of the members and fields. Only a real scalar clash (both sides changed the same
        // field to different values) is a conflict; additions from both sides always stay.
        let (fields, clash) = mergeObjects(base: base?.objectValue, local: local.objectValue ?? [:],
                                           cloud: cloud.objectValue ?? [:], localWins: localWins,
                                           trust: trust)
        let merged = SyncJSON.object(fields)
        if clash {
            return (merged, localWins ? cloud : local, localWins ? cloudDevice : localDevice)
        }
        return (merged, nil, nil)
    }

    /// The side's entity with its top-level scalar fields set back to the base's values (its members and
    /// bookkeeping are left alone). Used for a stale copy, whose field changes must not win.
    private static func keepingBaseScalars(_ side: SyncJSON, base: SyncJSON) -> SyncJSON {
        guard case .object(var o) = side, case .object(let b) = base else { return side }
        for (k, v) in o where !bookkeepingKeys.contains(k) {
            switch v {
            case .array, .object: continue
            default: if let bv = b[k] { o[k] = bv }
            }
        }
        return .object(o)
    }

    /// Content equality: the two values differ only in bookkeeping fields (updatedAt etc.) or not at all.
    private static func contentEqual(_ a: SyncJSON, _ b: SyncJSON) -> Bool {
        guard case .object(var x) = a, case .object(var y) = b else { return a == b }
        for k in bookkeepingKeys { x[k] = nil; y[k] = nil }
        return x == y
    }

    /// Three-way merge of two objects against an optional base. Returns the merged fields and whether a
    /// scalar field clashed (both sides changed it to different values). Bookkeeping fields merge as a
    /// maximum and never clash.
    private static func mergeObjects(base: [String: SyncJSON]?, local: [String: SyncJSON],
                                     cloud: [String: SyncJSON], localWins: Bool,
                                     trust: Trust) -> ([String: SyncJSON], Bool) {
        var keys = Set(local.keys).union(cloud.keys)
        if let base { keys.formUnion(base.keys) }
        var out: [String: SyncJSON] = [:]
        var clash = false
        for k in keys {
            if bookkeepingKeys.contains(k) {
                if let m = [local[k], cloud[k]].compactMap({ $0?.numberValue }).max() { out[k] = .number(m) }
                continue
            }
            if linkKeys.contains(k) {
                // A link is dropped only by a change to the link itself, never by an unrelated edit.
                let (value, c) = mergeLink(base: base?[k], local: local[k], cloud: cloud[k], localWins: localWins)
                if let value { out[k] = value }
                clash = clash || c
                continue
            }
            let (value, c) = merge3(base: base?[k], local: local[k], cloud: cloud[k],
                                    localWins: localWins, trust: trust)
            if let value { out[k] = value }
            clash = clash || c
        }
        return (out, clash)
    }

    /// Three-way merge of a link (`amPlaylistId`). Absence on one side never removes it: a value present on either
    /// side is kept. A change on one side against the base wins. Two different changes are a real clash.
    private static func mergeLink(base: SyncJSON?, local: SyncJSON?, cloud: SyncJSON?,
                                  localWins: Bool) -> (value: SyncJSON?, clash: Bool) {
        switch (local, cloud) {
        case (nil, nil): return (nil, false)
        case let (l?, nil): return (l, false)
        case let (nil, c?): return (c, false)
        case let (l?, c?):
            if l == c { return (l, false) }
            if let base {
                if l == base { return (c, false) }
                if c == base { return (l, false) }
            }
            return (localWins ? l : c, true)
        }
    }

    /// Three-way merge of one value. A side whose copy is unmarked (`trust` false) never removes a value:
    /// a value it lacks is kept from the other side.
    private static func merge3(base: SyncJSON?, local: SyncJSON?, cloud: SyncJSON?,
                               localWins: Bool, trust: Trust) -> (value: SyncJSON?, clash: Bool) {
        switch (local, cloud) {
        case (nil, nil):
            return (nil, false)
        case let (l?, nil):
            guard let base else { return (l, false) }          // added here
            if !trust.cloud || l != base { return (l, false) }  // removed there, but not trusted or edited here
            return (nil, false)                                 // removed there, unchanged here
        case let (nil, c?):
            guard let base else { return (c, false) }          // added there
            if !trust.local || c != base { return (c, false) } // removed here but not trusted, or edited there
            return (nil, false)                                // removed here, unchanged there
        case let (l?, c?):
            if l == c { return (l, false) }
            if case .object(let lo) = l, case .object(let co) = c {
                let (fields, clash) = mergeObjects(base: base?.objectValue, local: lo, cloud: co,
                                                   localWins: localWins, trust: trust)
                return (.object(fields), clash)
            }
            if case .array(let la) = l, case .array(let ca) = c {
                let (items, clash) = mergeArrays(base: base?.arrayValue, local: la, cloud: ca,
                                                 localWins: localWins, trust: trust)
                return (.array(items), clash)
            }
            if let base {
                if l == base { return (c, false) }             // changed there only
                if c == base { return (l, false) }             // changed here only
            }
            return (localWins ? l : c, true)                   // both changed to different values
        }
    }

    /// Three-way merge of two arrays. Items match by identity (nodeId, id, songId, albumId, else their
    /// canonical value), with an occurrence index so duplicates survive. Order follows the newer side;
    /// the other side's additions go after their nearest surviving neighbour.
    private static func mergeArrays(base: [SyncJSON]?, local: [SyncJSON], cloud: [SyncJSON],
                                    localWins: Bool, trust: Trust) -> (items: [SyncJSON], clash: Bool) {
        let lk = keyedItems(local), ck = keyedItems(cloud), bk = keyedItems(base ?? [])
        let lmap = Dictionary(lk, uniquingKeysWith: { a, _ in a })
        var cmap = Dictionary(ck, uniquingKeysWith: { a, _ in a })
        let bmap = Dictionary(bk, uniquingKeysWith: { a, _ in a })
        // Apple Music source sync gives the same song or album a random nodeId on each device. An item that
        // matches nothing by key (on neither side, nor in the base) pairs with an unmatched item on the other side
        // with the same song/album id, in occurrence order. The pair is one item: the winning side's copy is kept.
        var paired: [String: String] = [:]          // cloud key -> local key
        var freeLocal = lk.filter { cmap[$0.key] == nil && bmap[$0.key] == nil }
        for c in ck where lmap[c.key] == nil && bmap[c.key] == nil {
            guard let sid = contentIdOf(c.value), let at = freeLocal.firstIndex(where: { contentIdOf($0.value) == sid })
            else { continue }
            paired[c.key] = freeLocal[at].key
            freeLocal.remove(at: at)
        }
        let pairedLocal = Set(paired.values)
        for (ckey, lkey) in paired {
            cmap[lkey] = cmap[ckey]
            cmap[ckey] = nil
        }
        var keep: [String: SyncJSON] = [:]
        var clash = false
        var keys = Set(lmap.keys).union(cmap.keys)
        keys.formUnion(bmap.keys)
        for k in keys {
            let l = lmap[k], c = cmap[k]
            if let l, let c, pairedLocal.contains(k) {
                keep[k] = localWins ? l : c            // one item seen on both sides: the winner's copy, no clash
                continue
            }
            let (value, cl) = merge3(base: bmap[k], local: l, cloud: c, localWins: localWins, trust: trust)
            if let value { keep[k] = value }
            clash = clash || cl
        }
        let winnerOrder = (localWins ? lk : ck).map { paired[$0.key] ?? $0.key }
        let otherOrder = (localWins ? ck : lk).map { paired[$0.key] ?? $0.key }
        var order = winnerOrder.filter { keep[$0] != nil }
        var placed = Set(order)
        for (i, k) in otherOrder.enumerated() where keep[k] != nil && !placed.contains(k) {
            var anchor = 0
            for j in stride(from: i - 1, through: 0, by: -1) where placed.contains(otherOrder[j]) {
                if let at = order.firstIndex(of: otherOrder[j]) { anchor = at + 1 }
                break
            }
            order.insert(k, at: anchor)
            placed.insert(k)
        }
        return (order.compactMap { keep[$0] }, clash)
    }

    /// The song or album an item refers to, if any (a child node of a playlist or pocket).
    private static func contentIdOf(_ v: SyncJSON) -> String? {
        guard case .object(let o) = v else { return nil }
        return o["songId"]?.stringValue ?? o["albumId"]?.stringValue
    }

    /// Items paired with a stable identity key. Repeated identities get an occurrence suffix.
    private static func keyedItems(_ items: [SyncJSON]) -> [(key: String, value: SyncJSON)] {
        var seen: [String: Int] = [:]
        return items.map { item in
            let id = identity(item)
            let n = seen[id, default: 0]
            seen[id] = n + 1
            return (key: "\(id)#\(n)", value: item)
        }
    }

    private static func identity(_ v: SyncJSON) -> String {
        if case .object(let o) = v {
            for field in ["nodeId", "id", "songId", "albumId", "childPocketId"] {
                if let s = o[field]?.stringValue { return "\(field):\(s)" }
            }
        }
        if let s = v.stringValue { return "s:\(s)" }
        return "j:" + String(decoding: v.canonicalData, as: UTF8.self)
    }

    /// Total order on two versions of one entity: newer updatedAt wins, then canonical bytes.
    private static func isNewer(_ a: SyncJSON, than b: SyncJSON) -> Bool {
        let ua = updatedAt(a), ub = updatedAt(b)
        if ua != ub { return ua > ub }
        return contentKey(a) > contentKey(b)
    }

    /// The winner with the bookkeeping maxed over BOTH sides' versions (play stamps never lost).
    private static func withMaxedBookkeeping(_ winner: SyncJSON, _ a: SyncJSON, _ b: SyncJSON) -> SyncJSON {
        guard case .object(var obj) = winner else { return winner }
        for key in maxedKeys {
            let values = [a, b].compactMap { numberOf($0.objectValue?[key]) }
            if let m = values.max() { obj[key] = .number(m) }
        }
        return .object(obj)
    }

    // MARK: - Helpers

    /// Canonical CONTENT of an entity: canonical JSON with bookkeeping keys removed. Two entities
    /// with equal content keys are the same playlist/pocket/etc. for merge purposes.
    static func contentKey(_ v: SyncJSON) -> String {
        guard case .object(var obj) = v else { return String(decoding: v.canonicalData, as: UTF8.self) }
        for k in bookkeepingKeys { obj[k] = nil }
        return String(decoding: SyncJSON.object(obj).canonicalData, as: UTF8.self)
    }

    private static func updatedAt(_ v: SyncJSON) -> Double {
        numberOf(v.objectValue?["updatedAt"]) ?? 0
    }

    private static func numberOf(_ v: SyncJSON?) -> Double? { v?.numberValue }

    /// Per-entity fields that a build older than the field itself drops on re-save. They are restored
    /// from a donor copy (the other side, then the base) when missing, and never count as an edit.
    static let preservedEntityKeys: [String] = ["importSourceId", "importFingerprint"]

    /// `v` (an array of entities) with each preserved field restored from the first donor that has it.
    /// Entities are matched by id; donors are arrays in the same shape (nil = no donor).
    static func backfilledArray(_ v: SyncJSON, donors: [SyncJSON?]) -> SyncJSON {
        guard case .array(let items) = v else { return v }
        let donorIndexes = donors.map { indexById($0) }
        return .array(items.map { item in
            guard let id = item.objectValue?["id"]?.stringValue else { return item }
            return backfilled(item, donors: donorIndexes.map { $0[id] })
        })
    }

    private static func backfilled(_ item: SyncJSON, donors: [SyncJSON?]) -> SyncJSON {
        guard case .object(var obj) = item else { return item }
        for key in preservedEntityKeys where obj[key] == nil {
            if let value = donors.lazy.compactMap({ $0?.objectValue?[key] }).first {
                obj[key] = value
            }
        }
        return .object(obj)
    }

    private static func indexById(_ v: SyncJSON?) -> [String: SyncJSON] {
        var out: [String: SyncJSON] = [:]
        for item in v?.arrayValue ?? [] {
            if let id = item.objectValue?["id"]?.stringValue { out[id] = item }
        }
        return out
    }

    /// Stable, deterministic order: creation stamp then id. The UI sorts collections by name,
    /// so the stored array order carries no meaning.
    private static func sortKey(_ v: SyncJSON) -> String {
        let o = v.objectValue ?? [:]
        let created = o["createdAt"]?.numberValue ?? o["generatedAt"]?.numberValue ?? 0
        let id = o["id"]?.stringValue ?? ""
        return String(format: "%020.3f|", created) + id
    }

    /// Choose a single value (lastAddTarget / recentAddTargets): an unchanged side loses to a
    /// changed one; if both changed, the side whose file is newer wins; ties go to canonical bytes.
    private static func pickSingle(base: SyncJSON?, local: SyncJSON?, cloud: SyncJSON?,
                                   context: Context) -> SyncJSON? {
        let l = (local == .null) ? nil : local
        let c = (cloud == .null) ? nil : cloud
        if l == c { return l }
        if let base {
            if l == base { return c }
            if c == base { return l }
        }
        let lm = context.localModifiedAtMs, cm = context.cloudModifiedAtMs
        if lm != cm { return lm > cm ? l : c }
        let lb = l?.canonicalData ?? Data(), cb = c?.canonicalData ?? Data()
        return lb.lexicographicallyPrecedes(cb) ? c : l
    }

    private static func mergedTombstones(local: SyncJSON?, cloud: SyncJSON?) -> [String: [String: Double]] {
        var out: [String: [String: Double]] = [:]
        for side in [local, cloud] {
            guard let kinds = side?.objectValue else { continue }
            for (kind, ids) in kinds {
                guard let idMap = ids.objectValue else { continue }
                for (id, value) in idMap {
                    guard let ms = value.numberValue else { continue }
                    out[kind, default: [:]][id] = max(out[kind]?[id] ?? 0, ms)
                }
            }
        }
        return out
    }

    private static func tombstoneObject(_ tombs: [String: [String: Double]]) -> [String: SyncJSON] {
        var out: [String: SyncJSON] = [:]
        for (kind, ids) in tombs where !ids.isEmpty {
            out[kind] = .object(ids.mapValues { SyncJSON.number($0) })
        }
        return out
    }

    private static func conflictList(_ v: SyncJSON?) -> [SyncJSON] {
        v?.arrayValue ?? []
    }

    private static func conflictEntry(kind: String, id: String, device: String,
                                      payload: SyncJSON) -> SyncJSON {
        .object([
            "kind": .string(kind),
            "id": .string(id),
            "device": .string(device),
            "at": .number(updatedAt(payload)),
            "payload": payload
        ])
    }

    /// Identity of a conflict entry: which entity, and which content it holds.
    private static func conflictKey(_ entry: SyncJSON) -> String {
        let o = entry.objectValue ?? [:]
        let kind = o["kind"]?.stringValue ?? ""
        let id = o["id"]?.stringValue ?? ""
        let content = o["payload"].map(contentKey) ?? ""
        return kind + "\u{1}" + id + "\u{1}" + content
    }
}
