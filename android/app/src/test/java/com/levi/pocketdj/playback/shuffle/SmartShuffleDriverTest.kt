package com.levi.pocketdj.playback.shuffle

import com.levi.pocketdj.data.catalog.IndexSong
import com.levi.pocketdj.data.games.inthepocket.InThePocketAudio
import com.levi.pocketdj.playback.PlayContext
import com.levi.pocketdj.playback.durable.DurableHarness
import com.levi.pocketdj.playback.durable.SessionRestorer
import com.levi.pocketdj.playback.durable.SessionRow
import com.levi.pocketdj.playback.durable.SessionSnapshot
import com.levi.pocketdj.playback.durable.SessionSourceRef
import com.levi.pocketdj.playback.durable.SessionWriter
import com.levi.pocketdj.playback.outcome.PlayOutcomeRegistry
import com.levi.pocketdj.playback.sequencer.QueueItem
import com.levi.pocketdj.playback.sequencer.RepeatMode
import com.levi.pocketdj.playback.sequencer.SequencerHarness
import com.levi.pocketdj.playback.sequencer.SequencerState
import com.levi.pocketdj.playback.sequencer.rows
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Smart Shuffle over a REAL sequencer: mode cycle, uid-verified tail re-plans, recs, durable round-trip, outcome tap. */
@OptIn(ExperimentalCoroutinesApi::class)
class SmartShuffleDriverTest {
    @get:Rule val tmp = TemporaryFolder()

    private val now = 1_800_000_000_000.0

    private fun song(id: String, artist: String, bpm: Double?) = IndexSong(id = id, artist = artist, name = id, bpm = bpm)

    /** 6 artists x 6 songs: sng_0..sng_35, plus 12 rec candidates sng_100.. (each its own artist). */
    private fun catalog(): Map<String, IndexSong> =
        (0 until 36).associate { "sng_$it" to song("sng_$it", "Artist ${it % 6}", 100.0 + (it % 6) * 8) } +
            (100 until 112).associate { "sng_$it" to song("sng_$it", "Rec $it", 120.0) }

    private fun controller(songs: Map<String, IndexSong>, clock: () -> Double = { now }, factsDelayMs: Long = 0) =
        SmartShuffleController(clock = clock, computeContext = Dispatchers.Unconfined).also { c ->
            val facts = SmartShuffleFacts(songs = songs, availability = InThePocketAudio(ripIds = songs.keys))
            // A parked facts read keeps a plan "running" so a test can interleave with it (virtual time).
            c.factsProvider = { if (factsDelayMs > 0) kotlinx.coroutines.delay(factsDelayMs); facts }
            c.trackLookup = { facts.track(songId = it) }
        }

    private class Rig(val h: SequencerHarness, val c: SmartShuffleController, scope: kotlinx.coroutines.CoroutineScope) : SmartShuffleDriver.Host {
        var settings = SmartShuffleSettings()
        val fixedIdx = HashSet<Int>()
        val added = mutableListOf<Triple<String, String, String>>()
        var applyRefusals = 0
        override fun state(): SequencerState = h.seq.state.value
        override fun settings() = settings
        // The real host's protections include the listener's held next-up pick.
        override fun rowFixed(index: Int, item: QueueItem) = index in fixedIdx || (item.djUserNext && index == state().index + 1)
        override fun names(songId: String) = "Title $songId" to "Artist of $songId"
        override fun applyOrder(lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>, inserted: Map<String, QueueItem>, dropped: Set<String>): Long? {
            if (applyRefusals > 0) { applyRefusals--; return null }
            return h.seq.applyUpcomingOrder(lo, expected, order, fixed, inserted, dropped)
        }
        override fun removeUpcoming(uids: Set<String>) = h.seq.removeUpcoming(uids)
        override fun acceptRow(uid: String) = h.seq.acceptSmartRec(uid)
        override fun addToOrigin(kind: String, originId: String, songId: String): Boolean { added += Triple(kind, originId, songId); return true }
        val driver = SmartShuffleDriver(this, c, scope, computeDispatcher = Dispatchers.Unconfined, random = kotlin.random.Random(3))
        init {
            h.seq.hooks.add(driver)
            h.seq.sessionExtras.register(driver)
        }
    }

