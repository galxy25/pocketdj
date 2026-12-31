import Foundation
import Observation
import os        // library-add diagnostics ride the shared mixdiag pipe

// MARK: - Configuration

/// Apple Music needs **no client secret / API key on device** — MusicKit mints a
/// developer token automatically once the
/// app's bundle id has the *MusicKit App Service* enabled in the Apple Developer
/// portal and the target carries the `com.apple.developer.musickit` entitlement.
///
/// There is therefore nothing credential-shaped to read at runtime. What we DO
/// gate on is a build-time opt-in flag so the provider stays dormant (`.unavailable`)
/// in the default build — until the portal toggle + entitlement actually exist.
/// Set this in project.yml:
///
///   INFOPLIST_KEY_PocketDJAppleMusicEnabled: YES   (commented until provisioned)
///
/// Absent / not "YES" ⇒ the row shows "Connect Apple Music" disabled and
/// `MusicAuthorization.request()` is NEVER called (so a missing
/// `NSAppleMusicUsageDescription` can't crash the default build).
enum AppleMusicCredentials {
    static var isEnabled: Bool {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "PocketDJAppleMusicEnabled") else {
            return false
        }
        if let b = v as? Bool { return b }
        if let s = v as? String { return ["YES", "true", "1"].contains(s.trimmingCharacters(in: .whitespaces)) }
        return false
    }
}

// ============================================================================
// MARK: - Real implementation (MusicKit)
// ============================================================================
//
// MusicKit ships with the SDK, so `canImport(MusicKit)` is essentially always
// true on Apple platforms — there is no third-party pod to be absent. The guard is
// kept anyway for symmetry and so the file is portable to
// any tooling where the framework is genuinely unavailable. The *dormancy* that
// keeps the default build inert comes from `AppleMusicCredentials.isEnabled`, not
// from the import.
#if canImport(MusicKit)
import MusicKit

/// Apple Music as an account-linked streaming source + searchable catalog +
/// `SongRecognizer`, conforming to the shared streaming seams.
///
/// Three capabilities, all behind the one `MusicAuthorization` consent:
///   • ACCOUNT-LINK / PLAYBACK (`StreamingProvider`) — `MusicAuthorization.request()`
///     drives the system consent sheet (no web view, no redirect → `handleCallback`
///     is always a no-op for Apple Music). Playback is `ApplicationMusicPlayer.shared`.
///   • SEARCH (`StreamingSearch`) — `MusicCatalogSearchRequest` for songs.
///   • RECOGNIZE (`SongRecognizer`) — resolve one of our `IndexSong`s back to a
///     playable Apple Music track (by namespaced store id, else title/artist),
///     which is what the Shazam "no local rip" bridge calls.
///
/// `@available(iOS 16, macOS 14, *)` covers `MusicCatalogSearchRequest` /
/// `ApplicationMusicPlayer` (the latter is macOS 14+); the app's deployment targets
/// (18 / 15) clear it, so no runtime `#available` branch is needed at call sites.
@available(iOS 16.0, macOS 14.0, *)
@MainActor
@Observable
final class AppleMusicProvider: StreamingProvider, StreamingSearch, SongRecognizer {
    let kind: StreamingProviderKind = .appleMusic
    private(set) var state: StreamingConnectionState

    /// TRI-STATE explicit-versions preference seam, wired in PocketDJApp to
    /// `SettingsStore.preferExplicitVersionsRaw`: nil = the user never chose (existing
    /// catalog songs stream their PRIMARY cut untouched — edition substitution stays off),
    /// false = prefer clean, true = prefer explicit. Default nil keeps tests inert.
    var preferExplicitVersions: () -> Bool? = { nil }

    /// The web-API transport for the LIBRARY-ADD fallback (`AppleMusicLibraryAddFallback`:
    /// native `MusicLibrary.add` threw → `POST /v1/me/library`). Injectable for tests,
    /// following `WebAPIPlaylistWriteBackTransport(sender:)`; nil (production) means the
    /// real `MusicDataRequestSender` is created on first use.
    @ObservationIgnored var libraryAddSender: (any AppleMusicWebSender)?

    /// Available only when the build opted in. (MusicKit itself is always linked.)
    var isAvailable: Bool { AppleMusicCredentials.isEnabled }

    init() {
        guard AppleMusicCredentials.isEnabled else {
            state = .unavailable(reason: "Apple Music is not enabled in this build.")
            return
        }
        // Reflect any consent already granted in a previous launch without
        // prompting (prompting only happens on an explicit `login()` tap).
        switch MusicAuthorization.currentStatus {
        case .authorized: state = .connected(account: nil)
        case .denied, .restricted:
            state = .failed(message: "Apple Music access was denied. Enable it in Settings.")
        case .notDetermined: state = .loggedOut
        @unknown default: state = .loggedOut
        }
    }

    // MARK: StreamingProvider — account link

