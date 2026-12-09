import XCTest
@testable import PocketDJ

/// The tool's decisions that used to live untested inside main.swift / AgentClient.swift.
final class CLIClientSupportTests: XCTestCase {

    // MARK: transport failure classification

    /// Finding: EOF and every read/write error became `caller_rejected` (exit 5, "reinstall the tool").
    func testAnAgentThatVanishesIsRetryableNotARejection() {
        XCTAssertEqual(CLIClientFailure.classify(CLIFrameError.truncated), .closedWithoutReply)
        for code in [POSIXErrorCode.ECONNRESET, .EPIPE, .ECONNABORTED, .ENOTCONN] {
            XCTAssertEqual(CLIClientFailure.classify(POSIXError(code)), .closedWithoutReply, "\(code)")
        }
        XCTAssertTrue(CLIClientFailure.closedWithoutReply.isRetryable)
        XCTAssertTrue(CLIClientFailure.unreachable("x").isRetryable)
        XCTAssertFalse(CLIClientFailure.timeout.isRetryable)
        XCTAssertFalse(CLIClientFailure.untrustedAgent("x").isRetryable)

        let body = CLIClientFailure.closedWithoutReply.errorBody(timeout: 30)
        XCTAssertEqual(body.code, .agentUnreachable)
        XCTAssertEqual(CLIExitCode.from(body.code), .agentUnreachable, "exit 3, never 5")
        XCTAssertFalse((body.hint ?? "").contains("reinstall"))
    }

    func testTimeoutsMalformedAndUntrustedMapToTheirOwnExitCodes() {
        for code in [POSIXErrorCode.EAGAIN, .ETIMEDOUT] {
            XCTAssertEqual(CLIClientFailure.classify(POSIXError(code)), .timeout)
        }
        XCTAssertEqual(CLIClientFailure.timeout.errorBody(timeout: 42).message, "timed out after 42 s")
        XCTAssertEqual(CLIExitCode.from(CLIClientFailure.timeout.errorBody(timeout: 1).code), .timeout)

        for e in [CLIFrameError.malformed, .oversize(99_999_999)] {
            let f = CLIClientFailure.classify(e)
            XCTAssertEqual(CLIExitCode.from(f.errorBody(timeout: 1).code), .protocolMismatch, "\(e)")
        }
        XCTAssertEqual(CLIExitCode.from(CLIClientFailure.untrustedAgent("x").errorBody(timeout: 1).code), .accessDisabled)
        XCTAssertEqual(CLIExitCode.from(CLIClientFailure.classify(POSIXError(.EIO)).errorBody(timeout: 1).code), .internalError)
        struct Odd: Error {}
        XCTAssertEqual(CLIExitCode.from(CLIClientFailure.classify(Odd()).errorBody(timeout: 1).code), .internalError)
        XCTAssertEqual(CLIClientFailure.classify(CLIClientFailure.timeout), .timeout, "already classified passes through")
    }

    // MARK: lenient error-code decoding

    /// Finding: an older tool facing a newer app failed to decode the WHOLE response and exited 5.
    func testUnknownErrorCodeDecodesAsInternalKeepingTheMessage() throws {
        let json = #"{"v":1,"id":"1","ok":false,"error":{"code":"rate_limited","message":"slow down","hint":"later"}}"#
        let r = try JSONDecoder().decode(CLIResponse.self, from: Data(json.utf8))
        XCTAssertEqual(r.error?.code, .internalError)
        XCTAssertEqual(r.error?.message, "slow down")
        XCTAssertEqual(CLIExitCode.from(r.error!.code), .internalError)
        // Known codes still round-trip by raw value.
        let known = try JSONDecoder().decode(CLIResponse.self, from: Data(json.replacingOccurrences(of: "rate_limited", with: "caller_rejected").utf8))
        XCTAssertEqual(known.error?.code, .callerRejected)
        let again = try JSONEncoder().encode(CLIErrorBody(.agentUntrusted, "m"))
        XCTAssertTrue(String(decoding: again, as: UTF8.self).contains("agent_untrusted"))
    }

