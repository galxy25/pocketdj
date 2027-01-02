import XCTest
@testable import PocketDJ

/// "Black artists only" (docs/design/black-artists-only.md): the pure rule, the exact-match credit
/// list, the schema round-trip, the collection chokepoints (incl. filter order with CleanOnly),
/// the SetlistPlayer insert/replace paths + session flag persistence, and realize's freeze.
@MainActor
final class BlackOnlyTests: XCTestCase {

    // MARK: Fixtures

    /// Songs: black artists (Jill Scott; the collab "Kendrick Lamar & SZA"), a NEAR-miss ("Kendrick Lamar"
    /// alone, not a credit), an explicit black song with a clean id and one without, and a non-black explicit.
    private struct BlackLoader: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Black Crate", "counts": { "albums": 1, "songs": 6 } },
              "albums": [ { "id": "alb_1", "artist": "Mixed", "name": "Mix", "genre": "Soul",
                            "year": 2020, "country": "US",
                            "trackList": ["sng_0000000000b1","sng_0000000000b2","sng_0000000000b3","sng_0000000000f1","sng_0000000000f2","sng_0000000000f3"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_0000000000b1", "albumId": "alb_1", "artist": "Jill Scott", "name": "Golden", "length": 200000, "explicit": false },
                { "id": "sng_0000000000b2", "albumId": "alb_1", "artist": "Kendrick Lamar & SZA", "name": "Collab", "length": 210000,
                  "explicit": true, "appleMusicId": "800000101", "appleMusicIdClean": "900000101" },
                { "id": "sng_0000000000b3", "albumId": "alb_1", "artist": "Kendrick Lamar & SZA", "name": "Dirty", "length": 220000,
                  "explicit": true },
                { "id": "sng_0000000000f1", "albumId": "alb_1", "artist": "Kendrick Lamar", "name": "Solo", "length": 230000, "explicit": false },
                { "id": "sng_0000000000f2", "albumId": "alb_1", "artist": "Cobalt", "name": "Loud", "length": 240000,
                  "explicit": true, "appleMusicId": "800000102", "appleMusicIdClean": "900000102" },
                { "id": "sng_0000000000f3", "albumId": "alb_1", "artist": "Cobalt", "name": "Quiet", "length": 250000, "explicit": false }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private static let creditsDoc = Data("""
    { "schema": 1, "generatedAt": "2026-12-12T00:00:00Z", "source": "data/artist-descent.json",
      "credits": ["Jill Scott", "Kendrick Lamar & SZA"] }
    """.utf8)

    private func appModel() async -> AppModel {
        let app = AppModel(loader: BlackLoader())
        await app.loadIfNeeded()
        return app
    }

    private func loadedCredits() -> BlackArtistCredits.Snapshot {
        BlackArtistCredits.Snapshot(names: ["Jill Scott", "Kendrick Lamar & SZA"], loaded: true)
    }

    private func store() -> CollectionsStore {
        CollectionsStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-blackonly-\(UUID().uuidString).json"))
    }

    private func song(_ id: String, _ app: AppModel) -> IndexSong? { app.songsById[id] }

    // MARK: Pure rule

    func testIsSkippedBlackAbsentUnknownAndNotLoaded() async {
        let app = await appModel()
        let creds = loadedCredits()
        // Black artist ⇒ plays.
        XCTAssertFalse(BlackOnly.isSkipped(song: song("sng_0000000000b1", app), credits: creds))
        // Absent (not on the list, incl. a plain non-black artist) ⇒ skipped.
        XCTAssertTrue(BlackOnly.isSkipped(song: song("sng_0000000000f2", app), credits: creds))
        // Unknown id (studio / profile / YouTube: no IndexSong) ⇒ skipped.
        XCTAssertTrue(BlackOnly.isSkipped(song: nil, credits: creds))
        // Credits list NOT loaded ⇒ even a black artist is skipped: the switch never fails open.
        XCTAssertTrue(BlackOnly.isSkipped(song: song("sng_0000000000b1", app), credits: .notLoaded))
    }

    func testCollabCreditMatchesExactlyOnly() async {
        let app = await appModel()
        let creds = loadedCredits()
        // The exact collab credit string matches…
        XCTAssertFalse(BlackOnly.isSkipped(song: song("sng_0000000000b2", app), credits: creds))
        // …but the lead name alone is NOT a credit (no client-side normalization: exact match only).
        XCTAssertTrue(BlackOnly.isSkipped(song: song("sng_0000000000f1", app), credits: creds))
        // A trailing-space variant is a different string and is skipped.
        var spaced = creds; spaced.names = ["Kendrick Lamar & SZA "]
        XCTAssertTrue(BlackOnly.isSkipped(song: song("sng_0000000000b2", app), credits: spaced))
    }

    func testFilterKeepsOrderAndDropsUnknownAndNonBlack() async {
        let app = await appModel()
        let ids = ["sng_0000000000f2", "sng_0000000000b1", "sng_studio_x", "sng_0000000000b2", "sng_0000000000f1"]
        XCTAssertEqual(BlackOnly.filter(ids: ids, songsById: app.songsById, credits: loadedCredits()),
                       ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(BlackOnly.filter(ids: ids, songsById: app.songsById, credits: .notLoaded), [])
    }

    /// A clean-variant id (`<base>_clean`) is judged by its BASE song: a black artist's clean copy stays,
    /// a white artist's clean copy drops. Before this, the raw id missed the catalog and the copy was refused.
    func testFilterJudgesCleanVariantIdsByTheirBaseSong() async {
        let app = await appModel()
        let ids = ["sng_0000000000f2_clean", "sng_0000000000b1_clean", "sng_0000000000b2_clean", "sng_0000000000f1_clean"]
        XCTAssertEqual(BlackOnly.filter(ids: ids, songsById: app.songsById, credits: loadedCredits()),
                       ["sng_0000000000b1_clean", "sng_0000000000b2_clean"])
        XCTAssertFalse(BlackOnly.isSkipped(song: app.songsById[SongVariant.baseId("sng_0000000000b1_clean")],
                                           credits: loadedCredits()))
    }

    func testUnresearchedCountsSongsAndDistinctArtists() async {
        let app = await appModel()
        let r = BlackOnly.unresearched(ids: ["sng_0000000000b1", "sng_0000000000f1", "sng_0000000000f2", "sng_0000000000f3", "sng_unknown"],
                                       songsById: app.songsById, credits: loadedCredits())
        XCTAssertEqual(r.songs, 3)                          // sng_0000000000f1, sng_0000000000f2, sng_0000000000f3 (unknown not counted)
        XCTAssertEqual(r.artists, ["Cobalt", "Kendrick Lamar"])
    }

    // MARK: The credit list (parsing + never fails open)

    func testCreditsDocumentInstallsSetAndRejectsGarbage() {
        let credits = BlackArtistCredits()
        XCTAssertFalse(credits.loaded)
        // An SPA HTML 200 (or any non-document) must not install anything.
        XCTAssertFalse(credits.apply(data: Data("<!doctype html><html></html>".utf8)))
        XCTAssertFalse(credits.loaded)
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        XCTAssertTrue(credits.loaded)
        XCTAssertEqual(credits.names, ["Jill Scott", "Kendrick Lamar & SZA"])
        XCTAssertEqual(credits.snapshot, BlackArtistCredits.Snapshot(names: credits.names, loaded: true))
    }

    func testEmptyCreditsListIsRejectedAndKeepsTheInstalledOne() {
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        // An empty list would unblock every song: never installed, and the good list stays in force.
        XCTAssertFalse(credits.apply(data: Data(#"{"schema":1,"generatedAt":"2026-12-13T00:00:00Z","credits":[]}"#.utf8)))
        XCTAssertEqual(credits.names, ["Jill Scott", "Kendrick Lamar & SZA"])
        XCTAssertEqual(credits.generatedAt, "2026-12-12T00:00:00Z")
    }

    func testOlderGeneratedAtIsRejectedAndNewerIsAccepted() {
        let credits = BlackArtistCredits()
        var fired = 0
        credits.onLoaded = { fired += 1 }
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))          // generatedAt 2026-12-12
        // A stale copy (older generatedAt, different names) must not roll a decision back.
        let stale = Data(#"{"schema":1,"generatedAt":"2026-12-01T00:00:00Z","credits":["Jill Scott"]}"#.utf8)
        XCTAssertFalse(credits.apply(data: stale))
        XCTAssertEqual(credits.names, ["Jill Scott", "Kendrick Lamar & SZA"])
        XCTAssertEqual(fired, 1)
        let newer = Data(#"{"schema":1,"generatedAt":"2026-12-20T00:00:00Z","credits":["Jill Scott"]}"#.utf8)
        XCTAssertTrue(credits.apply(data: newer))
        XCTAssertEqual(credits.names, ["Jill Scott"])
        XCTAssertEqual(credits.generatedAt, "2026-12-20T00:00:00Z")
        XCTAssertEqual(fired, 2)
    }

    func testMixResolverSetlistSourceGatesTheTakeByItsParentFlag() async throws {
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        let pl = s.createPlaylist("Mix Take Gate")
        for id in ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000f2"] { s.addSong(id, toPlaylist: pl.id) }
        s.setBlackOnly(true, forPlaylist: pl.id)
        let take = s.realize(playlistId: pl.id, seed: "mix-take-gate")!
        let burns = try MixBurnFixture.burnStore(ids: ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000f2"])
        let studioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-mix-take-studio-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: studioURL) }
        let resolver = MixResolver(app: app, collections: s, burns: burns, studio: StudioStore(fileURL: studioURL))

        // Parent flag on: the non-black Cobalt song never loads from the take; the collab does (credit confirmed).
        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_0000000000b1", "sng_0000000000b2"])
        // Parent flag off: the take plays every song again.
        s.setBlackOnly(false, forPlaylist: pl.id)
        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000f2"])
    }

    // MARK: Toolbar toggle binding (the same path as the ⋯ menu switch)

    func testToolbarBindingFlipsTheStoredFlagForPlaylistAndPocket() {
        let s = store()
        let pl = s.createPlaylist("Set")
        let pk = s.createPocket("Crate")
        let plScope = BlackOnlyCollectionItems.Scope.playlist(pl.id)
        let pkScope = BlackOnlyCollectionItems.Scope.pocket(pk.id)

        let plBinding = plScope.binding(s)
        XCTAssertFalse(plBinding.wrappedValue)
        plBinding.wrappedValue = true                          // the toolbar toggle flips it on
        XCTAssertEqual(s.playlist(pl.id)?.blackOnly, true)
        XCTAssertTrue(plScope.isOn(s))
        plBinding.wrappedValue = false                         // and off again: nil, never false
        XCTAssertNil(s.playlist(pl.id)?.blackOnly)
        XCTAssertFalse(plScope.isOn(s))

        let pkBinding = pkScope.binding(s)
        pkBinding.wrappedValue = true
        XCTAssertEqual(s.pocket(pk.id)?.blackOnly, true)
        XCTAssertTrue(pkScope.isOn(s))
        // The menu switch and the toolbar toggle read the same flag.
        XCTAssertEqual(pkScope.isOn(s), pkBinding.wrappedValue)
    }

    // MARK: Schema (additive-optional, no version bump)

    func testSchemaRoundTripAndOldDocDecodesNil() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-blackonly-rt-\(UUID().uuidString).json")
        let s1 = CollectionsStore(fileURL: url)
        let pl = s1.createPlaylist("Set")
        let pk = s1.createPocket("Crate")
        XCTAssertNil(s1.playlist(pl.id)?.blackOnly)           // untouched ⇒ nil (bytes unchanged)
        s1.setBlackOnly(true, forPlaylist: pl.id)
        s1.setBlackOnly(true, forPocket: pk.id)
        s1.flushDocumentNow()
        let s2 = CollectionsStore(fileURL: url)
        XCTAssertEqual(s2.playlist(pl.id)?.blackOnly, true)
        XCTAssertEqual(s2.pocket(pk.id)?.blackOnly, true)
        s2.setBlackOnly(false, forPlaylist: pl.id)            // OFF stores nil, never false
        XCTAssertNil(s2.playlist(pl.id)?.blackOnly)

        // The export carries it like cleanOnly (the Codable struct rides whole; only amPlaylistId is stripped).
        s2.setBlackOnly(true, forPocket: pk.id)
        XCTAssertEqual(s2.pocket(pk.id)?.strippedForExport.blackOnly, true)

        // An OLD document (no blackOnly key) decodes to nil, and the document version is unchanged.
        let old = """
        { "schemaVersion": 7, "pockets": [
            { "id": "pkt_old", "name": "Old", "songIds": [], "albumIds": [], "childPocketIds": [],
              "createdAt": 0, "updatedAt": 0 } ],
          "playlists": [
            { "id": "pls_old", "name": "Old", "sequences": [], "createdAt": 0, "updatedAt": 0 } ] }
        """
        let doc = try CollectionsCodec.decode(Data(old.utf8))
        XCTAssertNil(doc.pockets.first?.blackOnly)
        XCTAssertNil(doc.playlists.first?.blackOnly)
    }

    // MARK: Chokepoints + filter order with CleanOnly

    /// The Mix engine's black gate calls `collections.blackOnlyFiltered([id], on:)` (PocketDJApp `mix.blackGate`).
    /// Through that real chokepoint, a black artist's `<base>_clean` copy stays and a white artist's is refused.
    func testBlackGateKeepsTheCleanCopyOfABlackArtistThroughTheChokepoint() async {
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        XCTAssertEqual(s.blackOnlyFiltered(["sng_0000000000b2_clean"], on: true), ["sng_0000000000b2_clean"])
        XCTAssertEqual(s.blackOnlyFiltered(["sng_0000000000f1_clean"], on: true), [])
        XCTAssertEqual(s.blackOnlyFiltered(["sng_0000000000f1_clean"], on: false), ["sng_0000000000f1_clean"], "no gate, no drop")
    }

    func testPlayNowHandsOverTheFullListAndRipIdsStillFilter() async {
        let app = await appModel()
        let s = store(); s.app = app
        let pl = s.createPlaylist("Black Set")
        for id in ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b3", "sng_0000000000f2", "sng_0000000000f1"] { s.addSong(id, toPlaylist: pl.id) }

        // The collection hands over the full list whatever its flags (np-filters R2). The player hides the refused rows
        // (NowPlayingFilterCollectionTests), so no filter runs here.
        s.setBlackOnly(true, forPlaylist: pl.id)
        XCTAssertEqual(s.playNow(playlistId: pl.id)?.tracks.map(\.songId),
                       ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b3", "sng_0000000000f2", "sng_0000000000f1"])
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        s.setCleanOnly(true, forPlaylist: pl.id)
        XCTAssertEqual(s.playNow(playlistId: pl.id)?.tracks.count, 5)

        // The ripped set still follows the chain: black first, then the CleanOnly variant ids.

        // ripIds follow the same chain (black first, then the CleanOnly variant ids).
        XCTAssertEqual(s.ripIds(forPlaylist: pl.id), ["sng_0000000000b1", "sng_0000000000b2_clean"])
        // The CSV/Storage-facing songIds is untouched by the toggle.
        XCTAssertEqual(s.songIds(forPlaylist: pl.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b3", "sng_0000000000f2", "sng_0000000000f1"])
    }

    func testPlayNowPocketAndIsBlackOnlyOrigin() async {
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        let pk = s.createPocket("Crate")
        for id in ["sng_0000000000b1", "sng_0000000000f2"] { s.addSong(id, toPocket: pk.id) }
        XCTAssertEqual(s.playNow(pocketId: pk.id)?.tracks.map(\.songId), ["sng_0000000000b1", "sng_0000000000f2"])
        s.setBlackOnly(true, forPocket: pk.id)
        // The full list again: the player hides f2 for this run (NowPlayingFilterCollectionTests).
        XCTAssertEqual(s.playNow(pocketId: pk.id)?.tracks.map(\.songId), ["sng_0000000000b1", "sng_0000000000f2"])
        // The origin seam: a run from this pocket is black-only.
        XCTAssertFalse(s.isBlackOnly(sourceSetlistId: nil))                   // no run ⇒ no origin
        XCTAssertEqual(s.blackOnlyFiltered(["sng_0000000000b1", "sng_0000000000f2"], on: false), ["sng_0000000000b1", "sng_0000000000f2"])
        XCTAssertEqual(s.blackOnlyFiltered(["sng_0000000000b1", "sng_0000000000f2"], on: true), ["sng_0000000000b1"])
    }

    func testRealizeKeepsEveryTrackAndTheTakeFollowsTheParentFlag() async {
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        let pl = s.createPlaylist("Freeze")
        for id in ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2"] { s.addSong(id, toPlaylist: pl.id) }
        s.setBlackOnly(true, forPlaylist: pl.id)
        let set = s.realize(playlistId: pl.id, seed: "fixed")
        // Nothing is dropped at save: a song the list confirms later must come back on the next Play.
        XCTAssertEqual(set?.tracks.map(\.songId), ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2"])
        // The take resolves to its parent playlist's flag at play, queue and rip time.
        XCTAssertTrue(s.isBlackOnly(sourceSetlistId: set?.id))
        XCTAssertEqual(s.playableIds(forSetlist: set!.id), ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(s.ripIds(forSetlist: set!.id), ["sng_0000000000b1", "sng_0000000000b2"])
        // Flip the parent's switch off: the take is no longer gated by it.
        s.setBlackOnly(false, forPlaylist: pl.id)
        XCTAssertFalse(s.isBlackOnly(sourceSetlistId: set?.id))
        XCTAssertEqual(s.setlist(set!.id)?.tracks.map(\.songId), ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2"])
    }

    /// A saved take of a black-only playlist keeps every song. The gate runs at play. A song whose artist
    /// is unconfirmed stays gated until the list confirms it; a non-black song stays gated throughout.
    func testSavedTakeGatedAtPlayAndComesBackWhenCreditsLand() async {
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Data(#"{"schema":1,"credits":["Jill Scott"]}"#.utf8)))
        s.blackCredits = credits
        let pl = s.createPlaylist("Take Gate")
        for id in ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000f2"] { s.addSong(id, toPlaylist: pl.id) }
        s.setBlackOnly(true, forPlaylist: pl.id)
        let take = s.realize(playlistId: pl.id, seed: "take-gate")
        XCTAssertEqual(take?.tracks.map(\.songId), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000f2"])

        let seq = makeSequencer()
        seq.blackOnlyOrigin = { s.isBlackOnly(sourceSetlistId: $0) }
        seq.blackOnlyKeep = { id in !BlackOnly.isSkipped(song: app.songsById[id], credits: credits.snapshot) }
        let items = take!.tracks.map { item($0.songId) }

        // Unconfirmed artist (Kendrick Lamar & SZA) and the non-black Cobalt: both gated at play.
        seq.play(items, sourceSetlistId: take!.id)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1"])
        seq.stop()

        // The list confirms the collab: that song now passes; the non-black song is still gated.
        XCTAssertTrue(credits.apply(data: Data(#"{"schema":1,"credits":["Jill Scott","Kendrick Lamar & SZA"]}"#.utf8)))
        seq.play(items, sourceSetlistId: take!.id)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
    }

    // MARK: SetlistPlayer: session flag, origin seam, insert + replace paths

    private func makeSequencer() -> SetlistPlayer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-blackonly-burn-\(UUID().uuidString).json")
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let player = PlayerEngine()
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: am)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        // The keep test over the loaded fixture list, as the app wires it.
        seq.blackOnlyKeep = { [creds = loadedCredits()] id in
            !BlackOnly.isSkipped(song: Self.keepSongs[id], credits: creds)
        }
        return seq
    }

    /// Artist facts for the keep test (mirrors BlackLoader without a catalog round trip).
    private static let keepSongs: [String: IndexSong] = {
        func s(_ id: String, _ artist: String) -> IndexSong {
            let json = #"{"id":"\#(id)","albumId":"alb_1","artist":"\#(artist)","name":"N","length":1000}"#
            return try! JSONDecoder().decode(IndexSong.self, from: Data(json.utf8))
        }
        return ["sng_0000000000b1": s("sng_0000000000b1", "Jill Scott"), "sng_0000000000b2": s("sng_0000000000b2", "Kendrick Lamar & SZA"),
                "sng_0000000000b3": s("sng_0000000000b3", "Kendrick Lamar & SZA"),
                "sng_0000000000f1": s("sng_0000000000f1", "Kendrick Lamar"), "sng_0000000000f2": s("sng_0000000000f2", "Cobalt"),
                "sng_0000000000f3": s("sng_0000000000f3", "Cobalt")]
    }()

    private func item(_ id: String) -> SetlistPlayer.Item { .init(id: id, title: id, artist: "A") }

    func testPlayDropsNonBlackWhenOriginOn() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2"), item("sng_0000000000b1")])                       // switch OFF: both play
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b1"])
        seq.stop()
        // The ORIGIN seam (a playlist that saves the flag) drops at play.
        seq.blackOnlyOrigin = { _ in true }
        seq.play([item("sng_0000000000f2"), item("sng_0000000000b2")], sourceSetlistId: "pls_origin")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b2"])
    }

    /// A chip turned on for a queue that is playing trims the upcoming rows only; the current row plays on.
    func testChipOnTrimsOnlyTheUpcomingRowsOfAPlayingQueue() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2"), item("sng_0000000000f3"), item("sng_0000000000b1")])
        seq.setBlackOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b1"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f3"])
    }

    func testInsertPathsDropWhenSessionFlagOn() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2")])
        seq.setBlackOnlySession(true)
        seq.appendToQueue([item("sng_0000000000f2"), item("sng_0000000000f3")])               // all non-black: nothing added
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
        seq.appendToQueue([item("sng_0000000000f2"), item("sng_0000000000b1")])              // only the black one lands
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b1"])
        seq.insertNextInQueue([item("sng_0000000000f1")])
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b1"])
        seq.insertRandomInQueue([item("sng_0000000000f3"), item("sng_0000000000b2")], slot: { $0.lowerBound })
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b2", "sng_0000000000b1"])
        seq.insertNextInQueue([item("sng_0000000000b2")])
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b2", "sng_0000000000b2", "sng_0000000000b1"])
    }

    func testReplacePathsDropNonBlackReplacements() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2"), item("sng_0000000000b1")])
        seq.setBlackOnlySession(true)
        let uid = seq.queue[1].uid
        // A non-black replacement is never taken (the filter runs before the protection rules).
        _ = seq.replaceUpcoming([uid: item("sng_0000000000f2")], removing: [])
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b1"])
        seq.replaceUpcomingSegment(count: 1, with: [item("sng_0000000000f2"), item("sng_0000000000b2")])
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2", "sng_0000000000b1"])
    }

    func testTurningSessionOnTrimsUpcomingOnly() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2"), item("sng_0000000000b1"), item("sng_0000000000f1"), item("sng_0000000000b2"), item("sng_0000000000f3")])
        // The current row (sng_0000000000f2, index 0) finishes; only the UPCOMING non-black rows go.
        seq.setBlackOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertTrue(seq.blackOnlySession)
    }

    /// The chips are a choice about the queue that is playing (np-filters §3.1): a new Play clears them, and a
    /// toggle while nothing plays does nothing.
    func testSessionChoiceIsClearedByANewPlayAndIgnoredWhileIdle() {
        let seq = makeSequencer()
        seq.setBlackOnlySession(true)                                   // idle: no-op
        XCTAssertNil(seq.blackOnlyChoice)
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2")])
        seq.setBlackOnlySession(true)
        XCTAssertTrue(seq.blackOnlySession)
        seq.play([item("sng_0000000000b1")])                            // a new queue
        XCTAssertNil(seq.blackOnlyChoice, "the new session starts with the chip off")
        XCTAssertFalse(seq.blackOnlySession)
    }

    /// The snapshot carries both choices as optional fields. An OLD snapshot without them decodes to nil; an old
    /// `blackOnlySession: true` maps to `.on` for the one restored session.
    func testSnapshotFieldCodecAndOldSnapshotDecodesOff() throws {
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_bo", source: .init(kind: "playlist", id: "pls_bo", name: "Black"),
            queue: [.init(songId: "sng_0000000000b1", title: "Golden", artist: "Jill Scott", lengthMs: 200_000, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, blackOnlyChoice: .on, cleanOnlyChoice: .off, updatedAt: 0)
        let roundTrip = try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self, from: JSONEncoder().encode(snap))
        XCTAssertEqual(roundTrip.blackOnlyChoice, .on)
        XCTAssertEqual(roundTrip.cleanOnlyChoice, .off)

        var dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snap)) as! [String: Any]
        dict.removeValue(forKey: "blackOnlyChoice")
        dict.removeValue(forKey: "cleanOnlyChoice")
        let old = try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self,
                                           from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertNil(old.blackOnlyChoice)
        XCTAssertNil(old.cleanOnlyChoice)

        let seq = makeSequencer()
        seq.restore(from: snap)
        XCTAssertEqual(seq.blackOnlyChoice, .on, "the restore keeps the session's choice")
        XCTAssertEqual(seq.cleanOnlyChoice, .off)
    }

    // MARK: Notices, bounded wait, album/intent gating, rewind

    func testSingleGateRefusedPostsNoticeAndNotLoadedWaitsThenProceedsOnlyIfItLands() async {
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        var proceeded = false
        // Loaded list, not black ⇒ refused with the notice.
        XCTAssertFalse(seq.singleSongMayPlay("sng_0000000000f2") { proceeded = true })
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)

        // List not loaded ⇒ the not-loaded notice, then the bounded wait. A list that lands in time
        // proceeds with a black song.
        var landed = false
        seq.blackCreditsLoaded = { landed }
        seq.awaitBlackCredits = { _ in landed = true; return true }   // the list lands within the bound
        XCTAssertFalse(seq.singleSongMayPlay("sng_0000000000b1") { proceeded = true })
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyNotListedNotice)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(proceeded)

        // A list that never lands in the bound ⇒ nothing plays, the notice stays.
        proceeded = false
        landed = false
        seq.awaitBlackCredits = { _ in false }
        XCTAssertFalse(seq.singleSongMayPlay("sng_0000000000b1") { proceeded = true })
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(proceeded)
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyNotListedNotice)
    }

    func testBlackCreditsAwaitLoadedIsBoundedAndCacheFirst() async {
        let credits = BlackArtistCredits()
        // Nothing cached and no network: the bounded wait gives up (false), without blocking.
        let started = Date()
        let landed = await credits.awaitLoaded(timeout: 0.2)
        XCTAssertFalse(landed)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        // Already loaded ⇒ immediate true.
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        let again = await credits.awaitLoaded(timeout: 3)
        XCTAssertTrue(again)
    }

    func testAlbumPlayIsFilteredByTheSessionGate() async {
        // An album's tracks reach the player through the store's playNow and the sequencer's play gate.
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        let set = s.playNow(songIds: ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2", "sng_0000000000f1"], name: "Album", source: .album)
        let items = (set?.tracks ?? []).map { SetlistPlayer.Item(id: $0.songId, title: $0.name, artist: $0.artist) }
        seq.play(items, sourceSetlistId: nil)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
    }

    func testIntentSongPlayIsGated() async {
        // The Siri / CarPlay single-song path: playNow(songIds: [id]) then the sequencer's play.
        let app = await appModel()
        let s = store(); s.app = app
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        s.blackCredits = credits
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        let set = s.playNow(songIds: ["sng_0000000000f2"], name: "Loud", source: .browser)
        seq.play((set?.tracks ?? []).map { SetlistPlayer.Item(id: $0.songId, title: $0.name, artist: $0.artist) })
        XCTAssertTrue(seq.queue.isEmpty)
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)
    }

    func testRewindNeverLandsOnARefusedRow() {
        // Played rows: [b1, w2(played), b2(current)]. The switch goes ON mid-run.
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000b2")])
        seq.skipNext(); seq.skipNext()
        XCTAssertEqual(seq.index, 2)
        seq.setBlackOnlySession(true)
        // Jump back onto the played, non-black w2: refused, the cursor stays.
        seq.jumpToPlayed(uid: seq.queue[1].uid)
        XCTAssertEqual(seq.index, 2)
        // ⏮ from b2 would land on w2 (refused): it walks back to b1.
        seq.skipPrevious()
        XCTAssertEqual(seq.index, 0)
    }

    func testPlayNowOnARefusedRowLeavesTheOrderAlone() {
        let seq = makeSequencer()
        seq.blackOnlyKeep = { _ in true }
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2"), item("sng_0000000000f2")])
        seq.setBlackOnlySession(true)
        // The rule starts refusing the last row without a re-apply, so the row is still upcoming.
        seq.blackOnlyKeep = { $0 != "sng_0000000000f2" }
        let order = seq.queue.map(\.uid)
        XCTAssertEqual(order.count, 3)
        seq.playUpcomingNow(uid: order[2])
        XCTAssertEqual(seq.queue.map(\.uid), order)
        XCTAssertEqual(seq.index, 0)
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)
    }

    // MARK: Gate on direct plays, the OFF re-decide, not-loaded, restore

    func testSingleSongPlayRefusedWhenSessionOnUnlessBlack() {
        let seq = makeSequencer()
        XCTAssertFalse(seq.refusesSingleSongPlay(songId: "sng_0000000000f2"))   // switch off: nothing refused
        seq.blackOnlyOrigin = { _ in true }
        XCTAssertTrue(seq.refusesSingleSongPlay(songId: "sng_0000000000f2"))    // not black: refused
        XCTAssertTrue(seq.refusesSingleSongPlay(songId: "sng_unknown")) // unknown id: refused
        XCTAssertFalse(seq.refusesSingleSongPlay(songId: "sng_0000000000b1"))   // black: allowed
    }

    func testOffIsAStrictNoOpUnderCleanOnlyOrigin() {
        // Black OFF re-decides the upcoming rows under the rules still in force. The clean-only playlist's rule
        // still refuses the explicit black song with no clean cut (sng_0000000000b3): it waits set aside.
        let seq = makeSequencer()
        seq.cleanOnlyOrigin = { $0 == "pls_clean" }
        seq.cleanOnlyDrop = { $0 == "sng_0000000000b3" }
        seq.blackOnlyOrigin = { _ in true }
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2"), item("sng_0000000000b3")], sourceSetlistId: "pls_clean")
        // The clean rule of the new queue's own collection sets the refused row aside at play (np-filters R2).
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000b3"])
        seq.setBlackOnlySession(false)                                       // OFF: the Black chip only
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000b3"])

        // Control: a non-clean-only run keeps sng_0000000000b3 when the switch goes off.
        let plain = makeSequencer()
        plain.cleanOnlyDrop = { $0 == "sng_0000000000b3" }
        plain.blackOnlyOrigin = { _ in true }
        plain.play([item("sng_0000000000b1"), item("sng_0000000000b3")], sourceSetlistId: "pls_plain")
        plain.setBlackOnlySession(false)
        XCTAssertEqual(plain.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b3"])
    }

    func testNotLoadedFailsClosedAndListLandingRedecides() {
        let seq = makeSequencer()
        // The list hasn't loaded: a black-only run plays nothing, and every single play is refused.
        seq.blackOnlyKeep = { id in !BlackOnly.isSkipped(song: Self.keepSongs[id], credits: .notLoaded) }
        seq.blackOnlyOrigin = { _ in true }
        XCTAssertTrue(seq.refusesSingleSongPlay(songId: "sng_0000000000b1"))
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2")])
        XCTAssertTrue(seq.queue.isEmpty)

        // The list landing fires the hook (the app re-decides the running queue from it).
        let credits = BlackArtistCredits()
        var fired = false
        credits.onLoaded = { fired = true }
        XCTAssertFalse(fired)
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        XCTAssertTrue(fired)
    }

    /// A four-row snapshot for the blind hold tests (non-black rows interleaved with black ones).
    private static func blindSnapshot() -> PlaybackSessionStore.Snapshot {
        PlaybackSessionStore.Snapshot(
            sessionId: "pses_hold", source: .init(kind: "playlist", id: "pls_hold", name: "H"),
            queue: [.init(songId: "sng_0000000000f2", title: "Loud", artist: "Cobalt", lengthMs: 240_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b1", title: "Golden", artist: "Jill Scott", lengthMs: 200_000, repeatCount: nil),
                    .init(songId: "sng_0000000000f1", title: "Solo", artist: "Kendrick Lamar", lengthMs: 230_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b2", title: "Collab", artist: "Kendrick Lamar & SZA", lengthMs: 210_000, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
    }

    /// Blind hold: ▶ while the list is still loading never sounds; it holds, and the list landing resumes
    /// it through the one start guard (the ▶ intent is what allows the resume).
    func testBlindHoldWhileListLoadingResumesWhenListLands() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)   // keep the run live without resolving audio
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        var loaded = false
        seq.blackCreditsLoaded = { loaded }
        seq.blackOnlyOrigin = { _ in true }
        seq.restore(from: Self.blindSnapshot())   // blind restore: whole queue held, not filtered
        XCTAssertTrue(seq.isHeldForResume)
        seq.resumeFromHold()                      // ▶ while blind: the start guard holds, nothing sounds
        await settle()
        XCTAssertTrue(seq.blindHeld, "an unloaded list holds the row; nothing sounds")
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyNotListedNotice)
        loaded = true
        seq.reapplySessionGatesToUpcoming()       // the list landed: the held row resumes via the guard
        XCTAssertFalse(seq.blindHeld)
    }

    /// Remote ▶ (lock screen / CarPlay / headphones) while held routes to the same hold/resume path.
    func testRemotePlayWhileHeldRoutesThroughStartGuard() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)   // keep the run live without resolving audio
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        var loaded = false
        seq.blackCreditsLoaded = { loaded }
        seq.blackOnlyOrigin = { _ in true }
        seq.restore(from: Self.blindSnapshot())
        seq.resumeFromHold()
        await settle()
        XCTAssertTrue(seq.blindHeld)
        // Still unloaded: ▶ is handled but must re-hold, never sound.
        XCTAssertTrue(seq.routeListenerPlayPause(.setPlaying(true)))
        await settle()
        XCTAssertTrue(seq.blindHeld, "▶ while the list is unloaded re-holds")
        loaded = true
        XCTAssertTrue(seq.routeListenerPlayPause(.setPlaying(true)))
        XCTAssertFalse(seq.blindHeld, "▶ with the list landed leaves the hold")
    }

    /// Blind ON then OFF: the hold clears and rows are startable again (no stale hold, no filter).
    func testBlindOnThenOffRowsPlayAgain() {
        // The Black chip belongs to a RUNNING queue (np-filters R1): start one with the list loaded, then the list drops.
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        var loaded = true
        seq.blackCreditsLoaded = { loaded }
        seq.blackOnlyKeep = { _ in true }
        seq.play([item("sng_0000000000f1"), item("sng_0000000000f2")], sourceSetlistId: "pls_black")
        loaded = false
        seq.blackOnlyKeep = { _ in false }
        XCTAssertFalse(seq.mayStartRow(0))
        seq.setBlackOnlySession(false)
        XCTAssertFalse(seq.blindHeld)
        XCTAssertTrue(seq.mayStartRow(0), "OFF: every row may start regardless of the list")
        loaded = true
        XCTAssertTrue(seq.mayStartRow(0))
    }

    /// OFF regression: with the switch off the predicate is a no-op and no hold can form.
    func testOffPredicateIsNoOpAndNeverHolds() {
        let seq = makeSequencer()
        seq.blackCreditsLoaded = { false }
        seq.blackOnlyKeep = { _ in false }
        seq.play([item("sng_0000000000f1"), item("sng_0000000000f2")])
        XCTAssertTrue(seq.mayStartRow(0))
        XCTAssertTrue(seq.mayStartRow(1))
        XCTAssertFalse(seq.blindHeld)
        XCTAssertNil(seq.playbackNotice)
    }

    /// READINESS: a blind toggle ON never trims the running queue (nothing is filtered or dropped blind).
    func testBlindToggleOnDoesNotTrimTheQueue() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        var loaded = true
        seq.blackCreditsLoaded = { loaded }
        seq.play([item("sng_0000000000f1"), item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000b2")])   // switch OFF
        await settle()
        loaded = false                                       // readiness drops
        seq.setBlackOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f1", "sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2"], "blind: no trim")
    }

    /// A restore while blind keeps the whole queue HELD (no filter); the landing re-decides and trims.
    func testBlindRestoreKeepsWholeQueueHeldAndTrimsOnLanding() {
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_blind", source: .init(kind: "playlist", id: "pls_blind", name: "B"),
            queue: [.init(songId: "sng_0000000000f2", title: "Loud", artist: "Cobalt", lengthMs: 240_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b1", title: "Golden", artist: "Jill Scott", lengthMs: 200_000, repeatCount: nil),
                    .init(songId: "sng_0000000000f1", title: "Solo", artist: "Kendrick Lamar", lengthMs: 230_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b2", title: "Collab", artist: "Kendrick Lamar & SZA", lengthMs: 210_000, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
        let seq = makeSequencer()
        var loaded = false
        seq.blackCreditsLoaded = { loaded }
        seq.blackOnlyOrigin = { _ in true }
        seq.restore(from: snap)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b1", "sng_0000000000f1", "sng_0000000000b2"], "blind restore: not filtered")
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertFalse(seq.blindHeld, "a restore hold never auto-starts audio")
        loaded = true
        seq.reapplySessionGatesToUpcoming()
        // The held row (sng_0000000000f2) is ruled out: the cursor moves to the first black row; the tail is trimmed.
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(seq.index, 1)
        XCTAssertFalse(seq.blindHeld)
    }

    /// The start index maps through the filter: a dropped row before the requested start shifts it.
    func testPlayStartIndexMapsThroughTheFilter() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        seq.blackCreditsLoaded = { true }
        seq.blackOnlyOrigin = { _ in true }
        seq.play([item("sng_0000000000f1"), item("sng_0000000000f2"), item("sng_0000000000b1")], startIndex: 2)
        await settle()
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1"])
        XCTAssertEqual(seq.index, 0, "requested row is the first kept row")
    }

    /// A blind ⏭ refuses and keeps the cursor: the sounding row keeps playing, nothing moves.
    func testBlindSkipNextRefusesAndKeepsTheCursor() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        var loaded = true
        seq.blackCreditsLoaded = { loaded }
        seq.blackOnlyOrigin = { _ in true }
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2")])
        await settle()
        loaded = false
        seq.skipNext()
        await settle()
        XCTAssertEqual(seq.index, 0, "blind ⏭ never moves the cursor")
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyNotListedNotice)
    }

    /// The one collection predicate: session switch OR crate flag; blind fails closed.
    func testCollectionPredicateAppliesSessionOrCrateAndFailsClosedWhenBlind() async {
        let app = await appModel()
        let credits = BlackArtistCredits()
        let store = store()
        store.app = app
        store.blackCredits = credits
        let ids = ["sng_0000000000b1", "sng_0000000000f1", "sng_0000000000f2"]
        var session = false
        store.blackSessionOn = { session }
        XCTAssertEqual(store.blackOnlyFiltered(ids, on: false), ids, "switch and crate both off: untouched")
        session = true
        XCTAssertEqual(store.blackOnlyFiltered(ids, on: false), [], "blind (credits not loaded): nothing kept")
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        XCTAssertEqual(store.blackOnlyFiltered(ids, on: false),
                       BlackOnly.filter(ids: ids, songsById: app.songsById, credits: credits.snapshot),
                       "switch on, loaded: the shared filter")
        session = false
        XCTAssertEqual(store.blackOnlyFiltered(ids, on: true),
                       BlackOnly.filter(ids: ids, songsById: app.songsById, credits: credits.snapshot),
                       "crate flag alone applies the same filter")
    }

    // MARK: Round 2 — Mix gate, row flags, banner-facing refusal, blind play intent

    private func makeMix() -> MixEngine {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-blackonly-mix-\(UUID().uuidString).json")
        return MixEngine(burns: BurnStore(rips: rips, fileURL: url))
    }

    private func mixItem(_ id: String, origin: String? = nil) -> MixEngine.AutoMixItem {
        .init(loadable: MixLoadable(songId: id, title: id, artist: "A", bpm: nil, camelot: nil, key: nil,
                                    albumId: nil, lengthMs: 180_000),
              durationMs: 180_000, originCollectionId: origin)
    }

    /// OFF parity: an unloaded list with the switch OFF never blocks the Mix (probe inactive, next row loads).
    func testMixOffWithCreditsUnloadedIsUnblocked() {
        let mix = makeMix()
        mix.blackSessionOn = { false }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { true }
        mix.blackGate = { _, _ in false }
        mix.setAutoQueueForTesting([mixItem("sng_0000000000f1"), mixItem("sng_0000000000f2")])
        let probe = mix.blackProbeForTesting(origin: nil)
        XCTAssertFalse(probe.active)
        XCTAssertFalse(probe.blind)
        XCTAssertFalse(mix.blackBlindGlobal, "remote skip / play not refused with the switch OFF")
        XCTAssertEqual(mix.nextUnplayedForTesting(), 0, "the next deck may load")
    }

    /// Switch ON while blind: the Mix holds everything (no next deck, remote refused).
    func testMixBlindWithSwitchOnHoldsEverything() {
        let mix = makeMix()
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { true }
        mix.blackGate = { _, _ in true }
        mix.setAutoQueueForTesting([mixItem("sng_0000000000f1")])
        let probe = mix.blackProbeForTesting(origin: nil)
        XCTAssertTrue(probe.active)
        XCTAssertTrue(probe.blind)
        XCTAssertTrue(mix.blackBlindGlobal)
        XCTAssertNil(mix.nextUnplayedForTesting())
    }

    /// A crate flag alone gates only ITS rows; a row from an unflagged collection stays free.
    func testMixCrateFlagGatesOnlyFlaggedRows() {
        let mix = makeMix()
        mix.blackSessionOn = { false }
        mix.blackCrateFlagged = { $0 == "pls_black" }
        mix.blackBlind = { false }
        mix.blackGate = { id, _ in id != "sng_0000000000f1" }
        mix.setAutoQueueForTesting([mixItem("sng_0000000000f1", origin: "pls_black"), mixItem("sng_0000000000f2", origin: "pls_plain")])
        XCTAssertEqual(mix.nextUnplayedForTesting(), 1, "the flagged w1 is refused; the unflagged w2 loads")
    }

    /// A mid-Mix switch flip drops UNPLAYED upcoming rows the gate refuses (the sounding deck is not in the queue here).
    func testMixReapplyDropsRefusedUpcomingRows() {
        let mix = makeMix()
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { false }
        mix.blackGate = { id, _ in id != "sng_0000000000f1" }
        mix.setAutoQueueForTesting([mixItem("sng_0000000000f2"), mixItem("sng_0000000000f1"), mixItem("sng_0000000000b1")])
        mix.reapplyBlackGateToUpcoming()
        XCTAssertEqual(mix.autoQueueIdsForTesting, ["sng_0000000000f2", "sng_0000000000b1"])
    }

    /// Blind: a Mix re-decide drops nothing (the landing does it).
    func testMixReapplyIsInertWhileBlind() {
        let mix = makeMix()
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { true }
        mix.blackGate = { id, _ in id != "sng_0000000000f1" }
        mix.setAutoQueueForTesting([mixItem("sng_0000000000f2"), mixItem("sng_0000000000f1")])
        mix.reapplyBlackGateToUpcoming()
        XCTAssertEqual(mix.autoQueueIdsForTesting, ["sng_0000000000f2", "sng_0000000000f1"])
    }

    /// A row from a FLAGGED collection honours that flag on its own ▶ (Collections), even with the switch OFF.
    func testSingleSongGateHonoursTheRowsCollectionFlag() {
        let seq = makeSequencer()
        seq.blackCreditsLoaded = { true }
        seq.blackCatalogLoaded = { true }
        seq.setBlackOnlySession(false)
        var proceeded = false
        XCTAssertTrue(seq.singleSongMayPlay("sng_0000000000f1", proceed: { proceeded = true }), "OFF, no flag: untouched")
        XCTAssertFalse(seq.singleSongMayPlay("sng_0000000000f1", collectionBlack: true, proceed: { proceeded = true }))
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)
        XCTAssertTrue(seq.singleSongMayPlay("sng_0000000000b1", collectionBlack: true, proceed: {}), "a black row passes")
        XCTAssertFalse(proceeded)
    }

    /// An explicit play while blind records the listener's intent, so the list landing may start it.
    func testExplicitPlayWhileBlindRequestsTheStart() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        seq.blackCatalogLoaded = { false }          // catalog empty: blind (credits are loaded, so play isn't deferred)
        seq.play([item("sng_0000000000b1"), item("sng_0000000000b2")])
        await settle()
        XCTAssertTrue(seq.blindHeld)
        XCTAssertTrue(seq.blindPlayRequested, "an explicit play is the listener's request")
        seq.blackCatalogLoaded = { true }
        seq.reapplySessionGatesToUpcoming()
        XCTAssertFalse(seq.blindHeld, "the landing starts the requested hold")
    }

