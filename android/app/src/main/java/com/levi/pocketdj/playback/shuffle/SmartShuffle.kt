package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.collections.Harmonics
import com.levi.pocketdj.data.edition.SongVariant
import com.levi.pocketdj.data.games.inthepocket.InThePocketScorer
import com.levi.pocketdj.data.games.inthepocket.SplitMix64
import com.levi.pocketdj.data.recs.SimilarityFamilies
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

/**
 * SMART SHUFFLE - the pure ordering core (iOS `SmartShuffle`). One function ([order]) re-orders a run's UPCOMING rows;
 * the initial smart play, toggling to smart, a repeat-all wrap and every skip-adaptive re-plan all call it. History and
 * the current row are never passed in (only a short `context` tail, read-only), so they cannot move.
 *
 *  1. SPACING - no artist (credit keys) inside `artistSpacing - 1` slots of itself and no album inside `albumSpacing`
 *     slots, with a relaxation ladder when the set can't satisfy it, plus a feasibility rule and an urgency rule so
 *     there is never an avoidable close pair.
 *  2. FLOW - among the best-scored `lookahead` eligible rows, prefer the one that follows the previous song best:
 *     tempo (half/double aware), Camelot adjacency, energy (timbre), mood, genre. Unknown parts drop out of the
 *     weighted mean, so a feature-less library degrades to freshness-weighted random with spacing.
 *  3. FRESHNESS - recently played songs score lower; skip-heavy songs a bit lower.
 *  4. SESSION - [SmartShuffleSignals.affinity] pulls songs like the ones just listened to earlier and songs like the
 *     ones just skipped later (never dropped: every source row survives).
 *  5. SPRINKLE - optionally one recommended song after every `recEvery` rows.
 *
 * Randomness is a per-song JITTER, `unit(SplitMix64(seed ^ fnv1a(songId)))`, not a draw sequence: re-planning with
 * unchanged signals returns the SAME order, and a different seed returns a different one.
 */
object SmartShuffle {

    data class Track(
        val uid: String,
        val songId: String,
        val artistKeys: List<String> = emptyList(),
        val albumId: String? = null,
        val bpm: Double? = null,
        val camelot: String? = null,
        val genre: String? = null,
        val year: Int? = null,
        val sentiment: List<String> = emptyList(),
        /** Timbre axes (loud, punch, busy, dynamic ...). */
        val timbre: Map<String, Double>? = null,
        val lastPlayedMs: Double? = null,
        val plays: Int = 0,
        val skips: Int = 0,
        /** A sprinkled recommendation (not part of the source list). */
        val isRec: Boolean = false,
        /** Pinned to its absolute slot (the next-up pick, a row mid-rip ...). */
        val fixed: Boolean = false,
    )

    data class Config(
        val artistSpacing: Int = 4,
        val albumSpacing: Int = 2,
        val lookahead: Int = 32,
        val recEvery: Int = 5,
        val recLeadIn: Int = 3,
        val maxRecs: Int = 30,
        val recentDays: Double = 14.0,
        val wFresh: Double = 0.8,
        val wJitter: Double = 0.6,
        val wSkipHistory: Double = 0.3,
        val wFlow: Double = 1.0,
        val wSession: Double = 1.5,
        val wOrder: Double = 0.05,
        val recDropAffinity: Double = -0.4,
        val signals: SmartShuffleSignals.Config = SmartShuffleSignals.Config(),
    )

    class Input(
        /** The last `artistSpacing - 1` PLAYED rows + the current one (oldest first). Read-only. */
        val context: List<Track> = emptyList(),
        val upcoming: List<Track>,
        /** Recommendation candidates (best first). Empty = no sprinkle. */
        val recs: List<Track> = emptyList(),
        val signals: SmartShuffleSession? = null,
        val config: Config = Config(),
        val nowMs: Double,
        val seed: ULong,
        /**
         * The first rows AFTER the planned window (read-only), so the last planned rows are spacing-checked against
         * what follows them. Empty when the window ends the queue.
         */
        val after: List<Track> = emptyList(),
    )

    data class Output(
        /** The new upcoming order - every non-dropped input uid once, plus [insertedRecs]. */
        val order: List<String>,
        val insertedRecs: List<String>,
        val droppedRecs: List<String>,
    )