    func login() {
        guard isAvailable else {
            state = .unavailable(reason: "Apple Music is not enabled in this build."); return
        }
        state = .authorizing
        Task { @MainActor in
            // System consent sheet. No web view, no redirect.
            let status = await MusicAuthorization.request()
            switch status {
            case .authorized:
                // A linked Apple ID still needs an active subscription that can
                // play catalog content for on-demand playback; surface that.
                let label = await Self.subscriptionLabel()
                state = .connected(account: label)
            case .denied:
                state = .failed(message: "Apple Music access was denied. Enable it in Settings.")
            case .restricted:
                state = .failed(message: "Apple Music is restricted on this device.")
            case .notDetermined:
                state = .loggedOut
            @unknown default:
                state = .loggedOut
            }
        }
    }

    func logout() {
        // MusicKit authorization is a system-level grant we cannot revoke
        // programmatically; "log out" here just stops playback and drops our
        // in-app linked state. The user revokes access in Settings → Privacy.
        player.stop()
        state = .loggedOut
    }

    // Apple Music auth is a native sheet, not an OAuth redirect → never our URL.
    @discardableResult
    func handleCallback(url: URL) -> Bool { false }

    // No App-Remote concept; playback is in-process via ApplicationMusicPlayer.
    func reconnectIfNeeded() {}
    func disconnect() {}

    // MARK: StreamingProvider — playback

    private var player: ApplicationMusicPlayer { .shared }

    /// `uri` is a namespaced song id (`am:<storeID>`) or a bare store id; nil
    /// resumes. We enqueue the catalog song then play.
    func play(uri: String?) {
        guard isAvailable else { return }
        guard let uri else { resume(); return }
        let store = AppleMusicCatalog.storeID(fromSongID: uri) ?? uri
        Task { @MainActor in
            do {
                let id = MusicItemID(store)
                var req = MusicCatalogResourceRequest<MusicKit.Song>(matching: \.id, equalTo: id)
                req.limit = 1
                let resp = try await req.response()
                guard let song = resp.items.first else {
                    state = .failed(message: "That track isn’t in the Apple Music catalog."); return
                }
                player.queue = [song]
                try await player.play()
            } catch {
                state = .failed(message: error.localizedDescription)
            }
        }
    }

    func pause() { player.pause() }

    func resume() {
        Task { @MainActor in
            do { try await player.play() }
            catch { state = .failed(message: error.localizedDescription) }
        }
    }

    // MARK: StreamingSearch

    var canSearch: Bool { isAvailable && MusicAuthorization.currentStatus == .authorized }

    func search(_ query: String, limit: Int = 25) async throws -> [StreamingTrack] {
        guard isAvailable else { throw StreamingError.notConfigured }
        guard MusicAuthorization.currentStatus == .authorized else { throw StreamingError.notLinked }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        do {
            var req = MusicCatalogSearchRequest(term: q, types: [MusicKit.Song.self])
            req.limit = min(max(limit, 1), 25)
            let resp = try await req.response()
            return resp.songs.map { AppleMusicCatalog.track(from: Self.row(from: $0)) }
        } catch {
            throw StreamingError.network(error)
        }
    }

    /// ALBUM catalog search for Discover ▸ Albums — mirrors `search` but requests
    /// `[Album.self]` and maps via the existing `albumRef(from:)` (→ `AppleMusicAlbumRef`).
    func searchAlbums(_ query: String, limit: Int = 25) async throws -> [AppleMusicAlbumRef] {
        guard isAvailable else { throw StreamingError.notConfigured }
        guard MusicAuthorization.currentStatus == .authorized else { throw StreamingError.notLinked }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        do {
            var req = MusicCatalogSearchRequest(term: q, types: [MusicKit.Album.self])
            req.limit = min(max(limit, 1), 25)
            let resp = try await req.response()
            return resp.albums.map(Self.albumRef(from:))
        } catch {
            throw StreamingError.network(error)
        }
    }

    // MARK: SongRecognizer

    /// Resolving needs an authorized, subscription-backed session.
    var canResolve: Bool { canSearch }

