import XCTest
@testable import PocketDJ

/// A relaunched run gets its origin back from the durable session, so songs the listener adds later follow the
/// collection the run came from, and the black-only gate sees that collection. Driven through the real
/// `restorePersistedSessionIfIdle` (a snapshot written to a real PlaybackSessionStore file), the real store and
/// sequencer, and the same wiring PocketDJApp uses.
@MainActor
final class RelaunchOriginTests: XCTestCase {
    /// sng_c: clean primary with an explicit id. sng_e: explicit with a clean id. sng_o: like sng_c.
    private struct OriginCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Origin", "counts": { "albums": 1, "songs": 3 } },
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

    /// A mutable flag the list-loaded closures read, so a test can land the list late.
    private final class Flag { var on: Bool; init(_ on: Bool) { self.on = on } }

    private struct Rig {
        let sequencer: SetlistPlayer
        let collections: CollectionsStore
        let app: AppModel
        let credits: Flag
        let url: URL
    }

    private func tmp(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-origin-\(name)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeRig(creditsLoaded: Bool = true) async -> Rig {
        let app = AppModel(loader: OriginCatalog())
        await app.loadIfNeeded()
        let collections = CollectionsStore(fileURL: tmp("col"))
        collections.app = app
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        let burnIds = ["sng_c", "sng_e", "sng_o"].flatMap { [$0, "\($0)_clean", "\($0)_explicit"] }
        let burns = try! MixBurnFixture.burnStore(ids: burnIds, rips: rips)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let sequencer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        let credits = Flag(creditsLoaded)
        // The same wiring PocketDJApp gives the sequencer (origin, edition, relaunch, black-only).
        sequencer.originProvider = { [weak collections] in collections?.originCollection(forSourceSetlistId: $0) }
        sequencer.cleanOnlyOrigin = { [weak collections] in collections?.isCleanOnly(sourceSetlistId: $0) ?? false }
        sequencer.restoreOrigin = { [weak collections] kind, id in
            _ = collections?.restoreNowPlayingOrigin(kind: kind, id: id)
        }
        sequencer.blackOnlyOrigin = { [weak collections] in collections?.isBlackOnly(sourceSetlistId: $0) ?? false }
        sequencer.blackOnlyKeep = { id in ["sng_c", "sng_o"].contains(id) }
        sequencer.blackCreditsLoaded = { credits.on }
        sequencer.blackCatalogLoaded = { true }
        sequencer.editionDecider = { [weak app] id, clean in
            EditionPolicy.decide(song: app?.songsById[id], collectionCleanOnly: clean, preferExplicitRaw: true)
        }
        sequencer.editionDeciderActive = { true }
        sequencer.editionStampInputs = { [weak app] in (songsById: app?.songsById ?? [:], preferExplicitRaw: true) }
        return Rig(sequencer: sequencer, collections: collections, app: app, credits: credits, url: tmp("session"))
    }

    private func snapshot(origin: (kind: String, id: String)?, rows: [PlaybackSessionStore.Row],
                          index: Int = 0, blackOnly: Bool? = nil) -> PlaybackSessionStore.Snapshot {
        var snap = PlaybackSessionStore.Snapshot(
            sessionId: "run-1",
            source: .init(kind: "pocket", id: "set_now_playing", name: "Run",
                          originKind: origin?.kind, originId: origin?.id),
            queue: rows, index: index, positionMs: 0, isPlaying: false)
        snap.blackOnlySession = blackOnly
        return snap
    }

    private func row(_ id: String, title: String, artist: String, variant: String?, locked: Bool) -> PlaybackSessionStore.Row {
        PlaybackSessionStore.Row(songId: id, title: title, artist: artist, lengthMs: 200_000, repeatCount: nil,
                                 variant: variant, editionLocked: locked)
    }

    /// Writes the snapshot to a real session file and runs the real relaunch restore.
    private func relaunch(_ rig: Rig, _ snap: PlaybackSessionStore.Snapshot) {
        let store = PlaybackSessionStore(fileURL: rig.url)
        store.save(snap)
        store.flush()
        rig.sequencer.sessionStore = store
        rig.sequencer.restorePersistedSessionIfIdle()
    }

    private func listenerAdds(_ rig: Rig, _ id: String) async -> SetlistPlayer.Item? {
        let added = await rig.sequencer.prepareStamped(
            [SetlistPlayer.Item(id: id, title: "Other", artist: "Other")],
            sourceSetlistId: rig.collections.nowPlayingSetlistId)
        return added.first
    }

    // MARK: Origin round trip

    func testMixOriginRoundTripsThroughTheSessionFile() throws {
        let ref = PlaybackSessionStore.SourceRef(kind: "mix", id: "set_now_playing", name: "Mix",
                                                 originKind: PlayHistoryStore.PlaySource.mix.rawValue,
                                                 originId: "pkt_crate")
        let back = try JSONDecoder().decode(PlaybackSessionStore.SourceRef.self, from: try JSONEncoder().encode(ref))
        XCTAssertEqual(back.originKind, "mix")
        XCTAssertEqual(back.originKind.flatMap(PlayHistoryStore.PlaySource.init(rawValue:)), .mix)
        XCTAssertEqual(back.originId, "pkt_crate")
    }

    // MARK: Relaunch restores the origin

    func testRelaunchedCleanOnlyRunStaysCleanForSongsAddedLater() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Clean Pocket", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: pk.id)
        relaunch(rig, snapshot(origin: ("pocket", pk.id),
                               rows: [row("sng_e", title: "Explicit Cut", artist: "Aria", variant: "clean", locked: true)]))
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_e"])
        XCTAssertEqual(rig.collections.nowPlayingOriginId, pk.id)

        let addedOpt = await listenerAdds(rig, "sng_o")
        let added = try XCTUnwrap(addedOpt)
        XCTAssertNil(added.variant, "a song the listener adds follows the restored clean-only rule")
        XCTAssertEqual(added.editionLocked, true)
        XCTAssertNotEqual(added.editionCatalogId, "E3")
        rig.sequencer.stop()
    }

