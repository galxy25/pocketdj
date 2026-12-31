import Foundation

// ============================================================================
// MARK: - Failed Apple Music reads must never remove songs (pure)
// ============================================================================
//
// A source playlist that fails to read looks like a source that lost songs. The mirror used to take that
// as "remove everything" and deleted songs from the listener's converted pocket or playlist. These rules
// stop that, with no app state, so a standalone harness can run them:
//
//   1. A playlist whose track read failed is `readFailed`. It keeps its previous membership, or is left
//      out when it has none. A playlist that was read fine and is empty stays empty.
//   2. A source update that would remove ALL of the snapshot's songs, or MORE THAN HALF of them when the
//      snapshot has at least `majorityFloor`, is held. Removals are held until the same songs are missing
//      on `confirmDays` different days, so a playlist the listener really cleared still follows.
//   3. Additions always apply. Smaller removals apply as before.
//   4. Paged reads load every batch. A failed batch means the whole read failed.

/// Removals that are being held, and the distinct days they were seen missing.
struct SourceRemovalPending: Codable, Equatable, Sendable {
    var songIds: [String]
    var days: [String]
    /// Songs the source ADDED while these removals were held. They are recorded in the snapshot right
    /// away, and the guard's ratio leaves them out so the adds cannot dilute it. Optional: older builds omit it.
    var addedSongIds: [String]? = nil
}

enum SourceRemovalGuard {
    /// Distinct days a suspicious removal must be seen missing before it applies.
    static let confirmDays = 3
    /// From this snapshot size, removing more than half of it is suspicious (smaller sets only trip on "all").
    static let majorityFloor = 4

    enum Decision: Equatable {
        /// Apply the removals (and advance the snapshot as usual). Any pending hold is cleared.
        case apply
        /// Hold the removals. Store this pending record; keep the snapshot where it is.
        case hold(SourceRemovalPending)
    }

    /// Would this source update remove all of the source's songs, or most of them?
    static func isSuspicious(removals: Set<String>, snapshot: Set<String>) -> Bool {
        guard !removals.isEmpty, !snapshot.isEmpty else { return false }
        if removals.count >= snapshot.count { return true }
        return snapshot.count >= majorityFloor && removals.count * 2 > snapshot.count
    }

    /// Decide what to do with `removals`. `day` is the local calendar day (`yyyy-MM-dd`) of this pass.
    static func decide(removals: Set<String>, snapshot: Set<String>,
                       pending: SourceRemovalPending?, day: String) -> Decision {
        guard isSuspicious(removals: removals, snapshot: snapshot) else { return .apply }
        let songs = removals.sorted()
        var days = pending?.songIds == songs ? (pending?.days ?? []) : []
        if !days.contains(day) { days.append(day) }
        if days.count >= confirmDays { return .apply }
        return .hold(SourceRemovalPending(songIds: songs, days: days))
    }

    /// What one reconcile pass does with its removals. Shared by the pocket and the playlist reconciler.
    /// The snapshot may already hold songs the source added during an earlier hold (`addedSongIds`);
    /// the ratio is judged on the snapshot without them, so adds never dilute a held removal.
    static func plan(snapshot: [String], source: [String],
                     pending: SourceRemovalPending?, day: String) -> Plan {
        let snapSet = Set(snapshot)
        let addedBefore = Set(pending?.addedSongIds ?? [])
        let removals = snapSet.subtracting(source)
        let judged = removals.subtracting(addedBefore)
        guard !judged.isEmpty else { return Plan(applied: removals, held: [], pending: nil) }
        let baseline = snapSet.subtracting(addedBefore)
        switch decide(removals: judged, snapshot: baseline, pending: pending, day: day) {
        case .apply:
            return Plan(applied: removals, held: [], pending: nil)
        case .hold(var record):
            var added: [String] = Array(addedBefore)
            for sid in source where !snapSet.contains(sid) && !addedBefore.contains(sid) { added.append(sid) }
            record.addedSongIds = added.isEmpty ? nil : added.sorted()
            return Plan(applied: removals.subtracting(judged), held: judged, pending: record)
        }
    }

    struct Plan: Equatable {
        /// Removals to apply now.
        var applied: Set<String>
        /// Removals held this pass (empty when they were applied).
        var held: Set<String>
        /// Pending record to store. nil when nothing is held.
        var pending: SourceRemovalPending?

        /// The snapshot to store. With nothing held it is the source list. While removals are held it keeps
        /// the previous songs and records the source's new adds, so they are not re-added after a delete.
        func nextSnapshot(source: [String], previous: [String]) -> [String] {
            if held.isEmpty { return source }
            var out = previous
            let seen = Set(previous)
            for sid in source where !seen.contains(sid) { out.append(sid) }
            return out
        }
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
