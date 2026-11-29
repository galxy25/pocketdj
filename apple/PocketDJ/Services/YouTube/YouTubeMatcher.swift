import Foundation

/// Catalog song → YouTube video (docs/design/youtube-source.md, phase 5). Lets ANY catalog row play on YouTube when
/// nothing else can (no Apple Music subscription, no rip): the row's own `youtubeUrl` first, then this device's
/// remembered answers, then our server's `/match` (which shares its answers across every user). Only video ids are
/// stored, which YouTube's terms allow; a miss is remembered for a week so a song with no upload isn't asked again.
@MainActor
final class YouTubeMatcher {
    struct Answer: Codable, Equatable { var videoId: String?; var atMs: Double }

    static let missRetryMs: Double = 7 * 24 * 3600 * 1000

    private var answers: [String: Answer]
    private let fileURL: URL?
    private let fetch: (URLRequest) async -> (Int, Data)?
    private let now: () -> Double
    private let base: () -> URL?

    init(fileURL: URL? = YouTubeMatcher.defaultURL,
         base: @escaping () -> URL? = { Config.youtubeSearchBase },
         fetch: @escaping (URLRequest) async -> (Int, Data)? = YouTubeMatcher.urlSessionFetch,
         now: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.fileURL = fileURL
        self.fetch = fetch
        self.now = now
        self.base = base
        if let fileURL, let d = try? Data(contentsOf: fileURL),
           let a = try? JSONDecoder().decode([String: Answer].self, from: d) {
            answers = a
        } else {
            answers = [:]
        }
    }

    nonisolated static var defaultURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("youtube-matches.json")
    }

    nonisolated static func urlSessionFetch(_ r: URLRequest) async -> (Int, Data)? {
        guard let (d, resp) = try? await URLSession.shared.data(for: r) else { return nil }
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
    }

    /// The remembered answer, without asking anyone (nil = not known yet or a miss).
    func cachedVideoId(for songId: String) -> String? { answers[songId]?.videoId }

    func videoId(for song: IndexSong) async -> String? {
        if let link = song.youtubeUrl, let v = YouTubeSearch.videoId(fromLink: link) { return v }
        if let a = answers[song.id], a.videoId != nil || now() - a.atMs < Self.missRetryMs { return a.videoId }
        guard let base = base() else { return nil }
        var q = [URLQueryItem(name: "songId", value: String(song.id.prefix(128))),
                 URLQueryItem(name: "artist", value: song.artist),
                 URLQueryItem(name: "title", value: song.name)]
        if let ms = song.length, ms > 0 { q.append(URLQueryItem(name: "durationS", value: String(ms / 1000))) }
        var req = YouTubeSearch.request(base: base, path: "match", query: q)
        req.timeoutInterval = 8
        guard let (status, data) = await fetch(req), status == 200 else { return nil } // busy: ask again next time
        let vid = Self.decode(data)
        remember(song.id, vid)
        return vid
    }

    /// Pure: `{video: {videoId…}|null}` → the id.
    nonisolated static func decode(_ data: Data) -> String? {
        struct V: Decodable { var videoId: String }
        struct R: Decodable { var video: V? }
        guard let v = (try? JSONDecoder().decode(R.self, from: data))?.video?.videoId,
              YouTubeSongsStore.isVideoId(v) else { return nil }
        return v
    }

    func remember(_ songId: String, _ videoId: String?) {
        answers[songId] = Answer(videoId: videoId, atMs: now())
        guard let fileURL, let d = try? JSONEncoder().encode(answers) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: fileURL, options: .atomic)
    }

    func clear() {
        answers = [:]
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }
}
