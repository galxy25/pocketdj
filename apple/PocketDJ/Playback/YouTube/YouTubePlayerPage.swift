import Foundation

/// The local page that holds YouTube's OFFICIAL IFrame player and nothing else (docs/design/youtube-source.md,
/// ported from AfricanIntellect.Club's PlayerPage). Nothing is drawn over the player and no script is injected into
/// it. Loaded with `baseURL = https://pocket-dj.com`, which gives YouTube the origin it requires from embedded
/// players (a missing one is what produces "error 153").
enum YouTubePlayerPage {
    static let origin = "https://pocket-dj.com"
    static let handler = "pdjyt"

    static let html = #"""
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
      function post(m) { try { window.webkit.messageHandlers.pdjyt.postMessage(m); } catch (e) {} }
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
          playerVars: { playsinline: 1, enablejsapi: 1, origin: 'https://pocket-dj.com',
                        start: Math.floor(start || 0), autoplay: autoplay ? 1 : 0, rel: 0 },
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
    """#
}

/// What the player page reports back (only our local page can reach the handler). Pure.
struct YouTubePlayerReport: Equatable {
    enum Kind: String { case api, ready, state, tick, error }
    var kind: Kind
    var state: Int?              // YT.PlayerState: -1 unstarted, 0 ended, 1 playing, 2 paused, 3 buffering, 5 cued
    var position: Double = 0
    var duration: Double = 0
    var errorCode: Int?

    init?(_ body: Any) {
        guard let d = body as? [String: Any], let t = d["type"] as? String, let k = Kind(rawValue: t) else { return nil }
        kind = k
        state = (d["state"] as? NSNumber)?.intValue
        position = (d["pos"] as? NSNumber)?.doubleValue ?? 0
        duration = (d["dur"] as? NSNumber)?.doubleValue ?? 0
        errorCode = (d["code"] as? NSNumber)?.intValue
    }

    var isPlaying: Bool { state == 1 || state == 3 }
    var ended: Bool { kind == .state && state == 0 }
    /// 101 / 150: the owner does not allow this video to play in embedded players.
    var embeddingDisabled: Bool { errorCode == 101 || errorCode == 150 }
}
