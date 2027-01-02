import AVFoundation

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
        /// A slice of a shared side runs on into the gap: its words are timed on the song's own cut.
        var cut: URL?
        var cutLengthMs: Int?
    }

    /// What a map was built from: a change builds it again. The tempo confidence comes from the
    /// manifest and decides the bar lines, so a map made before it loaded is rebuilt.
    static func inputs(stems: Bool, lyrics: Bool, grid: Bool, span: Bool, confidence: Double?) -> String {
        "v\(SongMap.currentVersion):" + (stems ? "s" : "") + (lyrics ? "w" : "") + (grid ? "g" : "")
            + (span ? "a" : "") + (confidence.map { "|c\($0)" } ?? "")
    }

    /// How long a job waits for DJ Mode's own loudness pass to find the audible span.
    @MainActor static var spanWaitSeconds: Double = 60

    /// Blocking: call off the main actor. An unreadable sidecar only leaves its answers out.
    static func make(_ s: Source) -> SongMap? {
        let mix = StemPowerMeter.levels(url: s.audio, start: s.sliceStartSeconds, length: s.lengthSeconds)
        guard let seconds = s.lengthSeconds ?? mix.map({ Double($0.count) / 10 }) else { return nil }
        var sidecar = s.lyrics.flatMap { try? JSONDecoder().decode(RipsStore.TimedLyricsSidecar.self, from: $0) }
        // Words timed on a recording of another length don't belong to this one.
        let cutMs = s.cut.flatMap { try? AVAudioFile(forReading: $0) }
            .map { Int(Double($0.length) / $0.processingFormat.sampleRate * 1000) }
        let playedMs = cutMs ?? s.cutLengthMs ?? mix.map { $0.count * 100 } ?? Int(seconds * 1000)
        if let d = sidecar?.durationMs, abs(d - playedMs) > 2_000 { sidecar = nil }
        let words = sidecar?.words
        var map = SongMapBuilder.build(words: words, grid: s.grid, tempoConfidence: s.tempoConfidence,
                                       vocalEnvelope: s.stems?["vocals"].flatMap { StemPowerMeter.levels(url: $0) },
                                       loudness: mix, lengthMs: Int(seconds * 1000),
                                       audibleEndMs: s.span.map { Int(($0.djEndSeconds ?? seconds) * 1000) })
        // Where DJ Mode may leave early: a blend there needs its own beats and level.
        let early = s.span.flatMap { RidePlanner.exit(map: map, audibleEndSeconds: $0.djEndSeconds ?? seconds) }
        if let g = s.grid {
            let entry = s.span?.djStartSeconds ?? 0, exit = s.span?.endSeconds ?? seconds
            var fits: [String: BeatFit] = [:]
            // The middle of each stretch a blend plays: a few bars in, and a few before the end.
            fits["in"] = BeatFit.fit(beatsMs: g.beatsMs, downbeatsMs: g.downbeatsMs, near: entry + 12)
            fits["out"] = BeatFit.fit(beatsMs: g.beatsMs, downbeatsMs: g.downbeatsMs, near: exit - 16)
            if let early { fits["early"] = BeatFit.fit(beatsMs: g.beatsMs, downbeatsMs: g.downbeatsMs, near: early - 16) }
            if let jump = map.chorusEntryMs {
                fits["jump"] = BeatFit.fit(beatsMs: g.beatsMs, downbeatsMs: g.downbeatsMs, near: Double(jump) / 1000 - 8)
            }
            map.beatFits = fits
        }
        if let stems = s.stems {
            let start = s.span?.djStartSeconds ?? 0
            let end = map.vocalEndMs.map { Double($0) / 1000 } ?? s.span?.endSeconds ?? seconds
            let entry = start..<(start + 30), ending = max(0, end - 30)..<max(end, 1)
            map.stemPower["in"] = StemPowerMeter.measure(stems: stems, window: entry)
            map.stemPower["out"] = StemPowerMeter.measure(stems: stems, window: ending)
            // A late entry plays the stretch up to the chorus and a little past it.
            let jump = map.chorusEntryMs.map { max(0, Double($0) / 1000 - 24)..<(Double($0) / 1000 + 8) }
            if let jump { map.stemPower["jump"] = StemPowerMeter.measure(stems: stems, window: jump) }
            // The level is where the blend plays: the song's last stretch, outro and all.
            let last = s.span?.endSeconds ?? seconds
            if let mix {
                map.stemPower["in"]?.levelDb = StemPowerMeter.windowLevelDb(mix, window: entry)
                map.stemPower["out"]?.levelDb = StemPowerMeter.windowLevelDb(mix, window: max(0, last - 30)..<max(last, 1))
                if let jump { map.stemPower["jump"]?.levelDb = StemPowerMeter.windowLevelDb(mix, window: jump) }
                if let early {
                    var power = map.stemPower["out"]
                    power?.levelDb = StemPowerMeter.windowLevelDb(mix, window: max(0, early - 30)..<max(early, 1))
                    map.stemPower["early"] = power
                }
            }
        }
        return map
    }

    static func line(songId: String, map: SongMap, inputs: String) -> String {
        let trust = [map.trust.vocalEnd ? "vocal" : nil, map.trust.chorus ? "chorus" : nil, map.trust.bars ? "bars" : nil]
            .compactMap { $0 }.joined(separator: ",")
        return "map song=\(songId) vocalEnd=\(map.vocalEndMs.map { String(format: "%.1f", Double($0) / 1000) } ?? "-") "
            + "chorus=\(map.chorusStartsMs.count) bars=\(map.barLinesMs == nil ? "n" : "y") "
            + "trust=\(trust.isEmpty ? "-" : trust) from=\(inputs.drop { $0 != ":" }.dropFirst().prefix { $0 != "|" })"
    }

    /// Gather the inputs, then decode in the background. Only the two small sidecars may be fetched.
    /// A finished map is left alone without opening or reading anything.
    @MainActor
    static func run(songId: String, job: AudioAnalysisScheduler.Job, burns: BurnStore,
                    loudness: LoudnessCache, cache: SongMapCache,
                    stillWanted: @MainActor () -> Bool = { true }) async {
        let have = burns.mapSidecars(forSong: songId)
        if !have.fetchDue, cache.inputs(for: job.key) == inputs(
            stems: burns.stemsBurned(forSong: songId), lyrics: have.lyrics, grid: have.grid,
            span: loudness.span(for: job.key) != nil, confidence: burns.tempoConfidence(forSong: songId)) { return }
        // The loudness pass is DJ Mode's to start (its landing re-levels): only wait for it.
        let deadline = Date().addingTimeInterval(spanWaitSeconds)
        while !loudness.isSettledOrRunning(job.key) || loudness.isAnalyzing(job.key), stillWanted(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // DJ Mode may have ended, or the device turned hot or to Low Power, while waiting.
        guard stillWanted(), let file = job.open() else { return }
        defer { file.release?() }
        // Recorded again while this job waited: the key, and the map stored under it, are the old file's.
        guard LoudnessCache.key(songId: job.key.songId, url: file.url)?.byteSize == job.key.byteSize else { return }
        let lyrics = await burns.burnLyrics(forSong: songId)
        let grid = await burns.burnBeatGrid(forSong: songId, forMap: true)
        let stems = burns.localStemURLs(forSong: songId)
        defer { stems?.release?() }
        let sliced = job.key.segment != nil
        let cut = sliced ? burns.localURLForPlaybackPreferringCut(forSong: songId) : nil
        defer { cut?.release?() }
        // A whole file is measured whole; a song on a shared side only over its own slice.
        let source = Source(audio: file.url, sliceStartSeconds: job.sliceStartSeconds,
                            lengthSeconds: job.key.segment == nil ? nil : job.durationSeconds,
                            stems: stems?.urls, lyrics: lyrics, grid: grid,
                            tempoConfidence: burns.tempoConfidence(forSong: songId),
                            span: loudness.span(for: job.key), cut: cut?.isCut == true ? cut?.url : nil,
                            cutLengthMs: sliced ? burns.manifestLengthMs(forSong: songId) : nil)
        let built = inputs(stems: source.stems != nil, lyrics: lyrics != nil, grid: grid != nil,
                           span: source.span != nil, confidence: source.tempoConfidence)
        guard cache.inputs(for: job.key) != built,
              let map = await Task.detached(priority: .background, operation: { make(source) }).value else { return }
        cache.store(map, inputs: built, for: job.key)
        DJMode.log(line(songId: songId, map: map, inputs: built))
    }
}

extension AudioAnalysisScheduler {
    /// A map job for a complete local file (`songId`: the audio's own id, as its stems are named).
    func enqueueMap(_ job: Job, songId: String, burns: BurnStore, loudness: LoudnessCache) {
        guard let cache = mapCache, job.complete else { return }
        let queuedIn = generation
        enqueueMap(MapJob(key: job.key, songId: songId, priority: job.priority) { [weak self] in
            await SongMapJob.run(songId: songId, job: job, burns: burns, loudness: loudness, cache: cache) {
                self.map { $0.generation == queuedIn && $0.mayRun() && $0.isMapWanted(job.key) } ?? false
            }
        })
    }
}
