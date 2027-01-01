import XCTest
import AVFoundation
@testable import PocketDJ

/// SCRATCH FX — the engine seams (`NowPlayingDSP` platter, `MixEngine` deck). Real-graph tests skip on a
/// host with no audio device (`isReady`), like the rest of the suite. The AUDIBLE result — feel, latency,
/// the release cross — needs a device; the kernel maths is covered by `ScratchKernelTests`.
@MainActor
final class ScratchEngineTests: XCTestCase {

    // MARK: Fixtures

    private func makeSineWAV(seconds: Double, sr: Double = 44_100) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scratch-\(UUID().uuidString).wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let frames = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData!
        for c in 0..<2 { for i in 0..<Int(frames) { ch[c][i] = Float(sin(2 * .pi * 440 * Double(i) / sr)) * 0.2 } }
        try file.write(from: buf)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeDSP() throws -> NowPlayingDSP { NowPlayingDSP(burns: try MixBurnFixture.burnStore()) }

    private func makeMix() throws -> MixEngine { MixEngine(burns: try MixBurnFixture.burnStore()) }

    private func meta(_ id: String) -> MixEngine.LoadedTrack {
        MixEngine.LoadedTrack(songId: id, title: "T-\(id)", artist: "A", bpm: 120, camelot: nil, key: nil, albumId: nil)
    }

    private func wait(_ what: String, timeout: Double = 5, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: Now Playing platter

    func testPlatterScratchLandsPlaybackAtTheHeadAndFiresNoEnd() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 3, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        XCTAssertTrue(d.isScratching)
        await wait("scratch armed") { d.scratchHead != nil }
        XCTAssertTrue(d.scratchVoiceActiveForTesting)
        d.scratchMove(deltaSeconds: 1.5)                       // forward 1.5 s
        await wait("head catches the finger") { abs((d.scratchHead ?? 0) - 4.5) < 0.1 }
        d.scratchMove(deltaSeconds: -1.0)                      // …and back (reverse): 2.0 s
        await wait("head reverses") { abs((d.scratchHead ?? 0) - 2.0) < 0.1 }
        XCTAssertLessThanOrEqual(d.scratchPeakRateForTesting, ScratchKernel.maxRate + 1e-9)
        let head = d.scratchHead ?? -1
        XCTAssertEqual(d.currentTime, head, accuracy: 0.001, "the playhead IS the head while scratching")
        d.endScratch()
        await wait("scratch lands") { !d.isScratching }
        XCTAssertFalse(d.scratchVoiceActiveForTesting)
        XCTAssertTrue(d.isPlaying, "lift resumes playback")
        XCTAssertEqual(d.currentTime, head, accuracy: 0.6, "plays on from the scratch head")
        XCTAssertGreaterThan(d.currentTime, head - 0.05)
        XCTAssertEqual(ended, 0, "stopping the voices must not fake a natural end")
        d.disengage()
    }

