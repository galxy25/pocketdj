import XCTest
@testable import PocketDJ
// A playlist tombstone carries `tombstoneSeen`: the member ids the deleting device held (its local copy or its base)
// when it deleted. A copy with a member the deleter never saw is not deleted: the playlist survives with that copy,
// and a present record (rev = tombstone rev + 1) keeps it alive against any re-written tombstone.
// Hand-written sequences over the pure merge. Standalone: merge source + SyncJSON only.

final class CollectionsTombstoneSeenTests: XCTestCase {

    private typealias M = CollectionsSyncMerge

    private let now: Double = 1_800_000_000_000

    private func ctx(_ local: String, _ cloud: String) -> M.Context {
        M.Context(localDevice: local, cloudDevice: cloud, localModifiedAtMs: 5, cloudModifiedAtMs: 7, nowMs: now)
    }

    /// A playlist with the given song ids as one sequence of song nodes (the shape the store writes).
    private func songs(_ id: String, _ songIds: [String], updatedAt: Double = 100) -> SyncJSON {
        let children: [SyncJSON] = songIds.enumerated().map { i, s in
            .object(["nodeId": .string("\(id)-n\(i)-\(s)"), "kind": .string("song"), "songId": .string(s)])
        }
        let seq: SyncJSON = .object(["nodeId": .string("seq-\(id)"), "kind": .string("sequence"),
                                     "name": .string("Set"), "children": .array(children)])
        return .object(["id": .string(id), "name": .string("Mix \(id)"), "updatedAt": .number(updatedAt),
                        "createdAt": .number(10), "sequences": .array([seq])])
    }

