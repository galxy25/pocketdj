package com.levi.pocketdj.data.collections

import com.levi.pocketdj.data.PdjJson
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** blackOnly rides Pocket and Playlist like cleanOnly: optional, hand-written on Playlist, no schema bump. */
class BlackOnlyCollectionsTest {
    @get:Rule val tmp = TemporaryFolder()
    private val json = PdjJson.lenient
    private val credits = BlackArtistCredits(setOf("Jill Scott"), loaded = true)

    private fun song(id: String, artist: String) = IndexSong(id = id, artist = artist, name = id)

    @Test
    fun playlistRoundTrips_bothSides() {
        val pl = Playlist(id = "pls_a", name = "L", sequences = emptyList(), blackOnly = true, createdAt = 1.0, updatedAt = 1.0)
        val text = CollectionsCodec.encode(json, CollectionsDocument(playlists = listOf(pl)))
        assertTrue(text.contains("\"blackOnly\":true"))
        assertEquals(true, CollectionsCodec.decode(json, text).playlists.single().blackOnly)
    }

    @Test
    fun pocketRoundTrips_andOffIsNeverWritten() {
        val on = Pocket(id = "pkt_a", name = "P", blackOnly = true, createdAt = 1.0, updatedAt = 1.0)
        val off = Pocket(id = "pkt_b", name = "Q", createdAt = 1.0, updatedAt = 1.0)
        val text = CollectionsCodec.encode(json, CollectionsDocument(pockets = listOf(on, off)))
        val back = CollectionsCodec.decode(json, text).pockets
        assertEquals(listOf(true, null), back.map { it.blackOnly })
        assertEquals(1, Regex("\"blackOnly\"").findAll(text).count())
    }

    @Test
    fun oldDocumentWithoutTheKeyDecodesToNull() {
        val old = """{"schemaVersion":7,"pockets":[{"id":"pkt_a","name":"P","createdAt":0,"updatedAt":0}],
            "playlists":[{"id":"pls_a","name":"L","sequences":[],"createdAt":0,"updatedAt":0}]}"""
        val doc = CollectionsCodec.decode(json, old)
        assertNull(doc.pockets.single().blackOnly)
        assertNull(doc.playlists.single().blackOnly)
    }

    @Test
    fun garbledFlagIsStrippedNotFatal() {
        val bad = """{"schemaVersion":7,"pockets":[{"id":"pkt_a","name":"P","blackOnly":"yes","createdAt":0,"updatedAt":0}],
            "playlists":[{"id":"pls_a","name":"L","sequences":[],"blackOnly":{"x":1},"createdAt":0,"updatedAt":0}]}"""
        val doc = CollectionsCodec.decode(json, bad)
        assertNull(doc.pockets.single().blackOnly)
        assertNull(doc.playlists.single().blackOnly)
        assertEquals("pkt_a", doc.pockets.single().id)
    }

    @Test
    fun exportRoundTripKeepsTheFlagOnStoreSetters() {
        val store = CollectionsStore(File(tmp.root, CollectionsStore.FILE_NAME), now = { 1_750_000_000_000.0 })
        val p = store.createPocket("P")
        store.setBlackOnlyForPocket(true, p.id)
        assertEquals(true, store.pocket(p.id)?.blackOnly)
        store.setBlackOnlyForPocket(false, p.id)
        assertNull(store.pocket(p.id)?.blackOnly)
    }

    @Test
    fun freezeDropsNonBlackSongsAndKeepsCues_andIsIdentityWhenOff() {
        val store = CollectionsStore(File(tmp.root, CollectionsStore.FILE_NAME), now = { 1_750_000_000_000.0 })
        val songs = mapOf("black" to song("black", "Jill Scott"), "other" to song("other", "Nobody"))
        val setlist = Setlist(
            tracks = listOf(
                SetlistTrack(songId = "black", lengthMs = 1000),
                SetlistTrack(songId = "", name = "cue", isText = true),
                SetlistTrack(songId = "other", lengthMs = 2000),
                SetlistTrack(songId = "ghost", lengthMs = 4000),
            ),
        )
        val out = store.freezeBlackOnly(setlist, true, songs, credits)
        assertEquals(listOf("black", ""), out.tracks.map { it.songId })
        assertEquals(out.tracks.sumOf { it.shownMs }, out.totalMs)
        assertEquals(setlist, store.freezeBlackOnly(setlist, false, songs, credits))
        // not loaded: every song row goes (never fails open), the cue stays
        assertEquals(listOf(""), store.freezeBlackOnly(setlist, true, songs, BlackArtistCredits.NOT_LOADED).tracks.map { it.songId })
    }

    @Test
    fun mergeImported_thatFlipsABlackOnlyFlag_firesTheHook_andAnIdenticalMergeDoesNot() {
        val store = CollectionsStore(file = File(tmp.root, CollectionsStore.FILE_NAME))
        var fired = 0
        store.onBlackOnlyFlagsChanged = { fired++ }
        val pk = Pocket(id = "pkt_m", name = "M", blackOnly = true, createdAt = 1.0, updatedAt = 1.0)
        store.mergeImported(pockets = listOf(pk))
        assertEquals(true, store.pockets.single().blackOnly)
        assertEquals("the merge changed the flag: the running set must hear about it", 1, fired)
        store.mergeImported(pockets = listOf(pk))
        assertEquals("an identical merge changes no flag", 1, fired)
    }
}
