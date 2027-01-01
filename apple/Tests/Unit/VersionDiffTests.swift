import XCTest
@testable import PocketDJ

final class VersionDiffTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }
    private func songId(_ n: Int) -> String { String(format: "sng_%012x", n) }

    private func song(_ n: Int) -> PlaylistNode {
        PlaylistNode(nodeId: "n\(n)", kind: .song, songId: songId(n))
    }

    private func chapter(_ name: String, _ nodeId: String, _ children: [PlaylistNode]) -> PlaylistNode {
        PlaylistNode(nodeId: nodeId, kind: .sequence, name: name, children: children)
    }

    private func content(_ chapters: [PlaylistNode]) -> VersionContent {
        VersionContent(playlist: Playlist(id: "pl_a", name: "A", sequences: chapters))
    }

    private func marks(_ rows: [VersionDiff.Row]) -> [String] {
        rows.map { "\($0.mark.rawValue):\($0.key)" }
    }

    func testRowsMarkSharedAndOneSidedSongsInChapterOrder() {
        let a = content([chapter("Open", "c1", [song(1), song(2), song(3)])])
        let b = content([chapter("Open", "c1", [song(1), song(4), song(3)])])
        let rows = VersionDiff.rows(a, b)
        XCTAssertEqual(marks(rows), [
            "both:song:\(songId(1))",
            "onlyRight:song:\(songId(4))",
            "onlyLeft:song:\(songId(2))",
            "both:song:\(songId(3))",
        ], "an unmatched right song goes after its nearest earlier shared neighbour")
    }

    func testRowsOfAnIdenticalVersionAreAllBoth() {
        let a = content([chapter("Open", "c1", [song(1), song(2)])])
        let rows = VersionDiff.rows(a, a)
        XCTAssertEqual(rows.map(\.mark), [.both, .both])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "row ids are unique")
    }

    func testChapterOnlyOneVersionHasShowsItsRowsUnderItsName() {
        let a = content([chapter("Open", "c1", [song(1)]), chapter("Late", "c9", [song(9)])])
        let b = content([chapter("Open", "c1", [song(1)])])
        let rows = VersionDiff.rows(a, b)
        XCTAssertEqual(rows.last?.chapter, "Late")
        XCTAssertEqual(rows.last?.mark, .onlyLeft)
    }

    func testPocketRowsUseSongsAlbumsAndChildren() {
        var left = Pocket(id: "pk_a", name: "A")
        left.songIds = [songId(1), songId(2)]
        left.albumIds = ["alb_1"]
        var right = Pocket(id: "pk_b", name: "B")
        right.songIds = [songId(2)]
        right.childPocketIds = ["pk_c"]
        let rows = VersionDiff.rows(VersionContent(pocket: left), VersionContent(pocket: right))
        XCTAssertEqual(marks(rows), [
            "onlyLeft:song:\(songId(1))",
            "both:song:\(songId(2))",
            "onlyRight:pocket:pk_c",
            "onlyLeft:album:alb_1",
        ])
    }

    func testFiveThousandRowsAlignQuickly() {
        let left = content([chapter("Big", "c1", (0..<5_000).map(song))])
        let right = content([chapter("Big", "c1", (0..<5_000).reversed().map(song))])
        let started = Date()
        let rows = VersionDiff.rows(left, right)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertEqual(rows.count, 5_000)
        XCTAssertTrue(rows.allSatisfy { $0.mark == .both })
    }
}
