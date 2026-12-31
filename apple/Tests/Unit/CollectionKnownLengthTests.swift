import XCTest
@testable import PocketDJ

/// Playlist totals must count a vinyl song by its side segment (its `length` is nil on a record),
/// while a song with neither a length nor a usable segment still counts as 0 ms.
@MainActor
final class CollectionKnownLengthTests: XCTestCase {

    private func song(_ id: String, albumId: String?, length: Int?) throws -> IndexSong {
        var obj: [String: Any] = ["id": id, "name": id, "artist": "A"]
        if let albumId { obj["albumId"] = albumId }
        if let length { obj["length"] = length }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(IndexSong.self, from: data)
    }

    /// A vinyl album: `segments` are (startMs, endMs) per track position; nil ends/starts allowed.
    private func album(_ id: String, tracks: [String], segments: [(Int?, Int?)]?) throws -> IndexAlbum {
        var obj: [String: Any] = ["id": id, "artist": "A", "name": id, "trackList": tracks]
        if let segments {
            obj["audioTracks"] = segments.map { seg -> [String: Any] in
                var d: [String: Any] = [:]
                if let s = seg.0 { d["startMs"] = s }
                if let e = seg.1 { d["endMs"] = e }
                return d
            }
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(IndexAlbum.self, from: data)
    }

    private func catalog(songs: [IndexSong], albums: [IndexAlbum]) -> CollectionCatalog {
        CollectionCatalog(songsById: Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                          albumsById: Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                          pocketsById: [:])
    }

    private func seq(_ ids: [String]) -> PlaylistNode {
        PlaylistNode(nodeId: "seq", kind: .sequence, name: "A",
                     children: ids.map { PlaylistNode(nodeId: "n_\($0)", kind: .song, songId: $0) })
    }

    private func playlist(_ ids: [String]) -> Playlist {
        Playlist(id: "p", name: "P", sequences: [seq(ids)], createdAt: 0, updatedAt: 0)
    }

    // MARK: knownLengthMs(of:album:)

    func testOwnLengthWins() throws {
        let s = try song("v1", albumId: "alb", length: 200_000)
        let a = try album("alb", tracks: ["v1"], segments: [(0, 999_000)])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: a), 200_000)
    }

    func testSegmentUsedWhenLengthMissing() throws {
        let s = try song("v2", albumId: "alb", length: nil)
        let a = try album("alb", tracks: ["v1", "v2"], segments: [(0, 180_000), (180_000, 480_500)])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: a), 300_500)
    }

    func testSegmentUsedWhenLengthZero() throws {
        let s = try song("v1", albumId: "alb", length: 0)
        let a = try album("alb", tracks: ["v1"], segments: [(10_000, 70_000)])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: a), 60_000)
    }

    func testMissingSegmentEndIsUnknown() throws {
        let s = try song("v1", albumId: "alb", length: nil)
        let a = try album("alb", tracks: ["v1"], segments: [(0, nil)])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: a))
    }

    func testMissingSegmentStartIsUnknown() throws {
        let s = try song("v1", albumId: "alb", length: nil)
        let a = try album("alb", tracks: ["v1"], segments: [(nil, 90_000)])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: a))
    }

    func testEndNotAfterStartIsUnknown() throws {
        let s = try song("v1", albumId: "alb", length: nil)
        let equal = try album("alb", tracks: ["v1"], segments: [(5_000, 5_000)])
        let backwards = try album("alb", tracks: ["v1"], segments: [(9_000, 5_000)])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: equal))
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: backwards))
    }

    func testNoAudioTracksIsUnknown() throws {
        let s = try song("v1", albumId: "alb", length: nil)
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: try album("alb", tracks: ["v1"], segments: nil)))
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: try album("alb", tracks: ["v1"], segments: [])))
    }

    func testMismatchedSegmentCountIsUnknown() throws {
        // Pairing by position would be a guess when counts disagree — same rule as AlbumFileTimeline.derive.
        let s = try song("v2", albumId: "alb", length: nil)
        let a = try album("alb", tracks: ["v1", "v2"], segments: [(0, 60_000), (60_000, 120_000), (120_000, 180_000)])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: a))
    }

    func testNoAlbumIsUnknown() throws {
        let s = try song("v1", albumId: nil, length: nil)
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: nil))
    }

    // MARK: Playlist totals

    func testVinylPlaylistTotalCountsSegments() throws {
        // 26 vinyl songs, each a 5-minute slice of one side: the total must be 130 min, not 0.
        let ids = (1...26).map { "v\($0)" }
        let songs = try ids.map { try song($0, albumId: "side", length: nil) }
        let segs: [(Int?, Int?)] = (0..<26).map { i -> (Int?, Int?) in (i * 300_000, (i + 1) * 300_000) }
        let cat = catalog(songs: songs, albums: [try album("side", tracks: ids, segments: segs)])
        let s = cat.stats(forPlaylist: playlist(ids))
        XCTAssertEqual(s.count, 26)
        XCTAssertEqual(s.runtimeMs, 26 * 300_000)
    }

    func testMixedPlaylistTotal() throws {
        // digital (length), vinyl (segment), unknown (0), and a bad-segment vinyl (0).
        let songs = [
            try song("d1", albumId: nil, length: 200_000),
            try song("v1", albumId: "side", length: nil),
            try song("x1", albumId: nil, length: nil),
            try song("v2", albumId: "side", length: nil),
        ]
        let side = try album("side", tracks: ["v1", "v2"], segments: [(0, 120_000), (120_000, nil)])
        let cat = catalog(songs: songs, albums: [side])
        let s = cat.stats(forPlaylist: playlist(["d1", "v1", "x1", "v2"]))
        XCTAssertEqual(s.count, 4)
        XCTAssertEqual(s.runtimeMs, 200_000 + 120_000)
    }

    func testFoldAndArrayRuntimeAgree() throws {
        let songs = [try song("v1", albumId: "side", length: nil), try song("d1", albumId: nil, length: 90_000)]
        let side = try album("side", tracks: ["v1"], segments: [(0, 45_000)])
        let cat = catalog(songs: songs, albums: [side])
        let pl = playlist(["v1", "d1"])
        XCTAssertEqual(cat.stats(forPlaylist: pl).runtimeMs, cat.songs(inPlaylist: pl).reduce(0) { $0 + cat.knownLengthMs(of: $1) })
        XCTAssertEqual(cat.stats(forPlaylist: pl).runtimeMs, 135_000)
    }

    // MARK: Stale stats cache

    func testStaleCachedTotalIsReplacedByRecord() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stats-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        // A cache written before the fix: the vinyl playlist showed 0 ms.
        let old = CollectionStatsCache(fileURL: url)
        old.record(.init(count: 26, runtimeMs: 0), for: "pl_vinyl", catalogReady: true)
        old.flushIfNeeded()

        let reloaded = CollectionStatsCache(fileURL: url)
        XCTAssertEqual(reloaded.stats(for: "pl_vinyl")?.runtimeMs, 0)
        // Once the catalog answers with the corrected total, that replaces the stale value on disk.
        reloaded.record(.init(count: 26, runtimeMs: 134 * 60_000 + 36_000), for: "pl_vinyl", catalogReady: true)
        reloaded.flushIfNeeded()
        let again = CollectionStatsCache(fileURL: url)
        XCTAssertEqual(again.stats(for: "pl_vinyl")?.runtimeMs, 134 * 60_000 + 36_000)
    }

    func testStatsCacheFileIsVersioned() {
        // v1 files held totals that counted vinyl as 0; the new name abandons them.
        XCTAssertEqual(CollectionStatsCache.defaultURL().lastPathComponent, "pocketdj-collection-stats-v2.json")
    }
}
