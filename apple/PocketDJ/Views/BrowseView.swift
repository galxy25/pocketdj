import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// The filterable browser — albums (grid/list) or songs (table), with search,
/// a multi-clause filter, and multi-key sort. Mirrors the PWA browser pipeline.
struct BrowseView: View {
    @Environment(AppModel.self) private var app
    @Environment(SettingsStore.self) private var settings
    @Environment(RipsStore.self) private var rips
    @Environment(PlayerEngine.self) private var player
    @Environment(BurnStore.self) private var burns
    @Environment(CollectionsStore.self) private var collections
    @Environment(BlackArtistCredits.self) private var blackCredits
    /// OPTIONAL by design: the favorite filter degrades to "no constraint" on any host that
    /// hasn't injected the store (previews, and any window built before it was wired up) rather
    /// than trapping the way a non-optional `@Environment` store lookup does.
    @Environment(FavoritesStore.self) private var favorites: FavoritesStore?
    /// OPTIONAL like `favorites` — the profile source's device-local visibility gate degrades to
    /// "no gate" on a host that hasn't injected it (previews) rather than trapping.
    @Environment(ProfileSourceStore.self) private var profileSource: ProfileSourceStore?
    /// OPTIONAL like `favorites` — lifetime play counts. Absent (previews, a host built before it
    /// was wired) leaves the "Plays" field reading `.none`, which the sort places nulls-last and
    /// the row badge hides entirely.
    @Environment(PlayCountService.self) private var playCounts: PlayCountService?
    @Environment(IntentServices.self) private var intents
    @Environment(SetlistPlayer.self) private var sequencer
    @Environment(MixEngine.self) private var mix
    /// Per-window multi-select (RootView-owned). Song rows register through it; the
    /// SelectionBar + ⌘A/⌘C shadows read it.
    @Environment(RowSelection.self) private var rowSelection
    /// Shared navigation path (owned by RootView) — lets keyboard "open" push an
    /// album/song detail programmatically, alongside the row-tap NavigationLinks.
    @Binding var path: NavigationPath
    @State private var browse = BrowseState(defaults: SettingsStore.launchDefaults())
    @State private var online = OnlineSearchModel()
    @Environment(StreamingStore.self) private var streaming
    @State private var discover = DiscoverSearchModel()
    @State private var discoverAlbums = DiscoverAlbumSearchModel()
    /// Discover's nested Songs/Albums scope. Ephemeral (per-session) — not persisted, so no
    /// BrowseState schema change; entering Discover always starts on Songs (the shipping default).
    @State private var discoverScope: DiscoverScope = .song
    /// Discover's ARTIST refine (the title rides the shared search field).
    @State private var discoverArtist = ""
    @State private var showFilter = false
    @State private var showSort = false
    @State private var showYouTube = false
    @FocusState private var searchFocused: Bool
    /// Keyboard-navigation cursor over the visible results: the focused row's id —
    /// a SONG id in song mode, an ALBUM id in album mode. ↑/↓ move it; ⌘P plays the
    /// focused song; Return/⌘O opens the focused item. Nil until the first arrow press.
    @State private var focusedRowId: String?
    /// On-device incremental rendering budget: how many of the (memoized) full result rows
    /// are handed to ForEach. Grows as the last visible row appears. Paired with the
    /// `pagingKey` it was grown against (`visibleKey`) so a result-set change collapses it
    /// back to one page SYNCHRONOUSLY in the same render (see `liveVisible`) — never a
    /// stale large prefix rendered for a frame on a kind/filter switch. The online path is
    /// server-paged (OnlineSearchModel) and ignores this.
    @State private var visibleCount = BrowsePaging.pageSize
    @State private var visibleKey = ""

