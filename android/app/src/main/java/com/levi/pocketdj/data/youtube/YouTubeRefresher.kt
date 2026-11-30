package com.levi.pocketdj.data.youtube

import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * Keeps stored YouTube titles and thumbnails inside YouTube's 30-day limit (iOS `YouTubeRefresher`, privacy policy
 * §6.1): stale entries are re-read through oEmbed (no API quota). A gone or private video loses its title and
 * thumbnail; the id stays so playlists keep their slot.
 */
object YouTubeRefresher {
    const val UNAVAILABLE_TITLE = "Unavailable YouTube video"

    sealed interface Outcome {
        data class Fresh(val title: String, val channel: String, val thumb: String?) : Outcome
        data object Gone : Outcome
        data object Unknown : Outcome
    }

    private val JSON = Json { ignoreUnknownKeys = true }
    @Serializable private data class R(val title: String, val author_name: String? = null, val thumbnail_url: String? = null)

    /** 401/403/404 = private or removed; anything else that isn't a 200 is retried later. */
    fun outcome(status: Int, body: String): Outcome {
        if (status == 401 || status == 403 || status == 404) return Outcome.Gone
        if (status != 200) return Outcome.Unknown
        val r = runCatching { JSON.decodeFromString(R.serializer(), body) }.getOrNull() ?: return Outcome.Unknown
        return Outcome.Fresh(r.title, r.author_name ?: "", r.thumbnail_url)
    }

    fun oembedUrl(videoId: String): String = "https://www.youtube.com/oembed".toHttpUrl().newBuilder()
        .addQueryParameter("url", "https://www.youtube.com/watch?v=$videoId").addQueryParameter("format", "json").build().toString()

    private val http by lazy { OkHttpClient.Builder().callTimeout(10, TimeUnit.SECONDS).build() }

    suspend fun httpGet(url: String): Pair<Int, String>? = withContext(Dispatchers.IO) {
        runCatching { http.newCall(Request.Builder().url(url).build()).execute().use { it.code to (it.body?.string() ?: "") } }.getOrNull()
    }

    /** Refreshes up to [limit] stale entries; returns how many were updated. */
    suspend fun run(
        store: YouTubeSongsStore,
        limit: Int = 200,
        nowMs: Double = System.currentTimeMillis().toDouble(),
        get: suspend (String) -> Pair<Int, String>? = ::httpGet,
    ): Int {
        var n = 0
        for (e in store.staleEntries(nowMs).take(limit)) {
            val (status, body) = get(oembedUrl(e.videoId)) ?: continue
            when (val o = outcome(status, body)) {
                is Outcome.Fresh -> { store.refreshed(e.videoId, o.title, YouTubeSearch.artistFromChannel(o.channel), o.thumb, nowMs); n++ }
                Outcome.Gone -> { store.refreshed(e.videoId, UNAVAILABLE_TITLE, YouTubeSongsStore.SOURCE_NAME, null, nowMs, clearThumb = true); n++ }
                Outcome.Unknown -> Unit
            }
        }
        return n
    }
}