    func resolve(_ song: IndexSong) async -> StreamingTrack? {
        guard canResolve else { return nil }
        // 0) VARIANT songs ("<baseId>_clean" / "<baseId>_explicit" — a cleanOnly
        //    substitution or a variant rip row): the minimal song's `appleMusicId` already
        //    carries the VARIANT catalog id (the coordinator resolves it via
        //    `variantAppleMusicIdOfSong`). Verify the id AND its edition; on a miss run an
        //    EDITION-CONSTRAINED search. NEVER fall through to the unconstrained top-1
        //    search below — that could stream the wrong edition under a variant identity;
        //    a nil here lets the coordinator degrade to the variant rip instead.
        if let (_, v) = SongVariant.parse(fromSongId: song.id) {
            let wantExplicit = v == .explicit
            if let candidate = song.appleMusicId, !candidate.isEmpty,
               let row = try? await Self.fetchRow(storeID: candidate),
               row.isExplicit == wantExplicit {
                return AppleMusicCatalog.track(from: row)
            }
            let rows = (try? await Self.searchRows(term: "\(song.name) \(song.artist)", limit: 15)) ?? []
            if let hit = rows.first(where: {
                Self.editionMatches($0, name: song.name, artist: song.artist,
                                    lengthMs: song.length, wantExplicit: wantExplicit)
            }) {
                return AppleMusicCatalog.track(from: hit)
            }
            return nil
        }
        // 1) Index-resolved catalog id candidates, when present, EDITION-PREFERENCE ordered
        //    (`streamCandidates`: the preferred edition's variant id first — only when the
        //    user has explicitly set the preference — then the primary). The indexer mints
        //    these from the *public iTunes Search API* (`trackId`); each is only a
        //    CANDIDATE catalog id. The iTunes `trackId` is empirically the same value
        //    MusicKit uses for `MusicItemID`, but we never trust it blindly: the
        //    `fetchRow` below issues a real `MusicCatalogResourceRequest` keyed on that
        //    id, so a hit is the verification. On a miss (nil/throw — wrong id, region
        //    gating, removed track) we fall through to the next candidate, then (2)/(3),
        //    and ultimately let PlaybackCoordinator degrade to ripping. This is the fast
        //    path that lets "Apple Music (Local)" songs (ids shaped `sng_…`, which 2
        //    can't decode) stream instead of always falling through to a rip.
        // A clean-only LOCK (`editionLocked`) replaces the preference order: only the primary id, and
        // only as a CLEAN claim (below), never the explicit cut the global preference would pick.
        let locked = song.editionLocked == true
        var unmetClaim: Bool?   // an edition the index says exists but no held id delivered
        let candidates = locked ? Self.lockedCleanOnlyCandidates(for: song)
                                : Self.streamCandidates(for: song, preference: preferExplicitVersions())
        for candidate in candidates {
            if let row = try? await Self.fetchRow(storeID: candidate.id) {
                // An edition-CLAIMING candidate must have its claim verified against the row
                // MusicKit actually returned — an existence hit alone is no edition check,
                // and these ids are minted OUTSIDE the app (the variant crawl, or the
                // Search-API primary that `explicit == true` merely assumes is explicit). On
                // a mismatch fall through to the next candidate instead of streaming a wrong
                // edition under this song's identity, and remember the claim went unmet.
                if let want = candidate.wantExplicit, row.isExplicit != want {
                    unmetClaim = want
                    continue
                }
                return AppleMusicCatalog.track(from: row)
            }
        }
        // Every catalog id we hold is missing or the WRONG edition, yet the index asserts
        // the user's edition exists — so RECOVER it by an edition-constrained search (the
        // same tight filter branch 0 uses) rather than letting (3)'s unconstrained top-1
        // search hand back the very cut the preference rejected. Nothing found ⇒ nil, which
        // degrades to the rip provider: the user's OWN copy, which is already the right
        // edition (that is why the download path sounds correct while streaming did not).
        if let want = unmetClaim {
            let rows = (try? await Self.searchRows(term: "\(song.name) \(song.artist)", limit: 15)) ?? []
            if let hit = rows.first(where: {
                Self.editionMatches($0, name: song.name, artist: song.artist,
                                    lengthMs: song.length, wantExplicit: want)
                    && (!locked || Self.sameVersionMarkers(rowTitle: $0.title, songName: song.name))
            }) {
                return AppleMusicCatalog.track(from: hit)
            }
            return nil
        }
        // A locked row never reaches the unconstrained steps below: its clean cut or nothing.
        if locked {
            let rows = (try? await Self.searchRows(term: "\(song.name) \(song.artist)", limit: 15)) ?? []
            if let hit = rows.first(where: {
                Self.editionMatches($0, name: song.name, artist: song.artist,
                                    lengthMs: song.length, wantExplicit: false)
                    && Self.sameVersionMarkers(rowTitle: $0.title, songName: song.name)
            }) {
                return AppleMusicCatalog.track(from: hit)
            }
            return nil
        }
        // 2) Our own namespaced id (`am:<storeID>`) → direct catalog fetch by store id.
        if let store = AppleMusicCatalog.storeID(fromSongID: song.id) {
            if let row = try? await Self.fetchRow(storeID: store) {
                return AppleMusicCatalog.track(from: row)
            }
        }
        // 3) Fall back to a top-result title/artist search.
        let term = "\(song.name) \(song.artist)"
        if let hit = try? await search(term, limit: 1).first { return hit }
        // All paths failed → nil. PlaybackCoordinator reads this as "no stream" and
        // falls through to the rip provider (graceful degradation, unchanged).
        return nil
    }

    // MARK: - MusicKit → row helpers

    private static func fetchRow(storeID: String) async throws -> AppleMusicSongRow? {
        var req = MusicCatalogResourceRequest<MusicKit.Song>(matching: \.id, equalTo: MusicItemID(storeID))
        req.limit = 1
        let resp = try await req.response()
        return resp.items.first.map(row(from:))
    }

