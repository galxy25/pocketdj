import AVFoundation
import XCTest
@testable import PocketDJ

/// np-dj-mode §5b: where a song's sound starts and ends. Pure levels first (one value per
/// 100 ms, in LUFS), then real synthesized audio through the decoder, then the cache.
final class SongSilenceTests: XCTestCase {
    /// `seconds` of 100 ms blocks at `db`, with a repeatable wobble of ±`wobble`.
    private func level(_ db: Double, _ seconds: Double, wobble: Double = 0) -> [Double] {
        (0..<Int((seconds * 10).rounded())).map { i in db + wobble * sin(Double(i) * 1.7) }
    }

    private func ramp(_ from: Double, _ to: Double, _ seconds: Double) -> [Double] {
        let n = Int((seconds * 10).rounded())
        return (0..<n).map { from + (to - from) * Double($0) / Double(max(1, n - 1)) }
    }

    private func detect(_ db: [Double], song: Double = -14, side: Bool = false) -> SongAudibleSpan? {
        SongAudibleSpan.detect(meanSquares: db.map { $0 < -150 ? 0 : pow(10, ($0 + 0.691) / 10) },
                               songLufs: song, onAlbumSide: side)
    }

    // MARK: The end

    func testDigitalSilenceAtTheEndIsTrimmed() throws {
        let s = try XCTUnwrap(detect(level(-14, 60, wobble: 3) + level(-200, 10)))
        XCTAssertEqual(try XCTUnwrap(s.djEndSeconds), 60.3, accuracy: 0.15)
        XCTAssertEqual(s.measuredSeconds, 70, accuracy: 0.01)
        XCTAssertEqual(s.djStartSeconds, 0)
    }

    /// Vinyl run-out: steady surface noise far above digital zero, with clicks from the groove.
    func testRunOutNoiseWithClicksIsTrimmed() throws {
        var tail = level(-48, 14, wobble: 1.5)
        for i in stride(from: 9, to: tail.count, by: 18) { tail[i] = -24 }   // one click per turn
        for side in [true, false] {
            let s = try XCTUnwrap(detect(level(-16, 60, wobble: 3) + tail, song: -16, side: side))
            XCTAssertEqual(try XCTUnwrap(s.djEndSeconds), 60.3, accuracy: 1.1, "side=\(side)")
        }
    }

    /// A louder floor counts on an album side only; in a per-song file it may be music.
    func testALouderFloorNeedsAnAlbumSide() throws {
        let db = level(-16, 60, wobble: 3) + level(-41, 8, wobble: 1)
        XCTAssertNotNil(detect(db, song: -16, side: true)?.djEndSeconds)
        XCTAssertNil(try XCTUnwrap(detect(db, song: -16, side: false)).djEndSeconds)
    }

    /// The fade is music down to where it disappears; only what follows goes.
    func testAFadeIsKeptAndOnlyTheSilenceAfterItGoes() throws {
        let fade = ramp(-14, -58, 12)
        XCTAssertNil(try XCTUnwrap(detect(level(-14, 60, wobble: 3) + fade)).djEndSeconds, "fade to the very end")
        let s = try XCTUnwrap(detect(level(-14, 60, wobble: 3) + fade + level(-200, 6)))
        XCTAssertEqual(try XCTUnwrap(s.djEndSeconds), 72.2, accuracy: 0.5)
        XCTAssertNil(try XCTUnwrap(detect(level(-14, 60, wobble: 3) + fade, side: true)).djEndSeconds, "on a side too")
    }

    func testAQuietOutroIsKept() throws {
        // 20 LU under the song and steady: a held chord, not a floor.
        for side in [true, false] {
            XCTAssertNil(try XCTUnwrap(detect(level(-14, 60, wobble: 3) + level(-34, 15, wobble: 1), side: side)).djEndSeconds)
        }
    }

    func testAMidSongGapIsNeverTouched() throws {
        let s = try XCTUnwrap(detect(level(-14, 40, wobble: 3) + level(-200, 12) + level(-14, 40, wobble: 3)))
        XCTAssertNil(s.djEndSeconds)
        XCTAssertEqual(s.djStartSeconds, 0)
    }

