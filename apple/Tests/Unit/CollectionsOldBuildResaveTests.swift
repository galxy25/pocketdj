import XCTest
@testable import PocketDJ
// Pure merge: an OLDER build re-saves the collections document. It drops fields it does not know
// (import identity: importSourceId / importFingerprint; tombstones; conflicts). That loss must not count as
// an edit, and must not erase those fields on updated devices. Standalone: merge source + SyncJSON only.

final class CollectionsOldBuildResaveTests: XCTestCase {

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

    /// A playlist as the NEW build writes it (with import identity), or as an OLD build writes it (without).
    private func playlist(_ id: String, name: String, updatedAt: Double = 100, newBuild: Bool) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "id": .string(id), "name": .string(name), "updatedAt": .number(updatedAt),
            "createdAt": .number(10), "sequences": .array([]),
        ]
        if newBuild {
            o["importSourceId"] = .string("src-\(id)")
            o["importFingerprint"] = .string("fp-\(id)")
        }
        return .object(o)
    }

    /// `marked: false` is a copy an OLDER build wrote (no writer marker, so its removals are not trusted).
    private func doc(_ playlists: [SyncJSON], tombstones: [String: Double]? = nil, marked: Bool = true) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "schemaVersion": .number(7), "pockets": .array([]), "playlists": .array(playlists),
            "setlists": .array([]), "folders": .array([]),
        ]
        if marked { o["syncFormat"] = .number(2) }
        if let tombstones {
            o["tombstones"] = .object(["playlists": .object(tombstones.mapValues { .number($0) })])
        }
        return .object(o)
    }

    private func entry(_ d: SyncJSON, _ id: String) -> [String: SyncJSON]? {
        (d.objectValue?["playlists"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == id }
    }

    private func conflictCount(_ d: SyncJSON) -> Int {
        d.objectValue?["conflicts"]?.arrayValue?.count ?? 0
    }

    // MARK: Not an edit

    func testOldBuildResaveWithoutImportIdentityIsNotAnEdit() {
        // Base and cloud were written by the new build. The old build re-saves the SAME content without the
        // import keys. Nothing was edited, so the result is the new build's copy with the keys, no conflict.
        let base = doc([playlist("p1", name: "Mix", newBuild: true)])
        let cloud = doc([playlist("p1", name: "Mix", newBuild: true)])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)])
        let merged = M.mergeAppliedFromBase(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(conflictCount(merged.document), 0, "dropped import keys are not a both-edited conflict")
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
        XCTAssertEqual(entry(merged.document, "p1")?["importFingerprint"]?.stringValue, "fp-p1")
    }

    func testOldBuildEditKeepsImportIdentity() {
        // The old build renames the playlist (a real edit) and drops the import keys. The rename survives
        // and the import identity is restored from the base.
        let base = doc([playlist("p1", name: "Mix", newBuild: true)])
        let cloud = base
        let oldLocal = doc([playlist("p1", name: "Mix Renamed", updatedAt: 200, newBuild: false)])
        let merged = M.mergeAppliedFromBase(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix Renamed")
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
        XCTAssertEqual(entry(merged.document, "p1")?["importFingerprint"]?.stringValue, "fp-p1")
        XCTAssertEqual(conflictCount(merged.document), 0)
    }

    func testFirstRunWithoutBaseKeepsIdentityFromTheUpdatedDevice() {
        // No base yet (first run after updating). The updated device's copy carries the identity; the old
        // build's copy does not. The identity survives, and the two copies are the same content.
        let cloud = doc([playlist("p1", name: "Mix", newBuild: true)])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)])
        let merged = M.mergeAppliedFromBase(base: nil, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
        XCTAssertEqual(conflictCount(merged.document), 0)
    }

    func testOldBuildOnOneSideOnlyKeepsIdentityFromBase() {
        // The playlist exists only on the old build's side now, but the base shows it had identity.
        let base = doc([playlist("p1", name: "Mix", newBuild: true)])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)])
        let cloud = doc([])
        let merged = M.mergeAppliedFromBase(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
    }

    // MARK: Not erased

    func testOldBuildResaveKeepsTombstonesFromTheUpdatedDevice() {
        // The old build's document has no `tombstones` key. The updated device's tombstone must survive, and a
        // copy the old build still holds must not come back.
        let cloud = doc([], tombstones: ["p1": now - 1_000])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)], marked: false)
        let merged = M.mergeAppliedFromBase(base: nil, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertNil(entry(merged.document, "p1"), "the tombstoned playlist stays deleted")
        XCTAssertNotNil(merged.document.objectValue?["tombstones"], "the tombstone is not erased")
    }

    func testOldBuildResaveWithConflictsKeepsTheConflictList() {
        // Conflicts recorded by the updated build are carried through an old build's re-save.
        let conflict = SyncJSON.object(["kind": .string("playlists"), "id": .string("p1"),
                                        "device": .string("NewMac"), "payload": playlist("p1", name: "Other", newBuild: true)])
        var cloudDoc = doc([playlist("p1", name: "Mix", newBuild: true)]).objectValue ?? [:]
        cloudDoc["conflicts"] = .array([conflict])
        let merged = M.mergeAppliedFromBase(base: nil, local: doc([playlist("p1", name: "Mix", newBuild: false)]),
                             cloud: .object(cloudDoc), context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(conflictCount(merged.document), 1, "a conflict recorded by the updated build is not lost")
    }

    func testBackfillLeavesNewBuildCopiesUnchanged() {
        // A copy that already carries the keys is not rewritten. Backfill only fills gaps.
        let items = SyncJSON.array([playlist("p1", name: "Mix", newBuild: true)])
        let donor = SyncJSON.array([playlist("p1", name: "Mix", newBuild: true)])
        XCTAssertEqual(M.backfilledArray(items, donors: [donor]).canonicalData, items.canonicalData)
    }

    // MARK: A stale copy is not a newer edit

    func testStaleCloudCopyOlderThanBaseDoesNotRevertAnEdit() {
        // This device edited p1 (updatedAt 200) and synced it, so the base has the edit. An old build then
        // re-saved an older copy of p1 (updatedAt 100) over the cloud. The stale copy must not win. The edit
        // stays in place and the stale copy is kept as a conflict, so nothing is lost either way.
        let base = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let local = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let cloud = doc([playlist("p1", name: "Mix", updatedAt: 100, newBuild: true)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "OldTV"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix v2")
        XCTAssertEqual(conflictCount(merged.document), 1, "the stale copy is kept, not silently dropped")
    }

    func testStaleLocalCopyOlderThanBaseDoesNotRevertTheCloudEdit() {
        // Mirror image: the cloud has the newer edit and this device still holds an older copy.
        let base = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let local = doc([playlist("p1", name: "Mix", updatedAt: 100, newBuild: true)])
        let cloud = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("OldTV", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix v2")
        XCTAssertEqual(conflictCount(merged.document), 1)
    }

    // MARK: Nothing is dropped on the way into the merge

    func testCanonicalBytesKeepsFieldsAndNodeKindsThisBuildDoesNotKnow() {
        // A newer build's copy: an unknown top-level field, an unknown playlist field, and a node kind this build
        // has never heard of. The merge must carry all of them through, not strip them on normalize.
        let raw = Data(#"{"schemaVersion":7,"newTop":1,"playlists":[{"id":"P","name":"P","createdAt":1,"updatedAt":1,"newField":"keep","sequences":[{"nodeId":"n","kind":"hologram"}]}]}"#.utf8)
        let out = M.canonicalBytes(raw).flatMap { try? SyncJSON.parse($0) }
        XCTAssertEqual(out?.objectValue?["newTop"]?.numberValue, 1)
        let p = out?.objectValue?["playlists"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(p?["newField"]?.stringValue, "keep")
        XCTAssertEqual(p?["sequences"]?.arrayValue?.first?.objectValue?["kind"]?.stringValue, "hologram")
    }

    // MARK: Members of a playlist merge, and an unmarked copy never removes one

    private func songsPlaylist(_ id: String, _ songs: [String], name: String = "Mix", updatedAt: Double = 100) -> SyncJSON {
        let children = songs.map { SyncJSON.object(["nodeId": .string("n_\($0)"), "kind": .string("song"), "songId": .string($0)]) }
        let seq = SyncJSON.object(["nodeId": .string("seq_\(id)"), "kind": .string("sequence"), "children": .array(children)])
        return .object(["id": .string(id), "name": .string(name), "updatedAt": .number(updatedAt), "createdAt": .number(10),
                        "sequences": .array([seq])])
    }

    private func songIds(_ d: SyncJSON, _ id: String) -> [String] {
        (entry(d, id)?["sequences"]?.arrayValue ?? []).flatMap { $0.objectValue?["children"]?.arrayValue ?? [] }
            .compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    func testUnmarkedCopyDroppingAMemberKeepsIt() {
        // An old build re-saved p1 without s2 (it dropped the node). The copy has the same updatedAt as the
        // base, so it is not stale. Its missing member is not a removal, so s2 stays.
        let base = doc([songsPlaylist("p1", ["s1", "s2"])])
        let local = doc([songsPlaylist("p1", ["s1", "s2"])])
        let cloud = doc([songsPlaylist("p1", ["s1"])], marked: false)
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "OldTV"))
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1", "s2"])
    }

    func testMarkedCopyOlderThanBaseDoesNotRemoveAMember() {
        // An old build overwrote the shared copy with a stale p1 (no s2). A new build then re-marked that copy, so
        // its marker is present. Its clock is older than the base's, so it cannot be a newer removal: s2 stays.
        let base = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 200)])
        let local = doc([songsPlaylist("p1", ["s1", "s2"], name: "Mix2", updatedAt: 300)])
        let cloud = doc([songsPlaylist("p1", ["s1"], updatedAt: 100)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "NewTV"))
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1", "s2"])
    }

    func testMarkedRemovalOfAMemberIsApplied() {
        // A current build removes s2 on its own device. Its merge writes a removal record, and the cloud copy
        // carries that record, so the removal applies on the other device.
        let base = doc([songsPlaylist("p1", ["s1", "s2"])])
        let removedHere = doc([songsPlaylist("p1", ["s1"], updatedAt: 300)])
        let cloud = M.mergeAppliedFromBase(base: base, local: removedHere, cloud: base, context: ctx("NewMac", "NewTV")).document
        let merged = M.mergeAppliedFromBase(base: base, local: base, cloud: cloud, context: ctx("NewTV", "NewMac"))
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1"])
    }

    func testMarkedCopyWithoutARemovalRecordDoesNotRemoveAMember() {
        // A stale copy an older build wrote (without s2), then re-marked by a new build, carries no removal record.
        // A missing member is never a removal on its own, so this device's s2 stays (decision b).
        let base = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 100)])
        let local = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 100)])
        let cloud = doc([songsPlaylist("p1", ["s1"], updatedAt: 100)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "NewTV"))
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1", "s2"])
    }

    func testRemovalMadeOnANewBuildStaysRemovedWhenAStaleCopyComesBack() {
        // This device removed s2 and its merge wrote the record. A stale copy that still holds s2 must not bring it back.
        let base = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 100)])
        let removedHere = doc([songsPlaylist("p1", ["s1"], updatedAt: 300)])
        let afterRemoval = M.mergeAppliedFromBase(base: base, local: removedHere, cloud: base, context: ctx("NewMac", "NewTV")).document
        let stale = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 100)], marked: false)
        let merged = M.mergeAppliedFromBase(base: afterRemoval, local: afterRemoval, cloud: stale, context: ctx("NewMac", "OldTV"))
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1"])
    }

    func testStaleOldCopyKeepsItsRealAdditionAsAMember() {
        // The old build added s9 on its own copy while its clock was older than the base. The addition is a member,
        // so it is merged in (not only kept as a conflict), and the newer local change is kept too.
        let base = doc([songsPlaylist("p1", ["s1"], updatedAt: 200)])
        let local = doc([songsPlaylist("p1", ["s1", "s3"], updatedAt: 300)])
        let cloud = doc([songsPlaylist("p1", ["s1", "s9"], updatedAt: 100)], marked: false)
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "OldTV"))
        XCTAssertEqual(songIds(merged.document, "p1").sorted(), ["s1", "s3", "s9"])
    }

    func testUnknownFieldAndNodeKindFromANewerBuildDeferTheMerge() {
        // A newer build wrote a playlist field and a node kind this build does not know. This build's edit must not
        // apply the document through its typed model, which would drop them: the merge reports a round-trip loss, so
        // the engine defers it (nothing applied or pushed).
        var newer = songsPlaylist("p1", ["s1"])
        guard case .object(var o) = newer else { return XCTAssertTrue(false) }
        o["futureField"] = .string("kept")
        var seq = o["sequences"]?.arrayValue?.first?.objectValue ?? [:]
        seq["children"] = .array((seq["children"]?.arrayValue ?? []) + [.object(["nodeId": .string("x"), "kind": .string("loop")])])
        o["sequences"] = .array([.object(seq)])
        newer = .object(o)
        let base = doc([songsPlaylist("p1", ["s1"], updatedAt: 100)])
        let local = doc([newer], marked: true)
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: base, context: ctx("ThisMac", "NewerTV"))
        XCTAssertTrue(M.typedRoundTripLoses(merged.document))
    }

    func testPlainDocumentSurvivesTheTypedRoundTrip() {
        let plain = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 100)])
        XCTAssertFalse(M.typedRoundTripLoses(plain))
    }

    func testSameSongThreeTimesOneRemovedMiddleOneReorderedLeavesTwo() {
        // One device removes the middle copy of a song that appears three times; the other reorders the list.
        // Exactly two copies must remain.
        func nodes(_ ids: [String]) -> SyncJSON {
            let children = ids.map { SyncJSON.object(["nodeId": .string($0), "kind": .string("song"), "songId": .string("s1")]) }
            let seq = SyncJSON.object(["nodeId": .string("seq_p1"), "kind": .string("sequence"), "children": .array(children)])
            return .object(["id": .string("p1"), "name": .string("Mix"), "updatedAt": .number(100), "createdAt": .number(10),
                            "sequences": .array([seq])])
        }
        let base = doc([nodes(["n1", "n2", "n3"])])
        let removedMiddle = doc([nodes(["n1", "n3"])]).objectValue!
        var localObj = removedMiddle; localObj["syncFormat"] = .number(2)
        let local = SyncJSON.object(localObj)
        let reordered = doc([nodes(["n3", "n1", "n2"])], marked: true)
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: reordered, context: ctx("ThisMac", "OtherMac"))
        XCTAssertEqual(songIds(merged.document, "p1").count, 2)
    }

    func testBothSidesAddMembersAndNothingConflicts() {
        let base = doc([songsPlaylist("p1", ["s1"])])
        let local = doc([songsPlaylist("p1", ["s1", "s2"], updatedAt: 200)])
        let cloud = doc([songsPlaylist("p1", ["s1", "s3"], updatedAt: 300)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "NewTV"))
        XCTAssertEqual(Set(songIds(merged.document, "p1")), ["s1", "s2", "s3"])
        XCTAssertEqual(conflictCount(merged.document), 0, "additions from both sides are not a conflict")
    }

    func testRenameOnOneSideAndMemberEditOnTheOtherIsNotAConflict() {
        let base = doc([songsPlaylist("p1", ["s1"], name: "Mix")])
        let local = doc([songsPlaylist("p1", ["s1"], name: "Mix 2", updatedAt: 200)])
        let cloud = doc([songsPlaylist("p1", ["s1", "s2"], name: "Mix", updatedAt: 300)])
        let merged = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("NewMac", "NewTV"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix 2")
        XCTAssertEqual(songIds(merged.document, "p1"), ["s1", "s2"])
        XCTAssertEqual(conflictCount(merged.document), 0, "different fields changed on each side is not a clash")
    }

    func testNewerSchemaIsNotMerged() {
        // A document from a newer schema is deferred, not merged: this build must not write a shape it does not know.
        let raw = Data(#"{"schemaVersion":99,"playlists":[]}"#.utf8)
        XCTAssertNil(M.canonicalBytes(raw))
    }

    func testRestoredSetlistWithoutBaseSurvivesItsOwnTombstone() {
        // A setlist has no updatedAt, so without a base it cannot be told from a stale copy: it is kept, and its
        // tombstone is cleared by the revival.
        let set = SyncJSON.object(["id": .string("S1"), "playlistId": .string("P"), "name": .string("Friday"), "tracks": .array([])])
        let local = doc([playlist("P", name: "P", newBuild: true)])
        var withSet = local.objectValue ?? [:]
        withSet["setlists"] = .array([set])
        var tombed = doc([playlist("P", name: "P", newBuild: true)]).objectValue ?? [:]
        tombed["tombstones"] = .object(["setlists": .object(["S1": .number(now - 1_000)])])
        let merged = M.mergeAppliedFromBase(base: nil, local: .object(withSet), cloud: .object(tombed), context: ctx("NewMac", "NewTV"))
        XCTAssertEqual(merged.document.objectValue?["setlists"]?.arrayValue?.count, 1)
        XCTAssertNil(merged.document.objectValue?["tombstones"]?.objectValue?["setlists"]?.objectValue?["S1"])
    }
}
