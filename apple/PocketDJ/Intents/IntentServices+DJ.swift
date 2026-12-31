import Foundation

// "Ask the DJ": one spoken request → ONE thing played, or a question back. The text goes through
// `DJRequestResolver` (pure), and the chosen target plays through the SAME operations the app's own
// controls use (`playAlbum`, `playSong`, `playPlaylist`, `playPocket`, `playSongIds`), so the veto,
// readiness, Play History and Now Playing handling are exactly the ones every other door gets.
//
// Nothing is logged here: the request text is the user's own words and stays in memory only.

/// What the DJ did with one request.
enum DJPlayResult: Equatable {
    /// Playing this (album, song, artist or collection) name now.
    case played(String)
    /// Not sure: nothing played; `line` names the candidates, with how long ago each was added.
    case asked(String)
}

/// Everything one request reads, copied out of the app so the resolver runs off the main actor. `allowedIds` is
/// the Black-only session's keep set over the catalog (nil when no switch is on), so the resolver never calls
/// back into main-actor state.
struct DJSnapshot: Sendable {
    let index: DJRequestResolver.Index
    let collections: [DJRequestResolver.CollectionRow]
    let dates: [String: Double]
    let allowedIds: Set<String>?

    func allowed(_ id: String) -> Bool { allowedIds?.contains(id) ?? true }

    /// The same catalog with no session switch: used only to tell "filtered out" from "not in the library".
    var unfiltered: DJSnapshot {
        DJSnapshot(index: index, collections: collections, dates: dates, allowedIds: nil)
    }
}

/// The "nothing matched" door. Spoken as a short sentence; never plays a guess.
enum DJRequestError: Error, CustomLocalizedStringResourceConvertible {
    case noMatch
    /// Matched, but the Black-only or clean-only setting leaves nothing to play. Nothing is changed.
    case skippedByFilter

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noMatch:
            return "I couldn't find that in your PocketDJ library. Try the album or artist name."
        case .skippedByFilter:
            return "That's left out by your Black-only or clean-only setting, so I didn't play it."
        }
    }
}

extension IntentServices {

    /// Resolve and, when certain, play. Throws for an empty / unmatched request and for the
    /// onboarding veto; never plays when it is unsure.
    @discardableResult
    func askDJ(_ text: String, now: Date = Date(), calendar: Calendar = .current) async throws -> DJPlayResult {
        try vetoDuringOnboarding()
        await ensureReady()
        djOffered.removeAll()   // a new request owns its own offers; an old one is never confirmed later
        let parsed = DJRequestResolver.parse(text)
        let snapshot = djSnapshot()
        switch await resolveDJ(text, snapshot: snapshot, now: now, calendar: calendar) {
        case .play(let target):
            return .played(try await playDJTarget(target, shuffle: parsed.shuffle))
        case .ask(let choices):
            return .asked(Self.djAskLine(choices))
        case .none:
            // One extra pass, and only when a session switch is on: did the catalog have it before the switch?
            guard snapshot.allowedIds != nil else { throw DJRequestError.noMatch }
            let unfiltered = await resolveDJ(text, snapshot: snapshot.unfiltered, now: now, calendar: calendar)
            if unfiltered != .none { throw DJRequestError.skippedByFilter }
            throw DJRequestError.noMatch
        }
    }

    /// The Black-only session switch, as the play path applies it: a song it refuses never becomes a DJ candidate.
    /// Clean-only is not applied here: a clean-only playlist asked for by name keeps its own rule on the play path.
    func djAllowed() -> (String) -> Bool {
        let keep = setlistPlayer.blackOnlyKeepPredicate(sourceSetlistId: nil)
        return { id in keep?(id) ?? true }
    }

    /// The catalog, collections, add dates and the session keep set, read once for one request (main actor).
    func djSnapshot() -> DJSnapshot {
        let catalog = djCatalog()
        let keep = setlistPlayer.blackOnlyKeepPredicate(sourceSetlistId: nil)
        // Album track ids count too: a track with no song row still plays through its album (AppModel's own
        // `album.trackList.compactMap { songsById[$0] }` shows such ids exist), so the switch must see it.
        let ids = Set(app.songs.map(\.id)).union(app.albums.flatMap(\.trackList))
        return DJSnapshot(index: catalog.index, collections: djCollectionRows(), dates: catalog.dates,
                          allowedIds: keep.map { k in Set(ids.filter(k)) })
    }

    /// The resolver over a snapshot, run off the main actor. Pure decision; plays nothing.
    func resolveDJ(_ text: String, snapshot: DJSnapshot, now: Date = Date(),
                   calendar: Calendar = .current) async -> DJRequestResolver.Outcome {
        await Task.detached(priority: .userInitiated) {
            DJRequestResolver.resolve(text, index: snapshot.index, collections: snapshot.collections,
                                      allowed: snapshot.allowed, dates: snapshot.dates, now: now, calendar: calendar)
        }.value
    }

