import Foundation

/// Decodes the catalog `current-index.json` — the contract between the indexer
/// and the app (mirror of `src/types/index-json.ts`). Only the fields the
/// native client renders are modelled; unknown fields are ignored.
struct IndexJSON: Decodable {
    let manifest: Manifest
    let albums: [IndexAlbum]
    let songs: [IndexSong]
    /// Apple Music user playlists carried in the catalog (optional / back-compat:
    /// the fixture & vinyl sources have none). Read-only "From your sources" lists.
    let playlists: [IndexPlaylist]?
    /// Apple Music ARTIST ids, keyed by normalized artist name — stamped by
    /// `scripts/backfill-artist-ids.mjs`. Optional: only the Apple Music source carries them,
    /// and older/vinyl indexes have none. See `IndexArtist` for why this is a table and not a
    /// per-song field.
    let artists: [IndexArtist]?

    init(manifest: Manifest, albums: [IndexAlbum], songs: [IndexSong],
         playlists: [IndexPlaylist]? = nil, artists: [IndexArtist]? = nil) {
        self.manifest = manifest
        self.albums = albums
        self.songs = songs
        self.playlists = playlists
        self.artists = artists
    }
}

/// One artist's Apple Music catalog id, joined to songs by NORMALIZED NAME.
///
/// WHY A TABLE AND NOT A PER-SONG `artistId`. The id belongs to the artist, so a per-song field
/// writes the same integer once per song — ~10x amplification (96,021 songs over 10,057 artists),
/// which is ~2.1 MB of duplication on a document every install downloads, against ~800 KB for the
/// whole table. The table is also the shape the release feed reads: its unit of work is "the set
/// of artists played recently", which a per-song field would force a full-catalog scan to rebuild.
/// And keying by name reaches the ~15k songs that carry no store id of their own but share an
/// artist with a track that does.
///
/// `key` is `name.trimmed.lowercased` with runs of whitespace collapsed — the app MUST normalize
/// identically (see `IndexArtist.normalize`) or the join silently misses.
struct IndexArtist: Decodable, Identifiable, Hashable {
    /// Normalized join key.
    let key: String
    /// Most common raw spelling, for display.
    let name: String
    /// Apple Music catalog artist id.
    let id: Int
    /// How many catalog songs are credited to this name.
    ///
    /// ADVISORY ONLY — do not branch on it. The nightly INCREMENTAL sync carries the table
    /// forward wholesale (`{ ...idx }` in `am-incremental-sync.mjs`), which preserves the
    /// irreplaceable name→id mapping but leaves this count as of the last backfill; only a full
    /// rebuild through `am-merge-catalog-ids.mjs` recomputes it against the new song set.
    let songs: Int?
    /// Other artist ids seen under this same name — compilation/feature credits that resolved to a
    /// different entity. `id` is the DOMINANT one (most songs); these are kept so nothing is lost.
    let alt: [Int]?

    /// The one normalization the join depends on. Must stay byte-identical to `norm()` in
    /// `scripts/backfill-artist-ids.mjs` and `scripts/am-merge-catalog-ids.mjs`.
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

/// A read-only playlist that ships inside a catalog source (e.g. an Apple Music
/// user playlist). Not a `Playlist` template — just an ordered list of song ids.
struct IndexPlaylist: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let songIds: [String]

    /// Equality stays synthesized (full contents — two snapshots of the same playlist with
    /// different membership must differ), but HASHING must not fold 26,821 member-id strings:
    /// `SourcePlaylist` is a `navigationDestination` value, so every NavigationPath diff
    /// re-hashed the whole membership. id + count discriminates as well as a hash needs to,
    /// and equal values still hash equal (they share both).
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(songIds.count)
    }
}

/// An `IndexPlaylist` tagged with the name of the source it came from (for the
/// "From your sources" section's per-row source badge). Hashable so it's a
/// `navigationDestination` value.
struct SourcePlaylist: Identifiable, Hashable {
    let playlist: IndexPlaylist
    let sourceName: String
    var id: String { playlist.id }
    var name: String { playlist.name }
    var songIds: [String] { playlist.songIds }
}

/// Read-only source playlists carry no membership/playback timestamps, so under
/// `CollectionSortOrder` they order by NAME for every option (the `updatedAt == 0` /
/// `lastPlayedAt == nil` neutral defaults collapse Recently-played + Last-updated to the
/// name tie-break) — the same comparator the editable collections use.
extension SourcePlaylist: CollectionSortable {
    var updatedAt: Double { 0 }
    var lastPlayedAt: Double? { nil }
}

struct Manifest: Decodable {
    let source: String?
    let generatedAt: String?
    let sourceName: String?
    let counts: Counts?
}

struct Counts: Decodable {
    let albums: Int?
    let songs: Int?
}