    /// A crate flag turned OFF releases a blind hold (the gate is gone).
    func testCrateFlagOffReleasesBlindHold() async {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        var flagged = true
        seq.blackOnlyOrigin = { _ in flagged }
        seq.blackCatalogLoaded = { false }
        seq.play([item("sng_0000000000b1")], sourceSetlistId: "pls_flag")
        await settle()
        XCTAssertTrue(seq.blindHeld)
        flagged = false
        seq.reapplySessionGatesToUpcoming()
        XCTAssertFalse(seq.blindHeld)
    }

    /// A Mix started while blind is HELD: nothing starts, and the landing runs it through the gate.
    func testMixStartWhileBlindIsHeldAndLandingRunsItGated() {
        let mix = makeMix()
        var blind = true
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { blind }
        mix.blackGate = { id, _ in id != "sng_0000000000f1" }
        mix.startAutoMix([mixItem("sng_0000000000f1")], shuffled: false, lead: 15, fade: 3)
        XCTAssertFalse(mix.autoMixing, "blind: the start is held")
        XCTAssertEqual(mix.autoQueueCountForTesting, 0, "blind: nothing is queued or ejected yet")
        blind = false
        mix.reapplyBlackGateToUpcoming()           // the list landed: the held start runs, re-gated
        XCTAssertFalse(mix.autoMixing, "the only row is refused: nothing starts")
        XCTAssertEqual(mix.autoQueueCountForTesting, 0, "a refused row never claims a deck")
    }

