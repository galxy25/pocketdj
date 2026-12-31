import Foundation

/// The part of a song that is worth hearing in DJ Mode: where its first sound is and where its
/// last one is, so a transition finishes before the silence at the end and a song with a long
/// silent opening starts at its music (docs/design/np-dj-mode.md §5b).
///
/// Pure. It reads the 100 ms K-weighted energies `LoudnessAnalyzer.Meter` already collects for
/// volume leveling, so one decode of the file gives both answers.
///
/// "Silence" is relative to the song's own loudness, and is one of two things:
///  • SILENT: at least `silentBelowSong` LU under the song (or under `silentFloorLufs`);
///  • a STEADY noise floor at the very edge of the song: vinyl run-out groove, tape hiss. Its
///    level holds still, which music and fades don't. A song on an album side may have a louder
///    floor (`sideFloorBelowSong`) than a per-song file (`fileFloorBelowSong`).
/// Only the edges are ever looked at: a gap in the middle of a song is never touched. Short
/// clicks (a scratch in the run-out) don't count as sound.
struct SongAudibleSpan: Equatable, Codable, Sendable {
    /// Song seconds of the first and last audible moments (padding included).
    var startSeconds: Double
    var endSeconds: Double
    /// The length that was measured (the whole song or its slice of an album side).
    var measuredSeconds: Double
    /// Where each quiet stretch near the end begins (song seconds, oldest first): what tells the
    /// end of a song on a record from the needle noise or the next song's opening behind it.
    /// nil = measured before this existed.
    var quietFrom: [Double]? = nil

    /// A stretch this far under the song, for this long, can end a song whose end is known.
    static let quietBelowSong: Double = 28
    static let quietStretchSeconds: Double = 2
    /// How much of the end is searched for such stretches.
    static let quietSearchSeconds: Double = 60
    /// A stretch may begin this much before the end the indexer heard.
    static let knownEndSlackSeconds: Double = 2

    static let silentBelowSong: Double = 45
    static let silentFloorLufs: Double = -65
    static let fileFloorBelowSong: Double = 30
    static let sideFloorBelowSong: Double = 22
    /// A steady floor: this much louder than its own median is sound.
    static let floorHeadroom: Double = 5
    /// Of ten 100 ms blocks, this many must be loud for the second to count as sound.
    static let soundBlocksPerSecond = 4
    /// A silent opening shorter than this plays as it is.
    static let minHeadSeconds: Double = 3
    /// Kept in front of the first sound, and after the last one.
    static let leadInSeconds: Double = 0.5
    static let tailPadSeconds: Double = 0.3
    /// Less trailing silence than this isn't worth moving the mix for.
    static let minTailSeconds: Double = 1
    /// Less audible song than this means the measurement can't be trusted: no trim.
    static let minAudibleSeconds: Double = 20

    /// Where DJ Mode starts the song (0 = its own beginning).
    var djStartSeconds: Double { startSeconds > Self.minHeadSeconds ? max(0, startSeconds - Self.leadInSeconds) : 0 }
    /// Where the song is over for DJ Mode; nil = at its own end.
    var djEndSeconds: Double? { measuredSeconds - endSeconds >= Self.minTailSeconds ? endSeconds : nil }

    /// Where the song is over when the indexer heard it end at `knownEnd` (a song on an album
    /// side plays up to 15 s past that, for its fade): the first quiet stretch from there on.
    /// Without a known end, or with no such stretch (a live or gapless side), `djEndSeconds`.
    func djEndSeconds(knownEnd: Double?) -> Double? {
        guard let knownEnd,
              let q = quietFrom?.first(where: { $0 >= knownEnd - Self.knownEndSlackSeconds }) else { return djEndSeconds }
        let end = min(q + Self.tailPadSeconds, djEndSeconds ?? measuredSeconds)
        return end >= Self.minAudibleSeconds && measuredSeconds - end >= Self.minTailSeconds ? end : djEndSeconds
    }

