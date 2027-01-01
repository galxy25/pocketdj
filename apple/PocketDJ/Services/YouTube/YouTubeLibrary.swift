import Foundation

/// The signed-in person's YouTube library (docs/design/youtube-source.md, phase 6 / 6b.1): every playlist they own,
/// including the ones made in the YouTube Music app, plus Liked Music ("LM"; plain liked videos "LL" when LM isn't
/// there). Each becomes a PocketDJ playlist of `yt_` songs, so the usual collection features work on it. Re-importing
/// updates the same PocketDJ playlist (appends what's new; never deletes what the person added here). Costs 1 quota
/// unit per 50 items.
enum YouTubeLibrary {
    struct RemotePlaylist: Equatable, Sendable { var id: String; var title: String }

    struct Item: Equatable, Sendable {
        var videoId: String; var title: String; var channel: String; var thumb: String
        func entry(nowMs: Double) -> YouTubeSongsStore.SongEntry {
            .init(videoId: videoId, title: title, artist: YouTubeSearch.artistFromChannel(channel), channel: channel,
                  thumb: thumb, durationMs: nil, addedAtMs: nowMs, refreshedAtMs: nowMs)
        }
    }

    static let likedMusicTitle = "Liked Music (YouTube)"

    // MARK: - Pure decoding (tested)

    private struct Page<T: Decodable>: Decodable { var items: [T]?; var nextPageToken: String? }
    private struct PL: Decodable { struct S: Decodable { var title: String }; var id: String; var snippet: S }
    private struct PI: Decodable {
        struct S: Decodable {
            struct Th: Decodable { var url: String }
            var title: String; var videoOwnerChannelTitle: String?; var thumbnails: [String: Th]?
        }
        struct C: Decodable { var videoId: String }
        var snippet: S; var contentDetails: C
    }

    static func decodePlaylists(_ d: Data) -> (items: [RemotePlaylist], next: String?)? {
        guard let p = try? JSONDecoder().decode(Page<PL>.self, from: d) else { return nil }
        return ((p.items ?? []).map { .init(id: $0.id, title: $0.snippet.title) }, p.nextPageToken)
    }

    /// Deleted and private videos (no owner channel) are skipped.
    static func decodeItems(_ d: Data) -> (items: [Item], next: String?)? {
        guard let p = try? JSONDecoder().decode(Page<PI>.self, from: d) else { return nil }
        let items: [Item] = (p.items ?? []).compactMap { i in
            guard let ch = i.snippet.videoOwnerChannelTitle, YouTubeSongsStore.isVideoId(i.contentDetails.videoId) else { return nil }
            let th = i.snippet.thumbnails
            let thumb = th?["medium"]?.url ?? th?["default"]?.url ?? "https://i.ytimg.com/vi/\(i.contentDetails.videoId)/mqdefault.jpg"
            return Item(videoId: i.contentDetails.videoId, title: i.snippet.title, channel: ch, thumb: thumb)
        }
        return (items, p.nextPageToken)
    }

    // MARK: - Network

    enum LibraryError: Error { case http(Int), decode }

    static func get(_ path: String, _ query: [String: String], token: String,
                    fetch: (URLRequest) async throws -> (Data, URLResponse)) async throws -> Data {
        var c = URLComponents(string: "https://www.googleapis.com/youtube/v3/" + path)!
        c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var r = URLRequest(url: c.url!)
        r.timeoutInterval = 20
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await fetch(r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw LibraryError.http(status) }
        return data
    }

    static func playlists(token: String, fetch: (URLRequest) async throws -> (Data, URLResponse)) async throws -> [RemotePlaylist] {
        var out: [RemotePlaylist] = [], page: String?
        repeat {
            var q = ["part": "snippet", "mine": "true", "maxResults": "50"]
            if let page { q["pageToken"] = page }
            guard let r = decodePlaylists(try await get("playlists", q, token: token, fetch: fetch)) else { throw LibraryError.decode }
            out += r.items; page = r.next
        } while page != nil && out.count < 1000
        return out
    }

    static func items(playlistId: String, token: String,
                      fetch: (URLRequest) async throws -> (Data, URLResponse)) async throws -> [Item] {
        var out: [Item] = [], page: String?
        repeat {
            var q = ["part": "snippet,contentDetails", "playlistId": playlistId, "maxResults": "50"]
            if let page { q["pageToken"] = page }
            guard let r = decodeItems(try await get("playlistItems", q, token: token, fetch: fetch)) else { throw LibraryError.decode }
            out += r.items; page = r.next
        } while page != nil && out.count < 5000
        return out
    }

    // MARK: - Write-back (two-way sync)

    /// What to push to a linked YouTube playlist: the playlist's YouTube songs here that YouTube doesn't have and that
    /// weren't there at the last sync (a song removed on YouTube stays removed; only songs added here go up).
    static func toPush(local: [String], remote: Set<String>, synced: Set<String>) -> [String] {
        var seen = Set<String>()
        return local.compactMap { YouTubeSongsStore.videoId(fromSongId: $0) }
            .filter { !remote.contains($0) && !synced.contains($0) && seen.insert($0).inserted }
    }

