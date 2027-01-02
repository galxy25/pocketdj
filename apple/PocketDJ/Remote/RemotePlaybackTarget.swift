import Foundation

/// The local player a Remote session drives on a SPEAKER — a protocol so the reconciler is
/// testable without audio. Production is `SetlistPlayerRemoteTarget` (the app-scoped
/// `SetlistPlayer` + its transport routing); tests and the showcase seed use
/// `InMemoryRemoteTarget`.
///
/// Reads are cheap by contract: `queueGeneration` changes on ANY queue mutation (so a 0.5 s
/// observation tick can skip the row walk when nothing moved), and rows are read one at a time.
@MainActor
protocol RemotePlaybackTarget: AnyObject {
    var queueGeneration: Int { get }
    var queueCount: Int { get }
    var currentIndex: Int { get }
    var isRunning: Bool { get }
    func item(at index: Int) -> SetlistPlayer.Item
    /// Rows a listening filter holds back on this device (set aside, not in the queue). The reconciler must not
    /// send them again: a sent row would be set aside a second time under a new identity.
    var setAsideItems: [SetlistPlayer.Item] { get }
    var isPlaying: Bool { get }
    /// Song-relative position of the current row.
    var positionMs: Int { get }
    var repeatMode: RepeatMode { get }
    var shuffleEnabled: Bool { get }
    /// A track start / stall is in flight — play-state reads are not user intent right now.
    var isTransitioning: Bool { get }
    /// Position reads are coarse (Apple Music's clock) — drift needs a wider threshold.
    var hasCoarsePosition: Bool { get }
    /// The device's SYSTEM silenced the audio (an interruption that didn't resume, a route loss)
    /// and nothing has started it since — a speaker must not resume it on its own.
    var isSystemPaused: Bool { get }
    /// A Now Playing single sounds over the set: this device's own audio, not the session's. While true the
    /// reconciler reads nothing from the player and moves nothing; incoming session state is still stored.
    var isSingleActive: Bool { get }
    /// The set's own play state and position (what the row does with no single over it). Used to seed a host.
    var setPlayback: (isPlaying: Bool, positionMs: Int) { get }
    /// Bumped each time the LISTENER ended a single on purpose (a jump, a new set, Stop).
    var listenerEndedSingleSeq: Int { get }
    /// Bumped at every single start and every single end (a single between two looks is seen as a change).
    var singleEdgeSeq: Int { get }
    /// This device became a controller: a single over the set ends silently (no command, no row start).
    func endSingleSilently()
    /// A single's exit lands held (SingleRules, `returnsHeld`) while this device is a speaker in an active session.
    var singleReturnsHeld: Bool { get set }
    /// With `singleReturnsHeld`: the session is paused, so the held landing is paused.
    var singleReturnsPaused: Bool { get set }
    /// The controller's hooks at a single's boundaries: `willEnd` before the single changes, `didLand` after the landing.
    func observeSingleBoundaries(willEnd: @escaping () -> Void, didLand: @escaping () -> Void)

    /// Bumped on every current-row change / restart, with WHY (`SetlistPlayer.TransitionCause`):
    /// only `.user` transitions are the listener's intent; the rest are the player's own.
    var transitionSeq: Int { get }
    var lastTransitionCause: SetlistPlayer.TransitionCause { get }
    /// `transitionSeq` of the last `.user` transition.
    var lastUserTransitionSeq: Int { get }
    /// Bumped on every ▶/⏸ the listener pressed, with the state they asked for.
    var userPlayIntentSeq: Int { get }
    var lastUserPlayIntent: Bool { get }