struct ArtSource: Decodable, Hashable {
    let type: String        // "cdn" | "remote"
    let url: String
    let cors: Bool?
}

/// One detected audio segment for an album (audio-analysis ground truth).
struct AudioTrack: Decodable, Hashable {
    let trackNumber: Int?
    let startMs: Int?
    let endMs: Int?
    let durationMs: Int?
    let bpm: Double?
    let key: String?
    let camelot: String?
    let keyStrength: Double?
}

struct IndexAlbum: Decodable, Identifiable, Hashable {
    let id: String
    let artist: String
    let name: String
    let coverArt: String?
    let coverArtSources: [ArtSource]?
    let genre: String?
    let year: Int?
    let country: String?
    let trackList: [String]
    let fileType: String?
    let audioTracks: [AudioTrack]?
    let audioDurationSec: Double?
    /// Apple Music album store id (the iTunes `collectionId`) — the SUPERSEDE join key
    /// that lets a real indexed album cleanly replace a provisional Discover album with
    /// the same catalog identity (mirrors `IndexSong.appleMusicId`). OPTIONAL: absent on
    /// every existing indexed album, and the album indexers emit it only where an iTunes
    /// collectionId is resolvable. A bare numeric string when present.
    let appleMusicId: String?

    /// Canonical "Sharing" deep-links (F3), backfilled by the streaming-links pipeline.
    /// `appleMusicUrl` is derived directly from `appleMusicId`
    /// (`https://music.apple.com/album/<id>`); `spotifyUrl` / `youtubeUrl` come from the
    /// headless-browser resolver (`scripts/resolve-streaming-links.mjs`). All optional —
    /// absent until stamped. The inline `= nil` defaults keep the synthesized memberwise
    /// init source-compatible for `applying(_:)` + `OnlineSearchModel`, while the `Optional`
    /// type keeps decoding tolerant of the (many) index rows that lack them.
    var appleMusicUrl: String? = nil
    var spotifyUrl: String? = nil
    var youtubeUrl: String? = nil

    var hasAudioAnalysis: Bool { !(audioTracks ?? []).isEmpty }

    /// Ordered cover-art candidates: self-hosted CDN thumbnails first (fast,
    /// cacheable), then any absolute remote (iTunes) cover as a backup.
    var artCandidates: [URL] {
        var out: [URL] = []
        for s in coverArtSources ?? [] {
            if let u = Config.artURL(s.url) { out.append(u) }
        }
        if let c = coverArt, let u = Config.artURL(c) { out.append(u) }
        return out
    }
}

/// A vinyl song's position inside its side, as the index writes it (`pointer.startMs`/`endMs`).
/// DISPLAY-ONLY: it feeds `CollectionCatalog.knownLengthMs`, so playlist totals can count a record
/// song whose album track list does not line up with its audio segments. Playback, skip timing, DJ
/// mode and `SetlistTrack.lengthMs` never read it. Decoding never throws: a missing, null or
/// malformed value (wrong type, not an object, non-finite or absurd number) yields nil fields, so a
/// bad pointer can never fail the song's decode.
struct SongPointer: Decodable, Hashable {
    let startMs: Int?
    let endMs: Int?

    /// The length the pointer describes, only when both ends are present and end > start.
    var lengthMs: Int? {
        guard let startMs, let endMs, endMs > startMs else { return nil }
        return endMs - startMs
    }

    private enum CodingKeys: String, CodingKey { case startMs, endMs }

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        startMs = Self.millis(c, .startMs)
        endMs = Self.millis(c, .endMs)
    }

    private static func millis(_ c: KeyedDecodingContainer<CodingKeys>?, _ key: CodingKeys) -> Int? {
        guard let c else { return nil }
        if let whole = try? c.decodeIfPresent(Int.self, forKey: key) { return whole }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key), d.isFinite, abs(d) < 1e12 {
            return Int(d.rounded())
        }
        return nil
    }
}

struct IndexSong: Decodable, Identifiable, Hashable {
    let id: String
    let albumId: String?
    let artist: String
    let name: String
    let trackNumber: Int?
    let year: Int?
    let sentimentKeywords: [String]?
    let explicit: Bool?
    let bpm: Double?
    let key: String?
    let camelot: String?
    let length: Int?        // milliseconds
    let fileType: String?
    let lyricsStatus: String?   // "found" | "notfound" | "error"
    /// Apple Music catalog store id ("adam id") the indexer resolved via the public
    /// iTunes Search API (`trackId`), written onto "Apple Music (Local)" songs by
    /// `scripts/resolve-apple-music-catalog.mjs`. A bare numeric string (e.g.
    /// "944459436"); absent when unresolved. Treated as a *candidate* catalog id the
    /// streaming provider must verify with a real MusicKit fetch before use — see
    /// `AppleMusicProvider.resolve(_:)`.
    let appleMusicId: String?

