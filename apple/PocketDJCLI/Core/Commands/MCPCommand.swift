import Foundation

/// `pocketdj mcp` — run the stdio MCP server. `main` recognises this type and starts the loop; it is
/// never sent to the agent and is not itself a tool.
enum MCPCommand: CLICommand {
    static let path = ["mcp"]
    static let summary = "run the MCP server on stdio (for `claude mcp add pocketdj -- pocketdj mcp`)"
    static let usage = "pocketdj mcp"
    static let launchesAgent = false
    static let exposedToMCP = false

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }
    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        .failure(id: "local", CLIErrorBody(.internalError, "the MCP server is started by the tool, not by a command"))
    }
    static func render(_ r: CLIResponse) -> String { renderError(r) }
}
