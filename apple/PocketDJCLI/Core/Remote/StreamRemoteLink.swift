import Foundation
import Network

/// One TCP connection carrying `StreamRemoteMessage` frames. `send`/`receive` are used strictly in turn.
final class StreamRemoteLink: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "com.levi.pocketdj.remote.link")
    private let lock = NSLock()
    private var startWaiter: CheckedContinuation<Void, Error>?
    private var timedOut = false

    init(_ connection: NWConnection) { self.connection = connection }

    /// Both ends: plain TCP (the payload is encrypted here), also over peer-to-peer Wi-Fi, so venue
    /// Wi-Fi that blocks devices from each other is not the end of the show.
    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let p = NWParameters(tls: nil, tcp: tcp)
        p.includePeerToPeer = true
        p.allowLocalEndpointReuse = true
        return p
    }

    private func finishStart(_ r: Result<Void, Error>) {
        lock.lock(); let w = startWaiter; startWaiter = nil; lock.unlock()
        w?.resume(with: r)
    }

    private var closedError: StreamRemoteError {
        lock.lock(); defer { lock.unlock() }
        return timedOut ? .timeout : .closed
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock(); startWaiter = c; lock.unlock()
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.finishStart(.success(()))
                case .failed(let e): self.finishStart(.failure(StreamRemoteError.unreachable("could not connect: \(e.localizedDescription)")))
                case .waiting(let e):
                    // Refused / no route: a one-shot command reports it now instead of waiting forever.
                    if case .posix = e { self.finishStart(.failure(StreamRemoteError.unreachable("could not connect: \(e.localizedDescription)"))); self.connection.cancel() }
                case .cancelled: self.finishStart(.failure(self.closedError))
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    /// Cancels the connection after `seconds`; whatever is waiting then throws `.timeout`.
    func deadline(_ seconds: TimeInterval) -> DispatchWorkItem {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.timedOut = true; self.lock.unlock()
            self.connection.cancel()
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    func send(_ m: StreamRemoteMessage) async throws {
        let data = try StreamRemoteWire.encode(m)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { e in
                if e != nil { c.resume(throwing: self.closedError) } else { c.resume() }
            })
        }
    }

    func receive() async throws -> StreamRemoteMessage {
        let n = try StreamRemoteWire.bodyLength(try await read(4))
        let body = try await read(n)
        guard let m = try? JSONDecoder().decode(StreamRemoteMessage.self, from: body) else {
            throw StreamRemoteError.protocolError("unreadable message")
        }
        guard m.v == StreamRemoteWire.version else { throw StreamRemoteError.protocolError("version \(m.v)") }
        return m
    }

    /// Receives, and turns an `error` frame or a wrong kind into a thrown error.
    func expect(_ kind: StreamRemoteMessage.Kind) async throws -> StreamRemoteMessage {
        let m = try await receive()
        if m.kind == .error { throw Self.error(m.error ?? "") }
        guard m.kind == kind else { throw StreamRemoteError.protocolError("unexpected \(m.kind.rawValue)") }
        return m
    }

    static func error(_ code: String) -> StreamRemoteError {
        switch code {
        case "not_paired": return .notPaired
        case "pairing_closed":
            return .declined("pairing is not open on the other device: in PocketDJ, Settings > Remote control, tap Pair a Remote")
        case "pairing_busy": return .declined("another remote is being paired right now")
        case "pairing_declined": return .declined("pairing was declined on the other device")
        case "pairing_expired": return .declined("nobody tapped Allow in time; try again")
        case "pairing_storage": return .declined("the other device could not save the pairing")
        default: return .protocolError(String(code.prefix(60)))
        }
    }

    private func read(_ n: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, _ in
                if let data, data.count == n { c.resume(returning: data) } else { c.resume(throwing: self.closedError) }
            }
        }
    }

    func close() { connection.cancel() }
}
