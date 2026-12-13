#if os(macOS)
import Foundation
import os

/// The Unix-socket listener behind `pocketdj`. One request per connection; every connection is
/// verified (`verifier`) before any byte is read. A peer that fails verification gets ONE fixed
/// `caller_rejected` frame (it carries no information, and lets the real tool tell "rejected" apart
/// from "the agent went away", which is retryable) and is dropped. Rejected connections never count
/// as activity, so an unverified peer cannot keep the headless agent alive.
///
/// Ownership: `agent.lock` is held with `flock` for the server's lifetime; a stale socket file is
/// unlinked ONLY while holding that lock (so a live peer instance is never clobbered). The directory
/// is 0700 and the socket 0600.
final class CLIAgentServer {

    enum StartError: Error, Equatable {
        case lockHeld
        case pathProblem(String)
        case syscall(String, Int32)
    }

    private let directory: URL
    private let verifier: (Int32) -> CLIPeerDecision
    private let router: CLIAgentRouter
    private let onActivity: (() -> Void)?
    /// Reads the peer's current process token; compared before and after the frame (see
    /// `CLIPeerPolicy.sameProcess`). nil in tests that have no real peer identity.
    private let peerStamp: ((Int32) -> Data?)?
    private let log = Logger(subsystem: "com.levi.pocketdj", category: "cli-agent")

    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1
    private let stateLock = NSLock()
    private var stopped = true
    private let work = DispatchQueue(label: "com.levi.pocketdj.cli-agent.conn", attributes: .concurrent)
    /// Verified requests being served.
    private var inflight = 0
    /// Accepted connections that have not finished verification yet (counted AT ACCEPT, so the idle
    /// timer never sees a gap between `accept` and `serve`). Never counts as activity.
    private var pending = 0

    init(directory: URL, router: CLIAgentRouter,
         verifier: @escaping (Int32) -> CLIPeerDecision,
         peerStamp: ((Int32) -> Data?)? = nil,
         onActivity: (() -> Void)? = nil) {
        self.directory = directory; self.router = router
        self.verifier = verifier; self.peerStamp = peerStamp; self.onActivity = onActivity
    }

    var socketURL: URL { CLIChannelPaths.socket(in: directory) }
    var isRunning: Bool { stateLock.lock(); defer { stateLock.unlock() }; return !stopped }
    /// VERIFIED requests currently being served (the headless idle timer must not exit under one).
    var activeConnections: Int { stateLock.lock(); defer { stateLock.unlock() }; return inflight }
    /// Connections accepted but not yet verified/handed to a handler (milliseconds-long for a
    /// rejected peer). The idle timer must not exit while one is in this window, but it is not activity.
    var pendingConnections: Int { stateLock.lock(); defer { stateLock.unlock() }; return pending }

