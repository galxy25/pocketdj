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

        out["schemaVersion"] = .number(max(numberOf(localObj["schemaVersion"]) ?? 0,
                                           numberOf(cloudObj["schemaVersion"]) ?? 0))

        // Union of both sides' conflict lists, deduplicated: the same losing version recorded on
        // both devices is one conflict, not two.
        var conflicts: [SyncJSON] = []
        for entry in conflictList(localObj["conflicts"]) + conflictList(cloudObj["conflicts"]) {
            if !conflicts.contains(where: { conflictKey($0) == conflictKey(entry) }) { conflicts.append(entry) }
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
                        if let b { edited = contentKey(x) != contentKey(b) }
                        else { edited = (updatedAt(x) > tomb) }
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
                    let (winner, loser, loserDevice) = resolveBoth(
                        base: b, local: x, cloud: y, localDevice: context.localDevice,
                        cloudDevice: context.cloudDevice)
                    if let winner {
                        keep = withMaxedBookkeeping(winner, x, y)
                        if let loser, let loserDevice {
                            // The losing version is not discarded — it becomes a conflict entry,
                            // unless an identical one is already recorded.
                            let entry = conflictEntry(kind: kind, id: id, device: loserDevice,
                                                      payload: loser)
                            let key = conflictKey(entry)
                            if !conflicts.contains(where: { conflictKey($0) == key }) {
                                conflicts.append(entry)
                                newConflicts += 1
                            }
                        }
                    }
                }

                if let keep {
                    merged.append(keep)
                    mergedTombs[id] = nil
                }
            }

            // Drop conflicts that now say the same thing as the in-place version.
            conflicts = conflicts.filter { entry in
                guard entry.objectValue?["kind"]?.stringValue == kind,
                      let id = entry.objectValue?["id"]?.stringValue,
                      let payload = entry.objectValue?["payload"] else { return true }
                guard let current = merged.first(where: { $0.objectValue?["id"]?.stringValue == id })
                else { return true }
                return contentKey(current) != contentKey(payload)
            }

            merged.sort { sortKey($0) < sortKey($1) }
            out[kind] = .array(merged)
            if !mergedTombs.isEmpty { tombs[kind] = mergedTombs } else { tombs[kind] = nil }
        }

        // A playlist whose folder no longer exists goes to the top level. Otherwise a folder deleted on one
        // device would hide its playlists on every device.
        let liveFolders = Set((out["folders"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
        if let playlists = out["playlists"]?.arrayValue {
            out["playlists"] = .array(playlists.map { item in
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
            out["conflicts"] = .array(conflicts.sorted { conflictKey($0) < conflictKey($1) })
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
    static func canonicalBytes(_ data: Data) -> Data? {
        (try? SyncJSON.parse(data))?.canonicalData
    }

    /// The document with the Now Playing playlist and its setlist removed.
    private static func withoutNowPlaying(_ obj: [String: SyncJSON]) -> [String: SyncJSON] {
        var out = obj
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

    /// Both sides have the id. Returns the in-place winner (nil only if nothing to keep), the
    /// losing version when the two genuinely conflict, and the device that wrote the loser.
    private static func resolveBoth(base: SyncJSON?, local: SyncJSON, cloud: SyncJSON,
                                    localDevice: String, cloudDevice: String)
        -> (winner: SyncJSON?, loser: SyncJSON?, loserDevice: String?) {
        let lk = contentKey(local), ck = contentKey(cloud)
        // Same content (bookkeeping may differ): keep the newer stamp, so both sides agree.
        if lk == ck { return (isNewer(local, than: cloud) ? local : cloud, nil, nil) }

        if let base {
            let bk = contentKey(base)
            let localChanged = lk != bk, cloudChanged = ck != bk
            // A copy OLDER than the base cannot be a newer edit: it is a stale re-save (an old build
            // that never saw the base's edit). The base-side version stays, and the stale copy is kept as a
            // conflict rather than dropped, so nothing is lost even if a device clock is wrong.
            if localChanged && !cloudChanged {
                if updatedAt(local) < updatedAt(base) { return (cloud, local, localDevice) }
                return (local, nil, nil)
            }
            if cloudChanged && !localChanged {
                if updatedAt(cloud) < updatedAt(base) { return (local, cloud, cloudDevice) }
                return (cloud, nil, nil)
            }
        }
        // Both changed (or no base to tell): conflict. The newer version stays in place; ties
        // are broken by canonical content so both devices choose the same one.
        let localWins = isNewer(local, than: cloud)
        if localWins {
            return (local, cloud, cloudDevice)
        } else {
            return (cloud, local, localDevice)
        }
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
