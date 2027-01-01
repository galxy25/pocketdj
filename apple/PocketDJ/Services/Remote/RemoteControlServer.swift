#if os(iOS) || os(macOS)
import CryptoKit
import Foundation
import Network
import Observation
#if os(iOS)
import UIKit
#endif

/// The listening side of `pocketdj remote`: off until the owner turns on "Allow remote control".
/// Pairing needs the owner on this screen (a short window they open, a number they compare, a tap).
/// After that a remote can only drive playback. docs/design/stream-remote.md.
@MainActor
@Observable
final class RemoteControlServer {
    static let shared = RemoteControlServer()
    static let enabledKey = "pdj.remote.allowed"
    static let pairingWindow: TimeInterval = 180
    static let maxConnections = 8
    /// One remote uses one connection at a time; a noisy device must not take every place.
    static let maxPerHost = 3

    enum State: Equatable { case off, starting, ready, failed(String) }

    struct PairingRequest: Equatable, Identifiable {
        let id: UUID
        let clientName: String
        let code: String
    }

    private(set) var state: State = .off
    private(set) var enabled = false
    private(set) var clients: [StreamRemotePairedClient] = []
    /// Pairing is accepted until this moment (nil = closed).
    private(set) var pairingOpenUntil: Date?
    private(set) var pending: PairingRequest?
    private(set) var lastCommandAt: Date?
    private(set) var port: UInt16?
    /// The system confirmed this device's name on the network. `ready` alone doesn't say so: a name
    /// registered while the Local Network question is still open is dropped without an error, and
    /// tapping Allow does not bring it back (Neo, 2026-12-29 21:40).
    private(set) var advertised = false
    private(set) var advertiseRetries = 0
    /// Working, but remotes can only reach it by address.
    var isHidden: Bool { advertise && state == .ready && !advertised && advertiseRetries >= 2 }

    @ObservationIgnored var store: RemoteControlStore
    @ObservationIgnored var execute: (CLIRequest) async -> CLIResponse
    @ObservationIgnored var advertise = true
    @ObservationIgnored var preferredPort: UInt16? = StreamRemoteWire.defaultPort
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var links: [ObjectIdentifier: StreamRemoteLink] = [:]
    @ObservationIgnored private var decision: CheckedContinuation<Bool?, Never>?
    @ObservationIgnored private var pairingBusy = false
    @ObservationIgnored private var windowTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var advertiseTask: Task<Void, Never>?
    @ObservationIgnored private var wasInBackground = false

    init(store: RemoteControlStore = RemoteControlStore(),
         execute: @escaping (CLIRequest) async -> CLIResponse = { r in
             .failure(id: r.id, CLIErrorBody(.setupIncomplete, "PocketDJ is still starting; try again"))
         }) {
        self.store = store
        self.execute = execute
    }

    // MARK: On / off

    func setEnabled(_ on: Bool) {
        enabled = on
        advertiseRetries = 0
        if on {
            clients = store.load()?.clients ?? []
            ensureListening()
        } else {
            closePairing()
            stopListener()
            for l in links.values { l.close() }
            links = [:]
        }
    }

    func noteBackground() { wasInBackground = true }

    /// iOS can take a suspended app's listening socket away without a word, so coming back from the
    /// background replaces it (unless a command is running). A Control Center peek does not.
    func noteForeground() {
        guard enabled else { return }
        if wasInBackground, links.isEmpty { stopListener() }
        wasInBackground = false
        ensureListening()
    }

    /// Start, or start again after a failure.
    func ensureListening() {
        guard enabled else { return }
        guard listener == nil else { return }
        guard let doc = store.load() else { fail("locked"); return }
        clients = doc.clients
        // The id must survive relaunches, or a paired remote can no longer find this device.
        if doc.clients.isEmpty { _ = store.save(doc) }
        state = .starting
        startListener(serverId: doc.serverId, port: preferredPort)
    }