    private fun TestScope.rig(songs: Map<String, IndexSong> = catalog(), clock: () -> Double = { now }, factsDelayMs: Long = 0): Rig {
        val h = SequencerHarness(this, backgroundScope, songs.keys)
        return Rig(h, controller(songs, clock, factsDelayMs), backgroundScope)
    }

    private val ids36 = (0 until 36).map { "sng_$it" }
    private fun SequencerHarness.q() = seq.state.value.queue

    private fun Rig.start(origin: Pair<String, String>? = "playlist" to "pl_x", ids: List<String> = ids36, startIndex: Int = 5) {
        h.seq.originProvider = { origin }
        h.seq.play(rows(*ids.toTypedArray()), "pl_x", startIndex = startIndex); h.settle()
    }

    // ---- mode ------------------------------------------------------------------------------------------------------

    @Test fun modeCycleOffShuffleSmartOff_andBooleanSurfacesKeepWorking() = runTest {
        val r = rig(); r.start()
        val seq = r.h.seq
        assertEquals(ShuffleMode.OFF, seq.state.value.shuffleMode)
        assertTrue(seq.smartShuffleAvailable)
        seq.cycleShuffleMode(); r.h.settle(); assertEquals(ShuffleMode.SHUFFLE, seq.state.value.shuffleMode); assertTrue(seq.state.value.shuffleEnabled)
        seq.cycleShuffleMode(); r.h.settle(); assertEquals(ShuffleMode.SMART, seq.state.value.shuffleMode); assertTrue(seq.state.value.shuffleEnabled)
        seq.cycleShuffleMode(); r.h.settle(); assertEquals(ShuffleMode.OFF, seq.state.value.shuffleMode); assertFalse(seq.state.value.shuffleEnabled)
        // The boolean surfaces (lock screen / widget / voice): ON = the sticky mode, OFF = off; a Remote mirror is never smart.
        seq.stickyShuffleMode = { ShuffleMode.SMART }
        seq.setShuffle(true); r.h.settle(); assertEquals(ShuffleMode.SMART, seq.state.value.shuffleMode)
        seq.setShuffle(true, smartOK = false) // already on: no-op
        assertEquals(ShuffleMode.SMART, seq.state.value.shuffleMode)
        seq.setShuffle(false); assertEquals(ShuffleMode.OFF, seq.state.value.shuffleMode)
        seq.setShuffle(true, smartOK = false); assertEquals(ShuffleMode.SHUFFLE, seq.state.value.shuffleMode)
        val chosen = mutableListOf<ShuffleMode>()
        seq.onShuffleModeChosen = { chosen += it }
        seq.cycleShuffleMode(); seq.cycleShuffleMode(); r.h.settle()
        assertEquals(listOf(ShuffleMode.SMART, ShuffleMode.OFF), chosen)
    }

    @Test fun offRestoresOrderAndDropsUnplayedRecs() = runTest {
        val r = rig(); r.start()
        val original = r.h.q().map { it.uid }
        r.h.seq.setShuffleMode(ShuffleMode.SMART);
        assertNotEquals("tail was shuffled instantly", original, r.h.q().map { it.uid })
        r.h.seq.appendToQueue(listOf(QueueItem("sng_100", "Rec", smartRec = true)))
        assertEquals(37, r.h.q().size)
        r.h.seq.setShuffleMode(ShuffleMode.OFF)
        assertEquals("pre-shuffle order restored, unplayed rec dropped", original, r.h.q().map { it.uid })
        assertFalse(r.h.q().any { it.smartRec })
        assertFalse("OFF cancels the pending plan", r.driver.replanPending)
    }

    @Test fun shuffleToSmartToOff_dropsRecsOnPlainShuffleToo() = runTest {
        val r = rig(); r.start()
        r.h.seq.setShuffleMode(ShuffleMode.SMART)
        r.h.seq.appendToQueue(listOf(QueueItem("sng_100", "Rec", smartRec = true)))
        r.h.seq.setShuffleMode(ShuffleMode.SHUFFLE)
        assertFalse(r.h.q().any { it.smartRec })
    }