    private var gridColumns: [GridItem] { [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 16)] }

    /// Signature of everything the on-device result set depends on: the results memo key
    /// plus the song-mode membership selections and favorite filter (which live outside that
    /// key). Recomputed per body eval; cheap. A change means a DIFFERENT set, so paging
    /// restarts at the top. Note this tracks the CONSTRAINTS, not the stores' contents — the
    /// same bargain membership already makes: hearting a song re-filters (the @Observable read
    /// in `visibleResults` invalidates the body) without collapsing the scroll position.
    private var pagingKey: String {
        browse.resultsKey(app)
            + "|m:\(browse.includeAny),\(browse.includeIds.sorted().joined(separator: "+"))"
            + ",\(browse.excludeAny),\(browse.excludeIds.sorted().joined(separator: "+"))"
            + "|f:\(browse.favoriteFilter.rawValue)"
    }

    /// The render budget for the CURRENT result set: the grown `visibleCount` only while it
    /// still refers to the current `pagingKey`; otherwise one page. Deriving it (rather than
    /// resetting `visibleCount` in an after-the-fact onChange) guarantees a kind/filter
    /// switch never renders the previous set's large prefix, even for one frame.
    private var liveVisible: Int { visibleKey == pagingKey ? visibleCount : BrowsePaging.pageSize }

    var body: some View {
        @Bindable var browse = browse
        // Split into separately type-checked sub-expressions (the type-checker-budget
        // rule — one giant chain blows the expression budget).
        let columns = VStack(spacing: 0) {
            // The Show tabs: the three catalog kinds + DISCOVER (full Apple Music) —
            // a first-class sibling, not a search mode (Levi 2026-07-18).
            showTabsPicker

            if effectiveDiscover {
                discoverScopePicker
                discoverRefineRow
                if discoverScope == .album {
                    DiscoverAlbumResultsList(model: discoverAlbums, query: browse.query, artist: discoverArtist)
                } else {
                    // `path` so a row's ALBUM name opens the album preview (the same screen
                    // the added song's detail links to, one step earlier).
                    DiscoverResultsList(model: discover, query: browse.query,
                                        artist: discoverArtist, path: $path)
                }
            } else {
                shazamRow
                content
            }
        }
        let chrome = columns
            .background { kindShortcuts }
            .navigationTitle("Browser")
            .background(Theme.bg)
            .searchable(text: $browse.query,
                        prompt: effectiveDiscover ? "Search Apple Music by title" : "Search artist, album, genre")
            .searchFocused($searchFocused)
            .toolbar { toolbarItems }
            .sheet(isPresented: $showFilter) { FilterSheet(browse: browse, app: app, collections: collections) }
            .sheet(isPresented: $showSort) { SortSheet(browse: browse) }
            #if !os(tvOS)
            .sheet(isPresented: $showYouTube) { YouTubeSearchView() }
            #endif
        return chrome
        .onChange(of: browse.kind) {
            browse.persist(); if browse.searchOnline { triggerOnline() }
            registerSelectionList()
        }
        .onChange(of: browse.layout) { browse.persist() }
        .onChange(of: browse.clauses) { browse.persist(); if browse.searchOnline { triggerOnline() } }
        // Sort changes RESET + re-fetch online (the server sorts the full result
        // set; the client only holds loaded pages so it can't re-order them).
        .onChange(of: browse.sortKeys) { browse.persist(); if browse.searchOnline { triggerOnline() } }
        .onChange(of: browse.searchMode) {
            browse.persist()
            // Coming back to on-device: restart its paging (the pre-online budget may be
            // huge). Invalidating the committed key makes `liveVisible` fall back to a page.
            visibleKey = ""
            if browse.searchOnline { triggerOnline() } else { online.cancel() }
            if effectiveDiscover { triggerDiscover() } else { discover.cancel(); discoverAlbums.cancel() }
            registerSelectionList()   // Discover has no selectable song list
        }
        .onChange(of: browse.query) {
            if browse.searchOnline { triggerOnline() }
            if effectiveDiscover { triggerDiscover() }
        }
        .onChange(of: discoverArtist) {
            if effectiveDiscover { triggerDiscover() }
        }
        // Flipping the nested Songs/Albums scope re-runs the search for the current query in
        // the new scope, and stops the other scope's in-flight model.
        .onChange(of: discoverScope) {
            guard effectiveDiscover else { return }
            if discoverScope == .album { discover.cancel() } else { discoverAlbums.cancel() }
            triggerDiscover()
        }
        // "Search PocketDJ for …" (the system.search intent): the term is parked on
        // the intents bridge; consume it into the search field — whether the browser
        // is already up (onChange) or the intent launched the app (task).
        .onChange(of: intents.pendingBrowseQuery) { _, _ in consumeIntentSearch() }
        .task {
            consumeIntentSearch()
            if browse.searchOnline { triggerOnline() }
            if effectiveDiscover { triggerDiscover() }
        }
        // Lifetime plays are an INPUT to the filter/sort but live in a store, not on the rows —
        // push a snapshot into the pipeline (see PlayCountsFeed).
        .playCountsFeed(browse)
        // Recompute the on-device results OFF the main actor whenever an input changes (kind, query,
        // filters, sort, catalog reload). Keying the task on the signature auto-cancels the previous
        // run, giving free debounce while typing — the heavy filter+sort never blocks the main thread.
        // In online/discover mode the id is a constant so the on-device recompute doesn't run per
        // keystroke; toggling back to on-device flips the id and recomputes for the current query.
        .task(id: effectiveDiscover ? "discover" : (effectiveOnline ? "online" : browse.recomputeSignature(app))) {
            if !effectiveOnline && !effectiveDiscover {
                await browse.refreshResults(app)
                // Filter/search changes drop now-hidden ids from the selection. hasSelection
                // gate: never pay the full-universe id-set walk for an EMPTY selection (a
                // cleared selection would otherwise cost a catalog pass per keystroke).
                if rowSelection.scopeId == Self.songSelectionScope, rowSelection.hasSelection {
                    rowSelection.prune(validIds: Set(selectionAllIds()))
                }
            }
        }
        // Online (server-paged) results land async and are REPLACED per query — the .task above
        // never sees them (its id is the constant "online"), so prune on the page itself.
        .onChange(of: online.items.map(\.id)) { _, ids in
            guard effectiveOnline, rowSelection.scopeId == Self.songSelectionScope,
                  rowSelection.hasSelection else { return }
            rowSelection.prune(validIds: Set(ids))
        }
        // ⌘A stays the search field's own select-all while it has focus (the shadow's presence
        // is gated on this through RowSelection.canSelectAll).
        .onChange(of: searchFocused) { _, focused in rowSelection.textEntryFocused = focused }
        .onAppear { registerSelectionList() }
        .onDisappear {
            rowSelection.unregisterActiveList(scope: Self.songSelectionScope)
            rowSelection.textEntryFocused = false   // never leave ⌘A suspended by a stale focus
        }
    }

    /// Online (OpenSearch) search covers albums + songs only; the Artists kind is always on-device.
    private var effectiveOnline: Bool { browse.searchOnline && browse.kind != .artist }

    /// Discover (Apple Music via the rip server) replaces the whole results area.
    private var effectiveDiscover: Bool { browse.searchMode == .discover && settings.useAppleMusic }

    /// The Show tabs' selection — Discover rides `BrowseState.searchMode` (persisted,
    /// back-compat) rather than `ItemKind`, so the filter/sort machinery never sees a
    /// fourth kind. Leaving Discover returns to the on-device mode; the search-mode
    /// toggle re-enables online from there.
    private enum ShowTab: Hashable { case album, song, artist, discover }
    private var showTab: Binding<ShowTab> {
        Binding(
            get: {
                if effectiveDiscover { return .discover }
                switch browse.kind {
                case .album:  return .album
                case .song:   return .song
                case .artist: return .artist
                }
            },
            set: { selectShowTab($0) })
    }

    /// Switch the Show tab. Discover rides `searchMode`; the three catalog kinds ride `kind` and
    /// exit Discover. Shared by the segmented picker and the ⌘1–⌘4 shortcuts so both stay in sync.
    private func selectShowTab(_ tab: ShowTab) {
        switch tab {
        case .discover:
            guard settings.useAppleMusic else { return }   // YouTube-only mode: no Discover tab
            browse.searchMode = .discover
        case .album, .song, .artist:
            if browse.searchMode == .discover { browse.searchMode = .device }
            browse.kind = tab == .album ? .album : (tab == .song ? .song : .artist)
        }
        browse.persist()
    }

    /// Kick the debounced Discover search for the current query (tab entry + keystrokes
    /// in either the title search or the artist refine). MusicKit rides along when the
    /// device is authorized — full-catalog coverage the iTunes proxy can't match.
    private func triggerDiscover() {
        if discoverScope == .album {
            discoverAlbums.searchDebounced(browse.query, artist: discoverArtist, rips: rips,
                                           catalog: streaming.appleMusicProvider)
        } else {
            discover.searchDebounced(browse.query, artist: discoverArtist, rips: rips,
                                     catalog: streaming.appleMusicProvider)
        }
    }

    /// Discover's nested search scope — Songs (the shipping default) or Albums. Ephemeral
    /// (mirrors the `showTab` idiom but session-only, so no BrowseState schema change).
    private enum DiscoverScope: String { case song, album }

    /// The nested Songs/Albums segmented scope, INSIDE the Discover panel (mirrors
    /// `showTabsPicker`; branches the results area between the song and album lists).
    private var discoverScopePicker: some View {
        Picker("Discover scope", selection: $discoverScope) {
            Text("Songs").tag(DiscoverScope.song)
            Text("Albums").tag(DiscoverScope.album)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16).padding(.bottom, 6)
        .accessibilityIdentifier("discover-scope-picker")
    }

    // Extracted sub-views (the type-checker-budget rule: keep `body` small).

    private var showTabsPicker: some View {
        Picker("Show", selection: showTab) {
            Text("Albums").tag(ShowTab.album)
            Text("Songs").tag(ShowTab.song)
            Text("Artists").tag(ShowTab.artist)
            if settings.useAppleMusic {
                Text("Discover").tag(ShowTab.discover)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .accessibilityIdentifier("kind-picker")
    }

    /// "?♪?" listen-and-identify button — sits at the TOP of the browser list, wired
    /// to the ShazamKit recognizer. Additive: a no-op-with-message when the ShazamKit
    /// entitlement / framework is absent. (Catalog tabs only — Discover has its own
    /// refine row.)
    private var shazamRow: some View {
        HStack {
            Spacer()
            ShazamButton()
                .accessibilityIdentifier("shazam-button")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }

    /// Search by TITLE (the shared search field) + refine by ARTIST — the refine
    /// widens the server term and narrows the hit list client-side.
    private var discoverRefineRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "person")
                .font(.callout).foregroundStyle(Theme.fgDim)
            TextField("Refine by artist", text: $discoverArtist)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityIdentifier("discover-artist")
            if !discoverArtist.isEmpty {
                Button {
                    discoverArtist = ""
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.fgDim)
                    .accessibilityIdentifier("discover-artist-clear")
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
    }

    /// Atomically take the pending intent search term into the search field (live
    /// re-read + clear, so multi-window consumers race safely — see RootView's
    /// consumeIntentRoute for the same pattern).
    private func consumeIntentSearch() {
        guard let term = intents.pendingBrowseQuery else { return }
        intents.pendingBrowseQuery = nil
        browse.query = term
    }

    /// The device-local visibility gate for "Pocket DJ" profile songs (nil ⇒ no gate when the
    /// source isn't wired). Threaded into `visibleResults` so an asset-absent profile item is hidden.
    private var profileLocal: ((String) -> Bool)? {
        profileSource.map { ps in { ps.hasLocalAsset($0) } }
    }

    /// The visible items (on-device or online) for the current kind, in display order.
    private var visibleItems: [BrowseItem] {
        browse.searchOnline ? online.items
            : browse.visibleResults(collections, favorites: favorites, profileLocal: profileLocal)
    }

    /// The row ids currently shown in WHICHEVER list is up (on-device or online), in
    /// order — SONG ids in song mode, ALBUM ids in album mode. The domain over which
    /// ↑/↓ arrow-key focus moves. Linear order, so grid focus walks album order 1D.
    private var visibleRowIds: [String] {
        visibleItems.compactMap { item in
            switch (browse.kind, item) {
            case (.song, .song(let s, _, _, _, _)):  return s.id
            case (.album, .album(let a, _)):   return a.id
            case (.artist, .artist):           return item.id   // "artist:<name>"
            default:                           return nil
            }
        }
    }

    /// The visible SONG ids — used by ⌘P's "play focused song" fallback in song mode.
    private var visibleSongIds: [String] {
        guard browse.kind == .song else { return [] }
        return visibleRowIds
    }

    /// Move the keyboard-focus cursor by `delta` rows (±1) over the visible rows (songs
    /// or albums), clamping at the ends; seeds at the first row when nothing is focused.
    private func moveFocus(_ delta: Int) {
        let ids = visibleRowIds
        guard !ids.isEmpty else { return }
        guard let current = focusedRowId, let idx = ids.firstIndex(of: current) else {
            focusedRowId = delta > 0 ? ids.first : ids.last
            return
        }
        let next = min(max(idx + delta, 0), ids.count - 1)
        focusedRowId = ids[next]
        // Reveal the newly-focused row by growing the render budget to include it — but only
        // for incremental stepping near the loaded edge. A FAR jump (e.g. ↑ from nothing
        // seeds focus to the LAST of ~90k rows) leaves the budget untouched rather than
        // materializing the whole catalog — the exact stutter paging exists to prevent
        // (its highlight just waits until the user scrolls there). Device only.
        if !browse.searchOnline {
            let grown = BrowsePaging.focusReveal(liveVisible, toIndex: next, total: ids.count)
            if grown != liveVisible { visibleCount = grown; visibleKey = pagingKey }
        }
    }

    /// ⌘P: play (or pause/resume) the keyboard-focused song row. Song mode only; in
    /// album mode there's no single song to play, so it's a no-op. If the focused song
    /// is already now-playing, toggle the engine; otherwise start it like the row ▶.
    private func toggleFocusedSong() {
        guard browse.kind == .song else { return }
        guard let id = focusedRowId ?? visibleSongIds.first, app.songsById[id] != nil else { return }
        focusedRowId = id
        // "Black artists only": the single-song gate posts the notice; a not-loaded list gets a bounded
        // async wait, and the play proceeds only if it lands with the song black.
        guard sequencer.singleSongMayPlay(id, proceed: { playSingleSong(id: id) }) else { return }
        playSingleSong(id: id)
    }

    /// The single-song play (row ▶ and ⌘P). Reached only once the black-only gate allows it.
    private func playSingleSong(id: String) {
        guard let song = app.songsById[id] else { return }
        if rips.nowPlaying?.songId == id {
            if player.routeInAppToggle() { return }   // a Backseat controller: to the session
            player.toggle(); return
        }
        PlayCountLedger.shared.foreignPlay()   // a Browse play is its own play, not the set's (burned or ripped)
        // OFFLINE-FIRST: prefer a BURNED local file (zero-latency, no network) before any rip —
        // mirrors the row ▶ so ⌘P also plays burned songs with no connection.
        if let res = burns.localURLForPlayback(forSong: id) {
            playLocalFile(res.url, songId: id, title: song.name, artist: song.artist,
                          startMs: burns.startMs(forSong: id), rips: rips, player: player,
                          release: res.release)
            return
        }
        Task {
            if let now = try? await rips.play((id: song.id, title: song.name, artist: song.artist)) {
                player.load(url: now.url, live: now.live, startMs: now.startMs,
                            title: now.title, artist: now.artist, songId: now.songId)
            }
        }
    }

    /// Return / ⌘O: OPEN the keyboard-focused item — push its detail view onto the
    /// shared navigation path (the same destination a row tap reaches). A focused album
    /// → AlbumDetailView; a focused song → SongDetailView. Seeds focus to the first row
    /// if nothing is focused yet, so a bare Return opens the top result.
    private func openFocusedRow() {
        let id = focusedRowId ?? visibleRowIds.first
        guard let id else { return }
        focusedRowId = id
        switch browse.kind {
        case .album:
            if let album = focusedItemAlbum(id) { path.append(album) }
        case .song:
            if let song = focusedItemSong(id) { path.append(song) }
        case .artist:
            if id.hasPrefix("artist:") { path.append(Artist(name: String(id.dropFirst("artist:".count)))) }
        }
    }

    /// Resolve the focused album id to its IndexAlbum — prefers the visible item (so
    /// online-only results that aren't in the on-device catalog still open), then the
    /// merged catalog as a fallback.
    private func focusedItemAlbum(_ id: String) -> IndexAlbum? {
        for case .album(let a, _) in visibleItems where a.id == id { return a }
        return app.albumsById[id]
    }

    private func focusedItemSong(_ id: String) -> IndexSong? {
        for case .song(let s, _, _, _, _) in visibleItems where s.id == id { return s }
        return app.songsById[id]
    }

    private var searchCreds: SigV4Creds? {
        settings.searchConfigured
            ? SigV4Creds(accessKeyId: settings.searchAccessKeyID, secretAccessKey: settings.searchSecretKey)
            : nil
    }

    private func triggerOnline() {
        // Apply the user's optional host override (Settings ▸ Endpoint) before searching;
        // resolution is user override → global search-config.json → baked default.
        let endpoint = settings.searchEndpoint
        Task { await SearchConfig.shared.setUserHost(endpoint) }
        online.searchDebounced(query: browse.query, kind: browse.kind,
                               clauses: browse.clauses, sortKeys: browse.sortKeys,
                               creds: searchCreds, app: app)
    }

    /// SF Symbol for the current device — shown when searching on-device.
    private var deviceIcon: String {
        #if os(macOS)
        "macbook"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
    }

    /// Toolbar icon for the current search mode.
    private var searchModeIcon: String {
        switch browse.searchMode {
        case .device:   return deviceIcon
        case .online:   return "cloud"
        case .discover: return "sparkle.magnifyingglass"
        }
    }

    private var searchModeHelp: String {
        switch browse.searchMode {
        case .device:   return "On-device search"
        case .online:   return "Online search (OpenSearch)"
        case .discover: return "Discover — search all of Apple Music"
        }
    }

    /// The mode toggle: device ↔ online (Discover moved to the Show tabs, so this is
    /// back to its original two states). Stays a single CYCLING button (not a menu) so
    /// the long-standing "one tap flips on-device → online" behavior — and the
    /// integration test built on it — hold.
    private func cycleSearchMode() {
        switch browse.searchMode {
        case .device:           browse.searchMode = .online
        case .online, .discover: browse.searchMode = .device
        }
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            #if !os(tvOS)
            if settings.youtubeEnabled {
                Button { showYouTube = true } label: { Image(systemName: "play.rectangle") }
                    .accessibilityIdentifier("youtube-search")
                    .help("Search YouTube")
            }
            #endif
            // On-device ↔ online (OpenSearch) toggle — catalog tabs only (Discover is
            // its own Show tab and always searches Apple Music).
            if !effectiveDiscover {
                Button { cycleSearchMode() } label: {
                    Image(systemName: searchModeIcon)
                }
                .accessibilityIdentifier("search-mode")
                // "device" / "online" — lets UI tests assert the mode state.
                .accessibilityValue(browse.searchMode.rawValue)
                .help(searchModeHelp)
            }

            // Layout / sort / filter shape the CATALOG result set — Discover is a
            // server-paged song search, so they hide rather than sit dead.
            if !effectiveDiscover {
                if browse.kind == .album {
                    Button {
                        browse.layout = browse.layout == .grid ? .list : .grid
                    } label: {
                        Image(systemName: browse.layout == .grid ? "square.grid.2x2" : "list.bullet")
                    }
                    .accessibilityIdentifier("layout-toggle")
                }
                Button { showSort = true } label: { Image(systemName: "arrow.up.arrow.down") }
                    .accessibilityIdentifier("sort-button")
                Button { showFilter = true } label: {
                    Image(systemName: (browse.activeFilterCount > 0
                                       || (browse.kind == .song && browse.membershipActive))
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .accessibilityIdentifier("filter-button")
            }
        }
    }

    /// Hidden buttons that bind keyboard commands to the browser actions:
    /// ⌘1 Albums · ⌘2 Songs · ⌘3 Artists · ⌘4 Discover · ⌥⌘F Filter · ⌥⌘S Sort · ⌘V grid/list · ⌘L Search.
    /// Handy in normal use, and the reliable way to drive the segmented Picker +
    /// toolbar in macOS XCUITests (where neither is tappable).
    private var kindShortcuts: some View {
        // "-shadow"-suffixed labels give these keyboard-only buttons context (for
        // menus / VoiceOver) while staying distinct from the real controls' labels
        // so they never collide in XCUITest queries.
        Group {
            Button("Albums-shadow") { selectShowTab(.album) }.keyboardShortcut("1", modifiers: .command)
            Button("Songs-shadow") { selectShowTab(.song) }.keyboardShortcut("2", modifiers: .command)
            Button("Artists-shadow") { selectShowTab(.artist) }.keyboardShortcut("3", modifiers: .command)
            Button("Discover-shadow") { selectShowTab(.discover) }.keyboardShortcut("4", modifiers: .command)
            Button("Filter-shadow") { showFilter = true }.keyboardShortcut("f", modifiers: [.command, .option])
            Button("Sort-shadow") { showSort = true }.keyboardShortcut("s", modifiers: [.command, .option])
            Button("Layout-shadow") {
                if browse.kind == .album { browse.layout = browse.layout == .grid ? .list : .grid }
            }.keyboardShortcut("v", modifiers: .command)
            // ⌘L YIELDS to the home Now Playing panel while it's up (both register
            // "l"+⌘; two live registrations are ambiguous) — the panel's add-search
            // takes the shortcut so a set stays fully keyboard-drivable; the browser
            // search field gets it back the moment the panel is gone.
            if !NowPlayingPanel.isVisible(sequencer: sequencer, mix: mix) {
                Button("Search-shadow") { searchFocused = true }.keyboardShortcut("l", modifiers: .command)
            }
            // List keyboard navigation: ↑/↓ move the focus cursor over the visible song
            // OR album list, ⌘P plays/pauses the focused song, Return / ⌘O opens the
            // focused item (album → AlbumDetailView, song → SongDetailView). Left LIVE
            // even while the search field is focused: ↑/↓ aren't a single-line field's
            // cursor keys (←/→ are), so they don't fight typing — Spotlight-style, you
            // can type a query then arrow into the results and Return to open one.
            Button("FocusUp-shadow") { moveFocus(-1) }.keyboardShortcut(.upArrow, modifiers: [])
            Button("FocusDown-shadow") { moveFocus(1) }.keyboardShortcut(.downArrow, modifiers: [])
            // ⌥⌘P (was ⌘P): plain ⌘P is now the app-wide Performance-tab shortcut
            // (RootView's Performance-shadow, spec §0's collision table) — and both
            // registrations would be live while Browse is showing, which macOS resolves
            // ambiguously (the ⌘L lesson above). Play-focused keeps its label, new key.
            Button("PlayFocused-shadow") { toggleFocusedSong() }.keyboardShortcut("p", modifiers: [.command, .option])
            Button("OpenFocused-shadow") { openFocusedRow() }.keyboardShortcut(.return, modifiers: [])
            Button("OpenFocusedAlt-shadow") { openFocusedRow() }.keyboardShortcut("o", modifiers: .command)
        }
        .frame(width: 1, height: 1)
        .opacity(0.01)
    }

    @ViewBuilder private var content: some View {
        switch app.state {
        case .idle, .loading:
            loadingView
        case .failed(let message):
            failureView(message)
        case .loaded:
            if effectiveOnline {
                onlineContent
            } else {
                // Full ordered set is memoized (cheap); render only a growing prefix so the
                // ForEach stays small no matter how large the catalog is.
                let items = browse.visibleResults(collections, favorites: favorites, profileLocal: profileLocal)
                let page = BrowsePaging.page(items, visible: liveVisible)
                // Zero-source, nothing-injected boot (the zero-pick / not-yet-signed-in public
                // install) lands here with an EMPTY catalog and .loaded — give it a call to
                // action instead of a bare "0 albums" (review catch; replaces the old .failed
                // screen this configuration used to hit).
                if app.albums.isEmpty && app.songs.isEmpty && browse.query.isEmpty {
                    emptyCatalogGuidance
                } else {
                    resultsHeader(items.count)
                    switch browse.kind {
                    case .album:  albumResults(page, fullCount: items.count)
                    case .song:   songResults(page, fullCount: items.count)
                    case .artist: artistResults(page, fullCount: items.count)
                    }
                }
            }
        }
    }

    @ViewBuilder private var onlineContent: some View {
        switch online.state {
        case .loading:
            VStack(spacing: 12) { ProgressView(); Text("Searching online…").foregroundStyle(Theme.fgDim) }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.bg)
        case .failed(let message):
            ContentUnavailableView {
                Label("Online search unavailable", systemImage: "cloud.slash")
            } description: { Text(message) }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.bg)
        case .idle, .loaded:
            // Header shows the FULL match count (online.total), not just the rows
            // loaded so far — the pager appends more as you scroll.
            resultsHeader(online.total)
            if browse.kind == .album { albumResults(online.items, fullCount: online.total) }
            else { songResults(online.items, fullCount: online.total) }
        }
    }

    private func kindNoun(_ kind: ItemKind) -> String {
        switch kind { case .album: return "albums"; case .song: return "songs"; case .artist: return "artists" }
    }

    private func resultsHeader(_ count: Int) -> some View {
        HStack {
            Text("\(count) \(kindNoun(browse.kind))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.fgDim)
            Spacer()
            if !browse.sortKeys.isEmpty {
                Label(sortSummary, systemImage: "arrow.up.arrow.down")
                    .font(.caption2).foregroundStyle(Theme.fgDim)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 6)
        .accessibilityIdentifier("results-count")
        .accessibilityValue("\(count)")
    }

    private var sortSummary: String {
        browse.sortKeys.compactMap { Fields.byID[$0.field]?.label }.joined(separator: " › ")
    }

    private func albumResults(_ items: [BrowseItem], fullCount: Int) -> some View {
        ScrollView {
            if browse.layout == .grid {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(items) { item in
                        if case .album(let album, _) = item {
                            NavigationLink(value: album) { AlbumCard(album: album) }
                                .buttonStyle(.plain)
                                .contextMenu { albumAddToMenuItems(album) }
                                // Keyboard-focus highlight — ↑/↓ cursor walks album order
                                // linearly through the grid; Return/⌘O opens the album.
                                .padding(6)
                                .background(focusedRowId == album.id
                                            ? Theme.accent.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                                .accessibilityIdentifier("album-\(album.id)")
                                .onAppear { onRowAppear(item, rendered: items, fullCount: fullCount) }
                        }
                    }
                }
                .padding(16)
                pagingFooter
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        if case .album(let album, _) = item {
                            NavigationLink(value: album) { AlbumRow(album: album) }
                                .buttonStyle(.plain)
                                .contextMenu { albumAddToMenuItems(album) }
                                // Keyboard-focus highlight (↑/↓ cursor; Return/⌘O opens).
                                .background(focusedRowId == album.id
                                            ? Theme.accent.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .accessibilityIdentifier("album-\(album.id)")
                                .onAppear { onRowAppear(item, rendered: items, fullCount: fullCount) }
                            Divider().overlay(Theme.border)
                        }
                    }
                }
                .padding(.horizontal, 8)
                pagingFooter
            }
        }
        .background(Theme.bg)
    }

    /// WS-C: "Add to Playlist" on Browse ALBUM rows — the shared top-five + More… submenu.
    /// Single-album only (album multi-select is out of v1 scope).
    @ViewBuilder private func albumAddToMenuItems(_ album: IndexAlbum) -> some View {
        QueueMenuItems(songs: app.tracks(for: album), noun: "Album")
        AddToPlaylistMenu(item: .album(album.id))
        ShareLink(item: ShareText.forAlbum(album),
                  subject: Text("\(album.name) — \(album.artist)")) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }

    /// The last RENDERED row scrolled into view — page in more. Online: pull the next
    /// server page (`loadMore` self-guards on `hasMore && !isLoadingPage`). On-device:
    /// grow the local render budget toward the full result count (no-op once it's all
    /// shown). Wiring both through one place keeps the two lists' behavior identical.
    private func onRowAppear(_ item: BrowseItem, rendered: [BrowseItem], fullCount: Int) {
        guard item.id == rendered.last?.id else { return }
        if browse.searchOnline {
            Task { await online.loadMore() }
        } else if liveVisible < fullCount {
            // Commit the grown budget against the CURRENT key so `liveVisible` keeps it.
            visibleCount = BrowsePaging.grow(liveVisible, upTo: fullCount)
            visibleKey = pagingKey
        }
    }

    /// Artists list — one row per distinct album-artist; tap opens the artist's albums.
    /// Same incremental paging as the song list.
    private func artistResults(_ items: [BrowseItem], fullCount: Int) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    if case .artist(let name, let albumCount, let songCount, let albumId) = item {
                        ArtistRow(name: name, albumCount: albumCount, songCount: songCount, albumId: albumId)
                            .padding(.horizontal, 16)
                            .contentShape(Rectangle())
                            .onTapGesture { path.append(Artist(name: name)) }
                            .onAppear { onRowAppear(item, rendered: items, fullCount: fullCount) }
                        Divider().overlay(Theme.border).padding(.leading, 70)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .background(Theme.bg)
    }

    /// Bottom-of-list spinner shown while a NEXT page is paging in (online only).
    @ViewBuilder private var pagingFooter: some View {
        if browse.searchOnline && online.isLoadingPage {
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading more…").font(.caption).foregroundStyle(Theme.fgDim)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .accessibilityIdentifier("paging-indicator")
        }
    }

    private func songResults(_ items: [BrowseItem], fullCount: Int) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    if case .song(let song, let albumName, _, _, _) = item {
                        // The row's transport ▶/⤓ buttons must stay independently
                        // hit-testable. Wrapping the whole row in a NavigationLink
                        // (a Button on macOS) swallows those nested buttons — XCUITest
                        // can't reach them and a click navigates instead of playing
                        // (the "row ▶ freezes" bug). So the tap-to-open is a row-level
                        // tap gesture (NOT a wrapping link) — now inside
                        // `selectableSongRow`, which keeps plain-tap = navigate and adds
                        // modifier-click / Select-mode multi-select + the drag source —
                        // and the transport buttons sit on top and intercept their own
                        // taps first — only taps OUTSIDE them fall through and navigate.
                        SongRow(song: song, albumName: albumName,
                                addToItem: { addToItem(for: song) })
                            .selectableSongRow(id: song.id, scope: Self.songSelectionScope,
                                               orderedIds: { renderedSongIds(items) },
                                               payload: { dragPayload(for: song) },
                                               onOpen: { path.append(song) })
                            // `.contain` keeps the row a CONTAINER (not a merged leaf), so its
                            // own `song-<id>` id stays queryable for the tap-to-navigate test
                            // WHILE the nested transport buttons keep their own `row-play-<id>`
                            // / `row-download-<id>` ids on iOS. (A bare identifier on a row with
                            // an onTapGesture merges the row into one element and clobbers those
                            // child ids — the "row-play-<id> missing on iOS" bug.)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("song-\(song.id)")
                            // Keyboard-focus highlight (↑/↓ cursor; ⌘P plays it).
                            .background(focusedRowId == song.id
                                        ? Theme.accent.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            // The paging trigger MUST sit on the SongRow — the row that
                            // always renders. InlinePlayerSlot renders NOTHING unless its
                            // song is now-playing, and SwiftUI never fires .onAppear on a
                            // no-content view, so a trigger there leaves the song list
                            // stuck on page 1 (albums page from their always-rendered
                            // NavigationLink — same trigger, working placement).
                            .onAppear { onRowAppear(item, rendered: items, fullCount: fullCount) }
                        InlinePlayerSlot(songId: song.id).padding(.horizontal, 2)
                        Divider().overlay(Theme.border)
                    }
                }
            }
            .padding(.horizontal, 8)
            pagingFooter
        }
        .background(Theme.bg)
        .accessibilityIdentifier("song-list")
        .safeAreaInset(edge: .top, spacing: 0) { SelectionBar(scope: Self.songSelectionScope) }
    }

    // MARK: - Multi-select (per-window RowSelection) — song mode only

    static let songSelectionScope = "browse-songs"

    private func renderedSongIds(_ items: [BrowseItem]) -> [String] {
        items.compactMap { if case .song(let s, _, _, _, _) = $0 { return s.id } else { return nil } }
    }
    /// FULL filtered universe (not the paged prefix) — what ⌘A selects; mirrors
    /// HistoryView.selectAllMatching. Online mode: the loaded page (server-paged).
    private func selectionAllIds() -> [String] {
        guard browse.kind == .song else { return [] }
        if effectiveOnline { return renderedSongIds(online.items) }
        return renderedSongIds(browse.visibleResults(collections, favorites: favorites,
                                                     profileLocal: profileLocal))
    }
    private func selectionPayload() -> SongTransfer? {
        let ordered = rowSelection.orderedSelection(in: selectionAllIds())
        guard !ordered.isEmpty else { return nil }
        return SongTransfer.make(ids: ordered, songsById: app.songsById)
    }
    private func dragPayload(for song: IndexSong) -> SongTransfer {
        rowSelection.payloadForRow(song.id, scope: Self.songSelectionScope,
                                   single: SongTransfer.make(ids: [song.id], songsById: app.songsById))
    }
    private func registerSelectionList() {
        guard browse.kind == .song, !effectiveDiscover else {
            rowSelection.unregisterActiveList(scope: Self.songSelectionScope); return
        }
        rowSelection.registerActiveList(scope: Self.songSelectionScope,
                                        allIds: { selectionAllIds() },
                                        payload: { selectionPayload() })
    }
    /// WS-C: what a row's "Add to Playlist" files. Invoked on a row that is part of the
    /// active selection ⇒ the add applies to the WHOLE selection.
    private func addToItem(for song: IndexSong) -> AddToCollectionView.Item {
        let selected = rowSelection.isSelected(song.id, scope: Self.songSelectionScope)
            ? rowSelection.orderedSelection(in: selectionAllIds()) : []
        let ids = selected.count > 1 ? selected : [song.id]
        return ids.count == 1 ? .song(ids[0]) : .songs(ids)
    }

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading \(app.sourceName)…").foregroundStyle(Theme.fgDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
    }

    private func failureView(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Couldn’t load the collection", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("Retry") { Task { await app.reload() } }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
    }

    /// The zero-source empty catalog: point the user at their two ways to fill it — sign into
    /// Apple Music (their own library indexes automatically) or add shared catalogs in Settings.
    private var emptyCatalogGuidance: some View {
        ContentUnavailableView {
            Label("Your catalog is empty", systemImage: "music.note.list")
        } description: {
            Text(!settings.useAppleMusic
                 ? (settings.youtubeEnabled
                    ? "Search YouTube to add songs, or add shared catalogs in Settings ▸ Sources."
                    : "Add shared catalogs in Settings ▸ Sources.")
                 : streaming.appleMusicProvider?.state.isLinked == true
                 ? "Your Apple Music library is still indexing, or you have no catalogs enabled. Add shared catalogs in Settings ▸ Sources."
                 : "Sign into Apple Music to browse your own library, or add shared catalogs in Settings ▸ Sources.")
        } actions: {
            if !settings.useAppleMusic {
                #if !os(tvOS)
                if settings.youtubeEnabled {
                    Button("Search YouTube") { showYouTube = true }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("empty-catalog-youtube")
                }
                #endif
            } else if streaming.appleMusicProvider?.state.isLinked != true {
                Button("Sign into Apple Music") { streaming.appleMusicProvider?.login() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("empty-catalog-signin")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .accessibilityIdentifier("empty-catalog-guidance")
    }
}

// MARK: - Rows

struct AlbumCard: View {
    let album: IndexAlbum
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverImage(album: album).aspectRatio(1, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.fg).lineLimit(1)
                Text(album.artist).font(.caption).foregroundStyle(Theme.fgDim).lineLimit(1)
                HStack(spacing: 6) {
                    if let g = album.genre { Tag(text: g, color: Theme.accent) }
                    if let y = album.year { Text(String(y)).font(.caption2).foregroundStyle(Theme.fgDim) }
                }
            }
        }
    }
}

