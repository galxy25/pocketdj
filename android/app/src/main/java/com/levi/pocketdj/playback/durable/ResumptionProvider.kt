package com.levi.pocketdj.playback.durable

import com.levi.pocketdj.playback.sequencer.SetlistSequencer

/**
 * Launch-time restore (iOS `restorePersistedSessionIfIdle`): rebuild the deck from the durable
 * snapshot HELD - fresh uids, index clamped, running = true, NO audio, NO MediaSession activation and
 * NO file write (the file's mtime means "last actually played here"; a restore is not a write -
 * [PlaybackSessionStore.currentSnapshot] stays null until the first real play adopts the session).
 */
class SessionRestorer(
    private val store: PlaybackSessionStore,
    private val sequencer: SetlistSequencer,
    /** Any backend (Exo, Apple Music, Mix) is audibly playing: an intent/widget started playback first. */
    private val anyBackendPlaying: () -> Boolean = { false },
    private val disabled: () -> Boolean = { System.getProperty(DISABLE_PROPERTY) != null },
) {
    /** True when a held deck was installed. Skipped when running / playing / disabled / nothing persisted. */
    fun restoreIfIdle(): Boolean = restoreIfIdle(preloaded = null, haveSnapshot = false)

    /** Same gates, with the snapshot decoded by the CALLER (off the main thread); [snap] may be null = nothing persisted. */
    fun restoreIfIdle(snap: SessionSnapshot?): Boolean = restoreIfIdle(preloaded = snap, haveSnapshot = true)

    private fun restoreIfIdle(preloaded: SessionSnapshot?, haveSnapshot: Boolean): Boolean {
        if (disabled()) return false
        if (sequencer.isRunning || anyBackendPlaying()) return false
        val snap = (if (haveSnapshot) preloaded else store.load()) ?: return false
        restore(snap)
        return sequencer.isRunning
    }

    fun restore(snap: SessionSnapshot) {
        if (sequencer.isRunning || snap.queue.isEmpty()) return
        val decider = sequencer.editionDecider
        // The session switch is NOT taken from the snapshot: it is persisted on every toggle (prefs), so the value
        // loaded at launch is the latest, including an idle toggle the snapshot never saw.
        val cleanOnly = decider.isActive() && sequencer.cleanOnlyProvider(snap.source.id)
        val blackOnly = sequencer.blackOnlyRun(snap.source.id)
        // Catalog not loaded yet (cold start): a re-decide would see no song and pick the wrong edition. Keep the
        // legacy variant id and leave the row unstamped instead.
        val items0 = snap.toQueueItems(redecide = when {
            !decider.isActive() && !blackOnly -> { q -> q }   // no policy at all: the plain song id
            decider.isReady() -> { q -> decider.decide(q, cleanOnly, blackOnly) }
            else -> null                                      // active but blind: legacy variant id, unstamped
        })
        // Persisted black verdicts are never trusted: cleared, then recomputed from the CURRENT switch. A cold restore
        // (catalog or credit list not loaded: blind) stamps nothing - every song would read as unknown. The sequencer re-applies the verdict
        // when the decider becomes ready, and a blind resume is held (resumeFromHold), so nothing unverified sounds.
        val cleared = items0.map { it.copy(blackOnlySkip = false) }
        val items = if (blackOnly && !sequencer.blackOnlyBlind) cleared.map { decider.blackSkip(it) } else cleared
        sequencer.restoreHeld(
            items = items,
            index = snap.index.coerceIn(0, items.lastIndex),
            sourceSetlistId = snap.source.id,
            context = snap.toContext(),
            origin = snap.toOrigin(),
            repeatMode = snap.repeat(),
            shuffle = snap.shuffle().isOn,
            shuffleMode = snap.shuffle(),
            resumeAtMs = snap.positionMs.takeIf { it > 0 },
            sessionId = snap.sessionId,
            extras = SnapshotExtras.of(snap), // P2-PB-2: Mix Mode / FX Lock / DJ Mode reach their features HELD
        )
        // Blind restore: remember the unlocked rows with no persisted edition; the first resume re-decides them.
        val blind = decider.isActive() && !decider.isReady()
        if (blind) {
            sequencer.setPendingRedecide(items.indices.filter { i -> snap.queue[i].resolveId == null && !items[i].editionLocked }
                .map { items[it].uid }.toSet())
        }
        // Once more after the install: a no-op while blind, the live verdict once the decider is ready.
        sequencer.reapplyBlackOnlyUpcoming()
    }

    companion object {
        /** `-DPDJ_DISABLE_SESSION_RESTORE=1` (the iOS env seam) for tests / UI automation. */
        const val DISABLE_PROPERTY = "PDJ_DISABLE_SESSION_RESTORE"
    }
}

/**
 * What the system's playback-resumption request (media button / Bluetooth after the app was killed)
 * shows for the persisted run. The held rule: the request restores the deck and surfaces the card
 * data, but NEVER starts audio - the first explicit play (or a latched remote play <= 15 s, handled
 * by the forwarding player) resumes it.
 */
data class ResumptionSnapshot(
    val songId: String,
    val title: String,
    val artist: String,
    val index: Int,
    val queueSize: Int,
    val positionMs: Long,
) {
    companion object {
        fun from(snap: SessionSnapshot): ResumptionSnapshot? {
            val i = snap.index.coerceIn(0, snap.queue.lastIndex.coerceAtLeast(0))
            val row = snap.queue.getOrNull(i) ?: return null
            return ResumptionSnapshot(row.songId, row.title, row.artist, i, snap.queue.size, snap.positionMs)
        }
    }
}

/** Service-side entry for `MediaSession.Callback.onPlaybackResumption`. */
class ResumptionProvider(private val restorer: SessionRestorer, private val store: PlaybackSessionStore) {
    /**
     * Restore the held queue (idempotent; a running deck stays untouched) and report the current row.
     * Null when there is nothing to resume. Never plays and never writes the file.
     */
    fun onPlaybackResumption(): ResumptionSnapshot? {
        val snap = store.load() ?: return null   // ONE decode, shared with the restore
        restorer.restoreIfIdle(snap)
        return ResumptionSnapshot.from(snap)
    }

    /** Decode the held run off Main (blocking file read). Null = nothing to resume. */
    fun loadHeld(): HeldQueue? = store.load()?.let { HeldQueue.from(it) }

    /** Install [held] as the held deck (idempotent: a running deck stays untouched). Main thread. */
    fun restore(held: HeldQueue) { restorer.restoreIfIdle(held.snapshot) }
}
