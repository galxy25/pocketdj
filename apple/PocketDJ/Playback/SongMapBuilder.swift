import Foundation

/// Builds a `SongMap` from what is on the device (np-dj-vibe §5.1). Pure.
enum SongMapBuilder {
    typealias Word = RipsStore.TimedLyricsSidecar.Word

    /// `vocalEnvelope` / `loudness`: linear RMS per 100 ms of the vocals stem / the full mix.
    static func build(words: [Word]?, grid: RipsStore.BeatGridSidecar?, tempoConfidence: Double?,
                      vocalEnvelope: [Float]?, loudness: [Float]?, lengthMs: Int,
                      audibleEndMs: Int? = nil) -> SongMap {
        var map = SongMap(lengthMs: lengthMs)
        let words = (words ?? []).filter { $0.endMs > $0.startMs }.sorted { $0.startMs < $1.startMs }

        // Bar lines: only a steady grid the analyser is sure enough of (§2.5).
        if let grid, grid.steady == true, (tempoConfidence ?? 0) >= 0.3, grid.downbeatsMs.count >= 2 {
            map.barLinesMs = grid.downbeatsMs
            map.phraseLinesMs = stride(from: 0, to: grid.downbeatsMs.count, by: 4).map { grid.downbeatsMs[$0] }
            map.trust.bars = true
        }

        vocalEnd(&map, words: words, envelope: vocalEnvelope)

        var starts = repeatedStarts(words)
        if let bars = map.barLinesMs {
            let beat = grid?.beatGridBpm.flatMap { $0 > 0 ? 60_000 / $0 : nil } ?? Double(bars[1] - bars[0]) / 4
            starts = starts.map { s in
                let near = bars.min { abs($0 - s) < abs($1 - s) } ?? s
                return Double(abs(near - s)) <= beat ? near : s
            }
        }
        map.chorusStartsMs = starts
        // A chorus is trusted when the full mix gets louder as the second one starts.
        if starts.count >= 2, let loudness { map.trust.chorus = rises(loudness, at: starts[1]) }
        if let bars = map.barLinesMs {
            let beatMs = grid?.beatGridBpm.flatMap { $0 > 0 ? 60_000 / $0 : nil } ?? Double(bars[1] - bars[0]) / 4
            map.chorusEntryMs = RidePlanner.chorusEntry(starts: starts, barLines: bars, beatMs: beatMs,
                                                        envelope: vocalEnvelope, lengthMs: lengthMs,
                                                        louder: map.trust.chorus, audibleEndMs: audibleEndMs)
        }
        return map
    }

    // MARK: Voice

    static let voiceFloor: Float = 0.006          // about -44 dBFS
    static let agreeMs = 4_000
    static let enoughWords = 40
    static let enoughVoiceMs = 20_000

    /// Where the vocals stem is really sounding.
    static func voiceSpans(_ envelope: [Float]) -> [SongMap.Span] {
        guard !envelope.isEmpty else { return [] }
        let sorted = envelope.sorted()
        let loud = sorted[Int(Double(sorted.count - 1) * 0.95)]
        let floor = max(voiceFloor, loud * 0.08)  // stem bleed sits well under the voice
        var spans: [SongMap.Span] = []
        for (i, level) in envelope.enumerated() where level > floor {
            if let last = spans.last, i * 100 - last.endMs <= 1_000 {
                spans[spans.count - 1].endMs = (i + 1) * 100
            } else {
                spans.append(.init(startMs: i * 100, endMs: (i + 1) * 100))
            }
        }
        return spans.filter { $0.endMs - $0.startMs >= 300 }
    }

    /// Where the words are sung: gaps up to a second are one phrase, as in `voiceSpans`.
    static func sungSpans(_ words: [Word]) -> [SongMap.Span] {
        var spans: [SongMap.Span] = []
        for w in words.sorted(by: { $0.startMs < $1.startMs }) {
            if let last = spans.last, w.startMs - last.endMs <= 1_000 {
                spans[spans.count - 1].endMs = max(last.endMs, w.endMs)
            } else {
                spans.append(.init(startMs: w.startMs, endMs: max(w.startMs, w.endMs)))
            }
        }
        return spans
    }

    private static func vocalEnd(_ map: inout SongMap, words: [Word], envelope: [Float]?) {
        let lastWord = words.map(\.endMs).max()
        guard let envelope else {
            // Words alone: only when there are enough of them.
            if words.count >= enoughWords {
                map.vocalEndMs = lastWord
                map.vocalSpans = sungSpans(words)
                map.trust.vocalEnd = true
            }
            return
        }
        map.vocalSpans = voiceSpans(envelope)
        guard let heard = map.vocalSpans.last?.endMs else { return }
        map.vocalEndMs = heard
        if let lastWord {
            map.trust.vocalEnd = abs(heard - lastWord) <= agreeMs
        } else {
            map.trust.vocalEnd = map.vocalSpans.reduce(0) { $0 + $1.endMs - $1.startMs } >= enoughVoiceMs
        }
    }

    // MARK: Choruses

    static let minRunWords = 6
    static let minSectionMs = 4_000
    static let minApartMs = 15_000

    /// Starts of sung sections that come round again, in order (empty unless there are two).
    static func repeatedStarts(_ words: [Word]) -> [Int] {
        typealias Sung = (text: String, start: Int, end: Int)
        let kept = words.prefix(2_000).compactMap { w -> Sung? in
            let t = w.text.lowercased().filter { $0.isLetter || $0.isNumber }
            return t.isEmpty ? nil : (t, w.startMs, w.endMs)
        }
        let n = kept.count
        guard n >= minRunWords * 2 else { return [] }
        var ids: [String: Int] = [:]
        let w = kept.map { k -> Int in
            if let id = ids[k.text] { return id }
            ids[k.text] = ids.count
            return ids.count - 1
        }
        // Longest common run from every pair of positions; keep the ones that can't grow backwards.
        var sections: [(at: Int, len: Int)] = []
        var below = [Int](repeating: 0, count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var row = [Int](repeating: 0, count: n + 1)
            for j in stride(from: n - 1, to: i, by: -1) where w[i] == w[j] {
                row[j] = below[j + 1] + 1
                let len = min(row[j], j - i)
                if len >= minRunWords, i == 0 || w[i - 1] != w[j - 1] {
                    sections.append((i, len)); sections.append((j, len))
                }
            }
            below = row
        }
        // Longest first; a shorter repeat inside one already taken is not another section.
        var taken = [Bool](repeating: false, count: n)
        var starts: [Int] = []
        for s in sections.sorted(by: { ($1.len, $0.at) < ($0.len, $1.at) }) {
            let range = s.at..<(s.at + s.len)
            guard !range.contains(where: { taken[$0] }),
                  kept[range.upperBound - 1].end - kept[s.at].start >= minSectionMs else { continue }
            for k in range { taken[k] = true }
            starts.append(kept[s.at].start)
        }
        var out: [Int] = []
        for s in starts.sorted() where out.last.map({ s - $0 >= minApartMs }) ?? true { out.append(s) }
        return out.count >= 2 ? out : []
    }

    /// The four seconds from `ms` are at least 1 dB louder than the four before.
    private static func rises(_ loudness: [Float], at ms: Int) -> Bool {
        let i = ms / 100, n = 40
        guard i - n >= 0, i + n <= loudness.count else { return false }
        let before = loudness[(i - n)..<i].reduce(0, +), after = loudness[i..<(i + n)].reduce(0, +)
        return after > before * 1.122
    }
}
