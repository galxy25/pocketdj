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

    init(fetch: @escaping Fetch = { try await URLSession.shared.data(from: $0) }) {
        self.fetch = fetch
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
