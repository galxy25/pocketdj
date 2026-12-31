import Foundation
import Observation

/// Loads and holds the picture for ONE album cover at a time. The network fetch is injected so
/// tests run offline. Rules:
///  • a picture belongs to the album it was loaded for; `image(for:)` returns nil for any other
///    album, so a failed load shows the placeholder, never the previous album's picture;
///  • a result for an album the user has already left (or a cancelled task) is dropped;
///  • a load that ends without a picture retries on a short backoff while on screen, and stops
///    after the last step; a cover that loaded is never refetched.
@MainActor
@Observable
final class CoverLoader {
    typealias Fetch = @Sendable (URL) async throws -> (Data, URLResponse)

    enum Outcome: Equatable {
        case loaded
        /// No picture; `reason` is a code (HTTP status, error domain+code, "decode", "none").
        case failed(reason: String)
        case cancelled
    }

    private struct Picture { let albumId: String; let image: PlatformImage }
    private var picture: Picture?
    /// The album the most recent run is for: a late result for anything else is dropped.
    private var current: String?

    private let fetch: Fetch
    private let backoff: [TimeInterval]
    private let sleep: @Sendable (TimeInterval) async -> Void

    init(fetch: @escaping Fetch = { try await URLSession.shared.data(from: $0) },
         backoff: [TimeInterval] = [5, 30, 120],
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { s in
             try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
         }) {
        self.fetch = fetch
        self.backoff = backoff
        self.sleep = sleep
    }

    /// The picture to draw for `albumId`, or nil (→ placeholder).
    func image(for albumId: String) -> PlatformImage? {
        picture?.albumId == albumId ? picture?.image : nil
    }

    /// Load `albumId`'s cover: bundled candidates first, then the streaming fallback (asked for
    /// only when bundled fail). Retries on the backoff; returns when loaded, cancelled, or out of steps.
    func run(albumId: String, bundled: [URL], streaming: () async -> URL?,
             deckSongId: String? = nil) async {
        guard picture?.albumId != albumId else { return }   // already loaded: never refetch
        current = albumId
        var step = 0
        while true {
            let outcome = await attempt(albumId: albumId, bundled: bundled, streaming: streaming,
                                        deckSongId: deckSongId)
            switch outcome {
            case .loaded, .cancelled:
                return
            case .failed:
                guard step < backoff.count else { return }
                await sleep(backoff[step])
                step += 1
                if Task.isCancelled || current != albumId { return }
            }
        }
    }

    private func attempt(albumId: String, bundled: [URL], streaming: () async -> URL?,
                         deckSongId: String?) async -> Outcome {
        let started = Date()
        var result = await firstImage(in: bundled)
        if result.image == nil, let url = await streaming() {
            result = await firstImage(in: [url])
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let outcome: Outcome
        if Task.isCancelled || current != albumId || result.reason == "cancelled" {
            outcome = .cancelled
        } else if let img = result.image {
            picture = Picture(albumId: albumId, image: img)
            outcome = .loaded
        } else {
            outcome = .failed(reason: result.reason)
        }
        if let deckSongId {
            // Ids and codes only: no URLs, tokens or places.
            let label: String
            switch outcome {
            case .loaded: label = "loaded"
            case .cancelled: label = "cancelled"
            case .failed(let reason): label = reason == "none" ? "none" : "failed"
            }
            var reason = "-"
            if case .failed(let r) = outcome { reason = r }
            DiagLog.shared.log("cover", "load song=\(deckSongId) album=\(albumId) \(label) reason=\(reason) ms=\(ms)")
        }
        return outcome
    }

    /// One line describing what the deck shows: the current song and the album whose picture is
    /// on screen. Written on a song change or a return to the foreground; repeated lines are skipped.
    func logDeckState(songId: String?, reason: String) {
        let shown = picture?.albumId ?? "none"
        let line = "deck song=\(songId ?? "none") picture=\(shown)"
        guard line != lastStateLine else { return }
        lastStateLine = line
        DiagLog.shared.log("cover", "\(reason) \(line)")
    }
    private var lastStateLine: String?

    /// First URL that decodes, or the reason the last attempt failed.
    private func firstImage(in urls: [URL]) async -> (image: PlatformImage?, reason: String) {
        var reason = "none"
        for url in urls {
            do {
                let (data, response) = try await fetch(url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    reason = "http\(http.statusCode)"; continue
                }
                if let img = PlatformImage(data: data) { return (img, "ok") }
                reason = "decode"
            } catch {
                if error is CancellationError { return (nil, "cancelled") }
                reason = "err\((error as NSError).code)"
            }
        }
        return (nil, reason)
    }
}
