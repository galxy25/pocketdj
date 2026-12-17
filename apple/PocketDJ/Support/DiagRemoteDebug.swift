import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The app-side readers the remote-debug channel snapshots from. Built once in App.init
/// (`DiagSources.live(…)`, DiagSnapshots.swift) — READ-ONLY views of the playback stores; this
/// channel never drives playback.
@MainActor
struct DiagSources {
    var isPlaying: () -> Bool
    var state: () async -> [String: DiagValue]
    var settings: () -> [String: DiagValue]
    var history: (Int) -> [DiagValue]
    var storage: () -> [String: DiagValue]
    /// The supervisor's live process totals (dead seconds, active seconds).
    var deadAirLive: () -> (totalS: Double, activeS: Double)?
    /// DeadAirMeter per-day rows, newest first (allowlist `DiagAllowlist.deadAirDayFields`).
    var deadAirDays: (Int) -> [DiagValue]
}

/// Keeps the process alive (UIKit background task) while `work` finishes — the tail flush,
/// a request answered from a silent push, an incident upload. macOS isn't suspended like iOS,
/// so there it just runs the work.
@MainActor
enum DiagBackgroundWindow {
    static func run(name: String, _ work: @escaping @MainActor () async -> Void) {
        #if canImport(UIKit) && !os(watchOS)
        guard NSClassFromString("XCTestCase") == nil else { Task { await work() }; return }
        let app = UIApplication.shared
        var id: UIBackgroundTaskIdentifier = .invalid
        id = app.beginBackgroundTask(withName: name) {
            // Expiring: the system is about to suspend us — release so we aren't killed.
            if id != .invalid { app.endBackgroundTask(id); id = .invalid }
        }
        Task { @MainActor in
            await work()
            if id != .invalid { app.endBackgroundTask(id); id = .invalid }
        }
        #else
        Task { await work() }
        #endif
    }
}

/// Remote debugging: request pull channel, silent-push wake, post-incident bundles, playback-
/// stop tail flush, and the run marker's phase/playing facts. Live ONLY on TestFlight/DEBUG
/// builds with a diag key AND the owner's "Remote telemetry" toggle on.
/// docs/design/remote-diag-requests.md.
@MainActor
final class DiagRemoteDebug {
    static let shared = DiagRemoteDebug()

    static let pollInterval: UInt64 = 60_000_000_000
    /// An error / incident-triggered poll runs at most this often.
    static let triggeredPollMinInterval: TimeInterval = 15
    /// A playback stop must persist this long before it counts (track boundaries flap).
    static let stopConfirmDelay: UInt64 = 3_000_000_000
    static let historyCategories: Set<String> = ["playback", "np", "deadair", "supervisor", "stemlock",
                                                 "mix", "incident", "lastrun", "launch", "error"]

    private(set) var sources: DiagSources?
    private(set) var phase = "active"
    private(set) var tally = DiagDeadAirTally()
    private var limiter = DiagIncidentRateLimiter()
    private var processor: DiagRequestProcessor?
    private var loop: Task<Void, Never>?
    private var lastTriggeredPoll = Date.distantPast
    private var lastPlaying = false
    private var stopConfirm: Task<Void, Never>?
    private var installed = false
    private var suspectedKillReported = false
    private let launchedAt = Date()

    var log: DiagLog { DiagLog.shared }

    /// Channel gate: TestFlight/DEBUG (DiagLog's channel) + key + Remote telemetry.
    var live: Bool { log.channelEnabled && log.telemetryEnabled && log.currentCredentials != nil }

    // MARK: Wiring

    /// Earliest hook (App.init, before the stores): tap every diag line.
    func install() {
        guard !installed, log.channelEnabled else { return }
        installed = true
        log.lineTap = { [weak self] category, message in
            self?.ingest(category: category, message: message)
        }
    }

    /// After the playback stores exist.
    func attach(_ sources: DiagSources) {
        guard log.channelEnabled else { return }
        install()
        self.sources = sources
        observePlaying()
        startLoop()
        activate(reason: "launch")
    }

    /// The owner flipped Remote telemetry (DiagLog mirrors the setting).
    func telemetryChanged() {
        guard sources != nil else { return }
        if live { activate(reason: "telemetry-on") }
    }

