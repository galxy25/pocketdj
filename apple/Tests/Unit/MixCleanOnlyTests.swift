import XCTest
@testable import PocketDJ

/// Mix in a clean-only crate loads the same ids its downloader fetches: an explicit song with a clean cut is
/// its `<base>_clean` file, an explicit song with none drops out, and other crates are unchanged.
@MainActor
final class MixCleanOnlyTests: XCTestCase {
    /// sng_1 clean; sng_2 explicit with a distinct clean id; sng_6 explicit with no clean id.
    private struct MixCleanLoader: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Mix Crate", "counts": { "albums": 1, "songs": 3 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_1","sng_2","sng_6"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_1", "albumId": "alb_1", "artist": "Aria", "name": "Neon", "length": 222000, "explicit": false },
                { "id": "sng_2", "albumId": "alb_1", "artist": "Aria", "name": "Pulse", "length": 201000, "explicit": true,
                  "appleMusicId": "800000002", "appleMusicIdClean": "900000002" },
                { "id": "sng_6", "albumId": "alb_1", "artist": "Cobalt", "name": "Get Down", "length": 198000, "explicit": true }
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
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_2", "sng_2_clean"])
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_2", "sng_6"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)

        let loadables = resolver.loadables(for: .playlist(pl.id))
        XCTAssertEqual(loadables.map(\.songId), ["sng_1", "sng_2_clean"],
                       "the explicit base file is never loaded; sng_6 has no clean cut and drops out")
        XCTAssertEqual(loadables.last?.title, "Pulse", "the variant keeps the base song's metadata")
    }

    func testCleanOnlyCrateWithOnlyTheExplicitBaseBurnedDoesNotLoadIt() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_2"])
        let pl = collections.createPlaylist("Clean Crate")
        for id in ["sng_1", "sng_2"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)

        XCTAssertEqual(resolver.loadables(for: .playlist(pl.id)).map(\.songId), ["sng_1"],
                       "sng_2's clean file is not on disk, so it is not loadable, not the explicit base")
    }

    func testCrateOutsideCleanOnlyKeepsItsBaseIds() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_2"])
        let pl = collections.createPlaylist("Open Crate")
        for id in ["sng_1", "sng_2"] { collections.addSong(id, toPlaylist: pl.id) }

        XCTAssertEqual(resolver.loadables(for: .playlist(pl.id)).map(\.songId), ["sng_1", "sng_2"],
                       "a crate without the clean-only flag loads its base files as today")
    }

    func testCleanOnlySavedTakeLoadsItsFrozenCleanVariant() async throws {
        let (resolver, collections) = try await setUpResolver(burning: ["sng_1", "sng_2_clean"])
        let pl = collections.createPlaylist("Clean Take")
        for id in ["sng_1", "sng_2"] { collections.addSong(id, toPlaylist: pl.id) }
        collections.setCleanOnly(true, forPlaylist: pl.id)
        let take = try XCTUnwrap(collections.realize(playlistId: pl.id, seed: "mix-clean-take"))

        XCTAssertEqual(resolver.loadables(for: .setlist(take.id)).map(\.songId), ["sng_1", "sng_2_clean"],
                       "a take's frozen clean track loads its clean file, not the explicit base")
    }
}
