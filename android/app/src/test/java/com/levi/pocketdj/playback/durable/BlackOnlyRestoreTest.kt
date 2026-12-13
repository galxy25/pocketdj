package com.levi.pocketdj.playback.durable

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import com.levi.pocketdj.data.edition.PolicyEditionDecider
import com.levi.pocketdj.playback.sequencer.BLACK_ONLY_NOT_LOADED_NOTICE
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** A cold restore under the black-only switch: no verdict while the catalog is blind, and no stale persisted flag. */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackOnlyRestoreTest {
    @get:Rule val tmp = TemporaryFolder()

    private val songs = mapOf(
        "a" to IndexSong(id = "a", artist = "Jill Scott", name = "a"),
        "c" to IndexSong(id = "c", artist = "Nobody", name = "c"),
    )
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)

    private fun snapshot(flagC: Boolean? = null) = SessionSnapshot(
        sessionId = "pses_R",
        source = SessionSourceRef("playlist", "set_x", "Friday"),
        queue = listOf(
            SessionRow("a", "A", "Jill Scott"),
            SessionRow("c", "C", "Nobody", blackOnlySkip = flagC),
        ),
        index = 0,
        blackOnlySession = true,
    )

    /** The catalog is blind until [ready] flips: `song()` returns null, exactly as a cold start does. */
    private fun TestScope.dh(ready: () -> Boolean, vararg playable: String): DurableHarness {
        val d = DurableHarness(this, tmp.root, *playable)
        d.seq.editionDecider = PolicyEditionDecider(
            preferExplicit = { null },
            song = { id -> if (ready()) songs[id] else null },
            isStored = { false },
            ready = ready,
            blackCredits = { credits },
        )
        d.seq.setBlackOnlySession(true)
        return d
    }

    @Test
    fun coldRestore_withSwitchOn_stampsNothing_andTheBlackHeldRowPlaysOnceReady() = runTest {
        var ready = false
        val d = dh({ ready }, "a", "c")
        SessionRestorer(d.store, d.seq).restore(snapshot())
        d.h.settle()
        assertEquals("a blind restore must not brand rows", listOf(false, false),
            d.seq.state.value.queue.map { it.blackOnlySkip })
        assertTrue(d.seq.state.value.isHeldForResume)
        // catalog arrives: the readiness flip re-applies the verdict
        ready = true
        d.seq.reapplyBlackOnlyUpcoming(); d.h.settle()
        assertEquals(listOf(false, true), d.seq.state.value.queue.map { it.blackOnlySkip })
        d.seq.resumeFromHold(); d.h.settle()
        assertEquals("the black held row is playable", listOf("a"), d.h.port.loadedIds)
    }

    @Test
    fun blindResume_isHeld_andNothingSounds() = runTest {
        val d = dh({ false }, "a", "c")
        SessionRestorer(d.store, d.seq).restore(snapshot())
        d.h.settle()
        d.seq.resumeFromHold(); d.h.settle()
        assertTrue(d.h.port.loadedIds.isEmpty())
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, d.seq.state.value.playbackNotice)
    }

    @Test
    fun persistedBlackFlags_areClearedOnRestore_whenTheSwitchIsOff() = runTest {
        val d = dh({ true }, "a", "c")
        d.seq.setBlackOnlySession(false)
        SessionRestorer(d.store, d.seq).restore(snapshot(flagC = true))
        d.h.settle()
        assertFalse("a stale persisted skip does not survive an OFF switch",
            d.seq.state.value.queue.any { it.blackOnlySkip })
    }

    @Test
    fun catalogReady_creditsNotLoaded_restore_isHeld_notTornDown_andBlackRowsPlayOnceCreditsLoad() = runTest {
        var creditsLoaded = false
        val d = DurableHarness(this, tmp.root, "a", "c")
        d.seq.editionDecider = PolicyEditionDecider(
            preferExplicit = { null },
            song = { id -> songs[id] },          // the catalog IS ready
            isStored = { false },
            ready = { true },
            blackCredits = { if (creditsLoaded) credits else BlackArtistCredits.NOT_LOADED },
        )
        d.seq.blackOnlyListLoaded = { creditsLoaded }
        d.seq.setBlackOnlySession(true)
        SessionRestorer(d.store, d.seq).restore(snapshot())
        d.h.settle()
        assertTrue(d.seq.state.value.isRunning)
        assertTrue(d.seq.state.value.isHeldForResume)
        d.seq.resumeFromHold(); d.h.settle()
        assertTrue("▶ while the credits are unknown keeps the session", d.seq.state.value.isRunning)
        assertTrue(d.seq.state.value.isHeldForResume)
        assertEquals(BLACK_ONLY_NOT_LOADED_NOTICE, d.seq.state.value.playbackNotice)
        assertEquals(emptyList<String>(), d.h.port.loadedIds)
        // the credit list loads: the collector's reapply stamps the rows; the black row plays
        creditsLoaded = true
        d.seq.reapplyBlackOnlyUpcoming(); d.h.settle()
        d.seq.resumeFromHold(); d.h.settle()
        assertEquals(listOf("a"), d.h.port.loadedIds)
    }

    @Test
    fun blindSkip_fromAHeldRestore_keepsTheHeldOffsetAndTheHold() = runTest {
        val d = DurableHarness(this, tmp.root, "a", "c")
        d.seq.editionDecider = PolicyEditionDecider(
            preferExplicit = { null },
            song = { id -> songs[id] },
            isStored = { false },
            ready = { true },
            blackCredits = { BlackArtistCredits.NOT_LOADED },
        )
        d.seq.blackOnlyListLoaded = { false }     // blind: credits not loaded
        d.seq.setBlackOnlySession(true)
        SessionRestorer(d.store, d.seq).restore(snapshot().copy(positionMs = 83_000))
        d.h.settle()
        assertEquals(83_000L, d.seq.resumeOffsetMs)
        d.seq.skipNext(); d.h.settle()
        assertEquals("the blind skip is refused before the hold is spent", 83_000L, d.seq.resumeOffsetMs)
        assertTrue(d.seq.state.value.isHeldForResume)
        assertEquals(0, d.seq.state.value.index)
        assertEquals(emptyList<String>(), d.h.port.loadedIds)
    }
}
