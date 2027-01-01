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
        // Fixed session seeds: a random one sometimes puts Artist 1 last in the no-signal plan already, which
        // leaves the skip nothing to move. The order rules hold for every seed; the sinking is judged over all.
        var sunk = 0.0
        for seed in UInt64(1)...8 {
            let p = makePlayer()
            let c = controller(catalog())
            c.adopt(SmartShuffleSession(id: "sss_test", startedAtMs: 1_800_000_000_000, lastActiveAtMs: 1_800_000_000_000,
                                        placeId: nil, seed: seed))
            p.smartShuffle = c
            p.restore(from: snapshot(rows: 36, index: 5))
            p.setShuffleMode(.smart)
            p.cancelPendingSmartReplanForTesting()
            func mean(_ q: [SetlistPlayer.Item], artist: String) -> Double {
                let idx = q.dropFirst(6).enumerated().filter { $0.element.artist == artist }.map { Double($0.offset) }
                return idx.reduce(0, +) / Double(max(1, idx.count))
            }
            // A baseline plan with NO signal (same session seed + salt as the next one)...
            await p.smartReplanNow(reason: "skip")
            XCTAssertEqual(p.smartLastAppliedReason, "skip")
            let before = p.queue
            let baseline = mean(before, artist: "Artist 1")
            let plansBefore = p.smartReplanCount
            // ...then a fast skip of an Artist 1 song and a re-plan: the plan MUST land and Artist 1 sinks.
            c.noteOutcome(songId: "sng_1", fraction: 0.05, skipped: true)
            await p.smartReplanNow(reason: "skip")
            XCTAssertEqual(p.smartReplanCount, plansBefore + 1, "the skip re-plan actually landed")
            let after = p.queue
            XCTAssertEqual(after.prefix(6).map(\.uid), before.prefix(6).map(\.uid), "played + current never move")
            XCTAssertEqual(Set(after.map(\.uid)), Set(before.map(\.uid)), "every source row exactly once")
            XCTAssertEqual(after.count, before.count)
            XCTAssertEqual(p.index, 5)
            sunk += mean(after, artist: "Artist 1") - baseline
        }
        XCTAssertGreaterThan(sunk, 0, "the skipped artist moved later than the no-signal plans")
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

    // MARK: review fixes — in-flight full plans, stale plans, skip-back, wrap, idle clock

    /// A factsProvider that parks for `ms` — keeps a plan "running" so a test can interleave with it.
    private func slowController(_ songs: [String: IndexSong], ms: UInt64) -> SmartShuffleController {
        let c = SmartShuffleController()
        c.clock = { 1_800_000_000_000 }
        let facts = SmartShuffleFacts(songs: songs)
        c.factsProvider = { try? await Task.sleep(nanoseconds: ms * 1_000_000); return facts }
        c.trackLookup = { facts.track(songId: $0) }
        return c
    }

    private func waitUntil(_ timeout: Double = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testARunningFullPlanIsNotDowngradedByASkipOutcome() async {
        let p = makePlayer()
        p.smartShuffle = slowController(catalog(), ms: 300)
        p.restore(from: snapshot(rows: 36, index: 5))
        p.setShuffleMode(.smart)                 // schedules the FULL "mode" plan, debounce 0
        try? await Task.sleep(nanoseconds: 100_000_000)   // the plan is now RUNNING (parked in facts)
        p.scheduleSmartReplan(reason: "listen", debounce: 0.01)   // an outcome lands mid-plan
        await waitUntil { p.smartReplanCount >= 1 }
        XCTAssertEqual(p.smartLastAppliedReason, "mode", "the outcome carried the full reason forward")
        p.setShuffleMode(.off)
    }

    func testAPendingFullPlanIsStillNotDowngraded() async {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        p.restore(from: snapshot(rows: 36, index: 5))
        p.setShuffleMode(.smart)
        p.scheduleSmartReplan(reason: "wrap", debounce: 0.2)     // a debouncing full plan
        p.scheduleSmartReplan(reason: "skip", debounce: 0.01)
        await waitUntil { p.smartReplanCount >= 1 }
        XCTAssertEqual(p.smartLastAppliedReason, "wrap")
        p.setShuffleMode(.off)
    }

    func testAStalePlanNeverWritesOverTheRowThatPlaysNow() async {
        let p = makePlayer()
        p.smartShuffle = slowController(catalog(), ms: 300)
        p.restore(from: snapshot(rows: 36, index: 5))
        p.setShuffleMode(.smart)
        p.cancelPendingSmartReplanForTesting()
        let head = p.queue.prefix(6).map(\.uid)
        let plan = Task { await p.smartReplanNow(reason: "skip") }
        try? await Task.sleep(nanoseconds: 100_000_000)   // planning (parked in facts)
        p.skipNext(); p.skipNext()                         // the cursor moves with NO outcome to cancel the plan
        XCTAssertEqual(p.index, 7)
        let playing = p.queue[7].uid
        let played = p.queue.prefix(8).map(\.uid)
        await plan.value
        XCTAssertEqual(p.queue.prefix(8).map(\.uid), played, "the plan was dropped, not applied over played / playing rows")
        XCTAssertEqual(p.queue[7].uid, playing)
        XCTAssertEqual(Array(p.queue.prefix(6).map(\.uid)), head)
        p.stop()
    }

    func testApplyRefusesAWindowThatStartsAtOrBeforeTheCurrentRow() {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        p.restore(from: snapshot(rows: 20, index: 5))
        p.setShuffleMode(.smart)
        p.cancelPendingSmartReplanForTesting()
        let ids = p.queue.map(\.uid)
        let atCurrent = Array(ids[5..<10])
        XCTAssertFalse(p.applySmartOrderForTesting(atCurrent.reversed(), window: 5..<10, expected: atCurrent),
                       "never the playing row")
        XCTAssertEqual(p.queue.map(\.uid), ids)
        let tail = Array(ids[6..<10])
        XCTAssertTrue(p.applySmartOrderForTesting(tail.reversed(), window: 6..<10, expected: tail))
        XCTAssertEqual(p.queue.map(\.uid), Array(ids[0..<6]) + tail.reversed() + Array(ids[10...]))
    }

    func testGoingBackHoldsTheSongYouLeftAsNextAcrossAReplan() async {
        let p = makePlayer()
        p.smartShuffle = controller(catalog())
        p.restore(from: snapshot(rows: 36, index: 5))
        p.setShuffleMode(.smart)
        p.cancelPendingSmartReplanForTesting()
        p.skipNext()
        let b = p.queue[p.index].uid
        p.skipPrevious()
        XCTAssertEqual(p.index, 5)
        XCTAssertEqual(p.queue[6].uid, b, "the song you went back from is next")
        XCTAssertTrue(p.queue[6].djUserNext, "and it is HELD there")
        await p.smartReplanNow(reason: "listen")
        XCTAssertEqual(p.queue[6].uid, b, "the per-track re-plan leaves it next")
        p.stop()
    }

    func testWrapDropsPlayedRecsEvenWhenSmartIsOffNow() {
        let p = makePlayer()
        var snap = snapshot(rows: 6, index: 5)
        snap.queue[1].smartRec = true
        snap.queue[3].smartRec = true
        p.restore(from: snap)
        p.setRepeatMode(.all)
        XCTAssertEqual(p.shuffleMode, .off)
        XCTAssertEqual(p.queue.filter(\.smartRec).count, 2)
        p.skipNext()                              // past the end: the repeat-all wrap
        XCTAssertEqual(p.index, 0)
        XCTAssertEqual(p.queue.filter(\.smartRec).count, 0, "played recs never replay as source rows")
        XCTAssertEqual(p.queue.count, 4)
        p.stop()
    }

    func testPausedTicksDoNotKeepTheListeningSessionAlive() {
        let p = makePlayer()
        p.restore(from: snapshot(rows: 6, index: 2))
        var audible = 0, samples = 0
        p.onAudiblePlayTick = { audible += 1 }
        p.onPositionSample = { _, _, _ in samples += 1 }
        p.positionTickForTesting(); p.positionTickForTesting()
        XCTAssertEqual(samples, 2, "the position sampler ticks regardless")
        XCTAssertEqual(audible, 0, "nothing is playing: the idle clock must not advance")
    }

    func testRecsNeverRepeatARowThatAlreadyPlayedThisRun() async {
        // The origin crate offers songs that already played earlier in the run (history).
        // Playable candidates need an appleMusicId + a streaming-capable account.
        let withAM = Dictionary(uniqueKeysWithValues: (0..<60).map { i in
            ("sng_\(i)", IndexSong(id: "sng_\(i)", albumId: nil, artist: "Artist \(i % 30)", name: "sng_\(i)",
                                  trackNumber: nil, year: nil, sentimentKeywords: nil, explicit: nil,
                                  bpm: 100 + Double(i % 7) * 5, key: nil, camelot: nil, length: nil,
                                  fileType: nil, lyricsStatus: nil, appleMusicId: "am_\(i)"))
        })
        var f = SmartShuffleFacts(songs: withAM)
        f.availability.canStreamAppleMusic = true
        let facts = f
        let c = SmartShuffleController()
        c.clock = { 1_800_000_000_000 }
        c.factsProvider = { facts }
        c.trackLookup = { facts.track(songId: $0) }
        c.recIdsProvider = { _ in (0..<12).map { "sng_\($0)" } + (40..<50).map { "sng_\($0)" } }
        let p = makePlayer()
        p.smartShuffle = c
        // 40-row playlist run, 12 rows already played (index 12), smart on.
        var snap = snapshot(rows: 40, index: 12, source: "pl_x")
        snap.source.originKind = "playlist"; snap.source.originId = "pl_x"
        p.restore(from: snap)
        p.setShuffleMode(.smart)
        p.cancelPendingSmartReplanForTesting()
        await p.smartReplanNow(reason: "mode")
        let recIds = p.queue.filter(\.smartRec).map { SongVariant.baseId($0.id) }
        XCTAssertFalse(recIds.isEmpty, "recs were sprinkled")
        XCTAssertTrue(Set(recIds).isDisjoint(with: (0..<40).map { "sng_\($0)" }), "no rec repeats a source row of this run, played or not: \(recIds)")
        p.stop()
    }

    func testPlayFactsMemoRebuildsTheBigBaselineMapOnlyWhenTheBaselineMoves() {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-smart-base-\(UUID().uuidString).json")
        let statsURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-smart-stats-\(UUID().uuidString).json")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: baseURL)
            try? FileManager.default.removeItem(at: statsURL)
            try? FileManager.default.removeItem(at: AMPlayBaselineStore.provisionalURL(for: baseURL))
        }
        let svc = PlayCountService(baseline: AMPlayBaselineStore(fileURL: baseURL), stats: PlayStatsStore(fileURL: statsURL))
        let memo = SmartPlayFactsMemo()
        var f = SmartShuffleFacts()
        memo.fill(&f, from: svc)
        XCTAssertEqual(memo.baselineRebuilds, 1)
        // Every play moves the service revision, never the baseline's: no rebuild, local play still visible.
        svc.notePlayed("sng_a", backend: .ripServer)
        svc.noteSkipped("sng_a")
        memo.fill(&f, from: svc)
        memo.fill(&f, from: svc)
        XCTAssertEqual(memo.baselineRebuilds, 1, "plays never rebuild the ~56k baseline map")
        XCTAssertGreaterThan(f.lastPlayedLocalMs["sng_a"] ?? 0, 0)
        XCTAssertEqual(f.plays["sng_a"], 1)
        XCTAssertEqual(f.skips["sng_a"], 1)
        XCTAssertEqual(f.track(songId: "sng_a").lastPlayedMs, f.lastPlayedLocalMs["sng_a"])
    }
}
