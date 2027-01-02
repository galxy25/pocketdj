import AVFoundation
import Observation
import os
import XCTest
@testable import PocketDJ

/// NOW PLAYING DJ MODE — the integration (docs/design/np-dj-mode.md §8).
///
///  • PURE: the status chip words, the membership inversion, the snapshot field.
///  • `NowPlayingDSP` TAIL DECK over real sine WAVs (skipped without an audio device): the
///    handover keeps the playhead, the fade reaches 0 / 1, the tail is released, pause / skip /
///    seek mid-transition, the listener touch, and the decline paths.
///  • `SetlistPlayer` DJ over burned WAVs: DJ ⇒ Mix Mode, Mix off ⇒ DJ off, the advance at the
///    FADE START, snapshot round-trip (held), the Mix tab suspends it, the selector respects
///    fixed rows + the buffered next, a non-local next is a normal advance, and leveling lands.
///
/// Every wait polls the ASSERTED condition (no fixed sleeps).
@MainActor
final class DJModeTests: XCTestCase {
    private var saved: (tick: Double, lead: Double, ramp: Double, debounce: Double, retry: Double)!

    override func setUp() {
        super.setUp()
        saved = (NowPlayingDSP.djTickSeconds, NowPlayingDSP.djHandoverLead, NowPlayingDSP.levelRampSeconds,
                 SetlistPlayer.djReplanDebounceSeconds, NowPlayingDSP.djRetrySeconds)
        NowPlayingDSP.levelRampSeconds = 0.2
        SetlistPlayer.djReplanDebounceSeconds = 0.05
        NowPlayingDSP.djRetrySeconds = 0.2
    }

