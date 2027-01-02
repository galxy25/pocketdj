import SwiftUI
import AppIntents

/// PocketDJ — native SwiftUI app (iPhone · iPad · Mac).
///
/// A client-only reimplementation of the PocketDJ PWA. It talks to the SAME
/// backends as the web app:
///   • catalog + cover art  → CloudFront/S3 (see Config.catalogBase)
///   • on-demand rips + HLS  → a user-configured rip server (Settings ▸ Rip server; no default)
///   • durable rips          → public S3 rips bucket (see Config.ripsBase)
/// User collections (pockets / playlists / setlists) are the only client-side
/// state and live locally on-device.
/// NOT `@main` — `PocketDJMain` is the entry point (it can divert a CLI-requested launch to the
/// window-less agent on macOS, then falls through to `PocketDJApp.main()`).
struct PocketDJApp: App {
    @State private var app: AppModel
    /// A collection file (.pdjcollection or a legacy .zip export) tapped in Files/iMessage,
    /// stashed until onboarding completes (the catalog must be loaded before import resolves
    /// members). Drained by the onboarding-complete onChange below.
    @State private var pendingOpenURL: URL?
    /// A jukebox deep-link tapped during onboarding — deferred (like `pendingOpenURL`) and joined
    /// once onboarding completes, so a first-run link never joins behind the onboarding modal.
    @State private var pendingJukeboxLink: JukeboxLink?
    /// A Music with Friends deep-link tapped during onboarding — same deferral doctrine.
    @State private var pendingMwFLink: MwFLink?
    /// The notice for a collection file that was opened and needs a word (error, already here, conflict).
    @State private var importNotice: CollectionImportNotice?

    /// Import a tapped collection file. The file is read now, while its security scope is open; the import
    /// waits for the catalog to load (the planner counts and names songs against it). A full `.pocketdj.zip`
    /// backup carries sources + edits + FAVORITES alongside collections, so it goes through the SAME complete
    /// restore as Settings ▸ Import backup. A playlist or pocket file goes through `CollectionImportNotices`.
    @MainActor private func importCollectionFile(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        let data = try? Data(contentsOf: url)
        if access { url.stopAccessingSecurityScopedResource() }
        guard let data else {
            importNotice = CollectionImportNotices.failed("Couldn't read this file. PocketDJ may not have permission to open it.").notice
            return
        }
        Task { @MainActor in
            await app.loadIfNeeded()
            if CollectionFileKind.of(data) == .backup {
                restoreFullBackup(data)
                return
            }
            let result = CollectionImportNotices.run(data: data, store: collections)
            if let ref = result.open { intents.pendingRoute = CollectionImportNotices.route(to: ref) }
            if let notice = result.notice { importNotice = notice }
        }
    }

    /// Settings ▸ Import backup, for a backup that was opened from a file: collections, sources, edits, favorites.
    @MainActor private func restoreFullBackup(_ data: Data) {
        let beforePlaylists = Set(collections.playlists.map(\.id))
        let beforePockets = Set(collections.pockets.map(\.id))
        if let (payload, _) = try? BackupZip.import(data: data) {
            _ = collections.mergeBackupCollections(pockets: payload.pockets, playlists: payload.playlists,
                                                   setlists: payload.setlists, folders: payload.folders)
            let addedSources = settings.addSources(payload.sources)
            if let ed = payload.editsData { try? edits.importData(ed) }
            if let fd = payload.favoritesData { favorites.importMerging(data: fd) }
            app.applyEdits()
            if addedSources > 0 { Task { await app.reload() } }
        } else {
            importNotice = CollectionImportNotices.failed("This backup couldn't be read.").notice
        }
        if let p = collections.playlists.first(where: { !beforePlaylists.contains($0.id) }) {
            intents.pendingRoute = .playlist(p.id)
        } else if let k = collections.pockets.first(where: { !beforePockets.contains($0.id) }) {
            intents.pendingRoute = .pocket(k.id)
        }
    }
    /// Kick a favorites sync pass — at launch (once the catalog is loaded), on foreground, and
    /// when onboarding completes. NEVER awaited by a caller: a pass can walk hundreds of ratings
    /// batches, and nothing on screen depends on it finishing.
    ///
    /// Two guards, both load-bearing. The CATALOG must be loaded, because the inbound pull maps
    /// Apple Music catalog ids onto song ids and an empty catalog silently pulls nothing.
    /// ONBOARDING must be resolved, for the same reason CloudSync's passes are held: a first-run
    /// profile that hasn't decided yet must not have a seed applied over it. Re-entry is free —
    /// `run()` single-flights on `isSyncing`, so a second window's trigger folds into the first.
    @MainActor private func syncFavoritesIfReady() {
        guard onboarding.isComplete, app.state == .loaded else { return }
        Task { await favoritesSync.run() }
        // Pre-release albums added from Discover/New: retitle placeholders + fill the track list
        // once the album releases (daily while provisional, immediately on release day).
        Task { await rips.refreshProvisionalAlbums() }
        // Same cadence for the on-device Apple Music library index (public-mode source):
        // incremental after the first build (sorted-by-added, early-stop), so this is a
        // handful of rows on a normal foreground. Gated inside the runner (public + authorized).
        Task { await app.refreshAppleMusicLibrary?() }
        // AUTO-RESUME an interrupted collections sync + the daily scheduled pass — the sync
        // must never require sitting on the Settings screen (Levi 2026-07-29).
        Task { await autoSyncIfDue() }
    }

    /// Start or RESUME the lifetime play-count capture, once the two things it depends on exist:
    /// the decoded baseline (so "never captured" is a real answer rather than "not loaded yet")
    /// and the loaded catalog (so the walk has something to resolve Apple's rows against — with an
    /// empty catalog every row is unresolved, and committing that stamps a high-water mark with
    /// zero counts stored, wedging the install into incremental-only).
    ///
    /// Both calls self-guard and are one-shot per launch, so every trigger that reaches here —
    /// scene phase, the catalog landing, the baseline decode finishing — is free to call it.
    @MainActor private func startPlayCountCaptureIfReady() {
        guard app.state == .loaded, amPlayBaseline.hasLoaded else { return }
        // An interrupted run has counts and a cursor banked on disk: continue it before
        // considering a fresh first-run walk.
        if playCounts.resumeCaptureIfInterrupted(songs: app.songs) { return }
        playCounts.autoCaptureIfNeverCaptured(songs: app.songs)
    }

    /// FIRST POPULATION of the For You ▸ New feed — the same SHAPE as
    /// `autoCaptureIfNeverCaptured` above, and for the same reason: a lazily-filled cache that
    /// nothing ever primes stays empty long enough to look broken.
    ///
    /// The release feed only ever fetched from `noteArtistPlayed`, so a cold cache waited for
    /// enough DIFFERENT artists to be played — and since only 15–22% of artists have a release in
    /// any 30-day window, that is a long silence. The lazy rule exists to avoid POLLING 12,600
    /// artists on a schedule; it was never meant to govern the first fill.
    ///
    /// So: seed once, from every artist in the last 30 days of PLAY EVENTS (owner's words), off
    /// the main actor, never on the launch path, and never again — `seededAtMs` is persisted.
    /// Steady state is unchanged: after this, refresh stays lazy and on-play.
    @MainActor private func seedReleaseFeedIfReady() {
        guard onboarding.isComplete, app.state == .loaded, releaseFeed.needsSeed else { return }
        let events = playHistory.events
        let now = Date().timeIntervalSince1970 * 1000
        Task {
            // The O(log) sweep over up to 20k events runs OFF the main actor; the name→id join is
            // ~500 dictionary hits and rides back here because `artistsByKey` belongs to the model.
            let names = await Task.detached(priority: .utility) {
                ReleaseFeedSeed.recentArtistNames(events, nowMs: now)
            }.value
            var artists: [(id: Int, name: String)] = []
            var seen = Set<Int>()
            for n in names {
                guard let id = app.artistId(forArtistName: n), seen.insert(id).inserted else { continue }
                artists.append((id, n))
            }
            releaseFeed.seedFromRecentListening(artists: artists, nowMs: now)
        }
    }

    /// Resolve a sequencer run's Play-History origin (source-kind + display name) — the function
    /// installed as `SetlistPlayer.historyContextProvider`. GAMES first, collections after.
    ///
    /// A game hands its queue to the SHARED sequencer under a synthetic `sourceSetlistId`
    /// (`puzzle_<roundId>`) that names no collection, so `CollectionsStore.historyContext` can
    /// only fall through to its (.setlist, nil) default — which is why every Gem Collector play
    /// used to read "Set list" in History.
    ///
    /// The game branch lives in the COMPOSITION ROOT on purpose: run-tag formats are the games'
    /// business, and CollectionsStore must not learn them in order to answer a question about
    /// collections. The name comes from `GameKind.label` rather than a literal so the display
    /// rename ("Collector's Puzzle" → "Gem Collector") can never drift out of History again.
    /// Rows read "Game · Gem Collector"; Music with Friends slots in here later with no new
    /// `PlaySource` case (see that enum's doc).
    @MainActor
    static func historyContext(forSourceSetlistId id: String?, collections: CollectionsStore?)
        -> (source: PlayHistoryStore.PlaySource, name: String?) {
        if let id, id.hasPrefix(CollectorsPuzzleEngine.runTagPrefix) {
            return (.game, GameKind.collectorsPuzzle.label)
        }
        if let id, id.hasPrefix(InThePocketStore.runTagPrefix) {
            return (.game, GameKind.inThePocket.label)
        }
        // A Pocket Wheel run reads "Pocket · Tue 8 AM CarPlay" (source stays `.pocket` on purpose:
        // a new PlaySource case would make older builds drop the event).
        if let id, id.hasPrefix(PocketWheelIds.runTagPrefix) {
            return (.pocket, PocketRunStore.runNames[id] ?? "Pocket")
        }
        return collections?.historyContext(forSourceSetlistId: id) ?? (.setlist, nil)
    }

    /// The Pocket Wheel's retroactive motion settle (§1.4). Fire-and-forget; the store is
    /// single-flighted and inert unless the user opted in and granted Motion & Fitness.
    @MainActor private func settleMotionSoon() {
        guard listeningMotion.isActive else { return }
        let history = playHistory, app = app
        Task { @MainActor in
            await listeningMotion.settle(history: history, lengthOf: { app.songsById[$0]?.length })
        }
    }

    /// The Play-History context of a non-Mix play (the rips / coordinator hook). A member of the
    /// RUNNING queue is attributed to that set (tapping a member row to jump ahead adopts it into
    /// the set), reading the run's CAPTURED origin so a newer playNow mid-navigation can't retag
    /// it; anything else is a standalone Browser play. A Pocket Wheel run row additionally carries
    /// its run tag — this is the ONLY place production plays get `PlayEvent.pocketRun`.
    @MainActor
    static func historyPlayContext(songId: String, sequencer sp: SetlistPlayer?,
                                   runs: PocketRunStore?) -> PlayHistoryStore.PlayContext {
        guard let sp, sp.inRunningQueue(songId) else { return .browser }
        let origin = sp.capturedHistoryContext
        // The collection the run started from (a pocket played via Now Playing has contextId
        // `set_now_playing`) — rides the pockets upload as `contextId`.
        let originCollection = sp.capturedOrigin.flatMap { o -> String? in
            [.pocket, .playlist, .setlist].contains(o.kind) ? o.id : nil
        }
        let current = sp.nowShowingItem.flatMap { $0.matches(songId) ? $0 : nil }
        return PlayHistoryStore.PlayContext(source: origin?.source ?? .setlist,
                                            contextId: sp.sourceSetlistId,
                                            contextName: origin?.name,
                                            originCollectionId: originCollection,
                                            pocketRun: runs?.tag(forPlan: current?.plan))
    }

    /// Wire the sync's settings-backed seams. Done HERE rather than in `init` because
    /// `playlistSync` is `@State` — touching it during init is "used before being initialized".
    /// Idempotent, so every entry point can call it.
    @MainActor private func wireSyncSeams() {
        // Only import Apple Music playlists the user opted into copying. Default OFF: the pull
        // otherwise clones their entire Apple Music library onto the device as PocketDJ playlists.
        playlistSync.importNewPlaylistsEnabled = { [weak settings] in
            settings?.amImportNewPlaylists ?? false
        }
    }

    /// Resume an interrupted sync, then run the DAILY auto-sync if its local fire time has
    /// passed and today's pass hasn't run. The claim (lastAMAutoSyncAtMs) is stamped BEFORE the
    /// pass so concurrent triggers (launch + foreground + periodic tick) single-flight.
    @MainActor private func autoSyncIfDue() async {
        // BEFORE the guard: the seams must be live even on the early launches that bail out here,
        // or a manual "Sync collections" from Settings could run against an unwired seam.
        // (Unwired still means "don't import" — the default is the safe one — but the toggle
        // would appear not to work.)
        wireSyncSeams()
        guard onboarding.isComplete, app.state == .loaded, settings.useAppleMusic else { return }
        await playlistSync.resumeIfInterrupted(collections: collections, app: app)
        guard settings.amAutoSyncEnabled,
              AppleMusicAutoSync.isDue(nowMs: Date().timeIntervalSince1970 * 1000,
                                       lastRunMs: settings.lastAMAutoSyncAtMs,
                                       minutesOfDay: settings.amAutoSyncMinutes) else { return }
        settings.lastAMAutoSyncAtMs = Date().timeIntervalSince1970 * 1000
        settings.persist()
        await AppleMusicAutoSync.runFullPass(settings: settings, collections: collections,
                                             activity: collectionActivity, app: app,
                                             musicSync: musicSync, writeBack: playlistWriteBack,
                                             playlistSync: playlistSync)
    }

    @State private var settings: SettingsStore
    @State private var edits: EditsStore
    @State private var collections: CollectionsStore
    @State private var rips: RipsStore
    /// "Black artists only" credit list (docs/design/black-artists-only.md). Loaded at launch.
    @State private var blackCredits: BlackArtistCredits
    /// Apple Music (Local) sync client — the PRIVATE-mode backend of Settings ▸ Apple Music ▸ Syncing ("↓ Get" when Private syncing is on). Talks to the
    /// SAME rip server (URL + token from settings) to detect newly-added library tracks.
    @State private var musicSync: MusicSyncClient
    @State private var player: PlayerEngine
    @State private var streaming: StreamingStore
    /// App-side BURN queue (Feature 2): downloads ripped songs + sidecars into managed
    /// storage. Shares the SAME rips instance whose manifest/cachedURL drive its skip logic.
    @State private var burns: BurnStore
    /// The provider-cycling matching engine behind ▶: tries Apple Music streaming first for
    /// Apple Music (Local) songs (when ready), always falls back to the rip server. Built
    /// from the SAME rips/player/streaming instances so the rip path is unchanged.
    @State private var coordinator: PlaybackCoordinator
    /// APP-SCOPED Play-All sequencer (Feature 3) — owned here, NOT by SetlistDetailView, so a
    /// playing set keeps advancing after the user leaves the screen to build other collections.
    /// Only starting a different collection (a fresh `play`) stops it.
    @State private var setlistPlayer: SetlistPlayer
    /// F4 — the single-deck DSP engine the Now Playing mix mini-panel drives. App-scoped (like every
    /// engine) and wired into `SetlistPlayer` so the AVPlayer↔DSP hand-off is owned by the sequencer.
    @State private var nowPlayingDSP: NowPlayingDSP
    /// Durable playback session: the sequencer's real-time snapshot (queue + index + position)
    /// so a force-quit/restart rehydrates the Now Playing deck. Constructed here WITHOUT any
    /// disk read (the visionOS first-frame lesson) — the snapshot is read later, by
    /// `restorePersistedSessionIfIdle()` in RootView's launch task.
    @State private var playbackSession: PlaybackSessionStore
    /// Publishes the Now Playing state into the App Group so the widget extension can render it,
    /// and routes the widget's transport buttons back to real playback. Held app-scoped so its
    /// state observation lives for the app's lifetime.
    @State private var widgetSync: WidgetSync
    /// "Keep playing" supervisor (setlist lane): a 1 Hz watchdog that re-kicks / retries / advances
    /// a set the listener wants playing but that has gone silent — never while paused or during
    /// an interruption. App-scoped beside `widgetSync` (docs/design/playback-bulletproof-plan.md §3).
    @State private var playbackSupervisor: PlaybackSupervisor
    @State private var playbackWatchdog: PlaybackWatchdog
    /// Lazily resolves streaming cover art (Apple Music) for albums lacking a bundled
    /// cover, keyed off the indexer's catalog id — fetched ONLY when an album is on-screen.
    @State private var albumArt: AlbumArtworkStore
    /// The one UserDefaults every @AppStorage in the scene reads (see init) — ephemeral suite
    /// under the fixture seams, `.standard` in production.
    private let launchDefaultsInstance: UserDefaults
    /// On-demand lyrics: fetches `{catalogBase}/lyrics/<songId>.txt` when a song detail
    /// opens and caches the text on disk for instant + offline re-opens.
    @State private var lyrics: LyricsStore
    /// The Producer tab's Demuxer documents (on-device transcript + chord timeline per audio
    /// source), persisted under `demux-cache/` — app-scoped so an analysis keeps running
    /// across tab switches.
    @State private var demux: DemuxStore
    /// APP-SCOPED DJ mix engine (AVAudioEngine two-deck graph) — owned here, NOT by MixView, so a
    /// running mix keeps playing across tab switches (mirrors SetlistPlayer's app-scoping). Built
    /// from the SAME BurnStore so each deck loads ONLY locally-burned files (`localURLForPlayback`).
    /// Lazily builds its audio graph on first Mix-tab use (so launch never spins up audio).
    @State private var mix: MixEngine
    /// App-side recorder for mix SESSIONS (played tracks + the full time-stamped action log, kept
    /// until Reset). Wired as `mix.recorder` so every deck action is logged; persists its own JSON.
    @State private var mixSessions: MixSessionStore
    /// Collection download pipeline for the Mix tab — app-scoped NEXT TO the engine (a running
    /// mix, and the download run feeding it, survive tab switches). Orchestrates the existing
    /// BurnStore/RipsStore/TransferCoordinator primitives; drives the Mix screen's bottom bar.
    @State private var mixDownloader: CollectionMixDownloader
    /// Durable mix-deck session (phase 2 of durable playback sessions): the Mix engine's
    /// real-time snapshot (decks + mixer + Auto-DJ queue) so a force-quit/restart rehydrates
    /// the Mix tab held. Constructed WITHOUT any disk read (the visionOS first-frame lesson) —
    /// the snapshot is read later, by `restorePersistedMixIfIdle()` in RootView's launch task.
    @State private var mixDeckSession: MixDeckSessionStore
    /// APP-SCOPED audio recorder — captures the live mix's house output into the current session's
    /// folder. Owned here (not by MixView) so a recording keeps running across Mix-tab switches, just
    /// like `mix`. Its `settings` (session-folder location) is pushed in from the Mix tab's `.task`.
    @State private var mixRecorder: MixRecorder
    /// Device-local play stats (count + last-played per song) — every playback surface
    /// funnels in; the storage manager's soft-cap prune orders by least-recently-played.
    @State private var playStats: PlayStatsStore
    @State private var playHistory: PlayHistoryStore
    /// Classifies each playback as skipped-or-not (the <50%-played advance-away rule) and
    /// exposes the CURRENTLY-PLAYING history event id (History's live "playing now" row key).
    @State private var skipTracker: SkipTracker
    /// Apple Music's LIFETIME play counters (the ~144k-play baseline this app could never have
    /// accumulated on its own) plus the combined read every surface uses. DEVICE-LOCAL and
    /// deliberately NOT cloud-synced: every device re-derives it from the same Apple ID, and a
    /// 56k-row doc in whole-document LWW would be pure churn.
    @State private var amPlayBaseline: AMPlayBaselineStore
    @State private var playCounts: PlayCountService
    /// For You ▸ New — what the artists you play have released in the last 30 days. Its cache is
    /// per-install and PERSONAL (derived from play history), so it never goes near the shared
    /// catalog index. Refreshes lazily off the play event only; see `ReleaseFeedService`.
    @State private var releaseFeed: ReleaseFeedService
    /// For You ▸ New: a 👍 ADDS the record, and the "Liked — not added" section resurfaces what was
    /// liked but never added. App-scoped (like the feed) so an add survives leaving the screen;
    /// the metadata cache is per-install and unsynced — see `LikedReleasesStore`.
    @State private var likedReleases: LikedReleasesStore
    @State private var newReleaseLikeAdder: NewReleaseLikeAdder
    /// History ▸ For You — the FROZEN tile feed. Owner's rule: cache the last result and only
    /// recompute on the tab menu's Refresh, so a recommendation never moves or vanishes between
    /// glances. Durable, so a cold launch shows the same grid the last one did.
    @State private var forYouFeed: ForYouFeedStore
    /// Device-local, append-only COLLECTION ACTIVITY log (F11) — add/heart/unheart/remove events
    /// behind the History view's Activity segment. Its own synced JSON, distinct from the play log.
    @State private var collectionActivity: CollectionActivityStore
    /// NAMED BOOKMARKS on the Collection tab's One True Timeline (F8) — "the vinyl binge",
    /// "lockdown". Positions in the ADD-DATE stream, NOT audio cue points (those live in
    /// `StudioStore`). App-scoped so a jump menu is populated the moment the tab opens.
    @State private var timelineCues: TimelineCueStore
    /// The Settings ▸ Storage prune engine: when the user sets a soft cap, a once-a-day
    /// pass evicts least-recently-played burned media until the footprint fits. Cap unset
    /// (default) ⇒ never deletes anything on its own.
    @State private var storage: StorageManager
    /// The Studio (Performance tab) document store — samples, loops, sequencer patterns,
    /// instrument takes, and cue points, persisted as `pocketdj-studio.json`. App-scoped like
    /// every long-lived store so launch hooks (reconcile/orphan recovery in RootView's task)
    /// and background intent launches find it wired.
    @State private var studio: StudioStore
    /// APP-SCOPED Studio audition/sequencer engine (sample chain + loop audition + 16-step
    /// pattern playback) — owned here, NOT by the Performance tab's views, so audition keeps
    /// playing across tab switches (the MixEngine/SetlistPlayer ownership doctrine).
    @State private var studioEngine: StudioEngine
    /// APP-SCOPED mic recorder for Studio samples — its capture must survive navigating away
    /// from the tab mid-take, and its crash-orphan recovery runs from RootView's launch task
    /// (the MixRecorder lifecycle, input-side edition).
    @State private var studioMic: StudioMicRecorder
    /// APP-SCOPED virtual-instrument engine (sampler + MIDI + take recording). Owned here so
    /// a wired MIDI keyboard keeps sounding across tabs and an in-flight take can be filed by
    /// the exit bridge even when the Performance tab isn't mounted.
    @State private var instrumentEngine: InstrumentEngine
    /// Instrument sound-bank pack downloads (S3 manifest + file-based downloadTask). App-scoped
    /// so an in-flight 32 MB bank download survives tab switches.
    @State private var instrumentPacks: InstrumentPackStore
    /// APP-SCOPED Jukebox Hero session engine — while a jukebox is live it publishes
    /// player-state snapshots (via the jukebox server → S3, for the guests' pages) and
    /// polls guest song requests into the host's inbox. App-scoped so the party survives
    /// navigation; its session persists so it survives relaunches too.
    @State private var jukebox: JukeboxStore
    /// APP-SCOPED SharePlay Remote session (Listen Together / Backseat) — see RemoteSessionController.
    @State private var remote: RemoteSessionController
    /// Multiplayer Mix over the Remote session (SharePlay "Mix Together") — see MixSync.
    @State private var mixSync: MixSync
    /// Games tab — durable game-run scoreboard (CloudSync doc "game-scores").
    @State private var gameScores: GameScoreboardStore
    /// Games tab — the Collectors Puzzle's recommendation-readable decision log.
    @State private var puzzleDecisions: PuzzleDecisionStore
    /// The 👍/👎 log behind every recommendation surface — see `RecFeedbackStore` for why there
    /// is exactly one of these and not one per surface.
    @State private var recFeedback: RecFeedbackStore
    /// APP-SCOPED Collectors Puzzle round engine — a running round survives tab switches;
    /// audio rides the app-scoped SetlistPlayer (no new audio owner).
    @State private var puzzle: CollectorsPuzzleEngine
    /// APP-SCOPED Music with Friends engine — turn-based suggestion sessions on the
    /// SAME jukebox broker; holds the persisted session list + deep-link signals.
    @State private var friends: MusicWithFriendsStore
    /// "In the Pocket" — app-scoped like the puzzle engine (a round keeps tracking off-screen).
    @State private var inThePocket: InThePocketStore
    /// Pocket Wheel: the memoised, off-main moment build (device-local cache) + the synced palette.
    @State private var pocketWheel: PocketMomentCache
    @State private var pocketPalette: PocketPaletteStore
    /// Pocket Wheel best match (centre ▶, CarPlay "Pocket for now", "Play my pocket").
    @State private var pocketWheelController: PocketWheelController
    /// The adaptive 100-song pocket run (§4).
    @State private var pocketRuns: PocketRunStore
    /// The App Intents bridge (Siri/Shortcuts/Spotlight → live stores). Constructed +
    /// registered with `AppDependencyManager` in `init()` so an intent that background-
    /// launches the app (no scene) still finds fully-wired stores. Also injected into
    /// the environment so RootView can consume intent navigation (`pendingRoute`).
    @State private var intents: IntentServices
    /// Per-profile song favorites (the ♥ on every song surface + the Browse favorite filter).
    /// Synced through CloudSyncService like every other session document — i.e. the signed-in
    /// Apple ID's PRIVATE CloudKit DB, so a tester's ♥ never reach anyone else.
    @State private var favorites: FavoritesStore
    /// The OWNER-ONLY bridge from those favorites to Apple Music (push ♥ / pull loves), and
    /// the tester-seed downloader for everyone else. See `OwnerIdentity` for the gate.
    @State private var favoritesSync: FavoritesSyncService
    /// Durable outbound queue for "added a song to an Apple Music source playlist" — the
    /// write-back half of source-playlist adds (see PlaylistWriteBack).
    @State private var playlistWriteBack: PlaylistWriteBack
    @State private var amSyncRetry = AMSyncRetryTrigger()
    /// WS2 bidirectional PocketDJ ↔ Apple Music playlist sync. APP-SCOPED on purpose: a per-panel
    /// `@State` instance would (a) let a re-entered Settings panel start a second concurrent sync
    /// (per-instance `isSyncing`) and (b) fork the persisted audit trail across stale in-memory
    /// copies. One instance = one gate + one trail; a sync also keeps reporting after navigation.
    @State private var playlistSync = PlaylistAppleMusicSync()
    /// Provisional Discover-add catalog entries (eventual consistency) — see DiscoverAddsStore.
    @State private var discoverAdds: DiscoverAddsStore
    /// The user's OWN Apple Music library indexed ON DEVICE — the public-mode "Apple Music"
    /// source (parity with the private catalog's "Apple Music (Local)"). See
    /// AppleMusicLibraryStore/Indexer; refreshed at launch/foreground + by the pane's Get verb.
    @State private var appleMusicLibrary: AppleMusicLibraryStore
    /// Provisional IMPORTED catalog entries (cross-user playlist/pocket transfers) — see
    /// ImportedSongsStore.
    @State private var importedSongs: ImportedSongsStore
    @State private var youtubeSongs: YouTubeSongsStore
    @State private var googleAuth = GoogleAuth()
    @State private var profileSource: ProfileSourceStore
    /// The user's synced identity (PocketDJ name + durable id) — see ProfileStore.
    @State private var profile: ProfileStore
    /// The cloud recommendation-engine orchestrator (WS-E) — inert (zero network) unless the
    /// Settings toggle "Use PocketDJ Recommendation Engine" is ON. See RecommendationService.
    @State private var recEngine: RecommendationService
    /// On-device place/trip engine (opt-in, iOS; inert elsewhere) — raw location never leaves
    /// it, only opaque ids via `ListeningContextProviding`.
    @State private var listeningLocation: ListeningLocationStore
    /// Pocket Wheel ▸ "Notice walking & running" (opt-in, iOS; inert elsewhere): settles a raw
    /// CoreMotion activity token onto each play after the fact.
    @State private var listeningMotion: ListeningMotionStore
    /// Listening pockets: outcome upload + results for History ▸ Pockets (rides the rec consent).
    @State private var listeningPockets: ListeningPocketsService
    /// iCloud (CloudKit private DB) sync of profile + session-data documents. RootView's
    /// launch task awaits its launch pass BEFORE the durable-session restores so a fresh
    /// device restores cloud session files, not empty ones.
    @State private var cloudSync: CloudSyncService
    /// The zero-to-hero first-run flow's state machine (fresh install / reinstall).
    /// RootView presents its cover and awaits it before ANY launch action; CloudSync
    /// pushes and mutating intents are refused until it completes.
    @State private var onboarding: OnboardingStore
    /// Account-deletion orchestrator (App Store Guideline 5.1.1(v)) — stops live activity,
    /// deletes the private-CloudKit copies, wipes every local store + media + Keychain token,
    /// resets settings (re-arming onboarding), and mints a fresh identity. Injected into the
    /// environment for Settings ▸ Profile's "Delete Account" row. See AccountDeletionService.
    @State private var accountDeletion: AccountDeletionService
    @Environment(\.scenePhase) private var scenePhase

