import Foundation
#if canImport(UIKit)
import UIKit
#endif

// POST-INCIDENT CAPTURE (Levi, 2026-12-15): when the app sees trouble it uploads a redacted
// state snapshot + recent history as `diag/<…>/incident-<stamp>-<type>.json` WITHOUT waiting for
// a request — so the evidence exists even when the device suspends right after.

/// Open string-backed type: callers (e.g. a playback watchdog) can mint new kinds without
/// touching this file; the well-known ones are listed as statics.
struct IncidentType: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    init(stringLiteral value: String) { self.rawValue = value }

    /// Supervisor saw ≥ `DiagIncidentClassifier.deadAirSeconds` of silence while the listener
    /// wants sound, or a transition gap that long closed.
    static let deadAir: IncidentType = "deadair"
    /// DeadAirMeter dropped an open transition (`deadair abandoned …`).
    static let deadAirAbandoned: IncidentType = "deadair-abandoned"
    /// Resolve-stall hop cascade: ≥ 2 rows abandoned in one stall episode, or a cascade-stop.
    static let stallCascade: IncidentType = "stall-cascade"
    /// MusicKit refused / never started a play.
    static let musicKitError: IncidentType = "musickit-error"
    /// Stem Lock carried onto a track with no stems.
    static let stemLockNoStems: IncidentType = "stemlock-no-stems"
    /// First launch after a run that ended while playing / foregrounded.
    static let suspectedKill: IncidentType = "suspected-kill"
    /// PlaybackWatchdog: should-play-but-silent past its threshold → a self-heal (once per silence).
    static let watchdogTrip: IncidentType = "watchdog-trip"
    /// PlaybackWatchdog: its heal budget is spent and the set is still silent.
    static let watchdogExhausted: IncidentType = "watchdog-exhausted"
    /// MusicKit refused plays repeatedly → the player was rebuilt (AppleMusicPlaybackProvider).
    static let amPlayWedge: IncidentType = "am-play-wedge"

    /// Apple Music sync / write-back kept failing (>= 3 in a row) or hit the unacknowledged
    /// privacy notice (AMSyncDiag `[amsync]` lane).
    static let amSyncFailed: IncidentType = "am-sync-failed"

    /// A screen, the lock-screen card or the widget showed a different song, title or cover than
    /// the model, and a second look 3 s later still saw it (DisplayWatch, display-telemetry §3).
    static let displayStale: IncidentType = "display-stale"

    /// The person chose "Report a problem" on the Now Playing screen (display-telemetry §7).
    static let displayReport: IncidentType = "display-report"

    /// Filename-safe form.
    var slug: String { String(rawValue.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" }.prefix(40)) }
}

/// The public hook (for playback code that detects trouble the log patterns can't see):
///
///     IncidentReporter.report(type: .deadAir, context: ["songId": id, "seconds": "14"])
///
/// Safe to call from anywhere on the main actor, any number of times: it is a no-op unless the
/// remote-debug channel is live (TestFlight/DEBUG + key + Remote telemetry on), rate-limited,
/// and every byte goes through the incident allowlist. Context keys outside the allowlist
/// (reason, songId, backend, detail, hops, seconds, source, lane, status, error, stage) are dropped.
@MainActor
enum IncidentReporter {
    static func report(type: IncidentType, context: [String: String] = [:]) {
        DiagRemoteDebug.shared.reportIncident(type: type, context: context, trigger: "api")
    }
}

/// Maps existing diag log lines to incidents, so detection needs NO edits in playback code:
/// every line already flows through `DiagLog.log`, which taps here.
enum DiagIncidentClassifier {
    static let deadAirSeconds = 10.0
    /// Consecutive `[amsync]` failures that make an incident.
    static let amSyncStreak = 3

    struct Hit: Equatable {
        var type: IncidentType
        var context: [String: String]
    }

    static func classify(category: String, message: String) -> Hit? {
        switch category {
        case "supervisor":
            // `step=L2 action=retryInPlace song=X silent=12s retry=1`
            if let s = intField("silent", in: message), Double(s) >= deadAirSeconds {
                return Hit(type: .deadAir, context: ["seconds": String(s), "songId": field("song", in: message) ?? "",
                                                     "source": "supervisor", "stage": field("step", in: message) ?? ""])
            }
        case "deadair":
            if message.hasPrefix("abandoned") {
                return Hit(type: .deadAirAbandoned, context: ["reason": field("reason", in: message) ?? "",
                                                              "detail": field("cause", in: message) ?? ""])
            }
            // `gap=12.34s from=appleMusic to=burned cause=advance`
            if message.hasPrefix("gap="), let g = field("gap", in: message).flatMap({ Double($0.dropLast()) }),
               g >= deadAirSeconds {
                return Hit(type: .deadAir, context: ["seconds": String(format: "%.1f", g), "source": "transition",
                                                     "backend": field("to", in: message) ?? "",
                                                     "detail": field("cause", in: message) ?? ""])
            }
        case "playback":
            // `… → hop to burned X (deferred stalled row) abandoned=2`
            if message.contains("→ hop to"), let n = intField("abandoned", in: message), n >= 2 {
                return Hit(type: .stallCascade, context: ["hops": String(n), "songId": field("song", in: message) ?? ""])
            }
            if message.hasPrefix("cascade-stop") {
                return Hit(type: .stallCascade, context: ["detail": "cascade-stop", "songId": field("song", in: message) ?? "",
                                                          "backend": field("backend", in: message) ?? ""])
            }
            if message.hasPrefix("am never-started") {
                return Hit(type: .musicKitError, context: ["detail": "never-started", "songId": field("song", in: message) ?? "",
                                                           "status": field("status", in: message) ?? ""])
            }
        case "np":
            // NPLog mirror (telemetry lane): `AM tryPlay FAILED title=…: <error>` — the title
            // is NOT carried into the context; only the error tail.
            if message.hasPrefix("AM tryPlay FAILED") {
                let err = message.split(separator: ":", maxSplits: 1).dropFirst().first
                    .map { String($0.suffix(120)).trimmingCharacters(in: .whitespaces) } ?? ""
                return Hit(type: .musicKitError, context: ["detail": "tryPlay", "error": err])
            }
        case "amsync":
            // `fail op=favorites-add kind=privacy-ack streak=1 status=403 …` — only the privacy
            // notice (user-blocking, never self-heals) or a streak of >= 3 is an incident.
            if message.hasPrefix("fail ") {
                let kind = field("kind", in: message) ?? ""
                let streak = intField("streak", in: message) ?? 1
                if kind == "privacy-ack" || kind == "stuck" || streak >= amSyncStreak {
                    return Hit(type: .amSyncFailed, context: ["detail": field("op", in: message) ?? "",
                                                              "status": field("status", in: message) ?? "",
                                                              "error": kind, "reason": "streak=\(streak)"])
                }
            }
        case "stemlock":
            if message.hasPrefix("carry"), message.contains("UNAVAILABLE (no stems)") {
                return Hit(type: .stemLockNoStems, context: ["songId": field("song", in: message) ?? ""])
            }
        default: break
        }
        return nil
    }

    /// `key=value` token (value up to the next space).
    static func field(_ key: String, in s: String) -> String? {
        guard let r = s.range(of: "\(key)=") else { return nil }
        // Require a token boundary before the key.
        if r.lowerBound > s.startIndex, !s[s.index(before: r.lowerBound)].isWhitespace { return nil }
        let rest = s[r.upperBound...]
        let v = rest.prefix { !$0.isWhitespace }
        return v.isEmpty ? nil : String(v)
    }

    /// `silent=12s` / `abandoned=2` → the leading integer.
    static func intField(_ key: String, in s: String) -> Int? {
        guard let v = field(key, in: s) else { return nil }
        return Int(v.prefix { $0.isNumber })
    }
}

/// At most one bundle per `globalInterval` overall and one per `perTypeInterval` per type
/// ("1 per 5 min, and 1 per incident type"). Pure + clock-injected.
struct DiagIncidentRateLimiter {
    var globalInterval: TimeInterval = 5 * 60
    var perTypeInterval: TimeInterval = 30 * 60
    private(set) var lastAny: Date?
    private(set) var lastByType: [IncidentType: Date] = [:]

    init(globalInterval: TimeInterval = 5 * 60, perTypeInterval: TimeInterval = 30 * 60) {
        self.globalInterval = globalInterval
        self.perTypeInterval = perTypeInterval
    }

    /// True (and records it) when a bundle of `type` may be sent now.
    /// Outside the global window both ways: the launch-time suspected-kill bundle must not
    /// swallow a real playback incident in the first 5 minutes after relaunch.
    static let exemptFromGlobal: Set<IncidentType> = [.suspectedKill]

    mutating func admit(_ type: IncidentType, now: Date) -> Bool {
        let exempt = Self.exemptFromGlobal.contains(type)
        if !exempt, let a = lastAny, now.timeIntervalSince(a) < globalInterval { return false }
        if let t = lastByType[type], now.timeIntervalSince(t) < perTypeInterval { return false }
        if !exempt { lastAny = now }
        lastByType[type] = now
        return true
    }
}

// MARK: - Run marker ("did the previous run end cleanly?")

/// Persisted continuously (throttled) during a run; read at the next launch.
struct DiagRunMarker: Codable, Equatable {
    enum Phase: String, Codable { case active, background, terminated }
    var logKey: String
    var build: String
    var startedAt: Double
    var phase: Phase
    var playing: Bool
    var lastEvent: String?
    var lastEventAt: Double?
    var updatedAt: Double
    /// A track start is in flight (set at each start's log, cleared at first audio, an abandon, or
    /// stop). Optional so markers written before this field still decode.
    var startPending: Bool? = nil

    enum Verdict: Equatable {
        case firstRun
        case clean(String)
        case suspectedKill(String)

        var isSuspectedKill: Bool { if case .suspectedKill = self { return true }; return false }
    }

    /// A clean end is a user quit, or a normal background with playback stopped (the system
    /// reclaiming a suspended idle app). Anything else — the run ended foregrounded, or in the
    /// background WHILE PLAYING — is a suspected kill (jetsam, watchdog, crash, swipe-away
    /// mid-playback; the marker can't tell those apart, the log tail usually can).
    static func assess(_ previous: DiagRunMarker?) -> Verdict {
        guard let p = previous else { return .firstRun }
        switch p.phase {
        case .terminated: return .clean("user-quit")
        case .background where !p.playing: return .clean("background-idle")
        case .background: return .suspectedKill("ended in background while playing")
        case .active: return .suspectedKill(p.playing ? "ended in foreground while playing" : "ended in foreground")
        }
    }

    /// Whether a suspected kill of this previous run is worth an incident: the listener lost
    /// something only if the app was playing, or a track start was still pending. A kill while
    /// idle is logged as `[lastrun] SUSPECTED-KILL` but not filed.
    static func suspectedKillIsIncident(_ previous: DiagRunMarker?) -> Bool {
        guard let p = previous else { return false }
        return p.playing || p.startPending == true
    }

    /// The `[lastrun]` line written at the top of the next launch's log.
    func summaryLine(verdict: Verdict) -> String {
        let iso = ISO8601DateFormatter()
        let at = lastEventAt.map { iso.string(from: Date(timeIntervalSince1970: $0)) } ?? "-"
        let v: String
        switch verdict {
        case .firstRun: v = "first-run"
        case .clean(let r): v = "clean(\(r))"
        case .suspectedKill(let r): v = "SUSPECTED-KILL(\(r))"
        }
        return "\(v) prev=\(logKey) build=\(build) phase=\(phase.rawValue) playing=\(playing ? 1 : 0) " +
            "updated=\(iso.string(from: Date(timeIntervalSince1970: updatedAt))) lastEventAt=\(at) last=\(lastEvent ?? "-")"
    }
}

/// UserDefaults persistence with a write throttle (cfprefsd holds written values, so a kill
/// after `set` keeps them; the throttle bounds IPC at telemetry rates).
@MainActor
final class DiagRunMarkerStore {
    let defaults: UserDefaults
    let key = "pdj.diag.runMarker.v1"
    var minWriteInterval: TimeInterval = 1
    private(set) var current: DiagRunMarker?
    private var lastWrite = Date.distantPast
    private var pending = false

    init(defaults: UserDefaults) { self.defaults = defaults }

    /// The previous run's marker (call once, before `begin`).
    func loadPrevious() -> DiagRunMarker? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(DiagRunMarker.self, from: $0) }
    }

    /// The phase a run STARTS in. A launch straight into the background (silent push, BGTask,
    /// CarPlay, background URLSession relaunch) must not begin as `.active`, or a quiet
    /// suspension→reclaim of that background run reads as a suspected kill next launch.
    /// A normal tap-launch is `.inactive` at this point and becomes `.active` via scenePhase.
    static func launchPhase() -> DiagRunMarker.Phase {
        #if canImport(UIKit) && !os(watchOS)
        guard NSClassFromString("XCTestCase") == nil else { return .active }
        return UIApplication.shared.applicationState == .background ? .background : .active
        #else
        return .active
        #endif
    }

    func begin(logKey: String, build: String, phase: DiagRunMarker.Phase = .active, now: Date = Date()) {
        current = DiagRunMarker(logKey: logKey, build: build, startedAt: now.timeIntervalSince1970,
                                phase: phase, playing: false, lastEvent: nil, lastEventAt: nil,
                                updatedAt: now.timeIntervalSince1970)
        write(now: now)
    }

    func noteEvent(_ line: String, now: Date = Date()) {
        guard current != nil else { return }
        current?.lastEvent = String(line.prefix(200))
        current?.lastEventAt = now.timeIntervalSince1970
        current?.updatedAt = now.timeIntervalSince1970
        if now.timeIntervalSince(lastWrite) >= minWriteInterval { write(now: now) } else { pending = true }
    }

    /// Phase / playing changes are written immediately (they decide the verdict).
    func set(phase: DiagRunMarker.Phase? = nil, playing: Bool? = nil, startPending: Bool? = nil,
             now: Date = Date()) {
        guard current != nil else { return }
        if let phase { current?.phase = phase }
        if let playing { current?.playing = playing }
        if let startPending { current?.startPending = startPending }
        current?.updatedAt = now.timeIntervalSince1970
        write(now: now)
    }

    func flushPending(now: Date = Date()) { if pending { write(now: now) } }

    private func write(now: Date) {
        guard let c = current, let data = try? JSONEncoder().encode(c) else { return }
        defaults.set(data, forKey: key)
        lastWrite = now
        pending = false
    }
}

