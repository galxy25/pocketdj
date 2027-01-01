import Foundation

// Pure rules for a Now Playing single (docs/design/now-playing-single.md). No app dependencies: the
// SetlistPlayer applies these outcomes; this file decides them, so the swiftc harness can run them.

/// What the set was doing when the single was started. Captured BEFORE anything is cancelled.
enum SetPlayState: Equatable {
    case playing
    case paused
    case held     // a restored or held set: it does not start by itself
}

/// The row the set was on, with its saved position. Rows are identified by uid, because rows can be removed,
/// moved or inserted during a single. `followingUids` are the uids of the rows after it, in queue order, at the
/// moment of capture: if the row itself is removed, the set continues from the first of them still in the queue.
/// The first capture is kept across successive singles.
struct SingleCapture: Equatable {
    let rowUid: UUID
    let followingUids: [UUID]
    let positionMs: Int
    let state: SetPlayState
    /// The plays left on the row when the single started. The set returns to the row with this count: a single
    /// neither spends nor resets it.
    var playsRemaining: Int = 1

    /// Two singles in a row: the set still returns to what it was doing before the FIRST single.
    static func keepingFirst(_ existing: SingleCapture?, _ new: SingleCapture) -> SingleCapture {
        existing ?? new
    }
}

/// Where the captured row is now, resolved at exit time (never stored).
struct SingleLocation: Equatable {
    /// The captured row's uid is still in the queue.
    let rowStillInQueue: Bool
    /// The row the set continues from: the row after the captured row if it is still there; if the captured row
    /// is gone, the first of its following rows still in the queue. nil when no such row exists.
    let continueFrom: UUID?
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
    /// The row the set continues from (`SingleLocation.continueFrom`). Always a row that exists now.
    case followingRow
    case interruptedRow(positionMs: Int)   // the interrupted row (or the repeated row, on repeat-one) from its saved position
    case wrapToFirstRow                    // no row to continue from, on repeat-all
    case finish                            // no row to continue from, without repeat-all: the set finishes
}

struct SingleOutcome: Equatable {
    let target: SingleTarget
    let state: SetPlayState
}

enum SingleRules {
    /// Whether a collection row's song is the one on. A stream can report the edition's id (`<base>_clean`), so ids are
    /// compared by song. A clean-only row never claims a playing explicit cut: its tap must start the clean one.
    static func rowIsOn(rowId: String, nowPlayingId: String?, cleanOnly: Bool) -> Bool {
        guard let nowPlayingId, SongVariant.baseId(nowPlayingId) == SongVariant.baseId(rowId) else { return false }
        return !(cleanOnly && nowPlayingId == SongVariant.variantId(SongVariant.baseId(rowId), .explicit))
    }

    /// Finds the captured row by uid, and the row the set continues from. Repeated songs are told apart by uid.
    static func locate(_ captured: SingleCapture, in uids: [UUID]) -> SingleLocation {
        if let i = uids.firstIndex(of: captured.rowUid) {
            let next: UUID? = i + 1 < uids.count ? uids[i + 1] : nil
            return SingleLocation(rowStillInQueue: true, continueFrom: next)
        }
        // Gone: continue from the first row that followed it and is still in the queue.
        let present = Set(uids)
        let next = captured.followingUids.first(where: { present.contains($0) })
        return SingleLocation(rowStillInQueue: false, continueFrom: next)
    }

    /// The outcome of a single's exit.
    /// - `repeatAll`: with no row to continue from, the set wraps to the first row.
    /// - `repeatOne`: a natural end over a playing set replays the repeated row from its saved position.
    ///   Next still advances. A row's remaining repeat count does not apply to a single: its count is not spent.
    /// - `returnsHeld`: this device is a speaker or host in a shared session. Every exit (natural end, failure,
    ///   Next, Previous) lands held: nothing loads or sounds, and the session's reconcile sets the row, position and
    ///   play state. The interrupted row comes back at its position; if it is gone, the set holds on the continue-from row.
    /// - `sessionPaused`: the shared session is paused, so the held landing is `.paused` instead of `.held`.
    static func outcome(for exit: SingleExit, captured: SingleCapture, located: SingleLocation,
                        repeatAll: Bool, repeatOne: Bool,
                        returnsHeld: Bool = false, sessionPaused: Bool = false) -> SingleOutcome {
        func onward(_ state: SetPlayState) -> SingleOutcome {
            if located.continueFrom != nil { return SingleOutcome(target: .followingRow, state: state) }
            return SingleOutcome(target: repeatAll ? .wrapToFirstRow : .finish, state: state)
        }

        if returnsHeld {
            let landing: SetPlayState = sessionPaused ? .paused : .held
            if located.rowStillInQueue {
                return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: landing)
            }
            return onward(landing)
        }

