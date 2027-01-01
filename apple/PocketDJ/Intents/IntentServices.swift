import Foundation
import Observation
import AppIntents

/// A navigation request raised by an intent (e.g. a Spotlight "Open" action) for
/// RootView to consume: it switches to the Playlists section and pushes the item.
enum IntentRoute: Hashable {
    case playlist(String)
    case pocket(String)
    /// The Up Next collection button's extra targets (a running set's origin can be a
    /// frozen setlist, a catalog album/artist, or a read-only source playlist).
    case setlist(String)
    case album(String)
    case artist(String)
    case sourcePlaylist(String)
    /// Land on the Browser tab (the system.search intent parks the query separately
    /// on `pendingBrowseQuery` — BrowseView owns the search field's state).
    case browseSearch
    /// Land on a top-level tab. The wire names are the `pocketdj app open --tab` values
    /// (browser, history, playlists, mix, producer, jukebox, games, settings); RootView maps them.
    case section(String)
}

/// The bridge App Intents use to reach the LIVE app-scoped stores/engines.
///
/// The app's state objects (AppModel, CollectionsStore, SetlistPlayer, MixEngine, …)
/// are `@State` on `PocketDJApp` and travel only through the SwiftUI environment —
/// but intents run OUTSIDE the view hierarchy (Siri/Shortcuts/Spotlight, possibly a
/// background app launch with no scene). `PocketDJApp.init()` therefore registers one
/// instance of this class with `AppDependencyManager`, and every intent/entity query
/// resolves it via `@Dependency`. All intent OPERATIONS live here (thin, testable);
/// the intent structs themselves are adapters.
///
/// `@MainActor` (all wrapped stores are main-actor); a global-actor-isolated class is
/// implicitly Sendable, which `@Dependency` requires. `@Observable` so it travels the
/// SwiftUI environment and RootView can watch `pendingRoute`.
@MainActor
@Observable
final class IntentServices {
    let app: AppModel
    let settings: SettingsStore
    let collections: CollectionsStore
    let setlistPlayer: SetlistPlayer
    /// The folded DJ catalog (see `DJRequestResolver.Index`), rebuilt only when the catalog revision moves.
    var djCatalogCache: (revision: Int, index: DJRequestResolver.Index, dates: [String: Double])?
    /// Targets the Siri search fallback offered (see `djRememberOffered`); each is confirmed once before it plays.
    var djOffered: Set<String> = []
    let mix: MixEngine
    let burns: BurnStore
    let studio: StudioStore
    let rips: RipsStore
    /// Per-profile favorites (the ♥). The CarPlay scene runs OUTSIDE the SwiftUI environment
    /// (a separate `UIScene`), so it reaches the live store through this bridge — the same
    /// gateway CarPlay already uses for every other store. `CarPlayModel` toggles the current
    /// track's favorite here (its `onChanged` reaches Apple Music only for an owner install).
    let favorites: FavoritesStore
    /// The 👍/👎 log behind every recommendation surface. Reached through this bridge for the
    /// same reason `favorites` is: CarPlay is its own `UIScene` and App Intents run outside the
    /// SwiftUI environment entirely, so the widget/lock-screen/car controls need a way to the ONE
    /// live store rather than a second copy. Optional so a test host can build the bridge without
    /// the recommendation graph.
    var recFeedback: RecFeedbackStore?
    /// The FROZEN For You ranking. CarPlay's For You tab renders this snapshot verbatim — it never
    /// triggers a refresh, and that is deliberate: a refresh is two catalog sweeps (~96k rows each,
    /// once per collection), which is not something to start because a car connected. The phone owns
    /// the refresh (its tab task + the 4:20 schedule); the car reads the result.
    /// Optional so a test host can build the bridge without the recommendation graph.
    var forYouFeed: ForYouFeedStore?
    /// The Pocket Wheel's best-match glue (CarPlay "Pocket for now", "Play my pocket"). Weak: the
    /// app owns it; nil on hosts without the wheel graph.
    weak var pocketWheel: PocketWheelController?
    /// The New tile's content. Read-only from CarPlay for the same reason as `forYouFeed`: its
    /// fetches ride PLAY events and the one-shot seed, never a render — least of all a render in a
    /// moving car.
    var releaseFeed: ReleaseFeedService?
    /// Streaming accounts — CarPlay needs exactly one thing from it, the Apple Music library
    /// contributor that expands a New release into its tracks (`ReleaseStreaming.tracks`). nil ⇒
    /// the expansion falls through to the rip server's subscription-free proxy, which is the same
    /// degradation the phone takes.
    var streaming: StreamingStore?
    /// The Mix tab's collection download pipeline. An intent-started auto-mix must kick the same
    /// download run MixView's ▶/🔀 does (the mix may start before the Mix tab ever opened), so the
    /// bridge carries the ONE app-scoped downloader. Optional so a test host can build the bridge
    /// without it.
    var mixDownloader: CollectionMixDownloader?
    /// The jukebox host store — CarPlay's session-list → QR surface reads through the bridge
    /// (the car scene has no SwiftUI environment). Optional so a test host can skip it.
    var jukebox: JukeboxStore?
    /// Lazy streaming cover art (the `CoverImage` fallback lane). CarPlay's list rows reach it
    /// through the bridge for the standard reason — the car scene runs outside the SwiftUI
    /// environment — so the "Apple Music (Local)" catalog (which ships no `artCandidates`) still
    /// gets covers on the head unit. Memoized per album in the store, so the car can never
    /// re-resolve what the phone already did. Optional so a test host can skip it.
    var albumArtwork: AlbumArtworkStore?
    /// Async "Create pocket" builder — kept observable so UI can surface progress later.
    let pocketBuilder: PocketBuilderService

