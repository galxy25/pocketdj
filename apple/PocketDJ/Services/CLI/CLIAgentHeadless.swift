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
            guard CLIAgentBootstrap.isEnabled(), CLIAgentBootstrap.server?.isRunning == true else {
                NSApp.terminate(nil)
                return
            }
            let busy = (CLIAgentBootstrap.server?.activeConnections ?? 0) > 0
            if busy { lastActivity = Date(); return }
            if Date().timeIntervalSince(lastActivity) > CLIAgentBootstrap.idleExitSeconds { NSApp.terminate(nil) }
        }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
            relaunchNormally(urls: [])
            return false
        }

        func application(_ application: NSApplication, open urls: [URL]) {
            relaunchNormally(urls: urls)
        }

        func applicationWillTerminate(_ notification: Notification) {
            CLIAgentBootstrap.stopServer()
        }

        private func relaunchNormally(urls: [URL]) {
            // Release the channel BEFORE the new instance starts so it can bind immediately.
            CLIAgentBootstrap.stopServer()
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.createsNewApplicationInstance = true
            cfg.activates = true
            let app = Bundle.main.bundleURL
            let finish: (NSRunningApplication?, Error?) -> Void = { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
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
