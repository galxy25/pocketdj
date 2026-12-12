package com.levi.pocketdj.data.edition

import com.levi.pocketdj.data.catalog.CatalogService
import com.levi.pocketdj.data.catalog.IndexSong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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
 * Memoized, offline-first loader for the credits document (same contract as the catalog indexes via
 * [CatalogService.loadDocument]: conditional GET, cache only after a valid decode, last-good on failure). Never
 * throws; a cold offline start stays [BlackArtistCredits.NOT_LOADED].
 */
class BlackArtistCreditsStore(
    private val service: CatalogService,
    private val urlProvider: () -> String,
) {
    private val mutex = Mutex()
    private val _state = MutableStateFlow(BlackArtistCredits.NOT_LOADED)
    val state: StateFlow<BlackArtistCredits> = _state.asStateFlow()

    suspend fun refresh(): BlackArtistCredits = mutex.withLock {
        val prior = _state.value
        val result = try {
            service.loadDocument(urlProvider(), warm = prior.loaded, decode = BlackOnly::decode)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            null
        }
        val set = result?.value
        if (set != null) _state.value = BlackArtistCredits(set, loaded = true)
        _state.value
    }
}
