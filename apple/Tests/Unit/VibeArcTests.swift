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

    /// The four-axis mean in the real timbre.json, at these percentiles (2027-01-01).
    private let quantiles: [(Double, Double)] = [(0, 0.064), (0.01, 0.169), (0.05, 0.218), (0.1, 0.246),
        (0.25, 0.293), (0.5, 0.349), (0.75, 0.409), (0.9, 0.465), (0.95, 0.503), (0.99, 0.566), (1, 0.682)]

    private func realMean(_ p: Double) -> Double {
        let hi = quantiles.firstIndex { $0.0 >= p }!
        guard hi > 0 else { return quantiles[0].1 }
        let (a, x) = quantiles[hi - 1], (b, y) = quantiles[hi]
        return x + (y - x) * (p - a) / (b - a)
    }

    private func vector(_ e: Double) -> SimilarityFamilies.TimbreVector {
        ["loud": e, "punch": e, "busy": e, "dynamic": e, "warm": 1]
    }

    func testEnergyIsThePercentileOfTheTimbreMean() {
        let p = VibeArc.percentiles(["lo": vector(0.2), "mid": vector(0.35), "hi": vector(0.36),
                                     "one": ["loud": 1]])
        XCTAssertEqual(p, ["lo": 0, "mid": 0.5, "hi": 1])
    }

    func testATempoWithoutTimbreIsNoEnergy() {
        // 105 BPM must not stand in for an energy that fits the build: the measured song wins.
        let pool = [C(songId: "tempo", bpm: 105), C(songId: "measured", energy: 0.49)]
        let r = DJSetPlanner.plan(current: nil, upcoming: pool, state: .init(seed: 1), options: tempoOnly)
        XCTAssertEqual(ordered(pool, r.order).first?.songId, "measured")
    }

    func testEnergyRisesThroughABuildAndFallsThroughARelease() {
        // 60 songs spread like the real library, scrambled by a fixed stride.
        let table = Dictionary(uniqueKeysWithValues: (0..<60).map {
            ("e\($0)", vector(realMean(Double(($0 * 23) % 60) / 59)))
        })
        let energies = VibeArc.percentiles(table)
        let pool = (0..<60).map { C(songId: "e\($0)", energy: energies["e\($0)"]) }
        for seed in UInt64(1)...8 {
            let r = DJSetPlanner.plan(current: nil, upcoming: pool, state: .init(seed: seed), options: tempoOnly)
            let e = ordered(pool, r.order).map { $0.energy! }
            let build = DJSetPlanner.arcLength(seed: seed, phase: .build, index: 0)
            let peak = DJSetPlanner.arcLength(seed: seed, phase: .peak, index: 1)
            let release = DJSetPlanner.arcLength(seed: seed, phase: .release, index: 2)
            let up = Array(e[0..<build]), down = Array(e[(build + peak)..<(build + peak + release)])
            XCTAssertEqual(up, up.sorted(), "build, seed \(seed)")
            XCTAssertGreaterThan(up.last!, 0.7, "the peak is reachable, seed \(seed)")
            XCTAssertEqual(down, down.sorted(by: >), "release, seed \(seed)")
            XCTAssertGreaterThan(down.first! - down.last!, 0.1)
        }
    }

    func testSongsWithNoTimbreAndNoTempoStillMoveTheArc() {
        var state = DJSetPlanner.State(seed: 3)
        let measured = C(songId: "m", energy: 0.5)   // still upcoming: the arc is on
        for i in 0..<8 {
            state = DJSetPlanner.plan(current: C(songId: "bare\(i)"), upcoming: [measured],
                                      state: state, options: .allOn).state
        }
        XCTAssertGreaterThanOrEqual(state.arcIndex ?? 0, 1, "a build is at most 6 songs")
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