    /// Pending intent-driven navigation (Open Playlist/Pocket). RootView observes and
    /// consumes it (it owns the NavigationPath); set-then-clear, never queued.
    var pendingRoute: IntentRoute?

    /// Pending in-app search term ("Search PocketDJ for …" — the system.search
    /// intent). BrowseView observes and consumes it into its search field; paired
    /// with `pendingRoute == .browseSearch`, which lands the user on the Browser.
    var pendingBrowseQuery: String?

    /// Why a pending route could NOT be honoured (e.g. an album that is no longer in the
    /// catalog and can't be previewed either). RootView surfaces it and clears it.
    /// A navigation request must always produce a VISIBLE result — silently doing nothing
    /// is indistinguishable from the blank-screen bug it replaced.
    var routeMessage: String?

    /// The Siri song matcher's pre-normalized catalog (`IntentServices+Siri`), keyed by the
    /// catalog revision so a ~100k-row fold runs once per catalog, not once per request.
    struct SongMatchCache {
        let revision: Int
        let count: Int
        let rows: [IntentSongMatcher.Row]
    }
    @ObservationIgnored var songMatchCache: SongMatchCache?

    /// One-shot guard so `ensureReady()` kicks the rips-manifest refresh only once per
    /// process (RootView.task does the same on a windowed launch — both are idempotent).
    private var kickedManifestRefresh = false

    /// ONBOARDING VETO (R4): true while the zero-to-hero flow is unresolved. Siri/
    /// Shortcuts/CarPlay can cold-launch the app WITHOUT RootView (and its onboarding
    /// gate), and a playback intent writes the synced collections/session documents —
    /// which would break the fresh-install cloud-restore invariant. Mutating intents
    /// throw `.setupIncomplete` instead; wired in PocketDJApp to
    /// `{ !onboarding.isComplete }`. nil ⇒ never veto (tests).
    @ObservationIgnored var onboardingIncomplete: (() -> Bool)?

    func vetoDuringOnboarding() throws {
        if isOnboardingIncomplete { throw PocketDJIntentError.setupIncomplete }
    }

    /// An Auto-DJ start is refused while mixing together (SharePlay) — say WHY instead of
    /// reporting a mix that never started.
    func vetoDuringMixTogether() throws {
        if let why = mix.autoDJBlockedReason { throw PocketDJIntentError.mixTogetherActive(why) }
    }

    /// The same veto, as a QUESTION rather than a throw — for the one playback path that does not
    /// run through `playSongIds` and so cannot inherit its guard: a New-tile queue, whose ids are
    /// unowned `am:<storeID>` streams that `CollectionsStore.playNow` would drop on the floor (see
    /// `ReleaseStreaming`). It goes straight to the sequencer, so it has to ask.
    var isOnboardingIncomplete: Bool { onboardingIncomplete?() == true }

    /// Process-wide handle to the live bridge, for scene delegates that run OUTSIDE the SwiftUI
    /// environment and can't receive `.environment`-injected stores — specifically the CarPlay
    /// scene (a separate `UIScene`). Set once in `init` (there is one instance, built in
    /// `PocketDJApp.init`); mirrors the `TransferCoordinator.shared` escape hatch. Must not
    /// construct its own stores — that would silently fork a second catalog/mix graph.
    @MainActor static private(set) var shared: IntentServices?

    init(app: AppModel, settings: SettingsStore, collections: CollectionsStore,
         setlistPlayer: SetlistPlayer, mix: MixEngine, burns: BurnStore, studio: StudioStore,
         rips: RipsStore, favorites: FavoritesStore) {
        self.app = app
        self.settings = settings
        self.collections = collections
        self.setlistPlayer = setlistPlayer
        self.mix = mix
        self.burns = burns
        self.studio = studio
        self.rips = rips
        self.favorites = favorites
        self.pocketBuilder = PocketBuilderService(app: app, collections: collections)
        Self.shared = self
    }

    /// Make the catalog usable before an intent acts. Store cross-wiring happens in
    /// `PocketDJApp.init()` (so even a background intent launch is wired); this awaits
    /// the offline-first catalog load (disk cache seeds synchronously — fast after the
    /// first ever launch) and fires the rips-manifest refresh once.
    func ensureReady() async {
        if !kickedManifestRefresh {
            kickedManifestRefresh = true
            Task { await rips.refreshManifest() }
        }
        await app.loadIfNeeded()
    }

    /// Rehydrate the durable playback session on a scene that never runs `RootView` — in practice
    /// the CarPlay scene, which is its own `UIScene` and so never reaches the launch task where
    /// `restorePersistedSessionIfIdle()` normally lives (RootView).
    ///
    /// THE BUG THIS FIXES: plug the phone into the car after a force-quit and PocketDJ came up
    /// with an EMPTY deck — the set was still on disk, nothing had read it. Worse, before the
    /// companion fix in `SetlistPlayer.restore(from:)`, the CarPlay restore also WROTE the session
    /// file from a scene that had never pulled from iCloud, so connecting to the car could push a
    /// stale local session over a newer one from another device.
    ///
    /// Held, never auto-playing (the underlying restore's contract), so connecting to CarPlay
    /// never starts sound on its own — the driver taps ▶. Idempotent: no-op once a set is running,
    /// so it can be called on every scene connect. Vetoed during onboarding for the same reason
    /// every mutating intent is: a pre-setup device must not materialize synced documents.
    func restorePlaybackSessionIfIdle() {
        guard onboardingIncomplete?() != true else { return }
        setlistPlayer.restorePersistedSessionIfIdle()
    }

