import Foundation

/// YouTube search for the app (docs/design/youtube-source.md): our `youtube-search` Lambda first (the key and the
/// shared cache live there); when it's unavailable, over quota or not configured, `.webFallback` tells the UI to
/// show YouTube's own search page. Pasted links always work through the keyless oEmbed endpoint.
enum YouTubeSearch {
    struct Video: Codable, Equatable, Identifiable, Sendable {
        var videoId: String
        var title: String
        var artist: String
        var channel: String
        var thumb: String
        var durationS: Int?
        var id: String { videoId }

        func entry(nowMs: Double) -> YouTubeSongsStore.SongEntry {
            .init(videoId: videoId, title: title, artist: artist, channel: channel, thumb: thumb,
                  durationMs: durationS.map { $0 * 1000 }, addedAtMs: nowMs, refreshedAtMs: nowMs)
        }
    }

    enum Outcome: Equatable, Sendable {
        case results([Video])
        case webFallback
    }

    /// A stable per-install id for the server's per-device daily limit (not an identity).
    static var deviceId: String {
        let key = "youtubeSearchDeviceId"
        if let v = UserDefaults.standard.string(forKey: key) { return v }
        let v = UUID().uuidString.lowercased()
        UserDefaults.standard.set(v, forKey: key)
        return v
    }

    static func request(base: URL, path: String, query: [URLQueryItem]) -> URLRequest {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = query
        var r = URLRequest(url: c.url!)
        r.timeoutInterval = 15
        r.setValue(deviceId, forHTTPHeaderField: "X-PocketDJ-Device")
        return r
    }

    /// Pure: server reply → outcome. 200 with results → results; anything else → the web fallback.
    static func decode(status: Int, data: Data) -> Outcome {
        struct Reply: Decodable { var results: [Video] }
        guard status == 200, let r = try? JSONDecoder().decode(Reply.self, from: data) else { return .webFallback }
        return .results(r.results.filter { YouTubeSongsStore.isVideoId($0.videoId) })
    }

    /// `songsFirst` (YouTube Music subscribers): the server lists "Artist - Topic" tracks, then official channels, first.
    static func search(_ q: String, songsFirst: Bool = false, session: URLSession = .shared) async -> Outcome {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return .results([]) }
        guard let base = Config.youtubeSearchBase else { return .webFallback }
        var items = [URLQueryItem(name: "q", value: q)]
        if songsFirst { items.append(URLQueryItem(name: "songs", value: "1")) }
        let req = request(base: base, path: "search", query: items)
        guard let (data, resp) = try? await session.data(for: req) else { return .webFallback }
        return decode(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, data: data)
    }

    /// YouTube's ordinary results page, for the web fallback.
    static func webSearchURL(_ q: String) -> URL {
        var c = URLComponents(string: "https://m.youtube.com/results")!
        c.queryItems = [URLQueryItem(name: "search_query", value: q)]
        return c.url!
    }

    // MARK: - Links (AIC YouTubeLink)

    static let hosts: Set<String> = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
                                     "youtu.be", "www.youtu.be", "youtube-nocookie.com", "www.youtube-nocookie.com"]

    /// `watch?v=`, `youtu.be/`, `shorts/`, `live/`, `embed/` links → video id. Pure.
    static func videoId(fromLink text: String) -> String? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("://") { t = "https://" + t }
        guard let c = URLComponents(string: t), c.scheme == "https" || c.scheme == "http",
              let host = c.host?.lowercased(), hosts.contains(host) else { return nil }
        let q = Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let parts = c.path.split(separator: "/").map(String.init)
        var id: String?
        if host.hasSuffix("youtu.be") { id = parts.first }
        else if parts.first == "watch" { id = q["v"] }
        else if let head = parts.first, ["shorts", "live", "embed", "v"].contains(head), parts.count >= 2 { id = parts[1] }
        guard let id, YouTubeSongsStore.isVideoId(id) else { return nil }
        return id
    }

    struct OEmbed: Decodable { var title: String; var author_name: String?; var thumbnail_url: String? }

    static func oEmbedURL(_ videoId: String) -> URL {
        var c = URLComponents(string: "https://www.youtube.com/oembed")!
        c.queryItems = [URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(videoId)"),
                        URLQueryItem(name: "format", value: "json")]
        return c.url!
    }

    /// Title, channel and thumbnail for one video without quota (used for pasted links and the 30-day refresh).
    static func lookup(_ videoId: String, session: URLSession = .shared) async -> Video? {
        guard let (data, resp) = try? await session.data(from: oEmbedURL(videoId)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONDecoder().decode(OEmbed.self, from: data) else { return nil }
        let channel = o.author_name ?? ""
        return Video(videoId: videoId, title: o.title, artist: artistFromChannel(channel), channel: channel,
                     thumb: o.thumbnail_url ?? "https://i.ytimg.com/vi/\(videoId)/mqdefault.jpg", durationS: nil)
    }

    static func artistFromChannel(_ c: String) -> String {
        c.replacingOccurrences(of: #"\s*-\s*Topic$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
    }
}
