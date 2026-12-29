package com.levi.pocketdj.data.edition

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The credits store never holds a play: a slow or hung network cannot push ensureLoaded past its bound. */
@OptIn(ExperimentalCoroutinesApi::class)
class BlackArtistCreditsStoreTest {
    private val good = """{"credits":["Jill Scott"]}""".toByteArray()
    private val bad = "<html>".toByteArray()

    @Test
    fun ensureLoaded_withASlowNetwork_returnsAtTheBoundNotAfterTheNetwork() = runTest {
        val store = BlackArtistCreditsStore(
            cached = { null },
            io = kotlinx.coroutines.Dispatchers.Unconfined,
            fetch = { _ -> delay(60_000); good },   // a hung server
        )
        val t0 = testScheduler.currentTime
        val got = store.ensureLoaded(timeoutMs = 3_000)
        assertFalse(got.loaded)                      // fail-closed
        assertEquals(3_000L, testScheduler.currentTime - t0)       // bounded by the ensure timeout
    }

    @Test
    fun ensureLoaded_usesTheDiskCacheWithoutWaitingForTheNetwork() = runTest {
        val store = BlackArtistCreditsStore(
            cached = { good },
            io = kotlinx.coroutines.Dispatchers.Unconfined,
            fetch = { _ -> delay(60_000); good },
        )
        val t0 = testScheduler.currentTime
        assertEquals(setOf("Jill Scott"), store.ensureLoaded().credits)
        assertEquals(0L, testScheduler.currentTime - t0)
    }

    @Test
    fun aLaunchRefreshInFlight_doesNotQueueAPlayBehindIt() = runTest {
        val store = BlackArtistCreditsStore(
            cached = { null },
            io = kotlinx.coroutines.Dispatchers.Unconfined,
            fetch = { timeoutMs -> delay(timeoutMs); null },   // the launch refresh holds on for its whole cap
        )
        backgroundScope.launch { store.refresh(timeoutMs = 20_000) }
        runCurrent()
        val t0 = testScheduler.currentTime
        store.ensureLoaded(timeoutMs = 3_000)
        assertEquals(3_000L, testScheduler.currentTime - t0)
    }

    @Test
    fun aGoodDownloadLoadsAndSaves_aBadOneNeverReplacesTheLoadedList() = runTest {
        var saved: ByteArray? = null
        var payload = good
        val store = BlackArtistCreditsStore(cached = { null }, fetch = { _ -> payload }, save = { saved = it }, io = kotlinx.coroutines.Dispatchers.Unconfined)
        store.refresh()
        assertEquals(setOf("Jill Scott"), store.state.value.credits)
        assertTrue(store.state.value.loaded)
        assertTrue(saved != null)
        payload = bad
        store.refresh()
        assertEquals(setOf("Jill Scott"), store.state.value.credits)
    }

    // MARK: foreground refresh: 10-minute throttle (injected clock) and a changed list reaching state

    private fun throttled(clock: () -> Long, fetch: suspend (Long) -> ByteArray?) = BlackArtistCreditsStore(
        cached = { null },
        io = kotlinx.coroutines.Dispatchers.Unconfined,
        fetch = fetch,
        now = clock,
    )

    @Test
    fun refreshIfStale_runsWhenNeverAttempted_then_skipsInsideTenMinutes_then_runsAfter() = runTest {
        var t = 1_800_000_000_000L
        var hits = 0
        val store = throttled({ t }) { _ -> hits++; good }
        store.refreshIfStale()                               // never attempted: runs
        assertEquals(1, hits)
        t += 9 * 60_000L
        store.refreshIfStale()                               // 9 min: inside the window
        assertEquals(1, hits)
        t += 2 * 60_000L
        store.refreshIfStale()                               // 11 min: runs again
        assertEquals(2, hits)
    }

    @Test
    fun launchRefresh_isNeverThrottled_andRecordsTheAttempt() = runTest {
        var t = 1_800_000_000_000L
        var hits = 0
        val store = throttled({ t }) { _ -> hits++; good }
        store.refresh()
        store.refresh()                                      // same instant: a direct refresh still goes out
        assertEquals(2, hits)
        store.refreshIfStale()                               // ...and that counts as an attempt for the throttle
        assertEquals(2, hits)
        t += 10 * 60_000L
        store.refreshIfStale()
        assertEquals(3, hits)
    }

