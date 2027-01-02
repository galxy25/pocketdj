import Foundation

/// One planned stem blend (np-dj-vibe §2, §4.2): what the DSP plays and where it starts. Pure.
struct DJBlend: Equatable, Sendable {
    var schedule: BlendSchedule
    var inputs: BlendInputs
    /// The leaving song's second at beat 0, as planned (on one of its bar lines, else a beat).
    var startSongSeconds: Double
    /// One beat of the leaving song in ITS OWN seconds (60 / its BPM): the blend is counted on
    /// that song's audio, whatever speed it plays at.
    var songBeatSeconds: Double
    /// One of the leaving song's beats (song seconds), for snapping the real start onto the grid.
    var gridOriginSeconds: Double
    var outRate = 1.0
    var inRate = 1.0
    var inPitch = 0.0
    var preRollSeconds = 0.0
    /// A ⏭'s blend: the listener is waiting, so nothing may hold it to the song's end.
    var isSkip = false
    /// Where the arriving song starts when this blend enters it for its second chorus (§5.3).
    var entrySeconds: Double?
    /// That chorus, and the arriving song's beats at its top (for a jump dropped at the fade start).
    var chorusSeconds: Double?
    var topBeat: BeatFit?

    var endSongSeconds: Double { startSongSeconds + schedule.lengthBeats * songBeatSeconds }

    /// `seconds` moved to the nearest beat of the leaving song.
    func onBeat(_ seconds: Double) -> Double {
        guard songBeatSeconds > 0 else { return seconds }
        return gridOriginSeconds + ((seconds - gridOriginSeconds) / songBeatSeconds).rounded() * songBeatSeconds
    }
}

/// The blend while it plays: the beat is read off the leaving song's render clock, so a late tick
/// lands on the right gains (§4.2). Anything that breaks the blend ends it the same way: the
/// arriving song comes to its base over one beat as the leaving one goes (§4.5).
struct DJBlendConductor: Equatable, Sendable {
    let blend: DJBlend
    /// The leaving song's second at beat 0, as it really started.
    let startSongSeconds: Double
    private(set) var beat = 0.0
    private(set) var gains: BlendGains          // before the locks: the players multiply those in
    private(set) var makeupDb = 0.0
    /// The two low shelves (dB) of an EQ bass swap; 0 in every other blend.
    private(set) var outShelfDb = 0.0
    private(set) var incShelfDb = 0.0
    private var lowAngle = 0.0              // whose bass it is: 0 the leaving song's, π/2 the new one's
    private var rescueAngle = 0.0
    private var rescueFrom: BlendGains?
    private var rescueBeat = 0.0
    private var quietSeconds = 0.0
    private var headroomDb: Double
    private var outNow: [StemPart: Double]      // the locks of the last tick
    private var incNow: [StemPart: Double]
    private var crossing: Cross?

    /// The full song taking over from the arriving stems (`cross`).
    private struct Cross: Equatable, Sendable {
        var stems: Bool                 // stems are still sounding under the full song's rise
        var level: Double               // the two decks together as the cross began (with makeup)
        var stemsPower: Double
        var full: Double
        var elapsed = 0.0
    }

    /// How long the leaving song takes to go once the full song is in.
    static let crossOutSeconds = 0.15

    static let floorGain = 0.1                  // -20 dB
    static let floorSeconds = 0.25

    init(blend: DJBlend, startSongSeconds: Double, headroomDb: Double) {
        self.blend = blend
        self.startSongSeconds = startSongSeconds
        self.headroomDb = headroomDb
        outNow = blend.inputs.outLock
        incNow = blend.inputs.incLock
        gains = blend.schedule.gains(atBeat: 0)
        if blend.schedule.kind == .bassSwapEQ { (outShelfDb, incShelfDb) = blend.schedule.shelfDb(atBeat: 0) }
    }

    private var isBassSwap: Bool { blend.schedule.kind == .bassSwapEQ }

    var rescuing: Bool { rescueFrom != nil }
    var finished: Bool {
        if let c = crossing { return c.elapsed >= StemSync.startLead + Self.crossOutSeconds }
        return rescuing ? beat - rescueBeat >= 1 : beat >= blend.schedule.lengthBeats
    }

