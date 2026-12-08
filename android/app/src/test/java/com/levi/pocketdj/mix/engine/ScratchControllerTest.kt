package com.levi.pocketdj.mix.engine

import com.levi.pocketdj.audio.core.ScratchVoice
import com.levi.pocketdj.mix.model.ScratchModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** SCRATCH FX: the gesture state machine over a fake host (the Mix deck and the Now Playing DSP share it). */
class ScratchControllerTest {
    private class Timer(val at: Long, val block: () -> Unit) : AutoCloseable {
        var cancelled = false
        override fun close() { cancelled = true }
    }

    private class FakeHost : ScratchHost {
        override val scratchVoice = ScratchVoice(44_100, 2048)
        var decline: String? = null
        var playhead = 100.0
        var playing = true
        var fillOk = true
        var voicesReady = true
        val calls = mutableListOf<String>()
        var landedAt: Double? = null
        var landedLead: Double? = null
        var repositionedAt: Double? = null
        var gains = mutableListOf<Float>()
        var active = false
        var headAtLand: Double? = null
        var settledAt: Double? = null
        var lag = 0.05
        var rate = 1.0
        override fun scratchDecline() = decline
        override fun scratchPlayhead() = playhead
        override fun scratchSongLength() = 1000.0
        override fun scratchWasPlaying() = playing
        override fun scratchRendering() = false
        override fun scratchEnsureRendering() { calls += "ensure" }
        override fun scratchFill(centerSec: Double): ScratchVoice.Fill? {
            if (!fillOk) return null
            val n = 24 * 44_100
            val s = FloatArray(n * 2) { 0.5f }
            return scratchVoice.load(s, n, 44_100.0, bufferStart = centerSec - 12)
        }
        override fun scratchPark() { calls += "park" }
        override fun scratchSettle(sec: Double) { settledAt = sec; repositionedAt = sec; calls += "settle" }
        override fun scratchReposition(sec: Double) { repositionedAt = sec; calls += "reposition" }
        override fun scratchLand(sec: Double, leadSeconds: Double) {
            landedAt = sec; landedLead = leadSeconds; headAtLand = scratchVoice.head; playhead = sec; calls += "land"   // the engine's seek moves the playhead
        }
        override fun scratchSetGain(g: Float) { gains += g }
        override fun scratchVoicesReady() = voicesReady
        override fun scratchLagSeconds() = lag
        override fun scratchRate() = rate
        override fun scratchChanged(active: Boolean) { this.active = active; calls += "changed:$active" }
        override fun scratchLog(line: String) { calls += "log:$line" }
    }

    private class Rig {
        val host = FakeHost()
        var now = 0L
        val timers = mutableListOf<Timer>()
        val c = ScratchController(host, { work, commit -> commit(work()) }, { ms, b -> Timer(now + ms, b).also { timers += it } }, { now / 1000.0 })
        /** Advance the fake clock, firing due, non-cancelled timers in order (timers may schedule more). */
        fun advance(ms: Long) {
            val end = now + ms
            while (true) {
                val t = timers.filter { !it.cancelled && it.at <= end }.minByOrNull { it.at } ?: break
                timers.remove(t); renderTo(t.at); now = maxOf(now, t.at); t.block()
            }
            renderTo(end)
            now = end
        }

        private var renderedTo = 0L
        private val sink = FloatArray(4096)
        /** The render thread: the scratch voice is pulled in <= 10 ms blocks, so its head really moves. */
        private fun renderTo(t: Long) {
            while (renderedTo < t) {
                val step = minOf(10L, t - renderedTo)
                host.scratchVoice.mixInto(sink, (step * 44.1).toInt().coerceAtLeast(1))
                renderedTo += step
            }
        }
    }

    @Test fun declineLeavesEverythingUntouched() {
        val r = Rig(); r.host.decline = "streaming"
        assertFalse(r.c.begin())
        assertEquals("streaming", r.c.lastDecline)
        assertFalse(r.c.isScratching)
        assertFalse(r.host.calls.contains("park"))
    }

    @Test fun beginArmsParksTheVoicesAndOwnsThePlayhead() {
        val r = Rig()
        assertTrue(r.c.begin())
        assertTrue(r.c.isScratching); assertTrue(r.c.isLive)
        assertTrue(r.host.calls.contains("park"))
        assertEquals(100.0, r.c.head!!, 1e-6)
        assertTrue(r.host.scratchVoice.isActive)
    }

    @Test fun moveSetsTheVoiceTargetFromTheDisplacement() {
        val r = Rig(); r.c.begin()
        r.c.move(2.0)
        assertEquals(102.0, r.host.scratchVoice.target, 1e-9)
        r.c.move(-3.0)
        assertEquals(97.0, r.host.scratchVoice.target, 1e-9)
        assertEquals(-3.0, r.c.displacement, 1e-9)
    }

