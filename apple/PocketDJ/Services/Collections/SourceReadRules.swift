import Foundation

// ============================================================================
// MARK: - Source reconcile rules (pure)
// ============================================================================
//
// A source playlist that fails to read, or that changes shape, must never make a converted pocket or
// playlist lose songs it should keep. These rules hold no app state, so a standalone harness can run them
// (see the harness in the scratchpad; it compiles this file with swiftc).
//
//   1. Failed reads: a playlist whose track read failed is `readFailed` and keeps its previous membership
//      (SourceReadRule). Every batch of a paged read is read or none is (PagedRead).
//   2. Mass removal: a source update that would remove ALL of the snapshot's songs, or MORE THAN HALF of
//      them when the snapshot has at least `majorityFloor`, is held (SourceRemovalGuard), until the same
//      songs are missing on `confirmDays` different days.
//   3. Id swaps: a source id that is replaced by another id for the same recording (same duplicate
//      identity, one-to-one) is an in-place replacement, not a removal plus an add.
//   4. Per-device rule: a device removes a song only if THIS device has seen that song at the source in an
//      earlier good read (`SourceLocalRecord.seen`). The shared snapshot decides adds, not removals.
//   5. Snapshot invariant: the snapshot records a source id only when it is a member now, or was one and the
//      listener removed it. A duplicate the gate refused is never recorded as added.
//
// `SourceReconciler.reconcile` is the one function both the pocket and the playlist reconciler call.

/// Duplicate gate used while adding source songs. `SongDuplicateJudge.Seen` conforms in the app target.
/// `admit` returns true (and remembers the identity) unless it duplicates one already admitted.
protocol SourceDuplicateGate {
    associatedtype Identity: Equatable
    mutating func admit(_ identity: Identity) -> Bool
}

/// Per-device state for one collection. Local only (Application Support), never in the synced document.
/// A missing or unreadable file means `nil`: the next pass seeds `seen` from the source and removes nothing.
struct SourceLocalRecord: Codable, Equatable, Sendable {
    /// Source song ids this device has seen in a good read and has not since had removed here.
    var seen: [String]
    /// Removals this device is holding back (see SourceRemovalGuard). nil when nothing is held.
    var pending: SourceRemovalPending?
}

/// What one reconcile pass does. Callers apply it to their own storage (a pocket's songIds, or a playlist's nodes).
struct SourceReconcileOutcome: Equatable {
    /// The member rows after this pass, in order.
    var members: [String]
    /// The new shared snapshot.
    var snapshot: [String]
    /// Rows whose song was replaced in place: old id -> new id (keep position, chapter and repeat count).
    var replacements: [String: String]
    /// Rows removed by this pass (applied source removals, and swaps whose new id already had a row).
    var removed: Set<String>
    /// Rows appended by this pass, in order.
    var appended: [String]
    /// The new local record for this device. Write it locally; it never goes into the synced document.
    var local: SourceLocalRecord
    /// Source removals held back this pass.
    var heldRemovals: Set<String>
    var membersChanged: Bool
    var snapshotChanged: Bool
}