    /// A rescue in which the FULL arriving song takes over, `StemSync.startLead` from now: it is
    /// in at once, so the leaving one goes in `crossOutSeconds` rather than a beat, and the makeup
    /// is worked out for exactly that (the level never moves). `stemsFading`: the arriving stems
    /// are on air and cross to it at equal power over the handover's 60 ms.
    mutating func cross(stemsFading: Bool) {
        // An EQ bass swap has no arriving stems to cross from: it just finishes.
        guard !isBassSwap else { rescue(); return }
        let i = blend.inputs
        let out = i.outPower ?? BlendLoudness.unmeasured, inc = i.incPower ?? BlendLoudness.unmeasured
        let stems = BlendLoudness.power(BlendGains(out: [:], inc: gains.inc), out: out, inc: inc,
                                        outLock: outNow, incLock: incNow)
        let full = BlendLoudness.base(inc, lock: [:])
        let both = BlendLoudness.power(gains, out: out, inc: inc, outLock: outNow, incLock: incNow)
        crossing = Cross(stems: stemsFading, level: stemsFading ? both * pow(10, makeupDb / 10) : full,
                         stemsPower: stems, full: full)
        rescueFrom = gains
        rescueBeat = beat
    }

    private mutating func tickCross(_ c: Cross, from: BlendGains) {
        let t = c.elapsed - StemSync.startLead
        let x = c.stems ? min(1, max(0, t / StemSync.handoverFade)) : 1
        let y = min(1, max(0, t / Self.crossOutSeconds))
        gains = BlendGains(out: from.out.mapValues { $0 * cos(y * .pi / 2) },
                           inc: x < 1 ? from.inc : Dictionary(uniqueKeysWithValues: StemPart.allCases.map { ($0, 1) }))
        guard t > 0 else { return }
        let i = blend.inputs
        let leaving = BlendLoudness.power(BlendGains(out: gains.out, inc: [:]),
                                          out: i.outPower ?? BlendLoudness.unmeasured,
                                          inc: i.incPower ?? BlendLoudness.unmeasured, outLock: outNow, incLock: incNow)
        let arriving = c.stemsPower * pow(cos(x * .pi / 2), 2) + c.full * pow(sin(x * .pi / 2), 2)
        // (no slew: this is the gains' own shape)
        makeupDb = BlendLoudness.makeupDb(
            power: leaving + arriving,
            reference: BlendLoudness.reference(progress: y, outBase: c.level, incBase: c.full),
            headroomDb: headroomDb, measured: i.measured)
    }

    mutating func rescue() {
        guard rescueFrom == nil else { return }
        rescueFrom = gains
        rescueBeat = beat
        rescueAngle = lowAngle
    }

