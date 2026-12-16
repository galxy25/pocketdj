import Foundation
import CryptoKit

/// Result of one diag-bucket GET (the remote-debug request inbox).
enum DiagGetResult: Equatable, Sendable {
    /// 200 — the body and its ETag (sent back as If-None-Match on the next poll).
    case ok(Data, etag: String?)
    /// 304 — unchanged since the ETag we sent.
    case notModified
    /// 403/404 — no inbox. Without s3:ListBucket, S3 answers a MISSING key with 403, so the
    /// two are indistinguishable by design (see docs/design/remote-diag-requests.md).
    case missing(Int)
    case failed(String)
}

/// The two object operations the remote-debug channel needs. A protocol so the request
/// processor and the incident uploader are tested against an in-memory fake (no network).
protocol DiagObjectStore: Sendable {
    func get(key: String, etag: String?) async -> DiagGetResult
    func put(key: String, body: Data) async -> DiagLog.UploadOutcome
}

/// SigV4 over plain CryptoKit + URLSession (no SDK), shared by the log uploader (PUT on
/// `diag/*`) and the request poller (GET on `diag-req/*`). Same diag-writer identity for both;
/// the IAM user is scoped PutObject `diag/*` + GetObject `diag-req/*` — it can READ requests but
/// never WRITE one, so only an admin credential can address a device.
struct DiagS3Client: DiagObjectStore {
    let credentials: DiagCredentialStore.Credentials
    /// Resolved per request (the endpoint config can re-point the bucket without a release).
    let host: @Sendable () async -> String
    static let region = "us-west-2"

    func put(key: String, body: Data) async -> DiagLog.UploadOutcome {
        let request = await signed(method: "PUT", key: key, body: body, extraHeaders: [:])
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code) ? .ok : .http(code)
        } catch {
            let ns = error as NSError
            return .transport("\(ns.domain) \(ns.code)")
        }
    }

    func get(key: String, etag: String?) async -> DiagGetResult {
        var request = await signed(method: "GET", key: key, body: Data(), extraHeaders: [:])
        // Unsigned header (SigV4 only covers SignedHeaders) — S3 honours it for a 304.
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 0
            switch code {
            case 200..<300: return .ok(data, etag: http?.value(forHTTPHeaderField: "ETag"))
            case 304: return .notModified
            case 403, 404: return .missing(code)
            default: return .failed("HTTP \(code)")
            }
        } catch {
            let ns = error as NSError
            return .failed("\(ns.domain) \(ns.code)")
        }
    }

    private func signed(method: String, key: String, body: Data,
                        extraHeaders: [String: String]) async -> URLRequest {
        let bucketHost = await host()
        let (amzDate, auth, payloadHash) = Self.sign(method: method, host: bucketHost, key: key,
                                                     body: body, credentials: credentials, now: Date())
        var request = URLRequest(url: URL(string: "https://\(bucketHost)/\(key)")!)
        request.httpMethod = method
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        if method == "PUT" {
            request.httpBody = body
            if key.hasSuffix(".json") { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        }
        return request
    }

    /// Pure SigV4 (host;x-amz-content-sha256;x-amz-date). Key segments are
    /// [A-Za-z0-9/._-] by construction — safe unencoded in the canonical URI.
    static func sign(method: String, host: String, key: String, body: Data,
                     credentials: DiagCredentialStore.Credentials, now: Date)
        -> (amzDate: String, authorization: String, payloadHash: String) {
        let amzFmt = DateFormatter()
        amzFmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        amzFmt.timeZone = TimeZone(identifier: "UTC")
        amzFmt.locale = Locale(identifier: "en_US_POSIX")
        let amzDate = amzFmt.string(from: now)
        let shortDate = String(amzDate.prefix(8))
        let payloadHash = hex(SHA256.hash(data: body))
        let canonicalHeaders = "host:\(host)\nx-amz-content-sha256:\(payloadHash)\nx-amz-date:\(amzDate)\n"
        let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        let canonicalRequest = "\(method)\n/\(key)\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"
        let scope = "\(shortDate)/\(region)/s3/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n" +
            hex(SHA256.hash(data: Data(canonicalRequest.utf8)))
        func hmac(_ key: Data, _ msg: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
        }
        let kDate = hmac(Data(("AWS4" + credentials.secret).utf8), shortDate)
        let kSigning = hmac(hmac(hmac(kDate, region), "s3"), "aws4_request")
        let signature = hmac(kSigning, stringToSign).map { String(format: "%02x", $0) }.joined()
        let auth = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), " +
            "SignedHeaders=\(signedHeaders), Signature=\(signature)"
        return (amzDate, auth, payloadHash)
    }

    private static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 {
        d.map { String(format: "%02x", $0) }.joined()
    }
}
