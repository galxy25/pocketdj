import Foundation
import Observation

/// Lazily resolves cover art for albums that ship with NO bundled cover (empty
/// `artCandidates`) but DO live in a streaming catalog we can reach. Lookups are on-demand
/// (only for an album that is on screen or playing), memoized, de-duplicated, and bounded.
///
/// What is remembered: a HIT (URL), a real "no artwork" MISS (for `missTTL`), and nothing else.
/// Not ready, or a network error, is never a miss: those retry on the next request.
/// A cover saved from a play (`remember(albumId:url:)`) is kept on the device and wins over
/// any lookup, so History and song details can show a cover offline.
/// A catalog track's artwork and the title of ITS album. The album title is what proves the art
/// belongs to our album: a track is often on a single, a compilation or a soundtrack instead.
struct ArtworkHit: Sendable, Equatable {
    let url: URL
    let albumTitle: String?
}

@MainActor
@Observable
final class AlbumArtworkStore {
    /// Resolve one catalog song to its artwork URL. nil = the song has no artwork. Throws on a
    /// transient failure (network, authorization), which is never remembered as a miss.
    typealias Resolver = @MainActor (IndexSong) async throws -> ArtworkHit?
    /// Look up an album by its title and artist in the catalog, accepting only a tight match
    /// (`TightCoverMatch`). Same throwing contract as `Resolver`.
    typealias AlbumSearch = @MainActor (_ title: String, _ artist: String) async throws -> URL?


    private let ready: @MainActor () -> Bool
    private let resolve: Resolver
    private let albumSearch: AlbumSearch
    private let defaults: UserDefaults?

    static let savedDefaultsKey = "pdj.albumArtwork.saved.v1"

    /// album.id → artwork URL (a HIT). Saved plays are loaded from `defaults` at init.
    private var cache: [String: URL] = [:]
    /// album.id → when a real "no artwork" answer came back. Retryable after `missTTL`.
    private var missedAt: [String: Date] = [:]
    /// Instance + internal (not a static let) so tests can shrink it to prove the retry.
    var missTTL: TimeInterval = 10 * 60
    private var inFlight: [String: Task<Lookup, Never>] = [:]

    /// Outcome of one resolve pass for an album.
    private enum Lookup: Sendable { case hit(URL), miss, transient }

    /// Resolves run at most `maxConcurrentResolves` at a time. A `priority` request (the Now
    /// Playing card) jumps the wait queue. All @MainActor, so the counters need no locking.
    private static let maxConcurrentResolves = 3
    /// At most this many catalog tracks are tried for one album before the album lookup.
    private static let maxCandidateTracks = 3
    private var activeResolves = 0
    private var resolveWaiters: [(priority: Bool, albumId: String,
                                  cont: CheckedContinuation<Void, Never>)] = []

    private func acquireResolveSlot(priority: Bool, albumId: String) async {
        if activeResolves < Self.maxConcurrentResolves {
            activeResolves += 1
            return
        }
        await withCheckedContinuation { cont in
            if priority { resolveWaiters.insert((true, albumId, cont), at: 0) }
            else { resolveWaiters.append((false, albumId, cont)) }
        }
        // Resumed by a release — the finishing task's slot transfers, counters untouched.
    }

    /// A `priority` request that DEDUPS onto an in-flight resolve moves that waiter to the front.
    private func promoteWaiter(albumId: String) {
        guard let i = resolveWaiters.firstIndex(where: { $0.albumId == albumId }), i > 0 else { return }
        resolveWaiters.insert(resolveWaiters.remove(at: i), at: 0)
    }

    private func releaseResolveSlot() {
        if !resolveWaiters.isEmpty {
            resolveWaiters.removeFirst().cont.resume()
        } else {
            activeResolves -= 1
        }
    }

    init(ready: @escaping @MainActor () -> Bool = { false },
         resolve: @escaping Resolver = { _ in nil },
         albumSearch: @escaping AlbumSearch = { _, _ in nil },
         defaults: UserDefaults? = nil) {
        self.ready = ready
        self.resolve = resolve
        self.albumSearch = albumSearch
        self.defaults = defaults
        if let saved = defaults?.dictionary(forKey: Self.savedDefaultsKey) as? [String: String] {
            for (albumId, urlString) in saved {
                if let url = URL(string: urlString) { cache[albumId] = url }
            }
        }
    }

