package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.edition.SongVariant
import com.levi.pocketdj.data.games.inthepocket.InThePocketScorer
import com.levi.pocketdj.data.games.inthepocket.SplitMix64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The pure Smart Shuffle ordering core ([SmartShuffle.order]), mirroring the iOS `SmartShuffleTests` case for case:
 * permutation invariant, spacing, flow, freshness, determinism, recs sprinkle, fixed rows. Everything is seeded.
 */
class SmartShuffleTest {
    private val now = 1_800_000_000_000.0
    private var n = 0

    private fun track(
        i: Int, artist: String? = null, album: String? = null, bpm: Double? = null, camelot: String? = null,
        last: Double? = null, fixed: Boolean = false,
    ) = SmartShuffle.Track(
        uid = "u$i-${n++}", songId = "sng_$i", artistKeys = listOfNotNull(artist), albumId = album, bpm = bpm, camelot = camelot,
        lastPlayedMs = last, fixed = fixed,
    )

    private fun input(
        up: List<SmartShuffle.Track>, recs: List<SmartShuffle.Track> = emptyList(), seed: ULong = 1uL,
        signals: SmartShuffleSession? = null, context: List<SmartShuffle.Track> = emptyList(),
        config: SmartShuffle.Config = SmartShuffle.Config(),
    ) = SmartShuffle.Input(context, up, recs, signals, config, now, seed)

    private fun diverse() = (0 until 120).map { track(it, artist = "a${it % 60}", album = "alb${it % 12}") }

