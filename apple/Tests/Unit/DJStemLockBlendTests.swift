import Accelerate
import AVFoundation
import XCTest
@testable import PocketDJ

/// THE LOCKS HOLD THROUGH A DJ MIX (docs/design/np-dj-vibe-plan.md, stage 1): the outgoing leaves
/// on its STEMS at the listener's mutes, the incoming starts on its stems from its first sample,
/// locked effects are there at once and no sweep takes them. Judged on captured samples of the
/// main mixer (main chain + tail). Every wait polls the asserted condition.
@MainActor
final class DJStemLockBlendTests: XCTestCase {
    private var saved: (tick: Double, ramp: Double, debounce: Double, retry: Double, fx: Double)!

    override func setUp() {
        super.setUp()
        saved = (NowPlayingDSP.djTickSeconds, NowPlayingDSP.levelRampSeconds, SetlistPlayer.djReplanDebounceSeconds,
                 NowPlayingDSP.djRetrySeconds, NowPlayingDSP.fxRampSeconds)
        NowPlayingDSP.levelRampSeconds = 0.2
        SetlistPlayer.djReplanDebounceSeconds = 0.05
        NowPlayingDSP.djRetrySeconds = 0.2
    }

    override func tearDown() {
        NowPlayingDSP.djTickSeconds = saved.tick
        NowPlayingDSP.levelRampSeconds = saved.ramp
        SetlistPlayer.djReplanDebounceSeconds = saved.debounce
        NowPlayingDSP.djRetrySeconds = saved.retry
        NowPlayingDSP.fxRampSeconds = saved.fx
        super.tearDown()
    }

    private func waitUntil(_ message: String, timeout: TimeInterval = 8, _ predicate: () -> Bool) async {
        await StemAudioProbe.wait(timeout: timeout, until: predicate)
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    // MARK: - Fixtures

    private static let vocalHz = 3_000.0
    private static let outHz: [String: Double] = ["vocals": 3_000, "drums": 220, "bass": 330, "other": 440]
    private static let inHz: [String: Double] = ["vocals": 3_000, "drums": 550, "bass": 660, "other": 880]
    private static let amp: Float = 0.08

    private func wav(_ seconds: Double, tones: [Double], then: (at: Double, tones: [Double])? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let sr = 44_100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let frames = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        for i in 0..<Int(frames) {
            var v: Float = 0
            let now = then.map { Double(i) >= $0.at * sr ? $0.tones : tones } ?? tones
            for hz in now { v += Float(sin(2 * .pi * hz * Double(i) / sr)) * Self.amp }
            buf.floatChannelData![0][i] = v
            buf.floatChannelData![1][i] = v
        }
        try file.write(from: buf)
        return url
    }

    private struct Deck {
        let d: NowPlayingDSP
        let b: URL
    }

    /// A on its stems (each part its own tone; the full file is their sum) with B — full file and
    /// stems — ready to mix into. `incomingStems` false: B has no stems anywhere.
    private func onStems(incomingStems: Bool = true, at: Double = 2, parts: Set<String>? = nil) async throws -> Deck {
        let outID = "pdj_djblend_out", inID = "pdj_djblend_in"
        var sets: [String: [String: URL]] = [:]
        var outParts: [String: URL] = [:], inParts: [String: URL] = [:]
        for n in MixEngine.stemNames {
            outParts[n] = try wav(14, tones: [Self.outHz[n]!])
            inParts[n] = try wav(10, tones: [Self.inHz[n]!])
        }
        sets[outID] = parts.map { p in outParts.filter { p.contains($0.key) } } ?? outParts
        if incomingStems { sets[inID] = inParts }
        let a = try wav(14, tones: MixEngine.stemNames.map { Self.outHz[$0]! })
        let b = try wav(10, tones: MixEngine.stemNames.map { Self.inHz[$0]! })
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        try skipUnlessAudioDevice()
        d.profileStemResolve = { sets[$0] }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: at, songId: outID, play: true, stemKey: outID)
        await StemAudioProbe.wait(timeout: 8) { d.isReady }
        XCTAssertTrue(d.isReady, "the DSP engaged")
        d.stemPartsRequired = parts
        XCTAssertTrue(d.applyStemMode(true))
        await waitUntil("A on its stems") { d.stemsOnAir && d.stemHandover == nil && d.stemNodesPlayingForTesting() }
        return Deck(d: d, b: b)
    }

    private func spec(_ b: URL, preRoll: Double = 0.6, fade: Double = 1, stems: Set<String>? = nil,
                      texture: (effect: MixEngine.Effect, peak: Double)? = nil) -> NowPlayingDSP.DJTransition {
        let plan = AutoTransition.Plan(isGlide: true, preRollSeconds: preRoll, fadeSeconds: fade,
                                       postRollSeconds: 0.3, fadeRestore: nil)
        var inc = NowPlayingDSP.DJIncoming(songId: "B", stemKey: "pdj_djblend_in", url: b, startMs: nil, lengthMs: nil,
                                           release: nil, beat: .init(bpm: 120), levelDb: 0)
        inc.stems = stems
        return NowPlayingDSP.DJTransition(plan: plan, outRate: 1, outPitch: 0, inRate: 1, inPitch: 0, texture: texture,
                                          outgoingBeat: .init(bpm: 120), incoming: inc)
    }

    private static let instrumental: Set<String> = ["drums", "bass", "other"]

    /// `djAdvanceAtFadeStart` for a Stem Lock with vocals off.
    private func hostLocksVocalsOff(_ d: NowPlayingDSP) {
        d.onDJFadeStart = { [weak d] _ in
            guard let d else { return false }
            d.resetControls()
            d.applyCarriedStemControls(muted: ["vocals"], volumes: [:])
            d.setDJIncomingStems(Self.instrumental)
            return true
        }
    }