    override func tearDown() {
        NowPlayingDSP.djTickSeconds = saved.tick
        NowPlayingDSP.djHandoverLead = saved.lead
        NowPlayingDSP.levelRampSeconds = saved.ramp
        SetlistPlayer.djReplanDebounceSeconds = saved.debounce
        NowPlayingDSP.djRetrySeconds = saved.retry
        super.tearDown()
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 8, _ predicate: () -> Bool) async {
        await StemAudioProbe.wait(timeout: timeout, until: predicate)
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    // MARK: - Pure

    func testIndicatorWords() {
        XCTAssertNil(DJMode.Indicator.off.chipText)
        XCTAssertEqual(DJMode.Indicator.nextReady.chipText, "DJ — next mixes in")
        XCTAssertEqual(DJMode.Indicator.bufferingNext(0.42).chipText, "DJ — buffering next 42%")
        XCTAssertEqual(DJMode.Indicator.bufferingNext(nil).chipText, "DJ — buffering next")
        XCTAssertEqual(DJMode.Indicator.mixing.chipText, "DJ — mixing")
        XCTAssertNotNil(DJMode.Indicator.suspended.chipText)
        XCTAssertTrue(DJMode.Indicator.bufferingNext(nil).isBuffering)
        XCTAssertFalse(DJMode.Indicator.nextReady.isBuffering)
        // The Mix Mode chip carries the DJ words after its own (and VoiceOver reads all three).
        let chip = MixModeChipLabel.Content(indicator: .engaged, note: "Clean edition", dj: "DJ — mixing")
        XCTAssertEqual(chip?.spoken, "Mixing · DJ — mixing · Clean edition")
        XCTAssertEqual(MixModeChipLabel.Content(indicator: .engaged, note: nil)?.spoken, "Mixing",
                       "no DJ words: the Mix Mode chip is exactly what it was")
    }

    func testMembershipInvertsTheFlattenedCollections() {
        let m = DJMode.membership([
            .init(id: "p1", kind: "pocket", name: "P", songIds: ["a", "b"]),
            .init(id: "l1", kind: "playlist", name: "L", songIds: ["b", "c"]),
        ])
        XCTAssertEqual(m["a"], ["p1"])
        XCTAssertEqual(m["b"], ["p1", "l1"])
        XCTAssertEqual(m["c"], ["l1"])
        XCTAssertNil(m["z"])
    }

    func testSnapshotCarriesDJModeAndOldSnapshotsDecode() throws {
        var st = DJModeState(enabled: true)
        st.planner = DJSetPlanner.State(seed: 42)
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_dj", source: .init(kind: "playlist", id: "p", name: "P"),
            queue: [.init(songId: "s1", title: "S1", artist: "A", lengthMs: nil, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, npMixMode: NPMixModeState(enabled: true),
            djMode: st, updatedAt: 0)
        let data = try JSONEncoder().encode(snap)
        XCTAssertEqual(try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self, from: data).djMode, st)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj["djMode"] = nil
        let old = try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.djMode, "a pre-DJ snapshot restores with DJ Mode off")
        XCTAssertEqual(try JSONDecoder().decode(DJModeState.self, from: Data(#"{"enabled":true}"#.utf8)),
                       DJModeState(enabled: true), "no planner yet decodes")
    }

    // MARK: - NowPlayingDSP tail deck (real graph)

    private func makeBurns() -> BurnStore {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-burn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    private func wav(_ seconds: Double, hz: Double = 440) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sr = 44_100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let frames = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for c in 0..<2 {
            for i in 0..<Int(frames) { buf.floatChannelData![c][i] = Float(sin(2 * .pi * hz * Double(i) / sr)) * 0.2 }
        }
        try file.write(from: buf)
        return url
    }

    /// A DSP playing A (`seconds` long) near its end, with B on disk to mix into.
    private func playingDSP(aSeconds: Double = 8, at: Double = 4) throws -> (NowPlayingDSP, URL, URL) {
        let a = try wav(aSeconds), b = try wav(8, hz: 660)
        let d = NowPlayingDSP(burns: makeBurns())
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: at, songId: "A", play: true, stemKey: "A")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        return (d, a, b)
    }

    private func spec(_ b: URL, preRoll: Double = 0.4, fade: Double = 0.6, postRoll: Double = 0.4,
                      outRate: Double = 1.05, inRate: Double = 0.95, texture: Bool = true,
                      release: (() -> Void)? = nil) -> NowPlayingDSP.DJTransition {
        let plan = AutoTransition.Plan(isGlide: true, preRollSeconds: preRoll, fadeSeconds: fade,
                                       postRollSeconds: postRoll, fadeRestore: nil)
        return NowPlayingDSP.DJTransition(
            plan: plan, outRate: outRate, outPitch: 0.5, inRate: inRate, inPitch: -0.5,
            texture: texture ? (.filter, 0.6) : nil,
            outgoingBeat: .init(bpm: 120), incoming: .init(songId: "B", stemKey: "B", url: b, startMs: nil, lengthMs: nil,
                                                           release: release, beat: .init(bpm: 120), levelDb: -3))
    }

    private func rendering(_ d: NowPlayingDSP) async {
        await waitUntil("A rendering") { d.isPlaying && d.mainNodePlayingForTesting() && d.currentTime > 4.05 }
    }

    /// THE HANDOVER keeps the playhead: the outgoing moves onto the tail at the frame the main
    /// voice was at, so the song clock never jumps (± a tick) and the main voice stops.
    func testHandoverMovesTheOutgoingOntoTheTailAtItsPlayhead() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        let nodes = d.attachedNodeCountForTesting
        let before = d.currentTime
        let t0 = Date()
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 1.5)))
        XCTAssertEqual(d.djPhase, .preRoll)
        XCTAssertTrue(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.attachedNodeCountForTesting, nodes + 9, "the tail deck's 9 nodes join the engine")
        await waitUntil("handover landed: the main voice stopped, the tail carries the song") {
            !d.mainNodePlayingForTesting() && d.tailPlayingForTesting && d.tailPlayheadForTesting() != nil
        }
        let elapsed = Date().timeIntervalSince(t0)
        let tailPos = try XCTUnwrap(d.tailPlayheadForTesting())
        // The ramp bends the tempo a little (≤ +5 %): the song advanced ~elapsed at ~1×.
        XCTAssertEqual(tailPos, before + elapsed, accuracy: 0.2, "the tail plays on from the outgoing's playhead")
        XCTAssertEqual(d.currentTime, tailPos, accuracy: 0.1, "the deck's clock rides the tail")
        XCTAssertEqual(d.loadedSongId, "A", "still the outgoing song during the pre-roll")
        XCTAssertEqual(d.tailGainForTesting ?? 0, 1, accuracy: 0.01, "the handover lands the tail at full gain")
    }

    /// FADE: the advance fires once at the fade start, the incoming comes up from 0 on the main
    /// chain at its glide target while the tail goes 1 → 0; at the fade's end the tail is RELEASED
    /// (nodes detached), the main gain is 1, and the post-roll eases the overlays back to identity.
    func testFadeReachesZeroAndOneAndTheTailIsReleased() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        let nodes = d.attachedNodeCountForTesting
        var advanced: [String] = []
        var engaged: [String] = []
        var ended: [String] = []
        var released = 0
        d.onDJFadeStart = { advanced.append($0); return true }
        d.onDJIncomingEngaged = { id, _, _ in engaged.append(id) }
        d.onDJTransitionEnded = { _, how in ended.append(how) }
        XCTAssertNil(d.beginDJTransition(spec(b, release: { released += 1 })))
        await waitUntil("fade") { d.djPhase == .fade }
        XCTAssertEqual(advanced, ["B"], "the host advances at the FADE START")
        XCTAssertEqual(engaged, ["B"])
        XCTAssertEqual(d.loadedSongId, "B", "the incoming is the current song from the fade start")
        XCTAssertLessThan(d.mainFadeGainForTesting, 0.6, "the incoming starts silent")
        XCTAssertEqual(d.timePitchRate, 0.95, accuracy: 1e-3, "the incoming is pinned at its glide target")
        XCTAssertEqual(d.tailRateForTesting ?? 0, 1.05, accuracy: 1e-3, "the outgoing is pinned at its target")
        XCTAssertFalse(d.filterBandBypassed, "the texture sweeps the incoming's filter")
        XCTAssertEqual(d.levelTargetDb, -3, accuracy: 1e-3, "the incoming's leveling gain")
        await waitUntil("the incoming's gain lands in a few ms (never a step)") { abs(d.levelTrimGainDb + 3) < 1e-3 }
        await waitUntil("fade landed: the tail released") { d.djPhase != .fade }
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.attachedNodeCountForTesting, nodes, "every tail node detached")
        XCTAssertEqual(d.mainFadeGainForTesting, 1)
        await waitUntil("post-roll done") { d.djPhase == .idle }
        XCTAssertEqual(ended, ["complete"])
        XCTAssertEqual(d.timePitchRate, 1, accuracy: 1e-3, "back to the listener's tempo")
        XCTAssertEqual(d.timePitchPitchCents, 0, accuracy: 1e-3)
        XCTAssertTrue(d.filterBandBypassed, "the texture swept back out")
        XCTAssertTrue(d.isPlaying)
        XCTAssertTrue(d.mainNodePlayingForTesting())
        XCTAssertEqual(released, 0, "the incoming's scope is the main chain's now (released at its disengage)")
        d.disengage()
        XCTAssertEqual(released, 1)
    }

    /// PAUSE mid-transition pauses BOTH decks; ▶ resumes both and the transition completes.
    func testPauseMidTransitionPausesBothDecksAndResumes() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, fade: 1.5)))
        await waitUntil("fade, both decks sounding") {
            d.djPhase == .fade && d.tailPlayingForTesting && d.mainNodePlayingForTesting()
        }
        d.pause()
        XCTAssertFalse(d.isPlaying)
        XCTAssertFalse(d.tailPlayingForTesting, "the tail paused")
        XCTAssertFalse(d.mainNodePlayingForTesting(), "the incoming paused")
        XCTAssertEqual(d.djPhase, .fade, "the transition waits")
        d.resume()
        XCTAssertTrue(d.isPlaying)
        XCTAssertTrue(d.tailPlayingForTesting)
        XCTAssertTrue(d.mainNodePlayingForTesting())
        await waitUntil("transition completes after the resume") { d.djPhase == .idle }
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.loadedSongId, "B")
    }

    /// SKIP / STOP (`disengage`) mid-transition cuts the tail: nodes gone, nothing sounding.
    func testDisengageMidTransitionCutsTheTail() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        let nodes = d.attachedNodeCountForTesting
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, fade: 2)))
        await waitUntil("fade") { d.djPhase == .fade }
        d.disengage()
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.attachedNodeCountForTesting, nodes)
        XCTAssertFalse(d.isEngaged)
        XCTAssertEqual(d.levelTrimGainDb, 0, "leveling resets with the engagement")
    }

    /// SEEK in the pre-roll cuts the tail and puts the OUTGOING back on the main chain at the
    /// target; a seek after the fade started cuts the tail and the incoming carries on.
    func testSeekMidTransitionCutsTheTail() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        var released = 0
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 3, release: { released += 1 })))
        await waitUntil("handover landed") { !d.mainNodePlayingForTesting() && d.tailPlayingForTesting }
        d.seek(toSongSeconds: 2)
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.loadedSongId, "A", "still the outgoing — no advance")
        XCTAssertEqual(released, 1, "the incoming's scope goes back")
        await waitUntil("the outgoing plays on the main chain from the target") {
            d.mainNodePlayingForTesting() && d.currentTime > 2.0 && d.currentTime < 3.5
        }
        XCTAssertEqual(d.timePitchRate, 1, accuracy: 1e-3, "no glide left behind")

        // …and after the fade started: the tail goes, the incoming stays.
        d.seek(toSongSeconds: 5)
        await waitUntil("near the end again") { d.currentTime > 5.05 }
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 0.2, fade: 2)))
        await waitUntil("fade") { d.djPhase == .fade }
        d.seek(toSongSeconds: 1)
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.loadedSongId, "B")
        XCTAssertEqual(d.mainFadeGainForTesting, 1, "the incoming at full gain at once")
        await waitUntil("the incoming plays from the target") { d.mainNodePlayingForTesting() && d.currentTime >= 1 }
    }

    /// A listener touch on tempo mid-fade ends the glide at once (the listener wins); the
    /// crossfade carries on and completes without a post-roll.
    func testListenerTouchEndsTheGlide() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, fade: 1.5)))
        await waitUntil("fade") { d.djPhase == .fade }
        XCTAssertEqual(d.timePitchRate, 0.95, accuracy: 1e-3)
        d.setRate(1.1)
        XCTAssertEqual(d.timePitchRate, 1.1, accuracy: 1e-3, "the listener's tempo, no glide on top")
        XCTAssertEqual(d.djPhase, .fade, "the crossfade itself carries on")
        await waitUntil("done") { d.djPhase == .idle }
        XCTAssertEqual(d.timePitchRate, 1.1, accuracy: 1e-3)
        XCTAssertTrue(d.filterBandBypassed, "no texture left on")
    }

    // MARK: - The controls MOVE with the automation (np-dj-mode §7, Levi 2026-11-09)

    /// Pre-roll: the display shows the OUTGOING's automated tempo / pitch / sweep (crossfade 0);
    /// from the fade start the INCOMING's, the crossfade climbing; after the post-roll it lets go
    /// (inactive, the listener's values). The listener's own values never move.
    func testDisplayTracksTheAutomation() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        XCTAssertFalse(d.djDisplay.active, "nothing automated yet")
        XCTAssertEqual(d.displayRate, 1)
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 1.2, fade: 1.2, postRoll: 0.8)))
        XCTAssertTrue(d.djDisplay.active)
        XCTAssertEqual(d.djDisplay.phase, "preRoll")
        await waitUntil("the outgoing's glide shows mid pre-roll") {
            d.djDisplay.phase == "preRoll" && d.displayRate > 1.02 && d.displayPitch > 0.2
                && (d.displayEffect(.filter).on && d.displayEffect(.filter).strength > 0.2)
        }
        XCTAssertEqual(d.djDisplay.crossfade, 0)
        XCTAssertEqual(d.rate, 1, "the listener's tempo is untouched")
        XCTAssertEqual(d.pitch, 0)
        XCTAssertFalse(d.isEnabled(.filter), "the listener's filter is still off")
        await waitUntil("fade: the incoming's values, the crossfade moving") {
            d.djDisplay.phase == "fade" && d.djDisplay.crossfade > 0.2 && d.djDisplay.crossfade < 0.9
        }
        XCTAssertEqual(d.displayRate, 0.95, accuracy: 0.01, "the incoming pinned at its glide target")
        XCTAssertEqual(d.displayPitch, -0.5, accuracy: 0.01)
        await waitUntil("post-roll eases back") { d.djDisplay.phase == "postRoll" && d.displayRate > 0.955 }
        XCTAssertEqual(d.djDisplay.crossfade, 1)
        await waitUntil("released") { !d.djDisplay.active }
        XCTAssertEqual(d.displayRate, d.rate)
        XCTAssertEqual(d.displayPitch, d.pitch)
        XCTAssertFalse(d.displayEffect(.filter).on)
    }

    /// The display publishes at the throttled rate (~16 Hz), not per tick / buffer.
    func testDisplayPublishesAtTheThrottledRate() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        var changes = 0
        func watch() {
            withObservationTracking { _ = d.djDisplay.rate } onChange: { Task { @MainActor in changes += 1; watch() } }
        }
        watch()
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 1.0, fade: 0.6, postRoll: 0.2)))
        let start = Date()
        await waitUntil("pre-roll over") { d.djPhase != .preRoll }
        let secs = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(changes, 3, "the tempo visibly moves")
        XCTAssertLessThanOrEqual(Double(changes), secs * 25 + 3, "≈16 Hz, never the 40 Hz conductor tick")
    }

    /// A touch takes over from the DISPLAYED value (no jump) and ends the automation display;
    /// nothing automated is written to the listener's state the FX Lock / snapshot read.
    func testTouchTakesOverFromTheDisplayedValueAndNothingPersists() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        var userFX = 0
        d.onUserEffectChange = { userFX += 1 }
        XCTAssertNil(d.beginDJTransition(spec(b, fade: 1.5, postRoll: 1.5)))
        await waitUntil("fade") { d.djPhase == .fade && d.djDisplay.phase == "fade" }
        XCTAssertTrue(d.effectSettings.isEmpty, "the sweep never reaches the FX Lock carry")
        XCTAssertEqual(userFX, 0)
        XCTAssertEqual(d.rate, 1, "automation never becomes the listener's tempo")
        let shown = d.displayRate
        d.setRate(shown)                                  // the slider's first drag value = what it showed
        XCTAssertEqual(Double(d.timePitchRate), shown, accuracy: 1e-3, "no jump: the heard tempo stays put")
        XCTAssertEqual(d.rate, shown, accuracy: 1e-9, "the listener owns the shown value now")
        XCTAssertEqual(d.displayRate, shown, accuracy: 1e-3)
        await waitUntil("done") { d.djPhase == .idle && !d.djDisplay.active }
        XCTAssertEqual(d.displayRate, shown, accuracy: 1e-9)
    }

    // MARK: - The leveling trim is visible (Levi 2026-11-09: "I expect to see the gain automation")

    /// The readout follows the 2 s leveling ramp (throttled — not every 20 ms step) and never
    /// touches the listener's Gain.
    func testLevelingReadoutFollowsTheRamp() async throws {
        let (d, _, _) = try playingDSP()
        await rendering(d)
        XCTAssertEqual(d.djDisplay.leveling.current.status, .inactive, "no DJ leveling ⇒ no readout")
        NowPlayingDSP.levelRampSeconds = 0.6
        defer { NowPlayingDSP.levelRampSeconds = LoudnessLeveling.rampSeconds }
        var changes = 0
        func watch() {
            withObservationTracking { _ = d.djDisplay.leveling } onChange: { Task { @MainActor in changes += 1; watch() } }
        }
        watch()
        d.setLevelingStatus(.measured)
        d.setLevel(db: 4, ramp: true)
        await waitUntil("mid-ramp shows a partial trim") {
            d.djDisplay.leveling.current.trimDb > 0.5 && d.djDisplay.leveling.current.trimDb < 3.5
        }
        await waitUntil("lands") { !d.levelRampInFlight && abs(d.djDisplay.leveling.current.trimDb - 4) < 0.05 }
        XCTAssertEqual(DJLevelingReadoutRow.words(d.djDisplay.leveling.current), "+4.0 dB")
        XCTAssertLessThan(changes, 30 / 3 + 4, "throttled (~every 3rd of 30 steps), not per step")
        XCTAssertEqual(d.volume, 1, "the listener's Gain never moves")
    }

    /// Through a crossfade the outgoing's trim fades out against the incoming's coming in,
    /// equal-power; after the fade only the incoming's remains.
    func testLevelingReadoutCrossfadesOutToIn() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        d.setLevelingStatus(.measured)
        d.setLevel(db: 2, ramp: false)
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 0.3, fade: 1.6, postRoll: 0.2)))   // incoming −3 dB
        await waitUntil("pre-roll: the outgoing's trim is the shown one") {
            d.djPhase == .preRoll && abs(d.djDisplay.leveling.current.trimDb - 2) < 0.05 && d.djDisplay.leveling.outgoing == nil
        }
        await waitUntil("mid-fade: out → in") {
            guard let o = d.djDisplay.leveling.outgoing else { return false }
            return abs(o.trimDb - 2) < 0.05 && abs(d.djDisplay.leveling.current.trimDb + 3) < 0.05
                && d.djDisplay.leveling.outGain < 0.95 && d.djDisplay.leveling.inGain > 0.3
        }
        let r = d.djDisplay.leveling
        XCTAssertEqual(r.outGain * r.outGain + r.inGain * r.inGain, 1, accuracy: 0.03, "equal-power")
        await waitUntil("after the fade only the incoming's") { d.djPhase != .fade && d.djDisplay.leveling.outgoing == nil }
        XCTAssertEqual(d.djDisplay.leveling.current.trimDb, -3, accuracy: 0.05)
        XCTAssertEqual(d.volume, 1)
    }

    /// The words never pretend: measuring / off / unavailable are said, not shown as 0 dB.
    func testLevelingWords() {
        typealias S = DJAutomationDisplay.LevelSide
        XCTAssertEqual(DJLevelingReadoutRow.words(S(status: .measuring, trimDb: 0)), "measuring…")
        XCTAssertEqual(DJLevelingReadoutRow.words(S(status: .off, trimDb: 0)), "off")
        XCTAssertEqual(DJLevelingReadoutRow.words(S(status: .unavailable, trimDb: 0)), "unavailable")
        XCTAssertEqual(DJLevelingReadoutRow.words(S(status: .measured, trimDb: -4.46)), "−4.5 dB")
        XCTAssertEqual(DJLevelingReadoutRow.words(S(status: .measured, trimDb: 0.01)), "0.0 dB")
    }

    // MARK: - Progressive analysis: a hint stands in, the final RAMPS in (np-dj-mode §5a)

    /// The quick pass's loudness hint levels the song at once (≈, clamped ±4 dB); when the full
    /// measurement lands it ramps there over the leveling ramp — never a jump mid-song.
    func testLoudnessHintIsReplacedByTheFinalWithARamp() async throws {
        let r = try rig(["h1", "h2"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-an-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sched = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: url))
        sched.mayRun = { false }                              // the cache is seeded by hand below
        r.seq.analysisScheduler = sched
        NowPlayingDSP.levelRampSeconds = 0.6
        defer { NowPlayingDSP.levelRampSeconds = LoudnessLeveling.rampSeconds }
        r.seq.play([item("h1"), item("h2")])
        await waitUntil("h1 playing") { r.rips.nowPlaying?.songId == "h1" }
        let file = try XCTUnwrap(r.rips.nowPlaying?.url)
        let key = try XCTUnwrap(LoudnessCache.key(songId: "h1", url: file))
        sched.cache.store(.init(kind: .quick, bpm: 120, bpmConfidence: 0.9, lufs: -40), for: key)   // ⇒ +26 → clamped +4
        var seen: [DJAutomationDisplay.LevelSide] = []
        func watch() {
            withObservationTracking { seen.append(r.dsp.djDisplay.leveling.current) } onChange: {
                Task { @MainActor in watch() }
            }
        }
        r.seq.setDJMode(true)
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        watch()
        await waitUntil("the final lands", timeout: 15) {
            r.dsp.djDisplay.leveling.current.status == .measured && !r.dsp.levelRampInFlight
        }
        let est = seen.filter { $0.status == .estimated }
        XCTAssertFalse(est.isEmpty, "the hint stood in first (≈)")
        XCTAssertLessThanOrEqual(est.map(\.trimDb).max() ?? 99, AudioAnalysis.hintGainClampDb + 0.05, "the hint is clamped")
        let cache = try XCTUnwrap(r.seq.loudnessCache)
        let final = try XCTUnwrap(cache.gainDb(for: key))
        // (The trace can miss the last step while its watch re-arms — read the settled readout.)
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.trimDb, final, accuracy: 0.06)
        // RAMPS all the way: the hint coming in and the final taking over move the trim in small
        // published steps (≤ 1 dB at ~16 Hz over a 0.6 s ramp) — never a jump.
        let trims = seen.filter { $0.status == .estimated || $0.status == .measured }.map(\.trimDb)
        let steps = zip(trims, trims.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThanOrEqual(steps.max() ?? 0, 1.0, "ramped, not jumped (\(trims))")
    }

    /// The host REFUSING the advance at the fade start (the queue moved) puts the outgoing back.
    func testHostRefusalAtTheFadeStartKeepsTheOutgoing() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.setRate(1.02)
        d.onDJFadeStart = { _ in false }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 0.2)))
        await waitUntil("cut back") { d.djPhase == .idle }
        XCTAssertEqual(d.loadedSongId, "A")
        XCTAssertEqual(d.rate, 1.02, accuracy: 1e-9, "the outgoing keeps the listener's controls")
        // The HAND-BACK: the main chain picks the song up at the tail's playhead (a 60 ms cross,
        // no gap), then the tail goes and the glide eases back to the listener's tempo.
        await waitUntil("A plays on the main chain, the tail released") {
            d.mainNodePlayingForTesting() && d.isPlaying && !d.tailDeckActiveForTesting && !d.djReturningForTesting
        }
        let t = d.currentTime
        XCTAssertGreaterThan(t, 4.2, "the song carried on from where the tail had it (never restarted)")
        await waitUntil("the glide eased back") { abs(d.timePitchRate - 1.02) < 1e-3 }
        XCTAssertEqual(d.djRateOverlayForTesting, 1, accuracy: 1e-9)
        XCTAssertTrue(d.filterBandBypassed, "the texture eased out too")
        XCTAssertEqual(d.retiringTailCountForTesting, 0)
    }

    /// DECLINES touch nothing (and hand the incoming's scope back): paused, in flight, an
    /// unreadable incoming, too close to the end, muted stems.
    func testDeclinePaths() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        var released = 0
        d.pause()
        XCTAssertEqual(d.beginDJTransition(spec(b, release: { released += 1 })), "not playing")
        d.resume()
        await waitUntil("playing") { d.mainNodePlayingForTesting() }
        let bogus = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-missing-\(UUID().uuidString).wav")
        XCTAssertEqual(d.beginDJTransition(spec(bogus, release: { released += 1 })), "incoming unreadable")
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 2)))
        XCTAssertEqual(d.beginDJTransition(spec(b, release: { released += 1 })), "transition in flight")
        XCTAssertEqual(released, 3)
        XCTAssertEqual(d.djPhase, .preRoll, "the first transition is untouched")
        d.disengage()

        // Too close to the end (or already over) — declined either way.
        let (e, _, b2) = try playingDSP(aSeconds: 8, at: 7.6)
        await waitUntil("rendering near the end") { e.mainNodePlayingForTesting() && e.currentTime > 7.62 || !e.isPlaying }
        XCTAssertNotNil(e.beginDJTransition(spec(b2)))
        XCTAssertFalse(e.tailDeckActiveForTesting)
    }

    func testMutedStemsCarryOnTheTailAndDeclineOnlyWithLocksOff() async throws {
        let song = "pdj_djstems"
        var stems: [String: URL] = [:]
        for n in MixEngine.stemNames { stems[n] = try wav(8) }
        let a = try wav(8), b = try wav(8)
        let d = NowPlayingDSP(burns: makeBurns())
        d.profileStemResolve = { $0 == song ? stems : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 4, songId: song, play: true, stemKey: song ?? "")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.setStemMode(true))
        await waitUntil("stems on air") { d.stemsOnAir && d.stemHandover == nil }
        d.toggleStemMute("vocals")
        var off = spec(b, preRoll: 1)
        off.locksThroughMix = false
        XCTAssertEqual(d.beginDJTransition(off), "stems-muted", "locks off: as before")
        await waitUntil("stems rendering") { d.stemNodesPlayingForTesting() }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 1)), "locks on: a muted stem mixes")
        XCTAssertEqual(d.tailStemNamesForTesting, MixEngine.stemNames)
        await waitUntil("the tail carries the stems") { d.tailPlayingForTesting && !d.stemNodesPlayingForTesting() }
    }

    // MARK: - SetlistPlayer DJ (real sequencer + DSP over burned WAVs)

    private struct Rig {
        let rips: RipsStore; let burns: BurnStore; let player: PlayerEngine
        let seq: SetlistPlayer; let dsp: NowPlayingDSP
    }

    private func rig(_ ids: [String], seconds: Double = 8) throws -> Rig {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        rips.setManifest(Dictionary(uniqueKeysWithValues: ids.map { ($0, RipsStore.ManifestEntry(key: "rips/\($0).mp3", source: "digital")) }))
        let burns = try MixBurnFixture.burnStore(ids: ids, rips: rips, lengths: Dictionary(uniqueKeysWithValues: ids.map { ($0, seconds) }))
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let dsp = NowPlayingDSP(burns: burns)
        seq.dsp = dsp
        seq.djTimings = { DJMode.Timings(lead: 3, fade: 0.6, glide: 0.3) }
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-loud-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheURL) }
        seq.loudnessCache = LoudnessCache(fileURL: cacheURL)
        addTeardownBlock { @MainActor in seq.stop(); dsp.disengage() }
        return Rig(rips: rips, burns: burns, player: player, seq: seq, dsp: dsp)
    }

    private func item(_ id: String) -> SetlistPlayer.Item { .init(id: id, title: id, artist: "A") }

    private func startDJ(_ r: Rig, _ ids: [String], items: [SetlistPlayer.Item]? = nil) async throws {
        r.seq.play(items ?? ids.map(item))
        await waitUntil("\(ids[0]) playing") { r.rips.nowPlaying?.songId == ids[0] }
        r.seq.setDJMode(true)
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        await waitUntil("engaged + armed") { r.seq.mixEngaged && r.dsp.djArmed }
        if !r.dsp.isPlaying { r.dsp.resume() }
    }

    /// Remembered DJ Mode is live, not just a lit switch: a new play goes to the DSP and arms.
    func testANewPlayInRememberedDJModeEngagesAndArms() async throws {
        let r = try rig(["a", "b", "c"])
        try await startDJ(r, ["a", "b"])
        r.seq.play([item("c"), item("a")])
        XCTAssertTrue(r.seq.djMode.enabled)
        await waitUntil("c engaged + armed") {
            r.rips.nowPlaying?.songId == "c" && r.seq.mixEngaged && r.dsp.djArmed
        }
    }

    /// The memory is shared through its seam (a relaunch), and turning DJ off is remembered too.
    func testDJMemoryCrossesPlayersAndRemembersOff() throws {
        var stored: NPModeMemory?
        let a = try rig(["a"]), b = try rig(["b"])
        for r in [a, b] {
            r.seq.loadModeMemory = { stored }
            r.seq.saveModeMemory = { stored = $0 }
        }
        a.seq.play([item("a")])
        XCTAssertNil(stored, "playing is not a choice")
        a.seq.setDJMode(true)
        XCTAssertEqual(stored, NPModeMemory(mix: true, dj: true))
        a.seq.stop()
        XCTAssertEqual(stored, NPModeMemory(mix: true, dj: true))
        b.seq.play([item("b")])
        XCTAssertTrue(b.seq.djMode.enabled)
        b.seq.setDJMode(false)
        XCTAssertEqual(stored, NPModeMemory(mix: true, dj: false), "DJ off leaves Mix Mode as it is")
        b.seq.play([item("b")])
        XCTAssertFalse(b.seq.djMode.enabled)
        XCTAssertTrue(b.seq.mixMode.enabled)
    }

    /// An album stays in track order in DJ Mode; the same rows from a playlist may be re-ordered.
    func testDJModeNeverReordersAnAlbum() throws {
        let ids = (0..<12).map { "t\($0)" }
        let r = try rig(ids)
        // Alternating tempos: the selector has every reason to regroup them.
        r.seq.djSongFacts = { id in
            var f = DJMode.SongFacts()
            f.bpm = (Int(id.dropFirst()) ?? 0) % 2 == 0 ? 90 : 128
            return f
        }
        r.seq.originProvider = { _ in (.playlist, "p") }
        r.seq.play(ids.map(item))
        r.seq.setDJMode(true)
        r.seq.djReplan(reason: "test")
        XCTAssertNotEqual(r.seq.queue.map(\.id), ids, "precondition: a playlist is re-ordered")
        r.seq.originProvider = { _ in (.album, "alb") }
        r.seq.play(ids.map(item))
        XCTAssertTrue(r.seq.djMode.enabled)
        r.seq.djReplan(reason: "test")
        XCTAssertEqual(r.seq.queue.map(\.id), ids)
    }

    /// The planner's candidates carry the energy and mood seams.
    func testDJCandidatesCarryEnergyAndMood() throws {
        let ids = (0..<8).map { "t\($0)" }
        // Energy: only t5 suits the build.
        let a = try rig(ids)
        a.seq.originProvider = { _ in (.playlist, "p") }
        a.seq.djEnergy = { $0 == "t5" ? 0.55 : 0.02 }
        a.seq.play(ids.map(item))
        a.seq.setDJMode(true)
        a.seq.djReplan(reason: "test")
        XCTAssertLessThanOrEqual(try XCTUnwrap(a.seq.queue.map(\.id).firstIndex(of: "t5")), 2)
        // Mood: t5 shares the playing song's tag (as does the held next row).
        let b = try rig(ids)
        b.seq.originProvider = { _ in (.playlist, "p") }
        b.seq.djSongFacts = { DJMode.SongFacts(mood: ["t0", "t1", "t5"].contains($0) ? ["calm"] : ["party"]) }
        b.seq.play(ids.map(item))
        b.seq.setDJMode(true)
        b.seq.djReplan(reason: "test")
        XCTAssertLessThanOrEqual(try XCTUnwrap(b.seq.queue.map(\.id).firstIndex(of: "t5")), 2)
    }

    /// The timbre table is neither asked nor loaded until DJ Mode plans.
    func testTimbreIsNotLoadedWithDJModeOff() async throws {
        let r = try rig(["a", "b", "c"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-perf-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let loaded = expectation(description: "loaded")
        loaded.assertForOverFulfill = false
        var asks = 0
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let table = DJTimbreTable {
            loads.withLock { $0 += 1 }
            loaded.fulfill()
            return ["a": ["loud": 0.1, "punch": 0.1], "b": ["loud": 0.9, "punch": 0.9]]
        }
        r.seq.djEnergy = { asks += 1; return table[$0] }
        r.seq.performance = PerformanceStore(directory: dir)   // its row facts must not ask either
        r.seq.play(["a", "b", "c"].map(item))
        await waitUntil("a playing") { r.rips.nowPlaying?.songId == "a" }
        r.seq.djReplan(reason: "test")
        XCTAssertEqual(asks, 0)
        try await Task.sleep(for: .milliseconds(300))   // room for an eager load to show itself
        XCTAssertEqual(loads.withLock { $0 }, 0, "nothing loaded before DJ Mode")
        r.seq.setDJMode(true)
        r.seq.djReplan(reason: "test")
        XCTAssertGreaterThan(asks, 0)
        await fulfillment(of: [loaded], timeout: 5)
        await waitUntil("ranked") { table["b"] == 1 }
    }

    /// DJ ⇒ Mix Mode; Mix Mode off ⇒ DJ off; no session ⇒ no-op; stop ends it; a new play keeps it.
    func testDJImpliesMixModeAndMixOffTurnsItOff() async throws {
        let r = try rig(["a", "b"])
        r.seq.setDJMode(true)
        XCTAssertFalse(r.seq.djMode.enabled, "no session ⇒ no-op")
        r.seq.play([item("a"), item("b")])
        await waitUntil("a playing") { r.rips.nowPlaying?.songId == "a" }
        r.seq.setDJMode(true)
        XCTAssertTrue(r.seq.djMode.enabled)
        XCTAssertTrue(r.seq.mixMode.enabled, "DJ Mode turns Mix Mode on")
        XCTAssertNotNil(r.seq.djMode.planner, "the selector is seeded")
        r.seq.setMixMode(false)
        XCTAssertFalse(r.seq.djMode.enabled, "Mix Mode off turns DJ off")
        XCTAssertFalse(r.dsp.djArmed)
        r.seq.setDJMode(true)
        r.seq.play([item("b")])
        XCTAssertTrue(r.seq.djMode.enabled, "a new session keeps DJ Mode on")
        XCTAssertTrue(r.seq.mixMode.enabled)
        XCTAssertNotNil(r.seq.djMode.planner, "with its selector seeded")
        r.seq.stop()
        XCTAssertFalse(r.seq.djMode.enabled)
        XCTAssertEqual(r.seq.djIndicator, .off)
    }

    /// THE HEADLINE: a local row is engaged + armed at its start; in the lead window the DJ
    /// transition begins and the SEQUENCER ADVANCES AT THE FADE START — the index, `nowPlaying`
    /// and the DSP are on the incoming while the outgoing still fades on the tail.
    func testAdvanceHappensAtTheFadeStart() async throws {
        let r = try rig(["d1", "d2", "d3"])
        try await startDJ(r, ["d1", "d2", "d3"])
        XCTAssertEqual(r.seq.djIndicator, .nextReady)
        r.dsp.seek(toSongSeconds: 4.8)                      // 3.2 s left → the 3 s lead window next
        await waitUntil("the transition began") { r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.djIndicator, .mixing)
        await waitUntil("advanced at the fade start") { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.tailDeckActiveForTesting, "the outgoing still sounds on the tail when the index moves")
        XCTAssertEqual(r.dsp.djPhase, .fade)
        XCTAssertEqual(r.rips.nowPlaying?.songId, "d2")
        XCTAssertEqual(r.dsp.loadedSongId, "d2")
        XCTAssertTrue(r.seq.mixEngaged)
        XCTAssertEqual(r.seq.djTransitionCount, 1)
        await waitUntil("transition done") { !r.dsp.djTransitioning }
        XCTAssertTrue(r.dsp.isPlaying)
        XCTAssertTrue(r.dsp.djArmed, "re-armed for d2 → d3")
        XCTAssertEqual(r.seq.index, 1, "exactly one advance")
        XCTAssertLessThan(r.dsp.currentTime, 3, "d2 from (near) its top")
    }

    /// The next row is NOT local: the transition declines and the song ends with the normal
    /// advance (no DJ transition counted).
    func testNonLocalNextIsANormalAdvance() async throws {
        let r = try rig(["n1", "n2"])
        r.rips.setManifest([:])
        try await startDJ(r, ["n1", "zz"])
        XCTAssertNotEqual(r.seq.djIndicator, .nextReady)
        r.dsp.seek(toSongSeconds: 6.5)
        await waitUntil("n1 ended") { r.seq.index != 0 || !r.seq.isRunning }
        XCTAssertEqual(r.seq.djTransitionCount, 0)
        XCTAssertFalse(r.dsp.tailDeckActiveForTesting)
    }

    /// Transitions OFF in Settings: every advance is a normal one.
    func testTransitionsOffIsANormalAdvance() async throws {
        let r = try rig(["t1", "t2"])
        var cfg = DJModeSettings.allOn
        cfg.transitions = false
        r.seq.djModeSettings = { cfg }
        try await startDJ(r, ["t1", "t2"])
        r.dsp.seek(toSongSeconds: 6.5)
        await waitUntil("t1 ended") { r.seq.index == 1 }
        XCTAssertEqual(r.seq.djTransitionCount, 0)
    }

    // MARK: - ⏭ with DJ Mode on = the Mix tab's Skip (np-dj-mode §3 transport)

    private func skipTimings(skipFade: Double = 1, glide: Double = 0.3) -> () -> DJMode.Timings {
        { DJMode.Timings(lead: 3, fade: 0.6, glide: glide, skipFade: skipFade) }
    }

    /// ⏭ mid-song MIXES into the next row: a transition starts at once with NO pre-roll and the
    /// Skip-fade crossfade; the advance is the listener's skip (reported away once, tagged .user).
    func testSkipMixesOverTheSkipFade() async throws {
        let r = try rig(["k1", "k2", "k3"])
        r.seq.djTimings = skipTimings(skipFade: 1)
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        try await startDJ(r, ["k1", "k2", "k3"])
        r.seq.skipNext()
        XCTAssertTrue(r.dsp.djTransitioning, "the skip starts a mix, not a cut")
        XCTAssertEqual(r.dsp.djPlanForTesting?.preRollSeconds, 0)
        XCTAssertEqual(r.dsp.djPlanForTesting?.fadeSeconds, 1)
        r.seq.skipNext()                                    // a second press inside the 60 ms handover
        XCTAssertEqual(r.dsp.djPlanForTesting?.fadeSeconds, 1, "the same skip — not re-planned")
        XCTAssertEqual(away, ["k1"], "the listen ends at the press — reported once")
        await waitUntil("advanced at the fade start") { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.tailDeckActiveForTesting, "k1 still fades out on the tail")
        XCTAssertEqual(r.seq.lastTransitionCause, .user, "a skip, not a natural end")
        await waitUntil("k2 on the main chain") { r.seq.djTransitionCount == 1 && r.dsp.loadedSongId == "k2" }
        await waitUntil("transition done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.index, 1, "exactly one advance")
        XCTAssertEqual(away, ["k1"])
    }

    /// The fast skip (a double-tapped ⏭, the lock-screen / CarPlay ⏭) is the 5 s sweep.
    func testFastSkipIsTheFiveSecondSweep() async throws {
        let r = try rig(["f1", "f2"], seconds: 10)
        r.seq.djTimings = skipTimings(skipFade: 1)
        try await startDJ(r, ["f1", "f2"])
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djTransitioning)
        XCTAssertEqual(r.dsp.djPlanForTesting?.fadeSeconds, DJMode.fastSkipFadeSeconds)
        XCTAssertEqual(r.dsp.djPlanForTesting?.preRollSeconds, 0)
        await waitUntil("advanced") { r.seq.index == 1 }
    }

    /// A Skip fade longer than the outgoing has left is cut to its runway (never a sweep against silence).
    func testSkipFadeNeverOutrunsTheOutgoing() async throws {
        let r = try rig(["w1", "w2"])
        r.seq.djTimings = skipTimings(skipFade: 15)
        try await startDJ(r, ["w1", "w2"])
        r.dsp.seek(toSongSeconds: 4)
        r.seq.skipNext()
        XCTAssertTrue(r.dsp.djTransitioning)
        let fade = try XCTUnwrap(r.dsp.djPlanForTesting?.fadeSeconds)
        XCTAssertLessThan(fade, 4, "the fade fits the ~4 s the outgoing has left")
        XCTAssertGreaterThanOrEqual(fade, 1)
        await waitUntil("advanced") { r.seq.index == 1 }
    }

    /// The next row isn't local: ⏭ is today's immediate advance.
    func testSkipWithANonLocalNextIsImmediate() async throws {
        let r = try rig(["x1"])
        r.rips.setManifest([:])
        try await startDJ(r, ["x1", "zz"])
        r.seq.skipNext()
        XCTAssertEqual(r.seq.index, 1, "advanced at once")
        XCTAssertFalse(r.dsp.djTransitioning)
        XCTAssertEqual(r.seq.djTransitionCount, 0)
    }

    /// DJ Mode off: ⏭ is unchanged — the immediate advance, no transition.
    func testSkipWithDJOffIsUnchanged() async throws {
        let r = try rig(["o1", "o2"])
        r.seq.play([item("o1"), item("o2")])
        await waitUntil("o1 playing") { r.rips.nowPlaying?.songId == "o1" }
        r.seq.skipNext()
        XCTAssertEqual(r.seq.index, 1)
        XCTAssertFalse(r.dsp.djTransitioning)
        await waitUntil("o2 playing") { r.rips.nowPlaying?.songId == "o2" }
        XCTAssertEqual(r.seq.djTransitionCount, 0)
    }

    /// Repeat-one never mixes at a song's END, but an explicit ⏭ overrides it (next means next).
    func testSkipOverridesRepeatOne() async throws {
        let r = try rig(["r1", "r2"])
        r.seq.djTimings = skipTimings(skipFade: 0.6)
        try await startDJ(r, ["r1", "r2"])
        r.seq.setRepeatMode(.one)
        r.seq.skipNext()
        XCTAssertTrue(r.dsp.djTransitioning, "the skip mixes despite repeat-one")
        await waitUntil("advanced past the repeating song") { r.seq.index == 1 }
        XCTAssertEqual(r.seq.lastTransitionCause, .user)
    }

    /// A ⏭ during the crossfade is ignored (the Mix tab's rule — a second jump would yank the fader).
    func testSkipDuringTheFadeIsIgnored() async throws {
        let r = try rig(["g1", "g2", "g3"])
        r.seq.djTimings = skipTimings(skipFade: 2)
        try await startDJ(r, ["g1", "g2", "g3"])
        r.seq.skipNext()
        await waitUntil("fade") { r.dsp.djPhase == .fade && r.seq.index == 1 }
        r.seq.skipNext()
        XCTAssertEqual(r.seq.index, 1, "ignored mid-fade")
        XCTAssertEqual(r.dsp.djPhase, .fade, "the crossfade carries on")
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.index, 1)
    }

    /// A ⏭ during the end-of-song PRE-ROLL starts the fade now, over the Skip fade, as a skip.
    func testSkipDuringThePreRollStartsTheFadeNow() async throws {
        let r = try rig(["p1", "p2"], seconds: 10)
        r.seq.djTimings = { DJMode.Timings(lead: 6, fade: 0.6, glide: 4, skipFade: 0.8) }
        try await startDJ(r, ["p1", "p2"])
        r.dsp.seek(toSongSeconds: 4.2)                      // 5.8 s left → inside the 6 s lead
        await waitUntil("pre-roll") { r.dsp.djPhase == .preRoll }
        XCTAssertGreaterThan(r.dsp.djPlanForTesting?.preRollSeconds ?? 0, 1, "a long pre-roll to cut short")
        r.seq.skipNext()
        await waitUntil("the fade started at the skip", timeout: 1) { r.dsp.djPhase == .fade && r.seq.index == 1 }
        XCTAssertEqual(r.dsp.djPlanForTesting?.fadeSeconds, 0.8)
        XCTAssertEqual(r.seq.lastTransitionCause, .user)
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.index, 1, "exactly one advance")
    }

    // MARK: ⏭ review fixes (2026-11-09)

    /// Pre-roll toward q2, then the listener moves q3 up next: the ⏭ is keyed on the RUN's
    /// incoming, the fade start refuses (the queue moved), and the skip still lands — never swallowed.
    func testPreRollSkipAfterTheQueueChangedStillSkips() async throws {
        let r = try rig(["q1", "q2", "q3"], seconds: 10)
        r.seq.djTimings = { DJMode.Timings(lead: 6, fade: 0.6, glide: 4, skipFade: 0.8) }
        try await startDJ(r, ["q1", "q2", "q3"])
        r.dsp.seek(toSongSeconds: 4.2)
        await waitUntil("pre-roll") { r.dsp.djPhase == .preRoll }
        let target = try XCTUnwrap(r.dsp.djIncomingSongId)
        let other = try XCTUnwrap(r.seq.queue.dropFirst().first { $0.id != target })
        r.seq.moveUpcomingNext(uid: other.uid)
        r.seq.skipNext()
        await waitUntil("skipped off q1") { r.seq.index == 1 }
        XCTAssertEqual(r.seq.queue[1].id, other.id, "the row the listener put next")
        await waitUntil("settled") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.index, 1, "exactly one advance")
    }

    /// A load / disengage that ends a run (never `djFinish`) still clears the pending skip: a
    /// later ⏭ mixes again instead of being ignored as "a skip mix is starting".
    func testPendingSkipDoesNotOutliveItsRun() async throws {
        let r = try rig(["e1", "e2", "e3"])
        r.seq.djTimings = skipTimings(skipFade: 1)
        try await startDJ(r, ["e1", "e2", "e3"])
        r.seq.skipNext()                                    // a skip mix starts (pending)…
        XCTAssertTrue(r.dsp.djTransitioning)
        r.seq.skipPrevious()                                // …superseded by a restart of e1
        await waitUntil("e1 again, re-armed") {
            r.seq.index == 0 && !r.dsp.djTransitioning && r.seq.mixEngaged && r.dsp.djArmed
        }
        if !r.dsp.isPlaying { r.dsp.resume() }
        r.seq.skipNext()
        XCTAssertTrue(r.dsp.djTransitioning, "the new ⏭ mixes — not ignored by a stale pending skip")
        await waitUntil("advanced") { r.seq.index == 1 }
        XCTAssertEqual(r.seq.lastTransitionCause, .user)
    }

    /// The DSP tells the host about EVERY run end — a disengage mid-transition included.
    func testEndingARunByDisengageReportsTheEnd() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        var ended: [String] = []
        d.onDJTransitionEnded = { _, how in ended.append(how) }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 3)))
        _ = d.disengage()
        XCTAssertEqual(ended, ["end disengage"])
    }

    /// ⏭ while PAUSED in a pre-roll: the mix is dropped and the immediate advance skips NOW.
    func testSkipWhilePausedInThePreRollSkipsNow() async throws {
        let r = try rig(["z1", "z2"], seconds: 10)
        r.seq.djTimings = { DJMode.Timings(lead: 6, fade: 0.6, glide: 4, skipFade: 0.8) }
        try await startDJ(r, ["z1", "z2"])
        r.dsp.seek(toSongSeconds: 4.2)
        await waitUntil("pre-roll") { r.dsp.djPhase == .preRoll }
        r.dsp.pause()
        r.seq.skipNext()
        XCTAssertEqual(r.seq.index, 1, "skipped at once, not on the next ▶")
        XCTAssertEqual(r.dsp.djPhase, .idle, "the mix was dropped")
    }

    /// The pre-roll skip's fade fits the runway at the outgoing's GLIDE tempo (pinned at the fade
    /// start), so a big tempo meet never runs the tail out mid-fade.
    func testPreRollSkipFadeFitsTheRunwayAtTheGlideTempo() async throws {
        let r = try rig(["m1", "m2"], seconds: 10)
        r.seq.djTimings = { DJMode.Timings(lead: 6, fade: 0.6, glide: 4, skipFade: 15) }
        r.seq.djSongFacts = { $0 == "m1" ? DJMode.SongFacts(bpm: 100) : DJMode.SongFacts(bpm: 125) }
        try await startDJ(r, ["m1", "m2"])
        r.dsp.seek(toSongSeconds: 4.2)
        await waitUntil("pre-roll") { r.dsp.djPhase == .preRoll }
        let outRate = try XCTUnwrap(r.dsp.djOutRate)
        try XCTSkipUnless(outRate > 1.05, "no tempo meet planned (\(outRate))")
        let left = r.dsp.djSecondsLeft
        r.seq.skipNext()
        let fade = try XCTUnwrap(r.dsp.djPlanForTesting?.fadeSeconds)
        XCTAssertLessThanOrEqual(fade, left / outRate - 0.4, "the fade ends before the sped-up outgoing does")
        await waitUntil("advanced") { r.seq.index == 1 }
    }

    /// The snapshot carries DJ Mode (+ the selector state) and a restore is HELD: Mix Mode on with
    /// it, nothing armed until ▶.
    func testSnapshotRoundTripRestoresHeld() async throws {
        let r = try rig(["s1", "s2"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-session-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let store = PlaybackSessionStore(fileURL: url)
        r.seq.sessionStore = store
        r.seq.play([item("s1"), item("s2")])
        await waitUntil("s1 playing") { r.rips.nowPlaying?.songId == "s1" }
        r.seq.setDJMode(true)
        r.seq.flushSessionSnapshotNow(); store.flush()
        let snap = try XCTUnwrap(store.load())
        XCTAssertEqual(snap.djMode?.enabled, true)
        XCTAssertNotNil(snap.djMode?.planner)

        let r2 = try rig(["s1", "s2"])
        var noMix = snap
        noMix.npMixMode = nil
        r2.seq.restore(from: noMix)
        XCTAssertTrue(r2.seq.isHeldForResume)
        XCTAssertTrue(r2.seq.djMode.enabled)
        XCTAssertEqual(r2.seq.djMode.planner, snap.djMode?.planner)
        XCTAssertTrue(r2.seq.mixMode.enabled, "DJ implies Mix Mode on restore too")
        XCTAssertFalse(r2.dsp.djArmed, "held: nothing armed before ▶")
        XCTAssertFalse(r2.seq.mixEngaged)
    }

    /// A live Mix-tab session SUSPENDS DJ Mode: the engagement (and its arm) goes; the chip says so.
    func testMixTabSuspendsDJMode() async throws {
        let r = try rig(["m1", "m2"])
        let live = DJMixLiveFlag()
        r.seq.mixSessionActive = { live.on }
        try await startDJ(r, ["m1", "m2"])
        live.on = true
        await waitUntil("suspended") { r.seq.djIndicator == .suspended && !r.seq.mixEngaged }
        XCTAssertFalse(r.dsp.djArmed, "the engagement's arm went with it")
        XCTAssertTrue(r.seq.djMode.enabled, "DJ Mode itself stays ON")
        XCTAssertFalse(r.seq.djActive)
        live.on = false
        await waitUntil("resumes") { r.seq.djIndicator != .suspended }
    }

    /// The selector re-orders the upcoming rows into the tempo band, but a buffered (local) NEXT
    /// row and a listener-placed row hold their places; a pinned run row too.
    func testReplanRespectsFixedRowsAndTheBufferedNext() async throws {
        let r = try rig(["c", "n"])
        let bpm: [String: Double] = ["c": 100, "n": 100, "u1": 141, "u2": 101, "u3": 142, "u4": 102,
                                     "u5": 143, "u6": 103, "x": 150]
        r.seq.djSongFacts = { id in bpm[id].map { DJMode.SongFacts(bpm: $0) } }
        let ids = ["c", "n", "u1", "u2", "u3", "u4", "u5", "u6"]
        r.seq.play(ids.map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        let u3 = try XCTUnwrap(r.seq.queue.first { $0.id == "u3" }?.uid)
        r.seq.insertInQueue([item("x")], before: u3)          // a MID-queue insert: planner material
        let xIndex = try XCTUnwrap(r.seq.queue.firstIndex { $0.id == "x" })
        r.seq.setDJMode(true)
        XCTAssertEqual(r.seq.queue[1].id, "n", "the buffered next holds")
        XCTAssertGreaterThan(try XCTUnwrap(r.seq.queue.firstIndex { $0.id == "x" }), xIndex,
                             "the 150-BPM mid-queue insert is re-ordered like any row (Levi 2026-11-09)")
        XCTAssertGreaterThanOrEqual(r.seq.djReplanCount, 1)
        // The free rows were re-ordered toward the current 100-BPM band.
        XCTAssertEqual(r.seq.queue[2].id, "u2", "the closest in-band song comes next")
        XCTAssertEqual(Set(r.seq.queue.map(\.id)), Set(ids + ["x"]), "a re-order, nothing lost")
        // A queue edit re-plans (debounced) without moving the fixed rows.
        let tailUid = try XCTUnwrap(r.seq.queue.last?.uid)
        r.seq.moveUpcomingNext(uid: tailUid)                  // listener-placed: holds at index 1
        XCTAssertTrue(r.seq.djReplanPending, "an edit schedules a (debounced) re-plan")
        await waitUntil("re-planned after the edit") { !r.seq.djReplanPending }
        XCTAssertEqual(r.seq.queue[1].uid, tailUid, "the moved row holds")
        XCTAssertFalse(r.seq.djReplanPending, "our own re-order never schedules another re-plan")
    }

    /// VOLUME LEVELING: the current local file is measured once; its gain lands on the DSP trim
    /// (ramped, never a step).
    func testLevelingMeasuresAndAppliesTheGain() async throws {
        let r = try rig(["l1", "l2"])
        try await startDJ(r, ["l1", "l2"])
        let cache = try XCTUnwrap(r.seq.loudnessCache)
        let url = try XCTUnwrap(r.rips.nowPlaying?.url)
        let key = try XCTUnwrap(LoudnessCache.key(songId: "l1", url: url))
        await waitUntil("analysis landed", timeout: 15) { cache.contains(key) }
        let gain = try XCTUnwrap(cache.gainDb(for: key), "a steady sine is measurable")
        XCTAssertNotEqual(gain, 0, accuracy: 0.05, "the fixture isn't already at −14 LUFS")
        await waitUntil("the gain heads onto the trim") { abs(r.dsp.levelTargetDb - gain) < 0.01 }
        await waitUntil("ramp landed") { !r.dsp.levelRampInFlight }
        XCTAssertEqual(Double(r.dsp.levelTrimGainDb), r.dsp.levelTargetDb, accuracy: 0.01)
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.status, .measured, "the readout shows a MEASURED trim")
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.trimDb, gain, accuracy: 0.05)
        XCTAssertEqual(r.dsp.volume, 1, "the listener's Gain is separate")
        // Leveling OFF ⇒ 0 dB on the next start.
        var cfg = DJModeSettings.allOn
        cfg.volumeLeveling = false
        r.seq.djModeSettings = { cfg }
        r.seq.skipNext()                                      // DJ on: the skip MIXES into l2
        await waitUntil("l2 engaged") { r.dsp.loadedSongId == "l2" && r.seq.mixEngaged }
        // The incoming's level lands over the fade start's short ramp (never a step).
        await waitUntil("l2 at 0 dB") { r.dsp.levelTrimGainDb == 0 && !r.dsp.levelRampInFlight }
        await waitUntil("the readout says off — not 0 dB") { r.dsp.djDisplay.leveling.current.status == .off }
        r.seq.setDJMode(false)
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.status, .inactive, "DJ off ⇒ no readout")
    }

    /// A burn in a picked folder can be read only while its folder is held open. Leveling opens it
    /// (and closes it again), and a song it leveled stays leveled once the folder is shut.
    func testLevelingReadsABurnInAClosedFolder() async throws {
        let r = try rig(["u1", "u2"])
        var held = 0, opened = 0
        r.seq.readLoudnessKey = { id, url, start, length in
            held > 0 ? LoudnessCache.key(songId: id, url: url, startMs: start, lengthMs: length) : nil
        }
        r.seq.holdBurnFolder = { _, _ in held += 1; opened += 1; return { held -= 1 } }
        try await startDJ(r, ["u1", "u2"])
        await waitUntil("leveled through the opened folder", timeout: 15) {
            abs(r.dsp.levelTargetDb) > 0.05 && !r.dsp.levelRampInFlight && r.dsp.djDisplay.leveling.current.status == .measured
        }
        XCTAssertGreaterThan(opened, 0)
        await waitUntil("every hold is given back") { held == 0 }
        let gain = r.dsp.levelTargetDb
        r.seq.holdBurnFolder = { _, _ in nil }                // the folder can't be opened any more
        r.dsp.setLevel(db: 0, ramp: false)                    // so only a remembered reading can restore it
        r.seq.relevelForTesting()
        XCTAssertEqual(r.dsp.levelTargetDb, gain, accuracy: 0.01, "the remembered reading levels it again")
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.status, .measured)
    }

    /// Nothing can be read and nothing is remembered: the gain already on the song is left alone
    /// (it used to jump to 0 dB, up to 12 dB louder).
    func testAnUnreadableSongKeepsItsGain() async throws {
        let r = try rig(["n1", "n2"])
        r.seq.readLoudnessKey = { _, _, _, _ in nil }
        r.seq.holdBurnFolder = { _, _ in nil }
        try await startDJ(r, ["n1", "n2"])
        XCTAssertEqual(r.dsp.levelTargetDb, 0)
        XCTAssertEqual(r.dsp.djDisplay.leveling.current.status, .unavailable)
        r.dsp.setLevel(db: -6.5, ramp: false)
        r.seq.relevelForTesting()
        XCTAssertEqual(r.dsp.levelTargetDb, -6.5, accuracy: 0.01)
        XCTAssertFalse(r.dsp.levelRampInFlight)
    }
}

