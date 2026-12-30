import CryptoKit
import Foundation

// ============================================================================
// MARK: - Stream remote: wire format + crypto (shared by the tool and the app)
// ============================================================================
//
// `pocketdj remote …` drives playback on a paired iPhone or Mac over the local network.
// docs/design/stream-remote.md has the threat model and the message sequence.
//
// Every connection is one exchange: a pairing, or one command. Frames are a 4-byte big-endian
// length and a JSON `StreamRemoteMessage`. Only standard primitives (CryptoKit): X25519, HKDF-SHA256,
// HMAC-SHA256, ChaCha20-Poly1305.

enum StreamRemoteWire {
    static let version = 1
    static let serviceType = "_pdjremote._tcp"
    /// TXT key holding the listener's random server id (never the owner's or the device's name).
    static let txtServerId = "id"
    /// The port `--host` uses. The listener prefers it and falls back to any free port (Bonjour finds either).
    static let defaultPort: UInt16 = 47353
    static let maxFrame = 256 * 1024

    static func encode(_ m: StreamRemoteMessage) throws -> Data {
        let body = try JSONEncoder().encode(m)
        guard body.count <= maxFrame else { throw StreamRemoteError.protocolError("message too large") }
        var len = UInt32(body.count).bigEndian
        var out = Data(bytes: &len, count: 4)
        out.append(body)
        return out
    }

    static func bodyLength(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw StreamRemoteError.protocolError("short header") }
        let n = header.reduce(0) { ($0 << 8) | Int($1) }
        guard n > 0, n <= maxFrame else { throw StreamRemoteError.protocolError("bad frame length") }
        return n
    }
}

enum StreamRemoteError: Error, Equatable {
    case protocolError(String)
    case authentication(String)
    case notPaired
    /// The peer failed to prove it is the paired PocketDJ. Nothing was sent to it.
    case wrongPeer
    case declined(String)
    case unreachable(String)
    /// The connection went away before the command was sent: trying again is safe.
    case droppedBeforeCommand
    case timeout
    case closed

    var body: CLIErrorBody {
        switch self {
        case .protocolError(let m): return CLIErrorBody(.protocolMismatch, "the remote connection failed: \(m)", hint: "update PocketDJ on both devices")
        case .authentication(let m): return CLIErrorBody(.callerRejected, m, hint: "pair again: pocketdj remote pair")
        case .wrongPeer: return CLIErrorBody(.callerRejected, "that is not the PocketDJ this remote is paired with", hint: "pair again: pocketdj remote pair")
        case .notPaired: return CLIErrorBody(.callerRejected, "that PocketDJ does not know this remote", hint: "pair again: pocketdj remote pair")
        case .declined(let m): return CLIErrorBody(.callerRejected, m)
        case .unreachable(let m):
            return CLIErrorBody(.agentUnreachable, m,
                                hint: "on the phone: open PocketDJ, Settings > Remote control, Allow remote control; same Wi-Fi (or the phone's hotspot), or pass --host ADDRESS")
        case .droppedBeforeCommand:
            return CLIErrorBody(.agentUnreachable, "the connection dropped before the command was sent; nothing was changed", hint: "try again")
        case .timeout: return CLIErrorBody(.timeout, "the other PocketDJ did not answer in time; check `pocketdj remote status` before repeating a command")
        case .closed: return CLIErrorBody(.agentUnreachable, "the other PocketDJ closed the connection; check `pocketdj remote status` before repeating a command")
        }
    }
}

/// One frame. A flat struct with optionals keeps the format easy to read and to extend.
struct StreamRemoteMessage: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case pairStart, pairServer, pairReveal, pairDone
        case hello, helloServer, box
        case error
    }
    var v = StreamRemoteWire.version
    var kind: Kind
    var name: String?
    var clientId: String?
    var serverId: String?
    var pub: Data?
    var nonce: Data?
    var commit: Data?
    var mac: Data?
    var box: Data?
    var error: String?

    init(_ kind: Kind) { self.kind = kind }

    static func failure(_ code: String) -> StreamRemoteMessage {
        var m = StreamRemoteMessage(.error); m.error = code; return m
    }
}

/// A pairing as the tool stores it.
struct StreamRemotePairing: Codable, Equatable, Sendable {
    var serverId: String
    var serverName: String
    var clientId: String
    var key: Data
    /// Set when it was paired with `--host`: tried when Bonjour finds nothing.
    var host: String?
    var pairedAt: Double
}

