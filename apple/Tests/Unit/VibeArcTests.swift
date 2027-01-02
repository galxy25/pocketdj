import XCTest
@testable import PocketDJ

/// np-dj-vibe §1.1 — the energy and mood arc, on its own and inside the selector. Pure.
final class VibeArcTests: XCTestCase {
    typealias C = DJSetPlanner.Candidate

    private let tempoOnly = DJSetPlanner.Options(tempoWaves: true, pockets: false, key: false)

    private func ordered(_ upcoming: [C], _ order: [UUID]) -> [C] {
        let byUid = Dictionary(uniqueKeysWithValues: upcoming.map { ($0.uid, $0) })
        return order.map { byUid[$0]! }
    }

    func testEnergyIsTheTimbreMeanElseTheTempo() {
        XCTAssertEqual(VibeArc.energy(timbre: ["loud": 0.2, "punch": 0.4, "busy": 0.6, "dynamic": 0.8,
                                               "warm": 1], bpm: 160)!, 0.5, accuracy: 1e-9)
        XCTAssertEqual(VibeArc.energy(timbre: ["loud": 1], bpm: 120)!, 0.55, accuracy: 1e-9)
        XCTAssertEqual(VibeArc.energy(timbre: nil, bpm: 80)!, 0.2, accuracy: 1e-9)
        XCTAssertNil(VibeArc.energy(timbre: nil, bpm: nil))
    }

    func testEnergyRisesThroughABuildAndFallsThroughARelease() {
        // 60 energies from 0.2 to 0.9, scrambled by a fixed stride.
        let pool = (0..<60).map { C(songId: "e\($0)", energy: 0.2 + 0.7 * Double(($0 * 23) % 60) / 59) }
        for seed in UInt64(1)...8 {
            let r = DJSetPlanner.plan(current: nil, upcoming: pool, state: .init(seed: seed), options: tempoOnly)
            let e = ordered(pool, r.order).map { $0.energy! }
            let build = DJSetPlanner.arcLength(seed: seed, phase: .build, index: 0)
            let peak = DJSetPlanner.arcLength(seed: seed, phase: .peak, index: 1)
            let release = DJSetPlanner.arcLength(seed: seed, phase: .release, index: 2)
            let up = Array(e[0..<build]), down = Array(e[(build + peak)..<(build + peak + release)])
            XCTAssertEqual(up, up.sorted(), "build, seed \(seed)")
            XCTAssertGreaterThan(up.last! - up.first!, 0.2)
            XCTAssertEqual(down, down.sorted(by: >), "release, seed \(seed)")
            XCTAssertGreaterThan(down.first! - down.last!, 0.1)
        }
    }

    func testBandStepsFollowTheArcPhase() {
        var state = DJSetPlanner.State(seed: 1)
        state.band = 100
        state.playedInBand = 3
        let bands = [90, 90, 90, 100, 110, 110, 110]
        for (phase, want) in [(VibeArc.Phase.build, 110), (.peak, 100), (.release, 90), (.rest, 100)] {
            var s = state
            XCTAssertEqual(s.resolveTarget(freeBands: bands, phase: phase), want, "\(phase)")
        }
    }

    func testNoTimbreAndNoTagsLeavesTheArcAlone() {
        let pool = [C(songId: "a", bpm: 101), C(songId: "b", bpm: 121), C(songId: "c", bpm: 104),
                    C(songId: "d", bpm: 113), C(songId: "e", bpm: 108)]
        let r = DJSetPlanner.plan(current: C(songId: "cur", bpm: 102), upcoming: pool,
                                  state: .init(seed: 4), options: .allOn)
        XCTAssertNil(r.state.arcPhase)
        XCTAssertNil(r.state.recentMoods)
        XCTAssertEqual(ordered(pool, r.order).map(\.songId), ["a", "c", "d", "b", "e"])
    }

