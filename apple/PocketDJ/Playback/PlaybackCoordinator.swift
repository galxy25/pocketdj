import Foundation
import Observation

/// The matching engine behind the ▶ button. Given a song, it builds a SOURCE-AWARE
/// ordered list of `TrackPlaybackProvider`s and cycles them — calling `tryPlay` on each
/// until one resolves + starts the track. The first to return `true` becomes the active
/// backend; if none does, it surfaces an error.
///
/// Ordering rule (milestone 1): for a song whose origin source is the user's "Apple Music
/// (Local)" catalog, put the Apple Music STREAMING provider FIRST when it `isReady`
/// (enabled + authorized) — so tapping ▶ plays it via Apple Music. The rip server is
/// ALWAYS appended as the terminal fallback (rip-on-demand), so any song still plays even
/// when Apple Music can't resolve/play it. Other streaming backends could slot into the
/// same ordered list later.
///
/// The UI reads one unified, observable surface off this coordinator: `activeBackend`,
/// `isPlaying`, and the per-backend now-playing handoffs — plus `togglePlayPause()` /
/// `stop()` that delegate to whichever provider won. The rip path is transparent: its
/// provider just drives the same `PlayerEngine` the inline waveform/scrubber already binds
/// to, so that verified UI is untouched.
/// Item 7 — the SHARED "play a burned local file" helper, used by BOTH the
/// `SetlistPlayer` sequencer AND the single-row transport so `RipsStore.nowPlaying`
/// (and therefore the inline player + the row pause/resume toggle) stays consistent no
/// matter which surface started the burned file. It mirrors `RipServerPlaybackProvider.tryPlay`
/// for the rip path: stamp `nowPlaying`, then load the SAME `PlayerEngine` the inline
/// waveform/scrubber binds to. `startMs` is the analog seek offset within a shared album mp3.
///
/// `atMs` (optional, spec §9) is a CUE offset in ms from the SONG's 0:00 — the burned-file
/// path of the Studio Cues tab (sample-exact, unlike the streaming providers). It shifts
/// ONLY the load/seek position (`startMs + atMs`, `RipsStore.cueSeekMs`); `NowPlaying.startMs`
/// and the caller's `endBoundaryMs` keep anchoring on the song's TRUE start, so a cue play
/// inside a shared analog album mp3 still ends at the song's own end, not `atMs` past it.
@MainActor
func playLocalFile(_ url: URL, songId: String, title: String, artist: String,
                   startMs: Int?, rips: RipsStore, player: PlayerEngine,
                   endBoundaryMs: Int? = nil, atMs: Int? = nil, release: (() -> Void)? = nil,
                   deferPlayUntilSeeked: Bool = false, leadIn: Bool = false) {
    // `leadIn`: an album started from its top begins at the shared file's 0:00 (the lead-in
    // groove) — never with a cue, never for a per-song file.
    let seekMs = leadIn && atMs == nil && startMs != nil
        ? 0 : RipsStore.cueSeekMs(sharedFileStartMs: startMs, atMs: atMs, live: false)
    let np = RipsStore.NowPlaying(songId: songId, title: title, artist: artist,
                                  url: url, live: false, startMs: startMs, seekMs: seekMs,
                                  waveform: nil)
    rips.setNowPlaying(np)
    player.load(url: url, live: false, startMs: seekMs, title: title, artist: artist,
                songId: songId, endBoundaryMs: endBoundaryMs, songStartMs: startMs, scopeRelease: release,
                deferPlayUntilSeeked: deferPlayUntilSeeked)
}

@MainActor
@Observable
final class PlaybackCoordinator {
    /// The rip-on-demand fallback (always present, always last).
    let ripProvider: RipServerPlaybackProvider
    /// Apple Music streaming (tried first for Apple Music (Local) songs when ready).
    let appleMusic: AppleMusicPlaybackProvider
    /// YouTube (docs/design/youtube-source.md): the ONLY provider for `yt_` rows (they have no rip or Apple Music
    /// twin). Set by the app; nil in tests and on builds without it, which leaves `yt_` rows unplayable.
    var youtube: YouTubePlaybackProvider?

