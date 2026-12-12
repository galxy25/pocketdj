package com.levi.pocketdj.data.edition

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackOnlyGate.Verdict
import com.levi.pocketdj.playback.sequencer.BLACK_ONLY_NOT_LOADED_NOTICE
import com.levi.pocketdj.playback.sequencer.BLACK_ONLY_SKIP_NOTICE
import org.junit.Assert.assertEquals
import org.junit.Test

/** The entry points outside the sequencer: a single ▶, the album queue and a jukebox stream (fail-closed). */
class BlackOnlyGateTest {
    private val loaded = BlackArtistCredits(setOf("Jill Scott"), loaded = true)
    private fun song(artist: String) = IndexSong(id = "s", artist = artist, name = "s")

    @Test
    fun single_sessionOffAllowsEverything_onRefusesNonBlackAndUnknown() {
        assertEquals(Verdict.Allow, BlackOnlyGate.single(false, song("Nobody"), loaded))
        assertEquals(Verdict.Allow, BlackOnlyGate.single(true, song("Jill Scott"), loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE), BlackOnlyGate.single(true, song("Nobody"), loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE), BlackOnlyGate.single(true, null, loaded))
    }

    @Test
    fun single_notLoadedUsesTheDistinctNotice() {
        assertEquals(Verdict.Refuse(BLACK_ONLY_NOT_LOADED_NOTICE), BlackOnlyGate.single(true, song("Jill Scott"), BlackArtistCredits.NOT_LOADED))
    }

    @Test
    fun albumQueue_keepsOnlyBlackRows_andNothingWhileUnloaded() {
        val rows = listOf("Jill Scott" to 1, "Nobody" to 2, "Jill Scott" to 3)
        val songOf: (Pair<String, Int>) -> IndexSong? = { song(it.first) }
        assertEquals(rows, BlackOnlyGate.filterAlbum(false, rows, songOf, loaded))
        assertEquals(listOf(rows[0], rows[2]), BlackOnlyGate.filterAlbum(true, rows, songOf, loaded))
        assertEquals(emptyList<Pair<String, Int>>(), BlackOnlyGate.filterAlbum(true, rows, songOf, BlackArtistCredits.NOT_LOADED))
    }

    @Test
    fun stream_noArtistIsRefused_andOnlyAnExactCreditPlays() {
        assertEquals(Verdict.Allow, BlackOnlyGate.stream(false, null, loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE), BlackOnlyGate.stream(true, null, loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE), BlackOnlyGate.stream(true, "  ", loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE), BlackOnlyGate.stream(true, "Nobody", loaded))
        assertEquals(Verdict.Allow, BlackOnlyGate.stream(true, "Jill Scott", loaded))
        assertEquals(Verdict.Refuse(BLACK_ONLY_NOT_LOADED_NOTICE), BlackOnlyGate.stream(true, "Jill Scott", BlackArtistCredits.NOT_LOADED))
    }

    @Test
    fun lockedRowsGetTheBlackVerdictAlone() {
        val songs = mapOf("sng_black" to IndexSong(id = "sng_black", artist = "Jill Scott", name = "b"),
            "sng_other" to IndexSong(id = "sng_other", artist = "Nobody", name = "o"))
        val d = PolicyEditionDecider({ null }, { songs[it] }, { false }, blackCredits = { loaded })
        assertEquals(false, d.blackSkip(com.levi.pocketdj.playback.sequencer.QueueItem("sng_black", editionLocked = true)).blackOnlySkip)
        assertEquals(true, d.blackSkip(com.levi.pocketdj.playback.sequencer.QueueItem("sng_other", editionLocked = true)).blackOnlySkip)
        // a decider that cannot check a credit is fail-closed
        assertEquals(true, com.levi.pocketdj.playback.sequencer.EditionDecider.Unchanged.blackSkip(com.levi.pocketdj.playback.sequencer.QueueItem("x")).blackOnlySkip)
    }
}
