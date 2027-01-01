import CryptoKit
import Foundation
import Network

/// The controlling side: find a PocketDJ, pair with it, send it one command.
enum StreamRemoteClient {
    struct Found: Equatable, Sendable {
        var endpoint: NWEndpoint
        var serverId: String
        var name: String
    }

    // MARK: Discovery

    /// Browses until `enough` says so, or `seconds` pass. `failure` reports a refused browse
    /// (Local Network permission) instead of an empty list.
    static func browse(seconds: TimeInterval, enough: @escaping @Sendable ([Found]) -> Bool) async -> (found: [Found], failure: String?) {
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var done = false; var found: [Found] = []; var failure: String?
        }
        let params = NWParameters(); params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: StreamRemoteWire.serviceType, domain: nil), using: params)
        let queue = DispatchQueue(label: "com.levi.pocketdj.remote.browse")
        let box = Box()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            @Sendable func finish() {
                box.lock.lock(); let first = !box.done; box.done = true; box.lock.unlock()
                if first { browser.cancel(); c.resume() }
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .failed(let e), .waiting(let e):
                    box.lock.lock(); box.failure = e.localizedDescription; box.lock.unlock()
                    if case .failed = state { finish() }
                default: break
                }
            }
            browser.browseResultsChangedHandler = { results, _ in
                let list: [Found] = results.compactMap { r in
                    guard case .bonjour(let txt) = r.metadata, let id = txt[StreamRemoteWire.txtServerId],
                          case .service(let name, _, _, _) = r.endpoint else { return nil }
                    return Found(endpoint: r.endpoint, serverId: id, name: name)
                }
                box.lock.lock(); box.found = list; box.lock.unlock()
                if enough(list) { finish() }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + seconds) { finish() }
        }
        return (box.found, box.failure)
    }

    /// `host`, `host:port`, `[v6]:port`, bare v6.
    static func endpoint(host raw: String) -> NWEndpoint? {
        var host = raw.trimmingCharacters(in: .whitespaces), port = StreamRemoteWire.defaultPort
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let rest = host[host.index(after: close)...]
            if rest.hasPrefix(":") { guard let p = UInt16(rest.dropFirst()) else { return nil }; port = p } else if !rest.isEmpty { return nil }
            host = String(host[host.index(after: host.startIndex)..<close])
        } else if host.filter({ $0 == ":" }).count == 1, let c = host.firstIndex(of: ":") {
            guard let p = UInt16(host[host.index(after: c)...]) else { return nil }
            port = p; host = String(host[..<c])
        }
        guard !host.isEmpty, port > 0, let p = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: .init(host), port: p)
    }

    static func connect(_ endpoint: NWEndpoint) async throws -> StreamRemoteLink {
        let link = StreamRemoteLink(NWConnection(to: endpoint, using: StreamRemoteLink.parameters()))
        let d = link.deadline(10)
        defer { d.cancel() }
        do { try await link.start() } catch StreamRemoteError.timeout {
            throw StreamRemoteError.unreachable("the other PocketDJ did not answer")
        }
        return link
    }

    // MARK: Pairing

    /// `onCode` shows the six digits; the person compares them with the other screen and taps Allow there.
    static func pair(link: StreamRemoteLink, clientName: String, timeout: TimeInterval = 90,
                     onCode: (_ code: String, _ serverName: String) -> Void) async throws -> StreamRemotePairing {
        let d = link.deadline(timeout)
        defer { d.cancel(); link.close() }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let pub = key.publicKey.rawRepresentation, nonce = StreamRemoteCrypto.randomNonce()
        var start = StreamRemoteMessage(.pairStart)
        start.name = String(clientName.prefix(60))
        start.commit = StreamRemoteCrypto.commitment(pub: pub, nonce: nonce)
        try await link.send(start)

        let s = try await link.expect(.pairServer)
        guard let spub = s.pub, let snonce = s.nonce, snonce.count == StreamRemoteCrypto.nonceBytes, let serverId = s.serverId else {
            throw StreamRemoteError.protocolError("incomplete pairing answer")
        }
        var reveal = StreamRemoteMessage(.pairReveal)
        reveal.pub = pub; reveal.nonce = nonce
        try await link.send(reveal)

        let t = StreamRemoteCrypto.pairTranscript(clientPub: pub, serverPub: spub, clientNonce: nonce, serverNonce: snonce)
        let name = s.name ?? "PocketDJ"
        onCode(StreamRemoteCrypto.code(t), name)
        let psk = StreamRemoteCrypto.pairingKey(shared: try StreamRemoteCrypto.shared(key, spub), transcript: t)

        let done = try await link.expect(.pairDone)
        guard let clientId = done.clientId,
              StreamRemoteCrypto.matches(done.mac, StreamRemoteCrypto.confirm(key: psk, transcript: t, clientId: clientId, serverId: serverId)) else {
            throw StreamRemoteError.authentication("the pairing answer could not be verified")
        }
        return StreamRemotePairing(serverId: serverId, serverName: name, clientId: clientId, key: psk, host: nil,
                             pairedAt: Date().timeIntervalSince1970)
    }

    // MARK: One command

    static func send(_ request: CLIRequest, link: StreamRemoteLink, pairing: StreamRemotePairing, timeout: TimeInterval) async throws -> CLIResponse {
        let d = link.deadline(timeout)
        defer { d.cancel(); link.close() }
        let key = Curve25519.KeyAgreement.PrivateKey()
        let pub = key.publicKey.rawRepresentation, nonce = StreamRemoteCrypto.randomNonce()
        var hello = StreamRemoteMessage(.hello)
        hello.clientId = pairing.clientId; hello.pub = pub; hello.nonce = nonce
        let s: StreamRemoteMessage
        do {
            try await link.send(hello)
            s = try await link.expect(.helloServer)
        } catch StreamRemoteError.closed { throw StreamRemoteError.droppedBeforeCommand }
        guard let spub = s.pub, let snonce = s.nonce else { throw StreamRemoteError.protocolError("incomplete hello") }
        let t = StreamRemoteCrypto.helloTranscript(clientId: pairing.clientId, serverId: pairing.serverId, clientPub: pub,
                                             serverPub: spub, clientNonce: nonce, serverNonce: snonce)
        guard StreamRemoteCrypto.matches(s.mac, StreamRemoteCrypto.serverMAC(key: pairing.key, transcript: t)) else {
            throw StreamRemoteError.wrongPeer
        }
        var keys = StreamRemoteSessionKeys(pairingKey: pairing.key, shared: try StreamRemoteCrypto.shared(key, spub), transcript: t, isClient: true)
        var m = StreamRemoteMessage(.box)
        m.box = try keys.seal(JSONEncoder().encode(request))
        try await link.send(m)
        let answer = try await link.expect(.box)
        guard let r = try? JSONDecoder().decode(CLIResponse.self, from: keys.open(answer.box ?? Data())) else {
            throw StreamRemoteError.authentication("the answer could not be verified")
        }
        return r
    }
}
