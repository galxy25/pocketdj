import Foundation

// Pure rules for a Now Playing single (docs/design/now-playing-single.md). No app dependencies: the
// SetlistPlayer applies these outcomes; this file decides them, so the swiftc harness can run them.

/// What the set was doing when the single was started. Captured BEFORE anything is cancelled.
enum SetPlayState: Equatable {
    case playing
    case paused
    case held     // a restored or held set: it does not start by itself
}

/// The row the set was on, with its saved position. The first capture is kept across successive singles.
/// The row is identified by its uid, not its index: rows can be removed, moved or inserted during a single.
struct SingleCapture: Equatable {
    let rowUid: String
    let positionMs: Int
    let state: SetPlayState

    /// Two singles in a row: the set still returns to what it was doing before the FIRST single.
    static func keepingFirst(_ existing: SingleCapture?, _ new: SingleCapture) -> SingleCapture {
        existing ?? new
    }
}

/// How a single ended.
enum SingleExit: Equatable {
    case naturalEnd           // the single finished on its own
    case next                 // the listener pressed Next during the single
    case previous             // the listener pressed Previous during the single
    case failedBeforeSound    // a rip failure, an Apple Music never-start, a YouTube failure, or the single's own timeout
    case failedMidway        // the single failed after it had sounded: ends like a natural end
}

/// Where the set goes after the single.
enum SingleTarget: Equatable {
    case interruptedRow(positionMs: Int)   // the row the single interrupted, from its saved position
    case followingRow                      // the row after the interrupted one
    case wrapToFirstRow                    // after the last row, on repeat-all
    case finish                            // after the last row, without repeat-all: the set finishes
    case noRow                             // the interrupted row is no longer in the queue: nothing is resumed (logged)
}

struct SingleOutcome: Equatable {
    let target: SingleTarget
    let state: SetPlayState
}

enum SingleRules {
    /// The outcome of a single's exit.
    /// Resolved at exit time, never stored: the caller looks the uid up in the queue then.
    /// - `rowStillInQueue`: the captured row's uid is still in the queue.
    /// - `hasNextRow`: the row after the interrupted one exists (only meaningful when the row is still there).
    /// - `repeatAll`: the set wraps to the first row after its last row.
    static func outcome(for exit: SingleExit, captured: SingleCapture, rowStillInQueue: Bool,
                        hasNextRow: Bool, repeatAll: Bool) -> SingleOutcome {
        let after: SingleTarget = hasNextRow ? .followingRow : (repeatAll ? .wrapToFirstRow : .finish)
        // The interrupted row is gone: the set cannot return to it. Next and a natural end over a playing set still
        // move on; anything that would return to the row becomes `.noRow` (the caller logs it and stops the set).
        if !rowStillInQueue {
            let movesOn = exit == .next || ((exit == .naturalEnd || exit == .failedMidway) && captured.state == .playing)
            return movesOn ? SingleOutcome(target: after, state: .playing)
                           : SingleOutcome(target: .noRow, state: captured.state)
        }
        switch exit {
        case .naturalEnd, .failedMidway:
            // Over a playing set: move on to the next row, playing. Over a paused or held set: come back
            // to the interrupted row, in the same state, and do not start by itself.
            if captured.state == .playing { return SingleOutcome(target: after, state: .playing) }
            return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: captured.state)
        case .next:
            // Next is the listener asking for music: the row after the interrupted one, playing.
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