    /// Raw-row catalog search (same request as `search`, mapped to the MusicKit-free row
    /// so edition-aware callers can read `isExplicit`). Internal — the variant-resolve
    /// path + `VariantResolver` filter these with `editionMatches`.
    static func searchRows(term: String, limit: Int) async throws -> [AppleMusicSongRow] {
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        var req = MusicCatalogSearchRequest(term: q, types: [MusicKit.Song.self])
        req.limit = min(max(limit, 1), 25)
        let resp = try await req.response()
        return resp.songs.map(Self.row(from:))
    }

    /// Verified single-row fetch by store id (nil on miss/unauthorized) — the
    /// `VariantResolver` passthrough.
    func catalogRow(forStoreID id: String) async -> AppleMusicSongRow? {
        guard canResolve, !id.isEmpty else { return nil }
        return (try? await Self.fetchRow(storeID: id)) ?? nil
    }

    /// Cover art for one song, from its own catalog id only (its `appleMusicId`, or its `am:`
    /// id). nil = the catalog has no artwork for it. THROWS on a network or authorization
    /// failure, so the caller never remembers a blip as "no artwork". Deliberately NOT
    /// `resolve`: that falls back to an unconstrained top-1 search, which is wrong for covers.
    func artworkURL(for song: IndexSong) async throws -> ArtworkHit? {
        guard canResolve else { return nil }
        let storeID = song.appleMusicId.flatMap { $0.isEmpty ? nil : $0 }
            ?? AppleMusicCatalog.storeID(fromSongID: song.id)
        guard let storeID, !storeID.isEmpty else { return nil }
        guard let row = try await Self.fetchRow(storeID: storeID), let url = row.artworkURL else { return nil }
        return ArtworkHit(url: url, albumTitle: row.albumTitle)
    }

    /// Cover art for an album found by title and artist. Only a TIGHT match counts
    /// (`TightCoverMatch`: same cleaned title and artist, same version markers); the first
    /// tight hit's artwork wins, and a search with no tight hit is nil. Throws on a transient
    /// failure, as `artworkURL(for:)` does.
    func albumArtwork(title: String, artist: String) async throws -> URL? {
        guard canResolve else { return nil }
        let refs = try await searchAlbums("\(title) \(artist)", limit: 10)
        let hit = refs.first { ref in
            TightCoverMatch.matchesAlbum(title: title, artist: artist,
                                    candidateTitle: ref.title, candidateArtist: ref.artist)
        }
        return hit?.artworkURL
    }

    /// MusicKit.Song → the MusicKit-free `AppleMusicSongRow` the mapping consumes.
    private static func row(from s: MusicKit.Song) -> AppleMusicSongRow {
        let year: Int? = s.releaseDate.map { Calendar(identifier: .gregorian).component(.year, from: $0) }
        let art = s.artwork?.url(width: 512, height: 512)
        return AppleMusicSongRow(
            storeID: s.id.rawValue,
            title: s.title,
            artist: s.artistName,
            albumTitle: s.albumTitle,
            trackNumber: s.trackNumber,
            year: year,
            durationSeconds: s.duration,
            isExplicit: s.contentRating == .explicit,
            artworkURL: art)
    }

    /// Best-effort human label for the connected account ("Apple Music" or a note
    /// when the subscription can't play catalog content).
    private static func subscriptionLabel() async -> String? {
        guard let sub = try? await MusicSubscription.current else { return "Apple Music" }
        return sub.canPlayCatalogContent ? "Apple Music" : "Apple Music (no playback subscription)"
    }
}

// ============================================================================
// MARK: - MusicLibraryContributor (read + WRITE the user's Apple Music library)
// ============================================================================
//
// The Shazam "Heard it" sheet's Apple Music section drives off this: resolve a
// recognized track → is it already in the library? → deep-link to its album, else
// ＋ add it (+ burn). `MusicLibrary.shared.add(_:)` and `MusicLibrarySearchRequest`
// are iOS 16 / macOS 14+ (the app's 18 / 15 targets clear them) and need no extra
// entitlement beyond the MusicKit consent the provider already holds.
@available(iOS 16.0, macOS 14.0, *)
extension AppleMusicProvider: MusicLibraryContributor {
    /// Reading + writing the library needs the same authorized, subscription-backed
    /// session that resolving/searching does.
    var canContribute: Bool { canResolve }

    /// True wherever an authorized, subscription-backed session exists. On macOS
    /// `MusicLibrary.add(_:)` is unavailable, but the add is delivered through the Apple Music WEB
    /// API (`POST /v1/me/library`, see `AppleMusicLibraryAddFallback`), so the Mac can add too.
    var canAddToLibrary: Bool { Self.canAdd(canContribute: canContribute) }

    /// The platform rule, factored out so a test can pin it without an authorized MusicKit session:
    /// adding is available wherever contributing is — on EVERY platform, macOS included (it must
    /// never be re-narrowed to "not macOS" again).
    static func canAdd(canContribute: Bool) -> Bool { canContribute }