    /// Keep the artwork URL a playing song reported for its album, on the device. A later play
    /// or lookup for the same album reuses it, so History and song details can show the cover.
    func remember(albumId: String, url: URL) {
        guard cache[albumId] != url else { return }
        cache[albumId] = url
        missedAt[albumId] = nil
        guard let defaults else { return }
        var saved = (defaults.dictionary(forKey: Self.savedDefaultsKey) as? [String: String]) ?? [:]
        saved[albumId] = url.absoluteString
        defaults.set(saved, forKey: Self.savedDefaultsKey)
    }

    /// The artwork URL for `albumId`. Order: a remembered URL; else a memoized miss (inside its
    /// TTL) answers nil; else resolve through up to three candidate songs (songs with a catalog id), each accepted only
    /// when its album is ours; then the tight title+artist album lookup. Transient errors never become a miss.
    func artworkURL(forAlbum albumId: String, candidates: [IndexSong],
                    tight: (title: String, artist: String)? = nil,
                    priority: Bool = false) async -> URL? {
        if let hit = cache[albumId] { return hit }
        if let at = missedAt[albumId] {
            guard Date().timeIntervalSince(at) >= missTTL else { return nil }
            missedAt[albumId] = nil               // TTL expired — eligible to retry
        }
        // Without our album title nothing can be checked, so no lookup runs (and nothing is a miss).
        guard ready(), tight != nil else { return nil }   // not ready ⇒ retry later (no miss)
        if let task = inFlight[albumId] {
            if priority { promoteWaiter(albumId: albumId) }
            return await Self.url(of: await task.value)
        }

        let resolve = self.resolve
        let albumSearch = self.albumSearch
        let task = Task { @MainActor [weak self] () -> Lookup in
            await self?.acquireResolveSlot(priority: priority, albumId: albumId)
            defer { self?.releaseResolveSlot() }
            var sawTransient = false
            // 1) A few catalog tracks, each accepted only if its ALBUM is ours (`isSameAlbum`).
            if let tight {
                for song in candidates.prefix(Self.maxCandidateTracks) {
                    do {
                        guard let hit = try await resolve(song) else { continue }
                        // An am: song's album record came from its own catalog id: exempt from the title check.
                        let amSong = song.id.hasPrefix("\(AppleMusicCatalog.idPrefix):")
                        if amSong || TightCoverMatch.isSameAlbum(ourAlbumTitle: tight.title, catalogAlbumTitle: hit.albumTitle) {
                            return .hit(hit.url)
                        }
                    } catch {
                        sawTransient = true
                    }
                }
            }
            // 2) The tight title + artist album lookup (its own album check).
            if let tight {
                do {
                    if let url = try await albumSearch(tight.title, tight.artist) { return .hit(url) }
                } catch {
                    sawTransient = true
                }
            }
            return sawTransient ? .transient : .miss
        }
        inFlight[albumId] = task
        let lookup = await task.value
        inFlight[albumId] = nil
        switch lookup {
        case .hit(let url): cache[albumId] = url
        case .miss: missedAt[albumId] = Date()
        case .transient: break                    // retry on the next request, no miss kept
        }
        return Self.url(of: lookup)
    }

    private static func url(of lookup: Lookup) -> URL? {
        if case .hit(let url) = lookup { return url }
        return nil
    }

    /// True when `song` carries a streaming catalog id (an indexer-resolved Apple Music
    /// id, or one of our `am:` namespaced ids) — i.e. it's a candidate for art resolution.
    static func hasCatalogID(_ song: IndexSong) -> Bool {
        if let amid = song.appleMusicId, !amid.isEmpty { return true }
        return song.id.hasPrefix("\(AppleMusicCatalog.idPrefix):")
    }

    /// The Now Playing card's list of art URLs: the album's bundled covers first, then the
    /// streaming cover. The streaming cover is always included, so a bundled cover that fails
    /// to load still falls back to it. `streaming` is only asked once.
    static func cardURLs(bundled: [URL], streaming: () async -> URL?) async -> [URL] {
        let fallback = await streaming()
        return bundled + (fallback.map { [$0] } ?? [])
    }

    /// An album's art URLs WITH the streaming fallback — the complete answer, not just the bundled half.
    /// `priority: true` is the Now Playing card's lane.
    func artURLs(for album: IndexAlbum, app: AppModel, priority: Bool = false) async -> [URL] {
        let candidates = album.trackList
            .compactMap { app.songsById[$0] }
            .filter { Self.hasCatalogID($0) }
        let tight = (title: album.name, artist: album.artist)
        return await Self.cardURLs(bundled: album.artCandidates) {
            await self.artworkURL(forAlbum: album.id, candidates: candidates,
                                  tight: tight, priority: priority)
        }
    }
}
