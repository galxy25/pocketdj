import XCTest
@testable import PocketDJ

/// The leaks and order bugs of np-filters review c54a83aa: the Now Playing set's own rules (B1, B2), a new queue's
/// hand-off carries the full list (S1), a Previously Played replay the chips refuse (W2), and the notice wording (W3).
/// Each test uses the REAL Now Playing set id (`nowPlayingSetlistId`, set by `playNow`) and the real edition decider.
@MainActor
final class NowPlayingFilterLeakTests: XCTestCase {

    /// sng_1 plain; sng_000000000002 explicit with a clean cut; sng_6 explicit with no clean cut; sng_9 plain.
    private struct LeakCrateLoader: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Leak Crate", "counts": { "albums": 1, "songs": 4 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_1","sng_000000000002","sng_6","sng_9"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_1", "albumId": "alb_1", "artist": "Aria", "name": "Neon", "length": 222000, "explicit": false },
                { "id": "sng_000000000002", "albumId": "alb_1", "artist": "Aria", "name": "Pulse", "length": 201000, "explicit": true,
                  "appleMusicId": "800000002", "appleMusicIdClean": "900000002" },
                { "id": "sng_6", "albumId": "alb_1", "artist": "Cobalt", "name": "Get Down", "length": 198000, "explicit": true },
                { "id": "sng_9", "albumId": "alb_1", "artist": "Cobalt", "name": "Slow", "length": 190000, "explicit": false }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private var retainedApps: [AppModel] = []

    private func makeCollections() async throws -> (CollectionsStore, AppModel) {
        let app = AppModel(loader: LeakCrateLoader())
        await app.loadIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-npfilters-leak-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let collections = CollectionsStore(fileURL: url)
        collections.app = app
        retainedApps.append(app)   // the store holds its catalog weakly; the test case keeps it alive
        return (collections, app)
    }

