import Foundation

/// `pocketdj settings list` — the allowlist table (local; no app needed).
enum SettingsListCommand: CLICommand {
    static let path = ["settings", "list"]
    static let summary = "the settings the command line may read and change"
    static let launchesAgent = false
    static let readOnly = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }
    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        .success(id: "local", data: CLISettingsAllowlist.listJSON())
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "keys").map { k -> [String] in
            let range: String
            if let lo = k["min"]?.numberValue, let hi = k["max"]?.numberValue { range = "\(lo)…\(hi)" }
            else if let values = k["values"]?.arrayValue { range = values.compactMap(\.stringValue).joined(separator: "|") }
            else { range = "on/off" }
            return [ControlArgs.text(k["key"]), ControlArgs.text(k["type"]), range, ControlArgs.text(k["summary"])]
        }
        return CLITable.render(headers: ["KEY", "TYPE", "VALUES", "WHAT IT DOES"], rows: rows)
    }
}

/// `pocketdj settings get [KEY...]` — read allowlisted settings (no keys = all of them).
enum SettingsGetCommand: CLICommand {
    static let path = ["settings", "get"]
    static let summary = "read settings (allowlisted keys only)"
    static let usage = "pocketdj settings get [KEY...]"
    static let positionals = CLIPositionals.optionalMany("key")
    static let readOnly = true
    static let needsFullApp = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let keys = inv.positionals.isEmpty ? CLISettingsAllowlist.keys : inv.positionals
        for k in keys {
            if let why = CLISettingsAllowlist.refusal(for: k) { throw CLIUsageError(why, hint: "pocketdj settings list") }
        }
        return CLIRequest(command: wireCommand, args: ["keys": ControlArgs.jsonStrings(keys)])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data, case .object(let s)? = d["settings"] else { return renderError(r) }
        return s.keys.sorted().map { "\($0) = \(ControlArgs.text(s[$0]))" }.joined(separator: "\n")
    }
}

/// `pocketdj settings set --key K --value V` — the key is an enum of the allowlist, the value is
/// parsed against its range. Applied live where the app supports it, then persisted.
enum SettingsSetCommand: CLICommand {
    static let path = ["settings", "set"]
    static let summary = "change one allowlisted setting"
    static let usage = "pocketdj settings set --key KEY --value VALUE"
    static let needsFullApp = true
    static let idempotent = true
    static let options: [CLIOptionSpec] = [
        .init("key", .value, "the setting (see `pocketdj settings list`)", schema: .enumeration(CLISettingsAllowlist.keys)),
        .init("value", .value, "on/off, a number in range, or one of the listed values"),
    ]

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        guard let key = inv.value("key") else { throw CLIUsageError("--key is required", hint: "pocketdj settings list") }
        guard let spec = CLISettingsAllowlist.spec(for: key), CLISettingsAllowlist.refusal(for: key) == nil else {
            throw CLIUsageError(CLISettingsAllowlist.refusal(for: key) ?? "unknown setting '\(key)'", hint: "pocketdj settings list")
        }
        guard let raw = inv.value("value") else { throw CLIUsageError("--value is required") }
        let value = try CLISettingsAllowlist.parse(raw, for: spec).get()
        return CLIRequest(command: wireCommand, args: ["key": .string(key), "value": value])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        return "\(ControlArgs.text(d["key"])): \(ControlArgs.text(d["old"])) → \(ControlArgs.text(d["new"]))"
    }
}
