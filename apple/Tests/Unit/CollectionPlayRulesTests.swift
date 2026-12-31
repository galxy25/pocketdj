import XCTest
@testable import PocketDJ

/// Play and Shuffle from a collection's own entry (the Apple TV Browse menu, CarPlay, the widgets' intents) apply the
/// collection's clean-only and Black-only rules for a playlist, a pocket, and a saved set list. An ordinary collection
/// plays unchanged. Driven through `IntentServices.playPlaylist`, `playPocket`, and `playSetlist`, the real store and
/// sequencer, with the same wiring PocketDJApp gives them.
@MainActor
final class CollectionPlayRulesTests: XCTestCase {
    /// sng_c: clean primary with an explicit id (E1). sng_e: explicit with a clean id (C2). sng_o: by "Other".
    private struct RulesCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Rules", "counts": { "albums": 1, "songs": 3 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_c","sng_e","sng_o"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_c", "albumId": "alb_1", "artist": "Aria", "name": "Clean Primary", "length": 200000,
                  "explicit": false, "appleMusicId": "C1", "appleMusicIdExplicit": "E1" },
                { "id": "sng_e", "albumId": "alb_1", "artist": "Aria", "name": "Explicit Cut", "length": 201000,
                  "explicit": true, "appleMusicId": "E2", "appleMusicIdClean": "C2" },
                { "id": "sng_o", "albumId": "alb_1", "artist": "Other", "name": "Other", "length": 199000,
                  "explicit": false, "appleMusicId": "C3", "appleMusicIdExplicit": "E3" }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private struct Rig {
        let services: IntentServices
        let sequencer: SetlistPlayer
        let collections: CollectionsStore
        let credits: BlackArtistCredits
    }

    private func tmp(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-rules-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The Black-only list names "Aria" only, so sng_c and sng_e are kept and sng_o is dropped.
    private static let offlineSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlayRulesOfflineProtocol.self]
        return URLSession(configuration: config)
    }()

    private func makeRig(creditsLoaded: Bool = true) async -> Rig {
        let app = AppModel(loader: RulesCatalog())
        await app.loadIfNeeded()
        let collections = CollectionsStore(fileURL: tmp("col"))
        collections.app = app
        // A test URL on an offline stub session: never the real credit list, never the network.
        let credits = BlackArtistCredits(url: URL(string: "https://credits.test/black-artists.json")!,
                                         session: CollectionPlayRulesTests.offlineSession)
        if creditsLoaded {
            XCTAssertTrue(credits.apply(data: Data(#"{ "schema": 1, "generatedAt": "2026-12-12T00:00:00Z", "credits": ["Aria"] }"#.utf8)))
        }
        collections.blackCredits = credits
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID())")!)
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        let burnIds = ["sng_c", "sng_e", "sng_o"].flatMap { [$0, "\($0)_clean", "\($0)_explicit"] }
        let burns = try! MixBurnFixture.burnStore(ids: burnIds, rips: rips)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let sequencer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        // The same wiring PocketDJApp gives the sequencer.
        sequencer.originProvider = { [weak collections] in collections?.originCollection(forSourceSetlistId: $0) }
        sequencer.cleanOnlyOrigin = { [weak collections] in collections?.isCleanOnly(sourceSetlistId: $0) ?? false }
        sequencer.blackOnlyOrigin = { [weak collections] in collections?.isBlackOnly(sourceSetlistId: $0) ?? false }
        sequencer.blackOnlyKeep = { [weak app] id in
            !BlackOnly.isSkipped(song: app?.songsById[SongVariant.baseId(id)], credits: credits.snapshot)
        }
        sequencer.blackCreditsLoaded = { credits.loaded }
        sequencer.blackCatalogLoaded = { true }
        sequencer.editionDecider = { [weak app] id, clean in
            EditionPolicy.decide(song: app?.songsById[id], collectionCleanOnly: clean, preferExplicitRaw: true)
        }
        sequencer.editionDeciderActive = { true }
        sequencer.editionStampInputs = { [weak app] in (songsById: app?.songsById ?? [:], preferExplicitRaw: true) }
        let services = IntentServices(app: app, settings: settings, collections: collections,
                                      setlistPlayer: sequencer, mix: MixEngine(burns: burns), burns: burns,
                                      studio: StudioStore(fileURL: tmp("studio")), rips: rips,
                                      favorites: FavoritesStore(fileURL: tmp("fav")))
        return Rig(services: services, sequencer: sequencer, collections: collections, credits: credits)
    }

    private func row(_ queue: [SetlistPlayer.Item], _ id: String) -> SetlistPlayer.Item? {
        queue.first { $0.id == id }
    }

    private func playlist(_ rig: Rig, _ ids: [String], clean: Bool = false, black: Bool = false) -> Playlist {
        let pl = rig.collections.createPlaylist("Crate")
        for id in ids { rig.collections.addSong(id, toPlaylist: pl.id) }
        if clean { rig.collections.setCleanOnly(true, forPlaylist: pl.id) }
        if black { rig.collections.setBlackOnly(true, forPlaylist: pl.id) }
        return pl
    }

    private func pocket(_ rig: Rig, _ ids: [String], clean: Bool = false, black: Bool = false) -> Pocket {
        let pk = rig.collections.createPocket("Pocket", songIds: ids)
        if clean { rig.collections.setCleanOnly(true, forPocket: pk.id) }
        if black { rig.collections.setBlackOnly(true, forPocket: pk.id) }
        return pk
    }

    /// A saved take of `pl`, made after its flags are set, the way a listener keeps a set.
    private func take(_ rig: Rig, of pl: Playlist) throws -> Setlist {
        try XCTUnwrap(rig.collections.realize(playlistId: pl.id, seed: "take-\(UUID().uuidString)"))
    }

    private func assertCleanLocked(_ queue: [SetlistPlayer.Item], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(row(queue, "sng_e")?.variant, .clean, "an explicit song plays its clean copy", file: file, line: line)
        XCTAssertEqual(row(queue, "sng_e")?.editionLocked, true, file: file, line: line)
        XCTAssertNil(row(queue, "sng_c")?.variant, "a clean-primary song plays its own cut", file: file, line: line)
        XCTAssertNotEqual(row(queue, "sng_c")?.editionCatalogId, "E1", file: file, line: line)
    }

    // MARK: Playlist

    func testCleanOnlyPlaylistPlaysCleanFromItsOwnEntry() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e"], clean: true)
        _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
        assertCleanLocked(rig.sequencer.queue)
        rig.sequencer.stop()
    }

    func testBlackOnlyPlaylistKeepsOnlyItsBlackArtists() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_o"], black: true)
        _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c"], "the Black-only playlist drops sng_o")
        rig.sequencer.stop()
    }

    func testOrdinaryPlaylistIsUnchanged() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e", "sng_o"])
        _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
        XCTAssertEqual(rig.sequencer.queue.count, 3)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_c")?.variant, .explicit, "an ordinary row follows Prefer explicit")
        XCTAssertNotEqual(row(rig.sequencer.queue, "sng_c")?.editionLocked, true)
        rig.sequencer.stop()
    }

    func testEveryShuffleModeKeepsTheRules() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e", "sng_o"], clean: true, black: false)
        for mode in ShuffleMode.allCases {
            _ = try await rig.services.playPlaylist(id: pl.id, shuffle: mode)
            XCTAssertEqual(rig.sequencer.queue.count, 3, "\(mode): every row plays")
            assertCleanLocked(rig.sequencer.queue)
        }
        rig.sequencer.stop()
    }

    // MARK: Pocket

    func testCleanOnlyPocketPlaysCleanFromItsOwnEntry() async throws {
        let rig = await makeRig()
        let pk = pocket(rig, ["sng_c", "sng_e"], clean: true)
        _ = try await rig.services.playPocket(id: pk.id, shuffle: .off)
        assertCleanLocked(rig.sequencer.queue)
        rig.sequencer.stop()
    }

    func testBlackOnlyPocketKeepsOnlyItsBlackArtists() async throws {
        let rig = await makeRig()
        let pk = pocket(rig, ["sng_c", "sng_o"], black: true)
        _ = try await rig.services.playPocket(id: pk.id, shuffle: .smart)
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c"], "the Black-only pocket drops sng_o in smart shuffle too")
        rig.sequencer.stop()
    }

    func testOrdinaryPocketIsUnchanged() async throws {
        let rig = await makeRig()
        let pk = pocket(rig, ["sng_c", "sng_e", "sng_o"])
        _ = try await rig.services.playPocket(id: pk.id, shuffle: .off)
        XCTAssertEqual(rig.sequencer.queue.count, 3)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_c")?.variant, .explicit)
        rig.sequencer.stop()
    }

    // MARK: Saved set list (a take)

    func testCleanOnlyTakePlaysCleanFromItsOwnEntry() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e"], clean: true)
        let set = try take(rig, of: pl)
        _ = try await rig.services.playSetlist(id: set.id, shuffle: .off)
        assertCleanLocked(rig.sequencer.queue)
        rig.sequencer.stop()
    }

    func testBlackOnlyTakeKeepsOnlyItsBlackArtists() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_o"], black: true)
        let set = try take(rig, of: pl)
        _ = try await rig.services.playSetlist(id: set.id, shuffle: .shuffle)
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c"], "a take follows its parent's Black-only rule")
        rig.sequencer.stop()
    }

    func testOrdinaryTakeIsUnchanged() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e", "sng_o"])
        let set = try take(rig, of: pl)
        _ = try await rig.services.playSetlist(id: set.id, shuffle: .off)
        XCTAssertEqual(rig.sequencer.queue.count, 3)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_c")?.variant, .explicit)
        rig.sequencer.stop()
    }

    func testTakeRunKeepsItsOriginForAddedSongs() async throws {
        let rig = await makeRig()
        let pl = playlist(rig, ["sng_c", "sng_e"], clean: true)
        let set = try take(rig, of: pl)
        _ = try await rig.services.playSetlist(id: set.id, shuffle: .off)
        XCTAssertEqual(rig.collections.nowPlayingOriginId, set.id)
        let added = await rig.sequencer.prepareStamped(
            [SetlistPlayer.Item(id: "sng_o", title: "Other", artist: "Other")],
            sourceSetlistId: rig.collections.nowPlayingSetlistId)
        XCTAssertEqual(added.first?.editionLocked, true, "a song added to the take's run follows the take's rule")
        rig.sequencer.stop()
    }

    /// Credits not loaded yet: a Black-only list can't start, and the listener is told why (not an empty list).
    func testBlackOnlyPlaylistWaitsForCreditsAndSaysSo() async throws {
        let rig = await makeRig(creditsLoaded: false)
        let pl = playlist(rig, ["sng_c", "sng_o"], black: true)
        do {
            _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
            XCTFail("a Black-only list must not start with the credit list unloaded")
        } catch PocketDJIntentError.blackCreditsLoading {
            // expected: the message asks the listener to try again shortly
        }
        XCTAssertTrue(rig.sequencer.queue.isEmpty, "nothing plays while the credits load")
    }

    /// The session-wide Black-only switch holds an ordinary playlist too, the same as `blackOnlyFiltered`.
    func testSessionBlackSwitchWaitsForCreditsOnAnOrdinaryPlaylist() async throws {
        let rig = await makeRig(creditsLoaded: false)
        rig.collections.blackSessionOn = { true }
        let pl = playlist(rig, ["sng_c", "sng_o"])
        do {
            _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
            XCTFail("the session Black-only switch must wait for the credit list too")
        } catch PocketDJIntentError.blackCreditsLoading {
            // expected
        }
        XCTAssertTrue(rig.sequencer.queue.isEmpty)
    }

    /// The same blind state does not hold back an ordinary playlist: only Black-only lists wait.
    func testOrdinaryPlaylistStartsWhileCreditsAreNotLoaded() async throws {
        let rig = await makeRig(creditsLoaded: false)
        let pl = playlist(rig, ["sng_c", "sng_o"])
        _ = try await rig.services.playPlaylist(id: pl.id, shuffle: .off)
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c", "sng_o"])
        rig.sequencer.stop()
    }
}

/// Answers every request as offline, so a credits load in a test can never reach the network.
private final class PlayRulesOfflineProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