    /// Start a fresh run of `items` ON `startIndex`, `atMs` into that song — loaded PAUSED
    /// (nothing sounds; the first ▶ resumes at `atMs`) when `startPaused`.
    func play(_ items: [SetlistPlayer.Item], startIndex: Int, atMs: Int, startPaused: Bool)
    /// Jump onto an upcoming row, starting it `atMs` in (the start cue — a seek issued after the
    /// jump would land on the OLD track's backend while the new one is still resolving).
    func jumpToUpcoming(uid: UUID, atMs: Int)
    /// Replace the first `count` upcoming rows with `items`; rows after them are kept.
    func replaceUpcoming(first count: Int, with items: [SetlistPlayer.Item])
    /// Insert `items` before the upcoming row `uid` (nil ⇒ append).
    func insertUpcoming(_ items: [SetlistPlayer.Item], before uid: UUID?)
    func appendToQueue(_ items: [SetlistPlayer.Item])
    func setPlaying(_ on: Bool)
    func seek(toMs ms: Int)
    func setRepeatMode(_ mode: RepeatMode)
    func setShuffle(_ on: Bool)
    /// This device became a CONTROLLER: silence it and keep it silent — cancel any start in
    /// flight (a pause racing a pending start is a no-op that the start then overrides).
    func silenceForController()
}

extension RemotePlaybackTarget {
    var currentItem: SetlistPlayer.Item? {
        isRunning && currentIndex >= 0 && currentIndex < queueCount ? item(at: currentIndex) : nil
    }
    /// The upcoming rows, capped (the session window never needs more).
    func upcomingItems(limit: Int) -> [SetlistPlayer.Item] {
        guard isRunning else { return [] }
        let lo = currentIndex + 1
        let hi = min(queueCount, lo + limit)
        return lo < hi ? (lo..<hi).map { item(at: $0) } : []
    }
}

// MARK: - Production: the app-scoped SetlistPlayer

@MainActor
final class SetlistPlayerRemoteTarget: RemotePlaybackTarget {
    private let sequencer: SetlistPlayer
    private let coordinator: PlaybackCoordinator
    private let player: PlayerEngine

    init(sequencer: SetlistPlayer, coordinator: PlaybackCoordinator, player: PlayerEngine) {
        self.sequencer = sequencer
        self.coordinator = coordinator
        self.player = player
    }

    var queueGeneration: Int { sequencer.queueGeneration }
    var queueCount: Int { sequencer.queue.count }
    var currentIndex: Int { sequencer.index }
    var isRunning: Bool { sequencer.isRunning }
    func item(at index: Int) -> SetlistPlayer.Item { sequencer.queue[index] }
    var setAsideItems: [SetlistPlayer.Item] { sequencer.setAside.map(\.item) }
    var isPlaying: Bool { sequencer.isRunning && sequencer.isAudiblyPlaying }
    var positionMs: Int { sequencer.songPositionMs }
    var repeatMode: RepeatMode { sequencer.repeatMode }
    var shuffleEnabled: Bool { sequencer.shuffleEnabled }
    var isTransitioning: Bool { sequencer.isStartInFlight || player.reasonForWaitingToPlay != "-" }
    var hasCoarsePosition: Bool { coordinator.activeBackend == .appleMusic }
    var isSystemPaused: Bool { player.systemPauseHeld }
    var isSingleActive: Bool { sequencer.isSingleActive }
    var setPlayback: (isPlaying: Bool, positionMs: Int) { sequencer.setPlaybackForRemote }
    var listenerEndedSingleSeq: Int { sequencer.listenerEndedSingleSeq }
    var singleEdgeSeq: Int { sequencer.singleEdgeSeq }
    func endSingleSilently() { sequencer.endSingleSilentlyForRemote() }
    var singleReturnsHeld: Bool {
        get { sequencer.singleReturnsHeld }
        set { sequencer.singleReturnsHeld = newValue }
    }
    var singleReturnsPaused: Bool {
        get { sequencer.singleReturnsPaused }
        set { sequencer.singleReturnsPaused = newValue }
    }
    func observeSingleBoundaries(willEnd: @escaping () -> Void, didLand: @escaping () -> Void) {
        sequencer.remoteSingleWillEnd = willEnd
        sequencer.remoteSingleDidLand = didLand
    }
    var transitionSeq: Int { sequencer.transitionSeq }
    var lastTransitionCause: SetlistPlayer.TransitionCause { sequencer.lastTransitionCause }
    var lastUserTransitionSeq: Int { sequencer.lastUserTransitionSeq }
    var userPlayIntentSeq: Int { sequencer.userPlayIntentSeq }
    var lastUserPlayIntent: Bool { sequencer.lastUserPlayIntent }