enum SourceReconciler {
    static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// One reconcile pass.
    /// - members: the collection's song ids in order (the rows).
    /// - snapshot: the shared snapshot (`sourceSongIds`).
    /// - source: the source's song ids from a GOOD read (a failed read never reaches this function).
    /// - local: this device's record, or nil on first run / after the local file was lost.
    /// - day: local calendar day (`yyyy-MM-dd`) for counting held removals.
    /// - identity: duplicate identity of a song id, nil when unknown (an unknown id is never paired or gated).
    /// - gate: a fresh duplicate gate for this pass.
    static func reconcile<G: SourceDuplicateGate>(members: [String], snapshot: [String], source: [String],
                                                 local: SourceLocalRecord?, day: String,
                                                 identity: (String) -> G.Identity?, gate: G) -> SourceReconcileOutcome {
        var gate = gate
        let R = unique(source)
        let S = unique(snapshot)
        let Rset = Set(R), Sset = Set(S), Mset = Set(members)
        let K = Set(local?.seen ?? [])
        let pending = local?.pending
        let addedBefore = Set(pending?.addedSongIds ?? [])

        // 1. Id swaps: a missing snapshot id and a new source id with the same identity, one-to-one.
        let missing = S.filter { !Rset.contains($0) }
        let newIds = R.filter { !Sset.contains($0) }
        let missingID = missing.map { ($0, identity($0)) }
        let newID = newIds.map { ($0, identity($0)) }
        var swapPairs: [String: String] = [:]
        var ambiguous = Set<String>()
        var usedNew = Set<String>()
        // Only missing ROWS pair: a tombstone (an id the listener deleted, still in the snapshot) is not a row and
        // must not make a live row ambiguous.
        for (m, im) in missingID where Mset.contains(m) {
            guard let im else { continue }
            let olds = missingID.filter { $0.1 == im && Mset.contains($0.0) }.count
            let cands = newID.filter { $0.1 == im }.map { $0.0 }
            if olds == 1 && cands.count == 1 {
                swapPairs[m] = cands[0]
                usedNew.insert(cands[0])
            } else if !cands.isEmpty {
                // Several candidates on either side: keep the old row and do not treat it as removed.
                ambiguous.insert(m)
            }
        }
        let swapOld = Set(swapPairs.keys)

        // 2. Removal candidates: missing, not swapped or ambiguous, and seen by THIS device.
        // Tombstones stay (not cleared on a listener re-add) on purpose: clearing one let a device with a lagging
        // view bring the deleted id back (3456 simulation seeds failed I2). A re-add of a deleted recording is
        // instead handled by the exclusion below and by gate-admitting tombstone identities.
        // A missing song whose recording the source still has under an id the listener deleted (a tombstone
        // in the snapshot, not a member) is not a removal: the recording is still there, and re-pairing it
        // would bring the deleted id back.
        let tombstoneRecordings = R.filter { Sset.contains($0) && !Mset.contains($0) }.compactMap { identity($0) }
        let candidates = missing.filter { m in
            guard !swapOld.contains(m), !ambiguous.contains(m), K.contains(m) else { return false }
            guard let im = identity(m) else { return true }
            return !tombstoneRecordings.contains(im)
        }
        let memberCandidates = candidates.filter { Mset.contains($0) }
        var applied = Set<String>()
        var held = Set<String>()
        var heldRecord: SourceRemovalPending? = nil
        if !memberCandidates.isEmpty {
            // Denominator: source songs that are current members, minus songs the source added while a removal was
            // held (so those adds cannot dilute it). Listener deletes and listener adds are not counted.
            switch SourceRemovalGuard.decide(removals: Set(memberCandidates),
                                             snapshot: Sset.intersection(Mset).subtracting(addedBefore),
                                             pending: pending, day: day) {
            case .apply:
                applied = Set(memberCandidates)
            case .hold(let record):
                held = Set(memberCandidates)
                heldRecord = record
            }
        }

        // 3. Rows: swaps in place (or removed when the new id already has a row), then applied removals.
        var rows: [String] = []
        var replacements: [String: String] = [:]
        var removed = Set<String>()
        for m in members {
            if let n = swapPairs[m] {
                if Mset.contains(n) { removed.insert(m); continue }
                rows.append(n)
                replacements[m] = n
                continue
            }
            if applied.contains(m) { removed.insert(m); continue }
            rows.append(m)
        }

        // 4. Snapshot: swaps in place; applied removals leave. Listener-deleted ids stay, so a delete never returns.
        var snap: [String] = []
        for x in S {
            if let n = swapPairs[x] {
                snap.append(n)
                // A listener-deleted old id stays as a tombstone, so a device whose view still lags
                // and shows the old id cannot re-add it. A member's old id leaves: the gate refuses its twin.
                if !Mset.contains(x) { snap.append(x) }
            }
            else if applied.contains(x) { continue }
            else { snap.append(x) }
        }

        // 5. Adds, after removals, through the duplicate gate on the rows as they now are. A source id the
        //    gate refuses is NOT recorded, so it can be tried again on a later pass.
        var rowSet = Set(rows)
        for r in rows { if let i = identity(r) { _ = gate.admit(i) } }
        // A recording the listener deleted (a tombstone in the snapshot) is not re-added under a new source id.
        for t in S where !Mset.contains(t) && !swapOld.contains(t) { if let i = identity(t) { _ = gate.admit(i) } }
        var appended: [String] = []
        var recordedAdds: [String] = []
        for x in R where !Sset.contains(x) && !usedNew.contains(x) {
            if rowSet.contains(x) { snap.append(x); continue }
            if let i = identity(x), !gate.admit(i) { continue }
            rows.append(x)
            rowSet.insert(x)
            appended.append(x)
            snap.append(x)
            recordedAdds.append(x)
        }
        // Backstop: a non-empty successful read never empties a non-empty collection. The listener's own
        // removals are their own (a collection the listener emptied has no members to keep). Otherwise the
        // pass keeps the collection as it was and records only what the read proves it has seen.
        if !R.isEmpty && rows.isEmpty && !members.isEmpty {
            return SourceReconcileOutcome(
                members: members, snapshot: S, replacements: [:], removed: [], appended: [],
                local: SourceLocalRecord(seen: K.union(Rset).sorted(), pending: nil),
                heldRemovals: [], membersChanged: false, snapshotChanged: S != snapshot)
        }
        let snapshotOut = unique(snap)

        // 6. Local record: this device has now seen everything in R; handled removals leave the seen set.
        var seen = K.union(Rset)
        seen.subtract(applied)
        seen.subtract(swapOld)
        seen.subtract(candidates.filter { !Mset.contains($0) })
        var nextPending: SourceRemovalPending? = nil
        if var record = heldRecord {
            let added = addedBefore.union(recordedAdds)
            record.addedSongIds = added.isEmpty ? nil : added.sorted()
            nextPending = record
        }

        return SourceReconcileOutcome(
            members: rows, snapshot: snapshotOut, replacements: replacements, removed: removed,
            appended: appended,
            local: SourceLocalRecord(seen: seen.sorted(), pending: nextPending),
            heldRemovals: held,
            membersChanged: rows != members,
            snapshotChanged: snapshotOut != S)
    }
}

