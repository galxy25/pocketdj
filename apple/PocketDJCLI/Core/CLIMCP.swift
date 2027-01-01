import Foundation

// ============================================================================
// MARK: - `pocketdj mcp`: a stdio Model Context Protocol server (pure, testable)
// ============================================================================
//
// Newline-delimited JSON-RPC 2.0 on stdin/stdout. No network listener. Every CLI command with
// `exposedToMCP` becomes a tool whose input schema is generated from the command's options and
// positionals, so a new command appears to Claude automatically. A tool call is NOT a second code
// path: the arguments are turned back into argv, parsed by `CLIArgumentParser`, turned into a
// request by `CLICommand.request`, and run by the same transport the terminal uses.
//
// Setup (one line): `claude mcp add --scope user pocketdj -- pocketdj mcp`
// See docs/design/pocketdj-cli.md §11.

enum MCPProtocol {
    static let supported = ["2025-06-18", "2025-03-26", "2024-11-05"]
    /// Used when the client asks for something we do not speak.
    static let latest = "2025-06-18"
    /// Hard ceiling on one inbound message (matches the socket frame ceiling).
    static let maxLineBytes = 4 * 1024 * 1024

    /// The client's version when we support it, otherwise our latest (the spec's rule).
    static func negotiate(_ requested: String?) -> String {
        if let requested, supported.contains(requested) { return requested }
        return latest
    }

    /// `structuredContent` exists from 2025-06-18 on; older clients get `content` only.
    static func supportsStructuredContent(_ version: String) -> Bool { version >= "2025-06-18" }

    enum ErrorCode {
        static let parse = -32700
        static let invalidRequest = -32600
        static let methodNotFound = -32601
        static let invalidParams = -32602
    }
}

/// One exposed command as an MCP tool.
struct MCPTool {
    let command: any CLICommand.Type
    let name: String
    let description: String
    let inputSchema: CLIJSONValue
    let readOnly: Bool
    let idempotent: Bool
}

enum MCPToolCatalog {
    /// Name of the optional argument every tool accepts (`timeout` in seconds, 1–3600).
    static let timeoutArgument = "timeoutSeconds"

    /// Path words joined with `_`, and `-` replaced by `_` (`library_ensure`, `playback_now_playing`).
    static func toolName(for command: any CLICommand.Type) -> String {
        command.path.joined(separator: "_").replacingOccurrences(of: "-", with: "_")
    }

    /// Every exposed command of the registry, in registry order.
    static func tools(registry: CLICommandRegistry) -> [MCPTool] {
        registry.commands.filter { $0.exposedToMCP }.map { c in
            MCPTool(command: c, name: toolName(for: c), description: description(for: c),
                    inputSchema: inputSchema(for: c), readOnly: c.readOnly, idempotent: c.idempotent)
        }
    }

    static func description(for c: any CLICommand.Type) -> String {
        c.summary + "\n\nUsage: " + c.usage
    }