    /// Resolves a song id → its origin source name (e.g. "Apple Music (Local)"), so the
    /// engine can order providers by source. Injected (the app passes `AppModel`'s map) to
    /// keep the coordinator decoupled + unit-testable. Returns nil when unknown.
    var sourceOfSong: (String) -> String? = { _ in nil }
    /// Is THIS install the catalog owner (Levi)? Gates the passive rip fan-out so a hybrid
    /// user's streaming never enqueues captures on the shared server. Wired in PocketDJApp to
    /// `OwnerIdentity`; defaults false (safe — a non-owner never fans out).
    var isCatalogOwner: () -> Bool = { false }
    /// Catalog id lookup for an id-only play() call — so the AM streaming provider can enter the
    /// chain for a row the coordinator only knows by id (review catch: `IndexSong.minimal` drops
    /// `appleMusicId`, so a serverless streamable row's ▶ enabled but always fell through to the
    /// rip provider's error). Injected in PocketDJApp, mirroring `sourceOfSong`.
    var appleMusicIdOfSong: (String) -> String? = { _ in nil }
    /// VARIANT catalog id lookup (base song id + edition → the edition's catalog id, per
    /// `IndexSong.appleMusicId(for:)`) — feeds the variant-play path below so a cleanOnly
    /// substitution streams the CLEAN catalog row. Injected in PocketDJApp; nil-returning
    /// default keeps tests inert (the variant song then resolves via edition-constrained
    /// search, else the variant rip).
    var variantAppleMusicIdOfSong: (String, SongVariant) -> String? = { _, _ in nil }
    /// EDITION fields for an id-only `play(id:…)` — the three values `appleMusicId(for:)`
    /// needs. Without them the minimal projection below carries only the PRIMARY id, so a
    /// prefer-explicit substitution could never be computed downstream and every ordinary ▶
    /// streamed the primary (usually clean) cut. Injected in PocketDJApp, mirroring
    /// `appleMusicIdOfSong`; the nil-returning default keeps tests unchanged.
    var editionsOfSong: (String) -> (explicit: Bool?, explicitId: String?, cleanId: String?) = { _ in (nil, nil, nil) }

    /// Which backend last won the cycle (nil = nothing playing). Drives the inline player's
    /// branch (rip waveform vs. Apple Music position scrubber) + the "via …" badge.
    private(set) var activeBackend: PlaybackBackend?

    #if DEBUG
    /// Test seam — pairs with `AppleMusicPlaybackProvider.setNowPlayingForTests` so unit
    /// tests can put the coordinator in the "Apple Music owns audio" state without MusicKit.
    func setActiveBackendForTests(_ backend: PlaybackBackend?) { activeBackend = backend }
    #endif

    /// A user-presentable failure from the last `play` (e.g. no rip server). UI binds an
    /// alert to it; cleared on dismiss / next successful play.
    var lastErrorMessage: String?

    /// Play-stats hook: fired when a provider claims a play. Covers the Apple Music
    /// streaming path, which never touches `RipsStore.nowPlaying`; the rip path fires
    /// `RipsStore.onPlay` too, and the stats store's re-count window absorbs the overlap.
    /// Wired at app init to `PlayCountService.notePlayed`; nil in tests.
    ///
    /// The BACKEND rides along because it decides how the play may be counted: an
    /// `.appleMusic` play is one APPLE ALSO COUNTS, so it will arrive again in the next
    /// `AMPlayBaselineStore` snapshot and must be recorded provisionally rather than added to a
    /// lifetime total twice. Every other backend is ours alone and accumulates permanently.
    @ObservationIgnored var onPlay: ((String, PlaybackBackend) -> Void)?
    /// The newest `play` request, so a superseded win can restart the current play once (see `restartCurrentPlay`).
    @ObservationIgnored private var lastRequest: (song: IndexSong, atMs: Int?, statsId: String?,
                                                  preferLocalAudio: Bool, ripFirst: Bool)?

    /// Bumped by every `play` — see its SUPERSEDE TOKEN.
    @ObservationIgnored private var playToken = 0

    init(ripProvider: RipServerPlaybackProvider, appleMusic: AppleMusicPlaybackProvider) {
        self.ripProvider = ripProvider
        self.appleMusic = appleMusic
    }

    /// TEST SEAM — force the Apple Music readiness predicate; nil (production) asks the
    /// provider. `AppleMusicPlaybackProvider.isReady` reads the live `MusicAuthorization`
    /// state, which a unit test cannot set: without this an ordering assertion silently
    /// degrades to the not-ready branch and proves nothing about the ordering it names.
    var appleMusicReadyOverrideForTests: Bool?
    private var appleMusicReady: Bool {
        appleMusicEnabled() && (appleMusicReadyOverrideForTests ?? appleMusic.isReady)
    }
    /// "YouTube only" mode (SettingsStore.useAppleMusic == false): the Apple Music provider never
    /// enters the chain. Injected in PocketDJApp, mirroring `youtube.enabled`; on by default.
    var appleMusicEnabled: () -> Bool = { true }

