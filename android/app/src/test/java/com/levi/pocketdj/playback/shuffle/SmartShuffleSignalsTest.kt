package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.PdjJson
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The skip-adaptive listening-session core (iOS `SmartShuffleSignalsTests`): strength thresholds, decay, affinity, expiry
 * (injected clock / place), the controller's reset lifecycle and the re-shaping of the not-yet-played tail.
 */
class SmartShuffleSignalsTest {
    private val now = 1_800_000_000_000.0
    private val cfg = SmartShuffleSignals.Config()

    private fun session(at: Double = now, place: String? = null) = SmartShuffleSession("s", at, at, place, 7uL)

    private fun event(artist: String, strength: Double, at: Double = now, bpm: Double? = null, camelot: String? = null, genre: String? = null) =
        SmartShuffleSession.Event("e_$artist", at, strength, listOf(artist), null, genre, bpm, camelot, emptyList())

    private fun t(id: String, artist: String, bpm: Double? = null, camelot: String? = null, genre: String? = null) =
        SmartShuffle.Track(uid = id, songId = id, artistKeys = listOf(artist), bpm = bpm, camelot = camelot, genre = genre)

    @Test fun strengthThresholds() {
        assertEquals("fast skip", -1.0, SmartShuffleSignals.strength(true, 0.149, cfg), 0.0)
        assertEquals("skip", -0.6, SmartShuffleSignals.strength(true, 0.15, cfg), 0.0)
        assertEquals(-0.6, SmartShuffleSignals.strength(true, 0.49, cfg), 0.0)
        assertEquals("exactly half is not a skip", 0.0, SmartShuffleSignals.strength(false, 0.5, cfg), 0.0)
        assertEquals("listened through", 0.5, SmartShuffleSignals.strength(false, 0.9, cfg), 0.0)
        assertEquals(0.5, SmartShuffleSignals.strength(false, 1.0, cfg), 0.0)
        assertEquals("a NaN fraction reads as a fast skip", -1.0, SmartShuffleSignals.strength(true, Double.NaN, cfg), 0.0)
    }

    @Test fun affinityHalvesAtHalfLife() {
        val s = SmartShuffleSignals.recording(session(), event("a", -0.8))
        val x = t("x", "a")
        val fresh = SmartShuffleSignals.affinity(x, s, now, cfg)
        val aged = SmartShuffleSignals.affinity(x, s, now + cfg.halfLifeMs, cfg)
        assertEquals(-0.8, fresh, 1e-9)
        assertEquals(fresh / 2, aged, 1e-9)
    }

    @Test fun affinityClampsAndIgnoresUnrelated() {
        var s = session()
        repeat(5) { s = SmartShuffleSignals.recording(s, event("a", -1.0)) }
        assertEquals(-1.0, SmartShuffleSignals.affinity(t("x", "a"), s, now, cfg), 0.0)
        assertEquals(0.0, SmartShuffleSignals.affinity(t("y", "zzz"), s, now, cfg), 0.0)
    }

    @Test fun similarTempoKeyGenreIsPulledWithoutSharedArtist() {
        val s = SmartShuffleSignals.recording(session(), event("a", -1.0, bpm = 120.0, camelot = "8A", genre = "rock"))
        val like = t("x", "b", bpm = 122.0, camelot = "8A", genre = "rock")
        val unlike = t("y", "c", bpm = 90.0, camelot = "3B", genre = "jazz")
        assertTrue(SmartShuffleSignals.affinity(like, s, now, cfg) < -0.5)
        assertEquals(0.0, SmartShuffleSignals.affinity(unlike, s, now, cfg), 0.0)
    }

    @Test fun expiryIdleAndPlace() {
        val s = session(place = "plc_home")
        assertEquals(SmartShuffleSignals.Reset.IDLE, SmartShuffleSignals.expiry(s, now + 30 * 60_000, "plc_home", cfg))
        assertNull(SmartShuffleSignals.expiry(s, now + 30 * 60_000 - 1000, "plc_home", cfg))
        assertEquals(SmartShuffleSignals.Reset.NEW_PLACE, SmartShuffleSignals.expiry(s, now + 1000, "plc_work", cfg))
        assertNull("unknown place / a trip never resets", SmartShuffleSignals.expiry(s, now + 1000, null, cfg))
        assertNull("a null session place adopts the first known one", SmartShuffleSignals.expiry(session(place = null), now + 1000, "plc_work", cfg))
        assertEquals("plc_work", SmartShuffleSignals.adopting(session(place = null), "plc_work").placeId)
        assertEquals("a known place is never replaced by adopting", "plc_home", SmartShuffleSignals.adopting(s, "plc_work").placeId)
    }

    @Test fun recordingCapsEventsAndAdvancesActivity() {
        var s = session()
        for (i in 0 until 250) s = SmartShuffleSignals.recording(s, event("a$i", -0.6, now + i))
        assertEquals(SmartShuffleSignals.MAX_EVENTS, s.events.size)
        assertEquals("e_a249", s.events.last().songId)
        assertEquals(now + 249, s.lastActiveAtMs, 0.0)
        assertEquals("touching never goes backwards", s, SmartShuffleSignals.touching(s, now))
    }

    @Test fun sessionRoundTripsThroughJsonWithAUInt64SeedNumber() {
        // iOS writes the UInt64 seed as a bare JSON number, including values >= 2^63.
        val big = 17_000_000_000_000_000_001uL
        var s = SmartShuffleSession("sss_1", now, now, "plc_x", big)
        s = SmartShuffleSignals.recording(s, event("a", -1.0, bpm = 100.0, camelot = "5A", genre = "pop"))
        val text = PdjJson.lenient.encodeToString(SmartShuffleSession.serializer(), s)
        assertTrue("seed is a bare number: $text", text.contains("\"seed\":17000000000000000001"))
        assertEquals(s, PdjJson.lenient.decodeFromString(SmartShuffleSession.serializer(), text))
    }