    // The App/Scene delegate receives background-URLSession launch events (iOS) + registers/
    // handles BGTasks (iOS); on macOS it only force-creates the background session. SwiftUI
    // instantiates the adaptor, so the delegate reaches the shared stores via
    // `TransferCoordinator.shared` (a process-wide singleton).
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #elseif os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #endif

    init() {
        #if DEBUG
        // Q25 test seam: DEBUG-only AND inert unless PDJ_DUMP_AM_TOKENS=1 (see AMTokenDump).
        AMTokenDump.startIfRequested()
        #endif
        // FIXTURE MEDIA SEAM: the JSON stores are per-launch ephemeral (every store's
        // launchURL), but the app-managed MEDIA folders were not — a leftover
        // sample-smp_fixture.m4a in the durable studio root gets re-adopted by
        // recoverOrphans() every fixture launch (the fixture-wiped StudioStore forgets its
        // ids), auto-filed into the Pocket DJ profile source, and minted as a fresh pdj_
        // catalog row dated NOW — which topped the Collection Timeline and grew Browse's
        // "select all" universe in UI runs (the 2026-09-02 44-failure sweep). Both override
        // seams already existed for unit tests; a fixture launch now uses them too, pointed
        // at a wiped temp root, so container files can never leak into a fixture catalog.
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("pdj-uitest-media", isDirectory: true)
            try? FileManager.default.removeItem(at: base)
            StudioFolders.appRootOverride = base.appendingPathComponent("studio", isDirectory: true)
            ProfileAudioFolders.rootOverride = base.appendingPathComponent("profile", isDirectory: true)
        }
        let app = AppModel()
        // ONE UserDefaults instance shared by settings + onboarding: launchDefaults()
        // re-wipes the fixture suite on EVERY call, so a second call would erase
        // whatever the first store persisted between the two constructions.
        let sharedDefaults = SettingsStore.launchDefaults()
        // Held for the scene: `.defaultAppStorage(sharedDefaults)` routes EVERY @AppStorage
        // key (pdj.playlists.mode, collapse states, …) through this same instance — fixture
        // launches get the ephemeral suite, production gets .standard unchanged. Without it,
        // @AppStorage read UserDefaults.standard even under PDJ_USE_FIXTURE, so one test
        // tapping the Playlists "Shared" tab poisoned every later launch in the run (the
        // Yours-only seeded rows never rendered — ~24 of the 44 sweep failures).
        launchDefaultsInstance = sharedDefaults
        // SCREENSHOT SEAM (`PDJ_NP_EXPANDED=1`): raise the full-bleed Now Playing overlay instead
        // of the docked sidebar strip. These two fractions are plain @AppStorage keys defaulting to
        // 0 (= docked), and on iPhone the selected section is pushed OVER the sidebar deck, so a
        // capture of the deck is otherwise impossible without walking Back through the stack.
        // Written HERE because @AppStorage resolves against `sharedDefaults` the moment the scene
        // builds — a later write would not be seen by the first render. Also normalizes the two
        // persisted view-state keys the deck's shape depends on, so a simulator that last ran
        // collapsed cannot silently produce a thin-strip screenshot.
        if ProcessInfo.processInfo.environment["PDJ_NP_EXPANDED"] == "1" {
            sharedDefaults.set(1.0, forKey: NowPlayingResize.portraitFractionKey)
            // FULL width, not a fraction: on a wide window a partial panel leaves the section
            // rendering beside it, which reads as clutter in a marketing shot (and was what made
            // the visionOS deck look "see-through" before the opaque substrate landed).
            sharedDefaults.set(1.0, forKey: NowPlayingResize.wideFractionKey)
            sharedDefaults.set(false, forKey: "nowPlayingCollapsed")
            // Played list OFF: at full height its header scrolls up under the floating ＋ button
            // and collides with it, and hiding it lets the record cluster centre properly. Up Next
            // still carries the "this is a real set" signal.
            sharedDefaults.set(false, forKey: "nowPlayingShowPlayed")
        }
        let settings = SettingsStore(defaults: sharedDefaults)
        #if os(iOS) || os(macOS)
        // Stream remote (`pocketdj remote`): off unless the owner turned it on in Settings.
        // A fixture launch stays off the network unless the pairing walk asks for it (PDJ_REMOTE=1).
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil || ProcessInfo.processInfo.environment["PDJ_REMOTE"] == "1" {
            let remoteCommands = RemoteCommandExecutor(services: { IntentServices.shared })
            RemoteControlServer.shared.execute = { await remoteCommands.handle($0) }
            if UserDefaults.standard.bool(forKey: RemoteControlServer.enabledKey) { RemoteControlServer.shared.setEnabled(true) }
        }
        #endif
        #if os(macOS)
        // pocketdj command-line agent: publish enabled.json and (when allowed) open the socket, so
        // the CLI works against the full app too. Skipped for fixture/UI-test launches.
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil {
            CLIAgentBootstrap.ripConfig = { [weak settings] in
                guard let settings, !settings.ripServerURL.isEmpty else { return nil }
                return .init(url: settings.ripServerURL, token: settings.ripToken)
            }
            // Control surface: the live stores, resolved when a request arrives (IntentServices is built below).
            CLIAgentBootstrap.controlBackend = { CLIControlBackendLive(IntentServices.shared) }
            CLIAgentBootstrap.ripBackend = { IntentServices.shared.map { CLIRipBackendLive($0.rips) } }
            CLIAgentBootstrap.startForFullApp(enabled: settings.cliAccessEnabled)
            settings.onCLIAccessChange = { CLIAgentBootstrap.setEnabled($0) }
            // A Terminal consent (--pocketdj-enable-cli) changes the defaults while we run: re-read them.
            CLIAgentBootstrap.onAccessChangedElsewhere = { [weak settings] in settings?.reloadCLIAccessFromDefaults() }
            CLIAgentBootstrap.observeAccessChanges()
        }
        #endif
        // ── Zero-to-hero onboarding (first install / reinstall) ── decided ONCE,
        // HERE, before any store can persist: the decision reads the settings blob's
        // pre-construction presence (existing users updating in never see the flow).
        let onboarding = OnboardingStore(defaults: sharedDefaults,
                                         hadPersistedSettings: settings.hadPersistedSettings,
                                         skipsAppleMusic: { [weak settings] in settings?.useAppleMusic == false })
        let edits = EditsStore(fileURL: EditsStore.launchURL())
        let collections = CollectionsStore(fileURL: CollectionsStore.launchURL())
        let musicSync = MusicSyncClient()
        let rips = RipsStore()
        let blackCredits = BlackArtistCredits()
        // EVENT-DRIVEN cloud timbre: songs added to a collection get analysed so the rec engine
        // gets smarter with use. Hung off CollectionsStore.save() (the single mutation funnel),
        // queued on disk, drained fire-and-forget — never blocking an add, safe offline.
        let timbreEnrollment = TimbreEnrollment(fileURL: TimbreEnrollment.launchURL())
        timbreEnrollment.send = { [weak rips] ids in await rips?.requestTimbreAnalysis(ids) ?? false }
        collections.timbreEnrollment = timbreEnrollment
        timbreEnrollment.drain()          // anything queued while offline goes out at launch
        let player = PlayerEngine()
        let streaming = StreamingStore()
        let amProvider = streaming.appleMusicProvider ?? AppleMusicProvider()
        // Lazy streaming cover art: resolve an album's art via the Apple Music provider
        // (recognize one of its tracks by catalog id → its artwork URL). Ready only when
        // the provider can resolve; both gated so the default build never hits the network.
        // Built BEFORE the artwork provider closure below because it is its fallback lane.
        let albumArt = AlbumArtworkStore(
            ready: { amProvider.canResolve },
            resolve: { song in try await amProvider.artworkURL(for: song) },
            albumSearch: { title, artist in try await amProvider.albumArtwork(title: title, artist: artist) },
            defaults: .standard)
        _albumArt = State(initialValue: albumArt)
        // Lock-screen / Control Center Now Playing artwork: resolve the now-playing song id to its
        // album's cover-art URLs — bundled candidates, else the SAME streaming fallback the in-app
        // CoverImage uses (memoized per album in AlbumArtworkStore). Whichever engine currently
        // owns the card (PlayerEngine for normal playback, MixEngine while a Mix deck is playing —
        // see NowPlayingArbiter) fetches the first URL that decodes and attaches it to the card
        // (title/artist-only when nothing resolves). The fallback is what puts art on the card and
        // in CarPlay for the "Apple Music (Local)" catalog, whose albums ship NO artCandidates.
        let artworkURLsProvider: @MainActor (String) async -> [URL] = { [weak app, weak albumArt] songId in
            // A clean-only Mix deck plays `<base>_clean`: its art is the base song's album.
            guard let app, let album = app.album(forSongId: SongVariant.baseId(songId)) else { return [] }
            guard let albumArt else { return album.artCandidates }
            // priority: the card shows what's PLAYING — it must never queue behind a
            // car-connect stampede of browse-row resolves.
            return await albumArt.artURLs(for: album, app: app, priority: true)
        }
        player.artworkURLsProvider = artworkURLsProvider
        // Inject the shared background-transfer coordinator so Burn hands each song to a
        // background download task that survives suspend (nil in tests ⇒ the in-process loop).
        // macOS is NOT suspended like iOS, and the background `URLSession` (nsurlsessiond) path
        // doesn't reliably deliver downloads on Mac (burns stuck at "Burning 1 of N"). So on macOS
        // use the in-process serial loop, which runs to completion in the foreground.
        //
        // tvOS joins macOS on the in-process lane (Levi's live TV session 2026-09-02: a 391-track
        // zero-start mix run sat at "0 of 391" — the Mac signature exactly). tvOS's background
        // sessions never outlive the app anyway (no out-of-process continuation there), so the
        // background lane buys nothing on the TV, and a TV mixing IS foreground for the duration.
        #if os(macOS) || os(tvOS)
        let burns = BurnStore(rips: rips, transfers: nil, fileURL: BurnStore.launchURL())
        #else
        let burns = BurnStore(rips: rips, transfers: .shared, fileURL: BurnStore.launchURL())
        #endif
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: amProvider))
        let youtube = YouTubePlaybackProvider()
        youtube.enabled = { [weak settings] in settings?.youtubeEnabled ?? false }
        youtube.matcher = YouTubeMatcher()
        coordinator.youtube = youtube
        coordinator.appleMusicEnabled = { [weak settings] in settings?.useAppleMusic ?? true }
        coordinator.appleMusic.onWedgeReset = { [weak player] in player?.rearmSessionForAppleMusicReset() }
        // A streamed song reports its cover: keep it for that song's album on the device, so
        // History and song details can show the cover when the catalog lookup isn't available.
        coordinator.appleMusic.onArtwork = { [weak app, weak albumArt] songId, url, certainty in
            guard let app, let album = app.album(forSongId: songId),
                  certainty.mayStoreAlbumCover(ourAlbumTitle: album.name) else { return }
            albumArt?.remember(albumId: album.id, url: url)
        }
        _app = State(initialValue: app)
        _settings = State(initialValue: settings)
        // Debug capture persists across launches: a relaunch mid-repro starts a fresh session
        // immediately (the buffer is memory-only — see MixDiag / Settings ▸ Debug).
        if settings.debugLoggingEnabled { MixDiag.shared.start() }
        // Remote telemetry persists across launches too — the store is the truth, the logger
        // mirrors it (`DiagLog.telemetryEnabled`; the TestFlight/DEBUG gate applies inside).
        DiagLog.shared.telemetryEnabled = settings.remoteTelemetryEnabled
        // Remote debug (docs/design/remote-diag-requests.md): tap every diag line for incident
        // detection + the run marker; requests/push/incidents go live in `attach` below.
        DiagRemoteDebug.shared.install()
        // Remote endpoint config (docs/design/remote-endpoints.md): the active backend already
        // resolved synchronously (cached last-good → compiled-in); this fetches the latest doc in
        // the background (never blocks launch) and logs an `[endpoints]` diag line.
        EndpointResolver.refreshAndLog(force: true)
        #if os(macOS)
        // RECOVERY/DEMO seam: rebuild ledger entries from sidecar+audio pairs already in the
        // app-storage burns dir, on explicit request only (PDJ_ADOPT_ORPHANS=1). Same machinery
        // as the tvOS launch recovery below; macOS keeps it opt-in because a normal launch
        // must never adopt leftovers from an old test run. The demo-video walk seeds REAL
        // burned files by hardlink and relies on this to make them loadable.
        if ProcessInfo.processInfo.environment["PDJ_ADOPT_ORPHANS"] == "1",
           ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil {
            let adoptedMac = burns.adoptOrphanedBurns()
            DiagLog.shared.log("storage", "PDJ_ADOPT_ORPHANS: adopted \(adoptedMac) orphaned burned song(s)")
        }
        #endif
        #if os(tvOS)
        // tvOS storage recovery + field diagnostics (task #53).
        // 1) Ledger adoption: the pre-#53 ledger lived in App Support (unwritable on TV
        //    hardware) while the media lives in Caches — rebuild ledger entries for any
        //    burned files a lost ledger left orphaned. A healthy launch scans one directory
        //    listing and touches nothing.
        //    Fixture runs skip it: the UI-test ledger is a throwaway (`launchURL`), and a
        //    scan against the real sim burns dir would adopt leftover files into it.
        let adoptedBurns = ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil
            ? burns.adoptOrphanedBurns() : 0
        if adoptedBurns > 0 {
            DiagLog.shared.log("storage", "adopted \(adoptedBurns) orphaned burned song(s) from the Caches burns dir")
        }
        // 2) ONE write probe of App Support, so hardware TELLS us when the App-Support JSON
        //    stores (collections/play-stats/sessions/… — cloud-registered, self-healing)
        //    are actually running on their tmp fallback. The simulator hides this entirely.
        if !RipsStore.probeAppSupportWritable() {
            DiagLog.shared.log("storage",
                "App-Support write probe FAILED — App-Support JSON stores fall back to tmp this launch " +
                "(cloud-registered docs re-pull at launch; burn ledger + catalog cache live in Caches)")
        }
        #endif
        // Now Playing trace → the Settings ▸ Debug capture buffer (os_log is unconditional;
        // the mirror only adds lines to the exportable session while capture is on) — AND the
        // remote telemetry stream, where the 1 Hz card writes carry exactly the pos/dur/rate
        // facts a frozen-CarPlay-slider report needs from the field. `telemetry` is a no-op
        // with the toggle off, so the chain costs one call when idle.
        NPLog.mirror = {
            MixDiag.shared.append($0)
            DiagLog.shared.telemetry("np", $0)
        }
        _edits = State(initialValue: edits)
        _collections = State(initialValue: collections)
        _musicSync = State(initialValue: musicSync)
        _rips = State(initialValue: rips)
        _blackCredits = State(initialValue: blackCredits)
        _player = State(initialValue: player)
        _streaming = State(initialValue: streaming)
        _burns = State(initialValue: burns)
        _coordinator = State(initialValue: coordinator)
        // App-scoped Play-All sequencer (survives navigation — see the property comment).
        let setlistPlayer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        _setlistPlayer = State(initialValue: setlistPlayer)
        // F4 Now Playing mix mini-panel: a single-deck DSP engine sharing the SAME BurnStore (it
        // resolves the on-disk burned file + stems for the CURRENT track). The sequencer owns the
        // AVPlayer↔DSP hand-off, so wire it in here (app-scoped, like every other engine).
        let nowPlayingDSP = NowPlayingDSP(burns: burns)
        setlistPlayer.dsp = nowPlayingDSP
        _nowPlayingDSP = State(initialValue: nowPlayingDSP)
        // Durable playback session — the sequencer writes every structural change + a throttled
        // position refresh into it, so the deck survives force-quit/restart. No disk I/O here.
        let playbackSession = PlaybackSessionStore(fileURL: PlaybackSessionStore.launchURL())
        setlistPlayer.sessionStore = playbackSession
        // SHADOW DJ (stage A): the on-device performance log. Read off-main at launch; never synced.
        let performance = PerformanceStore(directory: PerformanceStore.launchDirectory())
        setlistPlayer.performance = performance
        Task { await performance.loadInBackground() }
        _playbackSession = State(initialValue: playbackSession)
        _lyrics = State(initialValue: LyricsStore())
        _demux = State(initialValue: DemuxStore())
        // App-scoped two-deck AVAudioEngine mix engine. Shares `burns` so a deck resolves the on-disk
        // burned file (+ holds its security scope) for the song it loads. Its `recorder` is the
        // app-side session store, wired here so every deck action is logged into the current session.
        let mixSessions = MixSessionStore(fileURL: MixSessionStore.launchURL())
        let mix = MixEngine(burns: burns)
        mix.recorder = mixSessions
        // STREAMING MODE: a deck asked for a ripped-but-not-downloaded song plays it while its
        // bytes arrive (the finished stream is adopted as an ordinary burn).
        let mixStreamer = MixStreamLoader(rips: rips, burns: burns)
        mixStreamer.onProgress = { [weak mix] songId in mix?.streamProgressed(songId) }
        // Never evicted to make room: what a Mix deck plays, AND the Now Playing current + next
        // rows (np-mix-mode §2.5 — the Mix tab's lane can't cancel the buffer a hand-off waits on).
        mixStreamer.pinnedIds = { [weak mix, weak setlistPlayer] in
            (mix?.streamingSongIds ?? []).union(setlistPlayer?.pinnedStreamIds ?? [])
        }
        // A song that is playing, coming up or on a deck never has its boundaries corrected under it.
        burns.songsInUse = { [weak mix, weak setlistPlayer, weak mixStreamer, weak player] in
            BurnStore.songsInUse(setlist: setlistPlayer, player: player, mix: mix, streamer: mixStreamer)
        }
        mix.streamer = mixStreamer
        // Now Playing stems stream through the same loader's stem lane (one transfer per song).
        setlistPlayer.dsp?.streamer = mixStreamer
        // STEM LOCK download lane: the next track's whole song (through this same loader — a
        // finished stream is adopted as a burn) paired with its stems, part by part in priority
        // order. Idle unless a session's Stem Lock carries stems.
        // NOW PLAYING MIX MODE (np-mix-mode phase 2) rides the same lane: the current + upcoming
        // rows made local (temporary burns), sized by these settings.
        setlistPlayer.prefetcher = NowPlayingPrefetcher.live(
            streamer: mixStreamer, burns: burns, rips: rips,
            isCatalogOwner: { [weak coordinator] in coordinator?.isCatalogOwner() ?? false })
        setlistPlayer.prefetchSongFetchable = { [weak mixStreamer] id in mixStreamer?.canStream(id) ?? false }
        setlistPlayer.prefetchedCutFile = { [weak mixStreamer] id in
            guard let s = mixStreamer?.stream(for: id), s.isComplete, !s.adopted, s.isCut,
                  let url = s.finalURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
        setlistPlayer.prefetchProgress = { [weak mixStreamer] id in
            guard let s = mixStreamer?.stream(for: id) else { return nil }
            if s.isComplete { return 1 }
            guard let total = s.expectedBytes, total > 0 else { return nil }
            return min(1, max(0, Double(s.bytesReceived) / Double(total)))
        }
        setlistPlayer.networkAvailable = { [weak mixStreamer] in mixStreamer?.networkAvailable ?? true }
        // NP MIX MODE phase 3: a ripped row STARTS in the DSP on its growing buffer stream (and a
        // presigned row moves onto it on the first control touch once it covers the playhead).
        setlistPlayer.openBufferStream = { [weak mixStreamer] id, title, artist in
            guard let mixStreamer, mixStreamer.canStream(id) else { return nil }
            return mixStreamer.open(id, title: title, artist: artist, origin: .buffer)
        }
        setlistPlayer.bufferStream = { [weak mixStreamer] id in mixStreamer?.stream(for: id) }
        setlistPlayer.cancelBufferStream = { [weak mixStreamer] id in mixStreamer?.cancelBuffer(id) }
        mixStreamer.addProgressListener { [weak setlistPlayer] id in setlistPlayer?.noteBufferStreamProgress(id) }
        // Mix / DJ Mode stay the way they were left, across plays and launches (this device only).
        // Fixture launches keep it in memory, so one UI test never sets up the next.
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil {
            setlistPlayer.loadModeMemory = { NPModeMemory.load() }
            setlistPlayer.saveModeMemory = { $0.save() }
        }
        setlistPlayer.mixModeSettings = { [weak settings] in
            guard let settings else { return (NPMixMode.defaultBufferAhead, .nextSong, false) }
            return (settings.npMixBufferAheadEffective, settings.npMixCellularPolicy, settings.npMixModeDefaultOn ?? false)
        }
        mix.artworkURLsProvider = artworkURLsProvider
        // Mix tab Volume Glide follows Settings ▸ Mixing wherever it is flipped (the Mix tab need
        // not be on screen; an intent / CarPlay / lock-screen auto-mix honours it too).
        mix.volumeGlideSetting = { [weak settings] in settings?.mixVolumeGlide ?? false }
        // F4: a Mix-tab session (deck / Auto-DJ) starting must tear down a live Now Playing mix
        // engagement — the panel hides then, so the DSP would otherwise keep rendering a hidden second
        // audio source. Setting this seam arms the sequencer's observation of `isRunning`/`autoMixing`.
        setlistPlayer.mixSessionActive = { [weak mix] in
            guard let mix else { return false }
            return mix.isRunning || mix.autoMixing
        }
        // P0-3: the launch task never materializes a parked mix behind a live set list (held or
        // sounding) — read-only view of the sequencer + coordinator.
        mix.setlistIsLive = { [weak setlistPlayer, weak coordinator] in
            (setlistPlayer?.isRunning ?? false) || coordinator?.activeBackend != nil
        }
        _mix = State(initialValue: mix)
        _mixSessions = State(initialValue: mixSessions)
        // Durable mix-deck session — the engine writes every structural deck / auto-queue change
        // + throttled playheads into it, so the Mix tab survives force-quit/restart. No disk I/O
        // here; RootView's launch task reads the snapshot (`restorePersistedMixIfIdle`).
        let mixDeckSession = MixDeckSessionStore(fileURL: MixDeckSessionStore.launchURL())
        mix.sessionStore = mixDeckSession
        _mixDeckSession = State(initialValue: mixDeckSession)
        // App-scoped audio recorder: captures the mix's house output into the current session's
        // folder. Shares the app's `mix` (audio tap) + `mixSessions` (metadata). Its session-folder
        // `settings` are wired HERE (not only from the Mix tab) so launch-time crash-orphan
        // recovery (RootView's task) can scan the user-picked folder too.
        let mixRecorder = MixRecorder(engine: mix, sessions: mixSessions)
        mixRecorder.settings = settings
        _mixRecorder = State(initialValue: mixRecorder)
        let playStats = PlayStatsStore(fileURL: PlayStatsStore.launchURL())
        _playStats = State(initialValue: playStats)
        // Decode-only (no library walk): the MusicKit capture that refreshes this is minutes long
        // on a 90k-song library and is an EXPLICIT action, never a launch-time one.
        //
        // `loadNow: false` keeps even the DECODE off the launch path — 2.8 MB of JSON is ~70 ms
        // (measured) of pre-first-frame main-thread work. `.task` below reads it off-actor and
        // bumps `revision`, which is what the Browse feed and the row badge key on.
        let amPlayBaseline = AMPlayBaselineStore(fileURL: AMPlayBaselineStore.launchURL(), loadNow: false)
        _amPlayBaseline = State(initialValue: amPlayBaseline)
        let playCounts = PlayCountService(baseline: amPlayBaseline, stats: playStats,
                                          runURL: PlayCountService.launchRunURL(),
                                          auditURL: PlayCountService.launchAuditURL())
        _playCounts = State(initialValue: playCounts)
        // Append-only play TIMELINE (History mode) — distinct from the aggregate playStats above.
        let playHistory = PlayHistoryStore(fileURL: PlayHistoryStore.launchURL())
        _playHistory = State(initialValue: playHistory)
        // Every play is stamped with whether a CarPlay scene was up (a listening-pockets feature:
        // the car is its own context even before places & trips is turned on).
        #if os(iOS)
        playHistory.carPlayProbe = { CarPlayController.current != nil }
        #endif
        // The on-device place/trip engine. Built + started HERE, early in init, so a background
        // relaunch for a CLVisit delivers into a live delegate (no-op unless opted in, iOS).
        let listeningLocation = ListeningLocationStore(fileURL: ListeningLocationStore.launchURL())
        listeningLocation.startIfEnabled()
        _listeningLocation = State(initialValue: listeningLocation)
        // Running/walking for the Pocket Wheel (opt-in; Noop provider off iOS).
        let listeningMotion = ListeningMotionStore(fileURL: ListeningMotionStore.launchURL())
        _listeningMotion = State(initialValue: listeningMotion)
        // Peer plays count toward the storage prune (Levi's call): the merged history answers
        // "when was this last played ANYWHERE", so a track played constantly on the Mac isn't first
        // out of the phone's download cache. Read at query time rather than folded into the
        // counter — a re-merge or a device restore would otherwise inflate it.
        playStats.peerLastPlayedAt = { [weak playHistory] songId in
            playHistory?.lastPlayedAtAnyDevice(songId)
        }
        // ── Skip tracking ────────────────────────────────────────────────────────────────────
        // The <50%-played advance-away rule lives in SkipTracker; the SetlistPlayer only
        // REPORTS transports (onAdvanceAway) + ~1 Hz positions (onPositionSample). A verdict
        // marks the history event (the per-entry flag) AND bumps the cumulative per-song total.
        let skipTracker = SkipTracker()
        _skipTracker = State(initialValue: skipTracker)
        skipTracker.history = playHistory
        skipTracker.noteSkip = { [weak playCounts] id in playCounts?.noteSkipped(id) }
        // …and every verdict / track change carries the played FRACTION (completed vs partial —
        // the other half of a listening-pockets outcome).
        skipTracker.noteListened = { [weak playHistory] id, fraction in
            playHistory?.noteListened(eventId: id, fraction: fraction)
        }
        // ── Smart Shuffle: the app-scoped LISTENING SESSION + the skip-adaptive outcome tap ──────
        // (docs/design/smart-shuffle.md). The controller outlives every run; the SkipTracker's
        // outcome stream (advance-away verdicts + natural ends — never a pause) feeds it, and each
        // outcome schedules a debounced re-plan of the not-yet-played tail.
        let smartShuffle = SmartShuffleController()
        setlistPlayer.smartShuffle = smartShuffle
        smartShuffle.onSessionChanged = { [weak setlistPlayer] in setlistPlayer?.smartSessionChanged() }
        skipTracker.onOutcome = { [weak smartShuffle, weak setlistPlayer] id, fraction, skipped in
            smartShuffle?.noteOutcome(songId: id, fraction: fraction, skipped: skipped)
            setlistPlayer?.scheduleSmartReplan(reason: skipped ? "skip" : "listen")
            if skipped { setlistPlayer?.djRoomChanged() }
        }
        setlistPlayer.smartShuffleSettings = { [weak settings] in settings?.smartShuffleSettings ?? SmartShuffleSettings() }
        setlistPlayer.stickyShuffleMode = { [weak settings] in settings?.stickyShuffleMode ?? .shuffle }
        setlistPlayer.onShuffleModeChosen = { [weak settings] mode in
            guard let settings, mode != .off else { return }
            let raw = mode == .smart ? "smart" : "shuffle"
            if settings.lastShuffleMode != raw { settings.lastShuffleMode = raw; settings.persist() }
        }
        setlistPlayer.onAdvanceAway = { [weak skipTracker] id, pos, dur in
            skipTracker?.noteAdvanceAway(songId: id, positionMs: pos, durationMs: dur)
        }
        setlistPlayer.onPositionSample = { [weak skipTracker] id, pos, dur in
            skipTracker?.samplePosition(songId: id, positionMs: pos, durationMs: dur)
        }
        // Keep the listening session alive ONLY while audio is actually playing (the position ticker
        // also runs while paused — touching there would defeat the 30-minute no-music reset).
        setlistPlayer.onAudiblePlayTick = { [weak smartShuffle] in smartShuffle?.touch() }
        // Replays that record NOTHING (repeat-one, per-track repeat, duplicate row, same-song
        // play-now — the rip path's same-id dedupe fires no onPlay) still restart from 0:00:
        // re-zero the tracker's high-water mark or pass 1's peak shields every ⏭ in pass 2.
        setlistPlayer.catalogNames = { [weak app] id in
            app?.songsById[id].map { (title: $0.name, artist: $0.artist) }
        }
        // NOW PLAYING DJ MODE (np-dj-mode): the Settings ▸ Mixing toggles, the Mix tab's shared
        // lead / fade / glide / skip fade, and the catalog facts the selector + transitions read.
        setlistPlayer.djModeSettings = { [weak settings] in settings?.djModeSettings ?? .allOn }
        settings.onDJSettingsChanged = { [weak setlistPlayer] in setlistPlayer?.replanPrefetch() }
        setlistPlayer.djTimings = { [weak settings] in
            guard let settings else { return DJMode.Timings() }
            return DJMode.Timings(lead: settings.autoMixLeadSeconds, fade: settings.autoMixFadeSeconds,
                                  glide: settings.mixGlideSeconds, skipFade: settings.skipFadeSeconds)
        }
        setlistPlayer.djSongFacts = { [weak app] id in
            guard let app, let song = app.songsById[SongVariant.baseId(id)] else { return nil }
            let album = song.albumId.flatMap { app.albumsById[$0] }
            let keys = RecVersionIdentity.creditArtistKeys(song.artist)
            return DJMode.SongFacts(bpm: song.bpm, camelot: song.camelot, genre: album?.genre,
                                    year: song.year ?? album?.year,
                                    artists: Set(keys.isEmpty ? [song.artist.lowercased()] : keys),
                                    mood: Set(song.sentimentKeywords ?? []))
        }
        let fixtureRun = ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil
        let djTimbre = DJTimbreTable { fixtureRun ? [:] : await TimbreCatalog.shared.vectors() }
        setlistPlayer.djEnergy = { djTimbre[SongVariant.baseId($0)] }
        #if os(iOS)
        setlistPlayer.djVolumeWatch = VolumeWatch { [weak setlistPlayer] delta in setlistPlayer?.djNoteVolume(delta: delta) }
        #endif
        setlistPlayer.onTrackRestart = { [weak skipTracker] id in
            skipTracker?.noteTrackRestarted(songId: id)
        }
        // A play the 30 s window COLLAPSED into an existing row is still the live playback —
        // re-point the tracker (History's live indicator) at that row, else it sits on
        // whatever recorded last while a different song is audibly playing.
        playHistory.onResume = { [weak skipTracker] event in
            skipTracker?.noteTrackResumed(event)
        }
        // ── Release feed (For You ▸ New) ─────────────────────────────────────────────────────
        // LAZY, ON-PLAY, NEVER SCHEDULED. The ONLY thing that starts a catalog request is a
        // recorded play, hooked here off `PlayHistoryStore.onRecord` — the one choke point every
        // play surface already funnels through, and one that fires only for plays the 30 s
        // re-count window did NOT collapse. Nothing about the feed runs on a render path.
        let releaseFeed = ReleaseFeedService()
        _releaseFeed = State(initialValue: releaseFeed)
        // The TTL is derived from the owner's OWN play counts for the artist (Apple exposes no
        // artist-popularity field), summed across the artist's catalog songs.
        releaseFeed.playsForArtist = { [weak app, weak playCounts] artistId in
            guard let app, let playCounts else { return 0 }
            return app.songIds(forArtistId: artistId).reduce(0) { $0 + playCounts.combinedPlayCount($1) }
        }
        // Don't offer him a record he already has. Applied on READ (not at fetch time) so an
        // album added today drops out of the feed immediately, with no refetch — see
        // `ReleaseFeedService.feed`.
        releaseFeed.ownsRelease = ReleaseFeedService.ownershipProbe(app: app)
        // …nor a DIFFERENT VERSION of one he has — the deluxe/bonus reissue and the remix single,
        // which carry their own store ids and so sail straight past the probe above (feature 6).
        releaseFeed.ownsReleaseVersion = ReleaseFeedService.versionProbe(app: app)
        // UI-test seam (double-gated — see `wantsUIFixture`): canned releases, so the New tile's
        // toolbar can be driven without a catalog request.
        if ReleaseFeedService.wantsUIFixture {
            releaseFeed.seedForTesting(ReleaseFeedService.uiFixtureEntries()
                + (ReleaseFeedService.wantsUIKindFixtures ? ReleaseFeedService.uiFixtureKindEntries() : [])
                + (ReleaseFeedService.wantsUIMultiFixture ? ReleaseFeedService.uiFixtureMultiEntries() : []))
            // The albums/singles mode is set at launch (missing → everything), so a test that
            // leaves "Albums only" behind can't leak it into the next through persisted defaults.
            settings.newReleaseKindFilter = .from(ProcessInfo.processInfo.environment["PDJ_NEW_KIND"])
        }
        playHistory.onRecord = { [weak app, weak releaseFeed, weak skipTracker] event in
            // Skip tracking: this event IS the live "playing now" row — arm the tracker first.
            // (`onRecord` deliberately does not fire for 30 s-window collapsed re-notes; those
            // re-point the tracker at their existing row via `onResume` above instead.)
            skipTracker?.noteTrackStarted(event)
            // The play event carries an artist NAME; the catalog endpoint needs an artist ID.
            // That join is exactly what the index's `artists` table exists for — and a name it
            // cannot place simply doesn't trigger a check.
            guard let app, let releaseFeed else { return }
            let name = event.artist ?? app.songsById[event.songId]?.artist
            guard let name, let artistId = app.artistId(forArtistName: name) else { return }
            releaseFeed.noteArtistPlayed(artistId: artistId, name: name)
        }
        let forYouFeed = ForYouFeedStore()
        _forYouFeed = State(initialValue: forYouFeed)
        let collectionActivity = CollectionActivityStore(fileURL: CollectionActivityStore.launchURL())
        _collectionActivity = State(initialValue: collectionActivity)
        // ADD / REMOVE activity: the collections store fires `onActivity` from its user-facing
        // add/remove choke points (never from source-sync reconcile). Record synchronously here.
        collections.onActivity = { [weak collectionActivity] hook in
            collectionActivity?.record(kind: hook.kind == .add ? .add : .remove,
                                       itemId: hook.itemId, itemTitle: hook.itemTitle,
                                       itemArtist: hook.itemArtist,
                                       collectionId: hook.collectionId, collectionKind: hook.collectionKind,
                                       collectionName: hook.collectionName)
        }
        // Batch adds/removes (multi-select, drag-&-drop, paste) emit ONE batch so the log is
        // encoded + written ONCE per gesture — the per-hook path above costs a full-document
        // write each, which a select-all-sized batch must never pay per song.
        collections.onActivityBatch = { [weak collectionActivity] hooks in
            collectionActivity?.recordBatch(hooks.map {
                CollectionActivityStore.BatchEntry(kind: $0.kind == .add ? .add : .remove,
                                                   itemId: $0.itemId, itemTitle: $0.itemTitle,
                                                   itemArtist: $0.itemArtist,
                                                   collectionId: $0.collectionId,
                                                   collectionKind: $0.collectionKind,
                                                   collectionName: $0.collectionName)
            })
        }
        let timelineCues = TimelineCueStore(fileURL: TimelineCueStore.launchURL())
        _timelineCues = State(initialValue: timelineCues)
        let storage = StorageManager(burns: burns, playStats: playStats, settings: settings)
        _storage = State(initialValue: storage)
        // ── Studio (Performance tab) stores + engines ──────────────────────────
        // All app-scoped for the same two reasons as the Mix stack: audition/recording/
        // instrument state must survive tab switches, and cross-wiring happens HERE (not in a
        // view task) so background App-Intent launches and the exit bridge find working stores.
        let studio = StudioStore(fileURL: StudioStore.launchURL())
        let studioEngine = StudioEngine()
        let studioMic = StudioMicRecorder()
        let instrumentEngine = InstrumentEngine()
        let instrumentPacks = InstrumentPackStore()
        _studio = State(initialValue: studio)
        _studioEngine = State(initialValue: studioEngine)
        _studioMic = State(initialValue: studioMic)
        _instrumentEngine = State(initialValue: instrumentEngine)
        _instrumentPacks = State(initialValue: instrumentPacks)

        // ── Collection mix downloader (Mix tab download pipeline) ──────────────
        // Created HERE (after the studio store — its resolver closure builds the same
        // MixResolver the Mix tab loads through). Composes existing primitives only.
        let mixDownloader = CollectionMixDownloader(engine: mix, burns: burns, rips: rips,
                                                    transfers: burns.transfers)
        mixDownloader.resolveRipIds = { [weak collections] source in
            guard let collections else { return [] }
            switch source {
            case .pocket(let id):   return collections.ripIds(forPocket: id)
            case .playlist(let id): return collections.ripIds(forPlaylist: id)
            case .setlist(let id):  return collections.ripIds(forSetlist: id)
            }
        }
        mixDownloader.resolveLoadables = { [weak app, weak collections, weak burns, weak studio, weak mix] source in
            guard let app, let collections, let burns, let studio else { return [] }
            return MixResolver(app: app, collections: collections, burns: burns, studio: studio,
                               streamable: { mix?.canStream($0) ?? false })
                .loadables(for: source)
        }
        mixDownloader.resolveSourceName = { [weak collections] source in
            guard let collections else { return nil }
            switch source {
            case .pocket(let id):   return collections.pocket(id)?.name
            case .playlist(let id): return collections.playlist(id)?.name
            case .setlist(let id):
                guard let s = collections.setlist(id) else { return nil }
                return s.name ?? "Set list"
            }
        }
        mixDownloader.declaredMemberCount = { [weak collections] source in
            collections?.declaredMemberCount(for: source) ?? 0
        }
        mixDownloader.catalogSongCount = { [weak app] in app?.songsById.count ?? 0 }
        mixDownloader.catalogIsLoading = { [weak app] in app.map { $0.state != .loaded } ?? false }
        mixDownloader.otherAudioActive = { [weak setlistPlayer] in setlistPlayer?.isRunning == true }
        // A clean-only crate's download ids are `<base>_clean`: the catalog knows the BASE song.
        mixDownloader.songLengthSeconds = { [weak app] id in
            (app?.songsById[SongVariant.baseId(id)]?.length).map { Double($0) / 1000 }   // catalog length is ms
        }
        mixDownloader.songTitleArtist = { [weak app] id in
            let song = app?.songsById[SongVariant.baseId(id)]
            return (title: song?.name ?? id, artist: song?.artist ?? "")
        }
        _mixDownloader = State(initialValue: mixDownloader)

        // ── Store cross-wiring ─────────────────────────────────────────────────
        // Wired HERE (not in RootView.task) so an App Intent that background-launches
        // the app — Siri/Shortcuts with no scene — finds working stores. RootView.task
        // keeps only launch ACTIONS (manifest refresh, reconcile, catalog load).
        app.settings = settings   // the live multi-source config, read by loadIfNeeded()
        app.edits = edits         // overlay local metadata edits
        collections.app = app     // give realize()/playNow() the catalog to resolve ids
        collections.blackCredits = blackCredits   // "Black artists only" credit list (BlackOnly)
        // A list that installs late (launch fetch or a play-time reload) re-decides a running queue.
        // The crate downloads and the auto-mix membership are computed from the list too, so they re-decide.
        blackCredits.onLoaded = { [weak setlistPlayer, weak mix, weak mixDownloader] in
            setlistPlayer?.reapplySessionGatesToUpcoming()
            mix?.reapplyBlackGateToUpcoming()          // a landing re-decides Mix's upcoming decks too
            mixDownloader?.catalogDidChange()           // crate downloads re-resolve their membership
        }
        // Readiness seams (blind = credits not loaded OR catalog empty), and the switch's reach into Mix.
        collections.blackSessionOn = { [weak setlistPlayer] in setlistPlayer?.blackOnlySession ?? false }
        collections.onBlackOnlyChanged = { [weak setlistPlayer, weak mix] in
            setlistPlayer?.reapplySessionGatesToUpcoming()
            mix?.reapplyBlackGateToUpcoming()
        }
        setlistPlayer.blackCatalogLoaded = { [weak app] in !(app?.songsById.isEmpty ?? true) }
        setlistPlayer.requestBlackCredits = { [weak blackCredits] in Task { await blackCredits?.load() } }
        setlistPlayer.onBlackOnlySessionChanged = { [weak mix] in mix?.reapplyBlackGateToUpcoming() }
        // Mix: the gate is active per row (session switch OR that row's own collection flag); blind = not ready.
        mix.blackSessionOn = { [weak setlistPlayer] in setlistPlayer?.blackOnlySession ?? false }
        mix.blackCrateFlagged = { [weak collections] id in collections?.isCollectionBlack(id) ?? false }
        mix.blackGate = { [weak collections] id, origin in
            // Judged by the BASE song: a `<base>_clean` row is the same artist as its base.
            !(collections?.blackOnlyFiltered([SongVariant.baseId(id)], on: collections?.isCollectionBlack(origin) ?? false).isEmpty ?? true)
        }
        mix.blackBlind = { [weak collections] in collections?.blackBlind ?? true }
        collections.performerName = settings.pocketDJName   // artist stamped on performance items
        // Converted-collection source sync: every catalog assign (cache seed + refresh)
        // reconciles source-converted pockets + source-duplicated playlists with their
        // source playlists, gated by the global Settings toggle (per-item opt-outs live
        // on the items themselves).
        app.onCatalogAssigned = { [weak app, weak collections, weak settings, weak mixDownloader] in
            // A Mix crate run that began against a partial catalog re-resolves on every assign
            // (auto-recovers members that resolved late; flips the shortfall copy honestly).
            // Ahead of the converted-pocket guard: it must run whatever that toggle says.
            mixDownloader?.catalogDidChange()
            guard let app, let collections, settings?.syncConvertedPockets == true else { return }
            collections.syncConvertedCollections(with: app.indexPlaylists)
        }
        // …and again once the pass reaches `.loaded` (the launch assign runs while still
        // `.loading`; an unchanged refresh never assigns at all) so the shortfall copy flips.
        app.onCatalogLoaded = { [weak mixDownloader, weak setlistPlayer, weak mix] in
            mixDownloader?.catalogDidChange()
            setlistPlayer?.reapplySessionGatesToUpcoming()   // the catalog landing re-decides a blind run
            mix?.reapplyBlackGateToUpcoming()
        }
        // Feed the app-scoped sequencer the live device/cloud mode (read fresh per track).
        setlistPlayer.playbackMode = { [weak settings] in settings?.playbackMode ?? .cloud }
        // Let the sequencer snapshot each run's Play-History origin (source-kind + set name) at
        // play() time. GAME runs are resolved FIRST (their run tag names no collection), then
        // the collections' now-playing source.
        setlistPlayer.historyContextProvider = { [weak collections] id in
            Self.historyContext(forSourceSetlistId: id, collections: collections)
        }
        // …and the NAVIGABLE origin (kind + collection id) — the Up Next header's
        // collection button target, captured per run + persisted in the durable session.
        setlistPlayer.originProvider = { [weak collections] in
            collections?.originCollection(forSourceSetlistId: $0)
        }
        // EDITION selection: the ONE precedence function (EditionPolicy) applied to every
        // queue at `play()` — the collection's clean-only flag first, then the global
        // "Prefer explicit versions" tri-state, else unchanged. `cleanOnlyOrigin` supplies
        // rule 1's input for the run as a whole.
        setlistPlayer.cleanOnlyOrigin = { [weak collections] in
            collections?.isCleanOnly(sourceSetlistId: $0) ?? false
        }
        // Relaunch: the restored run's origin goes back into the collection store (see SetlistPlayer.restoreOrigin).
        setlistPlayer.restoreOrigin = { [weak collections] kind, id in
            _ = collections?.restoreNowPlayingOrigin(kind: kind, id: id)
        }
        // "Black artists only": the origin collection's flag + the session flag (SetlistPlayer). The keep
        // test is the pure rule over the live catalog and the credit list; never fails open.
        setlistPlayer.blackOnlyOrigin = { [weak collections] in
            collections?.isBlackOnly(sourceSetlistId: $0) ?? false
        }
        setlistPlayer.blackOnlyKeep = { [weak app, weak blackCredits] id in
            !BlackOnly.isSkipped(song: app?.songsById[SongVariant.baseId(id)], credits: blackCredits?.snapshot ?? .notLoaded)
        }
        // Clean-only with no clean cut: stays out of a clean-only run on OFF and on restore.
        setlistPlayer.cleanOnlyDrop = { [weak app] id in CleanOnly.isSkipped(app?.songsById[SongVariant.baseId(id)]) }
        // Credits seams for the notice + bounded (3 s) wait on a play made before the list loads.
        setlistPlayer.blackCreditsLoaded = { [weak blackCredits] in blackCredits?.loaded ?? false }
        setlistPlayer.awaitBlackCredits = { [weak blackCredits] timeout in
            await blackCredits?.awaitLoaded(timeout: timeout) ?? false
        }
        setlistPlayer.editionDecider = { [weak app, weak settings] songId, cleanOnly in
            EditionPolicy.decide(song: app?.songsById[songId],
                                 collectionCleanOnly: cleanOnly,
                                 preferExplicitRaw: settings?.preferExplicitVersionsRaw)
        }
        // O(1) probe for stampEditions' no-preference shortcut: with the tri-state unset the
        // decider is a guaranteed per-row no-op, so the full-queue stamp map can be skipped.
        setlistPlayer.editionDeciderActive = { [weak settings] in
            settings?.preferExplicitVersionsRaw != nil
        }
        // Value inputs for the OFF-MAIN stamp (`prepareStamped`) — the same catalog + raw
        // tri-state the decider above reads, as snapshots a detached task can carry.
        setlistPlayer.editionStampInputs = { [weak app, weak settings] in
            (app?.songsById ?? [:], settings?.preferExplicitVersionsRaw)
        }
        rips.settings = settings       // rip server URL + token come from settings
        musicSync.settings = settings  // AM-sync uses the SAME rip server URL + token
        // Give the BURN sidecar builder the catalog to resolve IndexSong/IndexAlbum.
        burns.lookup = { [weak app] id in (app?.songsById[id], app?.songsById[id]?.albumId.flatMap { app?.albumsById[$0] }) }
        burns.settings = settings   // Feature 2: resolve the user-picked burnt-music folder
        // The matching engine orders providers by a song's ORIGIN SOURCE — give it the
        // catalog's per-id source map so an Apple Music (Local) track tries Apple Music
        // streaming first. (Captured by closure; AppModel is a long-lived @Observable.)
        coordinator.sourceOfSong = { [weak app] id in app?.source(ofSong: id) }
        coordinator.appleMusicIdOfSong = { [weak app] id in app?.songsById[id]?.appleMusicId }
        // Edition plumbing: variant catalog-id lookup for cleanOnly-substituted plays, and
        // the TRI-STATE explicit-versions preference (raw: nil = never chosen ⇒ existing
        // songs stream their primary cut untouched — the substitution-default safety gate).
        coordinator.variantAppleMusicIdOfSong = { [weak app] id, v in
            app?.songsById[id]?.appleMusicId(for: v)
        }
        // …and the EDITION fields for an id-only play(), without which the coordinator's
        // minimal projection carries the primary id alone and the prefer-explicit
        // substitution can never be computed downstream (it silently streamed clean).
        coordinator.editionsOfSong = { [weak app] id in
            let s = app?.songsById[id]
            return (s?.explicit, s?.appleMusicIdExplicit, s?.appleMusicIdClean)
        }
        amProvider.preferExplicitVersions = { [weak settings] in settings?.preferExplicitVersionsRaw }
        // Play-tracking hooks — every surface that starts a song notes it to BOTH the aggregate
        // playStats (for the storage prune) AND the append-only playHistory timeline (History
        // mode). Both stores share a 30 s re-count window that absorbs the burned-play overlap
        // between rips + coordinator (they both fire for one burned play).
        //
        // History needs the CONTEXT the collapsed songId-only seam drops, so it is resolved here:
        //   • rips/coordinator (non-Mix): a play is attributed to the RUNNING sequencer's set
        //     (source-kind + name via collections.historyContext) when the sequencer is on that
        //     exact song; otherwise it's a standalone Browser single.
        //   • mix: source is .mix; the name is the Auto-DJ source (autoSourceLabel) during an
        //     auto-mix, else the current manual mix session's name.
        let recordNonMixHistory: (String) -> Void = { [weak playHistory, weak setlistPlayer, weak app] songId in
            guard let playHistory else { return }
            let title = app?.songsById[songId]?.name
            let artist = app?.songsById[songId]?.artist
            let context = Self.historyPlayContext(songId: songId, sequencer: setlistPlayer, runs: PocketRunStore.shared)
            playHistory.record(songId: songId, title: title, artist: artist, context: context)
        }
        // NORMALIZE to the base song id: a variant play via the rip path fires this hook with
        // the VARIANT id ("sng_…_clean") while the coordinator's hook fires the base — two
        // DIFFERENT ids, so the 30s per-id re-count window can't dedupe them and history/stats
        // gain ghost rows keyed to an id no catalog knows. Both hooks converging on the base id
        // restores the window's dedup AND keys the play to the real song (a plain id is a no-op).
        // A rip/burn/local-file play is OURS ALONE — Apple never sees it, so no snapshot can ever
        // retire it and it accumulates permanently (backend `.ripServer`).
        rips.onPlay = { [weak playCounts] in
            let id = SongVariant.baseId($0)
            guard PlayCountLedger.shared.shouldCount(songId: id) else { return }   // one count per play (PlayCountLedger)
            playCounts?.notePlayed(id, backend: .ripServer); recordNonMixHistory(id)
        }
        // A download asked for before the song had a file: the rip has now landed, so finish the
        // burn. Fires without the user returning to the row — that is what makes ⤓ on an unripped
        // track a real request rather than an error message.
        // NP Mix Mode phase 4: an Apple-Music-only row in the Mix Mode window was just ripped —
        // the lane re-plans so its song + stems buffer for the boundary.
        rips.onRipReady = { [weak burns, weak setlistPlayer] id in
            Task { await burns?.drainPendingAfterRip() }
            setlistPlayer?.noteRipLanded(id)
        }
        coordinator.onPlay = { [weak playCounts] songId, backend in
            // Defense in depth: the coordinator already reports statsId (the base id) for its
            // own variant plays — normalize anyway so no future call path can mint a ghost id.
            let id = SongVariant.baseId(songId)
            // The BACKEND is what keeps the lifetime total honest: an Apple Music stream is a play
            // Apple counts too, so it goes to the provisional bucket and is retired by the capture
            // that absorbs it, instead of being added a second time.
            guard PlayCountLedger.shared.shouldCount(songId: id) else { return }   // one count per play (PlayCountLedger)
            playCounts?.notePlayed(id, backend: backend); recordNonMixHistory(id)
        }
        // Mix / Auto-DJ outcomes: the SkipTracker never sees the decks, so the bridge maps each
        // deck play to its history event and applies the same <50% rule when the deck reports
        // why its track ended (CarPlay ⏭ during an auto mix is `remoteSkip` → `.skip`).
        let mixOutcome = MixPlayOutcomeBridge(history: playHistory)
        mixOutcome.noteSkip = { [weak playCounts] id in playCounts?.noteSkipped(id) }
        mix.onSongPlayed = { [weak playCounts, weak playHistory, weak mix, weak mixSessions, weak app] playedId, deck in
            // A clean-only crate's deck loads `<base>_clean`. Counts, history, the song's title/artist
            // and the run tag are all keyed to the BASE song, so every surface agrees with the rip path.
            let songId = SongVariant.baseId(playedId)
            // The Mix decks play LOCAL files only — never Apple Music.
            playCounts?.notePlayed(songId, backend: .ripServer)
            guard let playHistory else { return }
            let name = (mix?.autoMixing == true ? mix?.autoSourceLabel : nil) ?? mixSessions?.currentName
            // The Auto-DJ crate the track came from rides as `originCollectionId` (the session id
            // in `contextId` names a Mix session, not a collection) — the Pocket Wheel's colour.
            let origin = mix?.autoMixing == true ? mix?.autoOriginCollectionId(forSongId: songId) : nil
            let context = PlayHistoryStore.PlayContext(source: .mix, contextId: mixSessions?.currentId,
                                                       contextName: name, originCollectionId: origin,
                                                       pocketRun: PocketRunStore.shared?.mixTag(forSongId: songId,
                                                                                                label: mix?.autoSourceLabel))
            let event = playHistory.record(songId: songId, title: app?.songsById[songId]?.name,
                                           artist: app?.songsById[songId]?.artist, context: context)
            mixOutcome.notePlayed(deck: deck, songId: songId, event: event)
        }
        mix.onDeckTrackEnded = { songId, played, duration, reason, deck in
            mixOutcome.noteTrackEnded(deck: deck, songId: SongVariant.baseId(songId), played: played,
                                      duration: duration, reason: reason)
        }
        // The prune must never delete a file an engine holds OPEN: both Mix decks, the
        // inline/now-playing track, and the sequencer's current queue item are off-limits.
        // The temporary-asset sweep (np-mix-mode §3.5) reads the SAME set, extended with
        // everything about to play or still downloading: the Now Playing window (current + the
        // prefetch window, held/restored sessions included), the persisted session's window when
        // no session is live yet (a cold-launch sweep can run before the restore), the Mix
        // auto-queue's next tracks, live streams / claimed stem sets, and the prefetch lane's
        // in-flight + pending steps.
        storage.protectedSongIds = { [weak mix, weak rips, weak setlistPlayer, weak mixStreamer,
                                      weak playbackSession] in
            var ids = Set<String>()
            if let m = mix {
                if let a = m.loaded(.a)?.songId { ids.insert(a) }
                if let b = m.loaded(.b)?.songId { ids.insert(b) }
                ids.formUnion(m.autoUpcomingSongIds.prefix(SetlistPlayer.prefetchAhead + 1))
                ids.formUnion(m.streamingSongIds)
            }
            if let np = rips?.nowPlaying?.songId { ids.insert(np) }
            if let sp = setlistPlayer, sp.isRunning, sp.index < sp.queue.count {
                // BOTH ids: a substituted row's burned file lives under the VARIANT id
                // (`resolveId`) while the deck reports the base one, so protecting only the
                // base would leave the file the player has open eligible for eviction.
                ids.insert(sp.queue[sp.index].id)
                ids.insert(sp.queue[sp.index].resolveId)
                // And the file that sounds, when it is a single over the row.
                if let shown = sp.nowShowingItem { ids.insert(shown.id); ids.insert(shown.resolveId) }
                ids.formUnion(sp.protectedWindowSongIds())
            } else if let session = playbackSession {
                // The held / persisted session's window — Mix Mode's (larger) one included.
                ids.formUnion(session.windowSongIds(ahead: max(SetlistPlayer.prefetchAhead,
                                                               settings.npMixBufferAheadEffective)))
            }
            if let pf = setlistPlayer?.stemLockPrefetcher { ids.formUnion(pf.activeSongIds) }
            if let ms = mixStreamer { ids.formUnion(ms.activeSongIds) }
            return ids
        }
        // A hold landing may push the temporary footprint over the buffer cap (2 GB default).
        burns.onTemporaryHoldsChanged = { [weak storage] in storage?.scheduleCapSweepIfNeeded() }
        // Mix Mode OFF → the cap check (np-mix-mode §3.5); the DISK GUARD before every buffer
        // step: ≥ 1 GB free and the temporary footprint under the cap, evicting the
        // soonest-expiring unprotected buffer first; a step that still doesn't fit is skipped.
        setlistPlayer.onMixModeOff = { [weak storage] in storage?.scheduleCapSweepIfNeeded() }
        setlistPlayer.prefetcher?.diskGuard = { [weak storage] step in
            guard let storage else { return true }
            return await storage.admitBufferStep(step.description)
        }
        #if os(iOS)
        // Let the BGAppRefreshTask reconcile the rips manifest while backgrounded (the rip
        // itself is server-side; this only catches up the client's "ripped" view).
        RipReconcileBridge.shared.refresh = { [weak rips] in await rips?.refreshManifest() }
        // Let the daily storage-prune BGTask reach the live prune engine (gate included).
        StoragePruneBridge.shared.prune = { [weak storage] in
            // The temporary-asset expiry sweep rides the same BG task — NOT gated on the soft
            // cap (the TTL is on by default); its own 60-min gate + no-holds fast exit apply.
            await storage?.sweepTemporaryIfDue(reason: "bgtask")
            await storage?.pruneIfDue()
        }
        #endif
        // ── Studio cross-wiring ────────────────────────────────────────────────
        // The store resolves per-family folder bookmarks through settings; the mic recorder
        // files finished/auto-stopped samples into the store and resolves the samples-folder
        // bookmark itself (the MixRecorder.settings pattern — pushed here, not from a view,
        // so launch-time orphan recovery can scan the user-picked folder too).
        studio.settings = settings
        studioMic.store = studio
        studioMic.settings = settings
        // Storage sweeps must never delete the file a recorder holds OPEN — and EITHER capture
        // engine can own the in-flight file (a mic sample take or an instrument take), so the
        // store's active-take guard asks both.
        studio.activeTakeFileName = { [weak studioMic, weak instrumentEngine] in
            studioMic?.activeTakeFileName ?? instrumentEngine?.activeTakeFileName
        }
        // Engine-ended instrument takes (engine outage / interruption / media reset / writer
        // death) are FILED, never dropped — the partial audio + events are data (the
        // MixRecorder auto-file doctrine). The view files clean stops itself; this callback
        // is exclusively the unattended path.
        instrumentEngine.onTakeAutoStopped = { [weak studio] result in
            studio?.addTake(StudioTake(autoFiled: result))
        }
        // Collections ↔ Studio seams (spec §8's per-consumer table): `studioLookup` feeds
        // counts/runtime/playNow snapshots + realize's synthetic entries (metadata only, no
        // disk touch); `studioResolve` is SetlistPlayer's playback branch (scope-held local
        // file). Camelot stays nil in v1 — loops inherit bpm from their grid, key inheritance
        // is a documented follow-up, and Harmonics drops nil axes safely.
        collections.studioLookup = { [weak studio] id in
            guard let info = studio?.displayInfo(forStudioId: id) else { return nil }
            // The detected key (Camelot) rides the lookup so a performance item snapshots with its
            // harmonic data — realize's Harmonics + Mix-glide can then see it.
            return (title: info.title, lengthMs: info.lengthMs, bpm: info.bpm,
                    camelot: studio?.camelot(forStudioId: id))
        }
        // Mix decks resolve performance items (audio + beat grid + detected key) through the same
        // studio store — so a sample/loop/sequence/instrumental in a pocket loads onto a deck with
        // its pulse/beat-sync grid + harmonic key.
        mix.studioResolve = { [weak studio] id in studio?.localURLForPlayback(id: id) }
        mix.studioMixInfo = { [weak studio] id in studio?.mixInfo(forStudioId: id) }
        setlistPlayer.studioResolve = { [weak studio] id in
            studio?.localURLForPlayback(id: id)
        }
        // Orderly exits (macOS Cmd-Q / iOS willTerminate) finalize + FILE an in-flight take —
        // without this every quit-mid-recording relied on next-launch orphan recovery. The flush
        // is what makes the filing DURABLE: addRecording persists via an async actor write that
        // loses the race with `.terminateNow`/exit().
        RecordingExitBridge.shared.finalize = { [weak mixRecorder, weak mixSessions,
                                                 weak studioMic, weak instrumentEngine, weak studio,
                                                 weak playbackSession] in
            mixRecorder?.stop()
            mixSessions?.flush()
            // The playback session rides the same bridge, for a reason specific to CarPlay: the
            // scenePhase `.background` flush lives on the SwiftUI window scene, so unplugging from
            // the head unit — which tears down the CarPlay scene, and on a phone that never had its
            // window scene foregrounded may end the process outright — could drop up to ~5 s of
            // position (the throttle window). This bridge is scene-independent. No-op unless a
            // session is actually live: `flush()` guards on `current`, which a mere restore no
            // longer establishes.
            playbackSession?.flush()
            // Studio's quit paths ride the same bridge: the mic recorder files + flushes its
            // own in-flight sample take; an in-flight INSTRUMENT take is stopped and filed
            // here (stopTake during the count-in is a cancel → nil, nothing to file), then the
            // studio document is flushed SYNCHRONOUSLY — addTake's normal save is the same
            // async actor write that loses the race with `.terminateNow`/exit().
            studioMic?.finalizeForExit()
            if let instrumentEngine, instrumentEngine.isRecordingTake {
                if let result = instrumentEngine.stopTake() {
                    studio?.addTake(StudioTake(autoFiled: result))
                }
                studio?.flush()
            }
        }
        // A stale-but-resolvable session-folder bookmark mints fresh data mid-resolve; persist it
        // back so it keeps resolving next launch (a stale bookmark eventually stops working —
        // which silently orphans every user-folder recording).
        SessionFolders.onStaleBookmark = { [weak settings] data in
            Task { @MainActor in
                settings?.sessionFolderBookmark = data
                settings?.persist()   // must land in UserDefaults NOW — no later persist() is
                                      // guaranteed to run before quit (macOS can sit on one section)
            }
        }
        // Same stale-bookmark re-mint doctrine, per Studio FAMILY: the fresh data must land in
        // the MATCHING settings field and hit UserDefaults immediately (an un-persisted re-mint
        // silently orphans every user-folder sample/loop/pattern on the next launch — the S6
        // lesson generalized).
        StudioFolders.onStaleBookmark = { [weak settings] family, data in
            Task { @MainActor in
                guard let settings else { return }
                switch family {
                case .samples: settings.samplesFolderBookmark = data
                case .loops: settings.loopsFolderBookmark = data
                case .sequences: settings.sequencesFolderBookmark = data
                case .takes: settings.takesFolderBookmark = data
                case .instruments: return   // always app-managed — no bookmark exists (spec §3)
                }
                settings.persist()
            }
        }

        // ── Jukebox Hero ───────────────────────────────────────────────────────
        // The session engine reads/edits the SAME app-scoped sequencer the Now Playing
        // panel drives; its matcher searches the Apple Music catalog through the SAME
        // provider instance streaming uses (guarded — silent empty results when the
        // account isn't linked). Seams wired BEFORE resumePersistedSession so a jukebox
        // that survived a relaunch comes back fully functional.
        let jukebox = JukeboxStore(app: app, sequencer: setlistPlayer, player: player,
                                   coordinator: coordinator, rips: rips,
                                   mix: mix, burns: burns)
        jukebox.settings = settings
        jukebox.searchAppleMusic = { [weak amProvider] term in
            guard let amProvider, amProvider.canSearch else { return [] }
            return (try? await amProvider.search(term, limit: 5)) ?? []
        }
        jukebox.resumePersistedSession()
        _jukebox = State(initialValue: jukebox)

        // ── Favorites (♥) + owner-only Apple Music two-way sync ───────────────
        // The store is gate-agnostic: it records intent and fires `onChanged`. The sync
        // service resolves `OwnerIdentity` once per launch and decides whether that intent
        // ever leaves the device — a non-owner's ♥ stay in their own profile, full stop.
        let favorites = FavoritesStore(fileURL: FavoritesStore.launchURL())
        // MusicDataRequest carries no macOS-unavailable annotation (unlike MusicLibrary's
        // writes), so the SAME transport serves every platform that can import MusicKit.
        // Availability is satisfied by the deployment targets (iOS 18 / macOS 15 / visionOS 2).
        #if canImport(MusicKit)
        let favoritesTransport: (any AppleMusicFavoritesTransport)? = MusicKitFavoritesTransport()
        #else
        let favoritesTransport: (any AppleMusicFavoritesTransport)? = nil
        #endif
        let favoritesSync = FavoritesSyncService(favorites: favorites, transport: favoritesTransport)
        // Two-way favorites is a per-install USER opt-in (parity fix): the push/pull writes only
        // to the requesting user's own account with their own Music-User-Token. Owner stays
        // always-on via the allowlist; everyone else flips the pane's Favorites toggle.
        favoritesSync.userOptIn = { [weak settings] in settings?.favoritesTwoWaySync ?? false }
        // Owner-seed adoption is a deliberate opt-in — never seed a public user's ♥ silently.
        favoritesSync.seedOptIn = { [weak settings] in settings?.applyOwnerFavoritesSeed ?? false }
        favoritesSync.enabled = { [weak settings] in settings?.useAppleMusic ?? true }
        // Owner gate for the passive rip fan-out (integrity audit): only the catalog owner may
        // auto-enqueue captures on the shared server. Reuses the favorites owner check. Wired
        // HERE (not at the coordinator block above) so `favoritesSync` is already constructed.
        coordinator.isCatalogOwner = { [weak favoritesSync] in favoritesSync?.isOwner == true }
        // The catalog seams (kept out of the service so it stays free of the data layer):
        // the id space the inbound pull asks about, and the reverse resolution of a loved
        // catalog id back to a PocketDJ song id.
        favoritesSync.catalogAppleMusicIds = { [weak app] in app?.appleMusicCatalogPairs() ?? [] }
        favoritesSync.songIdForAppleMusicId = { [weak app] id in app?.songId(forAppleMusicId: id) }
        // A ♥ tap reaches Apple Music NOW rather than at the next pass. `onChanged` fires only
        // for user-originated changes (never a cloud pull or the seed), and `pushNow` is a
        // silent no-op for a non-owner or a song with no Apple Music identity — so this is
        // safe to wire unconditionally on every install.
        favorites.onChanged = { [weak favoritesSync, weak collectionActivity, weak app, weak setlistPlayer] entry in
            setlistPlayer?.djLikesChanged()
            // HEART activity (F11): `onChanged` fires ONLY for user-originated toggles (never a
            // cloud pull / seed), so this is the exact user-only choke point. Synchronous record on
            // the main actor — NOT inside the AM-push Task — using `entry.favorited` to pick heart
            // vs unheart. A CarPlay ♥ routes through here too (no separate CarPlay add surface).
            collectionActivity?.record(kind: entry.favorited ? .heart : .unheart,
                                       itemId: entry.songId,
                                       itemTitle: app?.songsById[entry.songId]?.name)
            Task { await favoritesSync?.pushNow(entry) }
        }
        // Lock-screen ♥ (F10): the engine owns the system Now Playing card + the shared remote
        // command center, so it drives `MPRemoteCommandCenter.likeCommand`. These two closures are
        // the ONLY favorites/catalog knowledge it gets — the current track's id comes from the
        // engine's own `nowPlayingSongId`, its catalog id from `songsById` (nil ⇒ still favorited
        // local-only). Same injection pattern as `artworkURLsProvider` above.
        // The player may carry a clean variant id (`<base>_clean`): the favourite is the BASE song.
        player.toggleCurrentFavorite = { [weak player, weak favorites, weak app] in
            guard let player, let favorites, let raw = player.nowPlayingSongId else { return }
            let songId = SongVariant.baseId(raw)
            favorites.toggle(songId, appleMusicId: app?.songsById[songId]?.appleMusicId)
        }
        player.isCurrentFavorite = { [weak player, weak favorites] in
            guard let player, let favorites, let raw = player.nowPlayingSongId else { return false }
            return favorites.isFavorite(SongVariant.baseId(raw))
        }
        _favorites = State(initialValue: favorites)
        // DJ Mode leaves only a song that isn't liked and was heard before this play (np-dj-vibe §1.3).
        setlistPlayer.djIsLiked = { [weak favorites] id in favorites?.isFavorite(SongVariant.baseId(id)) ?? true }
        setlistPlayer.wireDJHistory(playHistory, tracker: skipTracker,
                                    playCount: { [weak playCounts] in playCounts?.combinedPlayCount($0) ?? 0 })
        _favoritesSync = State(initialValue: favoritesSync)

        // Bridge the Now Playing state to the widget extension (App Group snapshot + cover) and
        // wire the widget's ⏮/⏯/⏭/♥ buttons back to the sequencer + player + favorites. Uses the
        // SAME art resolver as the lock-screen card. Constructed AFTER `favorites` (which the ♥
        // needs) so it publishes with the favorite state from first launch.
        // The 👍/👎 log is built EARLY — before `WidgetSync` — because the widget's two thumb
        // buttons write to it, and a store handed over after the fact would leave a launch window
        // in which a widget tap silently did nothing.
        let recFeedback = RecFeedbackStore(fileURL: RecFeedbackStore.launchURL())
        _widgetSync = State(initialValue: WidgetSync(
            setlist: setlistPlayer, player: player, rips: rips, coordinator: coordinator,
            artCandidates: { [weak app] in app?.album(forSongId: $0)?.artCandidates ?? [] },
            favorites: favorites,
            appleMusicId: { [weak app] in app?.songsById[$0]?.appleMusicId },
            recFeedback: recFeedback,
            // The shape a rejection has to remember, denormalized onto the row at record time so
            // the negative evidence keeps working after the song's source is toggled off.
            recArtistKey: { [weak app] id in
                app?.songsById[id].map { PuzzleSimilarity.artistKey($0.artist) }
            },
            recGenre: { [weak app] id in
                SimilarityFamilies.canonicalGenre(
                    app?.songsById[id]?.albumId.flatMap { app?.albumsById[$0] }?.genre)
            }))
        // "Keep playing" supervisor — the setlist lane only this ship (Mix gets its own detector).
        let playbackSupervisor = PlaybackSupervisor(setlist: setlistPlayer, player: player, coordinator: coordinator)
        // (Not under XCTest: the host app's idle supervisor would abandon the shared dead-air
        // meter every second under tests that drive their own sequencer.)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { playbackSupervisor.start() }
        _playbackSupervisor = State(initialValue: playbackSupervisor)
        // Heartbeat watchdog (5 s): should-play-but-silent → keep-alive + rate-limited self-heal.
        let playbackWatchdog = PlaybackWatchdog(setlist: setlistPlayer, player: player, coordinator: coordinator)
        playbackWatchdog.start()
        _playbackWatchdog = State(initialValue: playbackWatchdog)
        // Resume when speaker reconnects (Settings ▸ Playback, default ON).
        setlistPlayer.resumeOnSpeakerReconnect = { [weak settings] in settings?.resumeOnSpeakerReconnect ?? true }
        // Standing safety buffer: rank by the listener's own plays / favorites / library, download
        // the ripped picks as TEMPORARY holds (buffer TTL — never pinned). Wi-Fi: the whole plan;
        // cellular: at most 2 songs, and only while nothing at all is ready; offline: none.
        setlistPlayer.seedAffinity = { [weak playStats, weak favorites, weak coordinator] id in
            MusicSeedSelector.affinity(playCount: playStats?.playCount(id) ?? 0,
                                       lastPlayedAtMs: playStats?.lastPlayedAt(id),
                                       favorite: favorites?.isFavorite(id) ?? false,
                                       inLibrary: coordinator?.isAppleMusicSourced(id: id) ?? false,
                                       nowMs: Date().timeIntervalSince1970 * 1000)
        }
        let safetyNetwork = StemLockNetworkMonitor()
        setlistPlayer.safetyBufferFetchLimit = { ready in
            switch safetyNetwork.current {
            case .unmetered: return .max
            case .expensive, .constrained: return ready == 0 ? 2 : 0
            default: return 0
            }
        }
        // A re-recorded song's saved file is replaced on its own, on an unmetered network only.
        burns.mayRefreshReplacedRips = { safetyNetwork.current == .unmetered }
        burns.onRecordingReplaced = { songId in
            for id in Set([songId, SongVariant.baseId(songId)]) {
                LoudnessCache.shared.forget(songId: id)
                AudioAnalysisCache.shared.forget(songId: id)
                SongMapCache.shared.forget(songId: id)
            }
        }
        setlistPlayer.safetyBufferFetch = { [weak burns] rows in
            guard let burns else { return }
            _ = await burns.bufferForSafety(rows)
        }
        // Remote debug: read-only snapshot sources for state/history/storage/dead-air requests
        // and incident bundles. Inert unless TestFlight/DEBUG + diag key + Remote telemetry.
        DiagRemoteDebug.shared.attach(.live(
            setlist: setlistPlayer, player: player, coordinator: coordinator, dsp: nowPlayingDSP,
            session: playbackSession, history: playHistory, burns: burns, supervisor: playbackSupervisor))
        // Display telemetry (docs/design/display-telemetry.md): the watch reads the model and the
        // other layers through closures (no observation), and compares only while the app is active.
        // One answer for "is something playing", shared by the expectations and the playing check.
        let displayPlaying: () -> Bool = { [weak player, weak coordinator] in
            guard let coordinator else { return false }
            return DisplayPlayback.isPlaying(
                onAppleMusic: coordinator.activeBackend == .appleMusic,
                onYouTube: coordinator.activeBackend == .youtube,
                appleMusicPlaying: coordinator.appleMusic.isPlaying,
                youtubePlaying: coordinator.youtube?.isPlaying ?? false,
                enginePlaying: player?.isPlaying ?? false)
        }
        let displayOwner: (PlaybackCoordinator?, PlayerEngine?) -> DisplayAudioOwner = { coordinator, player in
            guard let coordinator else { return .engine }
            return DisplayPlayback.owner(
                onAppleMusic: coordinator.activeBackend == .appleMusic,
                onYouTube: coordinator.activeBackend == .youtube,
                appleMusicPlaying: coordinator.appleMusic.isPlaying,
                youtubePlaying: coordinator.youtube?.isPlaying ?? false,
                enginePlaying: player?.isPlaying ?? false)
        }
        DisplayWatch.shared.sources = DisplayWatch.Sources(
            model: { [weak setlistPlayer, weak app] in
                guard let p = setlistPlayer, let item = p.nowShowingItem else { return nil }
                return DisplayLayer(songId: item.id,
                                    title: DisplayTitle.pick(catalogName: app?.songsById[item.id]?.name, queueTitle: item.title),
                                    coverAlbumId: app?.album(forSongId: item.id)?.id, at: .distantPast,
                                    altTitle: item.title)
            },
            audio: { [weak player, weak coordinator] in
                // Same owner rule as the playing check: Apple Music and YouTube rows own the audio through their providers.
                let owner = displayOwner(coordinator, player)
                if owner == .appleMusic {
                    guard let id = coordinator?.appleMusic.nowPlaying?.songId else { return nil }
                    return DisplayLayer(songId: id, title: nil, coverAlbumId: nil, at: .distantPast)
                }
                if owner == .youtube {
                    guard let id = coordinator?.youtube?.songId else { return nil }
                    return DisplayLayer(songId: id, title: nil, coverAlbumId: nil, at: .distantPast)
                }
                guard let id = player?.nowPlayingSongId else { return nil }
                return DisplayLayer(songId: id, title: nil, coverAlbumId: nil, at: .distantPast)
            },
            card: {
                guard let last = NowPlayingCardPublisher.shared.last, let title = last.title else { return nil }
                return DisplayLayer(songId: nil, title: title, coverAlbumId: nil, at: last.at)
            },
            // Whichever backend owns the audio: an Apple Music row never plays through the engine.
            expect: { [weak mix, weak coordinator] in
                DisplayExpectations(mixOwnsCard: mix?.isRunning ?? false, audioResolving: false,
                                    deckHeld: !displayPlaying())
            },
            playing: displayPlaying,
            backend: { [weak coordinator] in coordinator?.activeBackend?.rawValue ?? "none" },
            setlist: { [weak setlistPlayer] in
                setlistPlayer.map { String(UInt(bitPattern: ObjectIdentifier($0).hashValue), radix: 16) } ?? "none"
            })

        // ── Apple Music playlist write-back ────────────────────────────────────
        // Adding a song to a SOURCE (Apple Music) playlist writes locally and queues the
        // upstream half here. Device-local by design: it is an outbound intent log, NOT a
        // synced document — syncing it would make a second device replay a delivered write
        // and duplicate the track in the real Apple Music playlist.
        let playlistWriteBack = PlaylistWriteBack(fileURL: PlaylistWriteBack.launchURL(),
                                                  transport: PlaylistWriteBack.makeDefaultTransport())
        playlistWriteBack.enabled = { [weak settings] in settings?.useAppleMusic ?? true }
        // Catalog seam for the playlist JOIN: when the live library has several playlists by
        // the same name, these store ids are what tells them apart. Kept out of the queue so
        // it stays free of the data layer (the FavoritesSyncService idiom above).
        playlistWriteBack.appleMusicIdsForIndexPlaylist = { [weak app] indexPlaylistId in
            guard let app,
                  let source = app.indexPlaylists.first(where: { $0.id == indexPlaylistId })
            else { return [] }
            return source.songIds.compactMap { app.songsById[$0]?.appleMusicId }
        }
        _playlistWriteBack = State(initialValue: playlistWriteBack)
        // Two-way source sync (Levi 2026-07-22): a song added to a CONVERTED pocket or a
        // DUPLICATED playlist — not just via the Add sheet's "From your sources" row — writes
        // back to the real Apple Music library playlist it came from. Unconditional like the
        // source-row path (append-only + non-destructive), gated only on `canWriteBack`, so
        // macOS / not-yet-authorized just keeps the local add and never queues a dead job.
        collections.enqueueSourceWriteBack = { [weak playlistWriteBack] indexPlaylistId, playlistName, songId, appleMusicId, title, artist, album, durationMs in
            guard let wb = playlistWriteBack, wb.canWriteBack else { return false }
            let job = wb.enqueue(indexPlaylistId: indexPlaylistId, playlistName: playlistName,
                                 songId: songId, appleMusicId: appleMusicId,
                                 title: title, artist: artist, album: album, durationMs: durationMs)
            wb.runSoon()
            return job != nil
        }
        // Re-linking a pocket to a different source cancels the OLD source's still-undelivered
        // write-backs for that pocket's songs (so an offline add can't land in the wrong playlist).
        collections.cancelPendingWriteBacks = { [weak playlistWriteBack] indexPlaylistId, songIds in
            playlistWriteBack?.cancelPending(indexPlaylistId: indexPlaylistId, songIds: songIds)
        }
        // Batch adds ride `enqueueMany` (ONE queue prune/save + ONE drain kick for N songs) —
        // the per-song closure above would re-encode the whole queue file per id.
        collections.enqueueSourceWriteBackBatch = { [weak playlistWriteBack] items in
            guard let wb = playlistWriteBack, wb.canWriteBack else { return 0 }
            let queued = wb.enqueueMany(items)
            if queued > 0 { wb.runSoon() }
            return queued
        }
        // Consulted before parking a LARGE batch for confirmation — a session that can't
        // deliver upstream must never show the "add N songs to Apple Music?" dialog.
        collections.canWriteBackUpstream = { [weak playlistWriteBack] in
            playlistWriteBack?.canWriteBack ?? false
        }

        // ── Discover adds: provisional catalog entries (eventual consistency) ──
        // "＋ Add" makes the song a catalog citizen NOW; the nightly indexer's real
        // entry supersedes it later (AppModel.withDiscoverAdds → collections remap).
        let discoverAdds = DiscoverAddsStore(fileURL: DiscoverAddsStore.launchURL())
        discoverAdds.onAdded = { [weak app] song in app?.injectDiscoverAdd(song) }
        discoverAdds.onAlbumAdded = { [weak app] album in app?.injectDiscoverAlbumAdd(album) }
        // Batched album add: one rebuild for the whole fan-out (not one per track).
        discoverAdds.onAlbumBatchAdded = { [weak app] songs, album in
            app?.injectDiscoverAlbumBatch(songs: songs, album: album)
        }
        // Catalog-ADD History events for user ＋Add gestures (song or album), recorded straight into
        // the collection-activity timeline. User-origin only (never cloud-pull) — see the store's
        // `onUserCatalogAdd` doc — so a peer device's add isn't double-logged after the union sync.
        discoverAdds.onUserCatalogAdd = { [weak collectionActivity] items, libraryWrite in
            for it in items {
                collectionActivity?.record(kind: .catalogAdd, itemId: it.id, itemTitle: it.title,
                                           libraryWrite: libraryWrite)
            }
        }
        app.discoverAdds = discoverAdds
        // A superseded provisional id must be rewritten EVERYWHERE it is referenced — the
        // collections AND the favorites — or a ♥ made on a Discover add silently detaches
        // when the nightly indexer lands the real track under its permanent id.
        app.onDiscoverSupersede = { [weak collections, weak favorites] pairs in
            collections?.remapSongIds(pairs)
            favorites?.remapSongIds(pairs)
        }
        // "Remove from Library" → a catalog-REMOVE History event (the eject itself is inline in
        // AppModel.removeFromLibrary). User-origin by construction (only the row action calls it).
        app.onCatalogRemove = { [weak collectionActivity] itemId, itemTitle in
            collectionActivity?.record(kind: .catalogRemove, itemId: itemId, itemTitle: itemTitle)
        }
        rips.discoverAdds = discoverAdds
        rips.onDiscoverAlbumsRefreshed = { [weak app] updated, added, albums in
            await app?.refreshDiscoverRows(updated: updated, added: added, albums: albums)
        }
        _discoverAdds = State(initialValue: discoverAdds)

        // ── For You ▸ New like-adds ──────────────────────────────────────────────────────────
        // Built here (not beside `releaseFeed`) because the port needs `rips` + `streaming` and
        // the fixture port needs `discoverAdds`. Probes are the FEED'S OWN, so "owned by any path"
        // removes a liked row with no extra bookkeeping.
        let likedReleases = LikedReleasesStore(fileURL: LikedReleasesStore.launchURL())
        let likeAddPort: ReleaseAddPort = ReleaseFeedService.wantsUIFixture
            ? FixtureReleaseAddPort(adds: discoverAdds)
            : RipsReleaseAddPort(rips: rips, library: { [weak streaming] in
                streaming?.providers.libraryContributors.first })
        let likeAdder = NewReleaseLikeAdder(store: likedReleases, port: likeAddPort,
                                            transport: releaseFeed.catalogTransport)
        likeAdder.isOwned = { [weak releaseFeed] rel in
            guard let releaseFeed else { return false }
            if releaseFeed.ownsRelease?(rel.identity) == true { return true }
            if let t = rel.title, releaseFeed.ownsReleaseVersion?(rel.artistId ?? 0, rel.artistName, t) == true {
                return true
            }
            return false
        }
        likeAdder.acceptedProvider = { [weak recFeedback] in
            recFeedback?.acceptedInScope(ForYouTileRoute.Kind.new.rawValue) ?? [:]
        }
        // Which twin of a clean/explicit pair represents the record in New: the one he already
        // gave a verdict to, then his explicit preference (see `ReleaseFeedDedupe.collapse`).
        releaseFeed.hasVerdict = { [weak recFeedback] id in
            let scope = ForYouTileRoute.Kind.new.rawValue
            guard let recFeedback else { return false }
            return recFeedback.acceptedInScope(scope)[id] != nil
                || recFeedback.activeTombstones(scope: scope)[id] != nil
        }
        releaseFeed.prefersExplicit = { [weak settings] in settings?.preferExplicitVersions ?? false }
        if ReleaseFeedService.wantsUIFixture {
            // A like from "before this feature": accepted + cached metadata, never added. The
            // Liked section's UI tests resurface it (`rel:9000000004`, see `uiFixtureEntries`).
            let nowMs = Date().timeIntervalSince1970 * 1000
            if let e = ReleaseFeedService.uiFixtureLikedEntry(nowMs: nowMs),
               let rel = LikedRelease(entry: e, likedAtMs: nowMs - 86_400_000) {
                likedReleases.upsert(rel)
                recFeedback.record(songId: "rel:\(rel.storeId)",
                                   scope: ForYouTileRoute.Kind.new.rawValue,
                                   verdict: .accepted, surface: .tile)
            }
        }
        _likedReleases = State(initialValue: likedReleases)
        _newReleaseLikeAdder = State(initialValue: likeAdder)

        // ── Imported songs: provisional entries for cross-user transfers ───────
        // A portable playlist/pocket import whose songs live outside this device's
        // enabled sources materializes them as the "Imported" synthetic source — the
        // global rips manifest streams/burns/stems them by id (acceptance test A).
        let importedSongs = ImportedSongsStore(fileURL: ImportedSongsStore.launchURL())
        importedSongs.onAdded = { [weak app] songs, albums in
            app?.injectImported(songs: songs, albums: albums)
        }
        importedSongs.onUserCatalogAdd = { [weak collectionActivity] items in
            for it in items { collectionActivity?.record(kind: .catalogAdd, itemId: it.id, itemTitle: it.title) }
        }
        // A removal made on another device (applied by the sync merge) ejects from the live catalog too.
        importedSongs.onPeerRemoved = { [weak app] ids in
            for id in ids { app?.ejectCatalogSong(id: id) }
        }
        app.importedSongs = importedSongs
        collections.importedSongs = importedSongs
        _importedSongs = State(initialValue: importedSongs)
        let youtubeSongs = YouTubeSongsStore(fileURL: YouTubeSongsStore.launchURL())
        youtubeSongs.onAdded = { [weak app] songs, albums in
            app?.injectImported(songs: songs, albums: albums, source: YouTubeSongsStore.sourceName)
        }
        app.youtubeSongs = youtubeSongs
        _youtubeSongs = State(initialValue: youtubeSongs)

        // ── The on-device "Apple Music" library source (public-mode parity) ────
        // Levi 2026-07-29: "if you have enabled Apple Music and logged in then we should build
        // and sync with your iCloud profile an index for that source." Built by
        // AppleMusicLibraryIndexer (MusicKit reads, no server), folded in as a synthetic source
        // (playlist mirrors included), superseded row-by-row if the private catalog lands the
        // same track. Content changes are wholesale (playlists reorder) → full reload.
        let appleMusicLibrary = AppleMusicLibraryStore(fileURL: AppleMusicLibraryStore.launchURL())
        appleMusicLibrary.onChanged = { [weak app] in Task { await app?.reload() } }
        app.appleMusicLibrary = appleMusicLibrary
        // The refresh runner (also driven by the Apple Music pane's Get verb). Gated on the
        // SAME conditions everywhere: feature on + authorized + PUBLIC syncing (a private
        // user's library arrives via their own catalog — indexing it twice would only churn).
        app.refreshAppleMusicLibrary = { [weak appleMusicLibrary, weak settings] in
            guard let appleMusicLibrary, let settings,
                  settings.useAppleMusic, !settings.appleMusicPrivateSync,
                  AppleMusicLibraryIndexer.isAvailable else { return }
            let mark = appleMusicLibrary.lastAddedMs
            guard let result = try? await AppleMusicLibraryIndexer.index(since: mark) else { return }
            if mark == nil {
                appleMusicLibrary.replaceAll(songs: result.songs, albums: result.albums,
                                             playlists: result.playlists, lastAddedMs: result.maxAddedMs)
            } else {
                appleMusicLibrary.applyIncremental(songs: result.songs, albums: result.albums,
                                                   playlists: result.playlists, lastAddedMs: result.maxAddedMs)
            }
        }
        _appleMusicLibrary = State(initialValue: appleMusicLibrary)

        // ── User profile + iCloud session sync ─────────────────────────────────
        // The profile is the SYNCED identity (ProfileStore's NAME OWNERSHIP doctrine);
        // the sync service mirrors the session-data documents through the user's private
        // CloudKit DB so a beta tester's data follows their Apple ID across devices.
        let profile = ProfileStore(fileURL: ProfileStore.launchURL())
        profile.migrateIfNeeded(settingsName: settings.pocketDJName)
        // The per-profile "Pocket DJ" custom-audio source. Display name = the profile name (seeded
        // BEFORE onNameChanged is wired, so the seed never fires a spurious launch reload); `onAdded`
        // feeds saved/pulled items to the live catalog; a rename re-tags via a rebuild (onNameChanged).
        let profileSource = ProfileSourceStore(fileURL: ProfileSourceStore.launchURL())
        profileSource.profileName = profile.name.isEmpty ? ProfileSourceStore.defaultName : profile.name
        profileSource.onAdded = { [weak app] songs, albums in app?.injectProfileItem(songs: songs, albums: albums) }
        profileSource.onUserCatalogAdd = { [weak collectionActivity] items in
            for it in items { collectionActivity?.record(kind: .catalogAdd, itemId: it.id, itemTitle: it.title) }
        }
        profileSource.onNameChanged = { [weak app] in Task { await app?.reload() } }
        app.profileSource = profileSource
        _profileSource = State(initialValue: profileSource)
        // Stage 3 — the profileResolve playback seams: a `pdj_` item plays from its device-local
        // original in BOTH Now Playing (setlistPlayer) and the Mix decks (mix). `mix`/`setlistPlayer`
        // locals are already in scope; profileSource just entered scope above.
        mix.profileResolve = { [weak profileSource] id in profileSource?.localURLForPlayback(id: id) }
        setlistPlayer.profileResolve = { [weak profileSource] id in profileSource?.localURLForPlayback(id: id) }
        // Stage 7 — a profile item's stems drive the same per-stem DSP as burned stems (Now Playing + Mix).
        mix.profileStemResolve = { [weak profileSource] id in profileSource?.stemURLs(id: id) }
        nowPlayingDSP.profileStemResolve = { [weak profileSource] id in profileSource?.stemURLs(id: id) }
        // Stage 5 — auto-file every NEW sampler sample as a "Pocket DJ Samples" profile item (copies
        // its durable audio into the profile store; new-only, no backfill of existing samples). The
        // original's security scope is held across the off-main copy.
        studio.onSampleAdded = { [weak profileSource, weak studio] sample in
            guard let profileSource, let studio,
                  let h = studio.localURLForPlayback(id: sample.id) else { return }
            let dur = sample.effectiveDurationMs
            let bpm = sample.grid?.bpm
            Task {
                _ = await profileSource.ingest(kind: .sample, title: sample.name, originalURL: h.url,
                                               durationMs: dur > 0 ? dur : nil, stems: nil,
                                               bpm: bpm, key: nil, camelot: nil)
                h.release?()
            }
        }
        profile.onNameApplied = { [weak settings, weak collections, weak profileSource] name in
            settings?.pocketDJName = name
            settings?.persist()
            collections?.performerName = name
            profileSource?.profileName = name   // re-tag the Pocket DJ source + item artists (→ reload)
        }
        // A device whose profile already pulled a name (second device of the same Apple ID)
        // mirrors it into settings/collections now, before the first frame renders.
        if !profile.name.isEmpty, settings.pocketDJName != profile.name {
            settings.pocketDJName = profile.name
            settings.persist()
            collections.performerName = profile.name
        }
        // Per-user identity header (X-PocketDJ-Profile) on every authenticated server call:
        // give the rip-server + Apple-Music-sync clients the LIVE profile id, read FRESH per
        // request so a cloud-pulled name change — or a post-account-deletion fresh id — is
        // picked up immediately (weak so the id closures never retain the profile graph).
        rips.profileIdProvider = { [weak profile] in profile?.id ?? "" }
        setlistPlayer.performanceProfileId = { [weak profile] in profile?.id ?? "" }   // shadow-DJ: stamped on plays
        setlistPlayer.smartShuffle?.profile = { [weak profile] in profile?.id ?? "" }
        musicSync.profileIdProvider = { [weak profile] in profile?.id ?? "" }
        // Jukebox calls now carry X-PocketDJ-Profile too (host + client). Load the persisted list of
        // JOINED jukeboxes so they show on the Jukebox home (no auto-poll / no auto-present — a panel
        // polls only while it's open). The HOST session persists + resumes separately above.
        jukebox.profileIdProvider = { [weak profile] in profile?.id ?? "" }
        jukebox.loadJoinedSessions()
        _profile = State(initialValue: profile)

        // ── Remote (SharePlay Listen Together + Backseat) ───────────────────────
        // App-scoped so a session outlives tab switches: a speaker reconciles the SAME
        // app-scoped sequencer the Now Playing panel drives (one audio owner); the controller
        // only sends commands. Sessions are observed from launch (`startObservingGroupSessions`,
        // below — app-scoped, never tied to a window).
        let remote = RemoteSessionController(
            target: SetlistPlayerRemoteTarget(sequencer: setlistPlayer, coordinator: coordinator, player: player),
            resolver: .live(app: app),
            deviceName: RemoteDevice.name(owner: profile.name),
            platform: RemoteDevice.kind)
        _remote = State(initialValue: remote)
        // A Backseat CONTROLLER plays nothing: every local transport (panel, widget, lock screen,
        // AirPods, CarPlay, Siri, Browse ▶) is forwarded to the session instead.
        setlistPlayer.remoteControllerGate = { [weak remote] request in
            remote?.interceptLocalTransport(request) ?? false
        }
        // DJ Mode is SUSPENDED while a Remote session is attached (np-dj-mode §9): its early
        // fade-start advance and its re-ordering would fight the session's shared queue.
        setlistPlayer.remoteSessionActive = { [weak remote] in remote?.isActive ?? false }
        #if canImport(GroupActivities)
        remote.startObservingGroupSessions()
        #endif
        // Multiplayer Mix rides the SAME session: every device renders both decks locally from
        // shared state (its own burned / streamable files) — never streamed audio.
        let mixSync = MixSync(remote: remote, engine: mix,
                              resolve: MixSync.liveResolver(app: app, collections: collections, burns: burns,
                                                            studio: studio, engine: mix))
        // A variant deck (`<base>_clean`) is the clean cut: its Apple Music id is the clean id, not the primary.
        mixSync.appleMusicIdForSong = { [weak app] id in
            guard let song = app?.songsById[SongVariant.baseId(id)] else { return nil }
            if let parsed = SongVariant.parse(fromSongId: id) { return song.appleMusicId(for: parsed.variant) }
            return song.appleMusicId
        }
        _mixSync = State(initialValue: mixSync)

        // ── Games tab: scoreboard + Collectors Puzzle + Music with Friends ─────
        // Scoreboard + decision log are durable synced JSON (the PlayHistory union
        // doctrine); the puzzle engine reuses the app-scoped sequencer (one audio
        // owner); MwF rides the SAME jukebox broker settings + matcher seams.
        let gameScores = GameScoreboardStore(fileURL: GameScoreboardStore.launchURL())
        let puzzleDecisions = PuzzleDecisionStore(fileURL: PuzzleDecisionStore.launchURL())
        let puzzle = CollectorsPuzzleEngine(app: app, sequencer: setlistPlayer,
                                            collections: collections, favorites: favorites,
                                            playStats: playStats, scoreboard: gameScores,
                                            decisions: puzzleDecisions,
                                            defaults: CollectorsPuzzleEngine.launchDefaults())
        // What audio can start RIGHT NOW — the puzzle sampler prefers it so a round never
        // shows a card with nothing to play. Weak captures: the app owns these stores in
        // @State, so the closure reads them without adding a second retain cycle through the
        // engine (the `recEngine.puzzleEventsProvider` pattern).
        // LIFETIME plays for the sampler's play-count bias — Apple's baseline included, so
        // "favour/avoid what I play" reasons about a decade of listening instead of this app's
        // ~700 songs. Weak like the availability closure below.
        puzzle.playCountsProvider = { [weak playCounts] in playCounts?.snapshot() ?? [:] }
        puzzle.lastPlayedProvider = { [weak playCounts] in playCounts?.lastPlayedSnapshot() ?? [:] }
        // Gem Collector honours the SAME scoped, seven-day tombstone the For You tiles do — a 👎
        // on a crate's suggestions means "not for this crate" in the game too, so the app cannot
        // give two contradictory answers about one song in the same week.
        puzzle.recSuppressedProvider = { [weak recFeedback] collectionId in
            Set(recFeedback?.activeTombstones(scope: collectionId).keys ?? [:].keys)
        }
        puzzle.audioAvailability = { [weak rips, weak burns, weak coordinator] in
            CollectorsPuzzleEngine.AudioAvailability(
                ripManifest: rips?.manifest ?? [:],
                burnedIds: burns?.readyBurnedIds ?? [],
                canStreamAppleMusic: coordinator?.canStreamAppleMusic ?? false)
        }
        // The two LOCAL similarity signals that live outside the engine's own store list —
        // the playback-history graph and membership in OTHER collections. Both hand over raw
        // COW containers (the store memoizes the membership snapshot on its own revision), so
        // the derivations stay off the main actor in `PuzzleSampler.Inputs(raw:)`.
        puzzle.playHistorySnapshot = { [weak playHistory] in playHistory?.events ?? [] }
        puzzle.allCollectionMemberships = { [weak collections] in
            collections?.membershipSnapshotForSimilarity() ?? []
        }
        let friends = MusicWithFriendsStore()
        friends.settings = settings
        friends.appModel = app
        friends.collectionsStore = collections
        friends.scoreboard = gameScores
        friends.sequencer = setlistPlayer
        friends.searchAppleMusic = { [weak amProvider] term in
            guard let amProvider, amProvider.canSearch else { return [] }
            return (try? await amProvider.search(term, limit: 5)) ?? []
        }
        friends.push = PushRegistrationService.shared
        friends.profileIdProvider = { [weak profile] in profile?.id ?? "" }
        friends.profileNameProvider = { [weak profile] in profile?.name ?? "" }
        friends.loadPersisted()
        _gameScores = State(initialValue: gameScores)
        _puzzleDecisions = State(initialValue: puzzleDecisions)
        _recFeedback = State(initialValue: recFeedback)
        _puzzle = State(initialValue: puzzle)
        _friends = State(initialValue: friends)
        // Token receipt (first grant + rotation) re-registers every live MwF session;
        // a tapped push routes to the Games tab via the pendingOpenId consume.
        PushRegistrationService.shared.onToken = { [weak friends] hex in
            Task { @MainActor in friends?.updateDeviceToken(hex) }
        }
        NotificationRouter.shared.install()
        NotificationRouter.shared.onOpenMwFSession = { [weak friends] id in
            Task { @MainActor in friends?.pendingOpenId = id }
        }
        // ── Recommendation engine (WS-E) ───────────────────────────────────────
        // Batch-uploads deltas from the EXISTING stores (no new recording hooks) and serves
        // History ▸ For You + the Suggested-collections rows — ONLY while the Settings toggle
        // is on (default OFF; the service guards every network call).
        // Fixture guard (the cloudKitOff doctrine): a UI-test run that flips the toggle must
        // never write fixture data to the REAL endpoint — swap in a stub transport.
        let recClient: RecEngineClient
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            recClient = RecEngineClient(transport: { req in
                (Data("{}".utf8), HTTPURLResponse(url: req.url ?? Config.recEngineBase,
                                                  statusCode: 200, httpVersion: nil,
                                                  headerFields: nil)!)
            })
        } else {
            recClient = RecEngineClient()
        }
        let recEngine = RecommendationService(
            client: recClient, settings: settings, history: playHistory,
            favorites: favorites, activity: collectionActivity, collections: collections,
            profileIdProvider: { [weak profile] in profile?.id ?? "" })
        // WS-D (Games tab) seam, now CLOSED: the Collector's Puzzle decision log feeds the
        // engine through `PuzzleRecEventBridge` (only `assigned` filings leave the device —
        // see that file for why a skip must never ride this wire). Weak so the provider can
        // never keep the store's graph alive past the app; nil store ⇒ no puzzle events,
        // exactly the pre-merge behaviour.
        recEngine.puzzleEventsProvider = { [weak puzzleDecisions] sinceMs in
            puzzleDecisions?.recPuzzleEvents(sinceMs: sinceMs) ?? []
        }
        // LIFETIME plays as a cloud ranking signal. A 30-day play window is structurally blind to
        // the decade of listening Apple recorded before this app existed — feeding it in is what
        // lets For You say anything at all on an install whose recent history is empty. Uploaded
        // as a hash-gated SNAPSHOT into the user's OWN private profile state, never the shared
        // catalog. Weak, like every other seam here.
        recEngine.playCountsProvider = { [weak playCounts] in playCounts?.snapshot() ?? [:] }
        // ACCEPT / REJECT — the tuning loop's return path. Every 👍/👎, from any surface (the
        // tile, the deck, CarPlay, a widget), rides the SAME upload the plays do, so the cloud
        // ranking learns from the same decisions the on-device ranking already applied. Weak,
        // like every other seam here; nil store ⇒ nothing uploaded and the server scores exactly
        // as it did before feedback existed.
        recEngine.feedbackProvider = { [weak recFeedback] sinceMs in
            recFeedback?.recFeedbackEvents(sinceMs: sinceMs) ?? []
        }
        recEngine.lastPlayedProvider = { [weak playCounts] in playCounts?.lastPlayedSnapshot() ?? [:] }
        // Album nodes in collections expand to their tracklists (CollectionFlattener) — shared by
        // the rec snapshot, the listening-pockets membership upload and In the Pocket.
        let albumTracks: (Set<String>) -> [String: [String]] = { [weak app] ids in
            guard let app else { return [:] }
            var out: [String: [String]] = [:]
            for id in ids { if let a = app.albumsById[id] { out[id] = a.trackList } }
            return out
        }
        recEngine.albumTracksProvider = albumTracks
        let collectionsInput: () -> ListeningPocketsCollections.Input = {
            [weak collections, weak collectionActivity, weak app] in
            guard let collections else { return .init() }
            let activity = collectionActivity?.events ?? []
            let albums = ListeningPocketsCollections.referencedAlbumCandidates(
                pockets: collections.pockets, playlists: collections.playlists, activity: activity)
            let sources = (app?.indexPlaylists ?? []).map { (id: $0.id, name: $0.name, songIds: $0.songIds) }
            return .init(source: .init(pockets: collections.pockets, playlists: collections.playlists,
                                       sourcePlaylists: sources, albumTracks: albumTracks(albums)),
                         activity: activity)
        }
        // The CLOUD half of Gem Collector's similarity. It is a BOOSTER only: with the engine
        // off (the default) — or the route not deployed yet — this returns [] and the round
        // ranks entirely on device. Weak, like every other seam here.
        puzzle.cloudSimilarProvider = { [weak recEngine] ids in
            await recEngine?.similarSongs(toCollections: ids) ?? []
        }
        _recEngine = State(initialValue: recEngine)
        // ── Listening pockets ──────────────────────────────────────────────────
        // Per-play outcomes (finished / skipped / fraction, local time, surface, CarPlay, and —
        // opt-in, iOS — an opaque place/trip) upload to the pockets Lambda on the rec engine's
        // API, under the rec engine's consent AND key; the cloud finds the grooves and History ▸
        // Pockets shows them. Same fixture guard as the rec client: a UI-test run gets a stub
        // transport (and `PDJ_POCKETS_FIXTURE` serves canned results with no network at all).
        let pocketsClient: ListeningPocketsClient
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            pocketsClient = ListeningPocketsClient(transport: { req in
                (Data("{}".utf8), HTTPURLResponse(url: req.url ?? Config.listeningPocketsBase,
                                                  statusCode: 200, httpVersion: nil,
                                                  headerFields: nil)!)
            })
        } else {
            pocketsClient = ListeningPocketsClient()
        }
        let listeningPockets = ListeningPocketsService(
            history: playHistory, settings: settings,
            credentials: { [weak recEngine] in recEngine?.sharedCredentials() },
            provider: listeningLocation, client: pocketsClient)
        // `ctx` rides only while the places & trips TOGGLE is on — not merely while permission
        // happens to be granted (a revoked permission must not strip already-settled contexts).
        listeningPockets.locationOptedIn = { [weak listeningLocation] in listeningLocation?.isEnabled ?? false }
        // Motion-derived modes ride only while "Notice walking & running" is on (W4).
        listeningPockets.motionOptedIn = { [weak listeningMotion] in listeningMotion?.isEnabled ?? false }
        // Pockets × collections: the flattened membership snapshot + add history (ids only),
        // under the same opt-in as everything else this service sends.
        listeningPockets.collectionsProvider = collectionsInput
        // Places & trips exist only to feed pockets: when pockets (or the engine) turn off, so does
        // location — stop + erase, never collecting with nothing to feed. The launch check covers a
        // gate that closed without the Settings toggles (a settings reset, an older build).
        listeningPockets.onDisabled = { [weak listeningLocation] in listeningLocation?.setEnabled(false) }
        if !listeningPockets.isEnabled, listeningLocation.isEnabled { listeningLocation.setEnabled(false) }
        // "Delete cloud data" erases the pockets state too, with the credential that erased the
        // rec state (awaited, so the button's completion means both are gone).
        recEngine.onDeleteCloudData = { [weak listeningPockets] key, profileId in
            await listeningPockets?.deleteCloudData(key: key, profileId: profileId)
        }
        _listeningPockets = State(initialValue: listeningPockets)
        // ── In the Pocket ──────────────────────────────────────────────────────
        // The game bets on 3–4 songs for right now (time + day + — opt-in, iOS — the place/trip
        // GUESS) from the pocket results + history, plays them through the shared sequencer,
        // tracks them via the history log's skip/fraction verdicts, and hands finished rounds to
        // the pockets flush as labelled training data (same gate, same key, `/pockets/rounds`).
        let inThePocket = InThePocketStore(history: playHistory, scoreboard: gameScores,
                                           fileURL: InThePocketStore.launchURL())
        inThePocket.catalogSnapshot = { [weak app] in (app?.songsById ?? [:], app?.albumsById ?? [:]) }
        inThePocket.audioAvailability = { [weak rips, weak burns, weak coordinator] in
            CollectorsPuzzleEngine.AudioAvailability(
                ripManifest: rips?.manifest ?? [:],
                burnedIds: burns?.readyBurnedIds ?? [],
                canStreamAppleMusic: coordinator?.canStreamAppleMusic ?? false)
        }
        inThePocket.results = { [weak listeningPockets] in listeningPockets?.results }
        inThePocket.collectionsInput = collectionsInput
        // DJ Mode's pockets: song → collection membership, flattened OFF the main actor (the
        // same flattening + caps the pockets upload uses), read once when DJ Mode turns on.
        setlistPlayer.djMembershipProvider = { @MainActor in
            let input = collectionsInput()
            return await Task.detached(priority: .utility) {
                DJMode.membership(ListeningPocketsCollections.flattened(input.source))
            }.value
        }
        inThePocket.contextGuess = { [weak listeningLocation] in
            // Only while places & trips is ON (the same toggle that lets `ctx` upload at all).
            guard let loc = listeningLocation, loc.isEnabled, let tag = loc.currentContextGuess() else { return (nil, nil) }
            return (tag, loc.label(for: tag))
        }
        inThePocket.play = { [weak setlistPlayer] items, tag in setlistPlayer?.play(items, sourceSetlistId: tag) }
        inThePocket.ownsRun = { [weak setlistPlayer] tag in
            guard let sp = setlistPlayer else { return false }
            return sp.isRunning && sp.sourceSetlistId == tag
        }
        inThePocket.onRoundsChanged = { [weak listeningPockets] in listeningPockets?.flushSoon() }
        listeningPockets.roundsProvider = { [weak inThePocket] installId in
            inThePocket?.uploadWires(installId: installId) ?? []
        }
        _inThePocket = State(initialValue: inThePocket)
        // ── Pocket Wheel ────────────────────────────────────────────────────────
        // History ▸ Pockets ▸ Wheel: cells keyed (hour, weekday, mode), coloured by the SOURCE
        // collection. Built off-main from local play history (works with the cloud opt-in off),
        // memoised + cached on disk so it paints instantly; the palette syncs across devices.
        let pocketPalette = PocketPaletteStore(fileURL: PocketPaletteStore.launchURL())
        let pocketWheel = PocketMomentCache(history: playHistory, palette: pocketPalette,
                                            fileURL: PocketMomentCache.launchURL())
        pocketWheel.catalogSnapshot = { [weak app] in (app?.songsById ?? [:], app?.albumsById ?? [:]) }
        pocketWheel.collectionsInput = collectionsInput
        pocketWheel.favoriteIds = { [weak favorites] in favorites?.favoriteIds ?? [] }
        pocketWheel.setlistToPlaylist = { [weak collections] in
            Dictionary((collections?.setlists ?? []).map { ($0.id, $0.playlistId) }, uniquingKeysWith: { a, _ in a })
        }
        // Timbre vectors (the same CDN corpus the recs read); never fetched under the fixture seam.
        let wheelFixture = ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil
        pocketWheel.timbreVectors = { wheelFixture ? [:] : await TimbreCatalog.shared.vectors() }
        pocketWheel.cloudPatterns = { [weak listeningPockets] in
            (listeningPockets?.results?.patterns ?? []).map { .init(id: $0.id, timeBucket: $0.timeBucket, dayType: $0.dayType) }
        }
        pocketWheel.liveCollectionIds = { [weak collections, weak app] in
            guard let collections, let app, app.state == .loaded else { return nil }
            return Set(collections.pockets.map(\.id) + collections.playlists.map(\.id) + app.indexPlaylists.map(\.id))
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { pocketWheel.autoRebuild = false }
        pocketWheel.seedDemoIfRequested()
        // The centre ▶'s "now": time + day + CarPlay + motion (opt-in) + place guess (opt-in) +
        // the last 45 minutes of plays, against the wheel (§3).
        let pocketWheelController = PocketWheelController(cache: pocketWheel, history: playHistory)
        if let pinned = PocketWheelDemo.pinnedNow() { pocketWheelController.now = { pinned } }
        #if os(iOS)
        pocketWheelController.carPlayConnected = { CarPlayController.current != nil }
        #endif
        pocketWheelController.motionNow = { [weak listeningMotion] in await listeningMotion?.currentActivity() }
        pocketWheelController.contextGuess = { [weak listeningLocation] in
            guard let loc = listeningLocation, loc.isEnabled else { return nil }
            return loc.currentContextGuess()
        }
        pocketWheelController.cloudResults = { [weak listeningPockets] in
            listeningPockets?.isEnabled == true ? listeningPockets?.results : nil
        }
        pocketWheelController.emptyFallback = { [weak playHistory, weak favorites, weak pocketWheel] in
            // T4: the most recently played collection, else Favorites.
            if let e = playHistory?.events.last(where: { $0.originCollectionId != nil && $0.source != .game }),
               let id = e.originCollectionId {
                let name = pocketWheel?.snapshot.collectionNames[id] ?? e.contextName ?? "Your last collection"
                return PocketProfile(tier: .empty, caption: "Getting to know you", detail: name, collections: [id: 1])
            }
            if let favorites, !favorites.favoriteIds.isEmpty {
                return PocketProfile(tier: .empty, caption: "Getting to know you", detail: PocketWheelIds.favoritesName,
                                     collections: [PocketWheelIds.favorites: 1])
            }
            return nil
        }
        let pocketRuns = PocketRunStore(history: playHistory, player: setlistPlayer, fileURL: PocketRunStore.launchURL())
        pocketRuns.candidates = { [weak app, weak rips, weak burns, weak coordinator, weak favorites] in
            let songs = app?.songsById ?? [:], albums = app?.albumsById ?? [:]
            let availability = CollectorsPuzzleEngine.AudioAvailability(
                ripManifest: rips?.manifest ?? [:], burnedIds: burns?.readyBurnedIds ?? [],
                canStreamAppleMusic: coordinator?.canStreamAppleMusic ?? false)
            let colls = collectionsInput()
            let favs = favorites?.favoriteIds ?? []
            let timbre = wheelFixture ? [:] : await TimbreCatalog.shared.vectors()
            let nowMs = Date().timeIntervalSince1970 * 1000
            return await Task.detached(priority: .userInitiated) {
                PocketRunCandidates.build(songs: songs, albums: albums, availability: availability, collections: colls,
                                          favorites: favs, timbre: timbre, nowMs: nowMs)
            }.value
        }
        // Smart Shuffle's data seams (the controller itself is built next to the SkipTracker above).
        smartShuffle.place = { [weak listeningLocation] in
            guard let loc = listeningLocation, loc.isEnabled, let tag = loc.currentContextGuess(), tag.isPlace else { return nil }
            return tag.placeId
        }
        smartShuffle.trackLookup = { [weak app] id in
            guard let app else { return nil }
            return SmartShuffleFacts(songs: app.songsById, albums: app.albumsById).track(songId: id)
        }
        let smartPlayMemo = SmartPlayFactsMemo()
        smartShuffle.factsProvider = { @MainActor [weak app, weak playCounts, weak rips, weak burns, weak coordinator] in
            guard let app else { return SmartShuffleFacts() }
            var f = SmartShuffleFacts(songs: app.songsById, albums: app.albumsById)
            f.timbre = wheelFixture ? [:] : await TimbreCatalog.shared.vectors()
            if let pc = playCounts { smartPlayMemo.fill(&f, from: pc) }
            f.availability = CollectorsPuzzleEngine.AudioAvailability(
                ripManifest: rips?.manifest ?? [:], burnedIds: burns?.readyBurnedIds ?? [],
                canStreamAppleMusic: coordinator?.canStreamAppleMusic ?? false)
            return f
        }
        // Recommendation sprinkle: the origin's For You crate first, then In Da Zone — minus the
        // listener's 👎s and any collection that switched recommendations off. Playability is
        // filtered downstream (off-main) against `SmartShuffleFacts.isPlayable`.
        smartShuffle.recIdsProvider = { [weak forYouFeed, weak recFeedback, weak collections] originId in
            guard let originId, let forYouFeed, collections?.recommendationsEnabled(forCollection: originId) != false else { return [] }
            let snap = forYouFeed.snapshot
            var seen = Set<String>(), out: [String] = []
            for id in (snap.songIds(forTileId: "col-\(originId)") ?? []) + snap.zoneIds where seen.insert(id).inserted {
                if recFeedback?.anyVerdict(songId: id) == .rejected { continue }
                out.append(id)
            }
            return out
        }
        // Add-to-origin for an accepted recommendation (Up Next ▸ Add to <playlist>).
        setlistPlayer.addSmartRecToOrigin = { [weak collections] kind, id, songId in
            guard let collections else { return false }
            switch kind {
            case .playlist where collections.playlist(id) != nil: collections.addSong(songId, toPlaylist: id)
            case .pocket where collections.pocket(id) != nil: collections.addSong(songId, toPocket: id)
            default: return false
            }
            return true
        }
        recFeedback.onVerdict = { [weak smartShuffle, weak setlistPlayer] id, verdict in
            switch verdict {
            case .accepted: smartShuffle?.noteLike(songId: id)
            case .rejected: smartShuffle?.noteDislike(songId: id)
            case .cleared: break
            }
            setlistPlayer?.djRoomChanged()
        }
        favorites.onUserFavorite = { [weak smartShuffle, weak setlistPlayer] id, favorited in
            if favorited {
                smartShuffle?.noteLike(songId: id)
                setlistPlayer?.djRoomChanged()
            }
        }
        pocketRuns.thumbsDown = { [weak recFeedback] in
            guard let fb = recFeedback else { return [] }
            return Set(fb.decisions.map(\.songId).filter { fb.anyVerdict(songId: $0) == .rejected })
        }
        pocketRuns.togglePause = { [weak setlistPlayer, weak coordinator, weak player] in
            guard let setlistPlayer, let coordinator, let player else { return }
            NowPlayingPanel.togglePlayPause(sequencer: setlistPlayer, coordinator: coordinator, player: player)
        }
        // W7: a Mix moment's run plays through Mix Auto-DJ (crossfades, decks).
        pocketRuns.playThroughMix = { [weak mix, weak app, weak burns, weak studio, weak collections, weak settings] rows, label in
            guard let mix, let app, let burns, let studio, let collections, let settings else { return 0 }
            // Mixing together owns the decks: refuse (0 ⇒ the run plays through the set list
            // instead) and say why, rather than "starting" an Auto-DJ the engine won't run.
            if let why = mix.autoDJBlockedReason {
                DiagLog.shared.log("mix", "pocket run '\(label)' not through Mix: \(why)")
                return 0
            }
            // A row from a clean-only crate plays its clean variant (or drops), as its rip does.
            let ids = rows.flatMap { row -> [String] in
                let cleanOnly = row.collectionId.map { c in
                    collections.playlist(c)?.cleanOnly == true || collections.pocket(c)?.cleanOnly == true
                } ?? false
                return cleanOnly ? CleanOnly.ripIds(ids: [row.songId], songsById: app.songsById) : [row.songId]
            }
            let resolver = MixResolver(app: app, collections: collections, burns: burns, studio: studio, streamable: mix.canStream)
            let loadables = resolver.loadables(forSongIds: ids)
            let byId = Dictionary(rows.map { ($0.songId, $0) }, uniquingKeysWith: { a, _ in a })
            let items = loadables.map {
                MixEngine.AutoMixItem(loadable: $0, durationMs: $0.lengthMs ?? 180_000, sourceLabel: label,
                                      originCollectionId: byId[SongVariant.baseId($0.songId)]?.collectionId)
            }
            guard items.count >= 10 else { return items.count }
            mix.startAutoMix(items, shuffled: false, lead: settings.autoMixLeadSeconds, fade: settings.autoMixFadeSeconds,
                             label: label)
            return items.count
        }
        pocketRuns.mixOwnsRun = { [weak mix] label in mix?.autoMixing == true && mix?.autoSourceLabel == label }
        pocketRuns.currentEventId = { [weak skipTracker] in skipTracker?.currentEventId }
        pocketWheelController.play = { [weak pocketRuns] profile in await pocketRuns?.start(profile: profile) ?? false }
        PocketRunStore.shared = pocketRuns
        // Phase 5b (opt-in): a sustained walk / run / drive re-targets the rest of the run.
        pocketRuns.adaptToActivity = { UserDefaults.standard.bool(forKey: ListeningMotionStore.adaptToActivityKey) }
        pocketRuns.startActivityUpdates = { [weak listeningMotion] handler in listeningMotion?.startLiveUpdates(handler) }
        pocketRuns.stopActivityUpdates = { [weak listeningMotion] in listeningMotion?.stopLiveUpdates() }
        pocketRuns.profileForMode = { [weak pocketWheelController] mode in await pocketWheelController?.profile(forMode: mode) }
        _pocketRuns = State(initialValue: pocketRuns)
        _pocketWheelController = State(initialValue: pocketWheelController)
        _pocketPalette = State(initialValue: pocketPalette)
        _pocketWheel = State(initialValue: pocketWheel)
        // Fixture guard lives HERE (not inside the service): UI-test runs must never
        // touch a real iCloud account, but the unit-test scheme sets PDJ_USE_FIXTURE
        // globally and the sync engine itself must stay drivable by tests.
        // PDJ_DISABLE_CLOUD_SYNC keeps CloudKit untouched on real-network runs too —
        // an unsigned (CODE_SIGNING_ALLOWED=NO) build traps in CKContainer(identifier:),
        // see the doctrine on OwnerIdentity.cloudKitIsSafeToTouch.
        let env = ProcessInfo.processInfo.environment
        let cloudKitOff = env["PDJ_USE_FIXTURE"] != nil || env["PDJ_DISABLE_CLOUD_SYNC"] == "1"
        let cloudSync = CloudSyncService(database: CKCloudDocDatabase(),
                                         enabled: { [weak settings] in
                                             !cloudKitOff && (settings?.cloudSyncEnabled ?? true)
                                         })
        // The synced-document registry: each entry is (record key, the SAME file URL the
        // store was constructed with, post-pull reload). playback-session/mix-decks are
        // file-only (no reload) — their snapshots are pulled BEFORE RootView's restore
        // calls read them (syncAtLaunch is awaited first).
        cloudSync.register("profile", fileURL: profile.syncFileURL) { [weak profile] in profile?.reloadFromDisk() }
        // Merge-synced (not newest-file-wins): a play on one device can no longer overwrite another
        // device's new playlist. See docs/design/playlist-sync-merge.md.
        // The switch (Settings ▸ Profile): ON merges, OFF is the last-writer-wins sync (the reload closure is its pull path).
        cloudSync.mergeAcrossDevices = { [weak settings] in settings?.mergeAcrossDevices ?? CloudSyncService.mergeAcrossDevicesShipped }
        collections.writesMergeRecords = { [weak settings] in settings?.mergeAcrossDevices ?? CloudSyncService.mergeAcrossDevicesShipped }
        cloudSync.register("collections", fileURL: collections.syncFileURL, reload: { [weak collections] in collections?.reloadFromDisk() },
                           settle: { [weak collections] in collections?.settleBeforePull() },
                           merge: CloudSyncService.MergeSeam(
            baseURL: collections.syncBaseURL,
            prepareLocal: { [weak collections] in collections?.flushDocumentNow() ?? true },
            readablePart: { CollectionsSyncMerge.readablePartBytes($0) },
            holdsNothing: { CollectionsSyncMerge.holdsNoCollections($0) },
            applyPartial: { [weak collections] data in collections?.applyPartialCloudDocument(data) ?? false },
            applyMerged: { [weak collections] data in collections?.applyCloudDocument(data) ?? false },
            version: { [weak collections] in collections?.saveVersion ?? 0 },
            eraseCount: { [weak collections] in collections?.eraseCount ?? 0 },
            normalize: { CollectionsSyncMerge.normalized($0) },
            losesData: { CollectionsSyncMerge.typedRoundTripLoses($0) },
            outgoing: { CollectionsSyncMerge.outgoing($0) },
            comparable: { CollectionsSyncMerge.comparable($0, nowMs: $1) },
            // A changing merge is backed up first, on this device, in Application Support (see CollectionsBackups).
            changeGate: { local, cloud, playing in
                let account = await OwnerIdentity.currentHash()
                let root = try? CollectionsBackups.defaultRoot()
                return await Task.detached(priority: .utility) { () -> CollectionsBackups.Gate in
                    guard let root else { return .blocked("The backup folder is not available. Nothing was merged.") }
                    return CollectionsBackups(root: root).gate(local: local, cloud: cloud, account: account,
                                                               playing: playing, now: Date())
                }.value
            }))
        // The first merge on a device waits while music or a set is playing (see CollectionsBackups.gate).
        cloudSync.playbackActive = { [weak coordinator, weak setlistPlayer] in
            (coordinator?.isPlaying ?? false) || (setlistPlayer?.isRunning ?? false)
        }
        cloudSync.register("edits", fileURL: edits.syncFileURL) { [weak edits, weak app] in
            edits?.reloadFromDisk()
            // Re-overlay a cross-device metadata edit into the LIVE catalog NOW (a title/artist/album
            // edit — incl. on a Pocket DJ item — otherwise only shows on the next catalog build).
            // applyEdits only READS the edits doc, so this can't push back up (no LWW loop).
            app?.applyEdits()
        }
        cloudSync.register("favorites", fileURL: favorites.syncFileURL) { [weak favorites] in
            favorites?.reloadFromDisk()   // no onChanged on reload — a pull must not push back up
        }
        cloudSync.register("play-stats", fileURL: playStats.syncFileURL) { [weak playStats] in playStats?.reloadFromDisk() }
        cloudSync.register("play-history", fileURL: playHistory.syncFileURL) { [weak playHistory] in playHistory?.reloadFromDisk() }
        cloudSync.register("collection-activity", fileURL: collectionActivity.syncFileURL) { [weak collectionActivity] in collectionActivity?.reloadFromDisk() }
        cloudSync.register("timeline-cues", fileURL: timelineCues.syncFileURL) { [weak timelineCues] in timelineCues?.reloadFromDisk() }
        cloudSync.register("mix-sessions", fileURL: mixSessions.syncFileURL) { [weak mixSessions] in mixSessions?.reloadFromDisk() }
        // No push veto on the session doc. One was tried and removed: gating the push on "this
        // process is driving a session" stranded a set played offline or in the background whose
        // process was killed before it pushed — on the next launch the freshest played session
        // could never reach the cloud. What actually orders these documents is the file mtime,
        // which now means "last actually played here" (a restore no longer writes), plus the
        // cloud comparison in pushDirty.
        cloudSync.register("playback-session", fileURL: playbackSession.syncFileURL)
        cloudSync.register("mix-decks", fileURL: mixDeckSession.syncFileURL)
        cloudSync.register("discover-adds", fileURL: discoverAdds.syncFileURL) { [weak discoverAdds] in
            discoverAdds?.reloadFromDisk()   // new pulled entries flow through onAdded → live catalog
        }
        cloudSync.register("youtube-songs", fileURL: youtubeSongs.syncFileURL) { [weak youtubeSongs] in
            youtubeSongs?.reloadFromDisk()
        }
        // YouTube's 30-day limit on stored titles/thumbnails (privacy policy §6.1): refresh stale ones at launch.
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] == nil {
            Task { @MainActor [weak youtubeSongs] in
                try? await Task.sleep(for: .seconds(20))   // off the launch path
                if let youtubeSongs { await YouTubeRefresher.run(store: youtubeSongs) }
            }
        }
        // Union merge by id, with tombstones for removals: a playlist that references an imported song
        // and the song's details travel together, and neither device's stale copy erases the other's.
        cloudSync.register("imported-songs", fileURL: importedSongs.syncFileURL,
                           reload: { [weak importedSongs] in importedSongs?.reloadFromDisk() }, merge: CloudSyncService.MergeSeam(
            baseURL: importedSongs.syncFileURL.appendingPathExtension("sync-base"),
            prepareLocal: nil,
            applyMerged: { [weak importedSongs] data in
                guard let songs = importedSongs else { return false }
                return songs.applyMergedDocument(data)
            },
            merge: { _, local, cloud, context in
                ImportedSongsSyncMerge.merge(local: local, cloud: cloud, nowMs: context.nowMs)
            }))
        cloudSync.register("profile-source", fileURL: profileSource.syncFileURL) { [weak profileSource] in
            profileSource?.reloadFromDisk()  // pulled custom-audio metadata follows the Apple ID
        }
        cloudSync.register("apple-music-library", fileURL: appleMusicLibrary.syncFileURL) { [weak appleMusicLibrary] in
            appleMusicLibrary?.reloadFromDisk()  // a peer device's index follows the Apple ID (LWW)
        }
        cloudSync.register("studio-cues", fileURL: studio.cueSyncFileURL) { [weak studio] in
            studio?.reloadCuesFromDisk()     // cue points follow the Apple ID (media-free; NOT the full studio doc)
        }
        // Pocket Wheel colours: per-collection slot, earlier assignment wins (convergent merge).
        cloudSync.register("pocket-palette", fileURL: pocketPalette.syncFileURL) { [weak pocketPalette] in
            _ = pocketPalette?.reloadFromDisk()
        }
        cloudSync.register("game-scores", fileURL: gameScores.syncFileURL) { [weak gameScores] in
            _ = gameScores?.reloadFromDisk() // union-by-run-id — a pull never clobbers local runs
        }
        cloudSync.register("puzzle-decisions", fileURL: puzzleDecisions.syncFileURL,
                           reload: { [weak puzzleDecisions] in
            _ = puzzleDecisions?.reloadFromDisk()
        }, applyPayload: { [weak puzzleDecisions] data in
            // Route the pull's file write through the store's serial writer: an unordered
            // direct write could be clobbered by an in-flight coalesced snapshot before
            // reloadFromDisk ever read it (peer rows dropped locally AND, via LWW, in cloud).
            puzzleDecisions?.applyPulledPayload(data)
        })
        cloudSync.register("rec-feedback", fileURL: recFeedback.syncFileURL,
                           reload: { [weak recFeedback] in
            _ = recFeedback?.reloadFromDisk()   // union-by-id; latest timestamp wins per song
        }, applyPayload: { [weak recFeedback] data in
            // Same ordering contract as puzzle-decisions: land the pull through the store's own
            // serial writer so an in-flight coalesced snapshot cannot clobber the peer's rows.
            recFeedback?.applyPulledPayload(data)
        })
        // THE RANKING ITSELF (F5). The verdict log above syncs the owner's 👍/👎; this syncs what
        // he was given. Whole-document LWW — a ranking is one indivisible answer and must never be
        // union-merged the way the verdict LOG is — but ordered by the REFRESH INSTANT rather than
        // the file's write time: `ForYouFeedStore` stamps the file's mtime with
        // `snapshot.refreshedAtMs`, so the device that actually re-ranked most recently wins and a
        // device that merely PULLED a peer's ranking never looks fresher than it is. It also makes
        // the 4:20 schedule fire ONCE PER ACCOUNT instead of once per device: a phone that pulls the
        // Mac's feed inherits its `refreshedAtMs`, and `ForYouRefreshSchedule.isDue` then says no.
        cloudSync.register("foryou-feed", fileURL: forYouFeed.syncFileURL,
                           reload: { [weak forYouFeed] in
            _ = forYouFeed?.reloadFromDisk()
        }, applyPayload: { [weak forYouFeed] data in
            forYouFeed?.applyPulledPayload(data)
        })
        cloudSync.register("rec-key", fileURL: recEngine.keySyncFileURL) { [weak recEngine] in
            recEngine?.reloadKeyFromDisk()   // the rec bearer key follows the Apple ID (TOFU-per-profile)
        }
        // SYNCED SETTINGS (the credential subset): rip server, Jukebox Hero broker, and
        // online-search credentials follow the Apple ID so they're entered ONCE (the Apple TV
        // app never grows a credential-typing flow). SettingsStore mirrors the subset into
        // this file only on CONTENT change, and a blank install never materializes it (adopt-
        // don't-race) — doctrine in SettingsCredentialsSync.swift. Whole-document LWW like
        // every doc above; device-specific settings (bookmarks, playback mode, UI prefs)
        // never ride along.
        cloudSync.register("settings-credentials", fileURL: settings.credentialsSyncFileURL) { [weak settings, weak app] in
            let before = settings?.sources
            settings?.reloadCredentialsFromDisk()
            // Sources arriving/changing via the pull must re-fetch the catalog, exactly like
            // onboarding's source choice (R7 below) — a TV that just adopted the phone's
            // sources goes from empty catalog to full library in the same launch pass.
            if let s = settings, s.sources != before { Task { await app?.reload() } }
        }
        // DIAG KEY (credsync lane, own doc — see DiagKeySync for why it isn't a field on the
        // credentials doc): entered once on any device, adopted by every other one, so remote
        // diag logs can't silently stop on a device that never had the key typed in (the
        // 2026-10 iOS outage). Empty never wins: a keyless device never materializes the
        // doc, and an empty pull never clears a key.
        DiagKeySync.app.materialize()
        cloudSync.register("diag-key", fileURL: DiagKeySync.app.fileURL) {
            let result = DiagKeySync.app.applyPulled()
            DiagLog.shared.reloadCredentials()
            DiagLog.shared.log("diag", "credsync pull: \(result)")
        }
        // `.pdjdiagkey` import (Settings ▸ Debug picker/drop, or the file opened from Finder/
        // Files): saves the key, materializes the doc above, and pushes it right away.
        DiagKeyImportModel.shared.makeImporter = { [weak cloudSync] in
            DiagKeyImporter.app(push: { await cloudSync?.pushDirty() })
        }
        // ONBOARDING PUSH GATE (R1): until the first-run flow resolves, no push may run —
        // a store file materialized mid-onboarding (an empty flush, an intent-written doc)
        // must never LWW-overwrite a returning user's cloud data. Pulls stay allowed (the
        // stage-1 restore IS a pull), but the scenePhase hooks below hold full passes too.
        cloudSync.pushAllowed = { [weak onboarding] in onboarding?.isComplete ?? true }
        _cloudSync = State(initialValue: cloudSync)
        // R7: completing onboarding re-fetches the catalog with the CHOSEN sources —
        // loadIfNeeded alone would early-return if an intent/CarPlay launch had already
        // loaded the default catalog before the user picked.
        onboarding.onComplete = { [weak app] in Task { await app?.reload() } }
        _onboarding = State(initialValue: onboarding)

        // ── Account deletion (App Store Guideline 5.1.1(v)) ────────────────────
        // Constructed with the LIVE stores/services it must wipe (no globals of its own). It
        // deletes the same PDJDoc keys registered above, via its OWN CKCloudDocDatabase()
        // (a stateless struct, identical to the one cloudSync holds). `cloudDeleteEnabled` is
        // `{ !fixtureRun }` — UI-test runs must never touch a real iCloud account — and the
        // background-transfer cancel is wired to the process-wide TransferCoordinator here so
        // the service stays global-free.
        let accountDeletion = AccountDeletionService(
            jukebox: jukebox, setlistPlayer: setlistPlayer, mix: mix,
            cancelTransfers: { TransferCoordinator.shared.cancelAll() },
            cloudDatabase: CKCloudDocDatabase(),
            cloudDeleteEnabled: { !cloudKitOff },
            collections: collections, favorites: favorites, playStats: playStats,
            playHistory: playHistory, collectionActivity: collectionActivity,
            timelineCues: timelineCues,
            edits: edits, discoverAdds: discoverAdds,
            importedSongs: importedSongs, appleMusicLibrary: appleMusicLibrary,
            profileSource: profileSource, playlistWriteBack: playlistWriteBack,
            mixSessions: mixSessions, playbackSession: playbackSession,
            mixDeckSession: mixDeckSession, burns: burns, studio: studio,
            gameScores: gameScores, puzzleDecisions: puzzleDecisions,
            recFeedback: recFeedback, forYouFeed: forYouFeed, friends: friends,
            streaming: streaming, settings: settings, cloudSync: cloudSync, profile: profile)
        accountDeletion.youtubeSongs = youtubeSongs
        // Recommendation engine rides account deletion via seams (the service's fixed store
        // list stays test-buildable without the rec graph): best-effort server delete while
        // the key still exists, then the local key + cursor wipe.
        // The Bool is load-bearing: a failed server delete (offline/503) must NOT take the key
        // with it, or the profile's cloud state is orphaned forever (no key ⇒ no DELETE, and
        // the bucket has no expiry). A missing engine means nothing is owed → true.
        accountDeletion.recDeleteCloudData = { [weak recEngine] in
            guard let recEngine else { return true }
            return await recEngine.deleteCloudData()
        }
        accountDeletion.recClearLocal = { [weak recEngine, weak listeningPockets, weak listeningLocation, weak inThePocket] cloudDeleted in
            // Listening pockets' device-local files + the on-device place/trip data go with the
            // account (location: off + erased — the same as turning the toggle off), and so do
            // the In the Pocket rounds (they hold free-text feedback).
            listeningPockets?.clearLocal()
            inThePocket?.clearLocal()
            listeningLocation?.setEnabled(false)
            recEngine?.clearLocal(cloudDeleted: cloudDeleted)
        }
        // Pocket Wheel device-local state (motion opt-in; the wheel cache + palette join in
        // Phase 2) goes with the account.
        accountDeletion.wheelClearLocal = { [weak listeningMotion, weak pocketWheel, weak pocketPalette, weak pocketRuns] in
            pocketRuns?.clearLocal()
            listeningMotion?.clearLocal()
            pocketWheel?.clearLocal()
            pocketPalette?.clear()
        }
        _accountDeletion = State(initialValue: accountDeletion)

        // ── App Intents (Siri / Shortcuts / Spotlight) ─────────────────────────
        // One bridge instance carries the live stores to intents + entity queries.
        let intents = IntentServices(app: app, settings: settings, collections: collections,
                                     setlistPlayer: setlistPlayer, mix: mix, burns: burns,
                                     studio: studio, rips: rips, favorites: favorites)
        intents.pocketWheel = pocketWheelController
        // CarPlay + App Intents reach the ONE feedback store through the bridge, exactly like the
        // ♥ does — never a second instance.
        intents.recFeedback = recFeedback
        // …and the rest of the recommendation graph CarPlay's For You tab reads: the frozen
        // ranking, the New feed, and the streaming accounts whose Apple Music contributor expands
        // an unowned release into playable tracks. All READ-ONLY from the car — the refresh stays
        // on the phone (see `IntentServices.forYouFeed`).
        intents.forYouFeed = forYouFeed
        intents.releaseFeed = releaseFeed
        intents.streaming = streaming
        // An intent-started auto-mix kicks the SAME collection download run MixView's ▶ does —
        // the one app-scoped downloader, never a second instance.
        intents.mixDownloader = mixDownloader
        // CarPlay list rows resolve cover art through the ONE memoized streaming-art store —
        // the same fallback lane CoverImage uses for albums that ship no bundled candidates.
        intents.albumArtwork = albumArt
        // …and the car's jukebox QR surface reads the ONE host store (never a second client).
        intents.jukebox = jukebox
        // Starting ANY set retires the previous recommendation scope, so the now-playing 👍/👎
        // pair can never file a verdict against a tile the listener has already left. `playNow` is
        // the single funnel every play path in the app goes through, which is why the hook lives
        // there and not on each caller.
        collections.onPlaybackReplaced = { [weak recFeedback] in recFeedback?.endPlaybackScope() }
        // ONBOARDING VETO (R4): Siri/Shortcuts/CarPlay cold-launch without RootView (and
        // its gate) — mutating intents must not write synced documents mid-onboarding.
        intents.onboardingIncomplete = { [weak onboarding] in !(onboarding?.isComplete ?? true) }
        _intents = State(initialValue: intents)
        AppDependencyManager.shared.add(dependency: intents)
        // Donations: keep Spotlight's entity index + Siri's speakable playlist/pocket
        // vocabulary in sync with the collections, at launch and after every mutation.
        // Both run inside scheduleReindex — debounced (saves come in bursts) and gated
        // off under PDJ_USE_FIXTURE so test runs never pollute system state.
        collections.onChange = { [weak collections] in
            guard let collections else { return }
            CollectionsSpotlight.scheduleReindex(collections)
        }
        CollectionsSpotlight.scheduleReindex(collections)
        // The iOS/macOS 27 audio-schema layer (Siri AI natural language): only
        // compiled when built with the Xcode 27 SDK, only active on a 27 runtime. Not tvOS:
        // MediaIntents exists there but the audio schema domain is unavailable.
        #if canImport(MediaIntents) && !os(tvOS)
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            AudioSchemaBootstrap.install(services: intents)
        }
        #endif
    }

    var body: some Scene {
        // A value-less WindowGroup with an explicit id: `openWindow(id: "main")` opens a genuinely
        // NEW window on every call (multi-window ⌘N — see NewWindowCommands). Because every store is
        // @State on the App (created ONCE in init), all windows share the SAME engines/collections;
        // only RootView's per-window @State (selected tab + NavigationStack) is independent. The id
        // is required — without it openWindow(id:) has nothing to match and silently no-ops.
        WindowGroup(id: "main") {
            RootView()
                .overlay(alignment: .top) { BlackOnlyNoticeBanner(sequencer: setlistPlayer) }
                // Every @AppStorage key resolves in the launch defaults — the fixture seam's
                // missing half (see init). Production: this IS .standard; zero change.
                .defaultAppStorage(launchDefaultsInstance)
                .environment(app)
                .environment(settings)
                .environment(edits)
                .environment(collections)
                .environment(rips)
                .environment(blackCredits)
                .environment(musicSync)
                .environment(player)
                .environment(streaming)
                .environment(burns)
                .environment(coordinator)
                .environment(youtubeSongs)
                .environment(googleAuth)
                .environment(setlistPlayer)
                .environment(nowPlayingDSP)
                .environment(albumArt)
                .environment(lyrics)
                .environment(demux)
                .environment(profileSource)
                .environment(mix)
                .environment(mixDownloader)
                .environment(mixSessions)
                .environment(mixRecorder)
                .environment(playStats)
                .environment(amPlayBaseline)
                .environment(playCounts)
                .environment(releaseFeed)
                .environment(likedReleases)
                .environment(newReleaseLikeAdder)
                .environment(forYouFeed)
                .environment(playHistory)
                .environment(skipTracker)
                .environment(collectionActivity)
                .environment(timelineCues)
                .environment(storage)
                .environment(studio)
                .environment(studioEngine)
                .environment(studioMic)
                .environment(instrumentEngine)
                .environment(instrumentPacks)
                .environment(jukebox)
                .environment(remote)
                .environment(mixSync)
                .environment(gameScores)
                .environment(puzzleDecisions)
                .environment(recFeedback)
                .environment(puzzle)
                .environment(friends)
                .environment(intents)
                .environment(profile)
                .environment(cloudSync)
                .environment(onboarding)
                .environment(favorites)
                .environment(favoritesSync)
                .environment(playlistWriteBack)
                .environment(playlistSync)
                .environment(accountDeletion)
                .environment(recEngine)
                .environment(listeningLocation)
                .environment(listeningMotion)
                .environment(listeningPockets)
                .environment(inThePocket)
                .environment(pocketWheel)
                .environment(pocketPalette)
                .environment(pocketWheelController)
                .environment(pocketRuns)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                // A streaming provider's OAuth redirect (if any) comes back through
                // here; route it to the owning provider.
                .diagKeyImportAlerts(origin: .openedFile)
                .collectionImportNotice($importNotice, store: collections) { ref in
                    intents.pendingRoute = CollectionImportNotices.route(to: ref)
                }
                .onOpenURL { url in
                    // `pocketdj://agent` is only a wake-up poke for the command-line agent; the
                    // launch already did the work. It must never reach OAuth/collection routing.
                    if url.scheme == "pocketdj", url.host == "agent" { return }
                    // A diag-writer key file (.pdjdiagkey from scripts/green/export-diag-key.sh)
                    // opened from Finder/Files — independent of onboarding (it touches only the
                    // Keychain + the "diag-key" credsync doc).
                    if DiagKeyImportModel.handles(url) {
                        Task { await DiagKeyImportModel.shared.begin(url, origin: .openedFile) }
                        return
                    }
                    // A Music with Friends link (https://jukebox.pocket-dj.com/mwf/<id>/ OR
                    // pocketdj://mwf/<id>) — parsed BEFORE JukeboxLink. No collision risk:
                    // "mwf" is 3 chars, so JukeboxLink's id validation rejects these URLs
                    // anyway; the explicit order just documents the precedence.
                    if let mwf = MwFLink(url: url) {
                        if onboarding.isComplete { friends.handleOpenedLink(mwf) } else { pendingMwFLink = mwf }
                        return
                    }
                    // A shared jukebox link (Universal Link https://jukebox.pocket-dj.com/<id>/ OR
                    // the pocketdj://jukebox/<id> fallback) → JOIN it as a client. Parsed first
                    // because it's a non-file URL that would otherwise fall into the OAuth branch;
                    // `JukeboxLink` returns nil for redirects + .pdjcollection files, so those still
                    // route below unchanged.
                    // Gate on onboarding like the file-import branch below (a link tapped during
                    // first-run is DEFERRED via pendingJukeboxLink). `addJoined` ADDS the jukebox to
                    // the persisted Jukebox-home list AND parks its id in `jukebox.pendingOpenId`, which
                    // RootView consumes to switch to the Jukebox tab and push the live join panel — so a
                    // tapped link/banner TAKES the user into the session, not just onto the home list.
                    if let link = JukeboxLink(url: url) {
                        if onboarding.isComplete { jukebox.addJoined(link) } else { pendingJukeboxLink = link }
                        return
                    }
                    // A streaming provider's OAuth redirect, OR a collection file
                    // (.pdjcollection / legacy .zip) tapped in Files/iMessage/AirDrop.
                    guard url.isFileURL else { streaming.handleCallback(url: url); return }
                    if onboarding.isComplete { importCollectionFile(url) } else { pendingOpenURL = url }
                }
                // Drain a file opened at cold launch once onboarding finishes (catalog loaded).
                .onChange(of: onboarding.isComplete) { _, done in
                    if done, let u = pendingOpenURL { pendingOpenURL = nil; importCollectionFile(u) }
                    if done, let link = pendingJukeboxLink { pendingJukeboxLink = nil; jukebox.addJoined(link) }
                    if done, let mwf = pendingMwFLink { pendingMwFLink = nil; friends.handleOpenedLink(mwf) }
                    if done { syncFavoritesIfReady() }
                }
                // The LAUNCH favorites pass. It hangs off the catalog reaching `.loaded`
                // rather than a `.task`, because the inbound pull resolves Apple Music
                // catalog ids against the catalog — running it earlier would ask about an
                // empty id space and pull nothing.
                .onChange(of: app.state) { _, _ in
                    syncFavoritesIfReady()
                    // The catalog just landed — this is the first moment a walk can resolve
                    // anything, and at cold launch it is strictly later than scene-phase `.active`.
                    if onboarding.isComplete { startPlayCountCaptureIfReady() }
                    // Same gate, same reason: the seed joins artist NAMES from the play log onto
                    // catalog artist IDs, so an empty catalog would resolve nothing and burn the
                    // one shot. Self-guarded and one-shot-per-install.
                    seedReleaseFeedIfReady()
                    // The wheel's features (artist/genre/BPM) need the catalog; a launch whose
                    // cache predates the current history rebuilds now.
                    if app.state == .loaded { pocketWheel.historyDidChange() }
                    // The Remote showcase seed resolves its rows against the catalog (a speaker
                    // flags every row it can't find), so it waits for the catalog too.
                    if app.state == .loaded { remote.seedShowcaseIfRequested() }
                }
                // Recommendation-engine auto-flush: idempotent, and internally a no-op while
                // the Settings toggle is off (re-armed by enabledDidChange when it flips on).
                .task { recEngine.startAutoFlush() }
                // SharePlay: every PocketDJ session (started here or offered by a peer) for the
                // app's lifetime; the showcase seed fakes a Backseat session for screenshots.
                .task { if app.state == .loaded { remote.seedShowcaseIfRequested() } }
                // Listening-pockets auto-flush: same contract (idempotent, gated inside).
                .task { listeningPockets.startAutoFlush() }
                // A round that was playing when the app went away keeps (or finishes) tracking.
                .task { inThePocket.resumeTrackingIfNeeded() }
                // A pocket run that was playing when the app went away keeps learning.
                .task { pocketRuns.resumeTrackingIfNeeded() }
                // Pocket Wheel: rebuild (debounced 5 s, off-main) whenever play history moves —
                // a new play, a skip verdict, a settled context/motion, a peer's merged plays.
                .onChange(of: playHistory.revision) { _, _ in pocketWheel.historyDidChange() }
                // …and the same gate, observed: any path that closes it (not only the Settings
                // toggles, which also call `enabledDidChange`) turns places & trips off.
                .onChange(of: listeningPockets.isEnabled) { _, on in
                    if !on, listeningLocation.isEnabled { listeningLocation.setEnabled(false) }
                }
                // A stopped set never advances away, so its last track's fraction is reported
                // here (the next play's arm would report it too — this just doesn't wait).
                .onChange(of: setlistPlayer.isRunning) { _, running in
                    if !running { skipTracker.checkpoint() }
                }
                // Apple's play-count baseline, decoded OFF the main actor (see the store's init).
                // Idempotent: it refuses to run against a store that has already been touched.
                .task {
                    await amPlayBaseline.loadFromDiskAsync()
                    // `isEmpty` reads true for the whole ~70 ms this decode takes, so the capture
                    // triggers gate on `hasLoaded` and are re-armed HERE — otherwise a launch
                    // whose scene-phase tick beat the decode would never try again.
                    if onboarding.isComplete { startPlayCountCaptureIfReady() }
                }
                // Periodic while-active tick for the DAILY auto-sync: an app left open across
                // its fire time (default 4:20 PM) still runs the pass — launch/foreground alone
                // would miss it. 15-min cadence; every check is cheap and single-flighted.
                .task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 900 * 1_000_000_000)
                        await autoSyncIfDue()
                        // The daily storage prune's while-active fallback. Load-bearing on
                        // tvOS (auto-managed storage, task #48): the TV has no BGTask lane
                        // and can sit .active for days, so the scenePhase hook below alone
                        // would let burns grow past the cap indefinitely. Cheap: pruneIfDue
                        // exits on its own 20 h gate (and instantly when no cap is active).
                        await storage.pruneIfDue()
                        // Temporary (buffered) assets expire on a 60-min while-active cadence.
                        await storage.sweepTemporaryIfDue(reason: "tick")
                    }
                }
                // Cross-device freshness while the app is OPEN. Without this, a Mac that stays
                // foregrounded and playing never transitions scene phase, so it never pushes and
                // its plays never reach the phone at all. Gated on `.active`, single-flighted and
                // throttled inside (20 s), and held during onboarding like every other pass.
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 20 * 1_000_000_000)
                        guard !Task.isCancelled, onboarding.isComplete else { continue }
                        cloudSync.syncTick()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        // Remote debug: run-marker phase + an inbox poll on every foreground.
                        DiagRemoteDebug.shared.scenePhaseChanged(.active)
                        DisplayWatch.shared.widgetLayer = { [weak ws = widgetSync] in ws?.displayLayer }
                        DisplayWatch.shared.logSnapshot("active", widgetPublishedAt: widgetSync.lastPublishedAt)
                        DisplayWatch.shared.start()
                        DisplayWatch.shared.noteEvent("foreground")
                        DisplayStallProbe.shared.start()
                        streaming.onScenePhaseActive()
                        #if os(iOS)
                        RemoteControlServer.shared.noteForeground()
                        #endif
                        // Pocket Wheel motion settle — one CoreMotion history query per
                        // foreground, write-once stamps (inert unless opted in + permitted).
                        settleMotionSoon()
                        // Foreground re-check of the remote endpoint config (throttled to 15 min).
                        EndpointResolver.refreshAndLog()
                        // "Black artists only" credit list: a decision made since launch reaches this
                        // device on foreground (conditional GET, throttled to 10 min). Launch loads it too.
                        Task { await blackCredits.refreshIfStale() }
                        // PLAY-COUNT CAPTURE — first run, and auto-resume.
                        //
                        // The Apple baseline ships empty, so until a capture lands Browse's
                        // "Plays" sort ranks by this app's own playback only — which looks
                        // authoritative and is wrong (nothing above single digits for a library
                        // holding 50-play songs). The walk is CHECKPOINTED, so a run the app died
                        // in the middle of has its cursor and its counts banked on disk: the
                        // second call picks it up where it stopped rather than starting a
                        // multi-minute walk over. Both self-guard (baseline loaded, catalog
                        // loaded, MusicKit available, one shot per launch, not already running),
                        // so this is a no-op on every subsequent foreground.
                        //
                        // Hung off `app.state` as well as scene phase further down: at cold launch
                        // `.active` fires while `app.songs` is still empty, and a walk with no
                        // catalog resolves NOTHING — which would stamp a high-water mark with zero
                        // counts stored and wedge the install into incremental-only.
                        if onboarding.isComplete { startPlayCountCaptureIfReady() }
                        // Re-armed on foreground for the launch where MusicKit authorization (or
                        // the catalog) wasn't ready yet — the seed refuses and leaves itself
                        // un-stamped in that case, so this is its second chance, not a repeat.
                        seedReleaseFeedIfReady()
                        // Retry the For You ▸ New likes that were waiting on a connection or a
                        // release day (throttled per item inside; at most once per 6 h each).
                        Task { await newReleaseLikeAdder.sweep() }
                        // Cross-device freshness beyond launch (throttled inside).
                        // HELD during onboarding: .active fires at cold launch too, and a
                        // full pass would pull/push before stage 1 decides the profile mode.
                        if onboarding.isComplete { cloudSync.syncOnForeground() }
                        // Cross-device/-app freshness for ♥ (a love added in the Music app
                        // shows up here) — same launch/foreground cadence as cloudSync, and
                        // likewise never blocking: fire-and-forget, guarded inside.
                        // Drain any Apple Music playlist write-back queued in a previous
                        // session (or backed off after a failure) — the queue has no internal
                        // timer, so launch/foreground is what re-arms it. Both drains go through
                        // the retry trigger so a foreground (or an authorization change, e.g. the
                        // privacy notice was just accepted in Music) is logged on the [amsync]
                        // lane and clears a stale privacy banner first.
                        amSyncRetry.runFavorites = { syncFavoritesIfReady() }
                        amSyncRetry.runWriteBack = { playlistWriteBack.runSoon() }
                        amSyncRetry.pendingFavorites = { favorites.pendingPushes.count }
                        amSyncRetry.queuedWriteBack = { playlistWriteBack.pendingCount }
                        amSyncRetry.authorizationStatus = { AMSyncDiag.authorizationText() }
                        amSyncRetry.foregrounded()
                        // A widget transport tap that fired while the app was fully quit dropped a
                        // command in the App Group — apply it now that playback stores are live.
                        widgetSync.drainPendingCommand(now: Date().timeIntervalSince1970)
                        // Resume the background transfer reconcile on foreground (idempotent).
                        TransferCoordinator.shared.reconcileOnLaunch()
                        // Finish an account deletion's rec-engine server wipe that the network
                        // refused earlier (no tombstone ⇒ no request; runs toggle-independent
                        // because the user asked for that data to be gone).
                        Task { await recEngine.retryPendingCloudDelete() }
                        // Foreground fallback for the daily soft-cap prune (macOS and
                        // tvOS have no BGTaskScheduler lane here; iOS BGTasks are
                        // best-effort). Gated inside; a plain Task defers it past the
                        // activation tick so foregrounding never waits on disk scans. A TV
                        // that never leaves .active is covered by the 15-min tick above.
                        Task {
                            await storage.pruneIfDue()
                            // Launch + every foreground (deferred past the activation tick; at
                            // most every 5 min; instant no-op with no holds).
                            await storage.sweepTemporaryIfDue(reason: "foreground", minIntervalMs: 5 * 60 * 1000)
                        }
                    case .background:
                        #if os(iOS)
                        RemoteControlServer.shared.noteBackground()
                        // Paused by a remote, then locked: start the silence now, before iOS suspends the app.
                        if setlistPlayer.keepAlive.isHeld(.remote) { setlistPlayer.keepAlive.reevaluate(why: "background") }
                        #endif
                        DeadAirMeter.shared.flush()   // persist + summary line before suspension
                        streaming.onScenePhaseBackground()
                        // Diag/telemetry tail: the debounce window would otherwise die with the
                        // suspension (same doctrine as every flush below). The flush now runs
                        // inside a background-task window; the run marker records the phase +
                        // whether playback is live (the next launch's clean/suspected-kill verdict).
                        DiagRemoteDebug.shared.scenePhaseChanged(.background)
                        DisplayWatch.shared.logSnapshot("background", widgetPublishedAt: widgetSync.lastPublishedAt)
                        DisplayWatch.shared.stop()
                        DisplayStallProbe.shared.stop()
                        DiagLog.shared.flushOnBackground()
                        mixSessions.flush()    // persist the latest session state before suspension
                        setlistPlayer.performanceWillBackground()   // shadow-DJ: checkpoint + flush, inline
                        studio.flush()         // studio document too — same suspension-race doctrine
                        puzzleDecisions.flush() // …and any coalesced gameplay decisions
                        recFeedback.flush()      // …and any coalesced 👍/👎 not yet on disk
                        // Last-known collection subtitles, so the next cold launch shows real
                        // counts instead of "0 songs" while the ~50 MB catalog decodes.
                        collections.flushStatsCache()
                        // The collections DOCUMENT too: save() encodes+writes asynchronously
                        // (see CollectionsDocumentWriter), so a mutation made just before
                        // suspension could die with the in-flight task. Same doctrine as
                        // playbackSession.flush() below.
                        collections.flushDocumentNow()
                        // …and the Shared tab's rows, so it shows the user's source playlists
                        // rather than "No source playlists" for that same window.
                        app.sourcePlaylistsCache.flushIfNeeded()
                        // Playback session: if the post-play snapshot is still waiting on its
                        // DETACHED 26k row projection, project + persist it inline NOW — a
                        // suspension→kill inside that window otherwise loses the new queue
                        // entirely (the relaunch would restore the previous session).
                        setlistPlayer.flushSessionSnapshotNow()
                        // …then land the freshest position synchronously before a possible
                        // suspension→kill (the same race the flushes above close).
                        playbackSession.flush()
                        // Mix-deck session: same doctrine — the decks' latest playheads (and any
                        // debounced slider value still in memory) land before a suspension→kill.
                        mixDeckSession.flush()
                        // A play-count walk in flight holds a background assertion, but its
                        // checkpoint writes are queued off-main — land them before suspension so
                        // an interrupted read resumes from its real cursor, not an older one.
                        Task { [weak playCounts] in await playCounts?.flushCaptureWrites() }
                        // Recommendation engine: land the pending deltas before a possible
                        // suspension→kill (5 s debounce; inert while the toggle is off).
                        recEngine.flushSoon()
                        // The current track's played fraction so far (a backgrounded app may
                        // never see this track advance) — BEFORE the history push below — then
                        // the listening-pockets upload (same debounce, same gate doctrine).
                        skipTracker.checkpoint()
                        listeningPockets.flushSoon()
                        // Push any session documents whose files advanced since the last
                        // sync — AFTER the flushes above so the freshest bytes upload.
                        // (pushAllowed also refuses inside while onboarding is unresolved.)
                        if onboarding.isComplete { cloudSync.pushOnBackground() }
                        // Submit/re-submit the BGTasks (burn-drain + rip-reconcile) so a
                        // backgrounded burn/rip keeps advancing/reconciling. iOS-only.
                        #if os(iOS)
                        AppDelegate.scheduleBackgroundTasks()
                        #endif
                    default: break
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 800)
        .windowToolbarStyle(.unified)
        #endif
        // ⌘N → New Window. Lets the user run e.g. a Performance surface in one window and the Mix
        // surface in another without switching tabs. Applies on every platform, but the command
        // registers only where a second window can actually show (macOS + iPadOS; NOT iPhone).
        #if !os(tvOS)
        .commands { NewWindowCommands(); SongEditCommands(); NowPlayingControlCommands(sequencer: setlistPlayer) }
        #endif
    }
}