    // ---- scoring -------------------------------------------------------------------------------------------------

    fun fnv1a(s: String): ULong {
        var h = 0xcbf29ce484222325uL
        for (b in s.toByteArray(Charsets.UTF_8)) h = (h xor (b.toULong() and 0xFFuL)) * 0x100000001b3uL
        return h
    }

    /** The per-song random draw in [0, 1) - stable for (seed, songId). */
    fun jitter(seed: ULong, songId: String): Double = SplitMix64(seed xor fnv1a(songId)).nextUnit()

    /** 0 for a never-played song, ramping to 1 for one played just now, 0 again past `recentDays`. */
    fun recency(t: Track, nowMs: Double, c: Config): Double {
        val last = t.lastPlayedMs
        if (last == null || last <= 0 || c.recentDays <= 0) return 0.0
        val ageDays = max(0.0, nowMs - last) / 86_400_000.0
        return max(0.0, 1 - ageDays / c.recentDays)
    }

    /** Source-order-independent part of a row's score (flow is added during placement). */
    fun base(t: Track, rank: Int, input: Input): Double {
        val aff = input.signals?.let { SmartShuffleSignals.affinity(t, it, input.nowMs, input.config.signals) } ?: 0.0
        return baseScore(t, rank, max(1, input.upcoming.size), aff, input)
    }

    private fun baseScore(t: Track, rank: Int, n: Int, affinity: Double, input: Input): Double {
        val c = input.config
        val skipRate = t.skips.toDouble() / (t.plays + t.skips + 2).toDouble()
        return c.wJitter * jitter(input.seed, t.songId) +
            c.wFresh * (1 - recency(t, input.nowMs, c)) -
            c.wSkipHistory * skipRate +
            c.wSession * affinity -
            c.wOrder * rank.toDouble() / n.toDouble()
    }

    /**
     * How well [c] follows [p], 0..1 - the weighted mean of the parts both sides know
     * (tempo .35, key .25, energy .20, mood .10, genre .10); 0.5 when nothing is comparable.
     */
    fun flow(c: Track, after: Track?): Double {
        val p = after ?: return 0.5
        var sum = 0.0
        var w = 0.0
        val fa = InThePocketScorer.foldBpm(c.bpm); val fb = InThePocketScorer.foldBpm(p.bpm)
        if (fa != null && fb != null) { sum += 0.35 * exp(-abs(fa - fb) / 10); w += 0.35 }
        val ka = c.camelot; val kb = p.camelot
        if (ka != null && kb != null) { sum += 0.25 * SimilarityFamilies.camelotRelatedness(ka, kb); w += 0.25 }
        val ta = c.timbre; val tb = p.timbre
        if (ta != null && tb != null) {
            val d = energyDistance(ta, tb)
            if (d != null) { sum += 0.20 * exp(-d / SimilarityFamilies.TIMBRE_DECAY); w += 0.20 }
        }
        if (c.sentiment.isNotEmpty() && p.sentiment.isNotEmpty()) {
            sum += 0.10 * (1 - Harmonics.sentimentDistance(c.sentiment, p.sentiment)); w += 0.10
        }
        val ga = c.genre; val gb = p.genre
        if (ga != null && gb != null) { sum += 0.10 * (if (ga == gb) 1.0 else 0.0); w += 0.10 }
        return if (w > 0) sum / w else 0.5
    }

    private val ENERGY_AXES = listOf("loud", "punch", "busy", "dynamic")

    /** RMS distance over the energy axes both vectors carry (>= 2 shared), else null. */
    fun energyDistance(a: Map<String, Double>, b: Map<String, Double>): Double? {
        var s = 0.0
        var n = 0
        for (k in ENERGY_AXES) {
            val x = a[k] ?: continue
            val y = b[k] ?: continue
            if (!x.isFinite() || !y.isFinite()) continue
            s += (x - y) * (x - y); n++
        }
        return if (n >= 2) sqrt(s / n) else null
    }

    // ---- ordering ------------------------------------------------------------------------------------------------

    private class Free(val t: Track, val rank: Int, val base: Double)