    private func startListener(serverId: String, port wanted: UInt16?) {
        generation += 1
        let gen = generation
        let p = wanted.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        guard let l = try? NWListener(using: StreamRemoteLink.parameters(), on: p) else {
            if wanted != nil { startListener(serverId: serverId, port: nil) } else { fail("could not listen") }
            return
        }
        if advertise {
            var txt = NWTXTRecord()
            txt[StreamRemoteWire.txtServerId] = serverId
            // No name given: the system uses the device's own Bonjour name.
            l.service = NWListener.Service(type: StreamRemoteWire.serviceType, txtRecord: txt)
            l.serviceRegistrationUpdateHandler = { [weak self] change in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    if case .add = change {
                        self.advertised = true; self.advertiseRetries = 0
                        self.advertiseTask?.cancel(); self.advertiseTask = nil
                        DiagLog.shared.log("remote", "advertised")
                    } else {
                        self.advertised = false
                        self.checkAdvertised()
                    }
                }
            }
        }
        // No system limit: it counts down and would stop the listener for good. The caps below do the work.
        l.newConnectionLimit = NWListener.InfiniteConnectionLimit
        l.stateUpdateHandler = { [weak self] s in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch s {
                case .ready:
                    self.state = .ready; self.retries = 0; self.port = l.port?.rawValue
                    DiagLog.shared.log("remote", "listening")
                    if self.advertise, !self.advertised { self.checkAdvertised() }
                case .waiting(let e): self.state = .failed(e.localizedDescription)
                case .failed(let e):
                    self.stopListener()
                    if wanted != nil, case .posix(let c) = e, c == .EADDRINUSE {
                        self.state = .starting
                        self.startListener(serverId: serverId, port: nil)
                    } else { self.fail(e.localizedDescription) }
                default: break
                }
            }
        }
        l.newConnectionHandler = { [weak self] c in
            Task { @MainActor in
                guard let self, self.enabled, self.links.count < Self.maxConnections,
                      self.links.values.filter({ Self.host($0.connection.endpoint) == Self.host(c.endpoint) }).count < Self.maxPerHost
                else { c.cancel(); return }
                await self.serve(StreamRemoteLink(c), serverId: serverId)
            }
        }
        listener = l
        l.start(queue: .main)
    }

    /// Replace the listener until its name is really out there; never while a remote is connected.
    private func checkAdvertised() {
        advertiseTask?.cancel()
        advertiseTask = Task { [weak self] in
            var waited = 0
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.enabled, !self.advertised else { return }
                waited += 1
                // Somebody is waiting at the pairing screen: be quick.
                let due = self.pairingOpenUntil != nil ? 4 : min(60, 4 << min(self.advertiseRetries, 4))
                guard waited >= due, self.links.isEmpty else { continue }
                self.advertiseRetries += 1
                DiagLog.shared.log("remote", "name not published; registering again (\(self.advertiseRetries))")
                self.advertiseTask = nil
                self.stopListener()
                self.ensureListening()
                return
            }
        }
    }

    private static func host(_ e: NWEndpoint) -> String {
        if case .hostPort(let h, _) = e { return "\(h)" }
        return "\(e)"
    }

    private func stopListener() {
        generation += 1
        retryTask?.cancel(); retryTask = nil
        advertiseTask?.cancel(); advertiseTask = nil
        advertised = false
        listener?.cancel(); listener = nil
        port = nil
        state = .off
    }

    private func fail(_ why: String) {
        state = .failed(why)
        DiagLog.shared.log("remote", "listener failed: \(why)")
        retries += 1
        let wait = min(60, 1 << min(retries, 6))
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.ensureListening()
        }
    }

    // MARK: Pairing (owner's side)

    func openPairing() {
        guard enabled else { return }
        pairingOpenUntil = Date().addingTimeInterval(Self.pairingWindow)
        windowTask?.cancel()
        windowTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pairingWindow) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.closePairing()
        }
    }

    func closePairing() {
        windowTask?.cancel(); windowTask = nil
        pairingOpenUntil = nil
        answer(nil)
    }

    /// The owner's tap. `id` guards against a tap meant for an earlier request.
    func decide(_ id: UUID, allow: Bool) {
        guard pending?.id == id else { return }
        answer(allow)
    }

    private func answer(_ v: Bool?) {
        pending = nil
        let d = decision; decision = nil
        d?.resume(returning: v)
    }

    func remove(_ client: StreamRemotePairedClient) {
        guard var doc = store.load() else { return }
        doc.clients.removeAll { $0.id == client.id }
        if store.save(doc) { clients = doc.clients }
    }

    // MARK: One connection

    private func serve(_ link: StreamRemoteLink, serverId: String) async {
        let key = ObjectIdentifier(link)
        links[key] = link
        defer { link.close(); links[key] = nil }
        let handshake = link.deadline(6)
        do {
            try await link.start()
            let first = try await link.receive()
            switch first.kind {
            case .pairStart: try await pair(link, first, serverId: serverId, handshake: handshake)
            case .hello: try await command(link, first, serverId: serverId, handshake: handshake)
            default: throw StreamRemoteError.protocolError("unexpected first message")
            }
        } catch {
            DiagLog.shared.log("remote", "connection ended: \((error as? StreamRemoteError)?.body.code.rawValue ?? "error")")
            // Give a peer that is still there a word; an unauthenticated reason only ever explains a refusal.
            if case .protocolError? = error as? StreamRemoteError { try? await link.send(.failure("protocol")) }
        }
        handshake.cancel()
    }

    private func pair(_ link: StreamRemoteLink, _ start: StreamRemoteMessage, serverId: String, handshake: DispatchWorkItem) async throws {
        guard let until = pairingOpenUntil, until > Date() else { try await link.send(.failure("pairing_closed")); return }
        guard !pairingBusy else { try await link.send(.failure("pairing_busy")); return }
        pairingBusy = true
        defer { pairingBusy = false }
        guard let commit = start.commit, commit.count == 32 else { throw StreamRemoteError.protocolError("no commitment") }

        let mine = Curve25519.KeyAgreement.PrivateKey()
        let spub = mine.publicKey.rawRepresentation, snonce = StreamRemoteCrypto.randomNonce()
        var s = StreamRemoteMessage(.pairServer)
        s.pub = spub; s.nonce = snonce; s.serverId = serverId; s.name = Self.deviceName
        try await link.send(s)

        let r = try await link.expect(.pairReveal)
        guard let cpub = r.pub, let cnonce = r.nonce, cnonce.count == StreamRemoteCrypto.nonceBytes,
              StreamRemoteCrypto.matches(commit, StreamRemoteCrypto.commitment(pub: cpub, nonce: cnonce)) else {
            throw StreamRemoteError.protocolError("commitment mismatch")
        }
        let t = StreamRemoteCrypto.pairTranscript(clientPub: cpub, serverPub: spub, clientNonce: cnonce, serverNonce: snonce)
        let psk = StreamRemoteCrypto.pairingKey(shared: try StreamRemoteCrypto.shared(mine, cpub), transcript: t)
        handshake.cancel()

        // The window may have closed while the keys were exchanged.
        guard pairingOpenUntil != nil else { try await link.send(.failure("pairing_expired")); return }
        let name = Self.cleanName(start.name)
        let request = PairingRequest(id: UUID(), clientName: name, code: StreamRemoteCrypto.code(t))
        let expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            if !Task.isCancelled, self?.pending?.id == request.id { self?.answer(nil) }
        }
        let allowed: Bool? = await withCheckedContinuation { c in decision = c; pending = request }
        expiry.cancel()
        guard allowed == true else {
            try await link.send(.failure(allowed == false ? "pairing_declined" : "pairing_expired")); return
        }
        let client = StreamRemotePairedClient(id: UUID().uuidString, name: name, key: psk, pairedAt: Date().timeIntervalSince1970)
        guard var doc = store.load(), doc.serverId == serverId else { try await link.send(.failure("pairing_storage")); return }
        doc.clients.append(client)
        guard store.save(doc) else { try await link.send(.failure("pairing_storage")); return }
        clients = doc.clients
        closePairing()
        DiagLog.shared.log("remote", "paired")
        let last = link.deadline(10)
        defer { last.cancel() }
        var done = StreamRemoteMessage(.pairDone)
        done.clientId = client.id
        done.mac = StreamRemoteCrypto.confirm(key: psk, transcript: t, clientId: client.id, serverId: serverId)
        try await link.send(done)
        _ = try? await link.receive()   // until the peer hangs up, so the answer is not cut off
    }

    private func command(_ link: StreamRemoteLink, _ hello: StreamRemoteMessage, serverId: String, handshake: DispatchWorkItem) async throws {
        guard let clientId = hello.clientId, let cpub = hello.pub, let cnonce = hello.nonce, cnonce.count == StreamRemoteCrypto.nonceBytes else {
            throw StreamRemoteError.protocolError("incomplete hello")
        }
        guard let client = clients.first(where: { $0.id == clientId }) else { try await link.send(.failure("not_paired")); return }
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let spub = mine.publicKey.rawRepresentation, snonce = StreamRemoteCrypto.randomNonce()
        let t = StreamRemoteCrypto.helloTranscript(clientId: clientId, serverId: serverId, clientPub: cpub, serverPub: spub,
                                             clientNonce: cnonce, serverNonce: snonce)
        var keys = StreamRemoteSessionKeys(pairingKey: client.key, shared: try StreamRemoteCrypto.shared(mine, cpub), transcript: t, isClient: false)
        var s = StreamRemoteMessage(.helloServer)
        s.pub = spub; s.nonce = snonce; s.mac = StreamRemoteCrypto.serverMAC(key: client.key, transcript: t)
        try await link.send(s)

        let m = try await link.expect(.box)
        let plain = try keys.open(m.box ?? Data())
        handshake.cancel()
        guard let request = try? JSONDecoder().decode(CLIRequest.self, from: plain) else { throw StreamRemoteError.protocolError("unreadable command") }
        // Removed, or switched off, while the keys were exchanged.
        guard enabled, clients.contains(client) else { return }
        lastCommandAt = Date()
        DiagLog.shared.telemetry("remote", "command \(request.command)")
        let response = await execute(request)
        let last = link.deadline(10)
        defer { last.cancel() }
        var out = StreamRemoteMessage(.box)
        out.box = try keys.seal(JSONEncoder().encode(response))
        try await link.send(out)
        _ = try? await link.receive()
    }

    // MARK: Names

    static var deviceName: String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Shown on the approval screen, so it must not be able to fake anything there: one short plain line.
    static func cleanName(_ s: String?) -> String {
        let ok = (s ?? "").unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || " '’-_.()".unicodeScalars.contains($0) }
        let out = String(String.UnicodeScalarView(ok)).trimmingCharacters(in: .whitespaces).prefix(40)
        return out.isEmpty ? "A Mac" : String(out)
    }
}
#endif