    // MARK: - Play playlist / pocket

    /// ▶/🔀 a playlist: snapshot into the reserved Now Playing setlist and start the
    /// app-scoped sequencer (the same path the detail views drive, minus navigation).
    /// Returns the playlist's display name for the spoken dialog.
    @discardableResult
    func playPlaylist(id: String, shuffle: Bool) async throws -> String {
        try await playPlaylist(id: id, shuffle: ShuffleMode(booleanLiteral: shuffle))
    }

    @discardableResult
    func playPlaylist(id: String, shuffle: ShuffleMode) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let playlist = collections.playlist(id) else { throw PocketDJIntentError.playlistNotFound }
        try requireBlackCreditsIfNeeded(collectionId: id)
        guard let set = collections.playNow(playlistId: id, shuffle: shuffle), !set.tracks.isEmpty else {
            throw PocketDJIntentError.emptyCollection(collections.playlist(id)?.name ?? "that playlist")
        }
        startNowPlaying(set)
        return playlist.name
    }

    /// ▶ ONE section of a playlist, in order, through the same gates as the whole playlist.
    func playPlaylistSection(id: String, section: String) async throws {
        try vetoDuringOnboarding()
        await ensureReady()
        guard collections.playlist(id) != nil else { throw PocketDJIntentError.playlistNotFound }
        guard !collections.sectionTracks(playlistId: id, section: section).isEmpty,
              let set = collections.playNow(playlistId: id, section: section), !set.tracks.isEmpty else {
            throw PocketDJIntentError.emptyCollection(section)
        }
        startNowPlaying(set)
    }

    /// Queue a playlist section after the running set. Returns how many songs were offered.
    func appendPlaylistSection(id: String, section: String) -> Int {
        let items = Self.items(collections.sectionTracks(playlistId: id, section: section))
        setlistPlayer.appendRunRows(items)
        return items.count
    }

    /// ▶/🔀 a pocket (DAG-resolved order). Returns the pocket's name for the dialog.
    @discardableResult
    func playPocket(id: String, shuffle: Bool) async throws -> String {
        try await playPocket(id: id, shuffle: ShuffleMode(booleanLiteral: shuffle))
    }

    @discardableResult
    func playPocket(id: String, shuffle: ShuffleMode) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let pocket = collections.pocket(id) else { throw PocketDJIntentError.pocketNotFound }
        try requireBlackCreditsIfNeeded(collectionId: id)
        guard let set = collections.playNow(pocketId: id, shuffle: shuffle), !set.tracks.isEmpty else {
            throw PocketDJIntentError.emptyCollection(pocket.name)
        }
        startNowPlaying(set)
        return pocket.name
    }

    /// A Black-only play (the collection's own flag) can't start while the credit list is not loaded: it would come back
    /// empty. Ask for the load and say so, instead of reporting an empty list. A no-op otherwise.
    private func requireBlackCreditsIfNeeded(collectionId: String) throws {
        // The collection's own flag only: a new queue never reads the session switch of the queue it replaces (np-filters R1).
        let blackOn = collections.isCollectionBlack(collectionId)
        guard blackOn, collections.blackBlind else { return }
        collections.blackCredits?.requestReloadIfNotLoaded()
        throw PocketDJIntentError.blackCreditsLoading
    }

    /// ▶/🔀 a SAVED set list (a take). Its rows keep their edition (variant and lock), its collection's clean-only
    /// and Black-only rules apply, and the take is the run's origin, so the rules follow songs added later.
    @discardableResult
    func playSetlist(id: String, shuffle: ShuffleMode) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let take = collections.setlist(id) else { throw PocketDJIntentError.emptyCollection("that set list") }
        try requireBlackCreditsIfNeeded(collectionId: id)
        let name = take.name ?? "Set list"
        // The take's rows, through the same ride every other take hand-off uses (clean-only and Black-only).
        let (ids, variants) = Self.takeRideIds(id, collections: collections, app: app)
        // A clean-only take locks every row; otherwise only rows the take stored as locked.
        let locked: Set<String> = collections.isTakeCleanOnly(take)
            ? Set(ids.map { SongVariant.baseId($0) })
            : Set(take.tracks.filter { $0.editionLocked == true }.map { SongVariant.baseId($0.songId) })
        guard let set = collections.playNow(songIds: ids, name: name, shuffle: shuffle, source: .setlist,
                                            originId: id, variants: variants, lockedSongIds: locked),
              !set.tracks.isEmpty else { throw PocketDJIntentError.emptyCollection(name) }
        startNowPlaying(set)
        return name
    }

    /// ▶ a single catalog song (the iOS 27 playAudio schema's song case): a
    /// one-track Now Playing setlist, so the transport/lock-screen behave exactly
    /// as for any other Now Playing set. Returns the title for dialogs.
    @discardableResult
    func playSong(id: String) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let song = app.songsById[id] else { throw PocketDJIntentError.songNotFound }
        guard let set = collections.playNow(songIds: [id], name: song.name, source: .browser), !set.tracks.isEmpty else {
            throw PocketDJIntentError.songNotFound
        }
        startNowPlaying(set)
        return song.name
    }

    /// ▶/🔀 an album: its tracks (in order, or shuffled) into the reserved Now Playing setlist.
    /// Mirrors AlbumDetailView.play (source: .album). Returns the album name for dialogs.
    @discardableResult
    func playAlbum(id: String, shuffle: Bool = false) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let album = app.albumsById[id] else { throw PocketDJIntentError.songNotFound }
        guard let set = collections.playNow(songIds: album.trackList, name: album.name,
                                            shuffle: ShuffleMode(booleanLiteral: shuffle), source: .album,
                                            originId: id),   // names it an album run: DJ Mode keeps its order
              !set.tracks.isEmpty else { throw PocketDJIntentError.emptyCollection(album.name) }
        startNowPlaying(set)
        return album.name
    }

    /// The intent / CarPlay door into the Pocket Wheel's best match. Returns the spoken caption.
    @discardableResult
    func playPocketForNow() async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let wheel = pocketWheel else { throw PocketDJIntentError.emptyCollection("your pocket") }
        let r = await wheel.refresh()
        guard await wheel.play(r.profile) else { throw PocketDJIntentError.noPocketFits }
        let name = r.profile.dominantCollectionId.flatMap { wheel.collectionName($0) }
        return [name, r.profile.caption].compactMap { $0 }.joined(separator: ", ")
    }

    /// One wheel moment (CarPlay "Pockets right now"): same veto + readiness as every play door.
    func playPocketMoment(_ key: PocketMomentKey) async throws {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let wheel = pocketWheel else { throw PocketDJIntentError.emptyCollection("your pocket") }
        guard await wheel.playMoment(key) else { throw PocketDJIntentError.noPocketFits }
    }

    /// ▶/🔀 an arbitrary list of song ids into the reserved Now Playing setlist — for collections
    /// that have NO stored setlist (e.g. an Apple Music / source playlist from the catalog). A
    /// fresh snapshot is built each call, so replaying picks up the source's current songs.
    ///
    /// `originId` names the collection the list CAME FROM (a catalog source playlist `pl_…`, a
    /// pocket, …) — forwarded to `playNow` so Play History stamps it as `originCollectionId`.
    /// Without it every CarPlay / menu play of a source playlist recorded no origin at all, and
    /// the Pocket Wheel could not colour the very collections it exists to show.
    @discardableResult
    func playSongIds(_ ids: [String], name: String, shuffle: Bool,
                     source: PlayHistoryStore.PlaySource, originId: String? = nil) async throws -> String {
        try await playSongIds(ids, name: name, shuffle: ShuffleMode(booleanLiteral: shuffle),
                              source: source, originId: originId)
    }

    @discardableResult
    func playSongIds(_ ids: [String], name: String, shuffle: ShuffleMode = .off,
                     source: PlayHistoryStore.PlaySource, originId: String? = nil) async throws -> String {
        try vetoDuringOnboarding()
        await ensureReady()
        guard let set = collections.playNow(songIds: ids, name: name, shuffle: shuffle, source: source,
                                            originId: originId),
              !set.tracks.isEmpty else { throw PocketDJIntentError.emptyCollection(name) }
        startNowPlaying(set)
        return name
    }

    /// ZERO-DEAD-AIR escape hatch for a Mix that can't fetch audio (the import server rejected
    /// this device's token / no server — the 2026-10-30 iPad stall, where Auto Mix took the
    /// audio session from a playing pocket and then aired silence): stop the auto-mix and play
    /// the crates' UNION in Now Playing, whose backends (Apple Music first) need no rip server.
    /// Returns the queued track count (0 ⇒ nothing resolvable; the mix is left alone).
    @discardableResult
    func playMixCratesInNowPlaying(_ sources: [MixSource], names: [String], shuffle: Bool = true) -> Int {
        var seen = Set<String>()
        var ids: [String] = []
        var variants: [String: SongVariant] = [:]
        // Rows that came from a clean-only collection are locked to their edition (`editionLocked`), in a union too.
        // The lock is stored on the row, so a union started again from its set view keeps it (SetlistDetailView).
        var locked = Set<String>()
        for src in sources {
            // A clean-only crate plays its `<base>_clean` edition for each explicit song (or drops
            // it), exactly as Mix and the rip do: the variant rides in `variants`, keyed by base id.
            let part: [String]
            let partVariants: [String: SongVariant]
            // ONE crate: the full list, unfiltered. The player applies this crate's own Black-only and clean-only
            // rules through its origin (np-filters S1). A UNION has no single origin, so each crate keeps its
            // own flags here (never the session chip) and its clean rows are locked per row.
            if sources.count == 1 {
                (part, partVariants) = Self.soloCrateIds(src, collections: collections)
            } else {
                switch src {
                case .pocket(let id):
                    let raw = collections.blackOnlyFiltered(collections.playableIds(forPocket: id),
                                                            on: collections.pocket(id)?.blackOnly == true, session: false)
                    (part, partVariants) = Self.cleanOnlyRide(raw, cleanOnly: collections.pocket(id)?.cleanOnly == true, app: app)
                case .playlist(let id):
                    let raw = collections.blackOnlyFiltered(collections.playableIds(forPlaylist: id),
                                                            on: collections.playlist(id)?.blackOnly == true, session: false)
                    (part, partVariants) = Self.cleanOnlyRide(raw, cleanOnly: collections.playlist(id)?.cleanOnly == true, app: app)
                case .setlist(let id):
                    (part, partVariants) = Self.takeRideIds(id, collections: collections, app: app)
                }
            }
            let cleanSource: Bool = {
                guard sources.count > 1 else { return false }
                switch src {
                case .pocket(let id), .playlist(let id), .setlist(let id): return collections.isCollectionCleanOnly(id)
                }
            }()
            for id in part where seen.insert(SongVariant.baseId(id)).inserted {
                ids.append(id)
                if let v = partVariants[id] { variants[id] = v }
                if cleanSource { locked.insert(SongVariant.baseId(id)) }
            }
        }
        guard !ids.isEmpty else { return 0 }
        let name = names.isEmpty ? "Mix crates" : names.joined(separator: " + ")
        // One crate keeps its origin (its clean-only and black-only flags then follow every row a listener adds).
        // A union has none: its clean-only rows are locked per row instead.
        let origin: String? = {
            guard sources.count == 1 else { return nil }
            switch sources[0] {
            case .pocket(let id), .playlist(let id), .setlist(let id): return id
            }
        }()
        guard let set = collections.playNow(songIds: ids, name: name, shuffle: ShuffleMode(booleanLiteral: shuffle), source: .mix,
                                            originId: origin, variants: variants, lockedSongIds: locked),
              !set.tracks.isEmpty else { return 0 }
        // ONE audio owner after the hand-off (review MUST 1+2):
        //  • the downloader's start-on-landing arm must die — otherwise the first song that
        //    lands once the token heals starts Auto-DJ over Now Playing (`cancel` disarms the
        //    continuation, stops the lanes and hides the bar);
        //  • hand-played decks (running without Auto-DJ) pause too, not just an auto-mix.
        mixDownloader?.cancel()
        // A system hand-off, not a DJ's gesture: mixing together, it silences THIS device only.
        if mix.autoMixing { mix.stopAutoMix() } else if mix.isRunning { mix.caused(.system) { mix.pauseBoth() } }
        DiagLog.shared.log("mixdl", "fallback → Now Playing: \(set.tracks.count) tracks from \(sources.count) crate(s)")
        startNowPlaying(set)
        return set.tracks.count
    }

    /// One crate handed over whole (np-filters S1): its full list in play order, with only the editions a take
    /// froze. No Black-only or clean-only rule is applied here; the player applies the crate's own rules.
    static func soloCrateIds(_ src: MixSource, collections: CollectionsStore) -> ([String], [String: SongVariant]) {
        switch src {
        case .pocket(let id): return (collections.playableIds(forPocket: id), [:])
        case .playlist(let id): return (collections.playableIds(forPlaylist: id), [:])
        case .setlist(let id):
            guard let take = collections.setlist(id) else { return ([], [:]) }
            var ids: [String] = []
            var variants: [String: SongVariant] = [:]
            for t in take.tracks where t.isText != true && !t.songId.isEmpty {
                ids.append(t.songId)
                if let v = t.songVariant { variants[t.songId] = v }
            }
            return (ids, variants)
        }
    }

    /// A take used as a crate: its playable base ids (black-only applied) with each row's edition. Frozen
    /// variants stay; a clean-only take maps its plain tracks through the CleanOnly rules, dropping the rest.
    static func takeRideIds(_ id: String, collections: CollectionsStore, app: AppModel) -> ([String], [String: SongVariant]) {
        guard let take = collections.setlist(id) else { return ([], [:]) }
        let ride = CleanOnly.takeRide(take.tracks, clean: collections.isTakeCleanOnly(take), songsById: app.songsById)
        var ids: [String] = []
        var variants: [String: SongVariant] = [:]
        for t in take.tracks where t.isText != true && !t.songId.isEmpty {
            // The ride decides the row's edition (one helper, shared with Mix loading).
            guard case .play(let v) = ride.edition(for: t) else { continue }
            ids.append(t.songId)
            if let v { variants[t.songId] = v }
        }
        return (collections.blackOnlyFiltered(ids, on: collections.isCollectionBlack(id), session: false), variants)
    }

    /// The clean-only ride for one crate's ids: base ids that survive, each with its clean variant.
    /// A crate that is not clean-only passes through untouched.
    static func cleanOnlyRide(_ ids: [String], cleanOnly: Bool, app: AppModel) -> ([String], [String: SongVariant]) {
        guard cleanOnly else { return (ids, [:]) }
        let r = CleanOnly.resolve(ids: ids, songsById: app.songsById)
        return (r.ids, r.variants)
    }

    /// Start the sequencer on the freshly-upserted Now Playing setlist — the same
    /// track→item mapping SetlistDetailView.playableItems does (text cues stripped).
    /// `perPlayMs` (NOT `shownMs`) is the player's boundary. `shownMs` is the totals-only figure
    /// (a vinyl side's known length, times repeats) and must never reach playback.
    static func items(_ tracks: [SetlistTrack]) -> [SetlistPlayer.Item] {
        tracks.filter { $0.isText != true && !$0.songId.isEmpty }
            .map { SetlistPlayer.Item(id: $0.songId, title: $0.name, artist: $0.artist,
                                      lengthMs: $0.perPlayMs, variant: $0.songVariant,
                                      editionLocked: $0.playsLocked) }
    }

    private func startNowPlaying(_ set: Setlist) {
        setlistPlayer.play(Self.items(set.tracks), sourceSetlistId: nowPlayingSetlistId,
                           shuffleMode: collections.nowPlayingShuffleMode)
    }

    // MARK: - Auto-mix

    /// Start an Auto-DJ mix from a pocket, playlist, or setlist — the same path as MixView's
    /// ▶/🔀 (resolver → AutoMixItems → engine), including the Settings pushes MixView
    /// does on tab-open (an intent may start a mix before the Mix tab ever opened).
    /// Returns (display name, loadable track count) for the dialog.
    @discardableResult
    func startAutoMix(source: MixSource, shuffle: Bool,
                      allowPendingStart: Bool = false) async throws -> (name: String, count: Int) {
        try vetoDuringOnboarding()
        try vetoDuringMixTogether()
        await ensureReady()
        let name: String
        switch source {
        case .pocket(let id):
            guard let p = collections.pocket(id) else { throw PocketDJIntentError.mixSourceNotFound }
            name = p.name
        case .playlist(let id):
            guard let pl = collections.playlist(id) else { throw PocketDJIntentError.mixSourceNotFound }
            name = pl.name
        case .setlist(let id):
            guard let s = collections.setlist(id) else { throw PocketDJIntentError.mixSourceNotFound }
            name = s.name ?? "Set list"
        }
        // Mirror MixView.task's settings pushes so an intent-started mix behaves
        // identically to one started from the tab (glide/skip lengths, cue side, pulse).
        mix.setCueOnRight(settings.cueOutputChannel.onRight)
        mix.setBeatPulseEnabled(settings.beatPulseEnabled)
        mix.setMixGlideSeconds(settings.mixGlideSeconds)
        mix.setSkipFadeSeconds(settings.skipFadeSeconds)
        mix.setVolumeGlide(settings.mixVolumeGlide)
        // Kick the collection's download run (same pipeline as MixView's ▶/🔀 — idempotent per
        // source). Deliberately BEFORE the loadables guard: an all-undownloaded collection still
        // starts pulling, so a retried intent finds tracks on disk.
        mixDownloader?.begin(source: source)
        let loadables = MixResolver(app: app, collections: collections, burns: burns, studio: studio,
                                   streamable: mix.canStream).loadables(for: source)
        guard !loadables.isEmpty else {
            // NOTHING ON DISK YET is not a failure for a first-party Mix surface — the phone's
            // Mix tab arms the ZERO-START instead: the download run is already going (begin
            // above), and noteAutoStarted with no initial ids makes the FIRST landing start
            // the mix (with the exhaustion re-arm feeding it after). TV + CarPlay opt in for
            // parity; Siri keeps the speakable error — a voice interaction needs an answer
            // NOW, not a mix that starts unannounced a minute later.
            if allowPendingStart, let d = mixDownloader, d.isActive {
                d.noteAutoStarted(initialIds: [], lead: settings.autoMixLeadSeconds,
                                  fade: settings.autoMixFadeSeconds, label: name, shuffled: shuffle)
                return (name, 0)
            }
            throw PocketDJIntentError.noBurnedSongs(name)
        }
        let items = loadables.map {
            MixEngine.AutoMixItem(loadable: $0, durationMs: $0.lengthMs ?? 180_000, sourceLabel: name,
                                  originCollectionId: source.collectionId)
        }
        mix.startAutoMix(items, shuffled: shuffle,
                         lead: settings.autoMixLeadSeconds, fade: settings.autoMixFadeSeconds,
                         label: name)
        // Progressive eligibility: tracks that finish downloading join this mix's queue.
        mixDownloader?.noteAutoStarted(initialIds: Set(loadables.map(\.songId)),
                                       lead: settings.autoMixLeadSeconds,
                                       fade: settings.autoMixFadeSeconds, label: name,
                                       shuffled: shuffle)
        return (name, items.count)
    }

    /// Two-crate Auto DJ — the CarPlay / TV Mix surface's deck A + deck B start. Each crate
    /// shuffles INDEPENDENTLY (when asked), then the queue interleaves A0,B0,A1,B1,… so the
    /// engine's strict deck alternation keeps deck A on crate A and deck B on crate B for as long
    /// as both last. The affinity is deliberately approximate, not engine-enforced: the longer
    /// crate's tail alternates across both decks once the shorter runs dry, and late-downloaded
    /// tracks append at the end — the BLEND is what the surface promises, not seat assignments.
    /// The engine's own `shuffled:` is always false here (its whole-queue shuffle would destroy
    /// the interleave). A song in both crates plays once — deck A's copy wins. Same crate on both
    /// decks degrades to the ordinary single-source mix.
    @discardableResult
    func startAutoMix(deckA: MixSource, deckB: MixSource, shuffle: Bool,
                      allowPendingStart: Bool = false) async throws -> (name: String, count: Int) {
        try vetoDuringOnboarding()
        try vetoDuringMixTogether()
        await ensureReady()
        func displayName(_ source: MixSource) throws -> String {
            switch source {
            case .pocket(let id):
                guard let p = collections.pocket(id) else { throw PocketDJIntentError.mixSourceNotFound }
                return p.name
            case .playlist(let id):
                guard let pl = collections.playlist(id) else { throw PocketDJIntentError.mixSourceNotFound }
                return pl.name
            case .setlist(let id):
                guard let s = collections.setlist(id) else { throw PocketDJIntentError.mixSourceNotFound }
                return s.name ?? "Set list"
            }
        }
        let nameA = try displayName(deckA)
        let name = deckA == deckB ? nameA : "\(nameA) + \(try displayName(deckB))"
        // Mirror MixView.task's settings pushes — same contract as the single-source start above.
        mix.setCueOnRight(settings.cueOutputChannel.onRight)
        mix.setBeatPulseEnabled(settings.beatPulseEnabled)
        mix.setMixGlideSeconds(settings.mixGlideSeconds)
        mix.setSkipFadeSeconds(settings.skipFadeSeconds)
        mix.setVolumeGlide(settings.mixVolumeGlide)
        // BEFORE the loadables guard, and registering BOTH crates: late downloads from either
        // must join the running queue (the downloader tracks the union).
        mixDownloader?.begin(sources: deckA == deckB ? [deckA] : [deckA, deckB])
        let resolver = MixResolver(app: app, collections: collections, burns: burns, studio: studio,
                                   streamable: mix.canStream)
        var a = resolver.loadables(for: deckA)
        var b = deckA == deckB ? [] : resolver.loadables(for: deckB)
        // One song in both crates (a base in one, `<base>_clean` in the other) plays once.
        let aIds = Set(a.map { SongVariant.baseId($0.songId) })
        b.removeAll { aIds.contains(SongVariant.baseId($0.songId)) }
        guard !(a.isEmpty && b.isEmpty) else {
            // Same zero-start contract as the single-source guard above, over the union run.
            if allowPendingStart, let d = mixDownloader, d.isActive {
                d.noteAutoStarted(initialIds: [], lead: settings.autoMixLeadSeconds,
                                  fade: settings.autoMixFadeSeconds, label: name, shuffled: shuffle)
                return (name, 0)
            }
            throw PocketDJIntentError.noBurnedSongs(name)
        }
        if shuffle { a.shuffle(); b.shuffle() }
        let nameB: String
        if deckA == deckB { nameB = nameA } else { nameB = try displayName(deckB) }
        // Interleave with per-item PROVENANCE: each row remembers which crate fed it, so the
        // TV queue surfaces can show "— deck · crate" per row.
        var queue: [(loadable: MixLoadable, label: String, origin: String)] = []
        queue.reserveCapacity(a.count + b.count)
        for i in 0..<max(a.count, b.count) {
            if i < a.count { queue.append((a[i], nameA, deckA.collectionId)) }
            if i < b.count { queue.append((b[i], nameB, deckB.collectionId)) }
        }
        let items = queue.map {
            MixEngine.AutoMixItem(loadable: $0.loadable, durationMs: $0.loadable.lengthMs ?? 180_000,
                                  sourceLabel: $0.label, originCollectionId: $0.origin)
        }
        mix.startAutoMix(items, shuffled: false,
                         lead: settings.autoMixLeadSeconds, fade: settings.autoMixFadeSeconds,
                         label: name)
        mixDownloader?.noteAutoStarted(initialIds: Set(queue.map(\.loadable.songId)),
                                       lead: settings.autoMixLeadSeconds,
                                       fade: settings.autoMixFadeSeconds, label: name,
                                       shuffled: shuffle)
        return (name, items.count)
    }

    /// Suspend a running Auto-DJ. Uses the lock-screen seam (`remotePause`) — the ONLY
    /// pause that freezes the transition machine's wall clock and can later resume; the
    /// in-app `pauseAuto()` keeps audio playing and `pauseBoth()` would END the mix.
    func pauseAutoMix() throws {
        try vetoDuringOnboarding()
        guard mix.autoMixing else { throw PocketDJIntentError.noAutoMixRunning }
        mix.remotePause()
    }

    /// Resume a suspended Auto-DJ via the lock-screen seam (`remotePlay`): unfreezes the
    /// clock, resumes only the decks the pause silenced, and re-arms the machine. Never
    /// resurrects a deliberate in-app hand-mixing pause (that flag isn't set by us).
    func resumeAutoMix() throws {
        try vetoDuringOnboarding()
        guard mix.autoMixing else { throw PocketDJIntentError.noAutoMixRunning }
        guard mix.autoPaused else { throw PocketDJIntentError.autoMixNotPaused }
        mix.remotePlay()
    }

    // MARK: - Create pocket (async build)

    // MARK: - Recommendation feedback (👍 / 👎 on what is playing)

    /// The song the tuning controls act on, and the For You list it is a recommendation IN — nil
    /// when the running queue did not come from one, or when the current track is not one of that
    /// list's rows. Every SYNC surface hides its controls on nil rather than guessing at a scope,
    /// which is the honest answer: there is no tile to sink it in.
    ///
    /// `isNowPlayingOwner` is checked alongside `isRunning` because Mix plays through its own
    /// engine and never touches this player when a deck starts — without it, switching to a Mix
    /// session playing a plain collection would keep showing 👍/👎 (and let a verdict be filed)
    /// for whatever recommendation was running before, since nothing here would know the audible
    /// owner had changed.
    @MainActor
    func currentRecTarget() -> (songId: String, scope: String)? {
        guard let recFeedback else { return nil }
        let p = setlistPlayer
        guard p.isRunning, p.isNowPlayingOwner, let songId = p.nowShowingSongId else { return nil }
        guard let scope = recFeedback.scope(forPlaying: songId) else { return nil }
        return (songId, scope)
    }

    /// The verdict standing for the current track, for a surface that must render a filled or
    /// hollow thumb.
    @MainActor
    func currentRecVerdict() -> RecFeedbackStore.Verdict? {
        guard let t = currentRecTarget() else { return nil }
        return recFeedback?.verdict(songId: t.songId, scope: t.scope)
    }

    /// Record a verdict for whatever is playing RIGHT NOW. The single entry point every SYNC
    /// surface uses — widget intent, lock screen, CarPlay, the in-app deck — so "the same store,
    /// the same intent, the same wire event" is enforced by there being exactly one function.
    ///
    /// Returns the verdict that LANDED (nil = the tap cleared an existing one), so a caller can
    /// re-render its glyph without re-reading the store.
    ///
    /// ── IT DOES NOT TOUCH PLAYBACK ───────────────────────────────────────────────────────────
    /// No stop, no re-shuffle, no jump, and specifically NO SKIP on a reject. See
    /// `RecFeedbackButtons` for the full reasoning; the short version is that ⏭ already means "get
    /// this off now", and a thumbs-down that also skipped would make a mis-tap in a moving car
    /// instantly unrecoverable.
    ///
    /// Deliberately NOT vetoed during onboarding, unlike the playback intents: this writes a
    /// device-local, CloudKit-synced opinion document and starts no playback, materializes no
    /// collection, and creates no synced setlist — the invariant that veto protects. Vetoing it
    /// would mean a thumbs-down given from a widget before setup completed is silently lost.
    @discardableResult
    @MainActor
    func recordNowPlayingFeedback(_ verdict: RecFeedbackStore.Verdict,
                                  surface: RecFeedbackStore.Surface) -> RecFeedbackStore.Verdict? {
        guard let store = recFeedback, let t = currentRecTarget() else { return nil }
        let song = app.songsById[t.songId]
        let landed = store.toggle(songId: t.songId, to: verdict, scope: t.scope, surface: surface,
                                  artistKey: song.map { PuzzleSimilarity.artistKey($0.artist) },
                                  genre: SimilarityFamilies.canonicalGenre(
                                      song?.albumId.flatMap { app.albumsById[$0] }?.genre))
        // A 👍 that LANDS accepted also ADDS. The owner's contract for the tile rows — "send
        // positive signal to the recommendation engine AND add the song to the collection" — holds
        // unqualified, and for a collection tile the playing scope IS the target collection, so
        // the transport surfaces (car, widget, lock screen) honour it too. Reserved scopes
        // (zone/new) resolve to no target and stay pure feedback; the undo tap (landed == nil)
        // never un-adds — removal from a crate is a deliberate act, not a side effect.
        if landed == .accepted { collections.addAcceptedSong(t.songId, scopedTo: t.scope) }
        DiagLog.shared.telemetry(
            "action", "thumbs \(verdict == .accepted ? "up" : "down") landed=\(landed.map { "\($0)" } ?? "cleared") song=\(t.songId) scope=\(t.scope)")
        return landed
    }

    // MARK: - Artwork (CarPlay rows)

    /// Cover-art URLs for an album — bundled candidates, else the streaming fallback the in-app
    /// `CoverImage` uses (see `AlbumArtworkStore.artURLs`). The CarPlay adapter fetches the first
    /// URL that decodes into a `UIImage`; an empty answer means the row honestly has no cover.
    func artworkURLs(forAlbumId albumId: String) async -> [URL] {
        guard let album = app.albumsById[albumId] else { return [] }
        guard let albumArtwork else { return album.artCandidates }
        return await albumArtwork.artURLs(for: album, app: app)
    }

    /// Kick off the on-device-LLM pocket build and return immediately (the intent's
    /// dialog promises the pocket "shortly"). Throws up-front when the model is
    /// unavailable so Siri can say WHY instead of silently never delivering.
    func createPocket(brief: String, targetMinutes: Int) async throws {
        try vetoDuringOnboarding()
        let model = try PocketBriefModelFactory.make()
        await ensureReady()
        pocketBuilder.kickOff(brief: brief, targetMinutes: targetMinutes, model: model)
    }
}

