import XCTest
@testable import PocketDJ
// Pure merge: no app types, no main actor. Compiles with the merge source alone
// (apple/PocketDJ/Services/CloudSync/CollectionsSyncMerge.swift), so it can also be run as a
// plain swiftc test without xcodebuild.

final class CollectionsSyncMergeTests: XCTestCase {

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
        let ab = M.merge(base: base, local: a, cloud: b, context: ctx("A", "B", localMs: 5, cloudMs: 7))
        let ba = M.merge(base: base, local: b, cloud: a, context: ctx("B", "A", localMs: 7, cloudMs: 5))
        XCTAssertEqual(ab.document.canonicalData, ba.document.canonicalData,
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
        let first = M.merge(base: base, local: a, cloud: b, context: ctx("A", "B"))
        let second = M.merge(base: base, local: a, cloud: first.document, context: ctx("A", "B"))
        let third = M.merge(base: first.document, local: first.document, cloud: first.document, context: ctx("A", "B"))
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
        let withConflict = M.merge(base: base, local: a, cloud: b, context: ctx("A", "B")).document
        // The user renames the kept copy to the other version's content: they are now identical.
        let nowSame = doc(playlists: [playlist("X", name: "Edit A", updatedAt: 400)])
        let out = M.merge(base: withConflict, local: nowSame, cloud: withConflict, context: ctx("A", "B")).document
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
        let afterTV = M.merge(base: base, local: tv, cloud: phone, context: ctx("TV", "Phone")).document
        let afterPhone = M.merge(base: phone, local: phone, cloud: afterTV, context: ctx("Phone", "TV")).document
        XCTAssertEqual(names(afterPhone).sorted(), ["P", "X"])
        XCTAssertEqual(playlist(in: afterPhone, "X")?["lastPlayedAt"]?.numberValue, 77)
        let again = M.merge(base: afterPhone, local: afterPhone, cloud: afterPhone, context: ctx("TV", "Phone"))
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
            let ab = M.merge(base: base, local: a, cloud: b, context: ctx("A", "B", localMs: 5, cloudMs: 7))
            let ba = M.merge(base: base, local: b, cloud: a, context: ctx("B", "A", localMs: 7, cloudMs: 5))
            XCTAssertEqual(ab.document.canonicalData, ba.document.canonicalData)
            // Fixed point: merging the result with itself as base/local/cloud changes nothing.
            let settled = M.merge(base: ab.document, local: ab.document, cloud: ab.document, context: ctx("A", "B"))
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
        let merged = M.merge(base: baseDoc, local: a, cloud: b, context: ctx("A", "B")).document
        XCTAssertEqual(merged.objectValue?["lastAddTarget"], changed)
    }
}

private extension SyncJSON {
    mutating func setObject(_ key: String, _ value: SyncJSON) {
        guard case .object(var o) = self else { return }
        o[key] = value
        self = .object(o)
    }
}
