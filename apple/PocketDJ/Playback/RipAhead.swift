import Foundation

/// RIP AHEAD, in time (Levi, 2026-12-31: "if dj or mix mode is on it should take into account rip
/// ahead", "choose a longer song to play before shorter songs").
///
/// A capture takes as long as the song, one per Mac. Asking for the very next song is therefore
/// useless: it starts before its rip can land. This works out, for a queue and the time left in
/// the current song, which upcoming songs CAN be ripped before they start. Only the live queue is
/// ever looked at; a playlist is never ripped in advance.
///
/// Pure. Times are milliseconds from now.
enum RipAhead {
    /// Captures that run at once (the iMac + the Air).
    static let lanes = 2
    /// Per capture, on top of the song: Music starting, the trim, the upload.
    static let captureOverheadMs = 15_000
    /// From "uploaded" to "on this device and ready to blend".
    static let landingMarginMs = 40_000
    static let unknownLengthMs = 210_000
    /// Rips outstanding at once (running + waiting), so a skip never leaves a long tail of them.
    static let maxOutstanding = 6
    /// A "long song first" pick is never longer than this while a shorter one exists.
    static let longestStallMs = 480_000

    enum Readiness: Equatable, Sendable {
        /// Has its own audio (on the device or ripped): it can blend.
        case ready
        /// Its rip was asked for and hasn't landed; `elapsedMs` of it is already captured.
        case requested(elapsedMs: Int)
        /// Apple Music only, and the server can rip it.
        case rippable
        /// Plays, but will never blend (another source, a failed rip).
        case never
    }

    struct Row: Equatable, Sendable {
        var id: String
        var lengthMs: Int?
        var readiness: Readiness
    }

    /// The capture lanes: when each is next free.
    struct Lanes: Equatable, Sendable {
        private(set) var free: [Int]
        init(_ n: Int = RipAhead.lanes) { free = Array(repeating: 0, count: max(1, n)) }

        /// When a capture of `lengthMs` would be usable if it were the next one queued.
        func usableAt(_ lengthMs: Int?, elapsedMs: Int = 0) -> Int {
            free.min()! + Self.cost(lengthMs, elapsedMs) + RipAhead.landingMarginMs
        }

        /// Queue it; returns when it is usable.
        @discardableResult
        mutating func take(_ lengthMs: Int?, elapsedMs: Int = 0) -> Int {
            let i = free.indices.min { free[$0] < free[$1] }!
            free[i] += Self.cost(lengthMs, elapsedMs)
            return free[i] + RipAhead.landingMarginMs
        }

        private static func cost(_ lengthMs: Int?, _ elapsedMs: Int) -> Int {
            max(0, RipAhead.length(lengthMs) - max(0, elapsedMs)) + RipAhead.captureOverheadMs
        }
    }

    static func length(_ ms: Int?) -> Int { (ms ?? 0) > 0 ? ms! : unknownLengthMs }

    /// The songs to ask for now, in order: each Apple-Music-only row of `rows` (play order) whose
    /// rip lands before the row starts, given the rips already asked for. A row that can't make it
    /// is passed over, so its Mac time goes to one that can.
    static func picks(remainingMs: Int, rows: [Row], lanes n: Int = lanes) -> [String] {
        var lanes = Lanes(n)
        var outstanding = 0
        for r in rows {
            if case .requested(let e) = r.readiness { lanes.take(r.lengthMs, elapsedMs: e); outstanding += 1 }
        }
        var startsAt = max(0, remainingMs)
        var out: [String] = []
        for r in rows {
            if outstanding >= maxOutstanding { break }
            if r.readiness == .rippable, lanes.usableAt(r.lengthMs) <= startsAt {
                lanes.take(r.lengthMs)
                out.append(r.id)
                outstanding += 1
            }
            startsAt += length(r.lengthMs)
        }
        return out
    }
}