/// User-facing intent failures — each maps to a Siri-speakable sentence.
enum PocketDJIntentError: Error, CustomLocalizedStringResourceConvertible {
    case playlistNotFound
    case pocketNotFound
    case songNotFound
    case songOnlyAction
    case mixSourceNotFound
    case emptyCollection(String)
    case noBurnedSongs(String)
    case noAutoMixRunning
    case autoMixNotPaused
    case intelligenceUnavailable(String)
    case setupIncomplete
    /// The Pocket Wheel found nothing playable that fits right now.
    case noPocketFits
    /// "Add this song" / a stem / Mix Mode with nothing loaded in Now Playing (or the Mix tab).
    case nothingPlaying
    /// The pocket / playlist an add names no longer exists.
    case collectionNotFound
    /// Mix Mode isn't on this platform (tvOS, Q10).
    case mixModeUnsupported
    /// A Mix-tab session owns the DSP — the Now Playing mini-mix is off meanwhile.
    case mixTabLive
    case stemsUnavailable(String)
    /// A multiplayer Mix (SharePlay "Mix together") owns the decks — no Auto-DJ meanwhile.
    case mixTogetherActive(String)
    /// A "Black artists only" list can't start until the credit list has loaded. The load is requested.
    case blackCreditsLoading

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .playlistNotFound:
            return "I couldn't find that playlist in PocketDJ."
        case .pocketNotFound:
            return "I couldn't find that pocket in PocketDJ."
        case .songNotFound:
            return "I couldn't find that song in your PocketDJ sources."
        case .songOnlyAction:
            return "That works on individual songs, not playlists or pockets."
        case .mixSourceNotFound:
            return "I couldn't find that pocket, playlist, or set list in PocketDJ."
        case .emptyCollection(let name):
            return "\(name) has no playable songs yet."
        case .setupIncomplete:
            return "Finish setting up PocketDJ in the app first."
        case .noPocketFits:
            return "Not enough playable songs fit your pocket right now. Download some, or connect Apple Music."
        case .noBurnedSongs(let name):
            return "\(name) has no burned songs on this device — auto-mix plays local files only. Burn it first."
        case .noAutoMixRunning:
            return "There's no auto-mix running."
        case .autoMixNotPaused:
            return "The auto-mix isn't paused."
        case .intelligenceUnavailable(let why):
            return "\(why)"
        case .nothingPlaying:
            return "Nothing is playing in PocketDJ right now."
        case .collectionNotFound:
            return "I couldn't find that pocket or playlist in PocketDJ."
        case .mixModeUnsupported:
            return "Mix Mode isn't available on this device."
        case .mixTabLive:
            return "The Mix tab is playing. Stems by voice work on Now Playing — use the Mix tab's stem pads for its decks."
        case .stemsUnavailable(let why):
            return "\(why)"
        case .mixTogetherActive(let why):
            return "\(why)"
        case .blackCreditsLoading:
            return "PocketDJ is still loading the Black artists list. Try again in a moment."
        }
    }
}
