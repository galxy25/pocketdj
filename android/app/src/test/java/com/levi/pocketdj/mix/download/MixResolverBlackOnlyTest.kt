package com.levi.pocketdj.mix.download

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.edition.BlackArtistCredits
import com.levi.pocketdj.mix.model.MixSource
import org.junit.Assert.assertEquals
import org.junit.Test

/** A black-only pocket/playlist mixes and downloads only eligible-black credits (loadables AND memberIds). */
class MixResolverBlackOnlyTest {
    private class Fake(val credits: BlackArtistCredits) : MixResolverSources {
        val songs = HashMap<String, IndexSong>()
        val pockets = HashMap<String, List<String>>()
        val black = HashSet<MixSource>()
        val disk = HashSet<String>()
        override fun pocketSongIds(pocketId: String) = pockets[pocketId].orEmpty()
        override fun playlistSongIds(playlistId: String) = emptyList<String>()
        override fun setlist(setlistId: String): com.levi.pocketdj.data.collections.Setlist? = null
        override fun song(songId: String) = songs[songId]
        override fun isOnDisk(songId: String) = songId in disk
        override fun songsById(): Map<String, IndexSong> = songs
        override fun blackOnly(source: MixSource) = source in black
        override fun blackCredits() = credits
        var session = false
        override fun blackOnlySession() = session
    }

    private fun Fake.add(id: String, artist: String) {
        songs[id] = IndexSong(id = id, artist = artist, name = id)
        disk += id
    }

    @Test
    fun loadablesAndMemberIds_dropNonBlack_whenTheFlagIsOn() {
        val f = Fake(BlackArtistCredits(setOf("Jill Scott"), loaded = true))
        f.add("a", "Jill Scott"); f.add("x", "Nobody"); f.add("c", "Jill Scott")
        val src = MixSource.Pocket("p")
        f.pockets["p"] = listOf("a", "x", "c")
        assertEquals(listOf("a", "x", "c"), MixResolver(f).loadables(src).map { it.songId })
        assertEquals(listOf("a", "x", "c"), MixResolver(f).memberIds(src))
        f.black += src
        assertEquals(listOf("a", "c"), MixResolver(f).loadables(src).map { it.songId })
        assertEquals(listOf("a", "c"), MixResolver(f).memberIds(src))
    }

    @Test
    fun notLoadedCreditsDropEverything_underTheFlag() {
        val f = Fake(BlackArtistCredits.NOT_LOADED)
        f.add("a", "Jill Scott")
        f.pockets["p"] = listOf("a")
        f.black += MixSource.Pocket("p")
        assertEquals(emptyList<String>(), MixResolver(f).loadables(MixSource.Pocket("p")).map { it.songId })
        assertEquals(emptyList<String>(), MixResolver(f).memberIds(MixSource.Pocket("p")))
    }

    @Test
    fun sessionSwitch_narrowsAMixLikeTheSequencer_andOffHasNoEffect() {
        val f = Fake(BlackArtistCredits(setOf("Jill Scott"), loaded = true))
        f.add("a", "Jill Scott"); f.add("x", "Nobody"); f.add("c", "Jill Scott")
        val src = MixSource.Pocket("p")
        f.pockets["p"] = listOf("a", "x", "c")
        assertEquals(listOf("a", "x", "c"), MixResolver(f).loadables(src).map { it.songId })
        f.session = true
        assertEquals("switch ON narrows a collection with no flag of its own", listOf("a", "c"),
            MixResolver(f).loadables(src).map { it.songId })
        assertEquals(listOf("a", "c"), MixResolver(f).memberIds(src))
        f.session = false
        assertEquals("switch OFF: no effect, never an inverse", listOf("a", "x", "c"), MixResolver(f).loadables(src).map { it.songId })
    }

    @Test
    fun sessionSwitch_withNotLoadedCredits_keepsNothing() {
        val f = Fake(BlackArtistCredits.NOT_LOADED)
        f.add("a", "Jill Scott")
        f.pockets["p"] = listOf("a")
        f.session = true
        assertEquals(emptyList<String>(), MixResolver(f).loadables(MixSource.Pocket("p")).map { it.songId })
    }
}
