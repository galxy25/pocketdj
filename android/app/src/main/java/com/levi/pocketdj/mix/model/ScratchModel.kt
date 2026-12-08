package com.levi.pocketdj.mix.model

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2

/**
 * SCRATCH FX gesture model (the Android twin of iOS `ScratchModel`; docs/design/scratch-fx.md). Pure: no audio,
 * no Android types. Position-coupled vinyl - the finger's displacement is the audio's displacement; the render
 * thread (`ScratchKernel`) chases the target this produces.
 */
class ScratchModel {
    enum class Phase { IDLE, ARMING, SCRATCHING, HELD, RELEASING }

    var phase: Phase = Phase.IDLE; private set
    /** The clamped target song position (seconds) the render thread chases. */
    var target = 0.0; private set
    private var anchor = 0.0
    private var lo = 0.0
    private var hi = 0.0
    private var lastDelta = 0.0
    private var lastSampleAt: Double? = null
    private var lastMovingAt = 0.0

    /** Touch-down with the playhead at [p]; the target may never leave [window]. [now] is seconds on any monotonic clock. */
    fun begin(atSongSeconds: Double, window: ClosedFloatingPointRange<Double>, now: Double = 0.0) {
        lo = window.start; hi = window.endInclusive
        anchor = atSongSeconds.coerceIn(lo, hi)
        target = anchor
        lastDelta = 0.0
        lastSampleAt = null
        lastMovingAt = now
        phase = Phase.ARMING
    }

    /** The decoded window arrived: re-anchor at the playhead NOW (it kept moving meanwhile), keep the finger's displacement. */
    fun rebase(anchorSeconds: Double, window: ClosedFloatingPointRange<Double>) {
        lo = window.start; hi = window.endInclusive
        anchor = anchorSeconds.coerceIn(lo, hi)
        target = (anchor + lastDelta).coerceIn(lo, hi)
    }

    /** The window is in the buffer: the scratch is live. */
    fun armed() { if (phase == Phase.ARMING) phase = Phase.SCRATCHING }

    /** [deltaSeconds] = TOTAL audio displacement since touch-down (right / clockwise > 0). Returns the clamped target. */
    fun drag(deltaSeconds: Double, now: Double = 0.0): Double {
        if (phase != Phase.ARMING && phase != Phase.SCRATCHING && phase != Phase.HELD) return target
        target = (anchor + deltaSeconds).coerceIn(lo, hi)
        val t0 = lastSampleAt
        if (t0 != null && now > t0) {
            if (abs(deltaSeconds - lastDelta) / (now - t0) >= HELD_SPEED) lastMovingAt = now
        } else if (abs(deltaSeconds - lastDelta) > 0) {
            lastMovingAt = now
        }
        lastDelta = deltaSeconds
        lastSampleAt = now
        if (phase == Phase.HELD) phase = Phase.SCRATCHING
        return target
    }

    /** UI phase at [now]: HELD once a live scratch has been (nearly) still for 80 ms. UI-only. */
    fun phaseAt(now: Double): Phase =
        if (phase == Phase.SCRATCHING && now - lastMovingAt >= HELD_AFTER) Phase.HELD else phase

    /** The finger lifted. */
    fun end(): Phase { if (phase != Phase.IDLE) phase = Phase.RELEASING; return phase }

    /** Playback resumed (or the scratch was cancelled). */
    fun finish() { phase = Phase.IDLE }

    companion object {
        /** Below this |audio speed| (x real time) the record counts as stopped under the finger. */
        const val HELD_SPEED = 0.05
        const val HELD_AFTER = 0.08
        /** Waveform mapping: 120 dp of horizontal drag = 1 s of audio. */
        const val WAVEFORM_DP_PER_SECOND = 120.0

        /**
         * Audio seconds for the angle swept about the centre between two points (screen coords, y down, so a positive
         * result is CLOCKWISE on screen). The +-180 degree wrap is unwrapped.
         */
        fun platterDelta(ax: Double, ay: Double, bx: Double, by: Double, cx: Double, cy: Double, secondsPerRev: Double): Double {
            val a0 = atan2(ay - cy, ax - cx)
            val a1 = atan2(by - cy, bx - cx)
            var d = a1 - a0
            while (d > PI) d -= 2 * PI
            while (d <= -PI) d += 2 * PI
            return d / (2 * PI) * secondsPerRev
        }

        /**
         * Where the normal voices must START so they are in step with the scratch when their first sample is HEARD: the scratch
         * keeps running at the deck's [rate] for [lead] more seconds (start lead + the stretcher's delay), so aim `head + lead x rate`,
         * never past [duration].
         */
        fun landingSeconds(head: Double, lead: Double, rate: Double, duration: Double): Double =
            minOf(maxOf(0.0, duration), head + lead * rate)

        /** Audio seconds for a horizontal drag of [dx] (right = forward). */
        fun waveformDelta(dx: Double, unitsPerSecond: Double = WAVEFORM_DP_PER_SECOND): Double =
            if (unitsPerSecond > 0) dx / unitsPerSecond else 0.0
    }
}
