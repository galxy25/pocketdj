package com.levi.pocketdj.mix.model

import com.levi.pocketdj.mix.model.ScratchModel.Phase
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Test

/** SCRATCH FX: the PURE gesture model (twin of iOS ScratchModelTests). docs/design/scratch-fx.md. */
class ScratchModelTest {
    @Test fun platterDeltaIsClockwisePositiveAndScalesWithSecondsPerRev() {
        // 3 o'clock -> 6 o'clock on screen (y down) is a quarter turn CLOCKWISE.
        assertEquals(0.5, ScratchModel.platterDelta(150.0, 100.0, 100.0, 150.0, 100.0, 100.0, 2.0), 1e-9)
        assertEquals(-0.5, ScratchModel.platterDelta(100.0, 150.0, 150.0, 100.0, 100.0, 100.0, 2.0), 1e-9)
    }

    @Test fun platterDeltaUnwrapsAcrossTheSeam() {
        fun x(d: Double) = cos(d * PI / 180)
        fun y(d: Double) = sin(d * PI / 180)
        assertEquals(20.0, ScratchModel.platterDelta(x(170.0), y(170.0), x(190.0), y(190.0), 0.0, 0.0, 360.0), 1e-6)
        assertEquals(-20.0, ScratchModel.platterDelta(x(190.0), y(190.0), x(170.0), y(170.0), 0.0, 0.0, 360.0), 1e-6)
    }

    @Test fun waveformScaleIs120DpPerSecond() {
        assertEquals(1.0, ScratchModel.waveformDelta(120.0), 1e-12)
        assertEquals(-0.5, ScratchModel.waveformDelta(-60.0), 1e-12)
        assertEquals(0.5, ScratchModel.waveformDelta(30.0, 60.0), 1e-12)
        assertEquals(0.0, ScratchModel.waveformDelta(10.0, 0.0), 0.0)
    }

    @Test fun targetClampsToTheWindow() {
        val m = ScratchModel()
        m.begin(5.0, 2.0..8.0); m.armed()
        assertEquals(8.0, m.drag(100.0), 0.0)
        assertEquals(2.0, m.drag(-100.0), 0.0)
        assertEquals(6.0, m.drag(1.0), 1e-12)
    }

    @Test fun beginClampsTheAnchorIntoTheWindow() {
        val m = ScratchModel()
        m.begin(50.0, 0.0..10.0)
        assertEquals(10.0, m.target, 0.0)
    }

    @Test fun gesturesAccumulateAcrossBeginEndCycles() {
        val m = ScratchModel()
        m.begin(5.0, 0.0..30.0); m.armed()
        val t1 = m.drag(2.0)
        assertEquals(7.0, t1, 1e-12)
        m.end(); m.finish()
        m.begin(t1, 0.0..30.0); m.armed()
        assertEquals(4.0, m.drag(-3.0), 1e-12)
    }

    @Test fun rebaseKeepsTheFingersDisplacement() {
        val m = ScratchModel()
        m.begin(10.0, 0.0..100.0)
        m.drag(1.0)                                   // finger moved while the window was decoding
        m.rebase(10.05, 0.0..30.0)
        assertEquals(11.05, m.target, 1e-12)
        m.armed()
        assertEquals(30.0, m.drag(100.0), 0.0)
    }

    @Test fun phaseTransitions() {
        val m = ScratchModel()
        assertEquals(Phase.IDLE, m.phase)
        m.begin(1.0, 0.0..10.0)
        assertEquals(Phase.ARMING, m.phase)
        m.armed()
        assertEquals(Phase.SCRATCHING, m.phase)
        assertEquals(Phase.RELEASING, m.end())
        val t = m.target
        assertEquals(t, m.drag(5.0), 0.0)             // a late drag after lift changes nothing
        m.finish()
        assertEquals(Phase.IDLE, m.phase)
        assertEquals(Phase.IDLE, m.end())
    }

    @Test fun heldAfterEightyMillisecondsOfStillness() {
        val m = ScratchModel()
        m.begin(5.0, 0.0..10.0, now = 0.0); m.armed()
        m.drag(0.5, now = 0.00)
        m.drag(0.5, now = 0.05)
        assertEquals(Phase.SCRATCHING, m.phaseAt(0.05))
        assertEquals(Phase.HELD, m.phaseAt(0.09))
        m.drag(0.6, now = 0.10)                       // 0.1 s of audio in 0.05 s = 2x: moving again
        assertEquals(Phase.SCRATCHING, m.phaseAt(0.10))
        assertEquals(Phase.SCRATCHING, m.phaseAt(0.17))
        assertEquals(Phase.HELD, m.phaseAt(0.19))
    }

    @Test fun heldPhaseIsOnlyForALiveScratch() {
        val m = ScratchModel()
        assertEquals(Phase.IDLE, m.phaseAt(100.0))
        m.begin(5.0, 0.0..10.0, now = 0.0)
        assertEquals(Phase.ARMING, m.phaseAt(100.0))
        m.armed(); m.end()
        assertEquals(Phase.RELEASING, m.phaseAt(100.0))
    }

    @Test fun landingAimsWhereTheScratchWillBeWhenTheVoiceIsHeard() {
        assertEquals(10.2, ScratchModel.landingSeconds(10.0, 0.2, 1.0, 100.0), 1e-12)
        assertEquals(10.188, ScratchModel.landingSeconds(10.0, 0.2, 0.94, 100.0), 1e-12)   // a synced deck advances lead x rate
        assertEquals(100.0, ScratchModel.landingSeconds(99.95, 0.2, 1.0, 100.0), 1e-12)    // never past the song
    }
}