    /// `songSeconds`: the leaving song's playhead (nil while its clock can't be read: the beat then
    /// follows `dt`). `dt`: wall seconds since the last tick, for the makeup's slew.
    /// `outLock` / `incLock`: the mutes and gains as they are NOW (nil: as planned).
    mutating func tick(songSeconds: Double?, dt: Double, outLock: [StemPart: Double]? = nil,
                       incLock: [StemPart: Double]? = nil) {
        let timed = beat + max(0, dt) / blend.schedule.beatSeconds
        var next = songSeconds.map { ($0 - startSongSeconds) / blend.songBeatSeconds } ?? timed
        // A rescue must finish even when the clock it was read from has stopped.
        if rescuing { next = max(next, timed) }
        if next.isFinite { beat = max(beat, next) }
        outNow = outLock ?? blend.inputs.outLock
        incNow = incLock ?? blend.inputs.incLock
        if var c = crossing, let from = rescueFrom {
            c.elapsed += max(0, dt)
            crossing = c
            tickCross(c, from: from)
            return
        }
        if let from = rescueFrom {
            let x = min(1, max(0, beat - rescueBeat)) * .pi / 2
            gains = BlendGains(out: from.out.mapValues { $0 * cos(x) },
                               inc: Dictionary(uniqueKeysWithValues: StemPart.allCases.map {
                                   let g = from.inc[$0] ?? 0
                                   return ($0, g + (1 - g) * sin(x))
                               }))
        } else {
            gains = blend.schedule.gains(atBeat: beat)
        }
        if isBassSwap {
            // Two full songs: no part shares to make up for. A rescue turns the bass over from
            // wherever it had got to, and the shelves follow the faders it moves.
            lowAngle = rescuing ? rescueAngle + (.pi / 2 - rescueAngle) * min(1, max(0, beat - rescueBeat))
                                : blend.schedule.lowAngle(atBeat: beat)
            outShelfDb = BlendSchedule.shelfDb(low: cos(lowAngle), fade: gains.out[.other] ?? 0)
            incShelfDb = BlendSchedule.shelfDb(low: sin(lowAngle), fade: gains.inc[.other] ?? 0)
            return
        }
        let i = blend.inputs
        let out = i.outPower ?? BlendLoudness.unmeasured, inc = i.incPower ?? BlendLoudness.unmeasured
        let outNow = outLock ?? i.outLock, incNow = incLock ?? i.incLock
        let target = BlendLoudness.makeupDb(
            power: BlendLoudness.power(gains, out: out, inc: inc, outLock: outNow, incLock: incNow),
            reference: BlendLoudness.reference(progress: rescuing ? 1 : beat / blend.schedule.lengthBeats,
                                               outBase: BlendLoudness.base(out, lock: outNow),
                                               incBase: BlendLoudness.base(inc, lock: incNow)),
            headroomDb: headroomDb, measured: i.measured)
        makeupDb = BlendLoudness.slewed(from: makeupDb, to: target, dt: dt)
    }

    /// §2.3 rule 3 against what the players really have: true once every part of both songs has
    /// been under -20 dB for 250 ms.
    mutating func fellThrough(loudestApplied: Double, dt: Double) -> Bool {
        quietSeconds = loudestApplied < Self.floorGain ? quietSeconds + dt : 0
        return quietSeconds >= Self.floorSeconds
    }
}

/// When and how the song playing now leaves on a stem swap. Pure: the host gathers the facts.
enum DJBlendTiming {
    struct Request: Equatable, Sendable {
        var position = 0.0                  // the leaving song, now (its seconds)
        var exit = 0.0                      // where its sound ends
        var outGrid: BeatFit?               // the beats where the leaving song ends
        var incGrid: BeatFit?               // and where the arriving one starts
        var outBarsTrusted = false
        var incBarsTrusted = false
        var incStart = 0.0                  // where the arriving one starts (its seconds)
        /// Set to enter the arriving song for this chorus: `incGrid` / `incPower` are then the
        /// ones measured there, and the entry is worked out from the vocal swap.
        var chorus: Double?
        var outKey: String?
        var incKey: String?
        var bendKeys = true
        var vocalEnd: Double?               // the leaving song's last sung word, if trusted
        var outStems: Set<StemPart> = []
        var incStems: Set<StemPart> = []
        var outLock: [StemPart: Double] = [:]
        var incLock: [StemPart: Double] = [:]
        var outPower: StemPower?
        var incPower: StemPower?
        var headroomDb = BlendLoudness.maxLevelPlusMakeupDb
        var glideSeconds = 10.0
        /// The arriving song's first sung word from its start (its seconds), if the word times
        /// are trusted.
        var incFirstVocal: Double?
        /// Stems are on disk but not measured yet: the EQ swap waits for its latest start, so a
        /// map that lands in time still gives the stem blend.
        var holdForStems = false
        /// The leaving song's beats were fitted before an early exit: they must hold to the
        /// blend's end, or its last beats are a guess.
        var outMustHold = false
    }

    enum Answer: Equatable, Sendable {
        case no(String)          // this pair gets today's transition
        case wait                // a stem swap, but not yet
        case go(DJBlend)
    }

    /// The handover has to land before beat 0.
    static let startMarginSeconds = 1.5
    /// How long before its latest start a held swap is taken: the plan is asked once a second.
    static let holdSlackSeconds = 1.5
    /// Room to bring the tempos together when they differ.
    static let minGlideSeconds = 4.0

    /// A ⏭'s blend begins at least this far ahead: the handover has to land first.
    static let skipMarginSeconds = 0.4

    /// Nothing may take longer than this to start after a press.
    static let skipMostWaitSeconds = 1.5