    /// `meanSquares`: the meter's sub-blocks, `hop` seconds each. nil when it can't tell.
    static func detect(meanSquares: [Double], hop: Double = 0.1, songLufs: Double?, onAlbumSide: Bool) -> SongAudibleSpan? {
        guard let song = songLufs, song.isFinite, hop > 0, !meanSquares.isEmpty else { return nil }
        let b = meanSquares.map { max(-120, LoudnessAnalyzer.lufs($0)) }
        let silent = max(song - silentBelowSong, silentFloorLufs)
        let second = max(1, Int((1 / hop).rounded()))

        // The end: digital silence first, then a steady floor under what is left.
        var end = b.count
        let e1 = lastSound(b, end: end, above: silent, second: second)
        if end - e1 >= second { end = e1 }
        if let floor = steadyFloor(b, edge: end, fromEnd: true, second: second,
                                   maxLevel: song - (onAlbumSide ? sideFloorBelowSong : fileFloorBelowSong)) {
            let e2 = lastSound(b, end: end, above: max(silent, floor), second: second)
            if end - e2 >= second { end = e2 }
        }
        // The start: the same, mirrored (always the strict floor: quiet intros are music).
        let r = Array(b.reversed())
        let headFloor = steadyFloor(b, edge: 0, fromEnd: false, second: second, maxLevel: song - fileFloorBelowSong)
        let start = b.count - lastSound(r, end: r.count, above: max(silent, headFloor ?? silent), second: second)

        let total = Double(b.count) * hop
        let s = Double(start) * hop
        let e = min(total, Double(end) * hop + tailPadSeconds)
        guard e - s >= minAudibleSeconds else { return nil }
        return SongAudibleSpan(startSeconds: s, endSeconds: end == b.count ? total : e, measuredSeconds: total,
                                quietFrom: quietStretches(b, below: song - quietBelowSong, second: second, hop: hop))
    }

    /// The starts of the quiet stretches in the last `quietSearchSeconds`. Levels are the median
    /// of 1.1 s, so a click doesn't break a stretch.
    private static func quietStretches(_ b: [Double], below t: Double, second: Int, hop: Double) -> [Double] {
        let half = second / 2, need = Int(quietStretchSeconds) * second
        var out: [Double] = [], run = 0
        for i in max(0, b.count - Int(quietSearchSeconds) * second)..<b.count {
            let level = percentile(Array(b[max(0, i - half)...min(b.count - 1, i + half)]), 0.5)
            run = level < t ? run + 1 : 0
            if run == need { out.append(Double(i - need + 1) * hop) }
        }
        return out
    }

    /// The end (exclusive) of the last second that holds sound; 0 when nothing does.
    private static func lastSound(_ b: [Double], end: Int, above t: Double, second: Int) -> Int {
        let need = max(1, soundBlocksPerSecond * second / 10)
        var e = end
        while e >= second {
            var loud = 0
            for i in (e - second)..<e where b[i] > t { loud += 1 }
            if loud >= need {
                while b[e - 1] <= t { e -= 1 }
                return e
            }
            e -= 1
        }
        return 0
    }

    /// The level just above a steady noise floor at the edge, or nil when the edge is music, a
    /// fade (it slopes) or too loud to be a floor. Tried over 2 s, then over 4 s (crackle).
    private static func steadyFloor(_ b: [Double], edge: Int, fromEnd: Bool, second: Int, maxLevel: Double) -> Double? {
        for seconds in [2, 4] {
            let n = seconds * second
            let lo = fromEnd ? edge - n : edge + second / 5   // past an encoder's / cut's first blocks
            guard lo >= 0, lo + n <= b.count else { continue }
            let w = Array(b[lo..<(lo + n)])
            let m = percentile(w, 0.5)
            let first = percentile(Array(w[..<(n / 2)]), 0.5), last = percentile(Array(w[(n / 2)...]), 0.5)
            guard m <= maxLevel, percentile(w, 0.65) - percentile(w, 0.1) <= 6, abs(first - last) <= 2 else { continue }
            return m + floorHeadroom
        }
        return nil
    }

    private static func percentile(_ v: [Double], _ p: Double) -> Double {
        let s = v.sorted()
        return s[min(s.count - 1, Int((p * Double(s.count - 1)).rounded()))]
    }
}
