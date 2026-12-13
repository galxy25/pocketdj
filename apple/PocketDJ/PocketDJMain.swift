import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The real process entry point. `PocketDJApp` lost its `@main` so that, on macOS, a launch that
/// the `pocketdj` command-line tool asked for (`--pocketdj-agent`, or a fresh `headless-request`
/// file in the shared group container) can run the WINDOW-LESS agent instead of building the whole
/// SwiftUI app and its stores. Every other launch — and every other platform — is exactly
/// `PocketDJApp.main()`.
@main
struct PocketDJMain {
    static func main() {
        #if os(macOS)
        // Consent flags (--pocketdj-enable-cli, …) run before anything else and exit by themselves.
        // Only an argument can reach here: URLs and Apple Events never do (see CLIConsentRunner).
        CLIConsentRunner.runIfRequested(argv: Array(CommandLine.arguments.dropFirst()))
        // UI tests / fixture runs never take the agent path.
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil {
            let mode = MainActor.assumeIsolated {
                CLIAgentBootstrap.launchMode(argv: Array(CommandLine.arguments.dropFirst()))
            }
            switch mode {
            case .headless: MainActor.assumeIsolated { CLIAgentHeadless.run() }
            case .exitQuietly: exit(0)
            case .normal: break
            }
        }
        #endif
        PocketDJApp.main()
    }
}
