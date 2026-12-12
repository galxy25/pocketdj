package com.levi.pocketdj.data.edition

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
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
}
