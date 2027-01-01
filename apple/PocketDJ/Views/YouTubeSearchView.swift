import SwiftUI
#if canImport(WebKit) && !os(tvOS)
import WebKit
#endif

/// Search YouTube and add videos as songs (docs/design/youtube-source.md). Results come from our server; a pasted
/// YouTube link resolves through oEmbed; when the server can't search (quota, offline, not configured) the screen
/// offers YouTube's own search page with an "Add this video" button. Added videos become `yt_` catalog songs, so
/// the usual Add to… / Play Next menus work on them.
struct YouTubeSearchView: View {
    @Environment(YouTubeSongsStore.self) private var store
    @Environment(SetlistPlayer.self) private var sequencer
    @Environment(PlaybackCoordinator.self) private var coordinator
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [YouTubeSearch.Video] = []
    @State private var searching = false
    @State private var fallback = false
    @State private var showWeb = false
    @State private var lastQuery = ""

    var body: some View {
        NavigationStack {
            List {
                if fallback {
                    Section {
                        Button { showWeb = true } label: {
                            Label("Search on YouTube", systemImage: "safari")
                        }
                        .accessibilityIdentifier("youtube-web-search")
                    } footer: {
                        Text("PocketDJ's YouTube search is busy right now. Search on YouTube, open a video, then tap Add this video.")
                    }
                }
                ForEach(results) { v in row(v) }
            }
            .overlay { if searching { ProgressView() } else if results.isEmpty && !fallback { emptyState } }
            .searchable(text: $query, prompt: "Search YouTube or paste a link")
            .onSubmit(of: .search) { Task { await run() } }
            .navigationTitle("YouTube")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            #if canImport(WebKit) && !os(tvOS)
            .sheet(isPresented: $showWeb) {
                YouTubeWebSearchView(query: lastQuery) { video in add(video) }
            }
            #endif
        }
    }

    private var emptyState: some View {
        ContentUnavailableView("Search YouTube", systemImage: "play.rectangle",
                               description: Text("Find songs and videos, or paste a YouTube link. YouTube plays while PocketDJ is open."))
    }

    @ViewBuilder private func row(_ v: YouTubeSearch.Video) -> some View {
        let added = app.songsById[YouTubeSongsStore.songId(v.videoId)]
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: v.thumb)) { $0.resizable().scaledToFill() } placeholder: { Color.secondary.opacity(0.2) }
                .frame(width: 64, height: 36).clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(v.title).lineLimit(2)
                Text([v.artist, v.durationS.map(Self.mmss)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if added == nil {
                Button { add(v) } label: { Image(systemName: "plus.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Add \(v.title)")
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                    .accessibilityLabel("Added")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { play(v) }
        .accessibilityIdentifier("youtube-result-\(v.videoId)")
        .contextMenu {
            Button { play(v) } label: { Label("Play", systemImage: "play") }
            if let song = added {
                QueueMenuItems(songs: [song])
                Divider()
                AddToPlaylistMenu(item: .song(song.id))
            } else {
                Button { add(v) } label: { Label("Add to Library", systemImage: "plus") }
            }
        }
    }

    private func run() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        lastQuery = q
        searching = true
        defer { searching = false }
        if let id = YouTubeSearch.videoId(fromLink: q) {
            results = await YouTubeSearch.lookup(id).map { [$0] } ?? []
            fallback = false
            return
        }
        switch await YouTubeSearch.search(q, songsFirst: settings.youtubeMusicSubscriber) {
        case .results(let r): results = r; fallback = false
        case .webFallback: results = []; fallback = true
        }
    }

    @discardableResult
    private func add(_ v: YouTubeSearch.Video) -> String {
        store.add([v.entry(nowMs: Date().timeIntervalSince1970 * 1000)]).first ?? YouTubeSongsStore.songId(v.videoId)
    }

    /// Into the running set as Play Now; otherwise a single-song play through the coordinator.
    private func play(_ v: YouTubeSearch.Video) {
        let id = add(v)
        if sequencer.isRunning {
            sequencer.playNow(.init(id: id, title: v.title, artist: v.artist, lengthMs: v.durationS.map { $0 * 1000 }))
        } else {
            // No set running: the song is a single (a one-song set, per the design), through the same caller path.
            sequencer.startFromCaller(.init(id: id, title: v.title, artist: v.artist, lengthMs: v.durationS.map { $0 * 1000 }))
        }
    }

    private static func mmss(_ s: Int) -> String { String(format: "%d:%02d", s / 60, s % 60) }
}

#if canImport(WebKit) && !os(tvOS)
/// YouTube's own search page (the no-quota fallback) with a native "Add this video" button outside the page that
/// enables when the page is on a video.
struct YouTubeWebSearchView: View {
    let query: String
    let onAdd: (YouTubeSearch.Video) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var browser = YouTubeBrowser()
    @State private var adding = false

    var body: some View {
        NavigationStack {
            YouTubeBrowserHost(webView: browser.webView)
                .ignoresSafeArea(edges: .bottom)
                .onAppear { browser.load(YouTubeSearch.webSearchURL(query)) }
                .onDisappear { browser.webView.pauseAllMediaPlayback(completionHandler: nil) }
                .navigationTitle("YouTube")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Add this video") {
                            guard let id = browser.videoId else { return }
                            adding = true
                            Task {
                                if let v = await YouTubeSearch.lookup(id) { onAdd(v) }
                                adding = false
                            }
                        }
                        .disabled(browser.videoId == nil || adding)
                        .accessibilityIdentifier("youtube-add-this-video")
                    }
                }
        }
    }
}

@MainActor
@Observable
final class YouTubeBrowser {
    private(set) var videoId: String?
    let webView: WKWebView
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init() {
        let cfg = WKWebViewConfiguration()
        #if os(iOS) || os(visionOS)
        cfg.allowsInlineMediaPlayback = true
        #endif
        webView = WKWebView(frame: .zero, configuration: cfg)
        observation = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            let id = wv.url.flatMap { YouTubeSearch.videoId(fromLink: $0.absoluteString) }
            Task { @MainActor in self?.videoId = id }
        }
    }

    func load(_ url: URL) { webView.load(URLRequest(url: url)) }
}

#if os(macOS)
private struct YouTubeBrowserHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ v: WKWebView, context: Context) {}
}
#else
private struct YouTubeBrowserHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ v: WKWebView, context: Context) {}
}
#endif
#endif
