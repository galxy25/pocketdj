import Foundation

// pocketdj — thin client for the PocketDJ app's local agent. All Apple Music work happens inside
// the app (it owns the MusicKit grant); this process parses arguments, talks one framed request
// over a Unix socket, and prints the answer. See docs/design/pocketdj-cli.md.

setvbuf(stdout, nil, _IOLBF, 0)

func out(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

let cli = CLIBuildInfo.from(Bundle.main.infoDictionary)
let rawArgs = Array(CommandLine.arguments.dropFirst())
let wantsJSON = rawArgs.contains("--json")

func realHome() -> URL {
    if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir)) }
    return FileManager.default.homeDirectoryForCurrentUser
}

func emit(_ response: CLIResponse, command: String, type: (any CLICommand.Type)?, json: Bool) -> Never {
    let code = type?.exitCode(response) ?? (response.ok ? .ok : CLIExitCode.from(response.error?.code ?? .internalError))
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
    emit(r, command: command, type: nil, json: json)
}

// 1. Parse.
var inv: CLIInvocation
do { inv = try CLIArgumentParser.parse(rawArgs) }
catch let e as CLIUsageError { fail(.badRequest, e.message, hint: e.hint, json: wantsJSON) }
catch { fail(.internalError, "\(error)", json: wantsJSON) }
inv.stdinIsTTY = isatty(0) != 0

if inv.isHelp {
    out(CLICommandRegistry().helpText(topic: inv.positionals))
    exit(0)
}
guard let type = inv.commandType else { fail(.internalError, "no command resolved", json: inv.json) }
let commandID = inv.commandID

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

guard let request else {
    emit(type.runLocal(inv, cli: cli), command: commandID, type: type, json: inv.json)
}

// 3. Reach the agent.
let timeout = inv.timeout ?? CLIClientTimeouts.default(for: request)
let deadline = Date().addingTimeInterval(timeout)
let groupDir = CLIChannelPaths.directory(home: realHome())
let socketURL = CLIChannelPaths.socket(in: groupDir)
if let problem = CLIChannelPaths.socketPathProblem(socketURL) {
    fail(.internalError, problem, command: commandID, json: inv.json)
}
// The tool cannot check the agent's code signature from inside the sandbox (docs U3), so it checks
// uid + executable path (CLIAgentTrust). Only an app that CONTAINS this tool is "ours".
let enclosingExecutable = AgentLauncher.enclosingApp()
    .flatMap { CLIAgentTrust.canonical($0.path + CLIAgentTrust.executableSuffix) }
let trust = CLIAgentTrust(ownUID: getuid(), enclosingAppExecutable: enclosingExecutable)
let client = AgentClient(socketPath: socketURL.path, verifier: { trust.verify(fd: $0) })

func finish(_ error: CLIErrorBody) -> Never {
    let r = type.whenUnreachable(error, cli: cli) ?? .failure(id: "local", error)
    emit(r, command: commandID, type: type, json: inv.json)
}

// CLI access gate: the app publishes enabled.json; absent or false => exit 5 (never launch).
let enabled = (try? Data(contentsOf: CLIChannelPaths.enabledFile(in: groupDir)))
    .flatMap { try? JSONDecoder().decode(CLIEnabledState.self, from: $0) }
if enabled?.enabled != true {
    if !type.launchesAgent {
        finish(CLIErrorBody(.accessDisabled, "command-line control is off", hint: "turn it on in PocketDJ > Settings > Command-Line Tool"))
    }
    finish(CLIErrorBody(.accessDisabled,
                        enabled == nil ? "PocketDJ command-line control has not been enabled"
                                       : "PocketDJ command-line control is turned off",
                        hint: "open PocketDJ > Settings > Command-Line Tool and turn on \"Allow command-line control\" (Install does this)"))
}

// 4a. Nothing listening? Optionally start the agent, then keep trying until the deadline.
func startAgentIfAllowed() {
    guard type.launchesAgent, !inv.noLaunch else {
        finish(CLIErrorBody(.agentUnreachable, "the PocketDJ agent is not running",
                            hint: inv.noLaunch ? "drop --no-launch to let pocketdj start it" : "open PocketDJ"))
    }
    if let why = AgentLauncher.launch(groupDir: groupDir, timeout: timeout) {
        finish(CLIErrorBody(.agentUnreachable, "could not start PocketDJ: \(why)",
                            hint: "start it yourself: open -gj -a PocketDJ --args --pocketdj-agent"))
    }
}

// 4b. Exchange. Every transport failure is classified in Core (CLIClientFailure) — a vanished agent
// is retryable and is NOT a rejected caller; only an explicit `caller_rejected` reply is exit 5.
do {
    var response = try client.sendWhenReady(request, deadline: deadline, onUnreachable: startAgentIfAllowed)
    guard response.v == CLIProtocol.version else {
        fail(.protocolMismatch, "agent speaks protocol \(response.v), this tool speaks \(CLIProtocol.version)",
             hint: "update PocketDJ and reinstall the command-line tool", command: commandID, json: inv.json)
    }
    response = type.finalize(response, cli: cli)
    emit(response, command: commandID, type: type, json: inv.json)
} catch {
    let failure = CLIClientFailure.classify(error)
    let body = failure.errorBody(timeout: timeout)
    switch failure {
    case .unreachable, .closedWithoutReply: finish(body)   // `status` degrades to an offline report
    default: fail(body.code, body.message, hint: body.hint, command: commandID, json: inv.json)
    }
}
