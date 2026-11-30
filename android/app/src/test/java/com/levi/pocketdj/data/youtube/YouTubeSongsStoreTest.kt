package com.levi.pocketdj.data.youtube

import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** iOS YouTubeSongsStoreTests twin (docs/design/youtube-source.md) + the shared capability fixture. */
class YouTubeSongsStoreTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun store() = YouTubeSongsStore(File(tmp.root, YouTubeSongsStore.FILE_NAME))

    private fun entry(v: String, title: String = "Outta Time", at: Double = 0.0) = YouTubeSongsStore.SongEntry(
        videoId = v, title = title, artist = "Bryson Tiller", channel = "Bryson Tiller - Topic",
        thumb = "https://i.ytimg.com/vi/$v/mqdefault.jpg", durationMs = 224_000, addedAtMs = at, refreshedAtMs = at,
    )

    @Test fun ids() {
        assertEquals("yt_dQw4w9WgXcQ", YouTubeSongsStore.songId("dQw4w9WgXcQ"))
        assertEquals("dQw4w9WgXcQ", YouTubeSongsStore.videoIdFromSongId("yt_dQw4w9WgXcQ"))
        assertNull(YouTubeSongsStore.videoIdFromSongId("yt_short"))
        assertNull(YouTubeSongsStore.videoIdFromSongId("sng_dQw4w9WgXcQ"))
    }

    @Test fun addIsIdempotentPersistsAndNotifiesOnce() {
        val s = store()
        var changes = 0
        s.onChanged = { changes++ }
        val ids = s.add(listOf(entry("aaaaaaaaaa1"), entry("aaaaaaaaaa2"), entry("aaaaaaaaaa1"), entry("bad")))
        assertEquals(listOf("yt_aaaaaaaaaa1", "yt_aaaaaaaaaa2", "yt_aaaaaaaaaa1"), ids)
        s.add(listOf(entry("aaaaaaaaaa2")))
        assertEquals(listOf("aaaaaaaaaa1", "aaaaaaaaaa2"), s.songs().map { it.videoId })
        assertEquals(1, changes)
        assertEquals(listOf("aaaaaaaaaa1", "aaaaaaaaaa2"), store().songs().map { it.videoId })
    }

    @Test fun catalogSynthesis() {
        val e = entry("aaaaaaaaaa1")
        val song = YouTubeSongsStore.indexSong(e)
        assertEquals("yt_aaaaaaaaaa1", song.id)
        assertEquals("ytalb_aaaaaaaaaa1", song.albumId)
        assertEquals(224_000L, song.length)
        assertEquals("https://www.youtube.com/watch?v=aaaaaaaaaa1", song.youtubeUrl)
        val album = YouTubeSongsStore.indexAlbum(e)
        assertEquals(listOf("yt_aaaaaaaaaa1"), album.trackList)
        assertEquals(e.thumb, album.coverArt)
        val docs = store().also { it.add(listOf(e)) }.syntheticDocumentsIfAny()
        assertEquals("YouTube", docs.single().manifest.sourceName)
        assertTrue(store().also { it.clear() }.syntheticDocumentsIfAny().isEmpty())
    }

    @Test fun staleAfterThirtyDaysAndRefreshKeepsAddTime() {
        val s = store()
        s.add(listOf(entry("aaaaaaaaaa1")))
        val day = 86_400_000.0
        assertTrue(s.staleEntries(29 * day).isEmpty())
        assertEquals(listOf("aaaaaaaaaa1"), s.staleEntries(31 * day).map { it.videoId })
        s.refreshed("aaaaaaaaaa1", "Outta Time (feat. Drake)", "Bryson Tiller", null, 31 * day)
        assertTrue(s.staleEntries(32 * day).isEmpty())
        assertEquals(0.0, s.songs()[0].addedAtMs, 0.0)
        assertEquals("Outta Time (feat. Drake)", s.songs()[0].title)
    }

    @Test fun readsTheIosDocumentShape() {
        val f = File(tmp.root, YouTubeSongsStore.FILE_NAME)
        f.writeText("""{"schemaVersion":1,"songs":[{"videoId":"aaaaaaaaaa1","title":"T","artist":"A","addedAtMs":5,"refreshedAtMs":5,"future":true}]}""")
        assertEquals("T", YouTubeSongsStore(f).songs().single().title)
    }

    @Test fun removeTakesSongIds() {
        val s = store()
        s.add(listOf(entry("aaaaaaaaaa1"), entry("aaaaaaaaaa2")))
        s.remove(listOf("yt_aaaaaaaaaa1", "sng_other"))
        assertEquals(listOf("aaaaaaaaaa2"), s.songs().map { it.videoId })
    }

    @Test fun capabilitiesMatchSharedFixture() {
        val f = File("../../docs/design/fixtures/youtube-capabilities.json")
        assertTrue("fixture at ${f.absolutePath}", f.exists())
        val root = Json.parseToJsonElement(f.readText()).jsonObject
        assertEquals(
            root["capabilities"]!!.jsonArray.map { it.jsonPrimitive.content }.toSet(),
            PlaybackCapability.entries.map { it.key }.toSet(),
        )
        for (c in root["cases"]!!.jsonArray) {
            val o = c.jsonObject
            val id = o["songId"]!!.jsonPrimitive.content
            assertEquals(id, o["allowed"]!!.jsonArray.map { it.jsonPrimitive.content }.toSet(),
                PlaybackCapabilities.allowed(id).map { it.key }.toSet())
        }
        assertNotNull(PlaybackCapabilities.reason(PlaybackCapability.CAR_PLAY, "yt_dQw4w9WgXcQ"))
        assertNull(PlaybackCapabilities.reason(PlaybackCapability.CAR_PLAY, "sng_1"))
    }
}