    /// All providers, in the SOURCE-AWARE order to try for `song`:
    ///   • Apple Music FIRST when the song came from the Apple Music (Local) source AND
    ///     the Apple Music provider is ready (enabled + authorized),
    ///   • the rip server ALWAYS last (the universal fallback).
    /// (Another streaming backend would insert ahead of the rip server here later.)
    ///
    /// `preferLocalAudio` (np-mix-mode §2.4, phase 4 — Mix Mode on): an Apple-Music-sourced row
    /// whose rip STARTS INSTANTLY (ripped AND its presigned URL already in hand —
    /// `startsWithoutRoundTrip`) plays
    /// from the rip, so its audio is local-capable (the buffer lane / the DSP can take it). Only
    /// then: an un-ripped or un-cached row stays Apple-Music-first (never trade an instant AM
    /// start for a slow presign — the dead-air rule), and Apple Music stays in the chain right
    /// behind the rip as its fallback. (A COMPLETE local copy never reaches the coordinator:
    /// `SetlistPlayer` plays burned files directly.)
    ///
    /// `ripFirst` (np-mix-mode rule A — a vocals-muted Stem Lock playing another edition's rip):
    /// a RIPPED Apple-Music-sourced row goes rip-first even when that still owes a presign round
    /// trip — Apple Music would sound the very vocals the lock mutes (and has no stems).
    func providers(for song: IndexSong, preferLocalAudio: Bool = false, ripFirst: Bool = false) -> [any TrackPlaybackProvider] {
        if YouTubeSongsStore.isYouTube(song.id) {
            return youtube.map { [$0] } ?? []
        }
        let lanes = Self.permittedLanes(locked: song.editionLocked == true, explicitBase: song.explicit == true,
                                        hasVariant: SongVariant.baseId(song.id) != song.id,
                                        youTubeOnlyMode: !appleMusicEnabled())
        // A clean-only lock on an explicit base is satisfied only by Apple Music's clean-claim search.
        if lanes == [.appleMusic] { return appleMusicReady ? [appleMusic] : [] }
        var ordered: [any TrackPlaybackProvider] = []
        // A namespaced `am:<storeID>` id (a Jukebox request matched only in the Apple
        // Music catalog — no indexed source) resolves directly via MusicKit, so it gets
        // the Apple Music provider on the same terms as an Apple Music (Local) song.
        let amNamespaced = AppleMusicCatalog.storeID(fromSongID: song.id) != nil
        // BOTH Apple Music sources stream FIRST (public-user audit fix): the private catalog's
        // "Apple Music (Local)" AND the on-device "Apple Music" library.
        // BASE id on purpose: a VARIANT of an AM-sourced song ("sng_…_clean") must inherit
        // its base song's source so the clean edition streams first, not rip-first.
        let source = sourceOfSong(SongVariant.baseId(song.id))
        let appleMusicSourced = source == Config.appleMusicSourceName
            || source == AppleMusicLibraryStore.sourceName
        let amBySource = (appleMusicSourced || amNamespaced) && appleMusicReady
        // STREAMING FALLBACK for every OTHER row carrying a catalog id (Discover adds,
        // imports, vinyl/digital with a matched id): normally AFTER the rip provider on
        // purpose — a rip is the user's OWN recording and must always win when it exists
        // (the prefer-the-user's-cut doctrine); streaming only rescues the row when the rip
        // path can't deliver (the public no-server case).
        let amAsFallback = !(appleMusicSourced || amNamespaced)
            && song.appleMusicId != nil && appleMusicReady

        // …and "can't deliver" has to include "can't deliver YET". `tryPlay` on a rip that is
        // merely QUEUED (or in flight) does not fail — it PARKS inside `ensureURL(allowLive:)`
        // waiting for the capture to go live, which is minutes while the rip server drains a
        // backfill queue. The cycle is sequential, so a fallback behind it never gets its turn:
        // the deck advances to a row that never starts, the previous track keeps sounding under
        // the new title, and ▶ resumes THAT (Levi, 2026-08-17 — "queued shouldn't block me from
        // streaming via the cloud"). So when the rip can't start instantly and Apple Music can,
        // stream now. The doctrine is intact: a DURABLE rip still wins outright, and the pending
        // rip still lands for next time.
        let ripStartsNow = ripProvider.canPlayImmediately(song.id)
        // Mix Mode: a ripped AM row whose rip starts as fast as Apple Music goes rip-first. A
        // namespaced `am:` id has no rip (catalog-only) — never.
        let preferRip = amBySource && !amNamespaced
            && ((preferLocalAudio && ripProvider.startsWithoutRoundTrip(song.id))
                || (ripFirst && ripStartsNow))
        let amFirst = (amBySource && !preferRip) || (amAsFallback && !ripStartsNow)

        if amFirst { ordered.append(appleMusic) }
        ordered.append(ripProvider)
        if (amAsFallback || preferRip), !amFirst { ordered.append(appleMusic) }
        // LAST RESORT (docs/design/youtube-source.md, phase 5): no Apple Music, no rip → the song's YouTube match, so
        // the app plays without an Apple Music subscription. Never ahead of the user's own audio or their stream.
        if let youtube, youtube.matcher != nil, youtube.isReady { ordered.append(youtube) }
        return ordered.filter { lanes.contains(Self.lane(of: $0.backend)) }
    }

