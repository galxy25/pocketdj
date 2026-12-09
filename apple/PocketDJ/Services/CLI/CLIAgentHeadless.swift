#if os(macOS)
import AppKit
import Foundation

/// The window-less agent: `NSApplication` with the `.accessory` policy, no SwiftUI scene, no stores
/// — only the agent server and MusicKit. Exits after `idleExitSeconds` with no connections.
///
/// If the user opens the app while this process is alive (Dock/Finder/`open`), it hands over: a
/// NORMAL instance is launched (`createsNewApplicationInstance`), URLs are forwarded, and this
/// process exits — the new instance retries the agent lock until we have released it.
@MainActor
enum CLIAgentHeadless {
    private static var delegate: HeadlessDelegate?

    /// Hand over to the full app (the `app_required` stub). Returns false when it cannot start
    /// (no live headless delegate, or already leaving); the tool then stops with exit 3.
    static func handOver(activates: Bool, hides: Bool) -> Bool {
        guard let d = delegate, !d.isLeaving else { return false }
        d.relaunchNormally(urls: [], activates: activates, hides: hides)
        return true
    }

    /// `app quit` in headless mode: stop accepting, drain, exit.
    static func quitWhenDrained() { delegate?.terminateWhenDrained() }

    static func run() -> Never {
        let app = NSApplication.shared
        let d = HeadlessDelegate()
        delegate = d
        app.delegate = d
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }

    @MainActor
    final class HeadlessDelegate: NSObject, NSApplicationDelegate {
        private var lastActivity = Date()
        private var timer: Timer?

        func applicationDidFinishLaunching(_ notification: Notification) {
            CLIAgentBootstrap.onActivity = { [weak self] in self?.lastActivity = Date() }
            CLIAgentBootstrap.startServer(mode: "headless")
            timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        }

        private func tick() {
            // Access switched off (enabled.json is the cross-process truth), or the server never
            // came up / died: there is nothing left for this process to do.
            guard !leaving else { return }
            guard CLIAgentBootstrap.isEnabled(), CLIAgentBootstrap.server?.isRunning == true else {
                terminateWhenDrained()
                return
            }
            let busy = (CLIAgentBootstrap.server?.activeConnections ?? 0) > 0
            if busy { lastActivity = Date(); return }
            // A connection mid-verification is not activity (an unverified peer must not keep us
            // alive), but exiting right under it would drop a request that is about to start.
            if (CLIAgentBootstrap.server?.pendingConnections ?? 0) > 0 { return }
            if Date().timeIntervalSince(lastActivity) > CLIAgentBootstrap.idleExitSeconds { terminateWhenDrained() }
        }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
            // A reopen can be a CLI that raced us (it launched PocketDJ while we were still coming
            // up): that call leaves a FRESH `headless-request` behind. Consume it and stay put —
            // only a genuine user open (no fresh request) hands over to the full app.
            if CLIAgentBootstrap.consumeHeadlessRequest(in: CLIAgentBootstrap.groupDirectory(), now: Date()) {
                lastActivity = Date()
                return false
            }
            relaunchNormally(urls: [])
            return false
        }

        func application(_ application: NSApplication, open urls: [URL]) {
            relaunchNormally(urls: urls)
        }

        func applicationWillTerminate(_ notification: Notification) {
            CLIAgentBootstrap.stopServer()
        }

        private var leaving = false
        var isLeaving: Bool { leaving }

        /// Stop accepting, let requests already being served finish (bounded), then quit — so a
        /// quit/hand-over never turns an in-flight CLI request into an EOF.
        func terminateWhenDrained() {
            guard !leaving else { return }
            leaving = true
            let server = CLIAgentBootstrap.server
            CLIAgentBootstrap.stopServer()
            Task { @MainActor in
                _ = await server?.waitUntilDrained(timeout: CLIAgentBootstrap.drainSeconds)
                NSApp.terminate(nil)
            }
        }

        func relaunchNormally(urls: [URL], activates: Bool = true, hides: Bool = false) {
            guard !leaving else { return }
            leaving = true
            // Release the channel BEFORE the new instance starts so it can bind immediately; the
            // listener closes first, then in-flight requests are allowed to finish before we exit.
            let server = CLIAgentBootstrap.server
            CLIAgentBootstrap.stopServer()
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.createsNewApplicationInstance = true
            cfg.activates = activates
            cfg.hides = hides
            // Force the normal UI: do not let a fresh `headless-request` bounce us back to headless.
            cfg.arguments = [CLIAgentBootstrap.uiFlag]
            let app = Bundle.main.bundleURL
            let finish: (NSRunningApplication?, Error?) -> Void = { _, _ in
                Task { @MainActor in
                    _ = await server?.waitUntilDrained(timeout: CLIAgentBootstrap.drainSeconds)
                    NSApp.terminate(nil)
                }
            }
            if urls.isEmpty {
                NSWorkspace.shared.openApplication(at: app, configuration: cfg, completionHandler: finish)
            } else {
                NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: cfg, completionHandler: finish)
            }
        }
    }
}
#endif
