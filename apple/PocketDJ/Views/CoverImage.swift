import SwiftUI

/// Shows one album's cover. The picture is loaded by `CoverLoader` from the album's bundled
/// candidate URLs, falling back to the streaming cover. A picture is drawn only for the album it
/// was loaded for, a failed load retries on a short backoff while on screen, and a cover that
/// loaded is never refetched.
struct CoverImage: View {
    let album: IndexAlbum
    var corner: CGFloat = Theme.radius

    // Optional env (read with the `?` form so CoverImage degrades gracefully — e.g. in a
    // preview — when the app graph isn't injected): the catalog (to find an album track's
    // catalog id) + the lazy streaming-art resolver.
    @Environment(AppModel.self) private var app: AppModel?
    @Environment(AlbumArtworkStore.self) private var artStore: AlbumArtworkStore?
    @Environment(\.scenePhase) private var scenePhase

    @State private var loader = CoverLoader()
    /// Bumped on return to the foreground: a cover still missing restarts its load right away.
    @State private var wake = 0

    var body: some View {
        ZStack {
            if let image = loader.image(for: album.id) {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
        .task(id: "\(album.id)#\(wake)") {
            await loader.run(albumId: album.id, bundled: album.artCandidates,
                             streaming: { await streamingArtworkURL() })
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            wake += 1
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Theme.bgOverlay, Theme.bgRaised],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "opticaldisc")
                .font(.system(size: 26))
                .foregroundStyle(Theme.fgDim)
        }
    }

    /// The streaming fallback (lazy, on-display): resolve the album's art through the store, which
    /// memoizes hits and real misses. Up to a few of the album's tracks that carry a catalog id are
    /// tried first, each accepted only when its album is ours; then the store looks the album up by
    /// title and artist (tight match only).
    private func streamingArtworkURL() async -> URL? {
        guard let artStore, let app else { return nil }
        let candidates = album.trackList
            .compactMap { app.songsById[$0] }
            .filter { AlbumArtworkStore.hasCatalogID($0) }
        return await artStore.artworkURL(forAlbum: album.id, candidates: candidates,
                                         tight: (title: album.name, artist: album.artist))
    }
}
