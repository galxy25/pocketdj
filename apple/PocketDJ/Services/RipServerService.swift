import Foundation

/// `/health` response from the iMac rip server (mirrors the PWA's serverInfo).
struct RipHealth: Decodable {
    let version: Int?
    let hls: Bool?
    let cached: Int?
    let catalog: Catalog?
    struct Catalog: Decodable { let songs: Int?; let albums: Int? }
}

/// `GET /status` — the server's own verdict on whether it is healthy or needs a repair
/// (older servers 404 this; callers treat that as "no status available").
struct RipServerVerdict: Decodable, Equatable {
    struct Repair: Decodable, Equatable, Hashable { let action: String; let label: String }
    struct Check: Decodable, Equatable, Identifiable {
        let id: String
        let status: String          // "ok" | "warn" | "action"
        let label: String
        let detail: String?
        let repair: Repair?
    }
    let ok: Bool
    let level: String               // "ok" | "warn" | "action"
    let summary: String
    let checks: [Check]
    let repairs: [Repair]
}

/// Talks to the rip server over Tailscale (same API the PWA uses).
enum RipServerService {
    /// Minimum server version that supports live HLS (PWA's EXPECTED_RIP_VERSION).
    static let expectedVersion = 2

    /// `profileId` is the signed-in `ProfileStore.id` (defaulted empty for callers that have
    /// none yet); it + the device id ride as the forward-compatible per-user identity headers.
    static func health(urlString: String, token: String, profileId: String = "") async -> Result<RipHealth, Error> {
        let trimmed = urlString.trimmingCharacters(in: .whitespaces)
        guard let base = URL(string: trimmed), base.scheme != nil else {
            return .failure(URLError(.badURL))
        }
        var request = URLRequest(url: base.appendingPathComponent("health"))
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        PDJIdentityHeaders.apply(to: &request, profileId: profileId)
        request.timeoutInterval = 12
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failure(URLError(.badServerResponse))
            }
            return .success(try JSONDecoder().decode(RipHealth.self, from: data))
        } catch {
            return .failure(error)
        }
    }

    private static func request(_ path: String, method: String, urlString: String, token: String,
                                profileId: String, body: [String: String]? = nil) -> URLRequest? {
        let trimmed = urlString.trimmingCharacters(in: .whitespaces)
        guard let base = URL(string: trimmed), base.scheme != nil else { return nil }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        PDJIdentityHeaders.apply(to: &request, profileId: profileId)
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        request.timeoutInterval = 60   // reconcile lists the whole bucket; give it room
        return request
    }

    /// `GET /status` — nil-success is never returned: a 404 (older server) is a failure the UI hides.
    static func status(urlString: String, token: String, profileId: String = "") async -> Result<RipServerVerdict, Error> {
        guard let req = request("status", method: "GET", urlString: urlString, token: token, profileId: profileId) else {
            return .failure(URLError(.badURL))
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failure(URLError(.badServerResponse))
            }
            return .success(try JSONDecoder().decode(RipServerVerdict.self, from: data))
        } catch { return .failure(error) }
    }

    /// `POST /repair {action}` — the safe self-heal actions `/status` offers
    /// (`reload-manifest`, `reconcile-manifest`). Success = the server accepted and ran it.
    static func repair(action: String, urlString: String, token: String, profileId: String = "") async -> Bool {
        guard let req = request("repair", method: "POST", urlString: urlString, token: token,
                                profileId: profileId, body: ["action": action]) else { return false }
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }
}

// MARK: - Headless rip client (the CLI agent's path; the full app uses `RipsStore`)

extension RipServerService {
    /// `POST /rip` for one song. The same body `RipsStore.requestRip` sends, minus the UI state.
    /// Decoding reuses `RipsStore.Job`, so both paths read the server's job view identically.
    static func queueRip(songId: String, title: String, artist: String, appleMusicId: String?,
                         urlString: String, token: String) async -> Result<RipsStore.Job, Error> {
        var body: [String: String] = ["songId": songId, "title": title, "artist": artist]
        if let appleMusicId, !appleMusicId.isEmpty { body["appleMusicId"] = appleMusicId }
        return await decodeJob("rip", method: "POST", body: body, urlString: urlString, token: token)
    }

    /// `GET /jobs/<id>` — the job view (never its presigned `url`; the caller drops it).
    static func job(id: String, urlString: String, token: String) async -> Result<RipsStore.Job, Error> {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return await decodeJob("jobs/\(escaped)", method: "GET", body: nil, urlString: urlString, token: token)
    }

    private static func decodeJob(_ path: String, method: String, body: [String: String]?,
                                  urlString: String, token: String) async -> Result<RipsStore.Job, Error> {
        guard let req = request(path, method: method, urlString: urlString, token: token, profileId: "", body: body) else {
            return .failure(URLError(.badURL))
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failure(URLError(.badServerResponse))
            }
            return .success(try JSONDecoder().decode(RipsStore.Job.self, from: data))
        } catch { return .failure(error) }
    }
}
