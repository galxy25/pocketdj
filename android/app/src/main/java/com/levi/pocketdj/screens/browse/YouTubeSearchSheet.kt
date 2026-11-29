package com.levi.pocketdj.screens.browse

import android.annotation.SuppressLint
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddCircleOutline
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import coil.compose.AsyncImage
import com.levi.pocketdj.data.youtube.YouTubeSearch
import com.levi.pocketdj.data.youtube.YouTubeSongsStore
import com.levi.pocketdj.di.AppGraph
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * Search YouTube and add videos as songs (iOS `YouTubeSearchView`, docs/design/youtube-source.md). Tap a result to
 * add and play it; + adds it to the library so the usual Add to... menus work on it. When the server can't search,
 * "Search on YouTube" opens YouTube's own page with an "Add this video" button.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun YouTubeSearchSheet(onDismiss: () -> Unit, onPlayed: (String) -> Unit = {}) {
    val context = LocalContext.current
    val graph = remember { AppGraph.get(context) }
    val store = remember { graph.collectionsGraph.youtubeSongs }
    val scope = rememberCoroutineScope()
    val catalog by graph.catalogRepository.state.collectAsState()
    var query by remember { mutableStateOf("") }
    var results by remember { mutableStateOf<List<YouTubeSearch.Video>>(emptyList()) }
    var searching by remember { mutableStateOf(false) }
    var fallback by remember { mutableStateOf(false) }
    var showWeb by remember { mutableStateOf(false) }

    fun add(v: YouTubeSearch.Video): String =
        store.add(listOf(v.entry(System.currentTimeMillis().toDouble()))).firstOrNull() ?: YouTubeSongsStore.songId(v.videoId)

    fun run() {
        val q = query.trim()
        if (q.isEmpty()) return
        scope.launch {
            searching = true
            val link = YouTubeSearch.videoIdFromLink(q)
            if (link != null) {
                results = listOfNotNull(YouTubeSearch.lookup(link)); fallback = false
            } else {
                val device = graph.settings.ensureInstallId()
                when (val r = YouTubeSearch.search(q, com.levi.pocketdj.data.config.RemoteEndpoints.youtubeSearchBase, device,
                    songsFirst = graph.settings.current().youtubeMusicSubscriber)) {
                    is YouTubeSearch.Outcome.Results -> { results = r.videos; fallback = false }
                    YouTubeSearch.Outcome.WebFallback -> { results = emptyList(); fallback = true }
                }
            }
            searching = false
        }
    }

    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
            OutlinedTextField(
                value = query, onValueChange = { query = it },
                placeholder = { Text("Search YouTube or paste a link") },
                singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { run() }),
                modifier = Modifier.fillMaxWidth().testTag("youtube-search-field"),
            )
            if (fallback) {
                Text("PocketDJ's YouTube search is busy right now. Search on YouTube, open a video, then tap Add this video.",
                    style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 8.dp))
                TextButton(onClick = { showWeb = true }) { Text("Search on YouTube") }
            }
            Box(Modifier.fillMaxWidth().height(480.dp)) {
                if (searching) CircularProgressIndicator(Modifier.align(Alignment.Center))
                else if (results.isEmpty() && !fallback) {
                    Text("Find songs and videos, or paste a YouTube link. YouTube plays while PocketDJ is open.",
                        style = MaterialTheme.typography.bodyMedium, modifier = Modifier.align(Alignment.Center).padding(24.dp))
                }
                LazyColumn(Modifier.fillMaxSize()) {
                    items(results, key = { it.videoId }) { v ->
                        val added = catalog.catalog?.songsById?.containsKey(YouTubeSongsStore.songId(v.videoId)) == true
                        Row(
                            Modifier.fillMaxWidth().clickable {
                                val id = add(v)
                                scope.launch { graph.playbackController.play(id, queueAlbumContext = false); onPlayed(id) }
                            }.padding(vertical = 8.dp).testTag("youtube-result-${v.videoId}"),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            AsyncImage(model = v.thumb, contentDescription = null, modifier = Modifier.size(width = 64.dp, height = 36.dp))
                            Column(Modifier.weight(1f)) {
                                Text(v.title, maxLines = 2, overflow = TextOverflow.Ellipsis)
                                Text(listOfNotNull(v.artist, v.durationS?.let { "%d:%02d".format(it / 60, it % 60) }).joinToString(" · "),
                                    style = MaterialTheme.typography.bodySmall, maxLines = 1)
                            }
                            if (added) Icon(Icons.Filled.CheckCircle, contentDescription = "Added")
                            else IconButton(onClick = { add(v) }) { Icon(Icons.Filled.AddCircleOutline, contentDescription = "Add ${v.title}") }
                        }
                    }
                }
            }
        }
    }
    if (showWeb) YouTubeWebSearchDialog(query.trim(), onDismiss = { showWeb = false }) { add(it) }
}

/** YouTube's own search page (the no-quota fallback), with a native "Add this video" button outside the page. */
@SuppressLint("SetJavaScriptEnabled")
@Composable
private fun YouTubeWebSearchDialog(query: String, onDismiss: () -> Unit, onAdd: (YouTubeSearch.Video) -> Unit) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var videoId by remember { mutableStateOf<String?>(null) }
    val view = remember {
        WebView(context).apply {
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.setSupportMultipleWindows(false)
            settings.allowFileAccess = false
            webChromeClient = WebChromeClient()
            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(v: WebView, request: WebResourceRequest): Boolean {
                    val host = request.url.host?.lowercase().orEmpty()
                    val ok = request.url.scheme == "https" && (host == "youtube.com" || host.endsWith(".youtube.com") || host == "youtu.be" || host == "consent.google.com")
                    return !ok
                }
            }
            loadUrl(YouTubeSearch.webSearchUrl(query))
        }
    }
    // YouTube is a single-page app: its address changes without a load, so look once a second.
    LaunchedEffect(view) { while (true) { videoId = view.url?.let(YouTubeSearch::videoIdFromLink); delay(1000) } }
    DisposableEffect(view) { onDispose { runCatching { view.onPause(); view.loadUrl("about:blank"); view.destroy() } } }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().padding(8.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                TextButton(onClick = onDismiss) { Text("Done") }
                Button(enabled = videoId != null, onClick = {
                    val id = videoId ?: return@Button
                    scope.launch { YouTubeSearch.lookup(id)?.let(onAdd) }
                }, modifier = Modifier.testTag("youtube-add-this-video")) { Text("Add this video") }
            }
            AndroidView(factory = { view }, modifier = Modifier.fillMaxSize())
        }
    }
}
