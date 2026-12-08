package com.levi.pocketdj.playback.shuffle

/**
 * The live shuffle state of a run (iOS `ShuffleMode`): off, a plain random shuffle of the upcoming tail, or SMART
 * shuffle ([SmartShuffle]: spacing + flow + freshness + skip-adaptive + optional recs).
 */
enum class ShuffleMode(val raw: String) {
    OFF("off"), SHUFFLE("shuffle"), SMART("smart");

    /** off -> shuffle -> smart -> off (the Now Playing / Android Auto / media-button cycle). */
    val next: ShuffleMode
        get() = when (this) { OFF -> SHUFFLE; SHUFFLE -> SMART; SMART -> OFF }

    /** The cycle step when smart may be unavailable (a Pocket Wheel run, nothing running): smart is skipped. */
    fun next(smartAvailable: Boolean): ShuffleMode = next.let { if (it == SMART && !smartAvailable) OFF else it }

    /** Any shuffle at all. */
    val isOn: Boolean get() = this != OFF

    companion object {
        /** The persisted raw token; unknown / null -> null. */
        fun fromRaw(raw: String?): ShuffleMode? = entries.firstOrNull { it.raw == raw }

        /** The legacy boolean surfaces: `true` is the plain shuffle, never smart. */
        fun of(on: Boolean): ShuffleMode = if (on) SHUFFLE else OFF
    }
}
