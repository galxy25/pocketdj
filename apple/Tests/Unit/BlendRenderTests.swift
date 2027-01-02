import XCTest
@testable import PocketDJ

/// np-dj-vibe §3.4, the pure render: the schedule's gains and the makeup applied to noise stems in
/// plain Swift, no engine. Level is plain windowed RMS (the shares are RMS shares too).
final class BlendRenderTests: XCTestCase {
    private static let sr = 4_000.0
    private static let beatSeconds = 0.5
    private static let outShares = StemPower(share: [.vocals: 0.40, .drums: 0.25, .bass: 0.20, .other: 0.15])
    private static let incShares = StemPower(share: [.vocals: 0.20, .drums: 0.35, .bass: 0.25, .other: 0.20])

    /// Four independent noises, differently coloured, each exactly its share of a power of 1.
    private static func stems(_ shares: StemPower, seed: UInt64) -> [StemPart: [Float]] {
        let count = Int(32 * 4 * beatSeconds * sr)
        var state = seed
        var r: [StemPart: [Float]] = [:]
        for part in StemPart.allCases {
            let colour: Float = part == .bass ? 0.6 : part == .drums ? 0.3 : 0
            var y: Float = 0, sum = 0.0
            var x = (0..<count).map { _ -> Float in
                let u = Float(AutoTransition.splitmix64(&state) >> 40) / Float(1 << 24)
                y = (u - 0.5) + colour * y
                sum += Double(y * y)
                return y
            }
            let k = Float((shares.share[part]! / (sum / Double(count))).squareRoot())
            for i in x.indices { x[i] *= k }
            r[part] = x
        }
        return r
    }

    private struct Shares {
        var out, inc: StemPower
        var outStems, incStems: [StemPart: [Float]]
        var measured = true

        init(_ out: StemPower, _ inc: StemPower, measured: Bool = true) {
            self.out = out
            self.inc = inc
            self.measured = measured
            outStems = BlendRenderTests.stems(out, seed: 11)
            incStems = BlendRenderTests.stems(inc, seed: 97)
        }

        static let usual = Shares(outShares, incShares)
    }

    /// Both songs carry `vocals`; the rest split in the unmeasured proportions.
    private static func heavy(_ vocals: Double) -> StemPower {
        let rest = 1 - vocals
        return StemPower(share: [.vocals: vocals, .drums: rest * 3 / 7, .bass: rest * 2 / 7, .other: rest * 2 / 7])
    }

    private func render(_ s: BlendSchedule, lock: [StemPart: Double], shares: Shares = .usual,
                        headroom: Double = 6) -> [Float] {
        let hop = Int(Self.sr * 0.005), count = Int(s.lengthSeconds * Self.sr)
        let outBase = BlendLoudness.base(shares.out, lock: lock)
        let incBase = BlendLoudness.base(shares.inc, lock: lock)
        var y = [Float](repeating: 0, count: count)
        var makeup: Double?
        for start in stride(from: 0, to: count, by: hop) {
            let beat = Double(start) / Self.sr / s.beatSeconds
            let raw = s.gains(atBeat: beat)
            let target = BlendLoudness.makeupDb(
                power: BlendLoudness.power(raw, out: shares.out, inc: shares.inc, outLock: lock, incLock: lock),
                reference: BlendLoudness.reference(progress: beat / s.lengthBeats, outBase: outBase, incBase: incBase),
                headroomDb: headroom, measured: shares.measured)
            makeup = makeup.map { BlendLoudness.slewed(from: $0, to: target, dt: Double(hop) / Self.sr) } ?? target
            let k = Float(pow(10, makeup! / 20))
            let g = raw.locked(out: lock, inc: lock)
            for (gains, stems) in [(g.out, shares.outStems), (g.inc, shares.incStems)] {
                for p in StemPart.allCases {
                    let a = Float(gains[p] ?? 0) * k
                    if a == 0 { continue }
                    stems[p]!.withUnsafeBufferPointer { src in
                        for i in start..<min(start + hop, count) { y[i] += a * src[i] }
                    }
                }
            }
        }
        return y
    }