    /// With the gate active and not blind, refused rows never claim a deck (the start filters them out).
    func testMixStartDropsRefusedRowsBeforeAnyDeckClaimsThem() {
        let mix = makeMix()
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { false }
        mix.blackGate = { id, _ in id == "sng_0000000000b1" }
        mix.startAutoMix([mixItem("sng_0000000000f1"), mixItem("sng_0000000000f2")], shuffled: false, lead: 15, fade: 3)
        XCTAssertFalse(mix.autoMixing)
        XCTAssertEqual(mix.autoQueueCountForTesting, 0)
    }

    /// A lock-screen ⏸ suspends a running Auto-DJ. A credits landing must NOT restart it: only a lock-screen ▶
    /// that the blind gate actually held back is owed a resume, and this ⏸ never was.
    func testLockScreenPauseStaysPausedAcrossCreditsLanding() throws {
        let mix = MixEngine(burns: try MixBurnFixture.burnStore(ids: ["sng_0000000000f1", "sng_0000000000f2"]))
        mix.ensureEngine()
        try XCTSkipUnless(mix.isReady, "no audio device on this test host")
        var blind = false
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { blind }
        mix.blackGate = { _, _ in true }
        mix.startAutoMix([mixItem("sng_0000000000f1"), mixItem("sng_0000000000f2")], shuffled: false, lead: 15, fade: 3)
        XCTAssertTrue(mix.autoMixing)
        mix.remotePause()                                  // lock-screen ⏸
        XCTAssertTrue(mix.autoPaused)
        blind = true
        mix.reapplyBlackGateToUpcoming()                   // credits go unloaded mid-pause
        blind = false
        mix.reapplyBlackGateToUpcoming()                   // the credits landing
        XCTAssertTrue(mix.autoPaused, "a landing never restarts a lock-screen pause")
        XCTAssertFalse(mix.isPlaying(.a), "the audio stays paused")
        mix.teardown()
    }

