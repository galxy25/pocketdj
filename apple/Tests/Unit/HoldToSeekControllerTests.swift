import XCTest
@testable import PocketDJ

/// Hold-to-seek state machine for the Now Playing ⏮ / ⏭ buttons. Driven by a fake clock; no sleeps.
@MainActor
final class HoldToSeekControllerTests: XCTestCase {
    /// Mutable clock the controller reads through its injected closure.
    private final class FakeClock {
        var t: TimeInterval = 0
    }

    private var clock: FakeClock!

    override func setUp() {
        super.setUp()
        clock = FakeClock()
    }

    private func make(_ direction: HoldToSeekController.Direction) -> HoldToSeekController {
        let c = clock!
        return HoldToSeekController(direction: direction, now: { c.t })
    }

    /// Advance the clock to `time` and tick, returning the tick result.
    private func tick(_ hold: HoldToSeekController, at time: TimeInterval,
                      position: Double = 0, duration: Double? = 1000) -> HoldToSeekController.TickResult {
        clock.t = time
        return hold.tick(position: position, duration: duration)
    }

    // MARK: - Tap vs hold

    func testQuickTapSkips() {
        let hold = make(.forward)
        hold.press()
        clock.t = 0.1
        hold.release()
        XCTAssertEqual(hold.phase, .idle)
        XCTAssertTrue(hold.tapShouldSkip(), "a tap released before the threshold is a normal skip")
    }

    func testReleaseJustBeforeThresholdIsStillASkip() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 2.99)
        XCTAssertEqual(hold.phase, .pressed, "2.99 s is not yet a hold")
        clock.t = 2.99
        hold.release()
        XCTAssertTrue(hold.tapShouldSkip())
    }

    func testHoldPastThresholdStartsSeekingAndDoesNotSkip() {
        let hold = make(.forward)
        hold.press()
        let started = tick(hold, at: 3.1)
        XCTAssertTrue(started.started, "holding 3.1 s starts seeking")
        XCTAssertEqual(hold.phase, .seeking)
        clock.t = 3.1
        hold.release()
        XCTAssertEqual(hold.phase, .idle, "release stops seeking")
        XCTAssertFalse(hold.tapShouldSkip(), "releasing after seeking started must not skip")
    }

    func testThresholdIsExactlyThreeSeconds() {
        XCTAssertEqual(HoldToSeekController.holdThreshold, 3.0)
        let hold = make(.forward)
        hold.press()
        XCTAssertFalse(tick(hold, at: 2.999).started)
        XCTAssertTrue(tick(hold, at: 3.0).started)
    }

    func testReleaseAfterThresholdWithoutTickStillDoesNotSkip() {
        // The tick loop may not have run yet when the finger lifts; the release alone must
        // recognise the hold so the Button's tap action does not skip.
        let hold = make(.forward)
        hold.press()
        clock.t = 3.4
        hold.release()
        XCTAssertFalse(hold.tapShouldSkip())
    }

    func testTapAfterAHoldSkipsAgainOnTheNextPress() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 4)
        hold.release()
        XCTAssertFalse(hold.tapShouldSkip())

        clock.t = 10
        hold.press()
        clock.t = 10.1
        hold.release()
        XCTAssertTrue(hold.tapShouldSkip(), "a fresh tap skips")
    }

    // MARK: - Stepping

    func testNoSeekBetweenStepsAndNoStepBeforeFirstInterval() {
        let hold = make(.forward)
        hold.press()
        let start = tick(hold, at: 3.0, position: 100)
        XCTAssertEqual(start.seekTo, nil, "starting seeks does not step yet")
        XCTAssertEqual(hold.target, 100, "target starts at the playhead")
        let between = tick(hold, at: 3.1, position: 100)
        XCTAssertNil(between.seekTo, "no step before the 0.25 s grid")
    }

    func testStepsTwoSecondsEveryQuarterSecondForTheFirstTwoSeconds() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 100)
        // Seven steps at 0.25 … 1.75 s of seeking, each +2 s.
        var last: TimeInterval = 3.0
        for k in 1...7 {
            let t = 3.0 + Double(k) * 0.25
            let r = tick(hold, at: t, position: 100)
            XCTAssertEqual(r.seekTo, 100 + 2 * Double(k), "step \(k) is +2 s")
            last = t
        }
        XCTAssertEqual(hold.target, 114)
        XCTAssertLessThan(last, 3.0 + HoldToSeekController.fastPhaseDuration)
    }

    func testStepsFiveSecondsAfterTheFastPhase() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 100)
        for k in 1...7 { _ = tick(hold, at: 3.0 + Double(k) * 0.25, position: 100) }
        // The 2.0 s mark is the first step outside the fast phase: +5 s.
        let at2s = tick(hold, at: 5.0, position: 100)
        XCTAssertEqual(at2s.seekTo, 119)
        let next = tick(hold, at: 5.25, position: 100)
        XCTAssertEqual(next.seekTo, 124)
    }

    func testRewindStepsBackwardAndNeverSkips() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 60)
        let r = tick(hold, at: 3.25, position: 60)
        XCTAssertEqual(r.seekTo, 58, "rewind is -2 s per step")
    }

    // MARK: - Clamping

    func testRewindPastZeroHoldsAtZeroAndDoesNotSkip() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 5)
        var lastTarget: Double?
        for k in 1...40 {
            lastTarget = tick(hold, at: 3.0 + Double(k) * 0.25, position: 5).seekTo ?? lastTarget
        }
        XCTAssertEqual(hold.target, 0)
        XCTAssertEqual(lastTarget, 0)
        clock.t = 20
        hold.release()
        XCTAssertFalse(hold.tapShouldSkip(), "rewinding past 0 never goes to the previous song")
    }

    func testForwardClampsToDurationMinusOneSecond() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 8, duration: 10)
        for k in 1...10 { _ = tick(hold, at: 3.0 + Double(k) * 0.25, position: 8, duration: 10) }
        XCTAssertEqual(hold.target, 9, "clamped to duration - 1")
    }

    func testUnknownDurationLeavesTheTopOpen() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0, duration: nil)
        let r = tick(hold, at: 3.25, position: 0, duration: nil)
        XCTAssertEqual(r.seekTo, 2)
    }

    func testClampHelper() {
        XCTAssertEqual(HoldToSeekController.clamp(-4, duration: 100), 0)
        XCTAssertEqual(HoldToSeekController.clamp(120, duration: 100), 99)
        XCTAssertEqual(HoldToSeekController.clamp(50, duration: 100), 50)
        XCTAssertEqual(HoldToSeekController.clamp(50, duration: nil), 50)
    }

    // MARK: - Release and accessibility

    func testReleaseStopsSteppingImmediately() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0)
        clock.t = 3.5
        hold.release()
        let after = tick(hold, at: 10, position: 0)
        XCTAssertNil(after.seekTo, "no steps after release")
        XCTAssertEqual(hold.phase, .idle)
    }

    func testAccessibilityFifteenSecondJumpsAreClamped() {
        XCTAssertEqual(HoldToSeekController.accessibilitySeekSeconds, 15)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 100, direction: .forward, duration: 300), 115)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 100, direction: .backward, duration: 300), 85)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 5, direction: .backward, duration: 300), 0)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 295, direction: .forward, duration: 300), 299)
    }

    func testFormatMinutesAndSeconds() {
        XCTAssertEqual(HoldToSeekController.format(0), "0:00")
        XCTAssertEqual(HoldToSeekController.format(83.9), "1:23")
        XCTAssertEqual(HoldToSeekController.format(3725), "1:02:05")
    }
}