    /// `{type:object, properties, required, additionalProperties:false}` built from the command.
    static func inputSchema(for c: any CLICommand.Type) -> CLIJSONValue {
        var props: [String: CLIJSONValue] = [:]
        var required: [String] = []
        for o in c.options where o.mcp {
            switch o.arity {
            case .flag:
                props[o.name] = .object(["type": .string("boolean"), "description": .string(o.summary)])
            case .value:
                props[o.name] = withDescription(valueSchema(o.schema), o.summary)
            case .values:
                props[o.name] = .object([
                    "type": .string("array"),
                    "description": .string(o.summary),
                    "items": valueSchema(o.schema),
                ])
            }
        }
        switch c.positionals {
        case .none:
            break
        case .one(let label):
            props[label] = .object(["type": .string("string"), "description": .string("<\(label)>")])
            required.append(label)
        case .optionalOne(let label):
            props[label] = .object(["type": .string("string"),
                                    "description": .string("<\(label)> (optional; a command may take its value another way)")])
        case .many(let label):
            props[label] = .object([
                "type": .string("array"), "minItems": .int(1),
                "items": .object(["type": .string("string")]),
                "description": .string("<\(label)>"),
            ])
            required.append(label)
        case .optionalMany(let label):
            // Optional: an empty list means "all" for the command (settings get reads every allowlisted key).
            props[label] = .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "description": .string("<\(label)> (optional; omit for all)"),
            ])
        }
        props[timeoutArgument] = .object([
            "type": .string("number"), "minimum": .int(1), "maximum": .int(3600),
            "description": .string("give up after this many seconds"),
        ])
        return .object([
            "type": .string("object"),
            "properties": .object(props),
            "required": .array(required.map { .string($0) }),
            "additionalProperties": .bool(false),
        ])
    }

    static func valueSchema(_ s: CLIValueSchema) -> CLIJSONValue {
        switch s {
        case .string:
            return .object(["type": .string("string")])
        case .integer(let lo, let hi):
            return .object(["type": .string("integer"), "minimum": .int(lo), "maximum": .int(hi)])
        case .number(let lo, let hi):
            return .object(["type": .string("number"), "minimum": .double(lo), "maximum": .double(hi)])
        case .enumeration(let values):
            return .object(["type": .string("string"), "enum": .array(values.map { .string($0) })])
        case .pattern(let p):
            return .object(["type": .string("string"), "pattern": .string(p)])
        }
    }

    private static func withDescription(_ schema: CLIJSONValue, _ text: String) -> CLIJSONValue {
        guard case .object(var o) = schema else { return schema }
        o["description"] = .string(text)
        return .object(o)
    }

    /// Arguments → argv for `CLIArgumentParser`: `[--timeout=N] path --json [--name=v]… [--flag] [-- positionals…]`.
    /// Inline `--name=value` for every value, so a value can never be mistaken for an option.
    static func argv(for c: any CLICommand.Type, arguments: [String: CLIJSONValue]) -> [String] {
        var out: [String] = []
        if let t = arguments[timeoutArgument]?.numberValue { out.append("--timeout=\(t)") }
        out += c.path
        out.append("--json")
        for o in c.options where o.mcp {
            guard let v = arguments[o.name] else { continue }
            switch o.arity {
            case .flag:
                if v.boolValue == true { out.append("--\(o.name)") }
            case .value:
                if let s = scalarString(v) { out.append("--\(o.name)=\(s)") }
            case .values:
                for item in v.arrayValue ?? [] { if let s = scalarString(item) { out.append("--\(o.name)=\(s)") } }
            }
        }
        var positionals: [String] = []
        switch c.positionals {
        case .none: break
        case .one(let label), .optionalOne(let label): if let s = arguments[label]?.stringValue { positionals.append(s) }
        case .many(let label), .optionalMany(let label): positionals = (arguments[label]?.arrayValue ?? []).compactMap(\.stringValue)
        }
        if !positionals.isEmpty { out.append("--"); out += positionals }
        return out
    }

    private static func scalarString(_ v: CLIJSONValue) -> String? {
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}

extension CLIJSONValue {
    /// Any JSON number as a Double (nil for anything else).
    var numberValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }
}

/// A deliberately small JSON Schema checker: the keywords the catalog generates (type, enum,
/// pattern, minimum/maximum, minItems, items, properties, required, additionalProperties:false).
enum MCPSchemaValidator {
    /// The first problem found, or nil when `value` satisfies `schema`.
    static func validate(_ value: CLIJSONValue, against schema: CLIJSONValue, path: String = "arguments") -> String? {
        guard case .object(let s) = schema else { return nil }
        if let t = s["type"]?.stringValue, !typeMatches(value, t) {
            return "\(path) must be \(articled(t))"
        }
        if let allowed = s["enum"]?.arrayValue, !allowed.contains(value) {
            let names = allowed.compactMap(\.stringValue).joined(separator: ", ")
            return "\(path) must be one of: \(names)"
        }
        if let pattern = s["pattern"]?.stringValue, let text = value.stringValue {
            let range = NSRange(location: 0, length: (text as NSString).length)
            if let re = try? NSRegularExpression(pattern: pattern),
               re.firstMatch(in: text, range: range) == nil {
                return "\(path) does not match \(pattern)"
            }
        }
        if let n = value.numberValue {
            if let lo = s["minimum"]?.numberValue, n < lo { return "\(path) must be at least \(lo)" }
            if let hi = s["maximum"]?.numberValue, n > hi { return "\(path) must be at most \(hi)" }
        }
        if let items = value.arrayValue {
            if let min = s["minItems"]?.intValue, items.count < min { return "\(path) needs at least \(min) item(s)" }
            if let itemSchema = s["items"] {
                for (i, item) in items.enumerated() {
                    if let p = validate(item, against: itemSchema, path: "\(path)[\(i)]") { return p }
                }
            }
        }
        if case .object(let obj) = value {
            let props = s["properties"]?.objectValue ?? [:]
            for key in (s["required"]?.arrayValue ?? []).compactMap(\.stringValue) where obj[key] == nil {
                return "missing required argument '\(key)'"
            }
            if s["additionalProperties"]?.boolValue == false {
                for key in obj.keys.sorted() where props[key] == nil {
                    return "unknown argument '\(key)'"
                }
            }
            for key in obj.keys.sorted() {
                if let ps = props[key], let v = obj[key], let p = validate(v, against: ps, path: key) { return p }
            }
        }
        return nil
    }

