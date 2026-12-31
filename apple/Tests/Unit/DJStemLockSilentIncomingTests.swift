import AVFoundation
import XCTest
@testable import PocketDJ

/// THE SILENT INCOMING (fix/dj-fade-silent-no-stems — field 2026-12-15 01:25, diag ios-3712BFDE):
/// a DJ fade from a stem-locked outgoing into a song with no stems. The incoming's card ran,
/// the DSP said playing at full gain, and nothing sounded until ⏸ ▶.
///
/// Two separate facts about a player's `lastRenderTime` (both measured in the simulator):
///  • STALE THIS TURN — the hazard. `engage` re-connects the main voice at every track's file
///    format; on a running graph that lands on the render thread LATER, so in the same turn the
///    clock is still the OLD format's timeline (48 kHz rip) while the node will render on the
///    new one (44.1 kHz). A `play(at:)` SAMPLE time read off it lies, on the new timeline,
///    engine-uptime × (1 − 44.1/48) in the future: minutes of silence after half an hour of
///    playback, `isPlaying` true, the card running off the host-time anchor. Any main-voice
///    re-connect at a new rate can hit it (a race against the next render cycle); a stem-locked
///    outgoing is what made it show in the field.
///  • STICKY RATE LABEL — why the fix isn't a "trust check". After the re-connect HAS landed,
///    the clock's `sampleRate` still reads the node's FIRST format, so "label ≠ format" can't
///    tell "re-connect in flight" from "landed long ago"; rejecting on it stranded every
///    re-formatted node on a host time (`testReformattedGroupStillStartsOnOneFrame`).
/// The fix: the lone full-song voice always starts on a HOST time (`startTogether(...,
/// sampleAccurate: false)`, and the stems→full / DJ hand-back starts) — a single voice has
/// nothing to flam against. Stem groups keep their one-frame sample-time start.
/// Every wait polls the asserted condition (no fixed sleeps).
@MainActor
final class DJStemLockSilentIncomingTests: XCTestCase {

