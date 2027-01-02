import XCTest
@testable import PocketDJ

/// np-dj-vibe §1.2 — reading the room: what is read, and how the set answers it.
@MainActor
final class RoomReadTests: XCTestCase {
    typealias C = DJSetPlanner.Candidate

    private func exitPlay(_ left: Double, kind: PerformanceTransitionKind = .skip, at: Int64 = 0) -> PerformancePlay {
        PerformancePlay(id: UUID().uuidString, songId: "s", baseSongId: "s", startedAt: at, sessionId: "x",
                        endReason: .skipped, events: [], heard: [],
                        transition: TransitionRecord(kind: kind, atMs: 0, secondsLeft: left, settingsAtExit: .neutral))
    }

    private func event(_ strength: Double, at: Double, song: String = "s", skipped: Bool? = nil)
        -> SmartShuffleSession.Event {
        SmartShuffleSession.Event(songId: song, atMs: at, strength: strength, artistKeys: [], albumId: nil,
                                  genre: nil, bpm: nil, camelot: nil, sentiment: [], skipped: skipped)
    }

    // BREAK: in `exitHabit`, return the mean of `left` instead of the fullest bucket.
    func testExitHabitIsTheMostHeldBucketNeverAMean() {
        let plays = [10, 11, 12, 13, 14, 40, 40, 40].map { exitPlay($0) }
        XCTAssertEqual(RoomReader.exitHabit(plays), 10)
        let tie = (0..<4).map { exitPlay(10, at: Int64($0)) } + (0..<4).map { exitPlay(30, at: Int64(10 + $0)) }
        XCTAssertEqual(RoomReader.exitHabit(tie), 30, "the newest play breaks a tie")
    }

    // BREAK: in RoomRead.swift set `minHabitExits = 7`.
    func testUnderEightExitsThereIsNoHabit() {
        let seven = (0..<7).map { _ in exitPlay(10) }
        XCTAssertNil(RoomReader.exitHabit(seven))
        XCTAssertNil(RoomReader.exitHabit(seven + [exitPlay(10, kind: .djMix), exitPlay(10, kind: .natural),
                                                   exitPlay(100)]),
                     "the DJ's own mixes and a song dropped early are not exits")
        XCTAssertEqual(RoomReader.exitHabit(seven + [exitPlay(10, kind: .djSkip)]), 10)
    }

    // BREAK: in `RoomReader.read`, change `lowers.count >= 2` to `lowers.count >= 1`.
    func testVolumeStepsAreOneTurnAndDownNeedsTwo() {
        let now = 100_000.0
        func read(_ moves: [VolumeMove]) -> RoomRead {
            RoomReader.read(events: [], volume: moves, habits: [], nowMs: now)
        }
        let oneDown = read([VolumeMove(atMs: 1_000, delta: -0.06), VolumeMove(atMs: 2_000, delta: -0.06)])
        XCTAssertEqual(oneDown.lowersAtMs.count, 1)
        XCTAssertEqual(oneDown.energyBias, 0)
        let twoDowns = read([VolumeMove(atMs: 1_000, delta: -0.1), VolumeMove(atMs: 60_000, delta: -0.1)])
        XCTAssertLessThan(twoDowns.energyBias, 0)
        XCTAssertGreaterThan(read([VolumeMove(atMs: now, delta: 0.1)]).energyBias, 0)
        XCTAssertTrue(read([VolumeMove(atMs: 1_000, delta: 0.1), VolumeMove(atMs: 2_000, delta: -0.1)]).raisesAtMs.isEmpty)
    }

    // BREAK: in `RoomReader.read`, make `decay` return 1.
    func testSignalsDecay() {
        let up = [VolumeMove(atMs: 0, delta: 0.1)]
        XCTAssertEqual(RoomReader.read(events: [], volume: up, habits: [], nowMs: 0).energyBias, 0.5, accuracy: 1e-9)
        XCTAssertEqual(RoomReader.read(events: [], volume: up, habits: [], nowMs: 30 * 60_000).energyBias, 0.25,
                       accuracy: 1e-9)
    }

    // BREAK: in `RoomReader.read`, change `where e.skipped == true` to `where e.strength < 0`.
    func testSkipsAreRealOnesAndOncePerSong() {
        let events = [event(-1, at: 1, song: "a"),                    // a 👎
                      event(-1, at: 2, song: "a", skipped: true),     // then ⏭ on it
                      event(-0.6, at: 3, song: "a", skipped: true),
                      event(-1, at: 4, song: "b")]                    // a 👎 elsewhere
        XCTAssertEqual(RoomReader.read(events: events, volume: [], habits: [], nowMs: 5).skipsAtMs, [3])
    }

