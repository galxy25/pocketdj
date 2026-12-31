import Foundation

// ============================================================================
// MARK: - pocketdj CLI wire protocol (shared by the tool and the app's agent)
// ============================================================================
//
// One request per connection. Frame = 4-byte big-endian length + UTF-8 JSON.
//   request  {v:1, id, command:"library.add", args:{...}}
//   response {v:1, id, ok, data?, error?:{code,message,hint?}}
// `kind:"event"` frames are RESERVED for future streaming commands (rip progress, playback).
//
// No tokens ever cross this channel: MusicKit attaches the developer + user tokens inside the app
// process. See docs/design/pocketdj-cli.md.

enum CLIProtocol {
    static let version = 1
    /// A hard ceiling on a single frame. Requests are tiny (ids) and responses are bounded by the
    /// search/limit caps, so anything near this is garbage or hostile.
    static let maxFrameBytes = 4 * 1024 * 1024
}

// MARK: JSON value

/// A tiny Codable JSON tree so request `args` and response `data` can carry any command's shape
/// without the protocol layer knowing about it (the registry is the extension point, not this file).
enum CLIJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([CLIJSONValue])
    case object([String: CLIJSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([CLIJSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: CLIJSONValue].self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "unsupported JSON value") }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    // Accessors (nil when the shape doesn't match — callers treat that as "absent").
    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var intValue: Int? {
        switch self { case .int(let i): return i; case .double(let d): return Int(d); default: return nil }
    }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    var arrayValue: [CLIJSONValue]? { if case .array(let a) = self { return a }; return nil }
    var objectValue: [String: CLIJSONValue]? { if case .object(let o) = self { return o }; return nil }
    var isNull: Bool { if case .null = self { return true }; return false }

    subscript(key: String) -> CLIJSONValue? { objectValue?[key] }
}

// MARK: Request / response

struct CLIRequest: Codable, Equatable, Sendable {
    var v: Int
    var id: String
    /// Dotted command path, e.g. `library.add`.
    var command: String
    var args: [String: CLIJSONValue]

    init(command: String, args: [String: CLIJSONValue] = [:],
         id: String = UUID().uuidString, v: Int = CLIProtocol.version) {
        self.v = v; self.id = id; self.command = command; self.args = args
    }

    func strings(_ key: String) -> [String] { args[key]?.arrayValue?.compactMap(\.stringValue) ?? [] }
    func string(_ key: String) -> String? { args[key]?.stringValue }
    func int(_ key: String) -> Int? { args[key]?.intValue }
    func bool(_ key: String) -> Bool { args[key]?.boolValue ?? false }
}

/// Stable machine-readable failure codes. The raw value is what crosses the wire and what
/// `--json` prints, so renaming one is a breaking change.
enum CLIErrorCode: String, Codable, Equatable, Sendable {
    case notAuthorized = "not_authorized"
    case noSubscription = "no_subscription"
    case accessDisabled = "access_disabled"
    case callerRejected = "caller_rejected"
    /// The CLI refused to talk to whatever is listening (it is not the signed PocketDJ app).
    case agentUntrusted = "agent_untrusted"
    case protocolMismatch = "protocol_mismatch"
    case badRequest = "bad_request"
    case unknownCommand = "unknown_command"
    case agentUnreachable = "agent_unreachable"
    case timeout
    case upstream
    /// The headless agent cannot serve this command; the full app must start (retry shortly).
    case appRequired = "app_required"
    case notFound = "not_found"
    /// First-run setup in PocketDJ is unfinished (the cloud-restore rule). Do not bypass it.
    case setupIncomplete = "setup_incomplete"
    /// Another operation owns the audio (a Mix Together session, an audible Mix) right now.
    case busy
    case internalError = "internal"

    /// Lenient decode: an older tool facing a newer app must still show the message, not fail the
    /// whole response. An unknown code is an internal error (exit 70), never a caller rejection.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CLIErrorCode(rawValue: raw) ?? .internalError
    }
}