    /// A playback lane, for the edition lane rule.
    enum PlaybackLane: Equatable { case appleMusic, rip, youTube }

    static func lane(of backend: PlaybackBackend) -> PlaybackLane {
        switch backend {
        case .appleMusic: return .appleMusic
        case .ripServer:  return .rip
        case .youtube:    return .youTube
        }
    }

    /// The lanes a row may use, decided from its edition facts alone (pure; `providers(for:)` filters by it).
    /// - `locked`: a clean-only restriction (a locked clean base or a locked clean variant).
    /// - A locked EXPLICIT base with no variant may only use Apple Music: its clean-claim search is the one
    ///   source of the clean cut. The rip lane would play the explicit file.
    /// - A locked row never goes to YouTube, which cannot tell the versions apart. In YouTube-only mode the
    ///   YouTube lane is kept as it was (`youTubeOnlyMode`).
    static func permittedLanes(locked: Bool, explicitBase: Bool, hasVariant: Bool,
                               youTubeOnlyMode: Bool) -> Set<PlaybackLane> {
        if locked, explicitBase, !hasVariant { return [.appleMusic] }
        var lanes: Set<PlaybackLane> = [.appleMusic, .rip]
        if youTubeOnlyMode || !locked { lanes.insert(.youTube) }
        return lanes
    }

    /// Will a row ▶ for this (id, title, artist, variant) try Apple Music FIRST? — the same
    /// projection + ordering `play(id:…)` uses, so a pre-resolve / session pre-arm decision
    /// matches what the start will actually do.
    func streamsAppleMusicFirst(id: String, title: String, artist: String, variant: SongVariant?,
                                preferLocalAudio: Bool = false) -> Bool {
        providers(for: projectedSong(id: id, title: title, artist: artist, variant: variant),
                  preferLocalAudio: preferLocalAudio)
            .first?.backend == .appleMusic
    }

    /// Is this row sourced from Apple Music (either AM source, or a namespaced `am:` id) — i.e.
    /// would it stream Apple Music first with no Mix Mode preference? Ignores readiness.
    func isAppleMusicSourced(id: String) -> Bool {
        if AppleMusicCatalog.storeID(fromSongID: id) != nil { return true }
        let source = sourceOfSong(SongVariant.baseId(id))
        return source == Config.appleMusicSourceName || source == AppleMusicLibraryStore.sourceName
    }

    /// Can this row start with no network round trip before play? Its rip URL is cached (the
    /// rip provider starts instantly), or it streams Apple Music first and is pre-resolved.
    func startsInstantly(id: String, resolveId: String, title: String, artist: String, variant: SongVariant?) -> Bool {
        instantStart(id: id, resolveId: resolveId, title: title, artist: artist, variant: variant) != .none
    }

    /// WHY a row starts instantly: its rip URL is cached (`.rip`), or it streams Apple Music first
    /// and its catalog Song is pre-resolved (`.appleMusic` — it still STREAMS, and MusicKit may
    /// refuse it: see `AppleMusicPlaybackProvider.isFailingRecently`).
    enum InstantStart: Equatable { case none, rip, appleMusic }
    func instantStart(id: String, resolveId: String, title: String, artist: String, variant: SongVariant?,
                      editionLocked: Bool = false) -> InstantStart {
        if ripProvider.canPlayImmediately(resolveId) { return .rip }
        let song = projectedSong(id: id, title: title, artist: artist, variant: variant, editionLocked: editionLocked)
        return providers(for: song).first?.backend == .appleMusic && appleMusic.isPrefetched(song) ? .appleMusic : .none
    }

