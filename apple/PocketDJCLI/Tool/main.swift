import Foundation

// pocketdj — thin client for the PocketDJ app's local agent. All Apple Music work happens inside
// the app (it owns the MusicKit grant); this process parses arguments, talks one framed request
// over a Unix socket, and prints the answer. `pocketdj mcp` serves the same commands over MCP.
// See docs/design/pocketdj-cli.md.

setvbuf(stdout, nil, _IOLBF, 0)

func out(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

let cli = CLIBuildInfo.from(Bundle.main.infoDictionary)
let rawArgs = Array(CommandLine.arguments.dropFirst())
let wantsJSON = rawArgs.contains("--json")

func realHome() -> URL { CommandRunner.realHome() }

/// What `setup` and the offline `status` can see from the tool's own sandbox.
func localSetupFacts() -> CLISetupFacts {
    let groupDir = CLIChannelPaths.directory(home: realHome())
    let enabled = (try? Data(contentsOf: CLIChannelPaths.enabledFile(in: groupDir)))
        .flatMap { try? JSONDecoder().decode(CLIEnabledState.self, from: $0) }
    let app = AgentLauncher.enclosingApp() ?? URL(fileURLWithPath: "/Applications/PocketDJ.app")
    let cliURL = app.appendingPathComponent("Contents/Helpers/pocketdj")
    let link = realHome().appendingPathComponent(".local/bin/pocketdj")
    return CLISetupFacts(accessEnabled: enabled?.enabled == true, userDisabledAt: enabled?.userDisabledAt,
                         linkState: CLILinkProbe.state(link: link, cliTarget: cliURL),
                         appleMusicAuthorization: nil, canPlayCatalog: nil, onboardingComplete: nil,
                         consoleSession: nil, screenLocked: nil, appURL: app, cliURL: cliURL)
}
CLISetupProbe.local = { localSetupFacts() }
StreamRemoteCommand.runner = { RemoteRunner.run($0) }

func emit(_ response: CLIResponse, command: String, type: (any CLICommand.Type)?, code: CLIExitCode, json: Bool) -> Never {
    if json {
        out(String(decoding: CLIJSON.envelope(command: command, response: response, cli: cli), as: UTF8.self))
    } else {
        let text = type?.render(response) ?? (response.ok ? "" : "error: \(response.error?.message ?? "failed")")
        if response.ok || response.data != nil { out(text) } else { err(text) }
    }
    exit(code.rawValue)
}

func fail(_ code: CLIErrorCode, _ message: String, hint: String? = nil, command: String = "", json: Bool) -> Never {
    let r = CLIResponse.failure(id: "local", CLIErrorBody(code, message, hint: hint))
    emit(r, command: command, type: nil, code: CLIExitCode.from(code), json: json)
}

// 1. Parse.
var inv: CLIInvocation
do { inv = try CLIArgumentParser.parse(rawArgs) }
catch let e as CLIUsageError { fail(.badRequest, e.message, hint: e.hint, json: wantsJSON) }
catch { fail(.internalError, "\(error)", json: wantsJSON) }
inv.stdinIsTTY = isatty(0) != 0
// Binary stdin (`collections import - < FILE`) is read only when stdin is a pipe or a redirected file.
if !inv.stdinIsTTY { inv.stdinData = { FileHandle.standardInput.readDataToEndOfFile() } }

if inv.isHelp {
    out(CLICommandRegistry().helpText(topic: inv.positionals))
    exit(0)
}
guard let type = inv.commandType else { fail(.internalError, "no command resolved", json: inv.json) }
let commandID = inv.commandID

// `pocketdj mcp`: the stdio server takes over stdin/stdout for the rest of the process.
if type.path == MCPCommand.path {
    MCPStdio.run(registry: CLICommandRegistry(), cli: cli)
}

// 2. Build the request (stdin is read lazily and at most once).
func readStdinLines() -> [String] {
    var lines: [String] = []
    while let l = readLine(strippingNewline: true) { lines.append(l) }
    return lines
}
let request: CLIRequest?
do { request = try type.request(inv, stdin: readStdinLines) }
catch let e as CLIUsageError { fail(.badRequest, e.message, hint: e.hint, command: commandID, json: inv.json) }
catch { fail(.internalError, "\(error)", command: commandID, json: inv.json) }

// 3. Run (access gate, agent, hand-over, finalize) and print.
let (response, code) = CommandRunner.run(type: type, inv: inv, request: request, cli: cli)
emit(response, command: commandID, type: type, code: code, json: inv.json)
