import Foundation

// ============================================================================
// MARK: - Argument parsing (pure)
// ============================================================================
//
// `pocketdj [--json] [--timeout SEC] [--no-launch] <command> [options]`
// Global flags may appear anywhere. A command declares its own options (`CLICommand.options`), so
// adding a command never touches this file.

/// A usage mistake. Maps to exit code 2.
struct CLIUsageError: Error, Equatable {
    var message: String
    var hint: String?
    init(_ message: String, hint: String? = nil) { self.message = message; self.hint = hint }
}

enum CLIOptionArity: Equatable {
    /// `--force`
    case flag
    /// `--storefront us` (last one wins)
    case value
    /// `--song 1 2 3` and/or `--song 1 --song 2` (accumulates; greedy until the next `-...` token)
    case values
}

/// The JSON Schema a value option accepts (MCP `inputSchema` and the tool-side check). `.string` is
/// the default and matches the CLI's historical behaviour.
enum CLIValueSchema: Equatable {
    case string
    case integer(Int, Int)
    case number(Double, Double)
    case enumeration([String])
    case pattern(String)
}

struct CLIOptionSpec: Equatable {
    var name: String
    var arity: CLIOptionArity
    var summary: String
    /// Type of each value (flags ignore it). Drives the MCP schema and the tool-side validation.
    var schema: CLIValueSchema
    /// `false` keeps the option out of the MCP tool (`from-file`: stdin is the protocol stream).
    var mcp: Bool
    init(_ name: String, _ arity: CLIOptionArity, _ summary: String,
         schema: CLIValueSchema = .string, mcp: Bool = true) {
        self.name = name; self.arity = arity; self.summary = summary
        self.schema = schema; self.mcp = mcp
    }
}

enum CLIPositionals: Equatable {
    case none
    case one(String)
    /// One or more (`pocketdj library add ID...`): zero is a usage error.
    case many(String)
    /// Zero or more (`pocketdj settings get [KEY...]`): zero means "all" and is not an error.
    case optionalMany(String)
    /// Zero or one (`pocketdj collections import [FILE]`): the command supplies the value another way
    /// (for example `--content` over MCP). More than one is a usage error.
    case optionalOne(String)
}

/// The result of parsing: global flags, the resolved command, its options and positionals.
struct CLIInvocation {
    var json = false
    var timeout: TimeInterval?
    var noLaunch = false
    /// `["library","add"]`, or `["help"]` for help requests (`positionals` then names the topic).
    var commandPath: [String] = []
    var commandType: (any CLICommand.Type)?
    var options: [String: [String]] = [:]
    var positionals: [String] = []
    /// Set by `main` (`isatty(0) == 0` → false). Pure parsing defaults to the safe "do not read".
    var stdinIsTTY = true
    /// Raw bytes of stdin, for commands that take a binary file (`collections import -`). Set by `main`
    /// only when stdin is not a TTY; MCP and pure parsing leave it nil, so nothing reads stdin by accident.
    var stdinData: () -> Data? = { nil }

    var isHelp: Bool { commandPath == ["help"] }
    func flag(_ name: String) -> Bool { options[name] != nil }
    func value(_ name: String) -> String? { options[name]?.last }
    func values(_ name: String) -> [String] { options[name] ?? [] }
    /// `commandPath` joined the way it crosses the wire (`library.add`).
    var commandID: String { commandPath.joined(separator: ".") }
}

