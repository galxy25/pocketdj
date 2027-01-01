import Foundation
import Observation

/// PROVISIONAL catalog entries for IMPORTED collections — the cross-USER half of the
/// eventual-consistency doctrine (DiscoverAddsStore is the cross-DEVICE half): when a
/// playlist/pocket zip from another profile references songs outside this device's
/// enabled sources, the import materializes them as first-class catalog citizens
/// IMMEDIATELY (browsable, addable, playable/burnable/stemmable — the global rips
/// manifest + stems + analysis artifacts key on the song id, which travels verbatim).
///
/// SUPERSEDE DOCTRINE (R10 — deliberately different from DiscoverAddsStore):
///   • Exact-id: when the user later enables the source that carries an imported id,
///     `AppModel.merge` (first-wins, provisional sources appended LAST) shadows the
///     provisional entry for free — the entry is KEPT, not pruned, so un-ticking that
///     source later restores the durable fallback instead of orphaning the playlist.
///   • appleMusicId remap: ONLY for `amrec_`-shaped ids (Discover ad-hoc captures,
///     whose ids are per-device); a catalog `sng_` id keeps its exact identity — the
///     imported id's manifest entry is the specific recording user A shared (rip +
///     stems + beat grid), and remapping onto a local un-ripped twin would silently
///     swap the audio (the tight-matching doctrine).
///
/// Persists to Application Support `pocketdj-imported-songs.json` (the PlayStatsStore
/// durable-JSON pattern) and syncs through CloudSyncService under its OWN doc key
/// ("imported-songs" — never a schema change to the discover-adds doc: an older app
/// version failing to decode a widened doc would LWW-push an empty one).
@MainActor
@Observable
final class ImportedSongsStore {

    /// The synthetic source's name (song source tags + the Browse source filter).
    nonisolated static let sourceName = "Imported"

    struct SongEntry: Codable, Equatable, Identifiable {
        var songId: String
        var title: String
        var artist: String
        var albumId: String?
        var album: String?
        var artworkUrl: String?
        var durationMs: Int?
        var bpm: Double?
        var key: String?
        var camelot: String?
        var year: Int?
        var appleMusicId: String?
        var addedAtMs: Double
        var id: String { songId }
    }

    struct AlbumEntry: Codable, Equatable, Identifiable {
        var albumId: String
        var name: String
        var artist: String
        var trackIds: [String]
        var artworkUrl: String?
        var genre: String?
        var year: Int?
        var addedAtMs: Double
        var id: String { albumId }
    }

    /// On-disk shape, which is also the synced shape (`ImportedSongsSyncMerge` reads the same keys).
    /// `tombstones` is `kind → id → ms` (kind "songs"); nil on documents written before it existed.
    private struct Document: Codable {
        var schemaVersion: Int = 1
        var songs: [SongEntry] = []
        var albums: [AlbumEntry] = []
        var tombstones: [String: [String: Double]]? = nil
    }

    private(set) var songs: [SongEntry] = []
    private(set) var albums: [AlbumEntry] = []
    /// Removal times for songs the user (or a supersede) removed, so a peer's stale copy cannot bring
    /// them back. Kept in the document; merged by `ImportedSongsSyncMerge`.
    private(set) var syncTombstones: [String: [String: Double]] = [:]
    /// Fired with the ids a PEER removed (applied from a sync pull), so the live catalog ejects them.
    @ObservationIgnored var onPeerRemoved: (([String]) -> Void)?
    @ObservationIgnored private let fileURL: URL
    /// The on-disk document CloudSyncService syncs (same-URL doctrine as the other stores).
    var syncFileURL: URL { fileURL }
    /// Fired with each batch of NEW entries (local import or cloud pull) — the app wires
    /// this to `AppModel.injectImported` so the live catalog updates without a reload.
    @ObservationIgnored var onAdded: ((_ songs: [IndexSong], _ albums: [IndexAlbum]) -> Void)?
    /// Fired ONLY from the USER import path (`add`), NEVER from `reloadFromDisk` (cloud pull),
    /// with the item(s) to log as `.catalogAdd` in the History activity timeline — one entry per
    /// fresh ALBUM plus one per fresh LOOSE song (a song not covered by a fresh album), so an
    /// album import reads as a single "Added <album>" row rather than N track rows. Wired in
    /// PocketDJApp to `CollectionActivityStore.record(kind: .catalogAdd)`.
    @ObservationIgnored var onUserCatalogAdd: (([(id: String, title: String)]) -> Void)?

    init(fileURL: URL = ImportedSongsStore.defaultURL()) {
        self.fileURL = fileURL
        let doc = Self.decode(fileURL)
        songs = doc.songs
        albums = doc.albums
        syncTombstones = doc.tombstones ?? [:]
    }

