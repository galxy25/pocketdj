import XCTest
@testable import PocketDJ

/// Playlist totals must count a vinyl song by its side segment (its `length` is nil on a record),
/// while a song with neither a length nor a usable segment counts the 210 s set default.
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
        // digital (length), vinyl (segment), then an unknown and a bad-segment vinyl, which each count the 210 s set default.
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
        XCTAssertEqual(s.runtimeMs, 200_000 + 120_000 + 2 * RealizeEngine.defaultTrackMs)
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
        // v1 (vinyl as 0), v2 (side segments), v3 (pointer) and v4 (210 s default) are each abandoned by name.
        XCTAssertEqual(CollectionStatsCache.defaultURL().lastPathComponent, "pocketdj-collection-stats-v4.json")
    }

    // MARK: pointer (display-only totals)

    private func pointedSong(_ id: String, albumId: String?, length: Int?, pointer: Any?) throws -> IndexSong {
        var obj: [String: Any] = ["id": id, "name": id, "artist": "A"]
        if let albumId { obj["albumId"] = albumId }
        if let length { obj["length"] = length }
        if let pointer { obj["pointer"] = pointer }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(IndexSong.self, from: data)
    }

    func testPointerGivesLengthWhenAlbumCountsMismatch() throws {
        // 3 tracks but only 2 audio segments: the segment rule refuses to pair, the pointer does not.
        let s = try pointedSong("v3", albumId: "alb", length: nil, pointer: ["startMs": 1_000, "endMs": 181_000])
        let a = try album("alb", tracks: ["v1", "v2", "v3"], segments: [(0, 90_000), (90_000, 180_000)])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: a), 180_000)
    }

    func testPointerWithNullTimestampsIsIgnored() throws {
        let s = try pointedSong("v1", albumId: nil, length: nil, pointer: ["startMs": NSNull(), "endMs": 5_000])
        XCTAssertNil(s.pointer?.lengthMs)
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: nil))
    }

    func testMissingPointerIsIgnored() throws {
        let s = try pointedSong("v1", albumId: nil, length: nil, pointer: nil)
        XCTAssertNil(s.pointer)
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: nil))
    }

    func testPointerWithEndNotAfterStartIsIgnored() throws {
        let s = try pointedSong("v1", albumId: nil, length: nil, pointer: ["startMs": 5_000, "endMs": 5_000])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: s, album: nil))
        let backwards = try pointedSong("v2", albumId: nil, length: nil, pointer: ["startMs": 9_000, "endMs": 1_000])
        XCTAssertNil(CollectionCatalog.knownLengthMs(of: backwards, album: nil))
    }

    func testOwnLengthBeatsPointer() throws {
        let s = try pointedSong("d1", albumId: nil, length: 200_000, pointer: ["startMs": 0, "endMs": 999_000])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: nil), 200_000)
    }

    func testPointerBeatsSegment() throws {
        let s = try pointedSong("v1", albumId: "alb", length: nil, pointer: ["startMs": 0, "endMs": 120_000])
        let a = try album("alb", tracks: ["v1"], segments: [(0, 300_000)])
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: a), 120_000)
    }

    func testMalformedPointerNeverFailsTheSongDecode() throws {
        let malformed: [Any] = ["junk", 42, [1, 2], ["startMs": "soon", "endMs": [1]] as [String: Any]]
        for bad in malformed {
            let s = try pointedSong("v1", albumId: nil, length: 100, pointer: bad)
            XCTAssertEqual(s.id, "v1", "a malformed pointer must not fail the song")
            XCTAssertEqual(s.length, 100)
        }
        // A fractional number is rounded (1.5 -> 2, 4000.4 -> 4000), not dropped.
        let rounded = try pointedSong("v2", albumId: nil, length: nil, pointer: ["startMs": 1.5, "endMs": 4_000.4])
        XCTAssertEqual(rounded.pointer?.lengthMs, 3_998)
    }

    func testApplyingCarriesThePointerThrough() throws {
        let s = try pointedSong("v1", albumId: nil, length: nil, pointer: ["startMs": 0, "endMs": 60_000])
        let edited = s.applying(try JSONDecoder().decode(SongEdit.self, from: Data(#"{"name":"Renamed"}"#.utf8)))
        XCTAssertEqual(edited.name, "Renamed")
        XCTAssertEqual(edited.pointer?.lengthMs, 60_000)
        XCTAssertNil(edited.length, "the pointer never writes into `length`")
    }

    func testPlaybackNeverReadsThePointer() throws {
        // A record song with only a pointer: totals count it, but the playback track keeps lengthMs nil,
        // so the player keeps its own boundary rule. Display length carries the pointer length.
        let s = try pointedSong("v1", albumId: nil, length: nil, pointer: ["startMs": 0, "endMs": 120_000])
        let (tracks, total) = CollectionsStore.buildNowPlayingTracks(
            songIds: ["v1"], songsById: ["v1": s], repeats: [:], variants: [:], studioInfo: [:],
            studioArtist: "Studio", shuffle: false, albumsById: [:])
        XCTAssertNil(tracks.first?.lengthMs)
        XCTAssertEqual(tracks.first?.displayLengthMs, 120_000)
        XCTAssertEqual(total, 120_000)
    }

    func testDigitalSongPointerWithoutTimestampsDecodesAndOwnLengthWins() throws {
        // Digital songs carry a disc/track pointer with no startMs/endMs. It must decode, carry no
        // timestamps, and leave the song's own `length` as the total.
        let s = try pointedSong("dig1", albumId: nil, length: 61_160,
                                pointer: ["disc": 1, "track": 1, "timestamps": NSNull()])
        XCTAssertEqual(s.id, "dig1")
        XCTAssertNil(s.pointer?.startMs)
        XCTAssertNil(s.pointer?.endMs)
        XCTAssertNil(s.pointer?.lengthMs)
        XCTAssertEqual(CollectionCatalog.knownLengthMs(of: s, album: nil), 61_160)
    }
}
