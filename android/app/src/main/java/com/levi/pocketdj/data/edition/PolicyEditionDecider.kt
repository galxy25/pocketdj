package com.levi.pocketdj.data.edition

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.playback.sequencer.EditionDecider
import com.levi.pocketdj.playback.sequencer.QueueItem

/**
 * The sequencer's real [EditionDecider] (iOS `editionDecider = EditionPolicy.decide(...)`): stamps `variant` /
 * `resolveId` on a queued row when the collection is clean-only or the global "Prefer explicit versions"
 * tri-state asks for the other edition. Always active (the clean-only flag is per run, unknown to the O(1) probe).
 */
class PolicyEditionDecider(
    private val preferExplicit: () -> Boolean?,
    private val song: (String) -> IndexSong?,
    private val isStored: (String) -> Boolean,
    private val ready: () -> Boolean = { true },
    /** The credit list the black-artists-only rule reads (NOT_LOADED => every row is skipped under the switch). */
    private val blackCredits: () -> BlackArtistCredits = { BlackArtistCredits.NOT_LOADED },
) : EditionDecider {
    override fun isActive(): Boolean = true
    override fun isReady(): Boolean = ready()

    override fun decide(item: QueueItem, cleanOnly: Boolean): QueueItem = decide(item, cleanOnly, blackOnly = false)

    override fun blackSkip(item: QueueItem): QueueItem =
        item.copy(blackOnlySkip = BlackOnly.isSkipped(song(SongVariant.baseId(item.id)), blackCredits()))

    override fun decide(item: QueueItem, cleanOnly: Boolean, blackOnly: Boolean): QueueItem {
        val base = SongVariant.baseId(item.id)
        // Black-artists-only drops first (independent of editions); a dropped row is never edition-stamped.
        if (blackOnly) blackSkip(item).takeIf { it.blackOnlySkip }?.let { return it }
        // Q94: a clean-only run never plays an explicit row that has no clean cut. Stamp, never remove.
        if (cleanOnly && EditionPolicy.isSkipped(song(base))) return item.copy(cleanOnlySkip = true)
        val d = EditionPolicy.decide(song(base), cleanOnly, preferExplicit())
        val edition = d.edition ?: return item
        val stored = EditionPolicy.resolveStored(base, d, isStored)
        // Wanted edition on disk, or (no stored copy at all) rip-on-demand under the wanted variant id.
        val id = when {
            stored == null -> if (d.catalogId.isNullOrEmpty()) return item else SongVariant.variantId(base, edition)
            stored.isWanted -> stored.id
            else -> return item   // global preference may degrade onto the stored primary cut
        }
        return item.copy(variant = edition.raw, resolveId = id)
    }
}