    func resolveForLibrary(storeID: String?, title: String?, artist: String?) async -> AppleMusicResolution? {
        guard canContribute else { return nil }
        // Resolve the catalog song: by store id first (Shazam's appleMusicID), else a
        // top-result title/artist search.
        var song: MusicKit.Song?
        if let storeID, !storeID.isEmpty { song = try? await Self.fetchSong(storeID: storeID) }
        if song == nil, let term = Self.libraryTerm(title: title, artist: artist) {
            song = try? await Self.searchSong(term: term)
        }
        guard let song else { return nil }

        // Load the album relationship for deep-linking / index matching.
        let detailed = (try? await song.with([.albums])) ?? song
        let albumRef = detailed.albums?.first.map(Self.albumRef(from:))
        let inLib = await Self.isInLibrary(title: song.title, artist: song.artistName)

        return AppleMusicResolution(
            songStoreID: song.id.rawValue,
            title: song.title,
            artist: song.artistName,
            inLibrary: inLib,
            album: albumRef,
            songURL: song.url)
    }

    @discardableResult
    func addSongToLibrary(storeID: String) async throws -> AppleMusicLibraryAddResult {
        #if os(macOS)
        // WEB-ONLY on the Mac: `MusicLibrary.add` is unavailable, so the native closure throws
        // `NativeUnavailable` and `AppleMusicLibraryAddFallback.run` delivers via POST /v1/me/library.
        // The catalog fetch only feeds the log-only post-write probe, so its failure is harmless.
        let song = try? await Self.fetchSong(storeID: storeID)
        return try await AppleMusicLibraryAddFallback.run(
            kind: .songs, storeID: storeID, sender: addFallbackSender, diag: { Self.dlog($0) },
            native: { throw AppleMusicLibraryAddFallback.NativeUnavailable() },
            probe: {
                guard let song else { return false }
                return await Self.isInLibrary(title: song.title, artist: song.artistName)
            })
        #else
        guard let song = try await Self.fetchSong(storeID: storeID) else { throw StreamingError.notConfigured }
        // Native first (unchanged when it works) → web-API fallback when the native add
        // THROWS: on iOS 27 beta `MusicLibrary.add` throws MPErrorDomain#0 for ordinary
        // catalog items (see `AppleMusicLibraryAddFallback`).
        return try await AppleMusicLibraryAddFallback.run(
            kind: .songs, storeID: storeID, sender: addFallbackSender, diag: { Self.dlog($0) },
            native: {
                _ = try await MusicLibrary.shared.add(song)
                // POST-WRITE CONFIRMATION (the four-albums bug): `add` returning is not the
                // same as the song being in the library — probe with the same library search
                // the recognizer flow trusts, retrying once because a fresh add can take a
                // beat to become visible to `MusicLibrarySearchRequest`.
                return await Self.confirmInLibrary { await Self.isInLibrary(title: song.title, artist: song.artistName) }
            },
            probe: { await Self.isInLibrary(title: song.title, artist: song.artistName) })
        #endif
    }

