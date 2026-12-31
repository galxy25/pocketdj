import XCTest
@testable import PocketDJ
// A playlist tombstone carries `tombstoneSeen`: the member ids the deleting device held (its local copy or its base)
// when it deleted. A copy with a member the deleter never saw is not deleted: the playlist survives with that copy,
// and a present record (rev = tombstone rev + 1) keeps it alive against any re-written tombstone.
// Hand-written sequences over the pure merge. Standalone: merge source + SyncJSON only.

final class CollectionsTombstoneSeenTests: XCTestCase {

    /// The merge tests exercise the merge: the switch's default is ON for this class (the shipped default is OFF).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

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
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx(name, "shared")).document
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
        XCTAssertEqual(M.outgoing(localA), M.outgoing(localB), "both devices converge to the same document")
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
                         seen: ["p7": (rev: 4, members: ["songId:s9#0"])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p7"), ["s8"], "the delete takes only what A saw; s8 keeps p7 alive")
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(localB, "p7"), ["s8"])
        XCTAssertEqual(M.outgoing(localA), M.outgoing(localB), "both devices converge")
    }

    // MARK: Over-keeping guards

    /// A deleter that saw every member the copy has: the delete holds, on every device, across three syncs.
    func testDeleteOfAFullySeenPlaylistStaysDeletedAcrossThreeSyncs() {
        var cloud: SyncJSON? = doc([songs("p3", ["s1", "s2"])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = doc([], tombstones: ["p3": (now - 1_000_000 + 500)], seen: ["p3": (rev: 5, members: ["songId:s1#0", "songId:s2#0"])])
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
        var localA = doc([], tombstones: ["p4": (now - 1_000_000 + 600)], seen: ["p4": (rev: 6, members: ["songId:s1#0", "songId:s2#0"])])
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
        var localA = doc([], tombstones: ["p8": now - 500], seen: ["p8": (rev: 1, members: ["songId:s1#0"])])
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
        localA = doc([], tombstones: ["p8": now - 100], seen: ["p8": (rev: 3, members: ["songId:s1#0", "songId:s9#0"])])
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

    // MARK: Revisions are counters, not clocks

    /// X deletes at rev 1. Y (its unsynced add s9) revives at rev 2. Z, which knows rev 2, deletes at rev 3 and
    /// wins everywhere. A later clock never decides: the rev is the highest known rev + 1.
    func testRevIsACounterNotAClockDeleteReviveDeleteStaysDeleted() {
        var cloud: SyncJSON? = doc([songs("p1", ["s1"])])
        var baseX: SyncJSON? = cloud, baseY: SyncJSON? = cloud, baseZ: SyncJSON? = cloud
        var localX = doc([])
        var localY = doc([songs("p1", ["s1", "s9"], updatedAt: 200)])   // Y's unsynced add
        var localZ = doc([songs("p1", ["s1"])])
        localX = doc([], seen: ["p1": (rev: 1, members: ["songId:s1#0"])])
        sync("X", local: &localX, base: &baseX, cloud: &cloud)
        sync("Y", local: &localY, base: &baseY, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p1"), ["s1", "s9"], "Y's unseen song revives p1")
        XCTAssertEqual(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p1"]?.objectValue?["rev"]?.numberValue, 2)
        sync("Z", local: &localZ, base: &baseZ, cloud: &cloud)
        XCTAssertEqual(songIds(localZ, "p1"), ["s1", "s9"])
        localZ = doc([], seen: ["p1": (rev: 3, members: ["songId:s1#0", "songId:s9#0"])])
        for name in ["Z", "X", "Y", "Z"] {
            switch name {
            case "X": sync("X", local: &localX, base: &baseX, cloud: &cloud)
            case "Y": sync("Y", local: &localY, base: &baseY, cloud: &cloud)
            default: sync("Z", local: &localZ, base: &baseZ, cloud: &cloud)
            }
        }
        XCTAssertEqual(playlistIds(cloud!), [], "the third delete (rev 3) holds")
        XCTAssertEqual(playlistIds(localX), [], "X's copy is deleted too")
        XCTAssertEqual(playlistIds(localY), [], "Y's copy is deleted too")
    }

    // MARK: Corrupt records

    /// A bad revision (out of range, not a whole number) or a bad time is skipped: no crash, that record ignored.
    /// The good delete next to it still applies.
    func testCorruptLedgerRecordIsSkippedNotFatal() {
        var o = doc([songs("p1", ["s1"]), songs("p2", ["s2"])]).objectValue!
        o["memberRecords"] = .object(["playlists": .object([
            "p1": .object(["rev": .number(1e300), "present": .bool(false), "at": .number(now), "seenMembers": .array([.string("songId:s1#0")])]),
            "p2": .object(["rev": .number(1), "present": .bool(false), "at": .number(now), "seenMembers": .array([.string("songId:s2#0")])]),
            "p3": .object(["rev": .number(2.5), "present": .bool(false), "at": .number(now)]),
        ])])
        let merged = M.mergeAppliedFromBase(base: nil, local: .object(o), cloud: nil, context: ctx("A", "B")).document
        XCTAssertEqual(playlistIds(merged), ["p1"], "the corrupt-rev record for p1 is ignored, so p1 is kept")
        XCTAssertEqual(merged.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p1"], nil,
                       "a skipped record is not written back")
    }

    // MARK: Both sides still hold the copy

    /// An old build re-uploaded p3 with the delete's tombstone still present. Both sides hold p3 with only seen members:
    /// the delete record still decides, so p3 stays deleted. With an unseen member it revives (present at rev + 1).
    func testBothSidesHoldingTheCopyAreDecidedByTheDeleteRecord() {
        let seen: [String: (rev: Int, members: [String])] = ["p3": (rev: 1, members: ["songId:s1#0"])]
        var cloud: SyncJSON? = doc([songs("p3", ["s1"])], tombstones: ["p3": now], seen: seen)
        var baseA: SyncJSON? = cloud
        var localA = doc([songs("p3", ["s1"])], tombstones: ["p3": now], seen: seen)
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(playlistIds(cloud!), [], "every member was seen: the delete holds even though both sides hold p3")
        XCTAssertEqual(cloud?.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue?["p3"]?.numberValue, now,
                       "the tombstone stays while the delete holds")

        var cloud2: SyncJSON? = doc([songs("p4", ["s1", "s9"])], tombstones: ["p4": now],
                                    seen: ["p4": (rev: 1, members: ["songId:s1#0"])])
        var baseB: SyncJSON? = cloud2
        var localB = doc([songs("p4", ["s1", "s9"])], tombstones: ["p4": now], seen: ["p4": (rev: 1, members: ["songId:s1#0"])])
        sync("B", local: &localB, base: &baseB, cloud: &cloud2)
        XCTAssertEqual(songIds(cloud2!, "p4"), ["s1", "s9"], "s9 was never seen: p4 survives on both sides")
        XCTAssertEqual(cloud2?.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p4"]?.objectValue?["present"], .bool(true))
    }

    // MARK: Setlists and folders

    /// The setlists tombstoned by the same delete as a playlist that survives (an unseen member) survive with it.
    /// A setlist deleted on its own later (a different time) stays deleted.
    func testSetlistsOfASurvivingPlaylistSurviveTheSameDeleteOnly() {
        func setlist(_ id: String) -> SyncJSON { .object(["id": .string(id), "playlistId": .string("p5"), "name": .string(id)]) }
        // Both setlists were synced before the delete, so each side's copy is unchanged from the base.
        var cloud: SyncJSON? = withSetlists(doc([songs("p5", ["s1"])]), [setlist("sl1"), setlist("sl2")])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localB = withSetlists(doc([songs("p5", ["s1", "s9"], updatedAt: 200)]), [setlist("sl1"), setlist("sl2")])
        var localA = withSetlists(doc([], tombstones: ["p5": now],
                         seen: ["p5": (rev: 1, members: ["songId:s1#0"])]), [])
        localA = withTombstones(localA, ["setlists": ["sl1": now, "sl2": now + 5]])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p5"), ["s1", "s9"], "the unseen song keeps p5")
        let setlistIds = (cloud?.objectValue?["setlists"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
        XCTAssertEqual(setlistIds, ["sl1"], "sl1 went with the same delete, so it survives; sl2 was deleted on its own and stays deleted")
    }

    /// Deleting a folder never removes a playlist: the playlist stays, unfiled.
    func testDeletingAFolderNeverRemovesAPlaylist() {
        var o = doc([songs("p6", ["s1"])]).objectValue!
        o["folders"] = .array([.object(["id": .string("f1"), "name": .string("Folder")])])
        var pl = songs("p6", ["s1"]).objectValue!
        pl["folderId"] = .string("f1")
        o["playlists"] = .array([.object(pl)])
        o["tombstones"] = .object(["folders": .object(["f1": .number(now)])])
        let merged = M.mergeAppliedFromBase(base: nil, local: .object(o), cloud: nil, context: ctx("A", "B")).document
        XCTAssertEqual(playlistIds(merged), ["p6"], "the playlist survives a folder delete")
    }

    /// The seen key of an album row is the merge's identity ("albumId:a1#0"), so the deleter's copy and the shared copy
    /// agree on it, and a seen album row never counts as an unseen member.
    func testMemberKeysUseTheMergesIdentityForAlbumRows() {
        let album: SyncJSON = .object(["nodeId": .string("n1"), "kind": .string("album"), "albumId": .string("a1")])
        let pl: SyncJSON = .object(["id": .string("p7"), "sequences": .array([.object(["nodeId": .string("q"),
            "children": .array([album])])])])
        XCTAssertEqual(M.memberKeys(ofPlaylist: pl), ["albumId:a1#0"])
    }

    /// Size of a delete record for a 500-song playlist, measured from the real encoder (the ledger json).
    func testDeleteRecordBytesForAFiveHundredSongPlaylist() {
        let keys = (0..<500).map { "songId:\(1_000_000_000 + $0 * 7919)#1" }
        let ledger = M.MemberLedger(nowMs: now)
        ledger.put("playlists", "p-500", present: false, rev: 1, seen: keys)
        let data = try! JSONEncoder().encode(ledger.json()!)
        print("BYTES delete record, 500 members: \(data.count)")
        XCTAssertTrue(data.count < 32_000, "delete record is \(data.count) bytes")
    }


    // MARK: A delete publishes the deleter's unsynced removals, and no survivor brings them back

    /// C removed s4 from p and never synced, then deleted p. The delete record holds only the keys C's copy holds, and is
    /// unfinished. C's next merge (it has the base) derives the removal of s4 and writes it, before anything is pushed.
    /// B (its unsynced add s10 keeps p alive) must not bring s4 back.
    func testDeleterPublishesItsUnsyncedRemovalAndTheSurvivorKeepsItGone() {
        let base = songs("p", ["s1", "s4"])
        var cloud: SyncJSON? = doc([base])
        var baseC: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        let seenByC = Array(M.memberKeys(ofPlaylist: songs("p", ["s1"])))
        var localC = withDeleteRecord(doc([]), kind: "playlists", id: "p", rev: 1, seen: seenByC, unfinished: true)
        sync("C", local: &localC, base: &baseC, cloud: &cloud)
        let removal = cloud?.objectValue?["memberRecords"]?.objectValue?["playlists/p/sequences/nodeId:seq-p#0/children"]?
            .objectValue?["songId:s4#0"]?.objectValue
        XCTAssertEqual(removal?["present"], .bool(false), "C's merge publishes its unsynced removal of s4")
        XCTAssertNil(removal?["unfinished"], "the record is finished in the same merge")
        XCTAssertEqual(playlistIds(cloud!), [], "C's delete holds: every member C had was seen")
        var localB = doc([songs("p", ["s1", "s4", "s10"], updatedAt: 200)])   // B's unsynced add; it still has s4
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p"), ["s1", "s10"], "the survivor keeps the unseen add and not the removed s4")
        XCTAssertEqual(songIds(localB, "p"), ["s1", "s10"], "B converges without s4")
    }

    /// A surviving copy that only the cloud holds still has every known removal applied.
    func testACloudOnlySurvivorHasEveryKnownRemovalApplied() {
        var o = doc([songs("p", ["s1", "s4"])]).objectValue!
        o = withRecord(.object(o), "playlists/p/sequences/nodeId:seq-p#0/children", "songId:s4#0", rev: 1).objectValue!
        let merged = M.mergeAppliedFromBase(base: nil, local: .object(o), cloud: nil, context: ctx("A", "B")).document
        XCTAssertEqual(songIds(merged, "p"), ["s1"], "a known removal is applied even when only one side holds the copy")
    }

    /// A shipped build (no tombstones, memberRecords or conflicts keys) re-saves the shared file. A new build with its own
    /// base (ledger included) and a local edit must lose no playlist, and must keep the local edit.
    func testFileRewrittenByAShippedBuildLosesNoPlaylist() {
        let base = withRecord(withTombstones(doc([songs("p", ["s1", "s2"]), songs("q", ["s3"])]),
                                             ["playlists": ["gone": 1_800_000_000_000]]),
                              "playlists", "gone", rev: 1)
        var stripped = base.objectValue ?? [:]
        for key in ["tombstones", "memberRecords", "conflicts"] { stripped[key] = nil }
        var edited = base.objectValue ?? [:]
        edited["playlists"] = .array([songs("p", ["s1", "s2", "s9"]), songs("q", ["s3"])])
        let merged = M.mergeAppliedFromBase(base: base, local: .object(edited), cloud: .object(stripped), context: ctx("A", "B")).document
        XCTAssertEqual(playlistIds(merged), ["p", "q"], "no playlist is lost when a shipped build rewrites the file")
        XCTAssertEqual(songIds(merged, "p"), ["s1", "s2", "s9"], "the local edit survives the shipped rewrite")
        XCTAssertEqual(songIds(merged, "q"), ["s3"])
        XCTAssertNotNil(merged.objectValue?["memberRecords"], "the new build keeps its own ledger")
    }

    // MARK: Delete finishing (the deleter's next merge derives its unsynced removals; no base read on the delete)

    /// The delete record holds the keys the deleter's copy held, unfinished. It survives a relaunch (the typed round trip
    /// keeps it, and the file parses back the same), and the next merge finishes it.
    func testUnfinishedDeleteSurvivesARelaunchAndIsFinishedByTheNextMerge() {
        let base = songs("p", ["s1", "s4"])
        var cloud: SyncJSON? = doc([base])
        var baseC: SyncJSON? = cloud
        let written = withDeleteRecord(doc([]), kind: "playlists", id: "p", rev: 1,
                                       seen: Array(M.memberKeys(ofPlaylist: songs("p", ["s1"]))), unfinished: true)
        XCTAssertFalse(M.typedRoundTripLoses(written), "the typed model keeps an unfinished delete")
        let relaunched = try! SyncJSON.parse(written.canonicalData)   // what a relaunch reads back
        var localC = relaunched
        sync("C", local: &localC, base: &baseC, cloud: &cloud)
        XCTAssertNil(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p"]?.objectValue?["unfinished"],
                     "the merge finishes the delete")
        XCTAssertEqual(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists/p/sequences/nodeId:seq-p#0/children"]?
                        .objectValue?["songId:s4#0"]?.objectValue?["present"], .bool(false), "its unsynced removal is published")
    }

    /// Two deletes on one device before its next merge: both are finished by that merge, and each publishes its removals.
    func testTwoDeletesBeforeOneMergeFinishBoth() {
        var cloud: SyncJSON? = doc([songs("p", ["s1", "s4"]), songs("q", ["s5", "s6"])])
        var baseC: SyncJSON? = cloud
        var localC = withDeleteRecord(doc([]), kind: "playlists", id: "p", rev: 1,
                                      seen: Array(M.memberKeys(ofPlaylist: songs("p", ["s1"]))), unfinished: true)
        localC = withDeleteRecord(localC, kind: "playlists", id: "q", rev: 1,
                                  seen: Array(M.memberKeys(ofPlaylist: songs("q", ["s5"]))), unfinished: true)
        sync("C", local: &localC, base: &baseC, cloud: &cloud)
        let records = cloud?.objectValue?["memberRecords"]?.objectValue ?? [:]
        XCTAssertEqual(records["playlists/p/sequences/nodeId:seq-p#0/children"]?.objectValue?["songId:s4#0"]?.objectValue?["present"],
                       .bool(false), "p's removal of s4 is published")
        XCTAssertEqual(records["playlists/q/sequences/nodeId:seq-q#0/children"]?.objectValue?["songId:s6#0"]?.objectValue?["present"],
                       .bool(false), "q's removal of s6 is published")
        XCTAssertEqual(playlistIds(cloud!), [], "both deletes hold")
    }

    /// Deleted, then the same playlist is back on this device before the merge: the copy is the playlist again, so the
    /// members it still holds are kept and no removal is derived from the delete.
    func testReviveBeforeTheMergeKeepsTheCopyWithoutDerivingRemovals() {
        var cloud: SyncJSON? = doc([songs("p", ["s1", "s4"])])
        var baseC: SyncJSON? = cloud
        var localC = withDeleteRecord(doc([songs("p", ["s1", "s4"])]), kind: "playlists", id: "p", rev: 1,
                                      seen: Array(M.memberKeys(ofPlaylist: songs("p", ["s1"]))), unfinished: true)
        localC = localC.objectValue.map { o in .object(o.merging(["playlists": .array([songs("p", ["s1", "s4"])])]) { _, new in new }) } ?? localC
        sync("C", local: &localC, base: &baseC, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p"), ["s1", "s4"], "the revived copy keeps its members")
        XCTAssertNil(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists/p/sequences/nodeId:seq-p#0/children"],
                     "no removal is derived for a revived copy")
    }

    /// No base on the deleting device: the record keeps the keys it holds, and nothing is derived. The cloud copy's
    /// member that this device never saw keeps the playlist alive.
    func testWithoutABaseTheFinishUsesTheRecordedKeysOnly() {
        var cloud: SyncJSON? = doc([songs("p", ["s1", "s4"])])
        var localC = withDeleteRecord(doc([]), kind: "playlists", id: "p", rev: 1,
                                      seen: Array(M.memberKeys(ofPlaylist: songs("p", ["s1"]))), unfinished: true)
        var noBase: SyncJSON? = nil
        sync("C", local: &localC, base: &noBase, cloud: &cloud)
        XCTAssertEqual(songIds(cloud!, "p"), ["s1", "s4"], "s4 was never seen by this device: it stays")
        XCTAssertNil(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists/p/sequences/nodeId:seq-p#0/children"],
                     "no base, so no removal is derived")
    }

    /// A device that only received an unfinished delete from the cloud never finishes it: the flag stays for the device
    /// that deleted. Its own removal is its own (merge3 derives it from its base), and nothing else is written.
    func testAReceivedUnfinishedDeleteIsNotFinishedHere() {
        var cloud: SyncJSON? = withDeleteRecord(doc([]), kind: "playlists", id: "p", rev: 1,
                                                seen: ["songId:s1#0"], unfinished: true)
        var localB = doc([])
        var baseB: SyncJSON? = doc([songs("p", ["s1", "s4"])])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists"]?.objectValue?["p"]?.objectValue?["unfinished"],
                       .bool(true), "B does not finish a delete it did not make")
        XCTAssertNil(cloud?.objectValue?["memberRecords"]?.objectValue?["playlists/p/sequences/nodeId:seq-p#0/children"],
                     "B writes no removal for a delete it did not make")
    }

    // MARK: Pockets follow the playlist rule

    private func pocket(_ id: String, songIds: [String], updatedAt: Double = 100) -> SyncJSON {
        .object(["id": .string(id), "name": .string("Pocket \(id)"), "kind": .string("harmonic"),
                 "songIds": .array(songIds.map { .string($0) }), "albumIds": .array([]), "childPocketIds": .array([]),
                 "notes": .array([]), "songRepeats": .object([:]), "updatedAt": .number(updatedAt), "createdAt": .number(10)])
    }

    /// A document with pockets (the `doc` helper writes playlists): tombstones and delete records go under "pockets".
    private func pdoc(_ pockets: [SyncJSON], tombstones: [String: Double] = [:],
                      seen: [String: (rev: Int, members: [String])] = [:], marked: Bool = true) -> SyncJSON {
        var o = doc([]).objectValue ?? [:]
        o["pockets"] = .array(pockets)
        if !marked { o["syncFormat"] = nil }
        if !tombstones.isEmpty { o["tombstones"] = .object(["pockets": .object(tombstones.mapValues { .number($0) })]) }
        var ledger: [String: SyncJSON] = [:]
        for (id, v) in seen {
            ledger[id] = .object(["rev": .number(Double(v.rev)), "present": .bool(false), "at": .number(now),
                                  "seenMembers": .array(v.members.map { .string($0) })])
        }
        if !ledger.isEmpty { o["memberRecords"] = .object(["pockets": .object(ledger)]) }
        return .object(o)
    }

    private func pocketIds(_ d: SyncJSON) -> [String] {
        (d.objectValue?["pockets"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
    }

    private func pocketSongs(_ d: SyncJSON, _ id: String) -> [String] {
        let pk = (d.objectValue?["pockets"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == id }
        return (pk?.objectValue?["songIds"]?.arrayValue ?? []).compactMap(\.stringValue)
    }

    /// Port of 326 to pockets: B adds s4 to k2 and has not synced. A deletes k2 without seeing s4. B's add survives the
    /// delete, and a re-written tombstone does not win.
    func testPocket326SongAddedBeforeTheDeleteSurvivesTheDeleteAndAReWrittenTombstone() {
        var cloud: SyncJSON? = pdoc([pocket("k2", songIds: [])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = pdoc([pocket("k2", songIds: [])])
        var localB = pdoc([pocket("k2", songIds: ["s4"], updatedAt: 200)])
        localA = pdoc([], tombstones: ["k2": now - 1_000_000 + 300], seen: ["k2": (rev: 3, members: [])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        XCTAssertEqual(pocketIds(cloud!), [], "A's delete of an empty pocket removes it")
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(cloud!, "k2"), ["s4"], "B's unseen song keeps k2 alive")
        cloud = pdoc([], marked: false)
        localA = pdoc([], tombstones: ["k2": now - 1_000_000 + 300], seen: ["k2": (rev: 3, members: [])])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(cloud!, "k2"), ["s4"], "the re-written tombstone does not delete B's unseen song")
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(M.outgoing(localA), M.outgoing(localB), "both devices converge to the same document")
    }

    /// Port of 242 to pockets: B adds s8 to k7 and syncs. An old build drops k7. A never saw s8, deletes k7 and records
    /// only what it saw. s8 keeps k7 alive on every device.
    func testPocket242DeleteDoesNotTakeAMemberTheDeleterNeverSaw() {
        var cloud: SyncJSON? = pdoc([])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localB = pdoc([pocket("k7", songIds: ["s8"], updatedAt: 200)])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(cloud!, "k7"), ["s8"])
        cloud = pdoc([], marked: false)
        var localA = pdoc([], tombstones: ["k7": now - 1_000_000 + 400],
                          seen: ["k7": (rev: 4, members: Array(M.memberKeys(ofPocket: pocket("k7", songIds: ["s9"]))))])
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(cloud!, "k7"), ["s8"], "the delete takes only what A saw; s8 keeps k7 alive")
        sync("A", local: &localA, base: &baseA, cloud: &cloud)
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(localB, "k7"), ["s8"])
        XCTAssertEqual(M.outgoing(localA), M.outgoing(localB), "both devices converge")
    }

    /// Port of the three-sync test to pockets: a pocket deleted by a device that saw every member stays deleted.
    func testPocketDeleteOfAFullySeenPocketStaysDeletedAcrossThreeSyncs() {
        var cloud: SyncJSON? = pdoc([pocket("k3", songIds: ["s1", "s2"])])
        var baseA: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localA = pdoc([], tombstones: ["k3": now - 1_000_000 + 500],
                          seen: ["k3": (rev: 5, members: Array(M.memberKeys(ofPocket: pocket("k3", songIds: ["s1", "s2"]))))])
        var localB = pdoc([pocket("k3", songIds: ["s1", "s2"])])
        for _ in 0..<3 {
            sync("A", local: &localA, base: &baseA, cloud: &cloud)
            sync("B", local: &localB, base: &baseB, cloud: &cloud)
        }
        XCTAssertEqual(pocketIds(cloud!), [], "the pocket stays deleted")
        XCTAssertEqual(pocketIds(localB), [], "B's unchanged copy is deleted too")
    }

    /// The pocket delete finishes like a playlist's: the removal the deleter did not sync is published, and a survivor's
    /// unseen add keeps the pocket without the removed song.
    func testPocketDeleteFinishesWithItsUnsyncedRemovalAndTheSurvivorKeepsItGone() {
        var cloud: SyncJSON? = pdoc([pocket("k5", songIds: ["s1", "s4"])])
        var baseC: SyncJSON? = cloud, baseB: SyncJSON? = cloud
        var localC = withDeleteRecord(pdoc([]), kind: "pockets", id: "k5", rev: 1,
                                      seen: Array(M.memberKeys(ofPocket: pocket("k5", songIds: ["s1"]))), unfinished: true)
        sync("C", local: &localC, base: &baseC, cloud: &cloud)
        XCTAssertEqual(cloud?.objectValue?["memberRecords"]?.objectValue?["pockets/k5/songIds"]?.objectValue?["s:s4#0"]?
                        .objectValue?["present"], .bool(false), "C's unsynced removal of s4 is published at the pocket's scope")
        XCTAssertEqual(pocketIds(cloud!), [], "C's delete holds")
        var localB = pdoc([pocket("k5", songIds: ["s1", "s4", "s10"], updatedAt: 200)])
        sync("B", local: &localB, base: &baseB, cloud: &cloud)
        XCTAssertEqual(pocketSongs(cloud!, "k5"), ["s1", "s10"], "the survivor keeps its unseen add, not the removed s4")
        XCTAssertEqual(pocketSongs(localB, "k5"), ["s1", "s10"], "B converges without s4")
    }
}

/// Replaces the tombstones of the given kinds (the `doc` helper writes playlist tombstones only).
private func withTombstones(_ d: SyncJSON, _ kinds: [String: [String: Double]]) -> SyncJSON {
    var o = d.objectValue ?? [:]
    var t = o["tombstones"]?.objectValue ?? [:]
    for (kind, ids) in kinds { t[kind] = .object(ids.mapValues { .number($0) }) }
    o["tombstones"] = .object(t)
    return .object(o)
}

private func withSetlists(_ d: SyncJSON, _ setlists: [SyncJSON]) -> SyncJSON {
    var o = d.objectValue ?? [:]
    o["setlists"] = .array(setlists)
    return .object(o)
}

/// Adds one removal record (present == false) to a document's memberRecords at a scope.
private func withRecord(_ d: SyncJSON, _ scope: String, _ key: String, rev: Int) -> SyncJSON {
    var o = d.objectValue ?? [:]
    var records = o["memberRecords"]?.objectValue ?? [:]
    var members = records[scope]?.objectValue ?? [:]
    members[key] = .object(["rev": .number(Double(rev)), "present": .bool(false), "at": .number(1_800_000_000_000)])
    records[scope] = .object(members)
    o["memberRecords"] = .object(records)
    return .object(o)
}

/// Writes a delete record for one entity kind ("playlists" or "pockets") at the given revision. `unfinished` is the flag
/// a delete leaves until its device's next merge finishes it.
private func withDeleteRecord(_ d: SyncJSON, kind: String, id: String, rev: Int, seen: [String], unfinished: Bool) -> SyncJSON {
    var o = d.objectValue ?? [:]
    var records = o["memberRecords"]?.objectValue ?? [:]
    var members = records[kind]?.objectValue ?? [:]
    var rec: [String: SyncJSON] = ["rev": .number(Double(rev)), "present": .bool(false),
                                   "at": .number(1_800_000_000_000), "seenMembers": .array(seen.map { .string($0) })]
    if unfinished { rec["unfinished"] = .bool(true) }
    members[id] = .object(rec)
    records[kind] = .object(members)
    o["memberRecords"] = .object(records)
    return .object(o)
}