    func scenePhaseChanged(_ newPhase: ScenePhase) {
        guard log.channelEnabled else { return }
        switch newPhase {
        case .active:
            phase = "active"
            log.runMarker.set(phase: .active, playing: currentlyPlaying)
            activate(reason: "foreground")
        case .background:
            phase = "background"
            log.runMarker.set(phase: .background, playing: currentlyPlaying)
        default:
            phase = "inactive"
        }
    }

    /// Orderly exit (⌘Q / willTerminate).
    func terminating() { log.markTerminated() }

    private func activate(reason: String) {
        guard live else { return }
        registerForPush()
        reportSuspectedKillIfNeeded()
        Task { await poll(reason: reason) }
    }

    private var currentlyPlaying: Bool { sources?.isPlaying() ?? false }

    // MARK: Log tap

    private func ingest(category: String, message: String) {
        tally.ingest(category: category, message: message)
        guard live else { return }
        let hit = DiagIncidentClassifier.classify(category: category, message: message)
        guard hit != nil || category == "error" else { return }
        // Never re-enter DiagLog.log from inside its own tap: hop off this call stack.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let hit { self.reportIncident(type: hit.type, context: hit.context, trigger: "[\(category)] \(String(message.prefix(160)))") }
            self.pollSoon(reason: hit.map { "incident:\($0.type.rawValue)" } ?? "error")
        }
    }

    // MARK: Playing observation (tail flush on stop + run-marker playing fact)

    private func observePlaying() {
        guard let sources else { return }
        let now = withObservationTracking { sources.isPlaying() } onChange: {
            Task { @MainActor [weak self] in self?.playingMayHaveChanged() }
        }
        if now != lastPlaying {
            lastPlaying = now
            if now {
                stopConfirm?.cancel(); stopConfirm = nil
                log.runMarker.set(playing: true)
            } else {
                confirmStop()
            }
        }
    }

    private func playingMayHaveChanged() { observePlaying() }

    /// Playback went quiet: hold a background window across the confirm delay (a backgrounded
    /// app is suspended seconds after audio stops), then — still stopped — mark the run marker
    /// and flush the tail before suspension.
    private func confirmStop() {
        stopConfirm?.cancel()
        guard log.channelEnabled else { return }
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.stopConfirmDelay)
            guard let self, !Task.isCancelled, !self.currentlyPlaying else { return }
            self.log.runMarker.set(playing: false)
            self.log.log("diag", "playback stopped phase=\(self.phase) — tail flush")
            _ = await self.log.flushAndWait()
        }
        stopConfirm = task
        DiagBackgroundWindow.run(name: "pdj-diag-stop") { await task.value }
    }

    // MARK: Request channel

    private func startLoop() {
        loop?.cancel()
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollInterval)
                guard let self, !Task.isCancelled else { return }
                if self.phase == "active" || self.currentlyPlaying {
                    await self.poll(reason: "timer")
                }
            }
        }
    }

    func pollSoon(reason: String) {
        guard live, Date().timeIntervalSince(lastTriggeredPoll) >= Self.triggeredPollMinInterval else { return }
        lastTriggeredPoll = Date()
        Task { await poll(reason: reason) }
    }

    @discardableResult
    func poll(reason: String) async -> [String] {
        guard live, let p = ensureProcessor() else { return [] }
        return await p.poll(reason: reason)
    }

    private func ensureProcessor() -> DiagRequestProcessor? {
        if let processor { return processor }
        let p = DiagRequestProcessor(
            store: DiagLogBackedStore(), device: log.deviceFolder,
            secret: { DiagLog.shared.currentCredentials?.secret },
            ledger: DiagDoneLedger(defaults: .standard),
            handler: { [weak self] req in await self?.answer(req) ?? DiagResponse(ok: false, data: .null, error: "gone") })
        p.log = { DiagLog.shared.log("diagreq", $0) }
        processor = p
        return p
    }

    /// Run one authenticated request. Every payload passes the matching allowlist.
    func answer(_ req: DiagRequest) async -> DiagResponse {
        func ok(_ o: [String: DiagValue], _ allow: Set<String>) -> DiagResponse {
            DiagResponse(ok: true, data: .object(DiagRedactor(allow: allow).redact(o)), error: nil)
        }
        switch req.requestType {
        case .flush:
            let n = await log.flushAndWait()
            return ok(["flushedLines": .int(n), "logKey": .string(log.currentObjectKey),
                       "uploadStatus": .string(log.uploadStatus.summary())], DiagAllowlist.flush)
        case .state:
            return ok(await stateSnapshot(), DiagAllowlist.state)
        case .settings:
            return ok(sources?.settings() ?? [:], DiagAllowlist.settings)
        case .history:
            let n = min(max(req.intArg("n") ?? 50, 1), 500)
            let events = sources?.history(n) ?? []
            return ok(["count": .int(events.count), "events": .array(events),
                       "log": .from(log.recentLines(limit: n, categories: Self.historyCategories))],
                      DiagAllowlist.history)
        case .storage:
            return ok(sources?.storage() ?? [:], DiagAllowlist.storage)
        case .verbose:
            let lane = req.stringArg("lane") ?? "*"
            guard DiagRequestAuth.isValidId(lane) || lane == "*" else {
                return DiagResponse(ok: false, data: .null, error: "bad lane")
            }
            let minutes = min(max(req.intArg("minutes") ?? 15, 1), 180)
            let until = log.setVerbose(lane: lane, minutes: minutes)
            let lanes = log.activeVerboseLanes().map { "\($0.key)@\($0.value)" }.sorted()
            return ok(["lane": .string(lane), "minutes": .int(minutes),
                       "until": .string(ISO8601DateFormatter().string(from: until)),
                       "activeLanes": .from(lanes)], DiagAllowlist.verbose)
        case .deadair:
            let days = min(max(req.intArg("days") ?? 7, 1), 60)
            return ok(["session": deadAirSession(),
                       "days": .array(sources?.deadAirDays(days) ?? []),
                       "log": .from(log.recentLines(limit: 200, categories: ["deadair"]))],
                      DiagAllowlist.deadair)
        case nil:
            return DiagResponse(ok: false, data: .null, error: "unknown type")
        }
    }

    private func deadAirSession() -> DiagValue {
        let live = sources?.deadAirLive()
        return tally.sessionValue(liveTotalS: live?.totalS, liveActiveS: live?.activeS)
    }

    /// `deadAir` block: this session + today (DeadAirMeter).
    private func deadAirBlock() -> DiagValue {
        .object(["session": deadAirSession(), "today": sources?.deadAirDays(1).first ?? .object([:])])
    }

    func stateSnapshot() async -> [String: DiagValue] {
        var s = await sources?.state() ?? [:]
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        s["app"] = .object([
            "build": .string(build), "platform": .string(log.deviceFolder.split(separator: "-").first.map(String.init) ?? "?"),
            "phase": .string(phase), "uptimeS": .int(Int(Date().timeIntervalSince(launchedAt))),
            "telemetry": .bool(log.telemetryEnabled),
            "verboseLanes": .from(log.activeVerboseLanes().map { "\($0.key)@\($0.value)" }.sorted()),
            "diagStatus": .string(log.uploadStatus.summary()), "logKey": .string(log.currentObjectKey),
            "previousRun": .string(previousRunText),
        ])
        s["deadAir"] = deadAirBlock()
        return s
    }

    private var previousRunText: String {
        guard let p = log.previousRun else { return "none" }
        return p.summaryLine(verdict: log.previousRunVerdict)
    }

    // MARK: Incidents

    func reportIncident(type: IncidentType, context: [String: String], trigger: String) {
        guard live, limiter.admit(type, now: Date()) else { return }
        log.log("incident", "type=\(type.rawValue) trigger=\(trigger.prefix(120))")
        DiagBackgroundWindow.run(name: "pdj-diag-incident") { [weak self] in
            await self?.uploadIncident(type: type, context: context, trigger: trigger)
        }
    }

    private func uploadIncident(type: IncidentType, context: [String: String], trigger: String) async {
        let now = Date()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        let events = sources?.history(25) ?? []
        let bundle: [String: DiagValue] = [
            "type": .string(type.rawValue),
            "at": .string(ISO8601DateFormatter().string(from: now)),
            "device": .string(log.deviceFolder), "build": .string(build),
            "trigger": .string(trigger),
            "context": .object(context.mapValues(DiagValue.string)),
            "state": .object(await stateSnapshot()),
            "history": .object(["count": .int(events.count), "events": .array(events)]),
            "deadAir": deadAirBlock(),
            "recentLog": .from(log.recentLines(limit: 120)),
        ]
        let redacted = DiagRedactor(allow: DiagAllowlist.incident).redact(bundle)
        let key = "diag/\(log.deviceFolder)/incident-\(DiagRequestProcessor.stamp(now.timeIntervalSince1970 * 1000))-\(type.slug).json"
        let outcome = await log.putObject(key: key, body: DiagValue.object(redacted).jsonData(pretty: true))
        log.log("incident", "uploaded type=\(type.rawValue) ok=\(outcome == .ok ? 1 : 0)\(outcome.errorText.map { " err=\($0)" } ?? "")")
        _ = await log.flushAndWait()
    }

    private func reportSuspectedKillIfNeeded() {
        guard !suspectedKillReported, case .suspectedKill(let why) = log.previousRunVerdict else { return }
        suspectedKillReported = true
        guard DiagRunMarker.suspectedKillIsIncident(log.previousRun) else {
            log.log("incident", "skipped type=suspected-kill reason=not-playing")
            return
        }
        reportIncident(type: .suspectedKill,
                       context: ["reason": why, "previousRun": previousRunText],
                       trigger: "launch")
    }

    // MARK: Silent push

    /// Register for (silent) remote notifications — no user prompt is involved for
    /// content-available pushes. Gated on `live`, so App Store builds never register here.
    private var pushRegistered = false
    private func registerForPush() {
        guard live, !pushRegistered else { return }
        pushRegistered = true
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #elseif os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    /// The APNs token (PushRegistrationService fans it out). Uploaded so the CLI can address
    /// this install: `diag/<device>/apns-token.json` (re-uploaded every launch — `diag/` objects
    /// expire after 14 days).
    func apnsToken(_ hex: String) {
        guard live else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        let doc: DiagValue = .object([
            "token": .string(hex), "env": .string(env),
            "topic": .string(Bundle.main.bundleIdentifier ?? "com.levi.pocketdj"),
            "device": .string(log.deviceFolder),
            "build": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"),
            "updatedAt": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        let key = "diag/\(log.deviceFolder)/apns-token.json"
        Task {
            let outcome = await log.putObject(key: key, body: doc.jsonData(pretty: true))
            log.log("diagreq", "apns token uploaded env=\(env) ok=\(outcome == .ok ? 1 : 0)")
        }
    }

    /// A content-available push: `{"aps":{"content-available":1}, "pdjDiag":"state",
    /// "pdjReq":{"payload":…, "sig":…}}`. A SIGNED `pdjReq` is answered directly; anything else
    /// (unsigned, bad MAC) only triggers an inbox poll — never a direct upload. Returns whether
    /// a request was answered.
    func handlePush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard userInfo["pdjDiag"] != nil, live, let p = ensureProcessor() else { return false }
        log.log("diagreq", "silent push received phase=\(phase)")
        var answered = false
        if let req = userInfo["pdjReq"] as? [String: Any],
           let payload = req["payload"] as? String, let sig = req["sig"] as? String {
            if case .answered = await p.handle(SignedDiagRequest(payload: payload, sig: sig), via: "push") {
                answered = true
            }
        }
        let fromInbox = await p.poll(reason: "push")
        _ = await log.flushAndWait()
        return answered || !fromInbox.isEmpty
    }
}

/// `DiagObjectStore` over DiagLog's live key + bucket (re-read per call, so a key adopted or
/// rotated mid-session is picked up).
struct DiagLogBackedStore: DiagObjectStore {
    func get(key: String, etag: String?) async -> DiagGetResult {
        guard let creds = await MainActor.run(body: { DiagLog.shared.currentCredentials }) else {
            return .failed("no diag key")
        }
        return await DiagLog.liveStore(creds).get(key: key, etag: etag)
    }

    func put(key: String, body: Data) async -> DiagLog.UploadOutcome {
        await DiagLog.shared.putObject(key: key, body: body)
    }
}
