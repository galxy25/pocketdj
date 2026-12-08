package com.levi.pocketdj.audio.core

import kotlin.math.abs
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** SCRATCH FX: the render-thread kernel + voice over synthetic PCM (twin of iOS ScratchKernelTests / ScratchEngineTests). No device. */
class ScratchVoiceTest {
    private val outRate = 44_100.0
    private val block = 441   // 10 ms

    /** A [seconds]-long window whose sample value is 1 + frame/frames: a rising ramp, so the OUTPUT reveals the direction. */
    private fun ramp(seconds: Double, rate: Double): Pair<FloatArray, Int> {
        val n = (seconds * rate).toInt()
        val s = FloatArray(n * 2)
        for (i in 0 until n) { val v = 1f + i.toFloat() / n; s[2 * i] = v; s[2 * i + 1] = v }
        return s to n
    }

    private fun kernel(seconds: Double, rate: Double, head: Double, bufferStart: Double = 0.0): ScratchKernel {
        val (s, n) = ramp(seconds, rate)
        return ScratchKernel().also { it.place(s, n, rate, bufferStart, head) }
    }

    /** Render [blocks] blocks; returns the LEFT channel. */
    private fun run(k: ScratchKernel, blocks: Int, release: Boolean = false, releaseRate: Double = 1.0, target: (Int) -> Double): FloatArray {
        val out = FloatArray(blocks * block)
        val buf = FloatArray(block * 2)
        for (b in 0 until blocks) {
            k.render(buf, block, outRate, target(b), release, releaseRate)
            for (i in 0 until block) out[b * block + i] = buf[2 * i]
        }
        return out
    }

    @Test fun forwardTargetPlaysForwardAtSpeed() {
        val k = kernel(40.0, 44_100.0, 10.0)
        val out = run(k, 60) { 30.0 }
        val steady = out.copyOfRange(30 * block, out.size)
        for (i in 1 until steady.size) assertTrue("forward reads the ramp upward", steady[i] > steady[i - 1])
        assertTrue(k.headSeconds > 10.5)
    }

    @Test fun backwardTargetPlaysInReverse() {
        val k = kernel(40.0, 44_100.0, 30.0)
        val out = run(k, 60) { 5.0 }
        val steady = out.copyOfRange(30 * block, out.size)
        for (i in 1 until steady.size) assertTrue("left / counter-clockwise reads the ramp backward", steady[i] < steady[i - 1])
        assertTrue(k.headSeconds < 29.5)
    }

    @Test fun rateNeverExceedsFourTimes() {
        val k = kernel(40.0, 44_100.0, 20.0)
        run(k, 50) { 39.0 }
        run(k, 100) { 1.0 }
        assertTrue(k.peakAbsRate <= ScratchKernel.MAX_RATE + 1e-9)
        assertTrue("...and it does reach the clamp", k.peakAbsRate > 3.9)
    }

    @Test fun restingRecordIsSilent() {
        val k = kernel(10.0, 44_100.0, 5.0)
        val out = run(k, 20) { 5.0 }
        assertEquals(0f, out.maxOf { abs(it) }, 0f)
        assertEquals(5.0, k.headSeconds, 1e-9)
    }

    @Test fun heldFingerDecaysToSilenceWithin200ms() {
        val k = kernel(30.0, 44_100.0, 10.0)
        var t = 10.0
        run(k, 30) { t += 0.01; t }
        val frozen = t
        assertTrue("moving under the finger", k.rate > 0.5)
        val tail = run(k, 20) { frozen }
        assertEquals(0f, tail.takeLast(block).maxOf { abs(it) }, 0.05f)
        assertTrue(abs(k.rate) < ScratchKernel.SILENCE_BELOW)
        assertEquals(frozen, k.headSeconds, 0.003)
    }

