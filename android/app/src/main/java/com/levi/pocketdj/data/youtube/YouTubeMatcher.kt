package com.levi.pocketdj.data.youtube

import java.io.File
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.Json
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * Catalog song -> YouTube video (iOS `YouTubeMatcher`, docs/design/youtube-source.md phase 5). The row's own
 * `youtubeUrl` first, then this device's remembered answers, then the server's shared `/match`. Only video ids are
 * stored (YouTube's terms allow it); a miss is remembered for a week, a busy server not at all.
 */
class YouTubeMatcher(
    private val file: File?,
    private val base: () -> String?,
    private val deviceId: suspend () -> String,
    private val fetch: suspend (url: String, device: String) -> Pair<Int, String>? = ::httpFetch,
    private val now: () -> Double = { System.currentTimeMillis().toDouble() },
) {
    @Serializable data class Answer(val videoId: String? = null, val atMs: Double = 0.0)

    private val lock = Mutex()
    private val answers: MutableMap<String, Answer> by lazy {
        file?.takeIf { it.exists() }?.let { f ->
            runCatching { JSON.decodeFromString(MAP, f.readText()).toMutableMap() }.getOrNull()
        } ?: mutableMapOf()
    }

    fun cachedVideoId(songId: String): String? = answers[songId]?.videoId

    suspend fun videoId(songId: String, artist: String, title: String, lengthMs: Long?, youtubeUrl: String?): String? {
        youtubeUrl?.let(YouTubeSearch::videoIdFromLink)?.let { return it }
        lock.withLock { answers[songId] }?.let { a -> if (a.videoId != null || now() - a.atMs < MISS_RETRY_MS) return a.videoId }
        val b = base()?.takeIf { it.isNotBlank() } ?: return null
        if (title.isBlank()) return null
        val url = b.trimEnd('/').plus("/match").toHttpUrlOrNull()?.newBuilder()
            ?.addQueryParameter("songId", songId.take(128))
            ?.addQueryParameter("artist", artist)
            ?.addQueryParameter("title", title)
            ?.apply { lengthMs?.takeIf { it > 0 }?.let { addQueryParameter("durationS", (it / 1000).toString()) } }
            ?.build()?.toString() ?: return null
        val (status, body) = fetch(url, deviceId()) ?: return null
        if (status != 200) return null // busy / over quota: ask again next time
        val vid = decode(body)
        remember(songId, vid)
        return vid
    }

    suspend fun remember(songId: String, videoId: String?) = lock.withLock {
        answers[songId] = Answer(videoId, now())
        file?.let { f -> withContext(Dispatchers.IO) { runCatching { f.parentFile?.mkdirs(); f.writeText(JSON.encodeToString(MAP, answers)) } } }
    }

    suspend fun clear() = lock.withLock { answers.clear(); file?.delete() }

    companion object {
        const val MISS_RETRY_MS = 7.0 * 24 * 3600 * 1000
        private val JSON = Json { ignoreUnknownKeys = true }
        private val MAP = MapSerializer(String.serializer(), Answer.serializer())

        @Serializable private data class V(val videoId: String)
        @Serializable private data class R(val video: V? = null)

        /** Pure: `{video:{videoId}|null}` -> the id. */
        fun decode(body: String): String? =
            runCatching { JSON.decodeFromString(R.serializer(), body).video?.videoId }.getOrNull()?.takeIf(YouTubeSongsStore::isVideoId)

        private val http by lazy { OkHttpClient.Builder().callTimeout(8, TimeUnit.SECONDS).build() }

        suspend fun httpFetch(url: String, device: String): Pair<Int, String>? = withContext(Dispatchers.IO) {
            runCatching {
                http.newCall(Request.Builder().url(url).header("X-PocketDJ-Device", device).build()).execute().use { it.code to (it.body?.string() ?: "") }
            }.getOrNull()
        }
    }
}
