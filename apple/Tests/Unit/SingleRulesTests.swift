import XCTest
@testable import PocketDJ

/// The pure rules of a Now Playing single (SingleRules.swift): the outcome of each exit over each set state.
final class SingleRulesTests: XCTestCase {
    private let playing = SingleCapture(rowIndex: 3, positionMs: 41_000, state: .playing)
    private let paused = SingleCapture(rowIndex: 3, positionMs: 41_000, state: .paused)
    private let held = SingleCapture(rowIndex: 3, positionMs: 41_000, state: .held)

    func testNaturalEndOverAPlayingSetAdvancesPlaying() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .followingRow, state: .playing))
    }

    func testNaturalEndOverAPausedSetReturnsPausedOnItsRow() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: paused, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .paused))
    }

    func testNaturalEndOverAHeldSetReturnsHeldOnItsRow() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: held, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .held))
    }

    func testNaturalEndOnTheLastRowFinishesOrWrapsOnRepeatAll() {
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, hasNextRow: false, repeatAll: false).target, .finish)
        XCTAssertEqual(SingleRules.outcome(for: .naturalEnd, captured: playing, hasNextRow: false, repeatAll: true).target, .wrapToFirstRow)
    }

    func testNextOverAPausedSetPlaysTheFollowingRow() {
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: paused, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .followingRow, state: .playing))
    }

    func testNextOnTheLastRowFinishesWithoutRefusal() {
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: playing, hasNextRow: false, repeatAll: false).target, .finish)
        XCTAssertEqual(SingleRules.outcome(for: .next, captured: held, hasNextRow: false, repeatAll: true),
                       SingleOutcome(target: .wrapToFirstRow, state: .playing))
    }

    func testPreviousOverAPausedSetPlaysTheInterruptedRowFromItsPosition() {
        XCTAssertEqual(SingleRules.outcome(for: .previous, captured: paused, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
    }

    func testFailedBeforeSoundKeepsTheCapturedState() {
        XCTAssertEqual(SingleRules.outcome(for: .failedBeforeSound, captured: playing, hasNextRow: true, repeatAll: false),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
        XCTAssertEqual(SingleRules.outcome(for: .failedBeforeSound, captured: paused, hasNextRow: true, repeatAll: false).state, .paused)
    }

    func testFailedMidwayEndsLikeANaturalEnd() {
        for capture in [playing, paused, held] {
            XCTAssertEqual(SingleRules.outcome(for: .failedMidway, captured: capture, hasNextRow: true, repeatAll: false),
                           SingleRules.outcome(for: .naturalEnd, captured: capture, hasNextRow: true, repeatAll: false))
        }
    }

    func testFailureIsClassifiedByWhetherSoundStarted() {
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: false), .failedBeforeSound)
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: true), .failedMidway)
    }

    func testASecondSingleKeepsTheFirstCapture() {
        let second = SingleCapture(rowIndex: 3, positionMs: 0, state: .playing)
        XCTAssertEqual(SingleCapture.keepingFirst(paused, second), paused)
        XCTAssertEqual(SingleCapture.keepingFirst(nil, playing), playing)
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