    /// Pre-resolve the upcoming rows that will stream from Apple Music (see
    /// `AppleMusicPlaybackProvider.prefetch`). Rows that would go rip-first are left alone.
    func prefetchAppleMusic(_ rows: [(id: String, title: String, artist: String, variant: SongVariant?, editionLocked: Bool)]) {
        let songs = rows
            .map { projectedSong(id: $0.id, title: $0.title, artist: $0.artist, variant: $0.variant,
                                 editionLocked: $0.editionLocked) }
            .filter { providers(for: $0).first?.backend == .appleMusic }
        if !songs.isEmpty { appleMusic.prefetch(songs) }
    }

    /// Can the Apple Music streaming backend play RIGHT NOW (enabled + authorized)? The
    /// row-transport reads this so a streamable-only song's ▶ enables with no rip server.
    var canStreamAppleMusic: Bool { appleMusicEnabled() && appleMusic.isReady }

    /// Run the matching engine: try each provider for `song` in order; the first that
    /// returns true wins (record it as `activeBackend`); if none does, surface the rip
    /// provider's error (the terminal fallback's failure is the actionable one).
    ///
    /// `atMs` (optional, default nil = from the top) is a CUE offset in ms from the
    /// song's 0:00 (spec §9 — the Studio Cues tab's tap-to-play-from-here). It threads
    /// straight through to the winning provider's `tryPlay`; see the protocol doc for
    /// each backend's seek mechanism and the live-HLS "cannot seek" caveat (CuesView
    /// should pre-check `cueSeekSupported(for:)` and show the "still ripping" disabled
    /// state instead of playing a cue that would silently start at 0:00).
    /// `statsId` (internal, default nil) — the id to RECORD as played when it differs from
    /// the resolving id: a variant play resolves under "<baseId>_clean" but history/stats/
    /// favorites must key the BASE song (the real catalog identity). Callers other than the
    /// id-convenience below pass nothing.
    func play(_ song: IndexSong, atMs: Int? = nil, statsId: String? = nil, preferLocalAudio: Bool = false,
              ripFirst: Bool = false) async {
        lastRequest = (song, atMs, statsId, preferLocalAudio, ripFirst)
        // SUPERSEDE TOKEN: a skip storm overlaps plays. A superseded play must not touch the
        // shared state the NEWER one owns — before, an older resolve's late failure wrote
        // `lastErrorMessage` after the newer play cleared it, and the sequencer read that as
        // the NEWER row being a dead source and skipped again (one ⏭ = two songs, or a silent
        // stop at the end); it could also stop the newer backend mid-cycle.
        playToken &+= 1
        let token = playToken
        lastErrorMessage = nil
        let chain = providers(for: song, preferLocalAudio: preferLocalAudio, ripFirst: ripFirst)
        if preferLocalAudio, chain.first?.backend == .ripServer, isAppleMusicSourced(id: song.id) {
            DiagLog.shared.log("npmix", "prefer-local song=\(song.id) → rip first (presign cached; Apple Music behind it)")
        }
        for provider in chain {
            // CANCELLED ⇒ stand down before the NEXT provider. A cancelled caller (the set's
            // stall hop cancels the stalled row's start) makes the in-flight provider throw
            // CancellationError — which reads as "this provider couldn't play" and used to fall
            // through to the rip provider, whose prefetched presign has no await that could
            // throw: it loaded the STALLED song over the on-device row the set had just hopped
            // to (drive log 2026-10-28 03:01:34 "AM tryPlay FAILED … CancellationError" →
            // "engine.load title=Honey" → "setlist ADOPT jump"). A local-file hop never calls
            // `play`, so the token alone didn't catch it.
            guard token == playToken, !Task.isCancelled else {
                NPLog.trace("coordinator: play \(song.id) cancelled/superseded before \(provider.backend) — standing down")
                return
            }
            // Switching backends: stop the previously-active one so two engines don't both
            // play (e.g. Apple Music wins after a prior rip, or vice-versa).
            if let active = activeBackend, active != provider.backend {
                providerFor(active)?.stop()
            }
            let won = await provider.tryPlay(song, atMs: atMs)
            guard token == playToken else {
                NPLog.trace("coordinator: play \(song.id) superseded — standing down (won=\(won))")
                // A superseded play that won its lane must not keep it: this is the only place that knows the lane started.
                // What happens depends on the lane's song and on the newest play (see settleStaleWin).
                if won { settleStaleWin(provider.backend, songId: song.id) }
                if !won, provider.backend == .ripServer { _ = ripProvider.takeLastError() }   // stale — never the newer play's
                return
            }
            if !won, Task.isCancelled {
                if provider.backend == .ripServer { _ = ripProvider.takeLastError() }   // the cancel, not a dead source
                NPLog.trace("coordinator: play \(song.id) cancelled — standing down")
                return
            }
            if won {
                activeBackend = provider.backend
                onPlay?(statsId ?? song.id, provider.backend)
                // Ask the server to prepare this user's OWN copy, if they have one.
                //
                // SERVER CONTRACT (enforced server-side, not here): `/rip` processes ONLY
                // audio the user uploaded for their own collection. A song the user has no
                // uploaded media for is a MISS — the server returns nothing and does not
                // acquire the audio from anywhere. Playback stays on whatever backend won
                // above. The miss is the correct outcome, never a gap for the server to fill.
                //
                // #TOUPDATE: the contract above is the TARGET. The server does not enforce
                // user-owned-media-only yet, and it currently runs unauthenticated. Remove
                // this marker once the server rejects anything the requesting user did not
                // upload, and authenticates the requester.
                //
                // Fire-and-forget: unawaited, never blocks or delays playback, failures are
                // silent. `requestRipIfNeeded` is idempotent and suspends (not blocks) on
                // the POST; a plain `Task` inherits this @MainActor.
                //
                // #TOUPDATE: the CONDITION below is still the pre-D6 one and does not match
                // the contract above. Gating on `.appleMusic` means the POST fires exactly
                // when the user is LEAST likely to have their own copy, and a reviewer
                // reading this binary sees "Apple Music playback → POST /rip", which is what
                // guideline 5.2.3 describes regardless of what the server does. Re-gate on
                // "user has unprocessed uploaded media for this song" once that signal
                // exists client-side.
                // OWNER-ONLY (integrity audit): the passive rip fan-out only fires for the
                // CATALOG OWNER. A hybrid user streaming from their subscription must never
                // silently enqueue a capture on the shared server keyed by a shared id — that
                // both mutates the owner's public bucket and runs work on their machine. When
                // per-user server auth lands, this widens back with the server enforcing scope.
                let owner = isCatalogOwner()
                let catalogOnly = AppleMusicCatalog.storeID(fromSongID: song.id) != nil
                NPLog.trace("passiveRip id=\(song.id) backend=\(provider.backend) owner=\(owner) catalogOnly=\(catalogOnly) fire=\(owner && provider.backend == .appleMusic && !catalogOnly)")
                if !owner, provider.backend == .appleMusic, !catalogOnly {
                    DiagLog.shared.log("rip", "passive rip skipped songId=\(song.id) reason=not-owner")
                }
                if owner, provider.backend == .appleMusic, !catalogOnly {
                    Task { await self.ripProvider.requestAsyncRip(song.id) }
                }
                return
            }
        }
        // No provider claimed the song — surface the rip server's error if it had one.
        if let err = ripProvider.takeLastError() {
            lastErrorMessage = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
        } else {
            lastErrorMessage = "Couldn’t play this track."
        }
    }

