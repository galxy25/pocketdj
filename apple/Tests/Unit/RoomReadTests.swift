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

    private func event(_ strength: Double, at: Double) -> SmartShuffleSession.Event {
        SmartShuffleSession.Event(songId: "s", atMs: at, strength: strength, artistKeys: [], albumId: nil,
                                  genre: nil, bpm: nil, camelot: nil, sentiment: [])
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
        let events = [event(-1, at: 0), event(1, at: 0)]
        let fresh = RoomReader.read(events: events, volume: [], habits: [], nowMs: 0)
        let old = RoomReader.read(events: events, volume: [], habits: [], nowMs: 30 * 60_000)
        XCTAssertEqual(fresh.impatience, 0.5, accuracy: 1e-9, "an early skip counts double")
        XCTAssertEqual(old.impatience, 0.25, accuracy: 1e-9)
        XCTAssertEqual(old.warmth, fresh.warmth / 2, accuracy: 1e-9)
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

    // BREAK: in `RidePlanner.exit`, remove `Double(vocalMs) / 1000, ` from `floor`.
    func testTheHabitReplacesTheDefaultButNeverCutsTheSinging() {
        var m = SongMap(lengthMs: 240_000)
        m.vocalEndMs = 201_000
        m.trust.vocalEnd = true
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 10), 230)
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 45), 201)
        XCTAssertNil(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 0), "they hear songs out")
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240), 209)
        m.barLinesMs = stride(from: 0, to: 240_000, by: 2000).map { $0 }
        m.phraseLinesMs = stride(from: 0, to: 240_000, by: 8000).map { $0 }
        m.trust.bars = true
        XCTAssertEqual(RidePlanner.exit(map: m, audibleEndSeconds: 240, habitSeconds: 45), 202, "the next bar line")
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
        smart.noteDislike(songId: "s")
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
