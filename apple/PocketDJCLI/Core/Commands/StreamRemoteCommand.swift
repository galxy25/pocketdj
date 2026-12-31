import Foundation

/// `pocketdj remote <action> [name]` — drive PocketDJ on a paired iPhone (or another Mac).
/// Local-only as far as this Mac's agent goes: the tool talks straight to the other device, so
/// PocketDJ does not have to be open here. docs/design/stream-remote.md.
enum StreamRemoteCommand: CLICommand {
    static let path = ["remote"]
    static let summary = "drive PocketDJ on a paired iPhone or Mac (pair, play, next, dj, mix, go-live)"
    static let usage = """
    pocketdj remote pair [--host ADDRESS] [--device NAME]
    pocketdj remote status | collections | next | previous | pause | resume
    pocketdj remote play NAME [--section S] [--then S] [--dj on|off] [--mix on|off] [--restart]
    pocketdj remote go-live NAME [--section S] [--then S] [--restart]
    pocketdj remote dj on|off      pocketdj remote mix on|off
    pocketdj remote devices | unpair
    """
    static let onOff: CLIValueSchema = .enumeration(["on", "off"])
    static let options: [CLIOptionSpec] = [
        .init("section", .value, "play only this section of the playlist"),
        .init("then", .value, "queue this section when the first one is nearly finished"),
        .init("dj", .value, "DJ mode for the new set: on or off (default: as it is now)", schema: onOff),
        .init("mix", .value, "Mix mode for the new set: on or off (default: as it is now)", schema: onOff),
        .init("restart", .flag, "start over even if this set is already on"),
        .init("host", .value, "address of the other device, when it is not found by itself"),
        .init("device", .value, "which device, by name, when there are several"),
    ]
    static let positionals: CLIPositionals = .many("ACTION")
    static let launchesAgent = false
    static let exposedToMCP = false

    static let localActions = ["pair", "devices", "unpair"]
    static let simpleActions = ["status", "collections", "next", "previous", "pause", "resume"]
    static let playActions = ["play", "go-live"]
    static let modeActions = ["dj", "mix"]
    static var actions: [String] { localActions + simpleActions + playActions + modeActions }

    /// Filled in by the tool (network + pairing file). The app only shares the grammar.
    nonisolated(unsafe) static var runner: ((CLIInvocation) -> CLIResponse)?

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        _ = try remoteRequest(inv)
        return nil
    }

    static func action(_ inv: CLIInvocation) -> String { inv.positionals.first ?? "" }

    /// Validates the line, and builds what goes to the other device (nil for local actions).
    static func remoteRequest(_ inv: CLIInvocation) throws -> CLIRequest? {
        let action = action(inv), rest = Array(inv.positionals.dropFirst())
        guard actions.contains(action) else {
            throw CLIUsageError("unknown remote action '\(action.prefix(40))'", hint: "one of: \(actions.joined(separator: ", "))")
        }
        for o in ["dj", "mix"] {
            if let v = inv.value(o), v != "on", v != "off" { throw CLIUsageError("--\(o) must be on or off") }
        }
        if !playActions.contains(action), let o = ["section", "then", "dj", "mix"].first(where: { inv.value($0) != nil }) {
            throw CLIUsageError("--\(o) goes with play and go-live")
        }
        if !playActions.contains(action), inv.flag("restart") { throw CLIUsageError("--restart goes with play and go-live") }
        if localActions.contains(action) || simpleActions.contains(action) {
            guard rest.isEmpty else { throw CLIUsageError("remote \(action) takes no name") }
            return localActions.contains(action) ? nil : CLIRequest(command: "remote.\(action)")
        }
        if modeActions.contains(action) {
            guard rest.count == 1, ["on", "off"].contains(rest[0]) else { throw CLIUsageError("use: pocketdj remote \(action) on|off") }
            return CLIRequest(command: "remote.\(action)", args: ["on": .bool(rest[0] == "on")])
        }
        let name = rest.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.utf8.count <= 300 else {
            throw CLIUsageError("remote \(action) needs a collection name", hint: "see: pocketdj remote collections")
        }
        if inv.value("then") != nil, inv.value("section") == nil { throw CLIUsageError("--then needs --section") }
        if inv.value("dj") == "on", inv.value("mix") == "off" { throw CLIUsageError("DJ mode needs Mix mode: drop --mix off") }
        var args: [String: CLIJSONValue] = ["name": .string(name)]
        for o in ["section", "then"] { if let v = inv.value(o) { args[o] = .string(v) } }
        for o in ["dj", "mix"] { if let v = inv.value(o) { args[o] = .bool(v == "on") } }
        if inv.flag("restart") { args["restart"] = .bool(true) }
        return CLIRequest(command: "remote.\(action)", args: args)
    }

    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        runner?(inv) ?? .failure(id: "local", CLIErrorBody(.internalError, "the remote is only available in the pocketdj tool"))
    }

    static func render(_ r: CLIResponse) -> String {
        guard r.ok, let d = r.data else { return renderError(r) }
        var lines: [String] = []
        if let m = d["message"]?.stringValue { lines.append(m) }
        for p in d["devices"]?.arrayValue ?? [] { lines.append(ControlArgs.text(p["name"])) }
        for c in d["collections"]?.arrayValue ?? [] {
            let sections = (c["sections"]?.arrayValue ?? []).compactMap(\.stringValue)
            lines.append(ControlArgs.text(c["name"]) + (sections.count > 1 ? "   [\(sections.joined(separator: " | "))]" : ""))
        }
        if let s = d["status"], s.objectValue != nil {
            let song = [s["title"]?.stringValue, s["artist"]?.stringValue].compactMap { $0 }.joined(separator: " — ")
            lines.append("\(ControlArgs.text(s["state"]))\(song.isEmpty ? "" : "   \(song)")")
            if let set = s["set"]?.stringValue { lines.append("set       \(set), \(ControlArgs.text(s["remaining"])) songs left") }
            lines.append("dj        \(s["dj"]?.boolValue == true ? "on" : "off")")
            lines.append("mix       \(s["mix"]?.boolValue == true ? "on" : "off")")
            if let v = s["volume"]?.intValue {
                lines.append("volume    \(v)%\(s["output"]?.stringValue.map { ", \($0)" } ?? "")")
            }
            if let n = s["next"]?.stringValue { lines.append("next      \(n)") }
            if let t = s["then"]?.stringValue { lines.append("then      \(t)") }
        }
        if let w = d["warning"]?.stringValue { lines.append("warning: \(w)") }
        return lines.isEmpty ? "ok" : lines.joined(separator: "\n")
    }
}