    func testFixedRowsNextUpAlbumRunAndSpacingHoldWithAVibe() {
        var pool = (0..<24).map { i in
            C(songId: "s\(i)", bpm: 90 + Double((i * 17) % 50), artists: ["artist\(i % 6)"],
              energy: Double((i * 7) % 24) / 23, mood: [["calm", "night", "party"][i % 3]])
        }
        // A next-up pick, then an album run in the middle (the caller marks both fixed).
        for i in [0, 10, 11, 12] { pool[i].fixed = true }
        pool[0].anchor = true
        let cur = C(songId: "cur", bpm: 100, artists: ["someone"], energy: 0.5)
        let r = DJSetPlanner.plan(current: cur, upcoming: pool, state: .init(seed: 11), options: .allOn)
        XCTAssertEqual(Set(r.order), Set(pool.map(\.uid)))
        for i in [0, 10, 11, 12] { XCTAssertEqual(r.order[i], pool[i].uid) }
        let played = ordered(pool, r.order)
        // Free slots clear of the fixed block keep their artist out of the three before.
        for i in 1..<10 {
            let window = played[max(0, i - DJSetPlanner.artistSpacing + 1)..<i]
            XCTAssertFalse(window.contains { !$0.artists.isDisjoint(with: played[i].artists) }, "slot \(i)")
        }
    }

    func testRipReadinessOutranksTheVibe() {
        var ready = C(songId: "ready", energy: 0.9)
        ready.readiness = .ready
        var never = C(songId: "never", energy: 0.42)
        never.readiness = .never
        let r = DJSetPlanner.plan(current: nil, upcoming: [never, ready], state: .init(seed: 1),
                                  options: tempoOnly, ripRemainingMs: 60_000)
        XCTAssertEqual(r.order.first, ready.uid)
        let plain = DJSetPlanner.plan(current: nil, upcoming: [never, ready], state: .init(seed: 1),
                                      options: tempoOnly)
        XCTAssertEqual(plain.order.first, never.uid, "without rip ahead the energy fit decides")
    }

    func testMoodContinuesAndChangesAtARest() {
        XCTAssertNil(VibeArc.moodContinuity([], ["calm"]))
        XCTAssertEqual(VibeArc.moodContinuity(["calm", "night"], ["night", "party"])!, 1.0 / 3, accuracy: 1e-9)
        let pool = [C(songId: "other", mood: ["party"]), C(songId: "same", mood: ["Calm"])]
        let cur = C(songId: "cur", mood: ["calm"])
        let r = DJSetPlanner.plan(current: cur, upcoming: pool, state: .init(seed: 1), options: .allOn)
        XCTAssertEqual(ordered(pool, r.order).first?.songId, "same")

        var resting = DJSetPlanner.State(seed: 1)
        resting.arcPhase = .rest
        resting.arcLength = 2
        let measured = [C(songId: "same", energy: 0.35, mood: ["calm"]),
                        C(songId: "other", energy: 0.35, mood: ["party"])]
        let r2 = DJSetPlanner.plan(current: C(songId: "cur", energy: 0.35, mood: ["calm"]),
                                   upcoming: measured, state: resting, options: .allOn)
        XCTAssertEqual(ordered(measured, r2.order).first?.songId, "other")
    }

    func testOldStateSnapshotDecodes() throws {
        let json = """
        {"seed":7,"band":100,"playedInBand":1,"direction":1,"bandSteps":0,"waveIndex":0,"waveLength":2,
         "pocketAnchor":{"bpm":105,"collections":[]},"pocketCount":1,"pocketIndex":0,"pocketLength":3}
        """
        let s = try JSONDecoder().decode(DJSetPlanner.State.self, from: Data(json.utf8))
        XCTAssertNil(s.arcPhase)
        XCTAssertNil(s.pocketAnchor?.mood)
        XCTAssertEqual(s.energyTarget, VibeArc.target(.build, count: 0,
                                                      length: DJSetPlanner.arcLength(seed: 7, phase: .build, index: 0)))
    }
}
