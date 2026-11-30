package com.levi.pocketdj.data.youtube

import com.levi.pocketdj.data.PdjJson
import com.levi.pocketdj.data.catalog.IndexAlbum
import com.levi.pocketdj.data.catalog.IndexJson
import com.levi.pocketdj.data.catalog.IndexManifest
import com.levi.pocketdj.data.catalog.IndexSong
import java.io.File
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString

/**
 * YouTube videos the person added, as first-class catalog songs (iOS `YouTubeSongsStore`,
 * docs/design/youtube-source.md). Song id `yt_<videoId>`, one-track album `ytalb_<videoId>` carrying the
 * thumbnail as cover art. Appended after every real source; persists to `pocketdj-youtube-songs.json` in the
 * iOS document shape and syncs under cloud key `youtube-songs`. Titles and thumbnails must be refreshed after
 * 30 days (YouTube API terms); video ids may be kept.
 */
class YouTubeSongsStore(private val file: File) {

    /** Field names are the iOS Codable keys. */
    @Serializable
    data class SongEntry(
        val videoId: String,
        val title: String = "",
        val artist: String = "",
        val channel: String? = null,
        val thumb: String? = null,
        val durationMs: Long? = null,
        val addedAtMs: Double = 0.0,
        val refreshedAtMs: Double = 0.0,
    ) {
        val songId: String get() = songId(videoId)
    }

    @Serializable
    internal data class Document(val schemaVersion: Int = 1, val songs: List<SongEntry> = emptyList())

    private val lock = Any()
    private var songs: List<SongEntry> = clean(decode(file).songs)
    private var cachedDoc: IndexJson? = null

    /** Fired (outside the lock) after the catalog-visible state changed: remerge the catalog. */
    @Volatile var onChanged: (() -> Unit)? = null

    fun songs(): List<SongEntry> = synchronized(lock) { songs }

    /** Adds entries not already present; returns the song id of every valid entry passed, new or existing. */
    fun add(entries: List<SongEntry>): List<String> {
        val changed = synchronized(lock) {
            val known = songs.mapTo(HashSet()) { it.videoId }
            val fresh = clean(entries).filter { known.add(it.videoId) }
            if (fresh.isEmpty()) false else { songs = songs + fresh; cachedDoc = null; save(); true }
        }
        if (changed) onChanged?.invoke()
        return entries.filter { isVideoId(it.videoId) }.map { it.songId }
    }

    fun refreshed(videoId: String, title: String, artist: String, thumb: String?, nowMs: Double, clearThumb: Boolean = false) {
        val changed = synchronized(lock) {
            val i = songs.indexOfFirst { it.videoId == videoId }
            if (i < 0) false else {
                songs = songs.toMutableList().also {
                    it[i] = it[i].copy(title = title, artist = artist, thumb = thumb ?: if (clearThumb) null else it[i].thumb, refreshedAtMs = nowMs)
                }
                cachedDoc = null; save(); true
            }
        }
        if (changed) onChanged?.invoke()
    }

    fun remove(songIds: Collection<String>) {
        val gone = songIds.mapNotNull { videoIdFromSongId(it) }.toSet()
        if (gone.isEmpty()) return
        val changed = synchronized(lock) {
            val next = songs.filterNot { it.videoId in gone }
            if (next.size == songs.size) false else { songs = next; cachedDoc = null; save(); true }
        }
        if (changed) onChanged?.invoke()
    }

    fun reloadFromDisk() {
        val next = clean(decode(file).songs)
        val changed = synchronized(lock) { if (next == songs) false else { songs = next; cachedDoc = null; true } }
        if (changed) onChanged?.invoke()
    }

    fun clear() {
        synchronized(lock) { songs = emptyList(); cachedDoc = null; runCatching { file.delete() } }
        onChanged?.invoke()
    }

    fun staleEntries(nowMs: Double): List<SongEntry> = songs().filter { nowMs - it.refreshedAtMs > REFRESH_AFTER_MS }

    fun syntheticDocumentsIfAny(): List<IndexJson> = synchronized(lock) {
        if (songs.isEmpty()) emptyList() else listOf(cachedDoc ?: syntheticIndex(songs).also { cachedDoc = it })
    }

    private fun save() {
        runCatching {
            val bytes = PdjJson.lenient.encodeToString(Document(songs = songs)).toByteArray()
            val tmp = File(file.parentFile, file.name + ".tmp")
            tmp.writeBytes(bytes)
            if (!tmp.renameTo(file)) { file.writeBytes(bytes); tmp.delete() }
        }
    }

    companion object {
        const val FILE_NAME = "pocketdj-youtube-songs.json"
        const val SYNC_KEY = "youtube-songs"
        const val SOURCE_NAME = "YouTube"
        const val SONG_PREFIX = "yt_"
        const val ALBUM_PREFIX = "ytalb_"
        const val REFRESH_AFTER_MS = 30.0 * 24 * 3600 * 1000
        private val VIDEO_ID = Regex("^[A-Za-z0-9_-]{11}$")

        fun songId(videoId: String) = SONG_PREFIX + videoId
        fun isVideoId(s: String) = VIDEO_ID.matches(s)
        fun videoIdFromSongId(id: String): String? =
            if (id.startsWith(SONG_PREFIX)) id.removePrefix(SONG_PREFIX).takeIf(::isVideoId) else null

        private fun clean(xs: List<SongEntry>) = xs.filter { isVideoId(it.videoId) }.distinctBy { it.videoId }

        internal fun decode(file: File): Document =
            runCatching { PdjJson.lenient.decodeFromString(Document.serializer(), file.readText()) }.getOrDefault(Document())

        fun indexSong(e: SongEntry) = IndexSong(
            id = e.songId, albumId = ALBUM_PREFIX + e.videoId, artist = e.artist, name = e.title,
            length = e.durationMs, youtubeUrl = "https://www.youtube.com/watch?v=${e.videoId}",
        )

        fun indexAlbum(e: SongEntry) = IndexAlbum(
            id = ALBUM_PREFIX + e.videoId, artist = e.artist, name = e.title, trackList = listOf(e.songId),
            coverArt = e.thumb ?: "https://i.ytimg.com/vi/${e.videoId}/mqdefault.jpg",
        )

        fun syntheticIndex(songs: List<SongEntry>) = IndexJson(
            manifest = IndexManifest(source = "youtube-songs", sourceName = SOURCE_NAME),
            albums = songs.map(::indexAlbum),
            songs = songs.map(::indexSong),
        )
    }
}
