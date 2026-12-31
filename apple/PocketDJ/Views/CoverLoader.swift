import Foundation
import Observation

/// Loads one album cover from an ordered list of candidate URLs. The network fetch is
/// injected so tests can drive it without touching the network. Extracted verbatim from
/// `CoverImage`'s loading path; behaviour is unchanged by this step.
@MainActor
@Observable
final class CoverLoader {
    typealias Fetch = @Sendable (URL) async throws -> (Data, URLResponse)

    private let fetch: Fetch

    /// The picture the cover shows. Set only on a successful decode.
    private(set) var image: PlatformImage?

    /// Seconds to wait before each retry after a load that ended without a picture.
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

    /// The picture to draw for `albumId`. Pre-fix seam: ignores the album id (the bug).
    func image(for albumId: String) -> PlatformImage? { image }

    /// One load for `albumId`: bundled candidates first, then the streaming fallback.
    /// Pre-fix seam: a single attempt, no retry, no album keying.
    func run(albumId: String, bundled: [URL], streaming: () async -> URL?) async {
        if await loadFirst(bundled) { return }
        if let url = await streaming() { await loadFirst([url]) }
    }

    /// Try each URL in order; on the first that decodes to an image, set it and return true.
    @discardableResult
    func loadFirst(_ urls: [URL]) async -> Bool {
        for url in urls {
            do {
                let (data, response) = try await fetch(url)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { continue }
                if let img = PlatformImage(data: data) {
                    image = img
                    return true
                }
            } catch {
                continue
            }
        }
        return false
    }
}