    // ---- the controller's listening session (injected clock / place) -------------------------------------------------

    @Test fun controllerResetsOnIdleAndNewPlaceButNotOnNullPlace() {
        var clockNow = now
        var place: String? = "plc_home"
        val c = SmartShuffleController(clock = { clockNow }, place = { place })
        c.noteOutcome("sng_1", 0.05, true)
        val first = c.session?.id
        assertEquals(1, c.session?.events?.size)
        assertEquals("plc_home", c.session?.placeId)
        clockNow += 10 * 60_000; place = null // a trip / unknown place never resets
        c.noteOutcome("sng_2", 0.05, true)
        assertEquals(first, c.session?.id); assertEquals(2, c.session?.events?.size)
        place = "plc_work" // arrived somewhere new
        c.noteOutcome("sng_3", 0.05, true)
        assertNotEquals(first, c.session?.id); assertEquals(1, c.session?.events?.size)
        assertEquals(SmartShuffleSignals.Reset.NEW_PLACE, c.lastReset)
        val second = c.session?.id
        clockNow += 31 * 60_000 // 31 idle minutes
        c.noteOutcome("sng_4", 0.05, true)
        assertNotEquals(second, c.session?.id); assertEquals(SmartShuffleSignals.Reset.IDLE, c.lastReset)
        assertEquals(2, c.resetCount)
    }

    @Test fun controllerPartialListenRecordsNothing_likeAndDislikeDo() {
        val c = SmartShuffleController(clock = { now })
        c.noteOutcome("sng_1", 0.7, false) // 70 %: neither a skip nor a full listen
        assertEquals(0, c.session?.events?.size)
        c.noteLike("sng_2"); c.noteDislike("sng_3")
        assertEquals(listOf(1.0, -1.0), c.session!!.events.map { it.strength })
    }

    @Test fun adoptIgnoresAnExpiredSession_andKeepsALiveOne() {
        val c = SmartShuffleController(clock = { now })
        c.adopt(SmartShuffleSession("old", 0.0, 1_000.0, null, 1uL, listOf(event("a", -1.0, 1_000.0))))
        assertNull("30+ idle minutes ended that session", c.session)
        val live = SmartShuffleSession("live", now - 1000, now - 1000, null, 1uL, listOf(event("a", -1.0, now - 1000)))
        c.adopt(live)
        assertEquals("live", c.session?.id)
    }

    // ---- re-shaping the tail -----------------------------------------------------------------------------------------

    /** 10 artists x 4 songs, tempo/key clustered per artist. */
    private fun tail() = (0 until 40).map { i ->
        SmartShuffle.Track(
            uid = "u$i", songId = "sng_$i", artistKeys = listOf("a${i % 10}"), bpm = 100.0 + (i % 10) * 6,
            camelot = "${i % 10 + 1}A", genre = "g${i % 3}",
        )
    }

    private fun meanRank(order: List<String>, rows: List<SmartShuffle.Track>): Double {
        val ids = rows.map { it.uid }.toSet()
        val idx = order.withIndex().filter { it.value in ids }.map { it.index.toDouble() }
        return idx.sum() / idx.size
    }

    private fun input(up: List<SmartShuffle.Track>, seed: Int, signals: SmartShuffleSession? = null) =
        SmartShuffle.Input(upcoming = up, signals = signals, nowMs = now, seed = seed.toULong())

    @Test fun skipPushesSimilarRowsLaterAndKeepsEveryRow() {
        val up = tail()
        val skipped = up.filter { it.artistKeys == listOf("a2") }
        val s = SmartShuffleSignals.recording(session(), event("a2", -1.0, bpm = 112.0, camelot = "3A", genre = "g2"))
        var with = 0.0
        var without = 0.0
        for (seed in 1..30) {
            val a = SmartShuffle.order(input(up, seed, s))
            val b = SmartShuffle.order(input(up, seed))
            assertEquals("the set of rows is unchanged", up.map { it.uid }.toSet(), a.order.toSet())
            assertEquals(up.size, a.order.size)
            with += meanRank(a.order, skipped); without += meanRank(b.order, skipped)
        }
        assertTrue("the skipped artist's songs move later (${with / 30} vs ${without / 30})", with / 30 > without / 30 + 3)
    }

    @Test fun completedListenAndLikePullSimilarRowsEarlier() {
        val up = tail()
        val liked = up.filter { it.artistKeys == listOf("a5") }
        val s = SmartShuffleSignals.recording(session(), event("a5", 1.0, bpm = 130.0, camelot = "6A", genre = "g2"))
        var with = 0.0
        var without = 0.0
        for (seed in 1..30) {
            with += meanRank(SmartShuffle.order(input(up, seed, s)).order, liked)
            without += meanRank(SmartShuffle.order(input(up, seed)).order, liked)
        }
        assertTrue(with / 30 < without / 30 - 3)
    }

    @Test fun oldSignalsFadeAway() {
        val up = tail()
        val artist = up.filter { it.artistKeys == listOf("a2") }
        val old = SmartShuffleSignals.recording(session(at = now - 8 * cfg.halfLifeMs), event("a2", -1.0, at = now - 8 * cfg.halfLifeMs))
        var withOld = 0.0
        var without = 0.0
        for (seed in 1..30) {
            withOld += meanRank(SmartShuffle.order(input(up, seed, old)).order, artist)
            without += meanRank(SmartShuffle.order(input(up, seed)).order, artist)
        }
        assertEquals(withOld / 30, without / 30, 1.5)
    }
}
