import XCTest
@testable import PocketDJ
// Pure merge: an OLDER build re-saves the collections document. It drops fields it does not know
// (import identity: importSourceId / importFingerprint; tombstones; conflicts). That loss must not count as
// an edit, and must not erase those fields on updated devices. Standalone: merge source + SyncJSON only.

final class CollectionsOldBuildResaveTests: XCTestCase {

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

    private func doc(_ playlists: [SyncJSON], tombstones: [String: Double]? = nil) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "schemaVersion": .number(7), "pockets": .array([]), "playlists": .array(playlists),
            "setlists": .array([]), "folders": .array([]),
        ]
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
        let merged = M.merge(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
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
        let merged = M.merge(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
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
        let merged = M.merge(base: nil, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
        XCTAssertEqual(conflictCount(merged.document), 0)
    }

    func testOldBuildOnOneSideOnlyKeepsIdentityFromBase() {
        // The playlist exists only on the old build's side now, but the base shows it had identity.
        let base = doc([playlist("p1", name: "Mix", newBuild: true)])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)])
        let cloud = doc([])
        let merged = M.merge(base: base, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["importSourceId"]?.stringValue, "src-p1")
    }

    // MARK: Not erased

    func testOldBuildResaveKeepsTombstonesFromTheUpdatedDevice() {
        // The old build's document has no `tombstones` key. The updated device's tombstone must survive, and a
        // copy the old build still holds must not come back.
        let cloud = doc([], tombstones: ["p1": now - 1_000])
        let oldLocal = doc([playlist("p1", name: "Mix", newBuild: false)])
        let merged = M.merge(base: nil, local: oldLocal, cloud: cloud, context: ctx("OldMac", "NewMac"))
        XCTAssertNil(entry(merged.document, "p1"), "the tombstoned playlist stays deleted")
        XCTAssertNotNil(merged.document.objectValue?["tombstones"], "the tombstone is not erased")
    }

    func testOldBuildResaveWithConflictsKeepsTheConflictList() {
        // Conflicts recorded by the updated build are carried through an old build's re-save.
        let conflict = SyncJSON.object(["kind": .string("playlists"), "id": .string("p1"),
                                        "device": .string("NewMac"), "payload": playlist("p1", name: "Other", newBuild: true)])
        var cloudDoc = doc([playlist("p1", name: "Mix", newBuild: true)]).objectValue ?? [:]
        cloudDoc["conflicts"] = .array([conflict])
        let merged = M.merge(base: nil, local: doc([playlist("p1", name: "Mix", newBuild: false)]),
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
        let merged = M.merge(base: base, local: local, cloud: cloud, context: ctx("NewMac", "OldTV"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix v2")
        XCTAssertEqual(conflictCount(merged.document), 1, "the stale copy is kept, not silently dropped")
    }

    func testStaleLocalCopyOlderThanBaseDoesNotRevertTheCloudEdit() {
        // Mirror image: the cloud has the newer edit and this device still holds an older copy.
        let base = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let local = doc([playlist("p1", name: "Mix", updatedAt: 100, newBuild: true)])
        let cloud = doc([playlist("p1", name: "Mix v2", updatedAt: 200, newBuild: true)])
        let merged = M.merge(base: base, local: local, cloud: cloud, context: ctx("OldTV", "NewMac"))
        XCTAssertEqual(entry(merged.document, "p1")?["name"]?.stringValue, "Mix v2")
        XCTAssertEqual(conflictCount(merged.document), 1)
    }

    // MARK: Nothing is dropped on the way into the merge

    func testCanonicalBytesKeepsFieldsAndNodeKindsThisBuildDoesNotKnow() {
        // A newer build's copy: an unknown top-level field, an unknown playlist field, and a node kind this build
        // has never heard of. The merge must carry all of them through, not strip them on normalize.
        let raw = Data(#"{"schemaVersion":99,"newTop":1,"playlists":[{"id":"P","name":"P","createdAt":1,"updatedAt":1,"newField":"keep","sequences":[{"nodeId":"n","kind":"hologram"}]}]}"#.utf8)
        let out = M.canonicalBytes(raw).flatMap { try? SyncJSON.parse($0) }
        XCTAssertEqual(out?.objectValue?["newTop"]?.numberValue, 1)
        let p = out?.objectValue?["playlists"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(p?["newField"]?.stringValue, "keep")
        XCTAssertEqual(p?["sequences"]?.arrayValue?.first?.objectValue?["kind"]?.stringValue, "hologram")
    }
}
