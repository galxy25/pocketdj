import Foundation
import CryptoKit

// REMOTE DEBUG REQUESTS (Levi, 2026-12-15: "request any data you need from my app install").
// The pull half of the diag channel: the owner's CLI (`scripts/pdj-diag.mjs`) writes a SIGNED
// request into `diag-req/<platform>-<device8>/inbox.json`; the app polls that one object, verifies
// the signature, answers each request ONCE into `diag/<…>/resp-<id>-<stamp>.json`, and remembers
// the id. Design + threat model: docs/design/remote-diag-requests.md.

// MARK: - JSON value

/// A JSON value — the currency of snapshots, so every response passes through ONE allowlist
/// redactor (`DiagRedactor`) instead of trusting each collector.
indirect enum DiagValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([DiagValue])
    case object([String: DiagValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([DiagValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: DiagValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d.isFinite ? d : 0)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var intValue: Int? {
        switch self {
        case .int(let i): return i
        // Int(exactly:) — a huge finite double (1e300) must yield nil, never trap (a trapping
        // request would crash-loop the app until it expired).
        case .double(let d): return d.isFinite ? Int(exactly: d.rounded()) : nil
        case .string(let s): return Int(s)
        default: return nil
        }
    }
    var objectValue: [String: DiagValue]? { if case .object(let o) = self { return o }; return nil }

    /// Convenience lifts so collectors read naturally (`"n": .from(count)`).
    static func from(_ v: String?) -> DiagValue { v.map(DiagValue.string) ?? .null }
    static func from(_ v: Int?) -> DiagValue { v.map(DiagValue.int) ?? .null }
    static func from(_ v: Double?) -> DiagValue { v.map(DiagValue.double) ?? .null }
    static func from(_ v: Bool?) -> DiagValue { v.map(DiagValue.bool) ?? .null }
    static func from(_ v: [String]) -> DiagValue { .array(v.map(DiagValue.string)) }

    /// Decode arbitrary JSON (e.g. the stored settings document) into a value tree.
    static func parse(_ data: Data) -> DiagValue? { try? JSONDecoder().decode(DiagValue.self, from: data) }

    func jsonData(pretty: Bool = false) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        return (try? enc.encode(self)) ?? Data("null".utf8)
    }
}

// MARK: - Requests

enum DiagRequestType: String, CaseIterable, Sendable {
    case flush, state, settings, history, storage, verbose, deadair
}

/// The signed body. `device` binds a request to ONE install (`ios-3712BFDE`), `expiresAt` bounds
/// replay, `id` is the one-shot key.
struct DiagRequest: Codable, Equatable, Sendable {
    var v: Int = 1
    var id: String
    var device: String
    var type: String
    var args: [String: DiagValue]? = nil
    /// Epoch milliseconds.
    var issuedAt: Double
    var expiresAt: Double

    var requestType: DiagRequestType? { DiagRequestType(rawValue: type) }
    func intArg(_ k: String) -> Int? { args?[k]?.intValue }
    func stringArg(_ k: String) -> String? { args?[k]?.stringValue }
}

/// The wire form: the request JSON as an exact string plus its HMAC, so both sides MAC the
/// same bytes (no canonical-JSON dance between Node and Swift).
struct SignedDiagRequest: Codable, Equatable, Sendable {
    var payload: String
    var sig: String
}

/// `diag-req/<device>/inbox.json` — rewritten by the CLI (append new, prune answered/expired).
struct DiagInbox: Codable, Equatable, Sendable {
    var v: Int = 1
    var requests: [SignedDiagRequest]
}

enum DiagRequestAuth {
    static let context = "pocketdj-diag-req-v1"
    /// Max lifetime a request may claim (issuedAt → expiresAt). The CLI defaults to 24 h.
    static let maxLifetimeMs: Double = 7 * 24 * 3_600_000
    /// Clock-skew allowance for a request "issued in the future".
    static let skewMs: Double = 10 * 60_000

    /// MAC key derived from the diag-writer SECRET: only the holder of our credentials (the
    /// owner's CLI reads ~/.config/pocketdj/diag-writer-key.txt) can mint a valid request. This
    /// is the second lock — the first is IAM (the app's key can read `diag-req/*` but never
    /// write it), so a request must come from an admin AND carry the secret-derived MAC.
    static func macKey(secret: String) -> SymmetricKey {
        let k = HMAC<SHA256>.authenticationCode(for: Data(context.utf8), using: SymmetricKey(data: Data(secret.utf8)))
        return SymmetricKey(data: Data(k))
    }

    static func sign(payload: String, secret: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: macKey(secret: secret))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time verification (CryptoKit's `isValidAuthenticationCode`).
    static func verify(_ signed: SignedDiagRequest, secret: String) -> Bool {
        guard let mac = Data(hexString: signed.sig), mac.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data(signed.payload.utf8),
                                                      using: macKey(secret: secret))
    }

    enum Rejection: String, Error, Equatable {
        case badSignature, malformed, wrongDevice, expired, notYetValid, lifetimeTooLong, badId
    }

    /// Authenticate, then validate. Signature FIRST: nothing in an unauthenticated payload is
    /// even parsed. An unknown `type` is NOT a rejection — it is answered with ok:false.
    static func validate(_ signed: SignedDiagRequest, secret: String, device: String,
                         nowMs: Double) -> Result<DiagRequest, Rejection> {
        guard verify(signed, secret: secret) else { return .failure(.badSignature) }
        guard let req = try? JSONDecoder().decode(DiagRequest.self, from: Data(signed.payload.utf8)),
              req.v == 1 else { return .failure(.malformed) }
        guard isValidId(req.id) else { return .failure(.badId) }
        guard req.device == device else { return .failure(.wrongDevice) }
        guard req.issuedAt <= nowMs + skewMs else { return .failure(.notYetValid) }
        guard req.expiresAt > nowMs else { return .failure(.expired) }
        guard req.expiresAt - req.issuedAt <= maxLifetimeMs else { return .failure(.lifetimeTooLong) }
        return .success(req)
    }

    /// Ids land in an S3 key — keep them to a safe alphabet.
    static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 48 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

extension Data {
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func nib(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nib(chars[i]), let lo = nib(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }
}

// MARK: - One-shot ledger

/// Ids already answered on THIS install (UserDefaults). A request older than the retention
/// window has necessarily expired (`maxLifetimeMs` < retention), so pruning can never re-open one.
struct DiagDoneLedger {
    let defaults: UserDefaults
    var key = "pdj.diag.req.done.v1"
    static let retentionMs: Double = 30 * 24 * 3_600_000

    func contains(_ id: String) -> Bool { load()[id] != nil }

    func markDone(_ id: String, nowMs: Double) {
        var m = load()
        m[id] = nowMs
        m = m.filter { nowMs - $0.value < Self.retentionMs }
        defaults.set(m, forKey: key)
    }

    private func load() -> [String: Double] { defaults.dictionary(forKey: key) as? [String: Double] ?? [:] }
}

// MARK: - Processor

/// What a handler returns for one request (wrapped into the response envelope).
struct DiagResponse: Equatable, Sendable {
    var ok: Bool
    var data: DiagValue
    var error: String?
}

/// Polls the inbox and answers each authenticated request exactly once. Pure of the app: the
/// store, the secret, the clock and the handler are injected (unit-tested with fakes).
@MainActor
final class DiagRequestProcessor {
    typealias Handler = @MainActor (DiagRequest) async -> DiagResponse

    let store: DiagObjectStore
    let device: String
    let secret: () -> String?
    let ledger: DiagDoneLedger
    let handler: Handler
    var nowMs: () -> Double = { Date().timeIntervalSince1970 * 1000 }
    /// Envelope fields stamped into every response.
    var build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    /// `[diagreq]` lines (DiagLog in the app; captured in tests).
    var log: (String) -> Void = { _ in }
    /// After this many failed response PUTs a request is marked done anyway (answered never,
    /// but it must not loop forever re-running a heavy snapshot).
    static let maxAttempts = 3

    private var etag: String?
    private var inFlight: Set<String> = []
    private var attempts: [String: Int] = [:]
    private var polling = false
    /// Rejections already logged (by payload hash) — a bad inbox entry logs once, not per poll.
    private var loggedRejections: Set<Int> = []
    private var lastFetch: String?

    init(store: DiagObjectStore, device: String, secret: @escaping () -> String?,
         ledger: DiagDoneLedger, handler: @escaping Handler) {
        self.store = store
        self.device = device
        self.secret = secret
        self.ledger = ledger
        self.handler = handler
    }

    var inboxKey: String { "diag-req/\(device)/inbox.json" }

    /// One poll. Returns the ids answered by this call. Concurrent calls coalesce (the second
    /// returns []), so the timer, foreground and an error trigger can all fire freely.
    @discardableResult
    func poll(reason: String) async -> [String] {
        guard !polling, secret() != nil else { return [] }
        polling = true
        defer { polling = false }
        let result = await store.get(key: inboxKey, etag: etag)
        switch result {
        case .notModified:
            noteFetch("unchanged")
            return []
        case .missing(let code):
            etag = nil
            noteFetch("none(\(code))")
            return []
        case .failed(let err):
            noteFetch("failed \(err)")
            return []
        case .ok(let data, let newEtag):
            noteFetch("ok")
            guard let inbox = try? JSONDecoder().decode(DiagInbox.self, from: data) else {
                log("inbox malformed (\(data.count) bytes) reason=\(reason)")
                etag = newEtag
                return []
            }
            var answered: [String] = []
            var allSettled = true
            for signed in inbox.requests {
                switch await handle(signed, via: "inbox:\(reason)") {
                case .answered(let id): answered.append(id)
                case .retryLater: allSettled = false
                case .skipped: break
                }
            }
            // Only cache the ETag once every entry is settled — a failed response PUT must be
            // retried on the next poll even though the inbox bytes did not change.
            etag = allSettled ? newEtag : nil
            return answered
        }
    }

    enum Outcome: Equatable { case answered(String), retryLater, skipped }

    /// Authenticate + answer one signed request (inbox entries and silent-push payloads).
    func handle(_ signed: SignedDiagRequest, via: String) async -> Outcome {
        guard let secret = secret() else { return .skipped }
        let req: DiagRequest
        switch DiagRequestAuth.validate(signed, secret: secret, device: device, nowMs: nowMs()) {
        case .failure(let why):
            if loggedRejections.insert(signed.payload.hashValue).inserted {
                log("rejected reason=\(why.rawValue) via=\(via)")
            }
            return .skipped
        case .success(let r): req = r
        }
        guard !ledger.contains(req.id), !inFlight.contains(req.id) else { return .skipped }
        inFlight.insert(req.id)
        defer { inFlight.remove(req.id) }
        log("request id=\(req.id) type=\(req.type) via=\(via)")
        let response: DiagResponse
        if req.requestType == nil {
            response = DiagResponse(ok: false, data: .null, error: "unknown type '\(req.type)'")
        } else {
            response = await handler(req)
        }
        let body = envelope(req, response)
        let key = "diag/\(device)/resp-\(req.id)-\(Self.stamp(nowMs())).json"
        let outcome = await store.put(key: key, body: body)
        if outcome == .ok {
            ledger.markDone(req.id, nowMs: nowMs())
            attempts[req.id] = nil
            log("answered id=\(req.id) type=\(req.type) ok=\(response.ok) bytes=\(body.count)")
            return .answered(req.id)
        }
        let n = (attempts[req.id] ?? 0) + 1
        attempts[req.id] = n
        log("response upload FAILED id=\(req.id) attempt=\(n) err=\(outcome.errorText ?? "?")")
        if n >= Self.maxAttempts {
            ledger.markDone(req.id, nowMs: nowMs())
            return .skipped
        }
        return .retryLater
    }

    private func envelope(_ req: DiagRequest, _ r: DiagResponse) -> Data {
        var o: [String: DiagValue] = [
            "v": .int(1), "id": .string(req.id), "type": .string(req.type),
            "device": .string(device), "build": .string(build),
            "answeredAt": .string(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: nowMs() / 1000))),
            "ok": .bool(r.ok), "data": r.data,
        ]
        if let e = r.error { o["error"] = .string(e) }
        return DiagValue.object(o).jsonData(pretty: true)
    }

    private func noteFetch(_ s: String) {
        // Log only transitions of the fetch status (a 60 s poll must not spam the log).
        let bucket = s.hasPrefix("failed") ? "failed" : s
        guard bucket != lastFetch, s != "unchanged" else { return }
        lastFetch = bucket
        log("inbox \(s)")
    }

    /// `2026-12-15T07-12-03Z` — filename-safe ISO stamp.
    nonisolated static func stamp(_ ms: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: ms / 1000))
            .replacingOccurrences(of: ":", with: "-")
    }
}