    func testUnderASecondOfSilenceIsLeftAlone() throws {
        XCTAssertNil(try XCTUnwrap(detect(level(-14, 60, wobble: 3) + level(-200, 0.8))).djEndSeconds)
    }

    // MARK: The start

    func testALongSilentOpeningIsSkippedWithALeadIn() throws {
        let s = try XCTUnwrap(detect(level(-200, 6) + level(-14, 60, wobble: 3)))
        XCTAssertEqual(s.djStartSeconds, 5.5, accuracy: 0.15)
        XCTAssertNil(s.djEndSeconds)
        let noisy = try XCTUnwrap(detect(level(-52, 6, wobble: 1) + level(-14, 60, wobble: 3), side: true))
        XCTAssertEqual(noisy.djStartSeconds, 5.5, accuracy: 0.6, "needle-down noise is not the song")
    }

    func testAShortSilentOpeningPlays() throws {
        XCTAssertEqual(try XCTUnwrap(detect(level(-200, 2.8) + level(-14, 60, wobble: 3))).djStartSeconds, 0)
    }

    func testAQuietIntroIsKept() throws {
        for side in [true, false] {
            XCTAssertEqual(try XCTUnwrap(detect(level(-40, 15, wobble: 1.5) + level(-14, 60, wobble: 3), side: side)).djStartSeconds, 0)
        }
        XCTAssertEqual(try XCTUnwrap(detect(ramp(-56, -14, 12) + level(-14, 60, wobble: 3))).djStartSeconds, 0,
                       "a fade-in is heard from where it starts")
    }

    // MARK: Can't tell

    func testNothingUsableIsNil() {
        XCTAssertNil(detect(level(-200, 60)))
        XCTAssertNil(SongAudibleSpan.detect(meanSquares: [], songLufs: -14, onAlbumSide: false))
        XCTAssertNil(SongAudibleSpan.detect(meanSquares: [1, 1], songLufs: nil, onAlbumSide: false))
        XCTAssertNil(detect(level(-14, 10) + level(-200, 60)), "10 s of sound isn't a song to trust")
    }

    // MARK: A known end on a record

    /// Groove noise, then the needle / the next song's opening: only the known end tells.
    func testAKnownEndStopsAtTheFirstQuietBehindIt() throws {
        for after in [level(-30, 5, wobble: 4), level(-14, 5, wobble: 3)] {
            let s = try XCTUnwrap(detect(level(-16, 60, wobble: 3) + level(-51, 10, wobble: 4) + after, song: -16, side: true))
            XCTAssertNil(s.djEndSeconds, "the old answer: sound to the very end")
            XCTAssertEqual(try XCTUnwrap(s.djEndSeconds(knownEnd: 59.8)), 60.3, accuracy: 0.6)
            XCTAssertNil(s.djEndSeconds(knownEnd: nil))
        }
    }

    /// A gapless or live side has no quiet behind the end, and a fade plays out.
    func testAKnownEndNeverCutsSound() throws {
        let gapless = try XCTUnwrap(detect(level(-14, 75, wobble: 3), side: true))
        XCTAssertNil(gapless.djEndSeconds(knownEnd: 60))
        let applause = try XCTUnwrap(detect(level(-14, 60, wobble: 3) + level(-34, 15, wobble: 3), side: true))
        XCTAssertNil(applause.djEndSeconds(knownEnd: 60))
        let fade = try XCTUnwrap(detect(level(-14, 60, wobble: 3) + ramp(-14, -40, 10) + level(-52, 5, wobble: 3), side: true))
        XCTAssertGreaterThan(try XCTUnwrap(fade.djEndSeconds(knownEnd: 60)), 69)
        let rest = try XCTUnwrap(detect(level(-14, 40, wobble: 3) + level(-60, 4) + level(-14, 26, wobble: 3), side: true))
        XCTAssertNil(rest.djEndSeconds(knownEnd: 55), "a rest before the known end is part of the song")
    }

    // MARK: Real audio

