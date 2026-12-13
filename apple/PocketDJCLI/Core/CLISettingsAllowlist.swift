import Foundation

// ============================================================================
// MARK: - Settings the CLI may change (pure; enforced in the tool AND the agent)
// ============================================================================
//
// `settings set` is a write path into the user's preferences, so it is an ALLOWLIST, never a
// generic key/value store. A key must (1) appear in `specs` and (2) not match a deny pattern. The
// agent re-checks both, so a raw request built by something other than the tool is refused too.

enum CLISettingKind: Equatable {
    case bool
    case number(Double, Double)
    case enumeration([String])
}

struct CLISettingSpec: Equatable {
    let key: String
    let kind: CLISettingKind
    let summary: String
}

enum CLISettingsAllowlist {
    /// Substrings (lowercased) that disqualify a key: credentials, sync ownership, URLs, identity.
    static let denyPatterns = [
        "token", "key", "secret", "url", "sync", "bookmark", "auth", "cli", "telemetry",
        "share", "owner", "source", "jukebox", "search", "amautosync", "amimport", "pocketdjname",
    ]

    /// Reviewed exceptions to the deny patterns. `djKeyMatch` is the DJ's musical-key matcher (it
    /// contains "key" but is not a credential). Adding one needs the same review as the allowlist.
    static let reviewedExceptions: Set<String> = ["djKeyMatch"]

    static let specs: [CLISettingSpec] = [
        .init(key: "scratchEnabled", kind: .bool, summary: "scratch effect on the Now Playing deck"),
        .init(key: "beatPulseEnabled", kind: .bool, summary: "beat pulse animation"),
        .init(key: "mixAutoHidePlayed", kind: .bool, summary: "hide played songs in Mix"),
        .init(key: "djTransitions", kind: .bool, summary: "DJ transitions"),
        .init(key: "djEffectSweeps", kind: .bool, summary: "DJ effect sweeps"),
        .init(key: "djTempoMatch", kind: .bool, summary: "match tempo between songs"),
        .init(key: "djKeyMatch", kind: .bool, summary: "match musical key between songs"),
        .init(key: "djVolumeLeveling", kind: .bool, summary: "level volume between songs"),
        .init(key: "djTempoWaves", kind: .bool, summary: "tempo waves in DJ mode"),
        .init(key: "mixVolumeGlide", kind: .bool, summary: "glide volume across mix transitions"),
        .init(key: "smartShuffleRecs", kind: .bool, summary: "smart shuffle uses recommendations"),
        .init(key: "autoMixFadeSeconds", kind: .number(1, 12), summary: "auto-mix crossfade length (seconds)"),
        .init(key: "skipFadeSeconds", kind: .number(1, 60), summary: "skip fade length (seconds)"),
        .init(key: "collectionSort", kind: .enumeration(["recentlyPlayed", "name", "lastUpdated"]),
              summary: "order of collections"),
        .init(key: "shuffleMode", kind: .enumeration(["off", "shuffle", "smart"]),
              summary: "shuffle for the current playback (applied live)"),
        .init(key: "repeatMode", kind: .enumeration(["off", "all", "one"]),
              summary: "repeat for the current playback (applied live)"),
    ]

    static var keys: [String] { specs.map(\.key) }

    static func spec(for key: String) -> CLISettingSpec? { specs.first { $0.key == key } }

    /// Why `key` may not be written, or nil when it is on the allowlist. `specs` is a parameter so the
    /// deny patterns can be tested against a key that IS listed (a protected key must never be listed).
    static func refusal(for key: String, specs listed: [CLISettingSpec] = CLISettingsAllowlist.specs) -> String? {
        if !listed.contains(where: { $0.key == key }) {
            return "'\(key)' is not a setting the command line can change"
        }
        let lower = key.lowercased()
        if !reviewedExceptions.contains(key), let hit = denyPatterns.first(where: { lower.contains($0) }) {
            return "'\(key)' is protected (matches \"\(hit)\")"
        }
        return nil
    }

    /// Parse a user value for `spec`: bools accept true/false/on/off/1/0; numbers must be in range;
    /// enumerations must match exactly. Returns the JSON value to store, or a message.
    static func parse(_ raw: String, for spec: CLISettingSpec) -> Result<CLIJSONValue, CLIUsageError> {
        let v = raw.trimmingCharacters(in: .whitespaces)
        switch spec.kind {
        case .bool:
            switch v.lowercased() {
            case "true", "on", "1", "yes": return .success(.bool(true))
            case "false", "off", "0", "no": return .success(.bool(false))
            default: return .failure(CLIUsageError("\(spec.key) takes true/false (or on/off), got '\(v.prefix(20))'"))
            }
        case .number(let lo, let hi):
            guard let d = Double(v), d.isFinite else {
                return .failure(CLIUsageError("\(spec.key) takes a number from \(lo) to \(hi), got '\(v.prefix(20))'"))
            }
            guard d >= lo, d <= hi else {
                return .failure(CLIUsageError("\(spec.key) must be between \(lo) and \(hi), got \(d)"))
            }
            return .success(.double(d))
        case .enumeration(let allowed):
            guard allowed.contains(v) else {
                return .failure(CLIUsageError("\(spec.key) must be one of: \(allowed.joined(separator: ", ")), got '\(v.prefix(20))'"))
            }
            return .success(.string(v))
        }
    }

    /// The agent's check on a raw value: the same rules as `parse`, starting from JSON.
    static func coerce(_ value: CLIJSONValue, for spec: CLISettingSpec) -> Result<CLIJSONValue, CLIUsageError> {
        switch (value, spec.kind) {
        case (.string(let s), _): return parse(s, for: spec)
        case (.bool(let b), .bool): return .success(.bool(b))
        case (.int(let i), .number): return parse(String(i), for: spec)
        case (.double(let d), .number): return parse(String(d), for: spec)
        default: return .failure(CLIUsageError("\(spec.key) got a value of the wrong type"))
        }
    }

    /// `settings list` data: the allowlist table.
    static func listJSON() -> CLIJSONValue {
        .object(["keys": .array(specs.map { s in
            var o: [String: CLIJSONValue] = ["key": .string(s.key), "summary": .string(s.summary)]
            switch s.kind {
            case .bool: o["type"] = .string("boolean")
            case .number(let lo, let hi):
                o["type"] = .string("number"); o["min"] = .double(lo); o["max"] = .double(hi)
            case .enumeration(let values):
                o["type"] = .string("enum"); o["values"] = .array(values.map { .string($0) })
            }
            return .object(o)
        })])
    }
}