/** iOS YouTubeSearch twins: server reply decoding and link parsing. */
class YouTubeSearchTest {
    @Test fun decodeResultsAndFallback() {
        val body = """{"results":[{"videoId":"aaaaaaaaaa1","title":"T","artist":"A","channel":"A - Topic","thumb":"x","durationS":224},{"videoId":"bad","title":"x","artist":"y"}],"cached":true}"""
        val r = YouTubeSearch.decode(200, body) as YouTubeSearch.Outcome.Results
        assertEquals(listOf("aaaaaaaaaa1"), r.videos.map { it.videoId })
        assertEquals(224, r.videos[0].durationS)
        assertEquals(YouTubeSearch.Outcome.WebFallback, YouTubeSearch.decode(429, """{"fallback":"web"}"""))
        assertEquals(YouTubeSearch.Outcome.WebFallback, YouTubeSearch.decode(200, "not json"))
    }

    @Test fun linkParsing() {
        assertEquals("dQw4w9WgXcQ", YouTubeSearch.videoIdFromLink("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=30"))
        assertEquals("dQw4w9WgXcQ", YouTubeSearch.videoIdFromLink("youtu.be/dQw4w9WgXcQ"))
        assertEquals("dQw4w9WgXcQ", YouTubeSearch.videoIdFromLink("https://music.youtube.com/watch?v=dQw4w9WgXcQ&list=RD"))
        assertEquals("dQw4w9WgXcQ", YouTubeSearch.videoIdFromLink("https://www.youtube.com/shorts/dQw4w9WgXcQ"))
        assertNull(YouTubeSearch.videoIdFromLink("https://example.com/watch?v=dQw4w9WgXcQ"))
        assertNull(YouTubeSearch.videoIdFromLink("outta time"))
        assertEquals("Bryson Tiller", YouTubeSearch.artistFromChannel("Bryson Tiller - Topic"))
    }
}

class YouTubeMatcherTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun asksOnceRemembersMissesForAWeekAndPrefersTheRowsLink() = kotlinx.coroutines.runBlocking {
        var calls = 0
        var reply: Pair<Int, String>? = 200 to """{"video":{"videoId":"bbbbbbbbbb2"},"cached":false}"""
        var clock = 1_000.0
        val file = File(tmp.root, "m.json")
        val m = YouTubeMatcher(file, base = { "https://x.test" }, deviceId = { "d" }, fetch = { _, _ -> calls++; reply }, now = { clock })
        assertEquals("bbbbbbbbbb2", m.videoId("sng_m", "Band", "Song", 200_000L, null))
        assertEquals("bbbbbbbbbb2", m.videoId("sng_m", "Band", "Song", 200_000L, null))
        assertEquals(1, calls)
        // persisted across instances
        val m2 = YouTubeMatcher(file, base = { "https://x.test" }, deviceId = { "d" }, fetch = { _, _ -> calls++; reply }, now = { clock })
        assertEquals("bbbbbbbbbb2", m2.cachedVideoId("sng_m"))

