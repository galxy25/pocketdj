import XCTest
import MediaPlayer
@testable import PocketDJ

/// Smart Shuffle wired into `SetlistPlayer` (mode cycle, uid-verified tail re-plans, durable
/// session round-trip) and the SkipTracker outcome tap (pause != skip).
@MainActor
final class SmartShuffleSequencerTests: XCTestCase {

    private func makePlayer(store: PlaybackSessionStore? = nil) -> SetlistPlayer {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-smart-burns-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let burns = BurnStore(rips: rips, fileURL: url)
        let coordinator = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                              appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let p = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        p.sessionStore = store
        return p
    }

    private func makeStore() -> PlaybackSessionStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-smart-session-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return PlaybackSessionStore(fileURL: url)
    }

    private func song(_ id: String, artist: String, bpm: Double?) -> IndexSong {
        IndexSong(id: id, albumId: nil, artist: artist, name: id, trackNumber: nil, year: nil,
                  sentimentKeywords: nil, explicit: nil, bpm: bpm, key: nil, camelot: nil, length: nil,
                  fileType: nil, lyricsStatus: nil, appleMusicId: nil)
    }

    /// 6 artists x 6 songs.
    private func catalog() -> [String: IndexSong] {
        Dictionary(uniqueKeysWithValues: (0..<36).map { i in
            ("sng_\(i)", song("sng_\(i)", artist: "Artist \(i % 6)", bpm: 100 + Double(i % 6) * 8))
        })
    }

    private func controller(_ songs: [String: IndexSong], clock: @escaping () -> Double = { 1_800_000_000_000 }) -> SmartShuffleController {
        let c = SmartShuffleController()
        c.clock = clock
        let facts = SmartShuffleFacts(songs: songs)
        c.factsProvider = { facts }
        c.trackLookup = { facts.track(songId: $0) }
        return c
    }

    private func snapshot(rows: Int, index: Int, source: String = "pl_x", mode: String? = nil,
                          legacyShuffle: Bool? = nil, session: SmartShuffleSession? = nil) -> PlaybackSessionStore.Snapshot {
        PlaybackSessionStore.Snapshot(
            sessionId: "pses_t", source: .init(kind: "playlist", id: source, name: "List"),
            queue: (0..<rows).map { PlaybackSessionStore.Row(songId: "sng_\($0)", title: "t\($0)", artist: "Artist \($0 % 6)",
                                                          lengthMs: 200_000, repeatCount: nil) },
            index: index, positionMs: 0, isPlaying: false, shuffleEnabled: legacyShuffle, shuffleMode: mode,
            smartShuffle: session, updatedAt: 0)
    }

    func testModeCycleOffShuffleSmartOff() {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        p.restore(from: snapshot(rows: 20, index: 2))
        XCTAssertEqual(p.shuffleMode, .off)
        XCTAssertTrue(p.smartShuffleAvailable)
        p.cycleShuffleMode(); XCTAssertEqual(p.shuffleMode, .shuffle); XCTAssertTrue(p.shuffleEnabled)
        p.cycleShuffleMode(); XCTAssertEqual(p.shuffleMode, .smart); XCTAssertTrue(p.shuffleEnabled)
        p.cycleShuffleMode(); XCTAssertEqual(p.shuffleMode, .off); XCTAssertFalse(p.shuffleEnabled)
    }

    func testOffRestoresOrderAndDropsUnplayedRecs() {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        p.restore(from: snapshot(rows: 20, index: 2))
        let original = p.queue.map(\.uid)
        p.setShuffleMode(.smart)
        XCTAssertNotEqual(p.queue.map(\.uid), original, "tail was shuffled instantly")
        var rec = SetlistPlayer.Item(id: "sng_30", title: "Rec", artist: "R")
        rec.smartRec = true
        p.appendToQueue([rec])
        XCTAssertEqual(p.queue.count, 21)
        p.setShuffleMode(.off)
        XCTAssertEqual(p.queue.map(\.uid), original, "pre-shuffle order restored, unplayed rec dropped")
        XCTAssertFalse(p.queue.contains { $0.smartRec })
    }

    func testReplanNeverMovesPlayedOrCurrentRowsAndKeepsEveryRow() async {
        let p = makePlayer()
        let c = controller(catalog())
        p.smartShuffle = c
        p.restore(from: snapshot(rows: 36, index: 5))
        p.setShuffleMode(.smart)
        p.cancelPendingSmartReplanForTesting()
        let before = p.queue
        // A fast skip of an Artist 1 song, then a re-plan.
        c.noteOutcome(songId: "sng_1", fraction: 0.05, skipped: true)
        await p.smartReplanNow(reason: "skip")
        let after = p.queue
        XCTAssertEqual(after.prefix(6).map(\.uid), before.prefix(6).map(\.uid), "played + current never move")
        XCTAssertEqual(Set(after.map(\.uid)), Set(before.map(\.uid)), "every source row exactly once")
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(p.index, 5)
        // The skipped artist's remaining songs sit later on average than the others'.
        func mean(_ q: [SetlistPlayer.Item], artist: String) -> Double {
            let idx = q.dropFirst(6).enumerated().filter { $0.element.artist == artist }.map { Double($0.offset) }
            return idx.reduce(0, +) / Double(max(1, idx.count))
        }
        XCTAssertGreaterThan(mean(after, artist: "Artist 1"), mean(after, artist: "Artist 4") - 0.0001)
    }

    func testSmartPlayStartsSmartAndPocketWheelRunDoesNot() {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        let items = (0..<12).map { SetlistPlayer.Item(id: "sng_\($0)", title: "t\($0)", artist: "Artist \($0 % 6)") }
        p.play(items, sourceSetlistId: "pl_x", shuffleMode: .smart)
        XCTAssertEqual(p.shuffleMode, .smart)
        p.stop()
        p.play(items, sourceSetlistId: PocketWheelIds.runTag(UUID()), shuffleMode: .smart)
        XCTAssertEqual(p.shuffleMode, .off, "a Pocket Wheel run offers only off / shuffle")
        XCTAssertFalse(p.smartShuffleAvailable)
        p.cycleShuffleMode(); XCTAssertEqual(p.shuffleMode, .shuffle)
        p.cycleShuffleMode(); XCTAssertEqual(p.shuffleMode, .off, "the cycle skips smart")
        p.stop()
    }

    func testSnapshotRoundTripsModeAndSession() throws {
        let store = makeStore()
        let p = makePlayer(store: store)
        let c = controller(catalog())
        p.smartShuffle = c
        let items = (0..<12).map { SetlistPlayer.Item(id: "sng_\($0)", title: "t\($0)", artist: "Artist \($0 % 6)") }
        p.play(items, sourceSetlistId: "pl_x", shuffleMode: .smart)
        p.cancelPendingSmartReplanForTesting()
        c.noteOutcome(songId: "sng_1", fraction: 0.05, skipped: true)
        p.flushSessionSnapshotNow()
        store.flush()
        let snap = try XCTUnwrap(store.load())
        XCTAssertEqual(snap.shuffleMode, "smart")
        XCTAssertEqual(snap.shuffleEnabled, true, "the legacy boolean is still written")
        XCTAssertEqual(snap.smartShuffle?.events.count, 1)
        p.stop()

        let p2 = makePlayer()
        let c2 = controller(catalog())
        p2.smartShuffle = c2
        p2.restore(from: snap)
        XCTAssertEqual(p2.shuffleMode, .smart)
        XCTAssertEqual(c2.session?.events.count, 1, "an app relaunch inside the same session keeps its signals")
        XCTAssertEqual(c2.session?.id, snap.smartShuffle?.id)
        p2.setShuffleMode(.off)
    }

    func testExpiredSessionIsNotAdoptedOnRestore() {
        var old = SmartShuffleSession(id: "old", startedAtMs: 0, lastActiveAtMs: 1_000, placeId: nil, seed: 1)
        old.events = [.init(songId: "sng_1", atMs: 1_000, strength: -1, artistKeys: ["artist 1"], albumId: nil,
                            genre: nil, bpm: nil, camelot: nil, sentiment: [])]
        let p = makePlayer()
        let c = controller(catalog())
        p.smartShuffle = c
        p.restore(from: snapshot(rows: 8, index: 0, mode: "smart", session: old))
        XCTAssertEqual(p.shuffleMode, .smart)
        XCTAssertNil(c.session, "30+ idle minutes ended that session")
    }

    func testLegacyShuffleEnabledRestoresAsPlainShuffle() {
        let p = makePlayer()
        p.restore(from: snapshot(rows: 8, index: 0, legacyShuffle: true))
        XCTAssertEqual(p.shuffleMode, .shuffle)
        let q = makePlayer()
        q.restore(from: snapshot(rows: 8, index: 0))
        XCTAssertEqual(q.shuffleMode, .off)
    }

    func testPlaybackSessionSnapshotDecodesWithoutNewKeys() throws {
        let json = #"{"schemaVersion":1,"sessionId":"s","source":{"kind":"playlist"},"queue":[],"index":0,"positionMs":0,"isPlaying":false,"shuffleEnabled":true,"updatedAt":0}"#
        let snap = try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self, from: Data(json.utf8))
        XCTAssertNil(snap.shuffleMode); XCTAssertNil(snap.smartShuffle); XCTAssertEqual(snap.shuffleEnabled, true)
    }

    // MARK: pause != skip, natural end = listen

    private func makeHistory() -> PlayHistoryStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-smart-hist-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return PlayHistoryStore(fileURL: url)
    }

    func testPauseAndCheckpointProduceNoOutcomeButSkipAndNaturalEndDo() {
        let history = makeHistory()
        let t = SkipTracker(); t.history = history
        var outcomes: [(String, Double, Bool)] = []
        t.onOutcome = { outcomes.append(($0, $1, $2)) }
        let e1 = history.record(songId: "sng_a", context: .browser, at: 1_000)!
        t.noteTrackStarted(e1)
        t.samplePosition(songId: "sng_a", positionMs: 20_000, durationMs: 200_000)
        t.checkpoint()                       // backgrounding / stop / pause path
        t.noteTrackRestarted(songId: "sng_a") // a restart
        XCTAssertTrue(outcomes.isEmpty, "pause / checkpoint / restart report no outcome")
        // An advance-away at 10% = one skip outcome, exactly once.
        t.noteAdvanceAway(songId: "sng_a", positionMs: 20_000, durationMs: 200_000)
        t.noteAdvanceAway(songId: "sng_a", positionMs: 20_000, durationMs: 200_000)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].0, "sng_a"); XCTAssertTrue(outcomes[0].2); XCTAssertEqual(outcomes[0].1, 0.1, accuracy: 0.001)
        // Natural end of the next track: it simply runs out; the NEXT track arming reports a listen.
        let e2 = history.record(songId: "sng_b", context: .browser, at: 2_000)!
        t.noteTrackStarted(e2)
        t.samplePosition(songId: "sng_b", positionMs: 198_000, durationMs: 200_000)
        let e3 = history.record(songId: "sng_c", context: .browser, at: 3_000)!
        t.noteTrackStarted(e3)
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(outcomes[1].0, "sng_b"); XCTAssertFalse(outcomes[1].2); XCTAssertGreaterThan(outcomes[1].1, 0.9)
        // A jump away at 20% whose verdict arrives AFTER the next arm (adopt ordering): one skip, not two.
        t.samplePosition(songId: "sng_c", positionMs: 40_000, durationMs: 200_000)
        let e4 = history.record(songId: "sng_d", context: .browser, at: 4_000)!
        t.noteTrackStarted(e4)
        XCTAssertEqual(outcomes.count, 2, "an unclassified under-half track waits for its verdict")
        t.noteAdvanceAway(songId: "sng_c", positionMs: nil, durationMs: 200_000)
        XCTAssertEqual(outcomes.count, 3)
        XCTAssertEqual(outcomes[2].0, "sng_c"); XCTAssertTrue(outcomes[2].2)
    }

    // MARK: the controller's listening session (injected clock / place)

    func testControllerResetsOnIdleAndNewPlaceButNotOnNilPlace() {
        var now = 1_800_000_000_000.0
        var place: String? = "plc_home"
        let c = controller(catalog(), clock: { now })
        c.place = { place }
        c.noteOutcome(songId: "sng_1", fraction: 0.05, skipped: true)
        let first = c.session?.id
        XCTAssertEqual(c.session?.events.count, 1)
        XCTAssertEqual(c.session?.placeId, "plc_home")
        now += 10 * 60_000; place = nil                   // a trip / unknown place never resets
        c.noteOutcome(songId: "sng_2", fraction: 0.05, skipped: true)
        XCTAssertEqual(c.session?.id, first); XCTAssertEqual(c.session?.events.count, 2)
        place = "plc_work"                                // arrived somewhere new
        c.noteOutcome(songId: "sng_3", fraction: 0.05, skipped: true)
        XCTAssertNotEqual(c.session?.id, first); XCTAssertEqual(c.session?.events.count, 1)
        XCTAssertEqual(c.lastReset, .newPlace)
        let second = c.session?.id
        now += 31 * 60_000                                // 31 idle minutes
        c.noteOutcome(songId: "sng_4", fraction: 0.05, skipped: true)
        XCTAssertNotEqual(c.session?.id, second); XCTAssertEqual(c.lastReset, .idle)
    }
}
