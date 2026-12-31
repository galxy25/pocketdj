import XCTest
@testable import PocketDJ

/// A YouTube song is sounding, then a burned row starts on the engine. The burned start must silence the
/// YouTube lane and clear the streaming backend, and the YouTube end callback it triggers must not advance the set.
@MainActor
final class YouTubeOverlapTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!

    func testBurnedRowSilencesTheYouTubeLaneWithoutAdvancingTheSet() async {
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

        rips.setManifest(["ov_burn": .init(key: "rips/ov_burn.mp3", source: "digital")])
        _ = await burns.burn([(id: "ov_burn", title: "Burned", artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: "ov_burn"), "precondition: the burned file exists")

        // The YouTube row is sounding (seeded: no web page in a unit test).
        youtube.setSongForTests(id: "yt_live")
        coord.setActiveBackendForTests(.youtube)
        XCTAssertTrue(youtube.isActive, "precondition: YouTube is sounding")

        seq.play([.init(id: "ov_burn", title: "Burned", artist: "A")])
        await waitUntil("burned row loads on the engine") { player.nowPlayingSongId == "ov_burn" }

        XCTAssertFalse(youtube.isActive, "the burned start stops the YouTube lane")
        XCTAssertNil(coord.activeBackend, "the streaming backend is cleared")
        XCTAssertEqual(seq.index, 0, "the YouTube end callback must not advance the set")
        XCTAssertEqual(player.nowPlayingSongId, "ov_burn", "the burned row keeps playing")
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
