package com.levi.pocketdj.data.youtube

import android.net.Uri
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject

/**
 * YouTube search (iOS `YouTubeSearch`, docs/design/youtube-source.md): our `youtube-search` Lambda first; when it is
 * unavailable, over quota or not configured, [Outcome.WebFallback] tells the UI to open YouTube's own search page.
 * Pasted links resolve through the keyless oEmbed endpoint.
 */
object YouTubeSearch {
    @Serializable
    data class Video(
        val videoId: String,
        val title: String,
        val artist: String,
        val channel: String = "",
        val thumb: String = "",
        val durationS: Int? = null,
    ) {
        fun entry(nowMs: Double) = YouTubeSongsStore.SongEntry(
            videoId = videoId, title = title, artist = artist, channel = channel, thumb = thumb,
            durationMs = durationS?.let { it * 1000L }, addedAtMs = nowMs, refreshedAtMs = nowMs,
        )
    }

    @Serializable private data class Reply(val results: List<Video>)
    private val JSON = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }

    sealed interface Outcome { data class Results(val videos: List<Video>) : Outcome; data object WebFallback : Outcome }

    private val http by lazy { OkHttpClient.Builder().callTimeout(15, TimeUnit.SECONDS).build() }

    /** Pure: server reply -> outcome. 200 with results -> results; anything else -> the web fallback. */
    fun decode(status: Int, body: String?): Outcome {
        if (status != 200 || body == null) return Outcome.WebFallback
        // kotlinx.serialization, not org.json: pure (org.json is a stub in JVM unit tests).
        return runCatching {
            Outcome.Results(JSON.decodeFromString(Reply.serializer(), body).results.filter { YouTubeSongsStore.isVideoId(it.videoId) })
        }.getOrDefault(Outcome.WebFallback)
    }

    /** [songsFirst] (YouTube Music subscribers): the server lists "Artist - Topic" tracks, then official channels, first. */
    suspend fun search(q: String, base: String?, deviceId: String, songsFirst: Boolean = false): Outcome = withContext(Dispatchers.IO) {
        val query = q.trim()
        if (query.isEmpty()) return@withContext Outcome.Results(emptyList())
        if (base.isNullOrBlank()) return@withContext Outcome.WebFallback
        val url = Uri.parse(base.trimEnd('/') + "/search").buildUpon().appendQueryParameter("q", query)
            .apply { if (songsFirst) appendQueryParameter("songs", "1") }.build().toString()
        runCatching {
            http.newCall(Request.Builder().url(url).header("X-PocketDJ-Device", deviceId).build()).execute().use { r ->
                decode(r.code, r.body?.string())
            }
        }.getOrDefault(Outcome.WebFallback)
    }

    fun webSearchUrl(q: String): String =
        Uri.parse("https://m.youtube.com/results").buildUpon().appendQueryParameter("search_query", q).build().toString()

    private val HOSTS = setOf("youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
        "youtu.be", "www.youtu.be", "youtube-nocookie.com", "www.youtube-nocookie.com")

    /** `watch?v=`, `youtu.be/`, `shorts/`, `live/`, `embed/` links -> video id. */
    fun videoIdFromLink(text: String): String? {
        var t = text.trim()
        if (!t.contains("://")) t = "https://$t"
        // java.net.URI, not android.net.Uri: pure (and testable on the JVM, where Uri is a stub).
        val u = runCatching { java.net.URI(t) }.getOrNull() ?: return null
        if (u.scheme != "https" && u.scheme != "http") return null
        val host = u.host?.lowercase() ?: return null
        if (host !in HOSTS) return null
        val parts = (u.path ?: "").split('/').filter { it.isNotEmpty() }
        val query = (u.rawQuery ?: "").split('&').mapNotNull { kv ->
            kv.split('=', limit = 2).takeIf { it.size == 2 }?.let { it[0] to java.net.URLDecoder.decode(it[1], "UTF-8") }
        }.toMap()
        val id = when {
            host.endsWith("youtu.be") -> parts.firstOrNull()
            parts.firstOrNull() == "watch" -> query["v"]
            parts.size >= 2 && parts[0] in setOf("shorts", "live", "embed", "v") -> parts[1]
            else -> null
        }
        return id?.takeIf(YouTubeSongsStore::isVideoId)
    }

    fun artistFromChannel(c: String) = c.replace(Regex("""\s*-\s*Topic$""", RegexOption.IGNORE_CASE), "").trim()

    /** Title, channel and thumbnail without quota (pasted links, the 30-day refresh). */
    suspend fun lookup(videoId: String): Video? = withContext(Dispatchers.IO) {
        val url = Uri.parse("https://www.youtube.com/oembed").buildUpon()
            .appendQueryParameter("url", "https://www.youtube.com/watch?v=$videoId")
            .appendQueryParameter("format", "json").build().toString()
        runCatching {
            http.newCall(Request.Builder().url(url).build()).execute().use { r ->
                if (r.code != 200) return@use null
                val o = JSONObject(r.body?.string() ?: return@use null)
                val channel = o.optString("author_name")
                Video(videoId, o.optString("title"), artistFromChannel(channel), channel,
                    o.optString("thumbnail_url").ifBlank { "https://i.ytimg.com/vi/$videoId/mqdefault.jpg" })
            }
        }.getOrNull()
    }
}
