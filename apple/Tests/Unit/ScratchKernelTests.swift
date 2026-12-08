import XCTest
@testable import PocketDJ

/// SCRATCH FX — the render-thread kernel (`ScratchKernel`) over a synthetic PCM window. No audio device.
final class ScratchKernelTests: XCTestCase {

    /// A `seconds`-long window of `rate` Hz audio whose sample value is `1 + frame/frames` (a rising ramp,
    /// strictly monotonic in position) — so the OUTPUT'S direction reveals the playback direction.
    private final class Window {
        let l: UnsafeMutablePointer<Float>
        let r: UnsafeMutablePointer<Float>
        let frames: Int
        let rate: Double
        init(seconds: Double, rate: Double) {
            self.rate = rate
            frames = Int(seconds * rate)
            l = .allocate(capacity: frames); r = .allocate(capacity: frames)
            for i in 0..<frames { l[i] = 1 + Float(i) / Float(frames); r[i] = l[i] }
        }
        deinit { l.deallocate(); r.deallocate() }
        func kernel(head: Double, bufferStart: Double = 0) -> ScratchKernel {
            var k = ScratchKernel()
            k.place(left: UnsafePointer(l), right: UnsafePointer(r), srcFrames: frames, srcRate: rate,
                    bufferStart: bufferStart, validLo: 0, validHi: frames, headSeconds: head)
            return k
        }
    }

    private let outRate = 44_100.0
    private let block = 441            // 10 ms

