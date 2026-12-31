import Foundation
import Observation
#if canImport(WebKit) && !os(tvOS)
import WebKit
#endif
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Plays `yt_` songs through YouTube's official IFrame player (docs/design/youtube-source.md). One app-wide web view,
/// shown by `YouTubePlayerOverlay` whenever a YouTube song is active, because YouTube's terms require the player to
/// be visible while it plays. Playback pauses when the app goes to the background (iOS) or is hidden (macOS), and
/// never resumes by itself. Not available on tvOS (no WebKit): `isReady` is false there and rows are skipped.
@MainActor
@Observable
final class YouTubePlaybackProvider: TrackPlaybackProvider {
    enum EndReason: Equatable { case finished, failed(code: Int) }

    let backend: PlaybackBackend = .youtube

    /// Settings ▸ Music services ▸ YouTube. Off = YouTube rows are skipped like any unplayable row.
    var enabled: () -> Bool = { true }
    /// Catalog rows (not `yt_`) play here only when nothing else could: the coordinator lists this provider LAST.
    @ObservationIgnored var matcher: YouTubeMatcher?

    private(set) var report: YouTubePlayerReport?
    private(set) var videoId: String?
    private(set) var songId: String?
    /// Title and artist of the song that is playing (what Now Playing shows for a single).
    private(set) var songTitle: String?
    private(set) var songArtist: String?
    /// Shown on the overlay: why playback stopped ("Paused: YouTube plays while PocketDJ is open").
    private(set) var notice: String?

    #if DEBUG
    /// Test seam — the SetlistPlayer takeover tests stamp a YouTube single's identity directly (the
    /// provider's real song comes from a WKWebView, which unit tests cannot drive).
    func setSongForTests(id: String?, title: String?, artist: String?) {
        songId = id; songTitle = title; songArtist = artist
    }
    #endif
    /// The overlay is up (a YouTube song is loaded) — the view reads this.
    var isActive: Bool { videoId != nil }

    #if DEBUG
    /// Test seam: a YouTube song is loaded (the overlay is up) without a page, for the lane tests.
    func setSongForTests(id: String) { videoId = id; songId = id }
    /// Test seam: replaces the matcher so a test can hold the match open (a skip during matching).
    @ObservationIgnored var matchForTests: ((IndexSong) async -> String?)?
    #endif

    @ObservationIgnored var onTrackEnded: ((EndReason) -> Void)?

    var isReady: Bool {
        #if canImport(WebKit) && !os(tvOS)
        return enabled()
        #else
        return false
        #endif
    }

    var isPlaying: Bool { report?.isPlaying ?? false }
    var position: Double { report?.position ?? 0 }
    var duration: Double { report?.duration ?? 0 }

    #if canImport(WebKit) && !os(tvOS)
    @ObservationIgnored private var controller: YouTubeWebController?
    /// The shared web view (created on first play). The overlay hosts it.
    var webView: WKWebView? { controller?.webView }
    #endif
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var endFired = false