        reply = 429 to ""
        assertNull(m.videoId("sng_n", "Nobody", "Rare", null, null)); assertEquals(2, calls)
        reply = 200 to """{"video":null}"""
        assertNull(m.videoId("sng_n", "Nobody", "Rare", null, null))
        assertNull(m.videoId("sng_n", "Nobody", "Rare", null, null)); assertEquals(3, calls)
        clock += YouTubeMatcher.MISS_RETRY_MS + 1
        m.videoId("sng_n", "Nobody", "Rare", null, null); assertEquals(4, calls)

        assertEquals("ccccccccc33", m.videoId("sng_l", "A", "L", null, "https://youtu.be/ccccccccc33")); assertEquals(4, calls)
    }

    @Test fun decodeRejectsJunk() {
        assertNull(YouTubeMatcher.decode("""{"video":{"videoId":"../etc"}}"""))
        assertNull(YouTubeMatcher.decode("nope"))
        assertEquals("dQw4w9WgXcQ", YouTubeMatcher.decode("""{"video":{"videoId":"dQw4w9WgXcQ"}}"""))
    }

    @Test fun matchRungIsLastAndSkipsYouTubeRowsAndDisabled() = kotlinx.coroutines.runBlocking {
        val ctx = com.levi.pocketdj.playback.sequencer.ResolveContext(
            mode = com.levi.pocketdj.playback.PlaybackMode.values().first(), ripServerConfigured = false, ripStartsNow = false)
        var on = true
        val r = com.levi.pocketdj.playback.sequencer.YouTubeMatchResolver({ on }, { "dQw4w9WgXcQ" })
        assertTrue(com.levi.pocketdj.playback.sequencer.Rung.YOUTUBE_MATCH.order > com.levi.pocketdj.playback.sequencer.Rung.RIP_ON_DEMAND.order)
        assertEquals(com.levi.pocketdj.playback.sequencer.YouTubeSource("sng_1", "dQw4w9WgXcQ"),
            r.resolve(com.levi.pocketdj.playback.sequencer.QueueItem("sng_1"), ctx))
        assertNull(r.resolve(com.levi.pocketdj.playback.sequencer.QueueItem("yt_dQw4w9WgXcQ"), ctx))
        on = false
        assertNull(r.resolve(com.levi.pocketdj.playback.sequencer.QueueItem("sng_1"), ctx))
    }
}

class YouTubeMusicHandOffTest {
    @Test fun linkOnlyForRealVideoIds() {
        assertEquals("https://music.youtube.com/watch?v=dQw4w9WgXcQ", com.levi.pocketdj.playback.youtube.YouTubeEngine.youTubeMusicUrl("dQw4w9WgXcQ"))
        assertNull(com.levi.pocketdj.playback.youtube.YouTubeEngine.youTubeMusicUrl("x'); alert(1"))
    }
}

class YouTubeLibraryTest {
    @Test fun writeBackPushesOnlySongsAddedHere() {
        val a = "dQw4w9WgXcQ"; val b = "9bZkp7q19f0"; val c = "kJQP7kiw5Fk"; val d = "JGwWNGJdvx8"
        val local = listOf(a, b, c, d, b).map(YouTubeSongsStore::songId) + "am_123"
        // a is on YouTube; b was synced before and removed on YouTube (stays removed); c and d are new here.
        assertEquals(listOf(c, d), YouTubeLibrary.toPush(local, setOf(a), setOf(a, b)))
    }
    @Test fun pushRequestShapes() {
        val (u1, b1) = YouTubeLibrary.pushRequest("dQw4w9WgXcQ", "PL1")
        assertEquals("https://www.googleapis.com/youtube/v3/playlistItems?part=snippet", u1)
        assertEquals("""{"snippet":{"playlistId":"PL1","resourceId":{"kind":"youtube#video","videoId":"dQw4w9WgXcQ"}}}""", b1)
        val (u2, b2) = YouTubeLibrary.pushRequest("dQw4w9WgXcQ", "LM")
        assertEquals("https://www.googleapis.com/youtube/v3/videos/rate?id=dQw4w9WgXcQ&rating=like", u2)
        assertEquals(null, b2)
    }
    @Test fun decodesPlaylistsAndItemsSkippingDeletedVideos() {
        val (pls, next) = YouTubeLibrary.decodePlaylists("""{"nextPageToken":"N","items":[{"id":"PL1","snippet":{"title":"Road trip"}}]}""")!!
        assertEquals(listOf(YouTubeLibrary.RemotePlaylist("PL1", "Road trip")), pls); assertEquals("N", next)
        val (items, n2) = YouTubeLibrary.decodeItems("""{"items":[
          {"snippet":{"title":"Ivy","videoOwnerChannelTitle":"Frank Ocean - Topic","thumbnails":{"medium":{"url":"https://i.ytimg.com/vi/AE005nZeF-A/mqdefault.jpg"}}},"contentDetails":{"videoId":"AE005nZeF-A"}},
          {"snippet":{"title":"Deleted video"},"contentDetails":{"videoId":"zzzzzzzzzzz"}}]}""")!!
        assertEquals(listOf("AE005nZeF-A"), items.map { it.videoId }); assertNull(n2)
        assertEquals("Frank Ocean", items[0].entry(1.0).artist)
    }

