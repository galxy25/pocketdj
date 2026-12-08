import XCTest
@testable import PocketDJ

/// SCRATCH FX — the PURE gesture model (`ScratchModel`). No audio. docs/design/scratch-fx.md.
final class ScratchModelTests: XCTestCase {

    // MARK: Mapping

    func testPlatterDeltaIsClockwisePositiveAndScalesWithSecondsPerRev() {
        let c = CGPoint(x: 100, y: 100)
        // 3 o'clock → 6 o'clock on screen (y down) is a quarter turn CLOCKWISE.
        let d = ScratchModel.platterDelta(from: CGPoint(x: 150, y: 100), to: CGPoint(x: 100, y: 150),
                                          center: c, secondsPerRev: 2)
        XCTAssertEqual(d, 0.5, accuracy: 1e-9)
        // …and back is counter-clockwise (reverse).
        let back = ScratchModel.platterDelta(from: CGPoint(x: 100, y: 150), to: CGPoint(x: 150, y: 100),
                                             center: c, secondsPerRev: 2)
        XCTAssertEqual(back, -0.5, accuracy: 1e-9)
    }

    func testPlatterDeltaUnwrapsAcrossTheSeam() {
        let c = CGPoint.zero
        func pt(_ deg: Double) -> CGPoint { CGPoint(x: cos(deg * .pi / 180), y: sin(deg * .pi / 180)) }
        // 170° → 190° (= −170°) crosses the ±180° atan2 seam: a +20° CLOCKWISE step, not −340°.
        let fwd = ScratchModel.platterDelta(from: pt(170), to: pt(190), center: c, secondsPerRev: 360)
        XCTAssertEqual(fwd, 20, accuracy: 1e-6)
        let rev = ScratchModel.platterDelta(from: pt(190), to: pt(170), center: c, secondsPerRev: 360)
        XCTAssertEqual(rev, -20, accuracy: 1e-6)
    }

    func testWaveformScaleIs120PointsPerSecond() {
        XCTAssertEqual(ScratchModel.waveformDelta(dx: 120), 1, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.waveformDelta(dx: -60), -0.5, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.waveformDelta(dx: 30, pointsPerSecond: 60), 0.5, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.waveformDelta(dx: 10, pointsPerSecond: 0), 0)
    }

    // MARK: Clamp + accumulation

    func testTargetClampsToTheWindow() {
        var m = ScratchModel()
        m.begin(atSongSeconds: 5, window: 2...8)
        m.armed()
        XCTAssertEqual(m.drag(deltaSeconds: 100), 8)
        XCTAssertEqual(m.drag(deltaSeconds: -100), 2)
        XCTAssertEqual(m.drag(deltaSeconds: 1), 6, accuracy: 1e-12)
    }

    func testBeginClampsTheAnchorIntoTheWindow() {
        var m = ScratchModel()
        m.begin(atSongSeconds: 50, window: 0...10)
        XCTAssertEqual(m.target, 10)
    }

    func testGesturesAccumulateAcrossBeginEndCycles() {
        var m = ScratchModel()
        m.begin(atSongSeconds: 5, window: 0...30); m.armed()
        let t1 = m.drag(deltaSeconds: 2)
        XCTAssertEqual(t1, 7, accuracy: 1e-12)
        m.end(); m.finish()
        // Re-touch anchors at the head the engine reports (≈ where the last scratch left it).
        m.begin(atSongSeconds: t1, window: 0...30); m.armed()
        XCTAssertEqual(m.drag(deltaSeconds: -3), 4, accuracy: 1e-12)
    }

    func testRebaseKeepsTheFingersDisplacement() {
        var m = ScratchModel()
        m.begin(atSongSeconds: 10, window: 0...100)
        m.drag(deltaSeconds: 1)                       // finger moved while the window was decoding
        m.rebase(anchorSeconds: 10.05, window: 0...30)
        XCTAssertEqual(m.target, 11.05, accuracy: 1e-12)
        m.armed()
        XCTAssertEqual(m.drag(deltaSeconds: 100), 30)
    }

    // MARK: Phase

    func testPhaseTransitions() {
        var m = ScratchModel()
        XCTAssertEqual(m.phase, .idle)
        m.begin(atSongSeconds: 1, window: 0...10)
        XCTAssertEqual(m.phase, .arming)
        m.armed()
        XCTAssertEqual(m.phase, .scratching)
        XCTAssertEqual(m.end(), .releasing)
        XCTAssertEqual(m.phase, .releasing)
        // A late drag after lift changes nothing.
        let t = m.target
        XCTAssertEqual(m.drag(deltaSeconds: 5), t)
        m.finish()
        XCTAssertEqual(m.phase, .idle)
        XCTAssertEqual(m.end(), .idle)
    }

    func testHeldAfterEightyMillisecondsOfStillness() {
        var m = ScratchModel()
        m.begin(atSongSeconds: 5, window: 0...10, now: 0)
        m.armed()
        m.drag(deltaSeconds: 0.5, now: 0.00)           // moving
        m.drag(deltaSeconds: 0.5, now: 0.05)           // still since
        XCTAssertEqual(m.phase(at: 0.05), .scratching, "not yet 80 ms")
        XCTAssertEqual(m.phase(at: 0.09), .held)
        m.drag(deltaSeconds: 0.6, now: 0.10)           // 0.1 s of audio in 0.05 s = 2× → moving again
        XCTAssertEqual(m.phase(at: 0.10), .scratching)
        XCTAssertEqual(m.phase(at: 0.17), .scratching)
        XCTAssertEqual(m.phase(at: 0.19), .held)
    }

    func testHeldPhaseIsOnlyForALiveScratch() {
        var m = ScratchModel()
        XCTAssertEqual(m.phase(at: 100), .idle)
        m.begin(atSongSeconds: 5, window: 0...10, now: 0)
        XCTAssertEqual(m.phase(at: 100), .arming)
        m.armed(); m.end()
        XCTAssertEqual(m.phase(at: 100), .releasing)
    }

    // MARK: Landing

    func testLandingLeadAimsWhereTheScratchWillBeWhenTheVoiceIsHeard() {
        // 1× deck: head + lead.
        XCTAssertEqual(ScratchModel.landingSeconds(head: 10, lead: 0.06, rate: 1, duration: 100), 10.06, accuracy: 1e-12)
        // A synced 0.94× deck: the scratch advances lead × rate in the lead window, not lead.
        XCTAssertEqual(ScratchModel.landingSeconds(head: 10, lead: 0.2, rate: 0.94, duration: 100), 10.188, accuracy: 1e-12)
        // The Mix twin has no extra 30 ms of headroom: lead = the stretcher latency alone.
        XCTAssertEqual(ScratchModel.landingSeconds(head: 10, lead: 0.05, rate: 1, duration: 100), 10.05, accuracy: 1e-12)
    }

    func testLandingNearTheEndIsBackedOffSoATailStillSchedules() {
        // A head at the very end (a forward scratch clamps to the window top = duration) must not land AT the end.
        XCTAssertEqual(ScratchModel.landingSeconds(head: 99.99, lead: 0.1, rate: 1, duration: 100, endGuard: 0.05), 99.95, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.landingSeconds(head: 100, lead: 0.1, rate: 1, duration: 100, endGuard: 0.05), 99.95, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.landingSeconds(head: 0, lead: 0.1, rate: 1, duration: 0.02, endGuard: 0.05), 0, accuracy: 1e-12)
        XCTAssertEqual(ScratchModel.landingSeconds(head: 100, lead: 0.1, rate: 1, duration: 100), 100, accuracy: 1e-12)
    }
}
