import XCTest
@testable import PocketDJ

/// The pure rules of a Now Playing single (SingleRules.swift): where the row is, and the outcome of each exit.
final class SingleRulesTests: XCTestCase {
    private let u3 = UUID()
    private let other = UUID()
    private let third = UUID()
    private lazy var uids = [other, u3, third]
    private lazy var playing = SingleCapture(rowUid: u3, rowPlace: 1, positionMs: 41_000, state: .playing)
    private lazy var paused = SingleCapture(rowUid: u3, rowPlace: 1, positionMs: 41_000, state: .paused)
    private lazy var held = SingleCapture(rowUid: u3, rowPlace: 1, positionMs: 41_000, state: .held)

    private func out(_ exit: SingleExit, _ c: SingleCapture, _ l: SingleLocation,
                     repeatAll: Bool = false, repeatOne: Bool = false) -> SingleOutcome {
        SingleRules.outcome(for: exit, captured: c, located: l, repeatAll: repeatAll, repeatOne: repeatOne)
    }

    func testNaturalEndOverAPlayingSetAdvancesPlaying() {
        XCTAssertEqual(out(.naturalEnd, playing, SingleRules.locate(playing, in: uids)),
                       SingleOutcome(target: .followingRow, state: .playing))
    }

    func testNaturalEndOverAPausedOrHeldSetReturnsInItsState() {
        let here = SingleRules.locate(playing, in: uids)
        XCTAssertEqual(out(.naturalEnd, paused, here), SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .paused))
        XCTAssertEqual(out(.naturalEnd, held, here), SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .held))
    }

    func testRepeatOneReplaysTheRowAtItsPositionOnANaturalEnd() {
        let here = SingleRules.locate(playing, in: uids)
        XCTAssertEqual(out(.naturalEnd, playing, here, repeatOne: true),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
        XCTAssertEqual(out(.naturalEnd, paused, here, repeatOne: true).state, .paused)
    }

    func testNextStillAdvancesOnRepeatOne() {
        XCTAssertEqual(out(.next, playing, SingleRules.locate(playing, in: uids), repeatOne: true).target, .followingRow)
    }

    func testNaturalEndOnTheLastRowFinishesOrWrapsOnRepeatAll() {
        let last = SingleRules.locate(playing, in: [other, u3])
        XCTAssertEqual(out(.naturalEnd, playing, last).target, .finish)
        XCTAssertEqual(out(.naturalEnd, playing, last, repeatAll: true).target, .wrapToFirstRow)
    }

    func testNextOverAPausedSetPlaysTheFollowingRowAndWrapsOnRepeatAll() {
        let here = SingleRules.locate(paused, in: uids)
        XCTAssertEqual(out(.next, paused, here), SingleOutcome(target: .followingRow, state: .playing))
        XCTAssertEqual(out(.next, held, SingleRules.locate(held, in: [other, u3]), repeatAll: true),
                       SingleOutcome(target: .wrapToFirstRow, state: .playing))
    }

    func testPreviousPlaysTheInterruptedRowFromItsPosition() {
        XCTAssertEqual(out(.previous, paused, SingleRules.locate(paused, in: uids)),
                       SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
    }

    func testFailedBeforeSoundKeepsTheCapturedState() {
        let here = SingleRules.locate(playing, in: uids)
        XCTAssertEqual(out(.failedBeforeSound, playing, here), SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
        XCTAssertEqual(out(.failedBeforeSound, paused, here).state, .paused)
    }

    func testFailedMidwayEndsLikeANaturalEnd() {
        for capture in [playing, paused, held] {
            let here = SingleRules.locate(capture, in: uids)
            XCTAssertEqual(out(.failedMidway, capture, here), out(.naturalEnd, capture, here))
        }
    }

    func testFailureIsClassifiedByWhetherSoundStarted() {
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: false), .failedBeforeSound)
        XCTAssertEqual(SingleRules.exit(forFailureAfterSound: true), .failedMidway)
    }

    func testARowRemovedBeforeItIsStillFoundByUid() {
        let located = SingleRules.locate(playing, in: [UUID()] + uids)
        XCTAssertTrue(located.rowStillInQueue)
        XCTAssertTrue(located.hasNextRow)
    }

    func testARowRemovedFromItsPlaceContinuesFromTheRowNowThere() {
        let located = SingleRules.locate(playing, in: [other, third, UUID()])
        XCTAssertFalse(located.rowStillInQueue)
        XCTAssertTrue(located.hasNextRow, "a row exists at its old place")
        XCTAssertEqual(out(.naturalEnd, playing, located).target, .followingRow)
    }

    func testARemovedLastRowFinishesTheSetWithoutRepeatAll() {
        let located = SingleRules.locate(SingleCapture(rowUid: u3, rowPlace: 2, positionMs: 0, state: .playing), in: [other, third])
        XCTAssertFalse(located.rowStillInQueue)
        XCTAssertFalse(located.hasNextRow)
        XCTAssertEqual(out(.naturalEnd, playing, located).target, .finish)
    }

    func testAGoneRowIsNeverResumed() {
        let gone = SingleRules.locate(playing, in: [other, third, UUID()])
        XCTAssertEqual(out(.previous, paused, gone).target, .noRow)
        XCTAssertEqual(out(.failedBeforeSound, playing, gone).target, .noRow)
        XCTAssertEqual(out(.naturalEnd, paused, gone).target, .noRow)
    }

    func testAReorderIsFoundByUid() {
        XCTAssertTrue(SingleRules.locate(playing, in: [third, u3, other]).rowStillInQueue)
    }

    func testTheSameSongTwiceIsToldApartByUid() {
        let dup = UUID()
        XCTAssertTrue(SingleRules.locate(playing, in: [dup, u3]).rowStillInQueue)
    }

    func testASecondSingleKeepsTheFirstCapture() {
        let second = SingleCapture(rowUid: u3, rowPlace: 1, positionMs: 0, state: .playing)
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