    @Test fun importPagesLikedMusicFallsBackToLikedVideosAndReimportsInPlace() = kotlinx.coroutines.runBlocking {
        val tmp = java.nio.file.Files.createTempDirectory("ytlib").toFile()
        val songs = YouTubeSongsStore(File(tmp, "yt.json"))
        val collections = com.levi.pocketdj.data.collections.CollectionsStore(File(tmp, "c.json"))
        fun item(v: String) = """{"snippet":{"title":"T$v","videoOwnerChannelTitle":"A - Topic"},"contentDetails":{"videoId":"$v"}}"""
        var extra = false
        val get: suspend (String, Map<String, String>, String) -> Pair<Int, String> = { path, q, _ ->
            when {
                path == "playlistItems" && q["playlistId"] == "LM" -> 404 to ""
                path == "playlistItems" && q["playlistId"] == "LL" -> 200 to """{"items":[${item("aaaaaaaaaa1")}]}"""
                path == "playlists" -> 200 to """{"items":[{"id":"PL1","snippet":{"title":"Mix"}}]}"""
                path == "playlistItems" && q["pageToken"] == null -> 200 to """{"nextPageToken":"p2","items":[${item("bbbbbbbbbb2")}]}"""
                else -> 200 to """{"items":[${item("ccccccccc33")}${if (extra) "," + item("ddddddddd44") else ""}]}"""
            }
        }
        val links = File(tmp, YouTubeLibrary.LINKS_FILE)
        val r = YouTubeLibrary.importAll("t", songs, collections, links, get)
        assertEquals(YouTubeLibrary.Summary(2, 3), r)
        val mix = collections.playlists.first { it.name == "Mix" }
        assertTrue(collections.playlists.any { it.name == YouTubeLibrary.LIKED_MUSIC_TITLE })
        extra = true
        YouTubeLibrary.importAll("t", songs, collections, links, get)
        assertEquals("re-import updates, never duplicates", 1, collections.playlists.count { it.name == "Mix" })
        assertTrue(collections.playlist(mix.id)!!.toString().contains("yt_ddddddddd44"))
    }
}

class YouTubeRefresherTest {
    @Test fun refreshesStaleAndBlanksGoneVideos() = kotlinx.coroutines.runBlocking {
        val file = java.io.File.createTempFile("yt-refresh", ".json").also { it.delete(); it.deleteOnExit() }
        val store = YouTubeSongsStore(file)
        val now = YouTubeSongsStore.REFRESH_AFTER_MS + 10
        fun e(v: String, at: Double) = YouTubeSongsStore.SongEntry(v, "Old", "Old", thumb = "t", refreshedAtMs = at)
        store.add(listOf(e("dQw4w9WgXcQ", 0.0), e("9bZkp7q19f0", 0.0), e("kJQP7kiw5Fk", now)))
        val n = YouTubeRefresher.run(store, nowMs = now) { url ->
            if ("9bZkp7q19f0" in url) 404 to ""
            else 200 to """{"title":"New Title","author_name":"Artist - Topic","thumbnail_url":"https://i.ytimg.com/x.jpg"}"""
        }
        assertEquals(2, n)
        val by = store.songs().associateBy { it.videoId }
        assertEquals("New Title", by["dQw4w9WgXcQ"]?.title)
        assertEquals("Artist", by["dQw4w9WgXcQ"]?.artist)
        assertEquals(YouTubeRefresher.UNAVAILABLE_TITLE, by["9bZkp7q19f0"]?.title)
        assertEquals(null, by["9bZkp7q19f0"]?.thumb)
        assertEquals("Old", by["kJQP7kiw5Fk"]?.title)
        assertEquals(YouTubeRefresher.Outcome.Unknown, YouTubeRefresher.outcome(500, ""))
    }
}
