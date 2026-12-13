package com.levi.pocketdj.screens.playlists

import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import com.levi.pocketdj.data.edition.BlackArtistCredits

/**
 * The "Black artists only" items of a Pocket / Playlist overflow menu (docs/design/black-artists-only.md). The switch
 * only ever narrows what plays; there is deliberately no inverse item.
 *
 * [unresearched] = distinct artists of the collection the credit list does not hold. Shown only while the switch is on
 * and the list is loaded; "Research these" hands them to [onResearch] (the caller POSTs them to the rip server).
 */
@Composable
fun ColumnScope.BlackOnlyMenuItems(
    prefix: String,
    on: Boolean,
    credits: BlackArtistCredits,
    unresearched: List<String>,
    dismiss: () -> Unit,
    onToggle: (Boolean) -> Unit,
    onResearch: (List<String>) -> Unit,
) {
    DropdownMenuItem(
        text = { Text("Black artists only") },
        trailingIcon = { if (on) Icon(Icons.Filled.Check, contentDescription = "On") },
        onClick = { dismiss(); onToggle(!on) },
        modifier = Modifier.testTag("$prefix-black-only-toggle"),
    )
    if (on && !credits.loaded) {
        DropdownMenuItem(
            text = { Text("Black-artist list not loaded") },
            enabled = false,
            onClick = {},
            modifier = Modifier.testTag("$prefix-black-only-not-loaded"),
        )
    }
    if (on && credits.loaded && unresearched.isNotEmpty()) {
        DropdownMenuItem(
            text = { Text("${unresearched.size} artists not yet researched") },
            enabled = false,
            onClick = {},
            modifier = Modifier.testTag("$prefix-black-only-unknown-count"),
        )
        DropdownMenuItem(
            text = { Text("Research these") },
            onClick = { dismiss(); onResearch(unresearched) },
            modifier = Modifier.testTag("$prefix-black-only-research"),
        )
    }
}

/** The user-facing line for a finished "Research these" POST. */
fun descentResearchMessage(queued: Int): String =
    if (queued == 1) "Queued 1 artist for research" else "Queued $queued artists for research"
