package com.levi.pocketdj.playback.durable

import com.levi.pocketdj.playback.sequencer.QueueItem
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The black-only session switch and row skip are OPTIONAL snapshot keys: no schema bump, absent = off. */
class BlackOnlySnapshotTest {
    private fun snap(session: Boolean? = true) = SessionSnapshot(
        sessionId = "pses_B",
        source = SessionSourceRef("playlist", "set_now_playing", "Mix"),
        queue = listOf(
            SessionRow("a", "A", "x"),
            SessionRow("x", "X", "y", blackOnlySkip = true),
        ),
        index = 0,
        blackOnlySession = session,
    )

    @Test
    fun roundTrip_keepsTheSwitchAndTheRowSkip() {
        val back = SessionSnapshot.decode(SessionSnapshot.encode(snap()))!!
        assertEquals(true, back.blackOnlySession)
        assertEquals(true, back.queue[1].blackOnlySkip)
        assertNull(back.queue[0].blackOnlySkip)
        val items = back.toQueueItems()
        assertTrue(items[1].blackOnlySkip)
        assertTrue(items[1].skipped)
        assertFalse(items[0].skipped)
        // a row built from a QueueItem carries the skip
        assertEquals(true, SessionSnapshot.row(QueueItem("x", blackOnlySkip = true)).blackOnlySkip)
        assertNull(SessionSnapshot.row(QueueItem("x")).blackOnlySkip)
    }

    @Test
    fun switchOff_isAbsentFromTheFile() {
        val text = SessionSnapshot.encode(snap(session = null))
        val root = Json.parseToJsonElement(text).jsonObject
        assertFalse(root.containsKey("blackOnlySession"))
        assertNull(SessionSnapshot.decode(text)!!.blackOnlySession)
    }

    @Test
    fun oldSnapshotWithoutTheKeys_decodesOff() {
        val old = """{"schemaVersion":1,"sessionId":"pses_A","source":{"kind":"playlist","id":"set_x"},
            "queue":[{"songId":"a","title":"A","artist":"x"}],"index":0}"""
        val back = SessionSnapshot.decode(old)!!
        assertNull(back.blackOnlySession)
        assertFalse(back.toQueueItems()[0].blackOnlySkip)
        assertTrue((Json.parseToJsonElement(old).jsonObject["queue"] as JsonArray).size == 1)
    }
}