    /// Remembers the candidates a fallback offered (Siri's search), so the intent confirms exactly those.
    func djRememberOffered(_ targets: [DJRequestResolver.Target]) {
        for t in targets { djOffered.insert(Self.offerKey(t)) }
    }

    /// True, and forgets it, when this target was offered by the fallback and so must be confirmed first.
    func djTakeOffered(_ target: DJRequestResolver.Target) -> Bool {
        djOffered.remove(Self.offerKey(target)) != nil
    }

    static func offerKey(_ t: DJRequestResolver.Target) -> String {
        switch t {
        case .album(let id): return "album:\(id)"
        case .song(let id): return "song:\(id)"
        case .artist(let name): return "artist:\(name)"
        case .collection(let id): return "collection:\(id)"
        }
    }

    /// The folded catalog and add dates. Rebuilt only when the catalog revision moves, so a request does not
    /// walk the whole library again.
    func djCatalog() -> (index: DJRequestResolver.Index, dates: [String: Double]) {
        if let c = djCatalogCache, c.revision == app.catalogRevision { return (c.index, c.dates) }
        let index = DJRequestResolver.Index(albums: djAlbumRows(), songs: djSongRows())
        let dates = app.addedAtBySongId()
        djCatalogCache = (app.catalogRevision, index, dates)
        return (index, dates)
    }

    /// The spoken "which one?" line. At most five choices, nearest first, each with its add date.
    static func djAskLine(_ choices: [DJRequestResolver.Choice]) -> String {
        let parts = choices.prefix(5).map { c -> String in
            let when: String
            switch c.daysAgo {
            case nil: when = "no add date"
            case 0?: when = "added today"
            case 1?: when = "added yesterday"
            case let n?: when = "added \(n) days ago"
            }
            let by = c.artist.isEmpty ? "" : " by \(c.artist)"
            return "\(c.title)\(by), \(when)"
        }
        guard !parts.isEmpty else { return "I'm not sure which one you mean. Say the album name." }
        return "I'm not sure which one you mean. Did you mean " + parts.joined(separator: "; ") + "?"
    }

    /// Plays one resolver target through the existing play operations. The session switches filter the
    /// tracks first; a target with nothing left throws `skippedByFilter` and the running set is untouched.
    func playDJTarget(_ target: DJRequestResolver.Target, shuffle: Bool) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        let allowed = djAllowed()
        switch target {
        case .album(let id):
            guard let album = app.albumsById[id] else { throw DJRequestError.noMatch }
            let ids = Self.uniqued(album.trackList.filter(allowed))
            if ids.count == album.trackList.count { return try await playAlbum(id: id, shuffle: shuffle) }
            guard !ids.isEmpty else { throw DJRequestError.skippedByFilter }
            // A filtered album keeps its origin, so Play History still names the album.
            return try await playSongIds(ids, name: album.name, shuffle: shuffle, source: .album, originId: id)
        case .song(let id):
            guard allowed(id) else { throw DJRequestError.skippedByFilter }
            return try await playSong(id: id)
        case .collection(let id):
            if collections.playlist(id) != nil {
                return try await playPlaylist(id: id, shuffle: shuffle)
            }
            return try await playPocket(id: id, shuffle: shuffle)
        case .artist(let name):
            // The artist's albums in release-year order (collaborations count under their lead name). When no album
            // credits them, their songs play instead. Duplicates across sources are queued once.
            let index = djCatalog().index
            let key = index.groupKey(name)
            let albums = app.albums
                .filter { index.groupKey($0.artist) == key }
                .sorted { ($0.year ?? 0, $0.name) < ($1.year ?? 0, $1.name) }
            var ids = albums.flatMap(\.trackList)
            if ids.isEmpty {
                ids = app.songs
                    .filter { index.groupKey($0.artist) == key }
                    .map(\.id)
            }
            let kept = Self.uniqued(ids.filter(allowed))
            guard !kept.isEmpty else {
                throw ids.isEmpty ? DJRequestError.noMatch : DJRequestError.skippedByFilter
            }
            return try await playSongIds(kept, name: name, shuffle: shuffle, source: .browser)
        }
    }

    // MARK: Resolver inputs (catalog + collections, as plain rows)

    /// The whole catalog as resolver rows. The session switches are applied per request by the resolver.
    func djAlbumRows() -> [DJRequestResolver.AlbumRow] {
        app.albums.map {
            DJRequestResolver.AlbumRow(id: $0.id, name: $0.name, artist: $0.artist, songIds: $0.trackList)
        }
    }

    func djSongRows() -> [DJRequestResolver.SongRow] {
        app.songs.map { DJRequestResolver.SongRow(id: $0.id, name: $0.name, artist: $0.artist) }
    }

    /// First occurrence of each id, in order.
    static func uniqued(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    func djCollectionRows() -> [DJRequestResolver.CollectionRow] {
        var rows = collections.playlists
            .filter { $0.id != nowPlayingPlaylistId }
            .map { DJRequestResolver.CollectionRow(id: $0.id, name: $0.name) }
        rows += collections.pockets.map { DJRequestResolver.CollectionRow(id: $0.id, name: $0.name) }
        return rows
    }
}