    /// A start held while blind is superseded by a later start: when the hold would land after crate B is
    /// playing, crate A must never replace it.
    func testLaterStartSupersedesHeldStart() throws {
        let mix = MixEngine(burns: try MixBurnFixture.burnStore(ids: ["sng_0000000000f1", "sng_0000000000f2"]))
        var blind = true
        mix.blackSessionOn = { true }
        mix.blackCrateFlagged = { _ in false }
        mix.blackBlind = { blind }
        mix.blackGate = { _, _ in true }
        mix.startAutoMix([mixItem("sng_0000000000f1")], shuffled: false, lead: 15, fade: 3)     // crate A: held
        XCTAssertEqual(mix.autoQueueCountForTesting, 0, "A is held, not queued")
        blind = false
        mix.startAutoMix([mixItem("sng_0000000000f2")], shuffled: false, lead: 15, fade: 3)     // crate B starts
        XCTAssertEqual(mix.autoQueueIdsForTesting, ["sng_0000000000f2"])
        mix.reapplyBlackGateToUpcoming()                   // the landing must not replay A
        XCTAssertEqual(mix.autoQueueIdsForTesting, ["sng_0000000000f2"], "a held start A never replaces B")
    }

    /// Settle queued main-actor work (the play/start Tasks) before asserting.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testRestoreAppliesBlackGateToLockedAndPlainRows() {
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { _ in true }
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_r", source: .init(kind: "playlist", id: "pls_r", name: "R"),
            queue: [.init(songId: "sng_0000000000f2", title: "Loud", artist: "Cobalt", lengthMs: 240_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b1", title: "Golden", artist: "Jill Scott", lengthMs: 200_000, repeatCount: nil),
                    .init(songId: "sng_0000000000f1", title: "Solo", artist: "Kendrick Lamar", lengthMs: 230_000, repeatCount: nil),
                    .init(songId: "sng_0000000000b2", title: "Collab", artist: "Kendrick Lamar & SZA", lengthMs: 210_000, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
        let restored = makeSequencer()
        restored.blackOnlyOrigin = { _ in true }
        restored.restore(from: snap)
        XCTAssertEqual(restored.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(restored.index, 0)
    }

    // MARK: Foreground refresh: throttle (injected clock) and onLoaded only on a real change

    /// A fresh credit store on a unique URL (no cache leaks between tests), a scripted session, and a clock
    /// the test moves by hand.
    private func makeRefreshable(clock: @escaping () -> Date) -> BlackArtistCredits {
        BlackCreditsStub.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BlackCreditsStub.self]
        let url = URL(string: "https://credits-\(UUID().uuidString).test/black-artist-credits.json")!
        return BlackArtistCredits(url: url, session: URLSession(configuration: config), now: clock)
    }

    func testRefreshIfStaleSkipsInsideTenMinutesAndRunsAfter() async {
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        let credits = makeRefreshable(clock: { t })
        BlackCreditsStub.body = Self.creditsDoc
        await credits.load()                                  // launch: unconditional
        XCTAssertEqual(BlackCreditsStub.hits, 1)
        XCTAssertEqual(credits.lastAttemptAt, t)

        t = t.addingTimeInterval(9 * 60)                       // 9 min: inside the window
        await credits.refreshIfStale()
        XCTAssertEqual(BlackCreditsStub.hits, 1, "a foreground inside 10 min must not hit the network")

        t = t.addingTimeInterval(2 * 60)                       // 11 min since the last attempt
        await credits.refreshIfStale()
        XCTAssertEqual(BlackCreditsStub.hits, 2)
        XCTAssertEqual(credits.lastAttemptAt, t)
    }

    func testLaunchLoadIsNeverThrottled() async {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let credits = makeRefreshable(clock: { t })
        BlackCreditsStub.body = Self.creditsDoc
        await credits.load()
        await credits.load()                                   // same instant: a direct load still goes out
        XCTAssertEqual(BlackCreditsStub.hits, 2)
    }

    func testOnLoadedFiresOnFirstInstallAndOnlyOnNameChange() {
        let credits = BlackArtistCredits()
        var fired = 0
        credits.onLoaded = { fired += 1 }
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))
        XCTAssertEqual(fired, 1, "first install fires")
        XCTAssertTrue(credits.apply(data: Self.creditsDoc))    // identical list (a 200 with the same names)
        XCTAssertEqual(fired, 1, "an identical list must not re-decide the queue")
        let grown = Data(#"{"schema":1,"credits":["Jill Scott","Kendrick Lamar & SZA","Erykah Badu"]}"#.utf8)
        XCTAssertTrue(credits.apply(data: grown))
        XCTAssertEqual(fired, 2, "a changed name set fires")
        XCTAssertTrue(credits.apply(data: grown))
        XCTAssertEqual(fired, 2)
        XCTAssertEqual(credits.names.count, 3)
    }

    func testForegroundRefreshOfAnIdenticalListDoesNotRedecide() async {
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        let credits = makeRefreshable(clock: { t })
        BlackCreditsStub.body = Self.creditsDoc
        var fired = 0
        credits.onLoaded = { fired += 1 }
        await credits.load()                                   // launch: first install fires once
        XCTAssertEqual(fired, 1)
        t = t.addingTimeInterval(11 * 60)
        await credits.refreshIfStale()                         // foreground: same list back from the server
        XCTAssertEqual(BlackCreditsStub.hits, 2)
        XCTAssertEqual(fired, 1, "a refresh that changes nothing must not fire onLoaded")
    }

    // MARK: 304 keeps the cached list; a future generatedAt is ignored

    func testNotModifiedKeepsTheCachedListAcrossARelaunch() async {
        BlackCreditsStub.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BlackCreditsStub.self]
        let url = URL(string: "https://credits-\(UUID().uuidString).test/black-artist-credits.json")!
        let session = URLSession(configuration: config)
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let first = BlackArtistCredits(url: url, session: session, now: { t })
        BlackCreditsStub.body = Self.creditsDoc
        await first.load()                                     // 200: installs and writes the cache
        XCTAssertEqual(first.names, ["Jill Scott", "Kendrick Lamar & SZA"])

        // A new session (a relaunch) with the server answering 304: the cached list must stay installed.
        BlackCreditsStub.status = 304
        BlackCreditsStub.body = Data()
        var fired = 0
        let relaunched = BlackArtistCredits(url: url, session: session, now: { t })
        relaunched.onLoaded = { fired += 1 }
        await relaunched.load()
        XCTAssertEqual(BlackCreditsStub.hits, 2)
        XCTAssertTrue(relaunched.loaded, "a 304 must keep the cached list loaded")
        XCTAssertEqual(relaunched.names, ["Jill Scott", "Kendrick Lamar & SZA"], "a 304 must not clear the names")
        XCTAssertEqual(fired, 1, "the cached list installs once at launch; the 304 itself fires nothing")
    }

