import XCTest
@testable import PocketDJ

/// np-dj-vibe §2 — the stem blend's rules, over every kind, length, fit, vocal end and lock. Pure.
final class BlendScheduleTests: XCTestCase {
    private let all: Set<StemPart> = Set(StemPart.allCases)
    private static let locks: [[StemPart: Double]] = [
        [:], [.vocals: 0], [.drums: 0], [.bass: 0], [.other: 0], [.drums: 0, .bass: 0],
        [.vocals: 0, .bass: 0, .other: 0], [.vocals: 0.5, .drums: 0.6],
    ]

    private func inputs(bars: Int = 16, tempo: BlendInputs.TempoFit = .locked,
                        key: BlendInputs.KeyFit = .compatible, vocalEnd: Double? = nil,
                        lock: [StemPart: Double] = [:]) -> BlendInputs {
        BlendInputs(tempo: tempo, key: key, outGrid: .bars, incGrid: .beats, outStems: all, incStems: all,
                    outVocalEndBeat: vocalEnd, outLock: lock, incLock: lock, lengthBars: bars, beatSeconds: 0.5)
    }

    /// Every stem swap the planner can produce.
    private func everySwap() -> [(BlendInputs, BlendSchedule, String)] {
        var r: [(BlendInputs, BlendSchedule, String)] = []
        for bars in BlendPlanner.barChoices {
            for tempo in [BlendInputs.TempoFit.locked, .near] {
                for key in [BlendInputs.KeyFit.compatible, .bendable, .clash, .unknown] {
                    for end in [nil, 0, 3, 10, 40, 200] as [Double?] {
                        for (n, lock) in Self.locks.enumerated() {
                            let i = inputs(bars: bars, tempo: tempo, key: key, vocalEnd: end, lock: lock)
                            guard BlendPlanner.stemSwapPossible(i),
                                  let s = BlendPlanner.schedule(.stemSwap, i) else { continue }
                            r.append((i, s,
                                      "bars=\(bars) \(tempo) \(key) end=\(end ?? -1) lock=\(n)"))
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(r.count, 1_000, "the sweep is not empty")
        return r
    }

    private func beats(_ s: BlendSchedule) -> [Double] {
        Array(stride(from: 0, through: s.lengthBeats, by: 0.25)) + [s.lengthBeats]
    }

    /// Rules 1, 2, 3 and 5.
    /// BREAK: `inc[.vocals] = enters(swap - 2)` (two singers) — or `out[.bass] = leaves(swap)` for
    /// compatible keys with `inc[.bass] = enters(0)` (two basslines).
    func testOneBasslineOneLeadVocalNeverEmpty() {
        for (i, s, name) in everySwap() {
            var bassBoth = 0.0, worstBassBoth = 0.0
            var incSang = false
            var last = 0.0
            for b in beats(s) {
                let raw = s.gains(atBeat: b)
                let g = raw.locked(out: i.outLock, inc: i.incLock)
                bassBoth = g.out[.bass]! > 0.25 && g.inc[.bass]! > 0.25 ? bassBoth + (b - last) : 0
                worstBassBoth = max(worstBassBoth, bassBoth)
                last = b
                if raw.inc[.vocals]! > 1e-9 { incSang = true }
                if incSang { XCTAssertEqual(raw.out[.vocals]!, 0, accuracy: 1e-9, "two lead vocals @\(b) — \(name)") }
                let floor = [StemPart.drums, .bass, .other].contains {
                    (raw.out[$0]! >= 0.7 && (i.outLock[$0] ?? 1) > 0)
                        || (raw.inc[$0]! >= 0.7 && (i.incLock[$0] ?? 1) > 0)
                }
                XCTAssertTrue(floor, "empty @\(b) — \(name)")
                for p in StemPart.allCases where i.outLock[p] == 0 {
                    XCTAssertEqual(g.out[p]!, 0); XCTAssertEqual(g.inc[p]!, 0)
                }
            }
            XCTAssertLessThanOrEqual(worstBassBoth, 1.0, "two basslines — \(name)")
        }
    }

    /// Rule 4: the leaving song is gone, the arriving one is at its lock base.
    /// BREAK: `let to = length` → `length + 4` for the `.other` lanes.
    func testEndsClean() {
        for (i, s, name) in everySwap() {
            let g = s.gains(atBeat: s.lengthBeats).locked(out: i.outLock, inc: i.incLock)
            for p in StemPart.allCases {
                XCTAssertEqual(g.out[p]!, 0, accuracy: 1e-9, "\(p) left over — \(name)")
                XCTAssertEqual(g.inc[p]!, i.incLock[p] ?? 1, accuracy: 1e-9, "\(p) not at base — \(name)")
            }
        }
    }

    /// Rule 6: every point is on a beat; the drum, bass and vocal swaps are on bar lines.
    /// BREAK: drop `.rounded(.up)` from the vocal-end swap beat.
    func testChangesLandOnBeatsAndSwapsOnBars() {
        for (_, s, name) in everySwap() {
            for lane in Array(s.out.values) + Array(s.inc.values) {
                for p in lane.points { XCTAssertEqual(p.beat, p.beat.rounded(), "off the beat — \(name)") }
            }
            XCTAssertEqual(s.vocalSwapBeat.truncatingRemainder(dividingBy: 4), 0, "swap off the bar — \(name)")
            XCTAssertEqual(s.inc[.drums]!.points.first!.beat, 0)
            XCTAssertEqual(s.out[.drums]!.points.first!.beat, 0)
        }
    }

    /// §2.2's sixteen bars, and where the last sung word moves the swap.
    /// BREAK: `* 0.75` → `* 0.5`.
    func testTheDefaultSixteenBars() throws {
        func swap(_ i: BlendInputs) throws -> BlendSchedule { try XCTUnwrap(BlendPlanner.schedule(.stemSwap, i)) }
        let s = try swap(inputs())
        XCTAssertEqual(s.lengthBeats, 64)
        XCTAssertEqual(s.vocalSwapBeat, 48)                                   // bar 12
        XCTAssertEqual(s.gains(atBeat: 1).inc[.bass]!, 1, accuracy: 1e-9)     // swapped in one beat
        XCTAssertEqual(s.gains(atBeat: 1).out[.drums]!, 0, accuracy: 1e-9)
        XCTAssertEqual(s.gains(atBeat: 16).out[.other]!, 1, accuracy: 1e-9)   // bar 4
        XCTAssertEqual(s.gains(atBeat: 32).out[.other]!, cos(.pi / 4), accuracy: 1e-9)
        XCTAssertEqual(s.gains(atBeat: 46).out[.vocals]!, 1, accuracy: 1e-9)
        XCTAssertEqual(s.gains(atBeat: 48).out[.vocals]!, 0, accuracy: 1e-9)
        XCTAssertEqual(s.gains(atBeat: 49).inc[.vocals]!, 1, accuracy: 1e-9)
        // The last word ends 22 beats before the exit (beat 42): the two-beat fade fits before 44.
        XCTAssertEqual(try swap(inputs(vocalEnd: 22)).vocalSwapBeat, 44)
        // Ending on beat 44 it doesn't: the fade starts after the word, so the swap is a bar later.
        let late = try swap(inputs(vocalEnd: 20))
        XCTAssertEqual(late.vocalSwapBeat, 48)
        XCTAssertEqual(late.gains(atBeat: 44).out[.vocals]!, 1, accuracy: 1e-9, "the last word is whole")
        // It ends too late to finish: a bar before the end at the latest.
        XCTAssertEqual(try swap(inputs(vocalEnd: 0)).vocalSwapBeat, 60)
        XCTAssertEqual(try swap(inputs(vocalEnd: .nan)).vocalSwapBeat, 48, "ignored")
        XCTAssertFalse(s.barAligned, "one side has no bar lines")
        var bars = inputs(); bars.incGrid = .bars
        XCTAssertTrue(try swap(bars).barAligned)
    }

    /// BREAK: drop the `b.isFinite` guard in `BlendLane.gain` (traps), or the guard in `schedule`.
    func testBadNumbersBuildNothingAndCrashNothing() throws {
        let s = try XCTUnwrap(BlendPlanner.schedule(.stemSwap, inputs()))
        for b in [Double.nan, .infinity, -.infinity] {
            XCTAssertEqual(s.gains(atBeat: b).out[.drums]!, 1)
            XCTAssertEqual(s.gains(atBeat: b).inc[.drums]!, 0)
        }
        for seconds in [0, -0.5, Double.nan, .infinity] {
            var i = inputs(); i.beatSeconds = seconds
            XCTAssertNil(BlendPlanner.schedule(.crossfade, i), "beatSeconds \(seconds)")
            XCTAssertNil(BlendPlanner.schedule(.stemSwap, i))
            XCTAssertEqual(BlendPlanner.choose(i), .crossfade)
        }
        XCTAssertNil(BlendPlanner.schedule(.crossfade, inputs(bars: 0)))
        XCTAssertEqual(BlendLoudness.makeupDb(power: .nan, reference: 1, headroomDb: 6), 0)
        XCTAssertEqual(BlendLoudness.makeupDb(power: .infinity, reference: 1, headroomDb: 6), 0)
    }

    /// §2.4, keys that fight: only the drums cross before the swap.
    /// BREAK: treat `.clash` like `.compatible`.
    func testClashingKeysCrossOnlyTheDrums() throws {
        for key in [BlendInputs.KeyFit.clash, .unknown] {
            let s = try XCTUnwrap(BlendPlanner.schedule(.stemSwap, inputs(key: key)))
            for b in stride(from: 0.0, through: s.vocalSwapBeat, by: 0.25) {
                let g = s.gains(atBeat: b)
                for p in [StemPart.bass, .other, .vocals] {
                    XCTAssertEqual(g.inc[p]!, 0, accuracy: 1e-9, "\(p) of the new song @\(b)")
                }
                XCTAssertEqual(g.out[.bass]!, 1, accuracy: 1e-9)
            }
            let after = s.gains(atBeat: s.vocalSwapBeat + 1)
            XCTAssertEqual(after.out[.other]!, 0, accuracy: 1e-9)
            XCTAssertEqual(after.inc[.other]!, 1, accuracy: 1e-9)
        }
    }

    /// §2.4 tempo, and when a stem swap is allowed at all.
    /// BREAK: `i.tempo == .locked || i.tempo == .near || i.tempo == .far` in `stemSwapPossible`.
    func testTempoKeyAndStemsDecideTheKind() throws {
        typealias P = BlendPlanner
        XCTAssertEqual(P.tempoFit(fromBPM: 100, toBPM: 102), .locked)
        XCTAssertEqual(P.tempoFit(fromBPM: 100, toBPM: 106), .near)
        XCTAssertEqual(P.tempoFit(fromBPM: 100, toBPM: 112), .far)
        XCTAssertEqual(P.tempoFit(fromBPM: 174, toBPM: 87), .locked, "double time")
        XCTAssertEqual(P.tempoFit(fromBPM: nil, toBPM: 100), .unknown)
        let r = P.meetRates(fromBPM: 106, toBPM: 100)
        XCTAssertEqual(106 * r.out, 100 * r.inc, accuracy: 0.01, "they meet")
        let wide = P.meetRates(fromBPM: 130, toBPM: 100)
        XCTAssertEqual(wide.out, 0.96, accuracy: 1e-9); XCTAssertEqual(wide.inc, 1.04, accuracy: 1e-9)

        XCTAssertEqual(P.keyFit(from: "8B", to: "8B").fit, .compatible)
        XCTAssertEqual(P.keyFit(from: "8B", to: "9B").fit, .compatible)
        XCTAssertEqual(P.keyFit(from: "8B", to: "8A").fit, .compatible)
        XCTAssertEqual(P.keyFit(from: "8B", to: "1B").fit, .bendable, "1B up a semitone is 8B")
        XCTAssertEqual(P.keyFit(from: "8B", to: "1B").bendSemitones, 1)
        XCTAssertEqual(P.keyFit(from: "8B", to: "3B").bendSemitones, -1, "C# down a semitone is C")
        XCTAssertEqual(P.keyFit(from: "8B", to: "5A").fit, .clash)
        XCTAssertEqual(P.keyFit(from: nil, to: "8B").fit, .unknown)

        XCTAssertEqual(P.choose(inputs()), .stemSwap)
        XCTAssertEqual(P.choose(inputs(tempo: .far)), .crossfade)
        XCTAssertEqual(P.choose(inputs(tempo: .unknown)), .crossfade)
        var noGrid = inputs(); noGrid.incGrid = .none
        XCTAssertEqual(P.choose(noGrid), .crossfade)
        var noStems = inputs(); noStems.outStems = []
        XCTAssertEqual(P.choose(noStems), .crossfade)
        var muted = inputs(lock: [.vocals: 0]); muted.incStems = [.drums, .bass, .other]
        XCTAssertEqual(P.choose(muted), .stemSwap, "a muted part need not be on disk")
        XCTAssertEqual(P.choose(inputs(lock: [.drums: 0, .bass: 0, .other: 0])), .crossfade, "vocal only")

        XCTAssertEqual(try XCTUnwrap(P.schedule(.stemSwap, inputs(tempo: .near))).lengthBeats, 32, "8 bars at most")
        XCTAssertEqual(P.bars(tempo: .locked, secondsAvailable: 100, beatSeconds: 0.5), 16)
        XCTAssertEqual(P.bars(tempo: .locked, secondsAvailable: 31, beatSeconds: 0.5), 8)
        XCTAssertNil(P.bars(tempo: .locked, secondsAvailable: 3.9, beatSeconds: 0.5))
    }

    /// §3.2/§3.3: the makeup's range, its headroom under leveling, its slew and the reference line.
    /// BREAK: `min(makeupRange.upperBound * scale, headroomDb)` → `makeupRange.upperBound * scale`.
    func testMakeupStaysInsideItsLimits() {
        typealias L = BlendLoudness
        XCTAssertEqual(L.makeupDb(power: 0.01, reference: 1, headroomDb: 6), 3)
        XCTAssertEqual(L.makeupDb(power: 100, reference: 1, headroomDb: 6), -4)
        XCTAssertEqual(L.makeupDb(power: 0.5, reference: 1, headroomDb: 1), 1, "leveling + makeup ≤ 6 dB")
        XCTAssertEqual(L.makeupDb(power: 0.5, reference: 1, headroomDb: 0), 0)
        XCTAssertEqual(L.makeupDb(power: 0.01, reference: 1, headroomDb: 6, measured: false), 1.5)
        XCTAssertEqual(L.makeupDb(power: 100, reference: 1, headroomDb: 6, measured: false), -2)
        XCTAssertEqual(L.slewed(from: 0, to: 3, dt: 0.1), 0.6, accuracy: 1e-9)
        XCTAssertEqual(L.slewed(from: 0, to: -3, dt: 0.1), -0.6, accuracy: 1e-9)
        XCTAssertEqual(L.reference(progress: 0.5, outBase: 1, incBase: 0.25), 0.5, accuracy: 1e-9, "a line in dB")
        XCTAssertEqual(L.base(L.unmeasured, lock: [.vocals: 0]), 0.7, accuracy: 1e-9)
    }
}