    /// The amplitude of `hz` in each Hann-windowed `block` of `y`.
    private func levels(_ y: [Float], hz: Double, block: Int = 2048, hop: Int = 512) -> [Double] {
        var out: [Double] = []
        var start = 0
        while start + block <= y.count {
            var re = 0.0, im = 0.0
            for i in 0..<block {
                let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(block - 1))
                let p = 2 * .pi * hz * Double(i) / 44_100
                re += Double(y[start + i]) * w * cos(p)
                im += Double(y[start + i]) * w * sin(p)
            }
            out.append(4 * (re * re + im * im).squareRoot() / Double(block))
            start += hop
        }
        return out
    }

    /// DJPROBE lines in the log: every tone's level per 50 ms of `y`, with the marked moments.
    /// (A mark is the captured count when it happened; the tap lags the render by up to ~100 ms.)
    private func printProfile(_ name: String, _ y: [Float], marks: [(label: String, at: Int)]) {
        let tones: [Double] = [3_000, 220, 330, 440, 550, 660, 880]
        let n = 2_205
        var lines = ["DJPROBE \(name) samples=\(y.count) marks=" + marks.map { "\($0.label)@\($0.at)" }.joined(separator: " "),
                     "DJPROBE \(name) start peak " + tones.map { "\(Int($0))Hz" }.joined(separator: " ")]
        var i = 0
        while i + n <= y.count {
            let block = Array(y[i..<(i + n)])
            let v = tones.map { String(format: "%.4f", levels(block, hz: $0, block: n, hop: n).first ?? 0) }
            let here = marks.filter { $0.at >= i && $0.at < i + n }.map { " <-\($0.label)" }.joined()
            lines.append("DJPROBE \(name) \(i) " + String(format: "%.4f ", block.map { abs($0) }.max() ?? 0)
                         + v.joined(separator: " ") + here)
            i += n
        }
        print(lines.joined(separator: "\n"))
    }

    // MARK: - Tests

    /// BREAK: `let carryStems = false` in `beginDJTransition` (declines "stems-muted").
    func testMutedVocalsBeginATransition() async throws {
        let r = try await onStems()
        r.d.toggleStemMute("vocals")
        XCTAssertNil(r.d.beginDJTransition(spec(r.b)))
        XCTAssertEqual(r.d.tailStemNamesForTesting, MixEngine.stemNames)
        XCTAssertEqual(r.d.tailStemGainsForTesting["vocals"], 0)
        XCTAssertEqual(r.d.tailStemGainsForTesting["drums"], 1)
    }

    /// NO LEAK: a tone that lives only in both songs' vocals stems stays under the noise floor
    /// from before the transition to after it.
    /// BREAK: in `applyTail` give every tail stem `1.0` (the outgoing's voice comes back); or drop
    /// `_stemMode = true` in `engage` (the incoming starts on its full file).
    func testNoVoiceLeaksFromEitherSong() async throws {
        let r = try await onStems()
        r.d.toggleStemMute("vocals")
        hostLocksVocalsOff(r.d)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.6)
        var marks: [(label: String, at: Int)] = []
        let host = r.d.onDJFadeStart
        r.d.onDJFadeStart = { id in
            marks.append(("fadeStart", cap.count))
            return host?(id) ?? true
        }
        marks.append(("begin", cap.count))
        XCTAssertNil(r.d.beginDJTransition(spec(r.b)))
        print("DJPROBE leak tailGains \(r.d.tailStemGainsForTesting)")
        await waitUntil("mixed into B") { r.d.djPhase == .idle && r.d.loadedSongId == "B" }
        marks.append(("idle", cap.count))
        await StemAudioProbe.capture(cap, atLeast: 0.5)
        let all = cap.stop()
        printProfile("leak", all, marks: marks)
        // This test mutes AFTER the stems were scheduled, and the stretcher has pulled their first
        // audio by then: measure past it. (The carried mute at a start: `testACarriedMute…`.)
        let onset = try XCTUnwrap(all.firstIndex { abs($0) > 1e-4 }, "nothing sounded")
        XCTAssertLessThan(onset + 4_410, 26_460, "measured from well before the begin")
        let y = Array(all.dropFirst(onset + 4_410))
        XCTAssertGreaterThan(y.count, 88_200, "captured the whole transition")
        XCTAssertLessThan(levels(y, hz: Self.vocalHz).max() ?? 1, 0.002, "no voice from either song")
        XCTAssertGreaterThan(levels(y, hz: Self.outHz["bass"]!).max() ?? 0, 0.04, "the outgoing was heard")
        XCTAssertGreaterThan(levels(y, hz: Self.inHz["bass"]!).max() ?? 0, 0.04, "the incoming was heard")
    }

    /// A Stem Lock start with vocals off, in `SetlistPlayer.engageMix`'s order (controls, engage on
    /// the stems held, then ▶): no voice from the very first sample.
    /// BREAK: delete the `applyStemGains()` calls in `engage`, `applyCarriedStemControls` and `startScheduled`.
    func testACarriedMuteIsSilentFromTheFirstSample() async throws {
        try skipUnlessAudioDevice()
        let id = "pdj_djblend_carry"
        var parts: [String: URL] = [:]
        for n in MixEngine.stemNames { parts[n] = try wav(8, tones: [Self.outHz[n]!]) }
        let full = try wav(8, tones: MixEngine.stemNames.map { Self.outHz[$0]! })
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        d.profileStemResolve = { $0 == id ? parts : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.applyCarriedStemControls(muted: ["vocals"], volumes: [:])
        d.engage(url: full, startMs: nil, lengthMs: nil, atSeconds: 0, songId: id, play: false, stemKey: id,
                 startOnStems: Self.instrumental)
        XCTAssertTrue(d.isReady, "the DSP engaged")
        let cap = d.captureMixForTesting()
        cap.start()
        d.resume()
        await StemAudioProbe.capture(cap, atLeast: 1)
        let y = cap.stop()
        printProfile("carry", y, marks: [])
        XCTAssertGreaterThan(levels(y, hz: Self.outHz["bass"]!).max() ?? 0, 0.04, "the song was heard")
        XCTAssertLessThan(levels(y, hz: Self.vocalHz).max() ?? 1, 0.002, "no blip of voice")
    }

    /// Stems from a shorter cut that end before the start position: the full mix plays on instead
    /// of the song ending at once.
    /// BREAK: drop the `maxStemSeconds()` condition in `engage`.
    func testShortStemsPastTheirEndStartOnTheFullMix() async throws {
        try skipUnlessAudioDevice()
        let id = "pdj_djblend_short"
        var parts: [String: URL] = [:]
        for n in MixEngine.stemNames { parts[n] = try wav(2, tones: [Self.outHz[n]!]) }
        let full = try wav(8, tones: MixEngine.stemNames.map { Self.outHz[$0]! })
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        d.profileStemResolve = { $0 == id ? parts : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        var ended = 0
        d.onReachedEnd = { ended += 1 }
        d.engage(url: full, startMs: nil, lengthMs: nil, atSeconds: 4, songId: id, play: false, stemKey: id,
                 startOnStems: Self.instrumental)
        XCTAssertFalse(d.stemsOnAir)
        d.resume()
        await waitUntil("the full mix plays on past the stems' end") { d.currentTime > 4.3 }
        XCTAssertTrue(d.isPlaying)
        XCTAssertEqual(ended, 0, "no early end")
    }

    /// THE MOVE main → stem tail is inaudible: every stem's tone holds its level within 0.5 dB
    /// across the 60 ms cross, and there is no gap.
    /// BREAK: `scheduleTailStems(t, fromSongSeconds: songPos + 0.002, …)` (a 2 ms offset combs the
    /// cross); or ramp the node volumes (`setVoiceGains` / `t.mixer`) instead of the two faders
    /// behind the stretchers (a bump, then a dip).
    func testTheMoveOntoTheStemTailIsInaudible() async throws {
        let r = try await onStems()
        let cap = r.d.captureMixForTesting()
        cap.start()
        // The nodes report playing before they are heard (start lead + render): capture past the onset.
        await StemAudioProbe.capture(cap, atLeast: 1.2)
        let beginAt = cap.count
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 4)))
        await waitUntil("handover landed") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayingForTesting }
        let landedAt = cap.count
        await StemAudioProbe.capture(cap, atLeast: 0.5)
        XCTAssertEqual(r.d.djPhase, .preRoll, "measured before the fade")
        let all = cap.stop()
        printProfile("move", all, marks: [("begin", beginAt), ("landed", landedAt)])
        let onset = try XCTUnwrap(all.firstIndex { abs($0) > 1e-4 }, "nothing sounded")
        let from = onset + 4_410
        XCTAssertLessThan(from + 8 * 512 + 2_048, beginAt, "the steady window is before the move")
        let y = Array(all.dropFirst(from))
        XCTAssertLessThan(StemAudioProbe.longestSilence(y), 88, "no gap")
        for n in MixEngine.stemNames {
            let l = levels(y, hz: Self.outHz[n]!)
            let steady = l.prefix(8).reduce(0, +) / 8
            XCTAssertGreaterThan(steady, 0.04, "\(n) sounding before")
            let worst = l.map { abs(20 * log10(max($0, 1e-9) / steady)) }.max() ?? 99
            XCTAssertLessThan(worst, 0.5, "\(n) steps \(worst) dB across the move")
        }
    }

    /// BREAK: in `playTailStems`, `for n in t.voices { n.play(); usleep(20_000) }`.
    func testTheFourTailStemsStartOnOneFrame() async throws {
        let r = try await onStems()
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 3)))
        await waitUntil("every tail stem started") {
            r.d.tailStemStartFramesForTesting.count == 4 && r.d.tailStemStartFramesForTesting.allSatisfy { $0 != nil }
        }
        let f = r.d.tailStemStartFramesForTesting.compactMap { $0 }
        XCTAssertEqual((f.max() ?? 0) - (f.min() ?? 0), 0, "one frame — \(f)")
    }

    /// BREAK: `var nodes` without `voices +` (the four stem players stay attached).
    func testEveryTailNodeIsDetachedAfterTheFade() async throws {
        let r = try await onStems()
        let base = r.d.attachedNodeCountForTesting
        hostLocksVocalsOff(r.d)
        XCTAssertNil(r.d.beginDJTransition(spec(r.b)))
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base + 12, "4 stems + mixer, stretch, fader, 4 effects, EQ")
        await waitUntil("done") { r.d.djPhase == .idle && r.d.retiringTailCountForTesting == 0 }
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base)
    }

    /// ▶ after a pause that rendered: both decks are rescheduled on one frame and every part is
    /// heard again at its level.
    /// BREAK: in `resumeTailStems`, skip the `playTailStems` call (the tail stays silent); or in
    /// `djResume` drop the `startAudio` branch (the fade's resume doesn't reschedule the stems).
    func testPauseAndResumeKeepTheStemsTogether() async throws {
        let r = try await onStems()
        hostLocksVocalsOff(r.d)
        let cap = r.d.captureMixForTesting()
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 4, fade: 3)))
        await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayheadForTesting() != nil }
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.5)
        r.d.pause()
        XCTAssertFalse(r.d.tailPlayingForTesting)
        let at = r.d.currentTime
        await StemAudioProbe.capture(cap, atLeast: 0.4)             // the pause is rendered
        let paused = cap.count
        let gen = try XCTUnwrap(r.d.tailScheduleGenerationForTesting)
        r.d.resume()
        XCTAssertEqual(try XCTUnwrap(r.d.tailStartSongSecondsForTesting), at, accuracy: 0.05,
                       "rescheduled from where it paused")
        await StemAudioProbe.capture(cap, atLeast: 0.8)
        let y = cap.stop()
        XCTAssertEqual(r.d.djPhase, .preRoll, "measured before the fade")
        XCTAssertGreaterThan(r.d.tailScheduleGenerationForTesting ?? 0, gen, "rescheduled")
        XCTAssertGreaterThan(r.d.currentTime, at + 0.1)
        XCTAssertLessThan(r.d.currentTime, at + 1.5, "from where it paused")
        for n in MixEngine.stemNames {
            let before = levels(Array(y.prefix(17_640)), hz: Self.outHz[n]!)
            let after = levels(Array(y.suffix(17_640)), hz: Self.outHz[n]!)
            let a = before.reduce(0, +) / Double(max(1, before.count))
            let b = after.reduce(0, +) / Double(max(1, after.count))
            XCTAssertGreaterThan(a, 0.04, "\(n) before")
            XCTAssertLessThan(abs(20 * log10(max(b, 1e-9) / max(a, 1e-9))), 0.5, "\(n) after")
        }
        XCTAssertLessThan(levels(Array(y[(paused - 8_192)..<paused]), hz: Self.outHz["bass"]!).max() ?? 1, 0.002,
                          "silent while paused")
        func oneFrame(_ f: [AVAudioFramePosition?]) -> Bool {
            !f.isEmpty && f.allSatisfy { $0 != nil } && Set(f.compactMap { $0 }).count == 1
        }
        XCTAssertTrue(oneFrame(r.d.tailStemStartFramesForTesting))
        await waitUntil("fade", timeout: 10) { r.d.djPhase == .fade && r.d.stemNodesPlayingForTesting() }
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.3)
        r.d.pause()
        await StemAudioProbe.capture(cap, atLeast: 0.4)
        let mainGen = r.d.scheduleGenerationForTesting
        r.d.resume()
        await StemAudioProbe.capture(cap, atLeast: 0.4)
        let z = cap.stop()
        XCTAssertGreaterThan(r.d.scheduleGenerationForTesting, mainGen, "the incoming's stems were rescheduled")
        XCTAssertGreaterThan(levels(Array(z.suffix(8_192)), hz: Self.outHz["bass"]!).max() ?? 0, 0.01, "outgoing heard")
        XCTAssertGreaterThan(levels(Array(z.suffix(8_192)), hz: Self.inHz["bass"]!).max() ?? 0, 0.01, "incoming heard")
        await waitUntil("both decks, each on one frame") {
            oneFrame(r.d.stemStartFramesForTesting()) && (r.d.djPhase == .idle || oneFrame(r.d.tailStemStartFramesForTesting))
        }
        await waitUntil("done", timeout: 10) { r.d.djPhase == .idle }
        XCTAssertTrue(r.d.stemsOnAir && r.d.isPlaying)
    }

    // MARK: - No clock, a stopped engine

    /// BREAK: in `beginDJTransition`, replace the "no tail clock" guard with
    /// `?? StemSync.hostStart(lead: Self.djHandoverLead)` (it mixes on host times).
    func testNoTailClockDeclines() async throws {
        let r = try await onStems()
        let base = r.d.attachedNodeCountForTesting
        r.d.noTailClockForTesting = true
        XCTAssertEqual(r.d.beginDJTransition(spec(r.b)), "no tail clock")
        XCTAssertEqual(r.d.djPhase, .idle)
        XCTAssertFalse(r.d.tailDeckActiveForTesting)
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base)
        XCTAssertTrue(r.d.isPlaying && r.d.stemNodesPlayingForTesting(), "the song plays on")
    }

    func testTailClockWaitCoversThreeBuffers() {
        XCTAssertEqual(NowPlayingDSP.tailClockWait(ioBuffer: 0.005), 0.1)
        XCTAssertEqual(NowPlayingDSP.tailClockWait(ioBuffer: 0.093), 0.279, accuracy: 1e-9)
    }

    /// BREAK: delete both engine guards (`beginDJTransition` and `playTailStems`) — `play(at:)`
    /// on a stopped engine traps.
    func testEngineStoppingDuringTheClockWaitDeclines() async throws {
        let r = try await onStems()
        let base = r.d.attachedNodeCountForTesting
        r.d.engineStopsInTailClockForTesting = true
        XCTAssertEqual(r.d.beginDJTransition(spec(r.b)), "engine stopped")
        XCTAssertFalse(r.d.tailDeckActiveForTesting)
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base)
    }

    /// ▶ with the engine stopping under it: "playing" at the paused spot until the route notice
    /// restarts from there.
    /// BREAK: delete `guard engine.isRunning` in `playTailStems` (traps); drop `isPlaying = true`
    /// where `djResume` gives up (silent and paused); or drop its `playAnchor = nil` (the song
    /// jumps ahead by the pause).
    func testPlayRecoversWhenTheEngineStopsUnderIt() async throws {
        let r = try await onStems()
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 4)))
        await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayheadForTesting() != nil }
        r.d.pause()
        let at = r.d.currentTime
        try await Task.sleep(nanoseconds: 600_000_000)              // a jump would show
        r.d.engineStopsInTailClockForTesting = true
        r.d.resume()
        r.d.engineStopsInTailClockForTesting = false
        XCTAssertTrue(r.d.isPlaying)
        XCTAssertFalse(r.d.tailPlayingForTesting)
        XCTAssertEqual(r.d.currentTime, at, accuracy: 0.05)
        r.d.engineConfigurationChangedForTesting()
        XCTAssertEqual(r.d.djPhase, .idle, "the transition is cut")
        XCTAssertEqual(r.d.currentTime, at, accuracy: 0.1)
        await waitUntil("plays on") { r.d.stemNodesPlayingForTesting() && r.d.currentTime > at + 0.2 }
        XCTAssertLessThan(r.d.currentTime, at + 1)
    }

    /// The same at a plain start (a seek).
    /// BREAK: in `startScheduled`, set `isPlaying = false` when the engine stopped (the notice's
    /// handler does nothing).
    func testAStartThatLosesTheEngineRestartsFromThere() async throws {
        let r = try await onStems()
        r.d.engineStopsInStartForTesting = true
        r.d.seek(toSongSeconds: 5)
        XCTAssertTrue(r.d.isPlaying)
        XCTAssertEqual(r.d.currentTime, 5, accuracy: 0.05)
        r.d.engineConfigurationChangedForTesting()
        await waitUntil("plays on") { r.d.stemNodesPlayingForTesting() && r.d.currentTime > 5.2 }
        XCTAssertLessThan(r.d.currentTime, 6)
    }

    /// BREAK: remove `djClockMisses < Self.djMaxClockMisses` from `djWatchTick` (a try every
    /// retry period).
    func testTheWatchGivesUpAfterTwoClocklessTries() async throws {
        let r = try await onStems()
        r.d.noTailClockForTesting = true
        var reasons: [String] = []
        r.d.onDJDeclined = { reasons.append($0) }
        let s = spec(r.b)
        r.d.armDJ(lead: 60) { s }
        await waitUntil("two tries") { reasons.count >= 2 }
        try await Task.sleep(nanoseconds: 1_500_000_000)            // several retry periods
        XCTAssertEqual(reasons, ["no tail clock", "no tail clock"])
    }

    // MARK: - Parts and stretch

    /// A pad for a part the tail doesn't hold cuts the mix back (nothing on the tail could answer).
    /// BREAK: `tail?.carriesStems != true` in `toggleStemMute`.
    func testUnmutingAPartTheTailLacksCutsTheMix() async throws {
        let r = try await onStems(parts: Self.instrumental)
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 4)))
        XCTAssertEqual(Set(r.d.tailStemNamesForTesting), Self.instrumental)
        r.d.toggleStemMute("drums")
        XCTAssertEqual(r.d.djPhase, .preRoll, "the tail holds the drums")
        r.d.toggleStemMute("vocals")
        XCTAssertEqual(r.d.djPhase, .idle)
    }

    /// A listener off 1× / 0 st: the tail's stretch is set before its start time is chosen, and
    /// the mix runs through without a gap.
    /// BREAK: delete the `t.timePitch.pitch = …` line in `beginDJTransition`.
    func testAStretchedTransitionSetsTheTailBeforeItsClock() async throws {
        let r = try await onStems()
        r.d.setRate(1.06)
        r.d.setPitch(2)
        hostLocksVocalsOff(r.d)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.6)
        var s = spec(r.b)
        s.outRate = 1.04
        s.outPitch = 1
        XCTAssertNil(r.d.beginDJTransition(s))
        XCTAssertEqual(r.d.tailStretchAtClockForTesting?.rate ?? 0, 1.06, accuracy: 0.001)
        XCTAssertEqual(r.d.tailStretchAtClockForTesting?.cents ?? 0, 200, accuracy: 0.5)
        await waitUntil("mixed into B") { r.d.djPhase == .idle && r.d.loadedSongId == "B" }
        XCTAssertLessThan(StemAudioProbe.longestSilence(Array(cap.stop().dropFirst(8_192))), 88, "no gap")
    }

    /// BREAK: in `disposeTail`, delete the `engine.detach(n)` loop.
    func testSeekMidTransitionCutsTheStemTail() async throws {
        let r = try await onStems()
        r.d.toggleStemMute("vocals")
        let base = r.d.attachedNodeCountForTesting
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 3)))
        await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayingForTesting }
        r.d.seek(toSongSeconds: 8)
        XCTAssertEqual(r.d.djPhase, .idle)
        await waitUntil("A on its stems at the target") {
            r.d.stemNodesPlayingForTesting() && r.d.currentTime > 8.1 && r.d.retiringTailCountForTesting == 0
        }
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base)
        XCTAssertEqual(r.d.stemNodeGainsForTesting["vocals"], 0, "still muted")
    }

    /// BREAK: delete `if run.handoverDone { djStartFade() }` in `djSkipDuringPreRoll`, and raise this
    /// pre-roll past the timeout.
    func testSkipDuringTheStemPreRollFadesAtOnce() async throws {
        let r = try await onStems()
        r.d.toggleStemMute("vocals")
        hostLocksVocalsOff(r.d)
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 6)))
        await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayingForTesting }
        XCTAssertTrue(r.d.djSkipDuringPreRoll(fadeSeconds: 0.5))
        await waitUntil("mixed into B", timeout: 4) { r.d.djPhase == .idle && r.d.loadedSongId == "B" }
        XCTAssertTrue(r.d.stemsOnAir)
        XCTAssertEqual(r.d.stemNodeGainsForTesting["vocals"], 0)
    }

    /// A STEM PAD touch in the pre-roll reaches the tail without cutting the mix.
    /// BREAK: restore the unconditional `djCut(reason: "stem mute", …)` in `toggleStemMute`.
    func testStemPadInThePreRollReachesTheTail() async throws {
        let r = try await onStems()
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 3)))
        await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayingForTesting }
        r.d.toggleStemMute("drums")
        r.d.setStemVolume("bass", 0.5)
        XCTAssertEqual(r.d.djPhase, .preRoll)
        XCTAssertEqual(r.d.tailStemGainsForTesting["drums"], 0)
        XCTAssertEqual(r.d.tailStemGainsForTesting["bass"], 0.5)
    }

    /// A touch during the FADE sticks on the incoming.
    /// BREAK: delete the `applyStemGains()` call in `toggleStemMute`.
    func testStemPadDuringTheFadeSticks() async throws {
        let r = try await onStems()
        hostLocksVocalsOff(r.d)
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, fade: 1.5)))
        await waitUntil("fade") { r.d.djPhase == .fade }
        r.d.toggleStemMute("drums")
        XCTAssertEqual(r.d.stemNodeGainsForTesting["drums"], 0)
        await waitUntil("done") { r.d.djPhase == .idle }
        XCTAssertEqual(r.d.mutedStems, ["vocals", "drums"])
        XCTAssertEqual(r.d.stemNodeGainsForTesting["drums"], 0)
    }

    /// A locked (ON) effect keeps its strength through a sweep of the same effect.
    /// BREAK: remove `!on,` from the texture branch of `applyEffect`.
    func testASweepNeverChangesALockedEffect() async throws {
        let r = try await onStems()
        r.d.setEffect(.filter, enabled: true)
        r.d.setEffectStrength(.filter, 0.3)
        let locked = r.d.filterBandFrequencyForTesting
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, fade: 1.5, texture: (.filter, 0.95))))
        await waitUntil("fade") { r.d.djPhase == .fade }
        XCTAssertEqual(r.d.filterBandFrequencyForTesting, locked, accuracy: 1)
        await waitUntil("post-roll") { r.d.djPhase == .postRoll || r.d.djPhase == .idle }
        XCTAssertEqual(r.d.filterBandFrequencyForTesting, locked, accuracy: 1)
    }

    /// BREAK: delete the "stems streaming" decline in `beginDJTransition`.
    func testStreamingStemsStillDecline() async throws {
        let r = try await onStems()
        r.d.setStemFrontierForTesting(13)
        XCTAssertEqual(r.d.beginDJTransition(spec(r.b)), "stems streaming")
        XCTAssertFalse(r.d.tailDeckActiveForTesting)
    }

    /// BREAK: in `engage`, set `_stemMode = true` without the `if wireStems()` check (silence).
    func testIncomingWithoutStemsStartsOnTheFullMix() async throws {
        let r = try await onStems(incomingStems: false)
        hostLocksVocalsOff(r.d)
        XCTAssertNil(r.d.beginDJTransition(spec(r.b)))
        await waitUntil("fade") { r.d.djPhase == .fade }
        XCTAssertFalse(r.d.stemsOnAir)
        await waitUntil("the full song sounds") { r.d.mainVoiceRenderingForTesting() }
        await waitUntil("done") { r.d.djPhase == .idle }
    }

    /// Locks off: exactly the old mix (full file on the tail, a mute cuts back).
    /// BREAK: `let carryStems = _stemMode` (ignore the switch).
    func testLocksOffIsTheOldBehaviour() async throws {
        let r = try await onStems()
        var off = spec(r.b, preRoll: 3)
        off.locksThroughMix = false
        let base = r.d.attachedNodeCountForTesting
        XCTAssertNil(r.d.beginDJTransition(off))
        XCTAssertTrue(r.d.tailStemNamesForTesting.isEmpty)
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base + 9)
        r.d.toggleStemMute("vocals")
        XCTAssertEqual(r.d.djPhase, .idle, "a mute cuts the full-file tail back")
    }

    // MARK: - Interruption / route change on a stem tail

    private enum Disruption { case engineStop, interruption }

    /// Cut the mix with the system stopping the engine, in the pre-roll (the outgoing carries on)
    /// or mid-fade (the incoming does): the right song, from where it was, vocals still off, no
    /// tail node left.
    private func disrupt(_ how: Disruption, midFade: Bool) async throws {
        let r = try await onStems()
        r.d.toggleStemMute("vocals")
        hostLocksVocalsOff(r.d)
        let base = r.d.attachedNodeCountForTesting
        XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: midFade ? 0.6 : 6, fade: 3)))
        if midFade {
            await waitUntil("mid-fade") {
                r.d.djPhase == .fade && r.d.stemNodesPlayingForTesting() && r.d.currentTime > 0.5
            }
        } else {
            await waitUntil("tail on air") { !r.d.stemNodesPlayingForTesting() && r.d.tailPlayingForTesting }
        }
        let at = r.d.currentTime
        switch how {
        case .engineStop:
            r.d.simulateEngineStopForTesting()
        case .interruption:
            r.d.simulateInterruptionForTesting(began: true)
            XCTAssertFalse(r.d.isPlaying)
            try await Task.sleep(nanoseconds: 500_000_000)          // a jump would show
            r.d.simulateInterruptionForTesting(began: false)
        }
        XCTAssertEqual(r.d.djPhase, .idle)
        XCTAssertEqual(r.d.loadedSongId, midFade ? "B" : "pdj_djblend_out")
        XCTAssertEqual(r.d.currentTime, at, accuracy: 0.15, "from where it was")
        await waitUntil("plays on") {
            r.d.isPlaying && r.d.stemNodesPlayingForTesting() && r.d.currentTime > at + 0.3
                && r.d.retiringTailCountForTesting == 0
        }
        XCTAssertFalse(r.d.tailDeckActiveForTesting)
        XCTAssertEqual(r.d.attachedNodeCountForTesting, base, "no tail node left")
        XCTAssertEqual(r.d.mutedStems, ["vocals"])
        XCTAssertEqual(r.d.stemNodeGainsForTesting["vocals"], 0)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.5)
        let y = cap.stop()
        XCTAssertLessThan(levels(y, hz: Self.vocalHz).max() ?? 1, 0.002, "no voice")
        XCTAssertGreaterThan(levels(y, hz: (midFade ? Self.inHz : Self.outHz)["bass"]!).max() ?? 0, 0.04, "the right song")
    }

    /// BREAK (all four): delete the `djCut(reason:)` line in `handleEngineConfigurationChange` /
    /// `handleInterruption`.
    func testRouteChangeInTheStemPreRoll() async throws { try await disrupt(.engineStop, midFade: false) }
    func testRouteChangeMidStemFade() async throws { try await disrupt(.engineStop, midFade: true) }
    func testInterruptionInTheStemPreRoll() async throws { try await disrupt(.interruption, midFade: false) }
    func testInterruptionMidStemFade() async throws { try await disrupt(.interruption, midFade: true) }

    // MARK: - A vinyl slice

    /// The outgoing is a slice 5 s into a shared side file; its stems are per song. The stem tail
    /// counts from the SONG's start: "other" turns from 440 to 990 Hz at song second 4.
    /// BREAK: in `scheduleTailStems`, `atSeconds: pos + 5` (the side's position).
    func testAVinylSliceLeavesOnItsStemsFromTheRightPlace() async throws {
        try skipUnlessAudioDevice()
        let outID = "pdj_djblend_slice"
        var parts: [String: URL] = [:]
        for n in ["vocals", "drums", "bass"] { parts[n] = try wav(10, tones: [Self.outHz[n]!]) }
        parts["other"] = try wav(10, tones: [440], then: (at: 4, tones: [990]))
        let side = try wav(20, tones: [150])
        let b = try wav(10, tones: MixEngine.stemNames.map { Self.inHz[$0]! })
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        d.profileStemResolve = { $0 == outID ? parts : nil }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: side, startMs: 5_000, lengthMs: 10_000, atSeconds: 1, songId: outID, play: true, stemKey: outID)
        await StemAudioProbe.wait(timeout: 8) { d.isReady }
        XCTAssertTrue(d.isReady, "the DSP engaged")
        XCTAssertTrue(d.applyStemMode(true))
        await waitUntil("on its stems") { d.stemsOnAir && d.stemHandover == nil && d.stemNodesPlayingForTesting() }
        XCTAssertNil(d.beginDJTransition(spec(b, preRoll: 6)))
        XCTAssertEqual(try XCTUnwrap(d.tailStartSongSecondsForTesting), d.currentTime, accuracy: 0.25)
        await waitUntil("tail on air") { !d.stemNodesPlayingForTesting() && d.tailPlayingForTesting }
        let cap = d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.4)
        var y = cap.stop()
        XCTAssertLessThan(d.currentTime, 3.9, "measured before the turn")
        XCTAssertGreaterThan(levels(y, hz: 440).max() ?? 0, 0.04)
        XCTAssertLessThan(levels(y, hz: 990).max() ?? 1, 0.002)
        await waitUntil("past the turn") { d.currentTime > 4.4 }
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 0.4)
        y = cap.stop()
        XCTAssertEqual(d.djPhase, .preRoll)
        XCTAssertGreaterThan(levels(y, hz: 990).max() ?? 0, 0.04)
        XCTAssertLessThan(levels(y, hz: 440).max() ?? 1, 0.002)
    }

    // MARK: - The moves, 5 ms at a time (DJFINE)

    /// Tones that are orthogonal over one 5 ms (220 sample) block, so each reads exactly in it.
    private static func fine(_ k: Int) -> Double { Double(k) * 44_100 / 220 }
    private static let fineOut: [String: Double] = ["vocals": fine(15), "drums": fine(2), "bass": fine(3), "other": fine(4)]
    private static let fineIn: [String: Double] = ["vocals": fine(15), "drums": fine(6), "bass": fine(7), "other": fine(8)]

    private func fineLevels(_ block: ArraySlice<Float>, hz: Double) -> Double {
        var re = 0.0, im = 0.0
        for (i, v) in block.enumerated() {
            let p = 2 * .pi * hz * Double(i) / 44_100
            re += Double(v) * cos(p)
            im += Double(v) * sin(p)
        }
        return 2 * (re * re + im * im).squareRoot() / Double(block.count)
    }

    /// A on its full mix (or its stems), B ready.
    private func fineDeck(stems: Bool) async throws -> Deck {
        try skipUnlessAudioDevice()
        let outID = "pdj_djblend_fine", inID = "pdj_djblend_in"
        var sets: [String: [String: URL]] = [:]
        for (id, tones) in [(outID, Self.fineOut), (inID, Self.fineIn)] {
            var parts: [String: URL] = [:]
            for n in MixEngine.stemNames { parts[n] = try wav(id == outID ? 14 : 10, tones: [tones[n]!]) }
            sets[id] = parts
        }
        let a = try wav(14, tones: MixEngine.stemNames.map { Self.fineOut[$0]! })
        let b = try wav(10, tones: MixEngine.stemNames.map { Self.fineIn[$0]! })
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let ledger = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: ledger) }
        let d = NowPlayingDSP(burns: BurnStore(rips: rips, fileURL: ledger))
        d.profileStemResolve = { sets[$0] }
        addTeardownBlock { @MainActor in d.disengage() }
        d.engage(url: a, startMs: nil, lengthMs: nil, atSeconds: 2, songId: outID, play: true, stemKey: outID)
        await StemAudioProbe.wait(timeout: 8) { d.isReady }
        XCTAssertTrue(d.isReady, "the DSP engaged")
        if stems {
            XCTAssertTrue(d.applyStemMode(true))
            await waitUntil("A on its stems") { d.stemsOnAir && d.stemHandover == nil && d.stemNodesPlayingForTesting() }
        } else {
            await waitUntil("A sounding") { d.mainVoiceRenderingForTesting() }
        }
        return Deck(d: d, b: b)
    }

    /// Print `y[from..<to]` in 5 ms blocks; returns each tone's worst step (dB) from its level in
    /// the window's first 100 ms, over the blocks ending by `judged`.
    @discardableResult
    private func printFine(_ name: String, _ y: [Float], from: Int, to: Int, tones: [(String, Double)],
                           marks: [(label: String, at: Int)], judged: Int = .max) -> [String: Double] {
        let n = 220
        var rows: [(at: Int, v: [Double], peak: Float)] = []
        var i = max(0, from)
        while i + n <= min(y.count, to) {
            let block = y[i..<(i + n)]
            rows.append((i, tones.map { fineLevels(block, hz: $0.1) }, block.map { abs($0) }.max() ?? 0))
            i += n
        }
        var lines = ["DJFINE \(name) marks=" + marks.map { "\($0.label)@\($0.at)" }.joined(separator: " "),
                     "DJFINE \(name) start peak " + tones.map { $0.0 }.joined(separator: " ")]
        for r in rows {
            let here = marks.filter { $0.at >= r.at && $0.at < r.at + n }.map { " <-\($0.label)" }.joined()
            lines.append("DJFINE \(name) \(r.at) " + String(format: "%.4f ", r.peak)
                         + r.v.map { String(format: "%.4f", $0) }.joined(separator: " ") + here)
        }
        var worst: [String: Double] = [:]
        for (k, tone) in tones.enumerated() {
            let head = rows.prefix(20).map { $0.v[k] }
            let ref = head.reduce(0, +) / Double(max(1, head.count))
            guard ref > 0.01 else { continue }
            worst[tone.0] = rows.filter { $0.at + n <= judged }.map { abs(20 * log10(max($0.v[k], 1e-9) / ref)) }.max() ?? 99
        }
        lines.append("DJFINE \(name) worst dB " + worst.sorted { $0.key < $1.key }
            .map { "\($0.key)=" + String(format: "%.2f", $0.value) }.joined(separator: " "))
        print(lines.joined(separator: "\n"))
        return worst
    }

    private static let fineOutTones: [(String, Double)] = MixEngine.stemNames.map { ($0, fineOut[$0]!) }

    private enum Move { case tail, handBack }

    /// One move, captured: main → tail (`.tail`), or a cut mix's tail → main (`.handBack`, by a
    /// stem pad the full-file tail can't answer).
    private func measure(_ name: String, _ move: Move, stems: Bool, rate: Double = 1, glide: Bool = false,
                         assert: Bool) async throws {
        let r = try await fineDeck(stems: stems)
        if rate != 1 { r.d.setRate(rate) }
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 1)
        var mark = cap.count
        var plan = spec(r.b, preRoll: glide ? 2 : 6)
        if glide { plan.outRate = 1.05; plan.outPitch = 1 }
        var landedAt = Int.max
        r.d.onHandoverLandedForTesting = { landedAt = min(landedAt, cap.count) }
        XCTAssertNil(r.d.beginDJTransition(plan))
        await waitUntil("tail on air") {
            r.d.tailPlayingForTesting && !r.d.stemNodesPlayingForTesting() && !r.d.mainVoiceRenderingForTesting()
        }
        XCTAssertNotEqual(landedAt, .max, "the landing was seen")
        var done = cap.count
        if glide { XCTAssertEqual(r.d.tailRateForTesting ?? 0, 1, accuracy: 0.01, "no glide while the copies overlap") }
        if move == .handBack {
            await StemAudioProbe.capture(cap, atLeast: 0.8)
            mark = cap.count
            r.d.toggleStemMute("vocals")               // the full file: nothing audible changes
            XCTAssertTrue(r.d.djReturningForTesting, "the cut hands the song back")
            await waitUntil("handed back") { !r.d.djReturningForTesting && !r.d.tailDeckActiveForTesting }
            done = cap.count
        }
        await StemAudioProbe.capture(cap, atLeast: 0.9)
        if glide { await waitUntil("the glide runs after the landing") { (r.d.tailRateForTesting ?? 0) > 1.04 } }
        let y = cap.stop()
        // With a glide the level is printed, not judged: the glide begins at the landing, and the
        // time-stretch alone then dips single tones by 10+ dB (testFineControlGlidePrints). What is
        // asserted is that no glide runs while the copies overlap (above); the same moves without a
        // glide are judged in full (testFineFullFileTailMove, testFineStemTailMove).
        let worst = printFine(name, y, from: mark - 8_820, to: done + (glide ? 6_615 : 30_870), tones: Self.fineOutTones,
                              marks: [(move == .tail ? "begin" : "cut", mark), ("landed", done)])
        XCTAssertEqual(worst.count, 4, "all four tones were read")
        guard assert else { return }
        for (tone, db) in worst { XCTAssertLessThan(db, 0.5, "\(tone) steps \(db) dB across the move") }
    }

    func testFineFullFileTailMove() async throws { try await measure("fullMove", .tail, stems: false, assert: true) }
    func testFineFullFileTailMoveAtTempo106() async throws {
        try await measure("fullMove106", .tail, stems: false, rate: 1.06, assert: false)
    }
    func testFineHandBackOfACutMix() async throws { try await measure("handBack", .handBack, stems: false, assert: true) }
    func testFineHandBackOfACutMixAtTempo106() async throws {
        try await measure("handBack106", .handBack, stems: false, rate: 1.06, assert: false)
    }
    func testFineFullTailMoveWithAGlide() async throws {
        try await measure("glideFull", .tail, stems: false, glide: true, assert: false)
    }
    func testFineStemTailMoveWithAGlide() async throws {
        try await measure("glideStem", .tail, stems: true, glide: true, assert: false)
    }
    /// The stem move over its whole length (no glide, so no stretcher dips to excuse).
    func testFineStemTailMove() async throws { try await measure("stemMove", .tail, stems: true, assert: true) }

    /// Control, no transition: a deck held at tempo 1.06, 3 s. Prints only.
    func testFineControlRate106Prints() async throws {
        let r = try await fineDeck(stems: false)
        r.d.setRate(1.06)
        try await Task.sleep(nanoseconds: 500_000_000)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 3)
        let y = cap.stop()
        printFine("controlRate106", y, from: 4_410, to: y.count, tones: Self.fineOutTones, marks: [])
    }

    /// Control, no transition: the main deck's tempo and pitch stepped from neutral toward 1.05 /
    /// +1 semitone over 2 s, one step per conductor tick (as a tail's glide is). Prints only: the
    /// 200 ms before the first step and the 400 ms after it.
    func testFineControlGlidePrints() async throws {
        let r = try await fineDeck(stems: false)
        let cap = r.d.captureMixForTesting()
        cap.start()
        await StemAudioProbe.capture(cap, atLeast: 1)
        let mark = cap.count
        let start = Date()
        var p = 0.0
        while p < 0.35 {
            try await Task.sleep(nanoseconds: UInt64(NowPlayingDSP.djTickSeconds * 1_000_000_000))
            p = min(1, Date().timeIntervalSince(start) / 2)
            r.d.setRate(1 + 0.05 * p)
            r.d.setPitch(p)
        }
        let y = cap.stop()
        printFine("controlGlide", y, from: mark - 8_820, to: mark + 17_640, tones: Self.fineOutTones,
                  marks: [("glide", mark)])
    }

    /// The incoming's first moments after an immediate (no pre-roll) skip mix, with a stem tail
    /// and (for comparison) a full-file one. Prints only. `expect` is the incoming's level the
    /// equal-power fade implies from the outgoing's in the same block.
    func testFineIncomingAfterAnImmediateSkipPrints() async throws {
        for stems in [true, false] {
            let r = try await fineDeck(stems: stems)
            let cap = r.d.captureMixForTesting()
            cap.start()
            await StemAudioProbe.capture(cap, atLeast: 1)
            let begin = cap.count
            var fade = begin
            if stems { hostLocksVocalsOff(r.d) }
            let host = r.d.onDJFadeStart
            r.d.onDJFadeStart = { song in fade = cap.count; return host?(song) ?? true }
            XCTAssertNil(r.d.beginDJTransition(spec(r.b, preRoll: 0, fade: 1,
                                                    stems: stems ? Set(MixEngine.stemNames) : nil)))
            await waitUntil("mixed into B") { r.d.djPhase == .idle && r.d.loadedSongId == "B" }
            await StemAudioProbe.capture(cap, atLeast: 0.3)
            let y = cap.stop()
            let name = stems ? "skipStem" : "skipFull"
            let out = Self.fineOut["bass"]!, inc = Self.fineIn["bass"]!
            printFine(name, y, from: fade - 8_820, to: fade + 35_280, tones: [("outBass", out), ("inBass", inc)],
                      marks: [("begin", begin), ("fadeStart", fade)])
            // From the incoming's first sound: 300 ms, measured against what the fade implies.
            let before = stride(from: max(0, begin - 4_400), to: begin, by: 220).map { fineLevels(y[$0..<($0 + 220)], hz: out) }
            let ref = max(0.001, before.reduce(0, +) / Double(max(1, before.count)))
            var i = max(0, fade - 8_820)
            while i + 220 <= y.count, fineLevels(y[i..<(i + 220)], hz: inc) < 0.001 { i += 220 }
            var lines = ["DJFINE \(name) incoming: first heard at \(i) (fadeStart@\(fade)); offset ms, in, expect"]
            let first = i
            while i + 220 <= min(y.count, first + 13_230) {
                let o = min(1, fineLevels(y[i..<(i + 220)], hz: out) / ref)
                let n = fineLevels(y[i..<(i + 220)], hz: inc)
                lines.append("DJFINE \(name) in+\((i - first) * 1000 / 44_100) " + String(format: "%.4f %.4f", n,
                             ref * (1 - o * o).squareRoot()))
                i += 220
            }
            print(lines.joined(separator: "\n"))
            r.d.disengage()
        }
    }

    // MARK: - Through SetlistPlayer

    private struct Rig {
        let rips: RipsStore; let burns: BurnStore; let seq: SetlistPlayer; let dsp: NowPlayingDSP
        let player: PlayerEngine
    }

    private func rig(_ ids: [String], seconds: Double = 12) throws -> Rig {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        rips.setManifest(Dictionary(uniqueKeysWithValues: ids.map { ($0, RipsStore.ManifestEntry(key: "rips/\($0).mp3", source: "digital")) }))
        let burns = try MixBurnFixture.burnStore(ids: ids, rips: rips, lengths: Dictionary(uniqueKeysWithValues: ids.map { ($0, seconds) }))
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let dsp = NowPlayingDSP(burns: burns)
        seq.dsp = dsp
        seq.djTimings = { DJMode.Timings(lead: 3, fade: 0.8, glide: 0.3) }
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djblend-loud-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheURL) }
        seq.loudnessCache = LoudnessCache(fileURL: cacheURL)
        addTeardownBlock { @MainActor in seq.stop(); dsp.disengage() }
        return Rig(rips: rips, burns: burns, seq: seq, dsp: dsp, player: player)
    }

    private func writeStems(_ r: Rig, _ ids: [String]) throws {
        let part = try StemAudioProbe.bundled("stem-noise-12s", in: Self.self)
        for id in ids {
            let dir = try XCTUnwrap(r.burns.localURL(forSong: id)).deletingLastPathComponent()
            for n in MixEngine.stemNames { try part.write(to: dir.appendingPathComponent("stem-\(id)-\(n).mp3")) }
            XCTAssertTrue(r.burns.stemsBurned(forSong: id))
        }
    }

    /// Skips ONLY a host with no output device — so a DJ Mode that fails to engage FAILS.
    private func skipUnlessAudioDevice() throws {
        let probe = AVAudioEngine()
        _ = probe.mainMixerNode
        try? probe.start()
        defer { probe.stop() }
        try XCTSkipUnless(probe.isRunning, "no audio device on this test host")
    }

    private func startDJ(_ r: Rig, _ ids: [String]) async throws {
        try skipUnlessAudioDevice()
        r.seq.play(ids.map { SetlistPlayer.Item(id: $0, title: $0, artist: "A") })
        await waitUntil("\(ids[0]) playing") { r.rips.nowPlaying?.songId == ids[0] }
        r.seq.setDJMode(true)
        await StemAudioProbe.wait(timeout: 8) { r.dsp.isReady }
        XCTAssertTrue(r.dsp.isReady, "DJ Mode engaged the DSP")
        await waitUntil("engaged + armed") { r.seq.mixEngaged && r.dsp.djArmed }
        if !r.dsp.isPlaying { r.dsp.resume() }
    }

    // MARK: The EQ bass swap (§4.4 rung 2)

    /// DJ on, beats at 120 BPM, no stems unless `stems`.
    private func swapRig(_ ids: [String], stems: Bool = false, grids: Bool = true,
                         change: (inout DJModeSettings) -> Void = { _ in }) async throws -> Rig {
        let r = try rig(ids)
        if stems { try writeStems(r, ids) }
        var cfg = DJModeSettings.allOn
        cfg.jumpIn = false
        change(&cfg)
        let settings = cfg
        r.seq.djModeSettings = { settings }
        r.seq.djDeviceAllowsBlend = { true }
        r.seq.djSongFacts = { _ in DJMode.SongFacts(camelot: "8A") }
        // 240 BPM: four bars are 4 s, and fit in the second half of a 12 s song.
        let grid = BeatFit(beatSeconds: 0.25, originSeconds: 0, onBar: true, residualSeconds: 0)
        var map = SongMap(lengthMs: 12_000)
        if grids { map.beatFits = ["in": grid, "out": grid] }
        map.trust.bars = true
        let built = map
        r.seq.djSongMap = { _ in built }
        try await startDJ(r, ids)
        return r
    }

    /// BREAK: remove the `djBassSwap` block in `djMakeTransition`, or `|| djModeSettings().bassSwap`
    /// in `armDJ` together with `stemBlends` off.
    func testSongsWithoutStemsSwapTheBassAtTheEnd() async throws {
        let r = try await swapRig(["a", "b"]) { $0.stemBlends = false }
        await waitUntil("swapping into b", timeout: 15) { r.seq.index == 1 && r.dsp.djBlending }
        XCTAssertEqual(r.dsp.djBlendForTesting?.blend.schedule.kind, .bassSwapEQ)
        XCTAssertFalse(r.dsp.stemsOnAir)
    }

    /// BREAK: in `djMakeTransition` `return` the crossfade on the stem blend's `.no`.
    func testAHotDeviceSwapsTheBassInsteadOfTheStems() async throws {
        let r = try await swapRig(["a", "b"], stems: true)
        r.seq.djDeviceAllowsBlend = { false }
        await waitUntil("swapping into b", timeout: 15) { r.seq.index == 1 && r.dsp.djBlending }
        XCTAssertEqual(r.dsp.djBlendForTesting?.blend.schedule.kind, .bassSwapEQ)
    }

    /// Stems on disk, their levels not measured: the swap waits for its latest start (8 s less the
    /// lead and slack), not the glide's length before it.
    /// BREAK: pass `holdForStems: false` in `djMakeTransition`.
    func testUnmeasuredStemsHoldTheSwapBack() async throws {
        let r = try await swapRig(["a", "b"], stems: true)
        r.seq.djTimings = { DJMode.Timings(lead: 3, fade: 0.8, glide: 6) }
        await waitUntil("the swap begins", timeout: 15) { r.dsp.djPhase == .preRoll }
        XCTAssertGreaterThan(r.dsp.currentTime, 4.5)
        await waitUntil("swapping", timeout: 15) { r.seq.index == 1 && r.dsp.djBlending }
        XCTAssertEqual(r.dsp.djBlendForTesting?.blend.schedule.kind, .bassSwapEQ)
    }

    /// BREAK: drop `cfg.bassSwap,` from the swap's condition in `djMakeTransition`.
    func testTheBassSwapSwitchedOffCrossfades() async throws {
        let r = try await swapRig(["a", "b"]) { $0.bassSwap = false }
        await waitUntil("mixing into b", timeout: 15) { r.seq.index == 1 && r.dsp.djPhase == .fade }
        XCTAssertNil(r.dsp.djBlendForTesting)
        XCTAssertEqual(r.dsp.djShelfDbForTesting.main, 0)
    }

    /// A vinyl side with no beat grid. BREAK: in `DJBlendTiming.bassSwap` make up a 120 BPM grid
    /// when there is none.
    func testSongsWithoutABeatGridCrossfade() async throws {
        let r = try await swapRig(["a", "b"], grids: false)
        await waitUntil("mixing into b", timeout: 15) { r.seq.index == 1 && r.dsp.djPhase == .fade }
        XCTAssertNil(r.dsp.djBlendForTesting)
    }

    /// ⏭ is as before: without stems it crossfades.
    /// BREAK: drop `skipFade == nil,` from the swap's condition.
    func testNextWithoutStemsStillCrossfades() async throws {
        let r = try await swapRig(["a", "b"])
        r.seq.skipNext(fast: true)
        await waitUntil("mixing into b") { r.seq.index == 1 && r.dsp.djPhase == .fade }
        XCTAssertNil(r.dsp.djBlendForTesting)
    }

    // MARK: Entering at the second chorus (§5.3)

    /// A set whose songs may all be entered at 6 s (the blend's swap then puts the entry at 4 s).
    private func jumpRig(_ ids: [String], prepare: (Rig) -> Void = { _ in },
                         change: (inout SongMap) -> Void = { _ in }) async throws -> Rig {
        let r = try rig(ids)
        try writeStems(r, ids)
        r.seq.djModeSettings = { .allOn }
        r.seq.djDeviceAllowsBlend = { true }
        r.seq.djSongFacts = { _ in DJMode.SongFacts(camelot: "8A") }
        r.seq.djHeardBefore = { _ in true }
        let grid = BeatFit(beatSeconds: 0.5, originSeconds: 0, onBar: true, residualSeconds: 0)
        let shares = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])
        var map = SongMap(lengthMs: 12_000)
        map.beatFits = ["in": grid, "out": grid, "jump": grid]
        map.stemPower = ["in": shares, "out": shares, "jump": shares]
        map.trust.bars = true
        map.chorusEntryMs = 6_000
        change(&map)
        let built = map
        r.seq.djSongMap = { _ in built }
        allowAJump(r.seq)
        prepare(r)
        try await startDJ(r, ids)
        return r
    }

    /// A new player has three transitions to make before its first jump.
    private func allowAJump(_ seq: SetlistPlayer) {
        for _ in 0..<DJJumpPacer.transitionsBetween { seq.djNoteTransitionForTesting(jumped: false) }
    }

    /// BREAK: remove `incoming.jumpSeconds = blend.entrySeconds` from `djMakeTransition`; for the
    /// samples, `djRide?.jumped = dsp.djDidJump` from `djIncomingEngaged`.
    func testAMixEntersAtTheSecondChorusAndThePlayIsJudgedFromThere() async throws {
        var samples: [(id: String, position: Int, length: Int?)] = []
        let r = try await jumpRig(["a", "b"]) { r in
            r.seq.onPositionSample = { samples.append(($0, $1, $2)) }
        }
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.djDidJump)
        XCTAssertGreaterThan(r.dsp.currentTime, 3.4, "in at the chorus lead-in, not the top")
        XCTAssertEqual(r.dsp.djMainPartGainsForTesting["vocals"], 0, "the verse voice is off")
        XCTAssertEqual(r.seq.djScrubberTicks(songId: "b").first ?? 0, 4, accuracy: 0.6)
        await waitUntil("b was sampled") { samples.contains { $0.id == "b" } }
        let first = try XCTUnwrap(samples.first { $0.id == "b" })
        XCTAssertLessThan(first.position, 2_500, "measured from the entry")
        XCTAssertLessThan(first.length ?? .max, 9_000)
        r.seq.skipPrevious()
        await waitUntil("a from its top") { r.seq.index == 0 && r.seq.isAudiblyPlaying && r.dsp.currentTime < 2 }
    }

    /// BREAK: in the DSP's fade start, make `jump` `inc.jumpSeconds` whether or not it `conducts`.
    func testStemsThatDoNotLoadStartAtTheTop() async throws {
        let r = try await jumpRig(["a", "b"]) { $0.dsp.dropIncomingStemsForTesting = true }
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertFalse(r.dsp.djDidJump)
        XCTAssertLessThan(r.dsp.currentTime, 2)
    }

    /// BREAK (per row): remove that clause from `djMayJump`.
    func testSongsThatAlwaysStartAtTheTop() throws {
        struct Case {
            var name: String
            var prepare: (SetlistPlayer) -> Void = { _ in }
            var next: (inout SetlistPlayer.Item) -> Void = { _ in }
            var nextId = "b"
        }
        let cases = [
            Case(name: "first listen", prepare: { $0.djHeardBefore = { _ in false } }),
            Case(name: "liked", prepare: { $0.djIsLiked = { _ in true } }),
            Case(name: "next-up pick", next: { $0.djUserNext = true }),
            Case(name: "repeat", next: { $0.repeatCount = 2 }),
            Case(name: "the same song again", nextId: "a"),
            Case(name: "setting off", prepare: { seq in
                var cfg = DJModeSettings.allOn
                cfg.jumpIn = false
                seq.djModeSettings = { cfg }
            }),
            Case(name: "too soon after a jump", prepare: { $0.djNoteTransitionForTesting(jumped: true) }),
        ]
        let cur = SetlistPlayer.Item(id: "a", title: "a", artist: "A")
        let r = try rig(["a", "b"])
        r.seq.djModeSettings = { .allOn }
        r.seq.djHeardBefore = { _ in true }
        XCTAssertFalse(r.seq.djMayJump(into: SetlistPlayer.Item(id: "b", title: "b", artist: "A"), after: cur),
                       "just launched")
        allowAJump(r.seq)
        XCTAssertTrue(r.seq.djMayJump(into: SetlistPlayer.Item(id: "b", title: "b", artist: "A"), after: cur))
        for c in cases {
            let r = try rig(["a", "b"])
            r.seq.djModeSettings = { .allOn }
            r.seq.djHeardBefore = { _ in true }
            allowAJump(r.seq)
            c.prepare(r.seq)
            var next = SetlistPlayer.Item(id: c.nextId, title: c.nextId, artist: "A")
            c.next(&next)
            XCTAssertFalse(r.seq.djMayJump(into: next, after: cur), c.name)
        }
    }

    /// History, the skip tracker and the play count, wired as the app wires them.
    private final class Ledger {
        var counted: [String] = []
        var started: [String] = []
    }

    private func wirePlays(_ r: Rig) -> (PlayHistoryStore, SkipTracker, Ledger) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djjump-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let history = PlayHistoryStore(fileURL: url)
        let tracker = SkipTracker()
        let log = Ledger()
        tracker.history = history
        tracker.noteListened = { history.noteListened(eventId: $0, fraction: $1) }
        history.onRecord = { log.started.append($0.songId); tracker.noteTrackStarted($0) }
        history.onResume = { tracker.noteTrackResumed($0) }
        r.rips.onPlay = {
            let id = SongVariant.baseId($0)
            guard PlayCountLedger.shared.shouldCount(songId: id) else { return }
            log.counted.append(id)
            _ = history.record(songId: id, context: .browser)
        }
        r.seq.onAdvanceAway = { tracker.noteAdvanceAway(songId: $0, positionMs: $1, durationMs: $2) }
        r.seq.onPositionSample = { tracker.samplePosition(songId: $0, positionMs: $1, durationMs: $2) }
        r.seq.onTrackRestart = { tracker.noteTrackRestarted(songId: $0) }
        return (history, tracker, log)
    }

    /// Entered at 4 s of 12 and left at about 6.5: 2.5 of the 8 s planned (a skip), though more than
    /// half of the file has gone by. BREAK: remove `djRide?.jumped = dsp.djDidJump` (the fraction);
    /// `stampGrowingNowPlaying(…)` in `djIncomingEngaged` (the play).
    func testAJumpedSongIsOnePlayJudgedOnWhatWasPlanned() async throws {
        var wired: (PlayHistoryStore, SkipTracker, Ledger)?
        let r = try await jumpRig(["a", "b", "c"]) { wired = self.wirePlays($0) }
        let (history, tracker, log) = try XCTUnwrap(wired)
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.djDidJump)
        await waitUntil("a little of b has played", timeout: 10) { r.dsp.currentTime >= 6.4 }
        r.seq.skipNext()
        await waitUntil("on to c") { r.seq.index == 2 }
        XCTAssertEqual(log.counted.filter { $0 == "b" }.count, 1)
        XCTAssertEqual(log.started.filter { $0 == "b" }.count, 1)
        let plays = history.events.filter { $0.songId == "b" }
        XCTAssertEqual(plays.count, 1)
        XCTAssertLessThan(try XCTUnwrap(plays.first?.listenedFraction), 0.5)
        XCTAssertEqual(plays.first?.wasSkipped, true)
        withExtendedLifetime((history, tracker)) {}
    }

    /// The seek back and forward again leaves no tick between them to notice it.
    /// BREAK: remove `if seconds < ride.entrySeconds - 1 { ride.jumped = false }` from `djNoteSeek`.
    func testScrubbingBackBeforeTheEntryMeasuresTheWholeSongInOnePlay() async throws {
        var wired: (PlayHistoryStore, SkipTracker, Ledger)?
        var samples: [(position: Int, length: Int?)] = []
        let r = try await jumpRig(["a", "b"]) { r in
            let w = self.wirePlays(r)
            wired = w
            r.seq.onPositionSample = { id, position, length in
                if id == "b" { samples.append((position, length)) }
                w.1.samplePosition(songId: id, positionMs: position, durationMs: length)
            }
        }
        let (history, tracker, log) = try XCTUnwrap(wired)
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.djDidJump)
        await waitUntil("past the handover") { !r.dsp.djTransitioning }
        r.dsp.seek(toSongSeconds: 0.5)
        r.dsp.seek(toSongSeconds: 6.5)
        samples = []
        await waitUntil("sampled again") { !samples.isEmpty }
        XCTAssertGreaterThanOrEqual(samples.first?.position ?? 0, 6_400, "the song's own clock")
        XCTAssertGreaterThan(samples.first?.length ?? 0, 11_000, "the whole song")
        XCTAssertEqual(r.seq.djScrubberTicks(songId: "b"), [])
        tracker.checkpoint()
        XCTAssertEqual(log.counted.filter { $0 == "b" }.count, 1)
        let plays = history.events.filter { $0.songId == "b" }
        XCTAssertEqual(plays.count, 1)
        XCTAssertGreaterThan(plays.first?.listenedFraction ?? 0, 0.5)
    }

    /// BREAK: read `["in"]` for `beatFits?["jump"]` (first) or `stemPower["jump"]` (second) in
    /// `djStemBlend`. The third pins that a map with no chorus entry never jumps.
    func testAMapWithoutTheChorusMeasurementsNeverJumps() async throws {
        let cases: [(String, (inout SongMap) -> Void)] = [
            ("no beat fit at the chorus", { $0.beatFits?["jump"] = nil }),
            ("no stem power at the chorus", { $0.stemPower["jump"] = nil }),
            ("no chorus entry", { $0.chorusEntryMs = nil }),
        ]
        for (name, change) in cases {
            let r = try await jumpRig(["a", "b"], change: change)
            await waitUntil("\(name): advanced into b", timeout: 15) { r.seq.index == 1 }
            XCTAssertFalse(r.dsp.djDidJump, name)
            XCTAssertLessThan(r.dsp.currentTime, 2, name)
            r.seq.stop()
            r.dsp.disengage()
        }
    }

    /// Pins today's behaviour: only a blend's arriving song is ever entered late.
    func testTheFirstSongOfASetStartsAtTheTop() async throws {
        let r = try await jumpRig(["a", "b"])
        XCTAssertLessThan(r.dsp.currentTime, 3)
        XCTAssertFalse(r.dsp.djDidJump)
        XCTAssertEqual(r.seq.djScrubberTicks(songId: "a"), [])
    }

    /// A jumped blend, before the voices change hands (the chorus is at 6 s, the entry at 4).
    private func midJump() async throws -> Rig {
        let r = try await jumpRig(["a", "b"])
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertTrue(r.dsp.djDidJump)
        await waitUntil("b is sounding") { r.dsp.currentTime > 4.5 }
        XCTAssertLessThan(r.dsp.currentTime, 5.5)
        return r
    }

    /// BREAK: remove `djCrossToChorus()` from `djRescueBlend`.
    func testNextMidBlendGoesOnFromTheChorus() async throws {
        let r = try await midJump()
        r.seq.skipNext()
        XCTAssertEqual(r.seq.index, 1, "the new song takes over")
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
        XCTAssertTrue(r.dsp.isPlaying)
        XCTAssertFalse(r.dsp.stemMode, "the full song carries it")
    }

    /// BREAK: start `djResume` from `paused` rather than `chorus ?? paused`.
    func testPlayAfterAPauseMidBlendGoesOnFromTheChorus() async throws {
        let r = try await midJump()
        r.dsp.pause()
        r.dsp.resume()
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
    }

    /// BREAK: remove `pausedAt = chorus` from `handleInterruption`.
    func testACallMidBlendResumesAtTheChorus() async throws {
        let r = try await midJump()
        r.dsp.simulateInterruptionForTesting(began: true)
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
    }

    /// The system stops the engine mid-blend (a route change). BREAK: `let chorus: Double? = nil`
    /// in `handleEngineConfigurationChange`.
    func testAnEngineStopMidBlendGoesOnFromTheChorus() async throws {
        let r = try await midJump()
        r.dsp.simulateEngineStopForTesting()
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
        XCTAssertTrue(r.dsp.isPlaying)
    }

    /// The same while paused. BREAK: remove `pausedAt = chorus` from `handleEngineConfigurationChange`.
    func testAnEngineStopWhilePausedMidBlendResumesAtTheChorus() async throws {
        let r = try await midJump()
        r.dsp.pause()
        r.dsp.simulateEngineStopForTesting()
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
        r.dsp.resume()
        XCTAssertTrue(r.dsp.isPlaying)
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
    }

    /// Left on the verse's side of the entry at about 6.5 of 12, scrubbed to the top and skipped at
    /// once: more than half had gone by. BREAK: remove the `onPositionSample?` line in `djNoteSeek`.
    func testScrubbingBackAndSkippingAtOnceIsNotASkip() async throws {
        var wired: (PlayHistoryStore, SkipTracker, Ledger)?
        let r = try await jumpRig(["a", "b", "c"], prepare: { wired = self.wirePlays($0) })
        let (history, tracker, _) = try XCTUnwrap(wired)
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        await waitUntil("past half of the file", timeout: 10) { !r.dsp.djTransitioning && r.dsp.currentTime >= 6.6 }
        r.dsp.seek(toSongSeconds: 0.2)
        r.seq.skipNext()
        await waitUntil("on to c") { r.seq.index == 2 }
        let play = try XCTUnwrap(history.events.first { $0.songId == "b" })
        XCTAssertGreaterThan(play.listenedFraction ?? 0, 0.5)
        XCTAssertNotEqual(play.wasSkipped, true)
        withExtendedLifetime(tracker) {}
    }

    /// The beats at the top are a quarter second off the ones at the chorus. BREAK: pass `inc.beat`
    /// for `beatRef` (the beats); remove `perf.rebase(songMs: 0)` (the performance log).
    func testStemsThatDoNotLoadLineUpAndLogFromTheTop() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djjump-perf-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let r = try await jumpRig(["a", "b"], prepare: {
            $0.dsp.dropIncomingStemsForTesting = true
            $0.seq.performance = PerformanceStore(directory: dir)
        }, change: {
            $0.beatFits?["jump"] = BeatFit(beatSeconds: 0.5, originSeconds: 0.25, onBar: true, residualSeconds: 0)
        })
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        XCTAssertFalse(r.dsp.djDidJump)
        XCTAssertEqual(r.dsp.djAlignedBeatForTesting?.firstDownbeatMs, 0)
        XCTAssertLessThan(try XCTUnwrap(r.seq.performanceOpenFromMsForTesting), 1_000)
    }

    /// BREAK: in `djResume`, reschedule only when `_stemMode` (drop the `chorus != nil ||
    /// djRun?.blend != nil` clauses): the full song is never started again.
    func testNextThenPauseAtOnceThenPlayGoesOnFromTheChorus() async throws {
        let r = try await midJump()
        r.seq.skipNext()
        r.dsp.pause()
        r.dsp.resume()
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
        XCTAssertFalse(r.dsp.stemMode)
        await waitUntil("playing on") { r.dsp.currentTime > 6.5 && r.dsp.isPlaying }
    }

    /// BREAK: remove `djRide?.skipped += seconds` (the `onDJJumpedAhead` wiring).
    func testARushedBlendEndsOnTheFullSongAndCountsOnlyWhatWasHeard() async throws {
        var wired: (PlayHistoryStore, SkipTracker, Ledger)?
        var samples: [(position: Int, length: Int?)] = []
        let r = try await jumpRig(["a", "b", "c"], prepare: { r in
            let w = self.wirePlays(r)
            wired = w
            r.seq.onPositionSample = { id, position, length in
                if id == "b" { samples.append((position, length)) }
                w.1.samplePosition(songId: id, positionMs: position, durationMs: length)
            }
        })
        let (history, tracker, _) = try XCTUnwrap(wired)
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        let entry = try XCTUnwrap(r.seq.djScrubberTicks(songId: "b").first)
        await waitUntil("b is sounding") { r.dsp.currentTime > 4.5 }
        r.seq.skipNext()
        await waitUntil("the blend is over") { !r.dsp.djTransitioning }
        XCTAssertTrue(r.dsp.isPlaying)
        XCTAssertFalse(r.dsp.stemMode)
        XCTAssertFalse(r.dsp.stemVoicesPlayingForTesting)
        samples = []
        await waitUntil("sampled") { !samples.isEmpty }
        // (what was jumped over is in neither the length nor the position)
        XCTAssertLessThan(samples.last?.length ?? .max, 12_000 - Int(entry * 1000) - 400)
        r.seq.skipNext()
        await waitUntil("on to c") { r.seq.index == 2 }
        let play = try XCTUnwrap(history.events.first { $0.songId == "b" })
        XCTAssertLessThan(try XCTUnwrap(play.listenedFraction), 0.5)
        withExtendedLifetime(tracker) {}
    }

    /// BREAK: remove the `onWillSeek?` call in `djCrossToChorus` (the log then counts the verse
    /// it jumped as heard), or set `pausedAt`/`playAnchor` after `_stemMode = false` there (the
    /// jump is then undone in the log).
    func testTheLogDoesNotCountTheBarsARushedBlendSkipped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-djjump-perf-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let r = try await jumpRig(["a", "b"], prepare: { $0.seq.performance = PerformanceStore(directory: dir) })
        await waitUntil("advanced into b", timeout: 15) { r.seq.index == 1 }
        await waitUntil("b is sounding") { r.dsp.currentTime > 4.5 }
        r.seq.skipNext()
        XCTAssertGreaterThan(try XCTUnwrap(r.seq.performanceSpanFromMsForTesting), 5_500)
        XCTAssertLessThan(try XCTUnwrap(r.seq.performanceHeardToMsForTesting), 5_500)
    }

    /// Stems off while paused mid-blend, then ▶. BREAK: compute `chorus` in `djResume` only when
    /// `_stemMode`.
    func testStemsOffWhilePausedMidBlendStillGoesOnFromTheChorus() async throws {
        let r = try await midJump()
        r.dsp.pause()
        r.dsp.setStemMode(false)
        r.dsp.resume()
        XCTAssertGreaterThan(r.dsp.currentTime, 5.5)
        XCTAssertFalse(r.dsp.stemMode)
    }

    // MARK: ⏭ as a stem blend

    /// DJ on, every song with stems, beats at 120 BPM and measured shares.
    private func skipRig(_ ids: [String]) async throws -> Rig {
        let r = try rig(ids)
        try writeStems(r, ids)
        var cfg = DJModeSettings.allOn
        cfg.stemBlends = true
        r.seq.djModeSettings = { cfg }
        r.seq.djDeviceAllowsBlend = { true }
        r.seq.djSongFacts = { _ in DJMode.SongFacts(camelot: "8A") }
        let grid = BeatFit(beatSeconds: 0.5, originSeconds: 0, onBar: true, residualSeconds: 0)
        let shares = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])
        var map = SongMap(lengthMs: 12_000)
        map.beatFits = ["in": grid, "out": grid]
        map.stemPower = ["in": shares, "out": shares]
        map.trust.bars = true
        r.seq.djSongMap = { _ in map }
        try await startDJ(r, ids)
        return r
    }

    /// A hot or Low Power device crosses the two full files instead of swapping stems.
    /// BREAK: remove `guard djDeviceAllowsBlend()` in `djStemBlend`.
    func testAHotDeviceSkipsTheStemSwap() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.djDeviceAllowsBlend = { false }
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djTransitioning, "still a mix")
        XCTAssertFalse(r.dsp.djSkipBlendRunning, "not a stem swap")
        await waitUntil("advanced", timeout: 3) { r.seq.index == 1 }
        XCTAssertFalse(r.dsp.djBlending)
    }

    /// BREAK: put `skipFade == nil,` back on the stem-blend condition in `djMakeTransition`.
    func testNextBlendsFromTheNextBarAndIsOneSkip() async throws {
        let r = try await skipRig(["a", "b"])
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        XCTAssertLessThanOrEqual(r.dsp.djPlanForTesting?.preRollSeconds ?? 99, 1.55, "within a second and a half")
        await waitUntil("blending into b", timeout: 8) { r.seq.index == 1 && r.dsp.djBlending }
        XCTAssertEqual(r.seq.lastTransitionCause, .user)
        XCTAssertEqual(away, ["a"])
    }

    /// BREAK: remove the `djSkipBlendRunning` branch under `case .preRoll` in `djSkipMix`.
    func testTwoQuickPressesSkipTwoSongs() async throws {
        let r = try await skipRig(["a", "b", "c"])
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        r.seq.skipNext(fast: true)
        XCTAssertEqual(r.seq.index, 2)
        XCTAssertEqual(away, ["a", "b"])
    }

    /// The new song comes fully in, then is crossfaded out of: never a hard cut.
    /// BREAK: `return false` at the top of `case .fade where dsp.djSkipBlendRunning` in `djSkipMix`.
    func testASecondPressDuringTheSkipBlendMixesOutOfTheNewSong() async throws {
        let r = try await skipRig(["a", "b", "c"])
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        r.seq.skipNext(fast: true)
        await waitUntil("blending into b", timeout: 8) { r.seq.index == 1 && r.dsp.djBlending }
        r.seq.skipNext(fast: true)
        XCTAssertEqual(r.seq.index, 1, "b comes in first")
        XCTAssertEqual(r.dsp.djBlendForTesting?.rescuing, true)
        XCTAssertEqual(away, ["a", "b"])
        await waitUntil("mixing into c", timeout: 5) { r.seq.index == 2 }
        XCTAssertTrue(r.dsp.djTransitioning, "a crossfade, not a cut")
        XCTAssertNil(r.dsp.djBlendForTesting)
        XCTAssertEqual(away, ["a", "b"])
    }

    /// A cut after the advance ends the rush without "blend done": the second press still counts.
    /// BREAK: remove the `how == "cut"` branch in `onDJTransitionEnded`.
    func testACutDuringTheRushStillPaysTheSecondPress() async throws {
        let r = try await skipRig(["a", "b", "c"])
        r.seq.djBackstopOffForTesting = true
        r.seq.skipNext(fast: true)
        await waitUntil("blending into b", timeout: 8) { r.seq.index == 1 && r.dsp.djBlending }
        r.seq.skipNext(fast: true)
        XCTAssertEqual(r.dsp.djBlendForTesting?.rescuing, true)
        r.dsp.seek(toSongSeconds: 3)
        await waitUntil("the second press is paid", timeout: 3) { r.seq.index == 2 }
        XCTAssertFalse(r.seq.isSkipOwed)
    }

    /// BREAK: remove the owed-press block from `positionTick`.
    func testTheTickPaysAnOwedPressNoEventWill() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.djOweSkipForTesting()
        r.seq.positionTickForTesting()
        XCTAssertEqual(r.seq.index, 1)
        XCTAssertFalse(r.seq.isSkipOwed)
    }

    /// Two ▶s end a call (the DSP's and the engine's): the second must not start the old song.
    /// BREAK: remove `!djOwedPaid` from `NowPlayingDSP.resume`.
    func testASecondResumeAfterPayingDoesNotStartTheOldSong() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.skipNext(fast: true)
        r.dsp.simulateInterruptionForTesting(began: true)
        r.dsp.resume()
        XCTAssertEqual(r.seq.index, 1)
        r.dsp.resume()
        XCTAssertFalse(r.dsp.isPlaying)
    }

    /// The engine's stop notice arrives before the interruption's: nothing starts under the call.
    /// BREAK: remove the `interruptionHoldsAudio` line from `onDJResumeOwed`.
    func testAStopAsACallComesInStartsNothingUntilTheListenerPlays() async throws {
        let r = try await skipRig(["a", "b"])
        let probe = PlayerEngine.callActiveProbe
        addTeardownBlock { @MainActor in PlayerEngine.callActiveProbe = probe }
        r.seq.skipNext(fast: true)
        PlayerEngine.callActiveProbe = { true }
        r.dsp.simulateEngineStopForTesting()
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(r.seq.index, 0)
        XCTAssertFalse(r.dsp.isPlaying)
        XCTAssertTrue(r.seq.isSkipOwed)
        XCTAssertTrue(r.seq.routeListenerPlayPause(.setPlaying(true)), "the listener's own ▶ goes through")
        XCTAssertEqual(r.seq.index, 1)
    }

    // MARK: A call with a ⏭ owed (the engine's handler AND the DSP's, in either order)

    /// A ⏭ mid-wait in a two-song set, counting the songs it leaves.
    private func pressedRig() async throws -> (Rig, () -> [String]) {
        let r = try await skipRig(["a", "b"])
        let probe = PlayerEngine.callActiveProbe
        addTeardownBlock { @MainActor in PlayerEngine.callActiveProbe = probe }
        PlayerEngine.callActiveProbe = { false }
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        return (r, { away })
    }

    private func ring(_ r: Rig, dspFirst: Bool) {
        if dspFirst { r.dsp.simulateInterruptionForTesting(began: true) }
        _ = r.player.handleInterruption(began: true, shouldResume: nil)
        if !dspFirst { r.dsp.simulateInterruptionForTesting(began: true) }
    }

    private func hangUp(_ r: Rig, dspFirst: Bool, shouldResume: Bool = true) {
        if dspFirst { r.dsp.simulateInterruptionForTesting(began: false, shouldResume: shouldResume) }
        _ = r.player.handleInterruption(began: false, shouldResume: shouldResume)
        if !dspFirst { r.dsp.simulateInterruptionForTesting(began: false, shouldResume: shouldResume) }
    }

    private func assertMovedOnOnce(_ r: Rig, _ away: () -> [String]) async {
        await waitUntil("the next song plays") { r.seq.index == 1 && r.seq.isAudiblyPlaying }
        XCTAssertFalse(r.seq.isSkipOwed)
        XCTAssertEqual(away(), ["a"])
    }

    private func assertStaysPaused(_ r: Rig) async throws {
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertEqual(r.seq.index, 0)
        XCTAssertFalse(r.dsp.isPlaying)
        XCTAssertTrue(r.seq.isSkipOwed)
    }

    /// BREAK: remove `self.djPayOwedSkip(mix: false)` from `onDJResumeOwed`.
    func testAfterACallTheNextSongPlaysEngineFirst() async throws {
        let (r, away) = try await pressedRig()
        ring(r, dspFirst: false)
        hangUp(r, dspFirst: false)
        await assertMovedOnOnce(r, away)
    }

    /// The engine's `.ended` hasn't run yet, so its interruption still reads open.
    /// BREAK: remove `!afterInterruption,` from `onDJResumeOwed`.
    func testAfterACallTheNextSongPlaysDSPFirst() async throws {
        let (r, away) = try await pressedRig()
        ring(r, dspFirst: true)
        hangUp(r, dspFirst: true)
        await assertMovedOnOnce(r, away)
    }

    /// The call list can outlive `.ended`.
    /// BREAK: remove `!afterInterruption,` from `onDJResumeOwed`.
    func testACallStillListedAtItsEndStillPlaysTheNextSong() async throws {
        let (r, away) = try await pressedRig()
        PlayerEngine.callActiveProbe = { true }
        ring(r, dspFirst: false)
        hangUp(r, dspFirst: false)
        await assertMovedOnOnce(r, away)
    }

    /// BREAK: remove `self.dsp?.djResumeAfterInterruption()` from `onDJResumeOwed`.
    func testAnEngineStopBeforeTheCallStillPlaysTheNextSongAfterIt() async throws {
        let (r, away) = try await pressedRig()
        PlayerEngine.callActiveProbe = { true }
        r.dsp.simulateEngineStopForTesting()
        XCTAssertFalse(r.dsp.isPlaying)
        ring(r, dspFirst: false)
        PlayerEngine.callActiveProbe = { false }
        hangUp(r, dspFirst: false)
        await assertMovedOnOnce(r, away)
    }

    /// BREAK: remove `if self.djOwedListenerPaused { return true }` from `onDJResumeOwed`.
    func testAPauseDuringTheCallStaysPaused() async throws {
        let (r, away) = try await pressedRig()
        ring(r, dspFirst: false)
        _ = r.seq.routeListenerPlayPause(.setPlaying(false))     // the lock screen's ⏸
        r.player.pause()
        hangUp(r, dspFirst: false)
        try await assertStaysPaused(r)
        XCTAssertEqual(away(), ["a"])
    }

    /// BREAK: remove `shouldResume,` from the guard in the DSP's `handleInterruption`.
    func testACallThatSaysNotToResumeStaysPausedAndPlayPays() async throws {
        let (r, away) = try await pressedRig()
        ring(r, dspFirst: false)
        hangUp(r, dspFirst: false, shouldResume: false)
        try await assertStaysPaused(r)
        XCTAssertTrue(r.seq.routeListenerPlayPause(.setPlaying(true)))
        await assertMovedOnOnce(r, away)
    }

    /// BREAK: remove the `onDJSkipCut?(…)` call in `djCut`.
    func testACallDuringTheSkipWaitKeepsThePress() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        r.dsp.simulateInterruptionForTesting(began: true)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(r.seq.index, 0, "nothing starts in a call")
        XCTAssertFalse(r.dsp.isPlaying)
        XCTAssertTrue(r.seq.isSkipOwed)
        r.dsp.simulateInterruptionForTesting(began: false)
        await waitUntil("the press is paid on resume") { r.seq.index == 1 }
        XCTAssertFalse(r.seq.isSkipOwed)
    }

    /// BREAK: remove the `onDJSkipCut?(…)` call in `djCut`.
    func testAnEngineStopDuringTheSkipWaitStillSkips() async throws {
        let r = try await skipRig(["a", "b"])
        var away: [String] = []
        r.seq.onAdvanceAway = { id, _, _ in away.append(id) }
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        r.dsp.simulateEngineStopForTesting()
        await waitUntil("still skipped", timeout: 3) { r.seq.index == 1 }
        XCTAssertEqual(away, ["a"])
    }

    /// BREAK: drop `b.isSkip ? 0 :` from the pre-roll's `due`.
    func testATempoTouchInTheSkipPreRollCrossfadesAtOnce() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        r.dsp.setRate(1.02)
        await waitUntil("advanced", timeout: 1.5) { r.seq.index == 1 }
        XCTAssertNil(r.dsp.djBlendForTesting)
    }

    /// BREAK: remove the `onDJSkipCut?()` call in `djCut`.
    func testASeekThatCutsTheSkipBlendStillSkips() async throws {
        let r = try await skipRig(["a", "b"])
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djSkipBlendRunning)
        r.dsp.seek(toSongSeconds: 3)
        await waitUntil("still skipped", timeout: 2) { r.seq.index == 1 }
    }

    /// BREAK: remove the retry with `allowBlend: false` in `djSkipMix`.
    func testARefusedSkipBlendFallsBackToTheCrossfade() async throws {
        let r = try await skipRig(["a", "b"])
        r.dsp.noTailClockForTesting = true          // (refuses a stem tail; a full file crosses anyway)
        r.seq.skipNext(fast: true)
        XCTAssertTrue(r.dsp.djTransitioning)
        XCTAssertFalse(r.dsp.djSkipBlendRunning)
        XCTAssertEqual(r.dsp.djPlanForTesting?.preRollSeconds, 0)
        await waitUntil("advanced", timeout: 3) { r.seq.index == 1 }
    }

    /// The Stem Lock's incoming is on its stems, vocals off, BEFORE the host's track-start steps.
    /// BREAK: remove `dsp.setDJIncomingStems(Set(stemLock.enabledParts))` in `djAdvanceAtFadeStart`.
    func testStemLockedIncomingStartsOnItsStems() async throws {
        let r = try rig(["a", "b"])
        try writeStems(r, ["a", "b"])
        try await startDJ(r, ["a", "b"])
        r.seq.setStemLockForTesting(StemLockState(enabled: true, stemsOn: true, muted: ["vocals"], volumes: [:]))
        r.seq.applyLocksForTesting()
        await waitUntil("A on its stems") { r.dsp.stemsOnAir && r.dsp.stemHandover == nil }
        var atStart: (stems: Bool, vocals: Float?)?
        let host = r.dsp.onDJIncomingEngaged
        r.dsp.onDJIncomingEngaged = { [weak dsp = r.dsp] id, url, ms in
            atStart = (dsp?.stemsOnAir ?? false, dsp?.stemNodeGainsForTesting["vocals"])
            host?(id, url, ms)
        }
        r.dsp.seek(toSongSeconds: 8.5)
        await waitUntil("advanced into b", timeout: 10) { atStart != nil }
        XCTAssertEqual(atStart?.stems, true, "on stems from the first sample")
        XCTAssertEqual(atStart?.vocals, 0)
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertTrue(r.dsp.stemsOnAir)
        XCTAssertEqual(r.dsp.mutedStems, ["vocals"])
    }

    /// Stem Lock turned on while a blend has the new song on stems locks the listener's full mix.
    /// BREAK: capture `dsp.stemMode` alone in `captureStemLock`.
    func testStemLockTurnedOnMidBlendDoesNotLockTheBlendsStems() async throws {
        let r = try rig(["a", "b"])
        try writeStems(r, ["a", "b"])
        try await startDJ(r, ["a", "b"])
        r.dsp.onDJFadeStart = { _ in true }            // the blend is ours, not the host's
        r.dsp.onDJIncomingEngaged = { _, _, _ in }
        r.dsp.seek(toSongSeconds: 1)
        await waitUntil("playing at 1 s") { r.dsp.isPlaying && !r.dsp.isBuffering && r.dsp.currentTime < 2 }
        let all = Set(StemPart.allCases)
        let shares = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])
        let inputs = BlendInputs(tempo: .locked, key: .compatible, outGrid: .bars, incGrid: .bars, outStems: all,
                                 incStems: all, lengthBars: 2, beatSeconds: 0.5, outPower: shares, incPower: shares)
        let blend = DJBlend(schedule: try XCTUnwrap(BlendPlanner.schedule(.stemSwap, inputs)), inputs: inputs,
                            startSongSeconds: 4, songBeatSeconds: 0.5, gridOriginSeconds: 0,
                            outRate: 1, inRate: 1, inPitch: 0, preRollSeconds: 1)
        var next = spec(try XCTUnwrap(r.burns.localURL(forSong: "b")))
        next.plan = AutoTransition.blendPlan(lengthSeconds: blend.schedule.lengthSeconds, preRollSeconds: 1,
                                             glideSeconds: 1)
        next.incoming.songId = "b"
        next.incoming.stemKey = "b"
        next.blend = blend
        next.fallbackFadeSeconds = 1
        XCTAssertNil(r.dsp.beginDJTransition(next))
        await waitUntil("blending", timeout: 10) { r.dsp.djBlending }
        XCTAssertTrue(r.dsp.stemsOnAir, "the blend has the new song on stems")
        r.seq.setStemLock(true)
        await waitUntil("over", timeout: 10) { r.dsp.djPhase == .idle }
        XCTAssertTrue(r.seq.stemLock.enabled)
        XCTAssertFalse(r.seq.stemLock.stemsOn)
        XCTAssertFalse(r.dsp.stemsOnAir)
    }

    /// Vocals switched off AFTER the mix began: the next song starts with them off.
    /// BREAK: delete `onUserStemChange?()` in `toggleStemMute` (the lock keeps the old set).
    func testStemLockChangedInThePreRollReachesTheNextSong() async throws {
        let r = try rig(["a", "b"])
        try writeStems(r, ["a", "b"])
        r.seq.djTimings = { DJMode.Timings(lead: 6, fade: 0.8, glide: 2.5) }
        try await startDJ(r, ["a", "b"])
        r.seq.setStemLockForTesting(StemLockState(enabled: true, stemsOn: true, muted: [], volumes: [:]))
        r.seq.applyLocksForTesting()
        await waitUntil("A on its stems") { r.dsp.stemsOnAir && r.dsp.stemHandover == nil }
        var vocals: Float?
        let host = r.dsp.onDJIncomingEngaged
        r.dsp.onDJIncomingEngaged = { [weak dsp = r.dsp] id, url, ms in
            vocals = dsp?.stemNodeGainsForTesting["vocals"]
            host?(id, url, ms)
        }
        r.dsp.seek(toSongSeconds: 6)
        await waitUntil("the mix began", timeout: 10) { r.dsp.djPhase == .preRoll }
        r.dsp.toggleStemMute("vocals")
        XCTAssertEqual(r.dsp.djPhase, .preRoll, "the pad doesn't cut the mix")
        XCTAssertEqual(r.seq.stemLock.muted, ["vocals"])
        await waitUntil("advanced into b", timeout: 12) { vocals != nil }
        XCTAssertEqual(vocals, 0, "off from its first sample")
        await waitUntil("done") { !r.dsp.djTransitioning }
        XCTAssertEqual(r.dsp.stemNodeGainsForTesting["vocals"], 0)
    }

    /// FX Lock: the incoming carries its effect at full strength at once (no ramp-in inside the
    /// blend), and a rolled texture that is a locked effect is dropped.
    /// BREAK: pass `settledEffects: false` in `djStartFade`; or remove the texture drop in
    /// `djMakeTransition`.
    func testLockedEffectsAreThereAtOnceAndNeverSwept() async throws {
        NowPlayingDSP.fxRampSeconds = 2
        let r = try rig(["a", "b"])
        try await startDJ(r, ["a", "b"])
        var fx: [String: FXLockState.Setting] = [:]
        for e in MixEngine.Effect.allCases { fx[e.rawValue] = .init(on: true, strength: 0.7) }
        r.seq.setFXLockForTesting(FXLockState(enabled: true, effects: fx))
        var wet: Float?
        let host = r.dsp.onDJIncomingEngaged
        r.dsp.onDJIncomingEngaged = { [weak dsp = r.dsp] id, url, ms in
            wet = dsp?.reverbWetDryMix
            host?(id, url, ms)
        }
        r.dsp.seek(toSongSeconds: 8.5)
        await waitUntil("the transition began", timeout: 10) { r.dsp.djTransitioning }
        XCTAssertNil(r.dsp.djTextureEffectForTesting, "every effect is locked: no sweep")
        await waitUntil("advanced", timeout: 10) { wet != nil }
        XCTAssertEqual(wet ?? 0, 70, accuracy: 0.5, "no ramp-in")
    }
}
