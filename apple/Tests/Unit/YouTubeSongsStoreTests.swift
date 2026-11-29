import XCTest
@testable import PocketDJ

/// YouTubeSongsStore (docs/design/youtube-source.md): ids, idempotent add + live injection, catalog
/// synthesis (one-track album carrying the thumbnail), the 30-day refresh rule, the merge into the
/// catalog, and the shared capability fixture.
@MainActor
final class YouTubeSongsStoreTests: XCTestCase {

    private func store() -> YouTubeSongsStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-yt-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return YouTubeSongsStore(fileURL: url)
    }

    private func entry(_ v: String, title: String = "Outta Time", at: Double = 0) -> YouTubeSongsStore.SongEntry {
        .init(videoId: v, title: title, artist: "Bryson Tiller", channel: "Bryson Tiller - Topic",
              thumb: "https://i.ytimg.com/vi/\(v)/mqdefault.jpg", durationMs: 224_000, addedAtMs: at, refreshedAtMs: at)
    }

    func testIds() {
        XCTAssertEqual(YouTubeSongsStore.songId("dQw4w9WgXcQ"), "yt_dQw4w9WgXcQ")
        XCTAssertEqual(YouTubeSongsStore.videoId(fromSongId: "yt_dQw4w9WgXcQ"), "dQw4w9WgXcQ")
        XCTAssertNil(YouTubeSongsStore.videoId(fromSongId: "yt_short"))
        XCTAssertNil(YouTubeSongsStore.videoId(fromSongId: "sng_dQw4w9WgXcQ"))
        XCTAssertFalse(YouTubeSongsStore.isVideoId("dQw4w9WgXc!"))
    }

    func testAddIsIdempotentPersistsAndInjectsOnce() {
        let s = store()
        var injected: [[String]] = []
        s.onAdded = { songs, albums in
            injected.append(songs.map(\.id))
            XCTAssertEqual(albums.map(\.id), songs.map { "ytalb_" + $0.id.dropFirst(3) })
        }
        let ids = s.add([entry("aaaaaaaaaa1"), entry("aaaaaaaaaa2"), entry("aaaaaaaaaa1"), entry("bad")])
        XCTAssertEqual(ids, ["yt_aaaaaaaaaa1", "yt_aaaaaaaaaa2", "yt_aaaaaaaaaa1"])
        s.add([entry("aaaaaaaaaa2")])
        XCTAssertEqual(s.songs.map(\.videoId), ["aaaaaaaaaa1", "aaaaaaaaaa2"])
        XCTAssertEqual(injected, [["yt_aaaaaaaaaa1", "yt_aaaaaaaaaa2"]])
        let reopened = YouTubeSongsStore(fileURL: s.syncFileURL)
        XCTAssertEqual(reopened.songs.map(\.videoId), ["aaaaaaaaaa1", "aaaaaaaaaa2"])
    }

    func testCatalogSynthesis() {
        let e = entry("aaaaaaaaaa1")
        let song = YouTubeSongsStore.indexSong(e)
        XCTAssertEqual(song.id, "yt_aaaaaaaaaa1")
        XCTAssertEqual(song.name, "Outta Time")
        XCTAssertEqual(song.artist, "Bryson Tiller")
        XCTAssertEqual(song.length, 224_000)
        XCTAssertEqual(song.albumId, "ytalb_aaaaaaaaaa1")
        XCTAssertEqual(song.youtubeUrl, "https://www.youtube.com/watch?v=aaaaaaaaaa1")
        let album = YouTubeSongsStore.indexAlbum(e)
        XCTAssertEqual(album.trackList, ["yt_aaaaaaaaaa1"])
        let idx = YouTubeSongsStore.syntheticIndex(songs: [e])
        XCTAssertEqual(idx.manifest.sourceName, "YouTube")
    }

    func testStaleAfterThirtyDaysAndRefreshKeepsAddTime() {
        let s = store()
        s.add([entry("aaaaaaaaaa1", at: 0)])
        let day = 86_400_000.0
        XCTAssertTrue(s.staleEntries(nowMs: 29 * day).isEmpty)
        XCTAssertEqual(s.staleEntries(nowMs: 31 * day).map(\.videoId), ["aaaaaaaaaa1"])
        s.refreshed(videoId: "aaaaaaaaaa1", title: "Outta Time (feat. Drake)", artist: "Bryson Tiller", thumb: nil, nowMs: 31 * day)
        XCTAssertTrue(s.staleEntries(nowMs: 32 * day).isEmpty)
        XCTAssertEqual(s.songs[0].addedAtMs, 0)
        XCTAssertEqual(s.songs[0].title, "Outta Time (feat. Drake)")
    }

    func testMergesIntoCatalogAsItsOwnSource() {
        let r = AppModel.withProvisionalSources(discover: [], importedSongs: [], importedAlbums: [],
                                                youtubeSongs: [entry("aaaaaaaaaa1")], indexes: [])
        XCTAssertEqual(r.indexes.count, 1)
        XCTAssertEqual(r.indexes[0].manifest.sourceName, "YouTube")
        XCTAssertEqual(r.indexes[0].songs.map(\.id), ["yt_aaaaaaaaaa1"])
    }

    func testRemoveTakesSongIds() {
        let s = store()
        s.add([entry("aaaaaaaaaa1"), entry("aaaaaaaaaa2")])
        s.remove(songIds: ["yt_aaaaaaaaaa1", "sng_other"])
        XCTAssertEqual(s.songs.map(\.videoId), ["aaaaaaaaaa2"])
    }

    // MARK: - Provider + routing

    func testProviderEndsOnceOnEndedOrErrorAndIgnoresTicks() {
        let p = YouTubePlaybackProvider()
        var ends: [YouTubePlaybackProvider.EndReason] = []
        p.onTrackEnded = { ends.append($0) }
        // Not active yet: reports are recorded but never end a track.
        p.receive(YouTubePlayerReport(["type": "state", "state": 0])!)
        XCTAssertTrue(ends.isEmpty)
        #if canImport(WebKit) && !os(tvOS)
        let exp = expectation(description: "play")
        Task {
            let ok = await p.tryPlay(YouTubeSongsStore.indexSong(entry("aaaaaaaaaa1")), atMs: nil)
            XCTAssertTrue(ok)
            XCTAssertEqual(p.songId, "yt_aaaaaaaaaa1")
            p.receive(YouTubePlayerReport(["type": "tick", "state": 1, "pos": 3, "dur": 224])!)
            XCTAssertTrue(p.isPlaying)
            XCTAssertEqual(p.duration, 224)
            p.receive(YouTubePlayerReport(["type": "state", "state": 0])!)
            p.receive(YouTubePlayerReport(["type": "state", "state": 0])!)   // duplicate end: ignored
            XCTAssertEqual(ends, [.finished])
            _ = await p.tryPlay(YouTubeSongsStore.indexSong(entry("aaaaaaaaaa2")), atMs: nil)
            p.receive(YouTubePlayerReport(["type": "error", "code": 150])!)
            XCTAssertEqual(ends, [.finished, .failed(code: 150)])
            XCTAssertEqual(p.notice, "This video can't play here")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
        #endif
    }

    func testProviderRefusesNonYouTubeAndDisabled() async {
        let p = YouTubePlaybackProvider()
        let sng = YouTubeSongsStore.indexSong(entry("aaaaaaaaaa1"))
        p.enabled = { false }
        let disabled = await p.tryPlay(sng, atMs: nil)
        XCTAssertFalse(disabled)
        p.enabled = { true }
        let other = try! JSONDecoder().decode(IndexSong.self, from: Data(#"{"id":"sng_1","name":"x","artist":"y"}"#.utf8))
        let refused = await p.tryPlay(other, atMs: nil)
        XCTAssertFalse(refused)
    }

    // MARK: - Capabilities (shared fixture with Android)

    private static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/design/fixtures/youtube-capabilities.json")
    }

    func testCapabilitiesMatchSharedFixture() throws {
        struct Fixture: Decodable {
            struct Case: Decodable { var songId: String; var allowed: [String] }
            var capabilities: [String]
            var cases: [Case]
        }
        let f = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: Self.fixtureURL))
        XCTAssertEqual(Set(f.capabilities), Set(PlaybackCapability.allCases.map(\.rawValue)))
        for c in f.cases {
            XCTAssertEqual(Set(PlaybackCapabilities.allowed(songId: c.songId).map(\.rawValue)), Set(c.allowed), c.songId)
        }
        XCTAssertNotNil(PlaybackCapabilities.reason(.carPlay, songId: "yt_dQw4w9WgXcQ"))
        XCTAssertNil(PlaybackCapabilities.reason(.carPlay, songId: "sng_1"))
    }

    // MARK: - Matcher (phase 5: catalog rows play on YouTube when nothing else can)

    func testMatcherAsksOnceRemembersMissesAndPrefersTheRowsLink() async {
        var calls = 0
        var reply: (Int, Data)? = (200, Data(#"{"video":{"videoId":"bbbbbbbbbb2"},"cached":false}"#.utf8))
        var clock: Double = 1_000
        let m = YouTubeMatcher(fileURL: nil, base: { URL(string: "https://x.test") }, fetch: { _ in calls += 1; return reply }, now: { clock })
        let row = try! JSONDecoder().decode(IndexSong.self, from: Data(#"{"id":"sng_m","name":"Song","artist":"Band","length":200000}"#.utf8))
        let first = await m.videoId(for: row)
        let second = await m.videoId(for: row)
        XCTAssertEqual(first, "bbbbbbbbbb2"); XCTAssertEqual(second, "bbbbbbbbbb2"); XCTAssertEqual(calls, 1)

        // A busy server is NOT remembered; a real miss is, for a week.
        let miss = try! JSONDecoder().decode(IndexSong.self, from: Data(#"{"id":"sng_n","name":"Rare","artist":"Nobody"}"#.utf8))
        reply = (429, Data())
        let busy = await m.videoId(for: miss)
        XCTAssertNil(busy); XCTAssertEqual(calls, 2)
        reply = (200, Data(#"{"video":null}"#.utf8))
        _ = await m.videoId(for: miss); _ = await m.videoId(for: miss)
        XCTAssertEqual(calls, 3)
        clock += YouTubeMatcher.missRetryMs + 1
        _ = await m.videoId(for: miss)
        XCTAssertEqual(calls, 4)

        // The row's own YouTube link wins without asking.
        let linked = try! JSONDecoder().decode(IndexSong.self, from: Data(#"{"id":"sng_l","name":"L","artist":"A","youtubeUrl":"https://youtu.be/ccccccccc33"}"#.utf8))
        let fromLink = await m.videoId(for: linked)
        XCTAssertEqual(fromLink, "ccccccccc33"); XCTAssertEqual(calls, 4)
    }

    func testMatcherDecodeRejectsJunk() {
        XCTAssertNil(YouTubeMatcher.decode(Data(#"{"video":{"videoId":"../etc"}}"#.utf8)))
        XCTAssertNil(YouTubeMatcher.decode(Data("nope".utf8)))
        XCTAssertEqual(YouTubeMatcher.decode(Data(#"{"video":{"videoId":"dQw4w9WgXcQ"}}"#.utf8)), "dQw4w9WgXcQ")
    }

    func testYouTubeMusicHandOffLink() {
        XCTAssertEqual(YouTubePlaybackProvider.youTubeMusicURL(videoId: "dQw4w9WgXcQ")?.absoluteString,
                       "https://music.youtube.com/watch?v=dQw4w9WgXcQ")
        XCTAssertNil(YouTubePlaybackProvider.youTubeMusicURL(videoId: "x'); alert(1"))
    }
}
