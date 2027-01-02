import Foundation

/// DJ Mode's stem blend (np-dj-vibe §2): who sounds, and how loud, at each beat of a transition.
/// Pure — the DSP only asks "what are the gains at beat b". Three kinds so far; the others of §2.1
/// (drum bridge, vocal ride, breakdown drop) and `hurried` come with their stages.
enum BlendKind: String, Codable, Sendable {
    case stemSwap        // drums + bass swap on the one; the old vocal rides the new rhythm
    case crossfade       // today's equal-power fade
    case bassSwapEQ      // no stems: two full songs, the low shelves trade on one beat
}

/// One part of one song: gains at beats, joined by equal-power (quarter-sine) segments.
struct BlendLane: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        var beat: Double
        var gain: Double
    }
    var points: [Point]

    init(_ points: [(Double, Double)]) { self.points = points.map { Point(beat: $0.0, gain: $0.1) } }

    func gain(atBeat b: Double) -> Double {
        guard let first = points.first, let last = points.last else { return 0 }
        guard b.isFinite else { return first.gain }
        if b <= first.beat { return first.gain }
        if b >= last.beat { return last.gain }
        let i = points.firstIndex { $0.beat > b }!
        let from = points[i - 1], to = points[i]
        let t = (b - from.beat) / (to.beat - from.beat)
        // A rise follows sin, a fall follows cos: two parts trading places keep their power sum.
        return to.gain >= from.gain
            ? from.gain + (to.gain - from.gain) * sin(t * .pi / 2)
            : to.gain + (from.gain - to.gain) * cos(t * .pi / 2)
    }
}

/// Part gains of both songs at one instant. A missing part reads as 0.
struct BlendGains: Equatable, Sendable {
    var out: [StemPart: Double]      // the song leaving
    var inc: [StemPart: Double]      // the song arriving

    /// What the players get: the locks multiply, they are never overridden (§2.3 rule 5). A part
    /// a lock says nothing about is at full.
    func locked(out outLock: [StemPart: Double], inc incLock: [StemPart: Double]) -> BlendGains {
        var r = self
        for p in StemPart.allCases {
            r.out[p] = (out[p] ?? 0) * (outLock[p] ?? 1)
            r.inc[p] = (inc[p] ?? 0) * (incLock[p] ?? 1)
        }
        return r
    }
}

struct BlendSchedule: Equatable, Sendable {
    var kind: BlendKind
    var lengthBeats: Double
    var beatSeconds: Double                  // see `BlendInputs.beatSeconds`
    var barAligned: Bool                     // false: beats are only a time unit
    var out: [StemPart: BlendLane]
    var inc: [StemPart: BlendLane]
    /// The old vocal is gone; the new one may sing.
    var vocalSwapBeat: Double
    var lengthSeconds: Double { lengthBeats * beatSeconds }

    // `.bassSwapEQ`: a deck's lows are its shelf times its fader. The two decks' lows always sum
    // to one song's power: `cos` and `sin` of an angle that turns over the beat at `vocalSwapBeat`.

    func lowAngle(atBeat b: Double) -> Double { min(max(b - vocalSwapBeat, 0), 1) * .pi / 2 }

    /// The shelf that leaves a deck at `fade` with `low` of its own bass: above 0 dB it makes up
    /// for the fader, so the lows never exceed the song's own level.
    static func shelfDb(low: Double, fade: Double) -> Double {
        // (a `cos` of a quarter turn is not quite 0: over an equally tiny fader it would read as unity)
        guard low > 1e-6, fade > 0 else { return BlendPlanner.shelfCutDb }
        return min(max(20 * log10(low / fade), BlendPlanner.shelfCutDb), BlendPlanner.shelfMostDb)
    }

    /// Both decks' shelves (dB) at beat `b` of an untouched swap.
    func shelfDb(atBeat b: Double) -> (out: Double, inc: Double) {
        let g = gains(atBeat: b), angle = lowAngle(atBeat: b)
        return (Self.shelfDb(low: cos(angle), fade: g.out[.other] ?? 0),
                Self.shelfDb(low: sin(angle), fade: g.inc[.other] ?? 0))
    }

    /// Before the locks (`BlendGains.locked`).
    func gains(atBeat b: Double) -> BlendGains {
        BlendGains(out: out.mapValues { $0.gain(atBeat: b) }, inc: inc.mapValues { $0.gain(atBeat: b) })
    }
}

struct BlendInputs: Equatable, Sendable {
    enum TempoFit: Equatable, Sendable { case locked, near, far, unknown }
    enum KeyFit: Equatable, Sendable { case compatible, bendable, clash, unknown }
    enum GridTrust: Equatable, Sendable { case bars, beats, none }