/// A mutable flag the `mixSessionActive` seam reads (observable, like `MixEngine.isRunning`).
@MainActor
@Observable
private final class DJMixLiveFlag { var on = false }

// MARK: - Review fixes (np-dj-mode §9: Remote suspension, album runs, natural ends, the
// selector's guards, the hand-back, the analyser)

extension DJModeTests {

    // MARK: DSP

    /// A PAUSE inside the 60 ms handover of a no-pre-roll transition lands the handover but never
    /// starts the fade (that would advance the set inside a pause and, with the stale handover
    /// task, stop the incoming): the fade — and the advance — wait for ▶, then run normally.
    func testPauseInsideTheHandoverDefersTheFade() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        var advanced: [String] = []
        d.onDJFadeStart = { advanced.append($0); return true }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 0, fade: 0.6, postRoll: 0)))
        d.pause()
        XCTAssertFalse(d.isPlaying)
        XCTAssertEqual(d.djPhase, .preRoll, "the fade waits for ▶")
        XCTAssertTrue(advanced.isEmpty, "no advance inside a pause")
        XCTAssertFalse(d.mainNodePlayingForTesting(), "the handover landed: the main voice stopped")
        XCTAssertFalse(d.tailPlayingForTesting, "the tail paused")
        d.resume()
        await waitUntil("the fade starts once the clock runs") { advanced == ["B"] && d.djPhase != .preRoll }
        XCTAssertEqual(d.loadedSongId, "B")
        await waitUntil("the transition completes with the incoming SOUNDING") {
            d.djPhase == .idle && d.mainNodePlayingForTesting() && d.isPlaying
        }
        XCTAssertFalse(d.tailDeckActiveForTesting)
        XCTAssertEqual(d.mainFadeGainForTesting, 1)
    }

    /// The tail ran out in the pre-roll and the host then refused the advance: that is the
    /// song's END (reported — the host advances), never a session parked silent at the end.
    func testTailThatRanOutReportsTheEnd() async throws {
        let (d, _, b) = try playingDSP(aSeconds: 8, at: 6.6)
        await waitUntil("A rendering near its end") { d.isPlaying && d.mainNodePlayingForTesting() && d.currentTime > 6.62 }
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.onDJFadeStart = { _ in false }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6, outRate: 1, inRate: 1, texture: false)))
        // (The tail's completion is "data consumed", so the refusal can land a little before the
        // last frame: then the hand-back carries the remainder and ITS end is reported.)
        await waitUntil("the end is reported, the tail gone", timeout: 6) { ended >= 1 && !d.tailDeckActiveForTesting }
        XCTAssertEqual(ended, 1, "exactly one end")
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.isPlaying, "stopped AT the end — the host advances (never parked silent)")
    }

    /// The main voice's end can arrive while the outgoing is still moving to the tail: it is not
    /// the song's end — no report, no stopped deck left in the pre-roll.
    /// BREAK: drop the `handoverDone == false` hold in `handleReachedEnd`.
    func testTheMainEndInsideTheHandoverDoesNotEndTheSong() async throws {
        let (d, _, b) = try playingDSP(aSeconds: 8, at: 6.6)
        await waitUntil("A rendering near its end") { d.isPlaying && d.mainNodePlayingForTesting() && d.currentTime > 6.62 }
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.onDJFadeStart = { _ in false }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6, outRate: 1, inRate: 1, texture: false)))
        d.mainEndArrivesForTesting()                       // before the handover, by construction
        XCTAssertEqual(ended, 0, "held")
        XCTAssertTrue(d.isPlaying)
        XCTAssertEqual(d.djPhase, .preRoll)
        await waitUntil("the tail's end resolves it", timeout: 4) { ended >= 1 && !d.tailDeckActiveForTesting }
        XCTAssertEqual(ended, 1, "exactly one end")
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.isPlaying)
    }

    /// The tail's end arriving before the handover lands is remembered: the fade starts at the
    /// landing, not at the end of a pre-roll longer than the tail.
    /// BREAK: `tailReachedEnd` without `run.tailEnded = true`.
    func testATailEndBeforeTheHandoverStartsTheFadeAtTheLanding() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        var advanced: [String] = []
        d.onDJFadeStart = { advanced.append($0); return true }
        d.dropTailCompletionForTesting = true
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6, outRate: 1, inRate: 1, texture: false)))
        d.tailEndArrivesForTesting()                       // before the handover, by construction
        XCTAssertEqual(d.djPhase, .preRoll)
        await waitUntil("faded at the landing", timeout: 2) { advanced == ["B"] }
    }

    /// A tail that never reports its end (lost completion, or it never sounded) still resolves
    /// once it is past its own length — well inside a longer pre-roll.
    /// BREAK: drop the `tailPlayed` check in `djTick`.
    func testATailThatNeverReportsItsEndStillResolves() async throws {
        let (d, _, b) = try playingDSP(aSeconds: 8, at: 6.6)
        await waitUntil("A rendering near its end") { d.isPlaying && d.mainNodePlayingForTesting() && d.currentTime > 6.62 }
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.onDJFadeStart = { _ in false }
        d.dropTailCompletionForTesting = true
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6, outRate: 1, inRate: 1, texture: false)))
        await waitUntil("resolved before the pre-roll is over", timeout: 4) { ended >= 1 && !d.tailDeckActiveForTesting }
        XCTAssertEqual(ended, 1, "exactly one end")
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.isPlaying)
    }

    /// A cut after the main voice's end was held still leaves the song ending once: the held end
    /// is not lost with the transition.
    /// BREAK: drop the `mainEnded` landing at the top of `djCut`.
    func testACutAfterAHeldMainEndStillEndsTheSong() async throws {
        let (d, _, b) = try playingDSP()                       // 4 s left: a first engine start can take over 1 s
        await rendering(d)
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6, outRate: 1, inRate: 1, texture: false)))
        d.mainEndArrivesForTesting()
        d.cutDJForTesting()
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertTrue(d.djReturningForTesting, "cut from the tail: the main voice whose end was spent is replaced")
        await waitUntil("the song ends", timeout: 7) { ended >= 1 }
        XCTAssertEqual(ended, 1, "exactly one end")
        XCTAssertFalse(d.isPlaying)
    }

    /// A stem action in the pre-roll hands the outgoing back (no gap) — after the advance the
    /// stems are the INCOMING's: a mute there doesn't cut the fade.
    func testStemMuteAfterTheAdvanceDoesNotCutTheFade() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        d.onDJFadeStart = { _ in true }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 0.2, fade: 1.5)))
        await waitUntil("fade") { d.djPhase == .fade }
        d.toggleStemMute("vocals")
        XCTAssertEqual(d.djPhase, .fade, "the crossfade carries on")
        XCTAssertTrue(d.tailDeckActiveForTesting, "the outgoing still fades on the tail")
        await waitUntil("done") { d.djPhase == .idle }
    }

    /// An engine configuration change while PAUSED mid-transition cuts it: ▶ then restarts the
    /// current song on the main chain from its playhead (never `play()` on flushed decks).
    func testEngineStopWhilePausedMidTransitionCuts() async throws {
        let (d, _, b) = try playingDSP()
        await rendering(d)
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 3)))
        await waitUntil("handover landed") { !d.mainNodePlayingForTesting() && d.tailPlayingForTesting }
        d.pause()
        let at = d.currentTime
        d.simulateEngineStopForTesting()
        XCTAssertEqual(d.djPhase, .idle)
        XCTAssertFalse(d.tailDeckActiveForTesting)
        d.resume()
        await waitUntil("A plays on the main chain from its playhead") {
            d.mainNodePlayingForTesting() && d.isPlaying && d.currentTime > at
        }
        XCTAssertEqual(d.loadedSongId, "A")
        XCTAssertLessThan(d.currentTime, at + 1.5, "resumed where it paused")
    }

    // MARK: Leveling / analysis

    /// One analysis per key: a second caller AWAITS the first (it never gets an instant "nothing
    /// yet" to spin on); a failure is remembered (no retry loop); a segment of a shared file is
    /// measured on its own.
    func testLoudnessAnalysisIsSingleFlightRemembersFailuresAndMeasuresSegments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-loud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let cache = LoudnessCache(fileURL: dir.appendingPathComponent("loudness.json"))
        // A "side": 3 s loud, 3 s 12 dB quieter.
        let side = dir.appendingPathComponent("side.wav")
        let sr = 44_100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        do {
            let f = try AVAudioFile(forWriting: side, settings: fmt.settings)
            let n = Int(sr * 6)
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
            buf.frameLength = AVAudioFrameCount(n)
            for c in 0..<2 {
                for i in 0..<n {
                    let amp: Float = i < n / 2 ? 0.5 : 0.5 * Float(pow(10, -12.0 / 20))
                    buf.floatChannelData![c][i] = amp * Float(sin(2 * .pi * 997 * Double(i) / sr))
                }
            }
            try f.write(from: buf)
        }
        let k1 = try XCTUnwrap(LoudnessCache.key(songId: "s1", url: side, startMs: 0, lengthMs: 3000))
        let k2 = try XCTUnwrap(LoudnessCache.key(songId: "s2", url: side, startMs: 3000, lengthMs: 3000))
        XCTAssertNotEqual(k1, k2, "each song on the side keys its own slice")
        async let a = cache.analyze(k1, url: side)
        async let b = cache.analyze(k1, url: side)
        let (ra, rb) = await (a, b)
        let outcomes = [ra, rb]
        XCTAssertEqual(outcomes.filter { if case .measured = $0 { return true } else { return false } }.count, 1,
                       "exactly one caller ran the analysis")
        XCTAssertEqual(outcomes.filter { if case .cached = $0 { return true } else { return false } }.count, 1,
                       "the other awaited it")
        _ = await cache.analyze(k2, url: side)
        let loud = try XCTUnwrap(cache.lufs(for: k1)), quiet = try XCTUnwrap(cache.lufs(for: k2))
        XCTAssertEqual(loud - quiet, 12, accuracy: 0.3, "the segments measure their own loudness, not the side's")

        let junk = dir.appendingPathComponent("junk.wav")
        try Data(repeating: 7, count: 4096).write(to: junk)
        let kj = try XCTUnwrap(LoudnessCache.key(songId: "j", url: junk))
        let first = await cache.analyze(kj, url: junk)
        XCTAssertEqual(first, .failed)
        XCTAssertTrue(cache.hasFailed(kj))
        XCTAssertTrue(cache.isSettledOrRunning(kj), "a failed key is never kicked again this launch")
        let again = await cache.analyze(kj, url: junk)
        XCTAssertEqual(again, .failed)
    }

    /// The mono-sum fast path reads identical channels exactly as the full BS.1770 sum.
    func testMonoSumMatchesTheFullSumOnCorrelatedChannels() throws {
        let url = try wav(3)
        let mono = try XCTUnwrap(LoudnessAnalyzer.analyzeSync(url: url, monoSum: true))
        let full = try XCTUnwrap(LoudnessAnalyzer.analyzeSync(url: url, monoSum: false))
        XCTAssertEqual(mono, full, accuracy: 0.05)
    }

    // MARK: Sequencer

    /// REMOTE: an attached SharePlay / Backseat session SUSPENDS DJ Mode — the chip says so, the
    /// arm goes, nothing re-plans, and the song's end is a NORMAL advance tagged as a natural
    /// end (the DSP end path used to tag it `.autoSkip`). The session ending resumes it.
    func testRemoteSessionSuspendsDJModeAndResumesAfter() async throws {
        let r = try rig(["r1", "r2", "r3"])
        let remote = DJMixLiveFlag()
        r.seq.remoteSessionActive = { remote.on }
        try await startDJ(r, ["r1", "r2", "r3"])
        XCTAssertTrue(r.dsp.djArmed)
        remote.on = true
        await waitUntil("suspended for the session") { r.seq.djIndicator == .suspendedRemote && !r.dsp.djArmed }
        XCTAssertEqual(r.seq.djIndicator.chipText, "DJ — paused · SharePlay session")
        XCTAssertFalse(r.seq.djActive)
        XCTAssertTrue(r.seq.djMode.enabled, "DJ Mode itself stays ON")
        r.seq.appendToQueue([item("r1")])
        XCTAssertFalse(r.seq.djReplanPending, "no re-ordering while a session is attached")
        let plans = r.seq.djReplanCount
        r.dsp.seek(toSongSeconds: 6.5)
        await waitUntil("r1 ended → a normal advance") { r.seq.index == 1 }
        XCTAssertEqual(r.seq.djTransitionCount, 0, "no DJ transition")
        XCTAssertFalse(r.dsp.tailDeckActiveForTesting)
        XCTAssertEqual(r.seq.lastTransitionCause, .naturalEnd, "a song that played in full is a natural end")
        XCTAssertEqual(r.seq.djReplanCount, plans, "no DJ re-order on the advance")
        remote.on = false
        await waitUntil("resumes when the session ends") {
            r.seq.djIndicator != .suspendedRemote && r.seq.djActive && r.dsp.djArmed
        }
    }

    /// The chip never promises a mix that won't happen: repeat-one, Transitions off and the
    /// last song under repeat-all each say why.
    func testIndicatorSaysWhyTheEndWontMix() async throws {
        let r = try rig(["i1", "i2"])
        try await startDJ(r, ["i1", "i2"])
        XCTAssertEqual(r.seq.djIndicator, .nextReady)
        r.seq.setRepeatMode(.one)
        XCTAssertEqual(r.seq.djIndicator, .noMix("repeating this song"))
        r.seq.setRepeatMode(.off)
        var cfg = DJModeSettings.allOn
        cfg.transitions = false
        r.seq.djModeSettings = { cfg }
        XCTAssertEqual(r.seq.djIndicator, .noMix("transitions off"))
        XCTAssertEqual(DJMode.Indicator.noMix("set repeats").chipText, "DJ — set repeats")
    }

    // MARK: Vinyl album runs

    /// A rig whose `side` rows are songs of ONE shared album file (`sideSeconds` long, the songs
    /// `songSeconds` apart), plus ordinary per-song rows.
    private func albumRig(side: [String], songSeconds: Double, singles: [String]) throws -> Rig {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        var manifest: [String: RipsStore.ManifestEntry] = [:]
        for (k, id) in side.enumerated() {
            manifest[id] = RipsStore.ManifestEntry(key: "rips/side-x.mp3", source: "vinyl", startMs: Int(Double(k) * songSeconds * 1000))
        }
        for id in singles { manifest[id] = RipsStore.ManifestEntry(key: "rips/\(id).mp3", source: "digital") }
        rips.setManifest(manifest)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-album-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let sideName = "burn-side.wav"
        try MixBurnFixture.writeSineWAV(to: dir.appendingPathComponent(sideName), seconds: songSeconds * Double(side.count))
        var items: [BurnStore.BurnItem] = []
        for (k, id) in side.enumerated() {
            items.append(BurnStore.BurnItem(
                songId: id, title: id, artist: "A", audioFileName: sideName, sidecarFileName: "", source: "vinyl",
                bpm: 150, musicalKey: nil, camelot: "8A", durationMs: Int(songSeconds * 1000),
                startMs: Int(Double(k) * songSeconds * 1000), bytes: 0, rippedAt: nil, downloadedAt: 0,
                state: .ready, error: nil, wasAppStorage: true))
        }
        for id in singles {
            let name = "burn-\(id).wav"
            try MixBurnFixture.writeSineWAV(to: dir.appendingPathComponent(name), seconds: 8)
            items.append(BurnStore.BurnItem(
                songId: id, title: id, artist: "A", audioFileName: name, sidecarFileName: "", source: "digital",
                bpm: 100, musicalKey: nil, camelot: "8A", durationMs: 8000, startMs: nil, bytes: 0, rippedAt: nil,
                downloadedAt: 0, state: .ready, error: nil, wasAppStorage: true))
        }
        let indexURL = dir.appendingPathComponent("index.json")
        try JSONEncoder().encode(BurnStore.Document(items: items)).write(to: indexURL)
        let burns = BurnStore(rips: rips, fileURL: indexURL)
        burns.appBurnsDirOverride = dir
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let dsp = NowPlayingDSP(burns: burns)
        seq.dsp = dsp
        seq.djTimings = { DJMode.Timings(lead: 3, fade: 0.6, glide: 0.3) }
        let cacheURL = dir.appendingPathComponent("loud.json")
        seq.loudnessCache = LoudnessCache(fileURL: cacheURL)
        addTeardownBlock { @MainActor in seq.stop(); dsp.disengage() }
        return Rig(rips: rips, burns: burns, player: player, seq: seq, dsp: dsp)
    }

    /// AN ALBUM PLAYS END TO END with DJ Mode on: a row whose next row is the record's next song
    /// is NOT taken into the DSP (the AVPlayer keeps the one side file and GLIDES — same player
    /// item, no reload), the chip says so, and the record's LAST queued song is engaged so its
    /// end can mix out.
    func testAlbumRunWithDJOnPlaysThroughOnTheGlide() async throws {
        let r = try albumRig(side: ["v1", "v2", "v3"], songSeconds: 3, singles: ["s9"])
        r.seq.play(["v1", "v2", "v3", "s9"].map(item))
        await waitUntil("v1 playing on the side") { r.rips.nowPlaying?.songId == "v1" }
        r.seq.setDJMode(true)
        XCTAssertTrue(r.seq.djMode.enabled)
        XCTAssertFalse(r.seq.mixEngaged, "an album-run row stays on the record (no DSP engage)")
        XCTAssertFalse(r.dsp.djArmed)
        XCTAssertEqual(r.seq.djIndicator, .noMix("album plays through"))
        let item0 = try XCTUnwrap(r.player.currentItemForTesting)
        await waitUntil("glided onto v2", timeout: 10) { r.seq.index == 1 && r.rips.nowPlaying?.songId == "v2" }
        XCTAssertTrue(r.player.currentItemForTesting === item0, "the SAME player item — a glide, not a reload")
        XCTAssertFalse(r.seq.mixEngaged)
        XCTAssertEqual(r.seq.queue.map(\.id), ["v1", "v2", "v3", "s9"], "the run kept its record order")
        await waitUntil("glided onto v3 — the record's last queued song is engaged to mix out", timeout: 10) {
            r.seq.index == 2 && r.rips.nowPlaying?.songId == "v3" && r.seq.mixEngaged
        }
        XCTAssertTrue(r.player.currentItemForTesting === item0 || r.seq.mixEngaged)
        XCTAssertTrue(r.dsp.djArmed, "armed: v3's end can mix into s9")
    }

    /// A record about to start is never mixed into, so it cannot be entered late (pins today's
    /// behaviour). BREAK: remove the `.albumStarts` line from `djEndReason`.
    func testARecordStartsAtItsTopEvenWithJumpsAllowed() async throws {
        let r = try albumRig(side: ["v1", "v2"], songSeconds: 30, singles: ["s9"])
        r.seq.djHeardBefore = { _ in true }
        var map = SongMap(lengthMs: 30_000)
        map.chorusEntryMs = 10_000
        r.seq.djSongMap = { _ in map }
        for _ in 0..<DJJumpPacer.transitionsBetween { r.seq.djNoteTransitionForTesting(jumped: false) }
        r.seq.play(["s9", "v1", "v2"].map(item))
        await waitUntil("s9 playing") { r.rips.nowPlaying?.songId == "s9" }
        r.seq.setDJMode(true)
        await StemAudioProbe.wait(timeout: 8) { r.dsp.isReady }
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        await waitUntil("on the record", timeout: 20) { r.seq.index == 1 && r.rips.nowPlaying?.songId == "v1" }
        XCTAssertEqual(r.seq.djTransitionCount, 0, "a plain advance")
        XCTAssertFalse(r.dsp.djDidJump)
        XCTAssertEqual(r.rips.nowPlaying?.startMs, 0)
    }

    /// The selector treats an album run as a FIXED block: it never re-orders the record's own
    /// rows or slips another song between them, even when every other row moves.
    func testSelectorKeepsAnAlbumRunInRecordOrder() async throws {
        let r = try albumRig(side: ["v1", "v2", "v3"], songSeconds: 3, singles: ["c", "u1", "u2", "u3", "u4"])
        let bpm: [String: Double] = ["c": 100, "u1": 140, "u2": 101, "u3": 141, "u4": 102, "v1": 150, "v2": 90, "v3": 150]
        r.seq.djSongFacts = { id in bpm[id].map { DJMode.SongFacts(bpm: $0) } }
        let ids = ["c", "u1", "v1", "v2", "v3", "u2", "u3", "u4"]
        r.seq.play(ids.map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.setDJMode(true)
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        let order = r.seq.queue.map(\.id)
        XCTAssertEqual(Set(order), Set(ids), "a re-order, nothing lost")
        let v1 = try XCTUnwrap(order.firstIndex(of: "v1"))
        XCTAssertEqual(Array(order[v1...(v1 + 2)]), ["v1", "v2", "v3"], "the album run is one block, in record order")
        XCTAssertEqual(v1, 2, "…and holds its place")
        XCTAssertGreaterThanOrEqual(r.seq.djReplanCount, 1, "the free rows still re-ordered")
    }

    // MARK: Selector

    /// Listener placements ride the durable snapshot: a relaunch restores the marks, so the
    /// selector still leaves a jukebox request / Play Next row where it was put.
    func testListenerPlacementSurvivesRestore() async throws {
        let r = try rig(["p1", "p2", "p3"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-session-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let store = PlaybackSessionStore(fileURL: url)
        r.seq.sessionStore = store
        r.seq.play([item("p1"), item("p2")])
        await waitUntil("p1 playing") { r.rips.nowPlaying?.songId == "p1" }
        r.seq.insertNextInQueue([item("p3")])
        XCTAssertEqual(r.seq.djFixedUids.count, 1)
        r.seq.setDJMode(true)
        r.seq.flushSessionSnapshotNow(); store.flush()
        let snap = try XCTUnwrap(store.load())
        XCTAssertEqual(snap.queue.map { $0.djUserNext ?? false }, [false, true, false])
        XCTAssertEqual(snap.queue.map { $0.djPlaced ?? false }, [false, false, false], "the legacy field is never written")
        let r2 = try rig(["p1", "p2", "p3"])
        r2.seq.restore(from: snap)
        XCTAssertEqual(r2.seq.queue.map(\.djUserNext), [false, true, false], "the pick is back after a relaunch")
        XCTAssertEqual(r2.seq.djFixedUids.count, 1)
    }

    // MARK: Respect the listener's next-up pick (Levi 2026-11-09)

    /// Play Next is SACRED: the pick stays next across every re-plan, nothing goes ahead of it,
    /// even when the planner would rather play anything else first.
    func testNextUpPickNeverMovesAcrossReplans() async throws {
        let r = try rig(["c"])
        let bpm: [String: Double] = ["c": 100, "a": 101, "b": 102, "d": 103, "far": 155]
        r.seq.djSongFacts = { id in bpm[id].map { DJMode.SongFacts(bpm: $0) } }
        r.seq.play(["c", "a", "b", "d"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.insertNextInQueue([item("far")])
        r.seq.setDJMode(true)
        XCTAssertEqual(r.seq.queue[1].id, "far", "held next on DJ on")
        for k in 0..<4 {
            r.seq.appendToQueue([item("x\(k)")])
            r.seq.djReplan(reason: "test \(k)")
            XCTAssertEqual(r.seq.queue[1].id, "far", "held next across re-plan \(k)")
        }
        XCTAssertEqual(r.seq.djFixedUids, [r.seq.queue[1].uid])
        // Another pick takes the slot: the first is planner material from then on.
        let a = try XCTUnwrap(r.seq.queue.first { $0.id == "a" }?.uid)
        r.seq.moveUpcomingNext(uid: a)
        XCTAssertEqual(r.seq.queue[1].id, "a")
        XCTAssertEqual(r.seq.queue.filter(\.djUserNext).map(\.id), ["a"], "one pick at a time")
    }

    /// Adds at the END and moves into the MIDDLE are planner material: DJ Mode re-orders them.
    func testMidAndEndAddsAreReordered() async throws {
        let r = try rig(["c"], seconds: 40)               // > 30 s left: the next slot is replaceable
        let bpm: [String: Double] = ["c": 100, "u1": 141, "u2": 142, "u3": 143, "close": 101, "mid": 102, "end2": 103]
        r.seq.djSongFacts = { id in bpm[id].map { DJMode.SongFacts(bpm: $0) } }
        // A 40 s current with its length known: > 30 s of runway, so the next slot is replaceable.
        r.seq.play([SetlistPlayer.Item(id: "c", title: "c", artist: "A", lengthMs: 40_000)] + ["u1", "u2", "u3"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.appendToQueue([item("close"), item("end2")])         // added at the end
        let u3 = try XCTUnwrap(r.seq.queue.first { $0.id == "u3" }?.uid)
        r.seq.insertInQueue([item("mid")], before: u3)             // dropped mid-queue
        XCTAssertTrue(r.seq.queue.allSatisfy { !$0.djUserNext }, "neither is a next-up pick")
        r.seq.setDJMode(true)
        let order = r.seq.queue.map(\.id)
        // The 100-BPM band has 3 candidates now (the ≥3-per-band rule), so the set stays in it:
        // the added rows come first, ahead of the 140s that were queued before them.
        XCTAssertTrue(Set(order[1...2]).isSubset(of: ["close", "mid", "end2"]),
                      "the in-band added rows are pulled forward (\(order))")
        XCTAssertEqual(Set(order), Set(["c", "u1", "u2", "u3", "close", "mid", "end2"]))
    }

    /// The set RE-ANCHORS on the listener's pick: the songs after a far-off pick ease from ITS
    /// tempo (and pocket) — not straight back to where the set was.
    func testPlannerReanchorsOnTheListenersPick() {
        let cur = DJSetPlanner.Candidate(songId: "c", bpm: 100, genre: "rock", year: 1990)
        var pick = DJSetPlanner.Candidate(songId: "pick", bpm: 150, genre: "house", year: 2015, fixed: true)
        pick.anchor = true
        let rest = [
            DJSetPlanner.Candidate(songId: "slow1", bpm: 101, genre: "rock", year: 1990),
            DJSetPlanner.Candidate(songId: "slow2", bpm: 102, genre: "rock", year: 1991),
            DJSetPlanner.Candidate(songId: "near1", bpm: 148, genre: "house", year: 2014),
            DJSetPlanner.Candidate(songId: "near2", bpm: 145, genre: "house", year: 2016),
        ]
        let st = DJSetPlanner.State(seed: 7)
        let anchored = DJSetPlanner.plan(current: cur, upcoming: [pick] + rest, state: st, options: .allOn)
        let ids = anchored.order.map { uid in ([pick] + rest).first { $0.uid == uid }!.songId }
        XCTAssertEqual(ids[0], "pick", "the pick holds next")
        XCTAssertTrue(ids[1].hasPrefix("near"), "after the pick the set eases from ITS tempo / pocket (\(ids))")
        // The state machine: a far jump starts a wave heading back toward where the set was.
        var s = DJSetPlanner.State(seed: 7)
        s.account(DJSetPlanner.Features(bpm: 100), uid: UUID(), options: .allOn)
        s.reanchor(DJSetPlanner.Features(bpm: 150, genre: "house"), uid: UUID(), options: .allOn)
        XCTAssertEqual(s.band, 150)
        XCTAssertEqual(s.direction, .down, "heads back toward the set's tempo")
        XCTAssertEqual(s.pocketAnchor?.genre, "house", "a fresh pocket anchored on the pick")
        XCTAssertEqual(s.pocketCount, 1)
    }

    /// SNAPSHOT MIGRATION: an older session's `djPlaced` (any listener-placed row) restores as a
    /// pick ONLY on the next-up row; the order and every row are kept; the new field round-trips.
    func testLegacyDjPlacedSnapshotMigratesSafely() throws {
        func row(_ id: String, placed: Bool?) -> PlaybackSessionStore.Row {
            var r = PlaybackSessionStore.Row(songId: id, title: id, artist: "A", lengthMs: 200_000, repeatCount: 1)
            r.djPlaced = placed
            return r
        }
        let legacy = [row("p0", placed: nil), row("p1", placed: true), row("p2", placed: nil), row("p3", placed: true)]
        let r = try rig(["p0", "p1", "p2", "p3"])
        var snap = PlaybackSessionStore.Snapshot(sessionId: "s", source: .init(kind: "setlist", id: nil, name: nil),
                                                 queue: legacy, index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
        // Through JSON, as an old file would arrive (no `djUserNext` key at all).
        let data = try JSONEncoder().encode(snap)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("djUserNext"))
        snap = try JSONDecoder().decode(PlaybackSessionStore.Snapshot.self, from: data)
        r.seq.restore(from: snap)
        XCTAssertEqual(r.seq.queue.map(\.id), ["p0", "p1", "p2", "p3"], "order kept, nothing lost")
        XCTAssertEqual(r.seq.queue.map(\.djUserNext), [false, true, false, false],
                       "only the next-up row stays held; the mid-queue one is planner material")
    }

    // MARK: Batch review fixes (2026-11-09)

    /// Dragging ANOTHER row mid-queue keeps the listener's next-up pick held.
    func testDraggingAnotherRowKeepsThePick() async throws {
        let r = try rig(["c"])
        r.seq.play(["c", "a", "b", "d"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.insertNextInQueue([item("pick")])
        XCTAssertEqual(r.seq.queue[1].id, "pick")
        r.seq.moveUpcoming(fromOffsets: [3], toOffset: 1)           // "b" dragged mid-queue
        XCTAssertEqual(r.seq.queue[1].id, "pick")
        XCTAssertTrue(r.seq.queue[1].djUserNext, "the pick is still held")
        r.seq.moveUpcoming(fromOffsets: [2], toOffset: 0)           // "a" dragged to the TOP
        XCTAssertEqual(r.seq.queue.filter(\.djUserNext).map(\.id), ["a"], "a new pick takes the slot")
    }

    /// A jukebox / remote random request never lands ahead of a held pick; a played pick's hold
    /// is spent at its start even with DJ Mode OFF.
    func testRandomInsertRespectsThePickAndAPlayedPickIsCleared() async throws {
        let r = try rig(["c", "pick"])
        r.seq.play(["c", "a", "b"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.insertNextInQueue([item("pick")])
        r.seq.setDJMode(true)
        var range: ClosedRange<Int>?
        r.seq.insertRandomInQueue([item("req")], slot: { range = $0; return $0.lowerBound })
        XCTAssertEqual(range?.lowerBound, 2, "drawn from after the pick")
        XCTAssertEqual(r.seq.queue[1].id, "pick")
        XCTAssertEqual(r.seq.queue[2].id, "req")
    }

    /// A played pick's hold is spent at its start even with DJ Mode OFF.
    func testPlayedPickIsClearedWithDJOff() async throws {
        let r = try rig(["c", "pick"])
        r.seq.play(["c", "a"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.insertNextInQueue([item("pick")])
        XCTAssertTrue(r.seq.queue[1].djUserNext)
        r.seq.skipNext()
        await waitUntil("the pick started") { r.rips.nowPlaying?.songId == "pick" }
        XCTAssertFalse(r.seq.queue[1].djUserNext, "its hold is spent when it starts")
    }

    /// Song maps: only the playing song and the next two, each under the id of the FILE it plays
    /// (a prefer-clean row with only the un-suffixed burn maps that one, not `b_clean`).
    func testMapsAreAskedForThePlayedFilesOfThreeRows() async throws {
        let r = try rig(["a", "b", "c", "d"], seconds: 40)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-map-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let sched = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: dir.appendingPathComponent("a.json")))
        sched.mayRun = { false }
        sched.mapCache = SongMapCache(fileURL: dir.appendingPathComponent("m.json"))
        r.seq.analysisScheduler = sched
        var clean = item("b")
        clean.variant = .clean
        sched.enqueueMap(.init(key: .init(songId: "skipped", byteSize: 1), songId: "skipped", priority: .current) {})
        try await startDJ(r, ["a", "b", "c", "d"], items: [item("a"), clean, item("c"), item("d")])
        XCTAssertEqual(r.seq.queue.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(Set(sched.pendingMapIdsForTesting), ["a", "b", "c"])
    }

    /// The current song's map is named for the file PLAYING, whatever edition the row asks for now.
    func testTheCurrentMapIsNamedForThePlayingFile() throws {
        let r = try rig(["a", "a_clean"])
        var clean = item("a")
        clean.variant = .clean
        func file(_ id: String) throws -> URL { try XCTUnwrap(r.burns.localURLForPlayback(forSong: id)).url }
        XCTAssertEqual(r.seq.djFileSongId(clean, playing: try file("a")), "a")
        XCTAssertEqual(r.seq.djFileSongId(clean, playing: try file("a_clean")), "a_clean")
        XCTAssertNil(r.seq.djFileSongId(clean, playing: URL(fileURLWithPath: "/tmp/other.mp3")))
    }

    /// An analysis result re-plans ONLY when a planner fact changed — and never ages rows.
    func testAnalysisReplansOnlyOnAFactChange() async throws {
        let r = try rig(["c"], seconds: 40)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-dj-an-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sched = AudioAnalysisScheduler(cache: AudioAnalysisCache(fileURL: url))
        sched.mayRun = { false }
        r.seq.analysisScheduler = sched
        SetlistPlayer.djReplanDebounceSeconds = 0.05
        defer { SetlistPlayer.djReplanDebounceSeconds = 1 }
        let bpm: [String: Double] = ["c": 100, "a": 101, "b": 141]
        r.seq.djSongFacts = { id in bpm[id].map { DJMode.SongFacts(bpm: $0) } }
        r.seq.play([SetlistPlayer.Item(id: "c", title: "c", artist: "A", lengthMs: 40_000)] + ["a", "b", "u"].map(item))
        await waitUntil("c playing") { r.rips.nowPlaying?.songId == "c" }
        r.seq.setDJMode(true)
        let n0 = r.seq.djAnalysisReplanCount
        let post = { (id: String) in
            NotificationCenter.default.post(name: AudioAnalysisScheduler.resultNotification,
                                            object: LoudnessCache.Key(songId: id, byteSize: 1))
        }
        post("a")                                   // nothing new about "a"
        post("u")                                   // "u" still unknown
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(r.seq.djAnalysisReplanCount, n0, "no fact changed → no re-plan")
        sched.cache.store(.init(kind: .quick, bpm: 102, bpmConfidence: 0.9), for: .init(songId: "u", byteSize: 1))
        post("u")
        await waitUntil("re-planned on the new tempo") { r.seq.djAnalysisReplanCount == n0 + 1 }
        XCTAssertTrue(r.seq.queue.allSatisfy { $0.djDeferrals == 0 }, "analysis re-plans never age rows")
    }

    /// AGING: a row the planner keeps pushing back gains score per deferral, so it can't be
    /// deferred forever.
    func testAgingBringsADeferredRowForward() {
        let cur = DJSetPlanner.Candidate(songId: "c", bpm: 100)
        var poor = DJSetPlanner.Candidate(songId: "poor", bpm: 150, camelot: "1A")
        let good = (0..<4).map { DJSetPlanner.Candidate(songId: "g\($0)", bpm: 100 + Double($0)) }
        let fresh = DJSetPlanner.plan(current: cur, upcoming: [poor] + good, state: .init(seed: 1), options: .allOn)
        XCTAssertNotEqual(fresh.order.first, poor.uid, "a poor fit is deferred at first")
        poor.deferrals = 40
        let aged = DJSetPlanner.plan(current: cur, upcoming: [poor] + good, state: .init(seed: 1), options: .allOn)
        XCTAssertEqual(aged.order.first, poor.uid, "a long-deferred row comes forward")
    }
}

// MARK: - Silence at a song's edges (np-dj-mode §5b)

extension DJModeTests {
    /// Records where `id`'s sound is, as the background measurement would have.
    private func storeSpan(_ r: Rig, _ id: String, _ start: Double, _ end: Double, of total: Double) throws {
        let url = try XCTUnwrap(r.burns.localURL(forSong: id))
        let key = try XCTUnwrap(LoudnessCache.key(songId: id, url: url))
        r.seq.loudnessCache?.store(-14, span: .init(startSeconds: start, endSeconds: end, measuredSeconds: total), for: key)
    }

    func testSecondsLeftStopsAtTheLastSound() throws {
        let (d, a, _) = try playingDSP(aSeconds: 20, at: 5)
        d.pause()
        let at = d.currentTime
        XCTAssertEqual(d.djSecondsLeft, 20 - at, accuracy: 0.05)
        d.djSoundEnd = 12
        XCTAssertEqual(d.djSecondsLeft, 12 - at, accuracy: 0.05)
        d.seek(toSongSeconds: 15)
        XCTAssertEqual(d.djSecondsLeft, NowPlayingDSP.djInSilenceSeconds, accuracy: 0.05, "already in the silence: mix now")
        d.seek(toSongSeconds: 19)
        XCTAssertEqual(d.djSecondsLeft, 1, accuracy: 0.1, "never more than the file has")
        d.djSoundEnd = 25
        XCTAssertEqual(d.djSecondsLeft, 1, accuracy: 0.1, "an end past the file is ignored")
        d.djSoundEnd = 12
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "A2", play: false, stemKey: "A2")
        XCTAssertNil(d.djSoundEnd, "it belongs to one song")
    }

    /// The auto blend is over before the silence starts, and the next song comes in at its music.
    func testBlendFinishesBeforeTheSilenceAndEntersAtTheMusic() async throws {
        let r = try rig(["q1", "q2"], seconds: 40)
        try storeSpan(r, "q1", 0, 25, of: 40)
        try storeSpan(r, "q2", 8, 40, of: 40)
        try await startDJ(r, ["q1", "q2"])
        XCTAssertEqual(r.dsp.djSoundEnd, 25)
        r.dsp.seek(toSongSeconds: 21.5)
        await waitUntil("the transition began") { r.dsp.djTransitioning }
        XCTAssertLessThan(r.dsp.currentTime, 24)
        await waitUntil("advanced") { r.seq.index == 1 && r.dsp.loadedSongId == "q2" }
        XCTAssertGreaterThanOrEqual(r.dsp.currentTime, 7.4, "past the silent opening, with the lead-in")
        XCTAssertLessThan(r.dsp.currentTime, 10)
        let tail = try XCTUnwrap(r.dsp.tailPlayheadForTesting())
        XCTAssertLessThan(tail + 0.6 * 1.1, 25.3, "the 0.6 s fade lands on sound, not on silence")
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.djTransitionCount, 1)
        XCTAssertEqual(r.seq.djOpeningsSkipped, ["q2"], "logged once, when it happened")
        XCTAssertNil(r.dsp.djSoundEnd, "q2 has no silence at its end")
    }

    /// The same with the song on its STEMS: the blend still ends before the silence.
    func testBlendFinishesBeforeTheSilenceWithStemsOn() async throws {
        let song = "st1"
        let r = try rig([song, "q2"], seconds: 40)
        // Saved stems as long as the song: the bundled 12 s part four times over.
        let part = try StemAudioProbe.bundled("stem-noise-12s", in: Self.self)
        let dir = try XCTUnwrap(r.burns.localURL(forSong: song)).deletingLastPathComponent()
        for n in MixEngine.stemNames {
            try (part + part + part + part).write(to: dir.appendingPathComponent("stem-\(song)-\(n).mp3"))
        }
        XCTAssertTrue(r.burns.stemsBurned(forSong: song))
        try storeSpan(r, song, 0, 25, of: 40)
        try storeSpan(r, "q2", 0, 40, of: 40)
        try await startDJ(r, [song, "q2"])
        XCTAssertTrue(r.dsp.setStemMode(true))
        await waitUntil("stems on air") { r.dsp.stemsOnAir && r.dsp.stemHandover == nil && r.dsp.stemNodesPlayingForTesting() }
        XCTAssertEqual(r.dsp.djSoundEnd, 25, "the stems keep the song's end")
        XCTAssertEqual(r.dsp.djSecondsLeft, 25 - r.dsp.currentTime, accuracy: 0.2)
        r.dsp.seek(toSongSeconds: 21.5)
        await waitUntil("the transition began") { r.dsp.djTransitioning }
        XCTAssertLessThan(r.dsp.currentTime, 24)
        await waitUntil("advanced") { r.seq.index == 1 && r.dsp.loadedSongId == "q2" }
        let tail = try XCTUnwrap(r.dsp.tailPlayheadForTesting())
        XCTAssertLessThan(tail + 0.6 * 1.1, 25.3, "the 0.6 s fade lands on sound, not on silence")
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.seq.djTransitionCount, 1)
    }

    /// A record playing on into its next song has no end to trim, even on the DSP; when the run
    /// is broken the end comes back.
    func testAlbumRunHasNoSoundEnd() async throws {
        let r = try albumRig(side: ["v1", "v2"], songSeconds: 30, singles: ["s9"])
        func span(_ id: String, _ startMs: Int?, _ lengthMs: Int?) throws {
            let url = try XCTUnwrap(r.burns.localURL(forSong: id))
            let key = try XCTUnwrap(LoudnessCache.key(songId: id, url: url, startMs: startMs, lengthMs: lengthMs))
            r.seq.loudnessCache?.store(-14, span: .init(startSeconds: 0, endSeconds: 25, measuredSeconds: 30), for: key)
        }
        try span("v1", 0, 30_000)
        r.seq.play(["v1", "v2", "s9"].map(item))
        await waitUntil("v1 playing on the side") { r.rips.nowPlaying?.songId == "v1" }
        r.seq.setMixMode(true)
        r.seq.engageMix()
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        await waitUntil("v1 on the DSP") { r.seq.mixEngaged }
        r.seq.setDJMode(true)
        XCTAssertEqual(r.seq.djIndicator, .noMix("album plays through"))
        r.seq.applyDJSoundEnd()
        XCTAssertNil(r.dsp.djSoundEnd, "the record plays on")
        r.seq.removeUpcoming(uids: [r.seq.queue[1].uid])
        r.seq.djReplan(reason: "test")
        XCTAssertEqual(r.dsp.djSoundEnd, 25, "no longer a run: v1 mixes out before its silence")
    }

    /// Several songs asked for together are decoded one at a time, all of them.
    func testLoudnessDecodesOneSongAtATime() async throws {
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-one-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = LoudnessCache(fileURL: cacheURL)
        var tasks: [Task<LoudnessCache.Outcome, Never>] = []
        for k in 0..<3 {
            let url = try wav(20)
            let key = try XCTUnwrap(LoudnessCache.key(songId: "one\(k)", url: url))
            tasks.append(Task { await cache.analyze(key, url: url) })
        }
        for t in tasks {
            guard case .measured(let v) = await t.value else { XCTFail("not measured"); continue }
            XCTAssertNotNil(v)
        }
        XCTAssertEqual(cache.peakDecoding, 1)
    }

    func testSkipEntersAtTheMusic() async throws {
        let r = try rig(["u1", "u2"], seconds: 40)
        r.seq.djTimings = { DJMode.Timings(lead: 3, fade: 0.6, glide: 0.3, skipFade: 0.6) }
        try storeSpan(r, "u1", 0, 40, of: 40)
        try storeSpan(r, "u2", 8, 40, of: 40)
        try await startDJ(r, ["u1", "u2"])
        r.seq.skipNext()
        await waitUntil("u2 engaged") { r.dsp.loadedSongId == "u2" }
        XCTAssertGreaterThanOrEqual(r.dsp.currentTime, 7.4)
        XCTAssertLessThan(r.dsp.currentTime, 10)
    }

    /// Nothing measured (or it couldn't tell): the blend and the entry are exactly today's.
    func testUnknownSilenceChangesNothing() async throws {
        let r = try rig(["v1", "v2"])                       // 8 s songs: too short to be judged
        try await startDJ(r, ["v1", "v2"])
        XCTAssertNil(r.dsp.djSoundEnd)
        r.dsp.seek(toSongSeconds: 4)
        XCTAssertFalse(r.dsp.djTransitioning, "4 s left: before the lead window")
        r.dsp.seek(toSongSeconds: 4.8)
        await waitUntil("advanced") { r.seq.index == 1 && r.dsp.loadedSongId == "v2" }
        XCTAssertLessThan(r.dsp.currentTime, 2, "from its top")
    }

    /// The current song's measurement lands while it plays: the end moves then, the playhead doesn't.
    func testSilenceMeasuredWhilePlaying() async throws {
        let r = try rig(["m1", "m2"], seconds: 30)
        try await startDJ(r, ["m1", "m2"])
        let cache = try XCTUnwrap(r.seq.loudnessCache)
        let key = try XCTUnwrap(LoudnessCache.key(songId: "m1", url: try XCTUnwrap(r.rips.nowPlaying?.url)))
        await waitUntil("measured", timeout: 20) { cache.isSettledOrRunning(key) && !cache.isAnalyzing(key) }
        XCTAssertNotNil(cache.span(for: key))
        XCTAssertNil(r.dsp.djSoundEnd, "a tone to the very end has nothing to trim")
        XCTAssertEqual(r.seq.index, 0)
    }

    /// DJ off: neither edge moves, even with the measurement there.
    func testDJOffIgnoresTheSilence() async throws {
        let r = try rig(["w1", "w2"], seconds: 40)
        try storeSpan(r, "w1", 8, 25, of: 40)
        r.seq.play([item("w1"), item("w2")])
        await waitUntil("w1 playing") { r.rips.nowPlaying?.songId == "w1" }
        r.seq.setMixMode(true)
        XCTAssertNil(r.dsp.djSoundEnd)
        XCTAssertLessThan(r.player.currentTime, 5, "from its top")
        // …and turning DJ off drops an end it had set.
        r.seq.setDJMode(true)
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
        await waitUntil("DJ knows the end") { r.dsp.djSoundEnd == 25 }
        r.seq.setDJMode(false)
        XCTAssertNil(r.dsp.djSoundEnd)
    }

    /// A plain (unmixed) start in DJ Mode begins at the music too; a song without a silent
    /// opening begins at its top.
    func testAFreshStartBeginsAtTheMusic() async throws {
        let r = try rig(["y1", "y2", "y3"], seconds: 30)
        var cfg = DJModeSettings.allOn
        cfg.transitions = false
        r.seq.djModeSettings = { cfg }
        try storeSpan(r, "y1", 0, 30, of: 30)
        try storeSpan(r, "y2", 8, 30, of: 30)
        try storeSpan(r, "y3", 2, 30, of: 30)
        try await startDJ(r, ["y1", "y2", "y3"])
        await waitUntil("y1 is really playing") { r.dsp.currentTime > 0.3 }
        r.seq.skipNext()
        await waitUntil("y2 engaged") { r.dsp.loadedSongId == "y2" && r.seq.mixEngaged }
        XCTAssertEqual(r.seq.djTransitionCount, 0)
        XCTAssertGreaterThanOrEqual(r.dsp.currentTime, 7.4, "engaged at the music, not at the top")
        // (a skip within a few ms of the last one can be undone by the now-playing adoption)
        await waitUntil("y2 is really playing") { r.dsp.currentTime > 7.8 }
        XCTAssertLessThan(r.dsp.currentTime, 11)
        r.seq.skipNext()
        await waitUntil("y3 engaged") { r.dsp.loadedSongId == "y3" && r.seq.mixEngaged }
        XCTAssertLessThan(r.dsp.currentTime, 2, "2 s of silence plays as it is")
    }

    /// A restored session resumes where it was: only a position INSIDE the silent opening moves.
    func testResumeMidSongIsNotMoved() async throws {
        for (saved, range) in [(15_000, 14.5...18.0), (3_000, 7.4...11.0)] {
            let r = try rig(["z1", "z2"], seconds: 30)
            try storeSpan(r, "z1", 8, 30, of: 30)
            let snap = PlaybackSessionStore.Snapshot(
                sessionId: "pses_sil", source: .init(kind: "playlist", id: "p", name: "P"),
                queue: ["z1", "z2"].map { .init(songId: $0, title: $0, artist: "A", lengthMs: 30_000, repeatCount: nil) },
                index: 0, positionMs: saved, isPlaying: false, npMixMode: NPMixModeState(enabled: true),
                djMode: DJModeState(enabled: true), updatedAt: Date().timeIntervalSince1970 * 1000)
            r.seq.restore(from: snap)
            r.seq.resumeFromHold()
            try XCTSkipUnless(r.dsp.isReady || !r.dsp.isEngaged, "no audio device on this test host")
            await waitUntil("engaged") { r.seq.mixEngaged && r.dsp.loadedSongId == "z1" }
            await waitUntil("playing from \(range)") { range.contains(r.dsp.currentTime) }
            r.seq.stop()
        }
    }

    // MARK: - Shadow DJ, stage A: the performance log through a real DJ fade (docs/design/shadow-dj.md §3)

    /// Drives a real DJ fade on the rig and returns the stored plays. Uses the real clock and the real
    /// playhead, so the spans are measured the way the app measures them.
    /// A DSP song that ends on its own keeps the listener's tempo as the exit settings. The disengage that
    /// follows must not replace them with the neutral settings of the idle player.
    func testDSPNaturalEndKeepsTheTempoAtExit() async throws {
        let r = try rig(["d1", "d2"], seconds: 10)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-dsp-end-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        r.seq.performance = store
        try await startDJ(r, ["d1", "d2"])
        r.dsp.setRate(1.1)
        let end = try XCTUnwrap(r.dsp.onReachedEnd, "the DSP reports its end to the set")
        end()
        await waitUntil("advanced past d1") { r.seq.index == 1 }
        r.seq.stop()
        let first = try XCTUnwrap(store.plays.first { $0.songId == "d1" }, "the ended song's play is stored")
        XCTAssertEqual(first.endReason, .ended, "a kept play with a listener move ends as ended")
        XCTAssertEqual(try XCTUnwrap(first.transition).settingsAtExit.rate, 1.1, accuracy: 1e-3)
    }

    /// A DSP song that ends with its stems on air keeps the stems in its exit settings: the stems going
    /// off during the disengage is teardown, not the listener's change.
    func testDSPNaturalEndWithStemsKeepsThemAtExit() async throws {
        let song = "st1"
        let r = try rig([song, "q2"], seconds: 40)
        let part = try StemAudioProbe.bundled("stem-noise-12s", in: Self.self)
        let dir = try XCTUnwrap(r.burns.localURL(forSong: song)).deletingLastPathComponent()
        for n in MixEngine.stemNames {
            try (part + part + part + part).write(to: dir.appendingPathComponent("stem-\(song)-\(n).mp3"))
        }
        let dsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-dsp-stem-end-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dsDir) }
        let store = PerformanceStore(directory: dsDir)
        store.loadNow()
        r.seq.performance = store
        try await startDJ(r, [song, "q2"])
        XCTAssertTrue(r.dsp.setStemMode(true))
        await waitUntil("stems on air") { r.dsp.stemsOnAir }
        r.dsp.setRate(1.1)
        let end = try XCTUnwrap(r.dsp.onReachedEnd, "the DSP reports its end to the set")
        end()
        await waitUntil("advanced past the song") { r.seq.index == 1 }
        r.seq.stop()
        let first = try XCTUnwrap(store.plays.first { $0.songId == song }, "the ended song's play is stored")
        let exit = try XCTUnwrap(first.transition).settingsAtExit
        XCTAssertTrue(exit.stemMode, "the stems were on air at the end")
        XCTAssertEqual(exit.rate, 1.1, accuracy: 1e-3)
    }

    /// A vinyl side (startMs > 0) that ends on the DSP stores its exit at the DSP's own song position, not
    /// shifted by the side offset a second time when the track change reads the player clock.
    func testDSPNaturalEndOfAVinylSideStoresTheSongPosition() async throws {
        let r = try rig(["v1", "v2"], seconds: 10)
        r.rips.setManifest([
            "v1": .init(key: "rips/side.mp3", source: "analog", startMs: 200_000),
            "v2": .init(key: "rips/side.mp3", source: "analog", startMs: 210_000),
        ])
        let dsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-dsp-vinyl-end-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dsDir) }
        let store = PerformanceStore(directory: dsDir)
        store.loadNow()
        r.seq.performance = store
        try await startDJ(r, ["v1", "v2"])
        r.dsp.seek(toSongSeconds: 9)
        await waitUntil("near the end") { r.dsp.currentTime > 8.5 }
        r.dsp.setRate(1.1)   // a listener move: the play is worth keeping (an untouched play is not stored)
        let end = try XCTUnwrap(r.dsp.onReachedEnd, "the DSP reports its end to the set")
        end()
        await waitUntil("advanced past v1") { r.seq.index == 1 }
        r.seq.stop()
        let first = try XCTUnwrap(store.plays.first { $0.songId == "v1" }, "the ended side's play is stored")
        let at = try XCTUnwrap(first.transition).atMs
        XCTAssertEqual(Double(at) / 1000, 9.0, accuracy: 0.6, "the exit is the song position, not the side offset")
    }

    /// A vinyl side that ends on the DSP and repeats (repeat-one, or a repeat count) keeps the index. Its
    /// stored exit is the DSP's song position with the DSP's settings, not the shifted player clock.
    private func dspVinylRepeatEnd(repeatOne: Bool, repeatCount: Int?) async throws -> PerformancePlay {
        let r = try rig(["v1", "v2"], seconds: 10)
        r.rips.setManifest([
            "v1": .init(key: "rips/side.mp3", source: "analog", startMs: 200_000),
            "v2": .init(key: "rips/side.mp3", source: "analog", startMs: 210_000),
        ])
        let dsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-dsp-repeat-end-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dsDir) }
        let store = PerformanceStore(directory: dsDir)
        store.loadNow()
        r.seq.performance = store
        let items: [SetlistPlayer.Item] = [
            .init(id: "v1", title: "v1", artist: "A", lengthMs: 10_000, repeatCount: repeatCount),
            item("v2"),
        ]
        try await startDJ(r, ["v1", "v2"], items: items)
        if repeatOne { r.seq.setRepeatMode(.one) }
        r.dsp.seek(toSongSeconds: 9)
        await waitUntil("near the end") { r.dsp.currentTime > 8.5 }
        r.dsp.setRate(1.1)
        let end = try XCTUnwrap(r.dsp.onReachedEnd, "the DSP reports its end to the set")
        end()
        await waitUntil("the ended play is stored") { !store.plays.isEmpty }
        r.seq.stop()
        return try XCTUnwrap(store.plays.first, "the repeated side's play is stored")
    }

    /// Repeat-one on a vinyl side: the exit is the DSP's song position at its own tempo.
    func testRepeatOneDSPEndOfAVinylSideKeepsItsExit() async throws {
        let first = try await dspVinylRepeatEnd(repeatOne: true, repeatCount: nil)
        XCTAssertEqual(Double(try XCTUnwrap(first.transition).atMs) / 1000, 9.0, accuracy: 0.6)
        XCTAssertEqual(try XCTUnwrap(first.transition).settingsAtExit.rate, 1.1, accuracy: 1e-3)
    }

    /// A repeat count on a vinyl side: the first pass ends on the DSP and keeps its exit.
    func testRepeatCountDSPEndOfAVinylSideKeepsItsExit() async throws {
        let first = try await dspVinylRepeatEnd(repeatOne: false, repeatCount: 2)
        XCTAssertEqual(Double(try XCTUnwrap(first.transition).atMs) / 1000, 9.0, accuracy: 0.6)
        XCTAssertEqual(try XCTUnwrap(first.transition).settingsAtExit.rate, 1.1, accuracy: 1e-3)
    }

    private func runDJFadeAndStore(_ r: Rig, ids: [String], tail: String, afterFadeSeconds: Double = 2.5)
        async throws -> [PerformancePlay] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-dj-perf-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        r.seq.performance = store
        try await startDJ(r, ids)
        r.dsp.seek(toSongSeconds: 4.8)                      // the lead window, then the fade starts
        await waitUntil("the transition began") { r.dsp.djTransitioning }
        await waitUntil("advanced at the fade start") { r.seq.index == 1 }
        await waitUntil("transition done") { !r.dsp.djTransitioning }
        await waitUntil("incoming has played on") { r.dsp.currentTime > afterFadeSeconds }
        // A manual skip ends the incoming play (a skip is stored; an untouched stop is tally-only).
        r.seq.playNow(item(tail))
        r.seq.stop()
        return store.plays
    }

    /// The bug this guards: the mixed-into song was stored as automated end to end, which threw away
    /// nearly all DJ Mode listening. Pre-roll is automated; once the fade, post-roll and ease are over,
    /// with no listener move, the rest of the song is NOT automated.
    func testDJFadeMarksOnlyTheMixAsAutomatedAndTheRestAsListened() async throws {
        let r = try rig(["f1", "f2", "f3"], seconds: 10)
        let plays = try await runDJFadeAndStore(r, ids: ["f1", "f2"], tail: "f3")
        let outgoing = try XCTUnwrap(plays.first { $0.songId == "f1" }, "the outgoing song's play is stored")
        XCTAssertTrue(outgoing.heard.contains { $0.automated }, "the pre-roll under DJ automation is automated")
        let incoming = try XCTUnwrap(plays.first { $0.songId == "f2" }, "the mixed-into song's play is stored")
        let tail = try XCTUnwrap(incoming.heard.last, "the incoming song has heard spans")
        XCTAssertFalse(tail.automated, "after the fade, post-roll and ease, the rest of the song is the listener's")
        XCTAssertGreaterThan(tail.toMs, 1_000, "a real stretch of the song after the mix was heard")
        XCTAssertTrue(incoming.heard.contains { !$0.automated }, "not everything is automated")
    }

    /// A crossfade is two plays: the outgoing play closes with a DJ mix at the fade start, and the
    /// incoming opens there, so neither song's time is lost to the other.
    func testCrossfadeSplitsIntoTwoPlays() async throws {
        let r = try rig(["x1", "x2", "x3"], seconds: 10)
        let plays = try await runDJFadeAndStore(r, ids: ["x1", "x2"], tail: "x3")
        let outgoing = try XCTUnwrap(plays.first { $0.songId == "x1" })
        XCTAssertEqual(outgoing.transition?.kind, .djMix, "the outgoing play closes as a DJ mix")
        XCTAssertEqual(outgoing.endReason, .mixed)
        XCTAssertEqual(outgoing.transition?.toSongId, "x2", "the mix names the song it went into")
        let incoming = try XCTUnwrap(plays.first { $0.songId == "x2" })
        XCTAssertNotEqual(incoming.id, outgoing.id, "the incoming is its own play")
    }

    // MARK: - Shadow DJ: singles and remembered modes stay out of the record

    /// A single is outside the set: the set's row stops being heard when the single starts, and the single
    /// is not recorded against the row. Fails if the single's moves or spans are attributed to the row.
    func testASingleIsNotRecordedAgainstTheSetRow() async throws {
        final class Clock { var ms: Int64 = 1_000_000; var song = 0 }
        let clk = Clock()
        PerformanceClock.now = { clk.ms }
        PerformanceClock.songMs = { clk.song }
        addTeardownBlock { @MainActor in
            PerformanceClock.now = { Int64(Date().timeIntervalSince1970 * 1000) }
            PerformanceClock.songMs = nil
        }
        let r = try rig(["s1", "s2", "s3"])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-single-perf-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        r.seq.performance = store

        r.seq.play([item("s1"), item("s2")])
        await waitUntil("s1 playing") { r.rips.nowPlaying?.songId == "s1" }
        clk.ms += 30_000; clk.song = 30_000
        r.seq.playSingle(item("s3"))
        await waitUntil("the single is on") { r.seq.isSingleActive }
        clk.ms += 5_000; clk.song += 5_000
        r.seq.stop()

        // Untouched listening feeds the tally for every closed play, stored or not.
        XCTAssertNil(store.tally[PerformanceFiles.tallyKey(songId: "s3", profileId: nil)],
                     "the single is not recorded as a play of the set")
        let row = try XCTUnwrap(store.tally[PerformanceFiles.tallyKey(songId: "s1", profileId: nil)],
                                "the row's play closes when the single starts")
        XCTAssertEqual(row.plays, 1)
        XCTAssertEqual(row.untouchedMs, 30_000, "only the time before the single is heard")
    }

    /// A remembered DJ Mode is restored at the start of a run. That is not the listener's move, so a run
    /// that the listener never touched stores nothing. Fails if the restore emits a move.
    func testRestoredDJModeIsNotRecordedAsAMove() async throws {
        let r = try rig(["m1"])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-restore-perf-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        r.seq.performance = store
        r.seq.loadModeMemory = { NPModeMemory(mix: true, dj: true) }

        r.seq.play([item("m1")])
        await waitUntil("m1 playing") { r.rips.nowPlaying?.songId == "m1" }
        XCTAssertTrue(r.seq.djMode.enabled, "precondition: the remembered DJ Mode is on")
        r.seq.stop()
        XCTAssertTrue(store.plays.isEmpty, "a restored mode is not a listener move, so nothing is stored")
    }
}

// MARK: - Leaving after the singing (np-dj-vibe §5.2)

extension DJModeTests {
    /// Sixty-second songs whose singing ends at 30 s and that have been heard before: the exit is
    /// eight seconds after the words, at 38 s.
    private func earlyRig(_ ids: [String], heard: Bool = true, headAt: Double = 0) throws -> Rig {
        let r = try rig(ids, seconds: 60)
        var cfg = DJModeSettings.allOn
        cfg.stemBlends = false        // (the notice an earlier exit needs is then 8 s)
        cfg.bassSwap = false
        r.seq.djModeSettings = { cfg }
        r.seq.djHeardBefore = { _ in heard }
        var map = SongMap(lengthMs: 60_000)
        map.vocalEndMs = 30_000
        map.trust.vocalEnd = true
        r.seq.djSongMap = { _ in map }
        for id in ids { try storeSpan(r, id, headAt, 60, of: 60) }
        return r
    }

    func testLeavesAfterTheSingingAndFinishesBeforeTheExit() async throws {
        let r = try earlyRig(["x1", "x2"])
        var samples: [(String, Int, Int?)] = []
        var cut: [String] = []
        r.seq.onPositionSample = { samples.append(($0, $1, $2)) }
        r.seq.onDJCut = { cut.append($0) }
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        XCTAssertEqual(r.dsp.djSoundEnd, 38)
        let left = r.seq.ripRemainingMs()
        XCTAssertLessThanOrEqual(left, 38_000, "rip ahead works to the exit")
        XCTAssertGreaterThan(left, 28_000)
        r.dsp.seek(toSongSeconds: 34.5)
        await waitUntil("the transition began") { r.dsp.djTransitioning }
        await waitUntil("advanced") { r.seq.index == 1 }
        let tail = try XCTUnwrap(r.dsp.tailPlayheadForTesting())
        XCTAssertLessThan(tail + 0.6 * 1.1, 38.3, "the fade is over by the exit")
        XCTAssertEqual(cut, ["x1"])
        let last = try XCTUnwrap(samples.last { $0.0 == "x1" })
        XCTAssertEqual(last.1, 38_000, "heard to the planned end: a full listen")
        XCTAssertEqual(last.2, 38_000)
    }

    func testASkipIsJudgedAgainstThePlannedLength() async throws {
        let r = try earlyRig(["x1", "x2"])
        var lengths: [Int?] = []
        r.seq.onAdvanceAway = { _, _, length in lengths.append(length) }
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.seq.skipNext()
        XCTAssertEqual(lengths.first ?? nil, 38_000)
    }

    func testSongsThatPlayToTheEnd() async throws {
        struct Case {
            var name: String
            var heard = true
            var prepare: (Rig) -> Void = { _ in }
            var first: (inout SetlistPlayer.Item) -> Void = { _ in }
            var next = "x2"
        }
        let cases = [
            Case(name: "first listen", heard: false),
            Case(name: "liked", prepare: { $0.seq.djIsLiked = { $0 == "x1" } }),
            Case(name: "next-up pick", first: { $0.djUserNext = true }),
            Case(name: "repeat", first: { $0.repeatCount = 2 }),
            Case(name: "next row not local", next: "elsewhere"),
        ]
        for c in cases {
            let r = try earlyRig(["x1", "x2"], heard: c.heard)
            c.prepare(r)
            var first = item("x1")
            c.first(&first)
            try await startDJ(r, ["x1"], items: [first, item(c.next)])
            r.seq.applyDJSoundEnd()
            XCTAssertNil(r.seq.djExitSeconds, c.name)
            XCTAssertNil(r.dsp.djSoundEnd, c.name)
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    func testTurningTheSettingOffRidesToTheEnd() async throws {
        let r = try earlyRig(["x1", "x2"])
        var cfg = r.seq.djModeSettings()
        cfg.leaveEarly = false
        r.seq.djModeSettings = { cfg }
        try await startDJ(r, ["x1", "x2"])
        r.seq.applyDJSoundEnd()
        XCTAssertNil(r.seq.djExitSeconds)
    }

    func testTouchingAControlCancelsTheEarlyExit() async throws {
        let r = try earlyRig(["x1", "x2"])
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.dsp.setVolume(0.8)
        XCTAssertEqual(r.seq.djExitSeconds, 38, "turning it down is not a vote to stay")
        r.dsp.setVolume(0.9)
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertNil(r.dsp.djSoundEnd)
        r.seq.applyDJSoundEnd()
        XCTAssertNil(r.seq.djExitSeconds, "for the rest of the song")
    }

    func testScrubbingPastTheExitCancelsIt() async throws {
        let r = try earlyRig(["x1", "x2"])
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.dsp.seek(toSongSeconds: 20)
        XCTAssertEqual(r.seq.djExitSeconds, 38, "a scrub short of it keeps it")
        r.dsp.seek(toSongSeconds: 45)
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertNil(r.dsp.djSoundEnd)
    }

    func testScrubbingBackBeforeTheEntryCancelsIt() async throws {
        let r = try earlyRig(["x1", "x2", "x3"], headAt: 8)
        try await startDJ(r, ["x3", "x2"])
        r.seq.play([item("x1"), item("x2")])     // a fresh start: comes in past the silent opening
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 && r.dsp.loadedSongId == "x1" }
        XCTAssertGreaterThan(r.dsp.currentTime, 7)
        r.dsp.seek(toSongSeconds: 1)
        XCTAssertNil(r.seq.djExitSeconds)
    }

    func testAMapThatArrivesLateOnlyMovesTheExitWhileThereIsTime() async throws {
        for (position, expected) in [(20.0, 38.0 as Double?), (33.0, nil)] {
            let r = try earlyRig(["x1", "x2"])
            let mapped = r.seq.djSongMap
            r.seq.djSongMap = { _ in nil }
            try await startDJ(r, ["x1", "x2"])
            XCTAssertNil(r.seq.djExitSeconds)
            r.dsp.seek(toSongSeconds: position)
            r.seq.djSongMap = mapped
            r.seq.applyDJSoundEnd()
            XCTAssertEqual(r.seq.djExitSeconds, expected, "map at \(position)s")
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// The real wiring: this play's own event and count are in place before anyone asks.
    /// BREAK: drop `&& $0.id != current` in `wireDJHistory`.
    func testThePlayInProgressDoesNotCountAsHeardBefore() async throws {
        for (earlier, expected) in [(false, nil as Double?), (true, 38)] {
            let r = try earlyRig(["x1", "x2"])
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djheard-\(UUID().uuidString).json")
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            let history = PlayHistoryStore(fileURL: url)
            let tracker = SkipTracker()
            history.onRecord = { tracker.noteTrackStarted($0) }
            r.seq.wireDJHistory(history, tracker: tracker, playCount: { _ in 1 })
            let now = Date().timeIntervalSince1970 * 1000
            if earlier { _ = history.record(songId: "x1", context: .browser, at: now - 3_600_000) }
            // (40 s old, as it is by the time a long blend has landed)
            _ = history.record(songId: "x1", context: .browser, at: now - 40_000)
            try await startDJ(r, ["x1", "x2"])
            r.seq.applyDJSoundEnd()
            XCTAssertEqual(r.seq.djExitSeconds, expected, "earlier play: \(earlier)")
            withExtendedLifetime(history) {}   // (the player holds it weakly)
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// BREAK: `guard dsp.djPhase == .idle else { return ride.exit }` in `djEarlyExit`.
    func testAScrubInThePreRollTakesTheExitBackBeforeTheWatch() async throws {
        let r = try earlyRig(["x1", "x2"])
        r.seq.djTimings = { DJMode.Timings(lead: 8, fade: 0.6, glide: 4) }
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.dsp.seek(toSongSeconds: 31)
        await waitUntil("gliding into the mix") { r.dsp.djPhase == .preRoll }
        r.dsp.seek(toSongSeconds: 39)
        r.dsp.djWatchTickForTesting()
        XCTAssertNil(r.dsp.djSoundEnd)
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertFalse(r.dsp.djTransitioning)
        XCTAssertEqual(r.seq.index, 0)
    }

    /// Past the exit with nobody's say-so (late stems, a scratch): no hurried mix mid-outro.
    /// BREAK: delete `onDJEndNear?()` from `djWatchTick`.
    func testAnExitThePlayheadHasPassedIsDropped() async throws {
        let r = try earlyRig(["x1", "x2"])
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        let seeks = r.dsp.onDJSeek
        r.dsp.onDJSeek = nil            // (a scrub would count as the listener's own)
        r.dsp.pause()
        r.dsp.seek(toSongSeconds: 45)
        r.dsp.onDJSeek = seeks
        r.dsp.resume()
        r.dsp.djWatchTickForTesting()
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertNil(r.dsp.djSoundEnd)
        XCTAssertFalse(r.dsp.djTransitioning)
    }

    /// A touch that wouldn't cut a mix on its own still means "stay": no exit, and no leaving.
    /// BREAK: remove the `djCancelPreRoll()` line from `djRideOut`.
    func testATouchInTheGlideOutKeepsTheSongToItsEnd() async throws {
        let touches: [(String, (NowPlayingDSP) -> Void)] = [
            ("volume up", { $0.setVolume(0.8); $0.setVolume(0.9) }),
            ("EQ", { $0.setEqGain(.low, -6) }),
        ]
        for (name, touch) in touches {
            let r = try earlyRig(["x1", "x2"])
            r.seq.djTimings = { DJMode.Timings(lead: 8, fade: 0.6, glide: 4) }
            try await startDJ(r, ["x1", "x2"])
            await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
            r.dsp.seek(toSongSeconds: 31)
            await waitUntil("gliding into the mix") { r.dsp.djPhase == .preRoll }
            touch(r.dsp)
            XCTAssertEqual(r.dsp.djPhase, .idle, name)
            XCTAssertNil(r.seq.djExitSeconds, name)
            XCTAssertNil(r.dsp.djSoundEnd, name)
            XCTAssertEqual(r.seq.index, 0, name)
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// BREAK: change `e - djExitMargin` to `e` in `djEarlyExit`.
    func testLessThanAFadeBeforeTheExitItIsDroppedButASilentEndStillMixes() async throws {
        for early in [true, false] {
            let r = try earlyRig(["x1", "x2"])
            if !early {
                r.seq.djSongMap = { _ in nil }
                try storeSpan(r, "x1", 0, 38, of: 60)
            }
            try await startDJ(r, ["x1", "x2"])
            await waitUntil("the end is set") { r.dsp.djSoundEnd == 38 }
            let seeks = r.dsp.onDJSeek
            r.dsp.onDJSeek = nil            // (a scrub would count as the listener's own)
            r.dsp.pause()
            r.dsp.seek(toSongSeconds: 37.7)
            r.dsp.onDJSeek = seeks
            r.dsp.resume()
            r.dsp.djWatchTickForTesting()
            XCTAssertEqual(r.dsp.djTransitioning, !early, "early exit: \(early)")
            if early { XCTAssertNil(r.dsp.djSoundEnd) }
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// A crossfade longer than the lead must not drop every exit.
    /// BREAK: return `djTimings().fade` from `djExitMargin`.
    func testACrossfadeLongerThanTheLeadStillLeavesEarly() async throws {
        let r = try earlyRig(["x1", "x2"])
        // (4.5 s to start in: a busy Mac must not run past the margin, where playing on is right)
        r.seq.djTimings = { DJMode.Timings(lead: 10, fade: 12, glide: 0.3) }
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.dsp.seek(toSongSeconds: 28.5)         // closer than the fade, not than the lead's half
        XCTAssertEqual(r.seq.djExitSeconds, 38)
        XCTAssertEqual(r.dsp.djSoundEnd, 38)
        await waitUntil("left early") { r.seq.index == 1 }
    }

    /// BREAK: compute `djCarry` from `t.carry` (multiply the last value), not from the start:
    /// here, return `(1 + (from.rate - 1) * k * k, from.pitch * k * k)`.
    func testACarriedGlideTakesTheWholeEaseToGo() {
        let from = (rate: 1.04, pitch: 1.0)
        XCTAssertEqual(NowPlayingDSP.djCarry(from, elapsed: 0.25, over: 0.5).rate, 1.02, accuracy: 1e-9)
        XCTAssertEqual(NowPlayingDSP.djCarry(from, elapsed: 0.25, over: 0.5).pitch, 0.5, accuracy: 1e-9)
        XCTAssertEqual(NowPlayingDSP.djCarry(from, elapsed: 0.6, over: 0.5).rate, 1, accuracy: 1e-9)
    }

    /// BREAK: remove the `didSet` on `djSoundEnd`.
    func testANewEndForgetsTheTailClockMisses() async throws {
        let (d, _, _) = try playingDSP()
        d.djSoundEnd = 6
        d.djClockMissesSetForTesting(NowPlayingDSP.djMaxClockMisses)
        d.djSoundEnd = 6
        XCTAssertEqual(d.djClockMissesForTesting, NowPlayingDSP.djMaxClockMisses)
        d.djSoundEnd = nil
        XCTAssertEqual(d.djClockMissesForTesting, 0)
    }

    /// BREAK: remove `djDropExit()` from `setDJMode(false)`.
    func testDJModeOffTakesTheExitWithIt() async throws {
        let r = try earlyRig(["x1", "x2"])
        var lengths: [Int?] = []
        r.seq.onAdvanceAway = { _, _, length in lengths.append(length) }
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.seq.setDJMode(false)
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertNil(r.dsp.djSoundEnd)
        r.seq.skipNext()
        XCTAssertNotEqual(lengths.first ?? nil, 38_000)
    }

    /// BREAK: remove `!djVocalsOff()` from `djEarlyExit`.
    func testWithTheVocalsOffTheSongRidesToTheEnd() async throws {
        let r = try earlyRig(["x1", "x2"])
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.seq.setStemLockForTesting(StemLockState(enabled: true, stemsOn: true, muted: [StemPart.vocals.stemName]))
        r.seq.applyDJSoundEnd()
        XCTAssertNil(r.seq.djExitSeconds)
        XCTAssertNil(r.dsp.djSoundEnd)
    }

    func testHistoryKeepsThatASongWasLeftEarly() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djcut-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let history = PlayHistoryStore(fileURL: url)
        let event = try XCTUnwrap(history.record(songId: "x1", context: .browser))
        history.markDJCut(eventId: event.id)
        XCTAssertNil(history.events.first?.wasSkipped)
        XCTAssertEqual(try JSONDecoder().decode(PlayHistoryStore.PlayEvent.self,
                                                from: JSONEncoder().encode(history.events[0])).djCut, true)
    }
}

// MARK: - Reading the room (np-dj-vibe §1.2)

extension DJModeTests {
    private func roomController() -> SmartShuffleController {
        let c = SmartShuffleController()
        c.trackLookup = { SmartShuffle.Track(songId: $0, artistKeys: [$0.hasPrefix("w") ? "liked" : $0]) }
        return c
    }

    private func exits(left: Double, dj: Bool?, planned: Bool?) throws -> PerformanceStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-room-perf-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        for _ in 0..<8 {
            var p = PerformancePlay(id: UUID().uuidString, songId: "old", baseSongId: "old", startedAt: 0,
                                    sessionId: "x", endReason: .skipped, events: [], heard: [],
                                    transition: TransitionRecord(kind: .skip, atMs: 0, secondsLeft: left,
                                                                 settingsAtExit: .neutral))
            (p.djMode, p.djExitPlanned) = (dj, planned)
            store.add(p)
        }
        return store
    }

    /// BREAK: in `djRoomChanged`, call `djReplan(reason: "room")` instead of scheduling it.
    func testABurstMidBlendIsOneReplanThatTouchesNothingUnderWay() async throws {
        SetlistPlayer.djReplanDebounceSeconds = 0.05
        let ids = ["p", "q", "u", "w1", "s1", "s2", "w2", "w3"]
        let r = try albumRig(side: ["s1", "s2"], songSeconds: 8, singles: ids.filter { !$0.hasPrefix("s") })
        r.seq.djTimings = { DJMode.Timings(lead: 3, fade: 2.5, glide: 0.3) }
        let smart = roomController()
        r.seq.smartShuffle = smart
        var items = ids.map(item)
        items[2].djUserNext = true
        try await startDJ(r, ids, items: items)
        await waitUntil("blending into q", timeout: 14) { r.seq.index == 1 && r.dsp.djTransitioning }
        let before = r.seq.queue.map(\.id)
        let slots = ["u", "s1", "s2"].map { before.firstIndex(of: $0) }
        let loaded = r.dsp.loadedSongId
        let replans = r.seq.djRoomReplanCount
        for id in ["w1", "w2", "w3"] {
            smart.noteOutcome(songId: id, fraction: 0.1, skipped: true)
            r.seq.djRoomChanged()
        }
        r.dsp.setVolume(0.8)
        r.dsp.setVolume(0.7)
        XCTAssertEqual(r.seq.djReadRoom()?.lowersAtMs.count, 1, "the Gain is read")
        await waitUntil("the re-plan") { r.seq.djRoomReplanCount > replans }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(r.seq.djRoomReplanCount, replans + 1)
        XCTAssertEqual(r.seq.index, 1)
        XCTAssertEqual(r.dsp.loadedSongId, loaded)
        XCTAssertTrue(r.dsp.djTransitioning)
        let after = r.seq.queue.map(\.id)
        XCTAssertEqual(Array(after.prefix(2)), ["p", "q"])
        XCTAssertEqual(["u", "s1", "s2"].map { after.firstIndex(of: $0) }, slots)
    }

    /// BREAK: delete `guard djModeSettings().readRoom else { return }` in `djRoomChanged`.
    func testSwitchOffIgnoresSkipsTurnsAndStoredExits() async throws {
        SetlistPlayer.djReplanDebounceSeconds = 0.05
        let ids = ["x1", "x2", "w1", "w2", "w3", "x3"]
        func run(signals: Bool) async throws -> (order: [String], exit: Double?, replans: Int) {
            let r = try earlyRig(ids)
            var cfg = r.seq.djModeSettings()
            cfg.readRoom = false
            r.seq.djModeSettings = { cfg }
            r.seq.djSongFacts = { id in
                var f = DJMode.SongFacts()
                f.bpm = id.hasPrefix("w") ? 128 : 90
                return f
            }
            let smart = roomController()
            r.seq.smartShuffle = smart
            if signals { r.seq.performance = try exits(left: 12, dj: nil, planned: nil) }
            try await startDJ(r, ids)
            await waitUntil("the exit is planned") { r.seq.djExitSeconds != nil }
            if signals {
                smart.noteOutcome(songId: "w1", fraction: 0.1, skipped: true)
                smart.noteOutcome(songId: "w2", fraction: 0.1, skipped: true)
                r.seq.djRoomChanged()
                r.seq.djNoteVolume(delta: -0.2)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            r.seq.djReplan(reason: "test")
            let out = (r.seq.queue.map(\.id), r.seq.djExitSeconds, r.seq.djRoomReplanCount)
            r.seq.stop()
            r.dsp.disengage()
            return out
        }
        let plain = try await run(signals: false)
        let noisy = try await run(signals: true)
        XCTAssertEqual(noisy.order, plain.order)
        XCTAssertEqual(noisy.exit, plain.exit)
        XCTAssertEqual(noisy.replans, 0)
    }

    /// BREAK: pass `habitSeconds: nil` to `RidePlanner.exit` in `djEarlyExit`.
    func testTheListenersOwnExitsMoveTheExit() async throws {
        let cases: [(dj: Bool?, planned: Bool?, exit: Double)] = [
            (nil, nil, 50), (true, false, 50), (true, true, 38), (true, nil, 38),
        ]
        for c in cases {
            let r = try earlyRig(["x1", "x2"])
            r.seq.performance = try exits(left: 12, dj: c.dj, planned: c.planned)
            try await startDJ(r, ["x1", "x2"])
            await waitUntil("exit \(c.exit)") { r.seq.djExitSeconds == c.exit }
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// BREAK: delete the `performanceNoteDJ()` line inside `djEarlyExit`.
    func testAPlayWithAPlannedExitSaysSo() async throws {
        let r = try earlyRig(["x1", "x2"])
        let store = try exits(left: 12, dj: true, planned: true)
        r.seq.performance = store
        try await startDJ(r, ["x1", "x2"])
        await waitUntil("the exit is planned") { r.seq.djExitSeconds == 38 }
        r.seq.skipNext()
        await waitUntil("x1 stored") { store.plays.contains { $0.baseSongId == "x1" } }
        XCTAssertEqual(store.plays.first { $0.baseSongId == "x1" }?.djExitPlanned, true)
    }
}