    fun order(input: Input): Output {
        val cfg = input.config
        val up = input.upcoming
        val n = up.size
        if (n == 0) return Output(emptyList(), emptyList(), emptyList())
        val sig = input.signals
        val hasSignals = sig != null && sig.events.isNotEmpty()
        fun affinity(t: Track): Double =
            if (!hasSignals || sig == null) 0.0 else SmartShuffleSignals.affinity(t, sig, input.nowMs, cfg.signals)

        // Rows before the last fixed one keep their slot count: a free rec in that zone is pinned too
        // (only recs AFTER it may be dropped / re-seated).
        val lastFixed = up.indexOfLast { it.fixed }
        // A rec that is already in the queue keeps its place: srcBefore = how many source rows precede it (a re-plan never
        // pushes it back behind a lead-in).
        val keptRecs = ArrayList<Pair<Track, Int>>()
        var removedBefore = 0
        val dropped = ArrayList<String>()
        val slotRows = arrayOfNulls<Track>(max(0, lastFixed + 1))
        val free = ArrayList<Free>(n)
        var hadRecs = false
        for ((i, t) in up.withIndex()) {
            if (t.isRec) hadRecs = true
            if (t.fixed || (t.isRec && i <= lastFixed)) {
                if (i <= lastFixed) slotRows[i] = t
                continue
            }
            if (t.isRec) {
                if (affinity(t) <= cfg.recDropAffinity) dropped.add(t.uid) else keptRecs.add(Pair(t, i - removedBefore))
                removedBefore++
                continue
            }
            free.add(Free(t, i, baseScore(t, i, n, affinity(t), input)))
        }
        free.sortWith { a, b ->
            when {
                a.base != b.base -> b.base.compareTo(a.base)
                a.t.songId != b.t.songId -> a.t.songId.compareTo(b.t.songId)
                else -> a.rank.compareTo(b.rank)
            }
        }
        val seq = place(free, slotRows, input)
        // The greedy pass can still end a tail with two of one artist / album jammed together: swap-repair it (pinned slot
        // rows and the read-only context / `after` rows never move).
        repair(seq, BooleanArray(seq.size) { it < slotRows.size && slotRows[it] != null }, input.context, input.after, cfg)

        // ---- sprinkle ----------------------------------------------------------------------------------------------
        if (hadRecs) return Output(reseat(keptRecs, seq, input.context, cfg).map { it.uid }, emptyList(), dropped)
        val recPool = ArrayList<Track>()
        if (input.recs.isNotEmpty() && cfg.recEvery > 0) {
            val seen = HashSet<String>()
            for (t in seq) seen.add(SongVariant.baseId(t.songId))
            for (t in input.context) seen.add(SongVariant.baseId(t.songId))
            for (r in input.recs) {
                if (seen.add(SongVariant.baseId(r.songId))) recPool.add(r.copy(isRec = true, fixed = false))
            }
        }
        if (recPool.isEmpty() || cfg.recEvery <= 0) return Output(seq.map { it.uid }, emptyList(), dropped)
        val cap = min(cfg.maxRecs, seq.size / max(1, cfg.recEvery))
        val out = ArrayList<Track>(seq.size + min(cap, recPool.size))
        val inserted = ArrayList<String>()
        var placedRecs = 0
        var sinceRec = 0
        val minInsert = lastFixed + 1
        val leadIn = max(1, cfg.recLeadIn)
        val every = max(1, cfg.recEvery)
        val reach = max(max(cfg.artistSpacing - 1, cfg.albumSpacing), 0)
        for ((k, t) in seq.withIndex()) {
            out.add(t)
            sinceRec++
            val threshold = if (placedRecs == 0) leadIn else every
            if (sinceRec < threshold || out.size < max(minInsert, leadIn) || k >= seq.size - 1 ||
                placedRecs >= cap || recPool.isEmpty()
            ) continue
            val pick = pickRec(recPool, out, seq.subList(k + 1, min(seq.size, k + 1 + reach)), input.context, cfg) ?: continue
            out.add(pick)
            inserted.add(pick.uid)
            placedRecs++
            sinceRec = 0
        }
        return Output(out.map { it.uid }, inserted, dropped)
    }

    // ---- recs ----------------------------------------------------------------------------------------------------

