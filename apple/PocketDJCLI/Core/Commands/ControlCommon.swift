import Foundation

/// Argument rules shared by the control commands. The tool applies them to parse the command line;
/// the agent applies them AGAIN to every raw request (a request can come from anywhere).
enum ControlArgs {
    /// PocketDJ song / collection ids.
    static let pocketIdPattern = "^[A-Za-z0-9_:.\\-]{1,128}$"
    static let appleIdPattern = "^[0-9]{1,20}$"
    /// Ids per call for the control commands (the library batch keeps its own, larger, cap).
    static let maxIDs = 500

    static func isPocketId(_ s: String) -> Bool {
        let n = s.utf8.count
        guard (1...128).contains(n) else { return false }
        return s.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a)
                || c == 0x5f || c == 0x3a || c == 0x2e || c == 0x2d
        }
    }

    /// The ids of a `.values` option, validated, de-duplicated, order kept, capped.
    static func ids(_ inv: CLIInvocation, _ name: String, apple: Bool) throws -> [String] {
        var out: [String] = []
        for raw in inv.values(name) {
            let id = raw.trimmingCharacters(in: .whitespaces)
            let ok = apple ? CLIIDInput.isValidID(id) : isPocketId(id)
            guard ok else {
                throw CLIUsageError("--\(name): '\(id.prefix(40))' is not a valid \(apple ? "Apple Music" : "PocketDJ") id")
            }
            if !out.contains(id) { out.append(id) }
        }
        guard out.count <= maxIDs else { throw CLIUsageError("too many ids (\(out.count)); the limit is \(maxIDs)") }
        return out
    }

    /// A single `.value` option id, validated as a PocketDJ id.
    static func oneId(_ inv: CLIInvocation, _ name: String) throws -> String? {
        guard let raw = inv.value(name) else { return nil }
        guard isPocketId(raw) else { throw CLIUsageError("--\(name): '\(raw.prefix(40))' is not a valid id") }
        return raw
    }

    /// Option names that were given at all (flags or values).
    static func given(_ inv: CLIInvocation, _ names: [String]) -> [String] {
        names.filter { inv.value($0) != nil || !inv.values($0).isEmpty }
    }

    static func jsonStrings(_ xs: [String]) -> CLIJSONValue { .array(xs.map { .string($0) }) }

    /// Map the agent's `data` for render tables (nil-safe).
    static func rows(_ d: CLIJSONValue?, _ key: String) -> [CLIJSONValue] { d?[key]?.arrayValue ?? [] }

    static func text(_ v: CLIJSONValue?) -> String {
        guard let v else { return "" }
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "yes" : "no"
        default: return ""
        }
    }
}