    private func run(_ k: inout ScratchKernel, blocks: Int, target: (Int) -> Double, mode: ScratchKernel.Mode = .scratch, releaseRate: Double = 1)
        -> [Float] {
        var out: [Float] = []
        var l = [Float](repeating: 0, count: block), r = l
        for b in 0..<blocks {
            l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in
                    _ = k.render(left: lp.baseAddress!, right: rp.baseAddress!, frames: block,
                                 outRate: outRate, target: target(b), mode: mode, releaseRate: releaseRate)
                }
            }
            out += l
        }
        return out
    }

    func testForwardTargetPlaysForwardAtSpeed() {
        let w = Window(seconds: 40, rate: 44_100)
        var k = w.kernel(head: 10)
        let out = run(&k, blocks: 60, target: { _ in 30 })     // far ahead ⇒ clamped 4×
        let steady = Array(out[(30 * block)...])               // past the spin-up
        var increasing = true
        for i in 1..<steady.count where steady[i] <= steady[i - 1] { increasing = false; break }
        XCTAssertTrue(increasing, "forward scratch reads the ramp upward")
        XCTAssertGreaterThan(k.headSeconds, 10.5)
    }

    func testBackwardTargetPlaysInReverse() {
        let w = Window(seconds: 40, rate: 44_100)
        var k = w.kernel(head: 30)
        let out = run(&k, blocks: 60, target: { _ in 5 })
        let steady = Array(out[(30 * block)...])
        var decreasing = true
        for i in 1..<steady.count where steady[i] >= steady[i - 1] { decreasing = false; break }
        XCTAssertTrue(decreasing, "left / counter-clockwise reads the ramp backward")
        XCTAssertLessThan(k.headSeconds, 29.5)
    }

    func testRateNeverExceedsFourTimes() {
        let w = Window(seconds: 40, rate: 44_100)
        var k = w.kernel(head: 20)
        _ = run(&k, blocks: 200, target: { b in (b / 50) % 2 == 0 ? 39 : 1 })   // hard back-and-forth
        XCTAssertLessThanOrEqual(k.peakAbsRate, ScratchKernel.maxRate + 1e-9)
        XCTAssertGreaterThan(k.peakAbsRate, 3.9, "…and it does reach the clamp")
    }

    func testRestingRecordIsSilent() {
        let w = Window(seconds: 10, rate: 44_100)
        var k = w.kernel(head: 5)
        let out = run(&k, blocks: 20, target: { _ in 5 })
        XCTAssertEqual(out.map(abs).max() ?? 1, 0, accuracy: 0, "a record that never moved makes no sound")
        XCTAssertEqual(k.headSeconds, 5, accuracy: 1e-9)
    }

    func testHeldFingerDecaysToSilenceWithin200ms() {
        let w = Window(seconds: 30, rate: 44_100)
        var k = w.kernel(head: 10)
        // The finger drags at 1× for 300 ms (target rides ahead), then STOPS (target frozen).
        var t = 10.0
        _ = run(&k, blocks: 30, target: { _ in t += 0.01; return t })
        let frozen = t
        XCTAssertGreaterThan(k.rate, 0.5, "moving under the finger")
        let tail = run(&k, blocks: 20, target: { _ in frozen })       // 200 ms held
        let last = tail.suffix(block)
        XCTAssertEqual(last.map(abs).max() ?? 1, 0, accuracy: 0.05, "silent once the finger has been still 200 ms")
        XCTAssertLessThan(abs(k.rate), ScratchKernel.silenceBelow)
        XCTAssertEqual(k.headSeconds, frozen, accuracy: 0.003, "the head stops at the finger")
    }

    func testReleaseReachesUnityRateWithin120ms() {
        let w = Window(seconds: 40, rate: 44_100)
        var k = w.kernel(head: 10)
        _ = run(&k, blocks: 40, target: { _ in 30 })          // at 4×
        XCTAssertEqual(k.rate, 4, accuracy: 0.01)
        _ = run(&k, blocks: 12, target: { _ in 0 }, mode: .release)   // 12 × 10 ms = 120 ms
        XCTAssertEqual(k.rate, 1.0, accuracy: 0.01)
        // From reverse too.
        var k2 = w.kernel(head: 30)
        _ = run(&k2, blocks: 40, target: { _ in 5 })
        XCTAssertLessThan(k2.rate, -3.9)
        _ = run(&k2, blocks: 12, target: { _ in 0 }, mode: .release)
        XCTAssertEqual(k2.rate, 1.0, accuracy: 0.01)
    }

    /// A deck synced to 0.94× (or +8 %) hands over to normal voices running at THAT speed: the tail must not spin to 1×.
    func testReleaseSpinsToTheDecksOwnRate() {
        let w = Window(seconds: 40, rate: 44_100)
        for rate in [0.94, 1.08] {
            var k = w.kernel(head: 10)
            _ = run(&k, blocks: 40, target: { _ in 30 })           // at 4×
            _ = run(&k, blocks: 12, target: { _ in 0 }, mode: .release, releaseRate: rate)
            XCTAssertEqual(k.rate, rate, accuracy: 0.01, "release settles at the deck's effective tempo")
            let before = k.headSeconds
            _ = run(&k, blocks: 100, target: { _ in 0 }, mode: .release, releaseRate: rate)   // 1 s
            XCTAssertEqual(k.headSeconds - before, rate, accuracy: 0.01)
        }
        // From a reverse scratch too.
        var k = w.kernel(head: 30)
        _ = run(&k, blocks: 40, target: { _ in 5 })
        _ = run(&k, blocks: 12, target: { _ in 0 }, mode: .release, releaseRate: 0.94)
        XCTAssertEqual(k.rate, 0.94, accuracy: 0.01)
    }

    func testReleaseIgnoresTheTargetAndPlaysOn() {
        let w = Window(seconds: 40, rate: 44_100)
        var k = w.kernel(head: 10)
        _ = run(&k, blocks: 30, target: { _ in 10 }, mode: .release)   // target would pin the head at 10
        XCTAssertGreaterThan(k.headSeconds, 10.2, "release plays on regardless of the target")
        XCTAssertEqual(k.rate, 1.0, accuracy: 0.01)
    }

    func testHeadNeverLeavesTheBuffer() {
        let w = Window(seconds: 4, rate: 44_100)
        var k = w.kernel(head: 2)
        _ = run(&k, blocks: 80, target: { _ in 1000 })
        XCTAssertLessThanOrEqual(k.headSeconds, k.validSeconds.upperBound + 1e-9)
        _ = run(&k, blocks: 160, target: { _ in -1000 })
        XCTAssertGreaterThanOrEqual(k.headSeconds, k.validSeconds.lowerBound - 1e-9)
        // …and release at the wall doesn't run off it either.
        _ = run(&k, blocks: 600, target: { _ in 0 }, mode: .release)
        XCTAssertLessThanOrEqual(k.headSeconds, k.validSeconds.upperBound + 1e-9)
    }

    func testSourceRateStepIs48kTo44k1() {
        let w = Window(seconds: 20, rate: 48_000)
        var k = w.kernel(head: 2)
        _ = run(&k, blocks: 30, target: { _ in 0 }, mode: .release)   // settle at 1×
        let before = k.pos
        _ = run(&k, blocks: 1, target: { _ in 0 }, mode: .release)
        XCTAssertEqual((k.pos - before) / Double(block), 48_000.0 / 44_100.0, accuracy: 1e-6)
    }

    func testHermiteReproducesALinearRamp() {
        // A pure ramp is reproduced exactly by cubic Hermite at fractional positions: at 1× against
        // a 48k source the output must lie on the ramp (no stair-stepping / zipper).
        let w = Window(seconds: 5, rate: 48_000)
        var k = w.kernel(head: 1)
        let out = run(&k, blocks: 40, target: { _ in 0 }, mode: .release)
        let steady = Array(out[(20 * block)...])
        var maxDeltaErr: Float = 0
        let step = Float(48_000.0 / 44_100.0) / Float(w.frames)
        for i in 1..<steady.count { maxDeltaErr = max(maxDeltaErr, abs((steady[i] - steady[i - 1]) - step)) }
        XCTAssertLessThan(maxDeltaErr, 1e-5)
    }

    func testBufferStartMapsSongSecondsToFrames() {
        // The window covers song seconds 100…110; a head at 105 starts mid-buffer.
        let w = Window(seconds: 10, rate: 44_100)
        let k = w.kernel(head: 105, bufferStart: 100)
        XCTAssertEqual(k.pos, 5 * 44_100, accuracy: 1)
        XCTAssertEqual(k.headSeconds, 105, accuracy: 1e-6)
        XCTAssertEqual(k.validSeconds.lowerBound, 100, accuracy: 1e-6)
    }

    func testGateIsSmoothstep() {
        XCTAssertEqual(ScratchKernel.gate(0), 0)
        XCTAssertEqual(ScratchKernel.gate(ScratchKernel.silenceBelow), 1, accuracy: 1e-12)
        XCTAssertEqual(ScratchKernel.gate(ScratchKernel.silenceBelow / 2), 0.5, accuracy: 1e-12)
        XCTAssertEqual(ScratchKernel.gate(3), 1)
    }
}