/// Removals that are being held, and the distinct days they were seen missing (device-local).
struct SourceRemovalPending: Codable, Equatable, Sendable {
    var songIds: [String]
    var days: [String]
    /// Songs the source added while these removals were held. The guard's ratio leaves them out so the
    /// adds cannot dilute a held removal into applying. Optional so older local files decode.
    var addedSongIds: [String]? = nil
}

enum SourceRemovalGuard {
    /// Distinct days a suspicious removal must be seen missing before it applies.
    static let confirmDays = 3
    /// From this snapshot size, removing more than half of it is suspicious (smaller sets only trip on "all").
    static let majorityFloor = 4

    enum Decision: Equatable {
        /// Apply the removals. Any pending hold is cleared.
        case apply
        /// Hold the removals. Store this pending record.
        case hold(SourceRemovalPending)
    }

    /// Would this source update remove all of the snapshot's songs, or most of them?
    static func isSuspicious(removals: Set<String>, snapshot: Set<String>) -> Bool {
        guard !removals.isEmpty, !snapshot.isEmpty else { return false }
        if removals.count >= snapshot.count { return true }
        return snapshot.count >= majorityFloor && removals.count * 2 > snapshot.count
    }

    /// Decide what to do with `removals`. `day` is the local calendar day (`yyyy-MM-dd`).
    static func decide(removals: Set<String>, snapshot: Set<String>,
                       pending: SourceRemovalPending?, day: String) -> Decision {
        guard isSuspicious(removals: removals, snapshot: snapshot) else { return .apply }
        let songs = removals.sorted()
        var days = pending?.songIds == songs ? (pending?.days ?? []) : []
        if !days.contains(day) { days.append(day) }
        if days.count >= confirmDays { return .apply }
        return .hold(SourceRemovalPending(songIds: songs, days: days))
    }