    // Every mutation below runs as a Remote APPLY (`applyingRemote`): tagged `.remote`, never
    // listener intent, and past the controller gate.

    func play(_ items: [SetlistPlayer.Item], startIndex: Int, atMs: Int, startPaused: Bool) {
        guard !items.isEmpty else { return }
        let i = max(0, min(startIndex, items.count - 1))
        sequencer.applyingRemote {
            sequencer.play(items, startIndex: i, startPaused: startPaused, startAtMs: atMs > 1_000 ? atMs : nil)
        }
    }

    func jumpToUpcoming(uid: UUID, atMs: Int) {
        sequencer.applyingRemote {
            if atMs > 1_000, let it = sequencer.upcoming.first(where: { $0.uid == uid }) {
                sequencer.cueNextStart(songId: it.id, atMs: atMs)
            }
            sequencer.jumpToUpcoming(uid: uid)
        }
    }

    func replaceUpcoming(first count: Int, with items: [SetlistPlayer.Item]) {
        sequencer.applyingRemote { sequencer.replaceUpcomingSegment(count: count, with: items) }
    }

    func insertUpcoming(_ items: [SetlistPlayer.Item], before uid: UUID?) {
        guard !items.isEmpty else { return }
        sequencer.applyingRemote {
            if let uid { sequencer.insertInQueue(items, before: uid) } else { sequencer.appendToQueue(items) }
        }
    }

    func appendToQueue(_ items: [SetlistPlayer.Item]) {
        sequencer.applyingRemote { sequencer.appendToQueue(items) }
    }

    /// ▶/⏸ through the SAME routing the Now Playing panel uses (held deck → resume, Apple Music
    /// → the coordinator, local → the engine), only when the state actually differs.
    func setPlaying(_ on: Bool) {
        guard sequencer.isRunning, on != isPlaying else { return }
        sequencer.applyingRemote {
            NowPlayingPanel.togglePlayPause(sequencer: sequencer, coordinator: coordinator, player: player)
        }
    }

    func seek(toMs ms: Int) {
        // A held (paused-loaded) deck has no audio to seek: move its resume point.
        if sequencer.isHeldForResume { sequencer.setHeldResumePosition(ms: ms); return }
        let s = Double(max(0, ms)) / 1000
        if coordinator.activeBackend == .appleMusic {
            coordinator.seekAppleMusic(to: s)
        } else {
            // The card timeline is song-relative (the shared-album-file offset is added inside).
            player.seekFromCard(toCardSeconds: s)
        }
    }

    func setRepeatMode(_ mode: RepeatMode) { sequencer.applyingRemote { sequencer.setRepeatMode(mode) } }
    func setShuffle(_ on: Bool) { sequencer.applyingRemote { sequencer.setShuffle(on, smartOK: false) } }
    func silenceForController() { sequencer.holdSilentForRemote() }
}

// MARK: - In-memory (tests + the showcase seed's fake "Car" speaker)

