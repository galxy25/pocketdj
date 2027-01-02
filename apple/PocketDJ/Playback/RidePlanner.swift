import Foundation

/// Where DJ Mode may leave a song early (np-dj-vibe §5.2). Pure. Seconds on the song's own clock.
enum RidePlanner {
    /// "its okay to end a song like up to 45 seconds early": never before this far from the audible end.
    static let maxEarlySeconds = 45.0
    /// Leaving any later than this isn't worth moving the mix for.
    static let minEarlySeconds = 1.0
    /// No bar lines to trust: this long after the last word.
    static let afterVocalSeconds = 8.0
    static let barsAfterPhrase = 4

    /// The end of the transition out, or nil for today's exit: no trusted vocal end, or the singing
    /// runs to (nearly) the end.
    static func exit(map: SongMap?, audibleEndSeconds: Double) -> Double? {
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
        // (a short song is never cut to less than half)
        exit = max(exit, audibleEndSeconds - maxEarlySeconds, audibleEndSeconds / 2)
        return audibleEndSeconds - exit >= minEarlySeconds ? exit : nil
    }
}