    func testRelaunchedMixHandOffKeepsItsRule() async throws {
        let rig = await makeRig()
        let crate = rig.collections.createPocket("Clean Crate", songIds: ["sng_c"])
        rig.collections.setCleanOnly(true, forPocket: crate.id)
        relaunch(rig, snapshot(origin: ("mix", crate.id),
                               rows: [row("sng_c", title: "Clean Primary", artist: "Aria", variant: nil, locked: true)]))
        XCTAssertEqual(rig.collections.originCollection(forSourceSetlistId: rig.collections.nowPlayingSetlistId)?.kind, .mix)

        let addedOpt = await listenerAdds(rig, "sng_o")
        let added = try XCTUnwrap(addedOpt)
        XCTAssertEqual(added.editionLocked, true, "the Mix crate's clean-only rule still governs additions")
        XCTAssertNotEqual(added.editionCatalogId, "E3")
        rig.sequencer.stop()
    }

    // MARK: Deleted collection, or a flag turned off since

    func testDeletedCollectionKeepsStoredLockAndAddsFollowTheCurrentRule() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Gone", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(true, forPocket: pk.id)
        rig.collections.deletePocket(pk.id)
        relaunch(rig, snapshot(origin: ("pocket", pk.id),
                               rows: [row("sng_e", title: "Explicit Cut", artist: "Aria", variant: "clean", locked: true)]))
        XCTAssertEqual(rig.sequencer.queue.first?.variant, .clean, "the stored row keeps its lock")
        XCTAssertEqual(rig.sequencer.queue.first?.editionLocked, true)