        // The interrupted row is gone: it cannot be returned to, so the set continues from the row after it.
        // It plays, except that a paused or held set stays in its state when the single just ends.
        if !located.rowStillInQueue {
            let plays = exit == .next || exit == .previous || captured.state == .playing
            return onward(plays ? .playing : captured.state)
        }

        switch exit {
        case .naturalEnd, .failedMidway:
            // Over a playing set: repeat-one replays the row; otherwise move on, playing.
            // Over a paused or held set: come back to the interrupted row, in the same state, and do not start by itself.
            if captured.state == .playing {
                if repeatOne { return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: .playing) }
                return onward(.playing)
            }
            return SingleOutcome(target: .interruptedRow(positionMs: captured.positionMs), state: captured.state)
        case .next:
            // Next is the listener asking for music: the row after the interrupted one, playing (repeat-one included).
            return onward(.playing)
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

extension SingleRules {
    /// Is this now-playing change the single's own song? Then it is not a jump, and no adopt follows.
    static func isOwnSong(_ single: String?, nowPlaying: String?) -> Bool {
        guard let single, let nowPlaying else { return false }
        return single == nowPlaying
    }

    /// Did this load succeed? Only the token's own lane, started with no error from its own play, counts.
    static func loadSucceeded(tokenCurrent: Bool, laneStarted: Bool, errorMessage: String?) -> Bool {
        tokenCurrent && laneStarted && errorMessage == nil
    }

    /// Did the single sound inside its start window? A timeout before sound is a failure, even if the lane later sounds.
    static func soundedInTime(sounded: Bool, timedOut: Bool) -> Bool {
        sounded && !timedOut
    }
}

extension SingleRules {
    /// What to do with a SUPERSEDED play that already won its lane (the late single / late row that started audio after a newer
    /// play took over). `leave`: the newest play is this same recording on this lane, so the audio is the one the app expects.
    /// `stop`: the lane plays the stale song and nothing newer owns it. `stopAndRestart`: the stale audio replaced a DIFFERENT song
    /// the newest play had started on this lane, so after stopping it the newest play restarts once.
    enum StaleWinAction: Equatable { case leave, stop, stopAndRestart }

    /// Pure: decides from the lane's current song, the stale song, and the newest play's lane and song.
    static func staleWinAction(lane: PlaybackBackend, staleSongId: String, laneSongId: String?,
                               currentLane: PlaybackBackend?, currentSongId: String?) -> StaleWinAction {
        // The lane no longer plays the stale song: whatever is there is not the stale win's audio, so nothing is stopped.
        guard laneSongId == staleSongId else { return .leave }
        // Nothing newer is on this lane: the stale win is the audio, and it goes.
        guard currentLane == lane, let current = currentSongId else { return .stop }
        // The newest play is this same recording on this lane: leave it, it is the audio the app expects.
        if current == staleSongId { return .leave }
        // The newest play is another song on this lane: stop the stale audio and restart the newest play once.
        return .stopAndRestart
    }
}

/// The play the set is on, for counting. One play per start: a start counts and logs once, and a return to the same play
/// does not count again. A single is its own play; the row's play is set aside with its counted and logged state and comes
/// back when the single returns to that row. Plays the ledger does not know (Browse, Mix, other players) are not gated.
/// It lives here, not in its own file, so the Xcode project needs no regeneration.
@MainActor
final class PlayCountLedger {
    static let shared = PlayCountLedger()