enum CLIArgumentParser {
    /// `argv` EXCLUDES the program name.
    static func parse(_ argv: [String], registry: CLICommandRegistry = CLICommandRegistry()) throws -> CLIInvocation {
        var inv = CLIInvocation()
        var rest: [String] = []
        var wantsHelp = false

        // Pass 1 — globals, anywhere before a bare `--`.
        var i = 0
        var afterDashDash = false
        while i < argv.count {
            let a = argv[i]
            if afterDashDash { rest.append(a); i += 1; continue }
            switch a {
            case "--": afterDashDash = true; rest.append(a)
            case "--json": inv.json = true
            case "--no-launch": inv.noLaunch = true
            case "--help", "-h": wantsHelp = true
            case "--version": rest.insert("version", at: 0)
            case "--timeout":
                i += 1
                guard i < argv.count else { throw CLIUsageError("--timeout needs a value (seconds)") }
                inv.timeout = try parseTimeout(argv[i])
            default:
                if a.hasPrefix("--timeout=") {
                    inv.timeout = try parseTimeout(String(a.dropFirst("--timeout=".count)))
                } else { rest.append(a) }
            }
            i += 1
        }

        // `help [command...]` and `<command> --help`.
        if rest.first == "help" || wantsHelp {
            inv.commandPath = ["help"]
            inv.positionals = rest.first == "help" ? Array(rest.dropFirst()) : rest.filter { !$0.hasPrefix("-") }
            return inv
        }
        guard !rest.isEmpty else {
            throw CLIUsageError("no command given", hint: "run `pocketdj help` for the command list")
        }
        guard let (type, tail) = registry.resolve(rest) else {
            let word = rest.first(where: { !$0.hasPrefix("-") }) ?? rest[0]
            throw CLIUsageError("unknown command '\(word)'", hint: "run `pocketdj help` for the command list")
        }
        inv.commandType = type
        inv.commandPath = type.path

        // Pass 2 — this command's options.
        let specs = Dictionary(uniqueKeysWithValues: type.options.map { ($0.name, $0) })
        var j = 0
        var positional: [String] = []
        while j < tail.count {
            let tok = tail[j]
            if tok == "--" { positional.append(contentsOf: tail[(j + 1)...]); break }
            guard tok.hasPrefix("--"), tok.count > 2 else {
                positional.append(tok); j += 1; continue
            }
            var name = String(tok.dropFirst(2))
            var inline: String?
            if let eq = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            guard let spec = specs[name] else {
                throw CLIUsageError("unknown option --\(name) for `\(type.path.joined(separator: " "))`",
                                    hint: "run `pocketdj help \(type.path.joined(separator: " "))`")
            }
            switch spec.arity {
            case .flag:
                if inline != nil { throw CLIUsageError("--\(name) does not take a value") }
                inv.options[name, default: []].append("true")
            case .value:
                if let inline { inv.options[name, default: []].append(inline) }
                else {
                    guard j + 1 < tail.count, !(tail[j + 1].hasPrefix("--") && tail[j + 1].count > 2) else {
                        throw CLIUsageError("--\(name) needs a value")
                    }
                    j += 1
                    inv.options[name, default: []].append(tail[j])
                }
            case .values:
                var got = 0
                if let inline { inv.options[name, default: []].append(inline); got += 1 }
                while j + 1 < tail.count, !tail[j + 1].hasPrefix("-") || tail[j + 1] == "-" {
                    j += 1
                    inv.options[name, default: []].append(tail[j]); got += 1
                }
                if got == 0 { throw CLIUsageError("--\(name) needs at least one value") }
            }
            j += 1
        }

        switch type.positionals {
        case .none:
            if let extra = positional.first {
                throw CLIUsageError("unexpected argument '\(extra)'",
                                    hint: "run `pocketdj help \(type.path.joined(separator: " "))`")
            }
        case .one(let label):
            guard positional.count == 1 else {
                throw CLIUsageError(positional.isEmpty ? "missing <\(label)>" : "expected one <\(label)>, got \(positional.count)",
                                    hint: positional.count > 1 ? "quote it: pocketdj \(type.path.joined(separator: " ")) \"two words\"" : nil)
            }
        case .many(let label):
            guard !positional.isEmpty else { throw CLIUsageError("missing <\(label)>") }
        case .optionalMany:
            break
        case .optionalOne(let label):
            guard positional.count <= 1 else {
                throw CLIUsageError("expected at most one <\(label)>, got \(positional.count)")
            }
        }
        inv.positionals = positional
        return inv
    }

    private static func parseTimeout(_ s: String) throws -> TimeInterval {
        guard let t = Double(s), t > 0, t <= 3600 else {
            throw CLIUsageError("--timeout must be between 0 and 3600 seconds, got '\(s)'")
        }
        return t
    }
}

// ============================================================================
// MARK: - Catalog id input
// ============================================================================

