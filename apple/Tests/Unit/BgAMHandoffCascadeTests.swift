import AVFoundation
import XCTest
@testable import PocketDJ

/// Drive 2026-12-16 (ios-3712BFDE, build 1797152535): MusicKit refused EVERY play
/// (MPMusicPlayerControllerErrorDomain 6) — background 01:48 and foreground 02:04 alike. Each refused
/// row fell back to a fresh rip capture (minutes away), the 6 s stall hop jumped to the next
/// "instant" row — another prefetched Apple Music song that failed the same way — and in the
/// background the app was suspended in silence ~30 s after the last audio. These tests replay it
/// with the real sequencer / coordinator / rip provider over a scripted rip server.
@MainActor
final class BgAMHandoffCascadeTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!
    private var saved: (stall: Double, amMemory: Double)!

    override func setUp() {
        super.setUp()
        CascadeStub.reset()
        saved = (SetlistPlayer.resolveStallSeconds, AppleMusicPlaybackProvider.playFailureMemorySeconds)
    }

    override func tearDown() {
        SetlistPlayer.resolveStallSeconds = saved.stall
        AppleMusicPlaybackProvider.playFailureMemorySeconds = saved.amMemory
        CascadeStub.reset()
        super.tearDown()
    }

    // MARK: Harness

    private struct Rig { let rips: RipsStore; let burns: BurnStore; let player: PlayerEngine
                         let coord: PlaybackCoordinator; let seq: SetlistPlayer; let renderer: FakeRenderer }

    private func makeRig(background: Bool = true) -> Rig {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CascadeStub.self]
        let rips = RipsStore(ripsBase: ripsBase, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://server.test"
        settings.ripToken = ""
        rips.settings = settings
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-cascade-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let burns = BurnStore(rips: rips, fileURL: url)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let renderer = FakeRenderer()
        seq.keepAlive = PlaybackKeepAlive(renderer: renderer, isBackground: { background })
        seq.keepAlive.log = { _ in }
        return Rig(rips: rips, burns: burns, player: player, coord: coord, seq: seq, renderer: renderer)
    }

    /// `ids` are RIPPED on the server (durable rip — one presign away).
    private func manifest(_ rips: RipsStore, _ ids: [String]) {
        var m: [String: RipsStore.ManifestEntry] = [:]
        for id in ids { m[id] = .init(key: "rips/\(id).mp3", source: "digital") }
        rips.setManifest(m)
    }

    private func burn(_ r: Rig, _ ids: [String]) async {
        manifest(r.rips, ids)
        for id in ids {
            _ = await r.burns.burn([(id: id, title: id, artist: "Artist \(id)")])
            XCTAssertNotNil(r.burns.localURL(forSong: id), "precondition: \(id) is burned")
        }
    }

    private func item(_ id: String) -> SetlistPlayer.Item { .init(id: id, title: id, artist: "Artist \(id)") }

    private func waitUntil(_ message: String, timeout: TimeInterval = 3, _ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    /// Wall-clock gap until `predicate` holds (the dead air of one transition; burned stub files
    /// never render, so "first audio" is the moment the row LOADS from the device).
    private func gap(_ message: String, timeout: TimeInterval = 8, _ predicate: () -> Bool) async -> Double {
        let t0 = Date()
        await waitUntil(message, timeout: timeout, predicate)
        return Date().timeIntervalSince(t0)
    }

    private func settleLoad() async { for _ in 0..<5 { await Task.yield() } }

    // MARK: 1 — tonight's replay: ≤ 2 s total dead air

    /// AM refuses every song, the AM rows' rips are not ready (fresh captures), a few songs are
    /// burned. Production stall timeout (6 s). Pre-fix each transition sat out the 6 s stall and
    /// then hopped to ANOTHER Apple Music row; now every transition plays a burned song at once.
    func testTonightReplayAMRefusesEverySongPlaysFromBurnedSongsWithUnderTwoSecondsDeadAir() async {
        SetlistPlayer.resolveStallSeconds = 6
        let r = makeRig()
        await burn(r, ["b0", "b1", "b2"])
        CascadeStub.ripJobsQueuedForever = true                     // no AM row's rip is ready
        r.seq.startsInstantlyOverrideForTesting = { $0.hasPrefix("am") ? true : nil }   // prefetched AM rows

        // The set is already playing (b0); every later transition is the set moving ON ITS OWN —
        // a row the listener TAPS plays as asked (review C1), so the field cascade is auto-only.
        r.seq.play([item("b0"), item("am1"), item("am2"), item("b1"), item("am3"), item("am4"), item("b2"), item("am5")])
        await waitUntil("b0 plays") { r.rips.nowPlaying?.songId == "b0" }
        r.player.onFirstAudio?()
        await settleLoad()
        r.coord.appleMusic.setPlayFailureForTests(at: Date())       // MusicKit starts refusing plays

        var dead = 0.0
        r.player.onTrackEnded?()                                    // b0 ends → next row is an AM row
        dead += await gap("the first transition plays a burned song") { r.rips.nowPlaying?.songId == "b1" }
        XCTAssertEqual(r.seq.currentSongId, "b1")
        r.player.onFirstAudio?()
        await settleLoad()

        r.player.onTrackEnded?()                                    // b1 ends → next row is an AM row
        dead += await gap("the next transition plays the other burned song") { r.rips.nowPlaying?.songId == "b2" }
        XCTAssertTrue(r.seq.isRunning, "the set is still running")
        XCTAssertEqual(r.seq.currentSongId, "b2")
        XCTAssertLessThanOrEqual(dead, 2.0, "total dead air \(String(format: "%.2f", dead)) s across both transitions")
        XCTAssertGreaterThanOrEqual(r.seq.safetyBufferUsed, 1, "the safety buffer supplied the fallback")
        XCTAssertTrue(r.seq.queue.contains { $0.id == "am1" }, "the refused rows are deferred, never dropped")
        r.seq.stop()
    }

    // MARK: 2 — the hop never targets a prefetched Apple Music row while MusicKit refuses plays

    func testWhileAppleMusicRefusesPlaysTheHopSkipsPrefetchedAMRowsForARippedRow() async {
        SetlistPlayer.resolveStallSeconds = 0.3
        let r = makeRig()
        manifest(r.rips, ["hang", "c2"])                            // c2: ripped on the server
        CascadeStub.hangPresign = ["hang"]
        r.seq.startsInstantlyOverrideForTesting = { $0 == "amX" ? true : nil }
        r.coord.appleMusic.setPlayFailureForTests(at: Date())
        r.seq.play([item("hang"), item("amX"), item("c2")])
        await waitUntil("hopped onto the ripped row") { r.rips.nowPlaying?.songId == "c2" }
        XCTAssertEqual(r.seq.queue.first?.id, "c2", "not the prefetched Apple Music row amX")
        r.seq.stop()
    }

    /// Review S3: ⏸ during a stalled resolve — the stall hop / escalation must never start a new
    /// row over the pause.
    func testListenerPauseDuringAStalledResolveBlocksTheHop() async {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang", "c2"])                            // c2: ripped — a valid hop target
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang"), item("c2")])
        await waitUntil("the resolve stall is armed") { r.seq.resolveStallArmedForTesting }
        r.seq.noteListenerPlayIntent(false)                          // lock-screen ⏸
        XCTAssertFalse(r.seq.resolveStallArmedForTesting, "⏸ cancels the pending stall hop")
        r.seq.escalateStalledStart(reason: "test escalate")          // start watchdog / supervisor L3
        XCTAssertEqual(r.seq.queue.map(\.id), ["hang", "c2"], "no reorder, no hop")
        XCTAssertEqual(r.seq.currentSongId, "hang")
        r.seq.noteListenerPlayIntent(true)                           // ▶ — hops are allowed again
        r.seq.escalateStalledStart(reason: "test escalate")
        XCTAssertEqual(r.seq.currentSongId, "c2", "after ▶ the stalled row hops as before")
        r.seq.stop()
    }

    // MARK: Real calls vs MusicKit's phantom interruption (re-review)

    /// The engine impersonates Apple Music (as for an AM row), `playing` = is the stream sounding.
    private func impersonateAM(_ r: Rig, playing: Bool) {
        r.player.beginExternalNowPlaying(title: "am", artist: "A", songId: "amPrev", durationSeconds: 200,
                                         position: { 10 }, isPlaying: { playing }, play: {}, pause: {})
    }

    /// A stalled start with a ready ripped row (c2) to hop to.
    private func stalledStartRig() async -> Rig {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang", "c2"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang"), item("c2")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        return r
    }

    func testARealCallDuringAnAppleMusicSongBlocksHealHopAndResume() async {
        let r = await stalledStartRig()
        r.player.noteAppleMusicPlayRequested(at: Date().addingTimeInterval(-90))   // the AM song began long ago
        impersonateAM(r, playing: true)
        r.player.handleInterruption(began: true, shouldResume: nil)                // the phone rings mid-song
        XCTAssertFalse(r.player.interruptionIsMusicKitPhantom, "audio was sounding: a real interruption")
        XCTAssertTrue(r.player.interruptionHoldsAudio)
        r.seq.escalateStalledStart(reason: "test escalate")
        r.seq.watchdogHeal(.hop)
        r.seq.watchdogHeal(.restart)
        XCTAssertEqual(r.seq.queue.map(\.id), ["hang", "c2"], "no hop / heal over the call")
        XCTAssertEqual(r.seq.currentSongId, "hang")
        r.seq.handleRouteLost(previousOutputs: [speaker])
        r.seq.handleRouteChanged(currentOutputs: [speaker])
        XCTAssertTrue(r.seq.isHoldingForRoute, "no reconnect resume during the call")
        r.seq.stop()
    }

    func testMusicKitsPhantomInterruptionAtAnAMStartStillAllowsTheHop() async {
        let r = await stalledStartRig()
        impersonateAM(r, playing: false)
        r.player.noteAppleMusicPlayRequested()                                     // "AM play …"
        r.player.handleInterruption(began: true, shouldResume: nil)                // "interruption began external=1"
        XCTAssertTrue(r.player.interruptionIsMusicKitPhantom)
        XCTAssertFalse(r.player.interruptionHoldsAudio)
        r.seq.escalateStalledStart(reason: "test escalate")
        XCTAssertEqual(r.seq.currentSongId, "c2", "the phantom never blocks the hop")
        r.seq.stop()
    }

    func testThePhantomStaysAPhantomAcrossAnAMToAMHop() async {
        let r = await stalledStartRig()
        impersonateAM(r, playing: false)
        r.player.handleInterruption(began: true, shouldResume: nil)                // lands just before the stamp
        r.player.noteAppleMusicPlayRequested()
        XCTAssertTrue(r.player.interruptionIsMusicKitPhantom)
        r.player.noteAppleMusicPlayRequested(at: Date().addingTimeInterval(30))    // the hop's next AM play
        XCTAssertTrue(r.player.interruptionIsMusicKitPhantom, "latched for the interruption's lifetime")
        r.seq.escalateStalledStart(reason: "test escalate")
        XCTAssertEqual(r.seq.currentSongId, "c2")
        r.seq.stop()
    }

    func testAnActiveCallMakesTheWatchdogStandBy() async {
        let saved = PlayerEngine.callActiveProbe
        defer { PlayerEngine.callActiveProbe = saved }
        let r = await stalledStartRig()
        PlayerEngine.callActiveProbe = { true }
        XCTAssertTrue(r.player.interruptionHoldsAudio, "an active call always holds the audio")
        let w = PlaybackWatchdog(setlist: r.seq, player: r.player, coordinator: r.coord)
        XCTAssertFalse(w.probe().shouldPlay, "the watchdog stands by during a call")
        r.seq.watchdogHeal(.hop)
        r.seq.escalateStalledStart(reason: "test escalate")
        XCTAssertEqual(r.seq.queue.map(\.id), ["hang", "c2"])
        PlayerEngine.callActiveProbe = { false }
        r.seq.escalateStalledStart(reason: "test escalate")
        XCTAssertEqual(r.seq.currentSongId, "c2", "the call ended: the hop works again")
        r.seq.stop()
    }

    func testHopEligibilityPolicy() {
        typealias S = SetlistPlayer
        XCTAssertFalse(S.hopEligible(onDevice: true, instant: .rip, mayStart: false, appleMusicFailing: false).eligible,
                       "a gated row (Black-only) is never a hop target")
        XCTAssertTrue(S.hopEligible(onDevice: true, instant: .none, mayStart: true, appleMusicFailing: true, hopsThisEpisode: 9).eligible)
        XCTAssertTrue(S.hopEligible(onDevice: false, instant: .rip, mayStart: true, appleMusicFailing: true, hopsThisEpisode: 9).eligible,
                      "a ripped row always qualifies")
        XCTAssertTrue(S.hopEligible(onDevice: false, instant: .appleMusic, mayStart: true, appleMusicFailing: false).eligible)
        XCTAssertFalse(S.hopEligible(onDevice: false, instant: .appleMusic, mayStart: true, appleMusicFailing: true).eligible,
                       "MusicKit refusing ⇒ a prefetched AM row would fail the same way")
        XCTAssertFalse(S.hopEligible(onDevice: false, instant: .appleMusic, mayStart: true, appleMusicFailing: false,
                                     hopsThisEpisode: S.streamingHopLimit).eligible,
                       "after the streaming-hop limit only on-device / ripped rows")
        XCTAssertFalse(S.hopEligible(onDevice: false, instant: .none, mayStart: true, appleMusicFailing: false).eligible)
    }

    // MARK: 3 — keep-alive: never silent-suspended while a start is in flight

    func testAStartInFlightInTheBackgroundRendersSilenceUntilStop() async {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig(background: true)
        manifest(r.rips, ["hang"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang")])
        await waitUntil("the keep-alive renders while the resolve hangs") { r.renderer.isRendering }
        XCTAssertNotNil(r.seq.keepAlive.holds[.start])
        r.seq.stop()
        XCTAssertFalse(r.renderer.isRendering, "stop releases every hold")
        XCTAssertTrue(r.seq.keepAlive.holds.isEmpty)
    }

    func testKeepAliveOnlyRendersInTheBackgroundAndCapsItsHolds() {
        let renderer = FakeRenderer()
        var bg = false
        var t = Date(timeIntervalSince1970: 1000)
        let k = PlaybackKeepAlive(renderer: renderer, isBackground: { bg })
        k.log = { _ in }
        k.now = { t }
        k.hold(.start)
        XCTAssertFalse(renderer.isRendering, "foreground: nothing to keep alive")
        bg = true
        k.reevaluate()
        XCTAssertTrue(renderer.isRendering)
        t = t.addingTimeInterval((PlaybackKeepAlive.maxHoldSeconds[.start] ?? 0) + 1)
        k.reevaluate()
        XCTAssertFalse(renderer.isRendering, "a capped hold can't keep the session forever")
        XCTAssertTrue(k.holds.isEmpty)
    }

    // MARK: 4 — resume when the speaker reconnects

    private let speaker = AudioRoutePort(uid: "BT-1", name: "Boom", type: "BluetoothA2DPOutput")

    func testRouteDropDuringAStartHoldsQuietlyAndResumesWhenTheSameSpeakerReturns() async {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang", "x"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang"), item("x")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        r.seq.handleRouteLost(previousOutputs: [speaker])
        XCTAssertTrue(r.seq.isHeldForResume, "a start in flight is parked — never out of the phone speaker")
        XCTAssertFalse(r.seq.isStartInFlight)
        XCTAssertTrue(r.seq.isHoldingForRoute)
        XCTAssertNotNil(r.seq.keepAlive.holds[.routeHold], "kept alive while out of range")

        r.seq.handleRouteChanged(currentOutputs: [AudioRoutePort(uid: "spk", name: "Speaker", type: "Speaker")])
        XCTAssertTrue(r.seq.isHeldForResume, "another output is not the dropped speaker")

        r.seq.handleRouteChanged(currentOutputs: [speaker])
        XCTAssertFalse(r.seq.isHeldForResume, "the same speaker is back: resumed")
        XCTAssertFalse(r.seq.isHoldingForRoute)
        XCTAssertNil(r.seq.keepAlive.holds[.routeHold])
        XCTAssertEqual(r.seq.currentSongId, "hang", "same song")
        await waitUntil("the row is starting again") { r.seq.isStartInFlight }
        r.seq.stop()
    }

    func testListenerPauseAfterTheDropCancelsTheAutoResume() async {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        r.seq.handleRouteLost(previousOutputs: [speaker])
        r.seq.noteListenerPlayIntent(false)                          // the listener pressed ⏸
        r.seq.handleRouteChanged(currentOutputs: [speaker])
        XCTAssertTrue(r.seq.isHeldForResume, "the listener's pause wins")
        XCTAssertNil(r.seq.keepAlive.holds[.routeHold])
        r.seq.stop()
    }

    /// Review S1: a speaker that comes back during a phone call / Siri never resumes over it.
    func testReconnectDuringAnInterruptionDoesNotResume() async {
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("hang")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        r.seq.handleRouteLost(previousOutputs: [speaker])
        r.player.handleInterruption(began: true, shouldResume: nil)  // a call rings
        r.seq.handleRouteChanged(currentOutputs: [speaker])
        XCTAssertTrue(r.seq.isHeldForResume, "no resume while the call owns the audio")
        XCTAssertFalse(r.seq.isStartInFlight)
        XCTAssertTrue(r.seq.isHoldingForRoute, "the drop stays pending (it still expires with the window)")
        r.seq.watchdogHousekeeping()                                 // the periodic check is gated too
        XCTAssertTrue(r.seq.isHeldForResume)
        r.seq.stop()
    }

    func testReconnectPolicyWindowSettingAndPortTypes() {
        var p = RouteReconnectPolicy()
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertNil(p.noteRouteLost(previousOutputs: [AudioRoutePort(uid: "s", name: "Speaker", type: "Speaker")],
                                     wasPlaying: true, songId: "a", positionMs: 1, at: t0), "the phone speaker is not a reconnect target")
        XCTAssertNil(p.noteRouteLost(previousOutputs: [speaker], wasPlaying: false, songId: "a", positionMs: 1, at: t0),
                     "nothing was playing")
        XCTAssertNotNil(p.noteRouteLost(previousOutputs: [speaker], wasPlaying: true, songId: "a", positionMs: 61_000, at: t0))
        XCTAssertEqual(p.evaluate(currentOutputs: [], now: t0.addingTimeInterval(30), enabled: true), .none)
        guard case .resume(let d) = p.evaluate(currentOutputs: [speaker], now: t0.addingTimeInterval(45), enabled: true) else {
            return XCTFail("a 45 s dropout resumes")
        }
        XCTAssertEqual(d.songId, "a"); XCTAssertEqual(d.positionMs, 61_000)

        p.noteRouteLost(previousOutputs: [speaker], wasPlaying: true, songId: "a", positionMs: 1, at: t0)
        if case .expired = p.evaluate(currentOutputs: [speaker], now: t0.addingTimeInterval(RouteReconnectPolicy.windowSeconds + 1), enabled: true) {} else {
            XCTFail("past the window it is forgotten")
        }
        p.noteRouteLost(previousOutputs: [speaker], wasPlaying: true, songId: "a", positionMs: 1, at: t0)
        if case .expired = p.evaluate(currentOutputs: [speaker], now: t0.addingTimeInterval(5), enabled: false) {} else {
            XCTFail("setting off ⇒ never resumes")
        }
    }

    // MARK: 5 — watchdog

    func testWatchdogHopsAStuckStartThenRateLimitsAndReportsExhaustion() {
        var c = PlaybackWatchdog.Core()
        let t0 = Date(timeIntervalSince1970: 0)
        var p = PlaybackWatchdog.Probe(shouldPlay: true, rendering: false, startPending: true, songId: "s", lane: "local")
        XCTAssertNil(c.step(p, now: t0).action)
        XCTAssertTrue(c.step(p, now: t0).keepAlive, "silent while it should play ⇒ keep alive")
        XCTAssertNil(c.step(p, now: t0.addingTimeInterval(PlaybackWatchdog.Core.startStuckSeconds - 1)).action)
        var t = t0.addingTimeInterval(PlaybackWatchdog.Core.startStuckSeconds)
        let first = c.step(p, now: t)
        XCTAssertEqual(first.action, .hop)
        XCTAssertEqual(first.incident, "watchdog-trip")
        XCTAssertNil(c.step(p, now: t.addingTimeInterval(5)).action, "min gap between heals")
        var heals = 1
        var exhaustedIncidents = 0
        for _ in 0..<20 {
            t = t.addingTimeInterval(PlaybackWatchdog.Core.minGapSeconds)
            let s = c.step(p, now: t)
            if s.action != nil { heals += 1 }
            if s.incident == "watchdog-exhausted" { exhaustedIncidents += 1 }
        }
        XCTAssertEqual(heals, PlaybackWatchdog.Core.maxHeals, "never loops past the budget")
        XCTAssertEqual(exhaustedIncidents, 1, "exhaustion reported once")
        p.rendering = true
        let ok = c.step(p, now: t.addingTimeInterval(1))
        XCTAssertFalse(ok.keepAlive)
        XCTAssertTrue(ok.lines.contains { $0.hasPrefix("ok after=") })
    }

    /// Review R1: past the keep-alive cap the watchdog STANDS DOWN (the next beat used to re-hold
    /// and defeat the cap) until audio, a listener action, or a new song.
    func testWatchdogStandsDownAfterTheHoldCapUntilAudioListenerOrNewSong() {
        var c = PlaybackWatchdog.Core()
        let t0 = Date(timeIntervalSince1970: 0)
        let cap = PlaybackWatchdog.Core.holdCapSeconds
        var p = PlaybackWatchdog.Probe(shouldPlay: true, rendering: false, startPending: false, songId: "s", lane: "local")
        XCTAssertTrue(c.step(p, now: t0).keepAlive)
        let down = c.step(p, now: t0.addingTimeInterval(cap))
        XCTAssertFalse(down.keepAlive, "the cap releases the keep-alive")
        XCTAssertTrue(down.lines.contains { $0.hasPrefix("stand down") })
        for i in 1...10 {
            let s = c.step(p, now: t0.addingTimeInterval(cap + Double(i) * 5))
            XCTAssertFalse(s.keepAlive, "latched: the next beat must not re-hold")
            XCTAssertNil(s.action)
            XCTAssertNil(s.incident)
        }
        p.listenerSeq += 1                                           // the listener acted
        XCTAssertTrue(c.step(p, now: t0.addingTimeInterval(cap + 100)).keepAlive, "a listener action re-arms")
        _ = c.step(p, now: t0.addingTimeInterval(2 * cap + 100))
        XCTAssertTrue(c.standingDown)
        p.songId = "next"                                            // a new song re-arms
        XCTAssertTrue(c.step(p, now: t0.addingTimeInterval(2 * cap + 105)).keepAlive)
        _ = c.step(p, now: t0.addingTimeInterval(3 * cap + 110))
        XCTAssertTrue(c.standingDown)
        p.rendering = true                                           // audio re-arms
        _ = c.step(p, now: t0.addingTimeInterval(3 * cap + 115))
        XCTAssertFalse(c.standingDown)
    }

    /// Review R4: a legitimately slow source (live rip / growing file) is kept alive, never healed.
    func testWatchdogNeverHealsASlowSource() {
        var c = PlaybackWatchdog.Core()
        let t0 = Date(timeIntervalSince1970: 0)
        let p = PlaybackWatchdog.Probe(shouldPlay: true, rendering: false, startPending: true, songId: "live", slowSource: true)
        for i in 0..<60 {
            let s = c.step(p, now: t0.addingTimeInterval(Double(i) * 5))
            XCTAssertNil(s.action); XCTAssertNil(s.incident)
            XCTAssertTrue(s.keepAlive)
        }
    }

    func testWatchdogNeverActsOnAPauseOrARouteHold() {
        var c = PlaybackWatchdog.Core()
        let t0 = Date(timeIntervalSince1970: 0)
        let paused = PlaybackWatchdog.Probe(shouldPlay: false, rendering: false, startPending: true)
        let route = PlaybackWatchdog.Probe(shouldPlay: true, rendering: false, startPending: true, routeHold: true)
        for i in 0..<20 {
            let t = t0.addingTimeInterval(Double(i) * 10)
            XCTAssertEqual(c.step(paused, now: t), .init())
            XCTAssertEqual(c.step(route, now: t), .init())
        }
    }

    func testWatchdogShellPerformsAndHoldsTheKeepAlive() {
        var probe = PlaybackWatchdog.Probe(shouldPlay: true, rendering: false, startPending: false, songId: "s", lane: "dsp")
        var actions: [PlaybackWatchdog.Action] = []
        var keep: [Bool] = []
        var incidents: [String] = []
        var t = Date(timeIntervalSince1970: 0)
        let w = PlaybackWatchdog(probe: { probe }, perform: { actions.append($0) }, keepAlive: { keep.append($0) })
        w.now = { t }; w.log = { _ in }; w.report = { type, _ in incidents.append(type.rawValue) }
        w.beat()
        t = t.addingTimeInterval(PlaybackWatchdog.Core.silentStuckSeconds)
        w.beat()
        XCTAssertEqual(actions, [.restart], "a dead item restarts at its position")
        XCTAssertEqual(keep, [true, true])
        XCTAssertEqual(incidents, ["watchdog-trip"])
        probe.rendering = true
        w.beat()
        XCTAssertEqual(keep.last, false)
    }

    // MARK: 6 — MusicKit wedge rebuild policy

    func testAppleMusicFailureStreakRebuildsOncePerCooldown() {
        var s = AppleMusicPlaybackProvider.FailureStreak()
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(s.shouldReset(afterThisFailure: true, now: t0), "one refusal is just a song")
        s.noteFailure()
        XCTAssertTrue(s.shouldReset(afterThisFailure: true, now: t0), "the second refusal in a row ⇒ rebuild")
        s.noteReset(now: t0)
        s.noteFailure()
        XCTAssertFalse(s.shouldReset(afterThisFailure: true, now: t0.addingTimeInterval(10)), "cooldown: no loop")
        XCTAssertTrue(s.shouldReset(afterThisFailure: true,
                                    now: t0.addingTimeInterval(AppleMusicPlaybackProvider.FailureStreak.resetCooldownSeconds)))
        s.noteSuccess()
        XCTAssertFalse(s.shouldReset(afterThisFailure: true, now: t0.addingTimeInterval(999)))
    }

    func testAppleMusicFailureMemoryExpires() {
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        let t0 = Date()
        XCTAssertFalse(am.isFailingRecently(now: t0))
        am.setPlayFailureForTests(at: t0)
        XCTAssertTrue(am.isFailingRecently(now: t0.addingTimeInterval(5)))
        XCTAssertFalse(am.isFailingRecently(now: t0.addingTimeInterval(AppleMusicPlaybackProvider.playFailureMemorySeconds + 1)))
        let e = NSError(domain: "MPMusicPlayerControllerErrorDomain", code: 6,
                        userInfo: [NSUnderlyingErrorKey: NSError(domain: "MPCPlayerRequestErrorDomain", code: 1)])
        XCTAssertEqual(AppleMusicPlaybackProvider.errorChain(e), "MPMusicPlayerControllerErrorDomain#6<MPCPlayerRequestErrorDomain#1")
    }

    // MARK: 7 — MusicSeed (the safety buffer's model)

    func testSeedSelectorRanksLovedReadySongsAndHonoursGatesAndSpacing() {
        typealias C = MusicSeedSelector.Candidate
        let cands: [C] = [
            C(id: "notReady", artist: "A", lengthMs: 200_000, ripped: false, onDevice: false, mayStart: true, affinity: 99),
            C(id: "gated", artist: "B", lengthMs: 200_000, ripped: true, onDevice: true, mayStart: false, affinity: 99),
            C(id: "rippedLoved", artist: "C", lengthMs: 200_000, ripped: true, onDevice: false, mayStart: true, affinity: 9),
            C(id: "burnedMeh", artist: "D", lengthMs: 200_000, ripped: true, onDevice: true, mayStart: true, affinity: 1),
            C(id: "burnedLoved", artist: "E", lengthMs: 200_000, ripped: true, onDevice: true, mayStart: true, affinity: 5),
            C(id: "burnedLovedSameArtist", artist: "E", lengthMs: 200_000, ripped: true, onDevice: true, mayStart: true, affinity: 4),
        ]
        let plan = MusicSeedSelector.select(cands, sessionId: "pses_1", collectionId: "pocket_1",
                                            filters: .init(blackOnly: true, editionPolicy: "clean"),
                                            now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(plan.seed.songIds, ["burnedLoved", "burnedMeh", "rippedLoved", "burnedLovedSameArtist"],
                       "on-device first, by affinity; the same artist waits out the spacing; not-ready and gated rows never")
        XCTAssertEqual(plan.toFetch, ["rippedLoved"])
        XCTAssertEqual(plan.ready.count, 3)
        // Serialisable for a later "musical garden" share.
        let data = try! JSONEncoder().encode(plan.seed)
        XCTAssertEqual(try! JSONDecoder().decode(MusicSeed.self, from: data), plan.seed)
    }

    func testSeedStopsAtTheTargetSizeAndMinutes() {
        let many = (0..<40).map {
            MusicSeedSelector.Candidate(id: "s\($0)", artist: "A\($0)", lengthMs: 240_000, ripped: true, onDevice: true, mayStart: true)
        }
        let plan = MusicSeedSelector.select(many, sessionId: nil, collectionId: nil, filters: .init(blackOnly: false, editionPolicy: nil))
        XCTAssertGreaterThanOrEqual(plan.seed.songIds.count, MusicSeedSelector.minCount)
        XCTAssertLessThanOrEqual(plan.seed.songIds.count, MusicSeedSelector.maxCount)
        XCTAssertGreaterThanOrEqual(plan.minutes, MusicSeedSelector.targetMinutes)
    }

    func testAffinityPrefersPlayedRecentFavoriteLibrarySongs() {
        let now = 100 * 86_400_000.0
        let cold = MusicSeedSelector.affinity(playCount: 0, lastPlayedAtMs: nil, favorite: false, inLibrary: false, nowMs: now)
        let loved = MusicSeedSelector.affinity(playCount: 20, lastPlayedAtMs: now - 86_400_000, favorite: true, inLibrary: true, nowMs: now)
        XCTAssertEqual(cold, 0)
        XCTAssertGreaterThan(loved, 8)
    }

    // MARK: 8 — start fast fallback (field log 2026-12-16 06:46, build 1797396176)

    private var meterLines: [String] = []
    private func captureMeter() {
        meterLines = []
        let m = DeadAirMeter.shared
        m.transitionAbandoned(reason: "test-reset")
        let old = m.log
        m.log = { [weak self] in self?.meterLines.append($0) }
        addTeardownBlock { m.transitionAbandoned(reason: "test-teardown"); m.log = old }
    }

    /// The field log: a user start, presign hangs, ten ready rows. Audio from a ready row within
    /// ~3 s (not 20), and the gap is RECORDED (≈ the real silence), never abandoned as "paused".
    func testReplayHungPresignOnUserStartHandsToReadyRowInUnderThreeSecondsAndMetersTheGap() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30                    // the hang outlives the fallback
        captureMeter()
        let r = makeRig()
        await burn(r, ["b1", "b2", "b3"])
        manifest(r.rips, ["hang", "b1", "b2", "b3"])
        CascadeStub.hangPresign = ["hang"]
        let sup = PlaybackSupervisor(setlist: r.seq, player: r.player, coordinator: r.coord)
        sup.log = { _ in }
        let t0 = Date()
        r.seq.play([item("hang"), item("b1"), item("b2"), item("b3")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        XCTAssertTrue(r.player.listenerIntentPlaying, "a user Play sets listener intent before the start")
        XCTAssertFalse(r.player.interruptionOpen); XCTAssertFalse(r.player.pausedByListener)
        sup.tick()                                                   // the 1 Hz beat right after Play
        XCTAssertNotNil(DeadAirMeter.shared.open, "a user start's silence is open dead air, not abandoned")
        XCTAssertFalse(meterLines.contains { $0.contains("abandoned") }, "\(meterLines)")
        await waitUntil("a ready row is playing", timeout: 5) { r.seq.currentSongId == "b1" }
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThanOrEqual(elapsed, 3.6, "(2.5 s fallback + simulator audio-session activation) handed off at the fast fallback, not the 20 s watchdog")
        XCTAssertEqual(r.seq.queue.map(\.id), ["b1", "hang", "b2", "b3"], "the stalled row waits right behind")
        r.player.onFirstAudio?()
        guard let gapLine = meterLines.first(where: { $0.hasPrefix("gap=") }) else {
            return XCTFail("no gap recorded: \(meterLines)")
        }
        let gap = Double(gapLine.dropFirst(4).prefix { $0 != "s" }) ?? -1
        XCTAssertEqual(gap, elapsed, accuracy: 0.8, "recorded ≈ the real gap")
        XCTAssertTrue(gapLine.contains("cause=start"), gapLine)
        XCTAssertFalse(meterLines.contains { $0.contains("abandoned") }, "\(meterLines)")
        r.seq.stop()
    }

    /// C1: a TAP on one specific row waits ~5 s, then the buffer plays and a brief note shows.
    func testTapOnASpecificRowWaitsAboutFiveSecondsThenPlaysTheBufferWithANote() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30
        let r = makeRig()
        await burn(r, ["b0", "b1", "b2"])
        manifest(r.rips, ["hang", "b0", "b1", "b2"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("b0"), item("hang"), item("b1"), item("b2")])
        await waitUntil("b0 plays") { r.rips.nowPlaying?.songId == "b0" }
        r.player.onFirstAudio?()
        await settleLoad()
        let hangUid = r.seq.queue[1].uid
        r.seq.jumpToUpcoming(uid: hangUid)                           // the listener TAPS that row
        XCTAssertEqual(r.seq.currentSongId, "hang")
        let waited = await gap("the buffer plays", timeout: 8) { r.seq.currentSongId != "hang" }
        XCTAssertGreaterThanOrEqual(waited, 4.5, "a tap is given ~5 s, not the 2.5 s set fallback")
        XCTAssertLessThanOrEqual(waited, 6.0)
        XCTAssertEqual(r.seq.currentSongId, "b1")
        XCTAssertEqual(r.seq.playbackNotice, "Couldn't reach hang; playing from your seed")
        r.seq.stop()
    }

    /// A real listener pause during a silent start still abandons (that silence is theirs).
    func testRealListenerPauseDuringASilentStartStillAbandonsTheMeter() async {
        captureMeter()
        SetlistPlayer.resolveStallSeconds = 30
        let r = makeRig()
        manifest(r.rips, ["hang"])
        CascadeStub.hangPresign = ["hang"]
        let sup = PlaybackSupervisor(setlist: r.seq, player: r.player, coordinator: r.coord)
        sup.log = { _ in }
        r.seq.play([item("hang")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        sup.tick()
        XCTAssertNotNil(DeadAirMeter.shared.open)
        r.seq.noteListenerPlayIntent(false)                          // ⏸
        sup.tick()
        XCTAssertNil(DeadAirMeter.shared.open)
        XCTAssertTrue(meterLines.contains { $0.contains("abandoned cause=start") && $0.contains("reason=paused") }, "\(meterLines)")
        r.seq.stop()
    }

    func testPresignHostClassNeverLeaksTheURL() {
        XCTAssertEqual(RipsStore.hostClass(of: "https://imac.tail1234.ts.net:8443"), "tailscale")
        XCTAssertEqual(RipsStore.hostClass(of: "http://100.101.2.3:8787"), "tailscale-ip")
        XCTAssertEqual(RipsStore.hostClass(of: "http://192.168.1.5:8787"), "lan-ip")
        XCTAssertEqual(RipsStore.hostClass(of: "https://abc.execute-api.us-west-2.amazonaws.com"), "aws")
        XCTAssertEqual(RipsStore.hostClass(of: "https://rips.example.com"), "public")
        XCTAssertEqual(RipsStore.hostClass(of: ""), "none")
    }

    // MARK: 9 — review follow-ups (AM false hops, pauses/calls, slow presign, live rips)

    /// Poll until `seconds` of wall clock have passed since `t0` (a time condition, not a sleep).
    private func waitUntilElapsed(_ seconds: Double, since t0: Date) async {
        while Date().timeIntervalSince(t0) < seconds { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// An Apple Music row (prefetched, MusicKit healthy) whose audio takes ~3 s is NOT hopped at 2.5 s.
    func testAppleMusicStartThatTakesThreeSecondsDoesNotHopThenHopsAtFive() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30
        let r = makeRig()
        await burn(r, ["b1", "b2"])
        manifest(r.rips, ["amhang", "b1", "b2"])
        CascadeStub.hangPresign = ["amhang"]
        r.seq.startsInstantlyOverrideForTesting = { $0 == "amhang" ? true : nil }   // an AM row
        let t0 = Date()
        r.seq.play([item("amhang"), item("b1"), item("b2")])
        await waitUntil("resolve stall armed") { r.seq.resolveStallArmedForTesting }
        await waitUntilElapsed(3.4, since: t0)
        XCTAssertEqual(r.seq.currentSongId, "amhang", "no hop at the 2.5 s set fallback for an AM row")
        let waited = await gap("AM row hands off at ~5 s", timeout: 8) { r.seq.currentSongId != "amhang" }
        XCTAssertGreaterThan(waited + 3.4, 4.5)
        XCTAssertEqual(r.seq.currentSongId, "b1")
        r.seq.stop()
    }

    func testPauseDuringTheFastWindowNeverHops() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30
        let r = makeRig()
        await burn(r, ["b1"])
        manifest(r.rips, ["hang", "b1"])
        CascadeStub.hangPresign = ["hang"]
        let t0 = Date()
        r.seq.play([item("hang"), item("b1")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        r.seq.noteListenerPlayIntent(false)                          // ⏸ inside the window
        await waitUntilElapsed(SetlistPlayer.startFastFallbackSeconds + 1.0, since: t0)
        XCTAssertEqual(r.seq.queue.map(\.id), ["hang", "b1"], "a paused start is never hopped")
        XCTAssertEqual(r.seq.currentSongId, "hang")
        r.seq.stop()
    }

    func testACallDuringTheFastWindowNeverHops() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30
        let r = makeRig()
        await burn(r, ["b1"])
        manifest(r.rips, ["hang", "b1"])
        CascadeStub.hangPresign = ["hang"]
        let t0 = Date()
        r.seq.play([item("hang"), item("b1")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        r.player.noteAppleMusicPlayRequested(at: Date().addingTimeInterval(-90))
        impersonateAM(r, playing: true)
        r.player.handleInterruption(began: true, shouldResume: nil)  // the phone rings
        XCTAssertTrue(r.player.interruptionHoldsAudio)
        await waitUntilElapsed(SetlistPlayer.startFastFallbackSeconds + 1.0, since: t0)
        XCTAssertEqual(r.seq.queue.map(\.id), ["hang", "b1"], "no hop over a call")
        r.seq.stop()
    }

    /// No ready row ⇒ the full 12 s presign timeout: a 4 s presign still PLAYS (no skip).
    func testSlowFourSecondPresignWithNoReadyRowStillPlays() async {
        let saved = RipsStore.presignStartTimeoutSeconds
        defer { RipsStore.presignStartTimeoutSeconds = saved }
        RipsStore.presignStartTimeoutSeconds = 3.5
        let r = makeRig()
        manifest(r.rips, ["slow"])
        CascadeStub.delayPresign = ["slow": 4]
        r.seq.play([item("slow")])
        await waitUntil("the slow row plays", timeout: 9) { r.rips.nowPlaying?.songId == "slow" }
        XCTAssertEqual(r.seq.currentSongId, "slow")
        XCTAssertNil(r.coord.lastErrorMessage)
        r.seq.stop()
    }

    /// A tapped row whose presign FAILS (short timeout, ready buffer in reach) plays the buffer with the note.
    func testTapOnAnUnreachableRowPlaysTheBufferWithANoteOnFailure() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds, SetlistPlayer.startTapFallbackSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds, SetlistPlayer.startTapFallbackSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 30
        SetlistPlayer.startTapFallbackSeconds = 30                   // the failure, not the timer, ends the wait
        RipsStore.presignStartTimeoutSeconds = 1.0
        let r = makeRig()
        await burn(r, ["b0", "b1"])
        manifest(r.rips, ["hang", "b0", "b1"])
        CascadeStub.hangPresign = ["hang"]
        r.seq.play([item("b0"), item("hang"), item("b1")])
        await waitUntil("b0 plays") { r.rips.nowPlaying?.songId == "b0" }
        r.player.onFirstAudio?()
        await settleLoad()
        r.seq.jumpToUpcoming(uid: r.seq.queue[1].uid)
        await waitUntil("the buffer plays after the failure", timeout: 6) { r.seq.currentSongId == "b1" }
        XCTAssertEqual(r.seq.playbackNotice, "Couldn't reach hang; playing from your seed")
        XCTAssertEqual(r.seq.queue.map(\.id), ["b0", "b1", "hang"], "the unreachable row waits right behind the buffer row")
        r.seq.stop()
    }

    /// Live rip captures / queued rips and healthy-AM rows never take the early path (pure decision).
    func testUserStartFallbackDecisionTable() {
        typealias S = SetlistPlayer
        XCTAssertEqual(S.userStartFallbackSeconds(tap: false, appleMusicRow: false, appleMusicFailing: false, ripInFlight: false), S.startFastFallbackSeconds)
        XCTAssertEqual(S.userStartFallbackSeconds(tap: true, appleMusicRow: false, appleMusicFailing: false, ripInFlight: false), S.startTapFallbackSeconds)
        XCTAssertEqual(S.userStartFallbackSeconds(tap: false, appleMusicRow: true, appleMusicFailing: false, ripInFlight: false), S.startAppleMusicFallbackSeconds)
        XCTAssertEqual(S.userStartFallbackSeconds(tap: false, appleMusicRow: true, appleMusicFailing: true, ripInFlight: false), S.startFastFallbackSeconds,
                       "AM refusing plays keeps the fast path")
        XCTAssertNil(S.userStartFallbackSeconds(tap: false, appleMusicRow: false, appleMusicFailing: false, ripInFlight: true),
                     "a live rip capture does not hop early")
        XCTAssertEqual(S.userStartFallbackSeconds(tap: false, appleMusicRow: false, appleMusicFailing: true, ripInFlight: true), S.startFastFallbackSeconds)
    }

    /// A queued rip (job in flight) with a ready row in reach does not hop at 2.5 s.
    func testLiveRipWaitDoesNotHopEarly() async {
        let saved = (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds)
        defer { (SetlistPlayer.resolveStallSeconds, RipsStore.presignStartTimeoutSeconds) = saved }
        SetlistPlayer.resolveStallSeconds = 6
        RipsStore.presignStartTimeoutSeconds = 30
        let r = makeRig()
        await burn(r, ["b1"])
        manifest(r.rips, ["live1", "b1"])
        CascadeStub.hangPresign = ["live1"]
        r.rips.setJobForTesting("live1", phase: .ripping)
        let t0 = Date()
        r.seq.play([item("live1"), item("b1")])
        await waitUntil("start in flight") { r.seq.isStartPending }
        await waitUntilElapsed(3.4, since: t0)
        XCTAssertEqual(r.seq.currentSongId, "live1", "a rip in flight is not hopped at 2.5 s")
        r.seq.stop()
    }
}

// MARK: - Fakes

@MainActor
private final class FakeRenderer: PlaybackKeepAlive.Renderer {
    private(set) var isRendering = false
    private(set) var starts = 0
    func start() -> Bool { starts += 1; isRendering = true; return true }
    func stop() { isRendering = false }
}

/// Scripted rip server / S3: presign per song can hang; a rip POST is accepted but its job stays
/// queued (a fresh capture minutes away); everything else is a downloadable "mp3".
private final class CascadeStub: URLProtocol {
    nonisolated(unsafe) static var hangPresign: Set<String> = []
    /// Presign answers (200) after this many seconds.
    nonisolated(unsafe) static var delayPresign: [String: TimeInterval] = [:]
    nonisolated(unsafe) static var ripJobsQueuedForever = false
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        hangPresign = []; delayPresign = [:]; ripJobsQueuedForever = false
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private func respond(_ status: Int, _ body: Data, json: Bool = false) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: json ? ["Content-Type": "application/json"] : nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func startLoading() {
        let url = request.url!
        if url.path.hasSuffix("/rips/presign") {
            let song = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "songId" })?.value ?? "song"
            Self.lock.lock(); let hang = Self.hangPresign.contains(song); Self.lock.unlock()
            if hang { return }
            Self.lock.lock(); let delay = Self.delayPresign[song]; Self.lock.unlock()
            if let delay {
                let body = Data(#"{"url":"https://s3.test/rips/\#(song).mp3?X-Amz-Signature=x"}"#.utf8)
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in self?.respond(200, body, json: true) }
                return
            }
            respond(200, Data(#"{"url":"https://s3.test/rips/\#(song).mp3?X-Amz-Signature=x"}"#.utf8), json: true)
            return
        }
        if url.path.hasSuffix("/rip"), request.httpMethod == "POST" {
            respond(200, Data("{}".utf8), json: true); return
        }
        if url.path.contains("/jobs/") {
            Self.lock.lock(); let forever = Self.ripJobsQueuedForever; Self.lock.unlock()
            if forever { return }
            respond(200, Data(#"{"phase":"queued"}"#.utf8), json: true); return
        }
        respond(200, Data("BURNT-MP3".utf8))
    }
}
