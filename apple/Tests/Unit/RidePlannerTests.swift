import XCTest
@testable import PocketDJ

/// Where DJ Mode may leave a song early (np-dj-vibe §5.2).
final class RidePlannerTests: XCTestCase {

    /// 2 s bars (120 bpm) for `seconds`, phrase lines every fourth.
    private func map(vocalEndMs: Int?, seconds: Int = 240, bars: Bool = true, trusted: Bool = true) -> SongMap {
        var m = SongMap(lengthMs: seconds * 1000)
        m.vocalEndMs = vocalEndMs
        m.trust.vocalEnd = trusted
        if bars {
            m.barLinesMs = stride(from: 0, to: seconds * 1000, by: 2000).map { $0 }
            m.phraseLinesMs = stride(from: 0, to: seconds * 1000, by: 8000).map { $0 }
            m.trust.bars = true
        }
        return m
    }

    func testFourBarsAfterTheFirstPhraseLineAfterTheSinging() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 201_000), audibleEndSeconds: 240), 216)
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 208_000), audibleEndSeconds: 240), 216, "on the line")
    }

    func testWithoutBarsItIsEightSecondsAfterTheSinging() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 201_000, bars: false), audibleEndSeconds: 240), 209)
        var untrusted = map(vocalEndMs: 201_000)
        untrusted.trust.bars = false
        XCTAssertEqual(RidePlanner.exit(map: untrusted, audibleEndSeconds: 240), 209)
    }

    func testNeverEarlierThan45SecondsBeforeTheAudibleEnd() {
        for seconds in stride(from: 100, through: 400, by: 37) {
            for vocal in stride(from: 1_000, to: seconds * 1000, by: 3_300) {
                for bars in [true, false] {
                    for end in [Double(seconds), Double(seconds) - 12.3] {
                        guard let exit = RidePlanner.exit(map: map(vocalEndMs: vocal, seconds: seconds, bars: bars),
                                                          audibleEndSeconds: end) else { continue }
                        XCTAssertGreaterThanOrEqual(exit, end - 45, "vocal \(vocal) of \(seconds)")
                        XCTAssertLessThanOrEqual(exit, end - RidePlanner.minEarlySeconds)
                    }
                }
            }
        }
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 30_000), audibleEndSeconds: 240), 195)
    }

    func testAShortSongKeepsHalf() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 5_000, seconds: 60, bars: false), audibleEndSeconds: 60), 30)
    }

    func testNoTrustedVocalEndIsTodaysExit() {
        XCTAssertNil(RidePlanner.exit(map: nil, audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: nil), audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: 200_000, trusted: false), audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: 236_000), audibleEndSeconds: 240), "sung to the end")
    }

    // MARK: - Entering at the second chorus (§5.3)

    private struct Entry {
        var starts = [30_000, 80_000]
        var bars: [Int]? = Array(stride(from: 0, to: 200_000, by: 2_000))
        var envelope: [Float]? = (0..<2_000).map { $0 >= 800 ? 0.2 : 0.02 }
        var lengthMs = 200_000
        var louder = true

        var chorus: Int? {
            RidePlanner.chorusEntry(starts: starts, barLines: bars, beatMs: 500, envelope: envelope,
                                    lengthMs: lengthMs, louder: louder)
        }
    }

    /// BREAK (per row): remove that condition from `RidePlanner.chorusEntry`.
    func testEveryConfidenceConditionIsNeeded() {
        XCTAssertEqual(Entry().chorus, 80_000)
        let misses: [(String, (inout Entry) -> Void)] = [
            ("one section", { $0.starts = [80_000] }),
            ("sections too close", { $0.starts = [70_000, 80_000] }),
            ("no bar lines", { $0.bars = nil }),
            ("off the bar", { $0.starts = [30_000, 81_000]; $0.envelope = (0..<2_000).map { $0 >= 810 ? 0.2 : 0.02 } }),
            ("no stem envelope", { $0.envelope = nil }),
            ("the voice does not rise", { $0.envelope = [Float](repeating: 0.2, count: 2_000) }),
            ("no louder mix", { $0.louder = false }),
            ("before a quarter", { $0.lengthMs = 400_000 }),
            ("past sixty percent", { $0.starts = [30_000, 130_000]; $0.envelope = (0..<2_000).map { $0 >= 1_300 ? 0.2 : 0.02 } }),
            ("under a minute left", { $0.lengthMs = 138_000 }),
        ]
        for (name, miss) in misses {
            var e = Entry()
            miss(&e)
            XCTAssertNil(e.chorus, name)
        }
    }

    /// BREAK: make `DJJumpPacer.note` leave `since` alone, or set `transitionsBetween` to 0; start
    /// `since` at `transitionsBetween` (the relaunch).
    func testAtMostOneJumpInFourAndNeverTwiceRunning() {
        var pacer = DJJumpPacer()
        XCTAssertFalse(pacer.mayJump, "a relaunch starts the count again")
        var seed: UInt64 = 7
        var jumps: [Bool] = []
        for _ in 0..<200 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let jumped = (seed >> 33) % 5 != 0 && pacer.mayJump      // four songs in five qualify
            pacer.note(jumped: jumped)
            jumps.append(jumped)
        }
        XCTAssertGreaterThan(jumps.filter { $0 }.count, 30)
        for i in 0...(jumps.count - 4) {
            XCTAssertLessThanOrEqual(jumps[i..<(i + 4)].filter { $0 }.count, 1, "window at \(i)")
        }
    }
}