    /// playlistItems.insert (50 quota units) or, for Liked Music, videos.rate like (50 units).
    static func push(videoId: String, to playlistId: String, token: String,
                     fetch: (URLRequest) async throws -> (Data, URLResponse)) async throws {
        var r: URLRequest
        if playlistId == "LM" || playlistId == "LL" {
            var c = URLComponents(string: "https://www.googleapis.com/youtube/v3/videos/rate")!
            c.queryItems = [.init(name: "id", value: videoId), .init(name: "rating", value: "like")]
            r = URLRequest(url: c.url!)
        } else {
            r = URLRequest(url: URL(string: "https://www.googleapis.com/youtube/v3/playlistItems?part=snippet")!)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: ["snippet": [
                "playlistId": playlistId, "resourceId": ["kind": "youtube#video", "videoId": videoId]]])
        }
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await fetch(r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw LibraryError.http(status) }
    }

    /// Most writes per sync (50 units each; the default daily quota is 10,000 and search needs most of it).
    static let maxPushesPerSync = 40

    // MARK: - Import

    struct Summary: Equatable { var playlists = 0; var songs = 0; var pushed = 0; var pushLeft = 0 }

    /// The video ids each linked YouTube playlist had after the last sync (ids only; YouTube's terms allow those).
    static var syncedURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("youtube-playlist-synced.json")
    }

    /// Which PocketDJ playlist each YouTube playlist imported into (re-imports update it in place).
    static var linksURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("youtube-playlist-links.json")
    }

    @MainActor
    static func importAll(auth: GoogleAuth, songs: YouTubeSongsStore, collections: CollectionsStore,
                          linksURL: URL? = YouTubeLibrary.linksURL, syncedURL: URL? = YouTubeLibrary.syncedURL,
                          fetch: @escaping (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) },
                          progress: (String) -> Void = { _ in }) async throws -> Summary {
        let token = try await auth.accessToken()
        var links: [String: String] = linksURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        var synced: [String: [String]] = syncedURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
        var summary = Summary()
        var pushBudget = maxPushesPerSync, quotaHit = false
        var sources: [RemotePlaylist] = []
        progress("Liked Music")
        // Liked Music first (YouTube Music's likes), plain liked videos when the account has no LM list.
        var liked: [Item]? = try? await items(playlistId: "LM", token: token, fetch: fetch)
        if liked?.isEmpty ?? true { liked = try? await items(playlistId: "LL", token: token, fetch: fetch) }
        sources = try await playlists(token: token, fetch: fetch)

        func land(_ key: String, _ title: String, _ list: [Item]) {
            let linked = links[key].flatMap { collections.playlist($0) } != nil
            guard !list.isEmpty || linked else { return }
            let now = Date().timeIntervalSince1970 * 1000
            let ids = list.isEmpty ? [] : songs.add(list.map { $0.entry(nowMs: now) })
            if linked, let local = links[key] {
                if !ids.isEmpty { collections.addSongs(ids, to: AddTarget(kind: .playlist, id: local, sequenceId: nil)) }
            } else {
                links[key] = collections.createPlaylist(title, songIds: ids).id
            }
            summary.playlists += 1
            summary.songs += ids.count
        }

        /// Songs added here since the last sync go up to YouTube.
        func writeBack(_ key: String, remoteId: String, _ list: [Item]) async {
            guard let local = links[key], collections.playlist(local) != nil else { return }
            let remote = Set(list.map(\.videoId))
            var done = remote
            let pending = toPush(local: collections.songIds(forPlaylist: local), remote: remote,
                                 synced: Set(synced[key] ?? []))
            for v in pending {
                guard pushBudget > 0, !quotaHit else { summary.pushLeft += 1; continue }
                do {
                    try await push(videoId: v, to: remoteId, token: token, fetch: fetch)
                    done.insert(v); pushBudget -= 1; summary.pushed += 1
                } catch LibraryError.http(403) { quotaHit = true; summary.pushLeft += 1 }
                catch { summary.pushLeft += 1 }
            }
            synced[key] = done.sorted()
        }

        if let liked {
            land("LM", likedMusicTitle, liked)
            await writeBack("LM", remoteId: "LM", liked)
        }
        for p in sources {
            progress(p.title)
            let list = try await items(playlistId: p.id, token: token, fetch: fetch)
            land(p.id, p.title, list)
            await writeBack(p.id, remoteId: p.id, list)
        }
        if let linksURL, let d = try? JSONEncoder().encode(links) {
            try? FileManager.default.createDirectory(at: linksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: linksURL, options: .atomic)
        }
        if let syncedURL, let d = try? JSONEncoder().encode(synced) {
            try? FileManager.default.createDirectory(at: syncedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: syncedURL, options: .atomic)
        }
        return summary
    }
}