    @Test fun smartPlayStartsSmart_andPocketWheelRunDoesNot() = runTest {
        val r = rig()
        r.h.seq.play(rows(*ids36.take(12).toTypedArray()), "pl_x", shuffleMode = ShuffleMode.SMART); r.h.settle()
        assertEquals(ShuffleMode.SMART, r.h.seq.state.value.shuffleMode)
        r.h.seq.stop(); r.h.settle()
        r.h.seq.play(rows(*ids36.take(12).toTypedArray()), "pwr_run1", shuffleMode = ShuffleMode.SMART); r.h.settle()
        assertEquals("a Pocket Wheel run offers only off / shuffle", ShuffleMode.OFF, r.h.seq.state.value.shuffleMode)
        assertFalse(r.h.seq.smartShuffleAvailable)
        r.h.seq.cycleShuffleMode(); assertEquals(ShuffleMode.SHUFFLE, r.h.seq.state.value.shuffleMode)
        r.h.seq.cycleShuffleMode(); assertEquals("the cycle skips smart", ShuffleMode.OFF, r.h.seq.state.value.shuffleMode)
        r.h.seq.stop()
    }

    @Test fun playShuffleModeProvider_carriesSmartForTheReservedSet() = runTest {
        val r = rig()
        r.h.seq.playShuffleModeProvider = { id -> if (id == "set_now_playing") ShuffleMode.SMART else ShuffleMode.OFF }
        r.h.seq.play(rows(*ids36.take(8).toTypedArray()), "set_other"); r.h.settle()
        assertEquals(ShuffleMode.OFF, r.h.seq.state.value.shuffleMode)
        r.h.seq.play(rows(*ids36.take(8).toTypedArray()), "set_now_playing"); r.h.settle()
        assertEquals(ShuffleMode.SMART, r.h.seq.state.value.shuffleMode)
    }

    // ---- the plan --------------------------------------------------------------------------------------------------

    @Test fun replanNeverMovesPlayedOrCurrentRows_keepsEveryRow_andPushesTheSkippedArtistLater() = runTest {
        val r = rig(); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        fun mean(q: List<QueueItem>, artist: Int): Double {
            val idx = q.drop(6).withIndex().filter { (it.value.id.removePrefix("sng_").toInt() % 6) == artist }.map { it.index.toDouble() }
            return idx.sum() / idx.size
        }
        // A baseline plan with NO signal (same session seed + salt as the next one)...
        r.driver.replanNow("skip")
        assertEquals("skip", r.driver.lastAppliedReason)
        val before = r.h.q()
        val baseline = mean(before, 1)
        val n0 = r.driver.replanCount
        // ...then a fast skip of an Artist 1 song and a re-plan: the plan MUST land and Artist 1 sinks.
        r.c.noteOutcome("sng_1", 0.05, true)
        r.driver.replanNow("skip")
        assertEquals("the skip re-plan actually landed", n0 + 1, r.driver.replanCount)
        val after = r.h.q()
        assertEquals("played + current never move", before.take(6).map { it.uid }, after.take(6).map { it.uid })
        assertEquals("every source row exactly once", before.map { it.uid }.toSet(), after.map { it.uid }.toSet())
        assertEquals(before.size, after.size)
        assertEquals(5, r.h.index)
        assertTrue("the skipped artist moved later than the no-signal plan", mean(after, 1) > baseline)
    }

    @Test fun fixedRowsKeepTheirSlot_inTheLivePlan() = runTest {
        val r = rig(); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val next = r.h.q()[6].uid
        r.fixedIdx += 6 // e.g. a rip in flight on the next row
        r.c.noteOutcome("sng_2", 0.05, true)
        r.driver.replanNow("skip")
        assertEquals(next, r.h.q()[6].uid)
    }

    @Test fun burstOfOutcomes_replansOnce_afterTheDebounce() = runTest {
        val r = rig(); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val n0 = r.driver.replanCount
        repeat(5) { r.driver.onOutcome("sng_$it", true, 0.05); advanceTimeBy(200) }
        runCurrent()
        assertEquals("nothing planned inside the debounce", n0, r.driver.replanCount)
        assertTrue(r.driver.replanPending)
        advanceTimeBy(1_000); runCurrent()
        assertEquals(n0 + 1, r.driver.replanCount)
        assertFalse(r.driver.replanPending)
        assertEquals(5, r.c.session!!.events.size)
    }

