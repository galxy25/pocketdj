package com.levi.pocketdj.data.youtube

/**
 * What a song can do, decided by its source (iOS `PlaybackCapabilities`, docs/design/youtube-source.md). UI and the
 * sequencer ask this instead of checking a source. YouTube songs play only in YouTube's visible embedded player while
 * the app is open. Shared fixture with iOS: docs/design/fixtures/youtube-capabilities.json.
 */
enum class PlaybackCapability(val key: String) {
    PLAY("play"), BACKGROUND("background"), CAR_PLAY("carPlay"), MIX("mix"),
    STEMS("stems"), RIP("rip"), OFFLINE("offline"), TV("tv"),
}

object PlaybackCapabilities {
    private val ALL = PlaybackCapability.entries.toSet()

    fun allowed(songId: String): Set<PlaybackCapability> =
        if (YouTubeSongsStore.videoIdFromSongId(songId) != null) setOf(PlaybackCapability.PLAY) else ALL

    fun can(c: PlaybackCapability, songId: String) = c in allowed(songId)

    /** The plain-language reason a control is disabled for this song, or null when allowed. */
    fun reason(c: PlaybackCapability, songId: String): String? = if (can(c, songId)) null else when (c) {
        PlaybackCapability.BACKGROUND -> "YouTube plays while PocketDJ is open"
        PlaybackCapability.CAR_PLAY -> "YouTube plays on your phone screen, not in the car"
        PlaybackCapability.TV -> "YouTube songs don't play on TV"
        PlaybackCapability.MIX, PlaybackCapability.STEMS -> "Mix and stems need the song's audio, which YouTube doesn't allow"
        PlaybackCapability.RIP, PlaybackCapability.OFFLINE -> "YouTube doesn't allow saving songs"
        PlaybackCapability.PLAY -> null
    }
}
