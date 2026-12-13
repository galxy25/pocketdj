import XCTest
@testable import PocketDJ

/// A test command with every schema kind, so the generated schema and the argv round trip are tested
/// without depending on the real commands' behaviour.
private enum FakeMCPCommand: CLICommand {
    static let path = ["fake", "thing"]
    static let summary = "a fake"
    static let usage = "pocketdj fake thing"
    static let options: [CLIOptionSpec] = [
        .init("count", .value, "how many", schema: .integer(1, 3)),
        .init("mode", .value, "mode", schema: .enumeration(["a", "b"])),
        .init("ids", .values, "ids", schema: .pattern("^[0-9]+$")),
        .init("loud", .flag, "loud"),
        .init("hidden", .value, "never exposed", mcp: false),
    ]
    static let positionals = CLIPositionals.one("query")
    static let readOnly = true
    static var lastStdinIsTTY: Bool?

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        lastStdinIsTTY = inv.stdinIsTTY
        return CLIRequest(command: wireCommand, args: ["count": .int(Int(inv.value("count") ?? "1") ?? 1),
                                                       "query": .string(inv.positionals.joined(separator: " "))])
    }
    static func render(_ r: CLIResponse) -> String { "ok" }
}

/// A command that must not be exposed.
private enum HiddenMCPCommand: CLICommand {
    static let path = ["fake", "hidden"]
    static let summary = "hidden"
    static let exposedToMCP = false
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { CLIRequest(command: wireCommand) }
    static func render(_ r: CLIResponse) -> String { "" }
}

final class CLIMCPServerTests: XCTestCase {
    private var calls: [(String, [String: CLIJSONValue])] = []

    private func server(registry: CLICommandRegistry = CLICommandRegistry(),
                        instructions: String = "setup text") -> CLIMCPServer {
        CLIMCPServer(registry: registry, cli: CLIBuildInfo(version: "1.2", build: "9"), instructions: instructions) { [unowned self] type, inv, request in
            self.calls.append((type.wireCommand, request?.args ?? [:]))
            return CLIResponse.success(id: "t", data: .object(["echo": .string(inv.commandID)]))
        }
    }

    private func json(_ line: String?) throws -> [String: Any] {
        let s = try XCTUnwrap(line)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
    }

    private func rpc(_ method: String, id: Int = 1, params: String = "{}") -> String {
        "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"\(method)\",\"params\":\(params)}"
    }

    // MARK: framing

    func testCRLFIsTolerated() throws {
        let reply = try json(server().handle(line: rpc("ping") + "\r"))
        XCTAssertEqual(reply["id"] as? Int, 1)
        XCTAssertNotNil(reply["result"])
    }