    private static func typeMatches(_ v: CLIJSONValue, _ type: String) -> Bool {
        switch (type, v) {
        case ("object", .object), ("array", .array), ("string", .string), ("boolean", .bool): return true
        case ("integer", .int): return true
        case ("integer", .double(let d)): return d == d.rounded() && abs(d) < 1e15
        case ("number", .int), ("number", .double): return true
        default: return false
        }
    }

    private static func articled(_ type: String) -> String {
        type == "integer" ? "an integer" : (type.hasPrefix("a") || type == "object" ? "an " + type : "a " + type)
    }
}

/// The MCP server: one JSON-RPC message in, at most one reply line out. Stateless except for the
/// negotiated protocol version. The transport is injected: the tool passes `CommandRunner`, tests pass
/// a fake, so the whole protocol is testable without a socket.
final class CLIMCPServer {
    typealias Transport = (any CLICommand.Type, CLIInvocation, CLIRequest?) -> CLIResponse

    private let registry: CLICommandRegistry
    private let cli: CLIBuildInfo
    private let instructions: String
    private let transport: Transport
    private let tools: [String: MCPTool]
    private(set) var negotiatedVersion = MCPProtocol.latest

    init(registry: CLICommandRegistry = CLICommandRegistry(), cli: CLIBuildInfo, instructions: String = "",
         transport: @escaping Transport) {
        self.registry = registry
        self.cli = cli
        self.instructions = instructions
        self.transport = transport
        var byName: [String: MCPTool] = [:]
        for t in MCPToolCatalog.tools(registry: registry) { byName[t.name] = t }
        self.tools = byName
    }

    /// Blocking loop: read a line, answer it, until `readLine` returns nil (EOF).
    func serve(readLine: () -> String?, write: (String) -> Void) {
        while let line = readLine() {
            if let reply = handle(line: line) { write(reply) }
        }
    }

    /// One inbound line → the reply line (nil = nothing to say: notifications, blank lines).
    func handle(line raw: String) -> String? {
        var line = raw
        if line.hasSuffix("\r") { line.removeLast() }
        if line.utf8.count > MCPProtocol.maxLineBytes {
            return encode(errorReply(id: .null, code: MCPProtocol.ErrorCode.invalidRequest,
                                     message: "message exceeds 4 MiB"))
        }
        if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }

        let message: CLIJSONValue
        do { message = try JSONDecoder().decode(CLIJSONValue.self, from: Data(line.utf8)) }
        catch {
            return encode(errorReply(id: .null, code: MCPProtocol.ErrorCode.parse, message: "parse error"))
        }
        guard case .object(let obj) = message else {
            let why = message.arrayValue != nil ? "batch requests are not supported" : "message must be a JSON object"
            return encode(errorReply(id: .null, code: MCPProtocol.ErrorCode.invalidRequest, message: why))
        }
        guard let method = obj["method"]?.stringValue else {
            // A reply from the client (no method) or garbage: only a request with an id gets an answer.
            if let id = obj["id"] {
                return encode(errorReply(id: id, code: MCPProtocol.ErrorCode.invalidRequest, message: "missing method"))
            }
            return nil
        }
        // Notifications (no id) are never answered; `notifications/*` are acknowledged by silence.
        if method.hasPrefix("notifications/") { return nil }
        guard let id = obj["id"] else { return nil }

