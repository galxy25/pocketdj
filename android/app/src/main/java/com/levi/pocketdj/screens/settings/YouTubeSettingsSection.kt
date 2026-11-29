package com.levi.pocketdj.screens.settings

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import com.levi.pocketdj.shell.SettingsSection
import kotlinx.coroutines.launch

/** Settings > YouTube (iOS `SettingsView.youtubeSection`, docs/design/youtube-source.md). */
fun youtubeSettingsSection() = SettingsSection("youtube", 407) { host ->
    val graph = host.graph
    val s by remember(graph) { graph.settings.settings }.collectAsState(initial = null)
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.weight(1f)) {
            Text("YouTube", style = MaterialTheme.typography.titleMedium)
            Text(
                "Search YouTube and add videos to your collections. YouTube plays in its own player while PocketDJ is open: " +
                    "not in the background, in the car or in Mix. With YouTube Music, search lists its own tracks first, and the " +
                    "player's YouTube Music button keeps the song going in that app (background and car). Uses YouTube API Services; see YouTube's Terms of Service and Google's Privacy Policy.",
                style = MaterialTheme.typography.bodySmall,
            )
        }
        Switch(
            checked = s?.youtubeEnabled ?: true,
            onCheckedChange = { on -> graph.appScope.launch { graph.settings.setYouTubeEnabled(on) } },
            modifier = Modifier.testTag("settings-youtube"),
        )
    }
    if (s?.youtubeEnabled != false) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
            Text("I subscribe to YouTube Music", style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
            Switch(
                checked = s?.youtubeMusicSubscriber ?: false,
                onCheckedChange = { on -> graph.appScope.launch { graph.settings.setYouTubeMusicSubscriber(on) } },
                modifier = Modifier.testTag("settings-youtube-music-subscriber"),
            )
        }
    }
}
