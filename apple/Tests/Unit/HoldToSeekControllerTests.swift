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
        XCTAssertTrue(hold.consumeActivation(), "a tap released before the threshold is a normal skip")
    }

    func testReleaseJustBeforeThresholdIsStillASkip() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 2.99)
        XCTAssertEqual(hold.phase, .pressed, "2.99 s is not yet a hold")
        clock.t = 2.99
        hold.release()
        XCTAssertTrue(hold.consumeActivation())
    }

    func testHoldPastThresholdStartsSeekingAndDoesNotSkip() {
        let hold = make(.forward)
        hold.press()
        let started = tick(hold, at: 3.1)
        XCTAssertTrue(started.started, "holding 3.1 s starts seeking")
        XCTAssertEqual(hold.phase, .seeking)
        clock.t = 3.1
        hold.release()
        XCTAssertFalse(hold.isEngaged, "release stops seeking")
        XCTAssertFalse(hold.consumeActivation(), "releasing after seeking started must not skip")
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
        // recognise the hold so the Button action does not skip.
        let hold = make(.forward)
        hold.press()
        clock.t = 3.4
        hold.release()
        XCTAssertFalse(hold.consumeActivation())
    }

    func testActivationAfterTheHoldWindowIsAnOrdinarySkip() {
        // The hold's own lift is recognised, then the outcome expires. A later VoiceOver, keyboard
        // or Switch Control activation must skip: no stale flag may eat it.
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 4)
        clock.t = 4
        hold.release()
        XCTAssertFalse(hold.consumeActivation(), "the lift's activation does not skip")
        clock.t = 20
        XCTAssertTrue(hold.consumeActivation(), "a later activation skips")
    }

    func testActivationWithoutAnyPressAlwaysSkips() {
        let hold = make(.backward)
        XCTAssertTrue(hold.consumeActivation(), "keyboard / Switch Control activation, no pointer")
        XCTAssertTrue(hold.consumeActivation(), "and again: nothing is latched")
    }

    func testStaleHoldOutcomeDoesNotEatAnActivationWithoutALift() {
        // A hold that ends by drag-off (release, no Button action) must not leave a latched outcome.
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 4)
        clock.t = 4
        hold.release()
        clock.t = 30
        XCTAssertTrue(hold.consumeActivation())
    }

    func testHoldRecognizedByGestureStartsOnNextTick() {
        let hold = make(.forward)
        clock.t = 3.0
        hold.holdRecognized()
        XCTAssertEqual(hold.phase, .pressed)
        XCTAssertTrue(tick(hold, at: 3.0).started, "the gesture already counted the threshold")
    }

    func testHoldRecognizedIsIgnoredWhileAlreadyEngaged() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0)
        XCTAssertEqual(hold.phase, .seeking)
        clock.t = 4
        hold.holdRecognized()
        XCTAssertEqual(hold.phase, .seeking, "a repeated gesture callback must not restart the hold")
    }

    // MARK: - Stepping

    func testNoSeekBetweenStepsAndNoStepBeforeFirstInterval() {
        let hold = make(.forward)
        hold.press()
        let start = tick(hold, at: 3.0, position: 100)
        XCTAssertNil(start.seekTo, "starting seeks does not step yet")
        XCTAssertEqual(hold.target, 100, "target starts at the playhead")
        let between = tick(hold, at: 3.1, position: 100)
        XCTAssertNil(between.seekTo, "no step before the 0.25 s grid")
    }

    func testStepsTwoSecondsEveryQuarterSecondForTheFirstTwoSeconds() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 100)
        // Seven steps at 0.25 … 1.75 s of seeking, each +2 s.
        for k in 1...7 {
            let r = tick(hold, at: 3.0 + Double(k) * 0.25, position: 100)
            XCTAssertEqual(r.seekTo, 100 + 2 * Double(k), "step \(k) is +2 s")
        }
        XCTAssertEqual(hold.target, 114)
    }

    func testStepsFiveSecondsAfterTheFastPhase() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 100)
        for k in 1...7 { _ = tick(hold, at: 3.0 + Double(k) * 0.25, position: 100) }
        // The 2.0 s mark is the first step outside the fast phase: +5 s.
        XCTAssertEqual(tick(hold, at: 5.0, position: 100).seekTo, 119)
        XCTAssertEqual(tick(hold, at: 5.25, position: 100).seekTo, 124)
    }

    func testRewindStepsBackwardAndNeverSkips() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 60)
        XCTAssertEqual(tick(hold, at: 3.25, position: 60).seekTo, 58, "rewind is -2 s per step")
    }

    // MARK: - Clamping and re-seek

    func testRewindPastZeroHoldsAtZeroAndDoesNotSkip() {
        let hold = make(.backward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 5)
        var seeks: [Double] = []
        for k in 1...40 {
            if let s = tick(hold, at: 3.0 + Double(k) * 0.25, position: 5).seekTo { seeks.append(s) }
        }
        XCTAssertEqual(hold.target, 0)
        XCTAssertEqual(seeks.last, 0)
        XCTAssertEqual(seeks.filter { $0 == 0 }.count, 1, "the clamped 0 is sent once, never re-sought")
        clock.t = 20
        hold.release()
        XCTAssertFalse(hold.consumeActivation(), "rewinding past 0 never goes to the previous song")
    }

    func testForwardClampsToDurationMinusOneSecond() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 8, duration: 10)
        for k in 1...10 { _ = tick(hold, at: 3.0 + Double(k) * 0.25, position: 8, duration: 10) }
        XCTAssertEqual(hold.target, 9, "clamped to duration - 1")
    }

    func testUnknownDurationCeilsAtLastKnownPositionPlusThirty() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0, duration: nil)
        for k in 1...40 { _ = tick(hold, at: 3.0 + Double(k) * 0.25, position: 0, duration: nil) }
        XCTAssertEqual(hold.target, 30, "no forward seek past the position at start + 30 s")
    }

    func testUnchangedTargetIsNotReSought() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0, duration: 4)
        _ = tick(hold, at: 3.25, position: 0, duration: 4)     // 2 → clamp 2 (duration - 1 is 3)
        var seeks = 0
        for k in 3...20 {
            if tick(hold, at: 3.0 + Double(k) * 0.25, position: 0, duration: 4).seekTo != nil { seeks += 1 }
        }
        XCTAssertEqual(seeks, 1, "stuck at the clamp: a single seek to 3 and then none")
    }

    func testClampHelper() {
        XCTAssertEqual(HoldToSeekController.clamp(-4, duration: 100), 0)
        XCTAssertEqual(HoldToSeekController.clamp(120, duration: 100), 99)
        XCTAssertEqual(HoldToSeekController.clamp(50, duration: 100), 50)
        XCTAssertEqual(HoldToSeekController.clamp(50, duration: nil), 50)
        XCTAssertEqual(HoldToSeekController.clamp(50, duration: nil, unknownCeiling: 40), 40)
    }

    // MARK: - Cancel, release and accessibility

    func testReleaseStopsSteppingImmediately() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0)
        clock.t = 3.5
        hold.release()
        XCTAssertNil(tick(hold, at: 10, position: 0).seekTo, "no steps after release")
        XCTAssertEqual(hold.phase, .released(hold: true, at: 3.5))
    }

    func testCancelDuringSeekSeeksNothingFurther() {
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0)
        clock.t = 3.5
        hold.cancel()
        XCTAssertFalse(hold.isEngaged)
        XCTAssertNil(tick(hold, at: 6, position: 0).seekTo, "a song change stops the hold dead")
    }

    func testLiftAfterCancelDoesNotSkipTheNextSong() {
        // Song changes mid-hold; the finger lifts a few seconds later. That lift's Button action must
        // not skip, and the lift refreshes the window so it is recognised.
        let hold = make(.forward)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0)
        clock.t = 3.2
        hold.cancel()
        clock.t = 9
        hold.release()
        XCTAssertFalse(hold.consumeActivation(), "the lift after a cancelled hold does not skip")
    }

    func testCancelWhenIdleIsHarmless() {
        let hold = make(.forward)
        hold.cancel()
        XCTAssertEqual(hold.phase, .idle)
        XCTAssertTrue(hold.consumeActivation())
    }

    func testLastSeekEndRecordsTheHoldEnd() {
        let hold = make(.forward)
        XCTAssertNil(hold.lastSeekEnd)
        hold.press()
        _ = tick(hold, at: 3.0, position: 0)
        clock.t = 5
        hold.release()
        XCTAssertEqual(hold.lastSeekEnd, 5, "the indicator lingers from this moment")
    }

    func testAccessibilityFifteenSecondJumpsAreClamped() {
        XCTAssertEqual(HoldToSeekController.accessibilitySeekSeconds, 15)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 100, direction: .forward, duration: 300), 115)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 100, direction: .backward, duration: 300), 85)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 5, direction: .backward, duration: 300), 0)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 295, direction: .forward, duration: 300), 299)
        XCTAssertEqual(HoldToSeekController.accessibilityTarget(from: 10, direction: .forward, duration: nil), 25)
    }

    func testFormatMinutesAndSeconds() {
        XCTAssertEqual(HoldToSeekController.format(0), "0:00")
        XCTAssertEqual(HoldToSeekController.format(83.9), "1:23")
        XCTAssertEqual(HoldToSeekController.format(3725), "1:02:05")
    }
}
