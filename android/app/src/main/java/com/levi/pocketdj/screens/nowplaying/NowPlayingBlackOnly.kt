package com.levi.pocketdj.screens.nowplaying

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import com.levi.pocketdj.data.edition.BlackArtistCredits
import com.levi.pocketdj.screens.playlists.OverflowMenu

/**
 * The Now Playing session "Black artists only" switch (docs/design/black-artists-only.md), in its own ⋯ menu. The
 * session switch narrows only what plays from here on; there is no inverse item.
 */
@Composable
fun NowPlayingBlackOnlyMenu(on: Boolean, credits: BlackArtistCredits, onToggle: (Boolean) -> Unit) {
    OverflowMenu(icon = Icons.Filled.MoreHoriz, contentDescription = "Now Playing options") { dismiss ->
        DropdownMenuItem(
            text = { Text("Black artists only") },
            trailingIcon = { if (on) Icon(Icons.Filled.Check, contentDescription = "On") },
            onClick = { dismiss(); onToggle(!on) },
            modifier = Modifier.testTag("np-black-only-toggle"),
        )
        if (on && !credits.loaded) {
            DropdownMenuItem(
                text = { Text("Black-artist list not loaded") },
                enabled = false,
                onClick = {},
                modifier = Modifier.testTag("np-black-only-not-loaded"),
            )
        }
    }
}
