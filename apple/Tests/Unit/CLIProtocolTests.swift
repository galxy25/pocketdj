import XCTest
@testable import PocketDJ

final class CLIProtocolTests: XCTestCase {

    func testRequestFrameRoundTrip() throws {
        let req = CLIRequest(command: "library.add",
                             args: ["songs": .array([.string("1"), .string("2")]), "force": .bool(true), "n": .int(3)],
                             id: "abc")
        let frame = try CLIFrame.encode(req)
        XCTAssertEqual(frame.count, 4 + (frame.count - 4))
        let back = try XCTUnwrap(try CLIFrame.unpack(CLIRequest.self, from: frame))
        XCTAssertEqual(back.value, req)
        XCTAssertEqual(back.consumed, frame.count)
    }

    func testResponseRoundTripWithErrorAndAgent() throws {
        var r = CLIResponse.failure(id: "1", CLIErrorBody(.notAuthorized, "nope", hint: "open it"))
        r.agent = CLIAgentInfo(version: "1.0.6", build: "9", mode: "headless")
        let back = try XCTUnwrap(try CLIFrame.unpack(CLIResponse.self, from: try CLIFrame.encode(r)))
        XCTAssertEqual(back.value, r)
        XCTAssertEqual(back.value.error?.code.rawValue, "not_authorized")
    }

    func testHeaderIsBigEndianLength() throws {
        let frame = try CLIFrame.encode(CLIRequest(command: "status", id: "x"))
        let n = Int(frame[0]) << 24 | Int(frame[1]) << 16 | Int(frame[2]) << 8 | Int(frame[3])
        XCTAssertEqual(n, frame.count - 4)
    }

    func testIncompleteFrameWaits() throws {
        let frame = try CLIFrame.encode(CLIRequest(command: "status", id: "x"))
        XCTAssertNil(try CLIFrame.unpack(CLIRequest.self, from: frame.prefix(2)))
        XCTAssertNil(try CLIFrame.unpack(CLIRequest.self, from: frame.prefix(frame.count - 1)))
    }

    func testTwoFramesBackToBackConsumeOneAtATime() throws {
        let a = try CLIFrame.encode(CLIRequest(command: "a", id: "1"))
        let b = try CLIFrame.encode(CLIRequest(command: "b", id: "2"))
        let first = try XCTUnwrap(try CLIFrame.unpack(CLIRequest.self, from: a + b))
        XCTAssertEqual(first.value.command, "a")
        let rest = (a + b).dropFirst(first.consumed)
        XCTAssertEqual(try CLIFrame.unpack(CLIRequest.self, from: Data(rest))?.value.command, "b")
    }

    func testOversizeLengthIsRejectedBeforeAllocation() {
        var len = UInt32(CLIProtocol.maxFrameBytes + 1).bigEndian
        let header = Data(bytes: &len, count: 4)
        XCTAssertThrowsError(try CLIFrame.payloadLength(header: header)) {
            XCTAssertEqual($0 as? CLIFrameError, .oversize(CLIProtocol.maxFrameBytes + 1))
        }
        var huge = UInt32.max.bigEndian
        XCTAssertThrowsError(try CLIFrame.unpack(CLIRequest.self, from: Data(bytes: &huge, count: 4)))
    }

    func testGarbagePayloadIsMalformed() throws {
        var len = UInt32(5).bigEndian
        let frame = Data(bytes: &len, count: 4) + Data("{nope".utf8)
        XCTAssertThrowsError(try CLIFrame.unpack(CLIRequest.self, from: frame)) {
            XCTAssertEqual($0 as? CLIFrameError, .malformed)
        }
        // Valid JSON, wrong shape.
        let wrong = Data("{\"hello\":1}".utf8)
        var l2 = UInt32(wrong.count).bigEndian
        XCTAssertThrowsError(try CLIFrame.unpack(CLIRequest.self, from: Data(bytes: &l2, count: 4) + wrong))
    }

    func testEncodeRefusesOversizeBody() {
        let big = CLIRequest(command: "x", args: ["blob": .string(String(repeating: "a", count: CLIProtocol.maxFrameBytes))])
        XCTAssertThrowsError(try CLIFrame.encode(big))
    }