    @Test fun aStalePlanIsRefusedByTheSequencer_andRetriedAtMostTwice() = runTest {
        val r = rig(); r.start(origin = null)
        val rows = r.h.q().drop(6).map { it.uid }
        val gen = r.h.seq.queueGeneration
        // The queue is not what the order was planned from (stale), a duplicate, a missing row, a moved fixed row.
        assertNull(r.h.seq.applyUpcomingOrder(6, rows.take(4).reversed(), rows.take(4), List(4) { false }))
        assertNull(r.h.seq.applyUpcomingOrder(6, rows.take(4), listOf(rows[0], rows[0], rows[2], rows[3]), List(4) { false }))
        assertNull(r.h.seq.applyUpcomingOrder(6, rows.take(4), rows.take(3), List(4) { false }))
        assertNull(r.h.seq.applyUpcomingOrder(6, rows.take(4), rows.take(4).reversed(), listOf(true, false, false, false)))
        assertNull("never the playing row", r.h.seq.applyUpcomingOrder(5, r.h.q().subList(5, 8).map { it.uid }, r.h.q().subList(5, 8).map { it.uid }, List(3) { false }))
        assertEquals("a refusal writes nothing", gen, r.h.seq.queueGeneration)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        r.applyRefusals = 5
        val n0 = r.driver.replanCount
        r.driver.replanNow("skip")
        advanceTimeBy(500); runCurrent(); advanceTimeBy(500); runCurrent(); advanceTimeBy(500); runCurrent()
        assertEquals("a refused plan is never counted", n0, r.driver.replanCount)
        assertTrue("2 retries then give up: at most 3 refusals consumed", r.applyRefusals >= 2)
    }

    // ---- recs ------------------------------------------------------------------------------------------------------

    private fun Rig.withRecs(vararg ids: String) { c.recIdsProvider = { ids.toList() } }

    @Test fun fullPlanSprinklesMarkedRecs_forPlaylistOrigin_andNeverOnASkipReplan() = runTest {
        val r = rig(); r.start()
        r.withRecs(*(100 until 112).map { "sng_$it" }.toTypedArray())
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val recs = r.h.q().filter { it.smartRec }
        assertTrue("recs landed (${recs.size})", recs.isNotEmpty())
        assertTrue(recs.all { it.id.removePrefix("sng_").toInt() >= 100 })
        assertEquals(ids36.toSet(), r.h.q().filter { !it.smartRec }.map { it.id }.toSet())
        assertTrue("rec rows carry their catalog names", recs.all { it.title.startsWith("Title") })
        val q = r.h.q()
        for (i in 1 until q.size) assertFalse("no two recs adjacent", q[i].smartRec && q[i - 1].smartRec)
        assertTrue("never in the played region", q.take(6).none { it.smartRec })
        // A skip re-plan neither adds nor re-adds recs.
        val n = recs.size
        r.driver.replanNow("skip")
        assertEquals(n, r.h.q().count { it.smartRec })
        // A full re-plan keeps the SAME recs (no new ones, none duplicated).
        r.driver.replanNow("wrap")
        assertEquals(r.h.q().map { it.uid }.toSet().size, r.h.q().size)
        assertEquals(n, r.h.q().count { it.smartRec })
    }

    @Test fun noRecsForAnAlbumOrArtistRun_orWhenTheSettingIsOff() = runTest {
        val a = rig(); a.start(origin = "album" to "alb_1")
        a.withRecs("sng_100", "sng_101", "sng_102")
        a.h.seq.setShuffleMode(ShuffleMode.SMART); a.h.settle()
        assertTrue(a.h.q().none { it.smartRec })
        val b = rig(); b.start()
        b.withRecs("sng_100", "sng_101", "sng_102")
        b.settings = SmartShuffleSettings(recs = false)
        // The caller (wiring) hands no candidates when the setting is off; the driver still honours it for the source kind.
        b.h.seq.setShuffleMode(ShuffleMode.SMART); b.h.settle()
        assertTrue(b.h.q().none { it.smartRec })
    }

