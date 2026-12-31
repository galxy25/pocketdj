import Foundation
import Observation

/// "Black artists only" (docs/design/black-artists-only.md). ON means ONLY songs whose artist credit
/// is confirmed black play, queue or rip. OFF has no effect. There is NO inverse anywhere: the app
/// receives only the positive list, never a "not black" label, so nothing can be excluded by it.
///
/// Matching is an EXACT string match on `IndexSong.artist` against `black-artist-credits.json`.
/// Credits list is loaded offline-first (same cache discipline as the catalog indexes). Unless the list
/// has loaded, the switch can't confirm anyone, so nothing plays. It never fails open.
enum BlackOnly {
    /// Pure rule. Skipped when the credits aren't loaded, the song is unknown (nil: studio, profile,
    /// YouTube, imported...), or its artist string isn't in the credit list.
    static func isSkipped(song: IndexSong?, credits: BlackArtistCredits.Snapshot) -> Bool {
        guard credits.loaded, let song else { return true }
        return !credits.names.contains(song.artist)
    }

    /// The ids that survive the switch, in order. Unknown ids are dropped (see `isSkipped`).
    /// A `<base>_clean` variant id is judged by its BASE song: the variant is not a catalog entry of its own.
    static func filter(ids: [String], songsById: [String: IndexSong],
                       credits: BlackArtistCredits.Snapshot) -> [String] {
        ids.filter { !isSkipped(song: songsById[SongVariant.baseId($0)], credits: credits) }
    }

    /// The research count for a collection while the switch is on: how many of its catalog songs have
    /// an artist the list doesn't confirm, and the DISTINCT artist names behind them (sorted, for the
    /// `/descent-research` POST). Unknown ids aren't counted. The list is positive-only, so an artist
    /// already researched as not black can't be told apart here. The server skips the already-decided.
    static func unresearched(ids: [String], songsById: [String: IndexSong],
                             credits: BlackArtistCredits.Snapshot) -> (songs: Int, artists: [String]) {
        var songs = 0
        var artists = Set<String>()
        for id in ids {
            guard let s = songsById[SongVariant.baseId(id)], !credits.names.contains(s.artist) else { continue }
            songs += 1
            artists.insert(s.artist)
        }
        return (songs, artists.sorted())
    }
}

/// The loaded credit list. A @MainActor observable store; the pure rule reads the value
/// `snapshot`, which is safe to capture into detached tasks.
@MainActor
@Observable
final class BlackArtistCredits {
    /// A value copy of the list, safe to capture off the main actor.
    struct Snapshot: Equatable, Sendable {
        var names: Set<String>
        var loaded: Bool
        static let notLoaded = Snapshot(names: [], loaded: false)
    }

    /// Minimum gap between foreground refreshes. The nightly is the backstop, but a decision the master
    /// makes now should reach the app within minutes once it is next foregrounded.
    static let refreshInterval: TimeInterval = 10 * 60

    private(set) var names: Set<String> = []
    private(set) var loaded = false
    /// The `generatedAt` of the installed list (nil when the list carries none). An older list never replaces it.
    private(set) var generatedAt: String?
    /// Fired when the list first installs, or when its NAMES change. A 304 or an identical list does not
    /// fire it, so a foreground refresh never re-decides a running queue for nothing.
    @ObservationIgnored var onLoaded: (() -> Void)?
    /// When the last load began (launch, foreground, or play-time reload). Nil until the first one.
    @ObservationIgnored private(set) var lastAttemptAt: Date?
    var snapshot: Snapshot { Snapshot(names: names, loaded: loaded) }

    private let url: URL
    private let session: URLSession
    @ObservationIgnored private let now: () -> Date

    init(url: URL = Config.blackArtistCreditsURL, session: URLSession = .shared,
         now: @escaping () -> Date = { Date() }) {
        self.url = url
        self.session = session
        self.now = now
    }

    /// On-disk document shape: `{"schema": 1, "credits": ["Earth, Wind & Fire", ...]}`.
    private struct Document: Decodable { let schema: Int?; let generatedAt: String?; let credits: [String] }

