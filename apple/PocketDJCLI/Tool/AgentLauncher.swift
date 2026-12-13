import AppKit
import Foundation

/// Starts the PocketDJ agent when nothing is listening.
///
/// The tool is sandboxed, and a sandboxed caller cannot pass launch arguments, so the request
/// travels as a FRESH `headless-request` file in the shared group container; the app consumes it
/// atomically at startup (see CLIAgentBootstrap). Launch is hidden and non-activating.
enum AgentLauncher {
    /// The app this tool is embedded in (`<app>/Contents/Helpers/pocketdj` → `<app>`), or nil —
    /// never the bundle-id fallback (it is the trust anchor for `CLIAgentTrust`).
    static func enclosingApp() -> URL? {
        if let exe = realExecutablePath() {
            let u = URL(fileURLWithPath: exe)
            if u.deletingLastPathComponent().lastPathComponent == "Helpers",
               u.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Contents" {
                return u.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            }
        }
        return nil
    }

    /// Where to launch from: the enclosing app, else whatever LaunchServices knows for the bundle id
    /// (a tool copied elsewhere).
    static func appURL() -> URL? {
        enclosingApp() ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.levi.pocketdj")
    }

    static func realExecutablePath() -> String? {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var buf = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(buf, &resolved) != nil ? String(cString: resolved) : String(cString: buf)
    }

    /// Whether a PocketDJ process (full app or headless agent) is already alive. Asking
    /// LaunchServices to "open" a running app does NOT start a second instance — it sends a reopen
    /// event, which the headless agent treats as "the user opened the app" and hands over (killing
    /// in-flight requests), and which hides a running full app's windows. So a live instance is
    /// only ever WAITED for, never re-opened.
    static func isAppRunning(_ lookup: (String) -> [NSRunningApplication] = {
        NSRunningApplication.runningApplications(withBundleIdentifier: $0) }) -> Bool {
        !CLILaunchPolicy.shouldOpenApp(runningInstances: lookup("com.levi.pocketdj").filter { !$0.isTerminated }.count)
    }

    /// Returns nil on success, or a human reason. A no-op (nil) when PocketDJ is already running:
    /// the caller just keeps polling the socket.
    /// `headless` asks for the window-less agent; `app` asks for the full app (a commands that needs
    /// windows, stores or playback). Both are hidden and non-activating.
    enum Mode: Equatable { case headless, app }

    static func launch(groupDir: URL, timeout: TimeInterval, mode: Mode = .headless) -> String? {
        if isAppRunning() { return nil }
        guard let app = appURL() else { return "PocketDJ.app could not be located" }
        let req = mode == .app ? CLIChannelPaths.appRequest(in: groupDir) : CLIChannelPaths.headlessRequest(in: groupDir)
        do { try Data(String(Date().timeIntervalSince1970).utf8).write(to: req, options: .atomic) }
        catch { return "cannot write the launch request (\(error.localizedDescription))" }

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.hides = true
        cfg.addsToRecentItems = false
        // The completion handler is delivered through the MAIN queue, so the main thread must keep
        // spinning its run loop while we wait (blocking it on a semaphore starves the callback — seen
        // from the sandboxed tool, where the app launched but the wait timed out). A missing callback
        // is NOT a failure: the app may well be starting, and the caller polls the socket anyway.
        final class Box: @unchecked Sendable { var done = false; var failure: String? }
        let box = Box()
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { _, err in
            box.failure = err?.localizedDescription
            box.done = true
        }
        let limit = Date().addingTimeInterval(min(timeout, 8))
        while !box.done && Date() < limit { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
        return box.failure
    }
}