    @Test fun acceptAddsToOriginAndClearsTheFlag_rejectRemovesWithADislike() = runTest {
        val r = rig(); r.start()
        r.withRecs(*(100 until 112).map { "sng_$it" }.toTypedArray())
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val (a, b) = r.h.q().filter { it.smartRec }.take(2)
        assertEquals("playlist" to "pl_x", r.driver.recOrigin())
        assertTrue(r.driver.acceptRec(a.uid))
        assertEquals(listOf(Triple("playlist", "pl_x", a.id)), r.added)
        assertFalse(r.h.q().first { it.uid == a.uid }.smartRec)
        assertEquals(1.0, r.c.session!!.events.last().strength, 0.0)
        assertFalse("an ordinary row can't be accepted", r.driver.acceptRec(a.uid))
        r.driver.rejectRec(b.uid)
        assertTrue(r.h.q().none { it.uid == b.uid })
        assertEquals(-1.0, r.c.session!!.events.last().strength, 0.0)
        assertNull(rig().also { it.start(origin = "album" to "x") }.driver.recOrigin())
    }

    // ---- wrap ------------------------------------------------------------------------------------------------------

    @Test fun repeatAllWrap_dropsRecsAndReplansWithAFreshSeed() = runTest {
        val r = rig(); r.start(ids = ids36.take(8), startIndex = 0)
        r.h.seq.setRepeatMode(RepeatMode.ALL)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        r.h.seq.appendToQueue(listOf(QueueItem("sng_100", "Rec", smartRec = true)))
        repeat(9) { r.h.seq.skipNext(); r.h.settle() } // 8 rows + the rec
        assertEquals("wrapped to the top", 0, r.h.index)
        assertTrue("no stale rec survives a wrap", r.h.q().none { it.smartRec })
        assertEquals(ids36.take(8).toSet(), r.h.q().map { it.id }.toSet())
        assertEquals(ShuffleMode.SMART, r.h.seq.state.value.shuffleMode)
    }

    // ---- durable ---------------------------------------------------------------------------------------------------

    private fun DurableHarness.extrasWriter() = SessionWriter(
        store = store, position = { pos }, isPlaying = { playing }, heldOffset = { seq.resumeOffsetMs },
        positionValid = { seq.currentRowLoaded }, consumedResumeOffset = { seq.lastResumeOffsetMs },
        sessionExtras = seq.sessionExtras,
    )

    private fun DurableHarness.observeWith(w: SessionWriter) {
        scope.backgroundScope.launch(UnconfinedTestDispatcher(scope.testScheduler)) { seq.state.collect { w.onState(it) } }
    }

    @Test fun snapshotRoundTripsModeSessionAndRecFlag() = runTest {
        val songs = catalog()
        val d = DurableHarness(this, tmp.root, *songs.keys.toTypedArray())
        val c = controller(songs)
        val driver = SmartShuffleDriver(object : SmartShuffleDriver.Host {
            override fun state() = d.seq.state.value
            override fun settings() = SmartShuffleSettings()
            override fun rowFixed(index: Int, item: QueueItem) = false
            override fun names(songId: String): Pair<String, String>? = null
            override fun applyOrder(lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>, inserted: Map<String, QueueItem>, dropped: Set<String>) =
                d.seq.applyUpcomingOrder(lo, expected, order, fixed, inserted, dropped)
            override fun removeUpcoming(uids: Set<String>) = d.seq.removeUpcoming(uids)
            override fun acceptRow(uid: String) = d.seq.acceptSmartRec(uid)
            override fun addToOrigin(kind: String, originId: String, songId: String) = false
            override fun persist() = d.seq.sessionExtras.notifyChanged()
        }, c, backgroundScope, Dispatchers.Unconfined)
        d.seq.hooks.add(driver); d.seq.sessionExtras.register(driver)
        d.observeWith(d.extrasWriter())
        d.seq.play(rows(*ids36.take(12).toTypedArray()), "pl_x", shuffleMode = ShuffleMode.SMART); d.h.settle()
        d.seq.appendToQueue(listOf(QueueItem("sng_100", "Rec", smartRec = true)))
        driver.onOutcome("sng_1", true, 0.05)
        d.h.settle()
        val snap = d.snapshotOnDisk()!!
        assertEquals("smart", snap.shuffleMode)
        assertEquals("the legacy boolean is still written", true, snap.shuffleEnabled)
        assertEquals("disk session events", 1, snap.smartShuffle?.events?.size)
        assertEquals(true, snap.queue.last().smartRec)
        assertEquals(c.session?.id, snap.smartShuffle?.id)
        // The text round-trips through the real codec.
        val back = SessionSnapshot.decode(SessionSnapshot.encode(snap))!!
        assertEquals(snap.smartShuffle, back.smartShuffle)
        assertEquals(ShuffleMode.SMART, back.shuffle())
        d.seq.stop(); d.h.settle()

        // ---- relaunch: a second sequencer restores HELD and adopts the live session
        val d2 = DurableHarness(this, tmp.root, *songs.keys.toTypedArray())
        val c2 = controller(songs)
        val driver2 = SmartShuffleDriver(object : SmartShuffleDriver.Host by hostOf(d2) {}, c2, backgroundScope, Dispatchers.Unconfined)
        d2.seq.sessionExtras.register(driver2); d2.seq.hooks.add(driver2)
        SessionRestorer(d2.store, d2.seq).restore(back)
        d2.h.settle()
        assertEquals(ShuffleMode.SMART, d2.seq.state.value.shuffleMode)
        assertTrue(d2.seq.state.value.queue.last().smartRec)
        assertEquals("an app relaunch inside the same session keeps its signals", 1, c2.session?.events?.size ?: -1)
        assertEquals(c.session?.id, c2.session?.id)
        assertFalse("a held restore arms no plan", driver2.replanPending)
    }

