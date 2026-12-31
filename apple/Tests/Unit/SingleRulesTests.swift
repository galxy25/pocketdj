import XCTest
@testable import PocketDJ

/// The pure rules of a Now Playing single (SingleRules.swift): the outcome of each exit over each set state.
final class SingleRulesTests: XCTestCase {
    private let playing = SingleCapture(rowUid: "u3", positionMs: 41_000, state: .playing)
    private let paused = SingleCapture(rowUid: "u3", positionMs: 41_000, state: .paused)
    private let held = SingleCapture(rowUid: "u3", positionMs: 41_000, state: .held)

    func testNaturalEndOverAPlayingSetAdvancesPlaying() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .followingRow, state: .playing))
    }

    func testNaturalEndOverAPausedSetReturnsPausedOnItsRow() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: paused, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .paused))
    }

    func testNaturalEndOverAHeldSetReturnsHeldOnItsRow() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: held, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .held))
    }

    func testNaturalEndOnTheLastRowFinishesOrWrapsOnRepeatAll() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, rowStillInQueue: true, hasNextRow: false, repeatAll: false).target, .finish)
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, rowStillInQueue: true, hasNextRow: false, repeatAll: true).target, .wrapToFirstRow)
    }

    func testNextOverAPausedSetPlaysTheFollowingRow() {
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: paused, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .followingRow, state: .playing))
    }

    func testNextOnTheLastRowFinishesWithoutRefusal() {
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: playing, rowStillInQueue: true, hasNextRow: false, repeatAll: false).target, .finish)
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: held, rowStillInQueue: true, hasNextRow: false, repeatAll: true),
                       SingleOutcome(target: .wrapToFirstRow, state: .playing))
    }

    func testPreviousOverAPausedSetPlaysTheInterruptedRowFromItsPosition() {
        XCTAssertEqual(SingleRules.outcome(for: .previous, captured: paused, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
    }

    func testFailedBeforeSoundKeepsTheCapturedState() {
        XCTAssertEqual(SingleRules.outcome(for: .failedBeforeSound, captured: playing, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
        XCTAssertEqual(SingleRules.outcome(for: .failedBeforeSound, captured: paused, rowStillInQueue: true, hasNextRow: true, repeatAll: false).state, .paused)
    }

    func testFailedMidwayEndsLikeANaturalEnd() {
        for capture in [playing, paused, held] {
            XCTAssertEqual(SingleRules.outcome(for: .failedMidway, captured: capture, rowStillInQueue: true, hasNextRow: true, repeatAll: false),
                           SingleRules.outcome(for: .naturalEnd, captured: capture, rowStillInQueue: true, hasNextRow: true, repeatAll: false))
        }
    }

    func testFailureIsClassifiedByWhetherSoundStarted() {
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: false), .failedBeforeSound)
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: true), .failedMidway)
    }

    func testASecondSingleKeepsTheFirstCapture() {
        let second = SingleCapture(rowUid: "u3", positionMs: 0, state: .playing)
        XCTAssertEqual(SingleCapture.keepingFirst(paused, second), paused)
        XCTAssertEqual(SingleCapture.keepingFirst(nil, playing), playing)
    }

    func testAGoneRowIsNeverResumed() {
        XCTAssertEqual(SingleRules.outcome(for: .previous, captured: paused, rowStillInQueue: false, hasNextRow: true, repeatAll: false).target, .noRow)
        XCTAssertEqual(SingleRules.outcome(for: .failedBeforeSound, captured: playing, rowStillInQueue: false, hasNextRow: true, repeatAll: false).target, .noRow)
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: paused, rowStillInQueue: false, hasNextRow: true, repeatAll: false).target, .noRow)
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, rowStillInQueue: false, hasNextRow: true, repeatAll: false).target, .followingRow)
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: held, rowStillInQueue: false, hasNextRow: false, repeatAll: true).target, .wrapToFirstRow)
    }

    func testOnlyTheNewestTokenIsCurrent() {
        var token = SingleToken()
        let first = token.advance()
        XCTAssertTrue(token.accepts(first))
        let second = token.advance()
        XCTAssertFalse(token.accepts(first), "an older single's callbacks are ignored")
        XCTAssertTrue(token.accepts(second))
    }
}