/// Edit ▸ Copy Songs (⌘C) / Paste Songs (⌘V) — macOS only (other platforms use RootView's
/// per-window shadow buttons; registering BOTH would double-bind the keys). Reads the focused
/// window's selection through FocusedValues, the one channel a Commands struct has (it does
/// NOT inherit the WindowGroup environment — see NewWindowCommands). The key equivalents are
/// attached ONLY while actionable, so the Collections ⌘C tab-jump shadow (conditionally
/// hidden then — RootView) never coexists with a live Copy binding. AppKit resolves the
/// remaining overlap with the SYSTEM Copy/Paste items by menu order: a focused text field
/// enables system Copy first, which is the precedence we want.
#if !os(tvOS)
private struct SongEditCommands: Commands {
    @FocusedValue(\.songSelectionActions) private var actions

    var body: some Commands {
        #if os(macOS)
        CommandGroup(after: .pasteboard) {
            if let actions, actions.canCopy {
                Button("Copy Songs") { actions.copy() }
                    .keyboardShortcut("c", modifiers: .command)
            } else {
                Button("Copy Songs") {}.disabled(true)
            }
            if let actions, actions.canPaste {
                Button("Paste Songs") { actions.paste() }
                    .keyboardShortcut("v", modifiers: .command)
            } else {
                Button("Paste Songs") {}.disabled(true)
            }
        }
        #else
        EmptyCommands()
        #endif
    }
}

