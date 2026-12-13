import Foundation

// ============================================================================
// MARK: - Headless consent bootstrap (pure decision)
// ============================================================================
//
// Turning CLI access on normally happens in Settings (a person clicks a toggle). Automation needs a
// way that is still an explicit, local, user-scoped act. The decision is made from the app binary's
// own argv, which only a process running as this user can supply: a web page cannot (URL schemes
// arrive as Apple Events, never as arguments), and a sandboxed app of the same user cannot write
// this app's container. See docs/design/pocketdj-cli.md §13.

enum CLIConsent {
    static let enableFlag = "--pocketdj-enable-cli"
    static let disableFlag = "--pocketdj-disable-cli"
    static let statusFlag = "--pocketdj-cli-status"
    static let flags = [enableFlag, disableFlag, statusFlag]

    /// What the app currently records (the sandboxed app's own defaults).
    struct State: Equatable {
        var accessEnabled: Bool
        /// `pdj.cli.userDisabledAt` (seconds since 1970): a PERSON turned access off in Settings.
        var userDisabledAt: Double?
    }

    enum Decision: Equatable {
        /// No consent flag: launch the app normally.
        case none
        /// Turn access on (and publish it). Allowed until a person has decided in Settings.
        case enable
        /// Turn access off. Always honoured.
        case disable
        /// Read-only probe: print the state, change nothing.
        case status
        /// Refused; the reason is printed as JSON and the process exits 5.
        case refused(String)
    }

    static func decide(argv: [String], state: State) -> Decision {
        let present = argv.filter { flags.contains($0) }
        guard let flag = present.first else { return .none }
        guard present.count == 1 else { return .refused("pass only one of \(flags.joined(separator: ", "))") }
        switch flag {
        case enableFlag:
            if let t = state.userDisabledAt {
                let when = Date(timeIntervalSince1970: t)
                return .refused("command-line control was turned off in PocketDJ Settings on "
                                + "\(ISO8601DateFormatter().string(from: when)); only Settings can turn it back on")
            }
            return .enable
        case disableFlag:
            return .disable
        default:
            return .status
        }
    }
}