    private fun hostOf(d: DurableHarness) = object : SmartShuffleDriver.Host {
        override fun state() = d.seq.state.value
        override fun settings() = SmartShuffleSettings()
        override fun rowFixed(index: Int, item: QueueItem) = false
        override fun names(songId: String): Pair<String, String>? = null
        override fun applyOrder(lo: Int, expected: List<String>, order: List<String>, fixed: List<Boolean>, inserted: Map<String, QueueItem>, dropped: Set<String>) = null
        override fun removeUpcoming(uids: Set<String>) {}
        override fun acceptRow(uid: String) = false
        override fun addToOrigin(kind: String, originId: String, songId: String) = false
    }

    @Test fun expiredSessionIsNotAdoptedOnRestore() = runTest {
        val songs = catalog()
        val d = DurableHarness(this, tmp.root, *songs.keys.toTypedArray())
        val c = controller(songs)
        val driver = SmartShuffleDriver(hostOf(d), c, backgroundScope, Dispatchers.Unconfined)
        d.seq.sessionExtras.register(driver)
        val old = SmartShuffleSession(
            "old", 0.0, 1_000.0, null, 1uL,
            listOf(SmartShuffleSession.Event("sng_1", 1_000.0, -1.0, listOf("artist 1"))),
        )
        val snap = SessionSnapshot(
            sessionId = "pses_t", source = SessionSourceRef("playlist", "pl_x", "List"),
            queue = (0 until 8).map { SessionRow("sng_$it", "t$it") }, index = 0, shuffleMode = "smart", smartShuffle = old,
        )
        SessionRestorer(d.store, d.seq).restore(snap); d.h.settle()
        assertEquals(ShuffleMode.SMART, d.seq.state.value.shuffleMode)
        assertNull("30+ idle minutes ended that session", c.session)
    }

    @Test fun aSessionOfAnOffRunIsNotAdopted_andLegacyShuffleEnabledRestoresAsPlain() = runTest {
        val songs = catalog()
        val d = DurableHarness(this, tmp.root, *songs.keys.toTypedArray())
        val c = controller(songs, clock = { 1_000.0 })
        d.seq.sessionExtras.register(SmartShuffleDriver(hostOf(d), c, backgroundScope, Dispatchers.Unconfined))
        val live = SmartShuffleSession("live", 0.0, 500.0, null, 1uL)
        val q = (0 until 8).map { SessionRow("sng_$it", "t$it") }
        val src = SessionSourceRef("playlist", "pl_x", "List")
        SessionRestorer(d.store, d.seq).restore(SessionSnapshot(sessionId = "pses_a", source = src, queue = q, index = 0, shuffleEnabled = true, smartShuffle = live))
        d.h.settle()
        assertEquals("a legacy boolean snapshot restores as the plain shuffle", ShuffleMode.SHUFFLE, d.seq.state.value.shuffleMode)
        assertNull("the session only matters while smart", c.session)
        d.seq.stop(); d.h.settle()
        SessionRestorer(d.store, d.seq).restore(SessionSnapshot(sessionId = "pses_b", source = src, queue = q, index = 0))
        d.h.settle()
        assertEquals(ShuffleMode.OFF, d.seq.state.value.shuffleMode)
    }