    /// Invalidate any `play` still in flight (its next provider / its error write stand down).
    /// The set calls this whenever it starts a row — including the burned / studio / profile
    /// branches that never go through `play` and so would otherwise leave an older resolve
    /// with nothing newer to be superseded by.
    /// Bumps the token only. It stops nothing: a play that already started a lane is stopped by `stopStaleWin`.
    func supersedePendingPlay() { playToken &+= 1 }

    /// A superseded play won its lane. `SingleRules.staleWinAction` decides from the lane's song and the newest play's lane
    /// and song: leave it (the newest play is this recording on this lane), stop it, or stop it and restart the newest play
    /// once (the stale audio took the lane from a different song the newest play had started).
    private func settleStaleWin(_ backend: PlaybackBackend, songId: String) {
        let action = SingleRules.staleWinAction(lane: backend, staleSongId: songId, laneSongId: laneSongId(backend),
                                                currentLane: activeBackend, currentSongId: lastRequest?.song.id)
        switch action {
        case .leave: return
        case .stop: stopStaleWin(backend, songId: songId)
        case .stopAndRestart:
            stopStaleWin(backend, songId: songId)
            restartCurrentPlay()
        }
    }

    /// The song this lane plays right now (nil when silent).
    private func laneSongId(_ backend: PlaybackBackend) -> String? {
        switch backend {
        case .appleMusic: return appleMusic.nowPlaying?.songId
        case .youtube: return youtube?.songId
        case .ripServer: return ripProvider.nowPlayingSongId
        default: return nil
        }
    }