// MARK: - Dead-air KPI tally (this process)

/// Session dead-air facts folded from the log stream (no playback edits): transition gaps from
/// `[deadair] gap=…s`, abandons from `[deadair] abandoned`, and the supervisor's running total
/// from `[supervisor] dead-air total=…s` (the live supervisor total, when wired, wins).
struct DiagDeadAirTally: Equatable {
    var since = Date()
    var gaps = 0
    var gapsOver3s = 0
    var gapsOver10s = 0
    var longestGapS = 0.0
    var lastGapS: Double?
    var abandoned = 0
    var supervisorTotalS: Double?

    mutating func ingest(category: String, message: String) {
        switch category {
        case "deadair":
            if message.hasPrefix("gap="), let raw = DiagIncidentClassifier.field("gap", in: message),
               let g = Double(raw.hasSuffix("s") ? String(raw.dropLast()) : raw) {
                gaps += 1
                if g >= 3 { gapsOver3s += 1 }
                if g >= 10 { gapsOver10s += 1 }
                longestGapS = max(longestGapS, g)
                lastGapS = g
            } else if message.hasPrefix("abandoned") {
                abandoned += 1
            }
        case "supervisor":
            if message.hasPrefix("dead-air total="), let t = DiagIncidentClassifier.intField("total", in: message) {
                supervisorTotalS = Double(t)
            }
        default: break
        }
    }

    /// The `session` object (allowlist: `DiagAllowlist.deadAirSessionFields`).
    func sessionValue(liveTotalS: Double?, liveActiveS: Double?) -> DiagValue {
        let r = { (d: Double) in (d * 10).rounded() / 10 }
        return .object([
            "totalS": .double(r(liveTotalS ?? supervisorTotalS ?? 0)),
            "activeS": .from(liveActiveS.map(r)),
            "longestGapS": .double(r(longestGapS)),
            "lastGapS": .from(lastGapS.map(r)),
            "gaps": .int(gaps), "gapsOver3s": .int(gapsOver3s), "gapsOver10s": .int(gapsOver10s),
            "abandoned": .int(abandoned),
            "since": .string(ISO8601DateFormatter().string(from: since)),
        ])
    }
}