    /// Decode a credits document and install it. Returns false (and keeps the current state) on a malformed
    /// body (such as the SPA-HTML-200 a missing object can return), an EMPTY list (it would unblock every
    /// song), or a list whose `generatedAt` is older than the installed one (a stale copy must not roll a
    /// decision back). `onLoaded` fires only when the list is new to this session or its names differ.
    /// A `generatedAt` more than `futureSkew` ahead of this device's clock is ignored, on the new list and on the
    /// installed one, so a fast clock can't lock out a correct list. Such a list still installs.
    @discardableResult
    func apply(data: Data) -> Bool {
        guard let doc = try? JSONDecoder().decode(Document.self, from: data), !doc.credits.isEmpty else { return false }
        let current = now()
        let incoming = Self.trustedInstant(doc.generatedAt, now: current)
        if let incoming, let installed = Self.trustedInstant(generatedAt, now: current), incoming < installed {
            return false
        }
        let next = Set(doc.credits)
        let changed = !loaded || next != names
        names = next
        if incoming != nil { generatedAt = doc.generatedAt }
        loaded = true
        if changed { onLoaded?() }
        return true
    }

    /// Seconds a document's `generatedAt` may run ahead of this device's clock before it is ignored.
    static let futureSkew: TimeInterval = 10 * 60

    /// The document's ISO-8601 `generatedAt` as a Date (nil when absent or malformed).
    static func instant(_ text: String?) -> Date? {
        guard let text else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }

    /// The `generatedAt` as a usable Date: nil when absent, malformed, or more than `futureSkew` ahead of `now`.
    static func trustedInstant(_ text: String?, now: Date) -> Date? {
        guard let date = instant(text), date <= now.addingTimeInterval(futureSkew) else { return nil }
        return date
    }

    /// Bounded wait for the list (cache first, then network). True iff loaded before `timeout` seconds.
    /// Async and non-blocking. The fetch isn't cancelled at the deadline, so a late answer still lands
    /// (and fires `onLoaded`).
    func awaitLoaded(timeout: TimeInterval) async -> Bool {
        if loaded { return true }
        _ = Task { await self.load() }
        let deadline = Date().addingTimeInterval(timeout)
        while !loaded, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return loaded
    }

    /// A play that's refused because the list isn't loaded asks for a (re)load. It's a no-op while
    /// loaded or already in flight. Never blocks the caller.
    func requestReloadIfNotLoaded() {
        guard !loaded else { return }
        Task { await load() }
    }

    /// Offline-first: install the cached list at once, then conditionally refresh. A failed refresh
    /// keeps whatever loaded. With no cache and no network, `loaded` stays false.
    func load() async {
        lastAttemptAt = now()
        if let cached = Self.cachedData(for: url) { apply(data: cached) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        if let v = CatalogService.loadValidator(for: url) {
            if let lm = v.lastModified { request.setValue(lm, forHTTPHeaderField: "If-Modified-Since") }
            if let et = v.etag { request.setValue(et, forHTTPHeaderField: "If-None-Match") }
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 304 { return }   // cache is current; already installed above
            guard (200..<300).contains(http.statusCode), apply(data: data) else { return }
            CatalogService.writeCache(data, for: url,
                                      validator: CatalogService.Validator(
                                        lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                                        etag: http.value(forHTTPHeaderField: "ETag")))
        } catch {
            // Offline or server down: the cached list (if any) stays in force.
        }
    }

    /// Foreground refresh (scene became `.active`). A conditional GET via `load()`, unless the last attempt
    /// began under `refreshInterval` ago. Launch does NOT use this: it always calls `load()`.
    func refreshIfStale() async {
        if let last = lastAttemptAt, now().timeIntervalSince(last) < Self.refreshInterval { return }
        await load()
    }

    /// The raw cached bytes for `url`, in the catalog cache directory (CatalogService's layout).
    static func cachedData(for url: URL, in dir: URL? = nil) -> Data? {
        guard let file = CatalogService.cacheFileURL(for: url, in: dir) else { return nil }
        return try? Data(contentsOf: file)
    }
}
