#if os(macOS)
import XCTest
@testable import PocketDJ

/// Server + client over a REAL Unix socket in a temp dir, with an injected verifier (the
/// code-signing half cannot run in an unsigned test host; its decision logic is `CLIPeerPolicyTests`).
final class CLIAgentLoopbackTests: XCTestCase {

    private var dir: URL!
    private var server: CLIAgentServer?

    override func setUpWithError() throws {
        // sun_path is ~104 bytes: stay under /tmp, not the long /var/folders temp dir.
        dir = URL(fileURLWithPath: "/tmp/pdjcli-\(UInt32.random(in: 0...999_999))", isDirectory: true)
    }
    override func tearDownWithError() throws {
        server?.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeRouter() -> CLIAgentRouter {
        let r = CLIAgentRouter(info: CLIAgentInfo(version: "9.9", build: "1", mode: "app"))
        r.register("echo") { req in .success(id: req.id, data: .object(["echo": .string(req.string("msg") ?? "")])) }
        r.register("slow") { req in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return .success(id: req.id, data: .string("done"))
        }
        return r
    }

    private func start(verifier: @escaping (Int32) -> CLIPeerDecision = { _ in .allow }) throws -> CLIAgentServer {
        let s = CLIAgentServer(directory: dir, router: makeRouter(), verifier: verifier)
        try s.start()
        server = s
        return s
    }

    private func call(_ req: CLIRequest, path: String? = nil) throws -> CLIResponse {
        let fd = try CLIUnixSocket.connect(path: path ?? CLIChannelPaths.socket(in: dir).path)
        defer { close(fd) }
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 5)
        try CLIFrameIO.writeFrame(req, fd: fd)
        return try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)
    }

    func testRoundTripStampsAgentAndKeepsRequestID() throws {
        _ = try start()
        let resp = try call(CLIRequest(command: "echo", args: ["msg": .string("hi")], id: "rid-1"))
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.id, "rid-1")
        XCTAssertEqual(resp.data?["echo"]?.stringValue, "hi")
        XCTAssertEqual(resp.agent?.version, "9.9")
        XCTAssertEqual(resp.agent?.mode, "app")
    }

    func testUnknownCommandAndProtocolMismatchOverTheWire() throws {
        _ = try start()
        XCTAssertEqual(try call(CLIRequest(command: "nope")).error?.code, .unknownCommand)
        XCTAssertEqual(try call(CLIRequest(command: "echo", v: 2)).error?.code, .protocolMismatch)
    }

    func testSocketAndDirectoryPermissions() throws {
        let s = try start()
        var st = stat()
        XCTAssertEqual(stat(dir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        XCTAssertEqual(stat(s.socketURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFSOCK)
    }

    func testRejectedCallerGetsNoBytesAndHandlerNeverRuns() throws {
        let ran = Ran()
        let s = CLIAgentServer(directory: dir, router: {
            let r = makeRouter(); r.register("echo") { req in ran.flag = true; return .success(id: req.id, data: .null) }; return r
        }(), verifier: { _ in .deny("test") })
        try s.start(); server = s
        let fd = try CLIUnixSocket.connect(path: s.socketURL.path)
        defer { close(fd) }
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 3)
        try? CLIFrameIO.writeFrame(CLIRequest(command: "echo"), fd: fd)
        XCTAssertThrowsError(try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)) { e in
            XCTAssertEqual(e as? CLIFrameError, .truncated, "a rejected peer sees a hang-up, not an error body")
        }
        XCTAssertFalse(ran.flag)
    }

    func testVerifierRunsBeforeAnythingIsRead() throws {
        let sawFD = Ran()
        _ = try start(verifier: { fd in
            // Nothing has been consumed from the socket yet: a non-blocking peek must see the request bytes intact.
            var b = [UInt8](repeating: 0, count: 4)
            usleep(150_000)
            let n = recv(fd, &b, 4, MSG_PEEK | MSG_DONTWAIT)
            sawFD.flag = n == 4
            return .allow
        })
        _ = try call(CLIRequest(command: "echo"))
        XCTAssertTrue(sawFD.flag)
    }

    func testGarbageAndOversizeFramesAreAnsweredOnceThenClosed() throws {
        let s = try start()
        // Oversize length claim.
        var fd = try CLIUnixSocket.connect(path: s.socketURL.path)
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 3)
        var huge = UInt32.max.bigEndian
        try CLIFrameIO.writeAll(fd: fd, data: Data(bytes: &huge, count: 4))
        XCTAssertEqual(try CLIFrameIO.readFrame(CLIResponse.self, fd: fd).error?.code, .badRequest)
        close(fd)
        // Garbage JSON.
        fd = try CLIUnixSocket.connect(path: s.socketURL.path)
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 3)
        var n = UInt32(4).bigEndian
        try CLIFrameIO.writeAll(fd: fd, data: Data(bytes: &n, count: 4) + Data("zzzz".utf8))
        XCTAssertEqual(try CLIFrameIO.readFrame(CLIResponse.self, fd: fd).error?.code, .badRequest)
        close(fd)
        // The server is still healthy.
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
    }

    func testConcurrentSlowRequestsAreServedInParallel() throws {
        _ = try start()
        let exp = expectation(description: "3 slow calls")
        exp.expectedFulfillmentCount = 3
        let t0 = Date()
        for _ in 0..<3 {
            DispatchQueue.global().async {
                if let r = try? self.call(CLIRequest(command: "slow")), r.ok { exp.fulfill() }
            }
        }
        wait(for: [exp], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.85, "not serialized")
    }

    func testSecondServerCannotTakeTheLockAndStopReleasesIt() throws {
        let first = try start()
        let second = CLIAgentServer(directory: dir, router: makeRouter(), verifier: { _ in .allow })
        XCTAssertThrowsError(try second.start()) { XCTAssertEqual($0 as? CLIAgentServer.StartError, .lockHeld) }
        // The loser must not have unlinked the live socket.
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
        first.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.socketURL.path))
        try second.start()
        server = second
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
    }

    func testStaleSocketFileIsReplacedWhileHoldingTheLock() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: CLIChannelPaths.socket(in: dir).path, contents: Data("stale".utf8))
        _ = try start()
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
    }

    func testTooLongSocketPathIsAClearError() {
        let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "d", count: 110), isDirectory: true)
        let s = CLIAgentServer(directory: long, router: makeRouter(), verifier: { _ in .allow })
        XCTAssertThrowsError(try s.start()) {
            guard case CLIAgentServer.StartError.pathProblem = $0 else { return XCTFail("\($0)") }
        }
    }

    private final class Ran: @unchecked Sendable { var flag = false }
}
#endif