    @Test fun snapshotWithoutTheNewKeysDecodes_andUnknownKeysSurvive() {
        val json = """{"schemaVersion":1,"sessionId":"s","source":{"kind":"playlist"},"queue":[{"songId":"a","title":"A"}],"index":0,"positionMs":0,"isPlaying":false,"shuffleEnabled":true,"updatedAt":0,"future":7}"""
        val snap = SessionSnapshot.decode(json)!!
        assertNull(snap.shuffleMode); assertNull(snap.smartShuffle)
        assertEquals(ShuffleMode.SHUFFLE, snap.shuffle())
        assertTrue(SessionSnapshot.encode(snap).contains("\"future\":7"))
        // iOS wrote a smart snapshot: the mode token + session (seed as a bare number) + a rec row decode.
        val ios = """{"schemaVersion":1,"sessionId":"s","source":{"kind":"playlist"},"queue":[{"songId":"a","title":"A","smartRec":true}],"index":0,"shuffleEnabled":true,"shuffleMode":"smart","smartShuffle":{"id":"sss_1","startedAtMs":1.0,"lastActiveAtMs":2.0,"seed":18446744073709551615,"events":[]},"updatedAt":0}"""
        val s2 = SessionSnapshot.decode(ios)!!
        assertEquals(ShuffleMode.SMART, s2.shuffle())
        assertEquals(ULong.MAX_VALUE, s2.smartShuffle!!.seed)
        assertEquals(true, s2.queue[0].smartRec)
        assertTrue(s2.toQueueItems()[0].smartRec)
    }

    // ---- outcomes --------------------------------------------------------------------------------------------------

    @Test fun outcomeRegistryFeedsTheSession_skipsAndListensButNotPartials() = runTest {
        val r = rig(); r.start(origin = null)
        val reg = PlayOutcomeRegistry { listOf(com.levi.pocketdj.shell.PlayOutcomeListener { id, s, f -> r.driver.onOutcome(id, s, f) }) }
        reg.emit("sng_1", true, 0.05)   // fast skip
        reg.emit("sng_2", true, 0.3)    // skip
        reg.emit("sng_3", false, 1.0)   // natural end
        reg.emit("sng_4", false, 0.7)   // partial: nothing
        assertEquals(listOf(-1.0, -0.6, 0.5), r.c.session!!.events.map { it.strength })
        assertEquals(listOf("sng_1", "sng_2", "sng_3"), r.c.session!!.events.map { it.songId })
    }

    @Test fun settingsClampAndStickyMode() {
        val cfg = SmartShuffleSettings(true, 99, 0, 99).planConfig()
        assertEquals(10, cfg.recEvery); assertEquals(1, cfg.artistSpacing); assertEquals(4, cfg.albumSpacing)
        assertEquals(ShuffleMode.SMART, stickyOf("smart"))
        assertEquals(ShuffleMode.SHUFFLE, stickyOf("shuffle"))
        assertEquals(ShuffleMode.SHUFFLE, stickyOf("garbage"))
        assertEquals(ShuffleMode.SHUFFLE, stickyOf(null))
    }

    @Test fun playContextSourcesTheRecSprinkleOnlyForPlaylistsAndPockets() {
        assertTrue(SmartShuffleDriver.recSource(PlayContext.SOURCE_PLAYLIST))
        assertTrue(SmartShuffleDriver.recSource(PlayContext.SOURCE_POCKET))
        assertFalse(SmartShuffleDriver.recSource(PlayContext.SOURCE_ALBUM))
        assertFalse(SmartShuffleDriver.recSource(PlayContext.SOURCE_ARTIST))
        assertFalse(SmartShuffleDriver.recSource(null))
    }

    // ---- review fixes: in-flight full plans, stale plans, skip-back, wrap, run history ----------------------------------

