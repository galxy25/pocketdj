import XCTest
@testable import PocketDJ

/// A Mix crate handed to Now Playing keeps its clean-only lock, with "Prefer explicit" ON and a clean-primary song
/// that also has an explicit Apple Music id (`sng_c`, `sng_o`): a single crate (pocket, playlist, take) plays clean
/// and locked, a listener's added song follows the rule, a union locks only its clean-only crate's rows, and an
/// ordinary crate still plays explicit. Driven through `playMixCratesInNowPlaying` (playNow, items, the
/// Now Playing `SetlistPlayer.play`), with the sequencer wired as PocketDJApp wires it.
@MainActor
final class MixHandOffEditionLockTests: XCTestCase {
    /// sng_c: clean primary with an explicit id. sng_e: explicit with a clean id. sng_o: like sng_c.
    private struct HandOffCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Hand Off", "counts": { "albums": 1, "songs": 3 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_c","sng_e","sng_o"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_c", "albumId": "alb_1", "artist": "Aria", "name": "Clean Primary", "length": 200000,
                  "explicit": false, "appleMusicId": "C1", "appleMusicIdExplicit": "E1" },
                { "id": "sng_e", "albumId": "alb_1", "artist": "Aria", "name": "Explicit Cut", "length": 201000,
                  "explicit": true, "appleMusicId": "E2", "appleMusicIdClean": "C2" },
                { "id": "sng_o", "albumId": "alb_1", "artist": "Aria", "name": "Other", "length": 199000,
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
        let app: AppModel
    }

    /// The services and sequencer as the intents tests build them, with the sequencer's edition seams wired the way
    /// PocketDJApp wires them (preferExplicit ON, the store's clean-only origin).
    private func makeRig() async -> Rig {
        let app = AppModel(loader: HandOffCatalog())
        await app.loadIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-handoff-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let collections = CollectionsStore(fileURL: url)
        collections.app = app
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID())")!)
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        // Every base and variant id is burned so the hand-off's playable filter keeps each row.
        let burnIds = ["sng_c", "sng_e", "sng_o"]
            .flatMap { [$0, "\($0)_clean", "\($0)_explicit"] }
        let burns = try! MixBurnFixture.burnStore(ids: burnIds, rips: rips)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let sequencer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        sequencer.cleanOnlyOrigin = { [weak collections] in collections?.isCleanOnly(sourceSetlistId: $0) ?? false }
        sequencer.editionDecider = { [weak app] songId, cleanOnly in
            EditionPolicy.decide(song: app?.songsById[songId], collectionCleanOnly: cleanOnly, preferExplicitRaw: true)
        }
        sequencer.editionDeciderActive = { true }
        sequencer.editionStampInputs = { [weak app] in (songsById: app?.songsById ?? [:], preferExplicitRaw: true) }
        let studioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-handoff-studio-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: studioURL) }
        let mix = MixEngine(burns: burns)
        let favURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-handoff-fav-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: favURL) }
        let services = IntentServices(app: app, settings: settings, collections: collections,
                                      setlistPlayer: sequencer, mix: mix, burns: burns,
                                      studio: StudioStore(fileURL: studioURL), rips: rips,
                                      favorites: FavoritesStore(fileURL: favURL))
        return Rig(services: services, sequencer: sequencer, collections: collections, app: app)
    }

    private func row(_ queue: [SetlistPlayer.Item], _ id: String) -> SetlistPlayer.Item? {
        queue.first { $0.id == id }
    }

    /// The clean-only expectation for a locked clean-primary row and for a locked explicit row (played as its clean copy).
    private func assertCleanLocked(_ queue: [SetlistPlayer.Item], file: StaticString = #filePath, line: UInt = #line) {
        let c = row(queue, "sng_c")
        XCTAssertNil(c?.variant, "a clean-primary song plays its own (clean) file", file: file, line: line)
        XCTAssertEqual(c?.editionLocked, true, "the clean-only lock holds", file: file, line: line)
        XCTAssertNotEqual(c?.editionCatalogId, "E1", "never the explicit id", file: file, line: line)
        let e = row(queue, "sng_e")
        XCTAssertEqual(e?.variant, .clean, "an explicit song plays its clean copy", file: file, line: line)
        XCTAssertEqual(e?.editionLocked, true, file: file, line: line)
    }

    // MARK: Single crates, through the real hand-off

    func testSinglePocketPlaysCleanAndStaysLocked() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: pk.id)
        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.pocket(pk.id)], names: ["Clean Pocket"], shuffle: false), 2)
        assertCleanLocked(rig.sequencer.queue)
    }

    func testSinglePlaylistPlaysCleanAndStaysLocked() async throws {
        let rig = await makeRig()
        let pl = rig.collections.createPlaylist("Clean Playlist")
        for id in ["sng_c", "sng_e"] { rig.collections.addSong(id, toPlaylist: pl.id) }
        rig.collections.setCleanOnly(true, forPlaylist: pl.id)
        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.playlist(pl.id)], names: ["Clean Playlist"], shuffle: false), 2)
        assertCleanLocked(rig.sequencer.queue)
    }

    func testSingleTakePlaysCleanAndStaysLocked() async throws {
        let rig = await makeRig()
        let pl = rig.collections.createPlaylist("Clean Take Source")
        for id in ["sng_c", "sng_e"] { rig.collections.addSong(id, toPlaylist: pl.id) }
        rig.collections.setCleanOnly(true, forPlaylist: pl.id)
        let take = try XCTUnwrap(rig.collections.realize(playlistId: pl.id, seed: "handoff-take"))
        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.setlist(take.id)], names: ["Take"], shuffle: false), 2)
        assertCleanLocked(rig.sequencer.queue)
    }

    // MARK: Replay and a listener's added song

    func testReplayAndAListenerAddedSongStayClean() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: pk.id)
        _ = rig.services.playMixCratesInNowPlaying([.pocket(pk.id)], names: ["Clean Pocket"], shuffle: false)

        // Replay: the Now Playing set's own items play again; the lock travels with the tracks.
        let set = try XCTUnwrap(rig.collections.nowPlayingSetlist())
        rig.sequencer.play(IntentServices.items(set.tracks), sourceSetlistId: rig.collections.nowPlayingSetlistId)
        assertCleanLocked(rig.sequencer.queue)

        // A listener adds a song that is not in the pocket: it follows the crate's clean-only rule.
        let added = await rig.sequencer.prepareStamped(
            [SetlistPlayer.Item(id: "sng_o", title: "Other", artist: "Aria")],
            sourceSetlistId: rig.collections.nowPlayingSetlistId)
        XCTAssertNil(added.first?.variant, "the added clean-primary song stays on its clean file")
        XCTAssertEqual(added.first?.editionLocked, true, "the added song is locked under the crate's clean-only rule")
    }

    // MARK: Unions and ordinary crates

    func testUnionLocksOnlyTheCleanOnlyCratesRows() async throws {
        let rig = await makeRig()
        let clean = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: clean.id)
        let ordinary = rig.collections.createPlaylist("Ordinary")
        rig.collections.addSong("sng_o", toPlaylist: ordinary.id)

        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.pocket(clean.id), .playlist(ordinary.id)],
                                                              names: ["Clean", "Ordinary"], shuffle: false), 3)
        assertCleanLocked(rig.sequencer.queue)
        let o = row(rig.sequencer.queue, "sng_o")
        XCTAssertEqual(o?.variant, .explicit, "the ordinary crate's row still plays explicit under Prefer explicit")
        XCTAssertNotEqual(o?.editionLocked, true, "the ordinary crate's row is not locked")
    }

    func testOrdinaryCrateStillPlaysExplicit() async throws {
        let rig = await makeRig()
        let pl = rig.collections.createPlaylist("Ordinary Crate")
        for id in ["sng_c", "sng_e"] { rig.collections.addSong(id, toPlaylist: pl.id) }
        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.playlist(pl.id)], names: ["Ordinary"], shuffle: false), 2)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_c")?.variant, .explicit)
        XCTAssertNotEqual(row(rig.sequencer.queue, "sng_c")?.editionLocked, true)
        // sng_e has no explicit id, so its primary cut is the edition: no variant, no lock.
        XCTAssertNil(row(rig.sequencer.queue, "sng_e")?.variant)
        XCTAssertNotEqual(row(rig.sequencer.queue, "sng_e")?.editionLocked, true)
    }

    // MARK: Set view restart and the stored lock

    /// A union started from Now Playing, then started again from its set view (SetlistDetailView's ▶ Play,
    /// which builds items with `playableItems`): the clean-only crate's rows stay clean and locked.
    func testUnionRestartedFromSetViewKeepsCleanRowClean() async throws {
        let rig = await makeRig()
        let clean = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: clean.id)
        let ordinary = rig.collections.createPlaylist("Ordinary")
        rig.collections.addSong("sng_o", toPlaylist: ordinary.id)
        XCTAssertEqual(rig.services.playMixCratesInNowPlaying([.pocket(clean.id), .playlist(ordinary.id)],
                                                              names: ["Clean", "Ordinary"], shuffle: false), 3)

        let set = try XCTUnwrap(rig.collections.nowPlayingSetlist())
        rig.sequencer.play(SetlistDetailView.playableItems(set.tracks),
                           sourceSetlistId: rig.collections.nowPlayingSetlistId)
        assertCleanLocked(rig.sequencer.queue)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_o")?.variant, .explicit)
        XCTAssertNotEqual(row(rig.sequencer.queue, "sng_o")?.editionLocked, true)
        rig.sequencer.stop()
    }

    func testEditionLockRoundTripsThroughCodable() throws {
        var track = SetlistTrack(songId: "sng_c", artist: "Aria", name: "Clean Primary", bpm: nil, camelot: nil,
                                 lengthMs: 200_000)
        track.editionLocked = true
        let back = try JSONDecoder().decode(SetlistTrack.self, from: try JSONEncoder().encode(track))
        XCTAssertEqual(back.editionLocked, true)
        XCTAssertTrue(back.playsLocked)
    }

    /// Rows saved before the lock existed have no key: they decode unlocked, and only a carried variant locks them.
    func testTrackDataWithoutTheLockDecodesUnlocked() throws {
        let old = Data(#"{"songId":"sng_c","artist":"Aria","name":"Clean Primary","source":"explicit"}"#.utf8)
        let track = try JSONDecoder().decode(SetlistTrack.self, from: old)
        XCTAssertNil(track.editionLocked)
        XCTAssertFalse(track.playsLocked)
    }
}
