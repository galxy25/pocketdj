import AVFoundation
import XCTest
@testable import PocketDJ

/// SHADOW DJ, STAGE A (docs/design/shadow-dj.md §3 and §8): the performance log.
///
/// Deterministic by construction: the accumulator takes an injected clock, and every test advances
/// that clock by hand. No sleeps, no audio device. The DSP tests use an unengaged `NowPlayingDSP`,
/// which the existing control tests already drive without audio.
@MainActor
final class PerformanceLogTests: XCTestCase {

    // MARK: - Fixtures

    /// A wall clock the test moves by hand.
    private final class FakeClock {
        var ms: Int64 = 1_000_000
    }

    private func makeAccumulator(_ clock: FakeClock) -> PerformanceAccumulator {
        PerformanceAccumulator(clock: { clock.ms }, makeId: { "play-1" })
    }

    /// A DSP engaged on a short real WAV, so its setters are sounding and report moves. Skips when the
    /// host has no audio device.
    private func makeDSP() throws -> NowPlayingDSP {
        let d = makeUnengagedDSP()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-perf-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sr = 44_100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let frames = AVAudioFrameCount(4 * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for c in 0..<2 {
            for i in 0..<Int(frames) { buf.floatChannelData![c][i] = Float(sin(2 * .pi * 440 * Double(i) / sr)) * 0.2 }
        }
        do {    // the file must be closed before it is read: until then its header says it is empty, and `engage` refuses it
            let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
            try file.write(from: buf)
        }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "perf", play: false, stemKey: "perf")
        addTeardownBlock { @MainActor in d.disengage() }
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        _ = try XCTUnwrap(d.isEngaged ? true : nil, "the test song must be engaged, or every check below is empty")
        return d
    }

