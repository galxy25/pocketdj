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
                       "map song=sng_000000000001 vocalEnd=- chorus=2 bars=n trust=- from=w")
        again.forget(songId: key.songId)
        XCTAssertNil(again.map(for: key))
    }

    @MainActor
    func testAMapJobWaitsForTheAnalysisPasses() async throws {
        let scheduler = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: try tempDir().appendingPathComponent("a.json")))
        var allowed = false
        scheduler.mayRun = { allowed }
        var order: [String] = []
        scheduler.enqueueMap(.init(key: .init(songId: "map", byteSize: 1), priority: .current) { order.append("map") })
        scheduler.enqueue(.init(key: .init(songId: "pass", byteSize: 1), open: { order.append("pass"); return nil },
                                sliceStartSeconds: 0, durationSeconds: 10, complete: true, priority: .window))
        XCTAssertEqual(order, [], "nothing runs while the device says no")
        allowed = true
        scheduler.enqueueMap(.init(key: .init(songId: "map2", byteSize: 1), priority: .window) { order.append("map2") })
        let deadline = Date().addingTimeInterval(5)
        while order.count < 3, Date() < deadline { await Task.yield() }
        XCTAssertEqual(order, ["pass", "map", "map2"])
    }

    // MARK: Fixtures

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

    private struct SystemRandomSeeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 32)
        }
    }
}
