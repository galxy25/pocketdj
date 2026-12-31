import Foundation

/// One LOADABLE deck candidate — a song that is actually present on disk as a BURNED file
/// (so a deck's AVAudioFile can open it), or — in streaming mode — one the deck can STREAM
/// (ripped, not yet downloaded; see `MixResolver.streamable`). Notes/text/un-burned songs never become a
/// MixLoadable (the resolver drops them — "degrade gracefully"). Snapshot metadata is inlined so
/// the picker row reads standalone, exactly like a setlist freezes its tracks.
struct MixLoadable: Identifiable, Hashable {
    let songId: String
    let title: String
    let artist: String
    let bpm: Double?
    let camelot: String?
    let key: String?
    let albumId: String?
    let lengthMs: Int?      // song length (ms) — bounds an analog shared-album fallback to its slice
    var id: String { songId }
}

/// Resolves a chosen `MixSource` into the ordered list of LOADABLE `MixLoadable`s. @MainActor —
/// it reads the `@Observable` stores. A plain value type (no state); the Mix loader sheet builds
/// one per call from the env stores.
@MainActor
struct MixResolver {
    let app: AppModel
    let collections: CollectionsStore
    let burns: BurnStore
    /// Studio store — resolves PERFORMANCE ITEMS (`smp_`/`lp_`/`ptn_`/`tk_`), which have no
    /// BurnStore file, into loadable decks with their on-device beat grid + detected key.
    let studio: StudioStore
    /// STREAMING MODE seam (`MixEngine.canStream`): a ripped-but-not-burned song is loadable
    /// too — the deck streams it while it downloads. nil ⇒ on-disk only (the pre-streaming rule).
    var streamable: ((String) -> Bool)? = nil

    /// Ordered LOADABLE items for a deck source. Pocket → DAG-resolved song ids; playlist →
    /// catalog-resolved song ids (albums/pockets expanded, same walk playback already uses —
    /// task #61: no materialization into a pocket/setlist needed); setlist → frozen tracks
    /// (snapshot metadata). Keeps ONLY ids whose burned file (or studio file) exists on disk
    /// (drops notes/text/un-burned). Deduped by songId, first-seen wins.
    func loadables(for source: MixSource) -> [MixLoadable] {
        switch source {
        // "Black artists only" on the crate's own collection drops non-black songs (BlackOnly).
        // A CLEAN-ONLY crate loads the same ids its downloader fetches (`ripIds`): an explicit song with a clean
        // cut is its `<base>_clean` id, and an explicit song without one drops out. Other crates are unchanged.
        // Both start from `playableIds` (studio and profile rows KEPT, as before); ripIds would drop them.
        case .pocket(let id):
            let pl = collections.pocket(id)
            return loadables(songIds: crateLoadIds(collections.playableIds(forPocket: id),
                                                   black: pl?.blackOnly == true, clean: pl?.cleanOnly == true))
        case .playlist(let id):
            let pl = collections.playlist(id)
            return loadables(songIds: crateLoadIds(collections.playableIds(forPlaylist: id),
                                                   black: pl?.blackOnly == true, clean: pl?.cleanOnly == true))
        case .setlist(let id):
            // Black artists only (session switch, or the take's parent playlist flag): refused songs never load.
            let rows = setlistLoadables(id)
            // The filter reads the BASE song (a clean-only take row's id is `<base>_clean`).
            let keep = Set(collections.blackOnlyFiltered(rows.map { SongVariant.baseId($0.songId) },
                                                         on: collections.isCollectionBlack(id)))
            return rows.filter { keep.contains(SongVariant.baseId($0.songId)) }
        }
    }

    /// A crate's load ids: Black-only filter first, then (clean-only) each explicit song's clean
    /// variant or drop. Same order as `CollectionsStore.ripIds`, but studio and profile rows survive.
    /// Internal (not private) so the id rules are testable without audio fixtures.
    func crateLoadIds(_ ids: [String], black: Bool, clean: Bool) -> [String] {
        let kept = collections.blackOnlyFiltered(ids, on: black)
        return clean ? CleanOnly.ripIds(ids: kept, songsById: app.songsById) : kept
    }

    /// A pocket (or any ordered id list): resolve each id against the catalog (or the studio store
    /// for a performance item), keep loadables.
    /// The deck-loadable subset of arbitrary song ids, in order (a Pocket Wheel Mix run, W7).
    func loadables(forSongIds ids: [String]) -> [MixLoadable] {
        // Black artists only (session switch; a Wheel run has no crate flag): refused songs never load.
        // The filter reads the BASE song: a `<base>_clean` id is not in the catalog on its own.
        let keep = Set(collections.blackOnlyFiltered(ids.map { SongVariant.baseId($0) }, on: false))
        return loadables(songIds: ids).filter { keep.contains(SongVariant.baseId($0.songId)) }
    }

