package com.levi.pocketdj.audio.core

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * SCRATCH FX render kernel (the Android twin of iOS `ScratchKernel`): chases a target song position over a
 * caller-owned interleaved-stereo PCM window with a slew-limited speed, 4-point Hermite interpolation and a
 * held-record gate. No allocation, no locks - it runs on the render thread. docs/design/scratch-fx.md.
 */
class ScratchKernel {
    private var buf: FloatArray = EMPTY
    var srcRate = 44_100.0; private set
    var bufferStart = 0.0; private set
    var validLo = 0; private set
    var validHi = 0; private set
    /** Fractional read position (window frames). */
    var pos = 0.0; private set
    /** Current speed (x real time, signed; negative = reverse). */
    var rate = 0.0; private set
    var peakAbsRate = 0.0; private set
    private var releaseFrom = Double.NaN

    /** Bind the window (interleaved stereo, [frames] valid frames from 0) and put the head at [headSeconds], at rest. */
    fun place(samples: FloatArray, frames: Int, srcRate: Double, bufferStart: Double, headSeconds: Double) {
        buf = samples
        this.srcRate = srcRate
        this.bufferStart = bufferStart
        validLo = 0
        validHi = min(frames, samples.size / 2)
        pos = ((headSeconds - bufferStart) * srcRate).coerceIn(0.0, max(0, validHi - 1).toDouble())
        rate = 0.0
        peakAbsRate = 0.0
        releaseFrom = Double.NaN
    }

    val headSeconds: Double get() = bufferStart + pos / srcRate

    /** Song-second span the head can occupy. */
    val validSeconds: ClosedFloatingPointRange<Double>
        get() = (bufferStart + validLo / srcRate)..(bufferStart + max(validLo, validHi - 1) / srcRate)

    /**
     * Fill [frames] interleaved stereo frames of [out] at [outRate] Hz; returns the head (song seconds). [target] is
     * ignored when [release]: the speed slews to [releaseRate] (1x unless the deck is tempo-synced) over 120 ms and plays on from the head.
     */
    fun render(out: FloatArray, frames: Int, outRate: Double, target: Double, release: Boolean, releaseRate: Double = 1.0): Double {
        if (frames <= 0 || outRate <= 0 || validHi <= validLo) {
            java.util.Arrays.fill(out, 0, max(0, frames) * 2, 0f)
            return headSeconds
        }
        val dt = frames / outRate
        val r0 = rate
        var r1: Double
        if (!release) {
            releaseFrom = Double.NaN
            val err = target - headSeconds
            val want = if (abs(err) < DEADBAND) 0.0 else (err / TAU).coerceIn(-MAX_RATE, MAX_RATE)
            val maxStep = SLEW_PER_SECOND * dt
            r1 = r0 + (want - r0).coerceIn(-maxStep, maxStep)
        } else {
            // Spin back to the deck's own speed (1x unless it is tempo-synced), the speed its normal voices run at.
            if (releaseFrom.isNaN()) releaseFrom = r0
            val step = abs(releaseRate - releaseFrom) / RELEASE_SECONDS * dt
            r1 = r0 + (releaseRate - r0).coerceIn(-step, step)
        }
        r1 = r1.coerceIn(-MAX_RATE, MAX_RATE)
        val ratio = srcRate / outRate
        val lo = validLo.toDouble(); val hi = (validHi - 1).toDouble()
        var p = pos
        val inv = 1.0 / frames
        for (i in 0 until frames) {
            val r = r0 + (r1 - r0) * (i + 1) * inv
            p += r * ratio
            if (p < lo) p = lo else if (p > hi) p = hi
            val g = gate(abs(r))
            if (g <= 0.0) { out[2 * i] = 0f; out[2 * i + 1] = 0f; continue }
            val ip = floor(p).toInt()
            val f = (p - ip).toFloat()
            out[2 * i] = hermite(ip, f, 0) * g.toFloat()
            out[2 * i + 1] = hermite(ip, f, 1) * g.toFloat()
        }
        pos = p
        rate = if ((p <= lo && r1 < 0) || (p >= hi && r1 > 0)) 0.0 else r1
        peakAbsRate = max(peakAbsRate, max(abs(r0), abs(r1)))
        return headSeconds
    }

    private fun at(k: Int, ch: Int): Float = buf[2 * min(max(k, validLo), validHi - 1) + ch]

    private fun hermite(i: Int, f: Float, ch: Int): Float {
        val x0 = at(i - 1, ch); val x1 = at(i, ch); val x2 = at(i + 1, ch); val x3 = at(i + 2, ch)
        val c1 = 0.5f * (x2 - x0)
        val c2 = x0 - 2.5f * x1 + 2f * x2 - 0.5f * x3
        val c3 = 0.5f * (x3 - x0) + 1.5f * (x1 - x2)
        return ((c3 * f + c2) * f + c1) * f + x1
    }

    companion object {
        const val MAX_RATE = 4.0
        const val TAU = 0.040
        const val SLEW_PER_SECOND = 60.0
        const val RELEASE_SECONDS = 0.120
        const val DEADBAND = 0.001
        const val SILENCE_BELOW = 0.05
        private val EMPTY = FloatArray(0)

        /** smoothstep(|rate| / [SILENCE_BELOW]): a held record is exactly silent (no DC, no click). */
        fun gate(absRate: Double): Double {
            val x = min(1.0, absRate / SILENCE_BELOW)
            return x * x * (3 - 2 * x)
        }
    }
}

