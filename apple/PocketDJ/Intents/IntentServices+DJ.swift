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

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noMatch:
            return "I couldn't find that in your PocketDJ library. Try the album or artist name."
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
            throw DJRequestError.noMatch
        }
    }

    /// The resolver over the live catalog, collections and add dates. Pure decision; plays nothing.
    /// Shared by the Ask the DJ intent, the Siri album/artist schema queries and the Browse button.
    func resolveDJ(_ text: String, now: Date = Date(), calendar: Calendar = .current) -> DJRequestResolver.Outcome {
        DJRequestResolver.resolve(text,
                                  albums: djAlbumRows(),
                                  songs: djSongRows(),
                                  collections: djCollectionRows(),
                                  dates: app.addedAtBySongId(),
                                  now: now,
                                  calendar: calendar)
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

    func playDJTarget(_ target: DJRequestResolver.Target, shuffle: Bool) async throws -> String {
        switch target {
        case .album(let id):
            return try await playAlbum(id: id, shuffle: shuffle)
        case .song(let id):
            return try await playSong(id: id)
        case .collection(let id):
            if collections.playlist(id) != nil {
                return try await playPlaylist(id: id, shuffle: shuffle)
            }
            return try await playPocket(id: id, shuffle: shuffle)
        case .artist(let name):
            // The artist's albums in release-year order, one Now Playing set.
            let key = IntentSongMatcher.compact(name)
            let albums = app.albums
                .filter { IntentSongMatcher.compact($0.artist) == key }
                .sorted { ($0.year ?? 0, $0.name) < ($1.year ?? 0, $1.name) }
            let ids = albums.flatMap(\.trackList)
            guard !ids.isEmpty else { throw DJRequestError.noMatch }
            return try await playSongIds(ids, name: name, shuffle: shuffle, source: .browser)
        }
    }

    // MARK: Resolver inputs (catalog + collections, as plain rows)

    func djAlbumRows() -> [DJRequestResolver.AlbumRow] {
        app.albums.map {
            DJRequestResolver.AlbumRow(id: $0.id, name: $0.name, artist: $0.artist, songIds: $0.trackList)
        }
    }

    func djSongRows() -> [DJRequestResolver.SongRow] {
        app.songs.map { DJRequestResolver.SongRow(id: $0.id, name: $0.name, artist: $0.artist) }
    }

    func djCollectionRows() -> [DJRequestResolver.CollectionRow] {
        var rows = collections.playlists
            .filter { $0.id != nowPlayingPlaylistId }
            .map { DJRequestResolver.CollectionRow(id: $0.id, name: $0.name) }
        rows += collections.pockets.map { DJRequestResolver.CollectionRow(id: $0.id, name: $0.name) }
        return rows
    }
}
