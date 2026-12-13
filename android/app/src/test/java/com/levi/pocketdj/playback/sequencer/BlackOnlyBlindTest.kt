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
 * Black-only while BLIND (the catalog or the credit list not loaded): no verdict is stamped, nothing unverified
 * starts, and the run is held until readiness. Turning the switch OFF always releases it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlyBlindTest {
    private val songs = mapOf(
        "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
        "c" to IndexSong(id = "c", artist = "Nobody", name = "c"),
        "d" to IndexSong(id = "d", artist = "Nobody", name = "d"),
    )

    /** Catalog ready; the credit list loads when [loaded] flips (the sequencer's listLoaded seam follows it). */
    private fun harness(testScope: kotlinx.coroutines.test.TestScope, bg: kotlinx.coroutines.CoroutineScope, loaded: () -> Boolean) =
        SequencerHarness(testScope, bg, setOf("a", "c", "d")).also {
            it.seq.editionDecider = PolicyEditionDecider({ null }, { id -> songs[id] }, { false },
                blackCredits = { if (loaded()) BlackArtistCredits(setOf("Jill Scott"), loaded = true) else BlackArtistCredits.NOT_LOADED })
            it.seq.blackOnlyListLoaded = loaded
        }

    @Test
    fun blindOn_thenOff_rowsPlay() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("c", "a")); h.settle()
        assertTrue("blind: the run is held, nothing sounds", h.seq.state.value.isHeldForResume)
        assertEquals(emptyList<String>(), h.port.loadedIds)
        assertFalse("blind: no verdict stamped", h.seq.state.value.queue.any { it.blackOnlySkip })
        h.seq.setBlackOnlySession(false); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals("OFF releases the held run: the first row plays", listOf("c"), h.port.loadedIds)
        assertFalse(h.seq.state.value.isHeldForResume)
    }

    @Test
    fun toggleOff_releasesAHeldBlindResume() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("a", "c"), startPaused = true); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals(emptyList<String>(), h.port.loadedIds)
        assertTrue(h.seq.state.value.isHeldForResume)
        h.seq.setBlackOnlySession(false); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals(listOf("a"), h.port.loadedIds)
    }

    @Test
    fun skipNextAndStartCurrent_fromAHeldBlindRun_stayHeld_andStartNothing() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("c", "a", "d")); h.settle()
        assertTrue(h.seq.state.value.isHeldForResume)
        h.seq.skipNext(); h.settle()
        assertEquals("blind: the advance is refused, the cursor stays", 0, h.seq.state.value.index)
        assertEquals(emptyList<String>(), h.port.loadedIds)
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
        assertTrue(h.seq.startCurrent()); h.settle()
        assertEquals(emptyList<String>(), h.port.loadedIds)
        assertTrue(h.seq.state.value.isHeldForResume)
        // credits load: the reapply stamps the verdict; the held non-black row is skipped on the next resume
        loaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals(listOf("a"), h.port.loadedIds)
    }

    @Test
    fun blindNaturalEnd_thenResume_advancesPastTheFinishedRow_neverReplaysIt() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.play(rows("c", "a", "d")); h.settle()          // OFF, blind: "c" sounds
        h.seq.setBlackOnlySession(true)                      // ON while blind
        h.seq.handleEnded("c"); h.settle()                   // the row ends naturally: held, not advanced
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(0, h.seq.state.value.index)
        assertFalse("blind: no verdict stamped on the finished row", h.seq.state.value.queue[0].blackOnlySkip)
        loaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals("▶ moves past the finished row to the next allowed one", 1, h.seq.state.value.index)
        assertEquals(listOf("c", "a"), h.port.loadedIds)
        assertTrue("the finished row is not replayed", h.port.replays.isEmpty())
    }

    @Test
    fun soundingRow_isFlaggedButNeverInterrupted_whenBlindClears() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.play(rows("c", "a", "d")); h.settle()          // OFF, blind: "c" sounds (non-black)
        h.seq.setBlackOnlySession(true); h.settle()
        val pausesBefore = h.port.pauses
        loaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        assertTrue("the sounding row's stale verdict is corrected", h.seq.state.value.queue[0].blackOnlySkip)
        assertEquals("it is never reloaded", listOf("c"), h.port.loadedIds)
        assertEquals("nor interrupted", pausesBefore, h.port.pauses)
        assertEquals(0, h.seq.state.value.index)
    }

    @Test
    fun endedHold_doesNotLeakIntoAnotherCollectionsRun() = runTest {
        var loaded = false
        val h = harness(this, backgroundScope) { loaded }
        h.seq.play(rows("c", "a", "d")); h.settle()          // OFF, blind: "c" sounds
        h.seq.setBlackOnlySession(true)
        h.seq.handleEnded("c"); h.settle()                   // blind natural end: held with endedHeld
        assertTrue(h.seq.state.value.isHeldForResume)
        loaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        h.seq.play(rows("a", "d"), startPaused = true); h.settle()   // another collection starts held
        h.seq.resumeFromHold(); h.settle()
        assertEquals("row 0 of the new run plays and is not skipped", listOf("c", "a"), h.port.loadedIds)
        assertEquals(0, h.seq.state.value.index)
    }
}