/// A player with no audio: the queue/index/play-state/position bookkeeping of a SetlistPlayer
/// and nothing else. Position advances on an injectable clock while playing.
@MainActor
final class InMemoryRemoteTarget: RemotePlaybackTarget {
    private(set) var queue: [SetlistPlayer.Item] = [] { didSet { queueGeneration &+= 1 } }
    private(set) var queueGeneration = 0
    /// Rows a listening filter holds back (the test stand-in for the player's set-aside list).
    var hidden: [SetlistPlayer.Item] = []
    private(set) var currentIndex = 0
    private(set) var isRunning = false
    private(set) var isPlaying = false
    private(set) var repeatMode: RepeatMode = .off
    private(set) var shuffleEnabled = false
    var isTransitioning = false
    var hasCoarsePosition = false
    private(set) var isSystemPaused = false
    /// A single sounding over the set (test stand-in). The set's own state is kept aside while it sounds.
    private(set) var isSingleActive = false
    private(set) var listenerEndedSingleSeq = 0
    private(set) var singleEdgeSeq = 0
    var singleReturnsHeld = false
    var singleReturnsPaused = false
    private var singleWillEndHook: (() -> Void)?
    private var singleDidLandHook: (() -> Void)?
    func observeSingleBoundaries(willEnd: @escaping () -> Void, didLand: @escaping () -> Void) {
        singleWillEndHook = willEnd
        singleDidLandHook = didLand
    }
    /// When true, a load (play, jump, resume, seek) does not sound at once: the row is loading (`isTransitioning`), at
    /// position 0, until `finishLoad()` lands it at the position it was asked for.
    var slowLoads = false
    private var setStashed: (isPlaying: Bool, positionMs: Int)?
    var setPlayback: (isPlaying: Bool, positionMs: Int) {
        if let kept = setStashed { return kept }
        return (isPlaying: isPlaying, positionMs: positionMs)
    }
    private(set) var transitionSeq = 0
    private(set) var lastTransitionCause: SetlistPlayer.TransitionCause = .user
    private(set) var lastUserTransitionSeq = 0
    private(set) var userPlayIntentSeq = 0
    private(set) var lastUserPlayIntent = false
    /// A start in flight that will SOUND when it settles (`settlePendingStart`) — the real
    /// player's race a plain pause can't win.
    private(set) var pendingStartWillPlay = false
    private var basePositionMs = 0
    private var baseAt: Double = 0
    let now: () -> Double
    /// Every mutating call, in order (tests assert what the reconciler did).
    private(set) var log: [String] = []

    init(now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) { self.now = now }

    var queueCount: Int { queue.count }
    func item(at index: Int) -> SetlistPlayer.Item { queue[index] }
    var setAsideItems: [SetlistPlayer.Item] { hidden }
    var positionMs: Int {
        isPlaying ? basePositionMs + Int((now() - baseAt).rounded()) : basePositionMs
    }

    private func setPosition(_ ms: Int) { basePositionMs = max(0, ms); baseAt = now() }

    private func transition(_ cause: SetlistPlayer.TransitionCause) {
        transitionSeq += 1
        lastTransitionCause = cause
        if cause == .user { lastUserTransitionSeq = transitionSeq }
    }

    func play(_ items: [SetlistPlayer.Item], startIndex: Int, atMs: Int, startPaused: Bool) {
        guard !items.isEmpty else { return }
        log.append(startPaused ? "play(paused)" : "play")
        if slowLoads {
            queue = items
            currentIndex = max(0, min(startIndex, items.count - 1))
            isRunning = true
            shuffleEnabled = false
            pendingStartWillPlay = false
            pendingLoad = (isPlaying: !startPaused, positionMs: atMs)
            isTransitioning = true
            isPlaying = false
            setPosition(0)
            transition(.remote)
            return
        }
        queue = items
        currentIndex = max(0, min(startIndex, items.count - 1))
        isRunning = true
        shuffleEnabled = false
        pendingStartWillPlay = false
        isPlaying = !startPaused
        pendingLoad = nil; isTransitioning = false
        if !startPaused { isSystemPaused = false }
        setPosition(atMs)
        transition(.remote)
    }

    func jumpToUpcoming(uid: UUID, atMs: Int) {
        guard let i = queue.firstIndex(where: { $0.uid == uid }), i > currentIndex else { return }
        log.append(atMs > 1_000 ? "jump@\(atMs)" : "jump")
        isSystemPaused = false                 // a jump loads (and sounds) the row
        if slowLoads {
            currentIndex = i
            pendingLoad = (isPlaying: true, positionMs: atMs > 1_000 ? atMs : 0)
            isTransitioning = true
            isPlaying = false
            setPosition(0)
            transition(.remote)
            return
        }
        pendingLoad = nil; isTransitioning = false
        currentIndex = i
        setPosition(atMs > 1_000 ? atMs : 0)
        transition(.remote)
    }

    func replaceUpcoming(first count: Int, with items: [SetlistPlayer.Item]) {
        guard isRunning else { return }
        log.append("replaceUpcoming")
        let lo = min(currentIndex + 1, queue.count)
        let hi = min(queue.count, lo + max(0, count))
        queue.replaceSubrange(lo..<hi, with: items)
    }

