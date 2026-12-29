package com.levi.pocketdj.data.edition

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.playback.sequencer.QueueItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** docs/design/black-artists-only.md: the rule is positive-only (exact credit match), never fails open. */
class BlackOnlyTest {
    private val loaded = BlackArtistCredits(setOf("Jill Scott", "Kendrick Lamar & SZA"), loaded = true)
    private fun song(id: String, artist: String) = IndexSong(id = id, artist = artist, name = id)

    @Test
    fun threeStates_blackPlays_absentIsSkipped_notLoadedIsSkipped() {
        val black = song("a", "Jill Scott")
        val absent = song("b", "Some Other Artist")
        assertFalse(BlackOnly.isSkipped(black, loaded))
        assertTrue(BlackOnly.isSkipped(absent, loaded))
        assertTrue(BlackOnly.isSkipped(black, BlackArtistCredits.NOT_LOADED))
        assertTrue(BlackOnly.isSkipped(absent, BlackArtistCredits.NOT_LOADED))
    }

    @Test
    fun unknownSongIsSkipped() {
        assertTrue(BlackOnly.isSkipped(null, loaded))
        assertEquals(listOf("a"), BlackOnly.filter(listOf("a", "ghost"), mapOf("a" to song("a", "Jill Scott")), loaded))
    }

    @Test
    fun collabCreditMatchesExactlyAndOnlyTheDataFileDecides() {
        assertFalse(BlackOnly.isSkipped(song("c", "Kendrick Lamar & SZA"), loaded))
        // no client-side normalization: case, spacing and a feat. suffix are different strings
        assertTrue(BlackOnly.isSkipped(song("d", "kendrick lamar & sza"), loaded))
        assertTrue(BlackOnly.isSkipped(song("e", "Kendrick Lamar & SZA feat. Someone"), loaded))
    }

    @Test
    fun decodesTheCreditsDocument_andRejectsGarbage() {
        val doc = """{"schema":1,"generatedAt":"2026-12-12T00:00:00Z","source":"y","rule":"z","credits":["Jill Scott","Kendrick Lamar & SZA"]}"""
        assertEquals(setOf("Jill Scott", "Kendrick Lamar & SZA"), BlackOnly.decode(doc.toByteArray()))
        assertEquals("2026-12-12T00:00:00Z", BlackOnly.decodeDocument(doc.toByteArray())?.generatedAt)
        assertNull(BlackOnly.decode("<html>not json</html>".toByteArray()))
        assertNull(BlackOnly.decode("[]".toByteArray()))
    }

    @Test
    fun rejectsAnEmptyListAnAllBlankListAndAnyNonStringEntry() {
        assertNull(BlackOnly.decode("""{"credits":[]}""".toByteArray()))
        assertNull(BlackOnly.decode("""{"credits":["", "  "]}""".toByteArray()))
        // One non-string entry poisons the whole document: a half-read list is never installed.
        assertNull(BlackOnly.decode("""{"credits":["Jill Scott",3]}""".toByteArray()))
        assertNull(BlackOnly.decode("""{"credits":["Jill Scott",null]}""".toByteArray()))
        assertNull(BlackOnly.decode("""{"credits":"Jill Scott"}""".toByteArray()))
    }

    @Test
    fun decider_blackDropsFirst_andBothFiltersTogetherMustPass() {
        val explicitNoClean = IndexSong(id = "sng_x", artist = "Jill Scott", name = "x", explicit = true, appleMusicId = "1")
        val explicitBlack = IndexSong(id = "sng_y", artist = "Jill Scott", name = "y", explicit = true, appleMusicId = "1", appleMusicIdClean = "2")
        val notBlack = IndexSong(id = "sng_z", artist = "Nobody", name = "z", explicit = false)
        val songs = mapOf("sng_x" to explicitNoClean, "sng_y" to explicitBlack, "sng_z" to notBlack)
        val d = PolicyEditionDecider({ null }, { songs[it] }, { false }, blackCredits = { loaded })

        // black-only alone: non-black dropped, black kept
        assertTrue(d.decide(QueueItem("sng_z"), cleanOnly = false, blackOnly = true).blackOnlySkip)
        assertFalse(d.decide(QueueItem("sng_x"), cleanOnly = false, blackOnly = true).blackOnlySkip)
        // off: nothing dropped
        assertFalse(d.decide(QueueItem("sng_z"), cleanOnly = false, blackOnly = false).blackOnlySkip)
        // both: black passes black-only, but explicit with no clean cut still skips on clean-only
        val both = d.decide(QueueItem("sng_x"), cleanOnly = true, blackOnly = true)
        assertFalse(both.blackOnlySkip)
        assertTrue(both.cleanOnlySkip)
        // both: the clean edition is substituted for the black explicit song
        val sub = d.decide(QueueItem("sng_y"), cleanOnly = true, blackOnly = true)
        assertFalse(sub.skipped)
        assertEquals("clean", sub.variant)
        // both: a non-black clean song is dropped by black-only, never edition-stamped
        assertTrue(d.decide(QueueItem("sng_z"), cleanOnly = true, blackOnly = true).skipped)
    }

    @Test
    fun decider_notLoadedSkipsEverythingUnderTheSwitch() {
        val black = IndexSong(id = "sng_b", artist = "Jill Scott", name = "b")
        val d = PolicyEditionDecider({ null }, { black }, { false }, blackCredits = { BlackArtistCredits.NOT_LOADED })
        assertTrue(d.decide(QueueItem("sng_b"), false, true).blackOnlySkip)
    }
}