    func testFutureGeneratedAtOnTheNewListIsIgnored() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)      // 2027-01-15T08:00:00Z
        let credits = BlackArtistCredits(now: { now })
        let future = Data(#"{"schema":1,"generatedAt":"2027-01-15T08:30:00Z","credits":["Jill Scott"]}"#.utf8)
        XCTAssertTrue(credits.apply(data: future), "a fast-clock list must still install")
        XCTAssertTrue(credits.loaded)
        XCTAssertNil(credits.generatedAt, "a future generatedAt is ignored, not stored")
        // The installed list must not block a correct, older list: the future date was never stored.
        let correct = Data(#"{"schema":1,"generatedAt":"2027-01-14T00:00:00Z","credits":["Jill Scott","Erykah Badu"]}"#.utf8)
        XCTAssertTrue(credits.apply(data: correct), "a correct list must not be locked out by a future date")
        XCTAssertEqual(credits.names, ["Jill Scott", "Erykah Badu"])
    }

    func testFutureGeneratedAtOnTheCachedListDoesNotLockOutTheNewOne() async {
        BlackCreditsStub.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BlackCreditsStub.self]
        let url = URL(string: "https://credits-\(UUID().uuidString).test/black-artist-credits.json")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)      // 2027-01-15T08:00:00Z
        // The cache holds a list stamped 30 minutes in the future (a device whose clock ran fast when it was written).
        CatalogService.writeCache(Data(#"{"schema":1,"generatedAt":"2027-01-15T08:30:00Z","credits":["Jill Scott"]}"#.utf8),
                                  for: url)
        BlackCreditsStub.body = Data(#"{"schema":1,"generatedAt":"2027-01-14T00:00:00Z","credits":["Erykah Badu"]}"#.utf8)
        let credits = BlackArtistCredits(url: url, session: URLSession(configuration: config), now: { now })
        await credits.load()
        XCTAssertEqual(credits.names, ["Erykah Badu"], "an older-but-valid list must replace a cached future-stamped list")
    }
}

/// Scripted server for the credit list: a fixed status/body per test and a hit counter.
private final class BlackCreditsStub: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var hits = 0
    nonisolated(unsafe) static var status = 200
    static func reset() { body = Data(); hits = 0; status = 200 }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        BlackCreditsStub.hits += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: BlackCreditsStub.status, httpVersion: nil,
                                       headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if BlackCreditsStub.status != 304 { client?.urlProtocol(self, didLoad: BlackCreditsStub.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A URLProtocol that fails every request: the rip/Apple paths these tests touch never reach the network.
final class NoNetProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
