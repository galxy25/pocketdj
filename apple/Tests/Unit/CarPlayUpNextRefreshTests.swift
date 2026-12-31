import XCTest
@testable import PocketDJ

/// The Up Next refresh rule (`CarPlayUpNextRefresh`). The CarPlay list itself is system UI that
/// cannot run headless, so these hold the decision to the rule and the controller only acts on it.
final class CarPlayUpNextRefreshTests: XCTestCase {

    func testSongChangeWhileListIsOnStackRefreshes() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                                         builtSongId: "a", currentSongId: "b"))
    }

    func testPoppedListIsNeverRefreshed() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: false, handlingTap: false,
                                                          builtSongId: "a", currentSongId: "b"))
    }

    func testTapInFlightSuppressesRefresh() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: true,
                                                          builtSongId: "a", currentSongId: "b"))
    }

    func testSameSongNeverRefreshes() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                                          builtSongId: "a", currentSongId: "a"))
    }

    func testGoingIdleRefreshesToDropTheNowPlayingRow() {
        XCTAssertTrue(CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                                         builtSongId: "a", currentSongId: nil))
    }

    func testIdleAndIdleDoesNothing() {
        XCTAssertFalse(CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                                          builtSongId: nil, currentSongId: nil))
    }

    /// A run of observations across one song change refreshes exactly once: the caller records the
    /// song it built with, so repeated looks at the new song see no difference.
    func testOneSongChangeRefreshesOnceAcrossRepeatedLooks() {
        var built: String? = "a"
        var refreshes = 0
        for current in ["a", "b", "b", "b", "b"] {
            if CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                                  builtSongId: built, currentSongId: current) {
                refreshes += 1
                built = current
            }
        }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(built, "b")
    }

    /// A tap that changes the queue refreshes the list itself; an observation during the tap must not
    /// add a second rebuild, and the next look after the tap finds the list already current.
    func testTapRefreshesOnceAndLaterLookIsQuiet() {
        var built: String? = "a"
        var refreshes = 0
        // Tap handled: flag up, the observation sees B, nothing happens; the tap rebuilds with B.
        if CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: true,
                                              builtSongId: built, currentSongId: "b") { refreshes += 1 }
        built = "b"; refreshes += 1
        // Next look after the tap.
        if CarPlayUpNextRefresh.shouldRefresh(onStack: true, handlingTap: false,
                                              builtSongId: built, currentSongId: "b") { refreshes += 1 }
        XCTAssertEqual(refreshes, 1)
    }
}
