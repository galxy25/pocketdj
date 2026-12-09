import Foundation

// ============================================================================
// MARK: - Output formatting (pure)
// ============================================================================

enum CLITable {
    /// Left-aligned columns, two-space gutter, trailing blanks trimmed. Over-long cells are
    /// truncated with an ellipsis so one long title cannot wreck a terminal.
    static func render(headers: [String], rows: [[String]], maxCell: Int = 48) -> String {
        func clip(_ s: String) -> String {
            let flat = s.replacingOccurrences(of: "\n", with: " ")
            return flat.count > maxCell ? String(flat.prefix(maxCell - 1)) + "…" : flat
        }
        let table = ([headers] + rows).map { $0.map(clip) }
        let cols = headers.count
        var widths = [Int](repeating: 0, count: cols)
        for r in table { for (i, c) in r.enumerated() where i < cols { widths[i] = max(widths[i], c.count) } }
        return table.map { row in
            var line = ""
            for i in 0..<cols {
                let cell = i < row.count ? row[i] : ""
                line += (i == cols - 1) ? cell : cell.padding(toLength: widths[i], withPad: " ", startingAt: 0) + "  "
            }
            return line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }
}

enum CLIJSON {
    /// The `--json` stdout shape: `{ok, command, data, error?, meta:{cli, agent, agentMode, protocol}}`.
    static func envelope(command: String, response: CLIResponse, cli: CLIBuildInfo) -> Data {
        var obj: [String: CLIJSONValue] = [
            "ok": .bool(response.ok),
            "command": .string(command),
            "data": response.data ?? .null,
            "meta": .object([
                "cli": cli.json,
                "agent": response.agent.map { .object(["version": .string($0.version), "build": .string($0.build)]) } ?? .null,
                "agentMode": response.agent.map { .string($0.mode) } ?? .null,
                "protocol": .int(CLIProtocol.version),
            ]),
        ]
        if let e = response.error {
            var eo: [String: CLIJSONValue] = ["code": .string(e.code.rawValue), "message": .string(e.message)]
            if let h = e.hint { eo["hint"] = .string(h) }
            obj["error"] = .object(eo)
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return (try? enc.encode(CLIJSONValue.object(obj))) ?? Data("{\"ok\":false}".utf8)
    }
}
