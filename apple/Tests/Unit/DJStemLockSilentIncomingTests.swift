import AVFoundation
import XCTest
@testable import PocketDJ

/// THE SILENT INCOMING (fix/dj-fade-silent-no-stems — field 2026-12-15 01:25, diag ios-3712BFDE):
/// a DJ fade from a stem-locked outgoing into a song with no stems. The incoming's card ran,
/// the DSP said playing at full gain, and nothing sounded until ⏸ ▶.
///
/// The main voice (`player`) is re-connected at every track's file format (`engage`). That
/// reconnect lands on the render thread LATER, so in the same turn the node's `lastRenderTime`
/// is still on its OLD format's timeline (48 kHz rip) while it will render on the new one
/// (44.1 kHz). `StemSync.startTogether` took the node's own stale clock first and started it
/// with `play(at:)` on a SAMPLE time of the old timeline — which, read on the new timeline, lies
/// engine-uptime × (1 − 44.1/48) in the future: minutes of silence after half an hour of
/// playback, while `isPlaying` stayed true and the card ran off the host-time anchor.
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
            outgoingBeat: .init(bpm: 120), incoming: .init(songId: "B", url: b, startMs: nil, lengthMs: nil,
                                                           release: nil, beat: .init(bpm: 120), levelDb: 0))
    }

    /// The field sequence on the DSP, as `SetlistPlayer` drives it: the outgoing (a high-rate
    /// rip) goes onto its stems at the top (Stem Lock — the main voice barely renders), plays on
    /// the stems a while, then the DJ fade: the host's control reset at the fade start, the
    /// incoming (a 44.1 kHz rip with NO stems) engaged on the main voice, the Stem Lock carry
    /// refused. Returns the wall seconds from the incoming's start until its main voice renders.
    private func fadeIntoNoStems(outgoingRate: Double, stemsLocked: Bool = true) async throws -> Double {
        let song = "pdj_djsl_out"
        var stems: [String: URL] = [:]
        for n in MixEngine.stemNames { stems[n] = try wav(12, hz: 440, sampleRate: 44_100) }
        let a = try wav(12, hz: 440, sampleRate: outgoingRate), b = try wav(6, hz: 660, sampleRate: 44_100)
        let d = NowPlayingDSP(burns: makeBurns())
        d.profileStemResolve = { $0 == song ? stems : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 0, songId: song, play: true)
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        if stemsLocked {
            XCTAssertTrue(d.applyStemMode(true))
            await waitUntil("the outgoing on its stems") { d.stemsOnAir && d.stemNodesPlayingForTesting() && !d.mainNodePlayingForTesting() }
        }
        // Engine uptime is what the stale clock's error scales with — let it build a few seconds.
        await waitUntil("the outgoing well under way", timeout: 12) { d.currentTime > 6 }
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

    /// The field case: 48 kHz stem-locked outgoing → 44.1 kHz incoming with no stems.
    func testFadeFromStemLockedOutgoingIntoNoStemsSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 48_000)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }

    /// The same clock hazard with a bigger rate step (96 kHz → 44.1 kHz) — the error is
    /// uptime × (1 − 44.1/96), so a few seconds of uptime already make it seconds of silence.
    func testFadeFromHighRateStemLockedOutgoingSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 96_000)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }

    /// No stems anywhere: a full-mix outgoing at another rate mixes into the incoming at once too
    /// (the hazard is the main voice's re-format, not the stems themselves).
    func testFadeFromFullMixOutgoingAtAnotherRateSoundsAtOnce() async throws {
        let late = try await fadeIntoNoStems(outgoingRate: 96_000, stemsLocked: false)
        XCTAssertLessThan(late, 0.5, "the incoming starts at its start lead, not seconds later")
    }
}