/**
 * One scratch voice per deck chain: the preallocated PCM window + the kernel, summed into the deck AFTER the
 * time-stretcher ([DeckChain][com.levi.pocketdj.mix.graph.DeckChain] calls [mixInto]). Inactive = zero cost.
 *
 * Thread model: the control side owns everything while [active] is false. [quiesce] clears it, bumps [gen] and waits for
 * a render block that saw the new generation; only then may [load] rewrite the buffer. [arm] publishes (volatile write).
 */
class ScratchVoice(val sampleRate: Int = 44_100, maxBlock: Int = 2048) {
    /** The decoded span (song-relative) that backs a scratch. */
    data class Fill(val srcRate: Double, val bufferStart: Double, val frames: Int)

    private var buf: FloatArray? = null
    private val kernel = ScratchKernel()
    private val blk = FloatArray(maxBlock * 2)
    @Volatile private var active = false
    @Volatile private var gen = 0
    @Volatile private var seenGen = 0
    /** Control -> render: the song second the head chases. */
    @Volatile var target = 0.0
    /** Control -> render: true = release (spin back to 1x, ignore the target). */
    @Volatile var release = false
    /** Control -> render: the speed a release spins up to (the deck's effective tempo; 1 unless synced). */
    @Volatile var releaseRate = 1.0
    /** Control -> render: output gain (the 30 ms release cross ramps this 1 -> 0). Per-block linear ramp. */
    @Volatile var gain = 1.0
    private var lastGain = 1.0
    /** Render -> control. */
    @Volatile var head = 0.0; private set
    @Volatile var currentRate = 0.0; private set
    @Volatile var peakAbsRate = 0.0; private set

    val isActive: Boolean get() = active

    /** Stop rendering and wait (<= [timeoutMs]) until the render thread has provably let go of the buffer. */
    fun quiesce(rendering: Boolean, timeoutMs: Long = 300) {
        active = false
        val g = ++gen
        if (!rendering) return
        val deadline = System.nanoTime() + timeoutMs * 1_000_000
        while (seenGen < g && System.nanoTime() < deadline) Thread.sleep(2)
    }

    /**
     * Copy [pcm] (canonical 44.1 kHz interleaved stereo [frames] long) into the preallocated window, which starts at song second
     * [bufferStart]. The voice must be quiesced. Returns null when there is nothing usable.
     */
    fun load(pcm: FloatArray, frames: Int, srcRate: Double, bufferStart: Double): Fill? {
        val n = min(frames, min(pcm.size / 2, CAPACITY_FRAMES))
        if (n < 64) return null
        val b = buf ?: FloatArray(CAPACITY_FRAMES * 2).also { buf = it }
        System.arraycopy(pcm, 0, b, 0, n * 2)
        return Fill(srcRate, bufferStart, n)
    }

    /**
     * Decode `[center - 12 s, center + 12 s]` of the song (clamped to `[0, songLength]`) from [path] into the window. Blocking
     * (call off the main thread, after [quiesce]). [fileStartSeconds] is the song's start inside a shared album file.
     */
    fun fill(path: String, fileStartSeconds: Double, centerSeconds: Double, songLength: Double, frontierSeconds: Double? = null): Fill? {
        val start = max(0.0, centerSeconds - HALF_WINDOW_SECONDS)
        val end = min(min(songLength, frontierSeconds ?: songLength), centerSeconds + HALF_WINDOW_SECONDS)
        if (end - start < 0.05) return null
        val pcm = try {
            AudioDecoder.decode(path, rate = sampleRate, maxSeconds = end - start, startSeconds = fileStartSeconds + start)
        } catch (_: Throwable) { null } ?: return null
        return load(pcm.samples, pcm.frames, pcm.sampleRate.toDouble(), start)
    }

    /** Hand the window to the render thread with the head at [headSeconds], at rest. Returns the song-second span the head may use. */
    fun arm(fill: Fill, headSeconds: Double, songLength: Double): ClosedFloatingPointRange<Double>? {
        val b = buf ?: return null
        kernel.place(b, fill.frames, fill.srcRate, fill.bufferStart, headSeconds)
        head = kernel.headSeconds
        target = head
        release = false
        releaseRate = 1.0
        gain = 1.0; lastGain = 1.0
        currentRate = 0.0; peakAbsRate = 0.0
        active = true
        val v = kernel.validSeconds
        return max(0.0, v.start)..min(songLength, v.endInclusive)
    }

    /** Hard stop. The control side `quiesce`s before any refill. */
    fun disarm() { active = false; gen++ }

    /** Render thread: add the scratch into [dst] (interleaved stereo, [frames] long). */
    fun mixInto(dst: FloatArray, frames: Int) {
        seenGen = gen
        if (!active) return
        head = kernel.render(blk, frames, sampleRate.toDouble(), target, release, releaseRate)
        currentRate = kernel.rate
        peakAbsRate = kernel.peakAbsRate
        val g0 = lastGain.toFloat(); val g1 = gain.toFloat()
        if (g0 == 1f && g1 == 1f) {
            for (i in 0 until frames * 2) dst[i] += blk[i]
        } else {
            val step = (g1 - g0) / frames
            var g = g0
            var i = 0
            while (i < frames * 2) { g += step; dst[i] += blk[i] * g; dst[i + 1] += blk[i + 1] * g; i += 2 }
        }
        lastGain = gain
    }

    companion object {
        const val HALF_WINDOW_SECONDS = 12.0
        /** 24 s at 48 kHz (the Apple capacity; the decode is canonical 44.1 kHz so it is never fuller than this). */
        const val CAPACITY_FRAMES = 1_152_000
    }
}