    /// ⏭ as a stem swap from the next bar line, else the half-bar, else the beat (np-dj-vibe §7),
    /// whichever comes within `skipMostWaitSeconds`; the arriving song's downbeat goes there. There
    /// is no time to glide, so the leaving song keeps its tempo and the arriving one comes all the
    /// way to it. Its length is the choice nearest the Skip fade, 2 bars when `fast`.
    /// nil: today's skip crossfade.
    static func skip(_ r: Request, fadeSeconds: Double, fast: Bool) -> DJBlend? {
        guard let out = r.outGrid, let into = r.incGrid, r.outPower != nil, r.incPower != nil,
              let ratio = BlendPlanner.foldedRatio(fromBPM: out.bpm, toBPM: into.bpm),
              abs(ratio - 1) <= BlendPlanner.stretchCap + 1e-9 else { return nil }
        let tempo = BlendPlanner.tempoFit(fromBPM: out.bpm, toBPM: into.bpm)
        guard tempo == .locked || tempo == .near else { return nil }
        let songBeat = out.beatSeconds
        var key = BlendPlanner.keyFit(from: r.outKey, to: r.incKey)
        if !r.bendKeys, key.fit == .bendable { key = (.clash, 0) }
        let bars = r.outBarsTrusted && out.onBar
        func lineAfter(beats: Double) -> Double {
            let unit = beats * songBeat, earliest = r.position + skipMarginSeconds
            return out.originSeconds + ((earliest - out.originSeconds) / unit).rounded(.up) * unit
        }
        let start = (bars ? [BlendPlanner.beatsPerBar, 2] : []).map(lineAfter)
            .first { $0 - r.position <= skipMostWaitSeconds } ?? lineAfter(beats: 1)
        var inputs = BlendInputs(tempo: tempo, key: key.fit,
                                 outGrid: bars ? .bars : .beats,
                                 incGrid: r.incBarsTrusted && into.onBar ? .bars : .beats,
                                 outStems: r.outStems, incStems: r.incStems,
                                 outLock: r.outLock, incLock: r.incLock,
                                 beatSeconds: songBeat,
                                 outPower: r.outPower, incPower: r.incPower, headroomDb: r.headroomDb)
        func seconds(_ bars: Int) -> Double { Double(bars) * BlendPlanner.beatsPerBar * songBeat }
        let most = tempo == .near ? 8 : 16
        let wanted = fast ? 2 : BlendPlanner.barChoices.filter { $0 <= 16 }
            .min { abs(seconds($0) - fadeSeconds) < abs(seconds($1) - fadeSeconds) } ?? 2
        for bars in BlendPlanner.barChoices.reversed() where bars <= min(wanted, most) {
            let end = start + seconds(bars)
            guard end <= r.exit + 0.05, start >= out.holdsFrom - 0.05, end <= out.holdsTo + 0.05,
                  r.incStart + seconds(bars) * ratio <= into.holdsTo + 0.05 else { continue }
            inputs.lengthBars = bars
            // Only a last word that falls inside the blend moves the vocal swap.
            inputs.outVocalEndBeat = r.vocalEnd.flatMap { $0 > start && $0 <= end ? (end - $0) / songBeat : nil }
            guard BlendPlanner.choose(inputs) == .stemSwap,
                  let schedule = BlendPlanner.schedule(.stemSwap, inputs) else { continue }
            return DJBlend(schedule: schedule, inputs: inputs, startSongSeconds: start,
                           songBeatSeconds: songBeat, gridOriginSeconds: out.originSeconds,
                           outRate: 1, inRate: ratio, inPitch: key.bendSemitones,
                           preRollSeconds: max(0, start - r.position), isSkip: true)
        }
        return nil
    }

