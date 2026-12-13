package com.levi.pocketdj.playback.sequencer

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import com.levi.pocketdj.data.edition.PolicyEditionDecider
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Black-only with the switch flipped under a live run: the sounding row is never interrupted, a replay of a row
 * the switch now fails never happens, and a jump onto such a row is refused.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlyRegateTest {
    private val songs = mapOf(
        "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
        "c" to IndexSong(id = "c", artist = "Nobody", name = "c"),
        "d" to IndexSong(id = "d", artist = "Jill Scott", name = "d"),
    )
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)

    private fun harness(testScope: kotlinx.coroutines.test.TestScope, bg: kotlinx.coroutines.CoroutineScope) =
        SequencerHarness(testScope, bg, setOf("a", "c", "d")).also {
            it.seq.editionDecider = PolicyEditionDecider({ null }, { id -> songs[id] }, { false }, blackCredits = { credits })
        }

    @Test
    fun soundingNonBlackRow_isNotInterruptedByTheToggle_andRepeatOneDoesNotReplayIt() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.setRepeatMode(RepeatMode.ONE)
        h.seq.play(rows("c", "a")); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        assertEquals("the sounding row keeps playing", listOf("c"), h.port.loadedIds)
        assertEquals(0, h.port.stops + h.port.pauses)
        assertEquals(0, h.index)
        // the sounding row ends: it must not replay under repeat-ONE, the next black row plays
        h.seq.handleEnded("c"); h.settle()
        assertEquals(emptyList<String>(), h.port.replays)
        assertEquals(1, h.index)
        assertEquals(listOf("c", "a"), h.port.loadedIds)
    }

    @Test
    fun previousWithNoAllowedEarlierRow_doesNotRestartTheFailingSoundingRow() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.play(rows("c", "a")); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        h.seq.skipPrevious(); h.settle()
        assertEquals("no restart of the non-black row", emptyList<String>(), h.port.replays)
        assertEquals(listOf("c"), h.port.loadedIds)
        assertEquals(0, h.index)
        assertEquals(BLACK_ONLY_SKIP_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun jumpToUpcoming_onANonBlackRow_isRefused_andTheCurrentRowKeepsPlaying() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.play(rows("a", "c", "d")); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        val c = h.seq.state.value.queue[1]
        assertTrue(c.blackOnlySkip)
        h.seq.jumpToUpcoming(c.uid); h.settle()
        assertEquals(0, h.index)
        assertEquals(listOf("a"), h.port.loadedIds)
        assertEquals(BLACK_ONLY_SKIP_NOTICE, h.seq.state.value.playbackNotice)
        // a black upcoming row still jumps
        val d = h.seq.state.value.queue[2]
        assertFalse(d.blackOnlySkip)
        h.seq.jumpToUpcoming(d.uid); h.settle()
        assertEquals(2, h.index)
    }

    @Test
    fun resumeWhileBlind_underTheSwitch_staysHeld_andDoesNotSound() = runTest {
        var ready = false
        val h = SequencerHarness(this, backgroundScope, setOf("a", "c", "d")).also {
            it.seq.editionDecider = PolicyEditionDecider({ null }, { id -> if (ready) songs[id] else null }, { false },
                ready = { ready }, blackCredits = { credits })
        }
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("a", "c"), startPaused = true); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals(emptyList<String>(), h.port.loadedIds)
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun repeatCountPass_ofANonBlackRow_isNotReplayedOnceTheSwitchIsOn_andABlackPassStillReplays() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.play(listOf(QueueItem("c", repeatCount = 2), QueueItem("a"))); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        assertEquals(listOf("c"), h.port.loadedIds)
        h.seq.handleEnded("c"); h.settle()
        assertEquals("the failing row's repeat pass never replays", emptyList<String>(), h.port.replays)
        assertEquals(1, h.index)
        assertEquals(listOf("c", "a"), h.port.loadedIds)

        val b = harness(this, backgroundScope)
        b.seq.setBlackOnlySession(true)
        b.seq.play(listOf(QueueItem("a", repeatCount = 2), QueueItem("c"))); b.settle()
        b.seq.handleEnded("a"); b.settle()
        assertEquals("an allowed row still replays its pass in place", listOf("a"), b.port.replays)
        assertEquals(0, b.index)
    }
}