    /** Does [r] break the artist / album spacing against the [back] rows before it or the [ahead] rows after it (nearest first)? */
    private fun recClashes(r: Track, back: List<Track>, ahead: List<Track>, cfg: Config): Boolean {
        val aN = max(0, cfg.artistSpacing - 1)
        val bN = max(0, cfg.albumSpacing)
        val n = max(aN, bN)
        fun hits(t: Track, d: Int): Boolean {
            if (d <= aN && r.artistKeys.isNotEmpty() && t.artistKeys.any { it in r.artistKeys }) return true
            val a = r.albumId
            return d <= bN && a != null && a == t.albumId
        }
        for ((d, t) in back.takeLast(n).asReversed().withIndex()) if (hits(t, d + 1)) return true
        for ((d, t) in ahead.take(n).withIndex()) if (hits(t, d + 1)) return true
        return false
    }

    /**
     * Put the recs that are ALREADY in the queue back at the same source-row offset they had (a re-plan never sends one
     * behind a fresh lead-in, and never drops one for want of a seat). A rec whose slot now clashes with its neighbours
     * slides up to three rows later.
     */
    private fun reseat(recs: List<Pair<Track, Int>>, seq: List<Track>, context: List<Track>, cfg: Config): List<Track> {
        if (recs.isEmpty()) return seq
        val reach = max(max(cfg.artistSpacing - 1, cfg.albumSpacing), 0)
        val out = ArrayList<Track>(seq.size + recs.size)
        var ri = 0
        var waited = 0
        for (k in 0..seq.size) {
            while (ri < recs.size && recs[ri].second <= k) {
                val back = (context + out).takeLast(reach)
                val clash = k < seq.size && recClashes(recs[ri].first, back, seq.subList(k, min(seq.size, k + reach)), cfg)
                if (clash && waited < 3) { waited++; break }
                out.add(recs[ri].first); ri++; waited = 0
            }
            if (k < seq.size) out.add(seq[k])
        }
        return out
    }

    /** The best flow fit among the first four spacing-eligible candidates (removed from the pool). */
    private fun pickRec(pool: MutableList<Track>, out: List<Track>, ahead: List<Track>, context: List<Track>, cfg: Config): Track? {
        val reach = max(max(cfg.artistSpacing - 1, cfg.albumSpacing), 0)
        val back = (context + out).takeLast(reach)
        val cands = ArrayList<Int>(4)
        for ((i, r) in pool.withIndex()) {
            if (recClashes(r, back, ahead, cfg)) continue
            cands.add(i)
            if (cands.size == 4) break
        }
        if (cands.isEmpty()) return null
        val prev = out.lastOrNull()
        var best = cands[0]
        for (j in 1 until cands.size) {
            val b = cands[j]
            val fa = flow(pool[best], prev)
            val fb = flow(pool[b], prev)
            // iOS: max by (flow, then SMALLER songId wins ties).
            if (fb > fa || (fb == fa && pool[b].songId < pool[best].songId)) best = b
        }
        return pool.removeAt(best)
    }

    // ---- repair --------------------------------------------------------------------------------------------------