    @Test fun decodeFailureAbortsCleanly() {
        val r = Rig(); r.host.fillOk = false
        assertTrue(r.c.begin())
        assertFalse(r.c.isScratching)
        assertEquals("decode-failed", r.c.lastDecline)
        assertFalse(r.host.calls.contains("park"))
        assertFalse(r.host.active)
    }

    @Test fun liftBeforeTheWindowIsReadyChangesNothing() {
        val r = Rig()
        var pending: (() -> Unit)? = null
        val c = ScratchController(r.host, { work, commit -> pending = { commit(work()) } }, { _, b -> Timer(0, b) }, { 0.0 })
        c.begin(); c.end()
        assertFalse(c.isScratching)
        pending!!.invoke()                              // the late decode lands on a dead gesture
        assertFalse(c.isLive)
        assertFalse(r.host.calls.contains("park"))
    }

    @Test fun releaseLandsTheVoicesAheadOfTheHeadThenCrossesAndRetires() {
        val r = Rig(); r.c.begin(); r.c.move(1.0)
        r.advance(1000)
        r.c.end()
        assertTrue(r.host.scratchVoice.release)
        r.advance(119)
        assertNull(r.host.landedAt)                     // still spinning up
        r.advance(2)
        assertNotNull(r.host.landedAt)
        assertEquals(ScratchController.LAND_LEAD, r.host.landedLead!!, 0.0)
        // the voices land where the scratch will be when their first sample is HEARD: head + lead + stretcher lag, and the head
        // is the scratch head (here well past the touch-down point), not the touch-down origin
        assertTrue(r.host.headAtLand!! > 100.5)
        assertEquals(r.host.headAtLand!! + ScratchController.LAND_LEAD + r.host.lag, r.host.landedAt!!, 1e-9)
        assertTrue(r.host.gains.first() == 0f)          // voices land silent...
        r.advance(200)
        assertEquals(1f, r.host.gains.last(), 0f)       // ...cross in...
        assertFalse(r.c.isScratching)                   // ...and the scratch retires
        assertFalse(r.host.scratchVoice.isActive)
        assertFalse(r.host.active)
    }

    @Test fun pausedDeckParksAtTheHeadWithoutLanding() {
        val r = Rig(); r.host.playing = false
        r.c.begin(); r.c.move(-2.0)                     // REVERSE: the head ends clearly away from the touch-down origin
        r.advance(2000)
        val h = r.host.scratchVoice.head
        assertTrue(h < 99.0)
        r.c.end()
        r.advance(200)
        assertNull(r.host.landedAt)
        assertEquals(h, r.host.settledAt!!, 0.02)       // parks at the scratch head via the seek-side-effect path
        assertEquals(r.host.settledAt!!, r.host.repositionedAt!!, 0.0)
        assertFalse(r.c.isScratching)
    }

    @Test fun cancelIsHardAndRepositionsAtTheHead() {
        val r = Rig(); r.c.begin(); r.c.move(-2.0)
        r.advance(2000)
        val h = r.host.scratchVoice.head
        assertTrue(h < 99.0)                            // head != the touch-down origin, so a wrong anchor would show
        r.c.cancel()
        assertFalse(r.c.isScratching); assertFalse(r.host.scratchVoice.isActive)
        assertEquals(h, r.host.repositionedAt!!, 1e-9)
        assertNull(r.host.landedAt)
        assertEquals(1f, r.host.gains.last(), 0f)
        r.c.cancel()                                    // idempotent no-op
    }

    @Test fun cancelWithResumeRestartsAPlayingDeck() {
        val r = Rig(); r.c.begin()
        r.c.cancel(resumePlayback = true)
        assertNotNull(r.host.landedAt)
    }

    @Test fun cancelDuringTheReleaseStopsTheSequence() {
        val r = Rig(); r.c.begin(); r.c.move(1.0)
        r.c.end()
        r.c.cancel()
        r.advance(1000)
        assertNull(r.host.landedAt)
    }

    @Test fun reTouchAfterRetireStartsAFreshGesture() {
        val r = Rig(); r.c.begin(); r.c.end(); r.advance(1000)
        assertFalse(r.c.isScratching)
        r.host.playhead = 120.0
        assertTrue(r.c.begin())
        assertEquals(120.0, r.c.head!!, 1e-6)
    }

    @Test fun aSecondBeginWhileScratchingIsIgnored() {
        val r = Rig(); r.c.begin()
        assertFalse(r.c.begin())
        assertNull(r.c.lastDecline)
    }

    @Test fun phaseReportsHeldAfterStillness() {
        val r = Rig(); r.c.begin()
        r.c.move(0.5); r.advance(10); r.c.move(0.5)
        assertEquals(ScratchModel.Phase.SCRATCHING, r.c.phaseAt())
        r.advance(100)
        assertEquals(ScratchModel.Phase.HELD, r.c.phaseAt())
    }

