import Foundation

/// Constant loudness through a blend (np-dj-vibe §3). Pure. Songs are leveled on their full mix,
/// so a song's full mix is power 1 here and a part is its share of it. The songs are different
/// audio, so powers add.
enum BlendLoudness {
    /// Used for a song whose stems haven't been measured (`StemPowerMeter`).
    static let unmeasured = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])
    static let makeupRange = -4.0...3.0          // dB
    static let makeupSlewDbPerSecond = 6.0
    /// Leveling plus makeup is at most this on a song (§3.3).
    static let maxLevelPlusMakeupDb = LoudnessLeveling.maxGainDb

    /// The blend's output power: (schedule gain × lock gain)² × the part's share, over both songs.
    static func power(_ g: BlendGains, out: StemPower, inc: StemPower,
                      outLock: [StemPart: Double], incLock: [StemPart: Double]) -> Double {
        let l = g.locked(out: outLock, inc: incLock)
        return StemPart.allCases.reduce(0) { sum, p in
            sum + (l.out[p] ?? 0) * (l.out[p] ?? 0) * (out.share[p] ?? 0)
                + (l.inc[p] ?? 0) * (l.inc[p] ?? 0) * (inc.share[p] ?? 0)
        }
    }

    /// One song's own level under its lock — what the listener hears of it outside a blend.
    static func base(_ song: StemPower, lock: [StemPart: Double]) -> Double {
        StemPart.allCases.reduce(0) { $0 + (lock[$1] ?? 1) * (lock[$1] ?? 1) * (song.share[$1] ?? 0) }
    }

    /// The straight line, in dB, from the leaving song's level to the arriving one's.
    static func reference(progress: Double, outBase: Double, incBase: Double) -> Double {
        let p = min(1, max(0, progress))
        guard outBase > 0, incBase > 0 else { return (1 - p) * outBase + p * incBase }
        return pow(outBase, 1 - p) * pow(incBase, p)
    }

    /// The correction, the same on both songs. `headroomDb` = 6 − the louder leveling gain of the
    /// two: positive makeup yields first. Half the range when a song's shares are assumed.
    static func makeupDb(power: Double, reference: Double, headroomDb: Double, measured: Bool = true) -> Double {
        let scale = measured ? 1.0 : 0.5
        let top = max(0, min(makeupRange.upperBound * scale, headroomDb))
        guard reference > 0, power.isFinite, reference.isFinite else { return 0 }
        guard power > 0 else { return top }
        return min(top, max(makeupRange.lowerBound * scale, 10 * log10(reference / power)))
    }

    /// How far from the reference `s` still is after makeup, at worst, in dB over 400 ms: the
    /// makeup slewed as it will be played, applied to the shares (assumed ones when unmeasured).
    static func worstDeviationDb(_ s: BlendSchedule, _ i: BlendInputs) -> Double {
        let out = i.outPower ?? unmeasured, inc = i.incPower ?? unmeasured
        let outBase = base(out, lock: i.outLock), incBase = base(inc, lock: i.incLock)
        let dt = 0.02, window = 20
        let steps = max(window, Int((s.lengthSeconds / dt).rounded()))
        var got: [Double] = [], want: [Double] = []
        var makeup: Double?
        for n in 0..<steps {
            let beat = Double(n) * dt / s.beatSeconds
            let p = power(s.gains(atBeat: beat), out: out, inc: inc, outLock: i.outLock, incLock: i.incLock)
            let ref = reference(progress: beat / s.lengthBeats, outBase: outBase, incBase: incBase)
            let target = makeupDb(power: p, reference: ref, headroomDb: i.headroomDb, measured: i.measured)
            makeup = makeup.map { slewed(from: $0, to: target, dt: dt) } ?? target
            got.append(p * pow(10, makeup! / 10))
            want.append(ref)
        }
        var worst = 0.0, g = 0.0, w = 0.0
        for n in 0..<steps {
            g += got[n]; w += want[n]
            if n >= window { g -= got[n - window]; w -= want[n - window] }
            if n >= window - 1, w > 0 { worst = max(worst, abs(10 * log10(max(g, 1e-12) / w))) }
        }
        return worst
    }

    /// `current` moved towards `target` by at most the slew rate over `dt`.
    static func slewed(from current: Double, to target: Double, dt: Double) -> Double {
        let step = makeupSlewDbPerSecond * max(0, dt)
        return min(current + step, max(current - step, target))
    }
}