    /// The one-line reason shown to the listener after a manual sync held removals.
    static func holdMessage(heldCount: Int) -> String {
        "Kept \(heldCount) \(heldCount == 1 ? "song" : "songs") the source dropped all at once. Removed only if still missing on \(confirmDays) different days."
    }
}

/// Why a paged read did not complete. `logReason` is the counts-only text that goes to the phone log.
enum PagedReadFailure: Error, Equatable {
    /// The first batch is missing (the caller had nothing to start from).
    case firstMissing
    /// A follow-up batch threw. `batch` is 1-based.
    case batchThrew(batch: Int)
    /// A batch said more follow, but `nextBatch()` returned nothing. `batch` is the batch that was missing.
    case batchMissing(batch: Int)
    /// More batches than `PagedRead.maxBatches`: treated as a runaway, not as the whole list.
    case tooManyBatches

    var logReason: String {
        switch self {
        case .firstMissing: return "first-batch-missing"
        case .batchThrew(let batch): return "batch-threw batch=\(batch)"
        case .batchMissing(let batch): return "batch-incomplete batch=\(batch)"
        case .tooManyBatches: return "too-many-batches"
        }
    }
}

/// Reads every batch of a MusicKit-style paged collection. A failure anywhere means the whole read failed:
/// a partial list is never returned as the whole list. `nextBatch()` is optional in MusicKit, and nil while
/// `hasNextBatch` is true is a failed read, not the end of the list.
enum PagedRead {
    static let maxBatches = 1_000

    static func readAll<Batch, Item>(first: Batch?,
                                     items: (Batch) -> [Item],
                                     hasNext: (Batch) -> Bool,
                                     next: (Batch) async throws -> Batch?) async -> Result<[Item], PagedReadFailure> {
        guard let first else { return .failure(.firstMissing) }
        var current = first
        var out = items(current)
        var batches = 1
        while hasNext(current) {
            batches += 1
            guard batches <= maxBatches else { return .failure(.tooManyBatches) }
            do {
                guard let following = try await next(current) else { return .failure(.batchMissing(batch: batches)) }
                current = following
            } catch {
                return .failure(.batchThrew(batch: batches))
            }
            out += items(current)
        }
        return .success(out)
    }
}

enum SourceReadRule {
    /// Playlists after a read: a failed read keeps `previous`'s entry with the same id, or is left out.
    /// A successful read is used as read (including an empty one).
    static func resolve<T: Identifiable>(incoming: [T], previous: [T], failed: (T) -> Bool) -> [T] where T.ID == String {
        let previousById = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return incoming.compactMap { entry in
            guard failed(entry) else { return entry }
            return previousById[entry.id]
        }
    }
}

/// Listener adds to a linked collection, and the shared snapshot after them.
/// Only a song the source ALREADY has is recorded in the snapshot. A listener-only song (the source lacks
/// it) stays out: recording it would make write-back see it as already upstream, and let it dilute the
/// removal guard. Tombstones (ids the listener deleted) are never cleared here: a device with a stale view
/// would otherwise bring a deleted id back.
enum SourceListenerAdds {
    static func snapshotAfterAdds<I: Equatable>(added: [String], members: [String], snapshot: [String],
                                                source: Set<String>, identity: (String) -> I?) -> [String] {
        var snap = SourceReconciler.unique(snapshot)
        for x in added where source.contains(x) && !snap.contains(x) { snap.append(x) }
        return snap
    }
}
