package com.levi.pocketdj.playback.sequencer

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import com.levi.pocketdj.data.edition.PolicyEditionDecider
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Invariant: while black-only is ON and the sequencer is BLIND (catalog or credit list not loaded), no row may become
 * the sounding row by any path. The run sounds only what started before the switch (here: "c", switch OFF, blind).
 */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlyStartPathsTest {
    private val songs = mapOf(
        "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
        "c" to IndexSong(id = "c", artist = "Nobody", name = "c"),
        "d" to IndexSong(id = "d", artist = "Nobody", name = "d"),
    )
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)

    /** The credit list (and so the whole verdict) loads only when this flips. */
    private var creditsLoaded = false

    private fun TestScope.harness(preload: Boolean): SequencerHarness {
        val h = SequencerHarness(this, backgroundScope, setOf("a", "c", "d"))
        h.seq.editionDecider = PolicyEditionDecider({ null }, { id -> songs[id] }, { false },
            blackCredits = { if (creditsLoaded) credits else BlackArtistCredits.NOT_LOADED })
        h.seq.blackOnlyListLoaded = { creditsLoaded }
        h.seq.preloadEnabled = preload
        return h
    }

    /**
     * Switch OFF, blind: "c" starts and sounds and (with [preload]) slot 1 holds "a". Then the switch goes ON while
     * still blind. [settleToggle] = false leaves the toggle's reconcile pending, so a start path runs before it.
     */
    private fun TestScope.blindOnRun(preload: Boolean = false, settleToggle: Boolean = true): SequencerHarness {
        val h = harness(preload)
        h.seq.play(rows("c", "a", "d")); h.settle()
        if (preload) { h.seq.onFirstAudio("c"); h.settle() }
        h.seq.setBlackOnlySession(true)
        if (settleToggle) h.settle()
        assertEquals(listOf("c"), h.port.loadedIds)
        return h
    }

    private fun assertNothingNewSounded(h: SequencerHarness, path: String) {
        assertEquals("$path: no new row may load", listOf("c"), h.port.loadedIds)
        assertTrue("$path: no replay", h.port.replays.isEmpty())
    }

    @Test
    fun preloadedRoll_afterToggleOn_whileBlind_holdsWithTheNotice_andNothingUnverifiedSounds() = runTest {
        val h = blindOnRun(preload = true, settleToggle = false)
        assertEquals("slot 1 was armed with the next row", "a", h.port.preloadedId)
        // The engine rolls onto slot 1 BEFORE the reconcile triggered by the toggle has run.
        assertTrue(h.seq.handlePreloadedTransition("a"))
        h.settle()
        assertNothingNewSounded(h, "preloaded roll")
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
        assertEquals("the window is empty while blind", null, h.port.preloadedId)
    }

    @Test
    fun naturalEnd_afterToggleOn_whileBlind_advancesNothing() = runTest {
        val h = blindOnRun(preload = true)
        h.seq.handleEnded("c"); h.settle()
        assertNothingNewSounded(h, "natural end")
        assertEquals("the cursor stays on the ended row", 0, h.index)
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun advanceWithoutLoad_afterToggleOn_whileBlind_refusesAndTheOutgoingRowIsPutBack() = runTest {
        val h = blindOnRun(preload = true, settleToggle = false)
        assertFalse("the DJ / glide advance is refused", h.seq.advanceWithoutLoad(AdvanceCause.NATURAL_END, StartPath.DJ, "dj"))
        h.settle()
        assertNothingNewSounded(h, "advanceWithoutLoad")
        assertEquals(0, h.index)
        assertTrue(h.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
    }

    @Test
    fun djFadeStart_andTheSkipMix_afterToggleOn_whileBlind_startNothing() = runTest {
        val h = blindOnRun(preload = true, settleToggle = false)
        assertFalse(h.seq.advanceAtDjFadeStart()); h.settle()
        assertFalse(h.seq.advanceAtDjFadeStart(skip = true)); h.settle()
        assertNothingNewSounded(h, "dj fade")
        assertTrue(h.seq.state.value.isHeldForResume)
    }

    /** Every entry point that can make a row the sounding one, each from a fresh blind-ON run. */
    private val startPaths: List<Pair<String, (SetlistSequencer) -> Unit>> = listOf(
        "skipNext" to { s -> s.skipNext() },
        "skipNext(fast)" to { s -> s.skipNext(fast = true) },
        "skipPrevious" to { s -> s.skipPrevious() },
        "jumpToUpcoming" to { s -> s.jumpToUpcoming(s.state.value.queue[1].uid) },
        "playNow" to { s -> s.playNow(QueueItem("d", "d")) },
        "startCurrent" to { s -> s.startCurrent() },
        "resumeFromHold" to { s -> s.resumeFromHold() },
        "play (fresh run)" to { s -> s.play(rows("a")) },
        "escalateStalledStart" to { s -> s.escalateStalledStart("test") },
        "supervisorRetryInPlace" to { s -> s.supervisorRetryInPlace() },
        "handleEnded" to { s -> s.handleEnded("c") },
        "handlePreloadedTransition" to { s -> s.handlePreloadedTransition("a") },
        "advanceWithoutLoad" to { s -> s.advanceWithoutLoad(AdvanceCause.NATURAL_END, StartPath.DJ, "dj") },
        "advanceAtDjFadeStart" to { s -> s.advanceAtDjFadeStart() },
    )

    @Test
    fun everyStartPath_whileOnAndBlind_startsNoRow() = runTest {
        for ((name, path) in startPaths) {
            val h = blindOnRun(preload = true)
            path(h.seq)
            h.settle()
            assertNothingNewSounded(h, name)
        }
    }

    @Test
    fun blindClears_clearsTheNoticeOnly_andDoesNotAutoResume() = runTest {
        val h = blindOnRun()
        h.seq.skipNext(); h.settle()
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, h.seq.state.value.playbackNotice)
        creditsLoaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        assertNull("the not-loaded notice clears once blindness is gone", h.seq.state.value.playbackNotice)
        assertTrue("nothing auto-resumes: the user taps ▶", h.seq.state.value.isHeldForResume)
        assertEquals(listOf("c"), h.port.loadedIds)
        h.seq.resumeFromHold(); h.settle()
        assertEquals("▶ then plays the verified row", listOf("c", "a"), h.port.loadedIds)
    }

    @Test
    fun offHeldRun_aStrayPreloadedRoll_isNotConsumedAndNotPaused() = runTest {
        // OFF and blind (credits not loaded): the switch is off, so the held run must behave exactly as before.
        val h = harness(preload = true)
        h.seq.play(rows("c", "a", "d")); h.settle()
        h.seq.onFirstAudio("c"); h.settle()
        assertEquals("a", h.port.preloadedId)
        h.seq.silenceForController()          // held + one pause; the window reconcile is still pending
        assertFalse("OFF: a roll on a held run is not consumed", h.seq.handlePreloadedTransition("a"))
        h.settle()
        assertEquals("OFF adds no pause of its own", 1, h.port.pauses)
        assertEquals(listOf("c"), h.port.loadedIds)
    }

    @Test
    fun cleanOnlySkippedRolledRow_onAndNotBlind_takesTheLostRowPath_andNeverSounds() = runTest {
        // "x" is black-eligible but explicit with no clean cut, so a clean-only run skips it. It is armed in slot 1 while
        // the run is still clean-only OFF; the clean-only stamp arrives through the black-only reapply BEFORE the roll.
        val all = mapOf(
            "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
            "x" to IndexSong(id = "x", artist = "Jill Scott", name = "x", explicit = true, appleMusicId = "1"),
            "d" to IndexSong(id = "d", artist = "Jill Scott", name = "d"),
        )
        val h = SequencerHarness(this, backgroundScope, setOf("a", "x", "d"))
        h.seq.editionDecider = PolicyEditionDecider({ null }, { id -> all[id] }, { false }, blackCredits = { credits })
        h.seq.blackOnlyListLoaded = { true }
        h.seq.preloadEnabled = true
        h.seq.cleanOnlyProvider = { false }
        h.seq.play(rows("a", "x", "d")); h.settle()
        h.seq.onFirstAudio("a"); h.settle()
        assertEquals("x", h.port.preloadedId)
        h.seq.cleanOnlyProvider = { true }                 // the clean-only flag flips
        h.seq.setBlackOnlySession(true)                    // the reapply stamps x clean-only skipped (reconcile pending)
        assertTrue(h.seq.state.value.queue[1].cleanOnlySkip)
        assertTrue("the engine rolls onto x", h.seq.handlePreloadedTransition("x"))
        h.settle()
        assertEquals("x never sounds", listOf("a", "d"), h.port.loadedIds)
        assertFalse(h.seq.state.value.isHeldForResume)
    }

    @Test
    fun blindPreloadedRoll_setsTheEndedHold_soResumeAdvancesPastTheEndedRow() = runTest {
        val h = blindOnRun(preload = true, settleToggle = false)
        assertTrue(h.seq.handlePreloadedTransition("a"))
        h.settle()
        assertTrue(h.seq.state.value.isHeldForResume)
        creditsLoaded = true
        h.seq.reapplyBlackOnlyUpcoming(); h.settle()
        h.seq.resumeFromHold(); h.settle()
        assertEquals("▶ moves past the row that ended, onto the rolled row", 1, h.index)
        assertEquals(listOf("c", "a"), h.port.loadedIds)
        assertTrue("the finished row is never replayed", h.port.replays.isEmpty())
    }
}
