import XCTest
@testable import PocketDJ
// Pure merge: no app types, no main actor. Compiles with the merge source alone
// (apple/PocketDJ/Services/CloudSync/CollectionsSyncMerge.swift), so it can also be run as a
// plain swiftc test without xcodebuild.

final class CollectionsSyncMergeTests: XCTestCase {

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

    private func playlist(_ id: String, name: String, updatedAt: Double = 100, lastPlayedAt: Double? = nil,
                          extra: [String: SyncJSON] = [:]) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "id": .string(id), "name": .string(name), "updatedAt": .number(updatedAt),
            "createdAt": .number(10), "sequences": .array([])
        ]
        if let lastPlayedAt { o["lastPlayedAt"] = .number(lastPlayedAt) }
        for (k, v) in extra { o[k] = v }
        return .object(o)
    }

    private func doc(playlists: [SyncJSON] = [], pockets: [SyncJSON] = [], tombstones: [String: [String: Double]] = [:],
                     conflicts: [SyncJSON]? = nil, unknown: [String: SyncJSON] = [:], marked: Bool = true) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "schemaVersion": .number(7), "pockets": .array(pockets), "playlists": .array(playlists),
            "setlists": .array([]), "folders": .array([])
        ]
        if marked { o["syncFormat"] = .number(2) }
        if !tombstones.isEmpty {
            o["tombstones"] = .object(tombstones.mapValues { ids in .object(ids.mapValues { .number($0) }) })
        }
        if let conflicts { o["conflicts"] = .array(conflicts) }
        for (k, v) in unknown { o[k] = v }
        return .object(o)
    }

    private func ctx(_ local: String, _ cloud: String, localMs: Double = 1, cloudMs: Double = 2) -> M.Context {
        M.Context(localDevice: local, cloudDevice: cloud, localModifiedAtMs: localMs,
                  cloudModifiedAtMs: cloudMs, nowMs: now)
    }

    /// Merge from the point of view of `a` (local) against `b` (cloud), and check the result is the same
    /// as the mirror merge from `b`. Returns the document.
    @discardableResult
    private func mergeBothWays(base: SyncJSON?, a: SyncJSON, b: SyncJSON,
                               file: StaticString = #filePath, line: UInt = #line) -> SyncJSON {
        let ab = M.mergeAppliedFromBase(base: base, local: a, cloud: b, context: ctx("A", "B", localMs: 5, cloudMs: 7))
        let ba = M.mergeAppliedFromBase(base: base, local: b, cloud: a, context: ctx("B", "A", localMs: 7, cloudMs: 5))
        // The applied set is per device, so the comparison is of the outgoing copies (the set is never sent).
        XCTAssertEqual(M.outgoing(ab.document).canonicalData, M.outgoing(ba.document).canonicalData,
                       "merge must be symmetric", file: file, line: line)
        return ab.document
    }

    private func names(_ d: SyncJSON, _ kind: String = "playlists") -> [String] {
        (d.objectValue?[kind]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
    }

    private func playlist(in d: SyncJSON, _ id: String) -> [String: SyncJSON]? {
        (d.objectValue?["playlists"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == id }
    }

    // MARK: - The reported bug: playing must not erase another device's import

    /// A imports P while B only plays X. Base holds X. Both orders must keep P and X.
    func testImportOnOneDeviceWhilePlayingOnAnother() {
        let base = doc(playlists: [playlist("X", name: "Old")])
        let a = doc(playlists: [playlist("X", name: "Old"), playlist("P", name: "Imported")])
        let b = doc(playlists: [playlist("X", name: "Old", lastPlayedAt: 999)])
        // A pushed first, B merges:
        let fromA = mergeBothWays(base: base, a: b, b: a)
        XCTAssertEqual(names(fromA).sorted(), ["P", "X"])
        XCTAssertEqual(playlist(in: fromA, "X")?["lastPlayedAt"]?.numberValue, 999)
        // B pushed first (its play), A merges:
        let fromB = mergeBothWays(base: base, a: a, b: b)
        XCTAssertEqual(names(fromB).sorted(), ["P", "X"])
        XCTAssertEqual(fromA.canonicalData, fromB.canonicalData)
    }

    /// Play bookkeeping must never count as an edit: a played playlist that the other side renamed
    /// keeps the rename.
    func testPlayStampIsNotAnEdit() {
        let base = doc(playlists: [playlist("X", name: "Old")])
        let played = doc(playlists: [playlist("X", name: "Old", updatedAt: 500, lastPlayedAt: 800)])
        let renamed = doc(playlists: [playlist("X", name: "New", updatedAt: 300)])
        let merged = mergeBothWays(base: base, a: played, b: renamed)
        XCTAssertEqual(playlist(in: merged, "X")?["name"]?.stringValue, "New")
        XCTAssertEqual(playlist(in: merged, "X")?["lastPlayedAt"]?.numberValue, 800, "play stamp survives")
    }

    /// Offline B: A imports P, B plays X while offline, then B comes back. Nothing is lost.
    func testOfflineDeviceComesBackAfterImport() {
        let base = doc(playlists: [playlist("X", name: "Old")])
        let cloudAfterImport = doc(playlists: [playlist("X", name: "Old"), playlist("P", name: "Imported")])
        let offlinePlay = doc(playlists: [playlist("X", name: "Old", lastPlayedAt: 42)])
        let merged = mergeBothWays(base: base, a: offlinePlay, b: cloudAfterImport)
        XCTAssertEqual(names(merged).sorted(), ["P", "X"])
    }

    // MARK: - Deletions

    func testDeleteOnOneDeviceWhileOtherPlays() {
        let base = doc(playlists: [playlist("X", name: "Old"), playlist("Y", name: "Doomed")])
        let cloud = doc(playlists: [playlist("X", name: "Old")], tombstones: ["playlists": ["Y": now - 1_000]])
        let playing = doc(playlists: [playlist("X", name: "Old"), playlist("Y", name: "Doomed", lastPlayedAt: 800)])
        let merged = mergeBothWays(base: base, a: playing, b: cloud)
        XCTAssertEqual(names(merged), ["X"], "an unchanged, deleted playlist stays deleted")
        XCTAssertEqual(merged.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue?["Y"]?.numberValue, now - 1_000)
    }

    /// Now Playing is device-local playback state. A copy that carries its playlist or setlist must not put
    /// them into the merged document, so they can never sync to another device.
    func testNowPlayingEntitiesNeverEnterTheMergedDocument() {
        let np = SyncJSON.object(["id": .string(nowPlayingSetlistId), "playlistId": .string(nowPlayingPlaylistId),
                                  "name": .string("np"), "tracks": .array([])])
        let keep = SyncJSON.object(["id": .string("S1"), "playlistId": .string("P"),
                                    "name": .string("Friday"), "tracks": .array([])])
        let local = doc(playlists: [playlist("P", name: "P"), playlist(nowPlayingPlaylistId, name: "Now Playing")],
                        unknown: ["setlists": .array([np, keep])])
        let cloud = doc(playlists: [playlist("P", name: "P")], unknown: ["setlists": .array([np])])
        let merged = mergeBothWays(base: nil, a: local, b: cloud)
        XCTAssertEqual(names(merged), ["P"])
        XCTAssertEqual(names(merged, "setlists"), ["S1"], "a regular setlist still merges")
    }

    /// A deletes folder F and takes P out of it. B renames P while it is still in F, with a newer edit. The folder is gone
    /// everywhere, so P must land at the top level, not inside a folder nobody can see.
    func testPlaylistInADeletedFolderGoesToTheTopLevel() {
        let folder = SyncJSON.object(["id": .string("F"), "name": .string("F"),
                                      "createdAt": .number(1), "updatedAt": .number(1)])
        let base = doc(playlists: [playlist("P", name: "P", updatedAt: 100, extra: ["folderId": .string("F")])],
                       unknown: ["folders": .array([folder])])
        let a = doc(playlists: [playlist("P", name: "P", updatedAt: 200)],
                    tombstones: ["folders": ["F": now - 1_000]])
        let b = doc(playlists: [playlist("P", name: "Renamed", updatedAt: 300, extra: ["folderId": .string("F")])],
                    unknown: ["folders": .array([folder])])
        let merged = mergeBothWays(base: base, a: a, b: b)
        XCTAssertEqual(names(merged, "folders"), [])
        XCTAssertEqual(names(merged), ["P"], "the playlist survives the folder deletion")
        XCTAssertNil(playlist(in: merged, "P")?["folderId"], "no playlist is left inside a deleted folder")
    }

    func testDeleteOnOneDeviceWhileOtherEdits() {
        let base = doc(playlists: [playlist("Y", name: "Doomed")])
        let cloud = doc(tombstones: ["playlists": ["Y": now - 1_000]])
        let edited = doc(playlists: [playlist("Y", name: "Renamed", updatedAt: 950)])
        let merged = mergeBothWays(base: base, a: edited, b: cloud)
        XCTAssertEqual(names(merged), ["Y"], "an edit made after the base beats the deletion")
        XCTAssertEqual(playlist(in: merged, "Y")?["name"]?.stringValue, "Renamed")
        XCTAssertNil(merged.objectValue?["tombstones"], "the resolved tombstone is dropped")
    }

    /// A missing id with NO tombstone is never a deletion (an old build dropped the field).
    func testMissingIdWithoutTombstoneIsKept() {
        let base = doc(playlists: [playlist("X", name: "Keep")])
        let oldBuildCloud = doc(playlists: [])          // an old build overwrote the cloud without X
        let local = doc(playlists: [playlist("X", name: "Keep")])
        let merged = mergeBothWays(base: base, a: local, b: oldBuildCloud)
        XCTAssertEqual(names(merged), ["X"])
    }

    func testOldBuildOverwriteDropsUnknownFieldsButNoPlaylistIsLost() {
        let base = doc(playlists: [playlist("X", name: "X"), playlist("Y", name: "Y")])
        let local = doc(playlists: [playlist("X", name: "X", extra: ["newField": .string("kept")]),
                                    playlist("Y", name: "Y"),
                                    playlist("Z", name: "Z-new")])
        // An old build wrote its own document: no tombstones, no unknown fields, and it dropped Z.
        let oldCloud = doc(playlists: [playlist("X", name: "X"), playlist("Y", name: "Y")])
        let merged = mergeBothWays(base: base, a: local, b: oldCloud)
        XCTAssertEqual(names(merged).sorted(), ["X", "Y", "Z"])
        XCTAssertEqual(playlist(in: merged, "X")?["newField"]?.stringValue, "kept",
                       "unknown fields inside a kept entity survive")
    }

    // MARK: - Concurrent edits

    func testBothEditSameEntityIsConflictAndNothingIsLost() {
        let base = doc(playlists: [playlist("X", name: "Base")])
        let a = doc(playlists: [playlist("X", name: "Edit A", updatedAt: 200)])
        let b = doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)])
        let merged = mergeBothWays(base: base, a: a, b: b)
        let conflicts = merged.objectValue?["conflicts"]?.arrayValue ?? []
        XCTAssertEqual(conflicts.count, 1)
        let names = [playlist(in: merged, "X")?["name"]?.stringValue,
                     conflicts.first?.objectValue?["payload"]?.objectValue?["name"]?.stringValue]
        XCTAssertEqual(Set(names.compactMap { $0 }), ["Edit A", "Edit B"], "both versions survive")
        XCTAssertEqual(playlist(in: merged, "X")?["name"]?.stringValue, "Edit B", "newer updatedAt stays in place")
    }

    /// Repeated merges must not add the same conflict again.
    func testConflictIsNotDuplicatedOnRepeatedSync() {
        let base = doc(playlists: [playlist("X", name: "Base")])
        let a = doc(playlists: [playlist("X", name: "Edit A", updatedAt: 200)])
        let b = doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)])
        let first = M.mergeAppliedFromBase(base: base, local: a, cloud: b, context: ctx("A", "B"))
        let second = M.mergeAppliedFromBase(base: base, local: a, cloud: first.document, context: ctx("A", "B"))
        let third = M.mergeAppliedFromBase(base: first.document, local: first.document, cloud: first.document, context: ctx("A", "B"))
        XCTAssertEqual(first.newConflicts, 1)
        XCTAssertEqual(second.newConflicts, 0)
        XCTAssertEqual(third.newConflicts, 0)
        XCTAssertEqual(first.document.objectValue?["conflicts"]?.arrayValue?.count, 1)
        XCTAssertFalse(third.differsFromCloud, "a converged document is a fixed point")
    }

    func testConflictDropsWhenContentsBecomeIdentical() {
        let base = doc(playlists: [playlist("X", name: "Base")])
        let a = doc(playlists: [playlist("X", name: "Edit A", updatedAt: 200)])
        let b = doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)])
        let withConflict = M.mergeAppliedFromBase(base: base, local: a, cloud: b, context: ctx("A", "B")).document
        // The user renames the kept copy to the other version's content: they are now identical.
        let nowSame = doc(playlists: [playlist("X", name: "Edit A", updatedAt: 400)])
        let out = M.mergeAppliedFromBase(base: withConflict, local: nowSame, cloud: withConflict, context: ctx("A", "B")).document
        XCTAssertNil(out.objectValue?["conflicts"], "identical conflicts are dropped")
    }

    func testBothAddDifferentPlaylistsKeepsBoth() {
        let base = doc()
        let a = doc(playlists: [playlist("P", name: "From A")])
        let b = doc(playlists: [playlist("Q", name: "From B")])
        let merged = mergeBothWays(base: base, a: a, b: b)
        XCTAssertEqual(names(merged).sorted(), ["P", "Q"])
    }

    // MARK: - First run and convergence

    func testFirstRunWithoutBaseUnionsAndConflictsOnlyOnRealDifference() {
        let a = doc(playlists: [playlist("X", name: "Same"), playlist("P", name: "A only")])
        let b = doc(playlists: [playlist("X", name: "Same", lastPlayedAt: 5), playlist("Q", name: "B only")])
        let merged = mergeBothWays(base: nil, a: a, b: b)
        XCTAssertEqual(names(merged).sorted(), ["P", "Q", "X"])
        XCTAssertNil(merged.objectValue?["conflicts"], "bookkeeping-only difference is not a conflict")
    }

    func testFirstRunSameIdDifferentContentIsConflict() {
        let a = doc(playlists: [playlist("X", name: "One", updatedAt: 1)])
        let b = doc(playlists: [playlist("X", name: "Two", updatedAt: 2)])
        let merged = mergeBothWays(base: nil, a: a, b: b)
        XCTAssertEqual(merged.objectValue?["conflicts"]?.arrayValue?.count, 1)
    }

    /// Three devices, one that only plays (an Apple TV), all converge on the same bytes.
    func testThreeDevicesConvergeWithPlayOnlyDevice() {
        let base = doc(playlists: [playlist("X", name: "X")])
        let phone = doc(playlists: [playlist("X", name: "X"), playlist("P", name: "Phone import")])
        let tv = doc(playlists: [playlist("X", name: "X", lastPlayedAt: 77)])
        // phone pushes, tv merges, tv pushes, phone merges.
        let afterTV = M.mergeAppliedFromBase(base: base, local: tv, cloud: phone, context: ctx("TV", "Phone")).document
        let afterPhone = M.mergeAppliedFromBase(base: phone, local: phone, cloud: afterTV, context: ctx("Phone", "TV")).document
        XCTAssertEqual(names(afterPhone).sorted(), ["P", "X"])
        XCTAssertEqual(playlist(in: afterPhone, "X")?["lastPlayedAt"]?.numberValue, 77)
        let again = M.mergeAppliedFromBase(base: afterPhone, local: afterPhone, cloud: afterPhone, context: ctx("TV", "Phone"))
        XCTAssertFalse(again.differsFromCloud)
    }

    /// Symmetry over many generated pairs of small documents, with and without a base.
    func testSymmetryOverGeneratedCases() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            func randomDoc() -> SyncJSON {
                var pls: [SyncJSON] = []
                for id in ["X", "Y", "Z", "P"] where Bool.random(using: &rng) {
                    let name = ["a", "b", "c"].randomElement(using: &rng)!
                    let updated = Double(Int.random(in: 1...5, using: &rng))
                    let played: Double? = Bool.random(using: &rng) ? Double(Int.random(in: 1...9, using: &rng)) : nil
                    pls.append(playlist(id, name: name, updatedAt: updated, lastPlayedAt: played))
                }
                var tombs: [String: [String: Double]] = [:]
                for id in ["Y", "Z"] where Int.random(in: 0..<4, using: &rng) == 0 {
                    tombs["playlists", default: [:]][id] = now - Double(Int.random(in: 1...9, using: &rng))
                }
                return doc(playlists: pls, tombstones: tombs)
            }
            let base: SyncJSON? = Bool.random(using: &rng) ? randomDoc() : nil
            let a = randomDoc(), b = randomDoc()
            let ab = M.mergeAppliedFromBase(base: base, local: a, cloud: b, context: ctx("A", "B", localMs: 5, cloudMs: 7))
            let ba = M.mergeAppliedFromBase(base: base, local: b, cloud: a, context: ctx("B", "A", localMs: 7, cloudMs: 5))
            // The applied set carries each device's own tag, so the symmetry is of the copies that leave the device.
            XCTAssertEqual(M.outgoing(ab.document).canonicalData, M.outgoing(ba.document).canonicalData)
            // Fixed point: merging the result with itself as base/local/cloud changes nothing.
            let settled = M.mergeAppliedFromBase(base: ab.document, local: ab.document, cloud: ab.document, context: ctx("A", "B"))
            XCTAssertFalse(settled.differsFromCloud)
            // Every playlist either survives or was tombstoned (or was in a conflict entry).
            let kept = Set(names(ab.document))
            let all = Set(names(a)).union(names(b))
            for id in all where !kept.contains(id) {
                let tombed = ab.document.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue?[id] != nil
                let inConflict = (ab.document.objectValue?["conflicts"]?.arrayValue ?? []).contains {
                    $0.objectValue?["id"]?.stringValue == id
                }
                XCTAssertTrue(tombed || inConflict, "playlist \(id) vanished without a tombstone")
            }
        }
    }

    // MARK: - Unknown top-level fields and single-value fields

    func testUnknownTopLevelFieldSurvives() {
        let a = doc(playlists: [playlist("X", name: "X")], unknown: ["futureThing": .string("v2")])
        let b = doc(playlists: [playlist("X", name: "X")])
        let merged = mergeBothWays(base: nil, a: a, b: b)
        XCTAssertEqual(merged.objectValue?["futureThing"]?.stringValue, "v2")
    }

    func testLastAddTargetFollowsTheSideThatChanged() {
        let base = SyncJSON.object(["kind": .string("pocket"), "id": .string("old")])
        let changed = SyncJSON.object(["kind": .string("playlist"), "id": .string("new")])
        var a = doc(); var b = doc()
        a.setObject("lastAddTarget", changed)
        b.setObject("lastAddTarget", base)
        var baseDoc = doc(); baseDoc.setObject("lastAddTarget", base)
        let merged = M.mergeAppliedFromBase(base: baseDoc, local: a, cloud: b, context: ctx("A", "B")).document
        XCTAssertEqual(merged.objectValue?["lastAddTarget"], changed)
    }

    // MARK: - Apple Music link (amPlaylistId)

    private func pocket(_ id: String, name: String, updatedAt: Double, amPlaylistId: String?) -> SyncJSON {
        var o: [String: SyncJSON] = ["id": .string(id), "name": .string(name), "updatedAt": .number(updatedAt),
                                     "createdAt": .number(10)]
        if let amPlaylistId { o["amPlaylistId"] = .string(amPlaylistId) }
        return .object(o)
    }

    func testAmPlaylistIdSurvivesAnUnrelatedEditOnTheOtherSide() {
        // This device renamed the pocket. The other copy (marked, same clock as the base) has no link. A link is
        // dropped only by a change to the link itself, never by an unrelated edit, so the link stays.
        let base = doc(pockets: [pocket("P", name: "A", updatedAt: 100, amPlaylistId: "pl.1")])
        let local = doc(pockets: [pocket("P", name: "B", updatedAt: 200, amPlaylistId: "pl.1")])
        let cloud = doc(pockets: [pocket("P", name: "A", updatedAt: 100, amPlaylistId: nil)])
        let out = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("A", "C"))
        let p = out.document.objectValue?["pockets"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(p?["amPlaylistId"]?.stringValue, "pl.1")
        XCTAssertEqual(p?["name"]?.stringValue, "B")
        XCTAssertEqual(out.newConflicts, 0)
    }

    func testAmPlaylistIdChangedToDifferentValuesOnBothSidesIsOneConflict() {
        // Both devices re-linked the pocket to different Apple Music playlists. The newer link wins, and the other
        // link is kept as a conflict, not discarded.
        let base = doc(pockets: [pocket("P", name: "A", updatedAt: 100, amPlaylistId: "pl.1")])
        let local = doc(pockets: [pocket("P", name: "A", updatedAt: 300, amPlaylistId: "pl.2")])
        let cloud = doc(pockets: [pocket("P", name: "A", updatedAt: 200, amPlaylistId: "pl.3")])
        let out = M.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx("A", "C"))
        let p = out.document.objectValue?["pockets"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(p?["amPlaylistId"]?.stringValue, "pl.2")
        XCTAssertEqual(out.newConflicts, 1)
    }

    func testAppleMusicRandomNodeIdsDoNotDuplicateASong() {
        // Apple Music source sync gives the same song a random nodeId on each device. Both devices added s1 on
        // their own (no base). It must appear once, not once per nodeId.
        func amPlaylist(_ node: String) -> SyncJSON {
            let child = SyncJSON.object(["nodeId": .string(node), "kind": .string("song"), "songId": .string("s1")])
            let seq = SyncJSON.object(["nodeId": .string("seq_p1"), "kind": .string("sequence"), "children": .array([child])])
            return .object(["id": .string("p1"), "name": .string("Mix"), "updatedAt": .number(100),
                            "createdAt": .number(10), "sequences": .array([seq])])
        }
        let out = M.mergeAppliedFromBase(base: nil, local: doc(playlists: [amPlaylist("ax1")]),
                          cloud: doc(playlists: [amPlaylist("bx9")]), context: ctx("A", "B"))
        let children = out.document.objectValue?["playlists"]?.arrayValue?.first?.objectValue?["sequences"]?
            .arrayValue?.first?.objectValue?["children"]?.arrayValue ?? []
        XCTAssertEqual(children.count, 1)
        XCTAssertEqual(out.newConflicts, 0)
    }

    func testPocketInADeletedFolderGoesToTheTopLevel() {
        // A folder deleted elsewhere must not hide a pocket: its folderId is cleared, as for playlists.
        let p = SyncJSON.object(["id": .string("P"), "name": .string("A"), "updatedAt": .number(100),
                                 "createdAt": .number(10), "folderId": .string("F")])
        let out = M.mergeAppliedFromBase(base: nil, local: doc(pockets: [p]), cloud: doc(pockets: [p]), context: ctx("A", "B"))
        XCTAssertNil(out.document.objectValue?["pockets"]?.arrayValue?.first?.objectValue?["folderId"])
    }

    // MARK: - Duplicates: settled entries, expiry, distinct pairs, folds (docs/design/playlist-duplicates.md §7)

    private let settledSpan: Double = 180 * 24 * 60 * 60 * 1000

    /// An entry for playlist X with one losing name. Two entries with the same name share a conflictKey.
    private func clashEntry(_ name: String, resolvedAt: Double? = nil) -> SyncJSON {
        var o: [String: SyncJSON] = ["kind": .string("playlists"), "id": .string("X"), "at": .number(200),
                                     "payload": playlist("X", name: name, updatedAt: 200)]
        if let resolvedAt {
            o["resolvedAt"] = .number(resolvedAt)
            o["resolution"] = .string("kept")
        }
        return .object(o)
    }

    private func fold(_ e: [SyncJSON]) -> SyncJSON {
        e.dropFirst().reduce(e[0]) { M.preferredConflict($0, $1) }
    }

    func testConflictJoinIsCommutativeAssociativeAndIdempotent() {
        let open1 = clashEntry("Open one")
        let open2 = clashEntry("Open two")
        let settled500 = clashEntry("Open one", resolvedAt: 500)
        let settled700 = clashEntry("Open one", resolvedAt: 700)
        let items = [open1, settled500, settled700, open2]
        let forward = fold(items), backward = fold(Array(items.reversed())), rotated = fold(Array(items.dropFirst()) + [items[0]])
        XCTAssertEqual(forward.canonicalData, backward.canonicalData, "order of the join does not matter")
        XCTAssertEqual(forward.canonicalData, rotated.canonicalData)
        // Associative: grouping does not matter.
        let left = M.preferredConflict(M.preferredConflict(open1, settled500), settled700)
        let right = M.preferredConflict(open1, M.preferredConflict(settled500, settled700))
        XCTAssertEqual(left.canonicalData, right.canonicalData)
        // Idempotent.
        XCTAssertEqual(M.preferredConflict(settled700, settled700).canonicalData, settled700.canonicalData)
        XCTAssertEqual(M.preferredConflict(open1, open1).canonicalData, open1.canonicalData)
    }

    func testSettledBeatsOpenFromEitherSideAndLaterSettlementWins() {
        let open = clashEntry("Same name")
        let settled = clashEntry("Same name", resolvedAt: 500)
        XCTAssertEqual(M.preferredConflict(open, settled).canonicalData, settled.canonicalData, "settled beats open from the left")
        XCTAssertEqual(M.preferredConflict(settled, open).canonicalData, settled.canonicalData, "settled beats open from the right")
        let later = clashEntry("Same name", resolvedAt: 900)
        XCTAssertEqual(M.preferredConflict(settled, later).canonicalData, later.canonicalData)
        XCTAssertEqual(M.preferredConflict(later, settled).canonicalData, later.canonicalData)
    }

    func testUnionKeepsTheSettledEntryWhenEitherDeviceHoldsTheOpenOne() {
        // The stale device still holds the open clash; the cloud holds its settlement. Both orders keep the settled one, once.
        let local = doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)], conflicts: [clashEntry("Edit A")])
        let cloud = doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)],
                        conflicts: [clashEntry("Edit A", resolvedAt: now - 1_000)])
        let merged = mergeBothWays(base: nil, a: local, b: cloud)
        let conflicts = merged.objectValue?["conflicts"]?.arrayValue ?? []
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertNotNil(conflicts.first?.objectValue?["resolvedAt"], "a stale device does not reopen a settled clash")
    }

    func testSettledClashSurvivesWhenItsContentIsInPlace() {
        // The in-place copy already says what the settled entry holds. An open entry would be dropped as already applied;
        // a settled one stays.
        let settled = clashEntry("Edit B", resolvedAt: now - 1_000)
        let open = clashEntry("Edit B")
        let withSettled = M.mergeAppliedFromBase(base: nil, local: doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)],
                                                                       conflicts: [settled]),
                                                 cloud: doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)]),
                                                 context: ctx("A", "B"))
        XCTAssertEqual(withSettled.document.objectValue?["conflicts"]?.arrayValue?.count, 1)
        let withOpen = M.mergeAppliedFromBase(base: nil, local: doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)],
                                                                    conflicts: [open]),
                                              cloud: doc(playlists: [playlist("X", name: "Edit B", updatedAt: 300)]),
                                              context: ctx("A", "B"))
        XCTAssertNil(withOpen.document.objectValue?["conflicts"], "an open entry that matches the copy in place is dropped, as before")
    }

    func testSettledEntryExpiresAtOneHundredEightyDaysAfterResolution() {
        let live: [String: SyncJSON] = ["reason": .string("version"), "resolvedAt": .number(now - settledSpan + 1_000)]
        let expired: [String: SyncJSON] = ["reason": .string("version"), "resolvedAt": .number(now - settledSpan - 1_000)]
        XCTAssertFalse(M.isExpired(live, nowMs: now))
        XCTAssertTrue(M.isExpired(expired, nowMs: now))
        let openClash: [String: SyncJSON] = ["kind": .string("playlists"), "at": .number(1)]
        XCTAssertFalse(M.isExpired(openClash, nowMs: now), "an open clash never expires")
        let distinct: [String: SyncJSON] = ["reason": .string("distinct"), "resolvedAt": .number(1)]
        XCTAssertFalse(M.isExpired(distinct, nowMs: now), "a distinct pair does not expire by age")
    }

    func testExpiryAloneUploadsNothing() {
        // The cloud holds only an expired settled entry, and the merge drops it: the copy differs from nothing, so no upload.
        let expired = clashEntry("Old", resolvedAt: now - settledSpan - 1_000)
        let cloud = doc(playlists: [playlist("X", name: "Kept", updatedAt: 300)], conflicts: [expired])
        let out = M.mergeAppliedFromBase(base: cloud, local: cloud, cloud: cloud, context: ctx("A", "B"))
        XCTAssertNil(out.document.objectValue?["conflicts"])
        XCTAssertFalse(out.differsFromCloud, "expiry alone never makes a device push")
    }

    func testRemovalWhoseStampMatchesASettlementIsBornSettled() {
        let song = "sng_0123456789ab"
        let removal = SyncJSON.object(["kind": .string("playlists"), "id": .string("X"), "reason": .string("removal"),
                                       "rev": .number(1), "at": .number(now - 700), "scope": .string("playlists/X/sequences/c1"),
                                       "key": .string("songId:\(song)#0"), "after": .null])
        let settlement = SyncJSON.object(["kind": .string("playlists"), "id": .string("X"), "at": .number(100),
                                          "payload": playlist("X", name: "Kept"), "resolvedAt": .number(now - 700),
                                          "resolution": .string("replaced")])
        let out: [String: SyncJSON] = ["playlists": .array([playlist("X", name: "Kept")])]
        let settled = M.settleConflicts([removal, settlement], out: out, nowMs: now)
        let born = settled.first { $0.objectValue?["reason"]?.stringValue == "removal" }
        XCTAssertEqual(born?.objectValue?["resolvedAt"]?.numberValue, now - 700, "same playlist, same stamp: born settled")
        let other = SyncJSON.object(["kind": .string("playlists"), "id": .string("X"), "reason": .string("removal"),
                                     "rev": .number(1), "at": .number(now - 701), "scope": .string("playlists/X/sequences/c1"),
                                     "key": .string("songId:\(song)#0"), "after": .null])
        let notBorn = M.settleConflicts([other, settlement], out: out, nowMs: now).first {
            $0.objectValue?["reason"]?.stringValue == "removal"
        }
        XCTAssertNil(notBorn?.objectValue?["resolvedAt"], "a different stamp stays open")
    }

    /// Folding B into A deletes B: B's own delete entry carries B's id, while the settlement is the version entry at A.
    func testDeleteOfAFoldedCopyIsBornSettled() {
        let gone = playlist("B", name: "Old B")
        let version = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("version"),
                                       "from": .string("B"), "at": .number(now - 1_000), "payload": gone,
                                       "resolvedAt": .number(now - 1_000), "resolution": .string("merged")])
        let out: [String: SyncJSON] = ["playlists": .array([playlist("A", name: "Kept")])]
        func resolvedAt(deletedAt: Double) -> Double? {
            let entry = M.deleteEntry(kind: "playlists", id: "B", rev: 1, at: deletedAt, payload: gone)
            return M.settleConflicts([entry, version], out: out, nowMs: now)
                .first { $0.objectValue?["reason"]?.stringValue == "delete" }?.objectValue?["resolvedAt"]?.numberValue
        }
        XCTAssertEqual(resolvedAt(deletedAt: now - 1_000), now - 1_000, "the fold's own delete is not asked about")
        XCTAssertNil(resolvedAt(deletedAt: now - 900), "a delete made at another time stays open")
    }

    /// Text that mixes composed and decomposed accents has one order: by UTF-8 bytes ("e" + U+0301 is 0x65…, "é" is 0xC3…).
    func testKeysWithTwoSpellingsOfAnAccentHaveOneOrder() {
        let composed = "caf\u{E9} a", decomposed = "cafe\u{301} b", plain = "cafz"
        for input in [[composed, decomposed, plain], [plain, composed, decomposed], [decomposed, plain, composed]] {
            XCTAssertEqual(input.byteSorted().map { Array($0.utf8) }, [decomposed, plain, composed].map { Array($0.utf8) })
        }
    }

    func testDistinctPairIsKeptWhileBothIdsLiveAndDroppedWhenOneIsGone() {
        let distinct = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("distinct"),
                                        "key": .string("A|B"), "resolvedAt": .number(500)])
        let both: [String: SyncJSON] = ["playlists": .array([playlist("A", name: "a"), playlist("B", name: "b")])]
        XCTAssertEqual(M.settleConflicts([distinct], out: both, nowMs: now).count, 1)
        let oneGone: [String: SyncJSON] = ["playlists": .array([playlist("A", name: "a")])]
        XCTAssertEqual(M.settleConflicts([distinct], out: oneGone, nowMs: now).count, 0)
    }

    func testDistinctPairsWithOneIdAreDifferentEntries() {
        let ab = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("distinct"),
                                  "key": .string("A|B")])
        let ac = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("distinct"),
                                  "key": .string("A|C")])
        XCTAssertNotEqual(M.conflictKey(ab), M.conflictKey(ac), "one entry per pair")
        let v1 = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("version"), "from": .string("B"),
                                  "payload": playlist("A", name: "x")])
        let v2 = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("version"), "from": .string("C"),
                                  "payload": playlist("A", name: "x")])
        XCTAssertNotEqual(M.conflictKey(v1), M.conflictKey(v2), "two folds into one survivor are two entries")
    }

    func testFoldFollowsChainsAndStopsAtCycles() {
        XCTAssertEqual(M.followFold("C", folds: ["C": ["B"], "B": ["A"]], alive: ["A"]), "A", "a chain ends at the live survivor")
        XCTAssertEqual(M.followFold("B", folds: ["B": ["C"], "C": ["B"]], alive: []), "B", "a cycle with no survivor is left alone")
        XCTAssertEqual(M.followFold("A", folds: ["A": ["B"]], alive: ["A"]), "A", "a live id never moves")
        XCTAssertEqual(M.followFold("B", folds: ["B": ["A", "C"]], alive: ["C"]), "C", "the other survivor, when the first is gone")
    }

    /// Two devices fold B into A. Both orders produce one document, the references point at A, and the next pass uploads nothing.
    func testFoldRedirectsReferencesInEveryOrderAndConverges() {
        let aPlaylist = playlist("A", name: "Survivor", updatedAt: 300)
        let bPlaylist = playlist("B", name: "Old B", updatedAt: 150)
        let aPocket = SyncJSON.object(["id": .string("A"), "name": .string("pa"), "updatedAt": .number(100), "createdAt": .number(10),
                                       "childPocketIds": .array([])])
        let p1 = SyncJSON.object(["id": .string("P1"), "name": .string("p1"), "updatedAt": .number(100), "createdAt": .number(10),
                                  "childPocketIds": .array([.string("A"), .string("B")])])
        let q = playlist("Q", name: "Q", updatedAt: 100, extra: ["sequences": .array([.object([
            "id": .string("c1"), "children": .array([
                .object(["pocketId": .string("B"), "nodeId": .string("n1")]),
                .object(["pocketId": .string("A"), "nodeId": .string("n2")]),
            ]),
        ])])])
        let setlist = SyncJSON.object(["id": .string("S"), "playlistId": .string("B"), "name": .string("set"), "updatedAt": .number(100),
                                       "createdAt": .number(10)])
        let playlistFold = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("version"),
                                            "from": .string("B"), "at": .number(150), "payload": bPlaylist,
                                            "resolvedAt": .number(now - 1_000), "resolution": .string("replaced")])
        let pocketFold = SyncJSON.object(["kind": .string("pockets"), "id": .string("A"), "reason": .string("version"),
                                          "from": .string("B"), "at": .number(100),
                                          "payload": .object(["id": .string("B"), "name": .string("pb"), "updatedAt": .number(90),
                                                              "createdAt": .number(10), "childPocketIds": .array([])]),
                                          "resolvedAt": .number(now - 1_000), "resolution": .string("replaced")])
        let folded = doc(playlists: [aPlaylist, q], pockets: [aPocket, p1], conflicts: [playlistFold, pocketFold],
                         unknown: ["setlists": .array([setlist])])
        let merged = mergeBothWays(base: nil, a: folded, b: folded)
        let out = merged.objectValue ?? [:]
        XCTAssertEqual(out["setlists"]?.arrayValue?.first?.objectValue?["playlistId"]?.stringValue, "A", "setlist follows its fold")
        XCTAssertEqual(p1Children(out), ["A"], "a pocket child that folded and duplicates an existing one is listed once")
        let nodes = (out["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == "Q" }?
            .objectValue?["sequences"]?.arrayValue?.first?.objectValue?["children"]?.arrayValue ?? []
        XCTAssertEqual(nodes.compactMap { $0.objectValue?["pocketId"]?.stringValue }, ["A"], "the playlist node follows the fold once")
        // Without the conflict entries, nothing in the document still refers to B.
        var withoutConflicts = out
        withoutConflicts["conflicts"] = nil
        XCTAssertFalse(String(decoding: SyncJSON.object(withoutConflicts).canonicalData, as: UTF8.self).contains("\"B\""),
                       "no reference to the folded id is left")
        let again = M.mergeAppliedFromBase(base: merged, local: merged, cloud: merged, context: ctx("A", "B"))
        XCTAssertFalse(again.differsFromCloud, "a further pass uploads nothing")
        XCTAssertEqual(again.newConflicts, 0)
    }

    /// A device that added a setlist and a pocket child on B while offline, against a cloud that folded B into A. Both orders
    /// agree, and the offline additions follow the fold to A.
    func testOfflineReferenceToAFoldedIdFollowsItInBothOrders() {
        let base = doc(playlists: [playlist("A", name: "Survivor"), playlist("B", name: "Old B")],
                       pockets: [SyncJSON.object(["id": .string("A"), "name": .string("pa"), "updatedAt": .number(100),
                                                  "createdAt": .number(10), "childPocketIds": .array([])]),
                                 SyncJSON.object(["id": .string("B"), "name": .string("pb"), "updatedAt": .number(90),
                                                  "createdAt": .number(10), "childPocketIds": .array([])]),
                                 SyncJSON.object(["id": .string("P1"), "name": .string("p1"), "updatedAt": .number(100),
                                                  "createdAt": .number(10), "childPocketIds": .array([])])])
        let offlineSetlist = SyncJSON.object(["id": .string("S"), "playlistId": .string("B"), "name": .string("set"),
                                              "updatedAt": .number(120), "createdAt": .number(120)])
        var local = base.objectValue ?? [:]
        local["setlists"] = .array([offlineSetlist])
        var localPockets = (base.objectValue?["pockets"]?.arrayValue ?? [])
        localPockets = localPockets.map { p in
            guard p.objectValue?["id"]?.stringValue == "P1", var o = p.objectValue else { return p }
            o["childPocketIds"] = .array([.string("B")])
            return .object(o)
        }
        local["pockets"] = .array(localPockets)
        let localDoc = SyncJSON.object(local)
        let playlistFold = SyncJSON.object(["kind": .string("playlists"), "id": .string("A"), "reason": .string("version"),
                                            "from": .string("B"), "at": .number(150),
                                            "payload": playlist("B", name: "Old B", updatedAt: 150),
                                            "resolvedAt": .number(now - 1_000), "resolution": .string("replaced")])
        let pocketFold = SyncJSON.object(["kind": .string("pockets"), "id": .string("A"), "reason": .string("version"),
                                          "from": .string("B"), "at": .number(90),
                                          "payload": .object(["id": .string("B"), "name": .string("pb"), "updatedAt": .number(90),
                                                              "createdAt": .number(10), "childPocketIds": .array([])]),
                                          "resolvedAt": .number(now - 1_000), "resolution": .string("replaced")])
        let cloudPockets: [SyncJSON] = [
            SyncJSON.object(["id": .string("A"), "name": .string("pa"), "updatedAt": .number(100), "createdAt": .number(10),
                             "childPocketIds": .array([])]),
            SyncJSON.object(["id": .string("P1"), "name": .string("p1"), "updatedAt": .number(100), "createdAt": .number(10),
                             "childPocketIds": .array([.string("A")])]),
        ]
        let cloudDoc = doc(playlists: [playlist("A", name: "Survivor")], pockets: cloudPockets,
                           tombstones: ["playlists": ["B": now - 1_000], "pockets": ["B": now - 1_000]],
                           conflicts: [playlistFold, pocketFold])
        let merged = mergeBothWays(base: base, a: localDoc, b: cloudDoc)
        let out = merged.objectValue ?? [:]
        XCTAssertEqual(out["setlists"]?.arrayValue?.first?.objectValue?["playlistId"]?.stringValue, "A",
                       "an offline setlist on the folded id follows the fold")
        XCTAssertEqual(p1Children(out), ["A"], "an offline pocket child on the folded id follows the fold, once")
        XCTAssertNil(playlist(in: merged, "B"), "the folded copy stays gone")
    }

    private func pocket(_ id: String, children: [String] = []) -> SyncJSON {
        .object(["id": .string(id), "name": .string("p" + id), "updatedAt": .number(100), "createdAt": .number(10),
                 "childPocketIds": .array(children.map { .string($0) })])
    }

    private func foldEntry(_ kind: String, from: String, into: String) -> SyncJSON {
        .object(["kind": .string(kind), "id": .string(into), "reason": .string("version"), "from": .string(from),
                 "at": .number(100), "payload": .object(["id": .string(from), "name": .string("old " + from)]),
                 "resolvedAt": .number(now - 1_000), "resolution": .string("merged")])
    }

    /// The survivor was once removed from the lists that hold the folded copy. The reference moves to the survivor and stays
    /// there on every later pass: the old removal must not take the folded content out of the list.
    func testAFoldIntoASlotWithAnOldRemovalStaysOnLaterPasses() {
        let removed = SyncJSON.object(["rev": .number(1), "present": .bool(false), "at": .number(now - 86_400_000)])
        let q = playlist("Q", name: "Q", updatedAt: 100, extra: ["sequences": .array([.object([
            "nodeId": .string("c1"), "children": .array([.object(["pocketId": .string("B"), "nodeId": .string("n1")])]),
        ])])])
        let start = doc(playlists: [q], pockets: [pocket("A"), pocket("P1", children: ["B"])],
                        conflicts: [foldEntry("pockets", from: "B", into: "A")],
                        unknown: ["memberRecords": .object([
                            "pockets/P1/childPocketIds": .object(["s:A#0": removed]),
                            "playlists/Q/sequences/nodeId:c1#0/children": .object(["pocketId:A#0": removed]),
                        ])])
        var current = mergeBothWays(base: nil, a: start, b: start)
        for pass in 1...3 {
            XCTAssertEqual(p1Children(current.objectValue ?? [:]), ["A"], "pocket child, pass \(pass)")
            let nodes = playlist(in: current, "Q")?["sequences"]?.arrayValue?.first?.objectValue?["children"]?.arrayValue ?? []
            XCTAssertEqual(nodes.compactMap { $0.objectValue?["pocketId"]?.stringValue }, ["A"], "playlist node, pass \(pass)")
            let next = M.mergeAppliedFromBase(base: current, local: current, cloud: M.outgoing(current), context: ctx("A", "B"))
            XCTAssertFalse(next.differsFromCloud, "pass \(pass) uploads nothing")
            current = next.document
        }
    }

    /// A folded id that came back and was deleted later was deleted by a person: its setlists stay deleted, and what pointed at
    /// it does not move to the survivor. The later delete is a ledger record (this build) or a tombstone alone (an older one).
    func testALaterDeleteOfAFoldedIdIsNotTheFold() {
        let setlist = SyncJSON.object(["id": .string("S"), "playlistId": .string("B"), "name": .string("set"),
                                       "updatedAt": .number(100), "createdAt": .number(10)])
        let later = now - 100
        let folds = [foldEntry("playlists", from: "B", into: "A"), foldEntry("pockets", from: "B", into: "A")]
        let stale = doc(playlists: [playlist("A", name: "Kept")], pockets: [pocket("A"), pocket("P1", children: ["B"])],
                        conflicts: folds, unknown: ["setlists": .array([setlist])])
        let record = SyncJSON.object(["rev": .number(3), "present": .bool(false), "at": .number(later), "seenMembers": .array([])])
        let records = SyncJSON.object(["playlists": .object(["B": record]), "pockets": .object(["B": record])])
        for ledgered in [true, false] {
            let cloud = doc(playlists: [playlist("A", name: "Kept")], pockets: [pocket("A"), pocket("P1", children: ["B"])],
                            tombstones: ["playlists": ["B": later], "pockets": ["B": later], "setlists": ["S": later]],
                            conflicts: folds, unknown: ledgered ? ["memberRecords": records] : [:])
            let out = mergeBothWays(base: stale, a: stale, b: cloud).objectValue ?? [:]
            XCTAssertEqual(out["setlists"]?.arrayValue?.count, 0, "the deleted setlist stays deleted (ledger: \(ledgered))")
            XCTAssertEqual(p1Children(out), ["B"], "the reference is not moved to the survivor (ledger: \(ledgered))")
        }
    }

    /// The larger count wins, never the sum: an intended repeat stays a repeat, and two folded copies side by side become one.
    func testAFoldKeepsIntendedRepeatsAndNeverAddsThemUp() {
        let folds = [foldEntry("pockets", from: "B", into: "A"), foldEntry("pockets", from: "C", into: "A")]
        for (before, after) in [(["B", "B"], ["A", "A"]), (["A", "B"], ["A"]), (["B", "A", "B"], ["A", "A"]),
                                (["B", "C"], ["A"]), (["B", "C", "B", "C"], ["A", "A"])] {
            let q = playlist("Q", name: "Q", updatedAt: 100, extra: ["sequences": .array([.object([
                "nodeId": .string("c1"), "children": .array(before.enumerated().map { i, id in
                    .object(["pocketId": .string(id), "nodeId": .string("n\(i)")])
                }),
            ])])])
            let merged = mergeBothWays(base: nil, a: doc(playlists: [q], pockets: [pocket("A")], conflicts: folds),
                                       b: doc(playlists: [q], pockets: [pocket("A")], conflicts: folds))
            let nodes = playlist(in: merged, "Q")?["sequences"]?.arrayValue?.first?.objectValue?["children"]?.arrayValue ?? []
            XCTAssertEqual(nodes.compactMap { $0.objectValue?["pocketId"]?.stringValue }, after, "\(before)")
        }
    }

    private func p1Children(_ out: [String: SyncJSON]) -> [String]? {
        let p1 = (out["pockets"]?.arrayValue ?? []).compactMap(\.objectValue).first { $0["id"]?.stringValue == "P1" }
        return p1?["childPocketIds"]?.arrayValue?.compactMap(\.stringValue)
    }

    // MARK: - Randomized devices (new and old builds, edits, plays, deletes, restores, offline gaps)

    private struct SimRng {
        var state: UInt64
        mutating func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
    }

    private struct PlaylistRecord: Equatable {
        var rev: Int
        var present: Bool
        var seen: [String]?
        var unfinished: Bool = false
    }

    private struct SimPlaylist {
        var name: String
        var updatedAt: Double
        var lastPlayedAt: Double?
        var members: [(node: String, song: String)]
        /// Sticker nodes: a list-node kind the shipped build does not know (it drops them when it reads a document).
        var stickers: [String] = []
        /// A field the shipped build does not know (it drops it on read and on its next save).
        var colour: String? = nil
    }

    /// A pocket in the simulation: its songs are plain string items (the merge identity is "s:<song>#n").
    private struct SimPocket {
        var name: String
        var updatedAt: Double
        var songs: [String]
    }

    private final class SimDevice {
        let name: String
        let isOld: Bool
        let clockOffset: Double
        var playlists: [String: SimPlaylist] = [:]
        var tombstones: [String: Double] = [:]
        var pockets: [String: SimPocket] = [:]
        var pocketTombstones: [String: Double] = [:]
        var pocketBackup: [String: SimPocket] = [:]
        // memberRecords.playlists (the playlist ledger): per playlist, its revision, whether it is present, and for a
        // delete the member keys the deleter held (`seen`).
        var ledger: [String: [String: PlaylistRecord]] = [:]
        var backup: [String: SimPlaylist] = [:]
        var base: SyncJSON?
        /// The device's file: its last saved copy as bytes, applied set included (never sent). Every sync reads it back.
        var file: Data?
        /// An old build's file has a save the shared copy does not have yet (its mtime is past its last push), so its next pass
        /// pushes the file. The shipped build pushes on mtime, not on a content comparison (CloudSyncService.pushDirty).
        var oldDirty = false
        init(name: String, isOld: Bool, clockOffset: Double) {
            self.name = name; self.isOld = isOld; self.clockOffset = clockOffset
        }
    }

    /// The member keys a playlist's members form in the merge (the merge's own identity: "songId:s4#0").
    private func seenKeys(_ members: [(node: String, song: String)]) -> [String] {
        var counts: [String: Int] = [:]
        return members.map { m in
            let key = "songId:\(m.song)"
            counts[key, default: 0] += 1
            return "\(key)#\(counts[key]! - 1)"   // the merge's keys are 0-based
        }
    }

    private func pairKey(_ pl: String, _ song: String) -> String { pl + "|" + song }

    /// The member keys a pocket's songs form in the merge ("songIds/s:s4#0"): the merge's own identity for pocket items.
    private func pocketSeenKeys(_ songs: [String]) -> [String] {
        var counts: [String: Int] = [:]
        return songs.map { s in
            let key = "s:\(s)"
            counts[key, default: 0] += 1
            return "songIds/\(key)#\(counts[key]! - 1)"
        }
    }

    /// Every (collection, song) pair a document holds, playlists and pockets alike (ids never collide across kinds).
    private func pairsOf(_ doc: SyncJSON) -> Set<String> {
        let decoded = simDecode(doc)
        var out = Set<String>()
        for pl in decoded.playlists {
            for m in pl.value.members { out.insert(pairKey(pl.key, m.song)) }
            for st in pl.value.stickers { out.insert(pairKey(pl.key, "sticker:\(st)")) }
        }
        for k in decoded.pockets { for s in k.value.songs { out.insert(pairKey(k.key, s)) } }
        return out
    }

    /// The songs a playlist or pocket holds in a document, nil when it is gone.
    private func songsNow(_ id: String, in doc: SyncJSON) -> [String]? {
        let decoded = simDecode(doc)
        if let p = decoded.playlists[id] { return p.members.map(\.song) }
        if let k = decoded.pockets[id] { return k.songs }
        return nil
    }

    /// The playlist as the device's last-synced base holds it (nil when there is none).
    private func simBasePlaylist(_ d: SimDevice, _ id: String) -> SyncJSON? {
        guard let pls = d.base?.objectValue?["playlists"]?.arrayValue else { return nil }
        return pls.first(where: { $0.objectValue?["id"]?.stringValue == id })
    }

    private func simEncode(_ playlists: [String: SimPlaylist], _ tombstones: [String: Double], marked: Bool,
                           ledger: [String: [String: PlaylistRecord]] = [:],
                           pockets: [String: SimPocket] = [:], pocketTombstones: [String: Double] = [:]) -> SyncJSON {
        var list: [SyncJSON] = []
        for id in playlists.keys.sorted() {
            guard let p = playlists[id] else { continue }
            var o: [String: SyncJSON] = ["id": .string(id), "name": .string(p.name),
                                         "updatedAt": .number(p.updatedAt), "createdAt": .number(10)]
            if let played = p.lastPlayedAt { o["lastPlayedAt"] = .number(played) }
            if let colour = p.colour { o["colour"] = .string(colour) }
            var children = p.members.map { SyncJSON.object(["nodeId": .string($0.node), "kind": .string("song"), "songId": .string($0.song)]) }
            children += p.stickers.map { SyncJSON.object(["nodeId": .string($0), "kind": .string("sticker")]) }
            o["sequences"] = .array([.object(["nodeId": .string("seq_\(id)"), "kind": .string("sequence"), "children": .array(children)])])
            list.append(.object(o))
        }
        var pocketList: [SyncJSON] = []
        for id in pockets.keys.sorted() {
            guard let k = pockets[id] else { continue }
            pocketList.append(.object(["id": .string(id), "name": .string(k.name), "updatedAt": .number(k.updatedAt),
                                       "createdAt": .number(10), "songIds": .array(k.songs.map { .string($0) })]))
        }
        var doc: [String: SyncJSON] = ["schemaVersion": .number(7), "pockets": .array(pocketList), "playlists": .array(list),
                                       "setlists": .array([]), "folders": .array([])]
        var tombs: [String: SyncJSON] = [:]
        if !tombstones.isEmpty { tombs["playlists"] = .object(tombstones.mapValues { .number($0) }) }
        if !pocketTombstones.isEmpty { tombs["pockets"] = .object(pocketTombstones.mapValues { .number($0) }) }
        if !tombs.isEmpty { doc["tombstones"] = .object(tombs) }
        if !ledger.isEmpty {
            doc["memberRecords"] = .object(ledger.mapValues { members in
                .object(members.mapValues { r in
                    var o: [String: SyncJSON] = ["rev": .number(Double(r.rev)), "present": .bool(r.present), "at": .number(now)]
                    if let seen = r.seen { o["seenMembers"] = .array(seen.map { .string($0) }) }
                    if r.unfinished { o["unfinished"] = .bool(true) }
                    return .object(o)
                })
            })
        }
        if marked { doc["syncFormat"] = .number(2) }
        return .object(doc)
    }

    private func simDecode(_ d: SyncJSON) -> (playlists: [String: SimPlaylist], tombstones: [String: Double], ledger: [String: [String: PlaylistRecord]],
                                              pockets: [String: SimPocket], pocketTombstones: [String: Double]) {
        var pks: [String: SimPocket] = [:]
        for item in d.objectValue?["pockets"]?.arrayValue ?? [] {
            guard let o = item.objectValue, let id = o["id"]?.stringValue else { continue }
            pks[id] = SimPocket(name: o["name"]?.stringValue ?? "", updatedAt: o["updatedAt"]?.numberValue ?? 0,
                                songs: (o["songIds"]?.arrayValue ?? []).compactMap(\.stringValue))
        }
        let pockTombs = (d.objectValue?["tombstones"]?.objectValue?["pockets"]?.objectValue ?? [:]).compactMapValues { $0.numberValue }
        var pls: [String: SimPlaylist] = [:]
        for item in d.objectValue?["playlists"]?.arrayValue ?? [] {
            guard let o = item.objectValue, let id = o["id"]?.stringValue else { continue }
            let kids = (o["sequences"]?.arrayValue ?? []).flatMap { $0.objectValue?["children"]?.arrayValue ?? [] }
            let members: [(node: String, song: String)] = kids.compactMap { c in
                guard let n = c.objectValue?["nodeId"]?.stringValue, let s = c.objectValue?["songId"]?.stringValue else { return nil }
                return (node: n, song: s)
            }
            let stickers = kids.compactMap { c -> String? in
                guard c.objectValue?["kind"]?.stringValue == "sticker" else { return nil }
                return c.objectValue?["nodeId"]?.stringValue
            }
            pls[id] = SimPlaylist(name: o["name"]?.stringValue ?? "", updatedAt: o["updatedAt"]?.numberValue ?? 0,
                                  lastPlayedAt: o["lastPlayedAt"]?.numberValue, members: members,
                                  stickers: stickers, colour: o["colour"]?.stringValue)
        }
        let tombs = (d.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue ?? [:]).compactMapValues { $0.numberValue }
        var ledger: [String: [String: PlaylistRecord]] = [:]
        for (scope, members) in d.objectValue?["memberRecords"]?.objectValue ?? [:] {
            for (id, v) in members.objectValue ?? [:] {
                guard let o = v.objectValue, let rev = o["rev"]?.numberValue, case .bool(let present)? = o["present"] else { continue }
                let seen = o["seenMembers"]?.arrayValue.map { $0.compactMap(\.stringValue) }
                var unfinished = false
                if case .bool(let u)? = o["unfinished"] { unfinished = u }
                ledger[scope, default: [:]][id] = PlaylistRecord(rev: Int(rev), present: present, seen: seen, unfinished: unfinished)
            }
        }
        return (pls, tombs, ledger, pks, pockTombs)
    }

    /// The shipped build's (44893991) typed read of a document, as a function on bytes. It keeps the top-level keys, pocket and
    /// playlist fields, and list-node fields its model has (CodingKeys), and it drops every list node whose kind it does not
    /// know (its LossyDecodableArray). Its save writes what this returns, so whatever is dropped here is gone from the file.
    private func oldBuildRead(_ data: Data) -> SyncJSON {
        guard let root = try? SyncJSON.parse(data), case .object(let o) = root else { return .object([:]) }
        let topKeys: Set<String> = ["schemaVersion", "pockets", "playlists", "setlists", "folders", "lastAddTarget", "recentAddTargets"]
        let pocketKeys: Set<String> = ["id", "name", "kind", "description", "songIds", "albumIds", "childPocketIds", "notes",
                                       "folderId", "songRepeats", "sourcePlaylistId", "sourceName", "sourceSongIds",
                                       "sourceSyncEnabled", "sourceSyncedAt", "lastPlayedAt", "amSyncDirection", "cleanOnly",
                                       "blackOnly", "recsEnabled", "amPlaylistId", "createdAt", "updatedAt"]
        let playlistKeys: Set<String> = ["id", "name", "description", "sequences", "targetMs", "folderId", "sourcePlaylistId",
                                         "sourceName", "sourceSongIds", "sourceSyncEnabled", "sourceSyncedAt", "amSyncDirection",
                                         "cleanOnly", "blackOnly", "recsEnabled", "amPlaylistId", "lastPlayedAt", "createdAt",
                                         "updatedAt"]
        let nodeKeys: Set<String> = ["nodeId", "kind", "songId", "albumId", "pocketId", "text", "name", "targetMs", "children",
                                     "note", "repeatCount"]
        let knownKinds: Set<String> = ["song", "album", "pocket", "text", "sequence"]
        func node(_ v: SyncJSON) -> SyncJSON? {
            guard case .object(var n) = v, let kind = n["kind"]?.stringValue, knownKinds.contains(kind) else { return nil }
            n = n.filter { nodeKeys.contains($0.key) }
            if let kids = n["children"]?.arrayValue { n["children"] = .array(kids.compactMap(node)) }
            return .object(n)
        }
        func entity(_ v: SyncJSON, keys: Set<String>, chapters: Bool) -> SyncJSON {
            guard case .object(var e) = v else { return v }
            e = e.filter { keys.contains($0.key) }
            if chapters, let seqs = e["sequences"]?.arrayValue { e["sequences"] = .array(seqs.compactMap(node)) }
            return .object(e)
        }
        var out: [String: SyncJSON] = [:]
        for (key, value) in o where topKeys.contains(key) {
            switch key {
            case "pockets": out[key] = .array((value.arrayValue ?? []).map { entity($0, keys: pocketKeys, chapters: false) })
            case "playlists": out[key] = .array((value.arrayValue ?? []).map { entity($0, keys: playlistKeys, chapters: true) })
            default: out[key] = value
            }
        }
        return .object(out)
    }

    /// One sync pass for one device. New builds merge; old builds overwrite the shared copy when they changed
    /// and otherwise adopt it (dropping the marker and the tombstones they do not know).
    /// `pushFails`: the push does not land (a failed upload, or a kill between the save and the push). The device keeps
    /// its saved file and its base, and restarts from the file.
    private func simSync(_ d: SimDevice, cloud: inout SyncJSON?, now: Double, pushFails: Bool = false,
                         check: (Set<String>, Set<String>) -> Void) {
        // The local copy goes through bytes too: what the store writes is what the next sync reads.
        guard let local = try? SyncJSON.parse(simEncode(d.playlists, d.isOld ? [:] : d.tombstones, marked: !d.isOld,
                                                        ledger: d.isOld ? [:] : d.ledger, pockets: d.pockets,
                                                        pocketTombstones: d.isOld ? [:] : d.pocketTombstones).canonicalData)
        else { XCTFail("seed \(simSeed): a local copy did not survive its own encode"); return }
        if d.isOld {
            if d.oldDirty || cloud == nil {
                // A failed push leaves the file dirty: the device pushes on a later pass, and does not pull over its own save.
                if pushFails {
                    // Counted only when the push was wanted: the shared copy does not already hold what this build would write.
                    if cloud.map({ $0.canonicalData != local.canonicalData }) ?? true { simHits["failed push", default: 0] += 1 }
                    return
                }
                // An old build's write over a cloud copy that holds something else: counted, so the run shows it happens.
                if let c = cloud, c.canonicalData != local.canonicalData { simHits["old build write over cloud", default: 0] += 1 }
                cloud = local
                d.oldDirty = false
                // An old build's write strips every delete record: a delete made before this write has lost its record.
                for id in deletedPlaylistIds { oldWroteAfterDelete.insert(id) }
            } else if let c = cloud, c != d.base {
                // A pull writes the shared bytes as they are, and the typed model reads them: unknown parts stay in the file
                // until this device's next save writes its typed model over them.
                let adopted = simDecode(oldBuildRead(c.canonicalData))
                d.playlists = adopted.playlists; d.tombstones = [:]
                d.pockets = adopted.pockets; d.pocketTombstones = [:]
            }
            d.base = cloud
            return
        }
        // The device's own applied set rides in its local copy, read back from its file bytes. No stand-in from the base:
        // a device with no saved set yet derives nothing, as on the first run.
        var localWithSet = local
        if let fileData = d.file {
            guard let saved = try? SyncJSON.parse(fileData) else { XCTFail("seed \(simSeed): the file did not parse"); return }
            if let applied = saved.objectValue?[CollectionsSyncMerge.appliedMembersKey], case .object(var o) = local {
                o[CollectionsSyncMerge.appliedMembersKey] = applied
                localWithSet = .object(o)
            }
        }
        let ctx = CollectionsSyncMerge.Context(localDevice: d.name, cloudDevice: "shared", localModifiedAtMs: now,
                                               cloudModifiedAtMs: now, nowMs: now)
        let merged = CollectionsSyncMerge.merge(base: d.base, local: localWithSet, cloud: cloud, context: ctx).document
        let records = merged.objectValue?["memberRecords"]?.objectValue ?? [:]
        XCTAssertFalse(records.values.contains { scope in (scope.objectValue ?? [:]).values.contains { $0.objectValue?["unfinished"] != nil } },
                       "a merged copy never carries an unfinished delete (playlists or pockets)")
        // The save: the file holds the merged copy with the set. Then the push (the pushed copy leaves without the set).
        let mergedBytes = merged.canonicalData
        d.file = mergedBytes
        let outgoing = CollectionsSyncMerge.outgoing(merged)
        // A push was wanted when the shared copy does not already hold what this device would upload.
        if pushFails, cloud.map({ $0.canonicalData != outgoing.canonicalData }) ?? true {
            simHits["failed push", default: 0] += 1
        }
        if !pushFails {
            cloud = outgoing
            d.base = outgoing
        }
        // The in-memory state is what a restart would read back from the file.
        guard let reloaded = try? SyncJSON.parse(mergedBytes) else { XCTFail("seed \(simSeed): the saved file did not parse"); return }
        let decoded = simDecode(reloaded)
        d.playlists = decoded.playlists; d.tombstones = decoded.tombstones; d.ledger = decoded.ledger
        d.pockets = decoded.pockets; d.pocketTombstones = decoded.pocketTombstones
    }

    func testRandomizedDevicesNeverLoseAMemberAndSettle() {
        for seed in 1...500 {
            runSimulation(seed: UInt64(seed))
        }
        // A rule no seed reaches tests nothing. Every operation and each rule below must be reached in at least 50 steps
        // across the 500 seeds; the counts are printed so a run records them. An operation counts only when it changed something,
        // a failed push only when a push was wanted, and an old build's write only when it replaced a different cloud copy.
        print("SIM_HITS \(simHits.sorted { $0.key < $1.key })")
        let rules = (0...10).map { "op \($0)" } + ["failed push", "removal by new build", "delete by new build",
                                                     "old build write over cloud"]
        for rule in rules {
            XCTAssertGreaterThanOrEqual(simHits[rule] ?? 0, 50, "the simulation reaches \(rule) in at least 50 steps")
        }
    }

    /// Steps taken per operation and per rule, across every seed run by the randomized test.
    private var simHits: [String: Int] = [:]

    /// Per seed: the playlists deleted by a new build, and those whose delete record an old build's write has since stripped.
    private var simSeed: UInt64 = 0
    private var deletedPlaylistIds = Set<String>()
    private var oldWroteAfterDelete = Set<String>()

    private func runSimulation(seed: UInt64) {
        simSeed = seed
        deletedPlaylistIds = []
        oldWroteAfterDelete = []
        var rng = SimRng(state: seed &* 2654435761 &+ 1)
        var cloud: SyncJSON?
        let oldIndex = seed % 2 == 0 ? 2 : -1
        let devices = (0..<3).map { i in
            SimDevice(name: ["A", "B", "C"][i], isOld: i == oldIndex,
                      clockOffset: Double(rng.next(2 * 86_400_000)) - 86_400_000)   // up to a day of skew
        }
        var now = 1_800_000_000_000.0
        var nextId = 0
        var added = Set<String>(), removed = Set<String>()
        // Each seed starts with two pockets on the first device, holding songs, so a pocket delete has members to lose.
        devices[0].pockets["kinit0"] = SimPocket(name: "Init0", updatedAt: 100, songs: ["i0a", "i0b"])
        devices[0].pockets["kinit1"] = SimPocket(name: "Init1", updatedAt: 100, songs: ["i1a"])
        for (id, pocket) in devices[0].pockets { for song in pocket.songs { added.insert(pairKey(id, song)) } }
        // Removals made by a NEW build (they write a removal record); an old build's removal is ignored by design.
        var removedByNewBuild = Set<String>()
        // Members a restore put back (a re-add): a removal they had is undone on purpose.
        var reAdded = Set<String>()
        // Members of a playlist a NEW build deleted. A deletion is a whole-playlist decision: if the other side edited
        // the playlist meanwhile it survives with its members (the tombstone rule), so these are not checked.
        var deletedByNewBuild = Set<String>()
        func checkNewDeviceKeepsMembers(_ d: SimDevice, before: SyncJSON, after: SyncJSON?) {
            // Every member the device or the shared copy held, that nobody removed, is still there (playlists and pockets).
            guard let after else { return }
            let afterPairs = pairsOf(after)
            for key in pairsOf(before) where !removed.contains(key) {
                XCTAssertTrue(afterPairs.contains(key), "seed \(seed): \(key) vanished on \(d.name) without a removal")
            }
        }

        // Operation numbers: a removal made before a NEW build deleted its playlist may come back if the playlist survives
        // because someone else edited it after the delete (the delete-then-edited exception, narrow: that playlist only).
        var opNo = 0
        var removedAt: [String: Int] = [:]
        var deletedPlaylistAt: [String: Int] = [:]
        for _ in 0..<60 {
            opNo += 1
            now += Double(rng.next(120_000))
            let d = devices[rng.next(3)]
            let stamp = now + d.clockOffset
            let ids = d.playlists.keys.sorted()
            let op = rng.next(11)
            // An operation counts only when it changed something (a no-op pick, such as a removal from an empty playlist, does not).
            var changed = false
            // An old build's local edit (cases 0-8) saves its typed model, so its next pass pushes the file.
            if d.isOld && op <= 8 { d.oldDirty = true }
            switch op {
            case 0, 1:
                if let id = ids.first(where: { _ in true }).map({ _ in ids[rng.next(ids.count)] }) {
                    d.playlists[id]?.name = "name\(rng.next(5))"; d.playlists[id]?.updatedAt = stamp
                    changed = true
                }
            case 2, 3:
                if ids.isEmpty || rng.next(4) == 0 {
                    nextId += 1
                    d.playlists["p\(nextId)"] = SimPlaylist(name: "P\(nextId)", updatedAt: stamp, lastPlayedAt: nil, members: [])
                    changed = true
                } else {
                    let id = ids[rng.next(ids.count)]
                    nextId += 1
                    let song = "s\(nextId)"
                    d.playlists[id]?.members.append((node: "n\(nextId)", song: song))
                    d.playlists[id]?.updatedAt = stamp
                    added.insert(pairKey(id, song))
                    changed = true
                }
            case 4:
                if let id = ids.first, !(d.playlists[id]?.members.isEmpty ?? true) {
                    let pick = rng.next(d.playlists[id]!.members.count)
                    let m = d.playlists[id]!.members.remove(at: pick)
                    removed.insert(pairKey(id, m.song))
                    if !d.isOld {
                        removedByNewBuild.insert(pairKey(id, m.song)); removedAt[pairKey(id, m.song)] = opNo
                        simHits["removal by new build", default: 0] += 1
                    }
                    d.playlists[id]?.updatedAt = stamp
                    changed = true
                }
            case 5:
                if !ids.isEmpty { d.playlists[ids[rng.next(ids.count)]]?.lastPlayedAt = stamp; changed = true }
            case 6:
                if !ids.isEmpty {
                    let id = ids[rng.next(ids.count)]
                    if let p = d.playlists.removeValue(forKey: id) {
                        changed = true
                        d.backup[id] = p
                        d.tombstones[id] = stamp
                        // The deleter writes a delete record at its highest known revision + 1, with the members in its local
                        // copy (what the store does; the base is a gap, see the doc).
                        if !d.isOld {
                            // The store's delete: the record holds the member keys this copy held, and is unfinished. The
                            // device's next merge (it has the base) derives the removals it did not sync, before any push.
                            let prior = d.ledger["playlists"]?[id]?.rev ?? 0
                            d.ledger["playlists", default: [:]][id] = PlaylistRecord(rev: prior + 1, present: false,
                                                                                    seen: seenKeys(p.members).sorted(),
                                                                                    unfinished: true)
                        }
                        // A deleted playlist is a whole-playlist decision (the tombstone rule): if the other side edited it
                        // meanwhile, the playlist and its members survive by design. So its members are not a member removal.
                        for m in p.members {
                            removed.insert(pairKey(id, m.song))
                            if !d.isOld { deletedByNewBuild.insert(pairKey(id, m.song)) }
                        }
                        for st in p.stickers { removed.insert(pairKey(id, "sticker:\(st)")) }
                        if !d.isOld {
                            deletedPlaylistAt[id] = opNo; deletedPlaylistIds.insert(id)
                            simHits["delete by new build", default: 0] += 1
                        }
                    }
                }
            case 7:
                // Backup import: the backup's playlist comes back under a FRESH id (the app's import never reuses an id).
                // It is a new playlist: nothing about the deleted one is restored or derived.
                if let id = d.backup.keys.sorted().first, let p = d.backup[id] {
                    changed = true
                    nextId += 1
                    let fresh = "pi\(nextId)"
                    d.playlists[fresh] = SimPlaylist(name: p.name, updatedAt: stamp, lastPlayedAt: nil,
                                                     members: p.members.map { (node: "\($0.node)i\(nextId)", song: $0.song) })
                    for m in p.members { added.insert(pairKey(fresh, m.song)) }
                    d.backup.removeValue(forKey: id)
                }
            case 8:
                // Pocket operations: create, add, remove, delete (a new build writes the unfinished delete record), and a
                // backup restore under a fresh id. Checked exactly like the playlist operations.
                let pids = d.pockets.keys.sorted()
                switch rng.next(6) {
                case 0:
                    changed = true
                    nextId += 1
                    d.pockets["k\(nextId)"] = SimPocket(name: "K\(nextId)", updatedAt: stamp, songs: [])
                case 1, 2:
                    if !pids.isEmpty {
                        let pid = pids[rng.next(pids.count)]
                        nextId += 1
                        let song = "s\(nextId)"
                        d.pockets[pid]?.songs.append(song)
                        d.pockets[pid]?.updatedAt = stamp
                        added.insert(pairKey(pid, song))
                        changed = true
                    }
                case 3:
                    if !pids.isEmpty {
                        let pid = pids[rng.next(pids.count)]
                        if let songs = d.pockets[pid]?.songs, !songs.isEmpty {
                            let song = d.pockets[pid]!.songs.remove(at: rng.next(songs.count))
                            removed.insert(pairKey(pid, song))
                            if !d.isOld { removedByNewBuild.insert(pairKey(pid, song)); removedAt[pairKey(pid, song)] = opNo }
                            d.pockets[pid]?.updatedAt = stamp
                            changed = true
                        }
                    }
                case 4:
                    // Prefer a pocket that has members: a delete of one is where the unsynced removals matter.
                    let filled = pids.filter { !(d.pockets[$0]?.songs.isEmpty ?? true) }
                    let choices = filled.isEmpty ? pids : filled
                    if !choices.isEmpty {
                        let pid = choices[rng.next(choices.count)]
                        if let k = d.pockets.removeValue(forKey: pid) {
                            changed = true
                            d.pocketBackup[pid] = k
                            d.pocketTombstones[pid] = stamp
                            if !d.isOld {
                                // The store's delete: the record holds the member keys this copy held, and is unfinished.
                                let prior = d.ledger["pockets"]?[pid]?.rev ?? 0
                                d.ledger["pockets", default: [:]][pid] = PlaylistRecord(rev: prior + 1, present: false,
                                                                                       seen: pocketSeenKeys(k.songs).sorted(),
                                                                                       unfinished: true)
                            }
                            for song in k.songs {
                                removed.insert(pairKey(pid, song))
                                if !d.isOld { deletedByNewBuild.insert(pairKey(pid, song)) }
                            }
                            if !d.isOld { deletedPlaylistAt[pid] = opNo; deletedPlaylistIds.insert(pid) }
                        }
                    }
                default:
                    if let pid = d.pocketBackup.keys.sorted().first, let k = d.pocketBackup[pid] {
                        changed = true
                        nextId += 1
                        let fresh = "ki\(nextId)"
                        d.pockets[fresh] = SimPocket(name: k.name, updatedAt: stamp, songs: k.songs)
                        for song in k.songs { added.insert(pairKey(fresh, song)) }
                        d.pocketBackup.removeValue(forKey: pid)
                    }
                }
            case 9:
                // The new build's own node kind and field (the shipped build cannot read either; see oldBuildRead).
                if !d.isOld, !ids.isEmpty {
                    let id = ids[rng.next(ids.count)]
                    changed = true
                    if rng.next(2) == 0 {
                        nextId += 1
                        d.playlists[id]?.stickers.append("st\(nextId)")
                        added.insert(pairKey(id, "sticker:st\(nextId)"))
                    } else {
                        d.playlists[id]?.colour = "c\(rng.next(4))"
                    }
                    d.playlists[id]?.updatedAt = stamp
                }
            default:
                let before = simEncode(d.playlists, d.isOld ? [:] : d.tombstones, marked: !d.isOld,
                                       pockets: d.pockets, pocketTombstones: d.isOld ? [:] : d.pocketTombstones)
                let cloudBefore = cloud
                let fileBefore = d.file
                // One sync in four fails to push (or is killed between the save and the push).
                let failPush = rng.next(4) == 0
                simSync(d, cloud: &cloud, now: stamp, pushFails: failPush) { _, _ in }
                // A sync changed something when the shared copy or this device's file moved.
                changed = (cloud?.canonicalData ?? Data()) != (cloudBefore?.canonicalData ?? Data()) || d.file != fileBefore
                if !d.isOld {
                    // A device whose push failed holds its members in its merged copy, not yet in the cloud: check that copy.
                    if failPush {
                        let held = simEncode(d.playlists, d.tombstones, marked: true, pockets: d.pockets, pocketTombstones: d.pocketTombstones)
                        checkNewDeviceKeepsMembers(d, before: before, after: held)
                    } else {
                        checkNewDeviceKeepsMembers(d, before: before, after: cloudBefore == nil ? nil : cloud)
                    }
                }
            }
            if changed { simHits["op \(op)", default: 0] += 1 }
        }

        // Settle: every device syncs until the shared copy stops changing. Then one more round must push nothing.
        for _ in 0..<4 {
            for d in devices { simSync(d, cloud: &cloud, now: now + d.clockOffset) { _, _ in } }
        }
        let settled = cloud
        for d in devices where !d.isOld { simSync(d, cloud: &cloud, now: now + d.clockOffset) { _, _ in } }
        XCTAssertEqual(cloud, settled, "seed \(seed): the shared copy still changes after settling")

        // Every member that was added and never removed survives in the settled copy, unless its playlist or pocket is gone.
        let settledDoc = cloud ?? .object([:])
        for key in added where !removed.contains(key) {
            let parts = key.split(separator: "|").map(String.init)
            if parts[1].hasPrefix("sticker:") {
                // A sticker added on a new build survives too (its playlist is not removed: removal adds it to `removed`).
                let st = String(parts[1].dropFirst("sticker:".count))
                guard let playlist = simDecode(settledDoc).playlists[parts[0]] else { continue }   // a gone playlist: nothing to check
                XCTAssertTrue(playlist.stickers.contains(st),
                              "seed \(seed): sticker \(st) lost from \(parts[0])")
                continue
            }
            guard let songs = songsNow(parts[0], in: settledDoc) else { continue }
            XCTAssertTrue(songs.contains(parts[1]), "seed \(seed): \(parts[1]) lost from \(parts[0])")
        }

        // The other direction: a member removed on a new build stays removed once the new builds have synced, unless
        // a restore re-added it. The only exception is a removal made on an old build, which is ignored (by design).
        for key in removedByNewBuild where !reAdded.contains(key) && !deletedByNewBuild.contains(key) {
            let parts = key.split(separator: "|").map(String.init)
            guard let songs = songsNow(parts[0], in: settledDoc) else { continue }
            // The one exception: a removal recorded before a NEW build deleted the playlist, where an OLD build's write
            // since then stripped the delete record, so the survivor cannot know the removal. Only with an old build in the
            // sequence; anywhere else a member coming back is a loss.
            if let dAt = deletedPlaylistAt[parts[0]], let rAt = removedAt[key], rAt < dAt,
               songs.contains(parts[1]) {
                XCTAssertTrue(oldWroteAfterDelete.contains(parts[0]),
                              "seed \(seed): \(parts[1]) came back to \(parts[0]) with no old build in the sequence")
                print("EXEMPT \(seed)")
                continue
            }
            XCTAssertFalse(songs.contains(parts[1]), "seed \(seed): \(parts[1]) came back to \(parts[0]) after a new-build removal")
        }
    }
}

private extension SyncJSON {
    mutating func setObject(_ key: String, _ value: SyncJSON) {
        guard case .object(var o) = self else { return }
        o[key] = value
        self = .object(o)
    }
}
