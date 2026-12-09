#if os(macOS)
import Foundation
import MusicKit
import os

/// Process-level wiring for the `pocketdj` agent: where the channel lives, whether CLI access is
/// enabled, the headless-launch handshake, and the one shared server instance.
///
/// Both run modes use it — the full app (`startForFullApp`, from `PocketDJApp.init`) and the
/// window-less agent (`CLIAgentHeadless`) — so the CLI works against either.
@MainActor
enum CLIAgentBootstrap {

    /// U4: whether a scene-less accessory process can run MusicKit `MusicDataRequest`. Flip to
    /// false and a CLI-requested launch starts the FULL app hidden instead (the request file is
    /// still consumed). Unverifiable without a signed build + an authorized account; see the doc.
    static let headlessSupported = true

    static let agentFlag = "--pocketdj-agent"
    /// Passed by the headless agent when it hands over to a normal instance. Arguments work here
    /// because the app itself is the caller (a sandboxed tool cannot pass any). Forces the normal UI
    /// WITHOUT touching `headless-request`, so a request written by a concurrent CLI call cannot
    /// bounce the new instance straight back into headless mode.
    static let uiFlag = "--pocketdj-ui"
    static let idleExitSeconds: TimeInterval = 90
    /// How long a headless agent that is quitting/handing over waits for requests already in flight.
    static let drainSeconds: TimeInterval = 20
    private static let log = Logger(subsystem: "com.levi.pocketdj", category: "cli-agent")

    private(set) static var server: CLIAgentServer?
    private(set) static var mode = "app"
    private static var retryTask: Task<Void, Never>?
    static var onActivity: (() -> Void)?
    /// Rip-server config source for `status` (the full app wires SettingsStore; headless reads defaults).
    static var ripConfig: () -> CLIAppleMusicService.RipServerTarget? = { RipConfigReader.fromDefaults() }

    // MARK: Paths

