import Foundation

/// The tool's only transport: one request over the agent's Unix socket.
struct AgentClient {
    let socketPath: String

    enum Failure: Error, Equatable {
        case unreachable(String)
        case timeout
        case protocolError(String)
    }

    /// Connect, send, read exactly one response. `deadline` bounds the whole exchange.
    func send(_ request: CLIRequest, deadline: Date) throws -> CLIResponse {
        let fd: Int32
        do { fd = try CLIUnixSocket.connect(path: socketPath) }
        catch CLIUnixSocket.SocketError.pathTooLong(let p) { throw Failure.protocolError("socket path too long: \(p)") }
        catch { throw Failure.unreachable("\(error)") }
        defer { close(fd) }
        CLIUnixSocket.setTimeouts(fd: fd, seconds: max(0.5, deadline.timeIntervalSinceNow))
        do {
            try CLIFrameIO.writeFrame(request, fd: fd)
            return try CLIFrameIO.readFrame(CLIResponse.self, fd: fd)
        } catch let e as POSIXError where e.code == .EAGAIN || e.code == .ETIMEDOUT {
            throw Failure.timeout
        } catch CLIFrameError.truncated {
            // The agent hangs up without answering when it rejects the caller.
            throw Failure.protocolError("the agent closed the connection (it may have rejected this caller)")
        } catch {
            throw Failure.protocolError("\(error)")
        }
    }

    /// Send, retrying while nothing is listening yet (the agent is still starting) until `deadline`.
    /// Only "unreachable" is retried; any other failure is final. No probe connections: every
    /// connection the agent sees is a real, verifiable request.
    func sendWhenReady(_ request: CLIRequest, deadline: Date) throws -> CLIResponse {
        while true {
            do { return try send(request, deadline: deadline) }
            catch Failure.unreachable(let why) {
                if Date() >= deadline { throw Failure.unreachable(why) }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }
}
