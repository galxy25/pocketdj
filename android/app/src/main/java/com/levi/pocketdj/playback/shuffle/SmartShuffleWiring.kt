package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.collections.AddTarget
import com.levi.pocketdj.data.collections.recommendationsEnabled
import com.levi.pocketdj.data.edition.SongVariant
import com.levi.pocketdj.data.games.inthepocket.InThePocketAudio
import com.levi.pocketdj.data.recs.RecFeedbackStore
import com.levi.pocketdj.di.AppGraph
import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.playback.dj.DjCandidates
import com.levi.pocketdj.playback.sequencer.QueueItem
import com.levi.pocketdj.playback.sequencer.SequencerState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Production assembly of Smart Shuffle (`app.playbackGraph.smartShuffle`): the [SmartShuffleController] with its clock /
 * place / catalog seams, the [SmartShuffleDriver] on the sequencer's hooks + durable extras, the settings mirror, and the
 * like / dislike signal sources (rec feedback 👍👎, the ♥). Cheap to construct; [install] runs once from `PlaybackGraph.wire`.
 */
class SmartShuffleWiring(private val app: AppGraph) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val seq get() = app.playbackGraph.sequencer

    @Volatile private var settingsNow = SmartShuffleSettings()
    @Volatile private var stickyNow = ShuffleMode.SHUFFLE

    val controller: SmartShuffleController by lazy {
        SmartShuffleController(place = {
            runCatching { app.collectionsGraph.listeningContextProvider.currentContextGuess() }.getOrNull()
                ?.takeIf { it.isPlace }?.placeId
        }).also { c ->
            c.trackLookup = { id -> factsFor(emptyList()).track(songId = id) }
            c.factsProvider = { buildFacts() }
            c.recIdsProvider = { originId -> recIds(originId) }
        }
    }

    private val host = object : SmartShuffleDriver.Host {
        override fun state(): SequencerState = seq.state.value
        override fun settings(): SmartShuffleSettings = settingsNow

        override fun rowFixed(index: Int, item: QueueItem): Boolean {
            val id = item.resolveId
            val stream = app.mixGraph.mixStreamLoader.stream(id)
            val complete = stream?.let { it.isComplete && !it.failed } == true
            val signals = DjCandidates.RowSignals(
                ripInFlight = seq.isRipInFlight(item),
                laneFetching = app.mixGraph.stemLockPrefetcher.isFetchingSong(id),
                bufferStreaming = stream != null && !stream.failed && !stream.isComplete,
                willPlayLocally = complete || app.servicesGraph.burnStore.isReadyInLedger(id),
            )
            val isNext = index == seq.state.value.index + 1
            // The shared DJ row protections minus the DJ-only ones (aging, album-run blocks).
            return DjCandidates.rowFixed(item.copy(djDeferrals = 0), isNext, signals, transitioning = false, runwaySeconds = seq.runwaySecondsOrNull())
        }

        override fun names(songId: String): Pair<String, String>? =
            app.catalogRepository.state.value.catalog?.songsById?.get(songId)?.let { it.name to it.artist }

        override fun stamp(item: QueueItem): QueueItem = seq.stampForRun(listOf(item)).firstOrNull() ?: item

        override fun applyOrder(
            lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>,
            inserted: Map<String, QueueItem>, dropped: Set<String>,
        ) = seq.applyUpcomingOrder(lo, expected, order, fixed, inserted, dropped)

        override fun removeUpcoming(uids: Set<String>) = seq.removeUpcoming(uids)
        override fun acceptRow(uid: String) = seq.acceptSmartRec(uid)

        override fun addToOrigin(kind: String, originId: String, songId: String): Boolean {
            val c = app.collections
            val target = when {
                kind == PlayContext.SOURCE_PLAYLIST && c.playlist(originId) != null -> AddTarget(AddTarget.Kind.PLAYLIST, originId)
                kind == PlayContext.SOURCE_POCKET && c.pocket(originId) != null -> AddTarget(AddTarget.Kind.POCKET, originId)
                else -> return false
            }
            c.addSong(songId, target)
            return true
        }

        override fun persist() = seq.sessionExtras.notifyChanged()
        override fun log(line: String) { com.levi.pocketdj.diag.NPLog.lane("smart", line) }
    }

    val driver: SmartShuffleDriver by lazy { SmartShuffleDriver(host, controller, scope) }

    // ---- data seams --------------------------------------------------------------------------------------------------

    private fun factsFor(@Suppress("UNUSED_PARAMETER") ids: List<String>): SmartShuffleFacts {
        val cat = app.catalogRepository.state.value.catalog
        return SmartShuffleFacts(songs = cat?.songsById ?: emptyMap(), albums = cat?.albumsById ?: emptyMap())
    }

    /** The catalog / history snapshot, taken on Main-safe stores and the timbre corpus (memoized fetch, never throws). */
    private suspend fun buildFacts(): SmartShuffleFacts {
        val base = factsFor(emptyList())
        val timbre = runCatching { app.browseGraph.timbreCatalog.vectors() }.getOrDefault(emptyMap())
        return withContext(Dispatchers.Default) {
            val stats = app.servicesGraph.playStats
            val burned = runCatching {
                app.servicesGraph.burnStore.items.value.filterValues { it.state == com.levi.pocketdj.data.burns.BurnState.READY }.keys
            }.getOrDefault(emptySet())
            SmartShuffleFacts(
                songs = base.songs, albums = base.albums, timbre = timbre,
                lastPlayedMs = stats.lastPlayedSnapshot(), plays = stats.playCountsSnapshot(), skips = stats.skipCountsSnapshot(),
                availability = InThePocketAudio(
                    ripIds = app.ripsRepository.manifest.value.keys,
                    burnedIds = burned,
                    canStreamAppleMusic = runCatching { app.settings.current().hasAppleMusic }.getOrDefault(false),
                ),
            )
        }
    }

    /**
     * Recommendation sprinkle candidates: the origin's For You crate first, then In Da Zone - minus the listener's 👎s and
     * any collection that switched recommendations off. Playability is filtered downstream (off-main) against the facts.
     */
    private fun recIds(originId: String?): List<String> {
        val browse = app.browseGraph
        if (originId == null || !browse.forYouStoresReady || !app.collections.recommendationsEnabled(originId)) return emptyList()
        val snap = browse.forYouFeedStore.snapshot
        val fb = browse.recFeedbackStore
        val seen = HashSet<String>()
        val out = ArrayList<String>()
        for (id in (snap.songIds("col-$originId") ?: emptyList()) + snap.zoneIds) {
            if (!seen.add(id)) continue
            if (fb.anyVerdict(id) == RecFeedbackStore.Verdict.REJECTED) continue
            out.add(id)
        }
        return out
    }

    // ---- install -----------------------------------------------------------------------------------------------------

    private var installed = false

    /** Register on the sequencer + durable extras, mirror the settings, hook the like / dislike signal sources. Idempotent; Main. */
    fun install() {
        if (installed) return
        installed = true
        seq.hooks.add(driver)
        seq.sessionExtras.register(driver)
        seq.stickyShuffleMode = { stickyNow }
        seq.onShuffleModeChosen = { mode ->
            if (mode != ShuffleMode.OFF) app.appScope.launch(Dispatchers.IO) { runCatching { app.settings.set(SmartShuffleKeys.LAST_MODE, mode.raw) } }
        }
        scope.launch { app.settings.smartShuffleSettingsFlow().collect { settingsNow = it } }
        scope.launch { app.settings.lastShuffleModeFlow().collect { stickyNow = it } }
        // 👍 / 👎 anywhere (Now Playing, Auto, tiles) and the ♥ feed the session; the recFeedback store is built off-main.
        app.appScope.launch(Dispatchers.IO) {
            runCatching {
                app.browseGraph.recFeedbackStore.onVerdict = { id, verdict ->
                    when (verdict) {
                        RecFeedbackStore.Verdict.ACCEPTED -> controller.noteLike(id)
                        RecFeedbackStore.Verdict.REJECTED -> controller.noteDislike(id)
                        RecFeedbackStore.Verdict.CLEARED -> Unit
                    }
                }
            }
        }
        val favorites = app.collectionsGraph.favorites
        val prior = favorites.onChanged
        favorites.onChanged = { e ->
            prior?.invoke(e)
            if (e.favorited) runCatching { controller.noteLike(e.songId) }
        }
    }
}
