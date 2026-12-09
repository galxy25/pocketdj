import Foundation

/// `pocketdj version` — works without the app: `agent` is `null` when it is not running.
enum VersionCommand: CLICommand {
    static let path = ["version"]
    static let summary = "print the tool's version (and the running agent's, if any)"
    /// Asking for a version must never start the app.
    static let launchesAgent = false

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand)
    }

    static func finalize(_ response: CLIResponse, cli: CLIBuildInfo) -> CLIResponse {
        guard response.ok else { return whenUnreachable(response.error ?? CLIErrorBody(.internalError, ""), cli: cli) ?? response }
        var agent: CLIJSONValue = .null
        if let a = response.agent {
            agent = .object(["version": .string(a.version), "build": .string(a.build), "mode": .string(a.mode)])
        }
        var out = response
        out.data = .object(["cli": cli.json, "protocol": .int(CLIProtocol.version), "agent": agent])
        return out
    }

    /// Not an error: the tool's own version is the answer; the agent simply is not running.
    static func whenUnreachable(_ error: CLIErrorBody, cli: CLIBuildInfo) -> CLIResponse? {
        .success(id: "local", data: .object(["cli": cli.json, "protocol": .int(CLIProtocol.version), "agent": .null]))
    }

    static func render(_ r: CLIResponse) -> String {
        guard r.ok, let d = r.data else { return renderError(r) }
        var s = "pocketdj \(d["cli"]?["version"]?.stringValue ?? "?") (\(d["cli"]?["build"]?.stringValue ?? "?")), protocol \(d["protocol"]?.intValue ?? 0)"
        if let a = d["agent"], !a.isNull {
            s += "\nagent: PocketDJ \(a["version"]?.stringValue ?? "?") (\(a["build"]?.stringValue ?? "?")), \(a["mode"]?.stringValue ?? "?") mode"
        } else {
            s += "\nagent: not running"
        }
        return s
    }
}