    /// Waits (polling) until no connection is pending or in flight, or `timeout` passes.
    /// Call after `stop()` so no new connection can arrive. Returns whether it drained.
    func waitUntilDrained(timeout: TimeInterval) async -> Bool {
        let limit = Date().addingTimeInterval(timeout)
        while Date() < limit {
            if activeConnections == 0 && pendingConnections == 0 { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return activeConnections == 0 && pendingConnections == 0
    }

    func start() throws {
        stateLock.lock()
        guard stopped else { stateLock.unlock(); return }
        stateLock.unlock()

        if let problem = CLIChannelPaths.socketPathProblem(socketURL) { throw StartError.pathProblem(problem) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)

        // 1. Arbitrate ownership.
        let lfd = open(CLIChannelPaths.lock(in: directory).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lfd >= 0 else { throw StartError.syscall("open lock", errno) }
        guard flock(lfd, LOCK_EX | LOCK_NB) == 0 else { close(lfd); throw StartError.lockHeld }

        // 2. Only now is a leftover socket provably stale.
        unlink(socketURL.path)
        let sfd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sfd >= 0 else { let e = errno; close(lfd); throw StartError.syscall("socket", e) }
        var one: Int32 = 1
        setsockopt(sfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        do {
            var addr = try CLIUnixSocket.address(path: socketURL.path)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw StartError.syscall("bind", errno) }
            chmod(socketURL.path, 0o600)
            guard listen(sfd, 8) == 0 else { throw StartError.syscall("listen", errno) }
        } catch {
            close(sfd); close(lfd); unlink(socketURL.path)
            throw error
        }
        _ = fcntl(sfd, F_SETFL, fcntl(sfd, F_GETFL) | O_NONBLOCK)

        stateLock.lock()
        lockFD = lfd; listenFD = sfd; stopped = false
        stateLock.unlock()
        log.info("agent listening")
        Thread.detachNewThread { [weak self] in self?.acceptLoop(sfd) }
    }

    func stop() {
        stateLock.lock()
        guard !stopped else { stateLock.unlock(); return }
        stopped = true
        let (sfd, lfd) = (listenFD, lockFD)
        listenFD = -1; lockFD = -1
        stateLock.unlock()
        if sfd >= 0 { close(sfd); unlink(socketURL.path) }
        if lfd >= 0 { flock(lfd, LOCK_UN); close(lfd) }
        log.info("agent stopped")
    }

    deinit { stop() }

    // MARK: Accept / serve

    private func acceptLoop(_ sfd: Int32) {
        while isRunning {
            var pfd = pollfd(fd: sfd, events: Int16(POLLIN), revents: 0)
            let n = poll(&pfd, 1, 500)
            if n <= 0 { continue }
            let cfd = accept(sfd, nil, nil)
            if cfd < 0 { continue }
            var one: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(cfd, F_SETFL, fcntl(cfd, F_GETFL) & ~O_NONBLOCK)
            stateLock.lock(); pending += 1; stateLock.unlock()
            work.async { [weak self] in self?.serve(cfd) }
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var counted = false   // moved from `pending` to `inflight`
        defer {
            stateLock.lock()
            if counted { inflight -= 1 } else { pending -= 1 }
            stateLock.unlock()
            if counted { onActivity?() }
        }

        // Verify BEFORE reading anything.
        let before = peerStamp?(fd)
        if case .deny(let why) = verifier(fd) {
            log.notice("rejected a connection: \(why, privacy: .public)")
            reject(fd)
            return
        }
        stateLock.lock(); pending -= 1; inflight += 1; stateLock.unlock()
        counted = true
        onActivity?()
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 10)
        let request: CLIRequest
        do { request = try CLIFrameIO.readFrame(CLIRequest.self, fd: fd) }
        catch {
            // Malformed/oversize/idle frame: answer once (the peer is verified), then hang up.
            let r = CLIResponse.failure(id: "", CLIErrorBody(.badRequest, "unreadable request"))
            try? CLIFrameIO.writeFrame(r, fd: fd)
            return
        }
        // The pid may have been exec'd between accept and the frame (a fork-then-exec peer); a
        // changed token means whoever wrote this frame is not what we verified. NARROWS the race,
        // it cannot close it — the handlers re-validate every argument regardless.
        if let peerStamp, !CLIPeerPolicy.sameProcess(before, peerStamp(fd)) {
            log.notice("rejected a connection: peer process changed after verification")
            reject(fd)
            return
        }
        // The handler may run as long as the CLI is willing to wait; only the write has a timeout.
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        log.info("request \(request.command, privacy: .public)")

        let box = ResultBox()
        let sem = DispatchSemaphore(value: 0)
        let router = self.router
        Task { box.value = await router.handle(request); sem.signal() }
        sem.wait()
        let response = box.value ?? .failure(id: request.id, CLIErrorBody(.internalError, "no response"))
        log.info("response \(request.command, privacy: .public) ok=\(response.ok, privacy: .public) code=\(response.error?.code.rawValue ?? "-", privacy: .public)")
        try? CLIFrameIO.writeFrame(response, fd: fd)
    }

    /// One fixed frame, no detail: the peer learns only that it was refused.
    private func reject(_ fd: Int32) {
        CLIUnixSocket.setTimeouts(fd: fd, seconds: 1)
        let r = CLIResponse.failure(id: "", CLIErrorBody(.callerRejected, "caller rejected"))
        try? CLIFrameIO.writeFrame(r, fd: fd)
    }

    private final class ResultBox: @unchecked Sendable { var value: CLIResponse? }
}
#endif