        switch method {
        case "initialize":
            negotiatedVersion = MCPProtocol.negotiate(obj["params"]?["protocolVersion"]?.stringValue)
            return encode(resultReply(id: id, result: .object([
                "protocolVersion": .string(negotiatedVersion),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object(["name": .string("pocketdj"), "version": .string(cli.version)]),
                "instructions": .string(instructions),
            ])))
        case "ping":
            return encode(resultReply(id: id, result: .object([:])))
        case "tools/list":
            let list = tools.values.sorted { $0.name < $1.name }.map(toolJSON)
            return encode(resultReply(id: id, result: .object(["tools": .array(list)])))
        case "tools/call":
            return callTool(id: id, params: obj["params"])
        default:
            return encode(errorReply(id: id, code: MCPProtocol.ErrorCode.methodNotFound,
                                     message: "method not found: \(method)"))
        }
    }

    // MARK: tools/call

    private func callTool(id: CLIJSONValue, params: CLIJSONValue?) -> String {
        guard case .object(let p)? = params, let name = p["name"]?.stringValue else {
            return encode(errorReply(id: id, code: MCPProtocol.ErrorCode.invalidParams,
                                     message: "tools/call needs a tool name"))
        }
        guard let tool = tools[name] else {
            return encode(errorReply(id: id, code: MCPProtocol.ErrorCode.invalidParams, message: "unknown tool: \(name)"))
        }
        // Null arguments mean "not given".
        var args: [String: CLIJSONValue] = [:]
        switch p["arguments"] ?? .object([:]) {
        case .object(let o): args = o.filter { !$0.value.isNull }
        case .null: break
        default:
            return encode(resultReply(id: id, result: toolError("arguments must be an object")))
        }
        if let problem = MCPSchemaValidator.validate(.object(args), against: tool.inputSchema) {
            return encode(resultReply(id: id, result: toolError(problem)))
        }

        let argv = MCPToolCatalog.argv(for: tool.command, arguments: args)
        var inv: CLIInvocation
        do { inv = try CLIArgumentParser.parse(argv, registry: registry) }
        catch let e as CLIUsageError {
            return encode(resultReply(id: id, result: toolError(e.message + (e.hint.map { " (\($0))" } ?? ""))))
        } catch {
            return encode(resultReply(id: id, result: toolError("\(error)")))
        }
        // The tool never reads stdin: stdin is the protocol stream.
        inv.stdinIsTTY = true
        guard let type = inv.commandType else {
            return encode(resultReply(id: id, result: toolError("no command resolved")))
        }
        let request: CLIRequest?
        do { request = try type.request(inv, stdin: { [] }) }
        catch let e as CLIUsageError {
            return encode(resultReply(id: id, result: toolError(e.message + (e.hint.map { " (\($0))" } ?? ""))))
        } catch {
            return encode(resultReply(id: id, result: toolError("\(error)")))
        }

        let response = transport(type, inv, request)
        let exit = type.exitCode(response)
        let envelope = CLIJSON.envelope(command: inv.commandID, response: response, cli: cli)
        let text = String(decoding: envelope, as: UTF8.self)
        var result: [String: CLIJSONValue] = [
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(!response.ok),
        ]
        if MCPProtocol.supportsStructuredContent(negotiatedVersion),
           case .object(var structured)? = try? JSONDecoder().decode(CLIJSONValue.self, from: envelope) {
            structured["exitCode"] = .int(Int(exit.rawValue))
            result["structuredContent"] = .object(structured)
        }
        return encode(resultReply(id: id, result: .object(result)))
    }

    private func toolError(_ message: String) -> CLIJSONValue {
        let text = "error: \(message)"
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(true),
        ])
    }

    private func toolJSON(_ t: MCPTool) -> CLIJSONValue {
        .object([
            "name": .string(t.name),
            "description": .string(t.description),
            "inputSchema": t.inputSchema,
            "annotations": .object([
                "readOnlyHint": .bool(t.readOnly),
                "idempotentHint": .bool(t.idempotent),
                "destructiveHint": .bool(!t.readOnly),
            ]),
        ])
    }

    // MARK: JSON-RPC envelopes

    private func resultReply(id: CLIJSONValue, result: CLIJSONValue) -> CLIJSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    private func errorReply(id: CLIJSONValue, code: Int, message: String) -> CLIJSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id,
                 "error": .object(["code": .int(code), "message": .string(message)])])
    }

    /// One line: no pretty printing, so a reply can never span two lines on stdout.
    func encode(_ value: CLIJSONValue) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return (try? enc.encode(value)).map { String(decoding: $0, as: UTF8.self) }
            ?? "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"internal\"}}"
    }
}
