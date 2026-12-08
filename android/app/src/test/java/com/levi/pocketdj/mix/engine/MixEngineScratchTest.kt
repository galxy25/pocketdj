package com.levi.pocketdj.mix.engine

import com.levi.pocketdj.mix.model.Deck
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/** SCRATCH FX on the Mix engine: declines, the no-op guarantees when idle (the feature is OFF by default). */
class MixEngineScratchTest {
    @Test fun emptyDeckDeclinesSilently() {
        val h = EngineHarness()
        assertFalse(h.engine.beginScratch(Deck.A))
        assertFalse(h.engine.isScratching(Deck.A))
        assertNull(h.engine.scratchNotice.value)          // nothing loaded: nothing to explain
        assertNull(h.engine.scratchHead(Deck.A))
    }

    @Test fun anUndecodableWindowAbortsCleanlyAndLeavesTheDeckAlone() {
        val h = EngineHarness()
        h.engine.load(h.addSong("s", 20.0), Deck.A)       // the JVM has no MediaExtractor: the window decode fails
        h.engine.beginScratch(Deck.A)
        assertFalse(h.engine.isScratching(Deck.A))
        assertEquals("decode-failed", h.engine.scratcherForTest(Deck.A).lastDecline)
        assertFalse(h.engine.deckState(Deck.A).scratching)
        assertNotNull(h.engine.loaded(Deck.A))
        assertNull(h.engine.scratchHead(Deck.A))
    }

    @Test fun idleHooksDoNotDisturbTransport() {
        val h = EngineHarness()
        h.engine.load(h.addSong("s", 20.0), Deck.A)
        h.engine.play(Deck.A)
        h.render(h.seconds(1.0))
        h.engine.seek(Deck.A, 5.0)
        h.engine.silence(Deck.A)
        assertEquals(5.0, h.engine.position(Deck.A), 1e-6)
        assertNull(h.engine.scratchHead(Deck.A))
        assertFalse(h.engine.deckState(Deck.A).scratching)
    }
}
