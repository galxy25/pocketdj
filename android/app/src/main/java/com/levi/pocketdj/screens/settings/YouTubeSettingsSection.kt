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
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.TextButton
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import com.levi.pocketdj.data.youtube.YouTubeAccount
import com.levi.pocketdj.data.youtube.YouTubeLibrary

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
        YouTubeAccountRows(graph)
    }
}

/** Google sign-in + library import (phase 6): playlists (YouTube Music's too) and Liked Music become playlists here. */
@androidx.compose.runtime.Composable
private fun YouTubeAccountRows(graph: com.levi.pocketdj.di.AppGraph) {
    val account = remember(graph) { graph.collectionsGraph.youtubeAccount }
    val label by account.label.collectAsState()
    val scope = rememberCoroutineScope()
    var status by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }

    suspend fun import(token: String) {
        status = "Syncing…"
        val r = YouTubeLibrary.importAll(
            token, graph.collectionsGraph.youtubeSongs, graph.collections,
            java.io.File(graph.appContext.filesDir, YouTubeLibrary.LINKS_FILE),
        ) { name -> status = "Syncing $name…" }
        status = if (r.playlists == 0) "Nothing to import yet." else buildString {
            append("Synced ${r.playlists} playlists (${r.songs} songs from YouTube")
            append(if (r.pushed > 0) ", ${r.pushed} sent to YouTube)." else ").")
            if (r.pushLeft > 0) append(" ${r.pushLeft} more go up on the next sync.")
        }
    }
    fun run(work: suspend () -> Unit) {
        busy = true
        scope.launch {
            runCatching { work() }.onFailure { status = "YouTube didn't answer. Try again in a bit." }
            busy = false
        }
    }
    val consent = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) { res ->
        run { account.finish(res.data); status = "Signed in. Import your playlists below." }
    }
    fun signIn() = run {
        when (val g = account.authorize()) {
            is YouTubeAccount.Grant.NeedsConsent -> consent.launch(IntentSenderRequest.Builder(g.intent.intentSender).build())
            is YouTubeAccount.Grant.Token -> { account.remember(g.accessToken); status = "Signed in. Import your playlists below." }
        }
    }

    if (label != null) {
        Text("YouTube account: $label", style = MaterialTheme.typography.bodyMedium)
        OutlinedButton(enabled = !busy, onClick = {
            run {
                when (val g = account.authorize()) {
                    is YouTubeAccount.Grant.Token -> import(g.accessToken)
                    is YouTubeAccount.Grant.NeedsConsent -> consent.launch(IntentSenderRequest.Builder(g.intent.intentSender).build())
                }
            }
        }, modifier = Modifier.testTag("settings-youtube-import")) { Text("Sync my playlists and Liked Music") }
        TextButton(onClick = { run { account.signOut(); status = null } }) { Text("Sign out of YouTube") }
    } else {
        OutlinedButton(enabled = !busy, onClick = { signIn() }, modifier = Modifier.testTag("settings-youtube-signin")) { Text("Sign in with Google") }
    }
    status?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
}