        let addedOpt = await listenerAdds(rig, "sng_o")
        let added = try XCTUnwrap(addedOpt)
        XCTAssertEqual(added.variant, .explicit, "the collection is gone, so the current rule (Prefer explicit) applies")
        XCTAssertNotEqual(added.editionLocked, true)
        rig.sequencer.stop()
    }

    func testFlagTurnedOffSinceKeepsStoredLockAndAddsFollowTheCurrentRule() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Was Clean", songIds: ["sng_c", "sng_e"])
        rig.collections.setCleanOnly(false, forPocket: pk.id)
        relaunch(rig, snapshot(origin: ("pocket", pk.id),
                               rows: [row("sng_e", title: "Explicit Cut", artist: "Aria", variant: "clean", locked: true)]))
        XCTAssertEqual(rig.sequencer.queue.first?.variant, .clean, "the stored row keeps its lock")
        XCTAssertEqual(rig.sequencer.queue.first?.editionLocked, true)

        let addedOpt = await listenerAdds(rig, "sng_o")
        let added = try XCTUnwrap(addedOpt)
        XCTAssertEqual(added.variant, .explicit, "the flag is off now, so the current rule applies")
        XCTAssertNotEqual(added.editionLocked, true)
        rig.sequencer.stop()
    }

    // MARK: A newer play is never overwritten

    func testRestoreDoesNotOverwriteAPlayStartedBeforeIt() async throws {
        let rig = await makeRig()
        let pk = rig.collections.createPocket("Relaunched", songIds: ["sng_c"])
        let pl = rig.collections.createPlaylist("Newer")
        rig.collections.addSong("sng_o", toPlaylist: pl.id)
        // A play that landed before the restore (Siri, CarPlay, the listener) owns the origin.
        rig.collections.playNow(songIds: ["sng_o"], name: "Newer", source: .playlist, originId: pl.id)
        XCTAssertFalse(rig.collections.restoreNowPlayingOrigin(kind: .pocket, id: pk.id))
        XCTAssertEqual(rig.collections.nowPlayingOriginId, pl.id)
        XCTAssertEqual(rig.collections.nowPlayingSource, .playlist)
    }

    // MARK: Black artists only with the list late

    func testBlackOnlyRelaunchHoldsEveryRowWhileTheListIsNotLoaded() async throws {
        let rig = await makeRig(creditsLoaded: false)
        relaunch(rig, snapshot(origin: nil, rows: [
            row("sng_c", title: "Clean Primary", artist: "Aria", variant: nil, locked: false),
            row("sng_e", title: "Explicit Cut", artist: "Aria", variant: nil, locked: false),
            row("sng_o", title: "Other", artist: "Other", variant: nil, locked: false),
        ], index: 0, blackOnly: true))
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c", "sng_e", "sng_o"],
                       "blind: nothing is filtered or dropped while the list is not ready")
        XCTAssertEqual(rig.sequencer.index, 0, "the run comes back held on the same row")

        // The list lands late: the held run keeps every row (the gates act at play time, not on landing).
        rig.credits.on = true
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c", "sng_e", "sng_o"], "the landing drops nothing")
        XCTAssertEqual(rig.sequencer.index, 0)
        rig.sequencer.setBlackOnlySession(false)
        rig.sequencer.stop()
    }

    func testBlackOnlyRelaunchFiltersOnceTheListIsLoaded() async throws {
        let rig = await makeRig(creditsLoaded: true)
        relaunch(rig, snapshot(origin: nil, rows: [
            row("sng_c", title: "Clean Primary", artist: "Aria", variant: nil, locked: false),
            row("sng_e", title: "Explicit Cut", artist: "Aria", variant: nil, locked: false),
            row("sng_o", title: "Other", artist: "Other", variant: nil, locked: false),
        ], index: 2, blackOnly: true))
        XCTAssertEqual(rig.sequencer.queue.map(\.id), ["sng_c", "sng_o"], "a loaded list filters the restore")
        XCTAssertEqual(rig.sequencer.index, 1, "the cursor stays on the same row (sng_o)")
        rig.sequencer.setBlackOnlySession(false)
        rig.sequencer.stop()
    }
}