enum StreamRemoteCrypto {
    static let nonceBytes = 32

    static func randomNonce() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    /// Length-prefixed concatenation, so no two field lists share an encoding.
    static func transcript(_ label: String, _ parts: [Data]) -> Data {
        var out = Data()
        for p in [Data(label.utf8)] + parts {
            var n = UInt32(p.count).bigEndian
            out.append(Data(bytes: &n, count: 4)); out.append(p)
        }
        return out
    }

    static func commitment(pub: Data, nonce: Data) -> Data {
        Data(SHA256.hash(data: transcript("pdj-remote/1 commit", [pub, nonce])))
    }

    static func pairTranscript(clientPub: Data, serverPub: Data, clientNonce: Data, serverNonce: Data) -> Data {
        transcript("pdj-remote/1 pair", [clientPub, serverPub, clientNonce, serverNonce])
    }

    /// The six digits both screens show. The client commits to its key first, so neither a rogue
    /// phone nor somebody in the middle can search for keys that give a matching number.
    static func code(_ pairTranscript: Data) -> String {
        let h = SHA256.hash(data: transcript("pdj-remote/1 code", [pairTranscript]))
        let n = h.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 1_000_000
        return String(format: "%06llu", n)
    }

    static func shared(_ key: Curve25519.KeyAgreement.PrivateKey, _ peer: Data) throws -> Data {
        guard let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer),
              let s = try? key.sharedSecretFromKeyAgreement(with: pub) else {
            throw StreamRemoteError.authentication("the other side sent a bad key")
        }
        return s.withUnsafeBytes { Data($0) }
    }

    static func derive(_ secret: Data, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(SHA256.hash(data: salt)),
                               info: Data(info.utf8), outputByteCount: 32)
    }

    static func pairingKey(shared: Data, transcript: Data) -> Data {
        derive(shared, salt: transcript, info: "pdj-remote/1 pairing").withUnsafeBytes { Data($0) }
    }

    static func confirm(key: Data, transcript: Data, clientId: String, serverId: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Self.transcript("pdj-remote/1 confirm", [transcript, Data(clientId.utf8), Data(serverId.utf8)]),
                                             using: SymmetricKey(data: key)))
    }

    static func helloTranscript(clientId: String, serverId: String, clientPub: Data, serverPub: Data,
                                clientNonce: Data, serverNonce: Data) -> Data {
        transcript("pdj-remote/1 hello", [Data(clientId.utf8), Data(serverId.utf8), clientPub, serverPub, clientNonce, serverNonce])
    }

    static func serverMAC(key: Data, transcript: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Self.transcript("pdj-remote/1 server", [transcript]), using: SymmetricKey(data: key)))
    }

    /// Constant-time.
    static func matches(_ a: Data?, _ b: Data) -> Bool {
        guard let a, a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// The two directions of one session. Counter nonces: a frame opens once, in order.
struct StreamRemoteSessionKeys {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(pairingKey: Data, shared: Data, transcript: Data, isClient: Bool) {
        let c2s = StreamRemoteCrypto.derive(shared + pairingKey, salt: transcript, info: "pdj-remote/1 client-to-server")
        let s2c = StreamRemoteCrypto.derive(shared + pairingKey, salt: transcript, info: "pdj-remote/1 server-to-client")
        sendKey = isClient ? c2s : s2c
        receiveKey = isClient ? s2c : c2s
    }

    private static func nonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var be = n.bigEndian
        return try ChaChaPoly.Nonce(data: Data(count: 4) + Data(bytes: &be, count: 8))
    }

    mutating func seal(_ plain: Data) throws -> Data {
        let b = try ChaChaPoly.seal(plain, using: sendKey, nonce: Self.nonce(sent))
        sent += 1
        return Data(b.ciphertext + b.tag)
    }

    mutating func open(_ data: Data) throws -> Data {
        guard data.count >= 16 else { throw StreamRemoteError.authentication("a message could not be verified") }
        do {
            let b = try ChaChaPoly.SealedBox(nonce: Self.nonce(received), ciphertext: data.dropLast(16), tag: data.suffix(16))
            let plain = try ChaChaPoly.open(b, using: receiveKey)
            received += 1
            return plain
        } catch { throw StreamRemoteError.authentication("a message could not be verified") }
    }
}
