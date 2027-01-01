package com.levi.pocketdj.playback.youtube

import android.view.ViewGroup
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.min
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

/**
 * The floating YouTube player (iOS `YouTubePlayerOverlay`, docs/design/youtube-source.md). YouTube's terms require
 * the player to be visible while it plays, at least 200 x 200 dp, with nothing drawn over it: whenever a video is
 * loaded this box floats above every screen, small in a corner or expanded. Our controls sit below the video.
 * The activity leaving the foreground pauses it.
 */
@Composable
fun YouTubePlayerOverlay(engine: YouTubeEngine) {
    val st by engine.state.collectAsState()
    val owner = LocalLifecycleOwner.current
    val context = LocalContext.current
    DisposableEffect(owner, engine) {
        engine.attach(context)
        val obs = LifecycleEventObserver { _, e -> if (e == Lifecycle.Event.ON_PAUSE) engine.pauseForBackground() }
        owner.lifecycle.addObserver(obs)
        onDispose { owner.lifecycle.removeObserver(obs) }
    }
    val view = engine.view
    if (!st.active || view == null) return
    var expanded by remember { mutableStateOf(false) }
    BoxWithConstraints(Modifier.fillMaxSize().padding(12.dp)) {
        val width = if (expanded) min(maxWidth, 720.dp) else MIN_SIDE
        val height = if (expanded) maxOf(MIN_SIDE, width * 9f / 16f) else MIN_SIDE
        Column(
            Modifier.align(if (expanded) Alignment.Center else Alignment.BottomEnd),
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            AndroidView(
                factory = { (view.parent as? ViewGroup)?.removeView(view); view },
                modifier = Modifier.size(width, height).clip(RoundedCornerShape(10.dp)).testTag("youtube-player"),
            )
            Row(
                Modifier.background(MaterialTheme.colorScheme.surface.copy(alpha = 0.9f), RoundedCornerShape(50)).padding(horizontal = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                st.notice?.let { Text(it, style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(horizontal = 6.dp)) }
                IconButton(onClick = { engine.toggle() }) {
                    Icon(if (st.playing) Icons.Filled.Pause else Icons.Filled.PlayArrow, contentDescription = if (st.playing) "Pause" else "Play")
                }
                IconButton(onClick = { expanded = !expanded }) {
                    Text(if (expanded) "Shrink" else "Expand", style = MaterialTheme.typography.labelSmall)
                }
                // Background and car listening (YouTube's terms keep OUR player in the foreground): YouTube Music can.
                st.videoId?.let(YouTubeEngine::youTubeMusicUrl)?.let { url ->
                    val ctx = androidx.compose.ui.platform.LocalContext.current
                    androidx.compose.material3.TextButton(
                        onClick = {
                            engine.handOffToYouTubeMusic()
                            runCatching { ctx.startActivity(android.content.Intent(android.content.Intent.ACTION_VIEW, android.net.Uri.parse(url)).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)) }
                        },
                        modifier = Modifier.testTag("youtube-open-music"),
                    ) { Text("YouTube Music ↗", style = MaterialTheme.typography.labelSmall) }
                }
            }
        }
    }
}

private val MIN_SIDE = 200.dp