    func insertUpcoming(_ items: [SetlistPlayer.Item], before uid: UUID?) {
        guard isRunning, !items.isEmpty else { return }
        log.append("insert")
        if let uid, let i = queue.firstIndex(where: { $0.uid == uid }), i > currentIndex {
            queue.insert(contentsOf: items, at: i)
        } else {
            queue += items
        }
    }

    func appendToQueue(_ items: [SetlistPlayer.Item]) {
        guard isRunning, !items.isEmpty else { return }
        log.append("append")
        queue += items
    }

    func setPlaying(_ on: Bool) {
        guard isRunning, on != isPlaying else { return }
        log.append(on ? "resume" : "pause")
        if slowLoads && on {
            pendingLoad = (isPlaying: true, positionMs: isTransitioning ? (pendingLoad?.positionMs ?? positionMs) : positionMs)
            isTransitioning = true
            setPosition(0)
            return
        }
        setPosition(positionMs)
        isPlaying = on
        if on { isSystemPaused = false }
    }

    func seek(toMs ms: Int) {
        log.append("seek")
        if slowLoads {
            pendingLoad = (isPlaying: isPlaying, positionMs: ms)
            isTransitioning = true
            isPlaying = false
            setPosition(0)
            return
        }
        setPosition(ms)
    }

    func setRepeatMode(_ mode: RepeatMode) { repeatMode = mode }
    func setShuffle(_ on: Bool) { shuffleEnabled = on }

    func silenceForController() {
        guard isPlaying || pendingStartWillPlay || isTransitioning else { return }
        log.append("silence")
        setPosition(positionMs)
        isPlaying = false
        pendingStartWillPlay = false
        isTransitioning = false
    }

    // MARK: Simulated local user actions (what the Now Playing UI would do)

    func userSkipNext() {
        guard isRunning, currentIndex + 1 < queue.count else { return }
        currentIndex += 1
        setPosition(0)
        transition(.user)
    }
    func userSetPlaying(_ on: Bool) {
        userPlayIntentSeq += 1
        lastUserPlayIntent = on
        setPosition(positionMs); isPlaying = on
        if on { isSystemPaused = false }
    }
    func userSeek(_ ms: Int) { setPosition(ms) }
    func userAppend(_ items: [SetlistPlayer.Item]) { queue += items }
    func userRemoveUpcoming(at offset: Int) {
        let i = currentIndex + 1 + offset
        guard queue.indices.contains(i) else { return }
        queue.remove(at: i)
    }
    func userPlay(_ items: [SetlistPlayer.Item]) {
        queue = items; currentIndex = 0; isRunning = true; isPlaying = true; setPosition(0)
        transition(.user)
    }

    /// A listener's row tap on an upcoming row.
    func userJumpToUpcoming(uid: UUID) {
        guard let i = queue.firstIndex(where: { $0.uid == uid }), i > currentIndex else { return }
        currentIndex = i
        setPosition(0)
        transition(.user)
    }

    /// A listener's "Play now" on an upcoming row: it moves up to be next, then plays.
    func userPlayUpcomingNow(uid: UUID) {
        guard let i = queue.firstIndex(where: { $0.uid == uid }), i > currentIndex else { return }
        let moved = queue.remove(at: i)
        queue.insert(moved, at: currentIndex + 1)
        currentIndex += 1
        setPosition(0)
        transition(.user)
    }

    /// A listener's reorder of an upcoming row: the row at `offset` moves to `newOffset` (offsets count from the row after the current one).
    func userMoveUpcoming(from offset: Int, to newOffset: Int) {
        let from = currentIndex + 1 + offset, to = currentIndex + 1 + newOffset
        guard queue.indices.contains(from), queue.indices.contains(to) else { return }
        let moved = queue.remove(at: from)
        queue.insert(moved, at: to)
    }

    /// The listener's Stop. Nothing is sent: the wire has no stop command.
    func userStop() {
        isRunning = false
        isPlaying = false
        setPosition(0)
    }