    @Test fun releaseReachesUnityRateWithin120ms() {
        val k = kernel(40.0, 44_100.0, 10.0)
        run(k, 40) { 30.0 }
        assertEquals(4.0, k.rate, 0.01)
        run(k, 12, release = true) { 0.0 }
        assertEquals(1.0, k.rate, 0.01)
        val k2 = kernel(40.0, 44_100.0, 30.0)
        run(k2, 40) { 5.0 }
        assertTrue(k2.rate < -3.9)
        run(k2, 12, release = true) { 0.0 }
        assertEquals(1.0, k2.rate, 0.01)
    }

    /** A deck synced to 0.94x hands over to normal voices running at THAT speed: the tail must not spin to 1x. */
    @Test fun releaseSpinsToTheDecksOwnRate() {
        for (rate in listOf(0.94, 1.08)) {
            val k = kernel(40.0, 44_100.0, 10.0)
            run(k, 40) { 30.0 }
            run(k, 12, release = true, releaseRate = rate) { 0.0 }
            assertEquals(rate, k.rate, 0.01)
            val before = k.headSeconds
            run(k, 100, release = true, releaseRate = rate) { 0.0 }       // 1 s
            assertEquals(rate, k.headSeconds - before, 0.01)
        }
    }

    @Test fun releaseIgnoresTheTargetAndPlaysOn() {
        val k = kernel(40.0, 44_100.0, 10.0)
        run(k, 30, release = true) { 10.0 }
        assertTrue(k.headSeconds > 10.2)
        assertEquals(1.0, k.rate, 0.01)
    }

    @Test fun headNeverLeavesTheBuffer() {
        val k = kernel(4.0, 44_100.0, 2.0)
        run(k, 80) { 1000.0 }
        assertTrue(k.headSeconds <= k.validSeconds.endInclusive + 1e-9)
        run(k, 160) { -1000.0 }
        assertTrue(k.headSeconds >= k.validSeconds.start - 1e-9)
        run(k, 600, release = true) { 0.0 }
        assertTrue(k.headSeconds <= k.validSeconds.endInclusive + 1e-9)
    }

    @Test fun sourceRateStepIs48kTo44k1() {
        val k = kernel(20.0, 48_000.0, 2.0)
        run(k, 30, release = true) { 0.0 }
        val before = k.pos
        run(k, 1, release = true) { 0.0 }
        assertEquals(48_000.0 / 44_100.0, (k.pos - before) / block, 1e-6)
    }

    @Test fun hermiteReproducesALinearRamp() {
        val k = kernel(5.0, 48_000.0, 1.0)
        val out = run(k, 40, release = true) { 0.0 }
        val steady = out.copyOfRange(20 * block, out.size)
        val step = (48_000.0 / 44_100.0).toFloat() / (5.0 * 48_000).toFloat()
        var maxErr = 0f
        for (i in 1 until steady.size) maxErr = maxOf(maxErr, abs((steady[i] - steady[i - 1]) - step))
        assertTrue("err $maxErr", maxErr < 1e-5f)
    }

    @Test fun bufferStartMapsSongSecondsToFrames() {
        val k = kernel(10.0, 44_100.0, 105.0, bufferStart = 100.0)
        assertEquals(5 * 44_100.0, k.pos, 1.0)
        assertEquals(105.0, k.headSeconds, 1e-6)
        assertEquals(100.0, k.validSeconds.start, 1e-6)
    }

    @Test fun gateIsSmoothstep() {
        assertEquals(0.0, ScratchKernel.gate(0.0), 0.0)
        assertEquals(1.0, ScratchKernel.gate(ScratchKernel.SILENCE_BELOW), 1e-12)
        assertEquals(0.5, ScratchKernel.gate(ScratchKernel.SILENCE_BELOW / 2), 1e-12)
        assertEquals(1.0, ScratchKernel.gate(3.0), 0.0)
    }

    // ---- voice: load / arm / mix / quiesce

    private fun voiceWith(seconds: Double, head: Double, center: Double = head): ScratchVoice {
        val v = ScratchVoice(44_100, 2048)
        val (s, n) = ramp(seconds, 44_100.0)
        val fill = v.load(s, n, 44_100.0, bufferStart = center - seconds / 2)!!
        v.arm(fill, head, songLength = 1000.0)
        return v
    }