    /// The EQ bass swap, for a pair that can't swap stems (np-dj-vibe §4.4 rung 2): two full
    /// songs on the beat, their low ends trading in the middle. It needs beats on both and tempos
    /// that meet, nothing of the stems, and keys that don't fight. Eight bars when the word times
    /// say one song is not singing through all of them, else four; no length where they say the
    /// two voices would meet.
    static func bassSwap(_ r: Request) -> Answer {
        guard let out = r.outGrid, let into = r.incGrid else { return .no("no beat grid") }
        let tempo = BlendPlanner.tempoFit(fromBPM: out.bpm, toBPM: into.bpm)
        guard tempo == .locked || tempo == .near else { return .no("tempo") }
        let rates = BlendPlanner.meetRates(fromBPM: out.bpm, toBPM: into.bpm)
        let songBeat = out.beatSeconds
        var key = BlendPlanner.keyFit(from: r.outKey, to: r.incKey)
        if !r.bendKeys, key.fit == .bendable { key = (.clash, 0) }
        guard key.fit != .clash else { return .no("keys clash") }
        let outBars = r.outBarsTrusted && out.onBar
        var inputs = BlendInputs(tempo: tempo, key: key.fit, outGrid: outBars ? .bars : .beats,
                                 incGrid: r.incBarsTrusted && into.onBar ? .bars : .beats,
                                 beatSeconds: songBeat / rates.out)
        let lead = startMarginSeconds + (abs(rates.out - 1) > 0.005 ? minGlideSeconds : 0)
        var tooShort = true, voices = false
        for bars in [8, 4] {
            let beats = Double(bars) * BlendPlanner.beatsPerBar
            let unit = outBars ? songBeat * BlendPlanner.beatsPerBar : songBeat
            let start = out.originSeconds + ((r.exit - beats * songBeat - out.originSeconds) / unit + 0.02).rounded(.down) * unit
            guard start >= r.exit / 2, start - r.position >= lead else { continue }
            tooShort = false
            let incLength = beats * songBeat * rates.inc / rates.out
            guard start >= out.holdsFrom - 0.05,
                  !r.outMustHold || start + beats * songBeat <= out.holdsTo + 0.05,
                  r.incStart + incLength <= into.holdsTo + 0.05 else { continue }
            // Where the new song's first word falls on the leaving song's clock.
            if let last = r.vocalEnd, let first = r.incFirstVocal {
                let at = start + (first - r.incStart) * rates.out / rates.inc
                if at < min(last, start + beats * songBeat) { voices = true; continue }
            }
            if bars > 4 {
                // One voice only, over the longer overlap.
                let leavingDone = r.vocalEnd.map { $0 <= start } ?? false
                let arrivingWaits = r.incFirstVocal.map { $0 >= r.incStart + incLength } ?? false
                guard leavingDone || arrivingWaits else { continue }
            }
            inputs.lengthBars = bars
            guard let schedule = BlendPlanner.schedule(.bassSwapEQ, inputs) else { continue }
            if r.holdForStems, start - r.position > lead + holdSlackSeconds { return .wait }
            let runUp = (start - r.position) - startMarginSeconds
            if runUp > r.glideSeconds + startMarginSeconds { return .wait }
            return .go(DJBlend(schedule: schedule, inputs: inputs, startSongSeconds: start,
                               songBeatSeconds: songBeat, gridOriginSeconds: out.originSeconds,
                               outRate: rates.out, inRate: rates.inc, inPitch: key.bendSemitones,
                               preRollSeconds: max(0, min(r.glideSeconds, runUp))))
        }
        return .no(tooShort ? "too little left" : voices ? "two voices" : "beats drift")
    }

