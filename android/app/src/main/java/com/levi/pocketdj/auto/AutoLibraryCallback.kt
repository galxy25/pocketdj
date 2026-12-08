package com.levi.pocketdj.auto

import android.os.Bundle
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.session.MediaConstants
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** A user-facing failure from a car action (spoken/toasted verbatim). */
class AutoPlayException(message: String) : Exception(message)

/** What a car selection can start. Production: [AppAutoPlayer] over the shell's reserved Now Playing set. */
interface AutoPlayer {
    suspend fun playCollection(ref: AutoCollectionRef, shuffle: Boolean)
    /** Smart Shuffle of a collection (a plain shuffle where the implementation has no smart lane). */
    suspend fun playCollectionSmart(ref: AutoCollectionRef) = playCollection(ref, shuffle = true)
    /** Plays the collection queue starting at [songId]. */
    suspend fun playSong(ref: AutoCollectionRef, songId: String)
    suspend fun playSolo(songId: String)
    /** Resume the held session (the Continue row). Never called on connect. */
    suspend fun resumeHeld()

    /**
     * SURF-7: start a For You tile's songs (or the rows from the tapped one on) and stamp the recommendation
     * scope. ORDER IS LOAD-BEARING: playSongIds -> playNow -> onPlaybackReplaced -> endPlaybackScope ->
     * beginPlayback(scope, ids).
     */
    suspend fun playForYouSongs(ids: List<String>, name: String, scope: String, shuffle: Boolean) {
        throw AutoPlayException("For You isn't available here")
    }

    /** SURF-7: start New-tile releases (expanded to `am:<storeId>` rows; no feedback scope). */
    suspend fun playReleases(releaseIds: List<String>, shuffle: Boolean) {
        throw AutoPlayException("For You isn't available here")
    }

    /**
     * P2-POC-16: the Pocket Wheel's best match for now (car connected => carPlay mode). Goes through the same door as
     * the phone (onboarding veto + ensureReady). A failure throws [AutoPlayException] with the speakable reason.
     */
    suspend fun playPocketForNow() {
        throw AutoPlayException("Pockets aren't available here")
    }

    /** P2-POC-16: one "Pockets right now" moment. */
    suspend fun playPocketMoment(key: com.levi.pocketdj.data.pockets.wheel.PocketMomentKey) {
        throw AutoPlayException("Pockets aren't available here")
    }
}

/**
 * The Auto glue with all decisions in pure Kotlin (the Media3 callback in PlaybackService only converts
 * types): browse answers, selection dispatch, the custom "Add to…" action, search, and catalog-warm
 * notifications. Nothing here runs a catalog sweep or network refresh on connect: [onConnect] only asks the
 * host to warm the (cache-first, idempotent) catalog load once.
 */
