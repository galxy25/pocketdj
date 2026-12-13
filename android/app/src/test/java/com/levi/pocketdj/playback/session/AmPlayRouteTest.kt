package com.levi.pocketdj.playback.session

import org.junit.Assert.assertEquals
import org.junit.Test

/** The Apple Music face's play rule: a held run resumes through the sequencer; otherwise the SDK plays. */
class AmPlayRouteTest {
    @Test
    fun heldRun_routesToTheSequencerResume_notTheSdk() {
        assertEquals(AmPlayRoute.RESUME_HELD, amPlayRoute(held = true))
    }

    @Test
    fun notHeld_routesToTheEngine() {
        assertEquals(AmPlayRoute.ENGINE, amPlayRoute(held = false))
    }
}