    var tempo: TempoFit = .unknown
    var key: KeyFit = .unknown
    var outGrid: GridTrust = .none
    var incGrid: GridTrust = .none
    var outStems: Set<StemPart> = []         // complete on disk
    var incStems: Set<StemPart> = []
    /// Beats (the leaving song's) before the exit, the blend's end, at which the last sung word ends.
    var outVocalEndBeat: Double?
    var outLock: [StemPart: Double] = [:]    // 0 = muted; absent = full
    var incLock: [StemPart: Double] = [:]
    var lengthBars: Int = 16                 // 2, 4, 8, 16 or 32
    /// Wall seconds of one beat of the LEAVING song at the meet tempo: 60 / (its BPM × its rate).
    /// The blend's beats are that song's beats, counted on its own audio. In a half/double-time
    /// pair the arriving song has two (or half a) beat in each of them.
    var beatSeconds: Double = 0.5
    /// Measured stem shares (`StemPowerMeter`); nil = unmeasured.
    var outPower: StemPower?
    var incPower: StemPower?
    /// 6 dB less the louder leveling gain of the two (§3.3): how far makeup may go up.
    var headroomDb: Double = BlendLoudness.maxLevelPlusMakeupDb

    var measured: Bool { outPower != nil && incPower != nil }
}

enum BlendPlanner {
    static let beatsPerBar = 4.0
    /// Tempo gaps (a fraction of the ratio) up to which two rhythm sections count as one tempo /
    /// can meet in the middle.
    static let lockedGap = 0.03, nearGap = 0.08
    /// No single part is stretched further than this inside a stem blend (§2.4).
    static let stretchCap = 0.04
    static let barChoices = [2, 4, 8, 16, 32]
    /// A stem swap whose level would still be further than this from the reference after makeup is
    /// not played: constant level comes first.
    static let maxDeviationDb = 1.5
    static let vocalFadeBeats = 2.0
    /// The EQ bass swap's shelf (np-dj-vibe §4.4 rung 2): its corner, and how far the song that
    /// has not got the bass is held down.
    static let shelfHz = 200.0
    static let shelfCutDb = -30.0
    /// A deck half-faded needs +3 dB; no schedule asks for more.
    static let shelfMostDb = 6.0

    // MARK: Fits

    /// `ratio` moved by whole octaves to the one nearest 1: half and double time are the same beat.
    /// (`AutoTransition.octaveFolded` only folds outside 0.5…2, which would stretch such a pair √2.)
    static func foldedRatio(fromBPM a: Double, toBPM b: Double) -> Double? {
        guard a > 0, b > 0, a.isFinite, b.isFinite else { return nil }
        var r = a / b
        while r > 2.0.squareRoot() { r /= 2 }
        while r < 0.5.squareRoot() { r *= 2 }
        return r
    }

    static func tempoFit(fromBPM a: Double?, toBPM b: Double?) -> BlendInputs.TempoFit {
        guard let a, let b, let r = foldedRatio(fromBPM: a, toBPM: b) else { return .unknown }
        let gap = max(r, 1 / r) - 1
        if gap <= lockedGap + 1e-9 { return .locked }
        return gap <= nearGap + 1e-9 ? .near : .far
    }

    /// The tempo multipliers that meet in the middle, each within `stretchCap`.
    static func meetRates(fromBPM a: Double, toBPM b: Double) -> (out: Double, inc: Double) {
        guard let r = foldedRatio(fromBPM: a, toBPM: b) else { return (1, 1) }
        let split = r.squareRoot()
        func cap(_ x: Double) -> Double { min(max(x, 1 - stretchCap), 1 + stretchCap) }
        return (cap(1 / split), cap(split))
    }

    /// The key fit, and for `.bendable` the semitones (±1) the arriving song bends by. One semitone
    /// up is seven hours round the Camelot wheel.
    static func keyFit(from a: String?, to b: String?) -> (fit: BlendInputs.KeyFit, bendSemitones: Double) {
        guard let a, let b, Camelot.parse(a) != nil, let y = Camelot.parse(b) else { return (.unknown, 0) }
        let letter = b.trimmingCharacters(in: .whitespaces).uppercased().suffix(1)
        func related(_ num: Int) -> Bool { SimilarityFamilies.camelotRelatedness(a, "\(num)\(letter)") >= 0.6 }
        if related(y.num) { return (.compatible, 0) }
        if related((y.num - 1 + 7) % 12 + 1) { return (.bendable, 1) }
        if related((y.num - 1 + 5) % 12 + 1) { return (.bendable, -1) }
        return (.clash, 0)
    }

    /// The longest blend the fit allows that the audio left can hold (§2.4: 16 bars, 8 when the
    /// tempos only meet). nil when not even two bars fit.
    static func bars(tempo: BlendInputs.TempoFit, secondsAvailable: Double, beatSeconds: Double) -> Int? {
        let most = tempo == .near ? 8 : 16
        guard beatSeconds > 0 else { return nil }
        return barChoices.last { $0 <= most && Double($0) * beatsPerBar * beatSeconds <= secondsAvailable }
    }

