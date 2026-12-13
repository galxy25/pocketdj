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

/** docs/design/black-artists-only.md: the sequencer drops non-black rows through one computed `skipped` flag. */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlySkipTest {
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)
    private val songs = mapOf(
        "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
        "x" to IndexSong(id = "x", artist = "Nobody", name = "x"),
        "c" to IndexSong(id = "c", artist = "Jill Scott", name = "c"),
        "y" to IndexSong(id = "y", artist = "Nobody", name = "y"),
    )

    private fun harness(testScope: kotlinx.coroutines.test.TestScope, bg: kotlinx.coroutines.CoroutineScope): SequencerHarness {
        val h = SequencerHarness(testScope, bg, setOf("a", "x", "c", "y"))
        h.seq.editionDecider = PolicyEditionDecider({ null }, { songs[it] }, { false }, blackCredits = { credits })
        return h
    }

    @Test
    fun skippedIsTheComputedUnionOfBothFlags() {
        assertTrue(QueueItem("x", cleanOnlySkip = true).skipped)
        assertTrue(QueueItem("x", blackOnlySkip = true).skipped)
        assertFalse(QueueItem("x").skipped)
    }

    @Test
    fun playStampsTheSessionSwitch_andTheRowIsSkippedNotRemoved() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("a", "x", "c")); h.settle()
        assertEquals(listOf(false, true, false), h.seq.state.value.queue.map { it.blackOnlySkip })
        assertEquals(listOf("a", "x", "c"), h.ids) // no removal, indexes hold
        h.seq.handleEnded("a"); h.settle()
        assertEquals(2, h.index) // hopped over x
        assertTrue(h.logs.any { it.contains("reason=BLACK_ONLY_NOT_BLACK") })
    }

    @Test
    fun originCollectionFlagAloneDropsRows_withoutTheSession() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.blackOnlyProvider = { it == "pls" }
        h.seq.play(rows("a", "x"), sourceSetlistId = "pls"); h.settle()
        assertEquals(listOf(false, true), h.seq.state.value.queue.map { it.blackOnlySkip })
        val off = harness(this, backgroundScope)
        off.seq.blackOnlyProvider = { false }
        off.seq.play(rows("a", "x"), sourceSetlistId = "pls"); off.settle()
        assertEquals(listOf(false, false), off.seq.state.value.queue.map { it.blackOnlySkip })
    }

    @Test
    fun insertPaths_areStampedWhileTheSwitchIsOn() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.play(rows("a")); h.settle()
        h.seq.setBlackOnlySession(true)
        h.seq.insertNextInQueue(rows("x1")); h.seq.appendToQueue(rows("c", "x2")); h.settle()
        val q = h.seq.state.value.queue
        assertEquals(listOf("a", "x1", "c", "x2"), q.map { it.id })
        assertEquals(listOf(false, true, false, true), q.map { it.blackOnlySkip })
    }

    @Test
    fun turningOnMidRun_marksUpcomingNonBlackRows_andOffClearsThem() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.play(rows("a", "x", "c", "y")); h.settle()
        assertFalse(h.seq.state.value.queue.any { it.blackOnlySkip })
        h.seq.setBlackOnlySession(true); h.settle()
        assertEquals(listOf(false, true, false, true), h.seq.state.value.queue.map { it.blackOnlySkip })
        assertTrue(h.seq.state.value.blackOnlySession)
        h.seq.setBlackOnlySession(false); h.settle()
        assertFalse(h.seq.state.value.queue.any { it.blackOnlySkip })
    }

    @Test
    fun playNow_ofANonBlackRow_isRefusedWithTheBlackNotice() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("a")); h.settle()
        h.seq.playNow(QueueItem("x", "x")); h.settle()
        assertEquals(listOf("a"), h.ids)
        assertEquals(BLACK_ONLY_SKIP_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun preloader_neverTargetsANonBlackRow() {
        val q = listOf(QueueItem("a"), QueueItem("x", blackOnlySkip = true), QueueItem("c"))
        assertEquals(2, NextRowPreloader().target(q, 0, RepeatMode.OFF, false, 1, true)!!.index)
    }

    @Test
    fun upcomingPlayable_dropsBlackSkippedRows() = runTest {
        val h = harness(this, backgroundScope)
        h.seq.setBlackOnlySession(true)
        h.seq.play(rows("a", "x", "c")); h.settle()
        assertEquals(listOf("c"), h.seq.state.value.upcomingPlayable.map { it.id })
    }
}
