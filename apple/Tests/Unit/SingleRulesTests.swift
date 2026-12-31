import XCTest
@testable import PocketDJ

/// The pure rules of a Now Playing single (SingleRules.swift): where the set continues, and the outcome of each exit.
final class SingleRulesTests: XCTestCase {
    private let other = UUID()
    private let u3 = UUID()
    private let third = UUID()
    private let fourth = UUID()
    private lazy var uids = [other, u3, third, fourth]
    private lazy var playing = SingleCapture(rowUid: u3, followingUids: [third, fourth], positionMs: 41_000, state: .playing)
    private lazy var paused = SingleCapture(rowUid: u3, followingUids: [third, fourth], positionMs: 41_000, state: .paused)
    private lazy var held = SingleCapture(rowUid: u3, followingUids: [third, fourth], positionMs: 41_000, state: .held)

    private func out(_ exit: SingleExit, _ c: SingleCapture, _ l: SingleLocation,
                     repeatAll: Bool = false, repeatOne: Bool = false) -> SingleOutcome {
        SingleRules.outcome(for: exit, captured: c, located: l, repeatAll: repeatAll, repeatOne: repeatOne)
    }

    func testNaturalEndOverAPlayingSetAdvances() {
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

    func testNextOverAPausedSetPlaysTheFollowingRow() {
        XCTAssertEqual(out(.next, paused, SingleRules.locate(paused, in: uids)),
                       SingleOutcome(target: .followingRow, state: .playing))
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
        let located = SingleRules.locate(playing, in: [UUID(), other, u3, third, fourth])
        XCTAssertTrue(located.rowStillInQueue)
        XCTAssertEqual(located.continueFrom, third)
    }

    func testAReorderIsFoundByUid() {
        XCTAssertTrue(SingleRules.locate(playing, in: [third, u3, other]).rowStillInQueue)
    }

    func testTheSameSongTwiceIsToldApartByUid() {
        XCTAssertTrue(SingleRules.locate(playing, in: [UUID(), u3]).rowStillInQueue)
    }

    func testARemovedRowContinuesFromTheFirstFollowingRowStillThere() {
        let located = SingleRules.locate(playing, in: [other, fourth])
        XCTAssertFalse(located.rowStillInQueue)
        XCTAssertEqual(located.continueFrom, fourth)
        XCTAssertEqual(out(.naturalEnd, playing, located).target, .followingRow)
    }

    func testARemovedRowIsNeverAStop() {
        let located = SingleRules.locate(playing, in: [other])
        XCTAssertFalse(located.rowStillInQueue)
        XCTAssertNil(located.continueFrom)
        XCTAssertEqual(out(.naturalEnd, playing, located), SingleOutcome(target: .finish, state: .playing))
        XCTAssertEqual(out(.naturalEnd, playing, located, repeatAll: true).target, .wrapToFirstRow)
        XCTAssertEqual(out(.previous, paused, located).state, .playing)
    }

    func testAGoneRowMovesOnInsteadOfResuming() {
        let located = SingleRules.locate(playing, in: [other, third, fourth])
        XCTAssertEqual(out(.previous, paused, located), SingleOutcome(target: .followingRow, state: .playing))
        XCTAssertEqual(out(.failedBeforeSound, playing, located), SingleOutcome(target: .followingRow, state: .playing))
        XCTAssertEqual(out(.naturalEnd, paused, located), SingleOutcome(target: .followingRow, state: .paused))
    }

    func testARemovedRowAndTheOneBeforeItContinueAtTheNextSurvivor() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let onB = SingleCapture(rowUid: b, followingUids: [c, d], positionMs: 0, state: .playing)
        XCTAssertEqual(SingleRules.locate(onB, in: [c, d]).continueFrom, c)
        XCTAssertEqual(SingleRules.locate(onB, in: [a, d, c]).continueFrom, c, "removed and reordered")
        XCTAssertEqual(SingleRules.locate(onB, in: [a, d]).continueFrom, d, "the row and the next one removed")
        XCTAssertNil(SingleRules.locate(onB, in: [a]).continueFrom, "the last rows removed: nothing to continue from")
        XCTAssertEqual(out(.naturalEnd, onB, SingleRules.locate(onB, in: [a]), repeatAll: true).target, .wrapToFirstRow)
    }

    func testASecondSingleKeepsTheFirstCapture() {
        XCTAssertEqual(SingleCapture.keepingFirst(paused, playing), paused)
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

    // MARK: - Held landing (a speaker or host in a shared session)

    private func outHeld(_ exit: SingleExit, _ c: SingleCapture, _ l: SingleLocation,
                         paused: Bool = false, repeatOne: Bool = false) -> SingleOutcome {
        SingleRules.outcome(for: exit, captured: c, located: l, repeatAll: false, repeatOne: repeatOne,
                            returnsHeld: true, sessionPaused: paused)
    }

    func testHeldLandingReturnsToTheInterruptedRowForEveryExitAndNeverPlaysTheNextRow() {
        let here = SingleRules.locate(playing, in: uids)
        for exit in [SingleExit.naturalEnd, .failedMidway, .failedBeforeSound, .next, .previous] {
            XCTAssertEqual(outHeld(exit, playing, here),
                           SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .held), "\(exit)")
        }
    }

    func testHeldLandingOnAPausedSessionLandsPaused() {
        let here = SingleRules.locate(playing, in: uids)
        for exit in [SingleExit.naturalEnd, .failedMidway, .failedBeforeSound, .next, .previous] {
            XCTAssertEqual(outHeld(exit, playing, here, paused: true),
                           SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .paused), "\(exit)")
        }
    }

    func testHeldLandingIgnoresRepeatOne() {
        let here = SingleRules.locate(playing, in: uids)
        XCTAssertEqual(outHeld(.naturalEnd, playing, here, repeatOne: true).state, .held)
        XCTAssertEqual(outHeld(.naturalEnd, playing, here, repeatOne: true).target, .interruptedRow(positionMs: 41_000))
    }

    func testHeldLandingHoldsOnTheContinueFromRowWhenTheInterruptedRowIsGone() {
        let gone = SingleRules.locate(playing, in: [other, fourth])
        XCTAssertFalse(gone.rowStillInQueue)
        XCTAssertEqual(outHeld(.naturalEnd, playing, gone), SingleOutcome(target: .followingRow, state: .held))
        XCTAssertEqual(outHeld(.next, playing, gone), SingleOutcome(target: .followingRow, state: .held))
        XCTAssertEqual(outHeld(.naturalEnd, playing, gone, paused: true), SingleOutcome(target: .followingRow, state: .paused))
    }

    func testDefaultReturnsHeldFalseLeavesTheExistingOutcomesUnchanged() {
        let here = SingleRules.locate(playing, in: uids)
        let explicit = SingleRules.outcome(for: .next, captured: playing, located: here, repeatAll: false,
                                           repeatOne: false, returnsHeld: false, sessionPaused: true)
        XCTAssertEqual(explicit, out(.next, playing, here))
        XCTAssertEqual(explicit, SingleOutcome(target: .followingRow, state: .playing))
        XCTAssertEqual(out(.previous, playing, here), SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .playing))
        XCTAssertEqual(out(.naturalEnd, paused, here), SingleOutcome(target: .interruptedRow(positionMs: 41_000), state: .paused))
    }
}
