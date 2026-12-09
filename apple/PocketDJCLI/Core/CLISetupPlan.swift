import Foundation

// ============================================================================
// MARK: - What is still pending, and the minimal human action (pure)
// ============================================================================
//
// Automation can do everything except two things macOS and the account make a person do. This
// plan says exactly which, with the command to run. It backs `pocketdj setup`, the `setup` block of
// `status`, the offline `status` answer, and the MCP `instructions` text.

enum CLILinkState: String, Equatable {
    case notInstalled, installed, outOfDate, dangling, foreign
}

struct CLISetupFacts: Equatable {
    var accessEnabled: Bool
    var userDisabledAt: Double?
    var linkState: CLILinkState
    /// `authorized` / `denied` / `restricted` / `notDetermined`; nil when the app did not answer.
    var appleMusicAuthorization: String?
    var canPlayCatalog: Bool?
    /// nil when unknown (no app answer). False means first-run setup is unfinished.
    var onboardingComplete: Bool?
    var consoleSession: Bool?
    var screenLocked: Bool?
    /// `<app>` (the enclosing PocketDJ.app) and the tool path, for the printed commands.
    var appURL: URL
    var cliURL: URL
}

struct CLISetupStep: Equatable {
    let id: String
    let done: Bool
    /// A person must act (a click, a System Settings toggle, finishing onboarding, an account fact).
    let human: Bool
    /// Optional steps are reported but never block `pending`.
    let optional: Bool
    let command: String?
    let action: String
}

enum CLISetupPlan {
    static let authorizeMusicCommand = "pocketdj app authorize-music"

    static func steps(_ f: CLISetupFacts) -> [CLISetupStep] {
        var out: [CLISetupStep] = []

        let disabledByPerson = f.userDisabledAt != nil && !f.accessEnabled
        out.append(CLISetupStep(
            id: "cli_access", done: f.accessEnabled, human: disabledByPerson, optional: false,
            command: f.accessEnabled || disabledByPerson ? nil : CLIInstallCommands.enableCommand(app: f.appURL),
            action: f.accessEnabled ? "command-line control is on"
                : disabledByPerson
                ? "a person turned command-line control off in PocketDJ Settings; turn it on there (Settings > Command-Line Tool)"
                : "turn on command-line control (no UI needed; run the command)"))

        out.append(CLISetupStep(
            id: "cli_link", done: f.linkState == .installed, human: false, optional: true,
            command: f.linkState == .installed ? nil : CLIInstallCommands.linkCommand(cli: f.cliURL),
            action: f.linkState == .installed ? "pocketdj is on ~/.local/bin"
                : "link pocketdj into ~/.local/bin (optional: Claude can use the full tool path)"))

        switch f.appleMusicAuthorization {
        case "authorized"?:
            out.append(CLISetupStep(id: "apple_music_authorization", done: true, human: false, optional: false,
                                    command: nil, action: "Apple Music is authorized"))
        case "notDetermined"?:
            out.append(CLISetupStep(
                id: "apple_music_authorization", done: false, human: true, optional: false,
                command: authorizeMusicCommand,
                action: "one click, required by macOS: someone at the Mac runs `\(authorizeMusicCommand)` "
                    + "(from a logged-in, unlocked console session) and clicks Allow on "
                    + "\"PocketDJ would like to access Apple Music\". No command can grant this; "
                    + "a user-installed profile cannot pre-grant it (only MDM can)."))
        case "denied"?, "restricted"?:
            out.append(CLISetupStep(
                id: "apple_music_denied", done: false, human: true, optional: false, command: nil,
                action: "System Settings > Privacy & Security > Media & Apple Music: turn on PocketDJ"))
        default:
            out.append(CLISetupStep(id: "apple_music_authorization", done: false, human: false, optional: false,
                                    command: "pocketdj status",
                                    action: "PocketDJ did not answer; open it (or run `pocketdj status`) to check Apple Music"))
        }

        if f.appleMusicAuthorization == "authorized" || f.canPlayCatalog != nil {
            out.append(CLISetupStep(
                id: "subscription", done: f.canPlayCatalog == true, human: true, optional: false, command: nil,
                action: "an active Apple Music subscription is needed to play the catalog (an account fact)"))
        }
        if let onboarding = f.onboardingComplete {
            out.append(CLISetupStep(
                id: "onboarding", done: onboarding, human: true, optional: false, command: nil,
                action: "finish first-run setup in PocketDJ once (not bypassed: it keeps the cloud restore intact)"))
        }
        return out
    }

    static func pending(_ f: CLISetupFacts) -> [CLISetupStep] {
        steps(f).filter { !$0.done && !$0.optional }
    }

    /// `{steps:[{id, done, human, optional, command?, action}]}`
    static func json(_ f: CLISetupFacts) -> CLIJSONValue {
        .object(["steps": .array(steps(f).map { s in
            var o: [String: CLIJSONValue] = [
                "id": .string(s.id), "done": .bool(s.done), "human": .bool(s.human),
                "optional": .bool(s.optional), "action": .string(s.action),
            ]
            if let c = s.command { o["command"] = .string(c) }
            return .object(o)
        })])
    }

    /// Short text for the MCP `instructions`: what is pending, with exact commands.
    static func instructions(_ f: CLISetupFacts) -> String {
        let todo = pending(f)
        guard !todo.isEmpty else { return "PocketDJ is set up for command-line control." }
        var lines = ["PocketDJ setup is incomplete:"]
        for s in todo {
            lines.append("- \(s.action)" + (s.human ? " [needs a person]" : ""))
            if let c = s.command, !s.human { lines.append("    run: \(c)") }
        }
        return lines.joined(separator: "\n")
    }
}

/// Reads the link state the tool can see from its own sandbox (`~/.local/bin/pocketdj`).
enum CLILinkProbe {
    static func state(link: URL, cliTarget: URL, fileManager fm: FileManager = .default) -> CLILinkState {
        guard let attrs = try? fm.attributesOfItem(atPath: link.path) else { return .notInstalled }
        guard attrs[.type] as? FileAttributeType == .typeSymbolicLink,
              let dest = try? fm.destinationOfSymbolicLink(atPath: link.path) else { return .foreign }
        let absolute = dest.hasPrefix("/") ? dest
            : URL(fileURLWithPath: link.deletingLastPathComponent().path + "/" + dest).standardized.path
        guard absolute.hasSuffix("/Contents/Helpers/pocketdj") else { return .foreign }
        let exists = fm.fileExists(atPath: absolute)
        if absolute == cliTarget.standardized.path { return exists ? .installed : .dangling }
        return exists ? .outOfDate : .dangling
    }
}
