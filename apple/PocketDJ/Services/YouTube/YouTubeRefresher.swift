import Foundation

/// Keeps stored YouTube titles and thumbnails inside YouTube's 30-day limit (docs/design/youtube-source.md,
/// privacy policy §6.1): entries older than `YouTubeSongsStore.refreshAfterMs` are re-read through oEmbed (no API
/// quota). A video that's gone or private loses its title and thumbnail; the id stays so playlists keep their slot.
enum YouTubeRefresher {
    static let unavailableTitle = "Unavailable YouTube video"

    enum Outcome: Equatable { case fresh(title: String, channel: String, thumb: String?), gone, unknown }

    /// oEmbed reply → outcome. 401/403/404 = private or removed; anything else that isn't a 200 is retried later.
    nonisolated static func outcome(status: Int, data: Data) -> Outcome {
        if [401, 403, 404].contains(status) { return .gone }
        struct R: Decodable { var title: String; var author_name: String?; var thumbnail_url: String? }
        guard status == 200, let r = try? JSONDecoder().decode(R.self, from: data) else { return .unknown }
        return .fresh(title: r.title, channel: r.author_name ?? "", thumb: r.thumbnail_url)
    }

    nonisolated static func oembedURL(_ videoId: String) -> URL {
        var c = URLComponents(string: "https://www.youtube.com/oembed")!
        c.queryItems = [.init(name: "url", value: "https://www.youtube.com/watch?v=\(videoId)"), .init(name: "format", value: "json")]
        return c.url!
    }

    /// Refreshes up to `limit` stale entries; returns how many were updated.
    @MainActor @discardableResult
    static func run(store: YouTubeSongsStore, limit: Int = 200, nowMs: Double = Date().timeIntervalSince1970 * 1000,
                    fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }) async -> Int {
        var n = 0
        for e in store.staleEntries(nowMs: nowMs).prefix(limit) {
            var r = URLRequest(url: oembedURL(e.videoId)); r.timeoutInterval = 10
            guard let (data, resp) = try? await fetch(r) else { continue }
            switch outcome(status: (resp as? HTTPURLResponse)?.statusCode ?? 0, data: data) {
            case let .fresh(title, channel, thumb):
                store.refreshed(videoId: e.videoId, title: title, artist: YouTubeSearch.artistFromChannel(channel),
                                thumb: thumb, nowMs: nowMs); n += 1
            case .gone:
                store.refreshed(videoId: e.videoId, title: unavailableTitle, artist: YouTubeSongsStore.sourceName,
                                thumb: nil, clearThumb: true, nowMs: nowMs); n += 1
            case .unknown: continue
            }
        }
        return n
    }
}