    @Test fun orderIsAPermutation() {
        val up = diverse()
        for (seed in 1..10) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            assertEquals(up.size, out.order.size)
            assertEquals(up.map { it.uid }.toSet(), out.order.toSet())
            assertTrue(out.insertedRecs.isEmpty())
        }
    }

    @Test fun noAdjacentArtistWhenFeasible() {
        val up = (0 until 32).map { track(it, artist = "a${it % 4}") }
        for (seed in 1..30) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            val by = up.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            for (i in 1 until seq.size) assertNotEquals("seed $seed slot $i", seq[i], seq[i - 1])
        }
        // A majority artist (5 of 9) still never touches itself: it takes every other slot.
        val tight = (0 until 9).map { track(it, artist = if (it < 5) "big" else "o$it") }
        for (seed in 1..30) {
            val out = SmartShuffle.order(input(tight, seed = seed.toULong()))
            val by = tight.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            for (i in 1 until seq.size) assertFalse("seed $seed", seq[i] == "big" && seq[i - 1] == "big")
        }
    }

    /** Seeds the greedy pass alone used to miss (two of one artist / album jammed at the tail); the swap-repair keeps them clean. */
    private val formerlyBadDiverse = listOf(87, 415, 676, 737, 859)
    private val formerlyBadAlbum = listOf(688, 1072, 1249, 1281, 1498)
    private val formerlyBadTight = listOf(38, 60, 145, 157, 252)

    @Test fun artistSpacingWindowHoldsOnDiverseSet() {
        val up = diverse()
        for (seed in (1..150) + formerlyBadDiverse) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            val by = up.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            var violations = 0
            for (i in seq.indices) for (d in 1 until 4) if (i - d >= 0 && seq[i - d] == seq[i]) violations++
            assertEquals("seed $seed", 0, violations)
        }
    }

    @Test fun tightArtistSetStaysSpacedAcrossManySeeds() {
        // 8 artists x 5 songs, spacing 4: feasible, and tight at the tail.
        val up = (0 until 40).map { track(it, artist = "a${it % 8}") }
        for (seed in (1..150) + formerlyBadTight) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            val by = up.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            for (i in seq.indices) for (d in 1 until 4) if (i - d >= 0) assertNotEquals("seed $seed slot $i", seq[i - d], seq[i])
        }
    }

    @Test fun albumSpacingWiderThanArtistSpacingHoldsAcrossTheSeam() {
        // albumSpacing 4 (5-slot album distance) with artistSpacing 2: the album window reaches PAST the artist context.
        val cfg = SmartShuffle.Config(artistSpacing = 2, albumSpacing = 4)
        val up = (0 until 40).map { track(it, artist = "x$it", album = "alb${it % 10}") }
        val ctx = (0 until 4).map { track(900 + it, artist = "c$it", album = "alb${7 + it % 3}") }
        for (seed in 1..40) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong(), context = ctx, config = cfg))
            val by = up.associate { it.uid to it.albumId!! }
            val seq = ctx.map { it.albumId!! } + out.order.map { by.getValue(it) }
            for (i in ctx.size until seq.size) for (d in 1..4) if (i - d >= 0) assertNotEquals("seed $seed slot $i", seq[i - d], seq[i])
        }
    }

    @Test fun rightContextRowsAreHonouredAtTheWindowEnd() {
        val up = (0 until 30).map { track(it, artist = "a$it") }
        val after = listOf(track(900, artist = "a5"), track(901, artist = "a6"), track(902, artist = "a7"))
        for (seed in 1..60) {
            val out = SmartShuffle.order(SmartShuffle.Input(emptyList(), up, emptyList(), null, SmartShuffle.Config(), now, seed.toULong(), after))
            val by = up.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            for (k in after.indices) for (i in seq.indices) {
                if ((seq.size - 1 - i) + k + 1 < 4) assertNotEquals("seed $seed: planned row $i vs after[$k]", seq[i], after[k].artistKeys[0])
            }
        }
    }

    @Test fun repairNeverMovesFixedRows() {
        val up = (0 until 24).map { track(it, artist = "a${it % 12}") }.toMutableList()
        up[4] = up[4].copy(fixed = true)
        for (seed in 1..80) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            assertEquals(up[4].uid, out.order[4])
            val by = up.associate { it.uid to it.artistKeys[0] }
            val seq = out.order.map { by.getValue(it) }
            for (i in seq.indices) for (d in 1 until 4) if (i - d >= 0) assertNotEquals("seed $seed slot $i", seq[i - d], seq[i])
        }
    }

    @Test fun contextRowsAreHonouredAtTheSeam() {
        val up = (0 until 20).map { track(it, artist = "a${it % 10}") }
        val current = track(900, artist = "a3")
        for (seed in 1..20) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong(), context = listOf(current)))
            val by = up.associate { it.uid to it.artistKeys[0] }
            assertNotEquals("a3", by[out.order[0]])
        }
    }

    @Test fun albumSpacingHolds() {
        val up = (0 until 60).map { track(it, artist = "x$it", album = "alb${it % 10}") }
        for (seed in (1..150) + formerlyBadAlbum) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            val by = up.associate { it.uid to it.albumId!! }
            val seq = out.order.map { by.getValue(it) }
            for (i in seq.indices) for (d in 1..2) if (i - d >= 0) assertNotEquals("seed $seed slot $i", seq[i - d], seq[i])
        }
    }

    @Test fun sameSeedSameOrderDifferentSeedDiffers() {
        val up = diverse()
        val a = SmartShuffle.order(input(up, seed = 42uL))
        val b = SmartShuffle.order(input(up, seed = 42uL))
        val c = SmartShuffle.order(input(up, seed = 43uL))
        assertEquals(a, b)
        assertNotEquals(a.order, c.order)
    }

    @Test fun rePlanWithUnchangedSignalsIsDeterministic() {
        val up = diverse()
        var s = SmartShuffleSession("s", now - 1000, now - 1000, null, 5uL)
        s = SmartShuffleSignals.recording(s, SmartShuffleSession.Event("sng_0", now - 1000, -1.0, artistKeys = listOf("a0")))
        assertEquals(SmartShuffle.order(input(up, signals = s)), SmartShuffle.order(input(up, signals = s)))
    }

    @Test fun allFeaturesNullIsStillAValidPermutation() {
        val up = (0 until 200).map { track(it) }
        val out = SmartShuffle.order(input(up, seed = 9uL))
        assertEquals(up.map { it.uid }.toSet(), out.order.toSet())
        assertEquals(200, out.order.size)
        assertNotEquals(up.map { it.uid }, out.order) // still shuffled
        assertEquals("nothing known => neutral", 0.5, SmartShuffle.flow(up[0], up[1]), 0.0)
    }

    @Test fun recentlyPlayedSurfacesLater() {
        val recent = now - 86_400_000.0
        val up = (0 until 40).map { track(it, artist = "x$it", last = if (it < 20) recent else null) }
        val recentIds = up.take(20).map { it.uid }.toSet()
        var recentRank = 0.0
        var freshRank = 0.0
        for (seed in 1..50) {
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            out.order.forEachIndexed { i, u -> if (u in recentIds) recentRank += i else freshRank += i }
        }
        assertTrue("recently played songs sit later on average", recentRank / 50 / 20 > freshRank / 50 / 20)
    }

    @Test fun flowLowersTempoDistance() {
        val rng = SplitMix64(77uL)
        val up = (0 until 100).map { i -> track(i, artist = "x$i", bpm = 80.0 + (rng.next() % 80uL).toDouble()) }
        val fold = up.associate { it.uid to InThePocketScorer.foldBpm(it.bpm)!! }
        fun meanDist(order: List<String>): Double {
            var s = 0.0
            for (i in 1 until order.size) s += kotlin.math.abs(fold.getValue(order[i]) - fold.getValue(order[i - 1]))
            return s / (order.size - 1)
        }
        var smart = 0.0
        var plain = 0.0
        for (seed in 1..10) {
            smart += meanDist(SmartShuffle.order(input(up, seed = seed.toULong())).order)
            plain += meanDist(up.map { it.uid }.shuffled(kotlin.random.Random(seed)))
        }
        assertTrue("flow ordering keeps neighbours closer in tempo than a plain shuffle ($smart vs $plain)", smart < plain * 0.85)
    }

    @Test fun halfDoubleTempoCountsAsCompatible() {
        val a = track(1, bpm = 70.0)
        val b = track(2, bpm = 140.0)
        val c = track(3, bpm = 110.0)
        assertTrue(SmartShuffle.flow(a, b) > SmartShuffle.flow(a, c))
    }

    // ---- recs ----------------------------------------------------------------------------------------------------

    private fun recPool(count: Int, startingAt: Int = 1000) = (0 until count).map { track(startingAt + it, artist = "r$it") }

    @Test fun recsAreMarkedUniqueNonAdjacentAndOnCadence() {
        val up = (0 until 50).map { track(it, artist = "a${it % 25}") }
        val pool = recPool(20).toMutableList()
        // A rec that duplicates a source song's base id (an edition variant) must be dropped.
        pool.add(0, SmartShuffle.Track(uid = "dup", songId = SongVariant.variantId("sng_3", SongVariant.CLEAN), artistKeys = listOf("dup")))
        val out = SmartShuffle.order(input(up, recs = pool, seed = 3uL))
        val srcIds = up.map { it.uid }.toSet()
        val recUids = out.insertedRecs.toSet()
        assertFalse(recUids.isEmpty())
        assertEquals(up.size + recUids.size, out.order.size)
        assertTrue("every source row exactly once", out.order.toSet().containsAll(srcIds))
        val isRec = out.order.map { it in recUids }
        for (i in 1 until isRec.size) assertFalse("no two recs adjacent", isRec[i] && isRec[i - 1])
        assertTrue("never before the lead-in", isRec.indexOf(true) >= 3)
        assertTrue("got ${recUids.size}", recUids.size in 7..10) // ~1 per 5: 50 source rows
        val recSongs = pool.filter { it.uid in recUids }.map { SongVariant.baseId(it.songId) }
        assertEquals("no duplicate rec", recSongs.toSet().size, recSongs.size)
        assertFalse("a rec never duplicates a source base id", "sng_3" in recSongs)
    }

    @Test fun noRecsWhenPoolEmptyOrAlreadyPresent() {
        val up = (0 until 30).map { track(it, artist = "a$it") }
        assertTrue(SmartShuffle.order(input(up, recs = emptyList(), seed = 1uL)).insertedRecs.isEmpty())
        // A re-plan that already holds a rec inserts no NEW ones (it only re-seats the kept one).
        val r = track(500, artist = "rr").copy(isRec = true)
        val withRec = up.toMutableList().also { it.add(8, r) }
        val out = SmartShuffle.order(input(withRec, recs = recPool(10), seed = 1uL))
        assertTrue(out.insertedRecs.isEmpty())
        assertTrue(r.uid in out.order)
        assertEquals(withRec.size, out.order.size)
    }

    @Test fun recWithNegativeAffinityIsDroppedButSourceRowsNever() {
        val r = track(500, artist = "bad").copy(isRec = true)
        val up = (0 until 20).map { track(it, artist = "a$it") } + r
        var s = SmartShuffleSession("s", now, now, null, 1uL)
        s = SmartShuffleSignals.recording(s, SmartShuffleSession.Event("x", now, -1.0, artistKeys = listOf("bad")))
        val out = SmartShuffle.order(input(up, signals = s))
        assertEquals(listOf(r.uid), out.droppedRecs)
        assertFalse(r.uid in out.order)
        assertEquals(up.filter { !it.isRec }.map { it.uid }.toSet(), out.order.toSet())
    }

    // ---- fixed rows ----------------------------------------------------------------------------------------------

    // ---- recs already in the queue ---------------------------------------------------------------------------------

    private fun queued(rec: SmartShuffle.Track, at: Int, rows: List<SmartShuffle.Track>): List<SmartShuffle.Track> =
        rows.toMutableList().also { it.add(at, rec.copy(isRec = true)) }

    @Test fun aQueuedRecKeepsItsSlotOnEveryReplan() {
        // A rec three rows in must NOT be sent back behind a fresh lead-in by a re-plan.
        val src = (0 until 40).map { track(it, artist = "a$it") }
        val rec = track(500, artist = "recA")
        for (at in listOf(0, 1, 2, 3, 6, 11)) for (seed in 1..25) {
            val up = queued(rec, at, src)
            val out = SmartShuffle.order(input(up, recs = recPool(10), seed = seed.toULong()))
            assertEquals("rec at $at seed $seed", at, out.order.indexOf(up[at].uid))
            assertTrue(out.insertedRecs.isEmpty())
        }
    }

    @Test fun aQueuedRecIsNeverDroppedForWantOfASeat() {
        val src = (0 until 3).map { track(it, artist = "a$it") }
        var up = queued(track(500, artist = "recA"), 1, src)
        val out = SmartShuffle.order(input(up, seed = 4uL))
        assertTrue(out.droppedRecs.isEmpty())
        assertEquals(4, out.order.size)
        assertEquals(up[1].uid, out.order[1])
        up = queued(track(501, artist = "recB"), 3, src)
        val out2 = SmartShuffle.order(input(up, seed = 4uL))
        assertTrue(out2.droppedRecs.isEmpty())
        assertEquals(up[3].uid, out2.order.last())
    }

    @Test fun aQueuedRecSlidesOffASameArtistNeighbourButIsKept() {
        val src = (0 until 30).map { track(it, artist = "a${it % 15}") }
        val rec = track(500, artist = "a1")
        for (seed in 1..40) {
            val up = queued(rec, 3, src)
            val out = SmartShuffle.order(input(up, seed = seed.toULong()))
            val at = out.order.indexOf(up[3].uid)
            assertTrue("seed $seed rec at $at", at in 3..6)
            assertTrue(out.droppedRecs.isEmpty())
        }
    }

    @Test fun sprinkledRecNeverSitsBesideItsOwnArtistOrAlbumInTheSource() {
        val src = (0 until 60).map { track(it, artist = "a${it % 30}", album = "alb${it % 20}") }
        val pool = (0 until 20).map { track(1000 + it, artist = "a$it", album = "alb${it % 20}") }
        for (seed in 1..40) {
            val out = SmartShuffle.order(input(src, recs = pool, seed = seed.toULong()))
            val all = (src + pool).associateBy { it.uid }
            val seq = out.order.map { all.getValue(it) }
            val recs = out.insertedRecs.toSet()
            assertTrue(recs.isNotEmpty())
            for ((i, t) in seq.withIndex()) {
                if (t.uid !in recs) continue
                for (d in 1..3) for (j in listOf(i - d, i + d)) if (j in seq.indices) {
                    assertFalse("seed $seed artist @$i/$j", t.artistKeys.any { it in seq[j].artistKeys })
                }
                for (d in 1..2) for (j in listOf(i - d, i + d)) if (j in seq.indices) {
                    assertNotEquals("seed $seed album @$i/$j", t.albumId, seq[j].albumId)
                }
            }
        }
    }

    @Test fun fixedRowsKeepTheirSlots() {
        val up = diverse().take(40).toMutableList()
        up[0] = up[0].copy(fixed = true)
        up[2] = up[2].copy(fixed = true)
        val ids = up.map { it.uid }
        for (seed in 1..10) {
            val out = SmartShuffle.order(input(up, recs = recPool(10), seed = seed.toULong()))
            assertEquals(ids[0], out.order[0])
            assertEquals(ids[2], out.order[2])
            assertTrue(out.order.containsAll(ids))
        }
    }

    @Test fun largeQueuePlansQuicklyAndStaysAPermutation() {
        val rng = SplitMix64(5uL)
        val up = (0 until 26_000).map { i ->
            SmartShuffle.Track(
                uid = "u$i", songId = "sng_$i", artistKeys = listOf("a${rng.next() % 4000uL}"), albumId = "alb${i / 12}",
                bpm = 80.0 + (rng.next() % 80uL).toDouble(), camelot = "${rng.next() % 12uL + 1uL}${if (rng.next() % 2uL == 0uL) "A" else "B"}",
            )
        }
        val t0 = System.nanoTime()
        val out = SmartShuffle.order(input(up, recs = recPool(40), seed = 11uL))
        val secs = (System.nanoTime() - t0) / 1e9
        assertTrue("a 26k-row plan stays interactive off-main ($secs s)", secs < 8)
        assertTrue(out.order.toSet().containsAll(up.map { it.uid }))
        assertEquals(up.size + out.insertedRecs.size, out.order.size)
    }

    // ---- mode + hashing ------------------------------------------------------------------------------------------

    @Test fun shuffleModeCycleAndLegacyBoolean() {
        assertEquals(ShuffleMode.SHUFFLE, ShuffleMode.OFF.next)
        assertEquals(ShuffleMode.SMART, ShuffleMode.SHUFFLE.next)
        assertEquals(ShuffleMode.OFF, ShuffleMode.SMART.next)
        assertEquals(ShuffleMode.OFF, ShuffleMode.SHUFFLE.next(smartAvailable = false))
        assertEquals(ShuffleMode.SHUFFLE, ShuffleMode.OFF.next(smartAvailable = false))
        assertEquals(ShuffleMode.SHUFFLE, ShuffleMode.of(true))
        assertEquals(ShuffleMode.OFF, ShuffleMode.of(false))
        ShuffleMode.entries.forEach { assertEquals(it, ShuffleMode.fromRaw(it.raw)) }
        assertNull(ShuffleMode.fromRaw("nope"))
        assertEquals(listOf("off", "shuffle", "smart"), ShuffleMode.entries.map { it.raw }) // persisted tokens
    }

    @Test fun fnv1aMatchesTheSwiftVectors() {
        // FNV-1a 64 of "" and "a" (the published offset basis / vector): the cross-platform jitter hinges on it.
        assertEquals(0xcbf29ce484222325uL, SmartShuffle.fnv1a(""))
        assertEquals(0xaf63dc4c8601ec8cuL, SmartShuffle.fnv1a("a"))
        val j = SmartShuffle.jitter(1uL, "sng_x")
        assertTrue(j >= 0.0 && j < 1.0)
        assertEquals(j, SmartShuffle.jitter(1uL, "sng_x"), 0.0)
    }
}
