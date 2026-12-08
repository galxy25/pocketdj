import Foundation

// SCRATCH FX — the two PURE pieces (no audio imports; unit-tested without a device).
// docs/design/scratch-fx.md.
//
//  • `ScratchModel` (main thread): turns a drag into a TARGET song position. Position-coupled
//    vinyl — finger displacement maps to audio displacement; the render thread chases the target.
//  • `ScratchKernel` (render thread): chases the target over a caller-owned PCM window with a
//    slew-limited rate, 4-point Hermite interpolation and a held-record gate. No allocation, no
//    locks, no Objective-C: it runs inside an `AVAudioSourceNode` block.

// MARK: - ScratchModel

struct ScratchModel: Equatable {
    enum Phase: Equatable { case idle, arming, scratching, held, releasing }

    /// Below this |audio speed| (× real time) the record counts as stopped under the finger.
    static let heldSpeed = 0.05
    /// …for at least this long before the UI reports `.held`.
    static let heldAfter = 0.08
    /// Waveform mapping: 120 pt of horizontal drag = 1 s of audio.
    static let waveformPointsPerSecond = 120.0

    private(set) var phase: Phase = .idle
    /// The clamped target song position (seconds) the render thread chases.
    private(set) var target: Double = 0
    private var anchor: Double = 0
    private var window: ClosedRange<Double> = 0...0
    private var lastDelta: Double = 0
    private var lastSampleAt: Double?
    private var lastMovingAt: Double = 0

    /// The touch went down with the playhead at `p`; the target may never leave `window`
    /// (the decoded span ∩ the song's bounds). Re-touching anchors at the CURRENT playhead, so
    /// gestures accumulate (the caller passes the scratch head, not the old anchor).
    mutating func begin(atSongSeconds p: Double, window: ClosedRange<Double>, now: Double = 0) {
        self.window = window
        anchor = min(max(p, window.lowerBound), window.upperBound)
        target = anchor
        lastDelta = 0
        lastSampleAt = nil
        lastMovingAt = now
        phase = .arming
    }

    /// The buffer arrived (the main voice kept sounding meanwhile): re-anchor at the playhead NOW
    /// and bound the target to the decoded window. The finger's total displacement is kept.
    mutating func rebase(anchorSeconds p: Double, window: ClosedRange<Double>) {
        self.window = window
        anchor = min(max(p, window.lowerBound), window.upperBound)
        target = min(max(anchor + lastDelta, window.lowerBound), window.upperBound)
    }

    /// The decoded window is in the buffer: the scratch is live.
    mutating func armed() { if phase == .arming { phase = .scratching } }

    /// `deltaSeconds` is the TOTAL audio displacement since touch-down (right/clockwise > 0).
    /// Returns the clamped target.
    @discardableResult
    mutating func drag(deltaSeconds: Double, now: Double = 0) -> Double {
        guard phase == .arming || phase == .scratching || phase == .held else { return target }
        target = min(max(anchor + deltaSeconds, window.lowerBound), window.upperBound)
        if let t0 = lastSampleAt, now > t0 {
            let speed = abs(deltaSeconds - lastDelta) / (now - t0)
            if speed >= Self.heldSpeed { lastMovingAt = now }
        } else if abs(deltaSeconds - lastDelta) > 0 {
            lastMovingAt = now
        }
        lastDelta = deltaSeconds
        lastSampleAt = now
        if phase == .held { phase = .scratching }
        return target
    }

    /// Where the normal voices must START so they are in step with the scratch when their first sample is HEARD: the scratch keeps
    /// running at the deck's `rate` for `lead` more seconds (start lead + stretcher latency), so aim `head + lead × rate`. Backed off
    /// the very end by `endGuard` (a start at/after the end schedules nothing — `seek` clamps the same way).
    static func landingSeconds(head: Double, lead: Double, rate: Double, duration: Double, endGuard: Double = 0) -> Double {
        min(max(0, duration - endGuard), head + lead * rate)
    }