    /// (worst 400 ms deviation from the reference, deepest 100 ms block under it), in dB.
    private func measure(_ y: [Float], lock: [StemPart: Double], shares: Shares = .usual) -> (Double, Double) {
        let outBase = BlendLoudness.base(shares.out, lock: lock)
        let incBase = BlendLoudness.base(shares.inc, lock: lock)
        func blocks(_ seconds: Double) -> [Double] {
            let n = Int(Self.sr * seconds)
            return stride(from: 0, through: y.count - n, by: Int(Self.sr * 0.1)).map { at in
                var sum = 0.0
                for i in at..<(at + n) { sum += Double(y[i] * y[i]) }
                let ref = BlendLoudness.reference(progress: Double(at + n / 2) / Double(y.count),
                                                  outBase: outBase, incBase: incBase)
                return 10 * log10(max(sum / Double(n), 1e-12) / ref)
            }
        }
        return (blocks(0.4).map(abs).max()!, -blocks(0.1).min()!)
    }

    /// BREAK: `let k = Float(1)` in `render` (no makeup) — or, in `BlendLoudness.makeupDb`,
    /// `log10(power / reference)` (makeup the wrong way round).
    func testEveryBlendHoldsItsLevel() {
        var worst = (0.0, 0.0)
        var cases: [(BlendKind, Int)] = []
        for bars in [2, 4, 8, 16] { cases += [(.stemSwap, bars), (.crossfade, bars)] }
        cases.append((.stemSwap, 32))
        let parts = Set(StemPart.allCases)
        for (kind, bars) in cases {
            for lock in [[:], [.vocals: 0]] as [[StemPart: Double]] {
                for key in kind == .stemSwap ? [BlendInputs.KeyFit.compatible, .clash] : [.compatible] {
                    for end in kind == .stemSwap ? [nil, 10.0] as [Double?] : [nil] {
                        let i = BlendInputs(tempo: .locked, key: key, outGrid: .bars, incGrid: .bars,
                                            outStems: parts, incStems: parts, outVocalEndBeat: end,
                                            outLock: lock, incLock: lock, lengthBars: bars,
                                            beatSeconds: Self.beatSeconds)
                        guard let s = BlendPlanner.schedule(kind, i) else { XCTFail("no schedule"); continue }
                        XCTAssertEqual(Set(s.out.keys), parts); XCTAssertEqual(Set(s.inc.keys), parts)
                        let (off, dip) = measure(render(s, lock: lock), lock: lock)
                        let name = "\(kind) bars=\(bars) \(key) end=\(end ?? -1) vocalsOff=\(!lock.isEmpty)"
                        XCTAssertLessThan(off, 1.0, "400 ms off the reference — \(name)")
                        XCTAssertLessThan(dip, 6.0, "a hole — \(name)")
                        worst = (max(worst.0, off), max(worst.1, dip))
                    }
                }
            }
        }
        print("BLENDRENDER worst400ms=\(String(format: "%.2f", worst.0))dB worstDip100ms=\(String(format: "%.2f", worst.1))dB")
    }

    /// What the planner lets through still holds its level, and where makeup can't cover the gap
    /// between the two vocals it takes the crossfade.
    /// BREAK: `maxDeviationDb = 100`.
    func testAWideVocalGapTakesTheCrossfade() {
        let parts = Set(StemPart.allCases)
        let cases: [(String, Shares, Double, BlendKind)] = [
            ("vocals .6", Shares(Self.heavy(0.6), Self.heavy(0.6)), 6, .stemSwap),
            ("vocals .6, no headroom", Shares(Self.heavy(0.6), Self.heavy(0.6)), 0, .crossfade),
            ("vocals .8", Shares(Self.heavy(0.8), Self.heavy(0.8)), 6, .crossfade),
            ("unmeasured", Shares(BlendLoudness.unmeasured, BlendLoudness.unmeasured, measured: false), 6, .stemSwap),
            ("usual, no headroom", .usual, 0, .stemSwap),
        ]
        for (name, shares, headroom, expected) in cases {
            var i = BlendInputs(tempo: .locked, key: .compatible, outGrid: .bars, incGrid: .bars,
                                outStems: parts, incStems: parts, lengthBars: 16, beatSeconds: Self.beatSeconds)
            if shares.measured { i.outPower = shares.out; i.incPower = shares.inc }
            i.headroomDb = headroom
            let kind = BlendPlanner.choose(i)
            XCTAssertEqual(kind, expected, name)
            guard let s = BlendPlanner.schedule(kind, i) else { XCTFail("no schedule"); continue }
            let (off, dip) = measure(render(s, lock: [:], shares: shares, headroom: headroom),
                                     lock: [:], shares: shares)
            XCTAssertLessThan(off, BlendPlanner.maxDeviationDb, "400 ms off the reference — \(name)")
            XCTAssertLessThan(dip, 6.0, "a hole — \(name)")
        }
    }
}
