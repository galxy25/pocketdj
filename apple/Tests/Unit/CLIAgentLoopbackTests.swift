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

    func testRejectedCallerGetsOneFixedFrameAndHandlerNeverRuns() throws {
        let ran = Ran()
        let s = CLIAgentServer(directory: dir, router: {
            let r = makeRouter(); r.register("echo") { req in ran.flag = true; return .success(id: req.id, data: .null) }; return r
        }(), verifier: { _ in .deny("secret reason: team mismatch") })
        try s.start(); server = s
        let fd = try CLIUnixSocket.connect(path: s.socketURL.path)
        defer { close(fd) }
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 3)
        try? CLIFrameIO.writeFrame(CLIRequest(command: "echo"), fd: fd)
        // A fixed, information-free refusal (so the real tool can tell "rejected" from "agent went away")…
        let r = try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)
        XCTAssertEqual(r.error?.code, .callerRejected)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(r), as: UTF8.self).contains("secret"),
                       "the reason stays in the agent's log")
        // …then a hang-up.
        XCTAssertThrowsError(try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)) { XCTAssertEqual($0 as? CLIFrameError, .truncated) }
        XCTAssertFalse(ran.flag)
    }

    /// Finding: rejected connections used to bump inflight + call onActivity BEFORE verification, so an
    /// unverified peer connecting every minute kept the headless agent alive forever.
    func testRejectedConnectionsAreNeverActivityAndLeaveNoCounters() throws {
        let activity = Counter()
        let s = CLIAgentServer(directory: dir, router: makeRouter(), verifier: { _ in .deny("no") },
                               onActivity: { activity.bump() })
        try s.start(); server = s
        for _ in 0..<5 {
            let fd = try CLIUnixSocket.connect(path: s.socketURL.path)
            CLIUnixSocket.setTimeouts(fd: fd, seconds: 3)
            _ = try? CLIFrameIO.readFrame(CLIResponse.self, fd: fd)   // wait for the refusal + hang-up
            close(fd)
        }
        XCTAssertTrue(waitUntil { s.pendingConnections == 0 && s.activeConnections == 0 })
        XCTAssertEqual(activity.value, 0, "an unverified peer must not count as activity")
    }

    func testVerifiedRequestsDoCountAsActivity() throws {
        let activity = Counter()
        let s = CLIAgentServer(directory: dir, router: makeRouter(), verifier: { _ in .allow },
                               onActivity: { activity.bump() })
        try s.start(); server = s
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
        XCTAssertTrue(waitUntil { activity.value >= 1 && s.activeConnections == 0 })
    }

    /// The peer's process changed (exec'd) between accept and the frame: deny, never run the handler.
    func testPeerTokenChangeAfterVerificationIsRejected() throws {
        let ran = Ran()
        let reads = Counter()
        let s = CLIAgentServer(directory: dir, router: {
            let r = makeRouter(); r.register("echo") { req in ran.flag = true; return .success(id: req.id, data: .null) }; return r
        }(), verifier: { _ in .allow }, peerStamp: { _ in
            // First read (at accept) vs second read (after the frame) differ.
            Data([UInt8(truncatingIfNeeded: reads.bump())])
        })
        try s.start(); server = s
        let r = try call(CLIRequest(command: "echo"))
        XCTAssertEqual(r.error?.code, .callerRejected)
        XCTAssertFalse(ran.flag)
    }

    func testStableOrAbsentPeerStampIsServed() throws {
        let s = CLIAgentServer(directory: dir, router: makeRouter(), verifier: { _ in .allow },
                               peerStamp: { _ in Data([7, 7, 7]) })
        try s.start(); server = s
        XCTAssertTrue(try call(CLIRequest(command: "echo")).ok)
    }

    /// `stop()` closes the listener but must let a request already being served finish; the headless
    /// quit / hand-over waits on `waitUntilDrained` so it never turns a request into an EOF.
    func testStopThenDrainLetsAnInFlightRequestFinish() async throws {
        let s = try start()
        let result = ResultSlot()
        DispatchQueue.global().async { result.set(try? self.call(CLIRequest(command: "slow"))) }
        XCTAssertTrue(waitUntil { s.activeConnections == 1 }, "request is in flight")
        s.stop()
        let drained = await s.waitUntilDrained(timeout: 5)
        XCTAssertTrue(drained)
        XCTAssertTrue(waitUntil { result.get() != nil })
        XCTAssertEqual(result.get()?.data?.stringValue, "done")
    }

    func testVerifierRunsBeforeAnythingIsRead() throws {
        let sawFD = Ran()
        _ = try start(verifier: { fd in
            // Nothing has been consumed from the socket yet: wait (bounded, no fixed sleep) until the
            // client's 4 header bytes ARRIVE, and a peek must see them intact.
            var b = [UInt8](repeating: 0, count: 4)
            let deadline = Date().addingTimeInterval(5)
            var n = -1
            while Date() < deadline {
                n = recv(fd, &b, 4, MSG_PEEK | MSG_DONTWAIT)
                if n == 4 { break }
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&p, 1, 20)
            }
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

    /// Overlap is asserted directly (a gate that opens only once 3 handlers are inside at the same
    /// time), not by wall-clock, so machine load cannot flip it.
    func testConcurrentSlowRequestsAreServedInParallel() throws {
        let gate = Overlap(need: 3)
        let r = CLIAgentRouter(info: CLIAgentInfo(version: "9.9", build: "1", mode: "app"))
        r.register("slow") { req in
            await gate.enterAndWait()
            return .success(id: req.id, data: .string("done"))
        }
        let s = CLIAgentServer(directory: dir, router: r, verifier: { _ in .allow })
        try s.start(); server = s
        let exp = expectation(description: "3 slow calls")
        exp.expectedFulfillmentCount = 3
        for _ in 0..<3 {
            DispatchQueue.global().async {
                if let r = try? self.call(CLIRequest(command: "slow")), r.ok { exp.fulfill() }
            }
        }
        // Serialized serving can never get 3 handlers inside at once: the gate would stay shut and
        // this would time out.
        wait(for: [exp], timeout: 15)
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
    private final class Counter: @unchecked Sendable {
        private let l = NSLock(); private var n = 0
        @discardableResult func bump() -> Int { l.lock(); defer { l.unlock() }; n += 1; return n }
        var value: Int { l.lock(); defer { l.unlock() }; return n }
    }
    private final class ResultSlot: @unchecked Sendable {
        private let l = NSLock(); private var r: CLIResponse?
        func set(_ v: CLIResponse?) { l.lock(); r = v; l.unlock() }
        func get() -> CLIResponse? { l.lock(); defer { l.unlock() }; return r }
    }
    /// Opens once `need` callers are waiting at the same time.
    private actor Overlap {
        let need: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(need: Int) { self.need = need }
        func enterAndWait() async {
            await withCheckedContinuation { c in
                waiting.append(c)
                if waiting.count >= need { waiting.forEach { $0.resume() }; waiting.removeAll() }
            }
        }
    }
    /// Polls `condition` (bounded) — never a fixed sleep.
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if condition() { return true }; usleep(5_000) }
        return condition()
    }
}
#endif