    struct Play: Equatable {
        let rowUid: UUID?        // nil for a single's own play
        let songId: String       // the base id
        var counted = false
        var logged = false
    }

    /// The play now on (nil when none: then every play counts, as before).
    private(set) var current: Play?
    /// The row's play while a single plays over it.
    private var setAside: Play?

    /// A fresh start of a set row: a new play.
    func beginRowPlay(rowUid: UUID, songId: String) {
        setAside = nil
        current = Play(rowUid: rowUid, songId: SongVariant.baseId(songId))
    }

    /// The row moved in place (vinyl side advance, glide, scrub, DJ arrival, adopted member play). A different row or
    /// song is a new play; the same row on the same song is the play already on, with its counted state kept.
    /// `alreadyCounted`: the surface that started the audio (a manual member play) counted it before the set observed it,
    /// so the new play starts counted, and a later return does not count it again.
    func moveRowPlay(rowUid: UUID, songId: String, alreadyCounted: Bool = false) {
        let base = SongVariant.baseId(songId)
        if let row = current, row.rowUid == rowUid, row.songId == base { return }
        setAside = nil
        current = Play(rowUid: rowUid, songId: base, counted: alreadyCounted, logged: alreadyCounted)
    }

    /// A start that continues the same play (a single's return, a held row's ▶): the row's play comes back with its state.
    func resumeRowPlay(rowUid: UUID, songId: String) {
        if current?.rowUid == rowUid { return }
        if let kept = setAside, kept.rowUid == rowUid {
            current = kept
            setAside = nil
            return
        }
        beginRowPlay(rowUid: rowUid, songId: songId)
    }

    /// A single starts: the row's play is set aside (a single over a single keeps the first one), and the single is its own play.
    func beginSinglePlay(songId: String) {
        if let row = current, row.rowUid != nil { setAside = row }
        current = Play(rowUid: nil, songId: SongVariant.baseId(songId))
    }

    /// Another surface (Studio cues, a collection row, …) starts playback by itself: the set's play is no longer the one
    /// on, so the ledger forgets it and the foreign play counts as it did before.
    func foreignPlay() {
        current = nil
        setAside = nil
    }

    /// The set ends: no play is on any longer.
    func endSet() {
        current = nil
        setAside = nil
    }

    /// Should this play count now? Yes once per play, then no. A play the ledger does not know counts.
    func shouldCount(songId: String) -> Bool { claim(songId, \.counted) }

    /// Should this play be logged (dead-air, track-start log) now? Yes once per play, then no.
    func shouldLog(songId: String) -> Bool { claim(songId, \.logged) }

    private func claim(_ songId: String, _ flag: WritableKeyPath<Play, Bool>) -> Bool {
        guard var play = current, play.songId == SongVariant.baseId(songId) else { return true }
        if play[keyPath: flag] { return false }
        play[keyPath: flag] = true
        current = play
        return true
    }
}

/// The one place the caller choice lives (phase 2). `callersKeepTheQueue` true: a caller's song is a single over the
/// running set, and the set keeps its queue (the default, until Levi decides). false: the caller's song replaces the set
/// through `playNow`, as the set's own ▶ does, and with no set running it plays as a one-song set (`playNow` needs a set).
enum CallerPolicy {
    static let callersKeepTheQueue = true
}

/// Where a caller's failure is shown. `row`: the caller shows it itself (a collection row's alert). `notice`: the deck
/// notice (Browse, Discover, YouTube search).
enum CallerFeedback { case row, notice }

extension SetlistPlayer {
    /// A song a caller starts. `keepsQueue` and `feedback` default to the one place the choices live; tests pass them.
    func startFromCaller(_ it: Item, startMs: Int? = nil,
                         keepsQueue: Bool = CallerPolicy.callersKeepTheQueue,
                         feedback: CallerFeedback = .notice,
                         decided: Bool = false) {
        if keepsQueue || !isRunning {
            playSingle(it, startMs: startMs, notify: feedback == .notice, decided: decided)
        } else {
            playNow(it)
        }
    }
}