    @discardableResult
    func addAlbumToLibrary(storeID: String) async throws -> AppleMusicLibraryAddResult {
        var req = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.id, equalTo: MusicItemID(storeID))
        req.limit = 1
        #if os(macOS)
        // Web-only on the Mac (see addSongToLibrary). An unresolvable album is not fatal here:
        // the POST is keyed on the id and Apple answers for it.
        let album = try? await req.response().items.first
        let (title, artist) = (album?.title, album?.artistName)
        return try await AppleMusicLibraryAddFallback.run(
            kind: .albums, storeID: storeID, sender: addFallbackSender, diag: { Self.dlog($0) },
            native: { throw AppleMusicLibraryAddFallback.NativeUnavailable() },
            probe: {
                guard let title, let artist else { return false }
                return await Self.albumIsInLibrary(title: title, artist: artist)
            })
        #else
        guard let album = try await req.response().items.first else { throw StreamingError.notConfigured }
        let (title, artist) = (album.title, album.artistName)
        return try await AppleMusicLibraryAddFallback.run(
            kind: .albums, storeID: storeID, sender: addFallbackSender, diag: { Self.dlog($0) },
            native: {
                _ = try await MusicLibrary.shared.add(album)
                // Post-write confirmation, album flavor (see addSongToLibrary).
                return await Self.confirmInLibrary { await Self.albumIsInLibrary(title: title, artist: artist) }
            },
            probe: { await Self.albumIsInLibrary(title: title, artist: artist) })
        #endif
    }

    /// The injectable seam's production default, created on first use (the provider is
    /// constructed before MusicKit consent exists; `MusicDataRequestSender.canSend`
    /// re-checks authorization per send).
    private var addFallbackSender: any AppleMusicWebSender {
        if let libraryAddSender { return libraryAddSender }
        let s = MusicDataRequestSender()
        libraryAddSender = s
        return s
    }

    /// Same diagnostics pipe as MixEngine (`mixdiag` subsystem/category): os_log always,
    /// plus the Settings ▸ Debug capture buffer while a session runs — the owner's device
    /// capture showed only mixdiag lines because this write path logged nothing there.
    private static let amDiag = Logger(subsystem: "com.levi.pocketdj", category: "mixdiag")
    private static func dlog(_ s: String) {
        amDiag.info("\(s, privacy: .public)")
        MixDiag.shared.append(s)
    }

    #if !os(macOS)
    /// Run a membership probe up to twice, ~1.5 s apart: MusicKit's library can lag a
    /// fresh `add` by a moment, and a single instant probe would report a healthy write
    /// as `.unconfirmed`. Two attempts keeps the add responsive while giving the library
    /// a beat to catch up; a write that is still invisible after that is honestly
    /// UNPROVEN and reported as such (retryable — re-adding is idempotent).
    private static func confirmInLibrary(_ probe: () async -> Bool) async -> Bool {
        if await probe() { return true }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return await probe()
    }
    #endif

    func albumTracks(albumStoreID: String) async -> [AppleMusicSongRow] {
        guard canContribute else { return [] }
        do {
            var req = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.id, equalTo: MusicItemID(albumStoreID))
            req.limit = 1
            guard let album = try await req.response().items.first else { return [] }
            let detailed = try await album.with([.tracks])
            return (detailed.tracks ?? []).map { Self.row(fromTrack: $0, albumStoreID: albumStoreID) }
        } catch { return [] }
    }

    /// Album store id → catalog reference. Reuses `albumRef(from:)`, the same mapping the
    /// recognizer flow builds its album deep-link from, so the PREVIEW screen and the
    /// recognizer can never disagree about what an album is.
    func album(storeID: String) async -> AppleMusicAlbumRef? {
        guard canContribute, !storeID.isEmpty else { return nil }
        do {
            var req = MusicCatalogResourceRequest<MusicKit.Album>(matching: \.id, equalTo: MusicItemID(storeID))
            req.limit = 1
            guard let album = try await req.response().items.first else { return nil }
            return Self.albumRef(from: album)
        } catch { return nil }
    }

    // MARK: helpers

    private static func fetchSong(storeID: String) async throws -> MusicKit.Song? {
        var req = MusicCatalogResourceRequest<MusicKit.Song>(matching: \.id, equalTo: MusicItemID(storeID))
        req.limit = 1
        return try await req.response().items.first
    }

    private static func searchSong(term: String) async throws -> MusicKit.Song? {
        var req = MusicCatalogSearchRequest(term: term, types: [MusicKit.Song.self])
        req.limit = 1
        return try await req.response().songs.first
    }

    private static func libraryTerm(title: String?, artist: String?) -> String? {
        let t = (title ?? "").trimmingCharacters(in: .whitespaces)
        let a = (artist ?? "").trimmingCharacters(in: .whitespaces)
        let term = "\(t) \(a)".trimmingCharacters(in: .whitespaces)
        return term.isEmpty ? nil : term
    }

    /// Membership test: search the user's LIBRARY (not the catalog) and look for a
    /// normalized title + compatible-artist hit — the same fuzzy match the crate uses.
    private static func isInLibrary(title: String, artist: String) async -> Bool {
        guard let term = libraryTerm(title: title, artist: artist) else { return false }
        var req = MusicLibrarySearchRequest(term: term, types: [MusicKit.Song.self])
        req.limit = 10
        guard let resp = try? await req.response() else { return false }
        let nt = ShazamCatalogMatch.norm(title)
        let na = ShazamCatalogMatch.norm(artist)
        return resp.songs.contains { s in
            guard ShazamCatalogMatch.norm(s.title) == nt else { return false }
            guard !na.isEmpty else { return true }
            let sa = ShazamCatalogMatch.norm(s.artistName)
            return sa == na || sa.contains(na) || na.contains(sa)
        }
    }

    /// Album twin of `isInLibrary` — searches the user's LIBRARY for a normalized
    /// title + compatible-artist ALBUM hit. The discover-add post-write confirmation
    /// reads this; same fuzzy match so the two probes can't disagree about membership.
    private static func albumIsInLibrary(title: String, artist: String) async -> Bool {
        guard let term = libraryTerm(title: title, artist: artist) else { return false }
        var req = MusicLibrarySearchRequest(term: term, types: [MusicKit.Album.self])
        req.limit = 10
        guard let resp = try? await req.response() else { return false }
        let nt = ShazamCatalogMatch.norm(title)
        let na = ShazamCatalogMatch.norm(artist)
        return resp.albums.contains { a in
            guard ShazamCatalogMatch.norm(a.title) == nt else { return false }
            guard !na.isEmpty else { return true }
            let sa = ShazamCatalogMatch.norm(a.artistName)
            return sa == na || sa.contains(na) || na.contains(sa)
        }
    }

    private static func albumRef(from a: MusicKit.Album) -> AppleMusicAlbumRef {
        let year = a.releaseDate.map { Calendar(identifier: .gregorian).component(.year, from: $0) }
        return AppleMusicAlbumRef(
            storeID: a.id.rawValue,
            title: a.title,
            artist: a.artistName,
            year: year,
            artworkURL: a.artwork?.url(width: 512, height: 512),
            url: a.url)
    }

    private static func row(fromTrack t: Track, albumStoreID: String? = nil) -> AppleMusicSongRow {
        AppleMusicSongRow(
            storeID: t.id.rawValue,
            title: t.title,
            artist: t.artistName,
            albumTitle: nil,
            albumStoreID: albumStoreID,
            trackNumber: t.trackNumber,
            year: nil,
            durationSeconds: t.duration,
            isExplicit: t.contentRating == .explicit,
            artworkURL: t.artwork?.url(width: 256, height: 256))
    }
}

