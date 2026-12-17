import XCTest
@testable import PocketDJ

/// DeadAirMeter — the persisted dead-air metric: per-transition gaps keyed by from→to backend,
/// continuous active/dead seconds from the supervisor, a per-day rollup that survives relaunch.
@MainActor
final class DeadAirMeterTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var url: URL!
    private var lines: [String] = []
    private var marks: [Bool] = []

    override func setUp() {
        super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("deadair-\(UUID().uuidString).json")
        lines = []
        marks = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
        super.tearDown()
    }

    private func makeMeter() -> DeadAirMeter {
        let m = DeadAirMeter(fileURL: url)
        m.calendar = Calendar(identifier: .gregorian)
        m.calendar.timeZone = TimeZone(identifier: "UTC")!
        m.log = { [weak self] in self?.lines.append($0) }
        m.markStartPending = { [weak self] in self?.marks.append($0) }
        return m
    }

    /// Play one track to first audio so the meter knows the `from` backend.
    private func prime(_ m: DeadAirMeter, backend: String) {
        m.transitionBegan(cause: "start", now: t0)
        m.trackStarting(backend: backend)
        m.firstAudio(now: t0)
    }

    func testAdvanceGapIsKeyedByFromToBackend() {
        let m = makeMeter()
        prime(m, backend: "appleMusic")
        m.transitionBegan(cause: "advance", now: t0.addingTimeInterval(200))
        m.trackStarting(backend: "appleMusic")
        m.firstAudio(now: t0.addingTimeInterval(202.5))
        let d = m.day(t0)
        XCTAssertEqual(d.byPair["appleMusic→appleMusic"]?.n, 1)
        XCTAssertEqual(d.byPair["appleMusic→appleMusic"]?.seconds ?? 0, 2.5, accuracy: 0.001)
        XCTAssertEqual(d.gapsOver1s, 1)
        XCTAssertEqual(d.gapsOver3s, 0)
        XCTAssertTrue(lines.contains { $0.hasPrefix("gap=2.50s from=appleMusic to=appleMusic cause=advance") })
    }

    /// A start that hops rows (stall → on-device hop) is ONE transition from its original start.
    func testHopInsideOneSilenceStaysOneTransitionFromOriginalStart() {
        let m = makeMeter()
        prime(m, backend: "appleMusic")
        m.transitionBegan(cause: "advance", now: t0.addingTimeInterval(100))
        m.trackStarting(backend: "burned")
        m.transitionBegan(cause: "start", now: t0.addingTimeInterval(120))   // the hop's playCurrent
        m.trackStarting(backend: "burned")
        m.firstAudio(now: t0.addingTimeInterval(130))
        let d = m.day(t0)
        XCTAssertEqual(d.transitions, 2, "prime + one hop transition")
        XCTAssertEqual(d.byPair["appleMusic→burned"]?.seconds ?? 0, 30, accuracy: 0.001)
        XCTAssertEqual(d.gapsOver10s, 1)
    }

    func testAbandonedTransitionIsNotRecorded() {
        let m = makeMeter()
        prime(m, backend: "burned")
        m.transitionBegan(cause: "advance", now: t0.addingTimeInterval(10))
        m.transitionAbandoned(reason: "paused")
        m.firstAudio(now: t0.addingTimeInterval(500))   // the listener's later ▶
        XCTAssertNil(m.day(t0).byPair["burned→burned"])
        XCTAssertEqual(m.day(t0).transitions, 1, "only the prime")
    }

    func testNonAdvanceCausesArePrefixed() {
        let m = makeMeter()
        prime(m, backend: "burned")
        m.transitionBegan(cause: "skip", now: t0.addingTimeInterval(5))
        m.trackStarting(backend: "appleMusic")
        m.firstAudio(now: t0.addingTimeInterval(7))
        XCTAssertNotNil(m.day(t0).byPair["skip:burned→appleMusic"])
        XCTAssertNotNil(m.day(t0).byPair["start:none→burned"])
    }

    func testContinuousSplitAndRatio() {
        let m = makeMeter()
        m.accumulate(active: 100, dead: 4, transitionDead: 3, now: t0)
        let d = m.day(t0)
        XCTAssertEqual(d.activeSeconds, 100)
        XCTAssertEqual(d.deadSeconds, 4)
        XCTAssertEqual(d.transitionDeadSeconds, 3)
        XCTAssertEqual(d.midSongDeadSeconds, 1)
        XCTAssertEqual(d.deadRatio, 0.04, accuracy: 1e-9)
    }

    func testDaysRollOverAndPersistAcrossRelaunch() {
        let m = makeMeter()
        m.accumulate(active: 60, dead: 2, transitionDead: 2, now: t0)
        m.accumulate(active: 30, dead: 1, transitionDead: 0, now: t0.addingTimeInterval(86_400))
        m.flush(now: t0.addingTimeInterval(86_400))
        let reloaded = makeMeter()
        XCTAssertEqual(reloaded.document.days.count, 2)
        XCTAssertEqual(reloaded.day(t0).activeSeconds, 60)
        XCTAssertEqual(reloaded.day(t0.addingTimeInterval(86_400)).midSongDeadSeconds, 1)
    }

    func testSummaryLoggedEveryActiveWindow() {
        let m = makeMeter()
        let saved = DeadAirMeter.summaryEveryActiveSeconds
        DeadAirMeter.summaryEveryActiveSeconds = 10
        defer { DeadAirMeter.summaryEveryActiveSeconds = saved }
        for i in 0..<10 { m.accumulate(active: 1, dead: 0, transitionDead: 0, now: t0.addingTimeInterval(Double(i))) }
        XCTAssertEqual(lines.filter { $0.hasPrefix("day=") }.count, 1)
    }

    // MARK: Supervisor feeds

    func testSupervisorCountsActiveAndTransitionDeadSeconds() {
        var core = PlaybackSupervisor.Core()
        var p = PlaybackSupervisor.Probe()
        p.lane = .appleMusic; p.intentPlaying = true; p.songId = "s1"
        p.audible = true
        for i in 0..<10 { _ = core.step(p, now: t0.addingTimeInterval(Double(i))) }
        p.audible = false; p.startPending = true
        for i in 10..<13 { _ = core.step(p, now: t0.addingTimeInterval(Double(i))) }
        p.startPending = false
        for i in 13..<15 { _ = core.step(p, now: t0.addingTimeInterval(Double(i))) }
        XCTAssertEqual(core.activeTotal, 14, accuracy: 0.001, "first tick has no dt")
        XCTAssertEqual(core.deadAirTotal, 5, accuracy: 0.001)
        XCTAssertEqual(core.transitionDeadTotal, 3, accuracy: 0.001)
    }

    func testSupervisorPausedListenerIsNeitherActiveNorDead() {
        var core = PlaybackSupervisor.Core()
        var p = PlaybackSupervisor.Probe()
        p.lane = .local; p.intentPlaying = false
        for i in 0..<20 { _ = core.step(p, now: t0.addingTimeInterval(Double(i))) }
        XCTAssertEqual(core.activeTotal, 0)
        XCTAssertEqual(core.deadAirTotal, 0)
    }

    func testSupervisorShellFeedsMeterAndAbandonsOnPause() {
        let m = makeMeter()
        prime(m, backend: "burned")
        var p = PlaybackSupervisor.Probe()
        p.lane = .local; p.intentPlaying = true; p.startPending = true
        var clock = t0
        let sup = PlaybackSupervisor(probe: { p }, perform: { _ in })
        sup.now = { clock }
        sup.log = { _ in }
        sup.meter = m
        m.transitionBegan(cause: "advance", now: clock)
        for _ in 0..<4 { sup.tick(); clock.addTimeInterval(1) }
        XCTAssertEqual(m.day(t0).transitionDeadSeconds, 3, accuracy: 0.001)
        p.intentPlaying = false
        sup.tick()
        XCTAssertNil(m.open, "a listener pause abandons the open transition")
    }

    // MARK: Interruption during a pending start

    /// The incident classifier sees each `[deadair]` line as the reporter would.
    private func incidents(_ lines: [String]) -> [DiagIncidentClassifier.Hit] {
        lines.compactMap { DiagIncidentClassifier.classify(category: "deadair", message: $0) }
    }

    /// CarPlay connect during a pending start, audio 1.7 s later: a normal gap, no abandon, no incident.
    func testInterruptionDuringPendingStartThenAudioIsANormalGap() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let start = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: start)
        m.trackStarting(backend: "burned")
        m.interruption(open: true, now: start)
        m.interruption(open: true, now: start.addingTimeInterval(1))
        m.firstAudio(backend: "burned", now: start.addingTimeInterval(1.7))
        XCTAssertNil(m.open)
        XCTAssertFalse(lines.contains { $0.hasPrefix("abandoned") }, "\(lines)")
        XCTAssertTrue(incidents(lines).isEmpty, "\(lines)")
        let d = m.day(t0)
        XCTAssertEqual(d.transitions, 2, "prime + the interrupted start")
        XCTAssertEqual(d.byPair["start:burned→burned"]?.seconds ?? 0, 1.7, accuracy: 0.001)
    }

    /// Interruption holds the start open until the cap passes with no audio: abandoned, reason=interruption, incident filed.
    func testInterruptionCapWithNoAudioAbandonsAndFilesIncident() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let start = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: start)
        m.trackStarting(backend: "burned")
        m.interruption(open: true, now: start)
        let cap = DeadAirMeter.interruptionCap
        m.interruption(open: true, now: start.addingTimeInterval(cap - 1))
        XCTAssertNotNil(m.open, "still inside the cap: the start stays open")
        m.interruption(open: true, now: start.addingTimeInterval(cap))
        XCTAssertNil(m.open)
        XCTAssertTrue(lines.contains("abandoned cause=start from=burned reason=interruption"), "\(lines)")
        let hits = incidents(lines)
        XCTAssertEqual(hits.map(\.type), [.deadAirAbandoned])
        XCTAssertEqual(hits.first?.context["reason"], "interruption")
        XCTAssertNil(m.day(t0).byPair["start:burned→burned"], "an abandoned start records no gap")
    }

    /// Interruption ends with no audio yet: abandoned with reason=interruption right away.
    func testInterruptionEndingWithoutAudioAbandons() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let start = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: start)
        m.interruption(open: true, now: start)
        m.interruption(open: false, now: start.addingTimeInterval(3))
        XCTAssertNil(m.open)
        XCTAssertTrue(lines.contains("abandoned cause=start from=burned reason=interruption"), "\(lines)")
        XCTAssertEqual(incidents(lines).map(\.type), [.deadAirAbandoned])
    }

    /// A supervisor beat during a pending start with an interruption open holds the start (no abandon).
    func testSupervisorInterruptionHoldsPendingStart() {
        let m = makeMeter()
        prime(m, backend: "burned")
        var p = PlaybackSupervisor.Probe()
        p.lane = .local; p.intentPlaying = true; p.startPending = true; p.interruptionOpen = true
        var clock = t0
        let sup = PlaybackSupervisor(probe: { p }, perform: { _ in })
        sup.now = { clock }
        sup.log = { _ in }
        sup.meter = m
        m.transitionBegan(cause: "advance", now: clock)
        for _ in 0..<4 { sup.tick(); clock.addTimeInterval(1) }
        XCTAssertNotNil(m.open, "an interruption alone must not abandon a pending start")
        XCTAssertFalse(lines.contains { $0.hasPrefix("abandoned") }, "\(lines)")
    }

    // MARK: Review fixes (interruption state lifecycle, suspended ticker, run marker)

    /// Interrupt, audio, then a NEW start: a beat with the interruption ended must not abandon it.
    func testInterruptionClearedByAudioDoesNotAbandonALaterStart() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let a = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: a)
        m.interruption(open: true, now: a)
        m.firstAudio(backend: "burned", now: a.addingTimeInterval(1.7))
        let b = t0.addingTimeInterval(120)
        m.transitionBegan(cause: "advance", now: b)
        m.trackStarting(backend: "burned")
        m.interruption(open: false, now: b.addingTimeInterval(1))
        m.interruption(open: false, now: b.addingTimeInterval(2))
        XCTAssertNotNil(m.open, "the new start is not abandoned by the earlier interruption")
        XCTAssertFalse(lines.contains { $0.hasPrefix("abandoned") }, "\(lines)")
    }

    /// A new interruption after one ended starts its own 15 s clock (no carry-over from the first).
    func testOverlappingInterruptionRestartsTheCapClock() {
        let m = makeMeter()
        prime(m, backend: "burned")
        m.interruption(open: true, now: t0)
        m.interruption(open: false, now: t0.addingTimeInterval(5))     // first one ends, no start open
        let start = t0.addingTimeInterval(6)
        m.transitionBegan(cause: "start", now: start)
        m.interruption(open: true, now: start.addingTimeInterval(2))   // a second one begins: clock at +2
        // Without the restart the clock would still run from t0 and abandon at t0+15 (= start+9).
        m.interruption(open: true, now: start.addingTimeInterval(10))
        XCTAssertNotNil(m.open, "8 s into the second interruption: the start stays open")
        XCTAssertFalse(lines.contains { $0.hasPrefix("abandoned") }, "\(lines)")
        m.interruption(open: true, now: start.addingTimeInterval(17.5))
        XCTAssertNil(m.open, "15.5 s after the second interruption began")
        XCTAssertTrue(lines.contains("abandoned cause=start from=burned reason=interruption"), "\(lines)")
    }

    /// A 120 s gap where the ticker ran at the start and then went quiet (suspended) is excluded from
    /// the dead-air sums and logged as excluded, not recorded as a 120 s transition.
    func testSuspendedTickerGapIsExcludedNotInflated() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let start = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: start)
        m.trackStarting(backend: "burned")
        m.accumulate(active: 1, dead: 1, transitionDead: 1, now: start)   // the ticker beats at the start...
        m.firstAudio(backend: "burned", now: start.addingTimeInterval(120))   // ...then is suspended for 120 s
        let d = m.day(t0)
        XCTAssertEqual(d.transitions, 1, "only the prime")
        XCTAssertEqual(d.transitionGapSeconds, 0, accuracy: 0.001)
        XCTAssertEqual(d.gapsOver10s, 0)
        XCTAssertNil(d.byPair["start:burned→burned"])
        XCTAssertTrue(lines.contains { $0.hasPrefix("excluded reason=interruption gap=120.00s") }, "\(lines)")
        XCTAssertTrue(incidents(lines).isEmpty, "an excluded gap files no incident")
    }

    /// A 30 s stall with a LIVE ticker (beats every second) is real dead air and counts.
    func testLongStallWithLiveTickerCounts() {
        let m = makeMeter()
        prime(m, backend: "burned")
        let start = t0.addingTimeInterval(100)
        m.transitionBegan(cause: "start", now: start)
        m.trackStarting(backend: "burned")
        for i in 0...30 { m.accumulate(active: 1, dead: 1, transitionDead: 1, now: start.addingTimeInterval(Double(i))) }
        m.firstAudio(backend: "burned", now: start.addingTimeInterval(30))
        XCTAssertEqual(m.day(t0).byPair["start:burned→burned"]?.seconds ?? 0, 30, accuracy: 0.001)
        XCTAssertFalse(lines.contains { $0.hasPrefix("excluded") }, "\(lines)")
    }

    /// The run marker's startPending is set at a start and cleared at first audio or an abandon.
    func testStartPendingMarkIsSetAtStartAndClearedAtAudioOrAbandon() {
        let m = makeMeter()
        m.transitionBegan(cause: "start", now: t0)
        m.trackStarting(backend: "appleMusic")
        XCTAssertEqual(marks, [true])
        m.trackStarting(backend: "appleMusic")
        XCTAssertEqual(marks, [true], "writes only on change")
        m.firstAudio(backend: "appleMusic", now: t0.addingTimeInterval(1))
        XCTAssertEqual(marks, [true, false])
        m.trackStarting(backend: "burned")
        m.transitionAbandoned(reason: "stop")
        XCTAssertEqual(marks, [true, false, true, false], "an abandon (stop) clears a pending start")
        m.transitionAbandoned(reason: "paused")
        XCTAssertEqual(marks, [true, false, true, false], "no repeat write while already clear")
    }
}