    func testOversizeLineIsInvalidRequest() throws {
        let huge = String(repeating: "a", count: MCPProtocol.maxLineBytes + 1)
        let reply = try json(server().handle(line: huge))
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32600)
    }

    func testBatchArrayIsRejected() throws {
        let reply = try json(server().handle(line: "[" + rpc("ping") + "]"))
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertTrue(reply["id"] is NSNull)
    }

    func testParseFailureHasNullID() throws {
        let reply = try json(server().handle(line: "{not json"))
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32700)
        XCTAssertTrue(reply["id"] is NSNull)
    }

    func testNotificationsGetNoReply() {
        let s = server()
        XCTAssertNil(s.handle(line: "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"))
        XCTAssertNil(s.handle(line: "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}"))
        XCTAssertNil(s.handle(line: "{\"jsonrpc\":\"2.0\",\"method\":\"something/unknown\"}"))
        XCTAssertNil(s.handle(line: ""))
        XCTAssertNil(s.handle(line: "   "))
    }

    func testServeLoopAnswersEachLineUntilEOF() {
        var lines = [rpc("ping", id: 1), rpc("ping", id: 2)][...]
        var written: [String] = []
        server().serve(readLine: { lines.popFirst() }, write: { written.append($0) })
        XCTAssertEqual(written.count, 2)
        XCTAssertFalse(written.contains { $0.contains("\n") })
    }

    // MARK: methods

    func testInitializeEchoesSupportedVersion() throws {
        let reply = try json(server().handle(line: rpc("initialize", params: "{\"protocolVersion\":\"2024-11-05\"}")))
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, "2024-11-05")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["name"] as? String, "pocketdj")
        XCTAssertEqual((result["serverInfo"] as? [String: Any])?["version"] as? String, "1.2")
        XCTAssertEqual(result["instructions"] as? String, "setup text")
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
    }

    func testInitializeAnswersLatestForUnknownVersion() throws {
        let reply = try json(server().handle(line: rpc("initialize", params: "{\"protocolVersion\":\"1999-01-01\"}")))
        XCTAssertEqual((reply["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
    }

    func testPingAndUnknownMethod() throws {
        let ping = try json(server().handle(line: rpc("ping")))
        XCTAssertEqual((ping["result"] as? [String: Any])?.count, 0)
        let unknown = try json(server().handle(line: rpc("resources/list")))
        XCTAssertEqual((unknown["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testToolsListEqualsExposedRegistryCommands() throws {
        let reply = try json(server().handle(line: rpc("tools/list")))
        let tools = try XCTUnwrap((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        let expected = Set(CLICommandRegistry.all.filter { $0.exposedToMCP }.map { MCPToolCatalog.toolName(for: $0) })
        XCTAssertEqual(names, expected)
        XCTAssertFalse(names.contains("mcp"))
        XCTAssertTrue(names.contains("library_ensure"))
        XCTAssertTrue(names.contains("playback_now_playing"))
        XCTAssertTrue(names.contains("app_authorize_music"))
        // No nextCursor: everything in one page.
        XCTAssertNil((reply["result"] as? [String: Any])?["nextCursor"])
    }

    func testToolsListWithCustomRegistryHidesUnexposedCommands() throws {
        let registry = CLICommandRegistry(commands: [FakeMCPCommand.self, HiddenMCPCommand.self, MCPCommand.self])
        let reply = try json(server(registry: registry).handle(line: rpc("tools/list")))
        let tools = try XCTUnwrap((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["fake_thing"])
    }

    func testToolNameAndAnnotations() throws {
        let registry = CLICommandRegistry(commands: [FakeMCPCommand.self])
        let reply = try json(server(registry: registry).handle(line: rpc("tools/list")))
        let tool = try XCTUnwrap(((reply["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.first)
        let ann = try XCTUnwrap(tool["annotations"] as? [String: Any])
        XCTAssertEqual(ann["readOnlyHint"] as? Bool, true)
        XCTAssertEqual(ann["idempotentHint"] as? Bool, true)   // idempotent defaults to readOnly
        XCTAssertTrue((tool["description"] as? String ?? "").contains("pocketdj fake thing"))
    }

    func testUnknownToolIsInvalidParams() throws {
        let reply = try json(server().handle(line: rpc("tools/call", params: "{\"name\":\"nope\"}")))
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    // MARK: schemas

    private func schema(for command: any CLICommand.Type) -> [String: CLIJSONValue] {
        let tool = MCPToolCatalog.tools(registry: CLICommandRegistry(commands: [command]))[0]
        return tool.inputSchema.objectValue ?? [:]
    }

    func testSchemaForEachArityAndKind() throws {
        let fake = schema(for: FakeMCPCommand.self)
        let props = try XCTUnwrap(fake["properties"]?.objectValue)
        XCTAssertEqual(props["loud"]?["type"]?.stringValue, "boolean")
        XCTAssertEqual(props["count"]?["type"]?.stringValue, "integer")
        XCTAssertEqual(props["count"]?["minimum"]?.intValue, 1)
        XCTAssertEqual(props["count"]?["maximum"]?.intValue, 3)
        XCTAssertEqual(props["mode"]?["enum"]?.arrayValue?.compactMap(\.stringValue), ["a", "b"])
        XCTAssertEqual(props["ids"]?["type"]?.stringValue, "array")
        XCTAssertEqual(props["ids"]?["items"]?["pattern"]?.stringValue, "^[0-9]+$")
        XCTAssertEqual(props["query"]?["type"]?.stringValue, "string")
        XCTAssertEqual(fake["required"]?.arrayValue?.compactMap(\.stringValue), ["query"])
        XCTAssertEqual(fake["additionalProperties"]?.boolValue, false)
        XCTAssertNil(props["hidden"], "mcp:false options are left out")
    }

    func testOptionalManyPositionalIsOptionalArray() throws {
        // settings get [KEY...]: zero keys means "all", so the schema must not require the argument.
        let s = schema(for: SettingsGetCommand.self)
        let key = try XCTUnwrap(s["properties"]?["key"])
        XCTAssertEqual(key["type"]?.stringValue, "array")
        XCTAssertNil(key["minItems"])
        XCTAssertEqual(s["required"]?.arrayValue?.compactMap(\.stringValue) ?? [], [])
    }

    func testManyPositionalIsRequiredArray() throws {
        // One-or-more positionals: zero is a usage error, so the schema requires the argument with minItems 1.
        let s = schema(for: ManyFixtureCommand.self)
        let ids = try XCTUnwrap(s["properties"]?["id"])
        XCTAssertEqual(ids["type"]?.stringValue, "array")
        XCTAssertEqual(ids["minItems"]?.intValue, 1)
        XCTAssertEqual(s["required"]?.arrayValue?.compactMap(\.stringValue), ["id"])
    }

    func testFromFileIsNeverExposed() {
        let commands: [any CLICommand.Type] = [LibraryAddCommand.self, LibraryHasCommand.self, LibraryEnsureCommand.self]
        for command in commands {
            XCTAssertNil(schema(for: command)["properties"]?["from-file"], "\(command.path)")
        }
    }

    func testEveryToolAcceptsTimeoutAndNoCommandNamesIt() {
        for tool in MCPToolCatalog.tools(registry: CLICommandRegistry()) {
            let props = tool.inputSchema["properties"]?.objectValue ?? [:]
            let t = props[MCPToolCatalog.timeoutArgument]
            XCTAssertEqual(t?["minimum"]?.intValue, 1, tool.name)
            XCTAssertEqual(t?["maximum"]?.intValue, 3600, tool.name)
            for option in tool.command.options {
                XCTAssertNotEqual(option.name, MCPToolCatalog.timeoutArgument, "\(tool.name) declares a timeout option")
            }
        }
    }

    func testSettingsSetKeyIsTheAllowlistEnum() {
        let props = schema(for: SettingsSetCommand.self)["properties"]?.objectValue ?? [:]
        XCTAssertEqual(props["key"]?["enum"]?.arrayValue?.compactMap(\.stringValue), CLISettingsAllowlist.keys)
    }

    // MARK: tools/call

    private func callLine(_ name: String, _ args: String, id: Int = 7) -> String {
        rpc("tools/call", id: id, params: "{\"name\":\"\(name)\",\"arguments\":\(args)}")
    }

    func testToolCallBuildsTheSameRequestAsTheArgv() throws {
        calls = []
        _ = server().handle(line: callLine("library_add", "{\"song\":[\"123\",\"456\"],\"force\":true}"))
        let (wire, args) = try XCTUnwrap(calls.first)
        XCTAssertEqual(wire, "library.add")
        let inv = try CLIArgumentParser.parse(["library", "add", "--song=123", "--song=456", "--force", "--json"])
        let expected = try XCTUnwrap(try LibraryAddCommand.request(inv, stdin: { [] })).args
        XCTAssertEqual(args, expected)
    }

    func testToolCallSamplesForSeveralCommands() throws {
        calls = []
        let s = server()
        _ = s.handle(line: callLine("catalog_find", "{\"query\":\"daft punk\",\"limit\":5}"))
        _ = s.handle(line: callLine("settings_set", "{\"key\":\"scratchEnabled\",\"value\":\"on\"}"))
        _ = s.handle(line: callLine("playback_play", "{\"shuffle\":true}"))
        _ = s.handle(line: callLine("rip_status", "{\"job\":[\"j1\"]}"))
        XCTAssertEqual(calls.map(\.0), ["catalog.find", "settings.set", "playback.play", "rip.status"])
        XCTAssertEqual(calls[0].1["term"]?.stringValue, "daft punk")
        XCTAssertEqual(calls[0].1["limit"]?.intValue, 5)
        XCTAssertEqual(calls[1].1["key"]?.stringValue, "scratchEnabled")
        XCTAssertEqual(calls[2].1["mode"]?.stringValue, "resume")
        XCTAssertEqual(calls[2].1["shuffle"]?.boolValue, true)
        XCTAssertEqual(calls[3].1["jobs"]?.arrayValue?.compactMap(\.stringValue), ["j1"])
    }

    func testUsageErrorsComeBackAsIsErrorResults() throws {
        let reply = try json(server().handle(line: callLine("library_add", "{}")))
        XCTAssertNil(reply["error"], "a usage error is a tool result, not a JSON-RPC error")
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
    }

    func testSchemaViolationIsAnIsErrorResultAndNeverReachesTheTransport() throws {
        calls = []
        let reply = try json(server().handle(line: callLine("catalog_find", "{\"query\":\"x\",\"limit\":30}")))
        XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertTrue(calls.isEmpty)
        let extra = try json(server().handle(line: callLine("catalog_find", "{\"query\":\"x\",\"bogus\":1}")))
        XCTAssertEqual((extra["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testStdinIsNeverReadForToolCalls() {
        FakeMCPCommand.lastStdinIsTTY = nil
        let registry = CLICommandRegistry(commands: [FakeMCPCommand.self])
        _ = server(registry: registry).handle(line: callLine("fake_thing", "{\"query\":\"q\"}"))
        XCTAssertEqual(FakeMCPCommand.lastStdinIsTTY, true, "the tool passes stdinIsTTY = true so nothing reads stdin")
    }

    func testStructuredContentIsGatedByVersion() throws {
        let s = server()
        _ = s.handle(line: rpc("initialize", params: "{\"protocolVersion\":\"2024-11-05\"}"))
        let old = try json(s.handle(line: callLine("playback_now_playing", "{}")))
        let oldResult = try XCTUnwrap(old["result"] as? [String: Any])
        XCTAssertNil(oldResult["structuredContent"])
        XCTAssertNotNil(oldResult["content"])

        _ = s.handle(line: rpc("initialize", params: "{\"protocolVersion\":\"2025-06-18\"}"))
        let new = try json(s.handle(line: callLine("playback_now_playing", "{}")))
        let newResult = try XCTUnwrap(new["result"] as? [String: Any])
        let structured = try XCTUnwrap(newResult["structuredContent"] as? [String: Any])
        XCTAssertNotNil(structured["exitCode"])
        XCTAssertEqual(structured["command"] as? String, "playback.now-playing")
    }

    func testResultTextIsTheJSONEnvelope() throws {
        let reply = try json(server().handle(line: callLine("playback_now_playing", "{}")))
        let content = try XCTUnwrap(((reply["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(content["type"] as? String, "text")
        let envelope = try json(content["text"] as? String)
        XCTAssertEqual(envelope["ok"] as? Bool, true)
        XCTAssertEqual(envelope["command"] as? String, "playback.now-playing")
    }

    // MARK: settings through tools/call (the allowlist holds on the MCP path too)

    func testProtectedSettingsKeyIsRefusedAndNeverReachesTheTransport() throws {
        calls = []
        for key in ["ripToken", "cliAccessEnabled", "cloudSyncEnabled"] {
            let reply = try json(server().handle(line: callLine("settings_set", "{\"key\":\"\(key)\",\"value\":\"x\"}")))
            XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true, key)
        }
        XCTAssertTrue(calls.isEmpty, "a protected key must never reach the transport")
    }

    func testOutOfRangeSettingIsRefusedBeforeTheTransport() throws {
        calls = []
        let reply = try json(server().handle(line: callLine("settings_set", "{\"key\":\"autoMixFadeSeconds\",\"value\":99}")))
        XCTAssertEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertTrue(calls.isEmpty)
    }

    /// `settings get` with no keys reads every allowlisted key (an empty list is not a usage error).
    func testSettingsGetWithNoKeysReadsEveryAllowlistedKey() throws {
        calls = []
        let reply = try json(server().handle(line: callLine("settings_get", "{}")))
        XCTAssertNotEqual((reply["result"] as? [String: Any])?["isError"] as? Bool, true, "no usage error")
        let (wire, args) = try XCTUnwrap(calls.first)
        XCTAssertEqual(wire, "settings.get")
        XCTAssertEqual(args["keys"]?.arrayValue?.compactMap(\.stringValue), CLISettingsAllowlist.keys)
    }

    func testSettingsGetParsesWithoutKeys() throws {
        XCTAssertNoThrow(try CLIArgumentParser.parse(["settings", "get", "--json"]))
    }
}

/// A test-only command with one-or-more positionals (no shipped command uses `.many` today).
private enum ManyFixtureCommand: CLICommand {
    static let path = ["fixture", "many"]
    static let summary = "test fixture"
    static let positionals = CLIPositionals.many("id")
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }
    static func runLocal(_ inv: CLIInvocation, cli: CLIBuildInfo) -> CLIResponse {
        .failure(id: "local", CLIErrorBody(.internalError, "fixture"))
    }
    static func render(_ r: CLIResponse) -> String { renderError(r) }
}
