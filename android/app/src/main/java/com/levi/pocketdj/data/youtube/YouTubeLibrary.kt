package com.levi.pocketdj.data.youtube

import com.levi.pocketdj.data.collections.AddTarget
import com.levi.pocketdj.data.collections.CollectionsStore
import java.io.File
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * The signed-in person's YouTube library (iOS `YouTubeLibrary`, docs/design/youtube-source.md phase 6 / 6b.1): their
 * playlists (YouTube Music's included) and Liked Music ("LM", else liked videos "LL"), each landing as a PocketDJ
 * playlist of `yt_` songs. Re-imports update the same playlist (append-only). 1 quota unit per 50 items.
 */
object YouTubeLibrary {
    data class RemotePlaylist(val id: String, val title: String)
    data class Item(val videoId: String, val title: String, val channel: String, val thumb: String) {
        fun entry(nowMs: Double) = YouTubeSongsStore.SongEntry(
            videoId = videoId, title = title, artist = YouTubeSearch.artistFromChannel(channel), channel = channel,
            thumb = thumb, addedAtMs = nowMs, refreshedAtMs = nowMs,
        )
    }
    data class Summary(val playlists: Int, val songs: Int)

    const val LIKED_MUSIC_TITLE = "Liked Music (YouTube)"
    const val LINKS_FILE = "youtube-playlist-links.json"

    private val JSON = Json { ignoreUnknownKeys = true }
    private val LINKS = MapSerializer(String.serializer(), String.serializer())

    @Serializable private data class PlS(val title: String = "")
    @Serializable private data class Pl(val id: String, val snippet: PlS = PlS())
    @Serializable private data class PlPage(val items: List<Pl> = emptyList(), val nextPageToken: String? = null)
    @Serializable private data class Th(val url: String = "")
    @Serializable private data class ItS(val title: String = "", val videoOwnerChannelTitle: String? = null, val thumbnails: Map<String, Th> = emptyMap())
    @Serializable private data class ItC(val videoId: String = "")
    @Serializable private data class It(val snippet: ItS = ItS(), val contentDetails: ItC = ItC())
    @Serializable private data class ItPage(val items: List<It> = emptyList(), val nextPageToken: String? = null)

    fun decodePlaylists(body: String): Pair<List<RemotePlaylist>, String?>? = runCatching {
        JSON.decodeFromString(PlPage.serializer(), body).let { p -> p.items.map { RemotePlaylist(it.id, it.snippet.title) } to p.nextPageToken }
    }.getOrNull()

    /** Deleted and private videos (no owner channel) are skipped. */
    fun decodeItems(body: String): Pair<List<Item>, String?>? = runCatching {
        JSON.decodeFromString(ItPage.serializer(), body).let { p ->
            p.items.mapNotNull { i ->
                val ch = i.snippet.videoOwnerChannelTitle ?: return@mapNotNull null
                val vid = i.contentDetails.videoId.takeIf(YouTubeSongsStore::isVideoId) ?: return@mapNotNull null
                val thumb = i.snippet.thumbnails["medium"]?.url ?: i.snippet.thumbnails["default"]?.url ?: "https://i.ytimg.com/vi/$vid/mqdefault.jpg"
                Item(vid, i.snippet.title, ch, thumb)
            } to p.nextPageToken
        }
    }.getOrNull()

    class HttpError(val status: Int) : Exception("YouTube $status")

    private val http by lazy { OkHttpClient.Builder().callTimeout(20, TimeUnit.SECONDS).build() }

    /** GET [path] with a bearer token -> (status, body). */
    suspend fun httpGet(path: String, query: Map<String, String>, token: String): Pair<Int, String> = withContext(Dispatchers.IO) {
        val url = ("https://www.googleapis.com/youtube/v3/$path").toHttpUrl().newBuilder()
            .apply { query.forEach { (k, v) -> addQueryParameter(k, v) } }.build()
        http.newCall(Request.Builder().url(url).header("Authorization", "Bearer $token").build()).execute()
            .use { it.code to (it.body?.string() ?: "") }
    }

    suspend fun playlists(token: String, get: suspend (String, Map<String, String>, String) -> Pair<Int, String> = ::httpGet): List<RemotePlaylist> {
        val out = mutableListOf<RemotePlaylist>(); var page: String? = null
        do {
            val q = mutableMapOf("part" to "snippet", "mine" to "true", "maxResults" to "50").apply { page?.let { put("pageToken", it) } }
            val (s, b) = get("playlists", q, token); if (s != 200) throw HttpError(s)
            val (items, next) = decodePlaylists(b) ?: throw HttpError(-1)
            out += items; page = next
        } while (page != null && out.size < 1000)
        return out
    }

    suspend fun items(playlistId: String, token: String, get: suspend (String, Map<String, String>, String) -> Pair<Int, String> = ::httpGet): List<Item> {
        val out = mutableListOf<Item>(); var page: String? = null
        do {
            val q = mutableMapOf("part" to "snippet,contentDetails", "playlistId" to playlistId, "maxResults" to "50").apply { page?.let { put("pageToken", it) } }
            val (s, b) = get("playlistItems", q, token); if (s != 200) throw HttpError(s)
            val (items, next) = decodeItems(b) ?: throw HttpError(-1)
            out += items; page = next
        } while (page != null && out.size < 5000)
        return out
    }

    suspend fun importAll(
        token: String,
        songs: YouTubeSongsStore,
        collections: CollectionsStore,
        linksFile: File?,
        get: suspend (String, Map<String, String>, String) -> Pair<Int, String> = ::httpGet,
        progress: (String) -> Unit = {},
    ): Summary {
        val links = linksFile?.takeIf { it.exists() }?.let { runCatching { JSON.decodeFromString(LINKS, it.readText()).toMutableMap() }.getOrNull() } ?: mutableMapOf()
        var playlists = 0; var count = 0
        fun land(key: String, title: String, list: List<Item>) {
            if (list.isEmpty()) return
            val now = System.currentTimeMillis().toDouble()
            val ids = songs.add(list.map { it.entry(now) })
            val local = links[key]?.takeIf { collections.playlist(it) != null }
            if (local != null) collections.addSongs(ids, AddTarget(AddTarget.Kind.PLAYLIST, local))
            else links[key] = collections.createPlaylist(title, ids).id
            playlists++; count += ids.size
        }
        progress("Liked Music")
        var liked = runCatching { items("LM", token, get) }.getOrNull()
        if (liked.isNullOrEmpty()) liked = runCatching { items("LL", token, get) }.getOrNull()
        val sources = playlists(token, get)
        liked?.let { land("LM", LIKED_MUSIC_TITLE, it) }
        for (p in sources) { progress(p.title); land(p.id, p.title, items(p.id, token, get)) }
        linksFile?.let { f -> withContext(Dispatchers.IO) { runCatching { f.writeText(JSON.encodeToString(LINKS, links)) } } }
        return Summary(playlists, count)
    }
}