    // BREAK: in `exitHabit`, drop `p.djExitPlanned != true, p.djMode != true || p.djExitPlanned != nil,`.
    func testPlaysDJModePlannedToLeaveAreNotTheListenersHabit() throws {
        func plays(dj: Bool?, planned: Bool?) -> [PerformancePlay] {
            (0..<8).map { _ in
                var p = exitPlay(12)
                (p.djMode, p.djExitPlanned) = (dj, planned)
                return p
            }
        }
        XCTAssertEqual(RoomReader.exitHabit(plays(dj: true, planned: false)), 10)
        XCTAssertEqual(RoomReader.exitHabit(plays(dj: nil, planned: nil)), 10, "not a DJ Mode play")
        XCTAssertNil(RoomReader.exitHabit(plays(dj: true, planned: true)))
        XCTAssertNil(RoomReader.exitHabit(plays(dj: true, planned: nil)), "from before the field")
        let old = try JSONDecoder().decode(PerformancePlay.self, from: Data(#"{"id":"x","djMode":true}"#.utf8))
        XCTAssertNil(old.djExitPlanned)
        XCTAssertNil(old.audibleEndMs)
    }

    // BREAK: in `exitHabit`, use `t.secondsLeft` alone (drop the `p.audibleEndMs` term).
    func testTheHabitIsMeasuredFromWhereTheSoundEnds() {
        let plays = (0..<8).map { _ -> PerformancePlay in
            var p = exitPlay(32)
            p.transition?.atMs = 200_000
            p.audibleEndMs = 212_000
            return p
        }
        XCTAssertEqual(RoomReader.exitHabit(plays), 10)
    }

    // BREAK: in `ensureSession`, set `switched` to false.
    func testAnotherProfileStartsClean() {
        let smart = SmartShuffleController()
        var who = "one"
        smart.profile = { who }
        smart.noteOutcome(songId: "s", fraction: 0.1, skipped: true)
        XCTAssertEqual(smart.ensureSession().events.count, 1)
        who = "two"
        XCTAssertTrue(smart.ensureSession().events.isEmpty)
        XCTAssertEqual(smart.lastReset, .newProfile)
    }

    // BREAK: in `VolumeGate.routeChanged`, replace the `seed` call with `level = nil`.
    func testTheFirstTurnAfterARouteChangeCounts() {
        var g = VolumeGate()
        g.seed(volume: 0.5, route: "speaker")
        g.routeChanged(nowMs: 10_000, volume: 0.3, route: "pods")
        XCTAssertEqual(g.observe(volume: 0.4, route: "pods", isCar: false, nowMs: 20_000) ?? 0, 0.1, accuracy: 1e-9)
    }

    // A generous bound: one re-plan's affinity pass (40 rows against a full session).
    // BREAK: none wanted; this guards cost, not behaviour.
    func testTheAffinityPassIsCheap() {
        var s = SmartShuffleSession(id: "s", startedAtMs: 0, lastActiveAtMs: 0, placeId: nil, seed: 1)
        s.events = (0..<SmartShuffleSignals.maxEvents).map { i in
            SmartShuffleSession.Event(songId: "e\(i)", atMs: 0, strength: -0.6, artistKeys: ["a\(i)"], albumId: nil,
                                      genre: "Rock", bpm: 100, camelot: "8A", sentiment: ["calm", "night"])
        }
        let rows = (0..<40).map { i in
            SmartShuffle.Track(songId: "r\(i)", artistKeys: ["z\(i)"], bpm: 104, camelot: "9A", genre: "Rock",
                               sentiment: ["party"])
        }
        let start = Date()
        for t in rows { _ = SmartShuffleSignals.affinity(t, s, nowMs: 1) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    // BREAK: delete `guard volume > 0 else { return nil }` in `VolumeGate.observe`.
    func testANewOutputTheCarAndMuteAreNotTurns() {
        var g = VolumeGate()
        g.seed(volume: 0.5, route: "speaker")
        XCTAssertEqual(g.observe(volume: 0.6, route: "speaker", isCar: false, nowMs: 10_000)!, 0.1, accuracy: 1e-9)
        XCTAssertNil(g.observe(volume: 0.3, route: "pods", isCar: false, nowMs: 20_000), "the pods' own level")
        XCTAssertNil(g.observe(volume: 0.4, route: "pods", isCar: false, nowMs: 21_000), "still settling")
        XCTAssertEqual(g.observe(volume: 0.5, route: "pods", isCar: false, nowMs: 30_000)!, 0.1, accuracy: 1e-9)
        XCTAssertNil(g.observe(volume: 0, route: "pods", isCar: false, nowMs: 31_000), "mute")
        XCTAssertNil(g.observe(volume: 0.5, route: "pods", isCar: false, nowMs: 32_000), "unmute")
        XCTAssertNil(g.observe(volume: 0.5, route: "car", isCar: true, nowMs: 40_000))
        XCTAssertNil(g.observe(volume: 0.8, route: "car", isCar: true, nowMs: 50_000), "the car's knob")
    }

    private func plan(_ state: DJSetPlanner.State, _ room: RoomRead) -> DJSetPlanner.State {
        DJSetPlanner.plan(current: nil, upcoming: [C(songId: "a", energy: 0.5)], state: state,
                          options: .allOn, room: room).state
    }

    private func arc(_ phase: VibeArc.Phase, count: Int = 1, length: Int = 6) -> DJSetPlanner.State {
        var s = DJSetPlanner.State(seed: 1)
        (s.arcPhase, s.arcIndex, s.arcCount, s.arcLength) = (phase, 4, count, length)
        return plan(s, RoomRead(nowMs: 1_000))        // first seen at 1 s
    }

    // BREAK: in `State.heed`, change `count(room.skipsAtMs) >= 2` to `>= 3`.
    func testTwoSkipsInABuildTurnTheArc() {
        let build = arc(.build)
        XCTAssertEqual(plan(build, RoomRead(nowMs: 3_000, skipsAtMs: [500, 2_000])).arcPhase, .build,
                       "a skip from before this build doesn't count")
        let turned = plan(build, RoomRead(nowMs: 3_000, skipsAtMs: [1_500, 2_000]))
        XCTAssertEqual(turned.arcPhase, .release)
        XCTAssertEqual(turned.arcIndex, 5)
        XCTAssertEqual(plan(turned, RoomRead(nowMs: 4_000, skipsAtMs: [1_500, 2_000], raisesAtMs: [3_500])).arcPhase,
                       .release, "a turned arc has no peak to go back to")
        XCTAssertEqual(plan(build, RoomRead(nowMs: 3_000, lowersAtMs: [1_500, 2_000])).arcPhase, .release)
    }

    // BREAK: in `State.heed`, change `arcLength = length + 1` to `arcLength = length`.
    func testTurningItUpHoldsThePeakOneMoreSong() {
        let room = RoomRead(nowMs: 3_000, raisesAtMs: [2_000])
        let held = plan(arc(.peak, count: 1, length: 2), room)
        XCTAssertEqual(held.arcLength, 3)
        XCTAssertEqual(plan(held, room).arcLength, 3, "once per peak")

        let last = plan(arc(.release, count: 0, length: 2), room)   // the peak's last song is playing
        XCTAssertEqual(last.arcPhase, .peak)
        XCTAssertEqual(last.arcIndex, 3)
    }

    // BREAK: in DJSetPlanner.swift set `weightRoom = 0`.
    func testALikeLiftsSimilarSongsAndDropsNone() {
        var disliked = C(songId: "no", bpm: 100), liked = C(songId: "yes", bpm: 100)
        disliked.room = -0.8
        liked.room = 0.8
        let r = DJSetPlanner.plan(current: nil, upcoming: [disliked, liked], state: .init(seed: 1),
                                  options: .allOn, room: RoomRead())
        XCTAssertEqual(r.order, [liked.uid, disliked.uid])
    }

    // BREAK: in `RidePlanner.exit`, change `(habitSeconds == nil ? 0 : afterVocalSeconds)` to `0`.
    func testTheHabitReplacesTheDefaultButNeverCutsTheSinging() {
        var m = SongMap(lengthMs: 240_000)
        m.vocalEndMs = 201_000
        m.trust.vocalEnd = true
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 10), 230)
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 45), 209, "the last words get their 8 s")
        XCTAssertNil(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 0), "they hear songs out")
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240), 209)
        m.barLinesMs = stride(from: 0, to: 240_000, by: 2000).map { $0 }
        m.phraseLinesMs = stride(from: 0, to: 240_000, by: 8000).map { $0 }
        m.trust.bars = true
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 45), 210, "the next bar line")
    }

    // BREAK: delete `guard djModeSettings().readRoom else { return nil }` in `djReadRoom`.
    func testSwitchOffReadsNothingAndANewSessionStartsClean() {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let engine = PlayerEngine()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-room-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let player = SetlistPlayer(player: engine, rips: rips, burns: BurnStore(rips: rips, fileURL: url),
                                   coordinator: PlaybackCoordinator(
                                       ripProvider: RipServerPlaybackProvider(rips: rips, player: engine),
                                       appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider())))
        var now = 1_800_000_000_000.0
        let smart = SmartShuffleController()
        smart.clock = { now }
        player.smartShuffle = smart
        smart.noteOutcome(songId: "s", fraction: 0.1, skipped: true)
        XCTAssertEqual(player.djReadRoom()?.skipsAtMs.count, 1)

        var on = DJModeSettings.allOn
        on.readRoom = false
        player.djModeSettings = { on }
        XCTAssertNil(player.djReadRoom())

        player.djModeSettings = { .allOn }
        now += 31 * 60_000
        XCTAssertEqual(player.djReadRoom()?.skipsAtMs, [])
    }
}