    // ---- the release cross waits until the normal voice is HEARD (voice PLAYING + the stretcher's lag)

    @Test fun crossWaitsForTheStretcherLagAfterTheVoicesAreReady() {
        val r = Rig(); r.host.lag = 0.1                 // voices report PLAYING at once, but are heard 100 ms later
        r.c.begin(); r.c.move(1.0); r.advance(1000)
        r.c.end()
        r.advance(120 + 10)                             // land (120 ms) + the first ready poll (10 ms)
        assertNotNull(r.host.landedAt)
        r.advance(90)                                   // 90 ms into the 100 ms lag: still the scratch alone
        assertEquals(0f, r.host.gains.last(), 0f)
        assertTrue(r.c.isScratching)
        r.advance(15)                                   // lag over: the cross starts
        assertTrue(r.host.gains.last() > 0f)
        r.advance(100)
        assertFalse(r.c.isScratching)
    }

    @Test fun aSyncedDeckReleasesAndLandsAtItsOwnTempo() {
        val r = Rig(); r.host.rate = 0.9
        r.c.begin(); r.c.move(1.0); r.advance(1000)
        r.c.end()
        assertEquals(0.9, r.host.scratchVoice.releaseRate, 0.0)
        r.advance(125)
        assertEquals(r.host.headAtLand!! + (ScratchController.LAND_LEAD + r.host.lag) * 0.9, r.host.landedAt!!, 1e-9)
    }

    // ---- accumulation across gestures: the second begin anchors at where the first release left the playhead

    @Test fun secondGestureAnchorsWhereTheFirstReleaseLanded() {
        val r = Rig(); r.c.begin(); r.c.move(-2.0); r.advance(2000)
        r.c.end(); r.advance(1000)
        assertFalse(r.c.isScratching)
        val landed = r.host.landedAt!!
        assertTrue(landed < 99.0)                       // the first gesture moved the playhead backward
        assertEquals(landed, r.host.playhead, 0.0)
        assertTrue(r.c.begin())
        assertEquals(landed, r.c.head!!, 1e-6)
    }

    // ---- lift and re-touch while the previous release is still running

    @Test fun reTouchDuringTheSpinUpTakesTheRecordBack() {
        val r = Rig(); r.c.begin(); r.c.move(2.0); r.advance(1000)
        r.c.end(); r.advance(60)                        // mid spin-up
        assertTrue(r.host.scratchVoice.release)
        assertTrue(r.c.begin())                         // accepted, not refused
        assertNull(r.c.lastDecline)
        assertFalse(r.host.scratchVoice.release)
        assertTrue(r.c.isLive && r.c.isScratching)
        assertEquals(r.host.scratchVoice.head, r.host.scratchVoice.target, 1e-9)   // chases the finger from the current head
        val h0 = r.host.scratchVoice.head
        r.c.move(-1.0); r.advance(1500)
        assertTrue(r.host.scratchVoice.head < h0 - 0.5)  // the second stroke moves the audio
        assertNull(r.host.landedAt)                     // the cancelled release never landed
        r.c.end(); r.advance(1000)
        assertNotNull(r.host.landedAt)
        assertFalse(r.c.isScratching)
    }

    @Test fun reTouchDuringTheCrossReparksTheVoicesThatAlreadyLanded() {
        val r = Rig(); r.c.begin(); r.c.move(1.0); r.advance(1000)
        r.c.end(); r.advance(125)                       // landed, waiting for the voices to be heard
        assertNotNull(r.host.landedAt)
        val parks = r.host.calls.count { it == "park" }
        assertTrue(r.c.begin())
        assertEquals(parks + 1, r.host.calls.count { it == "park" })
        assertEquals(0f, r.host.gains.last(), 0f)
        assertEquals(1.0, r.host.scratchVoice.gain, 0.0)
        r.advance(1000)                                 // the dead release must not cross or retire
        assertTrue(r.c.isScratching && r.c.isLive)
    }

    @Test fun reTouchNearTheWindowEdgeRefillsAFreshWindow() {
        val r = Rig(); r.c.begin(); r.c.move(10.5); r.advance(3000)   // head ~110.5; window is 88..112
        r.c.end(); r.advance(40)
        assertTrue(r.c.begin())
        assertTrue(r.host.calls.any { it == "reposition" })           // the old release ended hard at the head...
        assertTrue(r.c.isScratching)                                   // ...and a fresh gesture is armed
    }

    @Test fun reTouchWhileTheFingerIsStillDownIsRefused() {
        val r = Rig(); r.c.begin(); r.advance(100)
        assertFalse(r.c.begin())
    }
}
