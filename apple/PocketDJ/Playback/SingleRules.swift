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
struct SingleCapture: Equatable {
    let rowIndex: Int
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
}

struct SingleOutcome: Equatable {
    let target: SingleTarget
    let state: SetPlayState
}

enum SingleRules {
    /// The outcome of a single's exit.
    /// - `hasNextRow`: the interrupted row has a row after it in the set.
    /// - `repeatAll`: the set wraps to the first row after its last row.
    static func outcome(for exit: SingleExit, captured: SingleCapture,
                        hasNextRow: Bool, repeatAll: Bool) -> SingleOutcome {
        let after: SingleTarget = hasNextRow ? .followingRow : (repeatAll ? .wrapToFirstRow : .finish)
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
