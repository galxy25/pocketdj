package com.levi.pocketdj.playback.youtube

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.MutableContextWrapper
import android.net.Uri
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.levi.pocketdj.data.youtube.YouTubeSongsStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject

/**
 * Plays `yt_` rows through YouTube's official IFrame player (iOS `YouTubePlaybackProvider`,
 * docs/design/youtube-source.md; ported from AfricanIntellect.Club's PlayerHost). One app-wide WebView that
 * [YouTubePlayerOverlay] shows whenever a video is loaded: YouTube's terms require the player to be visible while
 * it plays. The app pauses it when it leaves the foreground ([pauseForBackground]) and never resumes by itself.
 * Main thread only.
 */
class YouTubeEngine(private val appContext: Context) {
    data class State(
        val songId: String? = null,
        val videoId: String? = null,
        val playing: Boolean = false,
        val positionS: Double = 0.0,
        val durationS: Double = 0.0,
        val notice: String? = null,
    ) {
        val active: Boolean get() = videoId != null
    }

    sealed interface End { data object Finished : End; data class Failed(val code: Int) : End }

    private val _state = MutableStateFlow(State())
    val state: StateFlow<State> = _state.asStateFlow()

    /** Fired once per loaded video: natural end or a player error (101/150 = embedding disabled). */
    @Volatile var onEnded: ((songId: String, End) -> Unit)? = null

    private val wrapper = MutableContextWrapper(appContext)
    private var web: WebView? = null
    private var ready = false
    private val queued = ArrayList<String>()
    private var endFired = false

    /** The WebView the overlay hosts; created on first load. Re-parent with [attach] to an Activity context. */
    val view: WebView? get() = web

    fun attach(context: Context) { wrapper.baseContext = context }

    /** [videoId] = a catalog row's YouTube match (phase 5); a `yt_` row carries its own. */
    fun load(songId: String, startS: Double = 0.0, videoId: String? = null): Boolean {
        val vid = videoId?.takeIf(YouTubeSongsStore::isVideoId) ?: YouTubeSongsStore.videoIdFromSongId(songId) ?: return false
        val w = web ?: create().also { web = it }
        endFired = false
        _state.value = State(songId = songId, videoId = vid)
        run("loadYouTube('$vid', $startS, true)") // vid is validated [A-Za-z0-9_-]{11}
        w.onResume()
        return true
    }

    /** Hand off to YouTube Music (phase 6b): pause here so two players never sound at once. */
    fun handOffToYouTubeMusic() {
        run("ytPause()")
        _state.value = _state.value.copy(playing = false, notice = "Playing in YouTube Music")
    }

    fun play() { _state.value = _state.value.copy(notice = null); web?.onResume(); run("ytPlay()") }
    fun pause() { run("ytPause()") }
    fun toggle() { if (_state.value.playing) pause() else play() }
    fun seek(seconds: Double) { run("ytSeek(${seconds.coerceAtLeast(0.0)})") }

    fun stop() {
        run("ytStop()")
        _state.value = State()
    }

    fun pauseForBackground() {
        if (!_state.value.active) return
        val wasPlaying = _state.value.playing
        run("ytPause()")
        web?.onPause()
        if (wasPlaying) _state.value = _state.value.copy(playing = false, notice = "Paused: YouTube plays while PocketDJ is open. YouTube Music ↗ keeps it going")
    }

    /** Pure reaction to a page report; internal for tests. */
    internal fun receive(r: Report) {
        val s = _state.value
        _state.value = s.copy(
            playing = r.state == 1 || r.state == 3,
            positionS = if (r.state != null) r.pos else s.positionS,
            durationS = if (r.dur > 0) r.dur else s.durationS,
        )
        val songId = s.songId ?: return
        if (endFired) return
        if (r.type == "state" && r.state == 0) {
            endFired = true
            onEnded?.invoke(songId, End.Finished)
        } else if (r.type == "error") {
            endFired = true
            val code = r.code ?: -1
            _state.value = _state.value.copy(notice = if (code == 101 || code == 150) "This video can't play here" else "YouTube couldn't play this video")
            onEnded?.invoke(songId, End.Failed(code))
        }
    }

    data class Report(val type: String, val state: Int? = null, val pos: Double = 0.0, val dur: Double = 0.0, val code: Int? = null) {
        companion object {
            fun decode(text: String): Report? = runCatching {
                val o = JSONObject(text)
                Report(
                    type = o.getString("type"),
                    state = if (o.has("state")) o.getInt("state") else null,
                    pos = o.optDouble("pos", 0.0),
                    dur = o.optDouble("dur", 0.0),
                    code = if (o.has("code")) o.getInt("code") else null,
                )
            }.getOrNull()
        }
    }

    private fun run(js: String) {
        val w = web ?: return
        if (ready) w.evaluateJavascript(js, null) else queued.add(js)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun create(): WebView = WebView(wrapper).apply {
        layoutParams = android.view.ViewGroup.LayoutParams(android.view.ViewGroup.LayoutParams.MATCH_PARENT, android.view.ViewGroup.LayoutParams.MATCH_PARENT)
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.mediaPlaybackRequiresUserGesture = false
        settings.setSupportMultipleWindows(false)
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        setBackgroundColor(0xFF000000.toInt())
        webChromeClient = WebChromeClient()
        webViewClient = object : WebViewClient() {
            // Links out of the player (the YouTube logo, "Watch on YouTube") leave the app; our page never navigates.
            override fun shouldOverrideUrlLoading(v: WebView, request: WebResourceRequest): Boolean {
                if (!request.isForMainFrame) return false
                if (request.url.scheme == "https") {
                    runCatching {
                        v.context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(request.url.toString())).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                }
                return true
            }
            override fun onPageFinished(v: WebView, url: String?) {
                ready = true
                queued.forEach { v.evaluateJavascript(it, null) }
                queued.clear()
            }
        }
        // Only our own local page may post to the bridge, never YouTube's frames.
        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            WebViewCompat.addWebMessageListener(this, YouTubePlayerPage.BRIDGE, setOf(YouTubePlayerPage.ORIGIN)) { _, message, _, isMainFrame, _ ->
                if (!isMainFrame) return@addWebMessageListener
                val text = message.data?.takeIf { it.length <= 2_000 } ?: return@addWebMessageListener
                Report.decode(text)?.let(::receive)
            }
        }
        loadDataWithBaseURL(YouTubePlayerPage.ORIGIN, YouTubePlayerPage.HTML, "text/html", "utf-8", null)
    }

    companion object {
        /** The song in YouTube Music: its app takes this link over and can play in the background and the car. Pure. */
        fun youTubeMusicUrl(videoId: String): String? =
            if (com.levi.pocketdj.data.youtube.YouTubeSongsStore.isVideoId(videoId)) "https://music.youtube.com/watch?v=$videoId" else null
    }
}
