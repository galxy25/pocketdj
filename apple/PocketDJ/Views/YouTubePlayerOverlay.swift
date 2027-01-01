import SwiftUI
#if canImport(WebKit) && !os(tvOS)
import WebKit
#endif

/// The floating YouTube player (docs/design/youtube-source.md). YouTube's terms require the player to be visible
/// while it plays, at least 200 × 200, with nothing drawn over it. So whenever a YouTube song is loaded, this box
/// floats above every screen: small in a corner, or expanded to full width. Our controls sit beside or below the
/// video, never on it.
struct YouTubePlayerOverlay: View {
    let provider: YouTubePlaybackProvider
    @State private var expanded = false
    @Environment(\.openURL) private var openURL

    private static let minSide: CGFloat = 200

    var body: some View {
        #if canImport(WebKit) && !os(tvOS)
        if provider.isActive, let webView = provider.webView {
            GeometryReader { geo in
                // Collapsed: the smallest player YouTube allows (200 × 200, the video letterboxed inside).
                let width = expanded ? min(geo.size.width - 24, 720) : Self.minSide
                let height = expanded ? max(Self.minSide, width * 9 / 16) : Self.minSide
                VStack(alignment: .trailing, spacing: 6) {
                    YouTubeWebViewHost(webView: webView)
                        .frame(width: max(Self.minSide, width), height: height)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityIdentifier("youtube-player")
                    controls
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: expanded ? .center : .bottomTrailing)
            }
            .transition(.opacity)
        }
        #endif
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if let notice = provider.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Button { provider.togglePlayPause() } label: {
                Image(systemName: provider.isPlaying ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(provider.isPlaying ? "Pause" : "Play")
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel(expanded ? "Shrink video" : "Expand video")
            if let url = provider.youTubeMusicURL {
                // Background and car listening (YouTube's terms keep OUR player in the foreground): YouTube Music can.
                Button {
                    provider.handOffToYouTubeMusic()
                    openURL(url)
                } label: { Image(systemName: "arrow.up.forward.app") }
                .accessibilityLabel("Keep listening in YouTube Music")
                .accessibilityIdentifier("youtube-open-music")
                .help("Keep listening in YouTube Music")
            }
        }
        .buttonStyle(.bordered)
        .padding(6)
        .background(.regularMaterial, in: Capsule())
    }
}

#if canImport(WebKit) && !os(tvOS)
#if os(macOS)
private struct YouTubeWebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ v: WKWebView, context: Context) {}
}
#else
private struct YouTubeWebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
#endif
#endif
