package com.levi.pocketdj.playback.sequencer

import com.levi.pocketdj.data.youtube.YouTubeSongsStore

/** A row played by YouTube's embedded player (docs/design/youtube-source.md). */
data class YouTubeSource(val songId: String, val videoId: String) : RowSource {
    override val backend: String get() = "youtube"
}

/**
 * The YouTube rung: claims every `yt_` row. With YouTube on it plays through [YouTubeSource]; with it off the row
 * is unplayable here and the sequencer moves on (never handed to rip-on-demand, which cannot rip a video).
 */
class YouTubeRowResolver(private val enabled: suspend () -> Boolean) : RowSourceResolver {
    override val id: String = "youtube"
    override val rung: Rung = Rung.YOUTUBE

    override suspend fun resolve(item: QueueItem, ctx: ResolveContext): RowSource? {
        val vid = YouTubeSongsStore.videoIdFromSongId(item.id) ?: return null
        return if (enabled()) YouTubeSource(item.id, vid) else UnplayableSource(UnplayableSource.Reason.METADATA_ONLY)
    }
}

/**
 * Phase 5: a catalog (non-`yt_`) row nothing else could play - no Apple Music, no rip - plays its YouTube match, so the
 * app works without an Apple Music subscription (iOS lists `YouTubePlaybackProvider` last for the same reason).
 */
class YouTubeMatchResolver(
    private val enabled: suspend () -> Boolean,
    private val videoIdFor: suspend (QueueItem) -> String?,
) : RowSourceResolver {
    override val id: String = "youtube-match"
    override val rung: Rung = Rung.YOUTUBE_MATCH

    override suspend fun resolve(item: QueueItem, ctx: ResolveContext): RowSource? {
        if (YouTubeSongsStore.videoIdFromSongId(item.id) != null || !enabled()) return null
        return videoIdFor(item)?.let { YouTubeSource(item.id, it) }
    }
}