    // MARK: request budget

    /// Finding: a flat 120 s could not cover a 2000-id batch (sequential POSTs), and the timeout hid
    /// every per-id outcome.
    func testDefaultTimeoutScalesWithTheBatch() {
        func req(_ songs: Int, _ albums: Int = 0) -> CLIRequest {
            CLIRequest(command: "library.add", args: [
                "songs": .array((0..<songs).map { .string(String($0)) }),
                "albums": .array((0..<albums).map { .string(String($0)) })])
        }
        XCTAssertEqual(CLIClientTimeouts.default(for: CLIRequest(command: "status")), 120)
        XCTAssertEqual(CLIClientTimeouts.default(for: req(1)), 120, "never below the old default")
        XCTAssertEqual(CLIClientTimeouts.default(for: req(600)), 630)
        XCTAssertEqual(CLIClientTimeouts.default(for: req(1000, 1000)), 2030)
        XCTAssertGreaterThan(CLIClientTimeouts.default(for: req(CLIIDInput.maxIDs)), 2000)
    }

    func testStorefrontValidation() {
        for ok in ["us", "gb", "jp"] { XCTAssertTrue(CLIStorefront.isValid(ok)) }
        for bad in ["", "u", "usa", "US", "u1", "us/", "../", "u s", "é", "us\n"] { XCTAssertFalse(CLIStorefront.isValid(bad), bad) }
    }

    func testOnlyAnAbsentInstanceMayBeOpened() {
        XCTAssertTrue(CLILaunchPolicy.shouldOpenApp(runningInstances: 0))
        XCTAssertFalse(CLILaunchPolicy.shouldOpenApp(runningInstances: 1), "a reopen would bounce a headless agent")
        XCTAssertFalse(CLILaunchPolicy.shouldOpenApp(runningInstances: 2))
    }

    #if os(macOS)
    /// `proc_pidpath` returns `/private/tmp/...` while `URL.resolvingSymlinksInPath` returns `/tmp/...`;
    /// the trust check compares canonical `realpath`s so a legitimate app under /tmp is not refused.
    func testCanonicalPathAgreesWithTheKernelsView() throws {
        let me = try XCTUnwrap(CLIAgentTrust.executablePath(pid: getpid()))
        XCTAssertEqual(CLIAgentTrust.canonical(me), me, "idempotent")
        XCTAssertEqual(CLIAgentTrust.canonical("/tmp"), "/private/tmp")
        XCTAssertNil(CLIAgentTrust.canonical("/definitely/not/here"))
    }

    /// A real socket pair: the listener is THIS test process, which is not a PocketDJ.app main
    /// executable, so the tool must refuse it (and must read uid + pid + path from the fd to say so).
    func testVerifyReadsTheRealPeerAndRefusesANonPocketDJListener() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }
        let t = CLIAgentTrust(ownUID: getuid(), enclosingAppExecutable: "/Applications/PocketDJ.app/Contents/MacOS/PocketDJ")
        guard case .deny(let why) = t.verify(fd: fds[0]) else { return XCTFail("expected deny") }
        XCTAssertFalse(why.contains("getpeereid"), "uid is readable; the path check is what refused: \(why)")
        // Same process => same uid, and trusting this process's own path makes the identical fd pass.
        let me = try XCTUnwrap(CLIAgentTrust.executablePath(pid: getpid()))
        let self_ = CLIAgentTrust(ownUID: getuid(), enclosingAppExecutable: me)
        // socketpair peers have no LOCAL_PEERPID on some systems; only assert when it is available.
        var pid: pid_t = 0; var len = socklen_t(4)
        if getsockopt(fds[0], 0, 0x002, &pid, &len) == 0, pid == getpid() {
            XCTAssertEqual(self_.verify(fd: fds[0]), .allow)
        }
    }
    #endif
}