struct AlbumRow: View {
    let album: IndexAlbum
    var body: some View {
        HStack(spacing: 12) {
            CoverImage(album: album, corner: 6).frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name).font(.callout.weight(.semibold)).foregroundStyle(Theme.fg).lineLimit(1)
                Text(album.artist).font(.caption).foregroundStyle(Theme.fgDim).lineLimit(1)
            }
            Spacer()
            if let g = album.genre { Tag(text: g, color: Theme.accent) }
            if let y = album.year {
                Text(String(y)).font(.caption.monospacedDigit()).foregroundStyle(Theme.fgDim)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .contentShape(Rectangle())
    }
}

/// Browser song row — the SHARED `SongRowView`, so it reads identically to the
/// collection + setlist rows (now gaining a thumbnail, explicit badge, year, genre,
/// BPM tiers, and the transport slot it previously lacked). No delete/reorder/notes here.
struct SongRow: View {
    @Environment(AppModel.self) private var app
    @Environment(RowSelection.self) private var rowSelection
    let song: IndexSong
    /// Accepted for source compatibility with the browser pipeline; the shared row
    /// resolves the album (and thus year/genre/art) from the catalog itself.
    var albumName: String = ""
    /// What the row menu's "Add to Playlist" files — the row, or the whole selection it's part
    /// of. nil ⇒ just this song.
    var addToItem: (() -> AddToCollectionView.Item)? = nil