struct CLIErrorBody: Codable, Equatable, Sendable {
    var code: CLIErrorCode
    var message: String
    var hint: String?
    init(_ code: CLIErrorCode, _ message: String, hint: String? = nil) {
        self.code = code; self.message = message; self.hint = hint
    }
}

/// Who answered: stamped on every response so `--json` can report `meta.agent` / `meta.agentMode`.
struct CLIAgentInfo: Codable, Equatable, Sendable {
    var version: String
    var build: String
    /// `app` (the full app is running) or `headless` (the window-less agent process).
    var mode: String
}

struct CLIResponse: Codable, Equatable, Sendable {
    var v: Int
    var id: String
    var ok: Bool
    var data: CLIJSONValue?
    var error: CLIErrorBody?
    var agent: CLIAgentInfo?

    static func success(id: String, data: CLIJSONValue) -> CLIResponse {
        CLIResponse(v: CLIProtocol.version, id: id, ok: true, data: data, error: nil, agent: nil)
    }
    static func failure(id: String, _ error: CLIErrorBody, data: CLIJSONValue? = nil) -> CLIResponse {
        CLIResponse(v: CLIProtocol.version, id: id, ok: false, data: data, error: error, agent: nil)
    }
}

// MARK: Exit codes

/// Process exit codes — a contract for scripts and Claude sessions (documented in
/// docs/design/pocketdj-cli.md).
enum CLIExitCode: Int32, Equatable, Sendable {
    case ok = 0
    /// Some ids did not make it (`not_found` / `error`; for `has`, any missing).
    case partial = 1
    case usage = 2
    case agentUnreachable = 3
    case notAuthorized = 4
    case accessDisabled = 5
    case timeout = 6
    case protocolMismatch = 7
    /// `collections import` found a conflict and wrote nothing (the file differs from the library's copy).
    /// Run again with `--keep-both` to add it as a separate copy.
    case conflict = 8
    case internalError = 70

    static func from(_ code: CLIErrorCode) -> CLIExitCode {
        switch code {
        case .notAuthorized, .noSubscription: return .notAuthorized
        case .accessDisabled, .callerRejected, .agentUntrusted: return .accessDisabled
        case .protocolMismatch: return .protocolMismatch
        case .badRequest, .unknownCommand: return .usage
        case .agentUnreachable: return .agentUnreachable
        case .timeout: return .timeout
        case .upstream, .internalError: return .internalError
        case .appRequired: return .agentUnreachable
        case .notFound, .busy: return .partial
        case .setupIncomplete: return .notAuthorized
        }
    }
}

// MARK: Framing

enum CLIFrameError: Error, Equatable {
    case oversize(Int)
    case malformed
    case truncated
}

enum CLIFrame {
    static let headerBytes = 4

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        // Slashes are not escaped: base64 has many, and an escape costs a byte each against the frame budget.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(value)
        guard body.count <= CLIProtocol.maxFrameBytes else { throw CLIFrameError.oversize(body.count) }
        var len = UInt32(body.count).bigEndian
        var out = Data(bytes: &len, count: 4)
        out.append(body)
        return out
    }

    /// Length from a 4-byte header, rejecting an oversize claim BEFORE any allocation.
    static func payloadLength(header: Data) throws -> Int {
        guard header.count == headerBytes else { throw CLIFrameError.truncated }
        let n = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard Int(n) <= CLIProtocol.maxFrameBytes else { throw CLIFrameError.oversize(Int(n)) }
        return Int(n)
    }

    static func decode<T: Decodable>(_ type: T.Type, payload: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: payload) }
        catch { throw CLIFrameError.malformed }
    }

    /// Decode one whole frame from a buffer (`nil` while it is still incomplete).
    static func unpack<T: Decodable>(_ type: T.Type, from buffer: Data) throws -> (value: T, consumed: Int)? {
        guard buffer.count >= headerBytes else { return nil }
        let n = try payloadLength(header: buffer.prefix(headerBytes))
        guard buffer.count >= headerBytes + n else { return nil }
        let start = buffer.startIndex + headerBytes
        let value = try decode(T.self, payload: buffer[start..<(start + n)])
        return (value, headerBytes + n)
    }
}

