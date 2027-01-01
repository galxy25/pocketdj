import Foundation

// ============================================================================
// MARK: - Imported songs: union merge by id (pure, Foundation-only)
// ============================================================================
//
// The imported-songs document holds the provisional entries for songs and albums that live OUTSIDE the
// catalog (`ImportedSongsStore`). A playlist that references such a song is only playable where its
// details are present, so the two documents must travel together: this merge keeps the union of both
// devices' entries, so a playlist import on device A and a play on device B end with the playlist AND its
// song details on both.
//
// Rules (per id, no base needed):
//  • Songs and albums are a UNION by id. Where both sides hold an id, the copy with the newer `addedAtMs`
//    wins (a re-import is newer than the entry it replaces); a tie goes to the larger canonical bytes so
//    both devices pick the same copy.
//  • A removal (`userRemove`, supersede `remove(songIds:)`) leaves a tombstone `tombstones.songs[id] = ms`.
//    An entry is alive only while its `addedAtMs` is LATER than its tombstone. So a stale copy from an old
//    build cannot bring a removed song back, and a re-import (stamped now) does bring it back.
//  • Tombstones are never dropped while alive entries could still be stale; they are pruned only after
//    `tombstoneRetentionMs` (the same 180-day window as the collections merge).
//  • Unknown top-level fields are carried through, and `schemaVersion` is the max of the two sides.
//  • An old build re-saves without `tombstones`: the union keeps the other side's tombstones, so the
//    re-save is not an erase.

enum ImportedSongsSyncMerge {

    /// Tombstones older than this are pruned. A device offline longer than this can resurrect a removed
    /// song on its next sync; the window is the accepted trade-off, as for the collections merge.
    static let tombstoneRetentionMs: Double = 180 * 24 * 60 * 60 * 1000

    /// Kinds of tombstone the document carries, and the array each one lives in.
    static let songsKey = "songs"
    static let albumsKey = "albums"
    static let tombstonesKey = "tombstones"

    /// Merge two imported-songs documents (both canonical JSON objects; `cloud` nil on a first pull).
    /// `nowMs` is used only to prune tombstones past retention.
    static func merge(local: SyncJSON, cloud: SyncJSON?, nowMs: Double) -> SyncJSON {
        let l = local.objectValue ?? [:]
        let c = cloud?.objectValue ?? [:]

        // Tombstones: union of both sides, the later time per id wins, then pruned.
        var tombs: [String: [String: Double]] = [:]
        for side in [l, c] {
            for (kind, ids) in tombstoneMap(side[tombstonesKey]) {
                for (id, ms) in ids {
                    tombs[kind, default: [:]][id] = max(tombs[kind]?[id] ?? -Double.infinity, ms)
                }
            }
        }
        let cutoff = nowMs - tombstoneRetentionMs
        for kind in Array(tombs.keys) {
            tombs[kind] = tombs[kind]?.filter { $0.value >= cutoff }
            if tombs[kind]?.isEmpty == true { tombs[kind] = nil }
        }

        let songs = mergeEntries(l[songsKey], c[songsKey], idKey: "songId",
                                 tombs: tombs[songsKey] ?? [:])
        let albums = mergeEntries(l[albumsKey], c[albumsKey], idKey: "albumId", tombs: [:])

        var out: [String: SyncJSON] = [:]
        for (k, v) in c where !ownedKeys.contains(k) { out[k] = v }
        for (k, v) in l where !ownedKeys.contains(k) { out[k] = v }
        out["schemaVersion"] = .number(max(number(l["schemaVersion"]) ?? 1, number(c["schemaVersion"]) ?? 1))
        out[songsKey] = .array(songs)
        out[albumsKey] = .array(albums)
        out[tombstonesKey] = tombs.isEmpty ? nil : SyncJSON.object(tombs.mapValues { ids -> SyncJSON in
            SyncJSON.object(ids.mapValues { SyncJSON.number($0) })
        })
        return .object(out)
    }

    /// Whether an entry with `addedAtMs` is alive given the tombstone time for its id (nil = none).
    /// A removal at the same millisecond as the add counts as a removal.
    static func isAlive(addedAtMs: Double, tombstoneMs: Double?) -> Bool {
        guard let tombstoneMs else { return true }
        return addedAtMs > tombstoneMs
    }

    /// The `addedAtMs` a re-import must carry so it survives its own tombstone: at least `nowMs`, and past
    /// the tombstone even if this device's clock runs behind the one that removed it.
    static func stamp(addedAtMs: Double, tombstoneMs: Double?, nowMs: Double) -> Double {
        let floorMs = tombstoneMs.map { $0 + 1 } ?? -Double.infinity
        return max(addedAtMs, nowMs, floorMs)
    }

    // MARK: Private

    private static let ownedKeys: Set<String> = [schemaVersionKey, songsKey, albumsKey, tombstonesKey]
    private static let schemaVersionKey = "schemaVersion"

    /// Union of two arrays of entries by `idKey`. Entries removed by a tombstone that is not older than
    /// them are dropped. Output sorted by id.
    private static func mergeEntries(_ localValue: SyncJSON?, _ cloudValue: SyncJSON?,
                                     idKey: String, tombs: [String: Double]) -> [SyncJSON] {
        var best: [String: SyncJSON] = [:]
        for item in (localValue?.arrayValue ?? []) + (cloudValue?.arrayValue ?? []) {
            guard let id = item.objectValue?[idKey]?.stringValue else { continue }
            if let current = best[id] {
                if isNewer(item, than: current) { best[id] = item }
            } else {
                best[id] = item
            }
        }
        return best.keys.sorted().compactMap { id -> SyncJSON? in
            guard let item = best[id] else { return nil }
            let added = number(item.objectValue?["addedAtMs"]) ?? 0
            return isAlive(addedAtMs: added, tombstoneMs: tombs[id]) ? item : nil
        }
    }

    /// Newer copy: larger `addedAtMs`; on a tie, the larger canonical bytes, so both devices agree.
    private static func isNewer(_ a: SyncJSON, than b: SyncJSON) -> Bool {
        let am = number(a.objectValue?["addedAtMs"]) ?? 0
        let bm = number(b.objectValue?["addedAtMs"]) ?? 0
        if am != bm { return am > bm }
        return b.canonicalData.lexicographicallyPrecedes(a.canonicalData)
    }

    private static func tombstoneMap(_ v: SyncJSON?) -> [String: [String: Double]] {
        guard let obj = v?.objectValue else { return [:] }
        var out: [String: [String: Double]] = [:]
        for (kind, ids) in obj {
            guard let idObj = ids.objectValue else { continue }
            out[kind] = idObj.compactMapValues { number($0) }
        }
        return out
    }

    private static func number(_ v: SyncJSON?) -> Double? { v?.numberValue }
}
