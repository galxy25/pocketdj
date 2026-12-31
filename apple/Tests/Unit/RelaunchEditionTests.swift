import XCTest
@testable import PocketDJ

/// The Now Playing set rebuilt from the live queue keeps each row's edition (variant and lock), and a
/// History rewind replays its collection's origin so a clean-only collection stays clean. Driven through the
/// real store, sequencer, and `IntentServices.playSongIds`, with the sequencer wired as PocketDJApp wires it.
@MainActor
final class RelaunchEditionTests: XCTestCase {
    /// sng_c: clean primary with an explicit id. sng_e: explicit with a clean id.
    private struct RestoreCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Restore", "counts": { "albums": 1, "songs": 2 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_c","sng_e"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_c", "albumId": "alb_1", "artist": "Aria", "name": "Clean Primary", "length": 200000,
                  "explicit": false, "appleMusicId": "C1", "appleMusicIdExplicit": "E1" },
                { "id": "sng_e", "albumId": "alb_1", "artist": "Aria", "name": "Explicit Cut", "length": 201000,
                  "explicit": true, "appleMusicId": "E2", "appleMusicIdClean": "C2" }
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

    private func tmp(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-restore-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeRig() async -> Rig {
        let app = AppModel(loader: RestoreCatalog())
        await app.loadIfNeeded()
        let collections = CollectionsStore(fileURL: tmp("col"))
        collections.app = app
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID())")!)
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        // Every base and variant id is burned so the playable filter keeps each row.
        let burnIds = ["sng_c", "sng_e"].flatMap { [$0, "\($0)_clean", "\($0)_explicit"] }
        let burns = try! MixBurnFixture.burnStore(ids: burnIds, rips: rips)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let sequencer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        sequencer.cleanOnlyOrigin = { [weak collections] in collections?.isCleanOnly(sourceSetlistId: $0) ?? false }
        sequencer.originProvider = { [weak collections] in collections?.originCollection(forSourceSetlistId: $0) }
        setPreferExplicit(true, on: sequencer, app: app)
        let services = IntentServices(app: app, settings: settings, collections: collections,
                                      setlistPlayer: sequencer, mix: MixEngine(burns: burns), burns: burns,
                                      studio: StudioStore(fileURL: tmp("studio")), rips: rips,
                                      favorites: FavoritesStore(fileURL: tmp("fav")))
        return Rig(services: services, sequencer: sequencer, collections: collections, app: app)
    }

    /// The global "Prefer explicit" tri-state as PocketDJApp feeds it: `on` is true, false is OFF.
    private func setPreferExplicit(_ on: Bool, on sequencer: SetlistPlayer, app: AppModel) {
        sequencer.editionDecider = { id, clean in
            EditionPolicy.decide(song: app.songsById[id], collectionCleanOnly: clean, preferExplicitRaw: on)
        }
        sequencer.editionDeciderActive = { true }
        sequencer.editionStampInputs = { (songsById: app.songsById, preferExplicitRaw: on) }
    }

    private func row(_ queue: [SetlistPlayer.Item], _ id: String) -> SetlistPlayer.Item? {
        queue.first { $0.id == id }
    }

    // MARK: Item 2: the materialized set keeps each row's edition

    func testMaterializedSetPlaysItsCleanRowsWithPreferExplicitOff() async {
        let rig = await makeRig()
        // A clean-only run's live queue: sng_e plays its clean copy and is locked.
        let queue: [(id: String, title: String, artist: String, lengthMs: Int?, repeatCount: Int?,
                     variant: SongVariant?, editionLocked: Bool)] = [
            (id: "sng_c", title: "Clean Primary", artist: "Aria", lengthMs: 200_000, repeatCount: nil,
             variant: nil, editionLocked: false),
            (id: "sng_e", title: "Explicit Cut", artist: "Aria", lengthMs: 201_000, repeatCount: nil,
             variant: .clean, editionLocked: true),
        ]
        let set = rig.collections.materializeNowPlayingSetlist(name: "Friday", queue: queue)
        XCTAssertEqual(set?.tracks.last?.songVariant, .clean, "the row keeps its clean variant")
        XCTAssertEqual(set?.tracks.last?.editionLocked, true, "the row keeps its lock")

        // Play the set from the set view with "Prefer explicit" OFF: the clean row stays clean.
        setPreferExplicit(false, on: rig.sequencer, app: rig.app)
        rig.sequencer.play(IntentServices.items(set?.tracks ?? []), sourceSetlistId: rig.collections.nowPlayingSetlistId)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_e")?.variant, .clean,
                       "a materialized clean row must not replay as the explicit cut")
        XCTAssertEqual(row(rig.sequencer.queue, "sng_e")?.editionLocked, true)
        rig.sequencer.stop()
    }

    /// A "Prefer explicit" queue row carries `.explicit` but is NOT locked. Storing that variant would pin
    /// the set to the explicit cut for good, so the materialized row must store neither variant nor lock,
    /// and the set must follow the listener's preference after it is turned off.
    func testUnlockedExplicitQueueRowStoresNoEditionAndFollowsThePreference() async {
        let rig = await makeRig()
        setPreferExplicit(true, on: rig.sequencer, app: rig.app)
        let queue: [(id: String, title: String, artist: String, lengthMs: Int?, repeatCount: Int?,
                     variant: SongVariant?, editionLocked: Bool)] = [
            (id: "sng_e", title: "Explicit Cut", artist: "Aria", lengthMs: 201_000, repeatCount: nil,
             variant: .explicit, editionLocked: false),
        ]
        let set = rig.collections.materializeNowPlayingSetlist(name: "Ordinary", queue: queue)
        let track = set?.tracks.first
        XCTAssertNil(track?.songVariant, "an unlocked explicit pick stores no variant")
        XCTAssertEqual(track?.editionLocked, nil, "an unlocked row stores no lock")
        XCTAssertEqual(track?.playsLocked, false)

        setPreferExplicit(false, on: rig.sequencer, app: rig.app)
        rig.sequencer.play(IntentServices.items(set?.tracks ?? []), sourceSetlistId: rig.collections.nowPlayingSetlistId)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_e")?.variant, .clean,
                       "with the preference off, the set follows it to the clean copy")
        rig.sequencer.stop()
    }

    /// A locked row keeps both its variant and its lock, including a locked row with no variant.
    func testLockedRowsKeepTheirVariantAndLock() async {
        let rig = await makeRig()
        let queue: [(id: String, title: String, artist: String, lengthMs: Int?, repeatCount: Int?,
                     variant: SongVariant?, editionLocked: Bool)] = [
            (id: "sng_c", title: "Clean Primary", artist: "Aria", lengthMs: 200_000, repeatCount: nil,
             variant: nil, editionLocked: true),
            (id: "sng_e", title: "Explicit Cut", artist: "Aria", lengthMs: 201_000, repeatCount: nil,
             variant: .clean, editionLocked: true),
        ]
        let set = rig.collections.materializeNowPlayingSetlist(name: "Locked", queue: queue)
        XCTAssertNil(set?.tracks.first?.songVariant)
        XCTAssertEqual(set?.tracks.first?.editionLocked, true)
        XCTAssertEqual(set?.tracks.first?.playsLocked, true)
        XCTAssertEqual(set?.tracks.last?.songVariant, .clean)
        XCTAssertEqual(set?.tracks.last?.editionLocked, true)
        XCTAssertEqual(set?.tracks.last?.playsLocked, true)
    }

    // MARK: Item 3: a History rewind replays its collection's origin

    func testRewindReplayOfACleanOnlyPocketStaysClean() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: pk.id)
        XCTAssertTrue(rig.collections.collectionExists(pk.id))

        // The rewind's replay: base ids plus the event's collection origin.
        try await rig.services.playSongIds(["sng_c", "sng_e"], name: "Clean Pocket",
                                           source: .pocket, originId: pk.id)
        XCTAssertEqual(rig.collections.nowPlayingOriginId, pk.id)
        XCTAssertEqual(row(rig.sequencer.queue, "sng_e")?.variant, .clean,
                       "a rewound clean-only pocket replays its clean copy")
        XCTAssertEqual(row(rig.sequencer.queue, "sng_e")?.editionLocked, true)
        rig.sequencer.stop()
    }

    func testRewindWithADeletedCollectionPlaysAsBefore() async throws {
        let rig = await makeRig()
        // The event's origin id names a collection that no longer exists: the view drops it, so the
        // replay carries no origin and plays the explicit cut as it did before this change.
        XCTAssertFalse(rig.collections.collectionExists("pkt_gone"))
        try await rig.services.playSongIds(["sng_c", "sng_e"], name: "History", source: .pocket, originId: nil)
        XCTAssertNil(rig.collections.nowPlayingOriginId)
        // sng_e has no explicit edition id, so it plays its base cut: no variant is carried.
        XCTAssertNil(row(rig.sequencer.queue, "sng_e")?.variant)
        rig.sequencer.stop()
    }
}
