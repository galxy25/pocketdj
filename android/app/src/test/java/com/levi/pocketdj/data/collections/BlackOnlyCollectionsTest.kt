package com.levi.pocketdj.data.collections

import com.levi.pocketdj.data.PdjJson
import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
    fun savedTakeKeepsEverySong_andFollowsTheParentFlagAtPlay_untilTheCreditLands() {
        val store = CollectionsStore(File(tmp.root, CollectionsStore.FILE_NAME), now = { 1_750_000_000_000.0 })
        var creds = BlackArtistCredits(setOf("Jill Scott"), loaded = true)
        store.blackCreditsProvider = { creds }
        val songs = listOf(song("sng_b1", "Jill Scott"), song("sng_b2", "Kendrick Lamar & SZA"), song("sng_w2", "Cobalt"))
        store.catalogProvider = {
            com.levi.pocketdj.data.catalog.MergedCatalog.merge(listOf(
                com.levi.pocketdj.data.catalog.IndexJson(
                    manifest = com.levi.pocketdj.data.catalog.IndexManifest(sourceName = "Black Crate"),
                    songs = songs,
                ),
            ))
        }
        val pl = store.createPlaylist("Take Gate")
        for (id in listOf("sng_b1", "sng_b2", "sng_w2")) store.addSongToPlaylist(id, pl.id)
        store.setBlackOnlyForPlaylist(true, pl.id)

        // Nothing is dropped at save: a song the list confirms later must come back on the next Play.
        val take = store.realize(pl.id, seed = "take-gate")!!
        assertEquals(listOf("sng_b1", "sng_b2", "sng_w2"), take.tracks.map { it.songId })

        // The take resolves to its parent playlist's flag: the unconfirmed collab and the non-black Cobalt are gated.
        assertTrue(store.isBlackOnlySource(take.id))
        assertEquals(listOf("sng_b1"), store.playableIdsForSetlist(take.id))

        // The list confirms the collab: it passes; the non-black song stays gated.
        creds = BlackArtistCredits(setOf("Jill Scott", "Kendrick Lamar & SZA"), loaded = true)
        assertEquals(listOf("sng_b1", "sng_b2"), store.playableIdsForSetlist(take.id))

        // Flag off on the parent: the take is no longer gated by it.
        store.setBlackOnlyForPlaylist(false, pl.id)
        assertFalse(store.isBlackOnlySource(take.id))
        assertEquals(listOf("sng_b1", "sng_b2", "sng_w2"), store.playableIdsForSetlist(take.id))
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
