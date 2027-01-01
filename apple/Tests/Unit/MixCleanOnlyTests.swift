import XCTest
@testable import PocketDJ

/// Mix in a clean-only crate loads the same ids its downloader fetches: an explicit song with a clean cut is
/// its `<base>_clean` file, an explicit song with none drops out, and other crates are unchanged.
@MainActor
final class MixCleanOnlyTests: XCTestCase {
    /// sng_1 clean; sng_000000000002 explicit with a distinct clean id; sng_6 explicit with no clean id.
    private struct MixCleanLoader: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Mix Crate", "counts": { "albums": 1, "songs": 4 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_1","sng_000000000002","sng_6"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_1", "albumId": "alb_1", "artist": "Aria", "name": "Neon", "length": 222000, "explicit": false },
                { "id": "sng_000000000002", "albumId": "alb_1", "artist": "Aria", "name": "Pulse", "length": 201000, "explicit": true,
                  "appleMusicId": "800000002", "appleMusicIdClean": "900000002" },
                { "id": "sng_6", "albumId": "alb_1", "artist": "Cobalt", "name": "Get Down", "length": 198000, "explicit": true },
                { "id": "pdj_p1", "albumId": "alb_1", "artist": "Listener", "name": "Own Edit", "length": 150000, "explicit": false }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private func setUpResolver(burning ids: [String]) async throws -> (MixResolver, CollectionsStore) {
        let app = AppModel(loader: MixCleanLoader())
        await app.loadIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-mixclean-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let collections = CollectionsStore(fileURL: url)
        collections.app = app
        let burns = try MixBurnFixture.burnStore(ids: ids)
        let studioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-mixclean-studio-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: studioURL) }
        let resolver = MixResolver(app: app, collections: collections, burns: burns,
                                   studio: StudioStore(fileURL: studioURL))
        return (resolver, collections)
    }

    func testCleanOnlyCrateLoadsTheCleanFileAndDropsTheExplicitOnly() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002", "sng_000000000002_clean"])
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)

        let loadables = resolver.loadables(for: .playlist(pl.id))
        XCTAssertEqual(loadables.map(\.songId), ["sng_1", "sng_000000000002_clean"],
                       "the explicit base file is never loaded; sng_6 has no clean cut and drops out")
        XCTAssertEqual(loadables.last?.title, "Pulse", "the variant keeps the base song's metadata")
    }

    func testCleanOnlyCrateWithOnlyTheExplicitBaseBurnedDoesNotLoadIt() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002"])
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)

        XCTAssertEqual(resolver.loadables(for: .playlist(pl.id)).map(\.songId), ["sng_1"],
                       "sng_000000000002's clean file is not on disk, so it is not loadable, not the explicit base")
    }

    func testCrateOutsideCleanOnlyKeepsItsBaseIds() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002"])
        let pl = collections.createPlaylist("Open Crate")
        for id in ["sng_1", "sng_000000000002"] { collections.addSong(id, toPlaylist: pl.id) }

        XCTAssertEqual(resolver.loadables(for: .playlist(pl.id)).map(\.songId), ["sng_1", "sng_000000000002"],
                       "a crate without the clean-only flag loads its base files as today")
    }

    func testCleanOnlySavedTakeLoadsItsFrozenCleanVariant() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002_clean"])
        let pl = collections.createPlaylist("Clean Take")
        for id in ["sng_1", "sng_000000000002"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let take = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "mix-clean-take"))

        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_1", "sng_000000000002_clean"],
                       "a take's frozen clean track loads its clean file, not the explicit base")
    }

    /// A take saved BEFORE its playlist was set clean-only has no variants. Once the flag is on it still loads
    /// its clean file (Mix), and Now Playing gates it clean-only through the same rule (`isCleanOnly`).
    func testPreFlagTakeLoadsItsCleanFileOnceTheParentIsCleanOnly() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002", "sng_000000000002_clean"])
        let pl = collections.createPlaylist("Old Take")
        for id in ["sng_1", "sng_000000000002", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        let take = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "pre-flag"))
        XCTAssertFalse(collections.isCleanOnly(sourceSetlistId: take.id), "the flag is off: an open take")

        collections.setCleanOnly(true, forPlaylist: pl.id)
        XCTAssertTrue(collections.isCleanOnly(sourceSetlistId: take.id), "Now Playing gates the take clean-only")
        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_1", "sng_000000000002_clean"],
                       "the explicit base sng_000000000002 (burned) never loads; sng_6 has no clean cut and drops out")
    }

    /// A take that already carries a clean variant is clean-only even if its parent flag is off.
    func testTakeWithSavedCleanVariantIsCleanOnlyWithoutTheParentFlag() async throws {
        let (resolver, collections) = try await setUpResolver(burning: [])
        _ = resolver   // keeps the AppModel alive for realize
        let pl = collections.createPlaylist("Was Clean")
        collections.addSong("sng_000000000002", toPlaylist: pl.id)
        let take = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "saved-variant"))
        XCTAssertFalse(collections.isTakeCleanOnly(take))
        var stamped = take
        stamped.tracks = stamped.tracks.map { var t = $0; t.variant = "clean"; return t }
        XCTAssertTrue(collections.isTakeCleanOnly(stamped))
    }

    /// The pure take rule: plain explicit tracks map to clean or drop, a frozen variant stays, and studio,
    /// profile and text rows are never touched.
    func testTakeRideMapsPlainTracksAndKeepsStudioProfileAndText() async throws {
        let app = AppModel(loader: MixCleanLoader())
        await app.loadIfNeeded()
        func track(_ id: String, variant: String? = nil, text: Bool = false) -> SetlistTrack {
            var t = SetlistTrack(songId: id, artist: "A", name: id, bpm: nil, camelot: nil, lengthMs: nil)
            t.variant = variant
            t.isText = text ? true : nil
            return t
        }
        let tracks = [track("sng_1"), track("sng_000000000002"), track("sng_6"), track("pdj_p1"), track("lp_s1"),
                      track("sng_6", variant: "clean"), track("note", text: true)]
        let ride = CleanOnly.takeRide(tracks, clean: true, songsById: app.songsById)
        XCTAssertEqual(ride.variants, ["sng_000000000002": .clean], "only the explicit song with a clean cut maps")
        XCTAssertEqual(ride.dropped, ["sng_6"], "the plain explicit song with no clean cut drops; a frozen one stays")
        XCTAssertEqual(CleanOnly.takeRide(tracks, clean: false, songsById: app.songsById),
                       CleanOnly.TakeRide(isCleanOnly: false, variants: [:], dropped: []), "an open take is untouched")
    }

    /// Adds a take with the given rows under its own id (the store has no public row writer; a merge appends
    /// a new setlist id as-is, and the parent playlist is already present).
    private func addTake(_ collections: CollectionsStore, from base: Setlist, id: String,
                         tracks: [SetlistTrack]) throws -> Setlist {
        var t = base
        t.id = id
        t.tracks = tracks
        _ = collections.mergeBackupCollections(pockets: [], playlists: [], setlists: [t])
        return try XCTUnwrap(collections.setlist(id))
    }

    private func explicitRow(_ t: SetlistTrack) -> SetlistTrack {
        var r = t
        r.variant = "explicit"
        return r
    }

    /// A saved `.explicit` row in a clean-only take is treated like a plain row: its clean copy, or dropped.
    /// Through Mix loading and the hand-off. The same take unchanged when it is not clean-only.
    func testSavedExplicitRowFollowsTheCleanOnlyRide() async throws {
        // sng_000000000002 has a clean copy (burned); sng_6 has none. Both are saved as explicit rows.
        let (resolver, collections) = try await setUpResolver(burning: ["sng_000000000002_clean"])
        let app = resolver.app
        let pl = collections.createPlaylist("Explicit Row")
        for id in ["sng_000000000002", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        let base = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "explicit-row"))
        let take = try addTake(collections, from: base, id: "tk_explicit",
                               tracks: base.tracks.map(explicitRow))

        // Open take: the saved explicit rows stay as saved (the explicit files are not burned here).
        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), [])
        let open = IntentServices.takeRideIds(take.id, collections: collections, app: app)
        XCTAssertEqual(open.0, ["sng_000000000002", "sng_6"])
        XCTAssertEqual(open.1, ["sng_000000000002": .explicit, "sng_6": .explicit])

        // Clean-only now: sng_000000000002 maps to its clean copy, sng_6 drops.
        collections.setCleanOnly(true, forPlaylist: pl.id)
        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_000000000002_clean"])
        let clean = IntentServices.takeRideIds(take.id, collections: collections, app: app)
        XCTAssertEqual(clean.0, ["sng_000000000002"])
        XCTAssertEqual(clean.1, ["sng_000000000002": .clean])
    }

    /// One take holding the same song twice, once plain and once as a saved `.explicit` row: the clean-only ride
    /// gives both rows the same answer, so the song plays once, as its clean copy.
    func testSameSongPlainAndExplicitInOneTakeMapsOnce() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_000000000002_clean"])
        let app = resolver.app
        let pl = collections.createPlaylist("Twice")
        collections.addSong("sng_000000000002", toPlaylist: pl.id)
        let base = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "twice"))
        let plain = base.tracks[0]
        let take = try addTake(collections, from: base, id: "tk_twice", tracks: [plain, explicitRow(plain)])
        collections.setCleanOnly(true, forPlaylist: pl.id)

        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_000000000002_clean"],
                       "the two rows resolve to one loadable")
        let hand = IntentServices.takeRideIds(take.id, collections: collections, app: app)
        XCTAssertEqual(Set(hand.0), ["sng_000000000002"], "both rows name the same song; the union dedupes by base id")
        XCTAssertEqual(hand.1, ["sng_000000000002": .clean])
    }

    private static let ariaCreditsDoc = Data("""
    { "schema": 1, "generatedAt": "2026-12-12T00:00:00Z", "credits": ["Aria"] }
    """.utf8)

    /// The id rules shared by the pocket and playlist arms: studio ("lp_") and profile ("pdj_") rows
    /// survive a clean-only crate, explicit songs map to their clean variant or drop, and Black-only
    /// composes with it in the same order as `CollectionsStore.ripIds`.
    func testCrateLoadIdsKeepsStudioAndProfileRowsUnderCleanOnly() async throws {
        let (resolver, _) = try await setUpResolver(burning: [])
        let ids = ["sng_1", "lp_s1", "sng_000000000002", "sng_6", "pdj_p1"]
        XCTAssertEqual(resolver.crateLoadIds(ids, black: false, clean: false), ids,
                       "a plain crate keeps every row, as playableIds does today")
        XCTAssertEqual(resolver.crateLoadIds(ids, black: false, clean: true),
                       ["sng_1", "lp_s1", "sng_000000000002_clean", "pdj_p1"],
                       "clean-only maps sng_000000000002 to its clean id and drops sng_6 (no clean cut); studio and profile rows stay")
    }

    func testCrateLoadIdsWithBlackOnlyAndCleanOnlyTogether() async throws {
        let (resolver, collections) = try await setUpResolver(burning: [])
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.ariaCreditsDoc))
        collections.blackCredits = credits
        let ids = ["sng_1", "lp_s1", "sng_000000000002", "sng_6", "pdj_p1"]
        XCTAssertEqual(resolver.crateLoadIds(ids, black: true, clean: true), ["sng_1", "sng_000000000002_clean"],
                       "Black-only drops the uncredited artists first (Cobalt, Listener); rows with no catalog artist "
                       + "(studio) drop here as they do today; clean-only then maps sng_000000000002 to its clean id")
    }

    /// A Pocket Wheel run (`loadables(forSongIds:)`) with Black-only on keeps the clean variant: the credit
    /// check reads the base song, so `<base>_clean` is not dropped for being absent from the catalog.
    func testForSongIdsKeepsCleanVariantUnderBlackOnly() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_000000000002_clean"])
        let credits = BlackArtistCredits()
        XCTAssertTrue(credits.apply(data: Self.ariaCreditsDoc))
        collections.blackCredits = credits
        XCTAssertEqual(resolver.loadables(forSongIds: ["sng_1", "sng_000000000002_clean", "sng_6"]).map(\.songId),
                       ["sng_1", "sng_000000000002_clean"], "sng_6 is uncredited and not burned; the clean variant survives")
    }
}
