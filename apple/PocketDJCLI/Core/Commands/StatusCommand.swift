import Foundation

/// `pocketdj status` — agent reachable, MusicKit authorized, subscription, rip server health.
enum StatusCommand: CLICommand {
    static let path = ["status"]
    static let summary = "agent, Apple Music authorization/subscription and rip-server health"

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand)
    }

    static func finalize(_ response: CLIResponse, cli: CLIBuildInfo) -> CLIResponse {
        guard response.ok, case .object(var d)? = response.data else { return response }
        d["cli"] = cli.json
        if let setup = setupBlock(app: .object(d)) { d["setup"] = setup }
        var out = response
        out.data = .object(d)
        return out
    }

    /// The `setup` block: the TOOL's local facts (link, paths) merged with the APP's answer
    /// (`appleMusic`, and `app.onboardingComplete` / `app.consoleSession` / `app.screenLocked`).
    static func setupBlock(app d: CLIJSONValue) -> CLIJSONValue? {
        guard var facts = CLISetupProbe.local?() else { return nil }
        if let am = d["appleMusic"], !am.isNull {
            facts.appleMusicAuthorization = am["authorization"]?.stringValue
            facts.canPlayCatalog = am["canPlayCatalog"]?.boolValue
        }
        if let app = d["app"], !app.isNull {
            facts.onboardingComplete = app["onboardingComplete"]?.boolValue
            facts.consoleSession = app["consoleSession"]?.boolValue
            facts.screenLocked = app["screenLocked"]?.boolValue
        }
        return CLISetupPlan.json(facts)
    }

    /// An unreachable agent is still an answer: `agent.reachable == false`, exit 3.
    static func whenUnreachable(_ error: CLIErrorBody, cli: CLIBuildInfo) -> CLIResponse? {
        let data: CLIJSONValue = .object([
            "cli": cli.json,
            "agent": .object(["reachable": .bool(false), "mode": .null, "version": .null, "build": .null]),
            "appleMusic": .null,
            "ripServer": .null,
            "setup": setupBlock(app: .null) ?? .null,
        ])
        return .failure(id: "local", error, data: data)
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        var lines: [String] = []
        let cli = d["cli"]
        lines.append("cli          \(cli?["version"]?.stringValue ?? "?") (\(cli?["build"]?.stringValue ?? "?"))")
        let agent = d["agent"]
        if agent?["reachable"]?.boolValue == true {
            lines.append("agent        reachable, \(agent?["mode"]?.stringValue ?? "?") mode, "
                         + "\(agent?["version"]?.stringValue ?? "?") (\(agent?["build"]?.stringValue ?? "?"))")
        } else {
            lines.append("agent        not reachable")
        }
        if let am = d["appleMusic"], !am.isNull {
            lines.append("apple music  \(am["authorization"]?.stringValue ?? "unknown")"
                         + (am["enabled"]?.boolValue == false ? " (disabled in this build)" : ""))
            lines.append("subscription \(am["canPlayCatalog"]?.boolValue == true ? "active (can play catalog)" : "none / unknown")")
            lines.append("storefront   \(am["storefront"]?.stringValue ?? "unknown")")
        }
        if let rip = d["ripServer"], !rip.isNull {
            let state = rip["reachable"]?.boolValue == true ? (rip["ok"]?.boolValue == true ? "healthy" : "reachable, not ok") : "not reachable"
            lines.append("rip server   \(state)  \(rip["url"]?.stringValue ?? "")")
        }
        if let steps = d["setup"]?["steps"]?.arrayValue {
            let todo = steps.filter { $0["done"]?.boolValue != true && $0["optional"]?.boolValue != true }
            if todo.isEmpty { lines.append("setup        complete") } else {
                lines.append("setup        pending:")
                for s in todo {
                    lines.append("  - \(s["action"]?.stringValue ?? "")" + (s["human"]?.boolValue == true ? " [needs a person]" : ""))
                    if s["human"]?.boolValue != true, let c = s["command"]?.stringValue { lines.append("      run: \(c)") }
                }
            }
        }
        if !r.ok { lines.append(""); lines.append(renderError(r)) }
        return lines.joined(separator: "\n")
    }

    /// 4 when Apple Music is not authorized or there is no subscription (what a script wants to know).
    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let am = r.data?["appleMusic"]
        if am?["authorization"]?.stringValue != "authorized" || am?["canPlayCatalog"]?.boolValue != true {
            return .notAuthorized
        }
        return .ok
    }
}
