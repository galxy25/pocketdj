import AVFoundation
import XCTest
@testable import PocketDJ

/// The Now Playing 3-band EQ (`NowPlayingDSP.setEqGain`): the Mix deck's bands on the Now Playing
/// chain, reset per track, carried by the FX Lock, and held by the DJ tail deck. The real-graph
/// tests skip only on a host with no audio device.
@MainActor
final class NowPlayingEQTests: XCTestCase {
    private var savedRamp = NowPlayingDSP.fxRampSeconds

    override func setUp() {
        super.setUp()
        savedRamp = NowPlayingDSP.fxRampSeconds
    }

    override func tearDown() {
        NowPlayingDSP.fxRampSeconds = savedRamp
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeBurns() -> BurnStore {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-npeq-burn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    private func wav(_ seconds: Double, hz: Double = 440, amplitude: Double = 0.1) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-npeq-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sr = 44_100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let frames = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for c in 0..<2 {
            for i in 0..<Int(frames) { buf.floatChannelData![c][i] = Float(amplitude * sin(2 * .pi * hz * Double(i) / sr)) }
        }
        try file.write(from: buf)
        return url
    }

    private func engage(_ d: NowPlayingDSP, _ url: URL, at: Double = 0) throws {
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: at, songId: "A", play: true, stemKey: "A")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
    }

    private func makeDSP() -> NowPlayingDSP {
        let d = NowPlayingDSP(burns: makeBurns())
        addTeardownBlock { @MainActor in d.disengage() }
        return d
    }

    private struct Rig { let rips: RipsStore; let seq: SetlistPlayer; let dsp: NowPlayingDSP }

