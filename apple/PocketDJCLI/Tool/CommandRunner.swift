import Foundation

/// One command, start to finish: the access gate, starting the agent, the exchange, the
/// app-required hand-over retries and `finalize`. Returns the response and exit code instead of
/// exiting, so the terminal path (`main`) and the MCP path run exactly the same code.
enum CommandRunner {
    static func run(type: any CLICommand.Type, inv: CLIInvocation, request: CLIRequest?,
                    cli: CLIBuildInfo) -> (CLIResponse, CLIExitCode) {
        guard let request else {
            let r = type.runLocal(inv, cli: cli)
            return (r, type.exitCode(r))
        }
        let r = exchange(type: type, inv: inv, request: request, cli: cli)
        return (r, type.exitCode(r))
    }

    static func realHome() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir)) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private static func exchange(type: any CLICommand.Type, inv: CLIInvocation, request: CLIRequest,
                                 cli: CLIBuildInfo) -> CLIResponse {
        let commandID = inv.commandID
        let timeout = inv.timeout ?? CLIClientTimeouts.default(for: request)
        let deadline = Date().addingTimeInterval(timeout)
        let groupDir = CLIChannelPaths.directory(home: realHome())
        let socketURL = CLIChannelPaths.socket(in: groupDir)
        if let problem = CLIChannelPaths.socketPathProblem(socketURL) {
            return .failure(id: "local", CLIErrorBody(.internalError, problem))
        }
        // The tool cannot check the agent's code signature from inside the sandbox (docs U3), so it
        // checks uid + executable path (CLIAgentTrust). Only an app that CONTAINS this tool is "ours".
        let enclosingExecutable = AgentLauncher.enclosingApp()
            .flatMap { CLIAgentTrust.canonical($0.path + CLIAgentTrust.executableSuffix) }
        let trust = CLIAgentTrust(ownUID: getuid(), enclosingAppExecutable: enclosingExecutable)
        let client = AgentClient(socketPath: socketURL.path, verifier: { trust.verify(fd: $0) })

        func finish(_ error: CLIErrorBody) -> CLIResponse {
            type.whenUnreachable(error, cli: cli) ?? .failure(id: "local", error)
        }
        func failed(_ error: Error) -> CLIResponse {
            let failure = CLIClientFailure.classify(error)
            let body = failure.errorBody(timeout: timeout)
            switch failure {
            case .unreachable, .closedWithoutReply: return finish(body)   // `status` degrades to an offline report
            default: return .failure(id: "local", body)
            }
        }

        // CLI access gate: the app publishes enabled.json; absent or false => exit 5 (never launch).
        let enabled = (try? Data(contentsOf: CLIChannelPaths.enabledFile(in: groupDir)))
            .flatMap { try? JSONDecoder().decode(CLIEnabledState.self, from: $0) }
        if enabled?.enabled != true {
            if !type.launchesAgent {
                return finish(CLIErrorBody(.accessDisabled, "command-line control is off",
                                           hint: "turn it on in PocketDJ > Settings > Command-Line Tool"))
            }
            return finish(CLIErrorBody(.accessDisabled,
                                       enabled == nil ? "PocketDJ command-line control has not been enabled"
                                                      : "PocketDJ command-line control is turned off",
                                       hint: "run: \(CLIInstallCommands.enableCommand(app: AgentLauncher.appURL() ?? URL(fileURLWithPath: "/Applications/PocketDJ.app")))"))
        }

        var response: CLIResponse
        do {
            do {
                response = try client.send(request, deadline: deadline)
            } catch {
                // Nothing listening: start the agent (once), then keep trying until the deadline.
                guard CLIClientFailure.classify(error).isUnreachable else { throw error }
                guard type.launchesAgent, !inv.noLaunch else {
                    return finish(CLIErrorBody(.agentUnreachable, "the PocketDJ agent is not running",
                                               hint: inv.noLaunch ? "drop --no-launch to let pocketdj start it" : "open PocketDJ"))
                }
                let mode: AgentLauncher.Mode = type.needsFullApp ? .app : .headless
                if let why = AgentLauncher.launch(groupDir: groupDir, timeout: timeout, mode: mode) {
                    return finish(CLIErrorBody(.agentUnreachable, "could not start PocketDJ: \(why)",
                                               hint: "start it yourself: open -gj -a PocketDJ --args --pocketdj-agent"))
                }
                response = try client.sendWhenReady(request, deadline: deadline)
            }
            // app_required: the headless agent is handing over to the full app. Resend every second
            // until the deadline; a hand-over that could not start stops the run (exit 3).
            while response.error?.code == .appRequired, Date() < deadline,
                  response.data?["handOver"]?.stringValue != "failed" {
                Thread.sleep(forTimeInterval: 1)
                response = try client.sendWhenReady(request, deadline: deadline)
            }
        } catch {
            return failed(error)
        }
        if response.error?.code == .appRequired {
            return .failure(id: "local", CLIErrorBody(.appRequired, "PocketDJ did not start its full app for \(commandID)",
                                                      hint: "open PocketDJ once, then run the command again"))
        }
        guard response.v == CLIProtocol.version else {
            return .failure(id: "local", CLIErrorBody(.protocolMismatch,
                "agent speaks protocol \(response.v), this tool speaks \(CLIProtocol.version)",
                hint: "update PocketDJ and reinstall the command-line tool"))
        }
        return type.finalize(response, cli: cli)
    }
}
