package com.levi.pocketdj.mix.engine

import com.levi.pocketdj.mix.model.Deck
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import com.levi.pocketdj.mix.store.MixEventKind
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

    // ---- armed scratches on a real engine (the JVM cannot decode, so the window comes from a synthetic seam)

    private class Timers : TickDriver {
        val pending = mutableListOf<Pair<Long, () -> Boolean>>()
        override fun start(intervalMs: Long, block: () -> Boolean): AutoCloseable {
            val e = intervalMs to block
            pending += e
            return AutoCloseable { pending.remove(e) }
        }
        fun fireAll() { val l = pending.toList(); pending.clear(); l.forEach { it.second() } }
    }

    private fun armed(songSeconds: Double = 20.0, playing: Boolean = true, at: Double = 5.0): Pair<EngineHarness, Timers> {
        val h = EngineHarness()
        val timers = Timers()
        h.engine.scratchDriver = timers
        h.engine.scratchFillOverride = { deck, center ->
            val v = h.engine.graph.deck(deck).scratch
            val n = 24 * 44_100
            v.load(FloatArray(n * 2) { 0.3f }, n, 44_100.0, maxOf(0.0, center - 12.0))
        }
        h.engine.load(h.addSong("s", songSeconds), Deck.A)
        h.engine.seek(Deck.A, at)
        if (playing) { h.engine.play(Deck.A); h.render(h.seconds(0.2)) }
        assertTrue(h.engine.beginScratch(Deck.A))
        assertTrue("scratch armed", h.engine.scratchHead(Deck.A) != null)
        return h to timers
    }

    @Test fun aHeldRecordFreezesThePlayheadAndNeverRetiresTheDeckAtTheEnd() {
        val (h, _) = armed(songSeconds = 6.0, at = 5.0)
        val head = h.engine.scratchHead(Deck.A)!!
        repeat(15) { h.tick(100) }                                  // 1.5 s held at 1x would run the deck off the end
        repeat(10) { h.tick(500) }                                  // plus 5 s of wall clock
        assertTrue("deck is still playing under the finger", h.engine.deckState(Deck.A).isPlaying)
        assertEquals(head, h.engine.position(Deck.A), 1e-6)
        assertEquals(head, h.engine.scratchHead(Deck.A)!!, 1e-6)
    }

    @Test fun pauseBothCancelsALiveScratchAndParksAtTheHead() {
        val (h, _) = armed()
        val head = h.engine.scratchHead(Deck.A)!!
        h.engine.pauseBoth()
        assertFalse(h.engine.isScratching(Deck.A))
        assertFalse(h.engine.graph.deck(Deck.A).scratch.isActive)
        assertFalse(h.engine.deckState(Deck.A).isPlaying)
        assertEquals(head, h.engine.position(Deck.A), 1e-6)
    }

    @Test fun restartCancelsALiveScratchSoTheRewindIsNotSwallowed() {
        val (h, _) = armed()
        h.engine.restart(Deck.A)
        assertFalse(h.engine.isScratching(Deck.A))
        assertFalse(h.engine.graph.deck(Deck.A).scratch.isActive)
        assertEquals(0.0, h.engine.position(Deck.A), 1e-6)
    }

    @Test fun aPausedDeckReleaseRecordsExactlyOneSeekAtTheHead() {
        val (h, timers) = armed(playing = false, at = 8.0)
        h.engine.scratchMove(Deck.A, -1.0)
        h.engine.endScratch(Deck.A)
        val before = h.recorder.of(MixEventKind.Seek).size
        timers.fireAll()                                            // the 60 ms fade, then the park
        assertFalse(h.engine.isScratching(Deck.A))
        assertEquals(before + 1, h.recorder.of(MixEventKind.Seek).size)
        assertFalse(h.engine.deckState(Deck.A).isPlaying)
    }
}
