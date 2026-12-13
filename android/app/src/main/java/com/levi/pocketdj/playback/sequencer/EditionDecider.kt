package com.levi.pocketdj.playback.sequencer

/**
 * THE edition decision for a queued row (iOS `editionDecider`), applied once at `play()` over the
 * whole queue. Default [Unchanged] is today's behaviour exactly. A real decider returns the item
 * with `variant` / `resolveId` stamped (never for `editionLocked` rows).
 */
fun interface EditionDecider {
    /** [cleanOnly]: the run's origin collection carries the clean-only flag. */
    fun decide(item: QueueItem, cleanOnly: Boolean): QueueItem

    /**
     * [blackOnly]: the origin collection carries the black-artists-only flag OR the session switch is on. A decider
     * that does not model black-only ignores it (the default), so clean-only-only deciders stay unchanged.
     */
    fun decide(item: QueueItem, cleanOnly: Boolean, blackOnly: Boolean): QueueItem =
        if (blackOnly) blackSkip(item) else decide(item, cleanOnly)

    /**
     * Black-artists-only verdict for one row, applied alone (locked rows, blind restore). Fail-closed by default: a
     * decider that cannot check a credit marks the row skipped rather than letting it through.
     */
    fun blackSkip(item: QueueItem): QueueItem = item.copy(blackOnlySkip = true)

    /** O(1) probe: could [decide] substitute anything right now? Lets play() skip the full map. */
    fun isActive(): Boolean = true

    /** False while the data [decide] needs (the catalog) has not loaded: a re-decide would be wrong, not just late. */
    fun isReady(): Boolean = true

    companion object {
        val Unchanged = object : EditionDecider {
            override fun decide(item: QueueItem, cleanOnly: Boolean): QueueItem = item
            override fun isActive(): Boolean = false
        }
    }
}