enum CLICatalogKind: String, Equatable, Hashable, Sendable {
    case song, album
}

struct CLICatalogID: Equatable, Hashable, Sendable {
    var kind: CLICatalogKind
    var id: String
}

enum CLIIDInput {
    /// Hard ceiling per invocation (the agent works sequentially; this keeps one run bounded).
    static let maxIDs = 2000

    static func isValidID(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 20 && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// Lines are `ID`, `song:ID` or `album:ID`; `#` starts a comment; blanks are skipped.
    /// Order-preserving, de-duplicated.
    static func parse(lines: [String], defaultKind: CLICatalogKind) throws -> [CLICatalogID] {
        var out: [CLICatalogID] = []
        var seen = Set<CLICatalogID>()
        for (n, raw) in lines.enumerated() {
            var line = raw
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            var kind = defaultKind
            var idPart = line
            if let colon = line.firstIndex(of: ":") {
                let prefix = line[..<colon].lowercased()
                guard let k = CLICatalogKind(rawValue: prefix) else {
                    throw CLIUsageError("line \(n + 1): unknown kind '\(prefix)' (use song: or album:)")
                }
                kind = k
                idPart = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard isValidID(idPart) else {
                throw CLIUsageError("line \(n + 1): '\(idPart.prefix(40))' is not a numeric Apple Music id")
            }
            let item = CLICatalogID(kind: kind, id: idPart)
            if seen.insert(item).inserted { out.append(item) }
        }
        return out
    }

    /// Gather ids from `--song` / `--album` / `--from-file` / stdin (shared by `library add|has`).
    ///
    /// Stdin is read for `--from-file -`, or when no ids were given at all and stdin is not a TTY.
    static func collect(_ inv: CLIInvocation, stdin: () -> [String]) throws -> [CLICatalogID] {
        let defaultKind: CLICatalogKind
        switch inv.value("kind") {
        case nil, "song"?: defaultKind = .song
        case "album"?: defaultKind = .album
        case let other?: throw CLIUsageError("--kind must be song or album, got '\(other)'")
        }
        var out: [CLICatalogID] = []
        var seen = Set<CLICatalogID>()
        func add(_ items: [CLICatalogID]) { for i in items where seen.insert(i).inserted { out.append(i) } }

        func flagIDs(_ name: String, _ kind: CLICatalogKind) throws {
            var ids: [CLICatalogID] = []
            for tok in inv.values(name) {
                for piece in tok.split(separator: ",") {
                    let id = piece.trimmingCharacters(in: .whitespaces)
                    guard isValidID(id) else {
                        throw CLIUsageError("--\(name): '\(id.prefix(40))' is not a numeric Apple Music id")
                    }
                    ids.append(CLICatalogID(kind: kind, id: id))
                }
            }
            add(ids)
        }
        try flagIDs("song", .song)
        try flagIDs("album", .album)

        var readStdin = false
        if let path = inv.value("from-file") {
            if path == "-" { readStdin = true }
            else {
                let text: String
                do { text = try String(contentsOfFile: path, encoding: .utf8) }
                catch {
                    let ns = error as NSError
                    let perm = ns.code == NSFileReadNoPermissionError
                        || (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EPERM)
                        || (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EACCES)
                    throw CLIUsageError(
                        perm ? "cannot read \(path): not permitted"
                             : "cannot read \(path): \(ns.localizedDescription)",
                        hint: perm ? "the tool is sandboxed; pipe the file instead: --from-file - < \(path)" : nil)
                }
                add(try parse(lines: text.components(separatedBy: .newlines), defaultKind: defaultKind))
            }
        } else if out.isEmpty && !inv.stdinIsTTY {
            readStdin = true
        }
        if readStdin { add(try parse(lines: stdin(), defaultKind: defaultKind)) }

        guard !out.isEmpty else {
            throw CLIUsageError("no ids given", hint: "use --song ID, --album ID, --from-file PATH, or pipe ids on stdin")
        }
        guard out.count <= maxIDs else { throw CLIUsageError("too many ids (\(out.count)); the limit is \(maxIDs) per run") }
        return out
    }
}
