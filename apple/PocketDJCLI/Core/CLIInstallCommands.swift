import Foundation

// ============================================================================
// MARK: - Shell one-liners the user (or an automation shell) runs (pure)
// ============================================================================
//
// Both commands run from an UNSANDBOXED shell, because the sandboxed app cannot write `~/.local/bin`
// and the consent flag must be an argument to the app binary. The same text is printed by
// `pocketdj setup`, by `status`, and by the MCP server's `instructions`, so they can never drift.

enum CLIInstallCommands {
    /// Single-quote a path for `sh`.
    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Link `~/.local/bin/pocketdj` to the tool inside the app. It REFUSES anything that is not one of
    /// our links (a script, another program, a directory) and `ln -n` stops a link to a directory from
    /// being followed. Wrapped in `sh -c` so it pastes into zsh, bash and fish alike; the tool path
    /// travels as `$1`, so it needs no escaping inside the script.
    static func linkCommand(cli: URL) -> String {
        let script = [
            #"d="$HOME/.local/bin"; l="$d/pocketdj"; mkdir -p "$d" || exit 1;"#,
            #"if [ -e "$l" ] || [ -L "$l" ]; then case "$(readlink "$l")" in"#,
            #"*/Contents/Helpers/pocketdj) ;;"#,
            #"*) echo "refusing: $l exists and is not a PocketDJ link" >&2; exit 1;;"#,
            #"esac; fi;"#,
            #"ln -sfn "$1" "$l""#,
        ].joined(separator: " ")
        return "sh -c '\(script)' sh \(shellQuote(cli.path))"
    }

    /// Turn command-line control on by running the APP BINARY with the consent flag (no UI).
    static func enableCommand(app: URL) -> String {
        "\(shellQuote(app.appendingPathComponent("Contents/MacOS/PocketDJ").path)) \(CLIConsent.enableFlag)"
    }

    static func statusCommand(app: URL) -> String {
        "\(shellQuote(app.appendingPathComponent("Contents/MacOS/PocketDJ").path)) \(CLIConsent.statusFlag)"
    }
}
