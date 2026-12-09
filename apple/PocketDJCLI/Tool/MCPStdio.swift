import Foundation

/// `pocketdj mcp`: the MCP server on stdin/stdout. stdout carries protocol messages ONLY; anything
/// human goes to stderr. Calls run one at a time on this thread (AgentLauncher spins its own run
/// loop, so a launch during a call is fine). EOF exits 0.
enum MCPStdio {
    static func run(registry: CLICommandRegistry, cli: CLIBuildInfo) -> Never {
        let instructions = CLISetupProbe.local.map { CLISetupPlan.instructions($0()) } ?? ""
        let server = CLIMCPServer(registry: registry, cli: cli, instructions: instructions) { type, inv, request in
            CommandRunner.run(type: type, inv: inv, request: request, cli: cli).0
        }
        server.serve(readLine: { readLine(strippingNewline: true) },
                     write: { line in FileHandle.standardOutput.write(Data((line + "\n").utf8)) })
        exit(0)
    }
}