    /// The UI phase at `now`: `.held` once a live scratch has been (nearly) still for
    /// `heldAfter`. UI-only — it freezes the platter's visual; the audio gates itself.
    func phase(at now: Double) -> Phase {
        guard phase == .scratching else { return phase }
        return now - lastMovingAt >= Self.heldAfter ? .held : .scratching
    }

    /// The finger lifted.
    @discardableResult
    mutating func end() -> Phase {
        guard phase != .idle else { return .idle }
        phase = .releasing
        return phase
    }

    /// Playback resumed (or the scratch was cancelled).
    mutating func finish() { phase = .idle }

    // MARK: Gesture mapping (pure)

    /// Audio seconds for the angle the finger swept about `center` between two points. The ±180°
    /// wrap is unwrapped so crossing the seam is continuous. Screen coordinates (y down), so a
    /// positive result is CLOCKWISE on screen — the way the record spins.
    static func platterDelta(from a: CGPoint, to b: CGPoint, center: CGPoint, secondsPerRev: Double) -> Double {
        let a0 = atan2(Double(a.y - center.y), Double(a.x - center.x))
        let a1 = atan2(Double(b.y - center.y), Double(b.x - center.x))
        var d = a1 - a0
        while d > .pi { d -= 2 * .pi }
        while d <= -.pi { d += 2 * .pi }
        return d / (2 * .pi) * secondsPerRev
    }

    /// Audio seconds for a horizontal drag of `dx` points (right = forward).
    static func waveformDelta(dx: Double, pointsPerSecond: Double = waveformPointsPerSecond) -> Double {
        guard pointsPerSecond > 0 else { return 0 }
        return dx / pointsPerSecond
    }
}

// MARK: - ScratchKernel

/// Render-thread maths over a caller-owned PCM window. The window is `srcFrames` frames at
/// `srcRate`; frame 0 is song second `bufferStart`; only `[validLo, validHi)` holds real audio.
struct ScratchKernel {
    enum Mode { case scratch, release }

    /// Largest playback speed (× real time) in either direction.
    static let maxRate = 4.0
    /// Time constant of the head chasing the target.
    static let tau = 0.040
    /// Rate slew limit while scratching (change in × per second).
    static let slewPerSecond = 60.0
    /// Release: ramp back to 1× over this long.
    static let releaseSeconds = 0.120
    /// |target − head| inside this is "on target" (no rate).
    static let deadband = 0.001
    /// A speed below this is silent (gain = smoothstep(|rate| / silenceBelow)).
    static let silenceBelow = 0.05

    private(set) var srcL: UnsafePointer<Float>?
    private(set) var srcR: UnsafePointer<Float>?
    private(set) var srcFrames = 0
    private(set) var srcRate = 44_100.0
    private(set) var bufferStart = 0.0
    private(set) var validLo = 0
    private(set) var validHi = 0
    /// Fractional read position (buffer frames).
    private(set) var pos = 0.0
    /// Current speed (× real time, signed; negative = reverse).
    private(set) var rate = 0.0
    /// Peak |rate| since `place` (tests / diagnostics).
    private(set) var peakAbsRate = 0.0
    private var releaseFrom: Double?

    init() {}

    /// Bind the window and put the head at song second `songSeconds`, at rest.
    mutating func place(left: UnsafePointer<Float>, right: UnsafePointer<Float>, srcFrames: Int, srcRate: Double,
                        bufferStart: Double, validLo: Int, validHi: Int, headSeconds: Double) {
        srcL = left; srcR = right
        self.srcFrames = srcFrames
        self.srcRate = srcRate
        self.bufferStart = bufferStart
        self.validLo = max(0, validLo)
        self.validHi = min(srcFrames, max(validLo, validHi))
        pos = min(max(Double(self.validLo), (headSeconds - bufferStart) * srcRate), Double(max(self.validLo, self.validHi - 1)))
        rate = 0
        peakAbsRate = 0
        releaseFrom = nil
    }

