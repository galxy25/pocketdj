import Foundation

/// Where DJ Mode may leave a song early (np-dj-vibe §5.2) or enter it late (§5.3). Pure.
enum RidePlanner {
    /// "its okay to end a song like up to 45 seconds early": never before this far from the audible end.
    static let maxEarlySeconds = 45.0
    /// Leaving any later than this isn't worth moving the mix for.
    static let minEarlySeconds = 1.0
    /// No bar lines to trust: this long after the last word.
    static let afterVocalSeconds = 8.0
    static let barsAfterPhrase = 4

    // MARK: Entering at the second chorus (§5.3)

    /// The second chorus starts inside this part of the song, with this much song after it.
    static let chorusFrom = 0.25, chorusTo = 0.60
    static let songAfterChorusMs = 60_000
    static let sectionsApartMs = 15_000
    /// The voice after the start against the voice before it (about +3 dB).
    static let voiceRise: Float = 1.41

    /// The second chorus, when a song may be entered for it; any miss is nil (start at the top).
    /// `starts`: repeated sung sections of 4 s or more, in order, already snapped to bar lines.
    /// `barLines`: of a trusted grid only. `envelope`: the vocals stem per 100 ms. `louder`: the
    /// full mix rises there too.
    static func chorusEntry(starts: [Int], barLines: [Int]?, beatMs: Double, envelope: [Float]?,
                            lengthMs: Int, louder: Bool, audibleEndMs: Int? = nil) -> Int? {
        guard louder, starts.count >= 2, starts[1] - starts[0] >= sectionsApartMs, lengthMs > 0, beatMs > 0,
              let barLines, let envelope else { return nil }
        let at = starts[1]
        guard barLines.contains(where: { Double(abs($0 - at)) <= beatMs }),
              voiceRises(envelope, at: at, beatMs: beatMs),
              Double(at) >= chorusFrom * Double(lengthMs), Double(at) <= chorusTo * Double(lengthMs),
              (audibleEndMs ?? lengthMs) - at >= songAfterChorusMs else { return nil }
        return at
    }

    /// The voice comes up within a beat of `ms`.
    static func voiceRises(_ envelope: [Float], at ms: Int, beatMs: Double) -> Bool {
        let half = 5        // half a second of envelope either side
        let first = Int(((Double(ms) - beatMs) / 100).rounded(.down))
        let last = Int(((Double(ms) + beatMs) / 100).rounded(.up))
        guard first <= last else { return false }
        return (first...last).contains { i in
            guard i - half >= 0, i + half <= envelope.count else { return false }
            let before = envelope[(i - half)..<i].reduce(0, +) / Float(half)
            let after = envelope[i..<(i + half)].reduce(0, +) / Float(half)
            return after > max(SongMapBuilder.voiceFloor, before * voiceRise)
        }
    }

    /// Where the arriving song starts so its chorus lands on the vocal swap: on a bar line of its
    /// own. `secondsPerBeat`: its song seconds in one beat of the blend. nil: no bar line puts the
    /// chorus within one of its beats of the swap.
    static func entry(chorusSeconds: Double, swapBeat: Double, secondsPerBeat: Double, grid: BeatFit) -> Double? {
        guard grid.onBar, grid.beatSeconds > 0, secondsPerBeat > 0 else { return nil }
        let lead = swapBeat * secondsPerBeat, bar = grid.beatSeconds * BlendPlanner.beatsPerBar
        let at = grid.originSeconds + ((chorusSeconds - lead - grid.originSeconds) / bar).rounded() * bar
        // (an entry at the very top is no jump)
        guard at >= bar, abs(chorusSeconds - at - lead) <= grid.beatSeconds + 0.001 else { return nil }
        return at
    }

    /// The end of the transition out, or nil for today's exit: no trusted vocal end, or the singing
    /// runs to (nearly) the end.
    /// `habitSeconds`: how early this listener usually leaves a song (§5.2). It takes the place of
    /// the default, inside the same cap. The exit is the END of the mix, so the last words still
    /// get `afterVocalSeconds`.
    static func exit(map: SongMap?, audibleEndSeconds: Double, habitSeconds: Double? = nil) -> Double? {
        guard let map, map.trust.vocalEnd, let vocalMs = map.vocalEndMs, vocalMs > 0,
              audibleEndSeconds.isFinite, audibleEndSeconds > 0 else { return nil }
        var exit = Double(vocalMs) / 1000 + afterVocalSeconds
        if map.trust.bars, let bars = map.barLinesMs, bars.count >= 2, let phrases = map.phraseLinesMs {
            // The first phrase line after the last word, then four more bars of the record.
            guard let line = phrases.first(where: { $0 >= vocalMs }), let i = bars.firstIndex(of: line) else { return nil }
            let last = bars.count - 1
            let ms = i + barsAfterPhrase <= last
                ? bars[i + barsAfterPhrase]
                : bars[last] + (i + barsAfterPhrase - last) * (bars[last] - bars[last - 1])
            exit = Double(ms) / 1000
        }
        let sung = Double(vocalMs) / 1000 + (habitSeconds == nil ? 0 : afterVocalSeconds)
        let floor = max(sung, audibleEndSeconds - maxEarlySeconds, audibleEndSeconds / 2)
        if let habit = habitSeconds {
            exit = audibleEndSeconds - habit
            if map.trust.bars, let bar = (map.barLinesMs ?? []).map({ Double($0) / 1000 })
                .filter({ $0 >= floor }).min(by: { abs($0 - exit) < abs($1 - exit) }) {
                exit = bar
            }
        }
        // (a short song is never cut to less than half)
        exit = max(exit, floor)
        return audibleEndSeconds - exit >= minEarlySeconds ? exit : nil
    }
}

/// "At most one transition in four, never twice in a row" (§9 decision 3).
struct DJJumpPacer: Equatable, Sendable {
    static let transitionsBetween = 3
    /// Starts at 0: a relaunch must not allow a jump right after the last one.
    private(set) var since = 0

    var mayJump: Bool { since >= Self.transitionsBetween }
    mutating func note(jumped: Bool) { since = jumped ? 0 : since + 1 }
}
