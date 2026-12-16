import Foundation

/// Press-and-hold seeking for the Now Playing ⏮ / ⏭ buttons (hold = fast-forward / rewind).
///
/// Pure state machine: it never touches a player. The view feeds it presses, releases and
/// periodic ticks, and it answers with the playhead target the view should seek to through
/// the EXISTING seek path (`PlayerEngine.seek(to:)` / `PlaybackCoordinator.seekAppleMusic(to:)`).
/// The clock is injected, so the whole machine is testable without sleeps.
///
/// Spec: a press held for `holdThreshold` starts seeking. Seeking steps the playhead every
/// `stepInterval` by ±2 s for the first 2 s of seeking, then ±5 s, clamped to `[0, duration - 1]`
/// (a rewind past 0 holds at 0 and never skips). Releasing before the threshold is a normal
/// skip; releasing after seeking started stops seeking and does NOT skip.
@MainActor
@Observable
final class HoldToSeekController {
    /// HOLD_THRESHOLD: seconds a press must be held before it becomes a seek.
    static let holdThreshold: TimeInterval = 3.0
    /// How often the playhead steps while seeking.
    static let stepInterval: TimeInterval = 0.25
    /// Step size for the first `fastPhaseDuration` seconds of seeking.
    static let fastStepSeconds: Double = 2
    /// Step size after the fast phase.
    static let coarseStepSeconds: Double = 5
    /// How long the fast phase lasts, measured from the start of seeking.
    static let fastPhaseDuration: TimeInterval = 2.0
    /// VoiceOver "Fast forward 15 seconds" / "Rewind 15 seconds" jump.
    static let accessibilitySeekSeconds: Double = 15

    enum Direction: Equatable {
        case forward, backward
        var sign: Double { self == .forward ? 1 : -1 }
    }

    enum Phase: Equatable {
        case idle, pressed, seeking
    }

    /// What one tick asks the view to do.
    struct TickResult: Equatable {
        /// Seeking began on this tick (the view fires the start haptic).
        var started = false
        /// The playhead target to seek to, when at least one step happened on this tick.
        var seekTo: Double?
    }

    let direction: Direction
    private(set) var phase: Phase = .idle
    /// The playhead target while seeking (drives the on-screen "⏩ 1:23" indicator).
    private(set) var target: Double = 0

    @ObservationIgnored private let now: () -> TimeInterval
    @ObservationIgnored private var pressedAt: TimeInterval = 0
    @ObservationIgnored private var seekStartedAt: TimeInterval = 0
    @ObservationIgnored private var stepsDone = 0
    @ObservationIgnored private var duration: Double?
    /// Set when a press turned into a hold: the Button's own tap action (which fires on the
    /// same release) must then NOT skip. Cleared by the next press or by consuming it.
    @ObservationIgnored private var swallowTap = false

    init(direction: Direction, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.direction = direction
        self.now = now
    }

    // MARK: - Input

    /// The control went down.
    func press() {
        phase = .pressed
        pressedAt = now()
        swallowTap = false
    }

    /// Called on each tick while a press or a seek is in progress. Starts seeking once the
    /// press has lasted `holdThreshold`, then steps the playhead on the `stepInterval` grid.
    func tick(position: Double, duration: Double?) -> TickResult {
        self.duration = duration
        var result = TickResult()
        switch phase {
        case .idle:
            return result
        case .pressed:
            let t = now()
            guard t - pressedAt >= Self.holdThreshold else { return result }
            phase = .seeking
            seekStartedAt = pressedAt + Self.holdThreshold
            stepsDone = 0
            target = Self.clamp(position, duration: duration)
            swallowTap = true
            result.started = true
        case .seeking:
            break
        }
        // Step every stepInterval after the start, catching up if ticks arrived late.
        var stepped = false
        while phase == .seeking, now() >= seekStartedAt + Double(stepsDone + 1) * Self.stepInterval {
            stepsDone += 1
            let elapsedAtStep = Double(stepsDone) * Self.stepInterval
            let size = elapsedAtStep < Self.fastPhaseDuration ? Self.fastStepSeconds : Self.coarseStepSeconds
            target = Self.clamp(target + direction.sign * size, duration: duration)
            stepped = true
        }
        if stepped { result.seekTo = target }
        return result
    }

    /// The control came up. Returns nothing to do for a plain skip: the Button action decides
    /// that via `tapShouldSkip()`. Ends seeking if it was running.
    func release() {
        if phase == .seeking || (phase == .pressed && now() - pressedAt >= Self.holdThreshold) {
            swallowTap = true
        }
        phase = .idle
    }

    /// Asked by the control's tap action (fires on the same release). `true` means a normal skip.
    /// A press that became a hold (seeking now, or released after the threshold) never skips.
    func tapShouldSkip() -> Bool {
        if swallowTap { swallowTap = false; return false }
        if phase == .seeking { return false }
        if phase == .pressed && now() - pressedAt >= Self.holdThreshold { return false }
        return true
    }

    // MARK: - Helpers

    /// Clamp a playhead to `[0, duration - 1]`. An unknown duration leaves the top open.
    static func clamp(_ seconds: Double, duration: Double?) -> Double {
        let lower = max(0, seconds)
        guard let duration, duration > 0 else { return lower }
        return min(lower, max(0, duration - 1))
    }

    /// The VoiceOver 15 s jump from `position`, in the given direction, clamped.
    static func accessibilityTarget(from position: Double, direction: Direction, duration: Double?) -> Double {
        clamp(position + direction.sign * accessibilitySeekSeconds, duration: duration)
    }

    /// "1:23" / "1:02:05" for the seek indicator.
    static func format(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
