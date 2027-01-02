import AVFoundation
import XCTest
@testable import PocketDJ

/// np-dj-vibe §5.1 / plan stage 2. Every word here is made up.
final class SongMapBuilderTests: XCTestCase {
    private typealias Word = SongMapBuilder.Word

    private let block = ["zorvex", "quillop", "mibber", "tarnok", "vellu", "broskit", "nimdar", "ploon"]

    private func sung(_ texts: [String], from ms: Int, each: Int = 600) -> [Word] {
        texts.enumerated().map { Word(text: $0.element, startMs: ms + $0.offset * each, endMs: ms + ($0.offset + 1) * each) }
    }
    private func filler(_ tag: String, _ count: Int = 12) -> [String] { (0..<count).map { "\(tag)\($0)" } }

    /// verse, block, verse, block.
    private func song(first: Int = 20_300, second: Int = 50_300) -> [Word] {
        sung(filler("glim"), from: 2_000) + sung(block, from: first)
            + sung(filler("drav"), from: 32_000) + sung(block, from: second)
    }

    private func build(words: [Word]? = nil, grid: RipsStore.BeatGridSidecar? = nil, confidence: Double? = nil,
                       envelope: [Float]? = nil, loudness: [Float]? = nil) -> SongMap {
        SongMapBuilder.build(words: words, grid: grid, tempoConfidence: confidence,
                             vocalEnvelope: envelope, loudness: loudness, lengthMs: 90_000)
    }

    /// Voice sounding from `from` to `to` seconds of a 90 s stem.
    private func envelope(_ from: Int, _ to: Int) -> [Float] {
        (0..<900).map { $0 >= from * 10 && $0 < to * 10 ? 0.2 : 0.0005 }
    }

    func testARepeatedBlockGivesChorusStartsInOrder() {
        XCTAssertEqual(build(words: song()).chorusStartsMs, [20_300, 50_300])
        XCTAssertEqual(build(words: sung(filler("glim", 40), from: 0)).chorusStartsMs, [], "nothing repeats")
    }

    func testFewWordsAndNoEnvelopeGiveNoVocalEnd() {
        XCTAssertNil(build(words: sung(filler("glim", 39), from: 0)).vocalEndMs)
        let enough = build(words: sung(filler("glim", 40), from: 0))
        XCTAssertEqual(enough.vocalEndMs, 24_000)
        XCTAssertTrue(enough.trust.vocalEnd)
    }

    /// Without stems the words say where the voice is: a bass swap needs the first one.
    /// BREAK: drop the `sungSpans` line in `vocalEnd`.
    func testWordsAloneGiveThePhrases() {
        let words = sung(filler("glim", 20), from: 5_000) + sung(filler("blip", 20), from: 30_000)
        XCTAssertEqual(build(words: words).vocalSpans,
                       [.init(startMs: 5_000, endMs: 17_000), .init(startMs: 30_000, endMs: 42_000)])
        XCTAssertEqual(build(words: sung(filler("glim", 39), from: 0)).vocalSpans, [], "too few to trust")
    }

    func testEnvelopeAndWordsMustAgreeOnTheVocalEnd() {
        let words = sung(filler("glim", 50), from: 0)            // last word ends at 30 s
        let apart = build(words: words, envelope: envelope(0, 36))
        XCTAssertFalse(apart.trust.vocalEnd)
        let close = build(words: words, envelope: envelope(0, 32))
        XCTAssertTrue(close.trust.vocalEnd)
        XCTAssertEqual(close.vocalEndMs, 32_000)
        XCTAssertEqual(close.vocalSpans, [.init(startMs: 0, endMs: 32_000)])
        XCTAssertTrue(build(envelope: envelope(10, 40)).trust.vocalEnd, "30 s of voice on its own is enough")
        XCTAssertFalse(build(envelope: envelope(10, 20)).trust.vocalEnd, "10 s is not")
    }

