import Foundation

/// `pocketdj app open` — bring the full app forward on a tab (needs a GUI session).
enum AppOpenCommand: CLICommand {
    static let path = ["app", "open"]
    static let summary = "bring PocketDJ forward on a tab (needs a logged-in GUI session)"
    static let usage = "pocketdj app open [--tab browser|history|playlists|mix|producer|jukebox|games|settings]"
    static let needsFullApp = true
    static let options: [CLIOptionSpec] = [
        .init("tab", .value, "which section to show", schema: .enumeration(AppTab.allCases.map(\.rawValue))),
    ]
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let tab = inv.value("tab") ?? AppTab.browser.rawValue
        guard AppTab(rawValue: tab) != nil else { throw CLIUsageError("--tab must be one of \(AppTab.allCases.map(\.rawValue).joined(separator: ", "))") }
        return CLIRequest(command: wireCommand, args: ["tab": .string(tab)])
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        return d["activated"]?.boolValue == true ? "opened \(ControlArgs.text(d["tab"]))"
            : "PocketDJ is running but could not be brought forward (\(ControlArgs.text(d["consoleSession"]).isEmpty ? "no GUI session" : "no GUI session: " + ControlArgs.text(d["consoleSession"])))"
    }
}

/// The tabs `app open` knows. The raw values are the wire names.
enum AppTab: String, CaseIterable {
    case browser, history, playlists, mix, producer, jukebox, games, settings
}

/// `pocketdj app quit` — quit PocketDJ. Refuses while audio plays unless `--force`.
enum AppQuitCommand: CLICommand {
    static let path = ["app", "quit"]
    static let summary = "quit PocketDJ (refuses while audio plays unless --force)"
    static let usage = "pocketdj app quit [--force]"
    static let options: [CLIOptionSpec] = [.init("force", .flag, "quit even while audio plays")]
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand, args: ["force": .bool(inv.flag("force"))])
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        return d["quitting"]?.boolValue == true ? "quitting PocketDJ" : "not quitting"
    }
}

/// `pocketdj app authorize-music` — raise the Apple Music prompt in the full app. The one step that
/// needs a person: the prompt is an Allow click on the console (see docs §13).
enum AppAuthorizeMusicCommand: CLICommand {
    static let path = ["app", "authorize-music"]
    static let summary = "ask macOS for Apple Music access (the prompt needs one click at the Mac)"
    static let needsFullApp = true
    static let idempotent = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand)
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let state = ControlArgs.text(d["authorization"])
        return "authorization: \(state)" + (d["prompted"]?.boolValue == true
            ? "\nthe macOS prompt was raised; someone at the Mac must click Allow" : "")
    }
}