    /// Restart the newest play once, from the position it asked for (the requested cue, not the live playhead). It is the same
    /// play, so the ledger does not count it again.
    private func restartCurrentPlay() {
        guard let req = lastRequest else { return }
        Task { await self.play(req.song, atMs: req.atMs, statsId: req.statsId, preferLocalAudio: req.preferLocalAudio,
                                   ripFirst: req.ripFirst) }
    }

    /// Stop a superseded win only while its lane still plays `songId`. A newer play that took the lane is left alone.
    private func stopStaleWin(_ backend: PlaybackBackend, songId: String) {
        switch backend {
        case .appleMusic: if appleMusic.nowPlaying?.songId == songId { appleMusic.stop() }
        case .youtube: if youtube?.songId == songId { youtube?.stop() }
        case .ripServer: ripProvider.stopIfPlayingSong(songId)
        default: break
        }
    }

    /// Convenience for the row ▶ given only (id, title, artist) — projects a minimal
    /// `IndexSong` and plays it. (The provider chain only needs id/name/artist + the
    /// source map keyed by id, so a minimal projection is sufficient.) `atMs` = optional
    /// cue offset, threaded through exactly like `play(_:atMs:)`. `variant` (a cleanOnly
    /// substitution) plays the song UNDER ITS VARIANT identity — the minimal song's id
    /// becomes "<id>_clean|_explicit" and its `appleMusicId` the edition's catalog id —
    /// while `statsId` keeps history/stats keyed on the base song.
    func play(id: String, title: String, artist: String, atMs: Int? = nil,
              variant: SongVariant? = nil, preferLocalAudio: Bool = false, ripFirst: Bool = false,
              editionLocked: Bool = false) async {
        let song = projectedSong(id: id, title: title, artist: artist, variant: variant,
                                 editionLocked: editionLocked)
        // A variant play resolves under its variant identity but must still SCORE as the
        // base song, so history/stats/favorites key the real catalog identity.
        await play(song, atMs: atMs, statsId: variant == nil ? nil : id, preferLocalAudio: preferLocalAudio,
                   ripFirst: ripFirst)
    }

    /// The EXACT `IndexSong` the row-▶ path hands to the provider chain for `id`. Split out
    /// of `play(id:…)` so the projection is reachable from tests: everything the streaming
    /// side decides about EDITION is derived from these fields, and a projection that drops
    /// them makes `AppleMusicProvider.streamCandidates` offer a bare, unverified primary —
    /// which streams the clean cut with the prefer-explicit toggle on. Testing the pure
    /// resolver instead of this projection is exactly how that shipped once already.
    func projectedSong(id: String, title: String, artist: String,
                       variant: SongVariant?, editionLocked: Bool = false) -> IndexSong {
        if let variant {
            var v = IndexSong.minimal(id: SongVariant.variantId(id, variant),
                                      name: title, artist: artist,
                                      appleMusicId: variantAppleMusicIdOfSong(id, variant))
            v.editionLocked = editionLocked ? true : nil
            return v
        }
        // Carry the catalog id (looked up) so the AM streaming provider is eligible — the
        // provider chain reads `appleMusicId` for a source-less streamable row — AND the
        // EDITION fields, without which `AppleMusicProvider.streamCandidates` can only ever
        // offer the primary id and the prefer-explicit preference silently does nothing.
        let ed = editionsOfSong(id)
        var song = IndexSong.minimal(id: id, name: title, artist: artist,
                                     appleMusicId: appleMusicIdOfSong(id),
                                     explicit: ed.explicit,
                                     appleMusicIdExplicit: ed.explicitId,
                                     appleMusicIdClean: ed.cleanId)
        song.editionLocked = editionLocked ? true : nil
        return song
    }

