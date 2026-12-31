import XCTest
@testable import PocketDJ

/// DuplicateFinder: what the list finds from the store's arrays. Pure, no store.
final class DuplicateFinderTests: XCTestCase {

    private let nowMs: Double = 1_767_000_000_000
    private let day: Double = 86_400_000

    private func sid(_ n: Int) -> String { String(format: "sng_%012x", n) }

    private func playlist(_ id: String, _ name: String, createdAt: Double = 0, songs: [Int] = []) -> Playlist {
        var p = Playlist(id: id, name: name, sequences: [
            PlaylistNode(nodeId: "\(id)-seq", kind: .sequence, name: "Main",
                         children: songs.enumerated().map { PlaylistNode(nodeId: "\(id)-\($0.offset)", kind: .song, songId: sid($0.element)) }),
        ])
        p.createdAt = createdAt
        return p
    }

    private func json<T: Encodable>(_ value: T) -> SyncJSON {
        try! SyncJSON.parse(try! JSONEncoder().encode(value))
    }

    func testSameNameIsOneGroupWithTheOldestCopyAsSurvivorAndIsNotForReview() {
        let groups = DuplicateFinder.groups(
            playlists: [playlist("pl_new", "Party", createdAt: 200), playlist("pl_old", "party ", createdAt: 100),
                        playlist("pl_other", "Brunch", createdAt: 50)],
            pockets: [], conflicts: [], nowMs: nowMs)

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.reason, .sameName)
        XCTAssertEqual(groups.first?.survivorId, "pl_old")
        XCTAssertEqual(groups.first?.needsReview, false)
    }

    func testSameNameSurvivorIsLibraryAndTheOtherLiveCopyIsCopyWithItsId() {
        let groups = DuplicateFinder.groups(
            playlists: [playlist("pl_new", "Party", createdAt: 200), playlist("pl_old", "Party", createdAt: 100)],
            pockets: [], conflicts: [], nowMs: nowMs)
        let versions = groups.first?.versions ?? []
        XCTAssertEqual(versions.map(\.id), ["library", "copy:pl_new"])
        XCTAssertEqual(versions.first?.collectionId, "pl_old")
        XCTAssertEqual(versions.last?.collectionId, "pl_new")
    }

    func testAPairKeptApartIsNotListedAtAll() {
        let distinct = SyncJSON.object(["reason": .string("distinct"), "key": .string("pl_a|pl_b"),
                                        "kind": .string("playlists"), "id": .string("pl_a"),
                                        "resolvedAt": .number(nowMs)])
        let groups = DuplicateFinder.groups(
            playlists: [playlist("pl_a", "Party", createdAt: 1), playlist("pl_b", "Party", createdAt: 2)],
            pockets: [], conflicts: [distinct], nowMs: nowMs)

        XCTAssertTrue(groups.isEmpty)
    }

    func testAnOpenClashIsForReviewWithTheLiveCopyAndTheLosingCopy() {
        let losing = playlist("pl_a", "Mix", songs: [1])
        let clash = SyncJSON.object(["kind": .string("playlists"), "id": .string("pl_a"),
                                     "at": .number(nowMs), "payload": json(losing)])
        let groups = DuplicateFinder.groups(
            playlists: [playlist("pl_a", "Mix", songs: [1, 2])], pockets: [], conflicts: [clash], nowMs: nowMs)

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.reason, .syncClash)
        XCTAssertEqual(groups.first?.needsReview, true)
        XCTAssertEqual(groups.first?.versions.count, 2)
        XCTAssertEqual(groups.first?.versions.first?.origin, .library)
        XCTAssertFalse(groups.first?.versions.last?.origin.key.isEmpty ?? true, "the losing copy carries its conflict key")
        XCTAssertEqual(groups.first?.versions.last?.content.playlist?.name, "Mix")
    }

    func testAUnsettledRemovalRebuildsTheVersionWithTheSongAfterItsNeighbour() {
        let removal = SyncJSON.object(["kind": .string("playlists"), "id": .string("pl_a"), "reason": .string("removal"),
                                       "scope": .string("playlists/pl_a/sequences"), "key": .string(sid(3)),
                                       "after": .string(sid(1)), "at": .number(nowMs)])
        let groups = DuplicateFinder.groups(
            playlists: [playlist("pl_a", "Mix", songs: [1, 2])], pockets: [], conflicts: [removal], nowMs: nowMs)

        XCTAssertEqual(groups.first?.reason, .removed)
        let restored = groups.first?.versions.last?.content.playlist?.sequences.first?.children?.compactMap(\.songId)
        XCTAssertEqual(restored, [sid(1), sid(3), sid(2)])
    }

    func testAStoredVersionIsListedForSixtyDaysAndNoLonger() {
        func version(resolvedDaysAgo days: Double) -> SyncJSON {
            .object(["kind": .string("playlists"), "id": .string("pl_a"), "from": .string("pl_a"),
                     "reason": .string("version"), "at": .number(nowMs - days * day),
                     "resolvedAt": .number(nowMs - days * day), "resolution": .string("replaced"),
                     "payload": json(playlist("pl_a", "Old mix", songs: [1]))])
        }

        XCTAssertEqual(DuplicateFinder.replaced(conflicts: [version(resolvedDaysAgo: 10)], nowMs: nowMs).count, 1)
        XCTAssertEqual(DuplicateFinder.replaced(conflicts: [version(resolvedDaysAgo: 200)], nowMs: nowMs).count, 0)
    }

    func testAStoredPlaylistComesBackWithItsPockets() {
        let pocket = Pocket(id: "pkt_000000000001", name: "Warm")
        let entry: SyncJSON = .object(["kind": .string("playlists"), "id": .string("pl_a"), "from": .string("pl_a"),
                                       "reason": .string("version"), "at": .number(nowMs - day),
                                       "resolvedAt": .number(nowMs - day), "resolution": .string("replaced"),
                                       "payload": json(playlist("pl_a", "Old mix", songs: [1])),
                                       "pockets": json([pocket])])
        let versions = DuplicateFinder.replaced(conflicts: [entry], nowMs: nowMs)
        XCTAssertEqual(versions.first?.content.pockets.map(\.id), ["pkt_000000000001"])
    }

    func testTheSurvivorIsTheOldestCopyThenTheSmallestId() {
        XCTAssertEqual(DuplicateFinder.survivor([(id: "b", createdAt: 5), (id: "a", createdAt: 9)]), "b")
        XCTAssertEqual(DuplicateFinder.survivor([(id: "b", createdAt: 5), (id: "a", createdAt: 5)]), "a")
        XCTAssertNil(DuplicateFinder.survivor([]))
    }
}

private extension CollectionVersion.Origin {
    /// The conflict key, for comparing a conflict origin in a test without knowing the key's text.
    var key: String {
        if case .conflict(let key) = self { return key }
        return ""
    }
}