    private var album: IndexAlbum? { song.albumId.flatMap { app.albumsById[$0] } }

    var body: some View {
        SongRowView(data: SongRowData(song: song, album: album))
            .padding(.horizontal, 2)
            .contextMenu {
                // Folded INTO the existing menu, never nested as a submenu: a row that already
                // owns a `.contextMenu` and then adds another loses one of them.
                QueueMenuItems(songs: [song])
                Divider()
                AddToPlaylistMenu(item: addToItem?() ?? .song(song.id))
                Button {
                    rowSelection.enterSelectMode(scope: BrowseView.songSelectionScope, initial: song.id)
                } label: { Label("Select", systemImage: "checklist") }
                    .accessibilityIdentifier("select-song-\(song.id)")
                Button {
                    rowSelection.copyRowOrSelection(rowId: song.id, scope: BrowseView.songSelectionScope,
                        single: SongTransfer.make(ids: [song.id], songsById: app.songsById))
                } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .accessibilityIdentifier("copy-song-\(song.id)")
                ShareLink(item: ShareText.forSong(song),
                          subject: Text("\(song.name) — \(song.artist)")) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
    }
}

/// Navigation value for an artist (the Artists browse kind → ArtistDetailView).
struct Artist: Hashable { let name: String }

/// Browser artist row — thumbnail (a representative album's art) + name + album/song counts.
struct ArtistRow: View {
    @Environment(AppModel.self) private var app
    let name: String
    let albumCount: Int
    let songCount: Int
    let albumId: String?

    private var album: IndexAlbum? { albumId.flatMap { app.albumsById[$0] } }

    var body: some View {
        HStack(spacing: 12) {
            SongThumbnail(album: album).frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.callout).foregroundStyle(Theme.fg).lineLimit(1)
                Text("\(albumCount) album\(albumCount == 1 ? "" : "s") · \(songCount) song\(songCount == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(Theme.fgDim)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.fgDim)
        }
        .padding(.vertical, 8)
        .accessibilityIdentifier("artist-\(name)")
    }
}

struct Tag: View {
    let text: String
    var color: Color = Theme.accent
    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}
