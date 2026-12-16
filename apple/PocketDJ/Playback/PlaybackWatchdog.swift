import Foundation
import AVFoundation

/// PLAYBACK HEARTBEAT / WATCHDOG (Levi, 2026-12-15) — the backstop behind the start watchdog and the
/// 1 Hz `PlaybackSupervisor`. Every ~5 s: the set SHOULD be playing (running, not held, not paused by
/// the listener, no open interruption, no Bluetooth drop being held) but nothing is RENDERING (no
/// playhead progress on whichever lane owns the audio) — including while a resolve / hop is stuck,
/// which the supervisor only counts. Field 2026-12-16: a 30 s silent cascade the supervisor never saw
/// (it read the engine's stale "paused" intent and stood down).
///
/// On silence it (1) holds the silent keep-alive so the app can't be suspended, and (2) past a
/// threshold self-heals — hop to a ready row (the safety buffer first), else restart the current song
/// at its position through the next viable backend — RATE-LIMITED so it can never loop; when the
/// budget is spent it keeps holding with the keep-alive and reports an incident. `[watchdog]`.
@MainActor
final class PlaybackWatchdog {
    struct Probe: Equatable {
        var shouldPlay = false
        /// Proof of sound this beat: the owning lane reports playing AND its playhead advanced.
        var rendering = false
        var startPending = false
        var routeHold = false
        var songId: String?
        var lane = "idle"
        var positionMs = 0
    }

    enum Action: Equatable { case hop, restart }

    struct Core: Equatable {
        static var intervalSeconds: Double = 5
        /// Silent this long with a start in flight (a stuck resolve / hop chain) → heal.
        static var startStuckSeconds: Double = 12
        /// Silent this long with nothing starting (a dead item) → heal. Past the supervisor's ladder.
        static var silentStuckSeconds: Double = 25
        /// Rate limit: at least this long between heals…
        static var minGapSeconds: Double = 20
        /// …and at most this many heals per `budgetWindowSeconds`.
        static var maxHeals = 4
        static var budgetWindowSeconds: Double = 600

        private(set) var silentSince: Date?
        private(set) var heals: [Date] = []
        private(set) var exhaustedReported = false

        struct Step: Equatable {
            var action: Action?
            var lines: [String] = []
            /// Hold the keep-alive (silent while the set should play).
            var keepAlive = false
            /// An incident to report (type, context).
            var incident: String?
        }

        mutating func step(_ p: Probe, now: Date) -> Step {
            guard p.shouldPlay, !p.routeHold else {
                silentSince = nil
                return Step()
            }
            if p.rendering {
                var s = Step()
                if let t = silentSince {
                    s.lines.append("ok after=\(Int(now.timeIntervalSince(t).rounded()))s lane=\(p.lane) song=\(p.songId ?? "-")")
                }
                silentSince = nil
                exhaustedReported = false
                return s
            }
            var s = Step(keepAlive: true)
            if silentSince == nil {
                silentSince = now
                s.lines.append("silent lane=\(p.lane) song=\(p.songId ?? "-") startPending=\(p.startPending ? 1 : 0) rendering=0 playing=1")
            }
            let silent = now.timeIntervalSince(silentSince!)
            let threshold = p.startPending ? Self.startStuckSeconds : Self.silentStuckSeconds
            guard silent >= threshold else { return s }
            heals = heals.filter { now.timeIntervalSince($0) < Self.budgetWindowSeconds }
            let gapOK = heals.last.map { now.timeIntervalSince($0) >= Self.minGapSeconds } ?? true
            guard gapOK else { return s }
            guard heals.count < Self.maxHeals else {
                if !exhaustedReported {
                    exhaustedReported = true
                    s.lines.append("exhausted heals=\(heals.count)/\(Int(Self.budgetWindowSeconds))s song=\(p.songId ?? "-") silent=\(Int(silent))s — holding with keep-alive")
                    s.incident = "watchdog-exhausted"
                }
                return s
            }
            heals.append(now)
            let a: Action = p.startPending ? .hop : .restart
            s.action = a
            s.lines.append("trip action=\(a) lane=\(p.lane) song=\(p.songId ?? "-") silent=\(Int(silent))s atMs=\(p.positionMs) heal=\(heals.count)/\(Self.maxHeals)")
            s.incident = "watchdog-trip"
            return s
        }
    }

