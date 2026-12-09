import Foundation

/// The tool's only transport: one request over the agent's Unix socket.
///
/// Before a byte is sent the tool verifies WHO is listening (`verifier`): an impostor that took the
/// socket while PocketDJ was not running would otherwise receive every id and search term and could
/// forge any reply. Failures are `CLIClientFailure` (classification lives in Core so it is tested).
struct AgentClient {
    let socketPath: String
    /// Checks the connected peer is the signed PocketDJ app. nil = no check (never in production).
    var verifier: ((Int32) -> CLIPeerDecision)?

    /// Connect, verify, send, read exactly one response. `deadline` bounds the whole exchange.
    func send(_ request: CLIRequest, deadline: Date) throws -> CLIResponse {
        let fd: Int32
        do { fd = try CLIUnixSocket.connect(path: socketPath) }
        catch CLIUnixSocket.SocketError.pathTooLong(let p) { throw CLIClientFailure.other("socket path too long: \(p)") }
        catch { throw CLIClientFailure.unreachable("\(error)") }
        defer { close(fd) }
        CLIUnixSocket.setTimeouts(fd: fd, seconds: max(0.5, deadline.timeIntervalSinceNow))

        if let verifier, case .deny(let why) = verifier(fd) {
            throw CLIClientFailure.untrustedAgent(why)
        }
        do {
            try CLIFrameIO.writeFrame(request, fd: fd)
            return try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)
        } catch {
            throw CLIClientFailure.classify(error)
        }
    }

    /// Send, retrying while the agent is not (yet) answering until `deadline`. Retried: nothing
    /// listening, and a connection the agent closed without a reply (it quit, crashed, idled out or
    /// handed over mid-request — every v1 command is idempotent). A `closedWithoutReply` is retried a
    /// few times only: a persistent one is a bug worth reporting, not a reason to spin.
    /// `onUnreachable` runs once, before the first retry of an unreachable agent (the launcher).
    func sendWhenReady(_ request: CLIRequest, deadline: Date, maxClosedRetries: Int = 3,
                       onUnreachable: () -> Void = {}) throws -> CLIResponse {
        var closed = 0
        var announced = false
        while true {
            do { return try send(request, deadline: deadline) }
            catch let f as CLIClientFailure where f.isRetryable {
                if case .closedWithoutReply = f { closed += 1; if closed > maxClosedRetries { throw f } }
                if case .unreachable = f, !announced { announced = true; onUnreachable() }
                if Date() >= deadline { throw f }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }
}