    func testJSONValueAccessors() throws {
        let v: CLIJSONValue = .object(["a": .array([.string("x"), .int(2), .null]), "b": .bool(true), "d": .double(1.5)])
        XCTAssertEqual(v["a"]?.arrayValue?.count, 3)
        XCTAssertEqual(v["b"]?.boolValue, true)
        XCTAssertNil(v["zzz"])
        let data = try JSONEncoder().encode(v)
        XCTAssertEqual(try JSONDecoder().decode(CLIJSONValue.self, from: data), v)
    }

    func testRequestHelpers() {
        let r = CLIRequest(command: "c", args: ["l": .array([.string("a"), .int(1), .string("b")]), "s": .string("v"), "n": .int(4)])
        XCTAssertEqual(r.strings("l"), ["a", "b"])
        XCTAssertEqual(r.string("s"), "v")
        XCTAssertEqual(r.int("n"), 4)
        XCTAssertFalse(r.bool("missing"))
        XCTAssertEqual(r.strings("missing"), [])
    }

    func testExitCodeMappingForEveryErrorCode() {
        let table: [(CLIErrorCode, CLIExitCode)] = [
            (.notAuthorized, .notAuthorized), (.noSubscription, .notAuthorized),
            (.accessDisabled, .accessDisabled), (.callerRejected, .accessDisabled),
            (.protocolMismatch, .protocolMismatch), (.badRequest, .usage), (.unknownCommand, .usage),
            (.agentUnreachable, .agentUnreachable), (.timeout, .timeout),
            (.upstream, .internalError), (.internalError, .internalError),
        ]
        for (code, exit) in table { XCTAssertEqual(CLIExitCode.from(code), exit, "\(code)") }
        XCTAssertEqual(CLIExitCode.ok.rawValue, 0)
        XCTAssertEqual(CLIExitCode.partial.rawValue, 1)
        XCTAssertEqual(CLIExitCode.usage.rawValue, 2)
        XCTAssertEqual(CLIExitCode.agentUnreachable.rawValue, 3)
        XCTAssertEqual(CLIExitCode.notAuthorized.rawValue, 4)
        XCTAssertEqual(CLIExitCode.accessDisabled.rawValue, 5)
        XCTAssertEqual(CLIExitCode.timeout.rawValue, 6)
        XCTAssertEqual(CLIExitCode.protocolMismatch.rawValue, 7)
        XCTAssertEqual(CLIExitCode.internalError.rawValue, 70)
    }

    func testChannelPaths() {
        let home = URL(fileURLWithPath: "/Users/x")
        let dir = CLIChannelPaths.directory(home: home)
        XCTAssertEqual(dir.path, "/Users/x/Library/Group Containers/EC27UF79GL.com.levi.pocketdj.cli")
        XCTAssertNil(CLIChannelPaths.socketPathProblem(CLIChannelPaths.socket(in: dir)))
        let long = URL(fileURLWithPath: "/" + String(repeating: "a", count: 120) + "/agent.sock")
        XCTAssertNotNil(CLIChannelPaths.socketPathProblem(long))
        XCTAssertThrowsError(try CLIUnixSocket.address(path: long.path))
        XCTAssertEqual(CLIChannelPaths.socket(in: dir).lastPathComponent, "agent.sock")
    }

    func testEnabledStateRoundTrip() throws {
        let s = CLIEnabledState(enabled: true, updatedAt: 12, appVersion: "1.0.6")
        XCTAssertEqual(try JSONDecoder().decode(CLIEnabledState.self, from: JSONEncoder().encode(s)), s)
    }

    func testBuildInfoFromInfoDictionary() {
        let b = CLIBuildInfo.from(["CFBundleShortVersionString": "1.2", "CFBundleVersion": "7"])
        XCTAssertEqual(b, CLIBuildInfo(version: "1.2", build: "7"))
        XCTAssertEqual(CLIBuildInfo.from(nil), CLIBuildInfo(version: "0", build: "0"))
    }
}
