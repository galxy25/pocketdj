package com.levi.pocketdj.playback.youtube

/**
 * The local page holding YouTube's OFFICIAL IFrame player and nothing else (iOS `YouTubePlayerPage`). Loaded with
 * base URL [ORIGIN], which gives YouTube the origin it requires from embedded players (a missing one = "error 153").
 * Nothing is drawn over the player and no script is injected into it.
 */
object YouTubePlayerPage {
    const val ORIGIN = "https://pocket-dj.com"
    /** The message port our page posts to; only frames of [ORIGIN] can reach it. */
    const val BRIDGE = "pdjYouTube"

    val HTML = """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
<meta name="referrer" content="strict-origin-when-cross-origin">
<style>
  html, body { margin: 0; padding: 0; background: #000; height: 100%; overflow: hidden; }
  #yt, iframe { position: absolute; inset: 0; width: 100%; height: 100%; border: 0; }
</style>
</head>
<body>
<div id="yt"></div>
<script>
  function post(m) { try { $BRIDGE.postMessage(JSON.stringify(m)); } catch (e) {} }
  var player = null, apiReady = false, pending = null, playerReady = false;
  function onYouTubeIframeAPIReady() {
    apiReady = true;
    post({ type: 'api' });
    if (pending) { var p = pending; pending = null; loadYouTube(p.id, p.start, p.autoplay); }
  }
  function snapshot(type) {
    var m = { type: type };
    try {
      if (player && playerReady) { m.state = player.getPlayerState(); m.pos = player.getCurrentTime() || 0; m.dur = player.getDuration() || 0; }
    } catch (e) {}
    post(m);
  }
  function loadYouTube(id, start, autoplay) {
    if (!apiReady) { pending = { id: id, start: start, autoplay: autoplay }; return; }
    if (player && playerReady) {
      if (autoplay) { player.loadVideoById({ videoId: id, startSeconds: start || 0 }); }
      else { player.cueVideoById({ videoId: id, startSeconds: start || 0 }); }
      return;
    }
    if (player) { pending = { id: id, start: start, autoplay: autoplay }; return; }
    player = new YT.Player('yt', {
      width: '100%', height: '100%', videoId: id,
      playerVars: { playsinline: 1, enablejsapi: 1, origin: '$ORIGIN', start: Math.floor(start || 0), autoplay: autoplay ? 1 : 0, rel: 0 },
      events: {
        onReady: function () {
          playerReady = true; snapshot('ready');
          if (pending) { var p = pending; pending = null; loadYouTube(p.id, p.start, p.autoplay); }
        },
        onStateChange: function () { snapshot('state'); },
        onError: function (e) { post({ type: 'error', code: e.data }); }
      }
    });
  }
  function ytPlay() { try { if (player && playerReady) player.playVideo(); } catch (e) {} }
  function ytPause() { try { if (player && playerReady) player.pauseVideo(); } catch (e) {} }
  function ytSeek(t) { try { if (player && playerReady) player.seekTo(t, true); } catch (e) {} }
  function ytStop() { try { if (player && playerReady) player.stopVideo(); } catch (e) {} }
  setInterval(function () { if (player && playerReady) snapshot('tick'); }, 1000);
  var tag = document.createElement('script');
  tag.src = 'https://www.youtube.com/iframe_api';
  tag.onerror = function () { post({ type: 'error', code: -1 }); };
  document.head.appendChild(tag);
</script>
</body>
</html>
""".trimIndent()
}
