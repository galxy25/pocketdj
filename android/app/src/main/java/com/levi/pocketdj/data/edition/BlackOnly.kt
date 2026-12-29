package com.levi.pocketdj.data.edition

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.playback.sequencer.BLACK_ONLY_NOT_LOADED_NOTICE
import com.levi.pocketdj.playback.sequencer.BLACK_ONLY_SKIP_NOTICE
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * The `black-artist-credits.json` list (docs/design/black-artists-only.md): the EXACT raw artist strings whose
 * credit is eligible-black. The list holds positives only; there is no inverse anywhere.
 */
data class BlackArtistCredits(val credits: Set<String> = emptySet(), val loaded: Boolean = false) {
    companion object {
        val NOT_LOADED = BlackArtistCredits()
    }
}

/** THE Black-artists-only rule (pure). ON skips everything that is not an exact eligible-black credit. */
object BlackOnly {
    /**
     * Skipped when the list is not loaded (never fails open), the song is unknown to the catalog, or its
     * artist string is not an EXACT member of the credits. Collab credits are resolved by the data file.
     */
    fun isSkipped(song: IndexSong?, credits: BlackArtistCredits): Boolean =
        !credits.loaded || song == null || song.artist !in credits.credits

    /** The ids a black-only run keeps, in order (unknown ids and every non-credit are dropped). */
    fun filter(ids: List<String>, songsById: Map<String, IndexSong>, credits: BlackArtistCredits): List<String> =
        ids.filterNot { isSkipped(songsById[it], credits) }

    /** Decode `black-artist-credits.json`; null = undecodable (never cached). Only `credits` is read. */
    fun decode(bytes: ByteArray): Set<String>? {
        val root = runCatching { Json.parseToJsonElement(bytes.decodeToString()) }.getOrNull() as? JsonObject
            ?: return null
        val list = root["credits"] as? JsonArray ?: return null
        return list.mapNotNullTo(HashSet()) { (it as? JsonPrimitive)?.takeIf { p -> p.isString }?.contentOrNull }
    }
}

/**
 * Playback entry points the sequencer does not cover (single ▶, album queue, jukebox stream). Pure, so the rule is
 * unit-tested; PlaybackController only applies the verdict. Off = no effect. Never fails open.
 */
object BlackOnlyGate {
    sealed interface Verdict {
        data object Allow : Verdict
        data class Refuse(val notice: String) : Verdict
    }

    fun single(session: Boolean, song: IndexSong?, credits: BlackArtistCredits): Verdict = when {
        !session -> Verdict.Allow
        !credits.loaded -> Verdict.Refuse(BLACK_ONLY_NOT_LOADED_NOTICE)
        BlackOnly.isSkipped(song, credits) -> Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE)
        else -> Verdict.Allow
    }

    /** Album queue: only black rows survive; a not-loaded list keeps nothing. */
    fun <T> filterAlbum(session: Boolean, items: List<T>, songOf: (T) -> IndexSong?, credits: BlackArtistCredits): List<T> = when {
        !session -> items
        !credits.loaded -> emptyList()
        else -> items.filter { !BlackOnly.isSkipped(songOf(it), credits) }
    }

    /** A jukebox stream has no song record: it plays only when its artist is an exact eligible-black credit. */
    fun stream(session: Boolean, artist: String?, credits: BlackArtistCredits): Verdict = when {
        !session -> Verdict.Allow
        !credits.loaded -> Verdict.Refuse(BLACK_ONLY_NOT_LOADED_NOTICE)
        artist.isNullOrBlank() || artist !in credits.credits -> Verdict.Refuse(BLACK_ONLY_SKIP_NOTICE)
        else -> Verdict.Allow
    }
}

/**
 * The credit list, offline-first. Two sources, neither holds a lock another caller waits on:
 * - [cached] reads the disk copy (lock-free, on IO); a cold cache stays NOT_LOADED.
 * - [fetch] is the network, given a hard timeout. It must be interruptible (the app wires OkHttp through
 *   runInterruptible + callTimeout) so [ensureLoaded] can actually return on time.
 * A bad or missing document never replaces a good loaded list. Never throws.
 */