    func testChorusStartsSnapOnlyToASteadyConfidentGrid() {
        func grid(steady: Bool) -> RipsStore.BeatGridSidecar {
            .init(beatGridBpm: 120, steady: steady, downbeatsMs: Array(stride(from: 0, to: 90_000, by: 2_000)))
        }
        let snapped = build(words: song(), grid: grid(steady: true), confidence: 0.5)
        XCTAssertEqual(snapped.chorusStartsMs, [20_000, 50_000])
        XCTAssertTrue(snapped.trust.bars)
        XCTAssertEqual(snapped.phraseLinesMs?.prefix(3), [0, 8_000, 16_000])
        for unsure in [build(words: song(), grid: grid(steady: false), confidence: 0.9),
                       build(words: song(), grid: grid(steady: true), confidence: 0.2)] {
            XCTAssertEqual(unsure.chorusStartsMs, [20_300, 50_300])
            XCTAssertNil(unsure.barLinesMs)
        }
    }

    func testAChorusIsTrustedWhenTheMixGetsLouder() {
        let rising: [Float] = (0..<900).map { $0 >= 503 ? 0.4 : 0.1 }
        XCTAssertTrue(build(words: song(), loudness: rising).trust.chorus)
        XCTAssertFalse(build(words: song(), loudness: [Float](repeating: 0.1, count: 900)).trust.chorus)
    }

    /// BREAK: remove the `map.chorusEntryMs =` line from `SongMapBuilder.build`.
    func testTheMapNamesASecondChorusItCanBeEnteredAt() {
        let grid = RipsStore.BeatGridSidecar(beatGridBpm: 120, steady: true,
                                             downbeatsMs: Array(stride(from: 0, to: 150_000, by: 2_000)))
        let voice: [Float] = (0..<1_500).map { $0 >= 500 ? 0.2 : 0.02 }
        let loudness: [Float] = (0..<1_500).map { $0 >= 503 ? 0.4 : 0.1 }
        let map = SongMapBuilder.build(words: song(), grid: grid, tempoConfidence: 0.5, vocalEnvelope: voice,
                                       loudness: loudness, lengthMs: 150_000)
        XCTAssertEqual(map.chorusEntryMs, 50_000)
    }

    /// BREAK: remove `fits["jump"] = …`, `map.stemPower["jump"] = …` or
    /// `map.stemPower["jump"]?.levelDb = …` from `SongMapJob.make`.
    func testTheJobMeasuresTheBeatsAndThePowerAtTheChorus() throws {
        let words = song().map { ["text": $0.text, "startMs": $0.startMs, "endMs": $0.endMs] as [String: Any] }
        var source = SongMapJob.Source(audio: try step(0.1, 0.4, at: 50, seconds: 150))
        source.lyrics = try JSONSerialization.data(withJSONObject: ["words": words])
        source.grid = .init(beatGridBpm: 120, steady: true, beatsMs: Array(stride(from: 0, to: 150_000, by: 500)),
                            downbeatsMs: Array(stride(from: 0, to: 150_000, by: 2_000)))
        source.tempoConfidence = 0.5
        let voice = try step(0.005, 0.2, at: 50, seconds: 150)
        let band = try noise(0.1, seconds: 150)
        source.stems = ["vocals": voice, "drums": band, "bass": band, "other": band]
        let map = try XCTUnwrap(SongMapJob.make(source))
        XCTAssertEqual(map.chorusEntryMs, 50_000)
        XCTAssertNotNil(map.beatFits?["jump"])
        let jump = try XCTUnwrap(map.stemPower["jump"]), top = try XCTUnwrap(map.stemPower["in"])
        XCTAssertGreaterThan(jump.share[.vocals] ?? 0, (top.share[.vocals] ?? 0) + 0.1, "measured where it is sung")
        XCTAssertNotNil(jump.levelDb)
    }

