import Foundation
import Observation

/// YouTube videos the person has added (from search, a pasted link, "Find on YouTube" or a YouTube
/// playlist import), made into first-class catalog songs so every collection, History, ♥ and the
/// recs treat them like any other song (docs/design/youtube-source.md). Same provisional-source
/// pattern as `ImportedSongsStore`: appended after every real source, persisted to Application
/// Support `pocketdj-youtube-songs.json`, synced by CloudSyncService under its own doc key
/// ("youtube-songs").
///
/// Ids: song `yt_<videoId>`, album `ytalb_<videoId>`. Each video gets its own one-track album so
/// its thumbnail is the artwork everywhere (artwork resolves per album).
/// YouTube's API terms allow keeping video ids indefinitely but titles and thumbnails only 30 days:
/// `staleEntries(nowMs:)` lists what the app must refresh through oEmbed.
@MainActor
@Observable
final class YouTubeSongsStore {

    nonisolated static let sourceName = "YouTube"
    nonisolated static let songPrefix = "yt_"
    nonisolated static let albumPrefix = "ytalb_"
    nonisolated static let refreshAfterMs: Double = 30 * 24 * 3600 * 1000

    struct SongEntry: Codable, Equatable, Identifiable {
        var videoId: String
        var title: String
        var artist: String
        var channel: String?
        var thumb: String?
        var durationMs: Int?
        var addedAtMs: Double
        var refreshedAtMs: Double
        var songId: String { YouTubeSongsStore.songId(videoId) }
        var id: String { songId }
    }

    private struct Document: Codable {
        var schemaVersion: Int = 1
        var songs: [SongEntry] = []
    }

    private(set) var songs: [SongEntry] = []
    @ObservationIgnored private let fileURL: URL
    var syncFileURL: URL { fileURL }
    /// Fired with each batch of NEW entries (local add or cloud pull); wired to `AppModel.injectImported`.
    @ObservationIgnored var onAdded: ((_ songs: [IndexSong], _ albums: [IndexAlbum]) -> Void)?

    init(fileURL: URL = YouTubeSongsStore.defaultURL()) {
        self.fileURL = fileURL
        songs = Self.decode(fileURL).songs
    }

    nonisolated static func defaultURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-youtube-songs.json")
    }

    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-youtube-songs.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    // MARK: - Ids

    nonisolated static func songId(_ videoId: String) -> String { songPrefix + videoId }
    nonisolated static func isYouTube(_ songId: String) -> Bool { songId.hasPrefix(songPrefix) }
    nonisolated static func videoId(fromSongId id: String) -> String? {
        guard id.hasPrefix(songPrefix) else { return nil }
        let v = String(id.dropFirst(songPrefix.count))
        return isVideoId(v) ? v : nil
    }
    /// YouTube video ids are 11 characters of [A-Za-z0-9_-].
    nonisolated static func isVideoId(_ s: String) -> Bool {
        s.count == 11 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    // MARK: - Mutations

    /// Adds entries not already present; returns the song ids of every valid entry passed (new or existing),
    /// so a caller can add them to a collection in one step.
    @discardableResult
    func add(_ entries: [SongEntry]) -> [String] {
        let known = Set(songs.map(\.videoId))
        var seen = Set<String>()
        let fresh = entries.filter { isNew($0, known: known, seen: &seen) }
        if !fresh.isEmpty {
            songs.append(contentsOf: fresh)
            save()
            onAdded?(fresh.map(Self.indexSong), fresh.map(Self.indexAlbum))
        }
        return entries.filter { Self.isVideoId($0.videoId) }.map(\.songId)
    }

    private func isNew(_ e: SongEntry, known: Set<String>, seen: inout Set<String>) -> Bool {
        guard Self.isVideoId(e.videoId), !known.contains(e.videoId) else { return false }
        return seen.insert(e.videoId).inserted
    }

    /// Replace title / artist / thumb after an oEmbed refresh (keeps addedAtMs).
    func refreshed(videoId: String, title: String, artist: String, thumb: String?, clearThumb: Bool = false, nowMs: Double) {
        guard let i = songs.firstIndex(where: { $0.videoId == videoId }) else { return }
        songs[i].title = title
        songs[i].artist = artist
        if let thumb { songs[i].thumb = thumb } else if clearThumb { songs[i].thumb = nil }
        songs[i].refreshedAtMs = nowMs
        save()
    }

    func remove(songIds ids: [String]) {
        let gone = Set(ids.compactMap(Self.videoId(fromSongId:)))
        guard !gone.isEmpty else { return }
        songs.removeAll { gone.contains($0.videoId) }
        save()
    }

    func clear() {
        songs = []
        try? FileManager.default.removeItem(at: fileURL)
    }

    func reloadFromDisk() {
        let before = Set(songs.map(\.videoId))
        songs = Self.decode(fileURL).songs
        let fresh = songs.filter { !before.contains($0.videoId) }
        if !fresh.isEmpty { onAdded?(fresh.map(Self.indexSong), fresh.map(Self.indexAlbum)) }
    }

    func staleEntries(nowMs: Double) -> [SongEntry] {
        songs.filter { nowMs - $0.refreshedAtMs > Self.refreshAfterMs }
    }

    // MARK: - Catalog synthesis (pure)

    nonisolated static func indexSong(_ e: SongEntry) -> IndexSong {
        var obj: [String: Any] = ["id": e.songId, "name": e.title, "artist": e.artist,
                                  "albumId": albumPrefix + e.videoId,
                                  "youtubeUrl": "https://www.youtube.com/watch?v=\(e.videoId)"]
        if let v = e.durationMs { obj["length"] = v }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(IndexSong.self, from: data)
    }

    nonisolated static func indexAlbum(_ e: SongEntry) -> IndexAlbum {
        var obj: [String: Any] = ["id": albumPrefix + e.videoId, "name": e.title, "artist": e.artist,
                                  "trackList": [e.songId]]
        obj["coverArt"] = e.thumb ?? "https://i.ytimg.com/vi/\(e.videoId)/mqdefault.jpg"
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(IndexAlbum.self, from: data)
    }

    nonisolated static func syntheticIndex(songs: [SongEntry]) -> IndexJSON {
        IndexJSON(manifest: Manifest(source: "youtube-songs", generatedAt: nil, sourceName: sourceName, counts: nil),
                  albums: songs.map(indexAlbum), songs: songs.map(indexSong), playlists: nil)
    }

    // MARK: - Persistence

    private nonisolated static func decode(_ url: URL) -> Document {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(Document.self, from: data) else { return Document() }
        return doc
    }

    private func save() {
        if let data = try? JSONEncoder().encode(Document(songs: songs)) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
