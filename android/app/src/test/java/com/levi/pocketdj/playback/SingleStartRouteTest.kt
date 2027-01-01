package com.levi.pocketdj.playback

import com.levi.pocketdj.data.edition.BlackOnlyGate
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The single-▶ start decision. The Black-only refusal must win over the YouTube branch (a merge once moved it). */
class SingleStartRouteTest {
    private val refuse = BlackOnlyGate.Verdict.Refuse("not in the black-artist list")
    private val allow = BlackOnlyGate.Verdict.Allow

    @Test fun switchOnYouTubeSongWithRefusedVerdictIsRefused() {
        assertEquals(SingleStartRoute.Refuse("not in the black-artist list"), singleStartRoute(isYouTube = true, blackOnlySession = true, verdict = refuse))
    }

    @Test fun switchOnYouTubeSongWithUnknownVerdictIsRefused() {
        // Unknown credits: the gate fails closed with its NOT_LOADED refusal, which must also block YouTube.
        val unknown = BlackOnlyGate.Verdict.Refuse("list not loaded")
        assertEquals(SingleStartRoute.Refuse("list not loaded"), singleStartRoute(isYouTube = true, blackOnlySession = true, verdict = unknown))
    }

    @Test fun switchOnYouTubeSongMatchingAnEligibleCreditGoesToYouTube() {
        assertEquals(SingleStartRoute.YouTube, singleStartRoute(isYouTube = true, blackOnlySession = true, verdict = allow))
    }

    @Test fun switchOffYouTubeSongGoesToYouTube() {
        assertEquals(SingleStartRoute.YouTube, singleStartRoute(isYouTube = true, blackOnlySession = false, verdict = null))
    }

    @Test fun switchOffNormalSongGoesToNormal() {
        assertEquals(SingleStartRoute.Normal, singleStartRoute(isYouTube = false, blackOnlySession = false, verdict = null))
    }

    @Test fun switchOnNonBlackNormalSongIsRefused() {
        assertEquals(SingleStartRoute.Refuse("not in the black-artist list"), singleStartRoute(isYouTube = false, blackOnlySession = true, verdict = refuse))
    }

    @Test fun switchOnEligibleNormalSongGoesToNormal() {
        assertEquals(SingleStartRoute.Normal, singleStartRoute(isYouTube = false, blackOnlySession = true, verdict = allow))
    }

    /** Source guard: play() must consult singleStartRoute before it can reach the YouTube player. */
    @Test fun playCallsSingleStartRouteBeforeYouTubeLoad() {
        val file = listOf(
            "src/main/java/com/levi/pocketdj/playback/PlaybackController.kt",
            "app/src/main/java/com/levi/pocketdj/playback/PlaybackController.kt",
        ).map(::File).first { it.exists() }
        val src = file.readText()
        val playStart = src.indexOf("suspend fun play(")
        val playEnd = src.indexOf("suspend fun playAlbum(", playStart)
        assertTrue("play() not found", playStart >= 0 && playEnd > playStart)
        val body = src.substring(playStart, playEnd)
        val routeAt = body.indexOf("singleStartRoute(")
        val loadAt = body.indexOf("youtube.load(")
        assertTrue("play() must call singleStartRoute", routeAt >= 0)
        assertTrue("play() must reach youtube.load only after the route", loadAt > routeAt)
    }
}
