import AVFoundation
import XCTest
@testable import PocketDJ

/// A stem blend on the real engine (np-dj-vibe §3, §4.5): the level at the main mixer (before the
/// limiter), what happens when something breaks, and who owns the stems afterwards.
@MainActor
final class BlendEngineLoudnessTests: XCTestCase {
    private var saved: (ramp: Double, retry: Double)!

    override func setUp() {
        super.setUp()
        saved = (NowPlayingDSP.levelRampSeconds, NowPlayingDSP.djRetrySeconds)
        NowPlayingDSP.levelRampSeconds = 0.2
    }

    override func tearDown() {
        NowPlayingDSP.levelRampSeconds = saved.ramp
        NowPlayingDSP.djRetrySeconds = saved.retry
        super.tearDown()
    }

    // MARK: - Fixtures

    private static let outID = "pdj_blendeng_out", inID = "pdj_blendeng_in"
    private static let shares = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])

    private enum Sound { case noise(seed: UInt64), tones([String: Double]) }

    private func write(_ samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-blendeng-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
        buf.frameLength = AVAudioFrameCount(samples.count)
        for c in 0..<2 { samples.withUnsafeBufferPointer { buf.floatChannelData![c].update(from: $0.baseAddress!, count: $0.count) } }
        try file.write(from: buf)
        return url
    }

    /// A 16 s song: its four parts (noise in the usual shares, or a tone each) and their sum.
    private func song(_ sound: Sound) throws -> (full: URL, stems: [String: URL]) {
        let n = 16 * 44_100
        var sum = [Float](repeating: 0, count: n)
        var stems: [String: URL] = [:]
        for (i, part) in StemPart.allCases.enumerated() {
            var y = [Float](repeating: 0, count: n)
            switch sound {
            case .noise(let seed):
                var x = seed &+ UInt64(i + 1) &* 0x9E37_79B9_7F4A_7C15
                let amp = Float((Self.shares.share[part]! * 3).squareRoot() * 0.1)
                for s in 0..<n {
                    x ^= x << 13; x ^= x >> 7; x ^= x << 17
                    y[s] = (Float(x >> 40) / Float(1 << 23) - 1) * amp
                }
            case .tones(let hz):
                let f = hz[part.stemName]!
                for s in 0..<n { y[s] = Float(sin(2 * .pi * f * Double(s) / 44_100)) * 0.08 }
            }
            for s in 0..<n { sum[s] += y[s] }
            stems[part.stemName] = try write(y)
        }
        return (try write(sum), stems)
    }

    private struct Deck {
        let d: NowPlayingDSP
        let spec: NowPlayingDSP.DJTransition
        let blend: DJBlend
    }

    /// The first song on its full mix at 1 s, and a blend out of it from `start` into the second.
    private func deck(bars: Int = 2, start: Double = 3, rates: (out: Double, inc: Double) = (1, 1),
                      sounds: (Sound, Sound) = (.noise(seed: 1), .noise(seed: 99))) async throws -> Deck {
        let a = try song(sounds.0), b = try song(sounds.1)
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-blendeng-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        try skipUnlessAudioDevice()
        d.profileStemResolve = { $0 == Self.outID ? a.stems : $0 == Self.inID ? b.stems : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a.full, startMs: nil, lengthMs: nil, atSeconds: 1, songId: Self.outID, play: true, stemKey: Self.outID)
        await StemAudioProbe.wait(timeout: 8) { d.isReady }
        XCTAssertTrue(d.isReady, "the DSP engaged")

        let all = Set(StemPart.allCases)
        let inputs = BlendInputs(tempo: .locked, key: .compatible, outGrid: .bars, incGrid: .bars, outStems: all,
                                 incStems: all, lengthBars: bars, beatSeconds: 0.5 / rates.out,
                                 outPower: Self.shares, incPower: Self.shares)
        let blend = DJBlend(schedule: try XCTUnwrap(BlendPlanner.schedule(.stemSwap, inputs)), inputs: inputs,
                            startSongSeconds: start, songBeatSeconds: 0.5, gridOriginSeconds: 0,
                            outRate: rates.out, inRate: rates.inc, inPitch: 0, preRollSeconds: 1)
        let plan = AutoTransition.blendPlan(lengthSeconds: blend.schedule.lengthSeconds, preRollSeconds: 1, glideSeconds: 1)
        let incoming = NowPlayingDSP.DJIncoming(songId: "B", stemKey: Self.inID, url: b.full, startMs: nil, lengthMs: nil,
                                                release: nil, beat: .init(bpm: 120), levelDb: 0)
        let spec = NowPlayingDSP.DJTransition(plan: plan, outRate: rates.out, outPitch: 0, inRate: rates.inc, inPitch: 0,
                                              texture: nil, outgoingBeat: .init(bpm: 120), incoming: incoming,
                                              blend: blend, fallbackFadeSeconds: 0.5)
        return Deck(d: d, spec: spec, blend: blend)
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 15, _ predicate: () -> Bool) async {
        await StemAudioProbe.wait(timeout: timeout, until: predicate)
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    private func beginAndReachTheBlend(_ r: Deck) async {
        XCTAssertNil(r.d.beginDJTransition(r.spec))
        await waitUntil("blending") { r.d.djBlending }
    }

    private func skipUnlessAudioDevice() throws {
        let probe = AVAudioEngine()
        _ = probe.mainMixerNode
        do { try probe.start() } catch { throw XCTSkip("no audio device: \(error)") }
        probe.stop()
    }

    /// The whole transition at the main mixer, from steady outgoing to steady incoming.
    private func capture(_ r: Deck) async -> [Float] {
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 1.5)
        XCTAssertNil(r.d.beginDJTransition(r.spec))
        await waitUntil("mixed into B", timeout: 30) { r.d.djPhase == .idle && r.d.loadedSongId == "B" }
        await StemAudioProbe.capture(cap, atLeast: 1.5)
        let all = cap.stop()
        let onset = all.firstIndex { abs($0) > 1e-4 } ?? 0
        return Array(all.dropFirst(onset + 4_410))
    }

    /// K-weighted level of every run of `blocks` 100 ms pieces, in dB off the straight line from
    /// the first second's level to the last's.
    private func deviations(_ y: [Float], blocks: Int) -> [Double] {
        var meter = LoudnessAnalyzer.Meter(channels: 1, sampleRate: 44_100)
        y.withUnsafeBufferPointer { meter.processInterleaved($0, frames: y.count) }
        let p = meter.subBlocks
        guard p.count >= max(blocks, 20) else { return [99] }
        func db(_ s: ArraySlice<Double>) -> Double { 10 * log10(max(s.reduce(0, +) / Double(s.count), 1e-12)) }
        let first = db(p[0..<10]), last = db(p[(p.count - 10)...])
        return (0...(p.count - blocks)).map { i in
            let at = (Double(i) + Double(blocks) / 2) / Double(p.count)
            return db(p[i..<(i + blocks)]) - (first + (last - first) * at)
        }
    }

    private func assertLevelHeld(_ y: [Float], _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let long = deviations(y, blocks: 30).map(abs).max() ?? 99
        let short = deviations(y, blocks: 4).map(abs).max() ?? 99
        let peak = y.map(abs).max() ?? 0
        print("BLENDLEVEL \(name) 3s=\(long) 400ms=\(short) peak=\(peak) silence=\(StemAudioProbe.longestSilence(y))")
        XCTAssertLessThan(long, 1.5, "3 s windows", file: file, line: line)
        XCTAssertLessThan(short, 2.5, "400 ms blocks", file: file, line: line)
        XCTAssertLessThan(StemAudioProbe.longestSilence(y), 441, "a gap", file: file, line: line)
        XCTAssertLessThan(peak, 0.891, "over -1 dBFS: the limiter would work", file: file, line: line)
    }

    /// The amplitude of `hz` in each Hann-windowed 4096-sample block of `y`.
    private func tone(_ y: [Float], _ hz: Double) -> [Double] {
        stride(from: 0, through: max(0, y.count - 4_096), by: 1_024).map { start in
            var re = 0.0, im = 0.0
            for i in 0..<4_096 {
                let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / 4_095)
                let p = 2 * .pi * hz * Double(i) / 44_100
                re += Double(y[start + i]) * w * cos(p)
                im += Double(y[start + i]) * w * sin(p)
            }
            return 4 * (re * re + im * im).squareRoot() / 4_096
        }
    }

    // MARK: - The EQ bass swap (no stems)

    /// Two full songs with no stems anywhere, and an EQ bass swap out of the first from `start`.
    private func swapDeck(_ sounds: (Sound, Sound)) async throws -> Deck {
        let a = try song(sounds.0), b = try song(sounds.1)
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-blendeng-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        try skipUnlessAudioDevice()
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a.full, startMs: nil, lengthMs: nil, atSeconds: 1, songId: Self.outID, play: true, stemKey: Self.outID)
        await StemAudioProbe.wait(timeout: 8) { d.isReady }
        XCTAssertTrue(d.isReady, "the DSP engaged")
        let inputs = BlendInputs(tempo: .locked, outGrid: .bars, incGrid: .bars, lengthBars: 4, beatSeconds: 0.5)
        let blend = DJBlend(schedule: try XCTUnwrap(BlendPlanner.schedule(.bassSwapEQ, inputs)), inputs: inputs,
                            startSongSeconds: 3, songBeatSeconds: 0.5, gridOriginSeconds: 0, preRollSeconds: 1)
        let plan = AutoTransition.blendPlan(lengthSeconds: blend.schedule.lengthSeconds, preRollSeconds: 1, glideSeconds: 1)
        let incoming = NowPlayingDSP.DJIncoming(songId: "B", stemKey: Self.inID, url: b.full, startMs: nil, lengthMs: nil,
                                                release: nil, beat: .init(bpm: 120), levelDb: 0)
        let spec = NowPlayingDSP.DJTransition(plan: plan, outRate: 1, outPitch: 0, inRate: 1, inPitch: 0,
                                              texture: nil, outgoingBeat: .init(bpm: 120), incoming: incoming,
                                              blend: blend, fallbackFadeSeconds: 0.5)
        return Deck(d: d, spec: spec, blend: blend)
    }

    /// BREAK: in `applyBassSwap` set `djMainFade = 1` (the new song comes in whole).
    func testABassSwapHoldsItsLevel() async throws {
        let r = try await swapDeck((.noise(seed: 1), .noise(seed: 99)))
        let y = await capture(r)
        let long = deviations(y, blocks: 30).map(abs).max() ?? 99
        print("BLENDLEVEL bassSwap 3s=\(long) peak=\(y.map(abs).max() ?? 0)")
        XCTAssertLessThan(long, 2.0, "3 s windows")
        XCTAssertLessThan(StemAudioProbe.longestSilence(y), 441, "a gap")
        XCTAssertLessThan(y.map(abs).max() ?? 1, 0.891)
    }

    /// Songs that are nearly all bass (three parts in four on one low tone), where a dip in the
    /// low end is the whole level.
    /// BREAK: in `BlendSchedule.shelfDb(low:fade:)` use `20 * log10(low)`.
    func testABassSwapHoldsTheLowEnd() async throws {
        let old = ["vocals": 1_000.0, "drums": 60, "bass": 60, "other": 60]
        let new = ["vocals": 1_700.0, "drums": 70, "bass": 70, "other": 70]
        let r = try await swapDeck((.tones(old), .tones(new)))
        let y = await capture(r)
        let short = deviations(y, blocks: 4).map(abs).max() ?? 99
        print("BLENDLEVEL bassSwapLows 400ms=\(short) peak=\(y.map(abs).max() ?? 0)")
        XCTAssertLessThan(short, 1.5, "400 ms blocks")
    }

    /// A low tone in each full mix: they are never both up for longer than a beat.
    /// BREAK: delete `setMainShelf(b.incShelfDb)` in `applyBassSwap` and the `setMainShelf(shelf.inc)`
    /// line in `djStartFade`.
    func testABassSwapNeverDoublesTheBass() async throws {
        let old = ["vocals": 1_000.0, "drums": 300, "bass": 60, "other": 440]
        let new = ["vocals": 1_700.0, "drums": 500, "bass": 100, "other": 660]
        let r = try await swapDeck((.tones(old), .tones(new)))
        let y = await capture(r)
        let (ob, ib) = (tone(y, 60), tone(y, 100))
        XCTAssertGreaterThan(ob.max() ?? 0, 0.06, "the old bass was heard")
        XCTAssertGreaterThan(ib.max() ?? 0, 0.06, "the new bass was heard")
        // -12 dB of the 0.08 tone is 0.02.
        let both = zip(ob, ib).filter { $0 > 0.02 && $1 > 0.02 }.count
        XCTAssertLessThan(Double(both) * 1_024 / 44_100, 0.6, "two basses for longer than a beat")
    }

    /// BREAK: in `setShelf` write `band.bypass = false` (the band stays in the path afterwards).
    func testTheShelvesAreFlatOutsideASwapAndTheListenersEQIsUntouched() async throws {
        let r = try await swapDeck((.noise(seed: 1), .noise(seed: 99)))
        r.d.setEqGain(.low, 4)
        r.d.setEqGain(.high, -3)
        await waitUntil("the EQ landed") { r.d.eqBandGainsForTesting == [4, 0, -3] }
        XCTAssertTrue(r.d.djMainShelfBypassedForTesting)
        XCTAssertNil(r.d.beginDJTransition(r.spec))
        XCTAssertTrue(r.d.djMainShelfBypassedForTesting, "out of the path in the pre-roll")
        XCTAssertEqual(r.d.djShelfDbForTesting.tail, 0)
        await waitUntil("swapping") { r.d.djBlending }
        XCTAssertLessThan(r.d.djShelfDbForTesting.main, -25, "the new bass is held down")
        XCTAssertEqual(r.d.djShelfDbForTesting.tail, 0, accuracy: 1)
        await waitUntil("swapped") { r.d.djShelfDbForTesting.tail < -25 }
        XCTAssertGreaterThan(r.d.djShelfDbForTesting.main, 0.5, "the new bass, made up for its fader")
        XCTAssertLessThan(r.d.djShelfDbForTesting.main, 3.1)
        await waitUntil("over") { r.d.djPhase == .idle }
        XCTAssertTrue(r.d.djMainShelfBypassedForTesting)
        XCTAssertEqual(r.d.eqBandGainsForTesting, [4, 0, -3])
        XCTAssertEqual(r.d.eqGain(.low), 4)
        XCTAssertEqual(r.d.loadedSongId, "B")
        XCTAssertFalse(r.d.stemsOnAir)
    }

    /// BREAK: delete the `if djPhase == .fade { … }` line in `djResume`.
    func testResumingMidSwapFinishesItFlat() async throws {
        let r = try await swapDeck((.noise(seed: 1), .noise(seed: 99)))
        await beginAndReachTheBlend(r)
        r.d.pause()
        r.d.resume()
        XCTAssertEqual(r.d.djBlendForTesting?.rescuing, true)
        await waitUntil("over", timeout: 3) { !r.d.djBlending }
        XCTAssertEqual(r.d.djShelfDbForTesting.main, 0)
    }

    // MARK: - Level

    /// BREAK: in `djStartFade` drop `djPartGain = …` (the new song comes in whole: +3 dB).
    func testABlendHoldsItsLevel() async throws {
        let r = try await deck(bars: 4)
        assertLevelHeld(await capture(r), "blend")
        // Today's crossfade, measured beside it (not judged).
        r.d.disengage()
        let base = try await deck(bars: 4)
        var plain = base.spec
        plain.blend = nil
        plain.plan.fadeSeconds = 3
        let y = await capture(Deck(d: base.d, spec: plain, blend: base.blend))
        print("BLENDLEVEL crossfade 3s=\(deviations(y, blocks: 30).map(abs).max() ?? 99) 400ms=\(deviations(y, blocks: 4).map(abs).max() ?? 99)")
    }

    /// BREAK: in `applyLevelTrim` add 3 while blending (`+ (djBlending ? 3 : 0)`).
    func testABlendAtOtherTemposHoldsItsLevel() async throws {
        let r = try await deck(bars: 4, rates: (0.98, 1.02))
        assertLevelHeld(await capture(r), "rates")
    }

    /// The worst case for the sum: the two songs are the same sound.
    /// BREAK: in `BlendLane.gain` use straight lines that both pass 1 (`from.gain + to.gain`).
    func testTheSameMusicInBothSongsPeaksThreeDbUp() async throws {
        let hz = ["vocals": 1_000.0, "drums": 200, "bass": 60, "other": 440]
        let r = try await deck(bars: 4, sounds: (.tones(hz), .tones(hz)))
        let y = await capture(r)
        let up = deviations(y, blocks: 4).max() ?? 99
        print("BLENDLEVEL correlated up=\(up) peak=\(y.map(abs).max() ?? 0)")
        XCTAssertLessThan(up, 3.3)
        XCTAssertLessThan(y.map(abs).max() ?? 1, 0.891)
    }

    /// BREAK: in `BlendPlanner.schedule` let the new vocal `enters(swap - 2)`, or the old bass `leaves(swap)`.
    func testTheTwoBassesAndTheTwoVoicesNeverDoubleUp() async throws {
        let out = ["vocals": 1_000.0, "drums": 200, "bass": 60, "other": 440]
        let into = ["vocals": 1_700.0, "drums": 300, "bass": 90, "other": 660]
        let r = try await deck(bars: 4, sounds: (.tones(out), .tones(into)))
        let y = await capture(r)
        let (ov, iv) = (tone(y, 1_000), tone(y, 1_700))
        let (ob, ib) = (tone(y, 60), tone(y, 90))
        XCTAssertGreaterThan(iv.max() ?? 0, 0.06, "the new voice was heard")
        XCTAssertEqual(zip(ov, iv).filter { $0 > 0.016 && $1 > 0.016 }.count, 0, "two voices")
        let both = zip(ob, ib).filter { $0 > 0.03 && $1 > 0.03 }.count
        XCTAssertLessThan(Double(both) * 1_024 / 44_100, 0.6, "two basses for longer than a beat")
    }

    // MARK: - When it breaks

    /// BREAK: in `DJBlendConductor.tick` use the `dt`-timed beat instead of the song's.
    func testAStalledMainActorLandsOnTheRightGains() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        r.d.stallConductorSecondsForTesting = 0.4
        try await Task.sleep(nanoseconds: 500_000_000)
        await waitUntil("ticking again") { r.d.stallConductorSecondsForTesting <= 0 }
        try await Task.sleep(nanoseconds: 100_000_000)
        let c = try XCTUnwrap(r.d.djBlendForTesting)
        let onAir = (try XCTUnwrap(r.d.tailPlayheadForTesting()) - c.startSongSeconds) / 0.5
        XCTAssertEqual(c.beat, onAir, accuracy: 0.25)
        XCTAssertEqual(c.gains, r.blend.schedule.gains(atBeat: c.beat))
    }

    /// BREAK: delete `b.rescue()` under `died` in `djBlendTick`.
    func testATailStemThatDiesLeavesNoGap() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.3)
        r.d.failTailStemForTesting("vocals")
        await waitUntil("rescuing") { r.d.djBlendForTesting?.rescuing ?? true }
        await waitUntil("over", timeout: 3) { !r.d.djBlending }
        await StemAudioProbe.capture(cap, atLeast: 0.5)
        XCTAssertLessThan(StemAudioProbe.longestSilence(cap.stop()), 441)
        XCTAssertEqual(r.d.loadedSongId, "B")
    }

    /// BREAK: `if isPlaying` after the cut in `handleInterruption`; or drop the stopped-engine branch
    /// of `djLeaveBlendStems`.
    func testAnInterruptionMidBlendStartsNothingAndResumes() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        r.d.simulateInterruptionForTesting(began: true)
        XCTAssertFalse(r.d.engineRunningForTesting, "nothing started during the call")
        XCTAssertFalse(r.d.stemsOnAir)
        XCTAssertFalse(r.d.isPlaying)
        r.d.simulateInterruptionForTesting(began: false)
        XCTAssertTrue(r.d.isPlaying)
        XCTAssertEqual(r.d.loadedSongId, "B")
    }

    /// BREAK: delete `djOwnsStems = conducts && …` (the new song stays on stems).
    func testAnUntouchedBlendEndsOnTheFullMix() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        await waitUntil("full mix again") { !r.d.djBlending && !r.d.stemsOnAir }
    }

    /// BREAK: delete `djOwnsStems = false` in `setStemVolume`.
    func testAStemTheListenerSetMidBlendStays() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        r.d.setStemVolume("drums", 0.5)
        await waitUntil("over") { r.d.djPhase == .idle }
        XCTAssertTrue(r.d.stemsOnAir)
        XCTAssertEqual(r.d.stemVolumes["drums"], 0.5)
    }

    /// The Stem Lock with "Locks hold" off carries after the advance.
    /// BREAK: delete `djOwnsStems = false` in `applyCarriedStemControls`.
    func testAStemLockCarryMidBlendStays() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        r.d.applyCarriedStemControls(muted: ["vocals"], volumes: [:])
        await waitUntil("over") { r.d.djPhase == .idle }
        XCTAssertTrue(r.d.stemsOnAir)
        XCTAssertEqual(r.d.mutedStems, ["vocals"])
    }

    /// BREAK: delete `run.spec.plan.fadeSeconds = seconds` in `djStartFade`.
    func testStemsThatDoNotLoadCrossfadeAtTheNormalLength() async throws {
        let r = try await deck()
        r.d.dropIncomingStemsForTesting = true
        XCTAssertNil(r.d.beginDJTransition(r.spec))
        await waitUntil("fading") { r.d.djPhase == .fade }
        XCTAssertEqual(r.d.djPlanForTesting?.fadeSeconds, 0.5)
        XCTAssertNil(r.d.djBlendForTesting)
    }

    /// BREAK: in the pre-roll's `due`, keep `b.startSongSeconds` when the glide is dropped.
    func testATempoTouchInThePreRollCrossfadesAtTheSongsEnd() async throws {
        let r = try await deck()
        XCTAssertNil(r.d.beginDJTransition(r.spec))
        await waitUntil("pre-roll on the tail") { r.d.tailPlayheadForTesting() != nil }
        r.d.setRate(1.02)
        await waitUntil("fading") { r.d.djPhase == .fade }
        XCTAssertGreaterThan(r.d.tailPlayheadForTesting() ?? 0, r.blend.endSongSeconds - 0.8)
        XCTAssertEqual(r.d.djPlanForTesting?.fadeSeconds, 0.5)
        XCTAssertNil(r.d.djBlendForTesting)
    }

    /// BREAK: delete `djRun?.blend?.rescue()` in `djResume`.
    func testResumingMidBlendFinishesIt() async throws {
        let r = try await deck(bars: 4)
        await beginAndReachTheBlend(r)
        r.d.pause()
        r.d.resume()
        XCTAssertEqual(r.d.djBlendForTesting?.rescuing, true)
        await waitUntil("over", timeout: 3) { !r.d.djBlending }
    }

    /// BREAK: drop `b.beat < b.blend.schedule.vocalSwapBeat` in `djBringBlendHome`.
    func testNextBringsTheNewSongInOnlyBeforeTheVoicesChangeHands() async throws {
        let r = try await deck()
        await beginAndReachTheBlend(r)
        XCTAssertTrue(r.d.djBringBlendHome())
        XCTAssertFalse(r.d.djBringBlendHome(), "a second press skips")
        r.d.disengage()
        let late = try await deck()
        await beginAndReachTheBlend(late)
        await waitUntil("past the swap") { (late.d.djBlendForTesting?.beat ?? 99) >= late.blend.schedule.vocalSwapBeat }
        XCTAssertFalse(late.d.djBringBlendHome())
    }

    /// BREAK: drop the version check in `SongMapCache.map(for:)`; for v5, compare with `currentVersion`.
    func testAMapFromAnOlderBuildIsNotUsed() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-blendeng-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let cache = SongMapCache(fileURL: url)
        let key = LoudnessCache.Key(songId: "x", byteSize: 1)
        var map = SongMap(lengthMs: 1_000)
        map.version = SongMap.oldestReadableVersion - 1
        cache.store(map, inputs: "v", for: key)
        XCTAssertNil(cache.map(for: key))
        map.version = 5
        cache.store(map, inputs: "v", for: key)
        XCTAssertNotNil(cache.map(for: key), "still blends while it is built again")
        map.version = SongMap.currentVersion
        cache.store(map, inputs: "v", for: key)
        XCTAssertNotNil(cache.map(for: key))
        await cache.flush()
    }
}