    @Test fun inactiveVoiceAddsNothing() {
        val v = ScratchVoice(44_100, 2048)
        val dst = FloatArray(1024) { 0.25f }
        v.mixInto(dst, 512)
        assertTrue(dst.all { it == 0.25f })
        assertFalse(v.isActive)
    }

    @Test fun armedVoiceSumsIntoTheDestinationAndTracksTheHead() {
        val v = voiceWith(24.0, head = 100.0)
        v.release = true                       // play on at 1x
        val dst = FloatArray(2048 * 2)
        repeat(40) { v.mixInto(dst.also { java.util.Arrays.fill(it, 0f) }, 2048) }
        assertTrue(v.head > 100.5)
        assertTrue(dst.any { it != 0f })
    }

    @Test fun armReturnsTheWindowSpanClampedToTheSong() {
        val v = ScratchVoice(44_100, 2048)
        val (s, n) = ramp(24.0, 44_100.0)
        val fill = v.load(s, n, 44_100.0, bufferStart = -0.0)!!
        val span = v.arm(fill, 5.0, songLength = 20.0)!!
        assertEquals(0.0, span.start, 1e-6)
        assertEquals(20.0, span.endInclusive, 1e-6)
    }

    @Test fun disarmSilencesAtOnceAndQuiesceReturnsWhenNotRendering() {
        val v = voiceWith(24.0, 10.0)
        v.disarm()
        val dst = FloatArray(1024)
        v.mixInto(dst, 512)
        assertTrue(dst.all { it == 0f })
        val t0 = System.nanoTime()
        v.quiesce(rendering = false)
        assertTrue((System.nanoTime() - t0) / 1e6 < 50)
    }

    @Test fun quiesceWaitsForTheRenderThreadToLetGo() {
        val v = voiceWith(24.0, 10.0)
        val ranAt = java.util.concurrent.atomic.AtomicLong(0)
        val t = Thread { Thread.sleep(30); ranAt.set(System.nanoTime()); v.mixInto(FloatArray(1024), 512) }
        val t0 = System.nanoTime()
        t.start()
        v.quiesce(rendering = true, timeoutMs = 1000)
        val returnedAt = System.nanoTime()
        assertFalse(v.isActive)
        t.join()
        assertTrue("quiesce returned before the render thread acknowledged", ranAt.get() != 0L && returnedAt >= ranAt.get())
        assertTrue("quiesce did not block", (returnedAt - t0) / 1e6 >= 25)
    }

    @Test fun quiesceGivesUpAfterTheTimeoutWhenNoRenderEverComes() {
        val v = voiceWith(24.0, 10.0)
        val t0 = System.nanoTime()
        v.quiesce(rendering = true, timeoutMs = 60)
        val ms = (System.nanoTime() - t0) / 1e6
        assertTrue("waited the timeout ($ms ms)", ms >= 55 && ms < 500)
        assertFalse(v.isActive)
    }

    @Test fun inactiveMixIntoLeavesTheDestinationUntouched() {
        val v = ScratchVoice(44_100, 2048)
        val dst = FloatArray(1024) { 0.1f * (it % 5) }
        val before = dst.copyOf()
        v.mixInto(dst, 512)
        assertArrayEquals(before, dst, 0f)
    }

    @Test fun gainRampIsContinuous() {
        val v = voiceWith(24.0, 100.0)
        v.release = true
        val dst = FloatArray(2048 * 2)
        v.mixInto(dst, 2048)
        v.gain = 0.0
        java.util.Arrays.fill(dst, 0f)
        v.mixInto(dst, 2048)
        // the last frame of a 1 -> 0 ramp is (near) silent and no sample jumps
        assertEquals(0f, abs(dst[2 * 2047]), 1e-6f)
        for (i in 1 until 2048) assertTrue(abs(dst[2 * i] - dst[2 * (i - 1)]) < 0.01f)
    }
}