    // MARK: Choose

    static func eligible(_ i: BlendInputs) -> [BlendKind] {
        guard stemSwapPossible(i), let s = schedule(.stemSwap, i),
              BlendLoudness.worstDeviationDb(s, i) <= maxDeviationDb else { return [.crossfade] }
        return [.stemSwap, .crossfade]
    }

    static func choose(_ i: BlendInputs) -> BlendKind { eligible(i)[0] }

    /// Whether the songs allow a stem swap at all, before its level is judged.
    static func stemSwapPossible(_ i: BlendInputs) -> Bool {
        guard i.tempo == .locked || i.tempo == .near, i.outGrid != .none, i.incGrid != .none,
              i.beatSeconds > 0, i.beatSeconds.isFinite, barChoices.contains(i.lengthBars) else { return false }
        // Each song's parts the lock leaves audible are on disk.
        let outNeeds = StemPart.allCases.filter { (i.outLock[$0] ?? 1) > 0 }
        let incNeeds = StemPart.allCases.filter { (i.incLock[$0] ?? 1) > 0 }
        guard Set(outNeeds).isSubset(of: i.outStems), Set(incNeeds).isSubset(of: i.incStems) else { return false }
        // "Never empty" (rule 3) needs a drum, bass or other part audible on BOTH songs: a lock
        // down to the vocal alone would leave a hole at the swap.
        return [StemPart.drums, .bass, .other].contains { outNeeds.contains($0) && incNeeds.contains($0) }
    }

    // MARK: Schedules

    /// nil when there is no blend to build (no beat length, no bars).
    static func schedule(_ kind: BlendKind, _ i: BlendInputs) -> BlendSchedule? {
        guard i.beatSeconds > 0, i.beatSeconds.isFinite, i.lengthBars > 0 else { return nil }
        let bars = i.tempo == .near ? min(i.lengthBars, 8) : i.lengthBars
        let length = Double(bars) * beatsPerBar
        let barAligned = i.outGrid == .bars && i.incGrid == .bars
        func make(_ out: [StemPart: BlendLane], _ inc: [StemPart: BlendLane], swap: Double) -> BlendSchedule {
            BlendSchedule(kind: kind, lengthBeats: length, beatSeconds: i.beatSeconds, barAligned: barAligned,
                          out: out, inc: inc, vocalSwapBeat: swap)
        }
        func all(_ lane: BlendLane) -> [StemPart: BlendLane] {
            Dictionary(uniqueKeysWithValues: StemPart.allCases.map { ($0, lane) })
        }
        let crossOut = all(BlendLane([(0, 1), (length, 0)])), crossIn = all(BlendLane([(0, 0), (length, 1)]))
        if kind == .bassSwapEQ {
            // The whole songs cross at equal power; the bass changes hands over one beat, on the
            // bar line in the middle (`BlendSchedule.shelfDb`).
            return make(crossOut, crossIn, swap: (Double(bars) / 2).rounded(.down) * beatsPerBar)
        }
        guard kind == .stemSwap else { return make(crossOut, crossIn, swap: length) }

        // The old vocal is gone by a bar line: three quarters through, or the first one that leaves
        // its two-beat fade after its last sung word — never before bar 1, never later than a bar
        // from the end.
        var swap = (Double(bars) * 0.75).rounded(.down) * beatsPerBar
        if let end = i.outVocalEndBeat, end.isFinite {
            swap = ((length - end + vocalFadeBeats) / beatsPerBar).rounded(.up) * beatsPerBar
        }
        swap = min(max(swap, beatsPerBar), length - beatsPerBar)

        /// Full until `at`, gone one beat later; and the other way round.
        func leaves(_ at: Double) -> BlendLane { BlendLane([(at, 1), (at + 1, 0)]) }
        func enters(_ at: Double) -> BlendLane { BlendLane([(at, 0), (at + 1, 1)]) }

        var out: [StemPart: BlendLane] = [.drums: leaves(0), .vocals: BlendLane([(swap - vocalFadeBeats, 1), (swap, 0)])]
        var inc: [StemPart: BlendLane] = [.drums: enters(0), .vocals: enters(swap)]
        if i.key == .compatible || i.key == .bendable {
            out[.bass] = leaves(0)
            inc[.bass] = enters(0)
            let from = (length / 4).rounded(), to = (length * 3 / 4).rounded()
            out[.other] = BlendLane([(from, 1), (to, 0)])
            inc[.other] = BlendLane([(from, 0), (to, 1)])
        } else {
            // Keys that fight: only the drums cross. Every tonal part of the old song leaves
            // together at the swap, as the new ones arrive.
            out[.bass] = leaves(swap); out[.other] = leaves(swap)
            inc[.bass] = enters(swap); inc[.other] = enters(swap)
        }
        return make(out, inc, swap: swap)
    }
}