    private func loadables(songIds: [String]) -> [MixLoadable] {
        var seen = Set<String>()
        return songIds.compactMap { id -> MixLoadable? in
            guard seen.insert(id).inserted else { return nil }
            if StudioFactory.isStudioId(id) { return studioLoadable(id) }
            if ProfileSourceStore.isProfileSongId(id) { return profileLoadable(id) }
            // A variant id (`<base>_clean`) loads its OWN file and metadata comes from the base song.
            guard let song = app.songsById[SongVariant.baseId(id)], isLoadable(id) else { return nil }
            return MixLoadable(songId: id, title: song.name, artist: song.artist,
                               bpm: song.bpm, camelot: song.camelot, key: song.key, albumId: song.albumId,
                               lengthMs: song.length)
        }
    }

    /// A performance item → a MixLoadable carrying its bpm (constant beat grid) + detected key
    /// (Camelot, for glide). Loadable iff its local audio resolves; artist is the user's PocketDJ
    /// name (`collections.studioArtist`).
    private func studioLoadable(_ id: String) -> MixLoadable? {
        guard let h = studio.localURLForPlayback(id: id) else { return nil }
        h.release?()   // existence check only — the deck re-acquires a held handle when it loads
        guard let info = studio.displayInfo(forStudioId: id) else { return nil }
        return MixLoadable(songId: id, title: info.title, artist: collections.studioArtist,
                           bpm: info.bpm, camelot: studio.camelot(forStudioId: id),
                           key: nil, albumId: nil, lengthMs: info.lengthMs)
    }

    /// A "Pocket DJ" profile item → a MixLoadable from its catalog row, loadable iff its ORIGINAL
    /// asset is on THIS device. `pdj_` items ARE full `songsById` citizens (injectProfileItem), so
    /// this reads them like a catalog song — no BurnStore file, no studio seam.
    private func profileLoadable(_ id: String) -> MixLoadable? {
        guard app.profileSource?.hasLocalAsset(id) == true, let song = app.songsById[id] else { return nil }
        return MixLoadable(songId: id, title: song.name, artist: song.artist,
                           bpm: song.bpm, camelot: song.camelot, key: song.key, albumId: song.albumId,
                           lengthMs: song.length)
    }

    /// A setlist: iterate FROZEN tracks in order (snapshots carry artist/name/bpm/camelot),
    /// skipping text cues + blanks, keeping loadables. Falls back to the catalog for albumId +
    /// key (snapshots don't store them) and any field the snapshot left nil.
    private func setlistLoadables(_ setlistId: String) -> [MixLoadable] {
        guard let setlist = collections.setlist(setlistId) else { return [] }
        var seen = Set<String>()
        // A clean-only take (parent flag, or a variant already saved): plain catalog tracks map through the
        // CleanOnly rules, so a take saved before the flag loads its clean file too.
        let ride = CleanOnly.takeRide(setlist.tracks, clean: collections.isTakeCleanOnly(setlist),
                                      songsById: app.songsById)
        return setlist.tracks.compactMap { t -> MixLoadable? in
            // The ride decides the row's edition (one helper, shared with the Now Playing hand-off).
            guard case .play(let variant) = ride.edition(for: t) else { return nil }
            // A variant row loads its `<base>_clean` file, as ripIds does.
            let playId = variant.map { SongVariant.variantId(t.songId, $0) } ?? t.songId
            guard t.isText != true, !t.songId.isEmpty, seen.insert(playId).inserted else { return nil }
            if StudioFactory.isStudioId(t.songId) {
                // Frozen studio track: prefer its live studio resolution; fall back to the snapshot
                // camelot/bpm if the item was deleted but the snapshot survives.
                if let l = studioLoadable(t.songId) { return l }
                return nil
            }
            if ProfileSourceStore.isProfileSongId(t.songId) { return profileLoadable(t.songId) }
            guard isLoadable(playId) else { return nil }
            let song = app.songsById[t.songId]
            return MixLoadable(songId: playId,
                               title: t.name.isEmpty ? (song?.name ?? t.songId) : t.name,
                               artist: t.artist.isEmpty ? (song?.artist ?? "") : t.artist,
                               bpm: t.bpm ?? song?.bpm,
                               camelot: t.camelot ?? song?.camelot,
                               key: song?.key,
                               albumId: song?.albumId,
                               lengthMs: t.lengthMs ?? song?.length)
        }
    }

    /// A song is loadable IFF its burned file exists on disk — or, in streaming mode, it can be
    /// streamed. Uses the NON-HOLDING existence check (`BurnStore.localURL`) so enumerating a long
    /// source never opens N security scopes — the deck re-acquires a HELD handle
    /// (`localURLForPlayback`) only when it actually loads.
    private func isLoadable(_ songId: String) -> Bool {
        burns.localURL(forSong: songId) != nil || streamable?(songId) == true
    }
}