    // MARK: Simulated single (a Now Playing single over the set)

    /// A single starts: its audio replaces the set's, and the set's state is kept aside.
    func singleStarts(atMs ms: Int, playing: Bool = true) {
        guard !isSingleActive else { return }
        setStashed = (isPlaying: isPlaying, positionMs: positionMs)
        isSingleActive = true
        singleEdgeSeq += 1
        isPlaying = playing
        setPosition(ms)
    }

    /// The single ends. `byListener`: the listener ended it on purpose (a jump, a new set, Stop). The set's
    /// state comes back as it was kept.
    /// `byListener`: the listener's own action ended it (a jump, a new set, Stop) — counts as theirs. `moveTo` /
    /// `userMove`: the set moved (a Next / Previous exit lands on another row, a user transition). `loading`: the
    /// returning row is still loading — isTransitioning, position 0, nothing sounds — until `finishLoad()`. A load
    /// that never lands stays that way until a jump or a play (or the test) resolves it.
    func singleEnds(byListener: Bool = false, loading: Bool = false, moveTo index: Int? = nil, userMove: Bool = false) {
        guard isSingleActive, let kept = setStashed else { return }
        singleWillEndHook?()
        setStashed = nil
        isSingleActive = false
        if byListener { listenerEndedSingleSeq += 1 }
        singleEdgeSeq += 1
        if let index, queue.indices.contains(index) { currentIndex = index }
        // The listener's own jump / new set / Stop never lands held: the real player goes through `clearSingleIfActive`,
        // which runs neither `applySingleOutcome` nor its didLand hook. Only the single's own exits do.
        let landsHeld = singleReturnsHeld && !byListener
        if userMove || landsHeld { transition(.user) }   // the held landing is a user transition, as the real one is
        if landsHeld {
            // The held landing: nothing loads; the set waits on the interrupted row, not playing.
            isPlaying = false
            isTransitioning = false
            setPosition(kept.positionMs)
            singleDidLandHook?()
            return
        }
        if loading {
            pendingLoad = kept
            isTransitioning = true
            isPlaying = false
            setPosition(0)
        } else {
            isPlaying = kept.isPlaying
            setPosition(kept.positionMs)
        }
    }

    /// A controller ends the single silently: nothing sounds and the set is not started.
    func endSingleSilently() {
        guard isSingleActive else { return }
        setStashed = nil
        isSingleActive = false
        singleEdgeSeq += 1
        pendingLoad = nil
        isTransitioning = false
        isPlaying = false
    }

    /// The returning row has loaded: it sounds at the set's captured state.
    func finishLoad() {
        guard let kept = pendingLoad else { return }
        pendingLoad = nil
        isTransitioning = false
        isPlaying = kept.isPlaying
        setPosition(kept.positionMs)
    }
    private var pendingLoad: (isPlaying: Bool, positionMs: Int)?

    // MARK: Simulated player-driven events (no listener involved)

    /// The player moved on BY ITSELF (`cause`: a natural end, a stall hop, a dead source…).
    /// Past the last row a natural end stops the set (the sequencer's end-of-set teardown).
    func simulateAutoAdvance(_ cause: SetlistPlayer.TransitionCause) {
        guard isRunning else { return }
        transition(cause)
        if currentIndex + 1 < queue.count {
            currentIndex += 1
            setPosition(0)
        } else {
            isRunning = false
            isPlaying = false
            queue = []
            currentIndex = 0
        }
    }
    /// The device's SYSTEM paused it (an interruption without resume / a route loss) — no
    /// listener intent recorded.
    func simulateSystemPause() {
        guard isPlaying else { return }
        setPosition(positionMs)
        isPlaying = false
        isSystemPaused = true
    }
    /// A start in flight: nothing sounds yet, and it WILL sound when it settles.
    func beginPendingStart() {
        isTransitioning = true
        pendingStartWillPlay = true
        setPosition(positionMs)
        isPlaying = false
    }
    func settlePendingStart() {
        isTransitioning = false
        if pendingStartWillPlay { pendingStartWillPlay = false; setPosition(positionMs); isPlaying = true }
    }
}
