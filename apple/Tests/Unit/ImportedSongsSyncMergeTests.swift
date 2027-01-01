import XCTest
@testable import PocketDJ
// Pure merge: imported songs (union by id, tombstones for removals). No app types. Compiles with
// apple/PocketDJ/Services/CloudSync/ImportedSongsSyncMerge.swift and SyncJSON alone.

final class ImportedSongsSyncMergeTests: XCTestCase {

    /// The merge tests exercise the merge: the switch's default is ON for this class (the shipped default is OFF).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private typealias M = ImportedSongsSyncMerge

    // Small on purpose: the fixtures use small tombstone times, which must sit inside the 180-day retention
    // window (cutoff = now - retention). With a real epoch "now" they would be pruned.
    private let now: Double = 10_000

    private func song(_ id: String, addedAt: Double, title: String = "T") -> SyncJSON {
        .object([
            "songId": .string(id), "title": .string(title), "artist": .string("Artist"),
            "addedAtMs": .number(addedAt),
        ])
    }

    private func doc(songs: [SyncJSON] = [], albums: [SyncJSON] = [],
                     tombstones: [String: Double] = [:]) -> SyncJSON {
        var o: [String: SyncJSON] = [
            "schemaVersion": .number(1), "songs": .array(songs), "albums": .array(albums),
        ]
        if !tombstones.isEmpty {
            o["tombstones"] = .object(["songs": .object(tombstones.mapValues { .number($0) })])
        }
        return .object(o)
    }

    /// Merge from `a` against `b` and check the mirror merge is identical (symmetry).
    @discardableResult
    private func mergeBothWays(_ a: SyncJSON, _ b: SyncJSON, file: StaticString = #filePath,
                               line: UInt = #line) -> SyncJSON {
        let ab = M.merge(local: a, cloud: b, nowMs: now)
        let ba = M.merge(local: b, cloud: a, nowMs: now)
        XCTAssertEqual(ab.canonicalData, ba.canonicalData, "merge must be symmetric", file: file, line: line)
        return ab
    }

    private func songIds(_ d: SyncJSON) -> [String] {
        (d.objectValue?["songs"]?.arrayValue ?? []).compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    private func tombstone(_ d: SyncJSON, _ id: String) -> Double? {
        d.objectValue?["tombstones"]?.objectValue?["songs"]?.objectValue?[id]?.numberValue
    }

    // MARK: Union

    func testSongOnOneSideOnlyIsKept() {
        // Device A imported a playlist with an out-of-catalog song; device B only plays (empty file).
        let merged = mergeBothWays(doc(songs: [song("S1", addedAt: 100)]), doc())
        XCTAssertEqual(songIds(merged), ["S1"])
    }

    func testDisjointImportsUnion() {
        let merged = mergeBothWays(doc(songs: [song("S1", addedAt: 100)]),
                                   doc(songs: [song("S2", addedAt: 200)]))
        XCTAssertEqual(songIds(merged), ["S1", "S2"])
    }

    func testSameIdNewerCopyWins() {
        let older = song("S1", addedAt: 100, title: "Old")
        let newer = song("S1", addedAt: 300, title: "New")
        let merged = mergeBothWays(doc(songs: [older]), doc(songs: [newer]))
        let title = merged.objectValue?["songs"]?.arrayValue?.first?.objectValue?["title"]?.stringValue
        XCTAssertEqual(title, "New")
        XCTAssertEqual(songIds(merged), ["S1"])
    }

    func testAlbumsUnionByIdWithoutTombstones() {
        let album = SyncJSON.object(["albumId": .string("A1"), "name": .string("Album"),
                                     "artist": .string("X"), "trackIds": .array([]), "addedAtMs": .number(5)])
        let merged = mergeBothWays(doc(albums: [album]), doc())
        XCTAssertEqual(merged.objectValue?["albums"]?.arrayValue?.count, 1)
    }

    // MARK: Removal

    func testRemovalWinsOverAStaleCopy() {
        // A removed S1 later than B's copy was added. B's stale copy must not bring it back.
        let merged = mergeBothWays(doc(tombstones: ["S1": 2_000]),
                                   doc(songs: [song("S1", addedAt: 1_000)]))
        XCTAssertEqual(songIds(merged), [])
        XCTAssertEqual(tombstone(merged, "S1"), 2_000)
    }

    func testOldBuildResaveWithoutTombstonesDoesNotResurrect() {
        // An old build re-saves its copy: the document has no `tombstones` key at all. The tombstone
        // from the new build must survive the re-save, and the removed song must stay removed.
        let newBuild = doc(songs: [], tombstones: ["S1": 2_000])
        let oldBuild = doc(songs: [song("S1", addedAt: 1_000)])
        let merged = mergeBothWays(newBuild, oldBuild)
        XCTAssertEqual(songIds(merged), [])
        XCTAssertEqual(tombstone(merged, "S1"), 2_000, "an old-build re-save must not erase the tombstone")
    }

    func testReimportBringsBackARemovedSong() {
        // S1 was removed at 2000. A later re-import is stamped past the tombstone, so it survives the merge
        // on both devices, whatever order the copies arrive in.
        let reimported = M.stamp(addedAtMs: 1_000, tombstoneMs: 2_000, nowMs: 2_500)
        XCTAssertGreaterThan(reimported, 2_000)
        let merged = mergeBothWays(doc(tombstones: ["S1": 2_000]),
                                   doc(songs: [song("S1", addedAt: reimported)]))
        XCTAssertEqual(songIds(merged), ["S1"])
    }

    func testStampCarriesTheTombstoneFloorEvenWhenClockIsBehind() {
        // This device's clock is behind the one that removed the song: the re-import still lands after it.
        let stamped = M.stamp(addedAtMs: 10, tombstoneMs: 9_000, nowMs: 5_000)
        XCTAssertEqual(stamped, 9_001)
        XCTAssertEqual(M.stamp(addedAtMs: 10, tombstoneMs: nil, nowMs: 5_000), 5_000)
    }

    func testTombstoneOlderThanEntryDoesNotRemove() {
        XCTAssertTrue(M.isAlive(addedAtMs: 3_000, tombstoneMs: 2_000))
        XCTAssertFalse(M.isAlive(addedAtMs: 2_000, tombstoneMs: 2_000), "same millisecond counts as removed")
        XCTAssertTrue(M.isAlive(addedAtMs: 1, tombstoneMs: nil))
    }

    func testTombstonesPastRetentionArePruned() {
        let old = now - M.tombstoneRetentionMs - 1_000
        let merged = M.merge(local: doc(tombstones: ["S1": old]), cloud: nil, nowMs: now)
        XCTAssertNil(tombstone(merged, "S1"))
    }

    // MARK: Determinism

    func testMergeIsIdempotent() {
        let a = doc(songs: [song("S1", addedAt: 100)], tombstones: ["S2": 70])
        let b = doc(songs: [song("S2", addedAt: 60), song("S3", addedAt: 70)])
        let once = M.merge(local: a, cloud: b, nowMs: now)
        let twice = M.merge(local: once, cloud: b, nowMs: now)
        XCTAssertEqual(once.canonicalData, twice.canonicalData)
        XCTAssertEqual(songIds(once), ["S1", "S3"], "S2 is older than its tombstone and is removed")
    }
}
