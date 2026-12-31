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

    private func makeDSP() -> NowPlayingDSP {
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

    private func tempURL(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-perf-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent(name)
    }

    private func settingsWithRate(_ r: Double) -> PerformanceSettings {
        PerformanceSettings(rate: r)
    }

    // MARK: - §8: every setter logs once; machine paths log nothing

    /// Table-driven: each public setter fires exactly one move for a real change, and nothing for a
    /// call that leaves the value where it already is.
    func testEverySetterLogsOnceAndSameValueLogsNothing() {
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
            let d = makeDSP()
            var moves: [ListenerMove] = []
            d.onListenerMove = { moves.append($0) }
            row.apply(d)
            XCTAssertEqual(moves.count, 1, "\(row.name) should log exactly one move for a change")
            XCTAssertEqual(moves.first?.kind, row.kind, "\(row.name) logs the wrong kind")
            row.applySame(d)
            XCTAssertEqual(moves.count, 1, "\(row.name) with the value already in force must log nothing")
        }
    }

    /// Mute toggles change state on every call, so each call is a move.
    func testToggleStemMuteLogsEveryToggle() {
        let d = makeDSP()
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
    func testMachinePathsLogNothing() {
        let d = makeDSP()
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
    func testDragCoalescesToOneEventAndKeepsLastValue() {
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
        XCTAssertEqual(play?.heard.count, 5, "each value along the drag is heard for its own span")
    }

    /// Pause, buffering and seek add no heard time; the song's own playhead does not move through them.
    func testPauseBufferingAndSeekAddNoHeardTime() {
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
        clock.ms += 0                                                         // seek to 60 s, no wall time
        acc.settle(songMs: 60_000, settings: neutral, automated: false)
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
    func testHeardSpansSumToSongTimePlayed() {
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
        // The play is untouched (no move), so it is not stored. Check the heard data through a move.
        XCTAssertNil(play, "an untouched play with only a natural end is not stored")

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
    func testAutomatedSpansAreMarked() {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: true)
        clock.ms += 5_000
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.9, flag: nil), songMs: 5_000,
                 settings: .neutral, automated: false)
        clock.ms += 1
        let play = acc.end(reason: .ended, songMs: 5_000, settings: .neutral, automated: false, transition: .natural)
        XCTAssertEqual(play?.heard.first?.automated, true, "the stretch under DJ automation is marked automated")
    }

    // MARK: - Lifecycle: handover, crossfade, untouched, browsing

    /// A same-song handover (stream to local, Apple Music to local) keeps the same play.
    func testHandoverOfSameSongKeepsOnePlay() {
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
    func testCrossfadeSplitsPlays() {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "a", baseSongId: "a", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 5_000
        acc.move(ListenerMove(kind: .effectToggle, param: "reverb", value: nil, flag: true), songMs: 5_000,
                 settings: .neutral, automated: false)
        clock.ms += 1
        let outgoing = acc.end(reason: .mixed, songMs: 6_000, settings: .neutral, automated: false,
                               transition: .djMix, toSongId: "b")
        XCTAssertEqual(outgoing?.songId, "a")
        XCTAssertEqual(outgoing?.transition?.kind, .djMix)
        XCTAssertEqual(outgoing?.transition?.toSongId, "b")

        let incoming = acc.begin(songId: "b", baseSongId: "b", songMs: 0, settings: .neutral, automated: true)
        XCTAssertNil(incoming, "nothing was open, so nothing is returned")
        XCTAssertEqual(acc.openBaseSongId, "b", "the incoming play is open from the fade start")
    }

    /// A play with no listener event and no manual transition is not stored.
    func testUntouchedPlayIsNotStored() {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: .neutral, automated: false)
        clock.ms += 200_000
        acc.settle(songMs: 200_000, settings: .neutral, automated: false)
        let play = acc.end(reason: .ended, songMs: 200_000, settings: .neutral, automated: false, transition: .natural)
        XCTAssertNil(play)
        XCTAssertFalse(acc.isOpen, "the play is closed even when not stored")
    }

    /// A ⏭ inside the first 20 s is browsing, and the second of two skips within 5 s is browsing too.
    func testBrowsingSkipsAreRecordedButMarked() {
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

    func testSecondSkipWithinFiveSecondsIsBrowsing() {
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

    func testSkipWellInsideSongIsLearnable() {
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

    func testEventsCappedAtTwoThousandPerPlay() {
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
        XCTAssertEqual(play?.events.count, PerformanceAccumulator.maxEventsPerPlay)
    }

    func testSpansCappedPerPlay() {
        let clock = FakeClock()
        var acc = makeAccumulator(clock)
        let n = PerformanceSettings.neutral
        _ = acc.begin(songId: "s", baseSongId: "s", songMs: 0, settings: n, automated: false)
        for i in 1...(PerformanceAccumulator.maxSpansPerPlay + 50) {
            clock.ms += 10
            // Alternate the settings so no two spans merge.
            let s = PerformanceSettings(rate: i % 2 == 0 ? 1.0 : 1.01)
            acc.settle(songMs: i * 10, settings: s, automated: false)
        }
        clock.ms += 1
        acc.move(ListenerMove(kind: .volume, param: nil, value: 0.9, flag: nil), songMs: 1_000_000,
                 settings: n, automated: false)
        clock.ms += 1
        let play = acc.end(reason: .ended, songMs: 1_000_000, settings: n, automated: false, transition: .natural)
        XCTAssertEqual(play?.heard.count, PerformanceAccumulator.maxSpansPerPlay)
    }

    // MARK: - Store: persistence, corrupt file, forward-tolerant decode, newest-5000

    @MainActor
    func testCorruptFileIsRenamedAsideNeverOverwritten() throws {
        let url = tempURL("pocketdj-performance.json")
        try Data("not json at all {".utf8).write(to: url)
        let store = PerformanceStore(fileURL: url)
        store.loadNow()
        XCTAssertTrue(store.plays.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "the bad file is moved, not left in place")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertTrue(siblings.contains { $0.hasPrefix("pocketdj-performance.corrupt-") },
                      "the bad file is kept aside under a corrupt- name")
    }

    @MainActor
    func testStoreRoundTripsThroughDisk() {
        let url = tempURL("pocketdj-performance.json")
        let store = PerformanceStore(fileURL: url)
        store.loadNow()
        let play = PerformancePlay(id: "p1", songId: "s", baseSongId: "s", startedAt: 1, sessionId: "x",
                                   endReason: .skipped, events: [], heard: [HeardSpan(fromMs: 0, toMs: 5, settings: .neutral)],
                                   transition: TransitionRecord(kind: .skip, atMs: 5, settingsAtExit: .neutral))
        store.add(play)
        store.flushSynchronously()
        XCTAssertEqual(PerformanceStore.readFile(url).plays, [play])
    }

    @MainActor
    func testStoreKeepsNewestFiveThousand() {
        let url = tempURL("pocketdj-performance.json")
        let store = PerformanceStore(fileURL: url)
        store.loadNow()
        for i in 0..<(PerformanceStore.maxPlays + 3) {
            store.add(PerformancePlay(id: "p\(i)", songId: "s", baseSongId: "s", startedAt: Int64(i),
                                      sessionId: "x", endReason: .skipped, events: [], heard: []))
        }
        XCTAssertEqual(store.plays.count, PerformanceStore.maxPlays)
        XCTAssertEqual(store.plays.first?.id, "p3", "the oldest plays go first")
        XCTAssertEqual(store.plays.last?.id, "p\(PerformanceStore.maxPlays + 2)")
    }

    /// Forward-tolerant: a missing key takes its default, and an unknown event kind round-trips.
    func testDecodingIsForwardTolerant() throws {
        let json = """
        {"schemaVersion": 9, "plays": [{
           "id": "p9", "songId": "s", "startedAt": 5, "sessionId": "x",
           "endReason": "ended",
           "events": [{"id": "e1", "tMs": 3, "kind": "futureThing", "param": "x", "posMs": 7}],
           "someNewKey": {"a": 1}
        }]}
        """
        let doc = try JSONDecoder().decode(PerformanceDocument.self, from: Data(json.utf8))
        let play = try XCTUnwrap(doc.plays.first)
        XCTAssertEqual(play.baseSongId, "s", "a missing baseSongId falls back to the songId")
        XCTAssertTrue(play.heard.isEmpty)
        XCTAssertNil(play.transition)
        XCTAssertNil(play.preset, "Stage A never sets a preset")
        let encoded = try String(data: JSONEncoder().encode(doc), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains("futureThing"), "an unknown event kind survives a re-save")
    }

    func testPresetAlwaysNilInStageA() {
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
    func testPitchAndTempoChangedOneAfterTheOtherGiveOneSpanWithBothValues() {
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
    func testStemDropAndReturnRoundTripsWithExactPositions() {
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

        let url = tempURL("pocketdj-performance.json")
        let store = PerformanceStore(fileURL: url)
        store.loadNow()
        store.add(play)
        store.flushSynchronously()
        let loaded = PerformanceStore.readFile(url).plays.first
        let events = loaded?.events ?? []
        XCTAssertEqual(events.map { $0.kind }, [.stemMute, .stemMute, .stemMute, .stemMute])
        XCTAssertEqual(events.map { $0.param }, ["drums", "bass", "drums", "bass"])
        XCTAssertEqual(events.map { $0.flag }, [true, true, false, false])
        XCTAssertEqual(events.map { $0.posMs }, [60_000, 60_000, 92_000, 92_000])
        XCTAssertEqual(loaded?.heard.last?.settings, back)
    }

    /// Setting stem mode on, then muting two stems, reads back as three ordered events.
    func testStemModeThenTwoMutesIsThreeOrderedEvents() {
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
