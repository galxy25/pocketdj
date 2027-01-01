import XCTest
@testable import PocketDJ

/// The collection side of the listening filters (np-filters R2, §8.3): a collection's own flags are passed to the
/// player as the full list, and the player hides what they refuse. Each test starts from `CollectionsStore`.
@MainActor
final class NowPlayingFilterCollectionTests: XCTestCase {

    /// sng_1 plain; sng_000000000002 explicit with a clean cut; sng_6 explicit with no clean cut; sng_9 Black-listed
    /// nowhere (a plain row for the session-switch test).
    private struct CrateLoader: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Filter Crate", "counts": { "albums": 1, "songs": 4 } },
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
        let app = AppModel(loader: CrateLoader())
        await app.loadIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-npfilters-coll-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let collections = CollectionsStore(fileURL: url)
        collections.app = app
        retainedApps.append(app)   // the store holds its catalog weakly; the test case keeps it alive
        return (collections, app)
    }

    private func makePlayer(_ collections: CollectionsStore, _ app: AppModel) -> SetlistPlayer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-npfilters-coll-burn-\(UUID().uuidString).json")
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let player = PlayerEngine()
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: am)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.cleanOnlyOrigin = { id in collections.playlist(id ?? "")?.cleanOnly == true }
        seq.cleanOnlyDrop = { id in CleanOnly.isSkipped(app.songsById[id]) }
        seq.editionDecider = { id, cleanOnly in
            cleanOnly && id == "sng_000000000002"
                ? EditionPolicy.Decision(edition: .clean, reason: .collectionCleanOnly, catalogId: "sng_000000000002_clean")
                : .unchanged
        }
        return seq
    }

    /// The rows a collection hands to the player, as the detail views pass them.
    private func items(of set: Setlist) -> [SetlistPlayer.Item] {
        set.tracks.map { .init(id: $0.songId, title: $0.name, artist: $0.artist) }
    }

    // MARK: item 3: the collection passes the full list; the player hides the explicit row with no clean cut

    /// Fails if the collection drops the row itself (it then never reaches setAside, and turning the chip off has
    /// nothing to bring back).
    func testCleanCollectionHidesTheRowWithNoCleanCutAndChipOffBringsItBack() async throws {
        let (collections, app) = try await makeCollections()
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let set = try XCTUnwrap(collections.playNow(playlistId: pl.id))
        XCTAssertEqual(set.tracks.map(\.songId), ["sng_1", "sng_000000000002", "sng_6"],
                       "the collection hands over the full list")

        let seq = makePlayer(collections, app)
        seq.play(items(of: set), sourceSetlistId: pl.id)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_1", "sng_000000000002"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_6"], "the explicit row with no clean cut waits, it is not deleted")

        seq.setCleanOnlySession(false)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_1", "sng_000000000002", "sng_6"], "turning the chip off brings it back")
    }

    /// Fails if the lock the collection put on a row is not undone with the chip: the row must play its own cut again.
    func testChipOffRestoresTheOriginalEditionOfARowTheCollectionLocked() async throws {
        let (collections, app) = try await makeCollections()
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_000000000002"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let set = try XCTUnwrap(collections.playNow(playlistId: pl.id))

        let seq = makePlayer(collections, app)
        seq.play(items(of: set), sourceSetlistId: pl.id)
        XCTAssertEqual(seq.queue[1].variant, .clean, "the collection's lock puts the clean cut on the row")
        XCTAssertTrue(seq.queue[1].editionLocked)

        seq.setCleanOnlySession(false)
        XCTAssertNil(seq.queue[1].variant, "turning the chip off restores the row's own edition")
        XCTAssertFalse(seq.queue[1].editionLocked)
        XCTAssertNil(seq.queue[1].preLock)
    }

    // MARK: item 2: the collection does not read the running queue's switch when it builds a new queue

    /// Fails if `playNow` filters by the session switch (the switch is on, the collection has no flag, and the
    /// collection's rows must not vanish).
    func testCollectionBuildsItsQueueWithoutTheSessionSwitch() async throws {
        let (collections, _) = try await makeCollections()
        collections.blackSessionOn = { true }
        let pl = collections.createPlaylist("Plain Crate")
        for id in ["sng_1", "sng_9"] { collections.addSong(id, toPlaylist: pl.id) }
        let set = try XCTUnwrap(collections.playNow(playlistId: pl.id))
        XCTAssertEqual(set.tracks.map(\.songId), ["sng_1", "sng_9"],
                       "a new queue from a collection with no flag is not filtered by a switch that belongs to the old queue")
    }
}
