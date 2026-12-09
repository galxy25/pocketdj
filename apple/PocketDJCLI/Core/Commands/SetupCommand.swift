import Foundation

/// Local facts the TOOL can see without the app (set by `main` before any command runs), so
/// `setup` and the offline `status` can print exact commands. The app's facts (Apple Music,
/// onboarding) are merged by the agent's answer.
enum CLISetupProbe {
    /// nil in tests and in any process that never set it.
    static var local: (() -> CLISetupFacts)?
}

/// `pocketdj setup` — what is still pending, and the minimal human action.
enum SetupCommand: CLICommand {
    static let path = ["setup"]
    static let summary = "what is still pending for automation, and the one human step (if any)"
    static let launchesAgent = false
    static let readOnly = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }

    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        guard let facts = CLISetupProbe.local?() else {
            return .failure(id: "local", CLIErrorBody(.internalError, "setup facts are not available in this process"))
        }
        return .success(id: "local", data: CLISetupPlan.json(facts))
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        return (d["steps"]?.arrayValue ?? []).map { s in
            let mark = s["done"]?.boolValue == true ? "ok     " : (s["human"]?.boolValue == true ? "PERSON " : "todo   ")
            var line = "\(mark)\(ControlArgs.text(s["id"])): \(ControlArgs.text(s["action"]))"
            if s["done"]?.boolValue != true, let c = s["command"]?.stringValue { line += "\n         run: \(c)" }
            return line
        }.joined(separator: "\n")
    }
}