    nonisolated static func defaultURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-imported-songs.json")
    }

    /// Under UI tests use an isolated, freshly-cleared file (the ProfileStore.launchURL idiom).
    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-imported-songs.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    private nonisolated static func decode(_ url: URL) -> Document {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(Document.self, from: data) else { return Document() }
        return doc
    }

    /// Record an import batch (idempotent per id) and hand the NEW rows to the live
    /// catalog in one shot (a playlist import may carry hundreds — one rebuild, not N).
    func add(songs incoming: [SongEntry], albums newAlbums: [AlbumEntry] = []) {
        let songIds = Set(songs.map(\.songId))
        let albumIds = Set(albums.map(\.albumId))
        // A song removed earlier carries a tombstone: a re-import is stamped NOW (past the tombstone), so
        // the merge keeps it instead of treating it as the removed copy.
        let nowMs = Date().timeIntervalSince1970 * 1000
        let newSongs = incoming.map { e -> SongEntry in
            var e = e
            e.addedAtMs = ImportedSongsSyncMerge.stamp(
                addedAtMs: e.addedAtMs, tombstoneMs: syncTombstones[Self.songsKind]?[e.songId], nowMs: nowMs)
            return e
        }
        let freshSongs = newSongs.filter { !songIds.contains($0.songId) }
        let freshAlbums = newAlbums.filter { !albumIds.contains($0.albumId) }
        guard !freshSongs.isEmpty || !freshAlbums.isEmpty else { return }
        songs.append(contentsOf: freshSongs)
        albums.append(contentsOf: freshAlbums)
        save()
        onAdded?(freshSongs.map(Self.indexSong), freshAlbums.map(Self.indexAlbum))
        // History catalog-add log, at gesture granularity: one row per fresh album, plus one per
        // fresh LOOSE song (not covered by a fresh album) so an album import isn't N track rows.
        let freshAlbumIds = Set(freshAlbums.map(\.albumId))
        var catalogAdds: [(id: String, title: String)] = freshAlbums.map { ($0.albumId, $0.name) }
        catalogAdds += freshSongs
            .filter { $0.albumId == nil || !freshAlbumIds.contains($0.albumId!) }
            .map { ($0.songId, $0.title) }
        if !catalogAdds.isEmpty { onUserCatalogAdd?(catalogAdds) }
    }

    /// USER "Remove from Library" for an imported SONG — DISTINCT from the supersede
    /// `remove(songIds:)` below. Drops the entry and returns its (id, title) so the app can eject it
    /// from the live catalog AND log a `.catalogRemove` History event. Idempotent.
    @discardableResult
    func userRemove(songId: String) -> (id: String, title: String)? {
        guard let e = songs.first(where: { $0.songId == songId }) else { return nil }
        songs.removeAll { $0.songId == songId }
        recordTombstones([songId])
        save()
        return (e.songId, e.title)
    }

    /// Drop remapped entries (amrec_ supersede only — see the header doctrine).
    func remove(songIds ids: [String]) {
        guard !ids.isEmpty else { return }
        let gone = Set(ids)
        songs.removeAll { gone.contains($0.songId) }
        recordTombstones(ids)
        save()
    }

    /// Wipe every provisional entry and delete the on-disk document (file-not-found
    /// swallowed like the rest of this store) — the @Observable arrays reset to empty
    /// so the catalog/UI drops the Imported source immediately.
    func clear() {
        songs = []
        albums = []
        syncTombstones = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static let songsKind = "songs"

    /// Remember that these song ids were removed (stamped now), so the merge does not resurrect them.
    private func recordTombstones(_ ids: [String]) {
        let now = Date().timeIntervalSince1970 * 1000
        for id in ids {
            syncTombstones[Self.songsKind, default: [:]][id] = max(syncTombstones[Self.songsKind]?[id] ?? 0, now)
        }
    }

    /// Put MERGED bytes (from `ImportedSongsSyncMerge`) into the live store and onto disk. Called by the
    /// sync engine; fires `onAdded` for new entries and `onPeerRemoved` for entries a peer removed.
    @discardableResult
    func applyMergedDocument(_ data: Data) -> Bool {
        guard let doc = try? JSONDecoder().decode(Document.self, from: data) else { return false }
        let beforeSongIds = Set(songs.map(\.songId))
        let beforeAlbumIds = Set(albums.map(\.albumId))
        songs = doc.songs
        albums = doc.albums
        syncTombstones = doc.tombstones ?? [:]
        // The callbacks run even when the write fails: the in-memory catalog already holds the merged songs, so the live
        // catalog must follow them now, not on a later relaunch. The result still reports the write.
        let saved = save()
        let afterSongIds = Set(songs.map(\.songId))
        let freshSongs = songs.filter { !beforeSongIds.contains($0.songId) }
        let freshAlbums = albums.filter { !beforeAlbumIds.contains($0.albumId) }
        if !freshSongs.isEmpty || !freshAlbums.isEmpty {
            onAdded?(freshSongs.map(Self.indexSong), freshAlbums.map(Self.indexAlbum))
        }
        let peerRemoved = beforeSongIds.subtracting(afterSongIds)
        if !peerRemoved.isEmpty { onPeerRemoved?(Array(peerRemoved).sorted()) }
        return saved
    }

    /// Re-decode after CloudSyncService pulled a newer copy, surfacing NEW entries
    /// through `onAdded` so the live catalog follows the pull.
    func reloadFromDisk() {
        let beforeSongs = Set(songs.map(\.songId))
        let beforeAlbums = Set(albums.map(\.albumId))
        let doc = Self.decode(fileURL)
        songs = doc.songs
        albums = doc.albums
        syncTombstones = doc.tombstones ?? [:]
        let freshSongs = songs.filter { !beforeSongs.contains($0.songId) }
        let freshAlbums = albums.filter { !beforeAlbums.contains($0.albumId) }
        if !freshSongs.isEmpty || !freshAlbums.isEmpty {
            onAdded?(freshSongs.map(Self.indexSong), freshAlbums.map(Self.indexAlbum))
        }
    }

    // MARK: - Catalog synthesis (pure)

    /// Entry → catalog row (`IndexSong` is Decodable-only — the `IndexSong.minimal` idiom).
    nonisolated static func indexSong(_ e: SongEntry) -> IndexSong {
        var obj: [String: Any] = ["id": e.songId, "name": e.title, "artist": e.artist]
        if let v = e.albumId { obj["albumId"] = v }
        if let v = e.durationMs { obj["length"] = v }
        if let v = e.bpm { obj["bpm"] = v }
        if let v = e.key { obj["key"] = v }
        if let v = e.camelot { obj["camelot"] = v }
        if let v = e.year { obj["year"] = v }
        if let v = e.appleMusicId { obj["appleMusicId"] = v }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(IndexSong.self, from: data)
    }

    /// Album entry → catalog album (same decode idiom; `coverArt` takes the absolute
    /// artwork URL — `IndexAlbum.artCandidates` handles absolute URLs).
    nonisolated static func indexAlbum(_ e: AlbumEntry) -> IndexAlbum {
        var obj: [String: Any] = ["id": e.albumId, "name": e.name, "artist": e.artist,
                                  "trackList": e.trackIds]
        if let v = e.artworkUrl { obj["coverArt"] = v }
        if let v = e.genre { obj["genre"] = v }
        if let v = e.year { obj["year"] = v }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(IndexAlbum.self, from: data)
    }

    /// The synthetic SOURCE the multi-source catalog merge consumes — appended AFTER
    /// every real source (and after Discover), so real entries shadow provisionals by
    /// merge order alone (the exact-id supersede that never deletes).
    nonisolated static func syntheticIndex(songs: [SongEntry], albums: [AlbumEntry]) -> IndexJSON {
        IndexJSON(manifest: Manifest(source: "imported-songs", generatedAt: nil,
                                     sourceName: sourceName, counts: nil),
                  albums: albums.map(indexAlbum), songs: songs.map(indexSong), playlists: nil)
    }

    /// The amrec_-ONLY remap split (pure): an imported ad-hoc capture whose Apple Music
    /// id is claimed by an INDEXED song yields to it (per-device amrec_ ids have no
    /// durable manifest identity worth preserving); everything else keeps its exact id.
    /// Returns the (provisional → indexed) pairs for the collections remap.
    nonisolated static func supersedePairs(_ entries: [SongEntry],
                                           indexedByAppleMusicId: [String: String]) -> [(from: String, to: String)] {
        entries.compactMap { e in
            guard e.songId.hasPrefix("amrec_"),
                  let am = e.appleMusicId,
                  let indexedId = indexedByAppleMusicId[am],
                  indexedId != e.songId else { return nil }
            return (from: e.songId, to: indexedId)
        }
    }

    @discardableResult
    private func save() -> Bool {
        let doc = Document(songs: songs, albums: albums,
                           tombstones: syncTombstones.isEmpty ? nil : syncTombstones)
        guard let data = try? JSONEncoder().encode(doc) else { return false }
        do { try data.write(to: fileURL, options: .atomic); return true } catch { return false }
    }
}