    /// The group container: the OS-issued path when sandboxed, otherwise the same path derived
    /// from the REAL home (never calls containerURL(forSecurityApplicationGroupIdentifier:) when
    /// unsandboxed — an ad-hoc build would trip the "access data from other apps" prompt).
    nonisolated static func groupDirectory() -> URL {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil,
           let u = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: CLIChannelPaths.groupIdentifier) {
            return u
        }
        return CLIChannelPaths.directory(home: realHome())
    }

    nonisolated static func realHome() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir)) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    // MARK: Enablement (enabled.json is the cross-process truth; the CLI reads it)

    nonisolated static func isEnabled(in dir: URL = groupDirectory()) -> Bool {
        (try? Data(contentsOf: CLIChannelPaths.enabledFile(in: dir)))
            .flatMap { try? JSONDecoder().decode(CLIEnabledState.self, from: $0) }?.enabled ?? false
    }

    nonisolated static func writeEnabled(_ on: Bool, in dir: URL = groupDirectory()) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let state = CLIEnabledState(enabled: on, updatedAt: Date().timeIntervalSince1970,
                                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: CLIChannelPaths.enabledFile(in: dir), options: .atomic)
        }
    }

    // MARK: Headless handshake

    enum LaunchMode: Equatable { case normal, headless, exitQuietly }

    /// Decide at process start. `--pocketdj-agent` or a fresh `headless-request` file asks for the
    /// agent; both are honoured only while CLI access is enabled (otherwise the process exits
    /// quietly rather than opening a surprise full UI). The request file is consumed ATOMICALLY
    /// (rename-then-read) so two launches can't both claim it.
    nonisolated static func launchMode(argv: [String], in dir: URL = groupDirectory(), now: Date = Date()) -> LaunchMode {
        if argv.contains(uiFlag) { return .normal }
        let flagged = argv.contains(agentFlag)
        let requested = consumeHeadlessRequest(in: dir, now: now)
        guard flagged || requested else { return .normal }
        guard isEnabled(in: dir) else { return .exitQuietly }
        // U4 fallback: with headless unsupported the request still launches the FULL app (hidden).
        return headlessSupported ? .headless : .normal
    }

    nonisolated static func consumeHeadlessRequest(in dir: URL, now: Date) -> Bool {
        let req = CLIChannelPaths.headlessRequest(in: dir)
        let claimed = dir.appendingPathComponent("headless-request.claimed.\(getpid())")
        guard rename(req.path, claimed.path) == 0 else { return false }
        defer { try? FileManager.default.removeItem(at: claimed) }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: claimed.path),
              let mtime = attrs[.modificationDate] as? Date else { return false }
        return now.timeIntervalSince(mtime) < CLIChannelPaths.headlessRequestFreshness && mtime <= now.addingTimeInterval(2)
    }

    // MARK: Server lifecycle

    static func startForFullApp(enabled: Bool) {
        mode = "app"
        writeEnabled(enabled)
        if enabled { startServer() }
    }

    /// Toggle from Settings: publishes enabled.json first, then starts/stops the listener.
    static func setEnabled(_ on: Bool) {
        writeEnabled(on)
        if on { startServer() } else { stopServer() }
    }

    static func startServer(mode newMode: String? = nil) {
        if let newMode { mode = newMode }
        guard server?.isRunning != true else { return }
        if case .lockHeld = attemptStart() { scheduleLockRetry() }
    }

    private enum StartResult { case started, lockHeld, failed }

    private static func attemptStart() -> StartResult {
        let router = CLIAgentRouter(info: CLIAgentInfo(
            version: CLIAppleMusicService.agentBuild.version, build: CLIAppleMusicService.agentBuild.build, mode: mode))
        registerHandlers(on: router)
        let verifier = CLIPeerVerifier.forThisApp()
        let srv = CLIAgentServer(directory: groupDirectory(), router: router,
                                 verifier: { verifier.verify(fd: $0) },
                                 peerStamp: { CLIPeerVerifier.peerToken(fd: $0) },
                                 onActivity: { Task { @MainActor in CLIAgentBootstrap.onActivity?() } })
        do {
            try srv.start()
            server = srv
            retryTask?.cancel(); retryTask = nil
            log.info("agent server started (\(mode, privacy: .public))")
            return .started
        } catch CLIAgentServer.StartError.lockHeld {
            return .lockHeld
        } catch {
            log.error("agent server failed to start: \(String(describing: error), privacy: .public)")
            return .failed
        }
    }

    /// Another PocketDJ process owns the channel (e.g. a headless agent that is about to hand over
    /// after the user opened the app). Keep retrying until it frees, or access is turned off, or the
    /// server is stopped: giving up would leave a running app that never answers the CLI.
    private static func scheduleLockRetry() {
        guard retryTask == nil else { return }
        log.notice("agent lock held; retrying")
        retryTask = Task { @MainActor in
            var tries = 0
            while !Task.isCancelled {
                // 1 s while a hand-over is likely, then back off to 5 s.
                try? await Task.sleep(nanoseconds: tries < 30 ? 1_000_000_000 : 5_000_000_000)
                tries += 1
                if Task.isCancelled || !isEnabled() { break }
                if server?.isRunning == true { break }
                if case .lockHeld = attemptStart() { continue }
                break
            }
            if !Task.isCancelled { retryTask = nil }
        }
    }

    static func stopServer() {
        retryTask?.cancel(); retryTask = nil
        server?.stop(); server = nil
    }

    // MARK: Handlers

    static func registerHandlers(on router: CLIAgentRouter) {
        let service = CLIAppleMusicService(sender: MusicDataRequestSender(), environment: liveEnvironment())
        router.register("version") { req in
            .success(id: req.id, data: .object(["protocol": .int(CLIProtocol.version)]))
        }
        router.register("status") { await service.status($0) }
        router.register("library.add") { await service.add($0) }
        router.register("library.has") { await service.has($0) }
        router.register("search") { await service.search($0) }
        // Future commands (rip, export, collections, playback) register here.
    }

    static func liveEnvironment() -> CLIAppleMusicService.Environment {
        CLIAppleMusicService.Environment(
            appleMusicEnabled: { AppleMusicCredentials.isEnabled },
            authorization: {
                switch MusicAuthorization.currentStatus {
                case .authorized: return "authorized"
                case .denied: return "denied"
                case .restricted: return "restricted"
                case .notDetermined: return "notDetermined"
                @unknown default: return "unknown"
                }
            },
            canPlayCatalog: { (try? await MusicSubscription.current)?.canPlayCatalogContent ?? false },
            ripServer: { ripConfig() },
            ripHealth: { url, token in
                switch await RipServerService.health(urlString: url, token: token) {
                case .success: return (true, true)
                case .failure(let e):
                    // A 4xx/5xx still proves something answered; a transport error does not.
                    let reachable = (e as? URLError)?.code == .badServerResponse
                    return (reachable, false)
                }
            },
            agentMode: { mode })
    }
}

/// Reads the configured rip server out of the app's own UserDefaults (headless mode has no
/// `SettingsStore`). Best-effort and read-only; the token is only ever forwarded to the health
/// check, never reported.
enum RipConfigReader {
    static func fromDefaults(_ defaults: UserDefaults = .standard) -> CLIAppleMusicService.RipServerTarget? {
        guard let data = defaults.data(forKey: "pdj.settings.v1"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = obj["ripServerURL"] as? String,
              !url.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return .init(url: url, token: obj["ripToken"] as? String ?? "")
    }
}
#endif
