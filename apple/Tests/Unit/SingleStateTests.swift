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
        let rips: RipsStore
    }

    private func makeRig() -> Rig {
        PlayCountLedger.shared.endSet()   // each test starts with no play on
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
        return Rig(seq: seq, coord: coord, youtube: youtube, rips: rips)
    }

    private static func nowPlaying(_ id: String) -> RipsStore.NowPlaying {
        RipsStore.NowPlaying(songId: id, title: id, artist: "A", url: URL(fileURLWithPath: "/tmp/\(id).mp3"), live: false)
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

        rig.rips.setNowPlaying(Self.nowPlaying("s1"), announce: false)   // the ownership guard would pass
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

    /// A set with a single over it and a YouTube lane sounding: a refused tap must leave both alone.
    private func singleOverSoundingLane(_ rig: Rig, items: [SetlistPlayer.Item], index i: Int) {
        rig.seq.seedRunningSetForTests(items, index: i)
        rig.youtube.setSongForTests(id: "yt_single")
        rig.coord.setActiveBackendForTests(.youtube)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        XCTAssertTrue(rig.youtube.isActive, "precondition: the single's lane is sounding")
    }

    private func assertSingleStillPlaying(_ rig: Rig, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(rig.seq.isSingleActive, "\(message): the single is still set", file: file, line: line)
        XCTAssertTrue(rig.youtube.isActive, "\(message): no lane was silenced", file: file, line: line)
        XCTAssertEqual(rig.coord.activeBackend, .youtube, "\(message): the lane is still the active one", file: file, line: line)
    }

    func testStaleUidOnAJumpUpcomingLeavesTheSingleAndTheLaneAlone() {
        let rig = makeRig()
        singleOverSoundingLane(rig, items: [item("s1"), item("s2"), item("s3")], index: 0)
        rig.seq.jumpToUpcoming(uid: UUID())
        assertSingleStillPlaying(rig, "stale jump upcoming")
    }

    func testStaleUidOnAJumpPlayedLeavesTheSingleAndTheLaneAlone() {
        let rig = makeRig()
        singleOverSoundingLane(rig, items: [item("s1"), item("s2"), item("s3")], index: 2)
        rig.seq.jumpToPlayed(uid: UUID())
        assertSingleStillPlaying(rig, "stale rewind")
    }

    func testAnEmptyPlayLeavesTheSingleAndTheLaneAlone() {
        let rig = makeRig()
        singleOverSoundingLane(rig, items: [item("s1"), item("s2")], index: 0)
        rig.seq.play([])
        assertSingleStillPlaying(rig, "play of an empty list")
    }

    func testARefusedRowLeavesTheSingleAndTheLaneAlone() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        singleOverSoundingLane(rig, items: items, index: 0)
        rig.seq.blackOnlyOrigin = { _ in true }   // the black-only switch is on for this set
        rig.seq.blackOnlyKeep = { $0 == "s1" }    // s2 is ruled out, so the jump is refused
        rig.seq.jumpToUpcoming(uid: items[1].uid)
        assertSingleStillPlaying(rig, "refused row")
    }

    func testAnAcceptedJumpEndsTheSingleAndSilencesTheLane() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        singleOverSoundingLane(rig, items: items, index: 0)
        rig.seq.jumpToUpcoming(uid: items[2].uid)
        XCTAssertFalse(rig.seq.isSingleActive, "an accepted jump ends the single")
        XCTAssertFalse(rig.youtube.isActive, "the single's lane is silenced before the row starts")
        XCTAssertNil(rig.coord.activeBackend)
    }

    func testAForeignPlayIsAdoptedAfterTheSingleClears() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        rig.seq.endSingleForTests()

        rig.rips.setNowPlaying(Self.nowPlaying("s3"), announce: false)   // another row played by hand
        rig.seq.adoptForSingleTests()

        XCTAssertEqual(rig.seq.index, 2, "after the clear, adoption moves the set onto the row the listener played")
    }

    func testAnAdoptionDuringASingleIsIgnored() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        rig.rips.setNowPlaying(Self.nowPlaying("s3"), announce: false)

        rig.seq.adoptForSingleTests()

        XCTAssertEqual(rig.seq.index, 0, "a single's own now-playing change does not move the set")
    }

    func testAForeignPlayDuringASingleIsAdoptedOnceTheSingleClears() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        rig.rips.setNowPlaying(Self.nowPlaying("s3"), announce: false)
        rig.seq.adoptForSingleTests()
        XCTAssertEqual(rig.seq.index, 0, "precondition: ignored while the single plays")

        rig.seq.endSingleForTests()
        rig.seq.adoptForSingleTests()

        XCTAssertEqual(rig.seq.index, 2, "the observer re-armed during the single, so the jump is still adopted")
    }

    func testReturningToTheInterruptedRowKeepsThePlaysItHadWhenCaptured() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        rig.seq.setPlaysRemainingForTests(3)
        let capture = rig.seq.captureForSingleForTests()
        rig.seq.setSingleForTests(item("single"), capture: capture)
        rig.seq.setPlaysRemainingForTests(1)   // the count moved while the single was set
        rig.seq.endSingleForTests()

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .interruptedRow(positionMs: 0), state: .paused),
                                           located: SingleLocation(rowStillInQueue: true, continueFrom: nil),
                                           capture: capture!)

        XCTAssertEqual(rig.seq.playsRemainingForTests, 3, "the returned row keeps the count it had when captured")
    }

    func testAFollowingRowArmsItsOwnPlaysRemaining() {
        let rig = makeRig()
        let items = [item("s1"), SetlistPlayer.Item(id: "s2", title: "s2", artist: "A", lengthMs: 200_000, repeatCount: 2)]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setPlaysRemainingForTests(5)
        let capture = rig.seq.captureForSingleForTests()!
        rig.seq.setSingleForTests(item("single"), capture: capture)
        rig.seq.endSingleForTests()

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .followingRow, state: .paused),
                                           located: SingleLocation(rowStillInQueue: true, continueFrom: items[1].uid),
                                           capture: capture)

        XCTAssertEqual(rig.seq.index, 1)
        XCTAssertEqual(rig.seq.playsRemainingForTests, 2, "the row the set moves onto arms its own count, not the old row's")
    }

    func testAPlayingOutcomeClearsTheHoldBeforeTheRowStarts() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        let capture = rig.seq.captureForSingleForTests()!
        let located = SingleLocation(rowStillInQueue: true, continueFrom: items[1].uid)
        // Hold the set first (a paused outcome starts nothing), as a route change during a single could.
        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .followingRow, state: .paused), located: located, capture: capture)
        XCTAssertTrue(rig.seq.isHeldForResume, "precondition: the set is held")

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .followingRow, state: .playing), located: located, capture: capture)

        XCTAssertFalse(rig.seq.isHeldForResume, "a playing outcome leaves no hold on the row it starts")
    }

    func testARepeatAllWrapThroughASingleExitReturnsToTheTop() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        let capture = rig.seq.captureForSingleForTests()!
        rig.seq.setSingleForTests(item("single"), capture: capture)
        rig.seq.endSingleForTests()

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .wrapToFirstRow, state: .paused),
                                           located: SingleLocation(rowStillInQueue: true, continueFrom: nil),
                                           capture: capture)

        XCTAssertEqual(rig.seq.index, 0, "repeat-all wraps a single's exit to the first row, as advancing past the end does")
        XCTAssertEqual(rig.seq.queue.map(\.id), ["s1", "s2"], "no shuffle: the order is kept on the wrap")
    }

    func testASingleExitClearsTheWaitingForLiveFlag() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        let capture = rig.seq.captureForSingleForTests()!
        rig.seq.setWaitingForLiveForTests(true)

        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .followingRow, state: .paused),
                                           located: SingleLocation(rowStillInQueue: true, continueFrom: items[1].uid),
                                           capture: capture)

        XCTAssertFalse(rig.seq.waitingForLive, "the old row's wait for live state does not carry onto the row a single lands on")
    }

    func testNextDuringASingleCountsAsAListenerAction() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        let before = rig.seq.listenerActionSeq

        rig.seq.skipNextForTests()

        XCTAssertGreaterThan(rig.seq.listenerActionSeq, before, "Next ends the single as a listener action, like any other skip")
        XCTAssertFalse(rig.seq.isSingleActive)
    }

    func testAStallHopDuringASingleLeavesTheQueueAndTheIndexAlone() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        // Every later row starts instantly, so without the single guard the hop has a ready row to move to.
        rig.seq.startsInstantlyOverrideForTesting = { _ in true }
        // Positive control: with no single, the same set does hop, so the refusal below is the guard's doing.
        XCTAssertTrue(rig.seq.hopToOnDeviceRowForTests(reason: "control"), "control: the hop moves with no single set")
        XCTAssertNotEqual(rig.seq.queue.map(\.uid), items.map(\.uid), "control: the queue order changed")

        let itemsAgain = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(itemsAgain, index: 1)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        let hopped = rig.seq.hopToOnDeviceRowForTests(reason: "stall")

        XCTAssertFalse(hopped, "a stall hop is refused while a single owns the sound")
        XCTAssertEqual(rig.seq.queue.map(\.uid), itemsAgain.map(\.uid))
        XCTAssertEqual(rig.seq.index, 1)
    }

    func testTheSupervisorEscalationDuringASingleLeavesTheQueueOrderAlone() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.startsInstantlyOverrideForTesting = { _ in true }   // an eligible row exists, so only the guard stops the hop
        // Positive control: with no single, the escalation does reorder the set.
        rig.seq.supervisorEscalate()
        XCTAssertNotEqual(rig.seq.queue.map(\.uid), items.map(\.uid), "control: the escalation moves the queue with no single set")

        let again = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(again, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())

        rig.seq.supervisorEscalate()

        XCTAssertEqual(rig.seq.queue.map(\.uid), again.map(\.uid), "an escalation during a single must not reorder the set")
        XCTAssertEqual(rig.seq.index, 0)
    }

    func testPlaySingleOverASetKeepsTheRowAndSetsTheSingle() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)

        rig.seq.playSingle(item("x"))

        XCTAssertTrue(rig.seq.isSingleActive)
        XCTAssertEqual(rig.seq.interruptingSingle?.id, "x")
        XCTAssertEqual(rig.seq.singleCaptureForTests?.rowUid, items[1].uid, "the row the set is on is captured")
        XCTAssertEqual(rig.seq.queue.map(\.uid), items.map(\.uid), "a single never touches the queue")
        XCTAssertEqual(rig.seq.index, 1)
        rig.seq.endSingleForTests()
    }

    func testAStudioRowIsRefusedAsASingleAndTheSetIsUntouched() {
        let rig = makeRig()
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 0)

        rig.seq.playSingle(item("smp_refused"))

        XCTAssertFalse(rig.seq.isSingleActive, "studio rows are not singles yet")
        XCTAssertEqual(rig.seq.index, 0)
        XCTAssertTrue(rig.seq.isRunning)
    }

    func testASecondSingleReplacesTheFirstAndTheSetStillReturnsToTheSameRow() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)

        rig.seq.playSingle(item("first"))
        let first = rig.seq.singleCaptureForTests
        rig.seq.playSingle(item("second"))

        XCTAssertEqual(rig.seq.interruptingSingle?.id, "second", "the second single wins")
        XCTAssertEqual(rig.seq.singleCaptureForTests, first, "the first capture is what the set returns to")
        rig.seq.endSingleForTests()
    }

    func testASingleThatNeverStartsResumesTheCapturedRowHeld() async {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        rig.seq.singleStartTimeoutOverrideForTests = 50_000_000   // 50 ms start window for the test
        rig.seq.playSingle(item("x"))
        XCTAssertTrue(rig.seq.isSingleActive)

        for _ in 0..<200 where rig.seq.isSingleActive {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertFalse(rig.seq.isSingleActive, "a single that never starts is failed before sound")
        XCTAssertEqual(rig.seq.index, 1, "the set returns to the captured row")
        XCTAssertTrue(rig.seq.isHeldForResume, "the row was paused when the single started, so it comes back held")
        XCTAssertEqual(rig.seq.queue.map(\.uid), items.map(\.uid))
    }

    /// The 16 pairings of {burned, rip, Apple Music, YouTube} single over the four kinds of row. Headless, this checks the
    /// set's structure for each pairing: the single is set, the captured row is the one the set was on, and the queue is
    /// untouched. Which lane SOUNDS is device-only (the lanes need real audio and a signed-in Apple Music), so it is not
    /// asserted here.
    func testEveryPairingStopsTheOldLaneBeforeStartingTheSingle() async {
        // Local stand-in for the single's start (no network, no sound). The rows are seeded, not
        // sounding, so the stops are the unconditional calls in silenceAllLanes.
        let kinds = ["burned", "rip", "am", "yt"]
        for single in kinds {
            for row in kinds {
                let rig = makeRig()
                let items = [item("\(row)_1"), item("\(row)_2"), item("\(row)_3")]
                rig.seq.seedRunningSetForTests(items, index: 1)
                rig.seq.singleCloudLoadStubForTests = { _ in true }

                rig.seq.playSingle(item("\(single)_single"))
                for _ in 0..<200 where rig.seq.singleLoadingForTests {
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                let log = rig.seq.laneCallLogForTests
                let label = "\(single) over \(row)"
                let starts = log.indices.filter { log[$0] == "start:single" }
                XCTAssertEqual(starts.count, 1, "\(label): exactly one start, got \(log)")
                guard let start = starts.first else { continue }
                XCTAssertFalse(log[..<start].isEmpty, "\(label): the old lane is stopped before the start")
                XCTAssertTrue(log[..<start].allSatisfy { $0.hasPrefix("stop:") }, "\(label): only stops precede the start")
                XCTAssertTrue(log[(start + 1)...].allSatisfy { !$0.hasPrefix("stop:") }, "\(label): no stop after the start")
                XCTAssertTrue(rig.seq.isSingleActive, label)
                XCTAssertNil(rig.coord.activeBackend, "\(label): no row lane is current beside the single")
                XCTAssertFalse(rig.seq.singleLoadingForTests, "\(label): the stand-in load finished")
            }
        }
    }

    func testAHoldDuringTheLoadMakesTheSingleArriveSilent() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 100_000_000); return true }
        rig.seq.playSingle(item("x"))
        rig.seq.holdSingleSilentForTests()
        for _ in 0..<200 where rig.seq.singleLoadingForTests { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(rig.seq.laneCallLogForTests.contains("hold:silent"), "the single arrived held and went silent")
        XCTAssertTrue(rig.seq.isSingleActive, "the single stays set; ▶ starts it")
    }

    func testARouteLossDuringTheLoadMakesTheSingleArriveSilent() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 100_000_000); return true }
        rig.seq.playSingle(item("x"))
        rig.seq.holdSilentForRemote()
        for _ in 0..<200 where rig.seq.singleLoadingForTests { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(rig.seq.laneCallLogForTests.contains("hold:silent"))
        XCTAssertTrue(rig.seq.isSingleActive)
    }

    /// Shadow DJ: a single that fails before sound returns the set row HELD. When the listener resumes the held
    /// row, its performance play must open again, so the time it plays is recorded on the set row. Fails without
    /// `performanceReopenRow` in `resumeFromHold`: nothing opens, so the row's tally stays empty.
    func testSetRowReopensItsPerformancePlayWhenAHeldReturnResumes() async {
        final class Clock { var ms: Int64 = 1_000_000; var song = 0 }
        let clk = Clock()
        PerformanceClock.now = { clk.ms }
        PerformanceClock.songMs = { clk.song }
        addTeardownBlock { @MainActor in
            PerformanceClock.now = { Int64(Date().timeIntervalSince1970 * 1000) }
            PerformanceClock.songMs = nil
        }
        let rig = makeRig()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-single-reopen-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        rig.seq.performance = store
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        rig.seq.singleStartTimeoutOverrideForTests = 50_000_000
        rig.seq.playSingle(item("x"))
        for _ in 0..<200 where rig.seq.isSingleActive {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(rig.seq.isHeldForResume, "precondition: the set comes back held")

        rig.seq.resumeFromHold()
        clk.ms += 20_000; clk.song = 20_000
        rig.seq.stop()

        let row = store.tally[PerformanceFiles.tallyKey(songId: "s2", profileId: nil)]
        XCTAssertEqual(row?.untouchedMs, 20_000, "the set row's play is live again after the held resume")
    }

    func testTheSinglesClockNeverSamplesTheRowsPosition() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.playSingle(item("x"))
        var sampled: [String] = []
        rig.seq.onPositionSample = { id, _, _ in sampled.append(id) }
        rig.seq.positionTickForTesting()
        XCTAssertTrue(sampled.isEmpty, "while a single is set, no row is credited with its time")
    }

    func testAStrayMusicKitPlayNeverResumesASingleTheListenerPaused() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.singleCloudLoadStubForTests = { _ in true }
        rig.seq.playSingle(item("x"))
        for _ in 0..<200 where rig.seq.singleLoadingForTests { try? await Task.sleep(nanoseconds: 10_000_000) }
        let before = rig.seq.laneCallLogForTests.filter { $0 == "start:single" }.count
        rig.seq.noteSingleListenerPausedForTests()
        rig.seq.reclaimFromStrayMusicKit()
        let after = rig.seq.laneCallLogForTests.filter { $0 == "start:single" }.count
        XCTAssertEqual(after, before, "a stray play did not restart the paused single")
        XCTAssertTrue(rig.seq.isSingleActive)
    }

    func testAStartThatIgnoresCancellationStillTimesOut() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.singleStartTimeoutOverrideForTests = 50_000_000
        // A load that does not honour cancellation (a plain timer, not Task.sleep).
        rig.seq.singleCloudLoadStubForTests = { _ in
            await withCheckedContinuation { c in DispatchQueue.global().asyncAfter(deadline: .now() + 30) { c.resume(returning: true) } }
        }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where rig.seq.isSingleActive { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(rig.seq.isSingleActive, "the window ends the single even while its load is still running")
        XCTAssertEqual(rig.seq.index, 0, "the captured row comes back")
    }

    func testASupersededStartNeverRunsItsLoad() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        var started: [String] = []
        rig.seq.singleCloudLoadStubForTests = { it in started.append(it.id); return true }
        rig.seq.playSingle(item("a"))
        rig.seq.playSingle(item("b"))
        for _ in 0..<200 where rig.seq.singleLoadingForTests { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(started, ["b"], "the first single's load was superseded before it could start")
    }

    func testAnIdleTickDoesNotOverwriteTheSinglesSavedPosition() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.playSingle(item("x"))
        rig.seq.setSinglePositionForTests(42_000)
        rig.seq.positionTickForTesting()   // nothing is sounding: the tick must not record 0
        XCTAssertEqual(rig.seq.singleLastPositionForTests(), 42_000)
    }

    func testABurnedSingleOverABurnedRowStopsTheRowBeforeItsLoadStarts() async {
        // Local over local: both songs are burned into a temp store through a stub session (no network). The single's
        // audio is not decoded here, so only the ordering of the lane calls is asserted.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SingleStubURLProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://imac.test"
        settings.ripToken = ""
        rips.settings = settings
        let burnURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-single-local-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnURL) }
        let burns = BurnStore(rips: rips, fileURL: burnURL)
        rips.setManifest(["lr_1": .init(key: "rips/lr_1.mp3", source: "digital"),
                          "lr_2": .init(key: "rips/lr_2.mp3", source: "digital"),
                          "lr_x": .init(key: "rips/lr_x.mp3", source: "digital")])
        SingleStubURLProtocol.body = Data("BURNT-MP3".utf8)
        _ = await burns.burn([(id: "lr_1", title: "lr_1", artist: "A"), (id: "lr_2", title: "lr_2", artist: "A"),
                              (id: "lr_x", title: "lr_x", artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: "lr_x"), "precondition: the single is burned")
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.seedRunningSetForTests([item("lr_1"), item("lr_2"), item("lr_3")], index: 1)
        seq.playSingle(item("lr_x"))
        // Read the order as soon as the load has started, before the silent fixture can fail and end the single
        // (its clean-up stops the lanes, which is not what this test is about).
        for _ in 0..<400 where !seq.laneCallLogForTests.contains("start:single") { try? await Task.sleep(nanoseconds: 5_000_000) }
        let log = seq.laneCallLogForTests
        let loadedLocally = rips.nowPlaying.map { $0.songId == "lr_x" && $0.url.isFileURL } ?? false
        seq.stop()
        XCTAssertTrue(loadedLocally, "the single plays from its burned file, not the cloud chain")
        guard let start = log.firstIndex(of: "start:single") else { return XCTFail("the single's load started: \(log)") }
        XCTAssertTrue(log[..<start].contains("stop:burned"), "the row's lane is stopped before the single's load starts")
        XCTAssertFalse(log[start...].contains { $0.hasPrefix("stop:") }, "no stop after the start")
    }

    func testTheSingleRulesDecideAdoptLoadStartAndLateLane() {
        // Adopt: only a different song is a jump; the single's own song is not.
        XCTAssertTrue(SingleRules.isOwnSong("x", nowPlaying: "x"))
        XCTAssertFalse(SingleRules.isOwnSong("x", nowPlaying: "y"))
        XCTAssertFalse(SingleRules.isOwnSong(nil, nowPlaying: "y"))
        // Load: success needs this token, its own started lane, and no error from its own play.
        XCTAssertTrue(SingleRules.loadSucceeded(tokenCurrent: true, laneStarted: true, errorMessage: nil))
        XCTAssertFalse(SingleRules.loadSucceeded(tokenCurrent: false, laneStarted: true, errorMessage: nil))
        XCTAssertFalse(SingleRules.loadSucceeded(tokenCurrent: true, laneStarted: false, errorMessage: nil))
        XCTAssertFalse(SingleRules.loadSucceeded(tokenCurrent: true, laneStarted: true, errorMessage: "boom"))
        // Start: sound inside the window only; a timeout is a failure even if sound comes later.
        XCTAssertTrue(SingleRules.soundedInTime(sounded: true, timedOut: false))
        XCTAssertFalse(SingleRules.soundedInTime(sounded: true, timedOut: true))
        XCTAssertFalse(SingleRules.soundedInTime(sounded: false, timedOut: false))
    }

    func testAToggleDuringTheLoadPausesTheSingle() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 100_000_000); return true }
        rig.seq.playSingle(item("x"))
        _ = rig.seq.routeListenerPlayPause()   // a toggle while nothing is audible yet: the first toggle pauses
        XCTAssertTrue(rig.seq.singleUserPaused)
        for _ in 0..<200 where rig.seq.singleLoadingForTests { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(rig.seq.laneCallLogForTests.contains("hold:silent"), "the paused single arrives silent")
    }

    func testARemoteHoldOfASingleDoesNotParkTheSetRow() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.playSingle(item("x"))
        rig.seq.holdSilentForRemote()
        XCTAssertTrue(rig.seq.isSingleActive, "the single is still set")
        XCTAssertFalse(rig.seq.isHeldForResume, "the set's row is not parked HELD by a single's hold")
    }

    func testABackseatControllerHandsASingleToTheSession() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.remoteControllerGate = { _ in true }   // this device is a controller: the session owns transport
        rig.seq.playSingle(item("x"))
        XCTAssertFalse(rig.seq.isSingleActive, "a controller does not start a local single")
    }

    func testAControllersSingleIsOneSessionPlayNowAndNoLocalSingle() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        var forwarded: [SetlistPlayer.RemoteRedirect] = []
        rig.seq.remoteControllerGate = { forwarded.append($0); return true }   // the session takes the request
        rig.seq.playSingle(item("x"))
        XCTAssertFalse(rig.seq.isSingleActive, "a controller has no single of its own")
        XCTAssertEqual(forwarded.count, 1, "one request to the session")
        guard case .playNow(let it)? = forwarded.first else { return XCTFail("expected one playNow") }
        XCTAssertEqual(it.id, "x")
    }

    func testALateLoadAfterTheTimeoutNeverSilencesTheSet() async {
        // Real path: the load is held until after the window ends the single, then returns. No lane may be stopped by it.
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        rig.seq.singleStartTimeoutOverrideForTests = 50_000_000
        let gate = LateLoadGate()
        rig.seq.singleCloudLoadStubForTests = { _ in await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in gate.continuation = c } }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where rig.seq.isSingleActive { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(rig.seq.isSingleActive, "the window ended the single")
        let logBefore = rig.seq.laneCallLogForTests.count
        gate.continuation?.resume(returning: true)   // the late load returns after the timeout
        try? await Task.sleep(nanoseconds: 100_000_000)
        let later = Array(rig.seq.laneCallLogForTests.dropFirst(logBefore))
        XCTAssertFalse(later.contains { $0.hasPrefix("stop:") }, "a late load silenced nothing: \(later)")
        XCTAssertFalse(later.contains("start:single"), "a late load did not start a new single")
    }

    func testAPausedLoadThatFailsReturnsTheRowHeld() async {
        // G: the listener pauses while the single loads, the load fails, and the captured row comes back HELD, not playing.
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        let gate = LateLoadGate()
        rig.seq.singleCloudLoadStubForTests = { _ in await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in gate.continuation = c } }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where gate.continuation == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        _ = rig.seq.routeListenerPlayPause(.setPlaying(false))
        XCTAssertTrue(rig.seq.singleUserPaused, "precondition: the listener paused during the load")
        gate.continuation?.resume(returning: false)   // the load fails
        for _ in 0..<100 where rig.seq.isSingleActive { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(rig.seq.isSingleActive, "the failed single ended")
        XCTAssertEqual(rig.seq.index, 1, "the captured row comes back")
        XCTAssertTrue(rig.seq.isHeldForResume, "the paused row comes back HELD, not playing")
    }

    func testALateLoadAfterNextNeverSilencesTheSet() async {
        // Next ends the single while its load is still open; the late load then returns. It must stop nothing.
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        let gate = LateLoadGate()
        rig.seq.singleCloudLoadStubForTests = { _ in await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in gate.continuation = c } }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where gate.continuation == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        rig.seq.skipNextForTests()
        XCTAssertFalse(rig.seq.isSingleActive, "Next ended the single")
        try? await Task.sleep(nanoseconds: 100_000_000)   // let the set's own row start settle first
        let logBefore = rig.seq.laneCallLogForTests.count
        gate.continuation?.resume(returning: true)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let later = Array(rig.seq.laneCallLogForTests.dropFirst(logBefore))
        XCTAssertFalse(later.contains { $0.hasPrefix("stop:") }, "the late load after Next silenced nothing: \(later)")
        XCTAssertFalse(later.contains("start:single"), "the late load did not start the single again")
    }

    // MARK: Counting: one count per play (PlayCountLedger). Headless: the set starts no lane.

    /// A counted row with a single over it: the row's play counted once, then the single interrupts it.
    private func countedRowInterrupted(_ rig: Rig, state: SetPlayState) {
        rig.seq.suppressStartsForTests = true
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        rig.seq.startRowForTests(1)
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s2"), "precondition: the row's play counted")
        let capture = rig.seq.captureForSingleForTests()
        rig.seq.setSingleForTests(item("x"), capture: capture)
        rig.seq.endSingleForTests()
        rig.seq.applySingleOutcomeForTests(SingleOutcome(target: .interruptedRow(positionMs: 0), state: state),
                                           located: SingleLocation(rowStillInQueue: true, continueFrom: nil),
                                           capture: capture!)
    }

    func testAReturnToAPlayedRowIsNotCountedAgain() {
        let rig = makeRig()
        countedRowInterrupted(rig, state: .playing)
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s2"), "the return is the same play: not counted again")
    }

    func testAHeldReturnThenPlayIsNotCountedAgain() {
        let rig = makeRig()
        countedRowInterrupted(rig, state: .held)
        rig.seq.resumeFromHold()
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s2"), "▶ on the held return is the same play")
    }

    func testAnUnrelatedSongAfterAReturnIsCounted() {
        let rig = makeRig()
        countedRowInterrupted(rig, state: .playing)
        rig.seq.skipNextForTests()   // the next row is a different song
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s3"), "the unrelated song counts")
    }

    func testARowRestoredMidSongAndNeverCountedCountsOnce() {
        let rig = makeRig()
        rig.seq.suppressStartsForTests = true
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        rig.seq.startRowForTests(0, fresh: false, resumeAtMs: 60_000)
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "the restored row counts its play")
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s1"), "and only once")
    }

    func testARepeatOneCountsEachTime() {
        let rig = makeRig()
        rig.seq.suppressStartsForTests = true
        rig.seq.seedRunningSetForTests([item("s1")], index: 0)
        rig.seq.startRowForTests(0)
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "the first pass counts")
        rig.seq.startRowForTests(0)   // repeat-one restarts the row as a fresh play
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "each repeat counts")
    }

    func testTheSameSongTwiceInAQueueCountsTwice() {
        let rig = makeRig()
        rig.seq.suppressStartsForTests = true
        rig.seq.seedRunningSetForTests([item("s1"), item("s1")], index: 0)
        rig.seq.startRowForTests(0)
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"))
        rig.seq.startRowForTests(1)
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "a second row of the same song is a second play")
    }

    func testARowThatMovedInPlaceIsCountedOnceAndAReturnToIt() {
        // A vinyl advance / DJ arrival / adopted member play moves the row without a row start.
        let rig = makeRig()
        let a = UUID(), b = UUID()
        PlayCountLedger.shared.beginRowPlay(rowUid: a, songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "precondition: row A counted")
        PlayCountLedger.shared.moveRowPlay(rowUid: b, songId: "s2")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s2"), "the moved-to row counts")
        PlayCountLedger.shared.beginSinglePlay(songId: "s9")
        PlayCountLedger.shared.resumeRowPlay(rowUid: b, songId: "s2")
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s2"), "the return to the moved row is the same play")
        // A same-row, same-song move (a scrub) keeps the counted state: no second count on return.
        PlayCountLedger.shared.moveRowPlay(rowUid: b, songId: "s2")
        PlayCountLedger.shared.beginSinglePlay(songId: "s9")
        PlayCountLedger.shared.resumeRowPlay(rowUid: b, songId: "s2")
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s2"), "a scrub within the same song is not a second play")
        _ = rig
    }

    func testAScrubBackToAnEarlierTrackCountsAgainAndAForeignPlayCounts() {
        let rig = makeRig()
        let a = UUID(), b = UUID()
        PlayCountLedger.shared.beginRowPlay(rowUid: a, songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "precondition: row A counted")
        PlayCountLedger.shared.moveRowPlay(rowUid: b, songId: "s2")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s2"))
        // Scrub back to the earlier track: a different row, so a new play that counts.
        PlayCountLedger.shared.moveRowPlay(rowUid: a, songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "back on the earlier track is a new play")
        // Another surface plays the same song later: it counts as it did before the ledger.
        PlayCountLedger.shared.foreignPlay()
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "a foreign play of the set's song counts")
        _ = rig
    }

    func testAnAdoptedMemberPlayCountsOnceInTheRealOrder() {
        let rig = makeRig()
        let a = UUID(), b = UUID()
        PlayCountLedger.shared.beginRowPlay(rowUid: a, songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "precondition: the set's row counted")
        // The manual member play counts on its own surface first, before the set adopts it.
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s2"), "the member play counts once")
        PlayCountLedger.shared.moveRowPlay(rowUid: b, songId: "s2", alreadyCounted: true)
        PlayCountLedger.shared.beginSinglePlay(songId: "s9")
        PlayCountLedger.shared.resumeRowPlay(rowUid: b, songId: "s2")
        XCTAssertFalse(PlayCountLedger.shared.shouldCount(songId: "s2"), "the adopted play's return is not a second count")
        _ = rig
    }

    func testABrowseReplayOfTheSetsSongCountsAsBefore() {
        let rig = makeRig()
        PlayCountLedger.shared.beginRowPlay(rowUid: UUID(), songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "precondition: the set's play counted")
        // Browse plays the same song: a single is its own play, so it counts.
        PlayCountLedger.shared.beginSinglePlay(songId: "s1")
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "a Browse replay of the set's song counts")
        // A collection-row replay (a foreign play) counts too.
        PlayCountLedger.shared.foreignPlay()
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "s1"), "a foreign replay counts")
        _ = rig
    }

    func testAPlayTheLedgerDoesNotKnowCountsAsBefore() {
        let rig = makeRig()
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "elsewhere"))
        XCTAssertTrue(PlayCountLedger.shared.shouldCount(songId: "elsewhere"), "no set play: every play counts")
    }

    // MARK: Caller feedback and the caller policy (phase 2)

    func testAFailedSingleIsReportedAndTheNextStartClearsIt() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.singleCloudLoadStubForTests = { _ in false }
        rig.seq.playSingle(item("x"))
        for _ in 0..<200 where rig.seq.singleFailure == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(rig.seq.singleFailure?.songId, "x", "the failed single is reported for its own song")
        XCTAssertNotNil(rig.seq.singleFailure?.reason)
        rig.seq.playSingle(item("y"))
        XCTAssertNil(rig.seq.singleFailure, "the next start clears the last failure")
        rig.seq.stop()
    }

    func testACallerStartWithNoSetShowsItsSpinnerUntilStopped() {
        let rig = makeRig()
        rig.seq.playSingle(item("x"))   // no set running: the caller's one-song set
        XCTAssertEqual(rig.seq.singleLoadingSongId, "x", "the caller's row shows its spinner while the song loads")
        rig.seq.stop()
        XCTAssertNil(rig.seq.singleLoadingSongId, "stop ends the caller's one-song set and its spinner")
        XCTAssertNil(rig.seq.singleFailure, "stop reports nothing")
    }

    func testANewStartClearsACallerSetSpinner() {
        let rig = makeRig()
        rig.seq.playSingle(item("x"))   // no set running
        rig.seq.play([item("y")])       // a set start supersedes the caller's one-song set
        XCTAssertNotEqual(rig.seq.singleLoadingSongId, "x", "a later start clears the earlier caller's spinner")
        rig.seq.stop()
    }

    func testACleanOnlyCallerRowStaysCleanWithNoSetRunning() {
        let rig = makeRig()
        // The global preference would substitute the explicit cut for any song that has one.
        rig.seq.editionDecider = { _, _ in EditionPolicy.Decision(edition: .explicit, reason: .globalPreference, catalogId: nil) }
        var row = item("x")
        row.editionLocked = true   // the collection row decided "clean only": variant nil is the clean cut
        rig.seq.playSingle(row, decided: true)
        XCTAssertNil(rig.seq.queue.first?.variant, "a clean-only row keeps its clean cut when no set is running")
        XCTAssertEqual(rig.seq.queue.first?.editionLocked, true)
        rig.seq.stop()
    }

    func testACleanOnlyCallerRowStaysCleanWithASetRunning() {
        let rig = makeRig()
        rig.seq.editionDecider = { _, _ in EditionPolicy.Decision(edition: .explicit, reason: .globalPreference, catalogId: nil) }
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        var row = item("x")
        row.editionLocked = true
        rig.seq.playSingle(row, decided: true)
        XCTAssertNil(rig.seq.interruptingSingle?.variant, "a single over a running set keeps the row's clean cut")
        XCTAssertEqual(rig.seq.interruptingSingle?.editionLocked, true)
        rig.seq.stop()
    }

    func testABrowseCallerWithNoSetStillGetsThePreferredExplicitCut() {
        let rig = makeRig()
        rig.seq.editionDecider = { _, _ in EditionPolicy.Decision(edition: .explicit, reason: .globalPreference, catalogId: nil) }
        rig.seq.playSingle(item("x"))   // decided: false, as Browse and Discover pass it
        XCTAssertEqual(rig.seq.queue.first?.variant, .explicit, "Browse and Discover still follow Prefer explicit")
        rig.seq.stop()
    }

    func testACallerSetFailureWithRowFeedbackIsReportedWithoutADeckNotice() {
        let rig = makeRig()
        rig.seq.playSingle(item("x"))   // no set running; the row shows its own alert
        XCTAssertEqual(rig.seq.singleLoadingSongId, "x", "precondition: the caller's set is loading")
        rig.seq.failCallerSetForTests(songId: "x", reason: "Nope")
        XCTAssertEqual(rig.seq.singleFailure, SetlistPlayer.SingleFailure(songId: "x", reason: "Nope"))
        XCTAssertNil(rig.seq.playbackNotice, "a row shows its own alert, not the deck notice")
        XCTAssertNil(rig.seq.singleLoadingSongId, "the failure ends the spinner")
        rig.seq.stop()
    }

    func testACallerSetFailureWithNoticeReportsTheDeckNotice() {
        let rig = makeRig()
        rig.seq.playSingle(item("x"), notify: true)   // no set running; Browse and Discover ask for the deck notice
        XCTAssertEqual(rig.seq.singleLoadingSongId, "x", "precondition: the caller's set is loading")
        rig.seq.failCallerSetForTests(songId: "x", reason: "Nope")
        XCTAssertFalse(rig.seq.isRunning, "the one-song set ended (repeat off)")
        XCTAssertEqual(rig.seq.singleFailure, SetlistPlayer.SingleFailure(songId: "x", reason: "Nope"))
        XCTAssertEqual(rig.seq.playbackNotice?.isEmpty, false, "the notice outlives the set's own stop")
        rig.seq.stop()
    }

    func testAnAudibleCallerSetIsNotReportedByAnyLaterError() {
        let rig = makeRig()
        rig.seq.playSingle(item("x"), notify: true)
        rig.seq.firstAudioForTests()   // the first audio on any lane ends the spinner for good
        XCTAssertNil(rig.seq.singleLoadingSongId, "an audible caller set shows no spinner, paused or not")
        rig.seq.failCallerSetForTests(songId: "x", reason: "late")
        XCTAssertNil(rig.seq.singleFailure, "a later error is not reported to the caller once the song sounded")
        XCTAssertNil(rig.seq.playbackNotice)
        rig.seq.stop()
    }

    func testASecondTapOnAnExplicitLocalSongTogglesIt() {
        let rig = makeRig()
        rig.rips.setNowPlaying(Self.nowPlaying("sng_ab12cd34ef56_explicit"))   // a no-set start under Prefer explicit plays the explicit id
        XCTAssertTrue(rig.seq.toggleCallerSongIfOn("sng_ab12cd34ef56"), "the same song by base id toggles, not restarts")
        XCTAssertFalse(rig.seq.isRunning, "the tap starts nothing: no set, no single")
        XCTAssertNil(rig.seq.singleLoadingSongId)
        rig.seq.stop()
    }

    func testReadersSeeWhatSoundsAndTheSetKeepsItsRow() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.playSingle(item("x"))
        XCTAssertEqual(rig.seq.nowShowingSongId, "x", "identity readers see the single that sounds")
        XCTAssertEqual(rig.seq.currentSongId, "s2", "the set's own row and queue stay the interrupted row")
        XCTAssertEqual(rig.seq.index, 1)
        rig.seq.stop()
        XCTAssertNil(rig.seq.nowShowingSongId)
    }

    func testNowShowingItemIsTheSingleWhileItSoundsAndTheRowAfterItEnds() {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.playSingle(item("x"))
        XCTAssertEqual(rig.seq.nowShowingItem?.id, "x", "the deck, mini bar, CarPlay now-playing and the 👍/👎 target read this")
        XCTAssertEqual(rig.seq.queue.map(\.id), ["s1", "s2"], "the queue is untouched by the single")
        XCTAssertEqual(rig.seq.index, 1)
        rig.seq.endSingleForTests()
        XCTAssertEqual(rig.seq.nowShowingItem?.id, "s2", "after the single ends, what shows is the row again")
        XCTAssertEqual(rig.seq.index, 1, "Up Next's index does not move")
        rig.seq.stop()
    }

    func testACallerTapOnTheSongOnIsAToggleAndAnotherSongIsNot() {
        let rig = makeRig()
        rig.rips.setNowPlaying(Self.nowPlaying("x"))
        XCTAssertTrue(rig.seq.toggleCallerSongIfOn("x"), "a tap on the song already on pauses or resumes it")
        XCTAssertFalse(rig.seq.toggleCallerSongIfOn("y"), "a tap on another song is not a toggle: the caller starts it")
    }

    func testAFailedCallerSingleWithNoticeShowsTheDeckNotice() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.singleCloudLoadStubForTests = { _ in false }
        rig.seq.startFromCaller(item("x"), feedback: .notice)
        for _ in 0..<200 where rig.seq.singleFailure == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(rig.seq.playbackNotice, "a caller that asked for a notice gets the deck notice on failure")
        rig.seq.stop()
    }

    func testAFailedRowSingleShowsNoDeckNotice() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.singleCloudLoadStubForTests = { _ in false }
        rig.seq.startFromCaller(item("x"), feedback: .row)
        for _ in 0..<200 where rig.seq.singleFailure == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(rig.seq.playbackNotice, "a row shows its own alert, not the deck notice")
        XCTAssertEqual(rig.seq.singleFailure?.songId, "x")
        rig.seq.stop()
    }

    func testATimedOutSingleIsReported() async {
        let rig = makeRig()
        rig.seq.singleStartTimeoutOverrideForTests = 50_000_000
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 30_000_000_000); return true }
        rig.seq.playSingle(item("x"))
        for _ in 0..<200 where rig.seq.singleFailure == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(rig.seq.singleFailure, SetlistPlayer.SingleFailure(songId: "x", reason: "Timed out starting this song."))
        rig.seq.stop()
    }

    func testASupersededSingleRaisesNothingWhenItsLateLoadFails() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        let gate = LateLoadGate()
        rig.seq.singleCloudLoadStubForTests = { it in
            if it.id == "x" { return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in gate.continuation = c } }
            return true
        }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where gate.continuation == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        rig.seq.playSingle(item("y"))                        // supersedes x; y wins
        for _ in 0..<200 where rig.seq.singleLoadingSongId != nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        gate.continuation?.resume(returning: false)          // x's late failure
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(rig.seq.singleFailure, "a superseded single's late failure raises nothing")
        rig.seq.stop()
    }

    func testACancelledSingleRaisesNothingWhenItsLateLoadFails() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2"), item("s3")], index: 1)
        let gate = LateLoadGate()
        rig.seq.singleCloudLoadStubForTests = { _ in await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in gate.continuation = c } }
        rig.seq.playSingle(item("x"))
        for _ in 0..<100 where gate.continuation == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
        rig.seq.skipNextForTests()                           // Next cancels the single
        gate.continuation?.resume(returning: false)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(rig.seq.singleFailure, "a cancelled single raises nothing")
    }

    func testTheCallerPolicyStartsTheSongWithAndWithoutASet() {
        // No set running: both policies play the song as a one-song set (playNow needs a running set).
        for keep in [true, false] {
            let rig = makeRig()
            rig.seq.suppressStartsForTests = true
            rig.seq.startFromCaller(item("x"), keepsQueue: keep, feedback: .row)
            XCTAssertTrue(rig.seq.isRunning, "keepsQueue \(keep), no set: the song starts")
            XCTAssertTrue(rig.seq.queue.contains { $0.id == "x" }, "keepsQueue \(keep), no set: the song is the set's queue")
        }
        // A set running, policy false: the song replaces the set.
        let replace = makeRig()
        replace.seq.suppressStartsForTests = true
        replace.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        replace.seq.startFromCaller(item("x"), keepsQueue: false, feedback: .row)
        XCTAssertTrue(replace.seq.queue.contains { $0.id == "x" }, "keepsQueue false: the song replaces the set")
        // A set running, policy true: a single over the set, and the queue is kept.
        let keep = makeRig()
        keep.seq.suppressStartsForTests = true
        keep.seq.singleCloudLoadStubForTests = { _ in true }
        keep.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        keep.seq.startFromCaller(item("x"), keepsQueue: true, feedback: .row)
        XCTAssertFalse(keep.seq.queue.contains { $0.id == "x" }, "keepsQueue true: the set keeps its queue")
        XCTAssertTrue(keep.seq.isSingleActive, "keepsQueue true: the song is a single")
        keep.seq.stop()
    }

    func testACallerStartOfABurnedSongStillPlaysTheBurnedFile() async {
        // Browse and Discover keep burned-then-rip: a burned file wins over the cloud chain for a caller's song.
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SingleStubURLProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://imac.test"
        settings.ripToken = ""
        rips.settings = settings
        let burnURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-caller-burned-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnURL) }
        let burns = BurnStore(rips: rips, fileURL: burnURL)
        rips.setManifest(["lr_1": .init(key: "rips/lr_1.mp3", source: "digital"),
                          "lr_x": .init(key: "rips/lr_x.mp3", source: "digital")])
        SingleStubURLProtocol.body = Data("BURNT-MP3".utf8)
        _ = await burns.burn([(id: "lr_1", title: "lr_1", artist: "A"), (id: "lr_x", title: "lr_x", artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: "lr_x"), "precondition: the caller's song is burned")
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.seedRunningSetForTests([item("lr_1"), item("lr_2")], index: 0)
        seq.startFromCaller(item("lr_x"), feedback: .notice)
        for _ in 0..<400 where !seq.laneCallLogForTests.contains("start:single") { try? await Task.sleep(nanoseconds: 5_000_000) }
        let loadedLocally = rips.nowPlaying.map { $0.songId == "lr_x" && $0.url.isFileURL } ?? false
        seq.stop()
        XCTAssertTrue(loadedLocally, "the caller's burned song plays from its burned file")
    }

    // MARK: The stale win (a superseded play that already started audio)

    func testAStaleWinIsSettledByWhatTheLaneAndTheNewestPlayAreDoing() {
        // Nothing newer owns the lane: the stale audio goes.
        XCTAssertEqual(SingleRules.staleWinAction(lane: .appleMusic, staleSongId: "x", laneSongId: "x",
                                                  currentLane: nil, currentSongId: nil), .stop)
        // The lane has moved on to other audio: nothing here is stopped.
        XCTAssertEqual(SingleRules.staleWinAction(lane: .appleMusic, staleSongId: "x", laneSongId: "y",
                                                  currentLane: .appleMusic, currentSongId: "y"), .leave)
        // The newest play is this same recording on this lane: it is the audio the app expects, so it stays.
        XCTAssertEqual(SingleRules.staleWinAction(lane: .appleMusic, staleSongId: "x", laneSongId: "x",
                                                  currentLane: .appleMusic, currentSongId: "x"), .leave)
        // The newest play is another song on this lane: the stale audio replaced it, so stop it and restart the newest play once.
        XCTAssertEqual(SingleRules.staleWinAction(lane: .appleMusic, staleSongId: "x", laneSongId: "x",
                                                  currentLane: .appleMusic, currentSongId: "row"), .stopAndRestart)
        // The newest play is on another lane: the stale audio is alone on this one, so it goes.
        XCTAssertEqual(SingleRules.staleWinAction(lane: .appleMusic, staleSongId: "x", laneSongId: "x",
                                                  currentLane: .ripServer, currentSongId: "row"), .stop)
    }

    func testTheTrimStaysAtZeroDuringASingle() {
        // The gain decision, headless: a single is never leveled, DJ on or off. The set's row
        // is leveled again only once the single has ended.
        XCTAssertFalse(SetlistPlayer.levelingWanted(isSingleActive: true, djActive: true, volumeLeveling: true, hasFile: true))
        XCTAssertFalse(SetlistPlayer.levelingWanted(isSingleActive: true, djActive: false, volumeLeveling: true, hasFile: true))
        XCTAssertTrue(SetlistPlayer.levelingWanted(isSingleActive: false, djActive: true, volumeLeveling: true, hasFile: true))
        XCTAssertFalse(SetlistPlayer.levelingWanted(isSingleActive: false, djActive: false, volumeLeveling: true, hasFile: true))
        XCTAssertFalse(SetlistPlayer.levelingWanted(isSingleActive: false, djActive: true, volumeLeveling: false, hasFile: true))
        XCTAssertFalse(SetlistPlayer.levelingWanted(isSingleActive: false, djActive: true, volumeLeveling: true, hasFile: false))
    }

    func testARipFailureForTheSinglesOwnSongEndsItBeforeTheStartWindow() async {
        let rig = makeRig()
        // The rip server is the only lane for this song: with a fallback lane, a rip failure alone does not end the single.
        rig.coord.appleMusicEnabled = { false }
        rig.coord.youtube = nil
        let items = [item("s1"), item("s2")]
        rig.seq.seedRunningSetForTests(items, index: 1)
        // A local stand-in for the cloud chain that never wins: no network, no sound.
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 30_000_000_000); return true }
        rig.seq.playSingle(item("x"))
        XCTAssertTrue(rig.seq.isSingleActive)
        for _ in 0..<400 where rig.coord.ripProvider.onPlayFailed == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNotNil(rig.coord.ripProvider.onPlayFailed, "the single listens for its rip's failure while it loads")

        rig.coord.ripProvider.onPlayFailed?("another-song")
        XCTAssertTrue(rig.seq.isSingleActive, "another song's rip failure leaves the single alone")
        rig.coord.ripProvider.onPlayFailed?("x")   // the rip's real result: the resolve for "x" threw

        XCTAssertFalse(rig.seq.isSingleActive, "a rip failure for the single's own song fails it before the start window")
        XCTAssertEqual(rig.seq.index, 1, "the set returns to the captured row")
        XCTAssertTrue(rig.seq.isHeldForResume, "the captured row was paused, so it comes back held")
    }

    func testARipFailureForTheSinglesSongStaysWhenAFallbackLaneCanTakeIt() async {
        let rig = makeRig()
        // An Apple Music catalog id ("am:") lists Apple Music as a lane, so the rip is not the only lane.
        rig.coord.appleMusicReadyOverrideForTests = true
        rig.coord.youtube = nil
        let songId = "am:1234567890"
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 1)
        rig.seq.singleCloudLoadStubForTests = { _ in try? await Task.sleep(nanoseconds: 30_000_000_000); return true }
        rig.seq.playSingle(item(songId))
        XCTAssertTrue(rig.seq.isSingleActive)
        for _ in 0..<400 where rig.coord.ripProvider.onPlayFailed == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNotNil(rig.coord.ripProvider.onPlayFailed, "the single listens for its rip's failure while it loads")

        // Precondition, so this cannot pass vacuously: the provider list has a non-rip lane for the single's song.
        let projected = rig.coord.projectedSong(id: songId, title: songId, artist: "A", variant: nil)
        let lanes = rig.coord.providers(for: projected)
        XCTAssertTrue(lanes.contains { $0.backend != .ripServer }, "precondition: Apple Music is a lane for this song: \(lanes.map(\.backend))")

        rig.coord.ripProvider.onPlayFailed?(songId)   // the rip for the single's own song failed

        XCTAssertTrue(rig.seq.isSingleActive, "with a fallback lane the single stays active after its rip fails")
        rig.seq.stop()
    }

    func testResumingASingleRestartsItAtItsOwnSavedPosition() async {
        let rig = makeRig()
        rig.seq.seedRunningSetForTests([item("s1"), item("s2")], index: 0)
        // A local stand-in that wins at once: the single is then sounding-or-loaded with no lane current, so ▶ restarts it.
        rig.seq.singleCloudLoadStubForTests = { _ in true }
        rig.seq.playSingle(item("x"))
        for _ in 0..<200 where rig.seq.singleLoadingForTests {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(rig.seq.singleLoadingForTests, "precondition: the first load has finished")
        rig.seq.setSinglePositionForTests(42_000)

        XCTAssertTrue(rig.seq.resumeSingleForTests(), "▶ restarts a single with nothing loaded")
        for _ in 0..<200 where rig.seq.lastSingleLoadStartMsForTests != 42_000 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(rig.seq.lastSingleLoadStartMsForTests, 42_000, "the restart begins at the single's own position, not 0:00")
        rig.seq.endSingleForTests()
    }

    /// The single's own end must reach `singleLaneEnded` through `handleEnded`. Without that routing the single would
    /// stay active, because `advanceToNext` is guarded and does nothing while a single is set.
    func testTheSinglesOwnNaturalEndEndsTheSingleAndReturnsToTheRowHeld() {
        let rig = makeRig()
        let items = [item("s1"), item("s2"), item("s3")]
        rig.seq.seedRunningSetForTests(items, index: 0)
        rig.seq.setSingleForTests(item("single"), capture: rig.seq.captureForSingleForTests())
        rig.rips.setNowPlaying(Self.nowPlaying("single"), announce: false)   // the single's own song is the one that ended

        rig.seq.handleEndedForSingleTests()

        XCTAssertFalse(rig.seq.isSingleActive, "the single's own natural end ends the single")
        XCTAssertEqual(rig.seq.index, 0, "a natural end over a paused set returns to the interrupted row")
        XCTAssertTrue(rig.seq.isHeldForResume, "and it comes back paused, not started")
    }

    // MARK: Singles and the clean-only lock

    private func cleanOnlyRig() -> Rig {
        let rig = makeRig()
        let both = try! JSONDecoder().decode(IndexSong.self, from: Data(
            #"{"id":"sng_0123456789ab","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#.utf8))
        rig.seq.cleanOnlyOrigin = { _ in true }
        rig.seq.editionStampInputs = { (songsById: [both.id: both], preferExplicitRaw: true) }
        return rig
    }

    /// Browse and Discover pass no edition decision. Over a clean-only set their song gets the lock Play Now gives it, and
    /// the loader receives that lock.
    func testAnUndecidedSingleOverACleanOnlySetIsLockedToTheCleanCut() async {
        let rig = cleanOnlyRig()
        rig.seq.seedRunningSetForTests([item("a"), item("b")])
        var loaded: SetlistPlayer.Item?
        rig.seq.singleCloudLoadStubForTests = { it in loaded = it; return true }
        rig.seq.playSingle(item("sng_0123456789ab"))
        XCTAssertEqual(rig.seq.interruptingSingle?.variant, .clean)
        XCTAssertEqual(rig.seq.interruptingSingle?.editionLocked, true)
        XCTAssertEqual(rig.seq.currentStemKey, "sng_0123456789ab_clean", "the stems are the single's own clean ones")
        for _ in 0..<400 where loaded == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(loaded?.editionLocked, true)
        XCTAssertEqual(loaded?.variant, .clean)
        rig.seq.stop()
    }

    /// A decided row (a collection row's tap) keeps its own edition and lock while no clean rule is in force. Over a
    /// clean-only queue it plays the clean cut (np-filters W1: see NowPlayingFilterSessionTests).
    func testADecidedSingleKeepsItsOwnEditionAndLock() {
        let rig = cleanOnlyRig()
        rig.seq.cleanOnlyOrigin = { _ in false }
        rig.seq.seedRunningSetForTests([item("a")])
        rig.seq.singleCloudLoadStubForTests = { _ in true }
        rig.seq.playSingle(SetlistPlayer.Item(id: "sng_0123456789ab", title: "N", artist: "A", variant: .explicit), decided: true)
        XCTAssertEqual(rig.seq.interruptingSingle?.variant, .explicit)
        XCTAssertEqual(rig.seq.interruptingSingle?.editionLocked, false)
        rig.seq.stop()
    }

    func testAReplayedRowKeepsItsCleanLock() {
        var played = item("sng_0123456789ab")
        played.variant = .clean; played.editionLocked = true; played.editionCatalogId = "C"
        let copy = PlayedRowActions.replayCopy(played)
        XCTAssertEqual(copy.variant, .clean)
        XCTAssertTrue(copy.editionLocked)
        XCTAssertEqual(copy.editionCatalogId, "C")
    }

    func testARowKnowsItsOwnStreamedEditionIsOn() {
        let id = "sng_0123456789ab"
        XCTAssertTrue(SingleRules.rowIsOn(rowId: id, nowPlayingId: id, cleanOnly: true))
        XCTAssertTrue(SingleRules.rowIsOn(rowId: id, nowPlayingId: "\(id)_clean", cleanOnly: true))
        XCTAssertTrue(SingleRules.rowIsOn(rowId: id, nowPlayingId: "\(id)_explicit", cleanOnly: false))
        XCTAssertFalse(SingleRules.rowIsOn(rowId: id, nowPlayingId: "\(id)_explicit", cleanOnly: true))
        XCTAssertFalse(SingleRules.rowIsOn(rowId: id, nowPlayingId: "sng_ba9876543210", cleanOnly: false))
        XCTAssertFalse(SingleRules.rowIsOn(rowId: id, nowPlayingId: nil, cleanOnly: false))
    }
}

/// A URLProtocol for local tests only: every request is answered from `body`, so no network is used.
final class SingleStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // The presign request answers with a link; every other request answers with the audio bytes.
        let isPresign = request.url!.path.hasSuffix("/rips/presign")
        client?.urlProtocol(self, didLoad: isPresign ? Data(#"{"url":"https://imac.test/rips/single.mp3"}"#.utf8) : Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Holds a stub load open until a test resolves it.
final class LateLoadGate {
    var continuation: CheckedContinuation<Bool, Never>?
}


// MARK: - Remote session on the real player (SetlistPlayer + SetlistPlayerRemoteTarget + RemoteSessionController)

/// A Now Playing single on a real SetlistPlayer that is a speaker in a shared session. Starts are suppressed and
/// every song is a local fixture: nothing loads, nothing sounds, nothing goes to the network. The host is an
/// in-memory controller on the same loopback hub.
@MainActor
final class SingleRemoteRealPlayerTests: XCTestCase {
    private final class Clock { var t: Double = 5_000_000 }

    private struct Guest {
        let seq: SetlistPlayer
        let coord: PlaybackCoordinator
        let controller: RemoteSessionController
        let link: LoopbackTransport
    }

    private struct Host {
        let controller: RemoteSessionController
        let target: InMemoryRemoteTarget
        let link: LoopbackTransport
    }

    private let clock = Clock()
    private let hub = LoopbackHub()

    private static func item(_ id: String) -> SetlistPlayer.Item {
        SetlistPlayer.Item(id: id, title: id, artist: "A", lengthMs: 200_000)
    }

    private static func row(_ id: String) -> RemoteRow {
        RemoteRow(item: item(id), rid: "r-\(id)")
    }

    private func seed(_ ids: [String], positionMs: Int = 0) -> RemoteQueueModel {
        var m = RemoteQueueModel()
        m.rows = ids.map { Self.row($0) }
        m.index = 0
        m.isPlaying = true
        m.positionMs = positionMs
        m.anchor = clock.t
        m.revision = 1
        return m
    }

    private func makeSetlist() -> (SetlistPlayer, PlaybackCoordinator, PlayerEngine) {
        PlayCountLedger.shared.endSet()
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://imac.test"
        settings.ripToken = ""
        rips.settings = settings
        let burnURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-single-remote-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnURL) }
        let burns = BurnStore(rips: rips, fileURL: burnURL)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        coord.youtube = YouTubePlaybackProvider()
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.suppressStartsForTests = true
        return (seq, coord, player)
    }

    /// A guest speaker on the real player, with the set's three rows already running locally.
    private func realGuest(_ id: String, attached: Bool = true) -> Guest {
        let now: () -> Double = { [clock] in clock.t }
        let (seq, coord, player) = makeSetlist()
        let items = [Self.item("s1"), Self.item("s2"), Self.item("s3")]
        seq.seedRunningSetForTests(items, index: 0)
        let target = SetlistPlayerRemoteTarget(sequencer: seq, coordinator: coord, player: player)
        let c = RemoteSessionController(target: target,
                                        resolver: RemoteSongResolver(catalogItem: { Self.item($0) }),
                                        deviceName: "Guest \(id)", platform: "test",
                                        clock: SharedClock(localNow: now))
        let link = hub.join(id: id)
        if attached { c.attach(link, mode: .listenTogether, asHost: false, autoTick: false) }
        return Guest(seq: seq, coord: coord, controller: c, link: link)
    }

    private func host(sessionMs: Int = 0) -> Host {
        let now: () -> Double = { [clock] in clock.t }
        let target = InMemoryRemoteTarget(now: now)
        let c = RemoteSessionController(target: target,
                                        resolver: RemoteSongResolver(catalogItem: { Self.item($0) }),
                                        deviceName: "Host", platform: "test",
                                        clock: SharedClock(localNow: now))
        let link = hub.join(id: "H")
        c.attach(link, mode: .listenTogether, asHost: true, seed: seed(["s1", "s2", "s3"], positionMs: sessionMs), autoTick: false)
        return Host(controller: c, target: target, link: link)
    }

    private func commandsSent(_ link: LoopbackTransport) -> Int {
        link.sent.filter { $0.0.kind == RemoteMessageKind.command.rawValue }.count
    }

    /// Waits until the host has handled everything the guest sent before this call.
    private func barrier(_ from: Guest, _ to: Host) async {
        let token = UUID().uuidString
        var seen = false
        to.controller.registerHandler(kind: "test.barrier") { env, _ in
            if String(data: env.payload, encoding: .utf8) == token { seen = true }
        }
        from.controller.sendRaw(RemoteEnvelope(v: 1, kind: "test.barrier", payload: Data(token.utf8)),
                                to: .participant(to.link.localParticipantId))
        await RemoteTestSupport.waitUntil { seen }
    }

    /// The commands the link sent, decoded (kind and payload, not only the count).
    private func sentCommands(_ link: LoopbackTransport) -> [RemoteCommand] {
        link.sent.filter { $0.0.kind == RemoteMessageKind.command.rawValue }
            .compactMap { $0.0.decode(RemoteCommandMessage.self)?.command }
    }

    /// The guest is in a single over its first row: a capture of the set's row at capturedMs, playing. The session sits at
    /// sessionMs. The guest's suppressed start is settled first, so nothing is left in flight when the single ends.
    private func guestInASingle(capturedMs: Int = 0, sessionMs: Int = 0) async -> (Host, Guest) {
        let h = host(sessionMs: sessionMs)
        let g = realGuest("G")
        await RemoteTestSupport.waitUntil { g.controller.state != nil }   // the held landing needs the session's state
        g.controller.tick()
        g.seq.settleSuppressedStartForTests()
        await RemoteTestSupport.waitUntil { !g.seq.isStartInFlight }
        g.seq.setSingleForTests(Self.item("x"),
                                capture: SingleCapture(rowUid: g.seq.queue[0].uid,
                                                       followingUids: [g.seq.queue[1].uid, g.seq.queue[2].uid],
                                                       positionMs: capturedMs, state: .playing))
        g.controller.tick()
        return (h, g)
    }

    /// Natural end: nothing is sent; the guest lands HELD and then rejoins with one reconcile.
    func testNaturalEndSendsNothingAndRejoins() async {
        let (_, g) = await guestInASingle(capturedMs: 40_000, sessionMs: 90_000)
        g.seq.singleNaturalEndForTests()
        XCTAssertFalse(g.seq.isSingleActive)
        XCTAssertTrue(g.seq.isHeldForResume, "the landing holds, before any tick")
        XCTAssertEqual(g.seq.index, 0, "the interrupted row is held in place")
        XCTAssertEqual(g.seq.pendingResumeMsForTests, 40_000, "the landing holds at the captured 40 s, not 0")
        await RemoteTestSupport.waitUntil { !g.seq.isStartInFlight }
        g.controller.tick(); g.controller.tick(); g.controller.tick()
        XCTAssertFalse(g.seq.isHeldForResume, "the rejoin releases the hold")
        let asked = g.seq.lastHeldResumeMsForTests ?? -1
        XCTAssertLessThanOrEqual(abs(asked - 90_000), 1_000, "the rejoin asks for the session's 90 s, not the held 40 s or 0 (got \(asked))")
        XCTAssertEqual(commandsSent(g.link), 0)
    }

    /// A failed single: the same as a natural end, nothing is sent.
    func testFailedSingleSendsNothingAndRejoins() async {
        let (_, g) = await guestInASingle()
        g.seq.singleFailedBeforeSoundForTests()
        XCTAssertFalse(g.seq.isSingleActive)
        XCTAssertTrue(g.seq.isHeldForResume, "the failed single lands held, before any tick")
        XCTAssertEqual(g.seq.index, 0, "the interrupted row is held in place")
        await RemoteTestSupport.waitUntil { !g.seq.isStartInFlight }
        g.controller.tick(); g.controller.tick(); g.controller.tick()
        XCTAssertEqual(commandsSent(g.link), 0)
    }

    /// Next during a single: the single ends and the guest rejoins; nothing is sent.
    func testNextDuringASingleSendsNothingAndRejoins() async {
        let (_, g) = await guestInASingle()
        g.seq.skipNextForTests()
        XCTAssertFalse(g.seq.isSingleActive)
        XCTAssertTrue(g.seq.isHeldForResume, "the Next lands held on the interrupted row, before any tick")
        XCTAssertEqual(g.seq.index, 0, "the Next during a single does not move the set")
        await RemoteTestSupport.waitUntil { !g.seq.isStartInFlight }
        g.controller.tick(); g.controller.tick()
        XCTAssertEqual(commandsSent(g.link), 0)
    }

    /// A pause made during the single, then Next with no tick between: nothing is sent.
    func testPauseThenNextWithNoTickSendsNothing() async {
        let (_, g) = await guestInASingle()
        _ = g.seq.routeListenerPlayPause(.setPlaying(false))   // the listener's ⏸ during the single
        XCTAssertTrue(g.seq.singleUserPaused, "the ⏸ paused the single")
        g.seq.skipNextForTests()
        g.controller.tick(); g.controller.tick()
        XCTAssertEqual(commandsSent(g.link), 0)
    }

    /// Next in the return window (after the landing): one command, and the queue keeps its rows.
    func testNextInTheReturnWindowSendsOneCommandAndKeepsTheQueue() async {
        let (h, g) = await guestInASingle()
        g.seq.singleNaturalEndForTests()    // the landing
        g.seq.skipNextForTests()            // the listener's Next after it
        g.controller.tick(); g.controller.tick()
        await barrier(g, h)
        let sent = sentCommands(g.link)
        XCTAssertEqual(sent.count, 1)
        guard case .advanced(let fromRid)? = sent.first else { XCTFail("expected an advanced, got \(String(describing: sent.first))"); return }
        XCTAssertEqual(fromRid, "r-s1")
        XCTAssertEqual(g.seq.queue.map(\.id), ["s1", "s2", "s3"])
        XCTAssertEqual(h.target.currentItem?.id, "s2")
    }

    /// The session moved on to s3 during the guest's single over s1, then the guest lands and presses Next.
    /// Today's behaviour: the Next goes out as one advanced(fromRid: r-s1); the host is no longer on r-s1, so it
    /// ignores that command and stays on s3. The device then follows the session's row (s3), and the queue keeps its rows.
    /// GAP (device checklist): this Next is not applied to the session. Tracked as the baselineFromBeforeSingle one-liner.
    func testNextInTheWindowAfterTheSessionMovedOnIsIgnoredAndFollowsTheSession() async {
        let (h, g) = await guestInASingle()
        h.target.userSkipNext(); h.target.userSkipNext()   // the session is on s3 while the guest is in its single
        h.controller.tick()
        g.seq.singleNaturalEndForTests()    // the landing
        g.seq.skipNextForTests()            // the listener's Next after it
        g.controller.tick(); g.controller.tick()
        await barrier(g, h)
        let sent = sentCommands(g.link)
        XCTAssertEqual(sent.count, 1)
        guard case .advanced(let fromRid)? = sent.first else { XCTFail("expected an advanced, got \(String(describing: sent.first))"); return }
        XCTAssertEqual(fromRid, "r-s1")
        XCTAssertEqual(h.target.currentItem?.id, "s3", "the host ignores an advanced from a row it has left")
        XCTAssertEqual(g.seq.queue.map(\.id), ["s1", "s2", "s3"])
        await RemoteTestSupport.waitUntil { g.seq.queue[g.seq.index].id == "s3" }   // the device follows the session's row
        XCTAssertEqual(g.seq.queue[g.seq.index].id, "s3", "the device rejoins the session's row")
    }

    /// A queue-row jump during a single: one command, and the single is cleared (no landing, so no didLand).
    func testAJumpDuringASingleIsSentOnce() async {
        let (h, g) = await guestInASingle()
        g.seq.jumpToUpcoming(uid: g.seq.queue[2].uid)
        g.controller.tick(); g.controller.tick()
        XCTAssertFalse(g.seq.isSingleActive)
        await barrier(g, h)
        let sent = sentCommands(g.link)
        XCTAssertEqual(sent.count, 1)
        guard case .jumpTo(let rid)? = sent.first else { XCTFail("expected a jumpTo, got \(String(describing: sent.first))"); return }
        XCTAssertEqual(rid, "r-s3")
        XCTAssertEqual(h.target.currentItem?.id, "s3")
    }

    /// A new set during a single: one command, and the single is cleared (no landing, so no didLand).
    func testANewSetDuringASingleIsSentOnce() async {
        let (h, g) = await guestInASingle()
        g.seq.playNow(Self.item("s4"))
        g.controller.tick(); g.controller.tick()
        XCTAssertFalse(g.seq.isSingleActive)
        await barrier(g, h)
        let sent = sentCommands(g.link)
        XCTAssertEqual(sent.count, 1)
        guard case .play? = sent.first else { XCTFail("expected a play, got \(String(describing: sent.first))"); return }
        XCTAssertEqual(h.target.currentItem?.id, "s4")
    }

    /// A queue append during a single: no tick runs during the single, so the landing's hook is what sends it.
    /// One command, and the appended row reaches the session.
    func testAnAppendDuringASingleIsSentOnceAtTheLanding() async {
        let (h, g) = await guestInASingle()
        g.seq.appendToQueue([Self.item("s4")])
        g.seq.singleNaturalEndForTests()
        g.controller.tick(); g.controller.tick()
        await barrier(g, h)
        XCTAssertEqual(commandsSent(g.link), 1)
        XCTAssertEqual(h.target.queue.map(\.id).last, "s4")
    }

    /// Outside a session the real player is unchanged: a natural end and a Next both move to the following row.
    func testOutsideASessionNaturalEndAndNextBehaveAsBefore() async {
        let g = realGuest("G", attached: false)
        g.seq.setSingleForTests(Self.item("x"),
                                capture: SingleCapture(rowUid: g.seq.queue[0].uid,
                                                       followingUids: [g.seq.queue[1].uid, g.seq.queue[2].uid],
                                                       positionMs: 0, state: .playing))
        g.seq.singleNaturalEndForTests()
        XCTAssertFalse(g.seq.isSingleActive)
        XCTAssertEqual(g.seq.index, 1, "a natural end over a playing set continues to the following row")
        g.seq.setSingleForTests(Self.item("x"),
                                capture: SingleCapture(rowUid: g.seq.queue[1].uid,
                                                       followingUids: [g.seq.queue[2].uid],
                                                       positionMs: 0, state: .playing))
        g.seq.skipNextForTests()
        XCTAssertFalse(g.seq.isSingleActive)
        XCTAssertEqual(g.seq.index, 2, "Next continues to the following row")
    }
}
