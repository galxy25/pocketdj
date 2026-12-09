import Foundation

// ============================================================================
// MARK: - Command registry
// ============================================================================
//
// A command is a type conforming to `CLICommand`, listed ONCE in `CLICommandRegistry.all`.
// Everything the tool needs — argument shape, wire request, human rendering, exit code, help text —
// hangs off that type. The app side registers a matching handler on `CLIAgentRouter`
// (apple/PocketDJ/Services/CLI). docs/design/pocketdj-cli.md has the "adding a command" walkthrough.

protocol CLICommand {
    /// Words that select the command, e.g. `["library", "add"]`. The wire command is the dotted form.
    static var path: [String] { get }
    static var summary: String { get }
    /// One-line synopsis shown by `pocketdj help <command>`.
    static var usage: String { get }
    static var options: [CLIOptionSpec] { get }
    static var positionals: CLIPositionals { get }
    /// Whether the tool may launch the app's headless agent to serve this command.
    static var launchesAgent: Bool { get }

    /// Build the wire request. `nil` = local-only (no agent involved; see `runLocal`).
    /// `stdin` returns all lines of stdin and is only called when the command wants them.
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest?
    /// Local-only commands produce their response here.
    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse
    /// Merge CLI-side facts into the agent's response (e.g. the tool's own version).
    static func finalize(_ response: CLIResponse, cli: CLIBuildInfo) -> CLIResponse
    /// When the agent cannot be reached: a response to show INSTEAD of the bare error (or nil).
    static func whenUnreachable(_ error: CLIErrorBody, cli: CLIBuildInfo) -> CLIResponse?

    static func render(_ r: CLIResponse) -> String
    static func exitCode(_ r: CLIResponse) -> CLIExitCode
}

extension CLICommand {
    static var options: [CLIOptionSpec] { [] }
    static var positionals: CLIPositionals { .none }
    static var launchesAgent: Bool { true }
    static var usage: String { "pocketdj " + path.joined(separator: " ") }
    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        .failure(id: "local", CLIErrorBody(.internalError, "command has no local implementation"))
    }
    static func finalize(_ response: CLIResponse, cli: CLIBuildInfo) -> CLIResponse { response }
    static func whenUnreachable(_ error: CLIErrorBody, cli: CLIBuildInfo) -> CLIResponse? { nil }

    /// The default failure rendering shared by every command.
    static func renderError(_ r: CLIResponse) -> String {
        guard let e = r.error else { return "error: failed" }
        var s = "error: \(e.message)"
        if let h = e.hint { s += "\nhint: \(h)" }
        return s
    }
    /// `!ok` maps from the error code; commands only override the success-side policy.
    static func baseExitCode(_ r: CLIResponse) -> CLIExitCode? {
        guard r.ok else { return r.error.map { CLIExitCode.from($0.code) } ?? .internalError }
        return nil
    }
    static func exitCode(_ r: CLIResponse) -> CLIExitCode { baseExitCode(r) ?? .ok }

    static var wireCommand: String { path.joined(separator: ".") }
}

struct CLICommandRegistry {
    static let all: [any CLICommand.Type] = [
        LibraryAddCommand.self,
        LibraryHasCommand.self,
        SearchCommand.self,
        StatusCommand.self,
        VersionCommand.self,
    ]

    let commands: [any CLICommand.Type]
    init(commands: [any CLICommand.Type] = CLICommandRegistry.all) { self.commands = commands }

    /// Longest-prefix match of the leading words of `argv`. `rest` is everything after the path.
    func resolve(_ argv: [String]) -> (any CLICommand.Type, rest: [String])? {
        var best: (any CLICommand.Type)?
        for c in commands where argv.count >= c.path.count && Array(argv.prefix(c.path.count)) == c.path {
            if best == nil || c.path.count > best!.path.count { best = c }
        }
        guard let best else { return nil }
        return (best, Array(argv.dropFirst(best.path.count)))
    }

    /// Every path must be unique; the registry tests assert it.
    var hasUniquePaths: Bool { Set(commands.map { $0.path.joined(separator: " ") }).count == commands.count }

    // MARK: Help

    func helpText(topic: [String] = []) -> String {
        if !topic.isEmpty, let (c, rest) = resolve(topic), rest.isEmpty { return Self.commandHelp(c) }
        // A topic that is only a PREFIX of commands (`help library`) lists that group.
        let group = commands.filter { c in !topic.isEmpty && c.path.starts(with: topic) }
        if !topic.isEmpty && !group.isEmpty {
            return group.map { Self.commandHelp($0) }.joined(separator: "\n\n")
        }
        var lines = [
            "pocketdj — drive PocketDJ from the command line",
            "",
            "usage: pocketdj [--json] [--timeout SEC] [--no-launch] <command> [options]",
            "",
            "commands:",
        ]
        let width = commands.map { $0.path.joined(separator: " ").count }.max() ?? 0
        for c in commands {
            let name = c.path.joined(separator: " ")
            lines.append("  " + name.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + c.summary)
        }
        lines += [
            "  " + "help".padding(toLength: width, withPad: " ", startingAt: 0) + "  show this list, or `help <command>`",
            "",
            "global flags:",
            "  --json         machine-readable output ({ok, command, data, error?, meta})",
            "  --timeout SEC  give up after SEC seconds (exit 6)",
            "  --no-launch    never start the PocketDJ agent; fail with exit 3 if it is not running",
            "",
            "exit codes: 0 ok · 1 partial · 2 usage · 3 agent unreachable · 4 not authorized",
            "            5 CLI access disabled/rejected · 6 timeout · 7 protocol mismatch · 70 internal",
        ]
        return lines.joined(separator: "\n")
    }

    static func commandHelp(_ c: any CLICommand.Type) -> String {
        var lines = [c.usage, "  " + c.summary]
        if !c.options.isEmpty {
            lines.append("")
            let w = c.options.map { $0.name.count }.max() ?? 0
            for o in c.options {
                let arg: String
                switch o.arity { case .flag: arg = ""; case .value: arg = " VALUE"; case .values: arg = " VALUE..." }
                lines.append("  --" + (o.name + arg).padding(toLength: w + 9, withPad: " ", startingAt: 0) + o.summary)
            }
        }
        return lines.joined(separator: "\n")
    }
}