    /// A mono 11 kHz WAV: `parts` of (seconds, sine peak, noise peak).
    private func wav(_ parts: [(Double, Float, Float)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-silence-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sr = 11_025.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
        let n = parts.reduce(0) { $0 + Int($1.0 * sr) }
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        var i = 0
        var seed: UInt64 = 42
        for (seconds, tone, noise) in parts {
            for _ in 0..<Int(seconds * sr) {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let r = Float(seed >> 40) / Float(1 << 24) * 2 - 1
                buf.floatChannelData![0][i] = tone * Float(sin(2 * .pi * 440 * Double(i) / sr)) + noise * r
                i += 1
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
            try file.write(from: buf)
        }
        return url
    }

    func testOnePassMeasuresLoudnessAndSpan() throws {
        let url = try wav([(5, 0, 0), (30, 0.3, 0.002), (8, 0, 0.002)])
        let m = try LoudnessAnalyzer.measureSync(url: url)
        XCTAssertEqual(m.lufs, try LoudnessAnalyzer.analyzeSync(url: url), "the loudness answer is unchanged")
        let s = try XCTUnwrap(m.span)
        XCTAssertEqual(s.djStartSeconds, 4.5, accuracy: 0.2)
        XCTAssertEqual(try XCTUnwrap(s.djEndSeconds), 35.3, accuracy: 0.3, "steady noise after the tone is not the song")
        // A slice of a shared album file is measured in the SONG's own seconds.
        let part = try LoudnessAnalyzer.measureSync(url: url, segment: .init(startMs: 10_000, lengthMs: 33_000))
        let p = try XCTUnwrap(part.span)
        XCTAssertEqual(p.djStartSeconds, 0)
        XCTAssertEqual(try XCTUnwrap(p.djEndSeconds), 25.3, accuracy: 0.3)
    }

    // MARK: Cache

    /// An entry saved before spans existed keeps its loudness and is measured once more.
    @MainActor
    func testOldCacheEntriesAreMeasuredOnceMore() async throws {
        let url = try wav([(25, 0.3, 0), (5, 0, 0)])
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-silence-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let key = try XCTUnwrap(LoudnessCache.key(songId: "s", url: url))
        LoudnessCache(fileURL: file).store(-11, for: key)
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var entries = try XCTUnwrap(doc["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        entries[0]["span"] = nil
        entries[0]["spanKnown"] = nil
        doc["entries"] = entries
        try JSONSerialization.data(withJSONObject: doc).write(to: file)

        let old = LoudnessCache(fileURL: file)
        XCTAssertEqual(old.lufs(for: key), -11, "the known loudness still levels the song meanwhile")
        XCTAssertTrue(old.contains(key))
        XCTAssertFalse(old.isSettledOrRunning(key), "…but the span is still to be measured")
        let out = await old.analyze(key, url: url)
        guard case .measured = out else { return XCTFail("expected a measurement, got \(out)") }
        XCTAssertEqual(try XCTUnwrap(old.span(for: key)?.djEndSeconds), 25.3, accuracy: 0.2)
        XCTAssertTrue(old.isSettledOrRunning(key))

        // A span from the build before the quiet stretches is measured once more too.
        doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        entries = try XCTUnwrap(doc["entries"] as? [[String: Any]])
        var span = try XCTUnwrap(entries[0]["span"] as? [String: Any])
        XCTAssertNotNil(span["quietFrom"])
        span["quietFrom"] = nil
        entries[0]["span"] = span
        doc["entries"] = entries
        let previous = file.appendingPathExtension("previous")
        addTeardownBlock { try? FileManager.default.removeItem(at: previous) }
        try JSONSerialization.data(withJSONObject: doc).write(to: previous)
        XCTAssertFalse(LoudnessCache(fileURL: previous).isSettledOrRunning(key))

        let reloaded = LoudnessCache(fileURL: file)
        XCTAssertEqual(reloaded.span(for: key), old.span(for: key))
        let again = await reloaded.analyze(key, url: url)
        guard case .cached = again else { return XCTFail("measured twice") }
    }
}