/// Controls ▸ Mix Mode (⌥⌘M) — macOS only (np-mix-mode §1.1). The App owns the sequencer, so it
/// is handed in directly (a Commands struct does not inherit the WindowGroup environment).
private struct NowPlayingControlCommands: Commands {
    let sequencer: SetlistPlayer

    var body: some Commands {
        #if os(macOS)
        CommandMenu("Controls") {
            Toggle("Mix Mode", isOn: Binding(get: { sequencer.mixMode.enabled },
                                             set: { sequencer.setMixMode($0) }))
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(!sequencer.isRunning)
            // Controls ▸ DJ Mode (⌥⌘J) — np-dj-mode §7 (turns Mix Mode on with it).
            Toggle("DJ Mode", isOn: Binding(get: { sequencer.djMode.enabled },
                                            set: { sequencer.setDJMode($0) }))
                .keyboardShortcut("j", modifiers: [.command, .option])
                .disabled(!sequencer.isRunning)
            // Controls ▸ Black Artists Only (⌥⌘B) / Clean Versions Only (⌥⌘E) — np-filters §6.3. Per session.
            Toggle("Black Artists Only", isOn: Binding(get: { sequencer.blackOnlyActive(sourceSetlistId: sequencer.sourceSetlistId) },
                                                       set: { on in Task { await sequencer.requestBlackOnly(on) } }))
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(!sequencer.isRunning)
            Toggle("Clean Versions Only", isOn: Binding(get: { sequencer.cleanOnlyActive(sourceSetlistId: sequencer.sourceSetlistId) },
                                                        set: { sequencer.setCleanOnlySession($0) }))
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(!sequencer.isRunning)
        }
        #else
        EmptyCommands()
        #endif
    }
}