    /// A player wired the way PocketDJApp wires it: the collection's origin for both rules, and the REAL
    /// `EditionPolicy` decider (no stub). Black credits are loaded, so the Black rule is not blind.
    private func makePlayer(_ collections: CollectionsStore, _ app: AppModel) -> SetlistPlayer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-npfilters-leak-burn-\(UUID().uuidString).json")
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let player = PlayerEngine()
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: am)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.cleanOnlyOrigin = { id in collections.isCleanOnly(sourceSetlistId: id) }
        seq.blackOnlyOrigin = { id in collections.isBlackOnly(sourceSetlistId: id) }
        seq.cleanOnlyDrop = { id in CleanOnly.isSkipped(app.songsById[id]) }
        seq.blackOnlyKeep = { id in id != "sng_9" }
        seq.blackCreditsLoaded = { true }
        seq.blackCatalogLoaded = { true }
        seq.editionDecider = { [weak app] id, cleanOnly in
            EditionPolicy.decide(song: app?.songsById[id], collectionCleanOnly: cleanOnly, preferExplicitRaw: nil)
        }
        return seq
    }

    private func items(of set: Setlist) -> [SetlistPlayer.Item] {
        set.tracks.map { .init(id: $0.songId, title: $0.name, artist: $0.artist) }
    }

    // MARK: B1 — the Now Playing set's row ▶ refuses a non-Black song when its playlist is Black-only

    /// Fails without the view's flag: the row's ▶ read `false` for the Now Playing set, so `sng_9` played.
    func testNowPlayingSetRowRefusesANonBlackSongWhenItsPlaylistIsBlackOnly() async throws {
        let (collections, app) = try await makeCollections()
        let pl = collections.createPlaylist("Black Crate")
        for id in ["sng_1", "sng_9"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setBlackOnly(true, forPlaylist: pl.id)
        _ = try XCTUnwrap(collections.playNow(playlistId: pl.id))
        let nowPlaying = try XCTUnwrap(collections.nowPlayingSetlist())
        XCTAssertEqual(nowPlaying.id, nowPlayingSetlistId)

        let seq = makePlayer(collections, app)
        let flag = SetlistDetailView.rowBlackOnly(setlist: nowPlaying, collections: collections)
        XCTAssertTrue(flag, "the Now Playing set's row reads its origin's Black-only flag")
        XCTAssertFalse(seq.singleSongMayPlay("sng_9", collectionBlack: flag, proceed: {}),
                       "a non-Black row does not play from the Black-only set")
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)
        XCTAssertTrue(seq.singleSongMayPlay("sng_1", collectionBlack: flag, proceed: {}))
    }

    // MARK: B2 — the Now Playing set's rip ids follow its origin's clean-only and Black-only rules

    /// Fails without the fix: the old rip list used the explicit file for `sng_000000000002` and kept `sng_6`.
    func testNowPlayingSetRipsTheCleanCutAndDropsTheRowWithNoCleanCut() async throws {
        let (collections, _) = try await makeCollections()
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        _ = try XCTUnwrap(collections.playNow(playlistId: pl.id))

        XCTAssertEqual(collections.ripIds(forSetlist: nowPlayingSetlistId),
                       ["sng_1", SongVariant.variantId("sng_000000000002", .clean)],
                       "the rip takes the clean cut and never the explicit file or the row with no clean cut")
    }

    /// Fails without the fix: the Now Playing set's own playlist id is not its origin, so the old rip ignored the flag.
    func testNowPlayingSetRipsNothingWhileItsBlackOnlyOriginCannotBeChecked() async throws {
        let (collections, _) = try await makeCollections()
        let pl = collections.createPlaylist("Black Crate")
        for id in ["sng_1", "sng_9"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setBlackOnly(true, forPlaylist: pl.id)
        _ = try XCTUnwrap(collections.playNow(playlistId: pl.id))
        XCTAssertEqual(collections.ripIds(forSetlist: nowPlayingSetlistId), [],
                       "no credit list loaded means fail closed: nothing is ripped from a Black-only set")
    }

    // MARK: S1 — a new queue from one crate is handed over whole, whatever the session chip says

    func testSoloCrateHandsOverTheWholeListWhileTheChipIsOn() async throws {
        let (collections, _) = try await makeCollections()
        collections.blackSessionOn = { true }
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let (ids, variants) = IntentServices.soloCrateIds(.playlist(pl.id), collections: collections)
        XCTAssertEqual(ids, ["sng_1", "sng_6"], "the crate's full list; the player applies its rules")
        XCTAssertTrue(variants.isEmpty)
    }

    // MARK: W2 — a Previously Played replay the chips refuse leaves the current song playing

    /// Fails without the fix: the replay was inserted after the current row and started.
    func testReplayingARefusedPlayedRowLeavesTheCurrentSongPlaying() async throws {
        let (collections, app) = try await makeCollections()
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let set = try XCTUnwrap(collections.playNow(playlistId: pl.id))

        let seq = makePlayer(collections, app)
        seq.play(items(of: set), sourceSetlistId: pl.id)
        let before = seq.queue.map(\.id)
        let indexBefore = seq.index
        seq.playNow(.init(id: "sng_6", title: "Get Down", artist: "Cobalt"))
        XCTAssertEqual(seq.queue.map(\.id), before, "the refused replay is not spliced in")
        XCTAssertEqual(seq.index, indexBefore, "the current song keeps playing")
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.cleanOnlyRefusedNotice)
    }

    // MARK: W3 — a Clean refusal says the clean rule, not the Black one

    /// Fails without the fix: the navigation refusal named the Black artist rule for every refused row.
    func testJumpingBackOntoAPlayedRowTheCleanChipRefusesSaysClean() async throws {
        let (collections, app) = try await makeCollections()
        let pl = collections.createPlaylist("Plain Crate")
        for id in ["sng_6", "sng_1"] { collections.addSong(id, toPlaylist: pl.id) }
        let set = try XCTUnwrap(collections.playNow(playlistId: pl.id))

        let seq = makePlayer(collections, app)
        seq.play(items(of: set), sourceSetlistId: nil)
        seq.skipNextForTests()
        XCTAssertEqual(seq.index, 1)
        seq.setCleanOnlySession(true)
        let played = try XCTUnwrap(seq.queue.first)
        seq.jumpToPlayed(uid: played.uid)
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.cleanOnlyRefusedNotice)
        XCTAssertEqual(seq.index, 1, "the refused rewind does not move the needle")
    }
}
