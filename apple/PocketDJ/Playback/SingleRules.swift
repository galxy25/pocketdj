import Foundation

// Pure rules for a Now Playing single (docs/design/now-playing-single.md). No app dependencies: the
// SetlistPlayer applies these outcomes; this file decides them, so the swiftc harness can run them.

/// What the set was doing when the single was started. Captured BEFORE anything is cancelled.
enum SetPlayState: Equatable {
    case playing
    case paused
    case held     // a restored or held set: it does not start by itself
}

/// The row the set was on, with its saved position. The row is identified by its uid, because rows can be
/// removed, moved or inserted during a single. `rowPlace` is the index it had when the single started: a
/// removed row's place is where the set continues from.
/// The first capture is kept across successive singles.
struct SingleCapture: Equatable {
    let rowUid: UUID
    let rowPlace: Int
    let positionMs: Int
    let state: SetPlayState

    /// Two singles in a row: the set still returns to what it was doing before the FIRST single.
    static func keepingFirst(_ existing: SingleCapture?, _ new: SingleCapture) -> SingleCapture {
        existing ?? new
    }
}

/// Where the captured row is now, resolved at exit time (never stored).
struct SingleLocation: Equatable {
    /// The captured row's uid is still in the queue.
    let rowStillInQueue: Bool
    /// The row after the interrupted one exists. When the row is gone, this means: a row exists at its old place.
    let hasNextRow: Bool
}

/// How a single ended.
enum SingleExit: Equatable {
    case naturalEnd           // the single finished on its own
    case next                 // the listener pressed Next during the single
    case previous             // the listener pressed Previous during the single
    case failedBeforeSound    // a rip failure, an Apple Music never-start, a YouTube failure, or the single's own timeout
    case failedMidway         // the single failed after it had sounded: ends like a natural end
}

/// Where the set goes after the single.
enum SingleTarget: Equatable {
    /// The row after the interrupted one. If the interrupted row was removed, the row now at its old place.
    case followingRow
    case interruptedRow(positionMs: Int)   // the interrupted row (or the repeated row, on repeat-one) from its saved position
    case wrapToFirstRow                    // after the last row, on repeat-all
    case finish                            // after the last row, without repeat-all: the set finishes
    case noRow                             // nothing to resume (a state that never returns to a gone row): logged, set stopped
}

struct SingleOutcome: Equatable {
    let target: SingleTarget
    let state: SetPlayState
}

enum SingleRules {
    /// Finds the captured row by uid. Repeated songs are distinguished by uid, not by song id.
    static func locate(_ captured: SingleCapture, in uids: [UUID]) -> SingleLocation {
        if let i = uids.firstIndex(of: captured.rowUid) {
            return SingleLocation(rowStillInQueue: true, hasNextRow: i + 1 < uids.count)
        }
        // Gone: the set continues from the row now at the old place (or finishes if there is none).
        return SingleLocation(rowStillInQueue: false, hasNextRow: captured.rowPlace < uids.count)
    }

    /// The outcome of a single's exit.
    /// - `repeatAll`: the set wraps to the first row after its last row.
    /// - `repeatOne`: a natural end over a playing set replays the repeated row from its saved position.
    ///   Next still advances. A row's remaining repeat count does not apply to a single: its count is not spent.
    static func outcome(for exit: SingleExit, captured: SingleCapture, located: SingleLocation,
                        repeatAll: Bool, repeatOne: Bool) -> SingleOutcome {
        let after: SingleTarget = located.hasNextRow ? .followingRow : (repeatAll ? .wrapToFirstRow : .finish)
        // The interrupted row is gone: it cannot be returned to. Next and a natural end over a playing set move on;
        // everything that would return to the row becomes `.noRow`.
        if !located.rowStillInQueue {
            let movesOn = exit == .next || ((exit == .naturalEnd || exit == .failedMidway) && captured.state == .playing)
            return movesOn ? SingleOutcome(target: after, state: .playing)
                           : SingleOutcome(target: .noRow, state: captured.state)
        }
        switch exit {
        case .naturalEnd, .failedMidway:
            // Over a playing set: repeat-one replays the row; otherwise move on to the next row, playing.
            // Over a paused or held set: come back to the interrupted row, in the same state, and do not start by itself.
            if captured.state == .playing {
                if repeatOne { return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: .playing) }
                return SingleOutcome(target: after, state: .playing)
            }
            return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: captured.state)
        case .next:
            // Next is the listener asking for music: the row after the interrupted one, playing (repeat-one included).
            return SingleOutcome(target: after, state: .playing)
        case .previous:
            // Previous ends the single and plays the interrupted row from its saved position, playing.
            return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: .playing)
        case .failedBeforeSound:
            // Nothing sounded: the captured row comes back at its position in the captured state.
            return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: captured.state)
        }
    }

    /// A failure after the single sounded is a midway failure; before it, a failure before sound.
    static func exit(forFailureAfterSound soundStarted: Bool) -> SingleExit {
        soundStarted ? .failedMidway : .failedBeforeSound
    }
}

/// Stale-callback guard: an end, failure or backend callback is only acted on when its token is current.
struct SingleToken: Equatable {
    private(set) var current: Int = 0

    /// A new single (or a clear) makes every earlier token stale. Returns the new current token.
    @discardableResult
    mutating func advance() -> Int {
        current &+= 1
        return current
    }

    func accepts(_ token: Int) -> Bool { token == current }
}