    @Test
    fun refreshIfStale_identicalList_doesNotEmitAgain_changedList_does() = runTest {
        var t = 1_800_000_000_000L
        var body = good
        val store = throttled({ t }) { _ -> body }
        val emissions = mutableListOf<BlackArtistCredits>()
        val job = launch(UnconfinedTestDispatcher(testScheduler)) {
            store.state.collect { emissions += it }
        }
        store.refresh()                                      // first install
        assertEquals(1, emissions.count { it.loaded })
        t += 11 * 60_000L
        store.refreshIfStale()                               // same names back: StateFlow equality, no new emission
        assertEquals(1, emissions.count { it.loaded })
        body = """{"credits":["Jill Scott","Erykah Badu"]}""".toByteArray()
        t += 11 * 60_000L
        store.refreshIfStale()                               // a real change propagates through state
        assertEquals(setOf("Jill Scott", "Erykah Badu"), store.state.value.credits)
        assertEquals(2, emissions.count { it.loaded })
        job.cancel()
    }
    @Test
    fun anEmptyListIsNeverInstalled_andTheGoodOneStays() = runTest {
        var body: ByteArray = good
        val store = BlackArtistCreditsStore(cached = { null }, fetch = { _ -> body }, io = kotlinx.coroutines.Dispatchers.Unconfined)
        store.refresh()
        assertEquals(setOf("Jill Scott"), store.state.value.credits)
        body = """{"generatedAt":"2026-12-13T00:00:00Z","credits":[]}""".toByteArray()
        store.refresh()
        assertEquals("an empty list would unblock every song: refused", setOf("Jill Scott"), store.state.value.credits)
    }

    @Test
    fun anOlderGeneratedAtIsRefused_andIsNotSaved_newerIsAccepted() = runTest {
        var body = """{"generatedAt":"2026-12-12T00:00:00Z","credits":["Jill Scott"]}""".toByteArray()
        val saves = mutableListOf<ByteArray>()
        val store = BlackArtistCreditsStore(cached = { null }, fetch = { _ -> body },
            save = { saves += it }, io = kotlinx.coroutines.Dispatchers.Unconfined)
        store.refresh()
        assertEquals(1, saves.size)
        body = """{"generatedAt":"2026-12-01T00:00:00Z","credits":["Nobody"]}""".toByteArray()
        store.refresh()
        assertEquals("a stale copy must not roll a decision back", setOf("Jill Scott"), store.state.value.credits)
        assertEquals("the stale copy is not cached either", 1, saves.size)
        body = """{"generatedAt":"2026-12-20T00:00:00Z","credits":["Erykah Badu"]}""".toByteArray()
        store.refresh()
        assertEquals(setOf("Erykah Badu"), store.state.value.credits)
        assertEquals("2026-12-20T00:00:00Z", store.state.value.generatedAt)
        assertEquals(2, saves.size)
    }

    // MARK: a generatedAt more than 10 minutes in the future is ignored (fast clock), on the new list and the cached one

    private val nowMs = 1_800_000_000_000L                 // 2027-01-15T08:00:00Z

    @Test
    fun aFutureGeneratedAt_onTheNewList_isIgnored_andAnOlderCorrectListStillInstalls() = runTest {
        var body = """{"generatedAt":"2027-01-15T08:30:00Z","credits":["Jill Scott"]}""".toByteArray()
        val store = BlackArtistCreditsStore(cached = { null }, fetch = { _ -> body },
            io = kotlinx.coroutines.Dispatchers.Unconfined, now = { nowMs })
        store.refresh()
        assertEquals("a fast-clock list still installs", setOf("Jill Scott"), store.state.value.credits)
        assertEquals("the future date is not stored", null, store.state.value.generatedAt)
        body = """{"generatedAt":"2027-01-14T00:00:00Z","credits":["Erykah Badu"]}""".toByteArray()
        store.refresh()
        assertEquals("a correct list must not be locked out by a future date", setOf("Erykah Badu"), store.state.value.credits)
    }

    @Test
    fun aFutureGeneratedAt_onTheCachedList_doesNotLockOutTheNewerDownload() = runTest {
        val cachedFuture = """{"generatedAt":"2027-01-15T08:30:00Z","credits":["Jill Scott"]}""".toByteArray()
        val fresh = """{"generatedAt":"2027-01-14T00:00:00Z","credits":["Erykah Badu"]}""".toByteArray()
        val store = BlackArtistCreditsStore(cached = { cachedFuture }, fetch = { _ -> fresh },
            io = kotlinx.coroutines.Dispatchers.Unconfined, now = { nowMs })
        store.loadCached()
        assertEquals(setOf("Jill Scott"), store.state.value.credits)
        store.refresh()
        assertEquals("an older-but-valid download replaces a future-stamped cache", setOf("Erykah Badu"), store.state.value.credits)
    }
}