    /**
     * Swap-repair a placed sequence (iOS `repair`): while some movable row sits inside another's artist / album spacing,
     * swap it with the nearest other movable row that STRICTLY lowers the weighted violation count (pinned rows, [left]
     * context and [right] rows never move). Monotone, so it terminates; bounded by a work budget and a search radius so an
     * infeasible 26k-row queue stays cheap. [seq] is rewritten in place.
     */
    private fun repair(seq: MutableList<Track>, pinned: BooleanArray, left: List<Track>, right: List<Track>, cfg: Config) {
        val aDist = max(1, cfg.artistSpacing)
        val bDist = max(1, cfg.albumSpacing + 1)
        val reach = max(aDist, bDist)
        val n = seq.size
        val l = left.size
        if (reach < 2 || n < 2) return
        // Compact integer keys (one pass) so the swap search never touches a Track.
        val artistIds = HashMap<String, Int>()
        val albumIds = HashMap<String, Int>()
        val rows = ArrayList<Track>(l + n + right.size).also { it.addAll(left); it.addAll(seq); it.addAll(right) }
        val artists = Array(rows.size) { i -> IntArray(rows[i].artistKeys.size) { k -> artistIds.getOrPut(rows[i].artistKeys[k]) { artistIds.size } } }
        val albums = IntArray(rows.size) { i -> rows[i].albumId?.let { albumIds.getOrPut(it) { albumIds.size } } ?: -1 }
        val perm = IntArray(rows.size) { it }   // position -> row index (swapped, never the rows)
        val hiMovable = l + n
        fun movable(i: Int) = i >= l && i < hiMovable && !pinned[i - l]
        fun clash(x: Int, y: Int): Int {
            val a = perm[x]
            val b = perm[y]
            val d = abs(x - y)
            var w = 0
            if (d < aDist && artists[a].isNotEmpty() && artists[b].isNotEmpty() && artists[a].any { it in artists[b] }) w += aDist - d
            if (d < bDist && albums[a] >= 0 && albums[a] == albums[b]) w += bDist - d
            return w
        }
        /** Violations touching position [x], skipping the pair with [skip]. */
        fun touch(x: Int, skip: Int): Int {
            var c = 0
            val lo = max(0, x - reach + 1)
            val hi = min(rows.size - 1, x + reach - 1)
            for (y in lo..hi) if (y != x && y != skip) c += clash(x, y)
            return c
        }
        fun swap(i: Int, j: Int) { val t = perm[i]; perm[i] = perm[j]; perm[j] = t }
        var budget = 150_000
        val radius = 2_000
        var anySwap = false
        for (pass in 0 until 6) {
            var changed = false
            var i = l
            while (i < hiMovable && budget > 0) {
                val cur = i++
                if (!movable(cur)) continue
                val before0 = touch(cur, -1)
                if (before0 == 0) continue
                var off = 1
                search@ while (off <= radius && budget > 0 && (cur - off >= l || cur + off < hiMovable)) {
                    for (q in intArrayOf(cur - off, cur + off)) {
                        if (!movable(q)) continue
                        budget--
                        val before = before0 + touch(q, cur)
                        swap(cur, q)
                        val after = touch(cur, -1) + touch(q, cur)
                        if (after < before) { changed = true; anySwap = true; break@search }
                        swap(cur, q)
                    }
                    off++
                }
            }
            if (!changed) break
        }
        if (anySwap) for (k in 0 until n) seq[k] = rows[perm[l + k]]
    }

