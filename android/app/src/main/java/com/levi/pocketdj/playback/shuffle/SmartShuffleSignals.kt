package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.collections.Harmonics
import com.levi.pocketdj.data.games.inthepocket.InThePocketScorer
import com.levi.pocketdj.data.recs.SimilarityFamilies
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.JsonUnquotedLiteral

/**
 * The LISTENING SESSION a smart shuffle learns inside (iOS `SmartShuffleSession`): a bag of decayed skip / listen / like
 * events that shape the not-yet-played tail, which ends when the listener is at a different known place or after
 * [SmartShuffleSignals.Config.idleResetMs] with no music. Pure values; the clock and the place are always passed in.
 * [seed] is a UInt64: iOS writes it as a JSON NUMBER, so it is read/written as the original literal (>= 2^63 survives).
 */
@Serializable
data class SmartShuffleSession(
    val id: String,
    val startedAtMs: Double,
    val lastActiveAtMs: Double,
    val placeId: String? = null,
    @Serializable(with = ULongNumberSerializer::class) val seed: ULong,
    val events: List<Event> = emptyList(),
) {
    /** Signed: negative = skip / dislike, positive = full listen / like. */
    @Serializable
    data class Event(
        val songId: String,
        val atMs: Double,
        val strength: Double,
        val artistKeys: List<String> = emptyList(),
        val albumId: String? = null,
        val genre: String? = null,
        val bpm: Double? = null,
        val camelot: String? = null,
        val sentiment: List<String> = emptyList(),
    )
}

/** UInt64 as a bare JSON number (a string is accepted on read). */
@OptIn(ExperimentalSerializationApi::class)
object ULongNumberSerializer : KSerializer<ULong> {
    override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor("ULongNumber", PrimitiveKind.STRING)
    override fun deserialize(decoder: Decoder): ULong {
        val el = (decoder as? JsonDecoder)?.decodeJsonElement()
        return (el as? JsonPrimitive)?.content?.toULongOrNull() ?: 0uL
    }
    override fun serialize(encoder: Encoder, value: ULong) {
        if (encoder is JsonEncoder) encoder.encodeJsonElement(JsonUnquotedLiteral(value.toString()))
        else encoder.encodeString(value.toString())
    }
}

object SmartShuffleSignals {
    const val MAX_EVENTS = 200

    data class Config(
        /** Below this played fraction a skip is a FAST skip (strongest negative). */
        val fastSkipFraction: Double = 0.15,
        /** Below this fraction an advance-away is a skip (SkipTracker's rule, strict `<`). */
        val skipFraction: Double = 0.5,
        /** At or above this fraction a track counts as listened through. */
        val completeFraction: Double = 0.9,
        val fastSkip: Double = -1.0,
        val skip: Double = -0.6,
        val partial: Double = 0.0,
        val complete: Double = 0.5,
        val like: Double = 1.0,
        val dislike: Double = -1.0,
        /** An event's weight halves every [halfLifeMs]. */
        val halfLifeMs: Double = 30.0 * 60_000,
        /** No music for this long ends the listening session. */
        val idleResetMs: Double = 30.0 * 60_000,
        /** Similarity floor: below it a song is "unrelated" to an event (0 pull). */
        val minSim: Double = 0.5,
    )

    enum class Reset { IDLE, NEW_PLACE }

    /** The signed strength of one playback outcome (the explicit, testable threshold). */
    fun strength(skipped: Boolean, fraction: Double, c: Config = Config()): Double {
        val f = if (fraction.isFinite()) min(1.0, max(0.0, fraction)) else 0.0
        if (f < c.fastSkipFraction) return c.fastSkip
        if (skipped || f < c.skipFraction) return c.skip
        if (f >= c.completeFraction) return c.complete
        return c.partial
    }

    /**
     * Has the session ended? IDLE at [Config.idleResetMs] of silence; NEW_PLACE only when BOTH place ids are known and
     * differ - a null place (location off / unknown) or a trip never resets.
     */
    fun expiry(s: SmartShuffleSession, nowMs: Double, placeId: String?, c: Config = Config()): Reset? {
        if (nowMs - s.lastActiveAtMs >= c.idleResetMs) return Reset.IDLE
        val a = s.placeId
        if (a != null && placeId != null && a != placeId) return Reset.NEW_PLACE
        return null
    }

    /** The session with a first-known place adopted (null stays null; a known place is never replaced here). */
    fun adopting(s: SmartShuffleSession, placeId: String?): SmartShuffleSession =
        if (s.placeId == null && placeId != null) s.copy(placeId = placeId) else s

    /** Pull of the session on [t], in -1..1: sum(strength * 0.5^(age/halfLife) * sim), clamped. */
    fun affinity(t: SmartShuffle.Track, s: SmartShuffleSession, nowMs: Double, c: Config = Config()): Double {
        if (s.events.isEmpty()) return 0.0
        var sum = 0.0
        for (e in s.events) {
            val age = max(0.0, nowMs - e.atMs)
            val decay = 0.5.pow(age / c.halfLifeMs)
            val w = e.strength * decay
            if (abs(w) < 1e-4) continue
            val sim = similarity(t, e, c)
            if (sim > 0) sum += w * sim
        }
        return min(1.0, max(-1.0, sum))
    }

    /**
     * 1 for a shared artist key, 0.8 for the same album, else the mean of the known parts (genre, tempo, key, sentiment),
     * rescaled so the [Config.minSim] floor maps to 0 and a perfect match to 1.
     */
    fun similarity(t: SmartShuffle.Track, e: SmartShuffleSession.Event, c: Config): Double {
        if (t.artistKeys.isNotEmpty() && e.artistKeys.isNotEmpty() && t.artistKeys.any { it in e.artistKeys }) return 1.0
        val ta = t.albumId
        if (ta != null && ta == e.albumId) return 0.8
        val parts = ArrayList<Double>(4)
        val tg = t.genre; val eg = e.genre
        if (tg != null && eg != null) parts.add(if (tg == eg) 1.0 else 0.0)
        val fa = InThePocketScorer.foldBpm(t.bpm); val fb = InThePocketScorer.foldBpm(e.bpm)
        if (fa != null && fb != null) parts.add(exp(-abs(fa - fb) / 10))
        val ca = t.camelot; val cb = e.camelot
        if (ca != null && cb != null) parts.add(SimilarityFamilies.camelotRelatedness(ca, cb))
        if (t.sentiment.isNotEmpty() && e.sentiment.isNotEmpty()) parts.add(1 - Harmonics.sentimentDistance(t.sentiment, e.sentiment))
        if (parts.isEmpty()) return 0.0
        val m = parts.sum() / parts.size
        if (m <= c.minSim) return 0.0
        return (m - c.minSim) / max(1e-9, 1 - c.minSim)
    }

    /** The session with [e] appended (capped, oldest dropped) and the activity clock advanced. */
    fun recording(s: SmartShuffleSession, e: SmartShuffleSession.Event): SmartShuffleSession {
        val ev = (s.events + e).let { if (it.size > MAX_EVENTS) it.drop(it.size - MAX_EVENTS) else it }
        return s.copy(events = ev, lastActiveAtMs = max(s.lastActiveAtMs, e.atMs))
    }

    /** The session's activity clock advanced (music is playing) - never backwards. */
    fun touching(s: SmartShuffleSession, nowMs: Double): SmartShuffleSession =
        if (nowMs > s.lastActiveAtMs) s.copy(lastActiveAtMs = nowMs) else s
}