class AutoLibraryCallback(
    private val tree: AutoBrowseTree,
    private val addTargets: AutoAddTargets,
    private val player: AutoPlayer,
    private val scope: CoroutineScope,
    private val toast: (String) -> Unit,
    /** Media3 `notifyChildrenChanged(parentId, itemCount)` (a real count: 0 reads as "empty" to browsers). */
    private val notifyChildrenChanged: (String, Int) -> Unit,
    /** Car-visible failure (session error shown on the head unit); [toast] stays the phone-side signal. */
    private val carError: (String) -> Unit = {},
    /** The add-target MRU as (kind, id), newest first. */
    private val recentTargets: () -> List<Pair<AutoTargetKind, String>> = { emptyList() },
    private val warmUp: () -> Unit = {},
    private val catalogReady: () -> Boolean = { true },
    /** P2-POC-16: recompute the Pocket Wheel's answer (called on root fetch; the host decides threading). */
    private val refreshPockets: suspend () -> Unit = {},
) {
    init {
        // SURF-9: the Mix tab rebuilds on facade state changes through the same notify channel.
        tree.mix?.bind(scope) { parent, count -> notifyChildrenChanged(parent, count) }
    }

    private var warmed = false
    private var notifiedReady = false

    /** First browse connection: kick the host's catalog warm-up once; never sweeps by itself. */
    fun onConnect(): AutoNode {
        if (!warmed) {
            warmed = true
            if (!catalogReady()) warmUp()
        }
        refreshPocketsAndNotify()
        return tree.root()
    }

    /**
     * The host's root-children cap from the root hints. The tree is shared by every connected controller, so the
     * hint only ever LOWERS the cap: a controller with no hint (null) or a looser one never resets Auto's.
     * Call BEFORE [onConnect] so the first root fetch already honours it; re-notifies only on a real change.
     */
    fun setRootLimit(limit: Int?) {
        if (limit == null || limit <= 0) return
        val cur = tree.rootLimit
        if (cur != null && cur <= limit) return
        tree.rootLimit = limit
        notifyLibraryChanged()
    }

    private var pocketsSignature: String? = null
    private val pocketsRefreshing = java.util.concurrent.atomic.AtomicBoolean(false)

    /**
     * "Refreshed on root": recompute the wheel's answer off the browse path, then re-notify ONLY when the rows really
     * changed (so the notification can never loop). A failed refresh keeps the previous answer; never throws.
     */
    private fun refreshPocketsAndNotify() {
        val pockets = tree.pockets ?: return
        if (!pocketsRefreshing.compareAndSet(false, true)) return
        scope.launch {
            try {
                refreshPockets()
                val sig = pockets.signature()
                if (sig != pocketsSignature) {
                    pocketsSignature = sig
                    notifyLibraryChanged()
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
            } finally {
                pocketsRefreshing.set(false)
            }
        }
    }

    fun getItem(mediaId: String): AutoNode? = tree.item(mediaId)

    /** For You tile drill-ins a browser has opened: re-notified with the tabs so they never go stale. */
    private val openForYouTiles = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    fun getChildren(parentId: String, page: Int, pageSize: Int): List<AutoNode>? {
        val id = AutoId.decode(parentId)
        if (id is AutoId.ForYouTile) openForYouTiles += parentId
        if (id is AutoId.Tab && id.tab == AutoId.Tab.Which.FOR_YOU) refreshPocketsAndNotify()
        if (id is AutoId.AddTo) {
            val all = addTargets.nodes(id.songId)
            return window(all, page, pageSize)
        }
        return tree.children(parentId, page, pageSize)
    }

    private fun window(all: List<AutoNode>, page: Int, size: Int): List<AutoNode> {
        if (size == Int.MAX_VALUE) return if (page == 0) all else emptyList()
        val from = (page.toLong() * size).coerceAtMost(all.size.toLong()).toInt()
        return all.subList(from, minOf(all.size, from + size))
    }

    fun search(query: String): List<AutoNode> = tree.search(query)

    /** The catalog became usable: replace the single "Loading…" child. Idempotent. */
    fun onCatalogReady() {
        if (notifiedReady) return
        notifiedReady = true
        notifyLibraryChanged()
    }

    /** Collections / sign-in / held row changed: re-notify the root and tabs (and [extra] parents) with real counts. */
    fun notifyLibraryChanged(vararg extra: String) {
        if (!notifiedReady) return
        val parents = (listOf(AutoId.Root.encoded) + AutoId.Tab.Which.entries.filter { it != AutoId.Tab.Which.FOR_YOU || tree.hasForYouTab }.map { AutoId.Tab(it).encoded } + openForYouTiles + extra).distinct()
        parents.forEach { notifyChildrenChanged(it, tree.children(it, 0, Int.MAX_VALUE)?.size ?: 0) }
    }

    private var upNextSignature: String? = null
    private var upNextCount = 0
    private var upNextShown: Boolean? = null // null = never evaluated (treated as hidden)

    /**
     * The sequencer's queue or cursor changed (SequencerListener.onQueueChanged / onTransition / session start+end).
     * Re-notifies `upnext` ONLY when the row identities/order changed, and the root + tabs when the tab appeared or
     * vanished (a played-through queue empties it). Safe to over-call.
     */
    fun onUpNextChanged() {
        val up = tree.upNext ?: return
        val sig = up.signature()
        if (sig == upNextSignature) return
        upNextSignature = sig
        val shown = sig.isNotEmpty()
        val countChanged = upNextCount != up.count()
        upNextCount = up.count()
        val flipped = (upNextShown ?: false) != shown
        upNextShown = shown
        if (!notifiedReady) return
        // Appeared/vanished or the count changed: the root/Playlists subtitle + childCount are stale too.
        if (flipped || countChanged) notifyLibraryChanged(AutoId.UpNext.encoded)
        else notifyChildrenChanged(AutoId.UpNext.encoded, up.rows().size)
    }

    /** A per-row Up Next command button. Returns false when it is not ours / the row is gone (the host shows an error). */
    fun upNextCommand(action: String, mediaId: String): Boolean {
        val id = AutoId.decode(mediaId) as? AutoId.UpNextRow ?: return false
        val up = tree.upNext ?: return false
        val ok = up.command(action, id.uid)
        if (ok) onUpNextChanged()
        return ok
    }

    fun isOurs(mediaId: String): Boolean = AutoId.decode(mediaId) != null

    /**
     * A row was selected in the car. Returns null when [mediaId] is not ours; otherwise the action job (already
     * complete for rows that do nothing). Unplayable songs only toast: playback is never attempted.
     */
    fun select(mediaId: String): Job? {
        val id = AutoId.decode(mediaId) ?: return null
        return when (id) {
            is AutoId.PlayAll -> run { player.playCollection(id.ref, shuffle = false) }
            is AutoId.ShuffleAll -> run { player.playCollection(id.ref, shuffle = true) }
            is AutoId.SmartShuffleAll -> run { player.playCollectionSmart(id.ref) }
            AutoId.Continue -> run { player.resumeHeld() }
            is AutoId.Mix -> {
                val mix = tree.mix
                if (mix == null) done() else run { mix.select(id)?.let(toast) }
            }
            AutoId.PocketList, AutoId.UpNext -> done()
            // Up Next row tap = Play now (jumpToUpcoming by uid). A stale row (already played/removed) only toasts.
            is AutoId.UpNextRow -> {
                if (tree.upNext?.playNow(id.uid) != true) fail("That song already played")
                done()
            }
            AutoId.PocketNow, is AutoId.PocketMoment -> run { playPocket(id) }
            is AutoId.ForYouTile, is AutoId.ForYouAll -> run { playForYou(id) }
            is AutoId.ForYouRow -> guardPlayable(mediaId) { playForYou(id) }
            is AutoId.Song -> guardPlayable(mediaId) { player.playSong(id.ref, id.songId) }
            is AutoId.Solo -> guardPlayable(mediaId) { player.playSolo(id.songId) }
            is AutoId.AddTarget -> run {
                val name = addTargets.add(id.songId, id.targetKind, id.targetId)
                if (name != null) {
                    toast("Added to $name")
                    notifyLibraryChanged(AutoId.Collection(AutoCollectionRef(
                        if (id.targetKind == AutoTargetKind.POCKET) AutoCollectionKind.POCKET else AutoCollectionKind.PLAYLIST,
                        id.targetId)).encoded)
                } else fail("Couldn't add that")
            }
            else -> done()
        }
    }

    /** Never an empty player: a failure is an [AutoPlayException] the [run] wrapper turns into a toast + car error. */
    private suspend fun playPocket(id: AutoId) {
        when (val plan = tree.pockets?.plan(id)) {
            AutoPocketPlay.ForNow -> player.playPocketForNow()
            is AutoPocketPlay.Moment -> player.playPocketMoment(plan.key)
            null -> throw AutoPlayException("Nothing to play here yet")
        }
    }

    private suspend fun playForYou(id: AutoId) {
        when (val plan = tree.forYou?.plan(id)) {
            is AutoForYouPlay.Songs -> player.playForYouSongs(plan.ids, plan.name, plan.scope, plan.shuffle)
            is AutoForYouPlay.Releases -> player.playReleases(plan.releaseIds, plan.shuffle)
            null -> throw AutoPlayException("Nothing to play here yet")
        }
    }

    private fun guardPlayable(mediaId: String, body: suspend () -> Unit): Job {
        if (tree.item(mediaId)?.playable != true) {
            fail(AutoBrowseTree.UNAVAILABLE)
            return done()
        }
        return run(body)
    }

    private fun done(): Job = Job().also { it.complete() }

    private fun run(body: suspend () -> Unit): Job = scope.launch {
        try {
            body()
        } catch (e: CancellationException) {
            throw e
        } catch (e: AutoPlayException) {
            e.message?.let(::fail)
        } catch (_: Exception) {
            fail("Couldn't do that")
        }
    }

    private fun fail(msg: String) { toast(msg); carError(msg) }

    /**
     * The custom "Add to…" browser action on a song row: returns the chooser node id the host should open
     * (pockets then playlists; a tap on a target is the add), or null for a row that is not a song.
     */
    fun addToChooserNode(mediaId: String): String? = when (val id = AutoId.decode(mediaId)) {
        is AutoId.Song -> AutoId.AddTo(id.songId).encoded
        is AutoId.Solo -> AutoId.AddTo(id.songId).encoded
        is AutoId.ForYouRow -> tree.forYou?.songIdOf(id)?.let { AutoId.AddTo(it).encoded }
        else -> null
    }

    companion object {
        /** androidx.media.utils.MediaConstants.BROWSER_ROOT_HINTS_KEY_ROOT_CHILDREN_LIMIT (media-utils is not a dependency). */
        const val KEY_ROOT_CHILDREN_LIMIT = "androidx.media.MediaBrowserCompat.Extras.KEY_ROOT_CHILDREN_LIMIT"
        const val ACTION_ADD_TO = "pdj.addTo"
        const val ADD_TO_LABEL = "Add to…"
        /** Android Auto honours this extra on a custom-action result to open a browse node. */
        const val KEY_RESULT_BROWSE_NODE = "androidx.media.utils.extras.KEY_CUSTOM_BROWSER_ACTION_RESULT_BROWSE_NODE"

        /** Maps a platform-free node to a Media3 item (browse metadata only: no uri, the sequencer plays). */
        fun toMediaItem(n: AutoNode): MediaItem {
            val extras = Bundle()
            n.childBrowsableStyle?.let { extras.putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_BROWSABLE, it.value) }
            n.childPlayableStyle?.let { extras.putInt(MediaConstants.EXTRAS_KEY_CONTENT_STYLE_PLAYABLE, it.value) }
            val md = MediaMetadata.Builder()
                .setTitle(n.title)
                .setSubtitle(n.subtitle)
                .setIsBrowsable(n.browsable)
                .setIsPlayable(n.playable)
                .setExtras(extras)
            n.subtitle?.let { md.setArtist(it) }
            (AutoArtwork.httpsOrNull(n.artUrl) ?: n.artUrl?.takeIf(AutoJukeboxQr::isContentArt))?.let { md.setArtworkUri(android.net.Uri.parse(it)) }
            if (n.addToAction) md.setSupportedCommands(listOf(ACTION_ADD_TO))
            if (n.upNextActions) md.setSupportedCommands(AutoUpNext.ACTIONS)
            return MediaItem.Builder().setMediaId(n.id).setMediaMetadata(md.build()).build()
        }
    }
}