    /**
     * Greedy placement of the free rows (already sorted by base, best first) into the slots the fixed rows leave open.
     * Returns the full source sequence (fixed rows at their slots).
     */
    private fun place(sorted: List<Free>, slotRows: Array<Track?>, input: Input): MutableList<Track> {
        val cfg = input.config
        val nilSlots = slotRows.count { it == null }
        val total = slotRows.size + max(0, sorted.size - nilSlots)
        val taken = BooleanArray(sorted.size)
        var head = 0
        var remaining = sorted.size
        val hist = ArrayList<Track>(input.context)
        val out = ArrayList<Track>(total)

        // Remaining count per primary artist (feasibility rule).
        val artistLeft = HashMap<String, Int>()
        for (r in sorted) r.t.artistKeys.firstOrNull()?.let { artistLeft.merge(it, 1, Int::plus) }
        var maxLeftBound = artistLeft.values.maxOrNull() ?: 0
        // ... and per album (the spacing-urgency rule below).
        val albumLeft = HashMap<String, Int>()
        for (r in sorted) r.t.albumId?.let { albumLeft.merge(it, 1, Int::plus) }
        var maxAlbumBound = albumLeft.values.maxOrNull() ?: 0
        val artistDist = max(1, cfg.artistSpacing) // min distance between two songs of an artist
        val albumDist = max(1, cfg.albumSpacing + 1)

        fun take(i: Int) {
            taken[i] = true
            remaining--
            sorted[i].t.artistKeys.firstOrNull()?.let { artistLeft.merge(it, -1, Int::plus) }
            sorted[i].t.albumId?.let { albumLeft.merge(it, -1, Int::plus) }
            while (head < sorted.size && taken[head]) head++
        }

        for (pos in 0 until total) {
            if (pos < slotRows.size) {
                val f = slotRows[pos]
                if (f != null) { out.add(f); hist.add(f); continue }
            }
            if (remaining <= 0) break
            val prev = hist.lastOrNull()
            val artistWin = HashSet<String>()
            for (t in hist.takeLast(max(0, cfg.artistSpacing - 1))) artistWin.addAll(t.artistKeys)
            val albumWin = HashSet<String>()
            for (t in hist.takeLast(max(0, cfg.albumSpacing))) t.albumId?.let { albumWin.add(it) }
            val prevKeys = HashSet<String>(prev?.artistKeys.orEmpty())

            fun eligible(t: Track, level: Int): Boolean = when (level) {
                0 -> {
                    if (t.artistKeys.isNotEmpty() && t.artistKeys.any { it in artistWin }) false
                    else !(t.albumId?.let { it in albumWin } ?: false)
                }
                1 -> t.artistKeys.isEmpty() || t.artistKeys.none { it in prevKeys }
                else -> true
            }

            fun scan(level: Int, pred: ((Track) -> Boolean)? = null, limit: Int = 600): MutableList<Int> {
                val picks = ArrayList<Int>()
                var scanned = 0
                var i = head
                while (i < sorted.size && picks.size < cfg.lookahead && scanned < limit) {
                    if (!taken[i]) {
                        scanned++
                        val t = sorted[i].t
                        if ((pred == null || pred(t)) && eligible(t, level)) picks.add(i)
                    }
                    i++
                }
                return picks
            }

            var candidates: MutableList<Int> = ArrayList()
            // Feasibility: an artist holding >= ceil(remaining/2) of what is left must go NOW.
            if (remaining >= 2 && remaining <= 2 * maxLeftBound + 1 && pos >= slotRows.size) {
                val need = (remaining + 1) / 2
                var mx = 0
                var mustKey: String? = null
                var mustCount = 0
                for ((k, c) in artistLeft) {
                    if (c <= 0) continue
                    mx = max(mx, c)
                    if (c < need || k in prevKeys) continue
                    if (mustKey == null || c > mustCount || (c == mustCount && k < mustKey)) { mustKey = k; mustCount = c }
                }
                maxLeftBound = mx
                val mk = mustKey
                if (mk != null) candidates = scan(1, { it.artistKeys.firstOrNull() == mk })
            }
            // URGENCY: a group (artist at artistSpacing, album at albumSpacing + 1) holding as many songs as the
            // remaining slots can still seat at its spacing must keep taking its slots, or the tail ends with two of it
            // jammed together. Only groups that can still be placed spacing-clean right now are considered.
            if (candidates.isEmpty() && remaining >= 2) {
                val urgentArtists = HashSet<String>()
                val urgentAlbums = HashSet<String>()
                if (artistDist >= 2 && remaining <= artistDist * maxLeftBound) {
                    val need = (remaining + artistDist - 1) / artistDist
                    var mx = 0
                    for ((k, c) in artistLeft) if (c > 0) { mx = max(mx, c); if (c >= need) urgentArtists.add(k) }
                    maxLeftBound = mx
                }
                if (albumDist >= 2 && remaining <= albumDist * maxAlbumBound) {
                    val need = (remaining + albumDist - 1) / albumDist
                    var mx = 0
                    for ((k, c) in albumLeft) if (c > 0) { mx = max(mx, c); if (c >= need) urgentAlbums.add(k) }
                    maxAlbumBound = mx
                }
                if (urgentArtists.isNotEmpty() || urgentAlbums.isNotEmpty()) {
                    candidates = scan(0, { t ->
                        (t.artistKeys.firstOrNull()?.let { it in urgentArtists } ?: false) ||
                            (t.albumId?.let { it in urgentAlbums } ?: false)
                    }, 4000)
                }
            }
            if (candidates.isEmpty()) {
                candidates = scan(0)
                if (candidates.isEmpty()) candidates = scan(1)
                if (candidates.isEmpty()) candidates = scan(2)
            }
            if (candidates.isEmpty()) break
            var bestI = candidates[0]
            var bestScore = Double.NEGATIVE_INFINITY
            for (i in candidates) {
                val t = sorted[i].t
                val s = sorted[i].base + cfg.wFlow * flow(t, prev)
                if (s > bestScore || (s == bestScore && t.songId < sorted[bestI].t.songId)) { bestScore = s; bestI = i }
            }
            val t = sorted[bestI].t
            take(bestI)
            out.add(t); hist.add(t)
        }
        return out
    }
}
