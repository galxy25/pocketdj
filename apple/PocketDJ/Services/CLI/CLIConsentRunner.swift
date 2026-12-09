#if os(macOS)
import Foundation
import os

/// The headless consent bootstrap (docs §13). Runs in the app binary BEFORE SwiftUI, when the app is
/// started with one of the consent flags, and never creates an NSApplication. It prints one JSON
/// object on stdout and exits: 0 for enable/disable/status, 5 when refused.
///
/// WHAT THIS IS, HONESTLY: a Terminal enable is available to ANY process that runs as this user and can
/// execute the app binary. That is the same boundary as every other same-user tool, and it is what lets
/// an unattended Mac be set up. It is NOT proof that a person consented, so the run leaves a visible
/// trace: a "turned on from Terminal" marker that Settings shows until someone acknowledges it, and a
/// Settings toggle that a person can flip back at any time. A person's OFF in Settings always blocks it.
///
/// Why an argument and not a URL, an App Intent or a file: an argument can only be supplied by a
/// process running as this user (the sandboxed `pocketdj` tool cannot pass one). A `pocketdj://` URL
/// arrives as an Apple Event, and a Shortcut or Siri request is not a shell. See `CLIConsent`.
enum CLIConsentRunner {

    private static let log = Logger(subsystem: "com.levi.pocketdj", category: "cli-consent")

    /// What the run printed and did.
    struct Outcome: Equatable {
        let exitCode: Int32
        let json: [String: CLIJSONValue]
        /// True when access was switched (the running full app must re-read the defaults).
        let accessChanged: Bool
    }

    /// Exits the process when a consent flag is present; returns otherwise (every normal launch).
    static func runIfRequested(argv: [String]) {
        guard argv.contains(where: { CLIConsent.flags.contains($0) }) else { return }
        let outcome = perform(argv: argv, defaults: SettingsStore.launchDefaults(),
                              directory: CLIAgentBootstrap.groupDirectory(),
                              appURL: Bundle.main.bundleURL, now: Date().timeIntervalSince1970)
        emit(outcome.json)
        if outcome.accessChanged { CLIAgentBootstrap.postAccessChanged() }
        exit(outcome.exitCode)
    }

    /// The whole consent decision and its effects, with every input passed in (tests use an isolated
    /// defaults suite and a temporary group directory).
    static func perform(argv: [String], defaults: UserDefaults, directory: URL, appURL: URL, now: Double) -> Outcome {
        let state = CLIConsent.State(accessEnabled: defaults.bool(forKey: SettingsStore.cliAccessKey),
                                     userDisabledAt: SettingsStore.userDisabledAt(defaults))
        let cliURL = CLIInstaller.embeddedTool(in: appURL)

        switch CLIConsent.decide(argv: argv, state: state) {
        case .none:
            return Outcome(exitCode: 0, json: [:], accessChanged: false)
        case .refused(let reason):
            return Outcome(exitCode: 5, json: [
                "ok": .bool(false), "enabled": .bool(state.accessEnabled),
                "error": .object(["code": .string(CLIErrorCode.accessDisabled.rawValue), "message": .string(reason)]),
            ], accessChanged: false)
        case .status:
            return Outcome(exitCode: 0, json: statusObject(state: state, appURL: appURL), accessChanged: false)
        case .enable:
            defaults.set(true, forKey: SettingsStore.cliAccessKey)
            defaults.removeObject(forKey: SettingsStore.cliUserDisabledKey)
            defaults.set(CLIAccessSourceWire.terminal, forKey: SettingsStore.cliAccessSourceKey)
            defaults.set(now, forKey: SettingsStore.cliAccessSourceAtKey)
            defaults.set(now, forKey: SettingsStore.cliTerminalEnableUnseenKey)
            // The trace a person can find later: this line (Console, subsystem com.levi.pocketdj) and the
            // Settings notice that stays until acknowledged. The flag is not proof of a person's consent.
            log.notice("command-line control turned ON from a Terminal consent run; Settings notice pending")
            CLIAgentBootstrap.writeEnabled(true, in: directory, defaults: defaults)
            var o = statusObject(state: CLIConsent.State(accessEnabled: true, userDisabledAt: nil), appURL: appURL)
            o["source"] = .string(CLIAccessSourceWire.terminal)
            o["next"] = .array([.string(CLIInstallCommands.linkCommand(cli: cliURL))])
            return Outcome(exitCode: 0, json: o, accessChanged: true)
        case .disable:
            defaults.set(false, forKey: SettingsStore.cliAccessKey)
            log.notice("command-line control turned OFF from a Terminal consent run")
            defaults.set(CLIAccessSourceWire.terminal, forKey: SettingsStore.cliAccessSourceKey)
            defaults.set(now, forKey: SettingsStore.cliAccessSourceAtKey)
            CLIAgentBootstrap.writeEnabled(false, in: directory, defaults: defaults)
            return Outcome(exitCode: 0,
                           json: statusObject(state: CLIConsent.State(accessEnabled: false, userDisabledAt: state.userDisabledAt), appURL: appURL),
                           accessChanged: true)
        }
    }

    private enum CLIAccessSourceWire { static let terminal = "terminal" }

    private static func statusObject(state: CLIConsent.State, appURL: URL) -> [String: CLIJSONValue] {
        [
            "ok": .bool(true),
            "enabled": .bool(state.accessEnabled),
            "userDisabledAt": state.userDisabledAt.map { .double($0) } ?? .null,
            "enableCommand": .string(CLIInstallCommands.enableCommand(app: appURL)),
            "statusCommand": .string(CLIInstallCommands.statusCommand(app: appURL)),
        ]
    }

    private static func emit(_ obj: [String: CLIJSONValue]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = (try? enc.encode(CLIJSONValue.object(obj))) ?? Data("{\"ok\":false}".utf8)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
#endif