    private func rig(_ ids: [String]) throws -> Rig {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        rips.setManifest(Dictionary(uniqueKeysWithValues: ids.map {
            ($0, RipsStore.ManifestEntry(key: "rips/\($0).mp3", source: "digital"))
        }))
        let burns = try MixBurnFixture.burnStore(ids: ids, rips: rips, lengths: Dictionary(uniqueKeysWithValues: ids.map { ($0, 12.0) }))
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let dsp = NowPlayingDSP(burns: burns)
        seq.dsp = dsp
        addTeardownBlock { @MainActor in seq.stop(); dsp.disengage() }
        return Rig(rips: rips, seq: seq, dsp: dsp)
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 5, _ predicate: () -> Bool) async {
        await StemAudioProbe.wait(timeout: timeout, until: predicate)
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    /// A song still starting has not built the audio engine yet, so asking `isReady` straight away
    /// would always skip. Give it time to come up; skip only on a host with no audio device.
    private func skipUnlessEngineComesUp(_ r: Rig) async throws {
        for _ in 0..<160 where !r.dsp.isReady { try await Task.sleep(nanoseconds: 50_000_000) }
        try XCTSkipUnless(r.dsp.isReady, "no audio device on this test host")
    }

    private func startEngaged(_ r: Rig, _ ids: [String]) async throws {
        r.seq.play(ids.map { SetlistPlayer.Item(id: $0, title: $0, artist: "A") })
        await waitUntil("\(ids[0]) playing") { r.rips.nowPlaying?.songId == ids[0] }
        r.seq.engageMix()
        try await skipUnlessEngineComesUp(r)
        XCTAssertTrue(r.seq.mixEngaged)
        if !r.dsp.isPlaying { r.dsp.resume() }
    }

    private func assertGains(_ gains: [Float]?, _ low: Float, _ mid: Float, _ high: Float,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let gains, gains.count == 3 else { return XCTFail("no 3-band EQ", file: file, line: line) }
        XCTAssertEqual(gains[0], low, accuracy: 1e-4, "low", file: file, line: line)
        XCTAssertEqual(gains[1], mid, accuracy: 1e-4, "mid", file: file, line: line)
        XCTAssertEqual(gains[2], high, accuracy: 1e-4, "high", file: file, line: line)
    }

    // MARK: - Model

    func testControlStateStartsFlatAndClamps() {
        let d = makeDSP()
        for b in MixEngine.EQBand.allCases { XCTAssertEqual(d.eqGain(b), 0) }
        XCTAssertNil(d.eqSettings)
        d.setEqGain(.low, 99)
        d.setEqGain(.mid, -99)
        d.setEqGain(.high, 4.5)
        XCTAssertEqual(d.eqGain(.low), MixEngine.eqRange.upperBound)
        XCTAssertEqual(d.eqGain(.mid), MixEngine.eqRange.lowerBound)
        XCTAssertEqual(d.eqSettings, ["low": 12, "mid": -12, "high": 4.5])
        d.resetControls()
        XCTAssertNil(d.eqSettings)
    }

    func testAnEQAloneMakesTheLockWantTheDSPAndOldSavesLoadFlat() throws {
        let eqOnly = FXLockState(enabled: true, eq: ["low": 3])
        XCTAssertTrue(eqOnly.wantsFX)
        XCTAssertFalse(FXLockState(enabled: false, eq: ["low": 3]).wantsFX)
        XCTAssertFalse(FXLockState(enabled: true, eq: ["low": 0]).wantsFX)
        XCTAssertEqual(eqOnly.logSummary, "fx=none eq=low:+3.0")
        XCTAssertEqual(try JSONDecoder().decode(FXLockState.self, from: JSONEncoder().encode(eqOnly)), eqOnly)
        let old = try JSONDecoder().decode(FXLockState.self,
                                           from: Data(#"{"enabled":true,"effects":{"reverb":{"on":true,"strength":0.4}}}"#.utf8))
        XCTAssertNil(old.eq)
        XCTAssertTrue(old.wantsFX)
        XCTAssertEqual(try JSONDecoder().decode(PerformanceSettings.self, from: Data(#"{"rate":1}"#.utf8)), .neutral)
    }

    // MARK: - The real node

    func testTheNodeHasTheMixDeckBandsFlatAndWired() throws {
        let d = makeDSP()
        try engage(d, try wav(8))
        XCTAssertTrue(d.eqIsWiredForTesting, "flanger → EQ → levelTrim")
        let bands = d.eqBandsForTesting
        XCTAssertEqual(bands.map(\.filterType), [.lowShelf, .parametric, .highShelf])
        XCTAssertEqual(bands.map(\.frequency), [320, 1000, 3200])
        XCTAssertEqual(bands[1].bandwidth, 1.0, accuracy: 1e-6)
        XCTAssertEqual(bands.map(\.bypass), [false, false, false])
        assertGains(d.eqBandGainsForTesting, 0, 0, 0)

        d.setEqGain(.low, 6); d.setEqGain(.mid, -3); d.setEqGain(.high, 40)
        assertGains(d.eqBandGainsForTesting, 6, -3, 12)
        d.resetControls()
        assertGains(d.eqBandGainsForTesting, 0, 0, 0)
    }

    func testOnlyListenerMovesAreReported() throws {
        let d = makeDSP()
        try engage(d, try wav(8))
        var moves: [ListenerMove] = []
        var userChanges = 0
        d.onListenerMove = { moves.append($0) }
        d.onUserEffectChange = { userChanges += 1 }
        d.setEqGain(.mid, 5)
        d.setEqGain(.mid, 5)
        XCTAssertEqual(moves, [ListenerMove(kind: .eq, param: "mid", value: 5, flag: nil)])
        XCTAssertEqual(userChanges, 2)
        d.applyCarriedEffects([:], eq: ["low": 2])
        d.resetControls()
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(userChanges, 2)
    }

    func testEQSurvivesAGraphRebuild() throws {
        NowPlayingDSP.fxRampSeconds = 0
        let d = makeDSP()
        let url = try wav(8)
        d.setEqGain(.low, 4)                      // before any graph exists
        try engage(d, url)
        assertGains(d.eqBandGainsForTesting, 4, 0, 0)
        d.setEqGain(.high, -6)
        d.rebuildAfterMediaReset()
        try engage(d, url)
        XCTAssertTrue(d.eqIsWiredForTesting)
        XCTAssertEqual(d.eqBandsForTesting.map(\.frequency), [320, 1000, 3200])
        assertGains(d.eqBandGainsForTesting, 4, 0, -6)
    }

    /// Measured on the samples leaving the EQ: flat passes the song, the low shelf moves an 80 Hz
    /// tone both ways, the high shelf leaves it alone.
    func testTheBandsAreAudible() async throws {
        let d = makeDSP()
        try engage(d, try wav(30, hz: 80))
        let cap = d.captureEQOutputForTesting()
        func level() async -> Double {
            try? await Task.sleep(nanoseconds: 400_000_000)
            cap.start()
            await StemAudioProbe.capture(cap, atLeast: 0.5)
            let x = cap.stop()
            return (x.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, x.count))).squareRoot()
        }
        let flat = await level()
        XCTAssertEqual(flat, 0.1 / 2.0.squareRoot(), accuracy: 0.01, "0 dB everywhere is transparent")
        d.setEqGain(.low, 12)
        let boosted = await level()
        XCTAssertGreaterThan(boosted / flat, 2.8)
        d.setEqGain(.low, -12)
        let cut = await level()
        XCTAssertLessThan(cut / flat, 0.4)
        d.setEqGain(.low, 0); d.setEqGain(.high, 12)
        let high = await level()
        XCTAssertEqual(high / flat, 1, accuracy: 0.1)
    }

    // MARK: - Track changes + FX Lock

    func testEQResetsOnATrackChangeWithoutTheLock() async throws {
        let r = try rig(["e1", "e2"])
        try await startEngaged(r, ["e1", "e2"])
        r.dsp.setEqGain(.low, 6)
        r.seq.skipNext()
        await waitUntil("e2 playing") { r.rips.nowPlaying?.songId == "e2" }
        XCTAssertEqual(r.dsp.eqGain(.low), 0)
        assertGains(r.dsp.eqBandGainsForTesting, 0, 0, 0)
    }

    /// An EQ and nothing else: the lock engages the next track at its start and ramps the EQ in.
    func testLockedEQCarriesToTheNextTrackRampedIn() async throws {
        NowPlayingDSP.fxRampSeconds = 0.6
        let r = try rig(["q1", "q2", "q3"])
        try await startEngaged(r, ["q1", "q2", "q3"])
        r.dsp.setEqGain(.low, 9)
        r.seq.setFXLock(true)
        XCTAssertEqual(r.seq.fxLock, FXLockState(enabled: true, eq: ["low": 9]))

        r.seq.skipNext()
        await waitUntil("q2 engaged at its start") { r.rips.nowPlaying?.songId == "q2" && r.dsp.loadedSongId == "q2" }
        XCTAssertTrue(r.seq.mixEngaged)
        XCTAssertEqual(r.dsp.eqGain(.low), 9)
        XCTAssertTrue(r.dsp.effectRampInFlight)
        XCTAssertLessThan(r.dsp.eqBandGainsForTesting[0], 9 * 0.9, "not slammed in")
        await waitUntil("ramp landed") { !r.dsp.effectRampInFlight }
        assertGains(r.dsp.eqBandGainsForTesting, 9, 0, 0)

        // A move mid-track is what carries from now on; flattening it empties the carry.
        r.dsp.setEqGain(.high, -4)
        XCTAssertEqual(r.seq.fxLock.eq, ["low": 9, "high": -4])
        r.dsp.setEqGain(.low, 0); r.dsp.setEqGain(.high, 0)
        XCTAssertNil(r.seq.fxLock.eq)
        XCTAssertFalse(r.seq.fxLock.wantsFX)
    }

    func testTheListenersHandBeatsTheRamp() async throws {
        NowPlayingDSP.fxRampSeconds = 0.6
        let d = makeDSP()
        d.applyCarriedEffects([:], eq: ["low": 9, "mid": 6, "bogus": 3])
        XCTAssertEqual(d.eqSettings, ["low": 9, "mid": 6])
        try engage(d, try wav(8))
        XCTAssertTrue(d.effectRampInFlight)
        d.setEqGain(.low, -2)
        XCTAssertEqual(d.eqBandGainsForTesting[0], -2, accuracy: 1e-4)
        await waitUntil("ramp landed") { !d.effectRampInFlight }
        assertGains(d.eqBandGainsForTesting, -2, 6, 0)
    }

    // MARK: - DJ tail deck

    func testTheTailKeepsTheOutgoingSongsEQ() async throws {
        let d = makeDSP()
        let b = try wav(8, hz: 660)
        try engage(d, try wav(8), at: 4)
        d.setEqGain(.low, 5)
        await waitUntil("A rendering") { d.isPlaying && d.mainNodePlayingForTesting() && d.currentTime > 4.05 }
        XCTAssertNil(d.tailEQGainsForTesting)
        // The host's control reset at the fade start (no FX Lock).
        d.onDJFadeStart = { _ in d.resetControls(); return true }
        let plan = AutoTransition.Plan(isGlide: true, preRollSeconds: 0.8, fadeSeconds: 1.5,
                                       postRollSeconds: 0.2, fadeRestore: nil)
        XCTAssertNil(d.beginDJTransition(.init(
            plan: plan, outgoingBeat: .init(bpm: 120),
            incoming: .init(songId: "B", stemKey: "B", url: b, startMs: nil, lengthMs: nil, release: nil,
                            beat: .init(bpm: 120), levelDb: 0))))
        assertGains(d.tailEQGainsForTesting, 5, 0, 0)
        d.setEqGain(.mid, -7)                                    // pre-roll: still the outgoing song
        assertGains(d.tailEQGainsForTesting, 5, -7, 0)
        XCTAssertEqual(d.djPhase, .preRoll, "an EQ move does not cut the transition")
        await waitUntil("fade") { d.djPhase == .fade }
        assertGains(d.tailEQGainsForTesting, 5, -7, 0)
        assertGains(d.eqBandGainsForTesting, 0, 0, 0)
        d.setEqGain(.high, 3)                                    // the incoming's now
        assertGains(d.tailEQGainsForTesting, 5, -7, 0)
        assertGains(d.eqBandGainsForTesting, 0, 0, 3)
    }
}
