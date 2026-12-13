package com.levi.pocketdj.playback

import com.levi.pocketdj.data.edition.BlackOnlyGate

/** Where a single-song ▶ goes (pure; [singleStartRoute]). */
internal sealed interface SingleStartRoute {
    /** Not started: the Black-only session refused it. [notice] is shown to the user. */
    data class Refuse(val notice: String) : SingleStartRoute
    /** The embedded YouTube player (docs/design/youtube-source.md). */
    data object YouTube : SingleStartRoute
    /** The normal Exo / Apple Music / rip ladder. */
    data object Normal : SingleStartRoute
}

/**
 * The start decision for a single ▶, in the order [PlaybackController.play] must honour: the Black-only session
 * gate runs BEFORE the YouTube branch, so a YouTube song that the session refuses never reaches the YouTube player.
 *
 * [verdict] is the Black-only gate's answer; the caller computes it only when [blackOnlySession] is on (null = allow).
 * With the switch off this is exactly "YouTube songs go to YOUTUBE, everything else to NORMAL".
 */
internal fun singleStartRoute(
    isYouTube: Boolean,
    blackOnlySession: Boolean,
    verdict: BlackOnlyGate.Verdict?,
): SingleStartRoute = when {
    blackOnlySession && verdict is BlackOnlyGate.Verdict.Refuse -> SingleStartRoute.Refuse(verdict.notice)
    isYouTube -> SingleStartRoute.YouTube
    else -> SingleStartRoute.Normal
}