    var probe: () -> Probe
    var perform: (Action) -> Void
    var keepAlive: (Bool) -> Void
    /// Each beat may also run housekeeping (production: the route-reconnect check + keep-alive caps).
    var onBeat: () -> Void = {}
    var now: () -> Date = Date.init
    var log: (String) -> Void = { DiagLog.shared.log("watchdog", $0) }
    var report: (String, [String: String]) -> Void = { IncidentReporter.report(type: $0, context: $1) }
    private(set) var core = Core()
    private(set) var actionsTaken: [Action] = []
    private var ticker: Task<Void, Never>?

    init(probe: @escaping () -> Probe, perform: @escaping (Action) -> Void, keepAlive: @escaping (Bool) -> Void) {
        self.probe = probe
        self.perform = perform
        self.keepAlive = keepAlive
    }

    /// Production wiring over the real sequencer / engine / Apple Music provider / DSP.
    convenience init(setlist: SetlistPlayer, player: PlayerEngine, coordinator: PlaybackCoordinator) {
        var lastPos: Double = -1
        var lastSong: String?
        self.init(probe: { [weak setlist, weak player, weak coordinator] in
            guard let setlist, let player, let coordinator else { return Probe() }
            var p = Probe()
            p.songId = setlist.currentSongId
            p.startPending = setlist.isStartInFlight
            p.routeHold = setlist.isHoldingForRoute
            p.positionMs = setlist.songPositionMs
            let owner = NowPlayingArbiter.shared.owner
            let amLane = coordinator.activeBackend == .appleMusic && !setlist.mixEngaged
            p.shouldPlay = setlist.isRunning && !setlist.isHeldForResume && !setlist.pausedByCascade
                && player.listenerIntentPlaying && !player.pausedByListener && !player.interruptionOpen
                && !(amLane && coordinator.appleMusic.pauseIsIntentional)
                && (owner == nil || owner === player)
                && setlist.mixSessionActive?() != true
            // Rendering: the owning lane says playing AND its playhead moved since the last beat.
            let pos: Double
            let reportsPlaying: Bool
            if setlist.mixEngaged, let dsp = setlist.dsp {
                p.lane = "dsp"; pos = dsp.currentTime; reportsPlaying = dsp.isPlaying
            } else if amLane {
                p.lane = "appleMusic"; pos = coordinator.appleMusic.positionSeconds
                reportsPlaying = coordinator.appleMusic.isPlaying && coordinator.appleMusic.audioConfirmed
            } else {
                p.lane = "local"; pos = player.currentTime; reportsPlaying = player.timeControlStatus == .playing
            }
            let moved = lastSong == p.songId && lastPos >= 0 && abs(pos - lastPos) > 0.25
            p.rendering = reportsPlaying && moved
            lastPos = pos; lastSong = p.songId
            return p
        }, perform: { [weak setlist] a in
            setlist?.watchdogHeal(a)
        }, keepAlive: { [weak setlist] on in
            guard let setlist else { return }
            if on { setlist.keepAlive.hold(.watchdog) } else { setlist.keepAlive.release(.watchdog, why: "watchdog") }
        })
        onBeat = { [weak setlist] in setlist?.watchdogHousekeeping() }
    }

    func start() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Core.intervalSeconds * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.beat()
            }
        }
    }

    func stopTicking() { ticker?.cancel(); ticker = nil }

    /// One heartbeat (the ticker calls this every `Core.intervalSeconds`; tests call it directly).
    func beat() {
        onBeat()
        let p = probe()
        let s = core.step(p, now: now())
        for l in s.lines { log(l) }
        keepAlive(s.keepAlive)
        if let inc = s.incident {
            report(inc, ["song": p.songId ?? "-", "lane": p.lane, "startPending": p.startPending ? "1" : "0",
                         "rendering": p.rendering ? "1" : "0", "atMs": "\(p.positionMs)"])
        }
        if let a = s.action {
            actionsTaken.append(a)
            perform(a)
        }
    }
}