    init() {
        #if os(iOS) || os(visionOS)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pauseForBackground() }
        })
        #elseif os(macOS)
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pauseForBackground() }
        })
        #endif
    }

    func tryPlay(_ song: IndexSong, atMs: Int?) async -> Bool {
        guard isReady else { return false }
        var vid = YouTubeSongsStore.videoId(fromSongId: song.id)
        #if DEBUG
        if vid == nil, let matchForTests { vid = await matchForTests(song) }
        #endif
        if vid == nil, let matcher { vid = await matcher.videoId(for: song) }
        // A skip while the match was running cancels this play: load nothing and change no state.
        guard !Task.isCancelled else { return false }
        guard let vid else { return false }
        #if canImport(WebKit) && !os(tvOS)
        let c = controller ?? YouTubeWebController { [weak self] r in self?.receive(r) }
        controller = c
        videoId = vid
        songId = song.id
        songTitle = song.name
        songArtist = song.artist
        notice = nil
        report = nil
        endFired = false
        c.load(videoId: vid, start: Double(atMs ?? 0) / 1000, autoplay: true)
        return true
        #else
        return false
        #endif
    }

    /// The current song in YouTube Music (phase 6b): the YouTube Music app takes this link over on iPhone and Android
    /// and, for a subscriber, keeps playing in the background and in the car, which our player may not.
    var youTubeMusicURL: URL? { videoId.flatMap(Self.youTubeMusicURL(videoId:)) }

    nonisolated static func youTubeMusicURL(videoId: String) -> URL? {
        guard YouTubeSongsStore.isVideoId(videoId) else { return nil }
        return URL(string: "https://music.youtube.com/watch?v=\(videoId)")
    }

    /// Hand off: pause here (never two players at once), then the caller opens [youTubeMusicURL].
    func handOffToYouTubeMusic() {
        #if canImport(WebKit) && !os(tvOS)
        controller?.run("ytPause()")
        #endif
        notice = "Playing in YouTube Music"
    }

    func togglePlayPause() {
        #if canImport(WebKit) && !os(tvOS)
        guard let controller else { return }
        notice = nil
        if isPlaying { controller.run("ytPause()") } else { controller.run("ytPlay()") }
        #endif
    }

    func seek(to seconds: Double) {
        #if canImport(WebKit) && !os(tvOS)
        controller?.run("ytSeek(\(max(0, seconds)))")
        #endif
    }

    func stop() {
        #if canImport(WebKit) && !os(tvOS)
        controller?.run("ytStop()")
        #endif
        videoId = nil
        songId = nil
        songTitle = nil
        songArtist = nil
        report = nil
        notice = nil
    }

    func pauseForBackground() {
        guard isActive, isPlaying else { return }
        #if canImport(WebKit) && !os(tvOS)
        controller?.run("ytPause()")
        controller?.webView.pauseAllMediaPlayback(completionHandler: nil)
        #endif
        notice = "Paused: YouTube plays while PocketDJ is open. ↗ keeps it going in YouTube Music"
    }

    /// Pure reaction to a page report; split out for tests.
    func receive(_ r: YouTubePlayerReport) {
        report = r
        guard isActive, !endFired else { return }
        if r.ended {
            endFired = true
            onTrackEnded?(.finished)
        } else if r.kind == .error, let code = r.errorCode {
            endFired = true
            notice = r.embeddingDisabled ? "This video can't play here" : "YouTube couldn't play this video"
            onTrackEnded?(.failed(code: code))
        }
    }
}

#if canImport(WebKit) && !os(tvOS)
/// Owns the web view that shows the player page and sends it commands (AIC `PlayerController`).
@MainActor
final class YouTubeWebController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let webView: WKWebView
    private var queued: [String] = []
    private var pageLoaded = false
    private let onReport: (YouTubePlayerReport) -> Void

    init(onReport: @escaping (YouTubePlayerReport) -> Void) {
        self.onReport = onReport
        let cfg = WKWebViewConfiguration()
        #if os(iOS) || os(visionOS)
        cfg.allowsInlineMediaPlayback = true
        #endif
        cfg.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: cfg)
        super.init()
        cfg.userContentController.add(WeakHandler(self), name: YouTubePlayerPage.handler)
        webView.navigationDelegate = self
        #if os(iOS) || os(visionOS)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        #endif
        webView.loadHTMLString(YouTubePlayerPage.html, baseURL: URL(string: YouTubePlayerPage.origin))
    }

    func load(videoId: String, start: Double, autoplay: Bool) {
        run("loadYouTube('\(videoId)', \(start), \(autoplay))")   // videoId is validated [A-Za-z0-9_-]{11}
    }

    func run(_ js: String) {
        guard pageLoaded else { queued.append(js); return }
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        let q = queued
        queued = []
        for js in q { webView.evaluateJavaScript(js, completionHandler: nil) }
    }

    /// Links inside the player (the YouTube logo, "Watch on YouTube") open outside it, never inside.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated || action.targetFrame == nil {
            if let url = action.request.url {
                #if os(macOS)
                NSWorkspace.shared.open(url)
                #else
                UIApplication.shared.open(url)
                #endif
            }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let r = YouTubePlayerReport(message.body) else { return }
        onReport(r)
    }

    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: YouTubeWebController?
        init(_ t: YouTubeWebController) { target = t }
        func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(c, didReceive: message)
        }
    }
}
#endif