// MARK: Blocking fd I/O (used by both ends; plain POSIX so it works with any stream socket)

enum CLIFrameIO {
    static func readExactly(fd: Int32, count: Int) throws -> Data {
        var out = Data(count: count)
        var got = 0
        while got < count {
            let n = out.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress!.advanced(by: got), count - got)
            }
            if n > 0 { got += n }
            else if n == 0 { throw CLIFrameError.truncated }
            else if errno == EINTR { continue }
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return out
    }

    static func readFrame<T: Decodable>(_ type: T.Type, fd: Int32) throws -> T {
        let header = try readExactly(fd: fd, count: CLIFrame.headerBytes)
        let n = try CLIFrame.payloadLength(header: header)
        let payload = n == 0 ? Data() : try readExactly(fd: fd, count: n)
        return try CLIFrame.decode(T.self, payload: payload)
    }

    static func writeAll(fd: Int32, data: Data) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: sent), data.count - sent)
            }
            if n > 0 { sent += n }
            else if n < 0 && errno == EINTR { continue }
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    static func writeFrame<T: Encodable>(_ value: T, fd: Int32) throws {
        try writeAll(fd: fd, data: try CLIFrame.encode(value))
    }
}

// MARK: Channel locations

/// Where the agent socket and its sidecar files live. Pure path math — the tool and the app both
/// call this so they can never disagree.
enum CLIChannelPaths {
    /// Team-prefixed (macOS style) app group: needs no provisioning profile.
    static let groupIdentifier = "EC27UF79GL.com.levi.pocketdj.cli"
    /// `sockaddr_un.sun_path` is 104 bytes including the NUL.
    static let maxSocketPathBytes = 103

    static func directory(home: URL) -> URL {
        home.appendingPathComponent("Library/Group Containers/\(groupIdentifier)", isDirectory: true)
    }
    static func socket(in dir: URL) -> URL { dir.appendingPathComponent("agent.sock") }
    static func lock(in dir: URL) -> URL { dir.appendingPathComponent("agent.lock") }
    static func enabledFile(in dir: URL) -> URL { dir.appendingPathComponent("enabled.json") }
    static func headlessRequest(in dir: URL) -> URL { dir.appendingPathComponent("headless-request") }
    /// Written by the tool when a full-app command finds no app (the app starts normally, not headless).
    static func appRequest(in dir: URL) -> URL { dir.appendingPathComponent("app-request") }

    /// nil when the path fits `sockaddr_un`; otherwise a human error.
    static func socketPathProblem(_ url: URL) -> String? {
        let n = url.path.utf8.count
        return n <= maxSocketPathBytes ? nil
            : "socket path is \(n) bytes (limit \(maxSocketPathBytes)): \(url.path)"
    }

    /// How fresh a `headless-request` file must be to count.
    static let headlessRequestFreshness: TimeInterval = 15
}

/// `enabled.json` — written by the app, read by the CLI (which cannot see app preferences).
struct CLIEnabledState: Codable, Equatable {
    var enabled: Bool
    var updatedAt: Double
    var appVersion: String?
    /// Set when a PERSON turned access off in Settings: a Terminal turn-on is then refused.
    var userDisabledAt: Double? = nil
}

/// Static info both sides report.
struct CLIBuildInfo: Equatable, Codable {
    var version: String
    var build: String
    static func from(_ info: [String: Any]?) -> CLIBuildInfo {
        CLIBuildInfo(version: info?["CFBundleShortVersionString"] as? String ?? "0",
                     build: info?["CFBundleVersion"] as? String ?? "0")
    }
    var json: CLIJSONValue { .object(["version": .string(version), "build": .string(build)]) }
}