#else
// ============================================================================
// MARK: - Stub (MusicKit unavailable — keeps the module compiling everywhere)
// ============================================================================

/// No-op Apple Music provider for toolchains where MusicKit genuinely can't be
/// imported. Conforms to the same seams so the registry/UI stay framework-agnostic.
@MainActor
@Observable
final class AppleMusicProvider: StreamingProvider, StreamingSearch, SongRecognizer {
    let kind: StreamingProviderKind = .appleMusic
    private(set) var state: StreamingConnectionState =
        .unavailable(reason: "MusicKit not available in this build.")
    var isAvailable: Bool { false }

    /// Seam parity with the MusicKit implementation (see there) — inert here.
    var preferExplicitVersions: () -> Bool? = { nil }

    init() {}

    static func searchRows(term: String, limit: Int) async throws -> [AppleMusicSongRow] { [] }
    func catalogRow(forStoreID id: String) async -> AppleMusicSongRow? { nil }
    func artworkURL(for song: IndexSong) async throws -> ArtworkHit? { nil }
    func albumArtwork(title: String, artist: String) async throws -> URL? { nil }

    func login() {}
    func logout() {}
    @discardableResult func handleCallback(url: URL) -> Bool { false }
    func reconnectIfNeeded() {}
    func disconnect() {}
    func play(uri: String?) {}
    func pause() {}
    func resume() {}

    var canSearch: Bool { false }
    func search(_ query: String, limit: Int) async throws -> [StreamingTrack] {
        throw StreamingError.notConfigured
    }

    var canResolve: Bool { false }
    func resolve(_ song: IndexSong) async -> StreamingTrack? { nil }
}

extension AppleMusicProvider: MusicLibraryContributor {
    var canContribute: Bool { false }
    var canAddToLibrary: Bool { false }
    func resolveForLibrary(storeID: String?, title: String?, artist: String?) async -> AppleMusicResolution? { nil }
    @discardableResult
    func addSongToLibrary(storeID: String) async throws -> AppleMusicLibraryAddResult { throw StreamingError.notConfigured }
    @discardableResult
    func addAlbumToLibrary(storeID: String) async throws -> AppleMusicLibraryAddResult { throw StreamingError.notConfigured }
    func albumTracks(albumStoreID: String) async -> [AppleMusicSongRow] { [] }
}
#endif

// ============================================================================
// MARK: - Edition selection (pure, MusicKit-free — shared by both class variants)
// ============================================================================

extension AppleMusicProvider {
    /// One ordered stream candidate: the catalog id to try, plus the edition the fetched
    /// row MUST carry. `wantExplicit` non-nil ⇒ the candidate CLAIMS an edition (it came
    /// from the preference-derived variant fields, or from the index ASSERTING this
    /// recording exists in the wanted edition — both are only claims) — `resolve` verifies
    /// `row.isExplicit` agrees before playing, else recovers by edition-constrained search.
    /// nil ⇒ no edition claim: the id keeps its historical existence-only check (the
    /// pre-variant trust model, unregressed) because nothing tells us the wanted edition
    /// exists at all, and an unpassable check would strand the row.
    struct StreamCandidate: Equatable {
        let id: String
        let wantExplicit: Bool?
    }

    /// Ordered, de-duplicated catalog-id candidates for a NON-variant song. `preference`
    /// is the TRI-STATE explicit-versions setting: nil (UNSET) ⇒ just the primary id —
    /// an existing song's stream is never substituted until the user has explicitly
    /// chosen a direction (the substitution-default safety ruling); false/true ⇒ the
    /// preferred edition's catalog id first (when resolved and distinct), primary next.
    /// The preferred-edition decision itself is `EditionPolicy.decide` — the ONE precedence
    /// function the stored-file + rip paths also route through, so the streamed edition and
    /// the stored edition can never disagree about which cut is playing. (No collection
    /// context here. A clean-only run reaches this provider as a VARIANT song (the clean cut, handled by
    /// `resolve`'s branch 0), or as a row LOCKED by the run with no variant (`editionLocked`, handled
    /// by `lockedCleanOnlyCandidates`). A locked row must not take this preference order.)
    static func streamCandidates(for song: IndexSong, preference: Bool?) -> [StreamCandidate] {
        var out: [StreamCandidate] = []
        let d = EditionPolicy.decide(song: song, collectionCleanOnly: false,
                                     preferExplicitRaw: preference)
        if let edition = d.edition, let v = d.catalogId, !v.isEmpty {
            out.append(.init(id: v, wantExplicit: edition == .explicit))
        }
        if let p = song.appleMusicId, !p.isEmpty, !out.contains(where: { $0.id == p }) {
            out.append(.init(id: p, wantExplicit: primaryEditionClaim(for: song, preference: preference)))
        }
        return out
    }