    /// A document. `seen` is the playlist delete record per id (ledger rev, member keys the deleter held); `ledger`
    /// adds extra ledger records (for example a present record). `marked: false` is an old build.
    private func doc(_ playlists: [SyncJSON], tombstones: [String: Double] = [:],
                     seen: [String: (rev: Int, members: [String])] = [:], present: [String: Int] = [:],
                     marked: Bool = true) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "schemaVersion": .number(7), "pockets": .array([]), "playlists": .array(playlists),
            "setlists": .array([]), "folders": .array([]),
        ]
        if marked { o["syncFormat"] = .number(2) }
        if !tombstones.isEmpty { o["tombstones"] = .object(["playlists": .object(tombstones.mapValues { .number($0) })]) }
        var ledger: [String: SyncJSON] = [:]
        for (id, v) in seen {
            ledger[id] = .object(["rev": .number(Double(v.rev)), "present": .bool(false), "at": .number(now),
                                  "seenMembers": .array(v.members.map { .string($0) })])
        }
        for (id, rev) in present {
            ledger[id] = .object(["rev": .number(Double(rev)), "present": .bool(true), "at": .number(now)])
        }
        if !ledger.isEmpty { o["memberRecords"] = .object(["playlists": .object(ledger)]) }
        return .object(o)
    }

    private func playlistIds(_ d: SyncJSON) -> [String] {
        (d.objectValue?["playlists"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
    }

    private func songIds(_ d: SyncJSON, _ id: String) -> [String] {
        let pl = (d.objectValue?["playlists"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == id }
        let seqs = pl?["sequences"]?.arrayValue ?? []
        return seqs.flatMap { $0.objectValue?["children"]?.arrayValue ?? [] }.compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    /// One sync pass for a device: merge its local copy with the shared copy; the merged copy becomes both the
    /// device's local copy and its base, as the store does after a pass.
    private func sync(_ name: String, local: inout SyncJSON, base: inout SyncJSON?, cloud: inout SyncJSON?) {
        let merged = M.merge(base: base, local: local, cloud: cloud, context: ctx(name, "shared")).document
        local = merged; base = merged; cloud = merged
    }

    // MARK: The two real losses (seeds 326 and 242), as event sequences

    /// 326: B adds s4 to p2 but has not synced. A deletes p2 without ever seeing s4. B syncs: s4 survives.
    /// An old build then strips the tombstone and the records from the shared copy, and A re-writes its tombstone.
    /// B's own copy (it kept the records locally) must still keep p2 alive.
    func test326SongAddedBeforeTheDeleteSurvivesTheDeleteAndAReWrittenTombstone() {
        var cloud: SyncJSON? = doc([songs("p2", [])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = doc([songs("p2", [])])
        var localB = doc([songs("p2", ["s4"], updatedAt: 200)])   // B's own add, not synced yet
        // A deletes p2: it had p2 empty, so its tombstone records no members.
        localA = doc([], tombstones: ["p2": (now - 1_000_000 + 300)], seen: ["p2": (rev: 3, members: [])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(playlistIds(cloud!), [], "A's delete of an empty playlist removes it")
        // B syncs its add: the tombstone never saw s4, so p2 survives with s4.
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p2"), ["s4"], "B's unseen song keeps p2 alive")
        XCTAssertEqual(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p2"]?.objectValue?["present"], .bool(true), "a present record was written")
        // An old build re-saves without p2, records and tombstone. B still holds them.
        cloud = doc([], marked: false)
        // A still holds its tombstone and writes it back.
        localA = doc([], tombstones: ["p2": (now - 1_000_000 + 300)], seen: ["p2": (rev: 3, members: [])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        // B syncs again: the re-written tombstone must not win.
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p2"), ["s4"], "the re-written tombstone does not delete B's unseen song")
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(localA, "p2"), ["s4"], "A converges to the same content")
        XCTAssertEqual(localA, localB, "both devices converge to the same document")
    }

    /// 242: B adds s8 to p7 and syncs. An old build drops p7 from the shared copy. A, which never saw s8 (its copy
    /// has only s9), deletes p7 and its tombstone records s9 only. B syncs: s8 keeps p7 alive on every device.
    func test242DeleteDoesNotTakeAMemberTheDeleterNeverSaw() {
        var cloud: SyncJSON? = doc([songs("p7", [])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localB = doc([songs("p7", ["s8"], updatedAt: 200)])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p7"), ["s8"])
        // The old build's save leaves p7 out of the shared copy (no tombstone, no records).
        cloud = doc([], marked: false)
        var localA = doc([], tombstones: ["p7": (now - 1_000_000 + 400)],
                         seen: ["p7": (rev: 4, members: ["s9#1"])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p7"), ["s8"], "the delete takes only what A saw; s8 keeps p7 alive")
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(localB, "p7"), ["s8"])
        XCTAssertEqual(localA, localB, "both devices converge")
    }

    // MARK: Over-keeping guards

    /// A deleter that saw every member the copy has: the delete holds, on every device, across three syncs.
    func testDeleteOfAFullySeenPlaylistStaysDeletedAcrossThreeSyncs() {
        var cloud: SyncJSON? = doc([songs("p3", ["s1", "s2"])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = doc([], tombstones: ["p3": (now - 1_000_000 + 500)], seen: ["p3": (rev: 5, members: ["s1#1", "s2#1"])])
        var localB = doc([songs("p3", ["s1", "s2"])])
        for _ in 0..<3 {
            sync("A", local: &localA, base: &baseA, cloud: &cloud)
            sync("B", local: &localB, base: &baseB, cloud: &cloud)
        }
        XCTAssertEqual(playlistIds(cloud!), [], "the playlist stays deleted")
        XCTAssertEqual(playlistIds(localB), [], "B's unchanged copy is deleted too")
    }

    /// A copy whose members are all in the deleter's set (a subset) is still deleted.
    func testOlderSubsetCopyIsStillDeleted() {
        var cloud: SyncJSON? = doc([songs("p4", ["s1"])])
        var baseA: SyncJSON? = cloud
        var localA = doc([], tombstones: ["p4": (now - 1_000_000 + 600)], seen: ["p4": (rev: 6, members: ["s1#1", "s2#1"])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(playlistIds(cloud!), [], "every member of the copy was seen, so the delete applies")
    }

    /// A tombstone written by an OLD build (no tombstoneSeen field) deletes only a copy unchanged from the base.
    func testTombstoneWithoutSeenFieldDeletesAnUnchangedCopy() {
        var cloud: SyncJSON? = doc([songs("p5", ["s1"])])
        var baseB: SyncJSON? = cloud
        var localB = doc([songs("p5", ["s1"])])
        cloud = doc([], tombstones: ["p5": (now - 1_000_000 + 700)])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(playlistIds(cloud!), [], "no seen field: an unchanged copy is deleted as before")
    }

    /// A tombstone written by an old build and a copy the applying device edited: the edit survives.
    func testTombstoneWithoutSeenFieldKeepsAnEditedCopy() {
        var cloud: SyncJSON? = doc([songs("p6", ["s1"])])
        var baseB: SyncJSON? = cloud
        var localB = doc([songs("p6", ["s1", "s9"], updatedAt: 800)])
        cloud = doc([], tombstones: ["p6": (now - 1_000_000 + 700)])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p6"), ["s1", "s9"], "an edit after the base is kept")
    }

    // MARK: Delete record in the ledger: revive, delete again, same rev

    /// A playlist deleted, revived by an unseen song, then deleted again by a device that holds it stays deleted.
    func testDeleteReviveDeleteAgainStaysDeleted() {
        var cloud: SyncJSON? = doc([songs("p8", ["s1"])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = doc([], tombstones: ["p8": now - 500], seen: ["p8": (rev: 1, members: ["s1#1"])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(playlistIds(cloud!), [], "the first delete holds")
        // B, which never saw the delete, adds s9 and syncs: the playlist is revived with a present record at rev 2.
        var localB = doc([songs("p8", ["s1", "s9"], updatedAt: 300)], tombstones: [:])
        baseB = cloud
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p8"), ["s1", "s9"], "B's unseen song revives the playlist")
        // A syncs and sees the revived playlist.
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(songIds(localA, "p8"), ["s1", "s9"])
        // A deletes it again: it holds both songs, so its delete is at rev 3 and sees both.
        localA = doc([], tombstones: ["p8": now - 100], seen: ["p8": (rev: 3, members: ["s1#1", "s9#1"])])
        for _ in 0..<3 {
            sync("A", local: &localA, base: &baseA, cloud: &cloud)
            sync("B", local: &localB, base: &baseB, cloud: &cloud)
        }
        XCTAssertEqual(playlistIds(cloud!), [], "the second delete holds across syncs")
        XCTAssertEqual(playlistIds(localB), [], "B's copy is deleted too")
    }

    /// Same rev, one device holds a delete and the other a present record: keep wins.
    func testSameRevPresentBeatsDelete() {
        var cloud: SyncJSON? = doc([], tombstones: ["p9": now - 500], seen: ["p9": (rev: 2, members: [])])
        var baseA: SyncJSON? = cloud
        var localA = doc([songs("p9", ["s1"], updatedAt: 200)], present: ["p9": 2])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p9"), ["s1"], "present at the same rev keeps the playlist")
    }

    /// A tombstone (old build's ms entry only) with a present record for the playlist on this device: keep.
    func testOwnPresentRecordKeepsAPlaylistAgainstAnOldBuildsTombstone() {
        var cloud: SyncJSON? = doc([], tombstones: ["p10": now - 500])
        var baseA: SyncJSON? = cloud
        var localA = doc([songs("p10", ["s1"], updatedAt: 200)], present: ["p10": 4])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p10"), ["s1"], "a present record outranks an ms-only tombstone")
    }
}
