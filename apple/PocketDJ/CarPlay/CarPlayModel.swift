import Foundation
import CoreGraphics

/// The template-agnostic heart of the CarPlay app: it turns the shared stores into the row lists
/// CarPlay browses (Playlists / Pockets / For You → songs) and routes
/// the two write actions — play a collection/song, add a song to a pocket/playlist.
///
/// Deliberately free of any `CarPlay` import, so it unit-tests on the plain test host and compiles
/// on every platform; the CarPlay scene (iOS-only) is a THIN adapter that maps these `Row`s to
/// CPListTemplate / CPListItem and fetches thumbnails. All playback routes through the SAME unified
/// sequencer the rest of the app uses (via `IntentServices`), so CarPlay shares one Now-Playing.
@MainActor
final class CarPlayModel {

    /// One browsable/actionable row. `id` is a collection id, album id, or (for song rows) a song
    /// id; add-to target rows encode the kind as a `pkt:`/`pls:` prefix.
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let subtitle: String?
        /// Album id to resolve a thumbnail from (nil → generic icon).
        let artworkAlbumId: String?
        /// True for a CATALOG SONG row — one with an `IndexSong` behind it.
        ///
        /// False covers two different things and the distinction matters at the action sheet: a
        /// drill-in row (a playlist, a For You tile), and a For You **release** row, which IS
        /// playable but is a record the owner does not own. Only a true `isSong` row can be added
        /// to a pocket or playlist, because only it has a song id to add.
        let isSong: Bool
    }

    let services: IntentServices
    private var app: AppModel { services.app }
    private var collections: CollectionsStore { services.collections }

    init(services: IntentServices) { self.services = services }

    /// Make the catalog usable before building lists (the scene can connect before it's warm).
    ///
    /// Restores the durable session FIRST, and deliberately before the catalog await: the restore
    /// is self-contained (title/artist ride the snapshot) so it does not need a warm catalog, and
    /// doing it first means the root template is built with the resumable set already known — no
    /// second template pass, no O(catalog) rebuild on the main actor.
    func ensureReady() async {
        services.restorePlaybackSessionIfIdle()
        await services.ensureReady()
    }

    /// A restored-but-not-yet-playing set the driver can resume, or nil. Drives the one-shot
    /// "Continue" row at the top of the CarPlay root — the affordance that makes the restore
    /// reachable without the phone.
    func resumableSession() -> Row? {
        let p = services.setlistPlayer
        guard p.isRunning, p.isHeldForResume, p.queue.indices.contains(p.index) else { return nil }
        let item = p.queue[p.index]
        let artist = item.artist.trimmingCharacters(in: .whitespaces)
        return Row(id: "resume:\(item.uid)", title: item.title,
                   subtitle: artist.isEmpty ? "Continue" : "\(artist) · Continue",
                   artworkAlbumId: firstAlbumId([item.id]), isSong: true)
    }

    /// Resume the held set (the "Continue" row's action). No-op when nothing is held.
    func resumeHeldSession() {
        let p = services.setlistPlayer
        guard p.isRunning, p.isHeldForResume else { return }
        p.resumeFromHold()
    }

    // MARK: - Browse lists

    /// All browsable playlists: the user's PocketDJ playlists AND the catalog's source playlists
    /// (Apple Music / iTunes mirrors, from `app.indexPlaylists`) — source rows are id-prefixed
    /// "src:" and carry a source badge in the subtitle.
    func playlists() -> [Row] {
        let mine = collections.playlistsAZ.map { pl -> Row in
            let ids = collections.playableIds(forPlaylist: pl.id)
            return Row(id: pl.id, title: pl.name, subtitle: songsSubtitle(resolvedCount(ids)),
                       artworkAlbumId: firstAlbumId(ids), isSong: false)
        }
        let source = app.indexPlaylists.sorted { CollectionsStore.azLess($0.name, $1.name) }.map { sp -> Row in
            Row(id: "src:\(sp.id)", title: sp.name,
                subtitle: "\(songsSubtitle(resolvedCount(sp.songIds))) · \(sp.sourceName)",
                artworkAlbumId: firstAlbumId(sp.songIds), isSong: false)
        }
        return mine + source
    }

    private func sourcePlaylist(_ rowId: String) -> SourcePlaylist? {
        guard rowId.hasPrefix("src:") else { return nil }
        let realId = String(rowId.dropFirst(4))
        return app.indexPlaylists.first { $0.id == realId }
    }

    func pockets() -> [Row] {
        collections.pocketsAZ.map { pk in
            let ids = collections.playableIds(forPocket: pk.id)
            return Row(id: pk.id, title: pk.name, subtitle: songsSubtitle(resolvedCount(ids)),
                       artworkAlbumId: firstAlbumId(ids), isSong: false)
        }
    }

    // ── THERE IS NO `albums()` / `artists()` ANY MORE ────────────────────────────────────────
    // The CarPlay tab bar is Playlists · Pockets · For You. Owner, verbatim: *"in CarPlay replace
    // artists & albums (if both exist, otherwise replace what does so we only have Playlists,
    // Pockets & For You) with For You"*. Both existed, so both went, and the browse lists that
    // existed ONLY to fill those two tabs (`albums`, `artists`, `albums(byArtist:)`,
    // `songs(byArtist:)`, `songs(inAlbum:)`, `playArtist`, `playAlbum`) went with them rather than
    // staying behind as unreachable code that still has to compile and still looks supported.
    //
    // Nothing was lost that the car can still reach: an album or an artist is a KEYBOARD search
    // away on the phone, and hands-free it is one App Intent away ("play Night Drive in PocketDJ").
    // The A–Z quick-scroll those tabs carried was the keyboard-free way to find a record; For You
    // answers the question that actually comes up while driving — *what should I put on* — which is
    // the trade the owner asked for.

    func songs(inPlaylist id: String) -> [Row] {
        if let sp = sourcePlaylist(id) { return songRows(sp.songIds) }
        return songRows(collections.playableIds(forPlaylist: id))
    }
    func songs(inPocket id: String) -> [Row] { songRows(collections.playableIds(forPocket: id)) }

    // MARK: - Play (all through the one unified sequencer)

    /// Returns whether the list started; the caller says so when it did not.
    @discardableResult
    func playPlaylist(id: String, shuffle: ShuffleMode = .off) async -> Bool {
        if let sp = sourcePlaylist(id) {
            // The source playlist's id rides as the play's origin (Pocket Wheel colour / pockets
            // × collections) — this path used to record no origin at all.
            return (try? await services.playSongIds(sp.songIds, name: sp.name, shuffle: shuffle, source: .playlist,
                                                     originId: sp.id)) != nil
        } else {
            return (try? await services.playPlaylist(id: id, shuffle: shuffle)) != nil
        }
    }
    @discardableResult
    func playPocket(id: String, shuffle: ShuffleMode = .off) async -> Bool {
        (try? await services.playPocket(id: id, shuffle: shuffle)) != nil
    }
    /// A song tapped inside a collection's drill-in. A clean-only or Black-only collection plays the song
    /// through its own door, so the collection's rule applies (the same rule the iPhone row uses); any
    /// other song plays as before. Returns whether it started.
    func playSong(id: String, inCollection collectionId: String?) async -> Bool {
        guard let collectionId, collections.isCollectionCleanOnly(collectionId) || collections.isCollectionBlack(collectionId)
        else { return (try? await services.playSong(id: id)) != nil }
        let name = collections.playlist(collectionId)?.name ?? collections.pocket(collectionId)?.name ?? "Now Playing"
        let source: PlayHistoryStore.PlaySource = collections.playlist(collectionId) != nil ? .playlist : .pocket
        return (try? await services.playSongIds([id], name: name, source: source, originId: collectionId)) != nil
    }

    // MARK: - Add-to (pocket / playlist)

    /// Add-to destinations: pockets then playlists, each with a kind-prefixed target id.
    func addTargets() -> [Row] {
        collections.pocketsAZ.map { Row(id: "pkt:\($0.id)", title: $0.name, subtitle: "Pocket", artworkAlbumId: nil, isSong: false) }
        + collections.playlistsAZ.map { Row(id: "pls:\($0.id)", title: $0.name, subtitle: "Playlist", artworkAlbumId: nil, isSong: false) }
    }

    /// Add `songId` to the target encoded by `addTargets` (a `pkt:`/`pls:`-prefixed id). Playlists
    /// append to the default chapter. Returns the target's display name (for a confirmation), or
    /// nil for an unknown/deleted target.
    @discardableResult
    func addSong(_ songId: String, toTargetId targetRowId: String) -> String? {
        if let id = strip(targetRowId, "pkt:"), let p = collections.pocket(id) {
            collections.addSong(songId, to: AddTarget(kind: .pocket, id: id))
            return p.name
        }
        if let id = strip(targetRowId, "pls:"), let pl = collections.playlist(id) {
            collections.addSong(songId, to: AddTarget(kind: .playlist, id: id))
            return pl.name
        }
        return nil
    }

    // MARK: - Up Next (the running sequencer's upcoming queue)

    /// One upcoming row. Identified by `uid` (a song can repeat in the queue), matching how
    /// SetlistPlayer's live-queue edits key rows.
    struct UpNextItem: Identifiable, Equatable {
        let uid: UUID
        let title: String
        let artist: String
        let albumId: String?
        var id: UUID { uid }
    }

    /// The tracks after the current one in the running set (empty when nothing/queue-less is playing).
    /// WINDOWED to 200: CPListTemplate truncates around its own item cap anyway, and building
    /// a CPListItem (plus an album-art lookup) for all 26k rows of a huge set would stall the
    /// head-unit push. 200 covers hours of listening; the list refreshes as the set advances.
    func upNext() -> [UpNextItem] {
        services.setlistPlayer.upcoming.prefix(200).map {
            UpNextItem(uid: $0.uid, title: $0.title, artist: $0.artist, albumId: app.songsById[$0.id]?.albumId)
        }
    }

    /// The track the sequencer is currently ON (nil when idle). CarPlay's SYSTEM Now Playing
    /// card is fed by whichever engine owns the audio (MusicKit for Apple Music, `PlayerEngine`
    /// for rips/burns) — but PocketDJ's OWN CarPlay UI otherwise has no "now playing" cue: the
    /// Up Next list starts at the NEXT track. So a set started from the phone (e.g. shuffling an
    /// Apple Music playlist) shows a correct upcoming queue with no in-app marker of what's
    /// playing right now. This pins that current track above the queue. Read straight off
    /// `queue[index]` (not `rips.nowPlaying`, which the Apple Music path never sets).
    func nowPlaying() -> UpNextItem? {
        guard let it = services.setlistPlayer.nowShowingItem else { return nil }
        return UpNextItem(uid: it.uid, title: it.title, artist: it.artist, albumId: app.songsById[it.id]?.albumId)
    }

    /// The current track's song id (nil when idle) — the identity every favorite op keys on.
    /// Read straight off `queue[index]` like `nowPlaying()`, so it's correct for an Apple Music
    /// set too (which never sets `rips.nowPlaying`).
    /// Phase 3: what SOUNDS, so a caller's single is the song the favorite, verdict and Up Next mark refer to.
    private func currentSongId() -> String? {
        services.setlistPlayer.nowShowingSongId
    }

    /// The current track's song id, for display telemetry (the Up Next row compares against it).
    func nowPlayingSongId() -> String? { currentSongId() }

    /// What the Up Next list is built from, read the same way the rows are.
    func upNextSnapshot() -> CarPlayUpNextSnapshot {
        CarPlayUpNextSnapshot(songId: currentSongId(), index: services.setlistPlayer.index,
                              rows: upNext().map(\.uid))
    }

    // MARK: - Favorite (the ♥ on the CarPlay Now Playing template)

    /// Is the currently-playing track favorited? Drives the heart button's filled/outline glyph.
    /// False when nothing is playing.
    func isCurrentFavorite() -> Bool {
        guard let id = currentSongId() else { return false }
        return services.favorites.isFavorite(id)
    }

    /// Flip the current track's favorite — resolves its Apple Music catalog id (nil for vinyl /
    /// My Digital / Studio, still favorited local-only) and calls `FavoritesStore.toggle`, whose
    /// `onChanged` reaches Apple Music only for an owner install carrying a catalog id. A no-op
    /// when nothing is playing.
    func toggleCurrentFavorite() {
        guard let id = currentSongId() else { return }
        services.favorites.toggle(id, appleMusicId: app.songsById[id]?.appleMusicId)
    }

    // MARK: - 👍 / 👎 on the CarPlay Now Playing template

    /// The current track's verdict, or nil when nothing is playing / no verdict is set — drives
    /// which of the two thumb glyphs renders filled.
    ///
    /// CarPlay is the purest case of the SYNC half of the tuning loop: the driver hears a
    /// suggestion and judges it without leaving playback, hands on the wheel. It writes the SAME
    /// `RecFeedbackStore` row the tile writes, so the decision is already there when the tile is
    /// next opened on the phone.
    func currentFeedback() -> RecFeedbackStore.Verdict? { services.currentRecVerdict() }

    /// Is the running queue a recommendation at all? CarPlay shows the pair only then — there is
    /// no list to sink a song in otherwise, so the buttons would be inert, and the Now Playing
    /// template's five-button budget is too tight to spend on inert controls.
    func isRecQueue() -> Bool { services.currentRecTarget() != nil }

    /// Record 👍 / 👎 for the current track. Tapping the already-lit control clears it (the same
    /// `toggle` semantics every other surface uses — one function, so the car and the phone cannot
    /// disagree about what a second tap means, and a driver's instinctive second tap is the undo).
    ///
    /// DOES NOT SKIP. A rejection is a statement about the recommendation, not a transport
    /// command; auto-skipping on a mis-tap in a moving car is exactly the wrong failure mode, and
    /// CarPlay already has a ⏭ six inches away for the other intent.
    ///
    /// Routed through `IntentServices` rather than reaching the store directly, so the car, the
    /// widget and the lock screen are provably ONE code path.
    @discardableResult
    func recordCurrentFeedback(_ verdict: RecFeedbackStore.Verdict) -> RecFeedbackStore.Verdict? {
        services.recordNowPlayingFeedback(verdict, surface: .carPlay)
    }

    // MARK: - CarPlay repeat / shuffle (mirror the Now Playing deck + widget)

    /// Whether a set is running — CarPlay shows the repeat + shuffle buttons only then (they're
    /// meaningless for a single-track play, matching the in-app deck + widget gating).
    func isSetRunning() -> Bool { services.setlistPlayer.isRunning }
    /// Live shuffle of the running queue's upcoming tail.
    func isShuffleOn() -> Bool { services.setlistPlayer.shuffleEnabled }
    func toggleShuffle() { services.setlistPlayer.toggleShuffle() }
    /// The three-state shuffle (off / shuffle / smart) the CarPlay button shows and cycles.
    func shuffleMode() -> ShuffleMode { services.setlistPlayer.shuffleMode }
    func cycleShuffle() { services.setlistPlayer.cycleShuffleMode() }
    /// Whole-session repeat mode (off / all / one).
    /// The mode playback obeys (a Pocket Wheel run forces it off), which is what the glyph shows.
    func repeatMode() -> RepeatMode { services.setlistPlayer.effectiveRepeatMode }
    func cycleRepeat() { services.setlistPlayer.cycleRepeatMode() }

    // MARK: - CarPlay Now Playing buttons + the Modes list

    /// CarPlay's ceiling for `updateNowPlayingButtons`.
    static let nowPlayingButtonLimit = 5

    /// The Now Playing buttons CarPlay shows, in order. Pure so the button order is unit tested.
    /// A set running: shuffle, repeat, ♥, Modes. A recommendation queue needs two more slots for 👍 👎, so
    /// repeat gives way: shuffle, ♥, Modes, 👍, 👎. The thumbs pair is all-or-nothing under the cap.
    /// No set running: ♥ alone (plus the thumbs pair when a recommendation is playing).
    static func nowPlayingControls(setRunning: Bool, recQueue: Bool) -> [NowPlayingControl] {
        var out: [NowPlayingControl] = []
        if setRunning {
            out.append(.shuffle)
            if !recQueue { out.append(.repeatMode) }
        }
        out.append(.heart)
        if setRunning { out.append(.modes) }
        if recQueue, out.count + 2 <= nowPlayingButtonLimit { out += [.thumbsUp, .thumbsDown] }
        return out
    }

    enum NowPlayingControl: Equatable { case shuffle, repeatMode, heart, modes, thumbsUp, thumbsDown }

    /// The four switches on the CarPlay "Modes" list. DJ and Mix are the SetlistPlayer engines; the two filters are
    /// the same chips the iPhone shows (np-filters).
    enum Mode: CaseIterable, Equatable {
        case dj, mix, black, clean

        var title: String {
            switch self {
            case .dj: return "DJ Mode"
            case .mix: return "Mix Mode"
            case .black: return "Black artists only"
            case .clean: return "Clean versions only"
            }
        }
    }

    /// One row of the Modes list. The detail text says whether the switch is on, so state is never colour alone.
    struct ModeRow: Equatable {
        let mode: Mode
        let title: String
        let on: Bool
        /// Why a filter stayed off, or that it left nothing to play.
        var note: String? = nil
        var detail: String { note ?? (on ? "On" : "Off") }
    }

    /// Whether a switch is in force for the running set. Nothing running ⇒ off.
    func modeOn(_ mode: Mode) -> Bool {
        let p = services.setlistPlayer
        switch mode {
        case .dj: return p.djMode.enabled
        case .mix: return p.mixMode.enabled
        case .black: return p.listeningFilterStatus.black.on
        case .clean: return p.listeningFilterStatus.clean.on
        }
    }

    /// The four rows, in order, each with On or Off.
    func modeRows() -> [ModeRow] {
        let status = services.setlistPlayer.listeningFilterStatus
        return Mode.allCases.map { ModeRow(mode: $0, title: $0.title, on: modeOn($0), note: Self.note(for: $0, in: status)) }
    }

    /// The filter problem to show on this row, if it is about this row.
    static func note(for mode: Mode, in s: ListeningFilterStatus) -> String? {
        switch (s.problem, mode) {
        case (.listDidNotLoad, .black): return s.problem?.text
        case (.nothingLeft, .black): return s.black.on && s.leftOutBlack > 0 ? s.problem?.text : nil
        case (.nothingLeft, .clean): return s.clean.on && s.leftOutClean > 0 ? s.problem?.text : nil
        default: return nil
        }
    }

    /// True when any of the four is on: the Now Playing Modes button shows its filled glyph.
    func anyModeOn() -> Bool { Mode.allCases.contains { modeOn($0) } }

    /// Sets one switch on the running set, through the same entry points the iPhone chips and panel call.
    /// Black waits for its list (up to 3 s) inside `requestBlackOnly`; a miss leaves it off.
    func setMode(_ mode: Mode, on: Bool) async {
        let p = services.setlistPlayer
        switch mode {
        case .dj: p.setDJMode(on)
        case .mix: p.setMixMode(on)
        case .black: await p.requestBlackOnly(on)
        case .clean: p.setCleanOnlySession(on)
        }
    }

    /// A row tap: flips the switch as it is now.
    func toggleMode(_ mode: Mode) async { await setMode(mode, on: !modeOn(mode)) }

    func removeFromQueue(uid: UUID) { services.setlistPlayer.removeUpcoming(uids: [uid]) }
    func playNext(uid: UUID) { services.setlistPlayer.moveUpcomingNext(uid: uid) }
    /// "Play now" on an Up Next row — that row plays; the rows ahead of it stay queued after it.
    func playNow(uid: UUID) { services.setlistPlayer.playUpcomingNow(uid: uid) }
    /// "Jump to here" — shift playback to exactly that queue row, skipping the ones before it.
    func jump(uid: UUID) { services.setlistPlayer.jumpToUpcoming(uid: uid) }

    // MARK: - Mix (two-crate Auto DJ — the Mix tab)

    /// A pickable crate for a Mix deck: pockets + playlists + set lists, the three `MixSource`
    /// kinds (task #61 — a playlist resolves through the same catalog walk a pocket/setlist
    /// does, so it needs no conversion before it can be picked here).
    struct MixCrate: Identifiable, Equatable {
        let id: String            // MixSource.id encoding ("pocket:<id>" / "playlist:<id>" / "setlist:<id>")
        let title: String
        let source: MixSource
    }

    func mixCrates() -> (pockets: [MixCrate], playlists: [MixCrate], setlists: [MixCrate]) {
        (collections.pocketsAZ.map {
            MixCrate(id: MixSource.pocket($0.id).id, title: $0.name, source: .pocket($0.id))
        },
         collections.playlistsAZ.map {
            MixCrate(id: MixSource.playlist($0.id).id, title: $0.name, source: .playlist($0.id))
        },
         collections.visibleSetlistsAZ.map {
            MixCrate(id: MixSource.setlist($0.id).id, title: $0.name ?? "Set list", source: .setlist($0.id))
        })
    }

    func crateName(_ source: MixSource?) -> String? {
        switch source {
        case .pocket(let id):   return collections.pocket(id)?.name
        case .playlist(let id): return collections.playlist(id)?.name
        case .setlist(let id):  return collections.setlist(id)?.name ?? "Set list"
        case nil:               return nil
        }
    }

    // Live mix state the template renders from. A durable mix session restored at launch stays
    // PARKED (not materialized) while the car is connected — connecting must not build the graph,
    // touch deck files or grab the audio session under a sounding set (P0-3) — so these fall back
    // to the parked snapshot's summary, and the rows render exactly as a materialized-but-
    // suspended mix would ("Paused", its title). The first Mix-tab GESTURE materializes it.
    func autoMixRunning() -> Bool { services.mix.autoMixing || services.mix.parkedRestoreSummary?.hasAuto == true }
    func autoMixPaused() -> Bool { services.mix.autoPaused || services.mix.parkedRestoreSummary != nil }
    func autoMixLabel() -> String? { services.mix.autoSourceLabel ?? services.mix.parkedRestoreSummary?.autoLabel }
    func mixNowPlaying() -> (title: String, artist: String)? {
        if let t = services.mix.onAirTrack { return (t.title, t.artist) }
        guard let p = services.mix.parkedRestoreSummary, let title = p.title else { return nil }
        return (title, p.artist ?? "")
    }
    /// A Mix-tab gesture on a parked restore: build it (inert — cued + suspended) before acting.
    private func materializeForGesture() {
        guard services.mix.hasParkedRestore else { return }
        services.mix.materializePendingRestoreIfNeeded(trigger: "carRow")
    }
    /// STREAMING: the on-air track is waiting for downloaded audio (the live row says so).
    func mixBuffering() -> Bool { services.mix.onAirBuffering }
    func fxGlideOn() -> Bool { services.mix.fxGlideEnabled }
    func audioGlideOn() -> Bool { services.mix.mixGlideEnabled }
    func setFXGlide(_ on: Bool) { materializeForGesture(); services.mix.setFXGlide(on) }
    func setAudioGlide(_ on: Bool) { materializeForGesture(); services.mix.setMixGlide(on) }

    // MARK: - Mix FX / tempo / pitch / stems (CarPlay parity with tvOS's `TVMixControlsRow`)
    //
    // Owner, verbatim: "add buttons to the now playing to turn on or off stems, enable disable
    // effects, speed up or down tempo, increase or decrease pitch, these extra controls should be
    // at the bottom of the mix screen when the mix is active" — CarPlay's "now playing"/"mix
    // screen" IS the live Mix tab (`mixLiveSections`), so these thin wrappers are what its new
    // bottom sections call. Every control scopes to the LEAD deck (`nowPlayingDeck ?? .a`), same
    // as TV's row — CarPlay has no per-deck switcher for these (only Start's Deck A/B crate
    // pickers, a different thing). CPListItem has no long-press context menu, so unlike TV this
    // covers only base toggle/±/mode — no strength/volume presets (owner didn't ask for those here).

    /// The deck every control below reads/writes — same rule as `TVMixControlsRow.deck`.
    private var mixLeadDeck: MixEngine.Deck { services.mix.nowPlayingDeck ?? .a }

    /// True while a transition (crossfade or glide) owns the decks. Tempo/pitch rows disable
    /// while this is true so a manual nudge can't fight the Auto DJ's own ramp — the same guard
    /// TV's tempo/pitch trio uses (`.disabled(inTransition)`).
    func mixInTransition() -> Bool { services.mix.autoTransitioning }

    func isEnabled(_ fx: MixEngine.Effect) -> Bool { services.mix.isEnabled(fx, on: mixLeadDeck) }
    func setEffect(_ fx: MixEngine.Effect, enabled: Bool) {
        materializeForGesture()
        services.mix.setEffect(fx, enabled: enabled, on: mixLeadDeck)
    }

    // MARK: FX rack (read + toggle only)
    //
    // CarPlay shows whatever the lead deck's rack currently HOLDS, addressed by slot so a rack with
    // duplicates (two filters, say) lists both and toggles the right one. Building the rack —
    // swapping effects, picking varieties — stays on the Mix deck; there's no car-safe idiom for it.

    func mixSlots() -> [FXSlot] { services.mix.slots(mixLeadDeck) }
    func setMixSlot(_ i: Int, enabled: Bool) {
        materializeForGesture()
        services.mix.setSlot(i, enabled: enabled, on: mixLeadDeck)
    }

    /// Tempo multiplier (1.0 = normal speed), stepped by 0.01 — same step TV's trio uses.
    func mixRate() -> Double { services.mix.rate(mixLeadDeck) }
    func setMixRate(_ rate: Double) { materializeForGesture(); services.mix.setRate(rate, on: mixLeadDeck) }

    /// Pitch shift in semitones, stepped by 1 — same step TV's trio uses.
    func mixPitch() -> Double { services.mix.pitch(mixLeadDeck) }
    func setMixPitch(_ pitch: Double) { materializeForGesture(); services.mix.setPitch(pitch, on: mixLeadDeck) }

    func stemModeOn() -> Bool { services.mix.stemModeOn(mixLeadDeck) }
    func setStemMode(_ on: Bool) { materializeForGesture(); services.mix.setStemMode(on, on: mixLeadDeck) }
    /// A stem handover is waiting for its incoming voice (stems loading — the full mix plays on).
    func stemsLoading() -> Bool { services.mix.stemHandover(mixLeadDeck) != nil }
    func isStemMuted(_ name: String) -> Bool { services.mix.isStemMuted(name, on: mixLeadDeck) }
    /// Tapping a mute while stems mode is off turns stems mode on first — the exact one-tap
    /// behavior TV's row gives (`if !stemsOn { engine.setStemMode(true, on: deck) }`).
    func toggleStemMute(_ name: String) {
        materializeForGesture()
        if !stemModeOn() { setStemMode(true) }
        services.mix.toggleStemMute(name, on: mixLeadDeck)
    }

    enum MixStart { case playing, downloading, failed(String) }

    /// Start the two-crate SHUFFLED Auto DJ (deck B nil ⇒ same crate on both decks — the
    /// ordinary single-source mix). The car's mix is always shuffled auto-mix: no manual deck
    /// loading, no song picking — that is the surface's contract, not a missing feature.
    /// `.downloading` = the zero-start armed (nothing on disk yet; the first landing starts
    /// the mix), same contract as the phone's Mix tab.
    func startMix(deckA: MixSource, deckB: MixSource?) async -> MixStart {
        do {
            let (_, count) = try await services.startAutoMix(deckA: deckA, deckB: deckB ?? deckA,
                                                             shuffle: true, allowPendingStart: true)
            return count == 0 ? .downloading : .playing
        } catch {
            return .failed(String(localized: (error as? PocketDJIntentError)?.localizedStringResource
                ?? "That can’t start a mix right now."))
        }
    }

    /// Download-run readout for the Mix tab (nil when idle or complete).
    func mixDownloadState() -> (downloaded: Int, total: Int)? {
        guard let d = services.mixDownloader, d.isActive,
              d.downloadedCount < d.totalCount else { return nil }
        return (d.downloadedCount, d.totalCount)
    }

    /// Partial-catalog readout for the Mix tab (nil when nothing was dropped for catalog
    /// reasons) — the same `CollectionMixDownloader.catalogShortfall` snapshot the TV surfaces
    /// read. The car hits the exact same partial-catalog exposure as the TV (both are
    /// remote-only, no local decks), so it gets the same notice.
    func mixCatalogShortfall() -> (declared: Int, total: Int)? {
        services.mixDownloader?.catalogShortfall
    }

    /// Whole-mix transport — exclusively the lock-screen seam: `remotePause` is the ONE pause
    /// that silences both decks AND freezes the transition wall clock (in-app `pauseBoth` would
    /// END a running Auto-DJ), and `remoteSkip` un-suspends a paused machine before sweeping.
    func pauseMix() {
        DiagLog.shared.telemetry("car", "mix pause tapped (autoPaused=\(autoMixPaused() ? 1 : 0) parked=\(services.mix.hasParkedRestore ? 1 : 0))")
        materializeForGesture()
        services.mix.remotePause()
    }
    func resumeMix() {
        DiagLog.shared.telemetry("car", "mix resume tapped (autoPaused=\(autoMixPaused() ? 1 : 0) parked=\(services.mix.hasParkedRestore ? 1 : 0))")
        materializeForGesture()
        let m = services.mix
        m.remotePlay()
        // The lock-screen ▶ deliberately never resumes an IN-APP (hand-mixing) pause — its play
        // gesture is ambiguous. This surface's row literally says "Resume Mix", so a machine
        // still suspended after remotePlay (the phone's `pauseAuto` state, which remotePlay's
        // three steps each no-op on) resumes explicitly; without this the row was a dead
        // control whenever the pause originated in-app.
        if m.autoMixing, m.autoPaused { m.resumeAuto() }
    }
    /// FAST skip: the 5 s sweep (the lock-screen ⏭ precedent).
    func skipMixFast() {
        DiagLog.shared.telemetry("car", "mix skip-fast tapped (autoPaused=\(autoMixPaused() ? 1 : 0) parked=\(services.mix.hasParkedRestore ? 1 : 0))")
        materializeForGesture()
        services.mix.remoteSkip(fadeSeconds: 5)
    }
    /// SLOW skip: the long blend (`skipFadeSeconds`, default 15 s — the lock-screen ⏮ mapping).
    func skipMixSlow() {
        DiagLog.shared.telemetry("car", "mix skip-slow tapped (autoPaused=\(autoMixPaused() ? 1 : 0) parked=\(services.mix.hasParkedRestore ? 1 : 0))")
        materializeForGesture()
        services.mix.remoteSkip(fadeSeconds: services.settings.skipFadeSeconds)
    }
    /// The slow skip's length, for the row's detail text.
    func slowSkipSeconds() -> Double { services.settings.skipFadeSeconds }
    /// Stop / New Mix on a parked restore materializes it first, so the result is exactly what it
    /// was before the lazy materialize: the decks stay loaded (inert), the Auto-DJ ends.
    func stopMix() { materializeForGesture(); services.mix.stopAutoMix() }

    // MARK: - Jukebox (session list → QR, the CarPlay share-to-join surface)

    /// Live sessions from the broker — nil on failure (the row then says so). The car never
    /// hosts or decides; it only DISPLAYS a session's QR so passengers can scan to join,
    /// SharePlay-style.
    func jukeboxSessions() async -> [JukeboxClient.SessionRow]? {
        guard let jukebox = services.jukebox else { return nil }
        return try? await jukebox.listSessions()
    }

    /// The QR image for a session's guest URL, sized for CarPlay's largest image row.
    nonisolated static func jukeboxQR(for url: URL) -> CGImage? {
        JukeboxQRView.qrImage(for: url.absoluteString)
    }

    // MARK: - Artwork (URLs; the CarPlay adapter fetches → UIImage)

    /// Bundled candidates, else the streaming fallback through the bridge — the answer that was
    /// missing here is exactly why covers were "usually missing" in the car: the dominant
    /// "Apple Music (Local)" catalog ships NO `artCandidates`, and only the in-app `CoverImage`
    /// knew the fallback lane.
    func artURLs(albumId: String?) async -> [URL] {
        guard let albumId else { return [] }
        return await services.artworkURLs(forAlbumId: albumId)
    }

    // MARK: - Helpers

    private func strip(_ s: String, _ prefix: String) -> String? {
        s.hasPrefix(prefix) ? String(s.dropFirst(prefix.count)) : nil
    }
    private func songRows(_ ids: [String]) -> [Row] { ids.compactMap { app.songsById[$0] }.map { songRow($0) } }
    /// Count of ids that resolve to a CATALOG song — i.e. the rows the drill-in list actually
    /// renders. (playableIds also keeps STUDIO ids, which have no IndexSong and are dropped from
    /// the list, so counting playableIds directly would overstate the row count.)
    private func resolvedCount(_ ids: [String]) -> Int { ids.reduce(0) { app.songsById[$1] != nil ? $0 + 1 : $0 } }
    private func songRow(_ s: IndexSong) -> Row {
        Row(id: s.id, title: s.name, subtitle: s.artist, artworkAlbumId: s.albumId, isSong: true)
    }
    private func firstAlbumId(_ songIds: [String]) -> String? {
        for id in songIds { if let a = app.songsById[id]?.albumId { return a } }
        return nil
    }
    private func songsSubtitle(_ n: Int) -> String { n == 1 ? "1 song" : "\(n) songs" }
}