class BlackArtistCreditsStore(
    private val cached: () -> ByteArray?,
    private val fetch: suspend (timeoutMs: Long) -> ByteArray?,
    private val save: (ByteArray) -> Unit = {},
    /** Where the disk read runs; tests pass an inline dispatcher so virtual time is not advanced by a thread hop. */
    private val io: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.IO,
    /** Wall clock for the foreground throttle; tests pass a hand-moved clock. */
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _state = MutableStateFlow(BlackArtistCredits.NOT_LOADED)
    val state: StateFlow<BlackArtistCredits> = _state.asStateFlow()

    /** When the last network attempt began (launch, foreground, or a play-time refresh). Null until the first. */
    private val attemptLock = Any()
    private var lastAttemptMs: Long? = null

    /** Disk cache only. Takes no lock, so it never waits behind a network refresh. */
    suspend fun loadCached(): BlackArtistCredits {
        if (_state.value.loaded) return _state.value
        val bytes = runCatching { withContext(io) { cached() } }.getOrNull()
        bytes?.let { BlackOnly.decode(it) }?.let { set -> if (!_state.value.loaded) _state.value = BlackArtistCredits(set, loaded = true) }
        return _state.value
    }

    /**
     * Foreground refresh (ON_START). The network runs unless the last attempt began under [REFRESH_INTERVAL_MS]
     * ago. A changed list reaches the same consumers as the launch load, because both go through [state] and
     * [state] only emits when the set really changes (an identical list is an equal data class, no emission).
     */
    suspend fun refreshIfStale(): BlackArtistCredits {
        if (!claimAttempt(throttleMs = REFRESH_INTERVAL_MS)) return _state.value
        return fetchAndInstall(LAUNCH_TIMEOUT_MS)
    }

    /** Network refresh with a [timeoutMs] cap (launch uses the long cap; a play never waits on it). */
    suspend fun refresh(timeoutMs: Long = LAUNCH_TIMEOUT_MS): BlackArtistCredits {
        claimAttempt(throttleMs = null)
        return fetchAndInstall(timeoutMs)
    }

    /**
     * Records an attempt and reports whether it may run. With a [throttleMs], an attempt that began inside that
     * window is refused. The check and the mark happen under one lock, so two foregrounds cannot both pass.
     */
    private fun claimAttempt(throttleMs: Long?): Boolean = synchronized(attemptLock) {
        val last = lastAttemptMs
        if (throttleMs != null && last != null && now() - last < throttleMs) return@synchronized false
        lastAttemptMs = now()
        true
    }

    private suspend fun fetchAndInstall(timeoutMs: Long): BlackArtistCredits {
        val bytes = try {
            withTimeoutOrNull(timeoutMs) { fetch(timeoutMs) }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        val set = bytes?.let { BlackOnly.decode(it) }
        if (set != null) {
            _state.value = BlackArtistCredits(set, loaded = true)
            runCatching { save(bytes) }
        }
        return _state.value
    }

    /**
     * Credits for a decision that cannot wait: cache first, then the network for at most [timeoutMs] (default 3 s).
     * Returns whatever is loaded; NOT_LOADED keeps the switch fail-closed.
     */
    suspend fun ensureLoaded(timeoutMs: Long = ENSURE_TIMEOUT_MS): BlackArtistCredits {
        if (_state.value.loaded) return _state.value
        loadCached()
        if (_state.value.loaded) return _state.value
        runCatching { refresh(timeoutMs) }
        return _state.value
    }

    companion object {
        const val ENSURE_TIMEOUT_MS: Long = 3_000
        const val LAUNCH_TIMEOUT_MS: Long = 20_000
        /** Minimum gap between foreground refreshes (the nightly is the backstop). Matches the iOS value. */
        const val REFRESH_INTERVAL_MS: Long = 10 * 60 * 1000L
    }
}
