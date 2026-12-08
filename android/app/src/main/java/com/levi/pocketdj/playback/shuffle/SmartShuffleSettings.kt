package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.settings.AppSettingsStore
import com.levi.pocketdj.data.settings.PrefKey
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map

/** The Settings > Playback > Smart Shuffle knobs, as the plain value the planner reads (iOS `SmartShuffleSettings`). */
data class SmartShuffleSettings(
    /** Sprinkle recommended songs not in the source list (default ON). */
    val recs: Boolean = true,
    /** One recommendation after every N source rows (3..10). */
    val recEvery: Int = 5,
    /** No artist inside N-1 slots of itself (1..6). */
    val artistSpacing: Int = 4,
    /** No album inside N slots of itself (0..4). */
    val albumSpacing: Int = 2,
) {
    /** The planner config these knobs produce (out-of-range values are clamped, like the iOS steppers). */
    fun planConfig(): SmartShuffle.Config = SmartShuffle.Config(
        artistSpacing = artistSpacing.coerceIn(1, 6),
        albumSpacing = albumSpacing.coerceIn(0, 4),
        recEvery = recEvery.coerceIn(3, 10).coerceAtLeast(2),
    )
}

/** Persisted DataStore keys. Names are FROZEN (equal the iOS `SettingsStore` field names). */
object SmartShuffleKeys {
    val RECS = PrefKey.boolean("smartShuffleRecs", true)
    val REC_EVERY = PrefKey.int("smartShuffleRecEvery", 5)
    val ARTIST_SPACING = PrefKey.int("smartShuffleArtistSpacing", 4)
    val ALBUM_SPACING = PrefKey.int("smartShuffleAlbumSpacing", 2)

    /** The listener's last-chosen mode token ("shuffle" / "smart"): what the boolean shuffle surfaces mean by "on". */
    val LAST_MODE = PrefKey.string("lastShuffleMode", "shuffle")
}

fun AppSettingsStore.smartShuffleSettingsFlow(): Flow<SmartShuffleSettings> =
    combine(flow(SmartShuffleKeys.RECS), flow(SmartShuffleKeys.REC_EVERY), flow(SmartShuffleKeys.ARTIST_SPACING), flow(SmartShuffleKeys.ALBUM_SPACING)) { r, e, a, b ->
        SmartShuffleSettings(r, e.coerceIn(3, 10), a.coerceIn(1, 6), b.coerceIn(0, 4))
    }.distinctUntilChanged()

fun AppSettingsStore.lastShuffleModeFlow(): Flow<ShuffleMode> =
    flow(SmartShuffleKeys.LAST_MODE).map { stickyOf(it) }

/** What the boolean shuffle surfaces mean by "on": smart when the last choice was smart, else the plain shuffle. */
fun stickyOf(token: String?): ShuffleMode = if (token == ShuffleMode.SMART.raw) ShuffleMode.SMART else ShuffleMode.SHUFFLE