    /// Whether a cue offset passed to `play(_:atMs:)` would actually be APPLIED for
    /// `song` RIGHT NOW (spec §9). Derivation mirrors `providers(for:)` ordering:
    ///   • Apple Music would win (source match + ready) → true — play-then-seek works
    ///     regardless of rip state;
    ///   • otherwise the rip path decides: only a DURABLE cached S3 mp3 can seek. A song
    ///     whose rip is still IN FLIGHT (or not started) resolves to live HLS, which
    ///     cannot seek — CuesView shows those slots as a "still ripping" disabled state.
    /// Best-effort: if Apple Music is predicted to win here but its `resolve` MISSES at
    /// play time, the cycle falls through to the rip provider, which records the dropped
    /// cue in `ripProvider.lastCueDropped` (the after-the-fact backstop signal).
    /// NOTE for burned songs: local files don't route through the coordinator at all —
    /// CuesView plays those via `playLocalFile(..., startMs: cue + BurnStore.startMs(forSong:))`,
    /// which always seeks exactly; check `BurnStore.localURLForPlayback` FIRST, then this.
    func cueSeekSupported(for song: IndexSong) -> Bool {
        // Mirror providers()'s AM-first predicate (review catch: was checking only the private
        // "Apple Music (Local)" source, so cues were disabled on the on-device "Apple Music"
        // library + namespaced rows that stream-and-seek fine).
        let source = sourceOfSong(song.id)
        if (source == Config.appleMusicSourceName
            || source == AppleMusicLibraryStore.sourceName
            || AppleMusicCatalog.storeID(fromSongID: song.id) != nil),
           appleMusicEnabled(), appleMusic.isReady { return true }
        return ripProvider.canCueSeek(song.id)
    }

    // MARK: Unified transport (delegate to the active provider)

    /// Whether the active backend is currently playing (unified play/pause glyph).
    var isPlaying: Bool { activeProvider?.isPlaying ?? false }

    func togglePlayPause() { activeProvider?.togglePlayPause() }

    /// Seek the Apple Music streaming backend (the rip backend scrubs via `PlayerEngine`
    /// directly, so it doesn't route through here).
    func seekAppleMusic(to seconds: Double) { appleMusic.seek(to: seconds) }

    func stop() {
        activeProvider?.stop()
        activeBackend = nil
    }

    /// Stop the Apple Music stream IF it's the active backend. Local files (burned/studio) play
    /// through `PlayerEngine` directly, bypassing this coordinator, so when the setlist advances
    /// from a streamed track to a local one nothing else stops MusicKit — without this the
    /// previous song keeps playing underneath the new one.
    func stopAppleMusicIfActive() {
        guard activeBackend == .appleMusic else { return }
        appleMusic.stop()
        activeBackend = nil
    }

    /// Silence the streaming lanes before a LOCAL file starts on the engine (burned, studio, profile, prefetched cut).
    /// The backend is cleared BEFORE the stop, so an end callback from that stop finds no active backend and cannot
    /// advance the set. A rip backend is not touched here: its stop would stop the engine that is about to play.
    func stopNonEngineLanes() {
        let wasAppleMusic = activeBackend == .appleMusic
        let wasYouTube = activeBackend == .youtube || (youtube?.isActive ?? false)
        if wasAppleMusic || wasYouTube { activeBackend = nil }
        if wasAppleMusic { appleMusic.stop() }
        if wasYouTube { youtube?.stop() }
    }

    /// Is `songId` the Apple Music now-playing song? (The rip path keeps keying off
    /// `RipsStore.nowPlaying` directly — the coordinator doesn't duplicate that state — so
    /// this only answers the Apple Music branch. The row ▶ ORs the two together.)
    ///
    /// BASE-ID TOLERANT, deliberately: an edition-substituted row streams under its VARIANT
    /// id ("sng_…_clean"/"_explicit") while every caller asks with the BASE id the row
    /// displays. Exact `==` left the gate closed for the whole track, so the deck's tonearm
    /// read the idle local engine's 0:00 all song and the artwork URL was never consulted —
    /// the "progress stuck at 0:00 / no art" pair on substituted streams. Same dual-id
    /// tolerance as `SetlistPlayer.Item.matches`; the base-id derivation can never match a
    /// DIFFERENT song.
    func isAppleMusicNowPlaying(_ songId: String) -> Bool {
        guard activeBackend == .appleMusic, let np = appleMusic.nowPlaying?.songId else { return false }
        return SongVariant.baseId(np) == SongVariant.baseId(songId)
    }

    // MARK: Provider lookup

    private var activeProvider: (any TrackPlaybackProvider)? {
        activeBackend.flatMap(providerFor)
    }

    private func providerFor(_ backend: PlaybackBackend) -> (any TrackPlaybackProvider)? {
        switch backend {
        case .ripServer:  return ripProvider
        case .appleMusic: return appleMusic
        case .youtube:    return youtube
        }
    }
}