    private func waitUntil(_ message: String, timeout: TimeInterval = 8, _ predicate: () -> Bool) async {
        await StemAudioProbe.wait(timeout: timeout, until: predicate)
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    private func makeBurns() -> BurnStore {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djsl-burn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    private func wav(_ seconds: Double, hz: Double, sampleRate sr: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djsl-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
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

    private func spec(_ b: URL) -> NowPlayingDSP.DJTransition {
        let plan = AutoTransition.Plan(isGlide: true, preRollSeconds: 0.3, fadeSeconds: 0.4,
                                       postRollSeconds: 0.2, fadeRestore: nil)
        return NowPlayingDSP.DJTransition(
            plan: plan, outRate: 1, outPitch: 0, inRate: 1, inPitch: 0, texture: nil,
            outgoingBeat: .init(bpm: 120), incoming: .init(songId: "B", stemKey: "B", url: b, startMs: nil, lengthMs: nil,
                                                           release: nil, beat: .init(bpm: 120), levelDb: 0))
    }

    /// The field sequence on the DSP, as `SetlistPlayer` drives it: the outgoing (a high-rate
    /// rip) goes onto its stems at the top (Stem Lock — the main voice barely renders), plays on
    /// the stems a while, then the DJ fade: the host's control reset at the fade start, the
    /// incoming (a 44.1 kHz rip with NO stems) engaged on the main voice, the Stem Lock carry
    /// refused. Returns the wall seconds from the incoming's start until its main voice renders.
    private func fadeIntoNoStems(outgoingRate: Double, stemsLocked: Bool = true, playFor: Double = 6) async throws -> Double {
        let song = "pdj_djsl_out"
        var stems: [String: URL] = [:]
        for n in MixEngine.stemNames { stems[n] = try wav(playFor + 6, hz: 440, sampleRate: 44_100) }
        let a = try wav(playFor + 6, hz: 440, sampleRate: outgoingRate), b = try wav(6, hz: 660, sampleRate: 44_100)
        let d = NowPlayingDSP(burns: makeBurns())
        d.profileStemResolve = { $0 == song ? stems : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 0, songId: song, play: true, stemKey: song ?? "")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        if stemsLocked {
            XCTAssertTrue(d.applyStemMode(true))
            await waitUntil("the outgoing on its stems") { d.stemsOnAir && d.stemNodesPlayingForTesting() && !d.mainNodePlayingForTesting() }
        }
        // Engine uptime is what the stale clock's error scales with (uptime x (1 - new/old rate)).
        await waitUntil("the outgoing well under way", timeout: playFor + 8) { d.currentTime > playFor }
        var startedAt: Date?
        d.onDJFadeStart = { _ in d.resetControls(); return true }     // `djAdvanceAtFadeStart`
        d.onDJIncomingEngaged = { _, _, _ in                           // `djIncomingEngaged` → the Stem Lock carry
            startedAt = Date()
            d.applyCarriedStemControls(muted: [], volumes: [:])
            d.stemPartsRequired = Set(MixEngine.stemNames)
            XCTAssertFalse(d.applyStemMode(true), "the incoming has no stems: full mix, lock kept")
        }
        XCTAssertNil(d.beginDJTransition(spec(b)))
        await waitUntil("the fade started on the incoming") { startedAt != nil && d.loadedSongId == "B" }
        XCTAssertTrue(d.isPlaying)
        await waitUntil("the incoming's main voice renders", timeout: 6) { d.mainVoiceRenderingForTesting() }
        let late = Date().timeIntervalSince(startedAt ?? Date())
        // And it is really heard on the main chain once the tail has gone.
        await waitUntil("transition done") { d.djPhase == .idle }
        let cap = d.captureForTesting()
        cap.start()
        await StemAudioProbe.wait(timeout: 3) { cap.count > 22_050 }
        let y = cap.stop()
        XCTAssertGreaterThan(y.count, 22_050)
        XCTAssertLessThan(StemAudioProbe.longestSilence(y), 2_205, "the incoming SOUNDS on the main chain (no gap ≥ 50 ms)")
        return late
    }

    /// The field case: 48 kHz stem-locked outgoing → 44.1 kHz incoming with no stems. 20 s of
    /// uptime makes the stale clock's error ≈ 20 × (1 − 44.1/48) ≈ 1.6 s — well clear of the limit.
    func testFadeFromStemLockedOutgoingIntoNoStemsSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 48_000, playFor: 20)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }

    /// The same clock hazard with a bigger rate step (96 kHz → 44.1 kHz) — the error is
    /// uptime × (1 − 44.1/96), so a few seconds of uptime already make it seconds of silence.
    func testFadeFromHighRateStemLockedOutgoingSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 96_000)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }

    /// No stems anywhere: a full-mix outgoing at another rate mixes into the incoming at once too.
    /// The hazard is ANY re-connect of the main voice at a new rate on the running graph; in the
    /// simulator it only bit after a stem-locked outgoing (the main voice stopped early), but the
    /// fix doesn't depend on that.
    func testFadeFromFullMixOutgoingAtAnotherRateSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 96_000, stemsLocked: false)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }

    // MARK: - A re-formatted group keeps its one-frame start

    private func loopBuffer(_ sr: Double) throws -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sr)))
        buf.frameLength = AVAudioFrameCount(sr)
        return buf
    }

    /// The fix must not strand a node type: a stem GROUP re-connected at a new rate (canonical
    /// 44.1 kHz → a 48 kHz set) still starts on ONE frame, promptly, on its own clock — once the
    /// re-connect has landed. (STICKY RATE LABEL: the clock's rate keeps reading the first
    /// format, so a rate-label "trust" check — the first draft — put such groups on a host time:
    /// 1–2 frames apart, a flam. This test failed on it.)
    func testReformattedGroupStillStartsOnOneFrame() async throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(mixer, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!)
        let nodes = (0..<4).map { _ in AVAudioPlayerNode() }
        let canon = try loopBuffer(44_100), hi = try loopBuffer(48_000)
        for n in nodes { engine.attach(n); engine.connect(n, to: mixer, format: canon.format) }
        engine.prepare()
        do { try engine.start() } catch { throw XCTSkip("no audio device on this test host") }
        defer { engine.stop() }
        for n in nodes { n.scheduleBuffer(canon, at: nil, options: .loops, completionHandler: nil) }
        StemSync.startTogether(nodes, clocks: [mixer], lead: 0.05)
        await waitUntil("the canonical group renders") { nodes.allSatisfy { StemSync.startFrame(of: $0) != nil } }
        for n in nodes { n.stop(); engine.connect(n, to: mixer, format: hi.format) }
        await waitUntil("the re-connect landed (the group renders at 48 kHz)") {
            nodes.allSatisfy { $0.lastRenderTime?.isSampleTimeValid == true }
        }
        for round in 0..<4 {
            for n in nodes { n.stop(); n.scheduleBuffer(hi, at: nil, options: .loops, completionHandler: nil) }
            let t0 = Date()
            StemSync.startTogether(nodes, clocks: [mixer], lead: 0.05)
            await waitUntil("round \(round): every node started", timeout: 3) { nodes.allSatisfy { StemSync.startFrame(of: $0) != nil } }
            XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0, "round \(round): started at its lead, not later")
            let f = nodes.compactMap { StemSync.startFrame(of: $0) }
            XCTAssertEqual(f.count, 4)
            XCTAssertEqual((f.max() ?? 0) - (f.min() ?? 0), 0, "round \(round): one frame — \(f)")        }
    }

    // MARK: - The host-time path (`sampleAccurate: false`)

    /// `startTogether([node], clocks: [mixer], sampleAccurate: false)` starts the node on a HOST
    /// time and promptly even when its own clock is bogus — re-connected at a new rate in this
    /// very turn (STALE THIS TURN), the exact state the silent incoming started from.
    func testHostTimeStartIgnoresABogusOwnClock() async throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(mixer, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!)
        let node = AVAudioPlayerNode()
        let hi = try loopBuffer(96_000), canon = try loopBuffer(44_100)
        engine.attach(node)
        engine.connect(node, to: mixer, format: hi.format)
        engine.prepare()
        do { try engine.start() } catch { throw XCTSkip("no audio device on this test host") }
        defer { engine.stop() }
        node.scheduleBuffer(hi, at: nil, options: .loops, completionHandler: nil)
        node.play()
        // Uptime is what a bogus clock's error scales with — let the 96 kHz timeline run a while.
        await waitUntil("the 96 kHz node renders for a few seconds", timeout: 8) {
            (node.lastRenderTime.flatMap { node.playerTime(forNodeTime: $0) }?.sampleTime ?? 0) > 3 * 96_000
        }
        node.stop()
        engine.connect(node, to: mixer, format: canon.format)        // re-format, same turn as the start
        node.scheduleBuffer(canon, at: nil, options: .loops, completionHandler: nil)
        let t0 = Date()
        let start = StemSync.startTogether([node], clocks: [mixer], lead: 0.05, sampleAccurate: false)
        XCTAssertTrue(start.when.isHostTimeValid, "a host-time start")
        XCTAssertFalse(start.when.isSampleTimeValid, "never a sample time off any clock")
        let ahead = AVAudioTime.seconds(forHostTime: start.hostTime) - AVAudioTime.seconds(forHostTime: mach_absolute_time())
        XCTAssertLessThan(ahead, 0.5, "the start is the clock's lead out, not the bogus clock's future")
        await waitUntil("the node renders", timeout: 5) {
            (node.lastRenderTime.flatMap { node.playerTime(forNodeTime: $0) }?.sampleTime ?? -1) > 0
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5, "it sounds at its lead, not seconds later")
    }

    // MARK: - The jump-back (a 48 kHz song on a node first connected at 44.1 kHz)

    /// The mixer's sample time must not be read on a voice whose timeline runs at another rate
    /// behind the same rate label (STICKY RATE LABEL): the position is off by uptime × 8 %.
    func testPlayheadIgnoresTheMixersClockAfterAReformat() async throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)
        engine.connect(mixer, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!)
        let node = AVAudioPlayerNode()
        let canon = try loopBuffer(44_100), hi = try loopBuffer(48_000)
        engine.attach(node)
        engine.connect(node, to: mixer, format: canon.format)
        engine.prepare()
        do { try engine.start() } catch { throw XCTSkip("no audio device on this test host") }
        defer { engine.stop() }
        func played(_ sr: Double) -> Double {
            Double(node.lastRenderTime.flatMap { node.playerTime(forNodeTime: $0) }?.sampleTime ?? 0) / sr
        }
        node.scheduleBuffer(canon, at: nil, options: .loops, completionHandler: nil)
        node.play()
        await waitUntil("44.1 kHz renders a while (the error scales with uptime)", timeout: 10) { played(44_100) > 5 }
        node.stop()
        engine.connect(node, to: mixer, format: hi.format)
        node.scheduleBuffer(hi, at: nil, options: .loops, completionHandler: nil)
        let from = StemSync.startTogether([node], clocks: [mixer], lead: 0.05, sampleAccurate: false)
        await waitUntil("the 48 kHz voice under way") { played(48_000) > 1 }
        let start = try XCTUnwrap(StemSync.sampleStart(clocks: [mixer], lead: 0.1))
        let at = try XCTUnwrap(StemSync.voicePlayhead(node, sampleRate: 48_000, segmentStart: 0, rate: 1, at: start))
        let truth = AVAudioTime.seconds(forHostTime: start.hostTime) - AVAudioTime.seconds(forHostTime: from.hostTime)
        XCTAssertEqual(at, truth, accuracy: 0.12, "the voice's own position, not the mixer's clock read on it")
    }

    /// The same on the player: a 48 kHz song after a 44.1 kHz one hands over to the DJ tail where
    /// it is — the playhead never goes back.
    func testDJTailCarriesOnWhereTheSongIsAfterAFormatChange() async throws {
        let a = try wav(12, hz: 440, sampleRate: 44_100), b = try wav(20, hz: 440, sampleRate: 48_000)
        let c = try wav(6, hz: 660, sampleRate: 44_100)
        let d = NowPlayingDSP(burns: makeBurns())
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "pdj_first", play: true, stemKey: "pdj_first")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        await waitUntil("the first song a while in", timeout: 14) { d.currentTime > 8 }
        d.engage(url: b, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "pdj_second", play: true, stemKey: "pdj_second")
        await waitUntil("the 48 kHz song under way") { d.currentTime > 3 }
        d.onDJFadeStart = { _ in true }
        let before = d.currentTime
        XCTAssertNil(d.beginDJTransition(spec(c)))
        XCTAssertGreaterThan(d.currentTime, before - 0.05, "the tail starts where the song is")
        await waitUntil("the fade started") { d.loadedSongId == "B" }
    }
}
