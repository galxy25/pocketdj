import XCTest
@testable import PocketDJ

/// The Up Next refresh rule (`CarPlayUpNextRefresh`). The CarPlay list is system UI that cannot run headless,
/// so these hold the decision to the rule and the controller only acts on it. Before this change the rule
/// compared song ids only, so the cases below for rows, index and duplicates would not refresh.
final class CarPlayUpNextRefreshTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    private func snap(_ song: String? = "s1", index: Int = 0, _ rows: [UUID]) -> CarPlayUpNextSnapshot {
        CarPlayUpNextSnapshot(songId: song, index: index, rows: rows)
    }

    /// Rows alone, for the default song at index 0. Without this the rows would bind to the song parameter.
    private func snap(_ rows: [UUID]) -> CarPlayUpNextSnapshot {
        snap("s1", index: 0, rows)
    }

    func testSongChangeWhileOnStackRefreshes() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap("s1", [a, b]),
                                                         current: snap("s2", index: 1, [a, b])))
    }

    func testASingleStartingOrEndingOverTheSameRowRefreshes() {
        // The song that sounds changes (the single), the row and index do not: the list must still refresh.
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap("s2", index: 1, [a, b]),
                                                         current: snap("x", index: 1, [a, b])))
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap("x", index: 1, [a, b]),
                                                         current: snap("s2", index: 1, [a, b])))
    }

    func testPoppedListIsNeverRefreshed() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: false, built: snap([a]),
                                                          current: snap("s2", [b])))
    }

    func testSameSnapshotDoesNotRefresh() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap([a, b]),
                                                          current: snap([a, b])))
    }

    func testRemovedRowRefreshesEvenWhenTheSongDidNotChange() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap([a, b, c]),
                                                         current: snap([a, c])))
    }

    func testMovedRowRefreshesWithTheSameSet() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap([a, b, c]),
                                                         current: snap([b, a, c])))
    }

    func testAdjacentDuplicateOfTheSameSongRefreshesWhenOneIsRemoved() {
        // Two rows of the same song id, adjacent. Removing one changes the rows, not the song id.
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap([a, b, c]),
                                                         current: snap([a, c])))
    }

    func testIndexChangeWithTheSameRowsRefreshes() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap(index: 0, [a, b]),
                                                         current: snap(index: 1, [a, b])))
    }

    func testGoingIdleRefreshesToDropTheNowPlayingRow() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: snap("s1", [a]),
                                                         current: snap(nil, [a])))
    }

    /// Repeated observations across one change refresh exactly once: the caller records what it built.
    func testOneChangeRefreshesOnceAcrossRepeatedLooks() {
        var built: CarPlayUpNextSnapshot? = snap("s1", [a, b])
        var refreshes = 0
        for current in [snap("s2", index: 1, [a, b]), snap("s2", index: 1, [a, b]), snap("s2", index: 1, [a, b])] {
            if CarPlayUpNextRefresh.shouldRefresh(onStack: true, built: built, current: current) {
                refreshes += 1
                built = current
            }
        }
        XCTAssertEqual(refreshes, 1)
    }
}
