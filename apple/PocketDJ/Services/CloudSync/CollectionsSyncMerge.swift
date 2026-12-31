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

    /// Canonical bytes: sorted keys, compact. The same text gives the same bytes; two spellings of one accented letter
    /// compare equal in Swift but keep their own bytes. Written directly: JSONEncoder takes
    /// several times as long on a real library. A number JSON cannot hold (NaN, infinity) gives empty bytes.
    var canonicalData: Data {
        var out: [UInt8] = []
        out.reserveCapacity(4096)
        guard write(into: &out) else { return Data() }
        return Data(out)
    }

    private func write(into out: inout [UInt8]) -> Bool {
        switch self {
        case .null: out.append(contentsOf: "null".utf8)
        case .bool(let b): out.append(contentsOf: (b ? "true" : "false").utf8)
        case .number(let n):
            guard n.isFinite else { return false }
            if n == n.rounded(), abs(n) < 9_007_199_254_740_992 { out.append(contentsOf: String(Int64(n)).utf8) }
            else { out.append(contentsOf: "\(n)".utf8) }
        case .string(let s): Self.write(s, into: &out)
        case .array(let a):
            out.append(0x5B)
            var first = true
            for v in a {
                if first { first = false } else { out.append(0x2C) }
                guard v.write(into: &out) else { return false }
            }
            out.append(0x5D)
        case .object(let o):
            out.append(0x7B)
            var first = true
            // By bytes, not String's `<`: with mixed spellings of accented letters that order was seen to vary between runs.
            for (k, v) in o.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
                if first { first = false } else { out.append(0x2C) }
                Self.write(k, into: &out)
                out.append(0x3A)
                guard v.write(into: &out) else { return false }
            }
            out.append(0x7D)
        }
        return true
    }

    private static let hex = Array("0123456789abcdef".utf8)
    private static func write(_ s: String, into out: inout [UInt8]) {
        out.append(0x22)
        for c in s.utf8 {
            switch c {
            case 0x22, 0x5C: out.append(0x5C); out.append(c)
            case 0..<0x20: out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30, hex[Int(c >> 4)], hex[Int(c & 15)]])
            default: out.append(c)
            }
        }
        out.append(0x22)
    }

    static func parse(_ data: Data) throws -> SyncJSON {
        // JSONSerialization drops a byte-order mark at the start of a string, which would change a name. Such a document is
        // rare, so it takes the slow exact path.
        if Self.byteOrderMarks.contains(where: { data.range(of: $0) != nil }) {
            return try JSONDecoder().decode(SyncJSON.self, from: data)
        }
        return try value(JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    private static let byteOrderMarks = [Data([0xEF, 0xBB, 0xBF]), Data("\\ufeff".utf8), Data("\\uFEFF".utf8)]

    private static func value(_ any: Any) throws -> SyncJSON {
        switch any {
        case let s as String:
            var native = s
            native.makeContiguousUTF8()
            return .string(native)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            // A number with many digits arrives as a decimal, and its doubleValue can be off in the last digit.
            // Reading its text gives the exact double that was written.
            if n is NSDecimalNumber, let d = Double(n.stringValue) { return .number(d) }
            return .number(n.doubleValue)
        case let a as [Any]: return .array(try a.map(value))
        case let o as [String: Any]:
            var out: [String: SyncJSON] = [:]
            out.reserveCapacity(o.count)
            for (k, v) in o {
                var key = k
                key.makeContiguousUTF8()
                out[key] = try value(v)
            }
            return .object(out)
        case is NSNull: return .null
        default: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unsupported JSON value"))
        }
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

    /// Key of the explicit member removal records in the document (see MemberLedger).
    static let memberRecordsKey = "memberRecords"
    /// Key of this device's applied set (decision c): the list members this device last applied, per list scope, tagged with the
    /// device id. Removals are derived from it, never from the base copy. Stripped from every outgoing copy (see `outgoing`).
    static let appliedMembersKey = "appliedMembers"
    /// The ledger scope of a playlist's own record (the playlist delete record is at scope "playlists", id = playlist).
    static let memberScopeKind = "playlists"
    /// A removal record older than this is pruned; a pruned record means the member is kept.
    static let memberRecordRetentionMs: Double = 180 * 24 * 60 * 60 * 1000

    /// Explicit member removal records (decision b). A list member (song, album, pocket, node, or a string id)
    /// leaves a playlist only by a record `present == false`. A missing member is never a removal by itself, so an
    /// older build's stale copy, or a copy that lost a member, cannot remove one. Records are written only by
    /// `mergeArrays`, from this device's base versus its own local copy. Each scope is a path such as
    /// "playlists/<id>/songIds"; each member has a revision: a higher revision wins, and a tie keeps the member.
    final class MemberLedger {
        struct Record: Equatable {
            var rev: Int
            var present: Bool
            var at: Double
            /// Delete records only: the member keys the deleter held (see memberKeys).
            var seen: [String]? = nil
            /// A delete this device made that its next merge has not finished yet (see finishUnfinishedDeletes).
            var unfinished: Bool = false
            /// The time this item was last restored (kind records only; see reviveInSyncLedger). Kept across writes.
            var restoredAt: Double? = nil

            /// Two copies of one member's record, joined the same way whichever is read first. A higher revision wins; at the same
            /// revision a present record beats a removal; at the same revision and presence the join keeps the latest time, the
            /// union of the seen members, unfinished only when both are, and the latest restore time. No record's order matters.
            static func joined(_ a: Record, _ b: Record) -> Record {
                var winner: Record
                if a.rev != b.rev {
                    winner = a.rev > b.rev ? a : b
                } else if a.present != b.present {
                    winner = a.present ? a : b
                } else {
                    winner = a
                    winner.at = max(a.at, b.at)
                    winner.seen = (a.seen == nil && b.seen == nil) ? nil : Array(Set((a.seen ?? []) + (b.seen ?? []))).byteSorted()
                    winner.unfinished = a.unfinished && b.unfinished
                }
                winner.restoredAt = [a.restoredAt, b.restoredAt].compactMap { $0 }.max()
                return winner
            }
        }

        private(set) var records: [String: [String: Record]] = [:]
        let nowMs: Double
        /// This device's applied set by list scope (see appliedSet). nil when there is none (first run, a foreign or unreadable
        /// tag): no removal is derived then. The one place a removal is derived is `derivedRemovals`.
        var applied: [String: Set<String>]?

        init(nowMs: Double, applied: [String: Set<String>]? = nil) {
            self.nowMs = nowMs
            self.applied = applied
        }

        /// Whether this device applied the member under `scope`.
        func appliedHas(_ scope: String, _ key: String) -> Bool { applied?[scope]?.contains(key) ?? false }

        /// The applied scopes under a prefix (an entity's own scopes, for example "playlists/<id>/").
        func appliedScopes(prefix: String) -> [String] { (applied ?? [:]).keys.filter { $0.hasPrefix(prefix) }.sorted() }

        /// The members this device applied under `scope` that its local copy no longer holds: the only removals derived on this
        /// device. Empty when there is no applied set. The base copy is never consulted.
        func derivedRemovals(_ scope: String, isLocal: (String) -> Bool) -> [String] {
            guard let keys = applied?[scope] else { return [] }
            return keys.filter { !isLocal($0) }.sorted()
        }

        func record(_ scope: String, _ id: String) -> Record? { records[scope]?[id] }

        /// Takes one document's records. Per member the records are joined (see Record.joined), so the result does not depend on
        /// the order the documents are read in.
        func absorb(_ v: SyncJSON?) {
            guard let scopes = v?.objectValue else { return }
            for (scope, members) in scopes {
                guard let members = members.objectValue else { continue }
                for (id, raw) in members {
                    // A record with a rev that is not a whole number in range, or a time that is not finite, is skipped.
                    guard let o = raw.objectValue, let revN = o["rev"]?.numberValue, revN.isFinite,
                          revN == revN.rounded(), abs(revN) <= 1e15, let at = o["at"]?.numberValue, at.isFinite,
                          case .bool(let present)? = o["present"] else { continue }
                    let seen = (o["seenMembers"]?.arrayValue ?? []).compactMap(\.stringValue)
                    var unfinished = false
                    if case .bool(let u)? = o["unfinished"] { unfinished = u }
                    var restoredAt: Double? = nil
                    if let r = o["restoredAt"]?.numberValue, r.isFinite { restoredAt = r }
                    let rec = Record(rev: Int(revN), present: present, at: at, seen: o["seenMembers"] == nil ? nil : seen,
                                     unfinished: unfinished, restoredAt: restoredAt)
                    if let cur = record(scope, id) { records[scope, default: [:]][id] = Record.joined(cur, rec) }
                    else { records[scope, default: [:]][id] = rec }
                }
            }
        }

        /// Writes a record at an explicit revision (a playlist revived over its tombstone: tombstone rev + 1).
        func put(_ scope: String, _ id: String, present: Bool, rev: Int, seen: [String]? = nil, at: Double? = nil,
                 unfinished: Bool = false, restoredAt: Double? = nil) {
            records[scope, default: [:]][id] = Record(rev: rev, present: present, at: at ?? nowMs, seen: seen,
                                                      unfinished: unfinished, restoredAt: restoredAt)
        }

        /// Writes a record for a member at the next revision (highest seen + 1). Never derived from a clock.
        func write(_ scope: String, _ id: String, present: Bool) {
            let rev = (record(scope, id)?.rev ?? 0) + 1
            records[scope, default: [:]][id] = Record(rev: rev, present: present, at: nowMs)
        }

        /// A member whose removal record says it is gone (a present record at a higher revision undoes it).
        func isRemoved(_ scope: String, _ key: String) -> Bool { record(scope, key)?.present == false }

        func prune(before cutoff: Double) {
            for scope in Array(records.keys) {
                let kept = (records[scope] ?? [:]).filter { CollectionsSyncMerge.keepsStamp($0.value.at, cutoff: cutoff) }
                records[scope] = kept.isEmpty ? nil : kept
            }
        }

        /// The records as the document's `memberRecords` object, or nil when there are none.
        func json() -> SyncJSON? {
            var scopes: [String: SyncJSON] = [:]
            for (scope, members) in records where !members.isEmpty {
                var m: [String: SyncJSON] = [:]
                for (id, r) in members {
                    var o: [String: SyncJSON] = ["rev": .number(Double(r.rev)), "present": .bool(r.present), "at": .number(r.at)]
                    if let seen = r.seen { o["seenMembers"] = .array(seen.byteSorted().map { .string($0) }) }
                    if r.unfinished { o["unfinished"] = .bool(true) }
                    if let ra = r.restoredAt { o["restoredAt"] = .number(ra) }
                    m[id] = .object(o)
                }
                scopes[scope] = .object(m)
            }
            return scopes.isEmpty ? nil : .object(scopes)
        }
    }

    /// Top-level fields the merge owns. Anything else at the top level is carried through from
    /// the local side, then the cloud side, for fields this build does not know.
    static let ownedTopLevelKeys: Set<String> = [
        "schemaVersion", "pockets", "playlists", "setlists", "folders",
        "lastAddTarget", "recentAddTargets", "tombstones", "conflicts", "memberRecords", appliedMembersKey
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
        /// The stable id of the device running the merge: the tag of its applied set. Nil uses `localDevice`.
        var deviceId: String? = nil
    }

    struct Output: Sendable {
        var document: SyncJSON
        /// Conflicts that were newly recorded by this merge (already deduplicated).
        var newConflicts: Int
        /// The merged copy as it would leave this device, and the cloud copy it is compared with (as parsed).
        var outgoingDocument: SyncJSON
        var cloudDocument: SyncJSON?
        var nowMs: Double

        /// True when the merged copy's comparable bytes differ from the cloud copy's (expired entries count as absent).
        var differsFromCloud: Bool {
            let mine = CollectionsSyncMerge.comparable(outgoingDocument, nowMs: nowMs).canonicalData
            let theirs = cloudDocument.map { CollectionsSyncMerge.comparable(CollectionsSyncMerge.outgoing($0), nowMs: nowMs).canonicalData }
            return mine != (theirs ?? Data())
        }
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
            tombs[kind] = (tombs[kind] ?? [:]).filter { CollectionsSyncMerge.keepsStamp($0.value, cutoff: cutoff) }
        }

        let tag = context.deviceId ?? context.localDevice
        let ledger = MemberLedger(nowMs: context.nowMs, applied: appliedSet(localObj[appliedMembersKey], device: tag))
        ledger.absorb(baseObj?[memberRecordsKey])
        ledger.absorb(localObj[memberRecordsKey])
        ledger.absorb(cloudObj[memberRecordsKey])
        ledger.prune(before: context.nowMs - memberRecordRetentionMs)
        // This device's own unfinished deletes are finished here, from its base, before anything is pushed.
        let localRecords = MemberLedger(nowMs: context.nowMs)
        localRecords.absorb(localObj[memberRecordsKey])
        finishUnfinishedDeletes(local: localObj, ledger: ledger, localRecords: localRecords)

        var out: [String: SyncJSON] = [:]

        // Carry through fields this build does not know: local first, then cloud fills gaps.
        for (k, v) in cloudObj where !ownedTopLevelKeys.contains(k) { out[k] = v }
        for (k, v) in localObj where !ownedTopLevelKeys.contains(k) { out[k] = v }

        out[writerMarkerKey] = .number(Double(writerFormat))
        out["schemaVersion"] = .number(max(numberOf(localObj["schemaVersion"]) ?? 0,
                                           numberOf(cloudObj["schemaVersion"]) ?? 0))

        // Union of both sides' conflict lists, deduplicated: the same losing version recorded on
        // both devices is one conflict, not two. Entries with one key are joined by preferredConflict (settled beats open),
        // so the result does not depend on which side is local.
        var joined: [String: SyncJSON] = [:]
        for entry in conflictList(localObj["conflicts"]) + conflictList(cloudObj["conflicts"]) {
            let k = conflictKey(entry)
            joined[k] = joined[k].map { preferredConflict($0, entry) } ?? entry
        }
        var conflicts: [SyncJSON] = []
        var conflictKeys = Set<String>()
        for k in joined.keys.byteSorted() {
            conflictKeys.insert(k)
            if let entry = joined[k] { conflicts.append(entry) }
        }
        var newConflicts = 0
        // The playlists' folds: a setlist whose playlist folded into a survivor follows it (decided below, in the setlists pass).
        let playlistFolds = foldTargets(conflicts, kind: "playlists", nowMs: context.nowMs, ledger: ledger, tombstones: tombs)

        // Playlists are merged before setlists, so a surviving playlist is known when its setlists are decided.
        var keptPlaylistIds = Set<String>()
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
                    // A local-only copy is checked against the base as if the cloud still held the base: this device's own
                    // member removals are derived here, so a cloud copy that lacks the entity cannot hide them.
                    var kept = x
                    // With no base, the applied set still says what this device applied under this entity, so its removals are
                    // derived too (seed 346: a copy another device's old build dropped from the cloud, then removed here).
                    if l != nil, b != nil || !ledger.appliedScopes(prefix: "\(kind)/\(id)/").isEmpty {
                        // The stand-in cloud copy carries the local copy's bookkeeping, so the stamps stay as they are.
                        var standIn = (b ?? x).objectValue ?? [:]
                        for k in bookkeepingKeys { standIn[k] = x.objectValue?[k] }
                        // Merged directly (not through resolveBoth): the stand-in is unchanged from the base, so no stale rule
                        // applies, and the local copy's fields and members are kept as they are.
                        let (fields, _) = mergeObjects(base: b?.objectValue, local: x.objectValue ?? [:],
                                                       cloud: standIn, localWins: true, trust: trust,
                                                       scope: "\(kind)/\(id)", ledger: ledger)
                        kept = .object(fields)
                    }
                    // A playlist tombstone that recorded the members its deleter held: a copy with a member outside that
                    // set was never seen by the deleter, so it survives (and its records keep it alive against a
                    // re-written tombstone). A copy whose members were all seen goes through the edit check below.
                    // Playlists: the ledger decides. A present record means the playlist is live (a delete at a lower rev
                    // does not win). A delete record keeps the copy only if it holds a member its deleter never saw; that
                    // keep is written as a present record at rev + 1, so the delete cannot win again.
                    // A setlist whose playlist folded follows the fold here, before this decision: the tombstone is checked against
                    // the folded playlist's own delete record (the delete that folded it), and the survivor must be kept.
                    if kind == "setlists", let tomb, let rawPid = x.objectValue?["playlistId"]?.stringValue,
                       keptPlaylistIds.contains(followFold(rawPid, folds: playlistFolds, alive: keptPlaylistIds)),
                       ledger.record("playlists", rawPid)?.at == tomb {
                        // Tombstoned by the same delete that kept its playlist (the time matches the playlist's delete record).
                        keep = kept
                        mergedTombs[id] = nil
                    } else if deleteRecordKinds.contains(kind), let rec = ledger.record(kind, id) {
                        if rec.present {
                            // A present record is the device's own revive (or a later re-add): the playlist is live.
                            keep = kept
                            mergedTombs[id] = nil
                        } else if !memberKeys(kind: kind, kept).subtracting(Set(rec.seen ?? [])).isEmpty {
                            // An unseen member keeps the playlist; the keep is written as a present record at rev + 1.
                            ledger.put(kind, id, present: true, rev: rec.rev + 1, at: rec.at, restoredAt: rec.restoredAt)
                            keep = kept
                            mergedTombs[id] = nil
                        } else if recentRestoreAt(rec, nowMs: context.nowMs) != nil {
                            // The delete record decides against a copy restored within the window: the copy goes to conflicts.
                            let entry = deleteEntry(kind: kind, id: id, rev: rec.rev, at: rec.at, payload: kept)
                            if conflictKeys.insert(conflictKey(entry)).inserted {
                                conflicts.append(entry)
                                newConflicts += 1
                            }
                        }
                        // Otherwise the delete record decides: keep stays nil.
                    } else if let tomb {
                        let edited: Bool
                        // Without a base, a copy from a current build counts as edited (kept): a re-add or
                        // restore after a deletion must survive, and setlists carry no updatedAt to tell them
                        // apart. An unmarked (older build) copy cannot be told from a stale one: not an edit.
                        if let b { edited = contentKey(x) != contentKey(b) }
                        else { edited = (l != nil ? trust.local : trust.cloud) }
                        if edited {
                            keep = kept
                            mergedTombs[id] = nil
                        } else {
                            keep = nil
                        }
                    } else {
                        keep = kept
                    }

                case (let x?, let y?):
                    let (merged, loser, loserDevice) = resolveBoth(
                        base: b, local: x, cloud: y, localDevice: context.localDevice,
                        cloudDevice: context.cloudDevice, trust: trust,
                        scope: "\(kind)/\(id)", ledger: ledger)
                    // A playlist delete record still decides when both sides hold the copy (an old build re-saved it):
                    // a copy whose members were all seen by the deleter stays deleted; an unseen member revives it.
                    var deleted = false
                    if deleteRecordKinds.contains(kind), let rec = ledger.record(kind, id), !rec.present {
                        if memberKeys(kind: kind, merged).subtracting(Set(rec.seen ?? [])).isEmpty {
                            deleted = true
                        } else {
                            ledger.put(kind, id, present: true, rev: rec.rev + 1, at: rec.at, restoredAt: rec.restoredAt)
                            mergedTombs[id] = nil
                        }
                    } else {
                        mergedTombs[id] = nil
                    }
                    if deleted {
                        // Stays deleted: no keep, and the tombstone stays. A delete that beats a restore made within the
                        // retention window keeps the deleted copy in conflicts, so it can be recovered.
                        if let rec = ledger.record(kind, id), recentRestoreAt(rec, nowMs: context.nowMs) != nil {
                            let entry = deleteEntry(kind: kind, id: id, rev: rec.rev, at: rec.at, payload: merged)
                            if conflictKeys.insert(conflictKey(entry)).inserted {
                                conflicts.append(entry)
                                newConflicts += 1
                            }
                        }
                    } else {
                    keep = withMaxedBookkeeping(merged, x, y)
                    if let loser, let loserDevice {
                        // The losing version is not discarded — it becomes a conflict entry,
                        // unless an identical one is already recorded.
                        let entry = conflictEntry(kind: kind, id: id, payload: loser)
                        if conflictKeys.insert(conflictKey(entry)).inserted {
                            conflicts.append(entry)
                            newConflicts += 1
                        }
                    }
                    }
                }

                if deleteRecordKinds.contains(kind), let k = keep {
                    keep = applyRemovals(k, scope: "\(kind)/\(id)", ledger: ledger)
                }
                // A removed chapter keeps the members its deleter never saw: they move to the previous chapter. The stale copy of
                // the chapter goes to conflicts, so nothing is lost even when no chapter can take the member.
                if kind == "playlists", let k = keep {
                    var sources: [(device: String, playlist: SyncJSON)] = []
                    if let l { sources.append((context.localDevice, l)) }
                    if let c { sources.append((context.cloudDevice, c)) }
                    let (reseated, entries) = reseatUnseenChapterMembers(k, sources: sources, playlistId: id, ledger: ledger)
                    keep = reseated
                    for entry in entries {
                        if conflictKeys.insert(conflictKey(entry)).inserted {
                            conflicts.append(entry)
                            newConflicts += 1
                        }
                    }
                }
                // A member this device still holds that a removal took away, inside an item restored within the last 180 days:
                // a small entry with the lost members only. No clock comparison (devices' clocks differ). A removed chapter's
                // members are the chapter path's business (they move), so they are not counted here.
                if deleteRecordKinds.contains(kind), let l, let kept = keep,
                   let restoredRec = ledger.record(kind, id), recentRestoreAt(restoredRec, nowMs: context.nowMs) != nil {
                    let keptSlots = memberSlots(kind: kind, id: id, kept)
                    let keptSet = Set(keptSlots.map { $0.scope + "|" + $0.key })
                    let keptKeys = Set(keptSlots.map(\.key))
                    let keptChapters = Set(keptSlots.filter { $0.scope == "\(kind)/\(id)/sequences" }.map(\.key))
                    let lost = memberSlots(kind: kind, id: id, l).compactMap { slot -> (scope: String, key: String, item: SyncJSON, after: String?, rev: Int, at: Double)? in
                        if let chapter = chapterKey(ofScope: slot.scope, kind: kind, id: id), !keptChapters.contains(chapter) {
                            // Inside a chapter the delete removed: the member is lost unless the merged playlist holds it again
                            // (reseat moved it to another chapter).
                            if keptKeys.contains(slot.key) { return nil }
                        } else if keptSet.contains(slot.scope + "|" + slot.key) {
                            return nil
                        }
                        // The entry carries the stamp and revision of the record that took the member: the chapter's delete
                        // for a member inside a removed chapter, the member's own record otherwise (never an older present one).
                        let rec: MemberLedger.Record?
                        if let chapter = chapterKey(ofScope: slot.scope, kind: kind, id: id), !keptChapters.contains(chapter) {
                            rec = ledger.record("\(kind)/\(id)/sequences", chapter) ?? ledger.record(kind, id)
                        } else {
                            rec = ledger.record(slot.scope, slot.key) ?? ledger.record(kind, id)
                        }
                        return (scope: slot.scope, key: slot.key, item: slot.item, after: slot.after,
                                rev: rec?.rev ?? 0, at: rec?.at ?? 0)
                    }
                    for entry in removalEntries(kind: kind, id: id, lost: lost) {
                        if conflictKeys.insert(conflictKey(entry)).inserted {
                            conflicts.append(entry)
                            newConflicts += 1
                        }
                    }
                }
                if let keep {
                    merged.append(keep)
                    mergedTombs[id] = nil
                    if kind == "playlists" { keptPlaylistIds.insert(id) }
                }
            }

            // Drop conflicts that now say the same thing as the in-place version.
            // One content key per merged entity, looked up by id.
            var currentContent: [String: String] = [:]
            for item in merged {
                if let id = item.objectValue?["id"]?.stringValue { currentContent[id] = contentKey(item) }
            }
            // Settled and `version` entries are kept whatever the place holds: a stale device must not reopen a settled clash.
            conflicts = conflicts.filter { entry in
                if let o = entry.objectValue, o["resolvedAt"] != nil || o["reason"]?.stringValue == "version" { return true }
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

        // Follow the folds (§7.2): after the entity pass, so the removals it derived saw the references as they were. The rewrite
        // only ever points at a survivor, so it cannot ping-pong between devices.
        let pocketFolds = foldTargets(conflicts, kind: "pockets", nowMs: context.nowMs, ledger: ledger, tombstones: tombs)
        followFolds(&out, playlistFolds: playlistFolds, pocketFolds: pocketFolds, ledger: ledger)

        let tombObject = tombstoneObject(tombs)
        if !tombObject.isEmpty { out["tombstones"] = .object(tombObject) } else { out["tombstones"] = nil }
        conflicts = settleConflicts(conflicts, out: out, nowMs: context.nowMs)
        if !conflicts.isEmpty {
            out["conflicts"] = .array(conflicts.map { (conflictKey($0), $0) }
                .sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }.map { $0.1 })
        } else {
            out["conflicts"] = nil
        }

        // Member removal records are written by the entity merge above, so they are read after it.
        if let records = ledger.json() { out[memberRecordsKey] = records }
        // This merge's applied set: what the applied document holds, tagged with this device. It rides in the local document
        // (written with it) and never in the outgoing copy.
        out[appliedMembersKey] = appliedObject(of: .object(out), device: tag)
        let merged = SyncJSON.object(out)
        // The comparison is computed on demand (tests); the service compares its own bytes, so a pass does not pay for it.
        return Output(document: merged, newConflicts: newConflicts, outgoingDocument: outgoing(merged),
                      cloudDocument: cloud, nowMs: context.nowMs)
    }

    /// Canonical bytes of one cloud or local copy for the merge. Parsed and re-serialized (key order and
    /// formatting never count as edits), but nothing is dropped: fields and node kinds this build does not
    /// recognize survive the merge. A typed decode/encode here would strip them.
    /// A document written by a NEWER schema returns nil: this build does not merge or push a shape it does not
    /// know, so the sync pass defers it.
    /// True when a copy holds no collection content: every collection array is empty, the tombstones hold no deletion, and any
    /// other array or object this build does not know counts as content (fail safe). Scalars and the derived keys (schema,
    /// format, applied set, restore stamp) are not content. Unparseable bytes are not empty.
    static func holdsNoCollections(_ payload: Data) -> Bool {
        guard let root = try? SyncJSON.parse(payload), case .object(let doc) = root else { return false }
        let derived: Set<String> = ["schemaVersion", "syncFormat", "appliedMembers", "restoredAt", "writerBuild"]
        for (key, value) in doc where !derived.contains(key) {
            switch value {
            case .array(let items):
                // The Now Playing setlist is per-session scratch, so it does not count (see CollectionsStore.holdsNoCollections).
                if key == "setlists" {
                    let real = items.filter { item in
                        let fields = item.objectValue ?? [:]
                        return fields["id"]?.stringValue != nowPlayingSetlistId
                            && fields["playlistId"]?.stringValue != nowPlayingPlaylistId
                    }
                    if !real.isEmpty { return false }
                } else if !items.isEmpty {
                    return false
                }
            case .object(let members):
                if key == "tombstones" {
                    for kind in members.values {
                        guard case .object(let deletions) = kind, deletions.isEmpty else { return false }
                    }
                } else if !members.isEmpty {
                    return false
                }
            default:
                continue
            }
        }
        return true
    }

    /// The items of a copy this build reads whole, as bytes: each playlist, pocket and setlist that its own typed round trip
    /// keeps exactly. An item a newer build wrote with a field this build drops is left out, so a partial restore never shows
    /// a copy that the next merge would reduce. Nil when no item is readable.
    static func readablePartBytes(_ payload: Data) -> Data? {
        guard let root = try? SyncJSON.parse(payload), case .object(var doc) = root else { return nil }
        let lists = ["pockets", "playlists", "setlists", "folders"]
        var kept = 0
        for key in ["pockets", "playlists", "setlists"] {
            guard case .array(let items)? = doc[key] else { continue }
            var readable: [SyncJSON] = []
            for item in items {
                var single = doc
                for other in lists { single[other] = .array([]) }
                single[key] = .array([item])
                if !typedRoundTripLoses(.object(single)) { readable.append(item) }
            }
            doc[key] = .array(readable)
            kept += readable.count
        }
        return kept > 0 ? SyncJSON.object(doc).canonicalData : nil
    }

    /// Whether this build's typed model would lose anything in `document` (item 6). The store applies a merged
    /// document through `CollectionsDocument`, which drops every field and node kind it does not know. A document
    /// that does not survive that round trip is deferred: it is neither applied locally nor pushed, so an unknown
    /// field or node written by a newer build is never lost to an older build's edit. The check is a subset test:
    /// every key and value in `document` must come back from the typed round trip. Nulls and the writer marker are
    /// not compared. Throws or a dropped array element (a playlist the lossy decoder skipped) count as a loss.
    static func typedRoundTripLoses(_ document: SyncJSON) -> Bool {
        guard let typed = try? JSONDecoder().decode(CollectionsDocument.self, from: document.canonicalData),
              let encoded = try? CollectionsCodec.encode(typed),
              let back = try? SyncJSON.parse(encoded) else { return true }
        return !isSubset(document, of: back, top: true)
    }

    private static func isSubset(_ a: SyncJSON, of b: SyncJSON, top: Bool) -> Bool {
        switch a {
        case .null:
            return true
        case .object(let o):
            guard case .object(let p) = b else { return false }
            for (k, v) in o {
                if case .null = v { continue }
                if top && k == writerMarkerKey { continue }
                if top && k == "schemaVersion" { continue }
                guard let w = p[k], isSubset(v, of: w, top: false) else { return false }
            }
            return true
        case .array(let xs):
            guard case .array(let ys) = b, xs.count == ys.count else { return false }
            return zip(xs, ys).allSatisfy { isSubset($0.0, of: $0.1, top: false) }
        default:
            return a == b
        }
    }

    /// A copy in the merge's canonical form: the bytes it is written as, and the value it was parsed to. The merge uses the value
    /// directly, so a copy is parsed once; `bytes` is what `localChanged` compares against.
    struct NormalizedCopy: Sendable {
        let bytes: Data
        let json: SyncJSON
    }

    /// Parses a copy and gives its canonical bytes with the value they were made from. No schema check (the seam's default).
    static func parsedCopy(_ data: Data) -> NormalizedCopy? {
        guard let json = try? SyncJSON.parse(data) else { return nil }
        return NormalizedCopy(bytes: json.canonicalData, json: json)
    }

    /// The collections form of a copy: `parsedCopy`, refused when the copy is written by a newer schema or its canonical bytes are
    /// empty (a value that does not encode). nil means the copy is unreadable.
    static func normalized(_ data: Data) -> NormalizedCopy? {
        guard let copy = parsedCopy(data), !copy.bytes.isEmpty else { return nil }
        if let v = copy.json.objectValue?["schemaVersion"]?.numberValue, v > Double(collectionsSchemaVersion) { return nil }
        return copy
    }

    static func canonicalBytes(_ data: Data) -> Data? { normalized(data)?.bytes }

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
                                    localDevice: String, cloudDevice: String, trust: Trust,
                                    scope: String, ledger: MemberLedger)
        -> (merged: SyncJSON, loser: SyncJSON?, loserDevice: String?) {
        if base == nil, contentEqual(local, cloud) {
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
            // A side with no updatedAt (a shipped build drops the setlist field on re-save) is never stale: the stamp is only
            // compared when the side and the base both carry it. Otherwise every such side reads as 0, which is the pre-stamp rule.
            let staleCloud = cloudChanged && carriesUpdatedAt(cloud) && carriesUpdatedAt(base) && updatedAt(cloud) < updatedAt(base)
            let staleLocal = localChanged && carriesUpdatedAt(local) && carriesUpdatedAt(base) && updatedAt(local) < updatedAt(base)
            if staleCloud && !staleLocal {
                let (fields, _) = mergeObjects(base: base.objectValue, local: local.objectValue ?? [:],
                                               cloud: keepingBaseScalars(cloud, base: base).objectValue ?? [:],
                                               localWins: true, trust: Trust(local: trust.local, cloud: false),
                                               scope: scope, ledger: ledger)
                return (.object(fields), cloud, cloudDevice)
            }
            if staleLocal && !staleCloud {
                let (fields, _) = mergeObjects(base: base.objectValue, local: keepingBaseScalars(local, base: base).objectValue ?? [:],
                                               cloud: cloud.objectValue ?? [:],
                                               localWins: false, trust: Trust(local: false, cloud: trust.cloud),
                                               scope: scope, ledger: ledger)
                return (.object(fields), local, localDevice)
            }
        }
        // Three-way merge of the members and fields. Only a real scalar clash (both sides changed the same
        // field to different values) is a conflict; additions from both sides always stay.
        let (fields, clash) = mergeObjects(base: base?.objectValue, local: local.objectValue ?? [:],
                                           cloud: cloud.objectValue ?? [:], localWins: localWins,
                                           trust: trust, scope: scope, ledger: ledger)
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
                                     trust: Trust, scope: String, ledger: MemberLedger) -> ([String: SyncJSON], Bool) {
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
            let (value, c) = merge3(base: base?[k], local: local[k], cloud: cloud[k], localWins: localWins,
                                    trust: trust, scope: scope + "/" + k, ledger: ledger)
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

    /// Three-way merge of one value. Member lists (arrays) are merged by identity with explicit removal
    /// records (see mergeArrays). Other values: a side whose copy is unmarked (`trust` false) never removes a
    /// value it lacks; the other side's value is kept.
    private static func merge3(base: SyncJSON?, local: SyncJSON?, cloud: SyncJSON?,
                               localWins: Bool, trust: Trust, scope: String, ledger: MemberLedger)
        -> (value: SyncJSON?, clash: Bool) {
        let arrays = [base, local, cloud].allSatisfy { $0 == nil || $0?.arrayValue != nil }
        if arrays && (local != nil || cloud != nil) {
            let (items, clash) = mergeArrays(base: base?.arrayValue, local: local?.arrayValue ?? [],
                                             cloud: cloud?.arrayValue ?? [], localWins: localWins,
                                             trust: trust, scope: scope, ledger: ledger)
            return (.array(items), clash)
        }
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
            // Equal scalars are one value. Equal objects still merge, so a member removal inside them is derived.
            if l == c, l.objectValue == nil { return (l, false) }
            if case .object(let lo) = l, case .object(let co) = c {
                let (fields, clash) = mergeObjects(base: base?.objectValue, local: lo, cloud: co,
                                                   localWins: localWins, trust: trust, scope: scope, ledger: ledger)
                return (.object(fields), clash)
            }
            if let base {
                if l == base { return (c, false) }             // changed there only
                if c == base { return (l, false) }             // changed here only
            }
            return (localWins ? l : c, true)                   // both changed to different values
        }
    }

    /// Three-way merge of two member lists (decision b). An item is a member when its identity is present
    /// and not removed. A missing item is NEVER a removal by itself: it leaves only by a removal record, and
    /// a removal record is derived here, on this device, only when this device's own base had the item and its
    /// own local copy lost it. Undo/re-add: an item this device adds again after a removal record gets a higher
    /// revision and stays. Items present on both sides merge their values; one-side items keep their value.
    private static func mergeArrays(base: [SyncJSON]?, local: [SyncJSON], cloud: [SyncJSON],
                                    localWins: Bool, trust: Trust, scope: String, ledger: MemberLedger)
        -> (items: [SyncJSON], clash: Bool) {
        let lk = keyedItems(local), ck = keyedItems(cloud), bk = keyedItems(base ?? [])
        let lmap = Dictionary(lk, uniquingKeysWith: { a, _ in a })
        let cmap = Dictionary(ck, uniquingKeysWith: { a, _ in a })
        let bmap = Dictionary(bk, uniquingKeysWith: { a, _ in a })
        // Removals come from this device's applied set and nothing else (MemberLedger.derivedRemovals): a member it applied that
        // its local copy no longer holds is a removal made here. The base copy is used for field comparisons only.
        if ledger.applied != nil {
            for k in ledger.derivedRemovals(scope, isLocal: { lmap[$0] != nil }) where !ledger.isRemoved(scope, k) {
                ledger.write(scope, k, present: false)
            }
            for k in lmap.keys where !ledger.appliedHas(scope, k) && ledger.isRemoved(scope, k) {
                // Added here again after a removal record: a higher revision, so the member stays.
                ledger.write(scope, k, present: true)
            }
        }
        var keep: [String: SyncJSON] = [:]
        var clash = false
        for k in Set(lmap.keys).union(cmap.keys) {
            let l = lmap[k], c = cmap[k], b = bmap[k]
            let present = ledger.record(scope, k) != nil ? !ledger.isRemoved(scope, k) : (l != nil || c != nil)
            guard present else { continue }
            if let l, let c {
                if case .object(let lo) = l, case .object(let co) = c,
                   let ln = lo["nodeId"]?.stringValue, let cn = co["nodeId"]?.stringValue, ln != cn {
                    // The same song or album with a regenerated nodeId (Apple Music): the winner's copy, no clash.
                    keep[k] = localWins ? l : c
                } else {
                    let (value, cl) = merge3(base: b, local: l, cloud: c, localWins: localWins, trust: trust,
                                             scope: scope + "/" + k, ledger: ledger)
                    if let value { keep[k] = value }
                    clash = clash || cl
                }
            } else if let value = l ?? c {
                keep[k] = value
            }
        }
        let winnerOrder = (localWins ? lk : ck).map { $0.key }
        let otherOrder = (localWins ? ck : lk).map { $0.key }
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

    /// The song or album an item refers to, if any. Kept for callers that need the content id of a node.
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

    /// Stable identity of a list item: its song/album/pocket id first (so an Apple Music item regenerated with a
    /// new nodeId is still the same member), then its nodeId or id, then its value.
    private static func identity(_ v: SyncJSON) -> String {
        if case .object(let o) = v {
            for field in ["songId", "albumId", "pocketId", "childPocketId", "nodeId", "id"] {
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

    private static func carriesUpdatedAt(_ v: SyncJSON) -> Bool { numberOf(v.objectValue?["updatedAt"]) != nil }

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

    /// The applied set of a document, when it is tagged with `device`. A missing, unreadable or another device's tag is nil: no
    /// removal is derived from it.
    static func appliedSet(_ v: SyncJSON?, device: String) -> [String: Set<String>]? {
        guard let o = v?.objectValue, o["device"]?.stringValue == device, let scopes = o["scopes"]?.objectValue else { return nil }
        var out: [String: Set<String>] = [:]
        for (scope, keys) in scopes { out[scope] = Set((keys.arrayValue ?? []).compactMap(\.stringValue)) }
        return out
    }

    /// The applied set for a document: every list member of every entity, per list scope, tagged with `device`.
    /// This build's number (CFBundleVersion), stamped into the applied set. Nil when the bundle's version is not a whole number.
    /// A var only so the trust tests can pin it; the app never assigns it.
    static var writerBuild: Int? = Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "")

    static func appliedObject(of document: SyncJSON, device: String) -> SyncJSON {
        var scopes: [String: [String]] = [:]
        for kind in entityKinds {
            for item in document.objectValue?[kind]?.arrayValue ?? [] {
                guard let id = item.objectValue?["id"]?.stringValue else { continue }
                for (scope, key) in memberScopes(kind: kind, id: id, item) { scopes[scope, default: []].append(key) }
            }
        }
        let encoded = scopes.mapValues { SyncJSON.array($0.byteSorted().map { SyncJSON.string($0) }) }
        var fields: [String: SyncJSON] = ["device": .string(device), "scopes": .object(encoded),
                                          "schema": .number(Double(collectionsSchemaVersion)),
                                          "format": .number(Double(appliedSetFormatVersion))]
        if let writerBuild { fields["build"] = .number(Double(writerBuild)) }
        return .object(fields)
    }

    /// The copy that leaves this device (cloud, export): the document without the applied set.
    static func outgoing(_ document: SyncJSON) -> SyncJSON {
        guard case .object(var o) = document else { return document }
        o[appliedMembersKey] = nil
        return .object(o)
    }

    /// The member keys a playlist holds, in the merge's own keys (the identity and occurrence of each item in its
    /// list, as mergeArrays keys them). A delete record stores these as `seenMembers`.
    static func memberKeys(ofPlaylist playlist: SyncJSON) -> Set<String> {
        var out = Set<String>()
        func walk(_ v: SyncJSON) {
            for (field, value) in v.objectValue ?? [:] {
                guard let items = value.arrayValue else { continue }
                for (key, item) in keyedItems(items) {
                    if field == "children" { out.insert(key) }   // the members: songs, albums, pockets, nodes
                    walk(item)
                }
            }
        }
        walk(playlist)
        return out
    }

    /// Kinds whose delete record is a member ledger record (scope = the kind, id = the entity id): a playlist or a pocket.
    static let deleteRecordKinds = ["pockets", "playlists"]
    /// The member lists of a pocket (its songs, albums and child pockets). Keys are "field/<identity>#n".
    static let pocketMemberFields = ["songIds", "albumIds", "childPocketIds"]

    /// The member keys of one entity (a playlist or a pocket), as its delete record stores them in `seenMembers`.
    static func memberKeys(kind: String, _ entity: SyncJSON) -> Set<String> {
        kind == "pockets" ? memberKeys(ofPocket: entity) : memberKeys(ofPlaylist: entity)
    }

    static func memberKeys(ofPocket pocket: SyncJSON) -> Set<String> {
        var out = Set<String>()
        for field in pocketMemberFields {
            for (key, _) in keyedItems(pocket.objectValue?[field]?.arrayValue ?? []) { out.insert(field + "/" + key) }
        }
        return out
    }

    /// The member keys this device applied for one entity, in the form a delete record stores them (see memberKeys).
    static func appliedMemberKeys(kind: String, id: String, ledger: MemberLedger) -> Set<String> {
        var out = Set<String>()
        for scope in ledger.appliedScopes(prefix: "\(kind)/\(id)/") {
            let field = String(scope.split(separator: "/").last ?? "")
            for key in ledger.applied?[scope] ?? [] {
                if kind == "pockets" {
                    if scope == "\(kind)/\(id)/\(field)", pocketMemberFields.contains(field) { out.insert(field + "/" + key) }
                } else if field == "children" {
                    out.insert(key)
                }
            }
        }
        return out
    }

    /// The removals a delete did not sync: every member this device applied that the deleter's recorded keys do not hold, at its
    /// ledger scope. Derived from the applied set only (MemberLedger.derivedRemovals), never from the base copy.
    static func unsyncedRemovals(kind: String, id: String, ledger: MemberLedger, recorded: Set<String>)
        -> [(scope: String, key: String)] {
        var out: [(scope: String, key: String)] = []
        for scope in ledger.appliedScopes(prefix: "\(kind)/\(id)/") {
            let field = String(scope.split(separator: "/").last ?? "")
            let isMemberScope: Bool
            let tag: (String) -> String
            if kind == "pockets" {
                isMemberScope = scope == "\(kind)/\(id)/\(field)" && pocketMemberFields.contains(field)
                tag = { field + "/" + $0 }
            } else {
                isMemberScope = field == "children"
                tag = { $0 }
            }
            guard isMemberScope else { continue }
            for key in ledger.derivedRemovals(scope, isLocal: { recorded.contains(tag($0)) }) {
                out.append((scope: scope, key: key))
            }
        }
        return out.sorted { ($0.scope, $0.key) < ($1.scope, $1.key) }
    }

    /// Finishes this device's own unfinished deletes (written by deletePlaylist / deletePocket, which record only the
    /// member keys the local copy held: no base read on the delete). Runs in the merge, where the base is already loaded,
    /// before anything is pushed. Only records in this device's local copy are finished: a record that arrived from the
    /// cloud is never finished by another device. Once per delete: a finished record is written without the flag.
    private static func finishUnfinishedDeletes(local: [String: SyncJSON], ledger: MemberLedger, localRecords: MemberLedger) {
        for kind in deleteRecordKinds {
            let localIds = Set(indexById(local[kind]).keys)
            for (id, rec) in (localRecords.records[kind] ?? [:]).sorted(by: { $0.key < $1.key })
            where rec.unfinished && !rec.present {
                // Deleted, then revived on this device before the merge: the local copy is the entity again. The delete is
                // superseded (a present record at rev + 1). Removals are not derived: the copy as it is decides against base.
                if localIds.contains(id) {
                    ledger.put(kind, id, present: true, rev: (ledger.record(kind, id)?.rev ?? rec.rev) + 1, at: rec.at,
                               restoredAt: rec.restoredAt)
                    continue
                }
                // A delete record with no seen keys (not written by this build) derives nothing: it is only cleared.
                guard let recorded = rec.seen.map(Set.init) else { continue }
                var seen = recorded
                seen.formUnion(appliedMemberKeys(kind: kind, id: id, ledger: ledger))
                for removal in unsyncedRemovals(kind: kind, id: id, ledger: ledger, recorded: recorded) {
                    let r = (ledger.record(removal.scope, removal.key)?.rev ?? 0) + 1
                    ledger.put(removal.scope, removal.key, present: false, rev: r, at: localRecords.nowMs)
                }
                // Only the record this device wrote is finished. A higher record from another device stays as it arrived.
                if let cur = ledger.record(kind, id), cur.rev == rec.rev, !cur.present {
                    // Another deleter's seen members (already joined into cur) stay in the record.
                    let joinedSeen = seen.union(cur.seen ?? [])
                    ledger.put(kind, id, present: false, rev: rec.rev, seen: joinedSeen.byteSorted(), at: cur.at, unfinished: false,
                               restoredAt: cur.restoredAt)
                }
            }
        }
    }

    /// Applies every member removal record to a playlist copy, at any depth: an item whose ledger record says it was
    /// removed (present == false) is dropped. A surviving copy uses this so no known removal comes back.
    /// Every (scope, key) a removal record can name inside one entity: each keyed item of each array, at any depth,
    /// walked exactly as applyRemovals walks them. A restore revives all of them, so no kind of list (chapters, notes,
    /// songs, any list added later) can keep a removal the restored copy still holds.
    static func memberScopes(kind: String, id: String, _ entity: SyncJSON) -> [(scope: String, key: String)] {
        var out: [(scope: String, key: String)] = []
        func walk(_ v: SyncJSON, scope: String) {
            for (field, value) in v.objectValue ?? [:] {
                guard let items = value.arrayValue else { continue }
                let fieldScope = scope + "/" + field
                for (key, item) in keyedItems(items) {
                    out.append((scope: fieldScope, key: key))
                    walk(item, scope: fieldScope + "/" + key)
                }
            }
        }
        walk(entity, scope: "\(kind)/\(id)")
        return out
    }

    static func applyRemovals(_ playlist: SyncJSON, scope: String, ledger: MemberLedger) -> SyncJSON {
        guard case .object(var o) = playlist else { return playlist }
        for (field, value) in o {
            guard let items = value.arrayValue else { continue }
            let fieldScope = scope + "/" + field
            var kept: [SyncJSON] = []
            for (key, item) in keyedItems(items) {
                if ledger.isRemoved(fieldScope, key) { continue }
                kept.append(applyRemovals(item, scope: fieldScope + "/" + key, ledger: ledger))
            }
            o[field] = .array(kept)
        }
        return .object(o)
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

    /// Every list member of an entity: its scope ("kind/id/field/...", the chapter included), its key, the member itself and the
    /// key of the member before it in the same list. Walks every array at any depth, as memberScopes does. Sorted by scope and key,
    /// so the result does not depend on dictionary order.
    static func memberSlots(kind: String, id: String, _ entity: SyncJSON)
        -> [(scope: String, key: String, item: SyncJSON, after: String?)] {
        var out: [(scope: String, key: String, item: SyncJSON, after: String?)] = []
        func walk(_ v: SyncJSON, scope: String) {
            for (field, value) in v.objectValue ?? [:] {
                guard let items = value.arrayValue else { continue }
                let fieldScope = scope + "/" + field
                var previous: String? = nil
                for (key, item) in keyedItems(items) {
                    out.append((scope: fieldScope, key: key, item: item, after: previous))
                    previous = key
                    walk(item, scope: fieldScope + "/" + key)
                }
            }
        }
        walk(entity, scope: "\(kind)/\(id)")
        return out.sorted { ($0.scope, $0.key) < ($1.scope, $1.key) }
    }

    /// The chapter a member scope sits in ("nodeId:x#0" for "<kind>/<id>/sequences/nodeId:x#0/..."), or nil.
    static func chapterKey(ofScope scope: String, kind: String, id: String) -> String? {
        let prefix = "\(kind)/\(id)/sequences/"
        guard scope.hasPrefix(prefix) else { return nil }
        return String(scope.dropFirst(prefix.count).prefix { $0 != "/" })
    }

    /// A song with nothing beyond its song id (no note, repeat count or unknown field): its entry needs no copy.
    static func isPlainSong(_ item: SyncJSON, key: String) -> Bool {
        guard key.hasPrefix("songId:"), let fields = item.objectValue else { return false }
        return Set(fields.keys).isSubset(of: ["kind", "nodeId", "songId"])
    }

    /// Removal conflicts: one entry per lost member, keyed by collection, scope, member and revision. An entry holds only what
    /// the records and the document give (no device, no local time), so the same removal pulled on two devices is the same
    /// entry. A song entry carries no copy of the song (its key is the song id); a note or chapter carries its item (a chapter
    /// without its children).
    static func removalEntries(kind: String, id: String,
                               lost: [(scope: String, key: String, item: SyncJSON, after: String?, rev: Int, at: Double)]) -> [SyncJSON] {
        lost.sorted { ($0.scope, $0.key) < ($1.scope, $1.key) }.map { m in
            var o: [String: SyncJSON] = [
                "kind": .string(kind), "id": .string(id), "reason": .string("removal"),
                "rev": .number(Double(m.rev)), "at": .number(m.at),
                "scope": .string(m.scope), "key": .string(m.key),
                "after": m.after.map { SyncJSON.string($0) } ?? .null,
            ]
            if !isPlainSong(m.item, key: m.key) {
                var item = m.item
                if m.scope == "\(kind)/\(id)/sequences", var node = item.objectValue {
                    node["children"] = nil
                    item = .object(node)
                }
                o["item"] = item
            }
            return .object(o)
        }
    }

    /// A delete that beats a restore: the whole deleted copy, with the delete's revision and time (one entry per id and revision).
    static func deleteEntry(kind: String, id: String, rev: Int, at: Double, payload: SyncJSON) -> SyncJSON {
        .object(["kind": .string(kind), "id": .string(id), "at": .number(at),
                 "reason": .string("delete"), "rev": .number(Double(rev)), "payload": payload])
    }

    /// Settles the removal and delete conflicts against the merged result. Older than the retention window, an entry is pruned
    /// (this device's clock against the record's stamp). A removal member the merged result holds again is dropped. Entries with
    /// the same key are one entry: the one whose bytes sort first survives, so every device keeps the same one.
    static func settleConflicts(_ conflicts: [SyncJSON], out: [String: SyncJSON], nowMs: Double) -> [SyncJSON] {
        var slotCache: [String: Set<String>] = [:]
        func present(_ kind: String, _ id: String) -> Set<String> {
            let cacheKey = kind + "/" + id
            if let cached = slotCache[cacheKey] { return cached }
            let item = (out[kind]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == id }
            let set = Set((item.map { memberSlots(kind: kind, id: id, $0) } ?? []).map { $0.scope + "|" + $0.key })
            slotCache[cacheKey] = set
            return set
        }
        func liveIds(_ kind: String) -> Set<String> {
            Set((out[kind]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
        }
        // A removal or delete is born settled when a settlement of the same playlist was made at its stamp: it was this
        // screen's doing, so it is not asked again. The settlement's stamps are collected first, whatever their order.
        var settlements = Set<String>()
        for entry in conflicts {
            guard let o = entry.objectValue, let stamp = o["resolvedAt"]?.numberValue else { continue }
            // A fold settles its survivor (`id`) and the copy it folded away (`from`): that copy's own delete entry is under its id.
            for settled in [o["id"]?.stringValue, o["from"]?.stringValue].compactMap({ $0 }) {
                settlements.insert([o["kind"]?.stringValue ?? "", settled, String(stamp)].joined(separator: "\u{1}"))
            }
        }
        var best: [String: SyncJSON] = [:]
        var order: [String] = []
        func add(_ entry: SyncJSON) {
            let k = conflictKey(entry)
            guard let current = best[k] else { best[k] = entry; order.append(k); return }
            best[k] = preferredConflict(current, entry)
        }
        for entry in conflicts {
            // Settled, version, removal and delete entries past their retention window are pruned (the same rule comparable uses).
            if let o = entry.objectValue, isExpired(o, nowMs: nowMs) { continue }
            guard var o = entry.objectValue, let reason = o["reason"]?.stringValue else {
                add(entry)
                continue
            }
            if reason == "distinct" {
                // One pair, kept while both ids are live in the merged result; once either is gone it is dropped.
                let pair = (o["key"]?.stringValue ?? "").components(separatedBy: "|")
                let live = liveIds(o["kind"]?.stringValue ?? "")
                if pair.count == 2, live.contains(pair[0]), live.contains(pair[1]) { add(entry) }
                continue
            }
            guard reason == "removal" || reason == "delete" else {
                add(entry)
                continue
            }
            if isExpired(o, nowMs: nowMs) { continue }
            if reason == "removal", let s = o["scope"]?.stringValue, let k = o["key"]?.stringValue,
               present(o["kind"]?.stringValue ?? "", o["id"]?.stringValue ?? "").contains(s + "|" + k) {
                continue
            }
            if o["resolvedAt"] == nil, let at = o["at"]?.numberValue,
               settlements.contains([o["kind"]?.stringValue ?? "", o["id"]?.stringValue ?? "", String(at)].joined(separator: "\u{1}")) {
                o["resolvedAt"] = .number(at)
                o["resolution"] = .string("replaced")
                add(.object(o))
                continue
            }
            add(entry)
        }
        return order.compactMap { best[$0] }
    }

    /// A removal or delete entry older than the retention window, by the stamp the entry carries.
    /// A settled entry (one with `resolvedAt`) expires `settledRetentionMs` after its `resolvedAt`. An open clash never expires.
    /// A `distinct` entry never expires by age: settleConflicts drops it once either of its ids is gone.
    static func isExpired(_ entry: [String: SyncJSON], nowMs: Double) -> Bool {
        let reason = entry["reason"]?.stringValue
        if reason == "distinct" { return false }
        if let resolved = entry["resolvedAt"]?.numberValue {
            return nowMs - resolved > settledRetentionMs
        }
        guard reason == "removal" || reason == "delete" else { return false }
        return nowMs - (entry["at"]?.numberValue ?? 0) > memberRecordRetentionMs
    }

    /// The one keep rule for a record or tombstone stamped `at`: it is kept while `at` is not before the cutoff. Merge pruning
    /// and `comparable` both use it, so an entry exactly at the edge is treated alike.
    static func keepsStamp(_ at: Double, cutoff: Double) -> Bool { at >= cutoff }

    /// The document as the upload decision sees it: whatever merge pruning would drop by age counts as absent (expired conflict
    /// entries, member records older than `memberRecordRetentionMs`, tombstones older than `tombstoneRetentionMs`), so pruning
    /// alone never makes a device push. An emptied scope, kind or object counts as absent, and so does a record with no readable
    /// `at`, which the ledger skips.
    static func comparable(_ document: SyncJSON, nowMs: Double) -> SyncJSON {
        guard case .object(var o) = document else { return document }
        if let conflicts = o["conflicts"]?.arrayValue {
            let live = conflicts.filter { entry in !(entry.objectValue.map { isExpired($0, nowMs: nowMs) } ?? false) }
            o["conflicts"] = live.isEmpty ? nil : .array(live)
        }
        let memberCutoff = nowMs - memberRecordRetentionMs
        if let scopes = o[memberRecordsKey]?.objectValue {
            var keptScopes: [String: SyncJSON] = [:]
            for (scope, members) in scopes {
                guard let members = members.objectValue else { keptScopes[scope] = members; continue }
                var kept: [String: SyncJSON] = [:]
                for (id, raw) in members {
                    guard let at = raw.objectValue?["at"]?.numberValue else { continue }
                    if keepsStamp(at, cutoff: memberCutoff) { kept[id] = raw }
                }
                if !kept.isEmpty { keptScopes[scope] = .object(kept) }
            }
            o[memberRecordsKey] = keptScopes.isEmpty ? nil : .object(keptScopes)
        }
        let tombCutoff = nowMs - tombstoneRetentionMs
        if let kinds = o["tombstones"]?.objectValue {
            var keptKinds: [String: SyncJSON] = [:]
            for (kind, entries) in kinds {
                guard let entries = entries.objectValue else { keptKinds[kind] = entries; continue }
                var kept: [String: SyncJSON] = [:]
                for (id, at) in entries {
                    guard let stamp = at.numberValue else { kept[id] = at; continue }
                    if keepsStamp(stamp, cutoff: tombCutoff) { kept[id] = at }
                }
                if !kept.isEmpty { keptKinds[kind] = .object(kept) }
            }
            o["tombstones"] = keptKinds.isEmpty ? nil : .object(keptKinds)
        }
        return .object(o)
    }

    /// Chapters (the playlist's sequences) removed by a removal record: a member the deleter never saw is moved to the end of the
    /// previous chapter in the sources' order that is still present, else to the first remaining chapter. Members the merged
    /// playlist already holds are not moved twice. Returns the playlist and one small removal entry per chapter that held unseen
    /// members (the members, in full, with the chapter they came from).
    static func reseatUnseenChapterMembers(_ playlist: SyncJSON, sources: [(device: String, playlist: SyncJSON)],
                                           playlistId: String, ledger: MemberLedger)
        -> (SyncJSON, entries: [SyncJSON]) {
        guard var obj = playlist.objectValue else { return (playlist, []) }
        let scope = "playlists/\(playlistId)/sequences"
        var result = obj["sequences"]?.arrayValue ?? []
        // Chapter order as the sources have it (local first); the first copy of a chapter is the one that is moved from.
        var order: [String] = []
        var copies: [String: (device: String, chapter: SyncJSON)] = [:]
        for src in sources {
            for seq in src.playlist.objectValue?["sequences"]?.arrayValue ?? [] {
                guard let nid = seq.objectValue?["nodeId"]?.stringValue else { continue }
                if copies[nid] == nil { copies[nid] = (src.device, seq); order.append(nid) }
            }
        }
        var entries: [SyncJSON] = []
        for nid in order {
            let presentIds = result.compactMap { $0.objectValue?["nodeId"]?.stringValue }
            let chapterKey = "nodeId:\(nid)#0"
            guard !presentIds.contains(nid), let copy = copies[nid],
                  let rec = ledger.record(scope, chapterKey), !rec.present else { continue }
            let seen = Set(rec.seen ?? [])
            let kids = keyedItems(copy.chapter.objectValue?["children"]?.arrayValue ?? [])
            var lost: [(scope: String, key: String, item: SyncJSON, after: String?, rev: Int, at: Double)] = []
            var toMove: [SyncJSON] = []
            for (i, pair) in kids.enumerated() {
                let keys = memberKeys(ofPlaylist: .object(["children": .array([pair.value])]))
                if keys.isSubset(of: seen) { continue }
                if keys.isSubset(of: memberKeys(ofPlaylist: .object(["sequences": .array(result)]))) { continue }
                toMove.append(pair.value)
                lost.append((scope: "\(scope)/\(chapterKey)/children", key: pair.key, item: pair.value,
                             after: i > 0 ? kids[i - 1].key : nil, rev: rec.rev, at: rec.at))
            }
            guard !toMove.isEmpty else { continue }
            entries += removalEntries(kind: "playlists", id: playlistId, lost: lost)
            let idx = order.firstIndex(of: nid) ?? 0
            let previous = order[..<idx].reversed().first(where: { presentIds.contains($0) })
            guard let targetId = previous ?? presentIds.first,
                  let ti = result.firstIndex(where: { $0.objectValue?["nodeId"]?.stringValue == targetId }),
                  case .object(var target) = result[ti] else { continue }
            let children = (target["children"]?.arrayValue ?? []) + toMove
            target["children"] = .array(children)
            result[ti] = .object(target)
            // A member moved here may still carry an older removal at this destination (a move made elsewhere out of this
            // chapter). A present record at the next revision outranks it, so the next merge does not drop the member.
            let destScope = "\(scope)/nodeId:\(targetId)#0/children"
            for key in keyedItems(children).suffix(toMove.count).map(\.key) where ledger.isRemoved(destScope, key) {
                ledger.write(destScope, key, present: true)
            }
        }
        obj["sequences"] = .array(result)
        return (.object(obj), entries)
    }

    /// The restore time of an item restored within the member retention window, or nil.
    static func recentRestoreAt(_ rec: MemberLedger.Record?, nowMs: Double) -> Double? {
        guard let ra = rec?.restoredAt, nowMs - ra <= memberRecordRetentionMs else { return nil }
        return ra
    }

    private static func conflictList(_ v: SyncJSON?) -> [SyncJSON] {
        v?.arrayValue ?? []
    }

    private static func conflictEntry(kind: String, id: String, payload: SyncJSON) -> SyncJSON {
        .object([
            "kind": .string(kind),
            "id": .string(id),
            "at": .number(updatedAt(payload)),
            "payload": payload
        ])
    }

    /// Identity of a conflict entry: which entity, and which content it holds. `resolvedAt` and `resolution` are never part of
    /// it, so a settled entry and the open one it settles share a key. A `version` entry is told apart by the id it folded
    /// (`from`); a `distinct` entry is told apart by its pair in `key` ("A|B").
    static func conflictKey(_ entry: SyncJSON) -> String {
        let o = entry.objectValue ?? [:]
        let kind = o["kind"]?.stringValue ?? ""
        let id = o["id"]?.stringValue ?? ""
        let reason = o["reason"]?.stringValue ?? ""
        let content = o["payload"].map(contentKey) ?? ""
        let rev = o["rev"]?.numberValue.map { String(Int($0)) } ?? ""
        let scope = o["scope"]?.stringValue ?? ""
        let key = o["key"]?.stringValue ?? ""
        let tag: String
        switch reason {
        case "version": tag = "version|" + (o["from"]?.stringValue ?? "")
        case "distinct": tag = "distinct"
        default: tag = ""
        }
        return [kind, id, rev, scope, key, content, tag].joined(separator: "\u{1}")
    }

    // MARK: - Settled entries (the duplicates screen's decisions, docs/design/playlist-duplicates.md §7)

    /// Two entries with one conflictKey are one entry. Settled (has `resolvedAt`) beats open; then the later `resolvedAt`;
    /// then the smallest canonical bytes. It is a total order on the entries' bytes, so it is commutative, associative and
    /// idempotent, and it does not depend on which side is local.
    static func preferredConflict(_ a: SyncJSON, _ b: SyncJSON) -> SyncJSON {
        let ra = a.objectValue?["resolvedAt"]?.numberValue, rb = b.objectValue?["resolvedAt"]?.numberValue
        let sa = ra == nil ? 1 : 0, sb = rb == nil ? 1 : 0
        if sa != sb { return sa < sb ? a : b }
        if let ra, let rb, ra != rb { return ra > rb ? a : b }
        return a.canonicalData.lexicographicallyPrecedes(b.canonicalData) ? a : b
    }

    /// A settled `version` or clash entry, or a removal or delete entry born settled, expires this long after `resolvedAt`.
    static let settledRetentionMs: Double = 180 * 24 * 60 * 60 * 1000

    /// The folds this merge follows: a live `version` entry of `kind` names the folded id in `from` and its survivor in `id`.
    /// An id folded into several survivors lists them all, in byte order. A fold counts only while the folded id's delete is the
    /// fold's own: an id that came back and was deleted again later (its delete record is newer than the decision) was deleted
    /// by a person, and nothing that pointed at it moves to the survivor.
    static func foldTargets(_ conflicts: [SyncJSON], kind: String, nowMs: Double, ledger: MemberLedger,
                            tombstones: [String: [String: Double]]) -> [String: [String]] {
        var map: [String: Set<String>] = [:]
        for entry in conflicts {
            guard let o = entry.objectValue, o["reason"]?.stringValue == "version", o["kind"]?.stringValue == kind,
                  let from = o["from"]?.stringValue, let to = o["id"]?.stringValue, from != to,
                  !isExpired(o, nowMs: nowMs) else { continue }
            let record = ledger.record(kind, from)
            // An older build deletes with a tombstone alone, so both are read.
            let deletedAt = max(record?.present == false ? record?.at ?? 0 : 0, tombstones[kind]?[from] ?? 0)
            if deletedAt > (o["resolvedAt"]?.numberValue ?? 0) { continue }
            map[from, default: []].insert(to)
        }
        return map.mapValues { $0.byteSorted() }
    }

    /// A reference to `id` follows its folds (chains included, nearest first) to a survivor that is still alive. A cycle, or no
    /// alive survivor, leaves the reference as it is.
    static func followFold(_ id: String, folds: [String: [String]], alive: Set<String>) -> String {
        if alive.contains(id) { return id }
        var seen: Set<String> = [id]
        var queue = folds[id] ?? []
        var next = 0
        while next < queue.count {
            let current = queue[next]
            next += 1
            guard seen.insert(current).inserted else { continue }
            if alive.contains(current) { return current }
            queue += folds[current] ?? []
        }
        return id
    }

    /// Re-points the references to folded ids in the merged document: pocket nodes in playlists, pocket children, setlists'
    /// `playlistId` and the add targets. A reference that would repeat one already in its list is dropped (see `redirected`); a
    /// folded reference is never pointed at its own owner. A slot the rewrite fills that has an old removal record (the survivor
    /// was once removed from that list) gets a present record at rev + 1: otherwise the next merge would apply the old removal
    /// and the folded content would leave the list with nothing said. The record keeps the removal's time, so every device
    /// writes the same one.
    private static func followFolds(_ out: inout [String: SyncJSON], playlistFolds: [String: [String]],
                                    pocketFolds: [String: [String]], ledger: MemberLedger) {
        guard !playlistFolds.isEmpty || !pocketFolds.isEmpty else { return }
        let alivePlaylists = Set((out["playlists"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
        let alivePockets = Set((out["pockets"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })

        func keepRedirected(_ kind: String, before: SyncJSON, after: SyncJSON) {
            guard before != after, let id = after.objectValue?["id"]?.stringValue else { return }
            let had = Set(memberScopes(kind: kind, id: id, before).map { $0.scope + "\u{1}" + $0.key })
            for slot in memberScopes(kind: kind, id: id, after) where !had.contains(slot.scope + "\u{1}" + slot.key) {
                guard let removal = ledger.record(slot.scope, slot.key), !removal.present else { continue }
                ledger.put(slot.scope, slot.key, present: true, rev: removal.rev + 1, at: removal.at)
            }
        }

        func retargetedItem(_ item: SyncJSON, owner: String?) -> SyncJSON? {
            guard var o = item.objectValue else { return nil }
            if let pid = o["pocketId"]?.stringValue {
                let target = followFold(pid, folds: pocketFolds, alive: alivePockets)
                guard target != pid, target != owner else { return nil }
                o["pocketId"] = .string(target)
                return .object(o)
            }
            return nil
        }

        // Pocket nodes sit in a tree of playlist children; a list that holds a redirected node keeps one copy of each identity.
        func rewriteTree(_ v: SyncJSON, owner: String?) -> SyncJSON {
            guard case .object(var o) = v else { return v }
            for (field, value) in o {
                guard let items = value.arrayValue else { continue }
                o[field] = .array(redirected(items.map { rewriteTree($0, owner: owner) }) { retargetedItem($0, owner: owner) })
            }
            return .object(o)
        }

        if let playlists = out["playlists"]?.arrayValue {
            out["playlists"] = .array(playlists.map { item in
                let moved = rewriteTree(item, owner: item.objectValue?["id"]?.stringValue)
                keepRedirected("playlists", before: item, after: moved)
                return moved
            })
        }
        if let pockets = out["pockets"]?.arrayValue {
            out["pockets"] = .array(pockets.map { item in
                guard var o = item.objectValue, let owner = o["id"]?.stringValue,
                      let children = o["childPocketIds"]?.arrayValue else { return item }
                o["childPocketIds"] = .array(redirected(children) { child in
                    guard let c = child.stringValue else { return nil }
                    let target = followFold(c, folds: pocketFolds, alive: alivePockets)
                    return target == c || target == owner ? nil : SyncJSON.string(target)
                })
                keepRedirected("pockets", before: item, after: .object(o))
                return .object(o)
            })
        }
        if let setlists = out["setlists"]?.arrayValue {
            out["setlists"] = .array(setlists.map { item in
                guard var o = item.objectValue, let pid = o["playlistId"]?.stringValue else { return item }
                let target = followFold(pid, folds: playlistFolds, alive: alivePlaylists)
                guard target != pid else { return item }
                o["playlistId"] = .string(target)
                return .object(o)
            })
        }
        func retargetedAddTarget(_ v: SyncJSON) -> SyncJSON? {
            guard var o = v.objectValue, let kindName = o["kind"]?.stringValue, let id = o["id"]?.stringValue else { return nil }
            let target = kindName == "pocket"
                ? followFold(id, folds: pocketFolds, alive: alivePockets)
                : followFold(id, folds: playlistFolds, alive: alivePlaylists)
            guard target != id else { return nil }
            o["id"] = .string(target)
            return .object(o)
        }
        if let last = out["lastAddTarget"], let moved = retargetedAddTarget(last) { out["lastAddTarget"] = moved }
        if let recent = out["recentAddTargets"]?.arrayValue {
            out["recentAddTargets"] = .array(redirected(recent, retargetedAddTarget))
        }
    }

    /// Maps each item through `redirect` (nil keeps it). The list ends with as many copies of the survivor as the larger of its
    /// own count and any one folded id's count, never the sum: a list with both keeps one, and an intended repeat stays a
    /// repeat. Order is kept. A dropped reference takes its own note and repeat count with it.
    private static func redirected(_ items: [SyncJSON], _ redirect: (SyncJSON) -> SyncJSON?) -> [SyncJSON] {
        let plan = items.map { (item: $0, to: redirect($0)) }
        var count: [String: Int] = [:]
        for p in plan where p.to == nil { count[identity(p.item), default: 0] += 1 }
        var occurrence: [String: Int] = [:]
        var result: [SyncJSON] = []
        for p in plan {
            guard let to = p.to else { result.append(p.item); continue }
            let n = occurrence[identity(p.item), default: 0]
            occurrence[identity(p.item)] = n + 1
            guard n >= count[identity(to), default: 0] else { continue }
            count[identity(to), default: 0] += 1
            result.append(to)
        }
        return result
    }
}

extension Sequence where Element == String {
    /// Sorted by UTF-8 bytes. `String <` compares by canonical equivalence, and its order for text that mixes composed and
    /// decomposed accents is not the same on every run, so nothing written to the document is ordered with it.
    func byteSorted() -> [String] { sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } }
}
