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
        let parsed = DJRequestResolver.parse(text)
        switch resolveDJ(text, now: now, calendar: calendar) {
        case .play(let target):
            return .played(try await playDJTarget(target, shuffle: parsed.shuffle))
        case .ask(let choices):
            return .asked(Self.djAskLine(choices))
        case .none:
            // Nothing left after the session switches, but the catalog has it: say why, play nothing.
            let unfiltered = resolveDJ(text, now: now, calendar: calendar, allowed: { _ in true })
            if unfiltered != .none { throw DJRequestError.skippedByFilter }
            throw DJRequestError.noMatch
        }
    }

    /// The session switches, as the play path applies them: Black-only (the session switch) and clean-only
    /// (explicit songs with no clean cut). A song they refuse never becomes a DJ candidate.
    func djAllowed() -> (String) -> Bool {
        let keep = setlistPlayer.blackOnlyKeepPredicate(sourceSetlistId: nil)
        let drop = setlistPlayer.cleanOnlyDrop
        return { id in
            if let keep, !keep(id) { return false }
            if let drop, drop(id) { return false }
            return true
        }
    }

    /// True unless the resolver itself picks this exact target for its own title, i.e. the schema entity came
    /// from the fallback search. Such an entity is confirmed with the user before it plays.
    func djNeedsConfirmation(_ target: DJRequestResolver.Target, title: String) -> Bool {
        if case .play(let t) = resolveDJ(title), t == target { return false }
        return true
    }

    /// The resolver over the live catalog, collections and add dates. Pure decision; plays nothing.
    /// Shared by the Ask the DJ intent, the Siri album/artist schema queries and the Browse button.
    func resolveDJ(_ text: String, now: Date = Date(), calendar: Calendar = .current,
                   allowed: ((String) -> Bool)? = nil) -> DJRequestResolver.Outcome {
        let catalog = djCatalog()
        return DJRequestResolver.resolve(text, index: catalog.index, collections: djCollectionRows(),
                                         allowed: allowed ?? djAllowed(), dates: catalog.dates,
                                         now: now, calendar: calendar)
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
            return try await playSongIds(ids, name: album.name, shuffle: shuffle, source: .browser)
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
            let key = IntentSongMatcher.compact(DJRequestResolver.leadArtist(name))
            let albums = app.albums
                .filter { IntentSongMatcher.compact(DJRequestResolver.leadArtist($0.artist)) == key }
                .sorted { ($0.year ?? 0, $0.name) < ($1.year ?? 0, $1.name) }
            var ids = albums.flatMap(\.trackList)
            if ids.isEmpty {
                ids = app.songs
                    .filter { IntentSongMatcher.compact(DJRequestResolver.leadArtist($0.artist)) == key }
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