    var headSeconds: Double { bufferStart + pos / srcRate }

    /// The song second of the window's valid ends (for the model's clamp).
    var validSeconds: ClosedRange<Double> {
        bufferStart + Double(validLo) / srcRate ... bufferStart + Double(max(validLo, validHi - 1)) / srcRate
    }

    /// Fill `frames` samples of output at `outRate` Hz; returns the head (song seconds).
    /// `target` (song seconds) is ignored in `.release`, which slews the speed to 1× over 120 ms
    /// and plays on from wherever the head is.
    mutating func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int,
                         outRate: Double, target: Double, mode: Mode, releaseRate: Double = 1) -> Double {
        guard let sl = srcL, let sr = srcR, frames > 0, outRate > 0, validHi > validLo else {
            for i in 0..<max(0, frames) { left[i] = 0; right[i] = 0 }
            return headSeconds
        }
        let dt = Double(frames) / outRate
        let r0 = rate
        var r1: Double
        switch mode {
        case .scratch:
            releaseFrom = nil
            let err = target - headSeconds
            let want = abs(err) < Self.deadband ? 0 : min(max(err / Self.tau, -Self.maxRate), Self.maxRate)
            let maxStep = Self.slewPerSecond * dt
            r1 = r0 + min(max(want - r0, -maxStep), maxStep)
        case .release:
            // Spin back to the deck's own speed (1× unless it is tempo-synced), the speed its normal voices run at.
            if releaseFrom == nil { releaseFrom = r0 }
            let step = abs(releaseRate - (releaseFrom ?? r0)) / Self.releaseSeconds * dt
            r1 = r0 + min(max(releaseRate - r0, -step), step)
        }
        r1 = min(max(r1, -Self.maxRate), Self.maxRate)
        let ratio = srcRate / outRate
        let lo = Double(validLo), hi = Double(validHi - 1)
        var p = pos
        let inv = 1 / Double(frames)
        for i in 0..<frames {
            let r = r0 + (r1 - r0) * (Double(i) + 1) * inv
            p += r * ratio
            p = min(max(p, lo), hi)
            let g = Self.gate(abs(r))
            if g <= 0 { left[i] = 0; right[i] = 0; continue }
            let ip = Int(p.rounded(.down))
            let f = Float(p - Double(ip))
            left[i] = Self.hermite(sl, ip, f, validLo, validHi) * Float(g)
            right[i] = Self.hermite(sr, ip, f, validLo, validHi) * Float(g)
        }
        pos = p
        // A clamp at either end of the window parks the record (no speed into the wall).
        rate = (p <= lo && r1 < 0) || (p >= hi && r1 > 0) ? 0 : r1
        peakAbsRate = max(peakAbsRate, abs(r0), abs(r1))
        return headSeconds
    }

    /// smoothstep(|rate| / silenceBelow): a held record is exactly silent (no DC, no click).
    @inline(__always) static func gate(_ absRate: Double) -> Double {
        let x = min(1, absRate / silenceBelow)
        return x * x * (3 - 2 * x)
    }

    @inline(__always) private static func hermite(_ b: UnsafePointer<Float>, _ i: Int, _ f: Float, _ lo: Int, _ hi: Int) -> Float {
        @inline(__always) func at(_ k: Int) -> Float { b[min(max(k, lo), hi - 1)] }
        let x0 = at(i - 1), x1 = at(i), x2 = at(i + 1), x3 = at(i + 2)
        let c1 = 0.5 * (x2 - x0)
        let c2 = x0 - 2.5 * x1 + 2 * x2 - 0.5 * x3
        let c3 = 0.5 * (x3 - x0) + 1.5 * (x1 - x2)
        return ((c3 * f + c2) * f + c1) * f + x1
    }
}