/// File ▸ New Window (⌘N). REPLACES the framework's automatic macOS "New Window" item so there is
/// exactly one ⌘N binding (appending instead would double-bind it on Mac), and ADDS the command to
/// iPadOS, which has no automatic New Window. Gated on `\.supportsMultipleWindows` — false on iPhone
/// (which can't display two windows) and true on iPad/Mac — so iPhone registers no ⌘N at all.
///
/// A Commands struct does NOT inherit the environment injected into the WindowGroup content, so this
/// reads ONLY system actions (`openWindow`, `supportsMultipleWindows`) and opens the window with no
/// payload — the shared app-scoped stores are reached by the new RootView through `.environment(...)`
/// exactly as the first window's is.
private struct NewWindowCommands: Commands {
    #if !os(tvOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            if supportsMultipleWindows {
                Button("New Window") {
                    #if !os(tvOS)
                    openWindow(id: "main")
                    #endif
                }
                .keyboardShortcut("n", modifiers: .command)
            }
        }
    }
}
#endif

/// Map an engine-ended instrument take to its filed record with the default "Take <date>" name
/// (the user renames later in the Instruments tab). One mapping shared by the auto-stop callback
/// AND the orderly-exit bridge so both unattended paths file byte-identical records.
private extension StudioTake {
    @MainActor init(autoFiled r: InstrumentEngine.TakeResult) {
        self.init(id: r.takeId,
                  name: "Take " + Date.now.formatted(date: .abbreviated, time: .shortened),
                  instrument: r.instrument, fileName: r.fileName, bpm: r.bpm,
                  events: r.events, durationMs: r.durationMs,
                  createdAt: Date().timeIntervalSince1970 * 1000)
    }
}