    static func answer(_ r: Request) -> Answer {
        guard let out = r.outGrid, let into = r.incGrid else { return .no("no beat grid") }
        // A live blend is judged on what the songs really are, never on assumed shares.
        guard r.outPower != nil, r.incPower != nil else { return .no("not measured") }
        // The verse before the chorus must be muted: the vocals stem, on a trusted bar line.
        if r.chorus != nil {
            guard r.incBarsTrusted, into.onBar, r.incStems.contains(.vocals), (r.incLock[.vocals] ?? 1) > 0
            else { return .no("no clean jump") }
        }
        let outBPM = out.bpm, incBPM = into.bpm, origin = out.originSeconds
        let outBars = r.outBarsTrusted && out.onBar
        let tempo = BlendPlanner.tempoFit(fromBPM: outBPM, toBPM: incBPM)
        guard tempo == .locked || tempo == .near else { return .no("tempo") }
        let rates = BlendPlanner.meetRates(fromBPM: outBPM, toBPM: incBPM)
        let songBeat = out.beatSeconds
        var key = BlendPlanner.keyFit(from: r.outKey, to: r.incKey)
        if !r.bendKeys, key.fit == .bendable { key = (.clash, 0) }
        var inputs = BlendInputs(tempo: tempo, key: key.fit,
                                 outGrid: outBars ? .bars : .beats,
                                 incGrid: r.incBarsTrusted && into.onBar ? .bars : .beats,
                                 outStems: r.outStems, incStems: r.incStems,
                                 outLock: r.outLock, incLock: r.incLock,
                                 beatSeconds: songBeat / rates.out,
                                 outPower: r.outPower, incPower: r.incPower, headroomDb: r.headroomDb)
        let needsGlide = abs(rates.out - 1) > 0.005
        let lead = startMarginSeconds + (needsGlide ? minGlideSeconds : 0)

        var tooShort = true, drifted = false
        for bars in BlendPlanner.barChoices.reversed() where bars <= (tempo == .near ? 8 : 16) {
            let beats = Double(bars) * BlendPlanner.beatsPerBar
            let latest = r.exit - beats * songBeat
            // The bar line (else beat) at or before the latest start.
            let unit = outBars ? songBeat * BlendPlanner.beatsPerBar : songBeat
            let start = origin + ((latest - origin) / unit + 0.02).rounded(.down) * unit
            // Never more than the song's second half.
            guard start >= r.exit / 2, start - r.position >= lead else { continue }
            tooShort = false
            // Counted beats are only as good as the measured ones at the blend's far end.
            // `beats` are the leaving song's: an octave pair's arriving song counts twice or half as
            // many, so its stretch is taken in its own seconds.
            guard start >= out.holdsFrom - 0.05,
                  !r.outMustHold || start + beats * songBeat <= out.holdsTo + 0.05,
                  r.chorus != nil || r.incStart + beats * songBeat * rates.inc / rates.out <= into.holdsTo + 0.05
            else { drifted = true; continue }
            inputs.lengthBars = bars
            inputs.outVocalEndBeat = r.vocalEnd.map { (start + beats * songBeat - $0) / songBeat }
            guard BlendPlanner.choose(inputs) == .stemSwap,
                  let schedule = BlendPlanner.schedule(.stemSwap, inputs) else { continue }
            var entry: Double?
            if let chorus = r.chorus {
                let perBeat = songBeat * rates.inc / rates.out
                guard let at = RidePlanner.entry(chorusSeconds: chorus, swapBeat: schedule.vocalSwapBeat,
                                                 secondsPerBeat: perBeat, grid: into),
                      at >= into.holdsFrom - 0.05, at + beats * perBeat <= into.holdsTo + 0.05 else { continue }
                entry = at
            }
            let runUp = (start - r.position) - startMarginSeconds
            if runUp > r.glideSeconds + startMarginSeconds { return .wait }
            return .go(DJBlend(schedule: schedule, inputs: inputs, startSongSeconds: start,
                               songBeatSeconds: songBeat, gridOriginSeconds: origin,
                               outRate: rates.out, inRate: rates.inc, inPitch: key.bendSemitones,
                               preRollSeconds: max(0, min(r.glideSeconds, runUp)), entrySeconds: entry,
                               chorusSeconds: entry == nil ? nil : r.chorus))
        }
        return .no(tooShort ? "too little left" : drifted ? "beats drift" : "level or stems")
    }
}

/// The last refusal, so that the plan is not worked out again on the main actor every second. Only
/// a later position can reuse it: an earlier one (a seek back) has room for longer blends.
struct DJBlendMemo {
    private var refused: (request: DJBlendTiming.Request, position: Double, why: String)?
    private(set) var computed = 0

    mutating func answer(_ r: DJBlendTiming.Request,
                         using plan: (DJBlendTiming.Request) -> DJBlendTiming.Answer = DJBlendTiming.answer)
        -> DJBlendTiming.Answer {
        var same = r
        same.position = 0
        if let m = refused, m.request == same, r.position >= m.position { return .no(m.why) }
        computed += 1
        let answer = plan(r)
        if case .no(let why) = answer { refused = (same, r.position, why) }
        return answer
    }
}
