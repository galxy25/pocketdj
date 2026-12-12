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

/** The switch toggles, credit-list flips, persistence hook and fail-closed defaults of the sequencer. */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlyToggleTest {
    private val black = IndexSong(id = "a", artist = "Jill Scott", name = "a")
    private val songs = mapOf(
        "a" to black,
        "c" to IndexSong(id = "c", artist = "Jill Scott", name = "c"),
        "d" to IndexSong(id = "d", artist = "Nobody", name = "d"),
        // explicit, no clean cut, not black: must stay skipped under clean-only through every toggle
        "x" to IndexSong(id = "x", artist = "Nobody", name = "x", explicit = true, appleMusicId = "1"),
        // explicit WITH a clean cut, not black: clean-only substitutes it, black-only drops it while ON
        "y" to IndexSong(id = "y", artist = "Nobody", name = "y", explicit = true, appleMusicId = "1", appleMusicIdClean = "2"),
    )
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)

    private fun harness(testScope: kotlinx.coroutines.test.TestScope, bg: kotlinx.coroutines.CoroutineScope, loadedNow: () -> BlackArtistCredits = { credits }) =
        SequencerHarness(testScope, bg, setOf("a", "c", "d", "x", "y")).also {
            it.seq.editionDecider = PolicyEditionDecider({ null }, { id -> songs[id] }, { false }, blackCredits = loadedNow)
        }

    @Test
    fun cleanOnlyPlaylist_sessionOnThenOff_keepsTheExplicitNoCutSkipped_andSubstitutesTheCleanCut() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.cleanOnlyProvider = { it == "pls" }
        h.seq.play(rows("a", "x", "y"), sourceSetlistId = "pls"); h.settle()
        assertTrue(h.seq.state.value.queue[1].cleanOnlySkip)
        h.seq.setBlackOnlySession(true); h.settle()
        assertTrue(h.seq.state.value.queue[1].skipped)
        h.seq.setBlackOnlySession(false); h.settle()
        val q = h.seq.state.value.queue
        assertTrue("explicit no-cut stays skipped under clean-only", q[1].cleanOnlySkip)
        assertTrue(q[1].skipped)
        assertFalse("clean cut substituted again", q[2].skipped)
        assertEquals("clean", q[2].variant)
        assertEquals("y_clean", q[2].resolveId)
    }

    @Test
    fun originFlag_survivesTheSessionToggle() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.blackOnlyProvider = { it == "pls" }
        h.seq.play(rows("a", "d"), sourceSetlistId = "pls"); h.settle()
        assertTrue(h.seq.state.value.queue[1].blackOnlySkip)
        h.seq.setBlackOnlySession(true); h.seq.setBlackOnlySession(false); h.settle()
        assertTrue("origin collection still black-only", h.seq.state.value.queue[1].blackOnlySkip)
    }

    @Test
    fun creditListLoadingLate_restampsTheUpcomingRows() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope, loadedNow = { if (loaded) credits else BlackArtistCredits.NOT_LOADED })
        h.seq.play(rows("a", "c", "d")); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        assertEquals(listOf(true, true), h.seq.state.value.queue.drop(1).map { it.blackOnlySkip })
        loaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        assertEquals(listOf(false, true), h.seq.state.value.queue.drop(1).map { it.blackOnlySkip })
    }

    @Test
    fun notLoaded_playNowRefusalUsesTheDistinctNotice() = runTest {
        val h = harness(this, backgroundScope, loadedNow = { BlackArtistCredits.NOT_LOADED })
        h.seq.blackOnlyListLoaded = { false }
        h.seq.play(rows("a")); h.settle()
        h.seq.setBlackOnlySession(true); h.settle()
        h.seq.playNow(QueueItem("d", "d")); h.settle()
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun toggle_callsThePersistenceHook_andIdleToggleIsKept() = runTest {
        val h = harness(this, backgroundScope)
        val written = mutableListOf<Boolean>()
        h.seq.onBlackOnlySessionChanged = { written += it }
        h.seq.setBlackOnlySession(true); h.seq.setBlackOnlySession(true); h.seq.setBlackOnlySession(false)
        assertEquals(listOf(true, false), written)
        assertFalse(h.seq.blackOnlySession)
    }

    @Test
    fun failClosed_defaultDeciderSkipsEveryRow_andStampNeverReturnsUnstampedRows() = runTest {
        val h = SequencerHarness(this, backgroundScope, setOf("a"))
        h.seq.setBlackOnlySession(true)
        h.seq.editionDecider = EditionDecider.Unchanged
        val stamped = h.seq.stampForRun(rows("a", "c"))
        assertTrue(stamped.all { it.blackOnlySkip })
        h.seq.setBlackOnlySession(false)
        assertFalse(h.seq.stampForRun(rows("a")).single().blackOnlySkip)
    }

    @Test
    fun noRunning_toggleOnlySetsTheFlag() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.setBlackOnlySession(true)
        assertTrue(h.seq.state.value.blackOnlySession)
        assertTrue(h.seq.state.value.queue.isEmpty())
    }
}