    func testTheEncodedMapHoldsNoWordOfText() throws {
        let map = build(words: song(), envelope: envelope(2, 55))
        XCTAssertEqual(map.chorusStartsMs.count, 2)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(map), encoding: .utf8)).lowercased()
        for word in song().map(\.text) { XCTAssertFalse(json.contains(word), word) }
    }

    func testStemPowerSharesOfKnownNoises() throws {
        let levels: [StemPart: Float] = [.vocals: 0.4, .drums: 0.3, .bass: 0.2, .other: 0.1]
        var stems: [String: URL] = [:]
        for (part, level) in levels { stems[part.stemName] = try noise(level, seconds: 5) }
        let power = try XCTUnwrap(StemPowerMeter.measure(stems: stems, window: 1..<4))
        let total = levels.values.reduce(0) { $0 + Double($1 * $1) }
        for (part, level) in levels {
            let expected = Double(level * level) / total
            XCTAssertEqual(10 * log10(try XCTUnwrap(power.share[part]) / expected), 0, accuracy: 0.5, part.stemName)
        }
        stems["bass"] = nil
        XCTAssertNil(StemPowerMeter.measure(stems: stems, window: 1..<4))
    }

    func testACorruptSidecarCostsOnlyThatSongsAnswers() throws {
        let audio = try noise(0.2, seconds: 5)
        let words = song().map { ["text": $0.text, "startMs": $0.startMs, "endMs": $0.endMs] as [String: Any] }
        let good = try JSONSerialization.data(withJSONObject: ["words": words])
        let bad = try XCTUnwrap(SongMapJob.make(.init(audio: audio, lyrics: Data("{not json".utf8))))
        XCTAssertEqual(bad.chorusStartsMs, [])
        XCTAssertNil(bad.vocalEndMs)
        XCTAssertEqual(bad.lengthMs, 5_000)
        XCTAssertEqual(SongMapJob.make(.init(audio: audio, lyrics: good))?.chorusStartsMs.count, 2)
    }

    @MainActor
    func testTheCacheKeepsAMapAndForgetsAReplacedSong() async throws {
        let url = try tempDir().appendingPathComponent("songmaps.json")
        let key = LoudnessCache.Key(songId: "sng_000000000001", byteSize: 10)
        let cache = SongMapCache(fileURL: url)
        let map = build(words: song())
        cache.store(map, inputs: "v1:w", for: key)
        await cache.flush()
        let again = SongMapCache(fileURL: url)
        XCTAssertEqual(again.map(for: key), map)
        XCTAssertEqual(again.inputs(for: key), "v1:w")
        XCTAssertEqual(SongMapJob.line(songId: key.songId, map: map, inputs: "v1:w"),
                       "map song=sng_000000000001 vocalEnd=55.1 chorus=2 bars=n trust=vocal from=w")
        again.forget(songId: key.songId)
        XCTAssertNil(again.map(for: key))
    }

    @MainActor
    func testAMapJobWaitsForTheAnalysisPasses() async throws {
        let scheduler = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: try tempDir().appendingPathComponent("a.json")))
        var allowed = false
        scheduler.mayRun = { allowed }
        var order: [String] = []
        func map(_ id: String, _ priority: AudioAnalysisScheduler.Priority) {
            scheduler.enqueueMap(.init(key: .init(songId: id, byteSize: 1), songId: id, priority: priority) { order.append(id) })
        }
        scheduler.available = { _, _ in 10 }
        scheduler.quickPass = { _, _, _ in nil }
        scheduler.fullPass = { _, _, _ in nil }
        map("map", .current)
        scheduler.enqueue(.init(key: .init(songId: "pass", byteSize: 1),
                                open: { (URL(fileURLWithPath: "/dev/null"), { order.append("pass") }) },
                                sliceStartSeconds: 0, durationSeconds: 10, complete: true, priority: .window))
        XCTAssertEqual(order, [], "nothing runs while the device says no")
        allowed = true
        map("map2", .window)
        // The pass is running (it can't finish before the next await): no map may start beside it.
        XCTAssertFalse(scheduler.mapRunningForTesting)
        XCTAssertEqual(scheduler.pendingMapIdsForTesting, ["map", "map2"])
        let deadline = Date().addingTimeInterval(5)
        while order.count < 3, Date() < deadline { await Task.yield() }
        XCTAssertEqual(order, ["pass", "map", "map2"])
    }

    // MARK: Sidecars

    @MainActor
    func testAFailedSidecarFetchWaitsLongerEachTime() async throws {
        let burns = try burnStore()
        var now = 0.0
        burns.clockMs = { now }
        SidecarStub.status = 500
        _ = await burns.burnLyrics(forSong: "s1")
        _ = await burns.burnLyrics(forSong: "s1")
        XCTAssertEqual(SidecarStub.requests.count, 1)
        XCTAssertFalse(burns.mapSidecars(forSong: "s1").lyrics)
        now = 60_000
        _ = await burns.burnLyrics(forSong: "s1")
        XCTAssertEqual(SidecarStub.requests.count, 2)
        now = 120_000                                       // the second wait is two minutes
        _ = await burns.burnLyrics(forSong: "s1")
        XCTAssertEqual(SidecarStub.requests.count, 2)
        _ = await burns.burnBeatGrid(forSong: "s1", forMap: true)
        _ = await burns.burnBeatGrid(forSong: "s1", forMap: true)
        XCTAssertEqual(SidecarStub.requests.count, 3)
    }

    @MainActor
    func testSidecarsAreNeverFetchedOnAMeteredNetwork() async throws {
        let burns = try burnStore()
        _ = await burns.burnLyrics(forSong: "s1")
        _ = await burns.burnBeatGrid(forSong: "s1", forMap: true)
        XCTAssertEqual(SidecarStub.requests.count, 2)
        for request in SidecarStub.requests {
            XCTAssertFalse(request.allowsExpensiveNetworkAccess, request.url?.path ?? "")
            XCTAssertFalse(request.allowsConstrainedNetworkAccess, request.url?.path ?? "")
        }
    }

    @MainActor
    func testAWithheldSongGivesNoLyrics() async throws {
        let rips = stubRips()
        let burns = try burnStore(rips: rips)
        let saved = await burns.burnLyrics(forSong: "s1")
        XCTAssertNotNil(saved)
        rips.withheldIds = ["s1"]
        let withheld = await burns.burnLyrics(forSong: "s1")
        XCTAssertNil(withheld)
        XCTAssertFalse(burns.mapSidecars(forSong: "s1").lyrics)
        XCTAssertEqual(SidecarStub.requests.count, 1)
    }

    @MainActor
    func testRemovingASongRemovesItsLyrics() async throws {
        let burns = try burnStore()
        _ = await burns.burnLyrics(forSong: "s1")
        let file = try XCTUnwrap(burns.appBurnsDirOverride).appendingPathComponent("lyrics-s1.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        burns.removeBurns(songIds: ["s1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testWordsTimedOnAnotherLengthAreDropped() throws {
        let audio = try noise(0.2, seconds: 5)
        let words = song().map { ["text": $0.text, "startMs": $0.startMs, "endMs": $0.endMs] as [String: Any] }
        func chorus(_ durationMs: Int) throws -> Int? {
            let data = try JSONSerialization.data(withJSONObject: ["words": words, "durationMs": durationMs])
            return SongMapJob.make(.init(audio: audio, lyrics: data))?.chorusStartsMs.count
        }
        XCTAssertEqual(try chorus(6_500), 2)
        XCTAssertEqual(try chorus(8_000), 0)
        // On a shared side the words are held to the song's own length, not the slice's.
        let data = try JSONSerialization.data(withJSONObject: ["words": words, "durationMs": 8_000])
        XCTAssertEqual(SongMapJob.make(.init(audio: audio, lyrics: data, cutLengthMs: 8_500))?.chorusStartsMs.count, 2)
    }

    func testTheTempoConfidenceRebuildsAMap() {
        func inputs(_ confidence: Double?) -> String {
            SongMapJob.inputs(stems: true, lyrics: false, grid: true, span: false, confidence: confidence)
        }
        XCTAssertNotEqual(inputs(nil), inputs(0.5), "built before the manifest loaded")
        XCTAssertNotEqual(inputs(0.2), inputs(0.5))
        XCTAssertTrue(SongMapJob.line(songId: "s1", map: SongMap(lengthMs: 1), inputs: inputs(0.5)).hasSuffix("from=sg"))
    }

    func testAMapWithAnEarlyExitCarriesItsBeats() throws {
        let beats = stride(from: 0, to: 60_000, by: 500).map { $0 }
        let words = (0..<40).map { ["text": "la\($0)", "startMs": $0 * 750, "endMs": $0 * 750 + 750] as [String: Any] }
        var source = SongMapJob.Source(audio: try noise(0.2, seconds: 60))
        source.lyrics = try JSONSerialization.data(withJSONObject: ["words": words])
        source.grid = .init(beatGridBpm: 120, steady: true, beatsMs: beats,
                            downbeatsMs: stride(from: 0, to: 60_000, by: 2_000).map { $0 })
        source.tempoConfidence = 0.5
        source.span = SongAudibleSpan(startSeconds: 0, endSeconds: 60, measuredSeconds: 60)
        XCTAssertNotNil(SongMapJob.make(source)?.beatFits?["early"])
        source.span = nil   // not measured: there is no early exit to fit
        XCTAssertNil(SongMapJob.make(source)?.beatFits?["early"])
    }

    @MainActor
    func testAFinishedMapIsNotReadAgain() async throws {
        let burns = try burnStore()
        let dir = try tempDir()
        let cache = SongMapCache(fileURL: dir.appendingPathComponent("maps.json"))
        let loudness = LoudnessCache(fileURL: dir.appendingPathComponent("loud.json"))
        let audio = try noise(0.2, seconds: 5)
        let key = try XCTUnwrap(LoudnessCache.key(songId: "s1", url: audio))
        loudness.store(-14, for: key)
        var opened = 0
        let job = AudioAnalysisScheduler.Job(key: key, open: { opened += 1; return (audio, nil) },
                                             sliceStartSeconds: 0, durationSeconds: 5, complete: true, priority: .current)
        for _ in 0..<2 { await SongMapJob.run(songId: "s1", job: job, burns: burns, loudness: loudness, cache: cache) }
        XCTAssertEqual(opened, 1)
        XCTAssertNotNil(cache.map(for: key))
    }

    /// Recorded again between the ask and the open: nothing is stored under the old file's key.
    @MainActor
    func testAFileOfAnotherSizeIsNotMapped() async throws {
        let dir = try tempDir()
        let cache = SongMapCache(fileURL: dir.appendingPathComponent("maps.json"))
        let loudness = LoudnessCache(fileURL: dir.appendingPathComponent("loud.json"))
        let key = LoudnessCache.Key(songId: "s1", byteSize: 1)
        loudness.store(-14, for: key)
        let audio = try noise(0.2, seconds: 5)
        let job = AudioAnalysisScheduler.Job(key: key, open: { (audio, nil) }, sliceStartSeconds: 0,
                                             durationSeconds: 5, complete: true, priority: .current)
        await SongMapJob.run(songId: "s1", job: job, burns: try burnStore(), loudness: loudness, cache: cache)
        XCTAssertNil(cache.map(for: key))
    }

    @MainActor
    func testALyricsFileThatCannotBeSavedBacksOff() async throws {
        let burns = try burnStore()
        let dir = try XCTUnwrap(burns.appBurnsDirOverride)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("lyrics-s1.json"),
                                                withIntermediateDirectories: true)   // the write fails
        let first = await burns.burnLyrics(forSong: "s1")
        let second = await burns.burnLyrics(forSong: "s1")
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(SidecarStub.requests.count, 1)
    }

    @MainActor
    func testAWaitingMapStopsWhenDJModeEnds() async throws {
        try await assertAWaitingMapStops { scheduler, _ in scheduler.cancelPending() }
    }

    @MainActor
    func testAWaitingMapStopsWhenTheDeviceSaysNo() async throws {
        try await assertAWaitingMapStops { _, allowed in allowed = false }
    }

    /// A skipped song's job must not hold up the playing song's map for the whole wait.
    @MainActor
    func testAWaitingMapStopsWhenItsSongLeavesThePlan() async throws {
        try await assertAWaitingMapStops { scheduler, _ in scheduler.cancelPendingMaps() }
    }

    /// A map job waiting on a loudness pass that never comes ends at once, opening nothing.
    @MainActor
    private func assertAWaitingMapStops(_ stop: (AudioAnalysisScheduler, inout Bool) -> Void) async throws {
        let dir = try tempDir()
        let scheduler = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: dir.appendingPathComponent("a.json")))
        var allowed = true
        scheduler.mayRun = { allowed }
        scheduler.mapCache = SongMapCache(fileURL: dir.appendingPathComponent("m.json"))
        var opened = 0
        let job = AudioAnalysisScheduler.Job(key: .init(songId: "s1", byteSize: 1), open: { opened += 1; return nil },
                                             sliceStartSeconds: 0, durationSeconds: 5, complete: true, priority: .current)
        scheduler.enqueueMap(job, songId: "s1", burns: try burnStore(),
                             loudness: LoudnessCache(fileURL: dir.appendingPathComponent("l.json")))
        XCTAssertTrue(scheduler.mapRunningForTesting)
        try await Task.sleep(nanoseconds: 100_000_000)
        stop(scheduler, &allowed)
        let deadline = Date().addingTimeInterval(5)
        while scheduler.mapRunningForTesting, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(scheduler.mapRunningForTesting)
        XCTAssertEqual(opened, 0)
    }

    // MARK: Fixtures

    @MainActor
    private func stubRips() -> RipsStore {
        SidecarStub.requests = []
        SidecarStub.status = 200
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SidecarStub.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        var entry = RipsStore.ManifestEntry(key: "rips/s1.mp3", source: "digital")
        entry.lyrics = "rips/lyrics/s1.json"
        entry.beatgrid = "rips/analysis/s1.json"
        rips.setManifest(["s1": entry])
        return rips
    }

    @MainActor
    private func burnStore(rips: RipsStore? = nil) throws -> BurnStore {
        try MixBurnFixture.burnStore(ids: ["s1"], rips: rips ?? stubRips())
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-songmap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// A mono file of uniform noise with peak `level` (seeded: the same every run).
    private func noise(_ level: Float, seconds: Double) throws -> URL {
        let url = try tempDir().appendingPathComponent("noise.wav")
        let fs = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(fs * seconds)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buf.frameLength = frames
        var rng = SystemRandomSeeded(state: UInt64(level * 1_000))
        let data = try XCTUnwrap(buf.floatChannelData)
        for i in 0..<Int(frames) { data[0][i] = Float.random(in: -level...level, using: &rng) }
        try file.write(from: buf)
        return url
    }

    /// Noise at `quiet`, then at `loud` from `at` seconds.
    private func step(_ quiet: Float, _ loud: Float, at: Double, seconds: Double) throws -> URL {
        let url = try tempDir().appendingPathComponent("step.wav")
        let fs = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: fs, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(fs * seconds)
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buf.frameLength = frames
        var rng = SystemRandomSeeded(state: 11)
        let data = try XCTUnwrap(buf.floatChannelData)
        for i in 0..<Int(frames) {
            let level = Double(i) < at * fs ? quiet : loud
            data[0][i] = Float.random(in: -level...level, using: &rng)
        }
        try file.write(from: buf)
        return url
    }

    private struct SystemRandomSeeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 32)
        }
    }
}

/// Records every request; one body reads as both a lyrics and a beat-grid sidecar.
private final class SidecarStub: URLProtocol {
    static var requests: [URLRequest] = []
    static var status = 200

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"words":[],"beatsMs":[]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