    /// Canonical "Sharing" deep-links (F3), backfilled by the streaming-links pipeline.
    /// `appleMusicUrl` is derived directly from `appleMusicId`
    /// (`https://music.apple.com/song/<id>`); `spotifyUrl` / `youtubeUrl` come from the
    /// headless-browser resolver (`scripts/resolve-streaming-links.mjs`). All optional —
    /// absent until stamped. The inline `= nil` defaults keep the synthesized memberwise
    /// init source-compatible for `applying(_:)` + `OnlineSearchModel`, while the `Optional`
    /// type keeps decoding tolerant of the (many) index rows that lack them.
    var appleMusicUrl: String? = nil
    var spotifyUrl: String? = nil
    var youtubeUrl: String? = nil

    /// Variant catalog ids resolved by `scripts/resolve-explicit-variants.mjs`. The primary
    /// `appleMusicId` is the user's cut and is never rewritten; these are the sibling
    /// EDITIONS of the same recording (explicit / clean), ADD-only in the index. Optional +
    /// inline `= nil`: decode-tolerant of the (many) rows that lack them, and keeps the
    /// synthesized memberwise init source-compatible for `applying(_:)`.
    var appleMusicIdExplicit: String? = nil
    var appleMusicIdClean: String? = nil

    /// Epoch milliseconds the track was added to the source library ("Date Added" in
    /// the Apple Music library, emitted by `index-apple-music.mjs`). Powers the
    /// "Recently added" virtual playlist's ranking of catalog (Apple-Music-library)
    /// songs alongside the client-side in-app add stores. Optional with an inline
    /// default so it stays decode-tolerant of the (many) index rows that predate it
    /// and keeps the synthesized memberwise init source-compatible for `applying(_:)`.
    var dateAdded: Double? = nil

    /// The song's position inside its vinyl side (`pointer.startMs`/`endMs`). DISPLAY-ONLY — read
    /// by `CollectionCatalog.knownLengthMs` for totals, never by playback (see `SongPointer`).
    /// Optional with a nil default, so decode-tolerant and every existing memberwise call still compiles.
    var pointer: SongPointer? = nil
    /// Set ONLY on a play-time projection, never in index.json: the row is locked by a clean-only run
    /// with no variant, so its edition was decided by the clean-only rule. The global "prefer
    /// explicit" preference must not stream the explicit cut for it (`AppleMusicProvider.resolve`).
    var editionLocked: Bool? = nil

    /// A minimal `IndexSong` carrying only the fields the playback engine needs (id +
    /// title + artist). `IndexSong` is Decodable-only (no memberwise init), so — like
    /// `AppleMusicCatalog.indexSong` — we build it by decoding a JSON object. Used when a
    /// caller (the row ▶) has only `(id, title, artist)` and must hand a song to the
    /// coordinator; the coordinator's provider chain + source map key off the id alone.
    /// The EDITION fields ride along too (`explicit` / `appleMusicIdExplicit` /
    /// `appleMusicIdClean`). They are what `appleMusicId(for:)` — and therefore the whole
    /// prefer-explicit substitution — reads: a stub that dropped them made
    /// `AppleMusicProvider.streamCandidates` produce ONLY the primary (clean) id no matter
    /// what the user preferred, so every ordinary ▶ streamed the clean cut with correct
    /// index data and the toggle ON. Optional + defaulted, so every existing call site keeps
    /// compiling and keeps its exact behaviour.
    static func minimal(id: String, name: String, artist: String, appleMusicId: String? = nil,
                        explicit: Bool? = nil, appleMusicIdExplicit: String? = nil,
                        appleMusicIdClean: String? = nil) -> IndexSong {
        var obj: [String: Any] = ["id": id, "name": name, "artist": artist]
        if let appleMusicId { obj["appleMusicId"] = appleMusicId }
        if let explicit { obj["explicit"] = explicit }
        if let appleMusicIdExplicit { obj["appleMusicIdExplicit"] = appleMusicIdExplicit }
        if let appleMusicIdClean { obj["appleMusicIdClean"] = appleMusicIdClean }
        // Force-unwrap is safe: these three scalar fields always encode + decode (the rest
        // of IndexSong's fields are all optional). A failure would be a programmer error.
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(IndexSong.self, from: data)
    }
}

extension IndexSong {
    /// The catalog id for a specific EDITION of this song. Falls back to the primary id
    /// when the primary is ALREADY that edition (per the `explicit` flag); nil when the
    /// edition is unknown/unresolved. Never invents an id.
    func appleMusicId(for variant: SongVariant) -> String? {
        switch variant {
        case .clean:    return appleMusicIdClean    ?? (explicit == false ? appleMusicId : nil)
        case .explicit: return appleMusicIdExplicit ?? (explicit == true  ? appleMusicId : nil)
        }
    }
}