    private func makeUnengagedDSP() -> NowPlayingDSP {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: .shared)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = ""
        settings.ripToken = ""
        rips.settings = settings
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-perf-burn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: url))
    }

    private func settingsWithRate(_ r: Double) -> PerformanceSettings {
        PerformanceSettings(rate: r)
    }

    // MARK: - §8: every setter logs once; machine paths log nothing

    /// Table-driven: each public setter fires exactly one move for a real change, and nothing for a
    /// call that leaves the value where it already is.
    func testEverySetterLogsOnceAndSameValueLogsNothing() throws {
        struct Row {
            let name: String
            let kind: MixEventKind
            let apply: (NowPlayingDSP) -> Void
            let applySame: (NowPlayingDSP) -> Void
        }
        let rows: [Row] = [
            Row(name: "setRate", kind: .tempo,
                apply: { $0.setRate(1.2) }, applySame: { $0.setRate(1.2) }),
            Row(name: "setPitch", kind: .pitch,
                apply: { $0.setPitch(3) }, applySame: { $0.setPitch(3) }),
            Row(name: "setVolume", kind: .volume,
                apply: { $0.setVolume(0.5) }, applySame: { $0.setVolume(0.5) }),
            Row(name: "setEffect", kind: .effectToggle,
                apply: { $0.setEffect(.reverb, enabled: true) }, applySame: { $0.setEffect(.reverb, enabled: true) }),
            Row(name: "setEffectStrength", kind: .effectStrength,
                apply: { $0.setEffectStrength(.reverb, 0.8) }, applySame: { $0.setEffectStrength(.reverb, 0.8) }),
            Row(name: "setStemVolume", kind: .stemVolume,
                apply: { $0.setStemVolume("bass", 0.4) }, applySame: { $0.setStemVolume("bass", 0.4) }),
        ]
        for row in rows {
            let d = try makeDSP()
            var moves: [ListenerMove] = []
            d.onListenerMove = { moves.append($0) }
            row.apply(d)
            XCTAssertEqual(moves.count, 1, "\(row.name) should log exactly one move for a change")
            XCTAssertEqual(moves.first?.kind, row.kind, "\(row.name) logs the wrong kind")
            row.applySame(d)
            XCTAssertEqual(moves.count, 1, "\(row.name) with the value already in force must log nothing")
        }
    }

    /// With nothing engaged the setters change stored values but nothing is heard, so no move is
    /// reported. The same holds for the CarPlay, TV and Siri paths, which reach these same setters.
    func testUnengagedSettersReportNoMove() {
        let d = makeUnengagedDSP()
        var moves: [ListenerMove] = []
        d.onListenerMove = { moves.append($0) }
        d.setRate(1.2)
        d.setPitch(3)
        d.setVolume(0.5)
        d.setEffect(.reverb, enabled: true)
        d.setEffectStrength(.reverb, 0.8)
        d.setStemVolume("bass", 0.4)
        d.toggleStemMute("vocals")
        XCTAssertTrue(moves.isEmpty, "a move that was not sounding is not logged")
    }

    /// Mute toggles change state on every call, so each call is a move.
    func testToggleStemMuteLogsEveryToggle() throws {
        let d = try makeDSP()
        var moves: [ListenerMove] = []
        d.onListenerMove = { moves.append($0) }
        d.toggleStemMute("vocals")
        d.toggleStemMute("vocals")
        XCTAssertEqual(moves.map(\.kind), [.stemMute, .stemMute])
        XCTAssertEqual(moves.map(\.flag), [true, false])
        XCTAssertEqual(moves.map(\.param), ["vocals", "vocals"])
    }

    /// The machine paths (locks, resets, the Stem Lock carry) must never log. Each runs after a real
    /// listener change, so the test proves the callback stayed silent, not that nothing changed.
    func testMachinePathsLogNothing() throws {
        let d = try makeDSP()
        d.setRate(1.3)
        d.setPitch(2)
        d.setEffect(.reverb, enabled: true)
        d.toggleStemMute("drums")
        var moves: [ListenerMove] = []
        d.onListenerMove = { moves.append($0) }

        d.applyCarriedEffects([MixEngine.Effect.filter.rawValue: .init(on: true, strength: 0.7)])
        d.applyCarriedStemControls(muted: ["bass"], volumes: ["vocals": 0.5])
        XCTAssertFalse(d.applyStemMode(true), "no stems on disk: refused, and still nothing logged")
        d.resetControls()

        XCTAssertTrue(moves.isEmpty, "machine paths must not log, got \(moves)")
    }

    // MARK: - Accumulator: drags, pauses, seeks, heard time

    /// A drag keeps only its last value in the event list, while every value heard along the way
    /// still gets its own heard span.
    func testDragCoalescesToOneEventAndKeepsLastValue() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        let rates = [1.00, 1.01, 1.02, 1.03, 1.04]
        for (i, r) in rates.enumerated() {
            clock.ms += 10
            acc.move(ListenerMove(kind: .tempo, param: nil, value: r, flag: nil),
                     songMs: 100 * (i + 1), settings: settingsWithRate(r), automated: false)
        }
        clock.ms += 5_500   // wall time must match the 5.5 s of song time the last value is heard for
        let play = acc.end(reason: .skipped, songMs: 6_000, settings: settingsWithRate(1.04),
                           automated: false, transition: .natural)
        XCTAssertEqual(play?.events.count, 1, "a continuous drag inside one 120 ms bucket is one event")
        XCTAssertEqual(play?.events.first?.value, 1.04, "the LAST value of a drag is kept")
        // Spans under 400 ms merge into the next (design 3.2): [0,400) holds the 1.02 stretch, [400,6000) the 1.04.
        XCTAssertEqual(play?.heard.map { [$0.fromMs, $0.toMs] }, [[0, 400], [400, 6_000]])
        XCTAssertEqual(play?.heard.map { $0.settings.rate }, [1.02, 1.04])
    }

    /// Steps over 400 ms each stand alone: one span per value, and each step is its own event.
    func testSlowDragGivesOneSpanPerValue() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        let rates = [1.01, 1.02, 1.03, 1.04]
        for (i, r) in rates.enumerated() {
            clock.ms += 1_000
            acc.move(ListenerMove(kind: .tempo, param: nil, value: r, flag: nil),
                     songMs: 1_000 * (i + 1), settings: settingsWithRate(r), automated: false)
        }
        clock.ms += 1_000
        let play = acc.end(reason: .skipped, songMs: 5_000, settings: settingsWithRate(1.04),
                           automated: false, transition: .natural)
        XCTAssertEqual(play?.heard.map { [$0.fromMs, $0.toMs] },
                       [[0, 1_000], [1_000, 2_000], [2_000, 3_000], [3_000, 4_000], [4_000, 5_000]])
        XCTAssertEqual(play?.heard.map { $0.settings.rate }, [1.0, 1.01, 1.02, 1.03, 1.04])
        XCTAssertEqual(play?.events.count, 4, "each step a second apart is its own event")
    }

    /// Pause, buffering and seek add no heard time; the song's own playhead does not move through them.
    func testPauseBufferingAndSeekAddNoHeardTime() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let neutral = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: neutral, automated: false)

        clock.ms += 10_000
        acc.settle(songMs: 10_000, settings: neutral, automated: false)        // heard 10 s, then pause
        clock.ms += 10_000                                                    // paused 10 s of wall time
        acc.settle(songMs: 10_000, settings: neutral, automated: false)        // playhead frozen: nothing
        clock.ms += 5_000                                                     // buffering: playhead frozen
        acc.settle(songMs: 10_000, settings: neutral, automated: false)
        clock.ms += 5_000                                                     // resume and play 5 s
        acc.settle(songMs: 15_000, settings: neutral, automated: false)
        acc.seek(from: 15_000, to: 60_000, settings: neutral, automated: false)   // reported seek to 60 s
        clock.ms += 2_000
        acc.settle(songMs: 62_000, settings: neutral, automated: false)       // 2 s after the seek
        clock.ms += 1
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.9, flag: nil), songMs: 62_000,
                 settings: neutral, automated: false)
        let play = acc.end(reason: .ended, songMs: 62_000, settings: neutral, automated: false, transition: .natural)

        let heard = play.map { $0.heard.reduce(0) { $0 + $1.durationMs } }
        XCTAssertEqual(heard, 10_000 + 5_000 + 2_000,
                       "heard time is the song time that really played: pause, buffer and seek add nothing")
    }

    /// Heard spans sum to the song time played, and spans in equal settings merge.
    func testHeardSpansSumToSongTimePlayed() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let a = PerformanceSettings.neutral
        let b = settingsWithRate(1.1)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: a, automated: false)
        clock.ms += 4_000; acc.settle(songMs: 4_000, settings: a, automated: false)
        clock.ms += 3_000; acc.settle(songMs: 7_000, settings: b, automated: false)
        clock.ms += 2_000; acc.settle(songMs: 9_000, settings: b, automated: false)   // same settings: merges
        clock.ms += 1_000; acc.settle(songMs: 10_000, settings: a, automated: false)
        clock.ms += 1;
        let play = acc.end(reason: .ended, songMs: 10_000, settings: a, automated: false, transition: .natural)
        // The play is untouched (no move). The accumulator still returns it; the store decides it is tally-only.
        XCTAssertEqual(play?.isWorthKeeping, false, "an untouched natural end is not worth keeping (tally only)")

        // Same stretch again, with one listener move so the play is kept.
        let clock2 = FakeClock()
        var acc2 = makeAccumulator(clock2)
        _ = acc2.begin(songId: "s", baseSongId: "s", songMs: 0, settings: a, automated: false)
        clock2.ms += 4_000
        acc2.move(ListenerMove(kind: .tempo, param: nil, value: 1.1, flag: nil), songMs: 4_000, settings: a, automated: false)
        clock2.ms += 3_000; acc2.settle(songMs: 7_000, settings: b, automated: false)
        clock2.ms += 2_000; acc2.settle(songMs: 9_000, settings: b, automated: false)
        clock2.ms += 1_000; acc2.settle(songMs: 10_000, settings: a, automated: false)
        clock2.ms += 1
        let kept = acc2.end(reason: .ended, songMs: 10_000, settings: a, automated: false, transition: .natural)
        let total = kept?.heard.reduce(0) { $0 + $1.durationMs }
        XCTAssertEqual(total, 10_000, "heard spans sum to the song time played")
        XCTAssertEqual(kept?.heard.count, 2, "adjacent spans with equal settings merge: [0,7s) and [7s,10s)")
    }

    /// The automation flag never lets a span count as the listener's: it is kept on the span.
    func testAutomatedSpansAreMarked() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 5_000
        acc.settle(songMs: 5_000, settings: .neutral, automated: true)    // automation starts at 5 s
        clock.ms += 4_000
        acc.settle(songMs: 9_000, settings: .neutral, automated: false)   // automation ends at 9 s
        clock.ms += 3_000
        let play = acc.end(reason: .ended, songMs: 12_000, settings: .neutral, automated: false, transition: .skip)
        XCTAssertEqual(play?.heard.map { $0.automated }, [false, true, false])
        XCTAssertEqual(play?.heard.map { $0.durationMs }, [5_000, 4_000, 3_000])
        XCTAssertEqual(play?.untouchedMs, 8_000, "automated time never counts as untouched listening")
    }

    /// A stretch shorter than 400 ms is merged into the next stretch, so nothing is lost and no sliver is kept.
    func testShortStretchMergesIntoTheNextOne() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let neutral = PerformanceSettings.neutral
        let loud = PerformanceSettings(volume: 0.5)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: neutral, automated: false)
        clock.ms += 1_000
        acc.settle(songMs: 1_000, settings: neutral, automated: false)
        clock.ms += 100
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.5, flag: nil), songMs: 1_100,
                 settings: loud, automated: false)          // 100 ms of neutral: a sliver
        clock.ms += 1_000
        let play = acc.end(reason: .skipped, songMs: 2_100, settings: loud, automated: false, transition: .skip)
        XCTAssertEqual(play?.heard.count, 2, "the sliver joins the stretch after it")
        XCTAssertEqual(play?.heard.last?.fromMs, 1_000)
        XCTAssertEqual(play?.heard.last?.toMs, 2_100)
        XCTAssertEqual(play?.heard.last?.settings, loud)
    }

    /// A forward jump nobody reported is not heard: a small one (1.5 s with no wall time) is dropped too.
    func testSmallUnreportedForwardJumpIsNotHeard() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let neutral = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: neutral, automated: false)
        clock.ms += 1_000
        acc.settle(songMs: 1_000, settings: neutral, automated: false)
        acc.settle(songMs: 2_500, settings: neutral, automated: false)     // +1.5 s of song in 0 ms of wall time
        clock.ms += 1_000
        let play = acc.end(reason: .skipped, songMs: 3_500, settings: neutral, automated: false, transition: .skip)
        XCTAssertEqual(play?.heard.reduce(0) { $0 + $1.durationMs }, 2_000, "only the 2 s that really played")
    }

    // MARK: - Lifecycle: handover, crossfade, untouched, browsing

    /// A same-song handover (stream to local, Apple Music to local) keeps the same play.
    func testHandoverOfSameSongKeepsOnePlay() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s_stream", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 3_000
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.6, flag: nil), songMs: 3_000,
                 settings: .neutral, automated: false)
        clock.ms += 1_000
        let closed = acc.begin(songId: "s_local", baseSongId: "s", songMs: 4_000, settings: .neutral, automated: false)
        XCTAssertNil(closed, "a same-song begin returns nothing: the play goes on")
        XCTAssertEqual(acc.openBaseSongId, "s")
        clock.ms += 1
        let play = acc.end(reason: .ended, songMs: 4_000, settings: .neutral, automated: false, transition: .natural)
        XCTAssertEqual(play?.events.count, 1, "one play carries the whole listener history")
        XCTAssertEqual(play?.id, "play-1")
    }

    /// A crossfade closes the outgoing play with a DJ mix and opens the incoming one at the same point.
    func testCrossfadeSplitsPlays() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "a", baseSongId: "a", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 5_000
        acc.move(ListenerMove(kind: .effectToggle, param: "reverb", value: nil, flag: true), songMs: 5_000,
                 settings: .neutral, automated: false)
        clock.ms += 1_000
        let outgoing = acc.end(reason: .mixed, songMs: 6_000, settings: .neutral, automated: false,
                               transition: .djMix, toSongId: "b")
        XCTAssertEqual(outgoing?.songId, "a")
        XCTAssertEqual(outgoing?.transition?.kind, .djMix)
        XCTAssertEqual(outgoing?.transition?.toSongId, "b")

        let incoming = acc.begin(songId: "b", baseSongId: "b", songMs: 0, settings: .neutral, automated: true)
        XCTAssertNil(incoming, "nothing was open, so nothing is returned")
        XCTAssertEqual(acc.openBaseSongId, "b", "the incoming play is open from the fade start")
    }

    /// A play with no listener event and no manual transition is closed and returned, but is not worth keeping.
    func testUntouchedPlayIsNotWorthKeeping() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 200_000
        acc.settle(songMs: 200_000, settings: .neutral, automated: false)
        let play = acc.end(reason: .ended, songMs: 200_000, settings: .neutral, automated: false, transition: .natural)
        XCTAssertEqual(play?.isWorthKeeping, false)
        XCTAssertEqual(play?.untouchedMs, 200_000, "the tally still counts it")
        XCTAssertFalse(acc.isOpen, "the play is closed even when not stored")
    }

    /// A ⏭ inside the first 20 s is browsing, and the second of two skips within 5 s is browsing too.
    func testBrowsingSkipsAreRecordedButMarked() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral

        _ = acc.begin(songId: "a", baseSongId: "a", songMs: 0, settings: n, automated: false)
        clock.ms += 5_000
        let early = acc.end(reason: .skipped, songMs: 5_000, settings: n, automated: false, transition: .skip)
        XCTAssertEqual(early?.transition?.kind, .browsing, "skip inside the first 20 s is browsing")

        _ = acc.begin(songId: "b", baseSongId: "b", songMs: 0, settings: n, automated: false)
        clock.ms += 60_000
        // Second song: 60 s in, and 60 s after the first skip, so neither rule applies.
        let late = acc.end(reason: .skipped, songMs: 60_000, settings: n, automated: false, transition: .skip)
        XCTAssertEqual(late?.transition?.kind, .skip, "a skip 60 s in, and not rapid, is a real skip")
    }

    func testSecondSkipWithinFiveSecondsIsBrowsing() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "a", baseSongId: "a", songMs: 0, settings: n, automated: false)
        clock.ms += 60_000
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.8, flag: nil), songMs: 60_000, settings: n, automated: false)
        _ = acc.end(reason: .skipped, songMs: 60_000, settings: n, automated: false, transition: .skip)
        _ = acc.begin(songId: "b", baseSongId: "b", songMs: 0, settings: n, automated: false)
        clock.ms += 3_000
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.8, flag: nil), songMs: 3_000, settings: n, automated: false)
        let second = acc.end(reason: .skipped, songMs: 3_000, settings: n, automated: false, transition: .skip)
        XCTAssertEqual(second?.transition?.kind, .browsing, "two skips within 5 s: the second is browsing")
    }

    func testSkipWellInsideSongIsLearnable() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "a", baseSongId: "a", songMs: 0, settings: n, automated: false)
        clock.ms += 60_000
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.8, flag: nil), songMs: 60_000,
                 settings: n, automated: false)
        clock.ms += 1
        let play = acc.end(reason: .skipped, songMs: 60_000, settings: n, automated: false, transition: .skip)
        XCTAssertEqual(play?.transition?.kind, .skip, "a skip after the first 20 s, not repeated, is a real skip")
    }

    // MARK: - Limits

    /// Discrete moves are never dropped, even over the memory bound: every effect toggle is kept.
    func testDiscreteMovesNeverDroppedAtCap() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: n, automated: false)
        for i in 0..<2_100 {
            clock.ms += 1
            acc.move(ListenerMove(kind: .effectToggle, param: "reverb", value: nil, flag: i % 2 == 0),
                     songMs: i + 1, settings: n, automated: false)
        }
        clock.ms += 1
        let play = acc.end(reason: .ended, songMs: 2_101, settings: n, automated: false, transition: .natural)
        XCTAssertEqual(play?.events.count, 2_100, "all 2,100 toggles are kept")
        XCTAssertEqual(play?.events.first?.flag, true)
        XCTAssertEqual(play?.events.last?.flag, false, "the last toggle is the last event")
    }

    /// Over the bound, continuous moves are thinned: each drag keeps its last value, so the final tempo
    /// before the pause is still there.
    func testContinuousThinnedAtCapKeepsLastValueOfTheDrag() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: n, automated: false)
        for i in 0..<2_100 {
            clock.ms += 200
            acc.move(ListenerMove(kind: .tempo, param: "rate", value: Double(i), flag: nil),
                     songMs: i + 1, settings: n, automated: false)
        }
        clock.ms += 1_000
        acc.move(ListenerMove(kind: .effectToggle, param: "reverb", value: nil, flag: true),
                 songMs: 2_101, settings: n, automated: false)
        let play = acc.end(reason: .ended, songMs: 2_102, settings: n, automated: false, transition: .natural)
        let tempos = play?.events.filter { $0.kind == .tempo } ?? []
        XCTAssertLessThan(tempos.count, 2_100, "continuous moves were thinned")
        XCTAssertEqual(tempos.last?.value, 2_099, "the last value before the pause survives")
        XCTAssertEqual(play?.events.last?.kind, .effectToggle, "the discrete move after the drag is kept")
    }

    /// At the cap the SHORTEST stretch is merged into a neighbour: the count stays at the cap, the latest
    /// stretch is kept, and no song time is lost.
    func testSpansCappedPerPlayMergesTheShortestInsteadOfDropping() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: n, automated: false)
        let total = PerformanceAccumulator.maxSpansPerPlay + 50
        for i in 1...total {
            clock.ms += 500
            // Alternate the settings so no two spans merge; each stretch is 500 ms, above the short-span floor.
            acc.settle(songMs: i * 500, settings: PerformanceSettings(rate: i % 2 == 0 ? 1.0 : 1.01),
                       automated: false)
        }
        clock.ms += 500
        let play = acc.end(reason: .skipped, songMs: (total + 1) * 500, settings: n, automated: false,
                           transition: .skip)
        XCTAssertEqual(play?.heard.count, PerformanceAccumulator.maxSpansPerPlay)
        XCTAssertEqual(play?.heard.last?.toMs, (total + 1) * 500, "the latest stretch is kept")
        XCTAssertEqual(play?.heard.reduce(0) { $0 + $1.durationMs }, (total + 1) * 500, "no song time is lost")
    }

    // MARK: - Store: persistence, monthly files, corrupt data, read errors, tally, clear

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-perf-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func skipPlay(id: String, startedAt: Int64 = 1, songId: String = "s") -> PerformancePlay {
        PerformancePlay(id: id, songId: songId, baseSongId: songId, startedAt: startedAt, sessionId: "x",
                        endReason: .skipped, events: [], heard: [HeardSpan(fromMs: 0, toMs: 5_000, settings: .neutral)],
                        transition: TransitionRecord(kind: .skip, atMs: 5_000, settingsAtExit: .neutral))
    }

    /// A corrupt file (every line fails to decode) is moved aside under a name that is never read as a
    /// play file, and it is never saved over.
    @MainActor
    func testCorruptMonthFileIsMovedAsideNeverOverwritten() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("plays-2026-01.jsonl")
        try Data("not json at all {\n".utf8).write(to: file)
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        XCTAssertTrue(store.plays.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the bad file is moved, not left in place")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("corrupt-") && $0.hasSuffix("plays-2026-01.jsonl") },
                      "the bad file is kept aside under a corrupt- name")
        XCTAssertFalse(names.contains { PerformanceFiles.isPlayFile($0) }, "a moved-aside copy is never read as a play file")
    }

    /// A line that does not decode costs only that line: the good plays around it still load.
    @MainActor
    func testOneBadLineCostsOnlyThatLine() throws {
        let dir = tempDir()
        let good = try JSONEncoder().encode(skipPlay(id: "good"))
        var data = good + Data("\n".utf8) + Data("{ broken\n".utf8) + good + Data("\n".utf8)
        data.append(Data())
        try data.write(to: dir.appendingPathComponent("plays-2026-01.jsonl"))
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        XCTAssertEqual(store.plays.map { $0.id }, ["good", "good"])
    }

    /// A READ failure (protected data unavailable, permissions) is never treated as corruption: nothing is
    /// moved aside, and nothing is saved over the file.
    @MainActor
    func testReadErrorNeverMovesOrOverwrites() throws {
        let dir = tempDir()
        let file = dir.appendingPathComponent("plays-2026-01.jsonl")
        let line = try JSONEncoder().encode(skipPlay(id: "keep")) + Data("\n".utf8)
        try line.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let store = PerformanceStore(directory: dir)
        store.loadNow()
        XCTAssertTrue(store.loadFailed)
        store.add(skipPlay(id: "new"))
        store.flushSynchronously()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), line, "the unreadable file is untouched")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix("corrupt-") }, "a read error is never treated as corruption")
    }

    /// Each play is appended to the file of the month it started in. Nothing is rewritten.
    @MainActor
    func testPlaysAppendToTheirMonthFile() throws {
        let dir = tempDir()
        let cal = Calendar(identifier: .gregorian)
        func ms(_ y: Int, _ m: Int) -> Int64 {
            Int64(cal.date(from: DateComponents(year: y, month: m, day: 15, hour: 12))!.timeIntervalSince1970 * 1000)
        }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        store.add(skipPlay(id: "jan", startedAt: ms(2026, 1)))
        store.add(skipPlay(id: "feb", startedAt: ms(2026, 2)))
        store.flushSynchronously()
        store.add(skipPlay(id: "feb2", startedAt: ms(2026, 2)))
        store.flushSynchronously()
        let loaded = PerformanceFiles.read(in: dir).plays.map { $0.id }
        XCTAssertEqual(Set(loaded), ["jan", "feb", "feb2"])
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter(PerformanceFiles.isPlayFile)
        XCTAssertEqual(names.count, 2, "one file per month")
    }

    @MainActor
    func testStoreRoundTripsThroughDisk() throws {
        let dir = tempDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        let play = skipPlay(id: "p1")
        store.add(play)
        store.flushSynchronously()
        XCTAssertEqual(PerformanceFiles.read(in: dir).plays, [play])
    }

    /// Untouched plays feed the per-song, per-profile tally only; they are never stored as plays.
    @MainActor
    func testUntouchedListensFeedTheTallyOnly() throws {
        let dir = tempDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        let quiet = PerformancePlay(id: "q", songId: "s", baseSongId: "s", startedAt: 1, sessionId: "x",
                                    endReason: .ended,
                                    events: [], heard: [HeardSpan(fromMs: 0, toMs: 30_000, settings: .neutral)],
                                    transition: nil, profileId: "me")
        XCTAssertFalse(quiet.isWorthKeeping)
        store.add(quiet)
        store.add(quiet)
        store.flushSynchronously()
        XCTAssertTrue(store.plays.isEmpty)
        let t = store.tally[PerformanceFiles.tallyKey(songId: "s", profileId: "me")]
        XCTAssertEqual(t?.plays, 2)
        XCTAssertEqual(t?.untouchedMs, 60_000)
    }

    /// A checkpoint is recovered at the next launch as a play that ended `.recovered`, once.
    @MainActor
    func testCheckpointRecoversAfterKillOnce() throws {
        let dir = tempDir()
        let open = skipPlay(id: "open-1")
        PerformanceFiles.writeCheckpoint(open, in: dir)
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        let recovered = store.plays.first { $0.id == "open-1" }
        XCTAssertEqual(recovered?.endReason, .recovered)
        store.flushSynchronously()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("open-play.json").path),
                       "the checkpoint is cleared once the play is in the log")

        let again = PerformanceStore(directory: dir)
        again.loadNow()
        XCTAssertEqual(again.plays.filter { $0.id == "open-1" }.count, 1, "recovered exactly once")
    }

    /// Erase: memory, the checkpoint, the tally, the monthly files and every moved-aside copy are gone.
    @MainActor
    func testClearErasesEverything() async throws {
        let dir = tempDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        store.add(skipPlay(id: "gone"))
        store.flushSynchronously()
        try Data("junk".utf8).write(to: dir.appendingPathComponent("corrupt-1-plays-2026-01.jsonl"))
        PerformanceFiles.writeCheckpoint(skipPlay(id: "open"), in: dir)
        await store.clear()
        XCTAssertTrue(store.plays.isEmpty)
        XCTAssertTrue(store.tally.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    @MainActor
    func testStoreKeepsNewestFiveThousand() throws {
        let dir = tempDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        for i in 0..<(PerformanceStore.maxPlays + 3) {
            store.add(skipPlay(id: "p\(i)", startedAt: Int64(i)))
        }
        XCTAssertEqual(store.plays.count, PerformanceStore.maxPlays)
        XCTAssertEqual(store.plays.first?.id, "p3", "the oldest plays go first")
        XCTAssertEqual(store.plays.last?.id, "p\(PerformanceStore.maxPlays + 2)")
    }

    /// Forward-tolerant: a missing key takes its default, an unknown event kind round-trips, and an
    /// unknown enum value decodes as `.unrecognized` instead of failing the play.
    func testDecodingIsForwardTolerant() throws {
        let json = """
        {"schemaVersion": 9, "plays": [{
           "id": "p9", "songId": "s", "startedAt": 5, "sessionId": "x",
           "endReason": "futureEnd",
           "events": [{"id": "e1", "tMs": 3, "kind": "futureThing", "param": "x", "posMs": 7}],
           "transition": {"kind": "futureKind", "atMs": 3, "settingsAtExit": {}},
           "someNewKey": {"a": 1}
        }]}
        """
        let doc = try JSONDecoder().decode(PerformanceDocument.self, from: Data(json.utf8))
        let play = try XCTUnwrap(doc.plays.first)
        XCTAssertEqual(play.baseSongId, "s", "a missing baseSongId falls back to the songId")
        XCTAssertEqual(play.endReason, .unrecognized)
        XCTAssertEqual(play.transition?.kind, .unrecognized)
        XCTAssertTrue(play.heard.isEmpty)
        XCTAssertNil(play.preset, "Stage A never sets a preset")
        let encoded = try String(data: JSONEncoder().encode(doc), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains("futureThing"), "an unknown event kind survives a re-save")
    }

    func testPresetAlwaysNilInStageA() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.5, flag: nil), songMs: 0,
                 settings: .neutral, automated: false)
        clock.ms += 1
        let play = acc.end(reason: .ended, songMs: 0, settings: .neutral, automated: false, transition: .natural)
        XCTAssertNil(play?.preset)
    }

    // MARK: - Habits (docs/design/shadow-dj.md §1, §3.4)

    /// Pitch and tempo changed one after the other at the same song position: the zero-length span
    /// between them is not kept, so the heard time carries both values together.
    func testPitchAndTempoChangedOneAfterTheOtherGiveOneSpanWithBothValues() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)

        clock.ms += 5_000
        acc.move(ListenerMove(kind: .tempo, param: nil, value: 0.95, flag: nil), songMs: 5_000,
                 settings: PerformanceSettings(rate: 0.95), automated: false)
        acc.move(ListenerMove(kind: .pitch, param: nil, value: -2, flag: nil), songMs: 5_000,
                 settings: PerformanceSettings(rate: 0.95, pitch: -2), automated: false)
        clock.ms += 4_000
        let play = acc.end(reason: .skipped, songMs: 9_000,
                           settings: PerformanceSettings(rate: 0.95, pitch: -2), automated: false, transition: .natural)

        XCTAssertEqual(play?.heard.count, 2, "neutral 0-5 s, then the pair 5-9 s; no zero-length span")
        let paired = play?.heard.last
        XCTAssertEqual(paired?.fromMs, 5_000)
        XCTAssertEqual(paired?.toMs, 9_000)
        XCTAssertEqual(paired?.settings.rate, 0.95, "the tempo is in force with the pitch")
        XCTAssertEqual(paired?.settings.pitch, -2, "the pitch is in force with the tempo")
    }

    /// A 16-bar drums + bass drop and its return: every mute and unmute is its own event at the
    /// song position where the listener acted, and the events survive save and load exactly.
    func testStemDropAndReturnRoundTripsWithExactPositions() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        let dropped = PerformanceSettings(mutedStems: ["bass", "drums"])
        let back = PerformanceSettings()

        clock.ms += 60_000
        acc.move(ListenerMove(kind: .stemMute, param: "drums", value: nil, flag: true), songMs: 60_000,
                 settings: PerformanceSettings(mutedStems: ["drums"]), automated: false)
        clock.ms += 3   // two presses within milliseconds are still two events
        acc.move(ListenerMove(kind: .stemMute, param: "bass", value: nil, flag: true), songMs: 60_000,
                 settings: dropped, automated: false)
        clock.ms += 32_000   // 16 bars at 120 BPM
        acc.move(ListenerMove(kind: .stemMute, param: "drums", value: nil, flag: false), songMs: 92_000,
                 settings: PerformanceSettings(mutedStems: ["bass"]), automated: false)
        clock.ms += 2
        acc.move(ListenerMove(kind: .stemMute, param: "bass", value: nil, flag: false), songMs: 92_000,
                 settings: back, automated: false)
        clock.ms += 8_000
        guard let play = acc.end(reason: .ended, songMs: 100_000, settings: back, automated: false,
                                 transition: .natural) else {
            return XCTFail("a play with events is stored")
        }

        let dir = tempDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        store.add(play)
        store.flushSynchronously()
        let loaded = PerformanceFiles.read(in: dir).plays.first
        let events = loaded?.events ?? []
        XCTAssertEqual(events.map { $0.kind }, [.stemMute, .stemMute, .stemMute, .stemMute])
        XCTAssertEqual(events.map { $0.param }, ["drums", "bass", "drums", "bass"])
        XCTAssertEqual(events.map { $0.flag }, [true, true, false, false])
        XCTAssertEqual(events.map { $0.posMs }, [60_000, 60_000, 92_000, 92_000])
        XCTAssertEqual(loaded?.heard.last?.settings, back)
    }

    /// Setting stem mode on, then muting two stems, reads back as three ordered events.
    func testStemModeThenTwoMutesIsThreeOrderedEvents() throws {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 1_000
        acc.move(ListenerMove(kind: .stemMode, param: nil, value: nil, flag: true), songMs: 1_000,
                 settings: PerformanceSettings(stemMode: true), automated: false)
        clock.ms += 1
        acc.move(ListenerMove(kind: .stemMute, param: "vocals", value: nil, flag: true), songMs: 1_000,
                 settings: PerformanceSettings(stemMode: true, mutedStems: ["vocals"]), automated: false)
        clock.ms += 1
        acc.move(ListenerMove(kind: .stemMute, param: "other", value: nil, flag: true), songMs: 1_000,
                 settings: PerformanceSettings(stemMode: true, mutedStems: ["other", "vocals"]), automated: false)
        clock.ms += 1_000
        let play = acc.end(reason: .skipped, songMs: 2_000,
                           settings: PerformanceSettings(stemMode: true, mutedStems: ["other", "vocals"]),
                           automated: false, transition: .natural)
        XCTAssertEqual(play?.events.map { $0.kind }, [.stemMode, .stemMute, .stemMute])
        XCTAssertEqual(play?.events.map { $0.param }, [nil, "vocals", "other"])
        XCTAssertEqual(play?.events.map { $0.posMs }, [1_000, 1_000, 1_000])
    }
}
