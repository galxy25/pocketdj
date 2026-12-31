import XCTest
@testable import PocketDJ

/// A YouTube song is sounding, then a burned row starts on the engine. The burned start must silence the
/// YouTube lane and clear the streaming backend, and the YouTube end callback it triggers must not advance the set.
@MainActor
final class YouTubeOverlapTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!

    private struct Rig {
        let seq: SetlistPlayer
        let player: PlayerEngine
        let coord: PlaybackCoordinator
        let youtube: YouTubePlaybackProvider
        let rips: RipsStore
        let burns: BurnStore
    }

    private func makeRig() -> Rig {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OverlapStubURLProtocol.self]
        let rips = RipsStore(ripsBase: ripsBase, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://imac.test"
        settings.ripToken = ""
        rips.settings = settings
        let burnURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-ytov-burn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnURL) }
        let burns = BurnStore(rips: rips, fileURL: burnURL)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let youtube = YouTubePlaybackProvider()
        coord.youtube = youtube
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        return Rig(seq: seq, player: player, coord: coord, youtube: youtube, rips: rips, burns: burns)
    }

    /// Puts a burned file for `ov_burn` on disk so the engine can play it.
    private func prepareBurn(_ rig: Rig) async {
        rig.rips.setManifest(["ov_burn": .init(key: "rips/ov_burn.mp3", source: "digital"),
                              "ov_burn2": .init(key: "rips/ov_burn2.mp3", source: "digital")])
        _ = await rig.burns.burn([(id: "ov_burn", title: "Burned", artist: "A"),
                                  (id: "ov_burn2", title: "Burned 2", artist: "A")])
        XCTAssertNotNil(rig.burns.localURL(forSong: "ov_burn"), "precondition: the burned file exists")
        XCTAssertNotNil(rig.burns.localURL(forSong: "ov_burn2"), "precondition: the second burned file exists")
    }

    func testBurnedRowSilencesTheYouTubeLaneWithoutAdvancingTheSet() async {
        let rig = makeRig()
        await prepareBurn(rig)

        // The YouTube row is sounding (seeded: no web page in a unit test).
        rig.youtube.setSongForTests(id: "yt_live")
        rig.coord.setActiveBackendForTests(.youtube)
        XCTAssertTrue(rig.youtube.isActive, "precondition: YouTube is sounding")

        rig.seq.play([.init(id: "ov_burn", title: "Burned", artist: "A"),
                      .init(id: "ov_burn2", title: "Burned 2", artist: "A")])
        await waitUntil("burned row loads on the engine") { rig.player.nowPlayingSongId == "ov_burn" }

        XCTAssertFalse(rig.youtube.isActive, "the burned start stops the YouTube lane")
        XCTAssertNil(rig.coord.activeBackend, "the streaming backend is cleared")
        XCTAssertTrue(rig.seq.isRunning, "the set is still running")
        XCTAssertEqual(rig.seq.index, 0, "the YouTube end callback must not advance the set")
        XCTAssertEqual(rig.player.nowPlayingSongId, "ov_burn", "the burned row keeps playing")
    }

    /// A rip-server backend that goes active while the engine has a burned row loaded: the streaming silence
    /// helper must not touch the engine or the rip backend, so the burned row keeps playing.
    func testSilencingDoesNotStopTheEngineWhenARipBackendFollows() async {
        let rig = makeRig()
        await prepareBurn(rig)
        rig.seq.play([.init(id: "ov_burn", title: "Burned", artist: "A")])
        await waitUntil("burned row loads on the engine") { rig.player.nowPlayingSongId == "ov_burn" }

        rig.coord.setActiveBackendForTests(.ripServer)
        rig.coord.stopNonEngineLanes()

        XCTAssertEqual(rig.player.nowPlayingSongId, "ov_burn", "the engine is not stopped by a streaming silence")
        XCTAssertEqual(rig.coord.activeBackend, .ripServer, "a rip backend is not cleared by the silence helper")
    }

    /// A burned row followed by a burned row: the hand-over silences only the streaming lanes (none are sounding),
    /// so the engine carries on with the second row. The set advances once and nothing is left sounding behind it.
    func testBurnedAfterBurnedHandOverKeepsTheEngineAndAdvancesOnce() async {
        let rig = makeRig()
        await prepareBurn(rig)
        rig.seq.play([.init(id: "ov_burn", title: "Burned", artist: "A"),
                      .init(id: "ov_burn2", title: "Burned 2", artist: "A")])
        await waitUntil("first burned row loads on the engine") { rig.player.nowPlayingSongId == "ov_burn" }

        rig.seq.skipNext()
        await waitUntil("second burned row loads on the engine") { rig.player.nowPlayingSongId == "ov_burn2" }

        XCTAssertTrue(rig.seq.isRunning, "the set is still running")
        XCTAssertEqual(rig.seq.index, 1, "the set advanced once")
        XCTAssertNil(rig.coord.activeBackend, "no streaming backend took over")
    }

    /// A superseded Apple Music play (activeBackend nil, the provider still has a now-playing song): silencing
    /// every lane stops it, so no Apple Music audio keeps sounding under a single.
    func testSilenceAllLanesStopsASupersededAppleMusicPlay() {
        let rig = makeRig()
        rig.coord.setActiveBackendForTests(nil)
        rig.coord.appleMusic.setNowPlayingForTests(.init(songId: "am_old", title: "Old", artist: "A", artworkURL: nil))
        XCTAssertNotNil(rig.coord.appleMusic.nowPlaying, "precondition: Apple Music is sounding")

        rig.seq.silenceAllLanes()

        XCTAssertNil(rig.coord.appleMusic.nowPlaying, "the superseded Apple Music play is stopped")
    }

    /// A skip while the YouTube match is still running cancels that play: the song must never load.
    func testSkipDuringMatchingNeverLoadsTheYouTubeSong() async {
        let youtube = YouTubePlaybackProvider()
        youtube.matchForTests = { _ in
            try? await Task.sleep(nanoseconds: 50_000_000)   // the match is still running
            return "ytLateVideo"
        }
        let song = IndexSong(id: "yt_late_row", albumId: nil, artist: "A", name: "Late", trackNumber: nil,
                             year: nil, sentimentKeywords: nil, explicit: nil, bpm: nil, key: nil, camelot: nil,
                             length: nil, fileType: nil, lyricsStatus: nil, appleMusicId: nil)
        let play = Task { await youtube.tryPlay(song, atMs: nil) }
        play.cancel()                                        // the listener skips during matching
        let won = await play.value

        XCTAssertFalse(won, "a cancelled play reports it did not win")
        XCTAssertFalse(youtube.isActive, "the YouTube song never becomes active")
        XCTAssertNil(youtube.videoId, "no video was loaded")
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<400 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting: \(message)")
    }
}

/// Answers the rip server's presign and file requests with a fixed body (the burn only needs bytes).
private final class OverlapStubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        if url.path.hasSuffix("/rips/presign") {
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"url":"https://imac.test/rips/ov_burn.mp3"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "audio/mpeg"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("BURNT-MP3".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