    /// The candidates for a clean-only LOCKED row with no variant: its primary id only, claimed as CLEAN.
    /// An explicit row (`explicit == true`) gets no candidate at all. The claim makes an explicit row fail,
    /// and `resolve` then uses the clean-constrained search, or returns nil (the rip path decides).
    static func lockedCleanOnlyCandidates(for song: IndexSong) -> [StreamCandidate] {
        // An explicit song is streamed only by its own CLEAN id (equal to the primary id for most explicit
        // songs). With no clean id there is no candidate, and the locked search may still find a clean row.
        if song.explicit == true {
            guard let clean = song.appleMusicId(for: .clean), !clean.isEmpty else { return [] }
            return [.init(id: clean, wantExplicit: false)]
        }
        // An `am:<storeID>` row carries its own store id in the song id even when no appleMusicId was stored.
        let stored = song.appleMusicId.flatMap { $0.isEmpty ? nil : $0 }
        guard let p = stored ?? AppleMusicCatalog.storeID(fromSongID: song.id), !p.isEmpty else { return [] }
        return [.init(id: p, wantExplicit: false)]
    }

    /// A search hit may not be a remix, live, karaoke or similar version the song's own title doesn't name.
    /// Paren-stripped title equality alone would accept "Song (Live)" for "Song".
    static func sameVersionMarkers(rowTitle: String, songName: String) -> Bool {
        let markers: Set<String> = ["remix", "remixed", "live", "mix", "acoustic", "karaoke", "instrumental",
                                    "demo", "radio", "extended", "session", "mono", "stereo"]
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        }
        let rowWords = words(rowTitle), nameWords = words(songName)
        return markers.allSatisfy { !rowWords.contains($0) || nameWords.contains($0) }
    }

    /// The edition the PRIMARY id must PROVE, or nil to keep its existence-only check.
    ///
    /// WHY this exists: `explicit` and `appleMusicId` describe two DIFFERENT objects. The
    /// flag comes from the user's own library file; the primary id was minted by the iTunes
    /// *Search* API, which systematically returns the CLEAN row (the search-filters-explicit
    /// finding). `appleMusicId(for:)` bridges that gap by ASSUMING an `explicit == true`
    /// song's primary is the explicit cut, so whenever `appleMusicIdExplicit` is missing
    /// `EditionPolicy.substitution` sees `id == primary` and collapses to `.unchanged`: the
    /// row plays with `variant: nil`, this candidate carries no claim, and `resolve` streams
    /// whatever MusicKit hands back — the CLEAN cut — with the preference ON and no check
    /// anywhere. That is the reported bug (streamed clean, downloaded explicit, same song:
    /// the rip path captures the user's own file, which really is the explicit cut), and it
    /// goes live for the whole catalog any time a rebuild ships without the resolved
    /// editions carried forward.
    ///
    /// So: when the index ASSERTS the wanted edition exists — the user's own copy IS that
    /// cut (`song.explicit == preference`) — make the primary prove it. Otherwise stay nil:
    /// a song with no evidence the wanted edition exists at all (most of the library under
    /// prefer-explicit) must never be forced through a check it can only fail.
    private static func primaryEditionClaim(for song: IndexSong, preference: Bool?) -> Bool? {
        guard let preference, song.explicit == preference else { return nil }
        return preference
    }

    /// Tight EDITION filter shared by the variant `resolve` branch and `VariantResolver`:
    /// the row must be the SAME recording (paren-stripped normalized title equality +
    /// artist containment — the prefer-tight-matching doctrine), carry the REQUIRED
    /// explicitness, and sit within 7 s of the known duration (both-known gate).
    static func editionMatches(_ row: AppleMusicSongRow, name: String, artist: String,
                               lengthMs: Int?, wantExplicit: Bool) -> Bool {
        guard row.isExplicit == wantExplicit else { return false }
        let nt = ShazamCatalogMatch.norm(name)
        guard !nt.isEmpty, ShazamCatalogMatch.norm(row.title) == nt else { return false }
        let na = ShazamCatalogMatch.norm(artist)
        if !na.isEmpty {
            let ra = ShazamCatalogMatch.norm(row.artist)
            guard ra == na || ra.contains(na) || na.contains(ra) else { return false }
        }
        if let lengthMs, lengthMs > 0, let d = row.durationSeconds {
            guard abs(Int((d * 1000).rounded()) - lengthMs) <= 7000 else { return false }
        }
        return true
    }
}
