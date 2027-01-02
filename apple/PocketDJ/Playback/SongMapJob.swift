import Foundation

/// One song's map, made from files already on the device, and its one `[dj] map` log line.
/// Nothing reads the map yet (np-dj-vibe-plan stage 2).
enum SongMapJob {

    struct Source: Sendable {
        var audio: URL
        var sliceStartSeconds = 0.0
        var lengthSeconds: Double?
        var stems: [String: URL]?
        var lyrics: Data?
        var grid: RipsStore.BeatGridSidecar?
        var tempoConfidence: Double?
        var span: SongAudibleSpan?

        /// What the map was built from: a change builds it again.
        var inputs: String {
            "v\(SongMap.currentVersion):" + (stems != nil ? "s" : "") + (lyrics != nil ? "w" : "")
                + (grid != nil ? "g" : "") + (span != nil ? "a" : "")
        }
    }

    /// Blocking: call off the main actor. An unreadable sidecar only leaves its answers out.
    static func make(_ s: Source) -> SongMap? {
        let mix = StemPowerMeter.levels(url: s.audio, start: s.sliceStartSeconds, length: s.lengthSeconds)
        guard let seconds = s.lengthSeconds ?? mix.map({ Double($0.count) / 10 }) else { return nil }
        let words = s.lyrics.flatMap { try? JSONDecoder().decode(RipsStore.TimedLyricsSidecar.self, from: $0) }?.words
        var map = SongMapBuilder.build(words: words, grid: s.grid, tempoConfidence: s.tempoConfidence,
                                       vocalEnvelope: s.stems?["vocals"].flatMap { StemPowerMeter.levels(url: $0) },
                                       loudness: mix, lengthMs: Int(seconds * 1000))
        if let stems = s.stems {
            let start = s.span?.djStartSeconds ?? 0
            let end = map.vocalEndMs.map { Double($0) / 1000 } ?? s.span?.endSeconds ?? seconds
            map.stemPower["in"] = StemPowerMeter.measure(stems: stems, window: start..<(start + 30))
            map.stemPower["out"] = StemPowerMeter.measure(stems: stems, window: max(0, end - 30)..<max(end, 1))
        }
        return map
    }

    static func line(songId: String, map: SongMap, inputs: String) -> String {
        let trust = [map.trust.vocalEnd ? "vocal" : nil, map.trust.chorus ? "chorus" : nil, map.trust.bars ? "bars" : nil]
            .compactMap { $0 }.joined(separator: ",")
        return "map song=\(songId) vocalEnd=\(map.vocalEndMs.map { String(format: "%.1f", Double($0) / 1000) } ?? "-") "
            + "chorus=\(map.chorusStartsMs.count) bars=\(map.barLinesMs == nil ? "n" : "y") "
            + "trust=\(trust.isEmpty ? "-" : trust) from=\(inputs.drop { $0 != ":" }.dropFirst())"
    }

    /// Gather the inputs, then decode in the background. Only the lyrics sidecar may be fetched.
    @MainActor
    static func run(songId: String, job: AudioAnalysisScheduler.Job, burns: BurnStore,
                    loudness: LoudnessCache, cache: SongMapCache) async {
        guard let file = job.open() else { return }
        defer { file.release?() }
        let lyrics = await burns.burnLyrics(forSong: songId)
        let stems = burns.localStemURLs(forSong: songId)
        defer { stems?.release?() }
        let source = Source(audio: file.url, sliceStartSeconds: job.sliceStartSeconds,
                            lengthSeconds: job.durationSeconds, stems: stems?.urls, lyrics: lyrics,
                            grid: burns.localBeatGrid(forSong: songId),
                            tempoConfidence: burns.tempoConfidence(forSong: songId),
                            span: loudness.span(for: job.key))
        let inputs = source.inputs
        guard cache.inputs(for: job.key) != inputs,
              let map = await Task.detached(priority: .background, operation: { make(source) }).value else { return }
        cache.store(map, inputs: inputs, for: job.key)
        DJMode.log(line(songId: songId, map: map, inputs: inputs))
    }
}

extension AudioAnalysisScheduler {
    /// A map job for a complete local file (`songId`: the audio's own id, as its stems are named).
    func enqueueMap(_ job: Job, songId: String, burns: BurnStore, loudness: LoudnessCache) {
        guard let cache = mapCache, job.complete else { return }
        enqueueMap(MapJob(key: job.key, priority: job.priority) {
            await SongMapJob.run(songId: songId, job: job, burns: burns, loudness: loudness, cache: cache)
        })
    }
}
