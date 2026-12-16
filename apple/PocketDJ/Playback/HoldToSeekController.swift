import Foundation

/// Press-and-hold seeking for the Now Playing ⏮ / ⏭ buttons (hold = fast-forward / rewind).
///
/// Pure state machine: it never touches a player. The view feeds it press / release / tick /
/// activation events and it answers with the playhead target to seek to through the EXISTING
/// seek path (`PlayerEngine.seek(to:)` / `PlaybackCoordinator.seekAppleMusic(to:)`). The clock is
/// injected, so the whole machine is testable without sleeps.
///
/// Spec: a press held for `holdThreshold` starts seeking. Seeking steps the playhead every
/// `stepInterval` by ±2 s for the first 2 s of seeking, then ±5 s, clamped to `[0, duration - 1]`
/// (with an unknown duration, to `position-at-start + 30 s`). A rewind past 0 holds at 0 and never
/// skips. Releasing before the threshold is a normal skip; releasing after seeking started stops
/// seeking and does NOT skip.
///
/// No "swallow the next tap" flag. The tap/activation decision is made from `phase` at the moment
/// the control is activated (`consumeActivation()`), and a hold's outcome expires after
/// `activationWindow`, so a stale hold cannot eat a later VoiceOver, keyboard or Switch Control
/// activation.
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
    /// With an unknown duration, seeking may not pass the position at seek start by this much.
    static let unknownDurationCeilingSeconds: Double = 30
    /// VoiceOver "Fast forward 15 seconds" / "Rewind 15 seconds" jump.
    static let accessibilitySeekSeconds: Double = 15
    /// After a hold ends, its activation (the Button action fired by the same lift) is recognised
    /// for this long. Longer than this, a fresh activation is an ordinary skip.
    static let activationWindow: TimeInterval = 0.5
    /// How long the seek indicator lingers after a hold ends (drawn by the view).
    static let lingerSeconds: TimeInterval = 1.5

    enum Direction: Equatable {
        case forward, backward
        var sign: Double { self == .forward ? 1 : -1 }
    }

    enum Phase: Equatable {
        /// Nothing in progress.
        case idle
        /// Pointer is down, not yet a hold.
        case pressed
        /// Held past the threshold: the playhead is being stepped.
        case seeking
        /// The press ended as a hold (seeking or past the threshold). `at` is when it ended.
        case released(hold: Bool, at: TimeInterval)
    }

    /// What one tick asks the view to do.
    struct TickResult: Equatable {
        /// Seeking began on this tick (the view fires the start haptic).
        var started = false
        /// The playhead target to seek to. Set only when a step changed the target.
        var seekTo: Double?
    }

    let direction: Direction
    private(set) var phase: Phase = .idle
    /// The playhead target while seeking (drives the on-screen indicator).
    private(set) var target: Double = 0
    /// When the most recent hold ended. The view uses it to linger the indicator.
    private(set) var lastSeekEnd: TimeInterval?

    @ObservationIgnored private let now: () -> TimeInterval
    @ObservationIgnored private var pressedAt: TimeInterval = 0
    @ObservationIgnored private var seekStartedAt: TimeInterval = 0
    @ObservationIgnored private var stepsDone = 0
    @ObservationIgnored private var startPosition: Double = 0
    @ObservationIgnored private var duration: Double?
    @ObservationIgnored private var lastSent: Double?

    init(direction: Direction, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.direction = direction
        self.now = now
    }

    /// The tick loop. Owned by the controller (not a view `.task`), so a re-render of the button,
    /// the indicator or the ButtonStyle can never cancel it mid-hold. It ends itself when the
    /// press ends (`isEngaged` false) or is cancelled.
    @ObservationIgnored private var loop: Task<Void, Never>?

    /// Start (or restart) the tick loop for the current press. `onStarted` fires once when seeking
    /// begins (the haptic); `seek` is the existing playhead seek path.
    func startLoop(access: NPSeekAccess, onStarted: @escaping @MainActor () -> Void) {
        loop?.cancel()
        let interval = Duration.milliseconds(Int(Self.stepInterval * 1000))
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled, self.isEngaged else { return }
                let result = self.tick(position: access.position(), duration: access.duration())
                if result.started { onStarted() }
                if let target = result.seekTo { access.seek(target) }
            }
        }
    }

    /// True while a press is down or seeking: the view runs its tick loop.
    var isEngaged: Bool { phase == .pressed || phase == .seeking }

    // MARK: - Input

    /// The pointer or finger went down.
    func press() {
        phase = .pressed
        pressedAt = now()
        lastSent = nil
    }

    /// The long press was recognised by a gesture (DJ-mode tap view). Counts as having been held
    /// the full threshold, so seeking starts on the next tick.
    func holdRecognized() {
        guard phase == .idle else { return }
        phase = .pressed
        pressedAt = now() - Self.holdThreshold
        lastSent = nil
    }

    /// The pointer lifted (or the press was cancelled). A press that reached the threshold ends as
    /// a hold; a shorter press goes back to idle, so the Button action that follows it skips.
    func release() {
        let t = now()
        switch phase {
        case .seeking:
            phase = .released(hold: true, at: t)
            lastSeekEnd = t
        case .pressed:
            if t - pressedAt >= Self.holdThreshold {
                phase = .released(hold: true, at: t)
                lastSeekEnd = t
            } else {
                phase = .idle
            }
        case .released(hold: true, at: _):
            // The lift that follows a cancel: refresh the window so its activation is recognised.
            phase = .released(hold: true, at: t)
        case .idle, .released(hold: false, at: _):
            break
        }
    }

    /// Called on each tick while engaged. Starts seeking once the press has lasted
    /// `holdThreshold`, then steps the playhead on the `stepInterval` grid.
    func tick(position: Double, duration: Double?) -> TickResult {
        self.duration = duration
        var result = TickResult()
        if phase == .pressed {
            guard now() - pressedAt >= Self.holdThreshold else { return result }
            phase = .seeking
            seekStartedAt = pressedAt + Self.holdThreshold
            stepsDone = 0
            startPosition = position
            target = clamp(position)
            lastSent = nil
            result.started = true
        }
        guard phase == .seeking else { return result }

        // Step every stepInterval after the start, catching up if ticks arrived late.
        var stepped = false
        while now() >= seekStartedAt + Double(stepsDone + 1) * Self.stepInterval {
            stepsDone += 1
            let elapsedAtStep = Double(stepsDone) * Self.stepInterval
            let size = elapsedAtStep < Self.fastPhaseDuration ? Self.fastStepSeconds : Self.coarseStepSeconds
            target = clamp(target + direction.sign * size)
            stepped = true
        }
        // Re-seek only when the target actually moved (a clamped target stays put).
        if stepped, target != lastSent {
            lastSent = target
            result.seekTo = target
        }
        return result
    }

    /// Cancel any press or seek in progress without skipping. Used when the song changes under the
    /// hold and when the view disappears. A press still down is recorded as a hold, so its lift
    /// does not skip either.
    func cancel() {
        let t = now()
        switch phase {
        case .pressed, .seeking:
            phase = .released(hold: true, at: t)
        case .idle, .released:
            phase = .idle
        }
        lastSent = nil
    }

    /// Asked by the control's Button action (VoiceOver, keyboard, Switch Control, or the pointer's
    /// lift). `true` means a plain skip. A press that became a hold never skips, and a hold's
    /// outcome expires after `activationWindow`, so later activations are ordinary skips.
    func consumeActivation() -> Bool {
        let t = now()
        let skip: Bool
        switch phase {
        case .pressed:
            let isHold = t - pressedAt >= Self.holdThreshold
            skip = !isHold
            if isHold { lastSeekEnd = t }
        case .seeking:
            skip = false
            lastSeekEnd = t
        case .released(hold: true, at: let at) where t - at < Self.activationWindow:
            skip = false
        case .idle, .released:
            skip = true
        }
        phase = .idle
        return skip
    }

    // MARK: - Helpers

    /// Clamp a playhead to the bounds in force for the current hold: `[0, duration - 1]` when the
    /// duration is known, otherwise `[0, startPosition + 30]`.
    func clamp(_ seconds: Double) -> Double {
        Self.clamp(seconds, duration: duration,
                   unknownCeiling: startPosition + Self.unknownDurationCeilingSeconds)
    }

    /// Clamp to `[0, duration - 1]`. With no known duration, `unknownCeiling` (when given) is the
    /// upper bound; otherwise the top is open.
    static func clamp(_ seconds: Double, duration: Double?, unknownCeiling: Double? = nil) -> Double {
        let lower = max(0, seconds)
        if let duration, duration > 0 { return min(lower, max(0, duration - 1)) }
        guard let unknownCeiling else { return lower }
        return min(lower, max(0, unknownCeiling))
    }

    /// The VoiceOver 15 s jump from `position`, in the given direction, clamped by the same bounds
    /// (an unknown duration is capped at `position + 30`).
    static func accessibilityTarget(from position: Double, direction: Direction, duration: Double?) -> Double {
        clamp(position + direction.sign * accessibilitySeekSeconds, duration: duration,
              unknownCeiling: position + unknownDurationCeilingSeconds)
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

