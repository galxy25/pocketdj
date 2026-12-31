import XCTest
@testable import PocketDJ

/// Now Playing single, phase 1c-i: the state, the capture of the interrupted row, and the clear path. No load and
/// no caller: the state is set through the DEBUG seams. Nothing here makes sound.
@MainActor
final class SingleStateTests: XCTestCase {
    private struct Rig {
        let seq: SetlistPlayer
        let coord: PlaybackCoordinator
        let youtube: YouTubePlaybackProvider
    }

    private func makeRig() -> Rig {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://imac.test"
        settings.ripToken = ""
        rips.settings = settings
        let burnURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-single-state-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnURL) }
        let burns = BurnStore(rips: rips, fileURL: burnURL)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let youtube = YouTubePlaybackProvider()
        coord.youtube = youtube
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        return Rig(seq: seq, coord: coord, youtube: youtube)
    }

    private func item(_ id: String) -> SetlistPlayer.Item {
        SetlistPlayer.Item(id: id, title: id, artist: "A", lengthMs: 200_000)
    }

    func testNoSingleByDefault() {
        let rig = makeRig()
        XCTAssertFalse(rig.seq.isSingleActive)
        XCTAssertNil(rig.seq.interruptingSingle)
    }

    func testCaptureRecordsTheRowUidTheFollowingRowsAndThePaused() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        let capture = rig.seq.captureForSingleForTests()
        XCTAssertEqual(capture?.rowUid, items[1].uid)
        XCTAssertEqual(capture?.followingUids, [items[2].uid])
        XCTAssertEqual(capture?.state, .paused, "nothing is sounding or starting, so the set is captured as paused")
    }

    func testCaptureOfTheLastRowHasNoFollowingRows() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        XCTAssertEqual(rig.seq.captureForSingleForTests()?.followingUids, [])
    }

    func testNoCaptureWithoutARunningSet() {
        let rig = makeRig()
        XCTAssertNil(rig.seq.captureForSingleForTests())
    }

    func testTheFirstCaptureIsKeptAcrossSuccessiveSingles() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        let first = rig.seq.captureForSingleForTests()
        rig.seq.seedRunningSetForTests(items, index: 2)
        XCTAssertEqual(rig.seq.captureForSingleForTests(), first, "a second capture does not overwrite the first")
    }

    func testClearSilencesEveryLaneBeforeTheRowLoads() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.youtube.setSongForTests(id: "yt_single")
        rig.coord.setActiveBackendForTests(.youtube)
        XCTAssertTrue(rig.youtube.isActive, "precondition: YouTube is sounding")
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        let token = rig.seq.singleToken.current

        rig.seq.endSingleForTests()

        XCTAssertFalse(rig.youtube.isActive, "the clear stops the streaming lane")
        XCTAssertNil(rig.coord.activeBackend)
        XCTAssertFalse(rig.seq.isSingleActive, "the single is cleared after the silence")
        XCTAssertFalse(rig.seq.singleToken.accepts(token), "callbacks of the cleared single are stale")
        XCTAssertTrue(rig.seq.isRunning, "clearing a single never ends the set")
        XCTAssertEqual(rig.seq.index, 0, "clearing a single does not move the set")
    }

    func testAutomaticAdvanceAndEndAreIgnoredWhileASingleIsSet() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        rig.seq.handleEndedForSingleTests()
        rig.seq.advanceForSingleTests()

        XCTAssertEqual(rig.seq.index, 0, "neither the end nor an automatic advance moves the set")
        XCTAssertTrue(rig.seq.isRunning)
        XCTAssertTrue(rig.seq.isSingleActive)
    }

    func testStartCurrentIsRefusedWhileASingleIsSet() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        XCTAssertFalse(rig.seq.startCurrent(by: "test"), "▶ and idle play do not start the set row over a single")
        XCTAssertTrue(rig.seq.isSingleActive)
    }

    func testStrayMusicKitReclaimDoesNothingWhileASingleIsSet() {
        let rig = makeRig()
        rig.youtube.setSongForTests(id: "yt_single")
        rig.coord.setActiveBackendForTests(.youtube)
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        rig.seq.reclaimFromStrayMusicKit()

        XCTAssertTrue(rig.youtube.isActive, "the reclaim does not silence the single's lane")
        XCTAssertEqual(rig.seq.index, 0)
        XCTAssertTrue(rig.seq.isSingleActive)
    }

    func testNextOnTheLastRowEndsTheSingleAndFinishesTheSet() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        rig.seq.skipNext()

        XCTAssertFalse(rig.seq.isSingleActive, "Next ends the single")
        XCTAssertFalse(rig.seq.isRunning, "no row follows the last row, so the set finishes")
    }

    func testAHeldOutcomeLandsOnTheRowWithoutStartingIt() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        let capture = SingleCapture(rowUid: items[2].uid, followingUids: [], positionMs: 4_000, state: .held)
        let located = SingleLocation(rowStillInQueue: true, continueFrom: nil)

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .interruptedRow(positionMs: 4_000), state: .held),
                                           located: located, capture: capture)

        XCTAssertEqual(rig.seq.index, 2, "the set comes back on the interrupted row, found by uid")
        XCTAssertTrue(rig.seq.isHeldForResume, "held: the row waits for ▶ and does not start by itself")
        XCTAssertTrue(rig.seq.isRunning)
    }

    func testRepeatAllWithAnEmptyQueueFinishesTheSet() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([], index: 0)
        let capture = SingleCapture(rowUid: UUID(), followingUids: [], positionMs: 0, state: .playing)
        let located = SingleLocation(rowStillInQueue: false, continueFrom: nil)

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .wrapToFirstRow, state: .playing),
                                           located: located, capture: capture)

        XCTAssertFalse(rig.seq.isRunning, "the caller treats a wrap with nothing to wrap to as finish")
    }
}