    @Test fun aRunningFullPlanIsNotDowngradedByASkipOutcome() = runTest {
        val r = rig(factsDelayMs = 300); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART)   // schedules the FULL "mode" plan, debounce 0
        runCurrent(); advanceTimeBy(100)             // the plan is now RUNNING (parked in facts)
        r.driver.scheduleReplan("listen", debounceMs = 10)   // an outcome lands mid-plan
        advanceTimeBy(3_000); runCurrent()
        assertTrue(r.driver.replanCount >= 1)
        assertEquals("the outcome carried the full reason forward", "mode", r.driver.lastAppliedReason)
    }

    @Test fun aPendingFullPlanIsStillNotDowngraded() = runTest {
        val r = rig(); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val n0 = r.driver.replanCount
        r.driver.scheduleReplan("wrap", debounceMs = 200)
        r.driver.scheduleReplan("skip", debounceMs = 10)
        advanceTimeBy(1_000); runCurrent()
        assertEquals(n0 + 1, r.driver.replanCount)
        assertEquals("wrap", r.driver.lastAppliedReason)
    }

    @Test fun aStalePlanNeverWritesOverTheRowThatPlaysNow() = runTest {
        val r = rig(factsDelayMs = 300); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); runCurrent(); advanceTimeBy(400); runCurrent()
        val plan = launch { r.driver.replanNow("skip") }
        runCurrent(); advanceTimeBy(100)             // planning (parked in facts)
        r.h.seq.skipNext(); r.h.settle(); r.h.seq.skipNext(); r.h.settle()   // the cursor moves with NO outcome to cancel it
        val idx = r.h.index
        assertTrue(idx >= 7)
        val played = r.h.q().take(idx + 1).map { it.uid }
        val n0 = r.driver.replanCount
        advanceTimeBy(250); runCurrent()
        plan.join()
        assertEquals("the plan was dropped, not applied over played / playing rows", played, r.h.q().take(idx + 1).map { it.uid })
        assertEquals("a dropped plan is not counted", n0, r.driver.replanCount)
    }

    @Test fun goingBackHoldsTheSongYouLeftAsNextAcrossAReplan() = runTest {
        val r = rig(); r.start(origin = null)
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        r.h.seq.skipNext(); r.h.settle()
        val b = r.h.q()[r.h.index].uid
        r.h.seq.skipPrevious(); r.h.settle()
        assertEquals(5, r.h.index)
        assertEquals("the song you went back from is next", b, r.h.q()[6].uid)
        assertTrue("and it is HELD there", r.h.q()[6].djUserNext)
        r.driver.replanNow("listen")
        assertEquals("the per-track re-plan leaves it next", b, r.h.q()[6].uid)
    }

    @Test fun wrapDropsPlayedRecsEvenWhenSmartIsOffNow() = runTest {
        val r = rig(); r.start(ids = ids36.take(6), startIndex = 0, origin = null)
        r.h.seq.setRepeatMode(RepeatMode.ALL)
        r.h.seq.appendToQueue(listOf(QueueItem("sng_100", "Rec", smartRec = true)))
        assertEquals(ShuffleMode.OFF, r.h.seq.state.value.shuffleMode)
        repeat(7) { r.h.seq.skipNext(); r.h.settle() }   // 6 rows + the rec
        assertEquals("wrapped to the top", 0, r.h.index)
        assertTrue("played recs never replay as source rows", r.h.q().none { it.smartRec })
        assertEquals(6, r.h.q().size)
    }

    @Test fun recsNeverRepeatARowThatAlreadyPlayedThisRun() = runTest {
        val r = rig(); r.start(startIndex = 12)
        // The origin crate offers 12 songs that are ALREADY in this run (sng_0..11, mostly played) + fresh ones.
        r.c.recIdsProvider = { (0 until 12).map { "sng_$it" } + (100 until 110).map { "sng_$it" } }
        r.h.seq.setShuffleMode(ShuffleMode.SMART); r.h.settle()
        val recs = r.h.q().filter { it.smartRec }
        assertTrue("recs were sprinkled", recs.isNotEmpty())
        assertTrue("no rec repeats a source row of this run: ${recs.map { it.id }}", recs.all { it.id.removePrefix("sng_").toInt() >= 100 })
    }
}