    func testPausedDeckStaysPausedAtTheHead() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 4, songId: "x", play: false, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 2)
        await wait("head") { abs((d.scratchHead ?? 0) - 6) < 0.1 }
        d.endScratch()
        await wait("parked") { !d.isScratching }
        XCTAssertFalse(d.isPlaying, "a paused deck stays paused")
        XCTAssertEqual(d.currentTime, 6, accuracy: 0.15, "parked where the record was left")
        d.disengage()
    }

    func testLiftBeforeTheWindowIsReadyChangesNothing() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 3, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        d.endScratch()                                         // same turn: nothing armed yet
        XCTAssertFalse(d.isScratching)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(d.scratchVoiceActiveForTesting, "a cancelled arm never goes live")
        XCTAssertNil(d.scratchHead)
        XCTAssertTrue(d.isPlaying)
        d.disengage()
    }

    func testDisengageMidScratchIsClean() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 3, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 1)
        let pos = d.disengage()
        XCTAssertFalse(d.isScratching)
        XCTAssertFalse(d.scratchVoiceActiveForTesting)
        XCTAssertNil(d.scratchHead)
        XCTAssertGreaterThanOrEqual(pos, 3)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(ended, 0)
        // A late finger event after the engagement is gone is harmless.
        d.scratchMove(deltaSeconds: 2); d.endScratch()
        XCTAssertFalse(d.isScratching)
    }

    func testPauseMidScratchParksAtTheHead() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 3, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 2)
        await wait("head") { abs((d.scratchHead ?? 0) - 5) < 0.1 }
        let head = d.scratchHead ?? -1
        d.pause()
        XCTAssertFalse(d.isScratching)
        XCTAssertFalse(d.isPlaying)
        XCTAssertEqual(d.currentTime, head, accuracy: 0.05)
        d.disengage()
    }

    func testSeekMidScratchEndsItAtTheRequestedSpot() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 3, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.seek(toSongSeconds: 8)
        XCTAssertFalse(d.isScratching)
        XCTAssertFalse(d.scratchVoiceActiveForTesting)
        XCTAssertTrue(d.isPlaying)
        d.disengage()
    }

    func testScratchWithMutedStemsDeclines() async throws {
        let id = "pdj_scratchstems"
        var urls: [String: URL] = [:]
        for n in MixEngine.stemNames { urls[n] = try makeSineWAV(seconds: 6) }
        let d = try makeDSP()
        d.profileStemResolve = { $0 == id ? urls : nil }
        let url = try makeSineWAV(seconds: 6)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 1, songId: id, play: true, stemKey: id ?? "")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.setStemMode(true))
        await wait("stems on air") { d.stemsOnAir && d.stemHandover == nil }
        d.toggleStemMute("vocals")
        XCTAssertFalse(d.beginScratch(), "the scratch buffer is the full mix — a muted stem would be ignored")
        XCTAssertEqual(d.lastScratchDecline, "stems-muted")
        XCTAssertFalse(d.isScratching)
        d.toggleStemMute("vocals")                             // un-mute: all four on = the full mix
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.endScratch()
        await wait("landed") { !d.isScratching }
        d.disengage()
    }

    /// A release that lands at (or within the start lead of) the song's end ENDS the track: `onReachedEnd` fires once so the
    /// set advances, instead of parking paused at the end in silence.
    func testReleaseNearTheEndOfTheSongReportsTheEnd() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 6, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 8)                          // the target clamps to the song's end
        await wait("head reaches the end") { (d.scratchHead ?? 0) > 9.97 }
        d.endScratch()
        await wait("the end is reported") { ended >= 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(ended, 1, "exactly one natural end")
        XCTAssertFalse(d.isPlaying)
        d.disengage()
    }

    /// ▶ (lock screen / headset / CarPlay) while a paused deck is held under the finger ends the scratch at the head; the song
    /// then plays for real (it must not start silently under the scratch and be left audibly playing while "paused").
    func testResumeMidPausedScratchCancelsIt() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 4, songId: "x", play: false, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 2)
        await wait("head") { abs((d.scratchHead ?? 0) - 6) < 0.1 }
        d.resume()
        XCTAssertFalse(d.isScratching, "resume ends the scratch")
        XCTAssertFalse(d.scratchVoiceActiveForTesting)
        XCTAssertTrue(d.isPlaying)
        XCTAssertEqual(d.currentTime, 6, accuracy: 0.4, "plays from the scratch head")
        d.endScratch()                                           // the late lift is harmless
        XCTAssertTrue(d.isPlaying, "a lift after the cancel must not park a playing deck")
        d.disengage()
    }

    /// "Lift and re-touch to scratch more": a touch landing during the previous release takes the record back.
    func testReTouchDuringTheReleaseTakesTheRecordBack() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 20)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 10, songId: "x", play: true, stemKey: "x")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 1.0)
        await wait("head") { abs((d.scratchHead ?? 0) - 11) < 0.1 }
        d.endScratch()
        try await Task.sleep(nanoseconds: 60_000_000)            // mid spin-up
        XCTAssertTrue(d.isScratching, "the release is still running")
        XCTAssertTrue(d.beginScratch(), "the re-touch is accepted, not refused")
        XCTAssertNil(d.lastScratchDecline)
        let h0 = d.scratchHead ?? -1
        d.scratchMove(deltaSeconds: -1.5)
        await wait("second stroke moves the audio") { (d.scratchHead ?? 99) < h0 - 1.0 }
        d.endScratch()
        await wait("lands") { !d.isScratching }
        XCTAssertTrue(d.isPlaying)
        XCTAssertFalse(d.scratchVoiceActiveForTesting)
        d.disengage()
    }

    /// Scratching a paused deck after the DSP was disengaged once (disengage stops the engine): the scratch must still sound and
    /// move the head (the engine is started by the scratch itself).
    func testPausedScratchAfterADisengageStillMovesTheHead() async throws {
        let d = try makeDSP()
        let url = try makeSineWAV(seconds: 10)
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 2, songId: "a", play: true, stemKey: "a")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        d.disengage()                                            // engine.stop()
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 4, songId: "b", play: false, stemKey: "b")
        XCTAssertTrue(d.beginScratch())
        await wait("armed") { d.scratchHead != nil }
        d.scratchMove(deltaSeconds: 2)
        await wait("the render thread pulls the scratch (head follows the finger)") { abs((d.scratchHead ?? 0) - 6) < 0.15 }
        d.endScratch()
        await wait("parked") { !d.isScratching }
        XCTAssertFalse(d.isPlaying)
        XCTAssertEqual(d.currentTime, 6, accuracy: 0.2)
        d.disengage()
    }

    func testBeginIsDeclinedWhenNothingIsEngaged() throws {
        let d = try makeDSP()
        XCTAssertFalse(d.beginScratch())
        XCTAssertEqual(d.lastScratchDecline, "not-engaged")
        d.scratchMove(deltaSeconds: 1); d.endScratch(); d.cancelScratch()   // all inert
        XCTAssertFalse(d.isScratching)
    }

    // MARK: Mix deck

    func testMixScratchThenReleaseRecordsOneSeekAndKeepsPlaying() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 10)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.play(.a)
        try await Task.sleep(nanoseconds: 200_000_000)
        var kinds: [String] = []
        e.gestureTap = { kinds.append($0.kind) }
        XCTAssertTrue(e.beginScratch(.a))
        XCTAssertTrue(e.isScratching(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        let start = e.scratchHeadForTesting(.a) ?? 0
        e.scratchMove(.a, deltaSeconds: 1.0)
        await wait("head moves") { abs((e.scratchHeadForTesting(.a) ?? 0) - (start + 1.0)) < 0.1 }
        try await Task.sleep(nanoseconds: 250_000_000)           // the ~10 Hz tick refreshes the playhead
        XCTAssertEqual(e.position(.a), e.scratchHeadForTesting(.a) ?? -1, accuracy: 0.2)
        let head = e.scratchHeadForTesting(.a) ?? -1
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        XCTAssertEqual(kinds.filter { $0 == MixEventKind.seek.rawValue }.count, 1, "one .seek for the whole gesture")
        XCTAssertTrue(e.isPlaying(.a))
        XCTAssertEqual(e.position(.a), head, accuracy: 0.6)
        XCTAssertFalse(e.scratchVoices[.a]?.isActive ?? true)
        e.clearDeck(.a)
    }

    func testMixScratchOnAPausedDeckStaysPaused() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 10)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 4)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: -2)
        await wait("head") { abs((e.scratchHeadForTesting(.a) ?? 0) - 2) < 0.1 }
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        XCTAssertFalse(e.isPlaying(.a))
        XCTAssertEqual(e.position(.a), 2, accuracy: 0.15)
        e.clearDeck(.a)
    }

    func testMixScratchOnALoopedDeckReAnchorsTheLoop() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 20)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 5)
        e.play(.a)
        e.setLoop(.a, on: true)
        guard let before = e.loopWindow(.a) else { return XCTFail("loop should arm") }
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: 8)                      // well outside the old window
        await wait("head") { abs((e.scratchHeadForTesting(.a) ?? 0) - 13) < 0.2 }
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        XCTAssertTrue(e.loopOn(.a))
        guard let after = e.loopWindow(.a) else { return XCTFail("loop survives the scratch") }
        XCTAssertGreaterThan(after.start, before.end - 0.001, "the loop moved to where the record was dropped")
        e.clearDeck(.a)
    }

    /// A re-touch during the release takes the deck's record back (Mix twin).
    func testMixReTouchDuringTheReleaseTakesTheRecordBack() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 20)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 10)
        e.play(.a)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: 1)
        await wait("head") { abs((e.scratchHeadForTesting(.a) ?? 0) - 11) < 0.15 }
        e.endScratch(.a)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(e.beginScratch(.a), "re-touch mid-release is accepted")
        XCTAssertTrue(e.isScratching(.a))
        let h0 = e.scratchHeadForTesting(.a) ?? -1
        e.scratchMove(.a, deltaSeconds: -1.5)
        await wait("second stroke") { (e.scratchHeadForTesting(.a) ?? 99) < h0 - 1.0 }
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        XCTAssertTrue(e.isPlaying(.a))
        e.clearDeck(.a)
    }

    /// A paused deck on a never-started engine (inert restore / arbiter pause): the scratch starts the engine, so it sounds.
    func testMixScratchOnAPausedDeckStartsAStoppedEngine() async throws {
        let e = try makeMix()
        e.ensureEngine(startNow: false)                          // built, NOT running
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 10)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 4)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: 2)
        await wait("the head follows the finger (the sink is being pulled)") { abs((e.scratchHeadForTesting(.a) ?? 0) - 6) < 0.15 }
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        XCTAssertEqual(e.position(.a), 6, accuracy: 0.2)
        e.clearDeck(.a)
    }

    /// Auto-DJ's `restart(incoming)` must not be swallowed by a scratch on that cued deck.
    func testMixRestartMidScratchEndsItAndRewinds() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 10)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 5)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.restart(.a)
        XCTAssertFalse(e.isScratching(.a))
        XCTAssertFalse(e.scratchVoices[.a]?.isActive ?? true)
        XCTAssertEqual(e.position(.a), 0, accuracy: 0.01)
        e.clearDeck(.a)
    }

    func testMixScratchDeclinesWhenNothingLoaded() throws {
        let e = try makeMix()
        XCTAssertFalse(e.beginScratch(.a))
        e.scratchMove(.a, deltaSeconds: 1); e.endScratch(.a)
        XCTAssertFalse(e.isScratching(.a))
    }

    func testMixPauseMidScratchParksAtTheHead() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 10)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.seek(.a, toSeconds: 2)
        e.play(.a)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: 3)
        await wait("head") { abs((e.scratchHeadForTesting(.a) ?? 0) - 5) < 0.2 }
        let head = e.scratchHeadForTesting(.a) ?? -1
        e.pause(.a)
        XCTAssertFalse(e.isScratching(.a))
        XCTAssertFalse(e.isPlaying(.a))
        XCTAssertEqual(e.position(.a), head, accuracy: 0.05)
        // A later ▶ resumes from the head, not from the pre-scratch spot.
        e.play(.a)
        XCTAssertTrue(e.isPlaying(.a))
        XCTAssertGreaterThan(e.position(.a), 4.5)
        e.clearDeck(.a)
    }

    /// After the release lands, the deck's own signal is continuous (no dead-air hole from the cross).
    func testMixDeckSignalIsContinuousAfterRelease() async throws {
        let e = try makeMix()
        e.ensureEngine()
        try XCTSkipUnless(e.isReady, "no audio device on this test host")
        let url = try makeSineWAV(seconds: 12)
        e.loadFile(url, release: nil, startMs: nil, meta: meta("a"), on: .a)
        e.play(.a)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(e.beginScratch(.a))
        await wait("armed") { e.scratchLiveForTesting(.a) }
        e.scratchMove(.a, deltaSeconds: 1)
        try await Task.sleep(nanoseconds: 200_000_000)
        e.endScratch(.a)
        await wait("landed") { !e.isScratching(.a) }
        // NOTE: the capture tap sits BEFORE the scratch source (it records the normal voices only), so it can't see the
        // scratch -> voices hand-over itself. The hand-over's timing is covered by `ScratchModelTests.testLandingLead…`
        // (the maths) and needs a device for the audible check; this guards the steady playback the cross hands over to.
        let cap = e.captureForTesting(.a)
        cap.start()
        try await Task.sleep(nanoseconds: 400_000_000)
        let samples = cap.stop()
        XCTAssertGreaterThan(samples.count, 10_000, "the capture tap ran")
        var run = 0, longest = 0
        for s in samples.dropFirst(4_410) { if abs(s) < 1e-7 { run += 1; longest = max(longest, run) } else { run = 0 } }
        XCTAssertLessThanOrEqual(longest, 88, "≤ 2 ms of silence in the deck's own signal after the release")
        e.clearDeck(.a)
    }

    // MARK: The voice itself (fill → arm → render), no engine

    func testVoiceFillArmRenderEndToEnd() async throws {
        let url = try makeSineWAV(seconds: 30)            // 440 Hz, 0.2 amplitude
        let voice = ScratchVoice()
        let silent0 = voice.renderForTesting(frames: 256)
        XCTAssertTrue(silent0.silent, "an unarmed voice renders silence (isSilence)")
        XCTAssertEqual(silent0.left.map(abs).max(), 0)

        await voice.quiesce(engineRunning: false)
        let file = try AVAudioFile(forReading: url)
        let fill = await voice.fill(url: url, centerFrame: 15 * 44_100, sliceStart: 0, sliceEnd: file.length, frontier: nil)
        let got = try XCTUnwrap(fill)
        XCTAssertEqual(got.srcRate, 44_100)
        XCTAssertEqual(Double(got.frames) / 44_100, 24, accuracy: 0.01, "±12 s around the playhead")
        XCTAssertEqual(got.bufferStart, 3, accuracy: 1e-6, "window starts 12 s before 15 s")
        let window = try XCTUnwrap(voice.arm(got, headSeconds: 15, songLength: 30))
        XCTAssertEqual(window.lowerBound, 3, accuracy: 1e-3)
        XCTAssertEqual(window.upperBound, 27, accuracy: 0.01)
        XCTAssertTrue(voice.isActive)

        // Finger still: silent.
        voice.target = 15
        var b = voice.renderForTesting(frames: 512)
        XCTAssertEqual(b.left.map(abs).max() ?? 1, 0, accuracy: 1e-9, "a held record is silent")
        // Drag forward: audible, at the sine's amplitude, head advances.
        voice.target = 18
        var peak: Float = 0
        for _ in 0..<40 { b = voice.renderForTesting(frames: 512); peak = max(peak, b.left.map(abs).max() ?? 0) }
        XCTAssertGreaterThan(peak, 0.1)
        XCTAssertLessThan(peak, 0.21, "no gain surprises")
        XCTAssertGreaterThan(voice.head, 15.2)
        // Reverse.
        voice.target = 10
        for _ in 0..<80 { _ = voice.renderForTesting(frames: 512) }
        XCTAssertLessThan(voice.head, 14)
        XCTAssertLessThanOrEqual(voice.peakAbsRate, ScratchKernel.maxRate + 1e-9)
        // Release plays on at 1×, then disarm silences.
        voice.mode = .release
        for _ in 0..<20 { _ = voice.renderForTesting(frames: 512) }     // the 120 ms spin-up
        XCTAssertEqual(voice.currentRate, 1.0, accuracy: 0.01)
        let before = voice.head
        for _ in 0..<86 { _ = voice.renderForTesting(frames: 512) }     // ≈ 1 s at 1×
        XCTAssertEqual(voice.head - before, 86 * 512 / 44_100.0, accuracy: 0.01)
        voice.disarm()
        XCTAssertTrue(voice.renderForTesting(frames: 256).silent)
    }

    /// `freeIfIdle` (the memory-warning observer) must not free buffers a render callback that loaded `active == true` just before
    /// `disarm()` may still be reading: it waits for the render thread to acknowledge the latest generation.
    func testFreeIfIdleWaitsForTheRenderThreadToLetGo() async throws {
        let url = try makeSineWAV(seconds: 30)
        let voice = ScratchVoice()
        await voice.quiesce(engineRunning: false)
        let file = try AVAudioFile(forReading: url)
        let fill = await voice.fill(url: url, centerFrame: 15 * 44_100, sliceStart: 0, sliceEnd: file.length, frontier: nil)
        _ = voice.arm(try XCTUnwrap(fill), headSeconds: 15, songLength: 30)
        _ = voice.renderForTesting(frames: 256)
        voice.disarm()                                           // main thread done; the render thread has NOT acknowledged yet
        voice.freeIfIdle()
        XCTAssertTrue(voice.hasBuffer, "a possibly in-flight render callback keeps the buffer alive")
        _ = voice.renderForTesting(frames: 256)                  // the next callback sees the new generation
        voice.freeIfIdle()
        XCTAssertFalse(voice.hasBuffer, "once acknowledged, idle memory is returned")
    }

    func testFillClampsToTheSliceAndTheFrontier() async throws {
        let url = try makeSineWAV(seconds: 20)
        let voice = ScratchVoice()
        let sr = 44_100
        // Song slice = file seconds 5…15; playhead 1 s into it.
        let a = await voice.fill(url: url, centerFrame: AVAudioFramePosition(6 * sr), sliceStart: AVAudioFramePosition(5 * sr),
                                 sliceEnd: AVAudioFramePosition(15 * sr), frontier: nil)
        let fa = try XCTUnwrap(a)
        XCTAssertEqual(fa.bufferStart, 0, accuracy: 1e-6, "can't read before the song's own start")
        XCTAssertEqual(Double(fa.frames) / Double(sr), 10, accuracy: 0.01, "can't read past the song's own end")
        // A growing file: the frontier caps the window (never decode bytes that haven't landed).
        let b = await voice.fill(url: url, centerFrame: AVAudioFramePosition(6 * sr), sliceStart: AVAudioFramePosition(5 * sr),
                                 sliceEnd: AVAudioFramePosition(15 * sr), frontier: AVAudioFramePosition(8 * sr))
        XCTAssertEqual(Double(try XCTUnwrap(b).frames) / Double(sr), 3, accuracy: 0.01)
        // Nothing readable (frontier behind the playhead) declines.
        let c = await voice.fill(url: url, centerFrame: AVAudioFramePosition(6 * sr), sliceStart: AVAudioFramePosition(5 * sr),
                                 sliceEnd: AVAudioFramePosition(15 * sr), frontier: AVAudioFramePosition(5 * sr))
        XCTAssertNil(c)
    }
}
