import XCTest
@testable import PocketDJ

/// Remote observability for the audio chain: the readback summary + the anomaly rules + the log throttle.
final class DSPProbeTests: XCTestCase {

    private func healthy() -> DSPReadback {
        DSPReadback(label: "np", songId: "sng_a",
                    effects: ["filter": .init(audible: false, param: 18000), "reverb": .init(audible: false, param: 0),
                              "flanger": .init(audible: false, param: 0), "compressor": .init(audible: false, param: 0)],
                    trimDb: 0, inputVolume: 1, mainGain: nil, rate: 1, pitchCents: 0, eqDb: nil, stemVolumes: [:])
    }
    private func expect() -> DSPExpectation { DSPExpectation(effectOn: [:], trimDb: 0, inputVolume: 1, rate: 1, pitchCents: 0) }

    func testHealthyChainHasNoAnomaliesAndAShortSummary() {
        XCTAssertEqual(DSPProbe.anomalies(healthy(), expected: expect()), [])
        XCTAssertEqual(DSPProbe.summary(healthy()), "fx=none trim=0.0 vol=1.00 rate=1.000")
    }

    /// THE reported bug: a filter left audible (rolled off to ~900 Hz) while the UI says no effect is on.
    func testFilterLeftAudibleWhileUIOffIsAnAnomaly() {
        var r = healthy(); r.effects["filter"] = .init(audible: true, param: 900)
        XCTAssertEqual(DSPProbe.anomalies(r, expected: expect()), ["fx-leak:filter@900"])
        XCTAssertTrue(DSPProbe.summary(r).hasPrefix("fx=filter@900Hz"))
    }

    func testUserEnabledEffectIsNotALeakButAMissingOneIs() {
        var r = healthy(); r.effects["reverb"] = .init(audible: true, param: 60)
        var e = expect(); e.effectOn["reverb"] = true
        XCTAssertEqual(DSPProbe.anomalies(r, expected: e), [])
        r.effects["reverb"] = .init(audible: false, param: 0)
        XCTAssertEqual(DSPProbe.anomalies(r, expected: e), ["fx-missing:reverb"])
    }

    func testStaleLevelingTrimAndVolumeDriftAreNamed() {
        var r = healthy(); r.trimDb = -9; r.inputVolume = 0.4
        let a = DSPProbe.anomalies(r, expected: expect())
        XCTAssertTrue(a.contains { $0.hasPrefix("trim-drift") })
        XCTAssertTrue(a.contains { $0.hasPrefix("volume-drift") })
    }

    func testStemAndEQDriftOnMixDecks() {
        var r = healthy(); r.eqDb = [0, 0, -12]; r.stemVolumes = ["vocals": 0, "drums": 1, "bass": 1, "other": 1]
        var e = expect(); e.eqDb = [0, 0, 0]; e.stemVolumes = ["vocals": 1, "drums": 1, "bass": 1, "other": 1]
        let a = DSPProbe.anomalies(r, expected: e)
        XCTAssertTrue(a.contains { $0.hasPrefix("eq-drift:band2") })
        XCTAssertTrue(a.contains { $0.hasPrefix("stem-drift:vocals") })
    }

    func testNothingIsFlaggedWhileATransitionIsInFlight() {
        var r = healthy(); r.effects["filter"] = .init(audible: true, param: 900); r.trimDb = -9
        var e = expect(); e.transitionActive = true
        XCTAssertEqual(DSPProbe.anomalies(r, expected: e), [])
    }

    func testThrottleLogsStateOnChangeEventAndHeartbeatAndAnomalyEdges() {
        var t = DSPProbeThrottle(); let t0 = Date()
        XCTAssertEqual(t.decide(summary: "a", anomalies: [], event: false, now: t0), [.state])        // first sight
        XCTAssertEqual(t.decide(summary: "a", anomalies: [], event: false, now: t0 + 5), [])           // quiet
        XCTAssertEqual(t.decide(summary: "a", anomalies: [], event: true, now: t0 + 6), [.state])      // event
        XCTAssertEqual(t.decide(summary: "b", anomalies: ["x"], event: false, now: t0 + 7), [.anomaly(cleared: false), .state])
        XCTAssertEqual(t.decide(summary: "b", anomalies: ["x"], event: false, now: t0 + 8), [])        // same set: quiet
        XCTAssertEqual(t.decide(summary: "b", anomalies: [], event: false, now: t0 + 9), [.anomaly(cleared: true)])
        XCTAssertEqual(t.decide(summary: "b", anomalies: [], event: false, now: t0 + 80), [.state])    // heartbeat
    }
}
