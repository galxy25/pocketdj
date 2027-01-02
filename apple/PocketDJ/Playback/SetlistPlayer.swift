import Foundation
import Observation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// Feature 3 — Setlist PLAY ALL. A thin sequencer that plays a setlist's tracks IN ORDER,
/// one at a time, auto-advancing when each finishes. For each track it chooses the SOURCE:
///   • a BURNT local file (`BurnStore.localURL(forSong:)`) → played directly through the
///     SAME `PlayerEngine` the inline player binds to, or
///   • otherwise STREAM via `PlaybackCoordinator` (Apple Music / rip-on-demand).
/// Both routes set `RipsStore.nowPlaying`, so the existing per-row `InlinePlayerSlot`
/// lights up the current track with zero new player UI.
///
/// Auto-advance rides `PlayerEngine.onTrackEnded` (the finite-item end notification). A
/// LIVE HLS track has no end event, so the sequencer surfaces a "Next" affordance
/// (`waitingForLive`) rather than freezing. A dead/unplayable source (coordinator error or
/// a purged burnt file) advances immediately. Stops at the end.
/// The performance log's wall clock and song position. The app keeps wall time and the playhead; tests
/// replace them to drive the log without audio or sleeps.
enum PerformanceClock {
    static var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// Tests only: a song position that overrides the playhead. Nil in the app.
    static var songMs: (() -> Int)?
}

@MainActor
@Observable
final class SetlistPlayer {
    /// One playable track. `id` is the catalog songId; title/artist label the now-playing.
    /// `lengthMs` (the track's known length from the catalog/setlist snapshot) drives the
    /// position boundary so a track inside a shared album-rip file advances at its OWN end,
    /// not the album file's; nil ⇒ rely on the natural end.
    struct Item: Equatable {
        let id: String; let title: String; let artist: String
        var lengthMs: Int? = nil
        /// Total plays before advancing (a performance item's loop count). nil/≤1 ⇒ once.
        /// Excluded from equality — it's a playback parameter, not row identity.
        var repeatCount: Int? = nil
        /// Edition override — a cleanOnly collection substituting the clean cut, OR the
        /// global "Prefer explicit versions" preference stamped at `play()` (see
        /// `EditionPolicy`). Excluded from equality like `repeatCount` — a playback
        /// parameter, not row identity (`uid` covers instance identity).
        var variant: SongVariant? = nil
        /// True when `variant` is a content RESTRICTION (a clean-only collection / a frozen
        /// setlist stamp) rather than the global preference. Locked rows never fall back to
        /// another edition's file and are never re-stamped by the live preference — that is
        /// what makes the collection's clean flag BEAT the global toggle. Excluded from
        /// equality for the same reason as `variant`.
        var editionLocked: Bool = false
        /// The wanted edition's CATALOG ID, carried from the `EditionPolicy.Decision` that
        /// stamped this row — the lazy rip's hard gate (no id ⇒ nothing is ever enqueued).
        /// Excluded from equality; a playback parameter, not row identity.
        var editionCatalogId: String? = nil
        /// The row's edition BEFORE a clean lock was put on it (np-filters R2/§8.3): set when a Clean lock (the
        /// collection's flag at play, or the chip) is applied, so turning the lock off restores the original cut.
        var preLock: PreLock? = nil
        struct PreLock: Equatable {
            var variant: SongVariant?
            var editionCatalogId: String?
        }
        /// Pocket Wheel run provenance (§4.1): which run placed this row, at which slot, for which
        /// collection, with what score — and whether the listener has since MOVED it (`pinned`).
        /// nil for every row the user added by hand. Excluded from equality like `variant`.
        /// Rows with `plan == nil` or `pinned` are NEVER replaced by a re-plan.
        var plan: PlanTag? = nil
        /// DJ Mode: the LISTENER put this row in the NEXT-UP slot (Play Next, a drag / move to
        /// the top of Up Next, a "play next" tap, a jukebox / remote insert at next — or the stall
        /// hop's deferred row). While it is the next row the selector never moves it nor puts
        /// anything ahead of it; it re-anchors the set on it (Levi 2026-11-09: "respect user edits
        /// of the queue for at least the next-up song"). Rows added / moved to the middle or the
        /// end are ordinary planner material. Cleared when it plays or another edit takes the
        /// slot. Rides the snapshot (`Row.djUserNext`). Excluded from equality like `plan`.
        var djUserNext = false
        /// DJ Mode aging: how many plans pushed this row later (in-memory). At
        /// `SetlistPlayer.djMaxDeferrals` it holds its place. Excluded from equality.
        var djDeferrals = 0
        /// SMART SHUFFLE: this row is a sprinkled RECOMMENDATION (not part of the source list) —
        /// the Up Next list badges it and offers Add / Remove. Cleared when the listener adds it
        /// to the origin collection. Excluded from equality like `plan`; rides the snapshot.
        var smartRec = false
        /// The Clean versions chip made this stamp (np-filters §8.3). Turning the chip off clears exactly these.
        /// Excluded from equality; rides the snapshot row.
        var sessionClean = false

        /// This row's edition decision, reassembled for the storage + rip layers.
        var editionDecision: EditionPolicy.Decision {
            EditionPolicy.Decision(
                edition: variant,
                reason: variant == nil ? .none : (editionLocked ? .collectionCleanOnly : .globalPreference),
                catalogId: editionCatalogId)
        }
        /// Per-INSTANCE identity for live-queue rows (a song can repeat in a set, so
        /// `id` can't identify a row). Lets the Now Playing panel remove exactly the
        /// row the user tapped even when the queue shifts underneath the tap (a track
        /// ending mid-interaction). Excluded from equality — two Items for the same
        /// track are still equal.
        var uid = UUID()

        /// The id playback RESOLVES under — the variant songId when an edition override is
        /// set (burned files, rips, stems, streams all key on it), else the base id.
        /// History/stats/favorites keep keying `id` (the real song).
        var resolveId: String { variant.map { SongVariant.variantId(id, $0) } ?? id }

        /// The key this row's STEMS are stored, requested and matched under. A clean-only LOCKED row
        /// plays `<base>_clean`, so its stems come only from that key, and none at all when it has
        /// none: the base's stems carry the explicit vocals. Every other row keeps its id.
        var stemKey: String { editionLocked && variant == .clean ? resolveId : id }

        /// Whether an OBSERVED now-playing id identifies THIS row — the ownership test every
        /// end-of-track / jump guard uses. A substituted row answers to BOTH of its ids
        /// because the two play paths stamp different ones: a stream / rip resolves under
        /// `resolveId` ("sng_…_clean", set by the coordinator's minimal song), while a burned
        /// file plays under the base `id` (`playLocalFile(songId: it.id)`, so the card + stats
        /// keep the real song). A plain row's two ids coincide, so it never answers to a
        /// variant id — a foreign edition of the same song stays a foreign play.
        func matches(_ observedId: String) -> Bool { observedId == id || observedId == resolveId }

        static func == (lhs: Item, rhs: Item) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title
                && lhs.artist == rhs.artist && lhs.lengthMs == rhs.lengthMs
        }
    }

    /// A Pocket Wheel run row's provenance (see `Item.plan`).
    struct PlanTag: Hashable, Codable, Sendable {
        var runId: UUID
        var slot: Int
        var collectionId: String?
        var score: Double
        var pinned: Bool
    }

    private(set) var queue: [Item] = [] {
        // Any queue mutation (fresh play, live edits, shuffle wrap, edition re-stamps)
        // invalidates the O(n) projections memoized below — both exist because rebuilding
        // them per call was an O(26k) main-thread cost on every skip / track start.
        // `queueGeneration` is what lets the DEFERRED cold rebuild (see `persistSession`)
        // recognize it is stale: a snapshot built for generation N must never be memoized
        // or persisted once the queue has moved to N+1.
        didSet {
            sessionRowsMemo = nil; queueIdsMemo = nil; queueGeneration &+= 1
            scheduleStemLockReplan()           // a live-queue edit can change the upcoming tracks
            scheduleRipWindowReconcile()       // …and which rows are inside the rip-ahead window
            scheduleDJReplanOnEdit()           // DJ Mode re-plans after a (debounced) edit
        }
    }
    /// Monotonic queue identity for the off-main session-row projection (see above).
    @ObservationIgnored private(set) var queueGeneration = 0
    /// A cold session-row projection is being built off-main; further snapshots wait for it
    /// (its landing persists with the then-current position, so nothing is lost).
    @ObservationIgnored private var sessionRowsBuildInFlight = false
    /// The `positionMs` intent of the call that kicked the cold build (play/index moves pass
    /// an explicit 0 so a kill mid-advance never resumes the new track at the old offset).
    @ObservationIgnored private var pendingColdPositionMs: Int?
    /// The queue generation `pendingColdPositionMs` was stamped AGAINST. A superseded
    /// generation's explicit stamp (an index-move 0, a resume offset) must never be persisted
    /// against a NEWER queue — a mid-build queue edit otherwise restored at the wrong offset.
    @ObservationIgnored private var pendingColdPositionGen = 0
    /// Memoized `PlaybackSessionStore.Row` projection of `queue` — `persistSession` fires on
    /// every index move (every skip), and re-mapping a 26k-track queue each time was most of
    /// the skip's main-thread cost on huge sets.
    @ObservationIgnored private var sessionRowsMemo: [PlaybackSessionStore.Row]?
    /// Memoized song-id set of `queue` for `inRunningQueue` (the play-history attribution
    /// hook calls it on every track start; a linear scan of 26k rows per start adds up).
    @ObservationIgnored private var queueIdsMemo: Set<String>?
    /// Index into `queue` (NOT track.id — a song can repeat in a setlist).
    /// Every index change settles the play in flight first, so the play closes at the position it reached
    /// on the row it was playing (not at the last 2 s tick, and not at the new row's position).
    private(set) var index = 0 {
        willSet { performanceSettlePosition() }
    }
    private(set) var isRunning = false
    // Now Playing single (docs/design/now-playing-single.md): a song started outside the set plays over it.
    // Set only by `playSingle` (phase 1c-ii). While set, every automatic start and advance is ignored.
    /// The single playing over the set, or nil.
    private(set) var interruptingSingle: Item? { didSet { singleEdgeSeq &+= 1 } }   // every single start and end
    /// The interrupted row as it was when the single started (uid, following rows, position, state).
    @ObservationIgnored private var singleCapture: SingleCapture?
    /// Stale-callback guard for the single's own callbacks (see `SingleToken`).
    @ObservationIgnored private(set) var singleToken = SingleToken()
    /// The single's load, cancelled on every clear.
    @ObservationIgnored private var singleTask: Task<Void, Never>?
    /// True from the single's start until its load wins, fails or is cleared (▶ never restarts a load in flight).
    private var singleLoading = false
    /// The song whose single is loading now (nil when none). The collection row shows its spinner from this.
    var singleLoadingSongId: String? {
        if singleLoading { return interruptingSingle?.id }
        // A caller's one-song set (no set was running) shows its spinner until its row is audible.
        // Only the first audio (handleFirstAudio, every lane), a later start, stop, or the set's failure clears it.
        // A pause does not: a paused, audible caller set shows its row's ▶.
        guard let id = callerSetSongId, index < queue.count, queue[index].id == id else { return nil }
        return id
    }
    /// The song a caller started as a one-song set with no set running. Held until its first audio (then cleared),
    /// or until a later start, stop, or the set's failure. It is the only state the no-set path reports through.
    private(set) var callerSetSongId: String?
    @ObservationIgnored private var callerSetNotices = false
    /// The last single that failed before sound (one-shot feedback for the caller: a row alert, or the deck notice).
    /// The next start clears it; a superseded or cancelled single never sets it.
    struct SingleFailure: Equatable { let songId: String; let reason: String }
    private(set) var singleFailure: SingleFailure?
    /// The current single's caller asked for a deck notice on failure (Browse, Discover, YouTube search).
    @ObservationIgnored private var singleFailureNotices = false
    /// True once the single has sounded (its first audio). A failure before this is "failed before sound".
    @ObservationIgnored private var singleSounded = false
    /// The first start outcome has been decided for the current token (the load's result or its timeout).
    @ObservationIgnored private var singleDecided = false
    @ObservationIgnored private var singleTimer: Task<Void, Never>?
    /// The listener paused, or the route went away, while the single loaded: it arrives silent, and ▶ starts it.
    @ObservationIgnored private var singleHoldSilent = false
    /// The listener paused the single. A stray MusicKit play must not resume it.
    @ObservationIgnored private(set) var singleUserPaused = false
    /// The song of the last single set (kept after it ends, so its own now-playing change is recognised).
    @ObservationIgnored private var lastSingleSongId: String?
    /// The single's own position, sampled about once a second while it sounds. A restart resumes from it (0:00 only when unknown).
    @ObservationIgnored private var singleLastPositionMs: Int?
    #if DEBUG
    /// Test seam: when set, a row start stops before any lane runs, so no provider or audio runs.
    @ObservationIgnored var suppressStartsForTests = false
    #endif
    /// Ordered lane calls for tests (empty and inert in Release): "stop:<lane>" from silenceAllLanes, "start:single" from attemptSingleLoad.
    @ObservationIgnored private(set) var laneCallLogForTests: [String] = []
    private func logLane(_ call: String) {
        #if DEBUG
        laneCallLogForTests.append(call)
        #endif
    }
    #if DEBUG
    /// Test seam: the start window for a single, in nanoseconds (the production value is 12 s).
    @ObservationIgnored var singleStartTimeoutOverrideForTests: UInt64?
    /// Test seam: a stand-in for the cloud chain (`coordinator.play`), so a single's load never touches the network.
    /// Returns true when the stand-in "wins".
    @ObservationIgnored var singleCloudLoadStubForTests: (@MainActor (Item) async -> Bool)?
    /// Test seam: the start offset the single's last load began at.
    @ObservationIgnored private(set) var lastSingleLoadStartMsForTests: Int?
    /// Test seam: the position the held row was last asked to resume at (a seek while held, or a resume).
    @ObservationIgnored private(set) var lastHeldResumeMsForTests: Int?
    /// Test seam: the resume point the held row carries right now (nil when none).
    var pendingResumeMsForTests: Int? { pendingResumeMs }
    #endif
    /// True while THIS player's engine actually owns the system Now Playing card
    /// (`NowPlayingArbiter`) — the "is `queue`/`index` really what's audible" check.
    ///
    /// `isRunning` alone is not proof of that: Mix plays through its own engine entirely, and
    /// never touches this player's `isRunning`/`queue`/`index` when a deck starts — the two
    /// engines are that separate. So after switching to a Mix session, `isRunning` and the old
    /// recommendation `queue` can sit stale for as long as the app stays open, and every SYNC
    /// surface reading them directly (the deck, the mini bar, CarPlay's Now Playing card, the
    /// widgets) would keep showing 👍/👎 — and filing a verdict — against a song that stopped
    /// sounding the moment Mix took over. Gate on this alongside `isRunning` wherever "what's
    /// playing right now" has to mean audibly, not just "this queue hasn't been torn down yet".
    var isNowPlayingOwner: Bool { NowPlayingArbiter.shared.isActive(player) }
    /// The id of the COLLECTION currently playing (a setlist id) — so a detail screen knows
    /// whether IT is the one playing (vs. another set playing in the background after the user
    /// navigated away). nil when idle. This is what makes playback survive navigation: the
    /// sequencer is app-scoped, so leaving a screen never tears it down — only starting a
    /// DIFFERENT collection (a fresh `play`) replaces it.
    private(set) var sourceSetlistId: String?
    /// The song id of the track the sequencer is currently on, or nil when idle.
    var currentSongId: String? { isRunning && index < queue.count ? queue[index].id : nil }
    /// The song that SOUNDS: a caller's single while one is set, else the row. Identity readers (favorite, verdict,
    /// "this song", widget, CarPlay now-playing) use this. `currentSongId` stays the interrupted row for the set's own logic
    /// and the queue.
    var nowShowingItem: Item? {
        if isRunning, let single = interruptingSingle { return single }
        return isRunning && index < queue.count ? queue[index] : nil
    }
    var nowShowingSongId: String? { nowShowingItem?.id }
    /// The sounding song's stem key: the id its stems are stored and loaded under (a single's own while one is set).
    var currentStemKey: String? { nowShowingItem?.stemKey }
    /// True when `songId` is a member of the RUNNING queue. The Play-History hook uses this (not
    /// `currentSongId ==`) to attribute a play to the set: tapping a member row to jump ahead
    /// fires the play BEFORE the deferred `adoptNowPlayingIfJumped` moves the index, so a
    /// current-track equality check would mislabel that member play as a Browser single.
    func inRunningQueue(_ songId: String) -> Bool {
        guard isRunning else { return false }
        let ids: Set<String>
        if let memo = queueIdsMemo { ids = memo }
        else { ids = Set(queue.map(\.id)); queueIdsMemo = ids }
        return ids.contains(songId)
    }

    /// Resolves the Play-History (source-kind, set name) for a run's `sourceSetlistId`. Wired at
    /// app init to read `CollectionsStore.historyContext`. CAPTURED at `play()` time into
    /// `capturedHistoryContext` so a play mid-run is attributed to THIS run's origin even after a
    /// newer `playNow` has already mutated the shared now-playing source during a navigation gap.
    @ObservationIgnored var historyContextProvider: ((String?) -> (source: PlayHistoryStore.PlaySource, name: String?))?
    private(set) var capturedHistoryContext: (source: PlayHistoryStore.PlaySource, name: String?)?

    /// Resolves the NAVIGABLE origin collection (kind + collection id) for a run's
    /// `sourceSetlistId` — wired at app init to `CollectionsStore.originCollection`.
    /// CAPTURED at `play()` (the historyContextProvider doctrine: a later playNow must not
    /// retag this run) and PERSISTED in the durable-session snapshot, so the Up Next
    /// header's collection button re-opens the right collection even after a restore.
    @ObservationIgnored var originProvider: ((String?) -> (kind: PlayHistoryStore.PlaySource, id: String)?)?
    private(set) var capturedOrigin: (kind: PlayHistoryStore.PlaySource, id: String)?

    /// Fired when the user ADVANCES AWAY from the current track — in-app/remote ⏭, the AM
    /// `systemSkip` end reason, a jump to another row, a play-now, or a fresh play replacing a
    /// running set. NEVER on a natural end / repeat / length-boundary or dead-source
    /// auto-advance / ⏮ / stop. Payload: (songId, song-relative positionMs — nil when the old
    /// track's clock is already gone (the adopt path), durationMs or nil when unknown).
    /// Skip CLASSIFICATION lives in `SkipTracker`, not here — this only reports what happened.
    @ObservationIgnored var onAdvanceAway: ((String, Int?, Int?) -> Void)?
    /// ~1 Hz position sample for the current track (rides the existing session ticker) —
    /// feeds `SkipTracker`'s high-water mark. Payload mirrors `onAdvanceAway`.
    @ObservationIgnored var onPositionSample: ((String, Int, Int?) -> Void)?
    /// ~1 Hz, ONLY while audio is actually playing (not paused, not held) — the listening-session
    /// idle clock (`SmartShuffleController.touch`). Separate from `onPositionSample`, which also
    /// ticks while paused.
    @ObservationIgnored var onAudiblePlayTick: (() -> Void)?
    /// Fired when the row at `index` starts FROM 0:00 — every sequencer-initiated start except
    /// a restore-resume (which re-enters mid-song). For a track change the payload is redundant
    /// (the play hooks record and re-arm the tracker); it is LOAD-BEARING for the replays that
    /// record NOTHING — repeat-one, a per-track repeat pass, a duplicate consecutive row, a
    /// same-song play-now — where the rip path's same-id dedupe means no `onPlay` ever fires:
    /// without this signal the SkipTracker's high-water mark kept pass 1's peak and shielded a
    /// genuine ⏭ during the replay from ever counting as a skip.
    @ObservationIgnored var onTrackRestart: ((String) -> Void)?
    /// The CURRENT catalog title/artist for a song id (edits applied) — an album glide retitles
    /// the card from it, so a rename shows on the very next song. nil ⇒ the row's snapshot.
    @ObservationIgnored var catalogNames: ((String) -> (title: String, artist: String)?)?

    // MARK: Durable playback session (force-quit → relaunch restore)

    /// The durable-session store (injected at app init, like `historyContextProvider`; nil in
    /// most unit tests). Every structural change to the run — play, index move, live-queue
    /// edit — snapshots into it immediately; the playing position rides a throttled refresh.
    @ObservationIgnored var sessionStore: PlaybackSessionStore?
    /// Relaunch: re-seeds the collection store's origin from the restored snapshot (wired in PocketDJApp). It runs
    /// before the black-only check, so the restored run's gates see the collection it came from.
    @ObservationIgnored var restoreOrigin: ((PlayHistoryStore.PlaySource, String) -> Void)?
    /// Identity of the CURRENT run's persisted session — fresh per `play()`, re-adopted by a
    /// restore (so a restored run keeps overwriting the same snapshot).
    @ObservationIgnored private var sessionId = ""
    /// True after `restore(from:)` until the first transport action: the set is ACTIVE (the
    /// home deck renders played/current/up-next) but NO audio has started — no AVAudioSession
    /// touch, no system Now Playing card (the app isn't playing anything). The first ▶ goes
    /// through `resumeFromHold()`, which starts real playback AT the saved position.
    private(set) var isHeldForResume = false
    /// The saved mid-song position (ms from the song's 0:00) the first ▶ resumes at.
    @ObservationIgnored private var pendingResumeMs: Int?
    /// ~1 Hz position sampler feeding the store's throttled refresh while a set runs.
    @ObservationIgnored private var positionTicker: Task<Void, Never>?
    /// True when the current track is a live stream with no natural end — the UI shows a
    /// "Next" control so the set never silently freezes on it.
    private(set) var waitingForLive = false

    // MARK: Rip-ahead window + auto-advance cascade breaker (2026-10-13 "Potential" cascade)

    /// The playback rips THIS session got queued (see `PlaybackRipWindow`).
    @ObservationIgnored private(set) var ripWindow = PlaybackRipWindow()
    @ObservationIgnored private var ripWindowReconcileQueued = false
    /// Sends `POST /rip-cancel` for ids that left the window. Defaults to
    /// `RipsStore.cancelCollection`; tests capture the ids instead.
    @ObservationIgnored var cancelPlaybackRips: (([String]) -> Void)?
    /// Consecutive quick auto-advances (see `AutoAdvanceCascadeBreaker`).
    @ObservationIgnored private var cascade = AutoAdvanceCascadeBreaker()
    /// Audible seconds the CURRENT track has produced (sampled by the session ticker; reset on
    /// every start). Feeds the cascade breaker and the rip window's "heard" exemption.
    @ObservationIgnored private(set) var trackAudibleSeconds: Double = 0
    @ObservationIgnored private var lastAudibleSample: Date?
    /// The cascade breaker stopped auto-advance: the deck holds the current row paused until
    /// the listener acts (▶ retries this row; ⏭/⏮/jump move on).
    private(set) var pausedByCascade = false
    /// A short status for the deck ("Playback paused — Apple Music was interrupted"); nil when
    /// there is nothing to say. Cleared by any transport action or once audio flows again.
    private(set) var playbackNotice: String?
    static let appleMusicInterruptedNotice = "Playback paused — Apple Music was interrupted"
    static let cascadeGenericNotice = "Playback paused — the last few tracks didn’t play"

    /// F4 — true while the Now Playing mix mini-panel has swapped the current track's audio off the
    /// `AVPlayer` into `NowPlayingDSP` (the DSP owns the audio; the AVPlayer is idle, and the system
    /// Now Playing card is published on the DSP's behalf via `PlayerEngine.beginExternalNowPlaying`,
    /// so there is still exactly ONE card writer). Ephemeral — reset to false on every track change.
    /// EVERY engage path flips it (a touch, a Stem/FX Lock track start, a growing-file start, the
    /// Apple Music hand-off), so the FX Lock checks its carried effects reached the DSP right here.
    private(set) var mixEngaged = false {
        didSet { if mixEngaged, !oldValue { fxLockDidEngage() } }
    }

    /// CRITIC-D — set when a DEVICE-mode run finished without EVER loading a single burned
    /// file (the whole queue was unplayable on-device). One-shot, non-optional signal the
    /// playback surface reads to show a transient "no burned files" banner — so device mode
    /// never silently dead-ends with nothing playing. Cleared on the next `play(_:)`.
    private(set) var deviceQueueUnplayable = false
    /// The `sourceSetlistId` of the run that RAISED that flag.
    ///
    /// ── WHY THE FLAG ALONE WAS NOT ENOUGH (a four-month-dead alert) ──────────────────────────
    /// Every surface binds the banner on "the flag is up AND this run is mine", and the only
    /// identity available was `sourceSetlistId` — which `stop()` sets to nil, and `advanceToNext`
    /// calls `stop()` on the line BEFORE it raises the flag. So the test was always nil-vs-id and
    /// the alert could never fire, on any screen, for any set. Device mode dead-ending in silence
    /// is the exact failure it was written to prevent.
    ///
    /// Captured before the teardown and published beside the flag, so the pair survives the run
    /// that produced it. Cleared with it (`clearDeviceUnplayable`) and on the next `play`/`restore`.
    private(set) var deviceUnplayableSourceId: String?
    /// Tracks (within the current run) whether ANY track has loaded a burned file — so a
    /// device-mode set that reaches the end with nothing loaded can raise the banner.
    private var loadedAnyDeviceTrack = false
    /// Plays LEFT for the current track (a performance item's repeat count). Set fresh whenever
    /// the index moves onto a new track; decremented on each natural end until it hits 1, at which
    /// point `advance()` moves on. Always ≥ 1 (`normalizedRepeat`).
    private var currentPlaysRemaining = 1
    /// Monotonic claim ticket for `playCurrent`'s async cloud resolve — a newer skip/jump bumps
    /// it, and an older resolve returning late checks it and stands down (see the SUPERSEDE
    /// GUARD comment at the await). Local-file branches are synchronous and never race.
    private var playGeneration = 0

    /// Whole-session repeat mode (off / all / one) — see `RepeatMode`. Sticky across `play()`
    /// calls (a system-player convention) and restored from the durable session. `.all` wraps the
    /// queue at its end; `.one` replays the current track on natural end (an explicit ⏭ still
    /// advances). Observed by the Now Playing deck + widget; mirrored to the lock-screen /
    /// CarPlay `changeRepeatModeCommand`.
    private(set) var repeatMode: RepeatMode = .off
    /// The repeat mode the PLAYBACK obeys: a Pocket Wheel run is exactly 100 played-through songs
    /// (W2), so repeat never applies while one owns the sequencer — WITHOUT touching the user's
    /// sticky `repeatMode`, which the next ordinary set picks straight back up.
    ///
    /// EVERY repeat surface (Now Playing deck, widget, CarPlay, lock-screen card) shows THIS, not
    /// the sticky mode — a glyph lit for `.all` while the run will still stop at song 100 lies.
    var effectiveRepeatMode: RepeatMode {
        isRepeatForcedOff ? .off : repeatMode
    }
    /// True while a Pocket Wheel run (`pwr_` tag) owns the sequencer: repeat is forced off (W2)
    /// and the repeat controls are inert (`setRepeatMode` ignores them), so a tap can't silently
    /// change a sticky mode the glyph isn't showing.
    var isRepeatForcedOff: Bool {
        sourceSetlistId?.hasPrefix(PocketWheelIds.runTagPrefix) == true
    }
    /// Whether the running queue's UPCOMING tail is live-shuffled. Reset per `play()` (the new
    /// queue is presented in its given order — the one-shot `playNow(shuffle:)` handles initial
    /// randomization). Toggling ON permutes `queue[(index+1)...]`; OFF restores the tail's
    /// pre-shuffle order. Never touches the current/played region (the live-queue-edit contract).
    private(set) var shuffleMode: ShuffleMode = .off
    /// Any live shuffle (plain OR smart) — every legacy reader (widget, lock screen, Remote) keeps
    /// this boolean view; `shuffleMode` is the three-state truth.
    var shuffleEnabled: Bool { shuffleMode != .off }
    /// The original relative order (by `Item.uid`) captured the FIRST time shuffle is enabled in a
    /// run, so shuffle-OFF can restore the upcoming tail's pre-shuffle order. Session-only (uids are
    /// per-instance and not persisted) — a restored run whose shuffle was on keeps its shuffled
    /// order (which is what was playing) and can't recover a pre-shuffle order it never saw.
    @ObservationIgnored private var canonicalOrder: [UUID]?

    // MARK: Smart shuffle state (see SmartShuffle/ and docs/design/smart-shuffle.md)
    /// The app-scoped listening session + input builder (nil in tests that don't care).
    @ObservationIgnored var smartShuffle: SmartShuffleController?
    /// The Settings knobs, read at every plan (recs on/off, cadence, spacing).
    @ObservationIgnored var smartShuffleSettings: () -> SmartShuffleSettings = { SmartShuffleSettings() }
    /// What the boolean surfaces (lock screen, widget, Siri) mean by "on" — Settings' sticky mode.
    @ObservationIgnored var stickyShuffleMode: () -> ShuffleMode = { .shuffle }
    /// Fired when the listener picks a live mode, so Settings can make it the sticky one.
    @ObservationIgnored var onShuffleModeChosen: ((ShuffleMode) -> Void)?
    /// Add a sprinkled rec to its origin collection (kind, id, songId) → success.
    @ObservationIgnored var addSmartRecToOrigin: ((PlayHistoryStore.PlaySource, String, String) -> Bool)?
    @ObservationIgnored private var smartReplanTask: Task<Void, Never>?
    @ObservationIgnored private var smartPendingReason: String?
    /// The reason of the plan that is RUNNING now (set when its debounce ends, cleared when it lands
    /// or is abandoned) — a later outcome must not downgrade a running full plan.
    @ObservationIgnored private var smartInflightReason: String?
    @ObservationIgnored private var smartTaskGeneration = 0
    /// Varies the per-song jitter per run / repeat wrap (the session seed is stable).
    @ObservationIgnored private var smartSalt: UInt64 = 0
    @ObservationIgnored private var smartRetries = 0
    @ObservationIgnored private var applyingSmartOrder = false
    private static func randomSalt() -> UInt64 { var g = SystemRandomNumberGenerator(); return g.next() }
    /// Smart plans landed so far (tests / diagnostics).
    @ObservationIgnored private(set) var smartReplanCount = 0
    /// The reason of the last smart plan that landed.
    @ObservationIgnored private(set) var smartLastAppliedReason: String?

    private let player: PlayerEngine
    private let rips: RipsStore
    private let burns: BurnStore
    private let coordinator: PlaybackCoordinator

    /// SEAM (Item 7, owned by Native2/Server): the global device/cloud playback mode,
    /// injected from settings at `ensurePlayer` time. Defaults to `.cloud` so today's
    /// stream-first behaviour is unchanged until the mode toggle is wired.
    var playbackMode: () -> PlaybackMode = { .cloud }

    /// STUDIO SEAM (spec §8, wired at app init to `StudioStore.localURLForPlayback`):
    /// resolve a studio id (`smp_`/`lp_`/`ptn_`) to its playable LOCAL file. The
    /// returned `release` closure keeps a user-folder file's security scope open
    /// through playback (the BurnStore `res.release` contract — the player calls it on
    /// stop / next load). nil until wired; a nil RESULT (item deleted, dirty pattern
    /// bounce, unreachable folder) makes the row skip forward exactly like an
    /// unresolvable song — no end event would ever fire for it.
    var studioResolve: ((String) -> (url: URL, release: (() -> Void)?, title: String, lengthMs: Int)?)?

    /// PROFILE ("Pocket DJ") SEAM (wired at app init to `ProfileSourceStore.localURLForPlayback`):
    /// resolve a `pdj_` id to its device-local original. Same tuple as `studioResolve`; `release` is
    /// always nil (app-managed audio holds no security scope). A nil RESULT (absent local file, e.g.
    /// a metadata-synced item whose asset isn't on this device) makes the row skip forward.
    var profileResolve: ((String) -> (url: URL, release: (() -> Void)?, title: String, lengthMs: Int)?)?

    /// F4 SEAM (wired at app init): the single-deck DSP engine the Now Playing mix mini-panel drives.
    /// nil in unit tests that don't exercise the hand-off. The sequencer owns the AVPlayer↔DSP swap so
    /// end-advance, the durable session, and the single-owner lock-screen card stay coherent across it.
    @ObservationIgnored var dsp: NowPlayingDSP? {
        didSet {
            wireStemLockHooks()
            wirePerformanceHooks()
            stampFXLockIfIdle()            // a session restored before the seam was wired
        }
    }

    /// SHADOW DJ (stage A): where finished plays are stored (docs/design/shadow-dj.md §3). nil, the
    /// default, records nothing and does no work; the app wires a store at launch.
    @ObservationIgnored var performance: PerformanceStore? { didSet { wirePerformanceHooks() } }
    /// SEAM: the active profile id (wired at app init), stamped on every play.
    @ObservationIgnored var performanceProfileId: () -> String = { "" }
    @ObservationIgnored private var perfTick: Task<Void, Never>?
    @ObservationIgnored private var perfTickCount = 0
    /// True while the values in force came from a lock (FX / stem) rather than the listener's own moves.
    @ObservationIgnored private var perfCarried = false
    @ObservationIgnored private var perf = PerformanceAccumulator(clock: { PerformanceClock.now() })
    @ObservationIgnored private var perfLastSongId: String?
    /// True while the DSP is disengaging: its stem and automation callbacks must not settle the play
    /// (the playhead and settings already belong to the listener's next state).
    @ObservationIgnored private var performanceTeardown = false
    /// True while a DSP song's natural end moves the set on. The DSP has already settled the play at its end,
    /// and the player clock behind it is song-relative for a vinyl side, so the track change must not read it.
    @ObservationIgnored private var performanceEndingOnDSP = false

    /// F4 SEAM (wired at app init): reads whether a Mix-tab session (deck / Auto-DJ) is active —
    /// `MixEngine.isRunning || autoMixing`. A Mix session and the Now Playing mix panel are mutually
    /// exclusive (one DSP surface at a time), so when this flips TRUE the panel HIDES; but a live DSP
    /// engagement would keep rendering a hidden, uncontrollable second audio source. Setting the seam
    /// arms the observation (`didSet`), which tears the engagement down the moment a Mix session starts.
    /// nil in unit tests that don't exercise the mutual exclusion (no cost then).
    @ObservationIgnored var mixSessionActive: (() -> Bool)? {
        didSet { observeMixSessionForEngagement() }
    }

    init(player: PlayerEngine, rips: RipsStore, burns: BurnStore, coordinator: PlaybackCoordinator) {
        self.player = player
        self.rips = rips
        self.burns = burns
        self.coordinator = coordinator
        // The short START-path presign timeout is only safe when a ready row can take over.
        rips.startPresignMayBeShort = { [weak self] in self?.readyRowAvailable() ?? false }
        // Arm the now-playing observation ONCE; it self-re-arms on every change (see
        // `adoptNowPlayingIfJumped`). Single arm avoids stacking observers across play() calls.
        observeNowPlaying()
        // DJ Mode's progressive analysis (np-dj-mode §5a): a hint / final landing re-levels the
        // playing song and re-plans with the new tempo / key facts.
        analysisObserver = NotificationCenter.default.addObserver(
            forName: AudioAnalysisScheduler.resultNotification, object: nil, queue: .main) { [weak self] note in
            guard let key = note.object as? LoudnessCache.Key else { return }
            MainActor.assumeIsolated { self?.djAnalysisLanded(key) }
        }
        // A song map (the last sung word) can give the playing song its early exit.
        mapObserver = NotificationCenter.default.addObserver(
            forName: SongMapCache.landedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyDJSoundEnd() }
        }
        // Durable session: play/pause flips persist the position IMMEDIATELY (the throttled
        // ticker alone would leave the paused position up to a tick stale). Same one-shot
        // self-re-arming pattern as observeNowPlaying.
        observePlayStateForSession()
        // Rip-ahead window: playback rips are gated to the playing row + the next N, and every
        // one the server queues for this session is tracked so it can be cancelled later.
        rips.playbackRipGate = { [weak self] id in self?.playbackRipAllowed(id) ?? true }
        rips.onPlaybackRipQueued = { [weak self] id in self?.notePlaybackRipQueued(id) }
        coordinator.ripProvider.playingRipYields = { [weak self] in self?.ripAheadActive ?? false }
        coordinator.ripProvider.stillPlaying = { [weak self] id in
            guard let self, self.isRunning, self.index < self.queue.count else { return false }
            return (self.interruptingSingle ?? self.queue[self.index]).matches(id)
        }
        // P0-1 — a ▶ that reaches the IDLE engine (remote command, interruption `.ended`, widget,
        // intent) is routed through the SAME ladder the in-app panel uses
        // (`NowPlayingPanel.togglePlayPause`). Wired HERE, not in `armEngineHooks`, because it
        // must be live while the deck is HELD (a restore arms no hooks): the head unit's
        // play-on-connect used to hit `engine.play REFUSED (idle)` and nothing else.
        // Apple Music is left alone (macOS idles the engine while MusicKit owns the audio — a
        // restart there would replay the row from 0:00), and a start already in flight is not
        // restarted (the resolve / start watchdog own it).
        // Remote sessions: every system ▶/⏸/⏯ is the listener's intent (recorded) and, while
        // this device is a Backseat CONTROLLER, goes to the session instead of local audio.
        player.onListenerTransport = { [weak self] kind in
            guard let self else { return false }
            switch kind {
            case .play: return self.routeListenerPlayPause(.setPlaying(true))
            case .pause: return self.routeListenerPlayPause(.setPlaying(false))
            case .toggle: return self.routeListenerPlayPause(.playPause)
            }
        }
        // A Remote session parked the set over an item the engine still holds (the PREVIOUS
        // song): a system ▶ must resume the held row, not that stale item.
        player.ownerHoldsOverLoadedItem = { [weak self] in
            guard let self else { return false }
            return self.isRunning && self.isHeldForResume && self.heldByRemote
        }
        // Resume when speaker reconnects (`[route]`).
        player.onRouteLost = { [weak self] outs in self?.handleRouteLost(previousOutputs: outs) }
        player.onRouteChanged = { [weak self] outs in self?.handleRouteChanged(currentOutputs: outs) }
        player.onIdlePlay = { [weak self] in
            guard let self, self.isRunning else { return nil }
            if self.isSingleActive { return self.resumeSingle() ? "resumeSingle" : nil }
            if self.isHeldForResume { self.resumeFromHold(); return "resumeHeld" }
            if self.coordinator.activeBackend == .appleMusic { return nil }
            if self.isStartPending { return "startInFlight" }
            if self.pausedByCascade || !self.player.hasLoadedItem {
                return self.startCurrent(by: "idlePlay") ? "startCurrent" : nil
            }
            return nil
        }
        // P1-7 — the start window (runway + start watchdog) closes on the FIRST real audio of
        // either lane: the AVPlayer rendering, or MusicKit reporting `.playing`.
        player.onFirstAudio = { [weak self] in self?.handleFirstAudio(source: "player") }
        coordinator.appleMusic.onPlayRequested = { [weak player] in player?.noteAppleMusicPlayRequested() }
        coordinator.appleMusic.onFirstAudio = { [weak self] in
            self?.handleFirstAudio(source: "appleMusic")
            // A keep-alive / hand-off left our session mixable: take the exclusive one back.
            self?.player.promoteSessionAfterHandoff(by: "am.firstAudio")
        }
        // P0-4 — the engine's interruption `.ended` reads (never writes) the provider's
        // "the listener paused this stream" flag; the provider's `.interrupted` auto-resume
        // stands down while our session has an open interruption (a call).
        player.appleMusicPauseWasIntentional = { [weak coordinator] in coordinator?.appleMusic.pauseIsIntentional ?? false }
        coordinator.appleMusic.sessionInterruptionOpen = { [weak player] in player?.interruptionOpen ?? false }
        // STALE MUSICKIT CARD (drive 2026-10-28): leaving Apple Music releases MusicKit; the
        // engine drops its AM impersonation at once, so the card + remote commands are ours.
        coordinator.appleMusic.onReleased = { [weak player] in player?.leaveExternalPlayback(reason: "amReleased") }
        // …and if MusicKit resumes anyway (a stale system card's ▶), it is silenced and ▶ plays
        // OUR current row. Wired here (not armEngineHooks) so it is live while the deck is held.
        coordinator.appleMusic.onStrayPlay = { [weak self] in self?.reclaimFromStrayMusicKit() }
        player.onLocalInterruptionBegan = { [weak coordinator] in
            coordinator?.appleMusic.scheduleStrayPlayCheck(source: "interruption")
        }
        #if !os(macOS)
        // np-mix-mode §4.4: `NowPlayingDSP` does not survive a media-services reset — Mix Mode
        // makes an engaged DSP common, so the track goes back to the AVPlayer at its position.
        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        #endif
    }
    @ObservationIgnored private var mediaResetObserver: NSObjectProtocol?

    // Remote session seams — see `TransitionCause` / `RemoteRedirect` (stored here: the
    // methods live in an extension).
    /// Bumped on every current-row change / restart, with its cause (see `TransitionCause`).
    @ObservationIgnored private(set) var transitionSeq = 0
    @ObservationIgnored private(set) var lastTransitionCause: TransitionCause = .user
    /// `transitionSeq` of the last LISTENER transition (`.user`).
    @ObservationIgnored private(set) var lastUserTransitionSeq = 0
    /// Bumped on every ▶/⏸ the LISTENER pressed (panel, widget, lock screen, AirPods, CarPlay),
    /// with the state they asked for — never by a cascade halt, an interruption, or a stall.
    @ObservationIgnored private(set) var userPlayIntentSeq = 0
    @ObservationIgnored private(set) var lastUserPlayIntent = false
    @ObservationIgnored private var remoteApplyDepth = 0
    /// The current HOLD was made by a Remote session (`play(startPaused:)` / controller
    /// silence), over whatever the engine still has loaded — see `ownerHoldsOverLoadedItem`.
    /// Only meaningful while `isHeldForResume`; a restore's hold clears it.
    @ObservationIgnored private var heldByRemote = false
    /// Wired to the app's `RemoteSessionController`: returns true when this device is a
    /// Backseat CONTROLLER (the request was forwarded to the session and must not play here).
    /// nil / false ⇒ every transport behaves exactly as before.
    @ObservationIgnored var remoteControllerGate: ((RemoteRedirect) -> Bool)?

    /// What the set does after a stray MusicKit play was silenced.
    enum StrayReclaimAction: String, Equatable {
        case none, resumeHeld, resumeEngine, startCurrent
        /// The Now Playing DSP owns the audio (F4 / Mix Mode, incl. an Apple Music hand-off):
        /// ▶ resumes the DSP — never a restart of the row from 0:00 over it.
        case resumeDSP
    }

    /// Pure verdict for `reclaimFromStrayMusicKit`. The listener pressed ▶ (on a stale MusicKit
    /// card), so play what the deck shows: a held deck resumes, a loaded local row resumes, a
    /// row with nothing loaded (and no start in flight) starts. An Apple Music row that is the
    /// active backend is never "stray" (the provider owns MusicKit then) — defensive no-op.
    nonisolated static func strayReclaimAction(isRunning: Bool, isHeld: Bool, appleMusicActive: Bool,
                                               engineHasLocalItem: Bool, startPending: Bool,
                                               dspEngaged: Bool = false) -> StrayReclaimAction {
        guard isRunning, !appleMusicActive else { return .none }
        if isHeld { return .resumeHeld }
        if dspEngaged { return .resumeDSP }
        if engineHasLocalItem { return .resumeEngine }
        if startPending { return .none }   // the in-flight start will sound; don't restart it
        return .startCurrent
    }

    /// MusicKit started playing while the set's current row is NOT an Apple Music stream, and
    /// the provider silenced it (`AppleMusicPlaybackProvider.checkForStrayPlay`).
    func reclaimFromStrayMusicKit() {
        if isSingleActive { _ = resumeSingle(stray: true); return }   // a stray MusicKit play resumes the single, never the set row

        let action = Self.strayReclaimAction(isRunning: isRunning, isHeld: isHeldForResume,
                                             appleMusicActive: coordinator.activeBackend == .appleMusic,
                                             engineHasLocalItem: player.hasLocalItem,
                                             startPending: isStartPending,
                                             dspEngaged: mixEngaged)
        DiagLog.shared.log("playback", "stray musickit reclaim action=\(action.rawValue) song=\(index < queue.count ? queue[index].id : "-")")
        switch action {
        case .none: break
        case .resumeHeld: resumeFromHold()
        case .resumeEngine: player.reclaimAfterStrayExternalPlay()
        case .startCurrent: startCurrent(by: "strayMusicKit")
        case .resumeDSP:
            if let dsp, !dsp.isPlaying { dsp.resume(); player.refreshExternalNowPlaying() }
        }
    }

    // MARK: Start window — runway until first audio + the start watchdog (plan P1-7)

    /// Background runway cap for one track start (inside the ~30 s background budget).
    static var startRunwayCapSeconds: Double = 25
    /// Start watchdog: re-kick a local-lane start still not playing after this long…
    static var startStallRekickSeconds: Double = 8
    /// …and escalate (hop to an on-device row, else advance through the cascade breaker) here.
    static var startStallEscalateSeconds: Double = 20
    /// FAST FALLBACK (field log 2026-12-16 06:46, ios-3712BFDE: a silent first start sat 20 s on a
    /// hung presign while 10 safety-buffer rows were ready): a start with no first audio after
    /// this long hands off to a READY row (safety buffer / on-device) — the stalled row is deferred
    /// right behind it and keeps resolving. A set / pocket / resume start uses this…
    static var startFastFallbackSeconds: Double = 2.5
    /// …an explicit TAP on one specific row may wait longer (C1), then plays the buffer + a note.
    static var startTapFallbackSeconds: Double = 5
    /// An Apple Music start is normally 1-3 s (MusicKit accepts `play()` first, audio follows):
    /// a user start on an AM row waits this long before a hand-off — unless AM is refusing plays.
    static var startAppleMusicFallbackSeconds: Double = 5

    /// How long a USER start waits before handing off to a ready row; nil ⇒ no early hand-off
    /// (the legacy 6 s resolve stall / 8 s re-kick / 20 s escalation own it). Pure.
    ///  • a live rip capture / queued rip legitimately takes a while: nil (unless AM is failing —
    ///    then the row's AM fallback is that capture and waiting only extends the silence);
    ///  • an Apple Music row waits at least `startAppleMusicFallbackSeconds`, unless AM is failing;
    ///  • otherwise the set (2.5 s) / tap (5 s) times.
    static func userStartFallbackSeconds(tap: Bool, appleMusicRow: Bool, appleMusicFailing: Bool,
                                                     ripInFlight: Bool) -> Double? {
        if ripInFlight, !appleMusicFailing { return nil }
        let base = tap ? startTapFallbackSeconds : startFastFallbackSeconds
        if appleMusicRow, !appleMusicFailing { return max(base, startAppleMusicFallbackSeconds) }
        return base
    }

    /// The next start is the listener's tap on ONE specific row (set by `jumpTo*` / `playNow(_:)` / a one-song `play`).
    @ObservationIgnored private var tapStartPending = false
    /// …and the start in flight is one (read when its stall watchdog arms).
    @ObservationIgnored private var startIsSpecificTap = false
    /// A remote ▶ refused before the restore ran is honoured by a restore this soon after it.
    static var pendingRemotePlayMaxAge: TimeInterval = 15

    @ObservationIgnored private var startWindow: (gen: Int, songId: String, runway: PlaybackRunway)?
    @ObservationIgnored private var startWindowCapTask: Task<Void, Never>?
    @ObservationIgnored private var startStallTask: Task<Void, Never>?
    /// A track start is in flight (from `playCurrent` until first audio / the cap / stop).
    var isStartPending: Bool { startWindow != nil }
    /// A start was requested (`startPlayCurrent`) and its task hasn't run yet, OR one is pending —
    /// the one-main-actor-turn gap before `playCurrent` opens the start window included.
    var isStartInFlight: Bool { startQueued || startWindow != nil }
    @ObservationIgnored private var startQueued = false
    /// Where the latest requested start begins (nil = the top of the song). A pause that cancels the
    /// start resumes here: the engine's position may still be the PREVIOUS song's.
    @ObservationIgnored private var startingAtMs: Int?

    /// The silent keep-alive (see `PlaybackKeepAlive`). Built on first use; tests install a fake.
    @ObservationIgnored private var _keepAlive: PlaybackKeepAlive?
    var keepAlive: PlaybackKeepAlive {
        get {
            if let k = _keepAlive { return k }
            let k = PlaybackKeepAlive(renderer: SilentAudioRenderer(),
                                      isBackground: { PlaybackKeepAlive.appIsInBackground },
                                      prepareSession: { [weak self] why in
                                          // Apple Music owns the audio: its EXCLUSIVE session (lock-screen
                                          // card, remote commands) is never demoted to mixable for silence.
                                          guard let self, self.coordinator.activeBackend != .appleMusic || self.mixEngaged
                                          else { return }
                                          self.player.prearmHandoffSession(reason: why)
                                      })
            _keepAlive = k
            return k
        }
        set { _keepAlive = newValue }
    }

    // MARK: Resume when speaker reconnects (see RouteReconnect.swift)

    @ObservationIgnored private(set) var routeReconnect = RouteReconnectPolicy()
    /// SEAM (wired to Settings ▸ Playback ▸ "Resume when speaker reconnects", default ON).
    @ObservationIgnored var resumeOnSpeakerReconnect: () -> Bool = { true }
    /// SEAM: the current outputs (the watchdog's periodic reconnect check).
    @ObservationIgnored var currentOutputs: () -> [AudioRoutePort] = { PlayerEngine.currentOutputs }
    /// Is a Bluetooth/CarPlay drop being held for reconnect?
    var isHoldingForRoute: Bool { routeReconnect.pending != nil }
    /// Bumped on every listener ▶/⏸/transport (the watchdog's stand-down clears on a change).
    @ObservationIgnored private(set) var listenerActionSeq = 0

    /// The silence is someone's choice or a hold, not a failure: a listener ⏸ (on the engine, or
    /// the last ▶/⏸ intent was ⏸ with nothing starting since), a call / Siri, a held Bluetooth
    /// drop, a hold-for-resume, or a cascade halt. Nothing may start a new row by itself then.
    var listenerStoppedSound: Bool {
        isHeldForResume || pausedByCascade || routeReconnect.pending != nil
            || player.pausedByListener || player.interruptionHoldsAudio
            || pausedOnTransitionSeq == transitionSeq
    }
    /// `transitionSeq` when the listener last pressed ⏸ (nil after ▶). A ⏸ while nothing sounds
    /// yet (a stalled resolve) never reaches the engine's `pausedByListener` — the engine has no
    /// item — so this is the pause's only trace. Any later row change (a skip, a jump) moves
    /// `transitionSeq` on, so a stale ⏸ never blocks a set the listener has since moved.
    @ObservationIgnored private var pausedOnTransitionSeq: Int?
    /// A legitimately slow source is still coming — a live stream-through-rip waiting on its
    /// first segment, or a growing-file start the DSP holds for its first audio. The watchdog
    /// keeps the app alive over these but never heals (restarting would only delay them).
    var isWaitingOnSlowSource: Bool {
        if waitingForLive { return true }
        if mixEngaged, growingUid != nil, let dsp, dsp.awaitingFirstAudio { return true }
        return false
    }
    /// An auto-advance may re-assert "the listener wants sound" (see `advanceToNext(.auto)`).
    private var mayAssumeListenerWantsSound: Bool {
        routeReconnect.pending == nil && !player.pausedByListener && !player.interruptionHoldsAudio
    }

    /// A Bluetooth / CarPlay output dropped. Fired BEFORE the engine records the system pause.
    func handleRouteLost(previousOutputs: [AudioRoutePort], now: Date = Date()) {
        let wasPlaying = isRunning && !isHeldForResume && !pausedByCascade
            && (player.listenerIntentPlaying || isAudiblyPlaying || isStartInFlight || (isSingleActive && singleLoading))
        let pos = sessionPositionMs()
        guard let d = routeReconnect.noteRouteLost(previousOutputs: previousOutputs, wasPlaying: wasPlaying,
                                                   songId: currentSongId, positionMs: pos, at: now) else { return }
        // A start in flight would land OUT OF THE PHONE SPEAKER: cancel it and park the row HELD at
        // its position (reconnect resumes it). A sounding row is paused by the engine's own route
        // loss (AVPlayer / MusicKit pause themselves; the DSP is paused in `handleRouteLoss`).
        if isSingleActive, singleLoading { singleHoldSilent = true }   // a single still loading arrives silent
        let held = isStartInFlight
        if held {
            cancelStartAndSilence(reason: "route-lost")
            isHeldForResume = true
            pendingResumeMs = pos > 0 ? pos : nil
        }
        keepAlive.hold(.routeHold)
        DiagLog.shared.log("route", "lost port=\(d.port.name) type=\(d.port.type) song=\(d.songId ?? "-") atMs=\(pos) "
                           + "held=\(held ? 1 : 0) → waiting \(Int(RouteReconnectPolicy.windowSeconds / 60))m for it to return (setting=\(resumeOnSpeakerReconnect() ? "on" : "off"))")
        persistSession(positionMs: pos)
    }

    /// The route changed: if the dropped output is back (in the window, the listener didn't act), resume.
    func handleRouteChanged(currentOutputs outs: [AudioRoutePort], now: Date = Date()) {
        // A phone call / Siri owns the audio: never resume over it. The drop stays pending (it
        // still expires with the window); the interruption's own end decides what plays.
        if player.interruptionHoldsAudio, routeReconnect.pending != nil {
            if routeReconnect.expireIfStale(now: now) != nil {
                keepAlive.release(.routeHold, why: "expired")
                DiagLog.shared.log("route", "forget — window passed during an interruption")
            }
            return
        }
        switch routeReconnect.evaluate(currentOutputs: outs, now: now, enabled: resumeOnSpeakerReconnect()) {
        case .none:
            return
        case .expired(let d):
            keepAlive.release(.routeHold, why: "expired")
            DiagLog.shared.log("route", "forget port=\(d.port.name) after=\(Int(now.timeIntervalSince(d.at)))s (window or setting)")
        case .resume(let d):
            keepAlive.release(.routeHold, why: "reconnected")
            guard isRunning else { return }
            DiagLog.shared.log("route", "reconnected port=\(d.port.name) after=\(Int(now.timeIntervalSince(d.at)))s song=\(d.songId ?? "-") atMs=\(d.positionMs) → resume")
            if isHeldForResume {
                resumeFromHold()
            } else if let dsp, mixEngaged, !dsp.isPlaying {
                dsp.resume(); player.refreshExternalNowPlaying()
                player.noteListenerIntent(true)
            } else {
                player.play()
            }
        }
    }

    /// The listener acted after a drop (⏸ / ▶ / skip): never auto-resume over them.
    private func noteListenerActedForRoute() {
        guard routeReconnect.pending != nil else { return }
        routeReconnect.noteListenerAction()
        keepAlive.release(.routeHold, why: "listener")
        DiagLog.shared.log("route", "listener acted — reconnect resume cancelled")
    }

    // MARK: Standing safety buffer (a `MusicSeed` of ready songs — see SafetyBuffer.swift)

    /// The session's current safety seed (nil until the first track start plans one).
    @ObservationIgnored private(set) var safetySeed: MusicSeed?
    /// SEAM (wired at app init to PlayStats / Favorites / the library): the listener's affinity
    /// for a song (`MusicSeedSelector.affinity`). nil ⇒ 0 for every row (session order wins).
    @ObservationIgnored var seedAffinity: ((String) -> Double)?
    /// SEAM: how many songs the buffer may download NOW (production: Wi-Fi ⇒ all of them;
    /// cellular ⇒ at most 2, and only while nothing at all is ready; offline ⇒ 0). Argument: how
    /// many picks are already on the device.
    @ObservationIgnored var safetyBufferFetchLimit: (Int) -> Int = { _ in .max }
    /// SEAM: download these (ripped) rows to the device. Production (PocketDJApp):
    /// `BurnStore.bufferForSafety`, which keeps them as TEMPORARY HOLDS (the buffer TTL) — never
    /// pins, so the buffer can't grow the library by a song per song played. nil ⇒
    /// plan + log only (unit-test rigs: no background downloads skewing their request counts).
    @ObservationIgnored var safetyBufferFetch: (([(id: String, title: String, artist: String)]) async -> Void)?
    @ObservationIgnored private var safetyFetchTask: Task<Void, Never>?
    /// Ids already attempted (song id → when): a failed download is not retried for 10 minutes.
    @ObservationIgnored private var safetyFetchAttempted: [String: Date] = [:]
    /// Rows the buffer supplied in this run (diagnostics + tests).
    @ObservationIgnored private(set) var safetyBufferUsed = 0
    /// How far down the session the buffer looks for candidates.
    static var safetyBufferScanRows = 400

    /// Re-plan the seed from the session's upcoming rows and download what it still needs.
    func refreshSafetyBuffer(reason: String) {
        guard isRunning, index < queue.count else { return }
        let lo = index + 1
        let hi = min(queue.count, lo + Self.safetyBufferScanRows)
        var cands: [MusicSeedSelector.Candidate] = []
        if lo < hi {
            for j in lo..<hi {
                let it = queue[j]
                if StudioFactory.isStudioId(it.id) || ProfileSourceStore.isProfileSongId(it.id) { continue }
                cands.append(.init(id: it.id, artist: it.artist, lengthMs: it.lengthMs,
                                   ripped: coordinator.ripProvider.canPlayImmediately(it.resolveId),
                                   onDevice: hasDeviceFile(it), mayStart: mayStartRow(j),
                                   inSession: true, affinity: seedAffinity?(it.id) ?? 0))
            }
        }
        let filters = MusicSeed.Filters(blackOnly: blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) != nil,
                                        editionPolicy: nil)
        let plan = MusicSeedSelector.select(cands, sessionId: sessionId.isEmpty ? nil : sessionId,
                                            collectionId: sourceSetlistId, filters: filters)
        safetySeed = plan.seed
        let now = Date()
        safetyFetchAttempted = safetyFetchAttempted.filter { now.timeIntervalSince($0.value) < 600 }
        let limit = max(0, safetyBufferFetchLimit(plan.ready.count))
        let want = Array(plan.toFetch.filter { safetyFetchAttempted[$0] == nil }.prefix(limit))
        DiagLog.shared.log("safetybuf", String(format: "plan reason=%@ size=%d minutes=%.1f ready=%d readyMin=%.1f fetch=%d used=%d",
                                               reason, plan.seed.songIds.count, plan.minutes, plan.ready.count,
                                               plan.readyMinutes, want.count, safetyBufferUsed))
        guard !want.isEmpty, safetyFetchTask == nil, let fetch = safetyBufferFetch else { return }
        let rows: [(id: String, title: String, artist: String)] = want.compactMap { id in
            queue.first(where: { $0.id == id }).map { (id: $0.resolveId, title: $0.title, artist: $0.artist) }
        }
        for id in want { safetyFetchAttempted[id] = now }
        safetyFetchTask = Task { [weak self] in
            await fetch(rows)
            guard let self else { return }
            self.safetyFetchTask = nil
            DiagLog.shared.log("safetybuf", "fetched n=\(rows.count)")
        }
    }

    /// Is any safety-buffer / on-device row in hop reach (a fast fallback has somewhere to go)?
    private func readyRowAvailable() -> Bool {
        let end = min(queue.count, index + 1 + Self.hopLookahead)
        guard index + 1 < end else { return false }
        if (index + 1..<end).contains(where: { mayStartRow($0) && rowOnDevice(queue[$0]) }) { return true }
        return nearestReadySafetyRow(excluding: stallEpisodeAbandoned.union(index < queue.count ? [queue[index].uid] : [])) != nil
    }

    /// The nearest upcoming row (past the hop lookahead too) that is in the safety seed AND
    /// playable from the device right now, and may start. nil when the buffer has nothing ready.
    private func nearestReadySafetyRow(excluding abandoned: Set<UUID>) -> Int? {
        guard let seed = safetySeed, !seed.isEmpty, index + 1 < queue.count else { return nil }
        let ids = Set(seed.songIds)
        for j in (index + 1)..<queue.count where ids.contains(queue[j].id) {
            if !abandoned.contains(queue[j].uid), mayStartRow(j), rowOnDevice(queue[j]) { return j }
        }
        return nil
    }

    /// Open the start window for generation `gen`: a background runway held until the track
    /// actually renders (BOTH lanes — the local-file branch used to have none, so a locked
    /// phone with nothing rendering was suspended mid-start: "Fever" 17:07:29), capped.
    private func beginStartWindow(_ it: Item, gen: Int) {
        endStartWindow(reason: "superseded")
        // A new start (skip / advance / repeat) supersedes any hand-off of the previous play.
        handOffFallback = nil
        endHandOffRunway(reason: "track-start")
        let runway = PlaybackRunway("pocketdj-start-\(it.id)")
        startWindow = (gen, it.id, runway)
        // The runway alone is not enough: iOS ends it ~30 s after audio stops (drive 2026-12-16
        // 01:49:12 "runway EXPIRED" → suspended in silence). Render silence until first audio.
        keepAlive.hold(.start)
        let cap = Self.startRunwayCapSeconds
        startWindowCapTask = Task { [weak self, runway] in
            // Short sleeps so a deallocated sequencer releases its runway promptly.
            let deadline = Date().addingTimeInterval(cap)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                if self == nil { runway.end(reason: "owner-gone"); return }
            }
            guard let self else { runway.end(reason: "owner-gone"); return }
            if self.startWindow?.gen == gen { self.endStartWindow(reason: "cap") }
        }
    }

    private func endStartWindow(reason: String) {
        // The keep-alive outlives the start window's CAP (a resolve still going at 25 s must not
        // be suspended) and a supersede (the next start re-holds at once); anything else — first
        // audio, stop, a cascade halt, a hold — ends it. Released even with no window open: first
        // audio after the cap lands here with `startWindow == nil`.
        if reason != "cap", reason != "superseded" { keepAlive.release(.start, why: reason) }
        guard let w = startWindow else { return }
        startWindow = nil
        startWindowCapTask?.cancel(); startWindowCapTask = nil
        w.runway.end(reason: reason)
    }

    private func handleFirstAudio(source: String) {
        if isSingleActive { singleSounded = true }
        callerSetSongId = nil   // a caller's one-song set is no longer loading once any lane sounds
        DeadAirMeter.shared.firstAudio()
        endStallEpisode(reason: "firstAudio.\(source)")
        startStallTask?.cancel(); startStallTask = nil
        endStartWindow(reason: "firstAudio.\(source)")
        endHandOffRunway(reason: "firstAudio.\(source)")
        retryOwedHandOff()
        applyOwedStemPress()
        takeOverForLocks(reason: "first-audio")
    }

    #if DEBUG
    /// Tests: is this sequencer's start runway held right now?
    var startRunwayHeldForTesting: Bool { startWindow != nil }
    var startStallArmedForTesting: Bool { startStallTask != nil }
    var resolveStallArmedForTesting: Bool { resolveStallTask != nil }
    #endif

    // MARK: Shadow DJ, stage A: the performance log (docs/design/shadow-dj.md §3)
    // Every helper returns at once when no store is wired. Song time comes from `sessionPositionMs`,
    // which reads the DSP clock when engaged. Settings are the listener's own; DJ overlays are
    // flagged `automated` and never learned from.

    /// Wires the seams that report what the moves alone do not carry: a seek (player or DSP), DJ
    /// automation starting or ending, and the performance store itself. Called when the store, the
    /// DSP, or the player is attached.
    private func wirePerformanceHooks() {
        guard performance != nil else { return }
        dsp?.onListenerMove = { [weak self] m in self?.performanceListenerMove(m) }
        dsp?.onWillSeek = { [weak self] _, to in self?.performanceSeek(engineToMs: to) }
        dsp?.onAutomationChanged = { [weak self] _ in self?.performanceSettleUnlessTearingDown() }
        dsp?.onStemsOnAirChanged = { [weak self] in self?.performanceSettleUnlessTearingDown() }
        player.onWillSeek = { [weak self] _, to in self?.performanceSeek(engineToMs: to) }
    }

    /// The listener's settings as they stand. Neutral unless the DSP is engaged.
    private func performanceSettings() -> PerformanceSettings {
        guard mixEngaged, let dsp else { return .neutral }
        var effects: [String: PerformanceEffectSetting] = [:]
        for e in MixEngine.Effect.allCases where dsp.isEnabled(e) || dsp.strength(e) != 0.5 || dsp.variant(e) != .default(for: e) {
            effects[e.rawValue] = PerformanceEffectSetting(on: dsp.isEnabled(e), strength: dsp.strength(e),
                                                           variant: dsp.variant(e) == .default(for: e) ? nil : dsp.variant(e).rawValue)
        }
        var vols: [String: Double] = [:]
        for n in MixEngine.stemNames where dsp.stemVolume(n) != 1.0 { vols[n] = dsp.stemVolume(n) }
        return PerformanceSettings(rate: dsp.rate, pitch: dsp.pitch, volume: dsp.volume, effects: effects,
                                   stemMode: dsp.stemsOnAir, mutedStems: Array(dsp.mutedStems), stemVolumes: vols,
                                   eq: dsp.eqSettings ?? [:])
    }

    /// The song's playhead in ms: the DSP clock when engaged, else the owning backend's (the same
    /// coordinate the session restore uses).
    private func performanceSongMs() -> Int { PerformanceClock.songMs?() ?? sessionPositionMs() }

    private func performanceAutomated() -> Bool { mixEngaged && (dsp?.performanceAutomated ?? false) }

    /// True while the play in flight is the track that is playing. Every settle checks this first: once
    /// the index has moved on, the playhead belongs to the NEW track and must not be read into the old play.
    private func performanceIsCurrent() -> Bool {
        guard perf.isOpen, index < queue.count else { return false }
        return perf.openBaseSongId == queue[index].id
    }

    /// Open the play for `it`, or keep the open one when it is the same song (a handover). A different
    /// song still open is closed at its last sampled position by the accumulator.
    private func performanceBegin(_ it: Item, songMs: Int? = nil, settings: PerformanceSettings? = nil,
                                  automated: Bool? = nil) {
        guard performance != nil, !isSingleActive else { return }   // a single is outside the set's record
        let facts = djFacts(it)
        let newPlay = perf.openBaseSongId != it.id
        if newPlay { perfCarried = fxLock.wantsFX || stemLock.wantsStems }
        let ride = djRide?.uid == it.uid ? djRide : nil
        var ctx = PerformanceContext(sessionId: sessionId, bpm: facts?.bpm, camelot: facts?.camelot,
                                     genre: facts?.genre, lengthMs: it.lengthMs, prevSongId: perfLastSongId,
                                     profileId: (performanceProfileId().isEmpty ? nil : performanceProfileId()), djMode: djMode.enabled,
                                     fxLock: fxLock.enabled, stemLock: stemLock.enabled)
        ctx.djExitPlanned = ride?.plannedEver == true ? true : (djMode.enabled ? false : nil)
        ctx.audibleEndMs = ride?.audibleEnd.map { Int($0 * 1000) }
        if let closed = perf.begin(songId: it.resolveId, baseSongId: it.id, songMs: songMs ?? performanceSongMs(),
                                   settings: settings ?? performanceSettings(),
                                   automated: automated ?? performanceAutomated(),
                                   carried: perfCarried, context: ctx) {
            performanceStored(closed)
        }
        if perf.isOpen { startPerformanceTick() }
    }

    /// Close the play in flight. When the track is still the one playing, the close samples the playhead
    /// now; otherwise it closes at the last sampled position and settings (the track has already moved on).
    private func performanceClose(_ reason: PerformanceEndReason, transition: PerformanceTransitionKind?,
                                  toSongId: String? = nil, toBpm: Double? = nil, toCamelot: String? = nil,
                                  fadeMs: Int? = nil, texture: String? = nil) {
        guard performance != nil, let open = perf.open else { return }
        // A DSP end that keeps the index (repeat-one, repeat-count) is not the playhead's: the DSP settled the
        // play at its end, and the player clock behind it is already song-relative and neutral.
        let live = performanceIsCurrent() && !performanceEndingOnDSP
        let songMs = live ? performanceSongMs() : open.spanFromMs
        let settings = live ? performanceSettings() : open.settings
        let automated = live ? performanceAutomated() : open.automated
        let songId = perf.openBaseSongId
        let play = perf.end(reason: reason, songMs: songMs, settings: settings, automated: automated,
                            carried: perfCarried, transition: transition, toSongId: toSongId, toBpm: toBpm,
                            toCamelot: toCamelot, fadeMs: fadeMs, texture: texture)
        stopPerformanceTick()
        perfLastSongId = songId ?? perfLastSongId
        if let play { performanceStored(play) }
    }

    private func performanceSettleUnlessTearingDown() {
        guard !performanceTeardown else { return }
        performanceSettle()
    }

    /// Settle the position at a track change (before `index` moves). Settings stay as the last settle left them.
    private func performanceSettlePosition() {
        guard performance != nil, !performanceEndingOnDSP, performanceIsCurrent() else { return }
        perf.settlePosition(songMs: performanceSongMs())
    }

    /// Settle the open stretch at the current position (pause, resume, an engage, a seek, a DJ change).
    /// A no-op once the track has moved on.
    private func performanceSettle() {
        guard performance != nil, performanceIsCurrent() else { return }
        perf.settle(songMs: performanceSongMs(), settings: performanceSettings(), automated: performanceAutomated(),
                    carried: perfCarried)
    }

    /// A seek reported by the player or the DSP, in the engine's own coordinate. It is mapped onto the
    /// song's coordinate by the offset the playhead has right now, so a shared-album side seeks correctly.
    /// Reopen the set row's play when it is live again and no play is open for it (a held return after a
    /// single). Never opens while the row is held, never for a single, and never a second play for a row
    /// whose play is already open.
    private func performanceReopenRow(atMs: Int) {
        guard performance != nil, !perf.isOpen, isRunning, !isHeldForResume, !isSingleActive,
              index < queue.count else { return }
        let it = queue[index]
        performanceBegin(it, songMs: atMs, settings: performanceSettings(), automated: performanceAutomated())
    }

    /// The engine's coordinate is the file's on the AVPlayer path (a vinyl side starts at `startMs`) and the
    /// song's on the DSP path, so the target is mapped by the offset the playhead uses (`performanceFileOffsetMs`).
    /// The playhead is not used as the mapping base: it is clamped to 0 while a side is still loading.
    func performanceSeek(engineToMs: Int) {
        guard performance != nil, performanceIsCurrent() else { return }
        let songFrom = performanceSongMs()
        perf.seek(from: songFrom, to: max(0, engineToMs - performanceFileOffsetMs()), settings: performanceSettings(),
                  automated: performanceAutomated(), carried: perfCarried)
    }

    /// The file offset of the engine's clock: the DSP clock is song-relative, Apple Music and YouTube report
    /// song time, and the AVPlayer clock is the file's (a shared album side starts at the row's `startMs`).
    private func performanceFileOffsetMs() -> Int {
        if mixEngaged, dsp != nil { return 0 }
        if coordinator.activeBackend == .appleMusic || coordinator.activeBackend == .youtube { return 0 }
        return rips.nowPlaying?.startMs ?? 0
    }

    /// Drop the play in flight without storing it (Erase everything, account deletion). Nothing of it may
    /// reach the log after it is cleared, so a stop that follows does not record it either.
    func discardOpenPerformance() {
        stopPerformanceTick()
        perf = PerformanceAccumulator(clock: { PerformanceClock.now() })
        perfCarried = false
        perfLastSongId = nil
    }

    private func performanceListenerMove(_ m: ListenerMove) {
        guard performance != nil, performanceIsCurrent() else { return }
        perfCarried = false   // the listener chose this, so the values are no longer carried in
        perf.move(m, songMs: performanceSongMs(), settings: performanceSettings(), automated: performanceAutomated(),
                  carried: perfCarried)
    }

    /// Store a finished play (and count it). Counts and song ids only reach the log line.
    private func performanceStored(_ p: PerformancePlay) {
        perfLastSongId = p.baseSongId
        performance?.add(p)
        DiagLog.shared.log("performance", "play stored song=\(p.baseSongId) end=\(p.endReason.rawValue) events=\(p.events.count) spans=\(p.heard.count) transition=\(p.transition?.kind.rawValue ?? "-")")
    }

    /// The 2 s sample while a play is open: settles the stretch heard so far (a paused or buffering playhead
    /// does not move, so it adds nothing) and checkpoints about every 30 s, so a kill loses little.
    private func startPerformanceTick() {
        perfTick?.cancel()
        perfTickCount = 0
        perfTick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.performanceSettle()
                self.perfTickCount += 1
                if self.perfTickCount % 15 == 0 { self.performanceCheckpoint() }
            }
        }
    }

    private func stopPerformanceTick() {
        perfTick?.cancel()
        perfTick = nil
    }

    /// The audio is stopping: settle the open span at the position it stopped, and stop the tick.
    private func performancePause() {
        performanceSettle()
        stopPerformanceTick()
    }

    /// Tell the open play what DJ Mode knows of it (the exit habit learns only the listener's own).
    private func performanceNoteDJ() {
        guard performance != nil, perf.isOpen, let r = djRide,
              let it = (queue.indices.contains(index) && queue[index].uid == r.uid ? queue[index] : nil)
                  ?? queue.first(where: { $0.uid == r.uid }), perf.openBaseSongId == it.id else { return }
        perf.noteDJ(audibleEndMs: r.audibleEnd.map { Int($0 * 1000) }, exitPlanned: r.plannedEver)
    }

    private func performanceCheckpoint() {
        guard let store = performance, performanceIsCurrent() else { return }
        store.checkpoint(perf.snapshot(songMs: performanceSongMs(), settings: performanceSettings(),
                                       automated: performanceAutomated(), carried: perfCarried))
    }

    /// The scene went to the background: settle, checkpoint the play in flight, and write what is pending,
    /// all inline, because the process can be suspended right after this returns.
    func performanceWillBackground() {
        guard let store = performance else { return }
        performanceSettle()
        if performanceIsCurrent() {
            store.checkpointSynchronously(perf.snapshot(songMs: performanceSongMs(), settings: performanceSettings(),
                                                        automated: performanceAutomated(), carried: perfCarried))
        }
        store.flushSynchronously()
    }

    private func logTrackStart(_ it: Item, backend: String, resumeAtMs: Int?) {
        // A resume starts the play at the position it resumes from (song time), not at the clamped load position.
        performanceBegin(it, songMs: resumeAtMs)
        // Once per play (PlayCountLedger): a return to a play that already started is the same start, not a second one.
        if PlayCountLedger.shared.shouldLog(songId: it.id) {
            DeadAirMeter.shared.trackStarting(backend: backend)
            DiagLog.shared.log("playback", "track start song=\(it.id) index=\(index)/\(queue.count) backend=\(backend) resumeAtMs=\(resumeAtMs ?? 0)")
        }
        refreshSafetyBuffer(reason: "track-start")
    }

    /// Arm the START WATCHDOG after a local-lane load (burned / studio / profile / stem cut /
    /// presigned / HLS): at `startStallRekickSeconds` with no audio (and no listener pause) log
    /// `start-stall` and re-kick in place; at `startStallEscalateSeconds` escalate through the
    /// resolve-stall hop, else `advanceToNext(.auto)` — counted by the cascade breaker, so a
    /// dead zone still halts after a few quick advances instead of skipping the whole set.
    /// Cancelled by first audio, a skip (new generation), a pause, and stop.
    private func armStartStall(gen: Int, songId: String) {
        startStallTask?.cancel()
        let tap = startIsSpecificTap
        let rowId = index < queue.count ? queue[index] : nil
        // A live HLS capture has no bytes to measure and a growing-file start whose bytes ARE
        // arriving is just slow: neither hands off early (legacy re-kick 8 s / escalate 20 s). A
        // growing file with NO bytes growing is stalled (the 2026-12-16 06:46 case) and may.
        let startBytes = rowId.flatMap { bufferStream?(playedResolveId($0))?.bytesReceived }
        let growingLane = mixEngaged && growingUid != nil
        let liveLane = player.isLive || waitingForLive
        let am = rowId.map { rowInstantStart($0) == .appleMusic } ?? false
        let fastDecision = Self.userStartFallbackSeconds(
            tap: tap, appleMusicRow: am, appleMusicFailing: coordinator.appleMusic.isFailingRecently(),
            ripInFlight: liveLane)
        let fastAt = fastDecision ?? .infinity
        let rekickAt = Self.startStallRekickSeconds
        let escalateAt = max(rekickAt, Self.startStallEscalateSeconds)
        startStallTask = Task { [weak self] in
            var elapsed = 0.0
            func sleep(until t: Double) async {
                let d = max(0.01, t - elapsed)
                try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000))
                elapsed = max(elapsed, t)
            }
            // FAST FALLBACK first (only when it precedes the re-kick): a ready row plays NOW.
            if fastAt < rekickAt {
                await sleep(until: fastAt)
                guard !Task.isCancelled, let self, self.startStallStillOwed(gen) else { return }
                if growingLane, let startBytes, let it = self.index < self.queue.count ? self.queue[self.index] : nil,
                   let now = self.bufferStream?(self.playedResolveId(it))?.bytesReceived, now > startBytes {
                    // bytes are arriving: slow, not stalled — the legacy watchdog owns it
                    await sleep(until: rekickAt)
                    guard !Task.isCancelled, self.startStallStillOwed(gen) else { return }
                    self.logStartStall(songId, waited: rekickAt)
                    self.player.rekick(by: "player.startStall")
                    await sleep(until: escalateAt)
                    guard !Task.isCancelled, self.startStallStillOwed(gen) else { return }
                    self.logStartStall(songId, waited: escalateAt)
                    self.startStallTask = nil
                    self.escalateStalledStart(reason: "start-stall \(Int(escalateAt))s")
                    return
                }
                let title = self.index < self.queue.count ? self.queue[self.index].title : ""
                self.logStartStall(songId, waited: fastAt)
                if self.hopToOnDeviceRow(reason: "start-fast-fallback \(String(format: "%.1f", fastAt))s", readyOnly: true) {
                    if tap { self.postBlackOnlyNotice("Couldn't reach \(title); playing from your seed") }
                    return
                }
            }
            await sleep(until: rekickAt)
            guard !Task.isCancelled, let self, self.startStallStillOwed(gen) else { return }
            self.logStartStall(songId, waited: rekickAt)
            self.player.rekick(by: "player.startStall")
            await sleep(until: escalateAt)
            guard !Task.isCancelled, self.startStallStillOwed(gen) else { return }
            self.logStartStall(songId, waited: escalateAt)
            self.startStallTask = nil
            self.escalateStalledStart(reason: "start-stall \(Int(escalateAt))s")
        }
    }

    private func startStallStillOwed(_ gen: Int) -> Bool {
        if mixEngaged {
            // A growing-file start (phase 3): owed while the DSP still holds for its first audio
            // with the listener wanting sound.
            guard let dsp, growingUid != nil else { return false }
            return isRunning && playGeneration == gen && !isHeldForResume && !pausedByCascade
                && dsp.isPlaying && dsp.awaitingFirstAudio && !player.interruptionOpen
        }
        return isRunning && playGeneration == gen && !isHeldForResume && !pausedByCascade && !mixEngaged
            && coordinator.activeBackend != .appleMusic
            && player.hasLoadedItem && player.timeControlStatus != .playing
            && !player.pausedByListener && !player.interruptionOpen && !player.trackEndAlreadySignaled
    }

    private func logStartStall(_ songId: String, waited: Double) {
        let status: String
        switch player.timeControlStatus {
        case .paused: status = "paused"
        case .waitingToPlayAtSpecifiedRate: status = "waiting"
        case .playing: status = "playing"
        @unknown default: status = "?"
        }
        #if canImport(UIKit) && !os(macOS)
        let appState: String = {
            switch UIApplication.shared.applicationState {
            case .active: return "fg"
            case .inactive: return "inactive"
            case .background: return "bg"
            @unknown default: return "?"
            }
        }()
        #else
        let appState = "fg"
        #endif
        DiagLog.shared.log("playback", "start-stall song=\(songId) waited=\(Int(waited)) status=\(status) "
                           + "reason=\(player.reasonForWaitingToPlay) itemStatus=\(player.itemStatusDescription) "
                           + "err=\(player.itemErrorDescription) appState=\(appState) runway=\(startWindow != nil ? 1 : 0)")
    }

    /// The current row could not get to audio: hop to the next ON-DEVICE row (deferring this
    /// one right behind it), else advance — through the cascade breaker (`.auto`).
    /// While a single is set and not sounding, the set's watchdog/supervisor is suspended: only the single's own window counts.
    var watchdogSuspendedForSingle: Bool { isSingleActive && !isAudiblyPlaying }

    func escalateStalledStart(reason: String) {
        guard !watchdogSuspendedForSingle else { return }
        guard isRunning, index < queue.count, !isHeldForResume, !pausedByCascade else { return }
        // Never move the set over a listener ⏸ / a call / a held Bluetooth drop.
        guard !listenerStoppedSound else {
            DiagLog.shared.log("playback", "\(reason) song=\(queue[index].id) — no escalation: listener paused / interruption / route hold")
            return
        }
        if hopToOnDeviceRow(reason: reason) { return }
        DiagLog.shared.log("playback", "advance: \(reason) song=\(queue[index].id) — no on-device row to hop to")
        advanceToNext(.auto)
    }

    // MARK: Supervisor hooks (§3 — the supervisor only ever calls these while intent == playing)

    /// L2: re-resolve + restart the CURRENT row at its current position (a fresh presign /
    /// another provider). NOT a user transport — the cascade breaker is not reset.
    func supervisorRetryInPlace() {
        guard isRunning, index < queue.count, !isHeldForResume, !pausedByCascade else { return }
        let at = sessionPositionMs()
        DiagLog.shared.log("supervisor", "retry in place song=\(queue[index].id) atMs=\(at)")
        startPlayCurrent(fresh: false, resumeAtMs: at > 1000 ? at : nil)
    }

    /// L3: hop / advance through the cascade breaker.
    func supervisorEscalate() { escalateStalledStart(reason: "supervisor L3") }

    // MARK: Watchdog hooks (PlaybackWatchdog — never into silence, never an advance)

    /// Heal a silent set that should be playing: a stuck start hops to a READY row (safety buffer
    /// first); a dead item restarts at its position through the next viable backend — unless Apple
    /// Music is refusing plays and the row is neither ripped nor on the device (it would only fail
    /// again), then it hops too. Never advances into an unplayable row; with nothing ready it
    /// re-resolves the current row in place (the rate limit lives in the watchdog).
    func watchdogHeal(_ action: PlaybackWatchdog.Action) {
        guard isRunning, index < queue.count, !isHeldForResume, !pausedByCascade else { return }
        // A call / Siri / another app holds the audio: never heal over it.
        guard !player.interruptionHoldsAudio else {
            DiagLog.shared.log("watchdog", "stand by — a call/interruption holds the audio")
            return
        }
        let cur = queue[index]
        let amDead = coordinator.appleMusic.isFailingRecently() && rowInstantStart(cur) != .rip && !rowOnDevice(cur)
        if action == .hop || amDead {
            if hopToOnDeviceRow(reason: "watchdog \(action)") { return }
            // A stuck START with nothing ready to hop to: its resolve (often a rip capture that
            // takes minutes) keeps going — restarting it from scratch would only throw that work
            // away. Hold; the watchdog keeps the keep-alive up.
            if action == .hop {
                DiagLog.shared.log("watchdog", "hold song=\(cur.id) — no ready row to hop to; the start keeps resolving")
                return
            }
        }
        let at = sessionPositionMs()
        DiagLog.shared.log("watchdog", "restart in place song=\(cur.id) atMs=\(at)")
        startPlayCurrent(fresh: false, resumeAtMs: at > 1000 ? at : nil)
    }

    /// Each heartbeat: the periodic reconnect check (a speaker can come back as a configuration
    /// change the notification classifies loosely), stale route holds, and keep-alive caps.
    func watchdogHousekeeping(now: Date = Date()) {
        if routeReconnect.pending != nil {
            if routeReconnect.expireIfStale(now: now) != nil {
                keepAlive.release(.routeHold, why: "expired")
                DiagLog.shared.log("route", "forget — window passed with the speaker still gone")
            } else {
                handleRouteChanged(currentOutputs: currentOutputs(), now: now)
            }
        }
        keepAlive.reevaluate()
    }

    /// Observe the play/pause state of BOTH backends; on any flip, write the session
    /// position immediately (the store passes transitions through un-throttled). Armed once
    /// in `init`, self-perpetuating; a no-op while idle or held.
    private func observePlayStateForSession() {
        withObservationTracking {
            _ = player.isPlaying
            _ = coordinator.appleMusic.isPlaying
            _ = dsp?.isPlaying          // F4: while the DSP owns audio, its play/pause drives the session
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observePlayStateForSession()
                self.performanceSettle()
                guard self.isRunning, !self.isHeldForResume, !self.isSingleActive else { return }
                self.sessionStore?.updatePosition(ms: self.sessionPositionMs(),
                                                  isPlaying: self.sessionIsPlaying())
            }
        }
    }

    /// Start playing `items` from the top, tagged with the source collection's id (so a
    /// detail screen can tell whether IT is the one playing). No-op for an empty list. A
    /// fresh `play` replaces whatever was running — that's the ONLY thing that stops a set.
    /// `preStamped: true` ⇒ `items` already went through `prepareStamped` (the off-main
    /// edition stamp) — skip the synchronous 26k-row re-stamp. Every other caller keeps the
    /// exact sync behavior. `startIndex` starts the run ON that row (rows before it land in the
    /// played region) — the Remote session's speaker mirrors a host queue mid-set; every other
    /// caller starts at the top. `startPaused: true` loads NOTHING: the run parks HELD on that
    /// row at `startAtMs` (the restore discipline) and the first ▶ resumes it there — a Remote
    /// speaker joining a PAUSED session must not sound for even a moment.
    func play(_ items: [Item], sourceSetlistId: String? = nil, preStamped: Bool = false,
              startIndex: Int = 0, startPaused: Bool = false, startAtMs: Int? = nil,
              shuffleMode requestedShuffle: ShuffleMode = .off) {
        singleFailure = nil                 // a set start is a start: it clears the last single's failure
        callerSetSongId = nil               // and it supersedes a caller's one-song set
        // "Black artists only" with the list not loaded: notice, bounded async wait, then decide. Never
        // blocks; plays only if the list lands in time, and then the normal gate runs.
        // The wait uses the origin flag only: the listener's chips belong to the OLD queue until the reset below.
        if !items.isEmpty, blackOnlyOriginActive(sourceSetlistId),
           let loaded = blackCreditsLoaded, !loaded() {
            postBlackOnlyNotice(Self.blackOnlyNotListedNotice)
            Task { [weak self] in
                let landed = await self?.awaitBlackCredits?(3) ?? false
                guard let self, landed else { self?.postBlackOnlyNotice(Self.blackOnlyNotListedNotice); return }
                self.play(items, sourceSetlistId: sourceSetlistId, preStamped: preStamped,
                          startIndex: startIndex, startPaused: startPaused, startAtMs: startAtMs,
                          shuffleMode: requestedShuffle)
            }
            return
        }
        // Everything below until the reset reads the NEW queue's rules: the collection's own saved flags, never the chips
        // of the queue being replaced (np-filters R1). The chips reset only after every refusal has passed.
        // "Black artists only" (origin): non-black rows never enter a run.
        let blindAtPlay = blackOnlyOriginActive(sourceSetlistId) && isBlind
        let inCount = items.count
        // The requested start maps THROUGH the filter (a dropped row before it shifts the cursor).
        let rawStart = max(0, min(startIndex, inCount - 1))
        let keptBeforeStart = blindAtPlay ? rawStart
            : blackSplitAtPlay(Array(items.prefix(rawStart)), sourceSetlistId: sourceSetlistId, blind: false).kept.count
        // Rows the Black rule refuses at a Play wait set aside, so turning the chip off can put them back (np-filters §3.3).
        let playSplit = blackSplitAtPlay(items, sourceSetlistId: sourceSetlistId, blind: blindAtPlay)
        let items = playSplit.kept
        let playAside = playSplit.aside
        if !blindAtPlay, inCount > 0, items.isEmpty, newQueueBlackKeep(sourceSetlistId) != nil {
            postBlackOnlyNotice(Self.blackOnlyRefusedNotice)
        }
        guard !items.isEmpty else { return }
        let startIndex = max(0, min(keptBeforeStart, items.count - 1))
        // A Backseat CONTROLLER plays nothing: the set goes to the session instead. A clean-only set is
        // stamped first so its lock travels on the wire (the gate SENDS, so it is called exactly once, here).
        // Other sets go unstamped, as before: the controller's own preference must not travel.
        let wire = (!preStamped && (cleanOnlyOrigin?(sourceSetlistId) ?? false))
            ? stampEditions(items, sourceSetlistId: sourceSetlistId) : items
        if redirectedToRemote(.play(wire, startIndex: startIndex)) { return }
        // Every refusal has passed: this is a new queue, so a new session (np-filters §3.1). A Remote mirror takes the
        // host's choices instead, so it does not reset. The notice is said after the transport reset below.
        let replaced = remoteApplyDepth == 0 ? resetFilterChoicesForNewSession(announce: false) : (black: false, clean: false)
        clearSingleIfActive()   // a new set ends a single, after every refusal above (1c-i)
        // Telemetry funnel: EVERY "start playing this set" in the app lands here (rows, intents,
        // CarPlay, widgets), so one line captures them all — and doubles as the play-signal the
        // rec engine's remote analysis reads.
        DiagLog.shared.telemetry("action", "set start count=\(items.count) first=\(items.first?.title ?? "?")")
        // A fresh play over a RUNNING set is "advancing away" from its current track (the
        // replace is user-initiated); starting from idle advances away from nothing — and
        // neither does replacing the set with one that OPENS ON THE SAME SONG (replaying the
        // current set from its collection to hear this song from the top is a restart, not a
        // skip of the song the user actively chose again).
        if isRunning, !isRestartOfCurrent(items[startIndex].id) { noteAdvanceAway() }
        // The previous session's playback rips (minus the row that was sounding and anything
        // heard) are cancelled — a fresh run has its own window.
        if isRunning { endRipWindowSession(reason: "new-session") }
        noteUserTransport()                              // clears the transient notice, so the reset notice is said after it
        announceFilterReset(replaced)
        _ = player.consumePendingRemotePlay(maxAge: 0)   // a fresh play answers any latched ▶
        blindHeld = false
        blindPlayRequested = blindAtPlay   // an explicit play (listener / CarPlay Play) may start on landing
        self.sourceSetlistId = sourceSetlistId
        // Snapshot THIS run's history origin now (before any later playNow can mutate the shared
        // now-playing source), so every play in this run is attributed to the right set.
        capturedHistoryContext = historyContextProvider?(sourceSetlistId)
        capturedOrigin = originProvider?(sourceSetlistId)
        performanceClose(.stopped, transition: nil)   // shadow-DJ: a fresh set replaces what was playing (after the guards)
        queue = preStamped ? items : stampEditions(items, sourceSetlistId: sourceSetlistId)
        setAside = playAside
        index = startIndex
        noteTransition(.user)
        // Live shuffle is per-run (repeat mode is sticky). The one-shot `playNow(shuffle:)` already
        // randomized the incoming order when requested; the live toggle starts OFF for the new queue.
        // A SMART play (`shuffleMode: .smart` — the Play menu's "Smart Shuffle") starts on the
        // already-shuffled order and lights the live mode; a plain one-shot shuffle leaves it off.
        cancelSmartReplan()
        let smartRun = requestedShuffle == .smart && !isRepeatForcedOffFor(sourceSetlistId)
        shuffleMode = smartRun ? .smart : .off
        smartSalt = smartRun ? Self.randomSalt() : 0
        canonicalOrder = nil
        isRunning = true
        deviceQueueUnplayable = false   // fresh run — clear any prior banner signal
        deviceUnplayableSourceId = nil
        loadedAnyDeviceTrack = false
        // A fresh play over a restored-but-held deck simply replaces it (the natural expiry).
        isHeldForResume = false
        pendingResumeMs = nil
        armEngineHooks()
        // STEM LOCK is per SESSION: a fresh run (new `sessionId`) starts unlocked.
        resetStemLock()
        resetFXLock()                      // …and so is the FX LOCK
        // MIX MODE and DJ MODE are REMEMBERED (Levi 2026-12-30: "leave dj or mix mode on if they
        // were on before"): the new run starts the way the listener last left them.
        let remembered = rememberedModes
        resetMixMode(to: remembered.mix)
        resetDJMode()
        startInRememberedDJMode(remembered)
        // Durable session: a fresh run gets a fresh identity + an immediate snapshot, and the
        // ~1 Hz position sampler starts feeding the store's throttled refresh.
        sessionId = "pses_" + UUID().uuidString
        persistSession(positionMs: 0)
        startPositionTicker()
        if startPaused {
            // Whatever the previous run was sounding (or starting) goes quiet; the new run is
            // parked on its row — `resumeFromHold` (the first ▶) starts it at `startAtMs`.
            cancelStartAndSilence(reason: "start-paused")
            currentPlaysRemaining = CollectionMembership.normalizedRepeat(queue[index].repeatCount)
            isHeldForResume = true
            heldByRemote = true
            pendingResumeMs = (startAtMs ?? 0) > 0 ? startAtMs : nil
            return
        }
        if let ms = startAtMs, ms > 0 { cueNextStart(songId: queue[index].id, atMs: ms) }
        tapStartPending = items.count == 1   // a set of ONE is a tap on that specific song
        player.noteListenerIntent(true)   // a user Play: the silence until first audio is OUR dead air
        startPlayCurrent()
        // Smart play: the run starts instantly on the shuffled order; the plan lands on the tail.
        if shuffleMode == .smart { scheduleSmartReplan(reason: "play", debounce: 0) }
    }

    // MARK: Edition selection (the ONE place the preference is applied to a queue)

    /// THE edition decision for a queued row, resolved fresh at `play()` — wired in
    /// PocketDJApp to `EditionPolicy.decide` over the live catalog + settings. Arguments: the
    /// base song id and whether the run's origin collection carries the clean-only flag.
    /// Unwired (tests, previews) ⇒ every row is `.unchanged`, i.e. today's behaviour exactly.
    @ObservationIgnored var editionDecider: ((String, Bool) -> EditionPolicy.Decision)?
    /// O(1) probe: would `editionDecider` substitute ANYTHING right now? (False when the
    /// global "Prefer explicit versions" preference is unset.) Lets `stampEditions` skip
    /// its full-queue map in the common no-preference case; nil ⇒ assume active.
    @ObservationIgnored var editionDeciderActive: (() -> Bool)?
    /// VALUE inputs for the OFF-MAIN edition stamp (`prepareStamped`): the catalog dictionary
    /// (O(1) CoW grab) + the raw tri-state preference. Wired in PocketDJApp next to
    /// `editionDecider`; nil (tests/previews) falls back to the sync in-place stamp.
    @ObservationIgnored var editionStampInputs: (() -> (songsById: [String: IndexSong],
                                                        preferExplicitRaw: Bool?))?

    /// Stamp `items` OFF the main actor: same precedence, same output as `stampEditions`
    /// (production wires `editionDecider` to exactly `EditionPolicy.decide`, which is what the
    /// pure twin calls) — but the 26k-row map runs detached, so a huge set's ▶ no longer pays
    /// it on the main thread. Callers pass the result to `play(_:sourceSetlistId:preStamped: true)`.
    func prepareStamped(_ items: [Item], sourceSetlistId: String?) async -> [Item] {
        // A NEW queue: only the collection's own flag (np-filters R1), never the chips of the queue being replaced.
        let cleanOnly = cleanOnlyOrigin?(sourceSetlistId) ?? false
        guard editionDecider != nil || cleanOnly else { return items }
        guard let inputs = editionStampInputs?() else {
            // No value seam wired (tests with a custom decider): keep the sync path's answer.
            return stampEditions(items, sourceSetlistId: sourceSetlistId)
        }
        if !cleanOnly, editionDeciderActive?() == false,
           !items.contains(where: { $0.variant != nil || $0.editionLocked }) { return items }
        let (songsById, raw) = inputs
        return await Task.detached(priority: .userInitiated) {
            Self.stampEditionsPure(items, cleanOnly: cleanOnly, songsById: songsById,
                                   preferExplicitRaw: raw)
        }.value
    }

    /// The clean-only restriction on one row. An explicit song is FROZEN to `.clean` even when it has NO clean
    /// cut (catalog id nil): storage then resolves only `<base>_clean`, so the explicit base file never plays.
    /// A clean base (decide returns .unchanged) is just locked and keeps its own file.
    nonisolated static func cleanOnlyStamp(_ it: Item, clean: EditionPolicy.Decision) -> Item {
        var out = it
        if !it.editionLocked, it.preLock == nil {
            out.preLock = Item.PreLock(variant: it.variant, editionCatalogId: it.editionCatalogId)
        }
        if clean.edition == .clean {
            out.variant = .clean
            out.editionCatalogId = clean.catalogId
        }
        out.editionLocked = true
        return out
    }

    /// The pure per-row stamp — `stampEditions`' map body with `EditionPolicy.decide` inlined
    /// over a value snapshot (which is precisely what the app wires `editionDecider` to), so
    /// the detached path and the sync path produce identical rows. Keep in lockstep.
    nonisolated static func stampEditionsPure(_ items: [Item], cleanOnly: Bool,
                                              songsById: [String: IndexSong],
                                              preferExplicitRaw: Bool?) -> [Item] {
        items.map { it in
            var out = it
            // A clean-only restriction first: a run that is clean-only, or a lock carried from one (remote wire,
            // restore, a re-stamp). Either way the explicit cut is never the preference's to choose.
            if it.editionLocked || cleanOnly {
                return cleanOnlyStamp(out, clean: EditionPolicy.decide(song: songsById[it.id],
                                                                      collectionCleanOnly: true,
                                                                      preferExplicitRaw: nil))
            }
            if it.variant != nil {
                // A preference row keeps its lock state (none); only its catalog id is re-resolved.
                out.editionCatalogId = EditionPolicy.decide(song: songsById[it.id],
                                                            collectionCleanOnly: true,
                                                            preferExplicitRaw: preferExplicitRaw).catalogId
                return out
            }
            let d = EditionPolicy.decide(song: songsById[it.id], collectionCleanOnly: false,
                                         preferExplicitRaw: preferExplicitRaw)
            out.variant = d.edition
            out.editionLocked = d.reason == .collectionCleanOnly
            out.editionCatalogId = d.catalogId
            return out
        }
    }

    /// Does the collection this run came from carry the clean-only flag? Wired to
    /// `CollectionsStore`; defaults false. Read ONCE per run — it is what makes the collection
    /// flag beat the global toggle.
    @ObservationIgnored var cleanOnlyOrigin: ((String?) -> Bool)?

    // MARK: Black artists only (docs/design/black-artists-only.md)

    /// Does the collection this run came from carry the black-only flag? Wired to `CollectionsStore`.
    @ObservationIgnored var blackOnlyOrigin: ((String?) -> Bool)?
    /// Per-song keep test for the switch: wired to `BlackOnly.isSkipped` over the live catalog +
    /// credit list. Active with nothing wired ⇒ keeps nothing (fail closed, never fail open).
    @ObservationIgnored var blackOnlyKeep: ((String) -> Bool)?
    /// Explicit songs with no clean cut (`CleanOnly.isSkipped`). Applied to a CLEAN-ONLY origin run on
    /// turning the session switch off and on restore, so they stay out of a clean-only run.
    @ObservationIgnored var cleanOnlyDrop: ((String) -> Bool)?

    /// Single-song direct plays (Browse ▶/⌘P, Search, CarPlay/intent single) are refused while the
    /// switch is on and the song isn't confirmed black. Fail closed: no keep test wired ⇒ refused.
    func refusesSingleSongPlay(songId: String) -> Bool {
        guard let keep = blackOnlyKeepPredicate(sourceSetlistId: nil) else { return false }
        return !keep(songId)
    }

    private func cleanOnlyRefuses(_ songId: String, sourceSetlistId: String?) -> Bool {
        guard let drop = cleanOnlyDrop, cleanOnlyActive(sourceSetlistId: sourceSetlistId) else { return false }
        return drop(songId)
    }

    static let blackOnlyNotListedNotice = "Black-artist list not loaded"
    static let blackOnlyRefusedNotice = "Skipped: not a researched Black artist (Black artists only)"
    /// The Clean rule's refusal (np-filters §4.5, "A tapped song is left out (Clean)").
    static let cleanOnlyRefusedNotice = "Left out: this song has no clean version."

    /// Does the running queue's Clean chip refuse this song (an explicit song with no clean cut)? Singles follow it.
    private func singleCleanRefused(_ songId: String) -> Bool {
        guard isRunning, cleanOnlyActive(sourceSetlistId: sourceSetlistId) else { return false }
        return cleanOnlyDrop?(songId) ?? false
    }
    /// Is the credit list loaded now? nil ⇒ no store wired (treated as loaded).
    @ObservationIgnored var blackCreditsLoaded: (() -> Bool)?
    /// Bounded async wait for the list (cache first, then network). true iff it landed in time.
    @ObservationIgnored var awaitBlackCredits: ((TimeInterval) async -> Bool)?
    @ObservationIgnored private var blackNoticeTask: Task<Void, Never>?
    /// True while the current row is held by the blind guard (list not loaded yet). Cleared on resume and OFF.
    @ObservationIgnored private(set) var blindHeld = false
    /// The listener pressed ▶ while the run was held blind. Only then does a landing (list / catalog) resume.
    @ObservationIgnored private(set) var blindPlayRequested = false

    /// Show a short notice on the deck through the app's transient `playbackNotice`. It clears after
    /// ~4 s unless a newer notice replaces it.
    func postBlackOnlyNotice(_ text: String) {
        playbackNotice = text
        blackNoticeTask?.cancel()
        blackNoticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, self.playbackNotice == text else { return }
            self.playbackNotice = nil
        }
    }

    /// May a single-song direct play (Browse ▶ / ⌘P) go ahead now? true ⇒ the caller plays. Refused ⇒
    /// the notice is posted and false is returned. List not loaded ⇒ the notice shows, a bounded
    /// (3 s) async wait runs, and `proceed` fires only if the list lands with the song black.
    /// Never blocks the caller. Fails closed on timeout.
    func singleSongMayPlay(_ songId: String, collectionBlack: Bool = false,
                           proceed: @escaping @MainActor () -> Void) -> Bool {
        // Clean chip (W1): a row with no clean cut is refused with its own notice; the Black rule is checked after.
        if singleCleanRefused(songId) {
            postBlackOnlyNotice(Self.cleanOnlyRefusedNotice)
            return false
        }
        guard blackOnlyActive(sourceSetlistId: nil) || collectionBlack else { return true }
        if isBlind {
            postBlackOnlyNotice(Self.blackOnlyNotListedNotice)
            Task { [weak self] in
                let landed = await self?.awaitBlackCredits?(3) ?? false
                guard let self else { return }
                guard landed, !self.isBlind else { self.postBlackOnlyNotice(Self.blackOnlyNotListedNotice); return }
                if self.singleSongRefused(songId) { self.postBlackOnlyNotice(Self.blackOnlyRefusedNotice) } else { proceed() }
            }
            return false
        }
        if singleSongRefused(songId) {
            postBlackOnlyNotice(Self.blackOnlyRefusedNotice)
            return false
        }
        return true
    }

    /// W2: the notice for a Previously Played tap the running queue's chips refuse. nil ⇒ it may play.
    private func playedRefusalNotice(_ songId: String) -> String? {
        if singleCleanRefused(songId) { return Self.cleanOnlyRefusedNotice }
        guard let keep = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) else { return nil }
        if isBlind { return Self.blackOnlyNotListedNotice }
        return keep(songId) ? nil : Self.blackOnlyRefusedNotice
    }

    /// The keep test for a single direct play: the SAME predicate the runs use. Fail closed without one.
    private func singleSongRefused(_ songId: String) -> Bool {
        guard let keep = blackOnlyKeep else { return true }
        return !keep(songId)
    }

    /// THE start predicate (blind invariant). Every path that can make row `i` the sounding row asks
    /// this first. Switch OFF (session and origin both off) ⇒ true, zero change. Switch ON ⇒ the list
    /// must be loaded AND the row must pass `rowPlayable`. Fail closed.
    func mayStartRow(_ i: Int) -> Bool {
        // Neither rule in force ⇒ every row may start. Otherwise the one predicate (`rowPlayable`) decides, and the
        // blind hold applies to the Black rule only.
        guard sessionRulesInForce else { return true }
        if isBlind, blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) != nil { return false }
        return rowPlayable(i)
    }

    /// Is either listening filter in force for the running queue? The gate every navigation path checks first.
    var sessionRulesInForce: Bool {
        blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) != nil
            || cleanOnlyActive(sourceSetlistId: sourceSetlistId)
    }

    /// READINESS (one definition for every gate): BLIND = the credit list is not loaded OR the catalog
    /// is empty. While blind nothing is filtered, dropped or stamped; rows hold instead.
    var isBlind: Bool {
        if let loaded = blackCreditsLoaded, !loaded() { return true }
        if let cataloged = blackCatalogLoaded, !cataloged() { return true }
        return false
    }
    /// The switch (session or collection flag) is in force for this run AND we are blind.
    func blindNow(sourceSetlistId id: String?) -> Bool {
        blackOnlyActive(sourceSetlistId: id) && isBlind
    }
    /// Catalog readiness seam: true once `songsById` is populated. nil ⇒ treated as ready.
    @ObservationIgnored var blackCatalogLoaded: (() -> Bool)?
    /// Asks the app to load the credit list (cache first). Called by restore / CarPlay scene restore.
    @ObservationIgnored var requestBlackCredits: (() -> Void)?
    /// Fired after the session switch changes, so the app can re-decide Mix's upcoming decks too.
    @ObservationIgnored var onBlackOnlySessionChanged: (() -> Void)?

    /// Navigation gate (⏮, ⏭ jumps, album seek). Switch OFF ⇒ never refuses (pre-branch behaviour).
    /// Switch ON ⇒ refuses while blind, or when the target row fails `rowPlayable`; posts the notice.
    /// A refused move leaves the cursor and any hold untouched.
    private func navRefuses(target i: Int) -> Bool {
        guard sessionRulesInForce else { return false }
        if isBlind, blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) != nil {
            postBlackOnlyNotice(Self.blackOnlyNotListedNotice); return true
        }
        guard rowPlayable(i) else {
            // The notice names the rule that refused the row (np-filters W3): Black first, then Clean.
            let id = queue[i].id
            let blackRefused = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId).map { !$0(id) } ?? false
            postBlackOnlyNotice(blackRefused ? Self.blackOnlyRefusedNotice : Self.cleanOnlyRefusedNotice)
            return true
        }
        return false
    }

    /// May the row at `i` be played right now? The black-only keep test and the clean-only drop are
    /// applied at navigation too, so a played or upcoming row can't be reached through a gate bypass.
    func rowPlayable(_ i: Int) -> Bool {
        guard i >= 0, i < queue.count else { return false }
        let id = queue[i].id
        if let keep = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId), !keep(id) { return false }
        return !cleanOnlyRefuses(id, sourceSetlistId: sourceSetlistId)
    }
    /// The chips' choices for THIS queue (np-filters §8.1). nil = untouched: the playing collection's own saved flag
    /// decides. `.on` / `.off` are the listener's choice for this session only; a new Play, Stop, or the end of the
    /// queue clears them (`resetFilterChoicesForNewSession`, `clearFilterChoices`). Nothing here is written to UserDefaults.
    private(set) var blackOnlyChoice: FilterChoice?
    private(set) var cleanOnlyChoice: FilterChoice?
    /// Rows the two filters have taken out of the upcoming queue, in their original order (np-filters §8.2).
    /// Turning a filter off puts them back; an emptied queue is shown with Undo.
    private(set) var setAside: [FilterSetAside] = []
    /// What the chips show until it is resolved (np-filters §4.5 problem line). nil when there is nothing to say.
    private(set) var filterProblem: FilterProblem?

    /// The Black artists only switch as the Now Playing menus read it: on for this session. (A playlist's saved
    /// flag shows through `blackOnlyActive`, not here.)
    var blackOnlySession: Bool { blackOnlyChoice == .on }

    /// Is the Black artists only rule in force for the run from `sourceSetlistId`? `.on` ⇒ yes. `.off` ⇒ no, even when
    /// the playlist saves the setting: that is the session-only override. Untouched ⇒ the playlist's own flag.
    func blackOnlyActive(sourceSetlistId: String?) -> Bool {
        switch blackOnlyChoice {
        case .on?: return true
        case .off?: return false
        case nil: return blackOnlyOriginActive(sourceSetlistId)
        }
    }

    /// The playing collection's own saved Black flag, read as a new session would read it (the choice is cleared).
    func blackOnlyOriginActive(_ sourceSetlistId: String?) -> Bool {
        blackOnlyOrigin?(sourceSetlistId) ?? false
    }

    /// Is the Clean versions only rule in force for the run from `sourceSetlistId`? Same shape as `blackOnlyActive`.
    func cleanOnlyActive(sourceSetlistId: String?) -> Bool {
        switch cleanOnlyChoice {
        case .on?: return true
        case .off?: return false
        case nil: return cleanOnlyOrigin?(sourceSetlistId) ?? false
        }
    }

    /// The per-song keep test for the active switch, or nil when the switch is off (no filter).
    func blackOnlyKeepPredicate(sourceSetlistId: String?) -> ((String) -> Bool)? {
        guard blackOnlyActive(sourceSetlistId: sourceSetlistId) else { return nil }
        return blackOnlyKeep ?? { _ in false }
    }

    /// The Black rule's split of a Play's rows: what plays, and what waits set aside. Blind or off: everything plays.
    /// Both rules' split of a NEW queue's rows (np-filters R1, R2): Black (origin flag, never while blind) and Clean
    /// (origin flag; an explicit song with no clean cut waits). Refused rows are set aside, not deleted.
    private func blackSplitAtPlay(_ items: [Item], sourceSetlistId: String?, blind: Bool)
        -> (kept: [Item], aside: [FilterSetAside]) {
        let keep = blind ? nil : newQueueBlackKeep(sourceSetlistId)
        let cleanDrop = (cleanOnlyOrigin?(sourceSetlistId) ?? false) ? cleanOnlyDrop : nil
        guard keep != nil || cleanDrop != nil else { return (items, []) }
        // Rows refused before the first kept row hang on the fixed queue-start anchor, so they return first (not last).
        return ListeningFilters.partition(previous: ListeningFilters.queueStart, tail: items, refuses: { row in
            (black: keep.map { !$0(row.id) } ?? false, clean: cleanDrop?(row.id) ?? false)
        })
    }

    /// The Black keep test a NEW queue from `sourceSetlistId` starts with (np-filters R1): the collection's own flag only.
    /// nil ⇒ no Black rule for that queue.
    func newQueueBlackKeep(_ sourceSetlistId: String?) -> ((String) -> Bool)? {
        guard blackOnlyOriginActive(sourceSetlistId) else { return nil }
        return blackOnlyKeep ?? { _ in false }
    }

    /// Listener adds to the RUNNING queue (Add, Play Next, insert, Jukebox): the queue's own chips decide (R1, same
    /// session). A refused row waits set aside, anchored after the last row, so turning the chip off brings it back.
    func keepSessionPlayable(_ rows: [Item]) -> [Item] {
        guard isRunning else { return rows }
        let keep = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId)
        let cleanDrop = cleanOnlyActive(sourceSetlistId: sourceSetlistId) ? cleanOnlyDrop : nil
        guard keep != nil || cleanDrop != nil else { return rows }
        let split = ListeningFilters.partition(previous: queue.last?.uid ?? UUID(), tail: rows, refuses: { row in
            (black: keep.map { !$0(row.id) } ?? false, clean: cleanDrop?(row.id) ?? false)
        })
        setAside += split.aside
        return split.kept
    }

    /// Drop the rows the black-only switch rules out (identity: `Item.id` = song id). Off ⇒ unchanged.
    func applyBlackOnly(_ items: [Item], sourceSetlistId: String?) -> [Item] {
        guard let keep = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) else { return items }
        return items.filter { keep($0.id) }
    }

    /// Turn the Black artists only chip on or off for THIS session. Idle: a no-op (the chips are disabled with
    /// nothing playing). Off on a playlist that saves the setting is the session-only override; the playlist is not written.
    func setBlackOnlySession(_ on: Bool) {
        guard isRunning else { return }
        let next: FilterChoice = on ? .on : .off
        guard blackOnlyChoice != next else { return }
        blackOnlyChoice = next
        filterProblem = nil
        if !on { releaseBlindHold() }     // OFF: a blind hold is released; nothing else changes
        reapplySessionGatesToUpcoming()   // ON sets failing upcoming rows aside (never while blind); OFF puts them back
        replanPrefetch()                  // a preload for a row the switch now rules out is dropped
        onBlackOnlySessionChanged?()      // Mix re-decides its UPCOMING decks (sounding deck untouched)
        persistSession()
    }

    /// The Clean versions only chip, for this session (np-filters §8.3). Same rules as `setBlackOnlySession`.
    func setCleanOnlySession(_ on: Bool) {
        guard isRunning else { return }
        let next: FilterChoice = on ? .on : .off
        guard cleanOnlyChoice != next else { return }
        cleanOnlyChoice = next
        filterProblem = nil
        if !on { clearSessionCleanStamps() }   // OFF: only the stamps this chip made are undone
        reapplySessionGatesToUpcoming()
        replanPrefetch()
        persistSession()
    }

    /// The chip's entry for Black artists only (np-filters §8.4). With the credit list not loaded yet, wait up to
    /// 3 s for it before turning the filter on. A miss leaves the filter off and says why. Never blocks the caller.
    func requestBlackOnly(_ on: Bool) async {
        guard isRunning else { return }
        if on, let loaded = blackCreditsLoaded, !loaded() {
            let landed = await awaitBlackCredits?(3) ?? false
            guard landed else {
                setTransientFilterProblem(.listDidNotLoad)
                return
            }
        }
        setBlackOnlySession(on)
    }

    /// Undo for an emptied queue (np-filters §3.2): the filter that set the rows aside goes off, and they come back.
    func undoFilterProblem() {
        guard filterProblem == .nothingLeft else { return }
        if setAside.contains(where: { $0.black }) { setBlackOnlySession(false) }
        if setAside.contains(where: { $0.clean }) { setCleanOnlySession(false) }
        filterProblem = nil
    }

    /// Both choices cleared, without a notice: the session ended (Stop, the queue ran out). Set-aside rows end with it.
    func clearFilterChoices() {
        blackOnlyChoice = nil
        cleanOnlyChoice = nil
        setAside = []
        filterProblem = nil
    }

    /// A new Play replaced the queue (np-filters §3.1): both choices are cleared. Returns which were on, so the caller
    /// can say so once. The notice shows only for a choice the listener made (a playlist's own saved flag is not news).
    /// `announce: false` clears without the notice; the caller says it with `announceFilterReset` once the transport
    /// reset has run (that reset clears the transient notice).
    @discardableResult
    func resetFilterChoicesForNewSession(announce: Bool = true) -> (black: Bool, clean: Bool) {
        let was = (black: blackOnlyChoice == .on, clean: cleanOnlyChoice == .on)
        clearFilterChoices()
        if announce { announceFilterReset(was) }
        return was
    }

    /// Says which chips a new queue switched off (only the ones the listener had on).
    func announceFilterReset(_ was: (black: Bool, clean: Bool)) {
        switch (was.black, was.clean) {
        case (true, true): postBlackOnlyNotice("New queue. Black artists only and Clean versions only are off.")
        case (true, false): postBlackOnlyNotice("New queue. Black artists only is off.")
        case (false, true): postBlackOnlyNotice("New queue. Clean versions only is off.")
        case (false, false): break
        }
    }

    /// The state every chip, menu and the problem line render (np-filters §8.5). Surfaces read this; they never read flags.
    var listeningFilterStatus: ListeningFilterStatus {
        let src = sourceSetlistId
        return ListeningFilterStatus(
            black: .init(on: blackOnlyActive(sourceSetlistId: src),
                         fromPlaylist: blackOnlyChoice == nil && blackOnlyOriginActive(src)),
            clean: .init(on: cleanOnlyActive(sourceSetlistId: src),
                         fromPlaylist: cleanOnlyChoice == nil && (cleanOnlyOrigin?(src) ?? false)),
            hasSession: isRunning,
            problem: filterProblem,
            leftOutBlack: setAside.reduce(0) { $0 + ($1.black ? 1 : 0) },
            leftOutClean: setAside.reduce(0) { $0 + ($1.clean ? 1 : 0) })
    }

    /// Shows a problem for six seconds, then clears it (unless something else replaced it).
    private func setTransientFilterProblem(_ problem: FilterProblem) {
        filterProblem = problem
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.filterProblem == problem else { return }
            self.filterProblem = nil
        }
    }

    /// OFF releases a blind hold. A hold the listener asked to play starts now; any other hold stays
    /// parked (no audio), so a flag flip alone never starts sound.
    private func releaseBlindHold() {
        guard blindHeld else { return }
        let wanted = blindPlayRequested
        blindHeld = false; blindPlayRequested = false
        if wanted, isRunning { startPlayCurrent(fresh: false) }
    }

    /// Re-decide the UPCOMING tail under the current filters (np-filters §3.2, §3.3). The current row is never touched.
    /// Rows a filter refuses move to `setAside`; rows no filter refuses any more come back to their places. Called on
    /// every chip change and when the credit list finishes loading.
    func reapplySessionGatesToUpcoming() {
        guard isRunning else { return }
        let blackOn = blackOnlyActive(sourceSetlistId: sourceSetlistId)
        let cleanOn = cleanOnlyActive(sourceSetlistId: sourceSetlistId)
        if !blackOn { releaseBlindHold() }   // the Black rule is no longer in force: a blind hold is released
        if blackOn {
            // Blind: never trim, drop or stamp. Hold; the landing (list or catalog) re-decides.
            if isBlind { return }
            // Readiness landed. A blind hold resumes ONLY if the listener pressed ▶ during it.
            if blindHeld {
                let wanted = blindPlayRequested
                blindHeld = false; blindPlayRequested = false
                if wanted { startPlayCurrent(fresh: false); return }
            }
        }
        // A HELD (not yet sounding) current row the gates now rule out moves to the next playable row.
        if isHeldForResume, !isSingleActive, index < queue.count, !rowPlayable(index) {
            if let next = (index + 1 ..< queue.count).first(where: { rowPlayable($0) }) {
                index = next
            } else {
                stop()
                persistSession()
                return
            }
        }
        // Rows that no filter refuses any more come back first (a chip turned off, or the list landed).
        let restored = ListeningFilters.restore(queue: queue, index: index, aside: setAside,
                                                stillRefused: { self.refusedNow($0.item) })
        let returned = restored.queue.map(\.uid) != queue.map(\.uid) || restored.aside.count != setAside.count
        queue = restored.queue
        setAside = restored.aside
        // The current row keeps playing; rows put before it moved its position.
        index = restored.index
        guard index + 1 < queue.count else {
            refreshNothingLeft()
            return
        }
        let tail = Array(queue[(index + 1)...])
        let split = ListeningFilters.partition(previous: queue[index].uid, tail: tail,
                                               refuses: { self.refusedParts($0) })
        let kept = cleanOn ? stampSessionCleanRows(split.kept) : split.kept
        let changed = returned || !split.aside.isEmpty || cleanOn
        if changed {
            queue = Array(queue[...index]) + kept
            setAside += split.aside
            setUserNext(nil, keepingCurrentPick: true)   // a removed row may have been the pick
        }
        refreshNothingLeft()
    }

    /// The rules that refuse `item` right now (np-filters §8.2): Black while its rule is in force, Clean while its rule is.
    func refusedParts(_ item: Item) -> (black: Bool, clean: Bool) {
        let src = sourceSetlistId
        let black = blackOnlyKeepPredicate(sourceSetlistId: src).map { !$0(item.id) } ?? false
        let clean = cleanOnlyActive(sourceSetlistId: src) && (cleanOnlyDrop?(item.id) ?? false)
        return (black, clean)
    }

    /// Is `item` refused by any filter in force right now?
    func refusedNow(_ item: Item) -> Bool {
        let r = refusedParts(item)
        return r.black || r.clean
    }

    /// The Clean chip's lock for upcoming rows (np-filters §8.3). A row the listener's chip did not already lock gets
    /// the clean cut, or is locked as it is (no clean cut, not explicit). Each stamp is marked `sessionClean`.
    private func stampSessionCleanRows(_ rows: [Item]) -> [Item] {
        rows.map { row in
            guard !row.editionLocked else { return row }
            var out = Self.cleanOnlyStamp(row, clean: editionDecider?(row.id, true) ?? .unchanged)
            out.sessionClean = true
            return out
        }
    }

    /// Clean chip turned off: undo exactly the stamps it made on upcoming rows, then restore each row's global edition.
    /// The current row keeps what it has (it is sounding). Stamps a playlist froze are never touched.
    private func clearSessionCleanStamps() {
        guard index + 1 < queue.count else { return }
        var rows = queue
        for i in (index + 1)..<rows.count where rows[i].sessionClean || rows[i].preLock != nil {
            var r = rows[i]
            if let original = r.preLock {
                // The row's own edition comes back exactly as it was before the lock (np-filters R2).
                r.variant = original.variant
                r.editionCatalogId = original.editionCatalogId
            } else {
                r.variant = nil
                r.editionCatalogId = nil
            }
            r.editionLocked = false
            r.preLock = nil
            r.sessionClean = false
            rows[i] = stampEditions([r], sourceSetlistId: sourceSetlistId).first ?? r
        }
        queue = rows
    }

    /// The problem line: nothing upcoming is left, and rows are set aside by a filter that is on. The current song
    /// finishes; Undo puts the rows back (np-filters §3.2).
    private func refreshNothingLeft() {
        if index + 1 >= queue.count, !setAside.isEmpty {
            filterProblem = .nothingLeft
        } else if filterProblem == .nothingLeft {
            filterProblem = nil
        }
    }

    /// Stamp every row with the edition it should actually play. This is the ONLY place the
    /// global preference reaches a queue, so the precedence can't be scattered:
    ///   • a row that already carries a FROZEN edition keeps it, LOCKED (a cleanOnly
    ///     realize/playNow already decided it; a later toggle flip must not undo it) — its
    ///     catalog id is re-resolved so the lazy rip can still acquire it;
    ///   • a run from a clean-only collection is locked WHOLESALE — including its rows that
    ///     carry no stamp (the already-clean ones), which is what stops prefer-explicit from
    ///     upgrading them to explicit inside a clean-only pocket;
    ///   • everything else asks `editionDecider` (→ `EditionPolicy.decide`).
    private func stampEditions(_ items: [Item], sourceSetlistId: String?) -> [Item] {
        let cleanOnly = cleanOnlyActive(sourceSetlistId: sourceSetlistId)
        // Nothing to stamp only when BOTH inputs are absent — a clean-only run still has to
        // lock its rows even with no decider wired, or the restriction would be lost.
        guard editionDecider != nil || cleanOnly else { return items }
        // Prefer-explicit OFF and not clean-only: the decider returns `.unchanged` for every
        // row, so the whole 26k-row map is a no-op — skip it (it ran on every play of a huge
        // set). Any row already carrying a frozen variant still needs its catalog-id
        // re-resolve, so a single stamped row disables the shortcut.
        if !cleanOnly, editionDeciderActive?() == false,
           !items.contains(where: { $0.variant != nil || $0.editionLocked }) { return items }
        return items.map { it in
            var out = it
            if it.editionLocked || cleanOnly {     // a clean-only restriction (see the pure twin)
                return Self.cleanOnlyStamp(out, clean: editionDecider?(it.id, true) ?? .unchanged)
            }
            if it.variant != nil {
                // A preference row keeps its lock state (none); only its catalog id is re-resolved.
                out.editionCatalogId = editionDecider?(it.id, true).catalogId
                return out
            }
            let d = editionDecider?(it.id, false) ?? .unchanged
            out.variant = d.edition
            out.editionLocked = d.reason == .collectionCleanOnly
            out.editionCatalogId = d.catalogId
            return out
        }
    }

    /// LAZY RIP ON MISS — ask the server for the edition this row wanted but doesn't have,
    /// through the SAME durable queue, dedup and enqueue path as every other rip
    /// (`RipsStore.requestEditionRipIfNeeded` → `requestRipIfNeeded` under the variant id).
    /// One song, on demand, at the moment of use. Fire-and-forget: it never blocks or delays
    /// playback, and it is idempotent at three layers, so repeated misses while a rip is in
    /// flight enqueue exactly ONCE. Nothing is enqueued when that edition's catalog id is
    /// unknown.
    ///
    /// OWNER-GATED, exactly like the passive stream-through-rip fan-out in
    /// `PlaybackCoordinator.play`: a hybrid user streaming from their own subscription must
    /// never silently enqueue captures on the shared server keyed by a shared id.
    private func lazyRipWantedEdition(_ it: Item) {
        guard let want = it.variant, coordinator.isCatalogOwner() else { return }
        var decision = it.editionDecision
        // A RESTORED row carries its edition but not the catalog id (the durable snapshot
        // stores the edition, not the id) — re-resolve it from the live catalog, else the
        // hard gate would refuse to acquire anything after a relaunch.
        if decision.catalogId == nil {
            decision.catalogId = coordinator.variantAppleMusicIdOfSong(it.id, want)
        }
        Task { await rips.requestEditionRipIfNeeded(base: it.id, decision: decision, playback: true) }
    }

    // MARK: - Rule A: edition-agnostic instrumental (Levi 2026-11-02)
    //
    // A Stem Lock carrying stems with the VOCALS MUTED makes the two editions of a song sound the
    // same (the edition difference lives in the vocals). A row that wants an edition with no rip
    // (only the base cut is ripped, with stems) plays the BASE rip + stems locally instead of
    // Apple Music — where the lock can't mute anything. Preference rows only (a clean-only
    // RESTRICTION never substitutes), decided at the row's start / at planning, sticky for the
    // playing row (un-muting mid-track keeps the local file; the chip notes the edition), and
    // never when vocals are audible at the start. Only the BASE id substitutes, so the row's
    // identity (`matches`, history, stems — all keyed on `it.id`) is untouched.

    /// The Stem Lock carries stems with the vocals muted.
    var stemLockMutesVocals: Bool { stemLock.wantsStems && stemLock.muted.contains("vocals") }

    /// Rule A: the base id this row would play instead of its wanted edition, or nil.
    func vocalsMutedEditionSubstitute(_ it: Item) -> String? {
        guard stemLockMutesVocals, it.variant != nil, it.editionDecision.allowsStoredFallback,
              it.resolveId != it.id else { return nil }
        // The wanted edition is available itself (on device or ripped): no substitution.
        if burns.hasLocalFile(forSong: it.resolveId) || rips.manifest[it.resolveId] != nil { return nil }
        // The base cut must be playable here (burned or ripped) AND have stems somewhere.
        guard burns.hasLocalFile(forSong: it.id) || rips.manifest[it.id] != nil else { return nil }
        guard burns.stemsBurned(forSong: it.id) || burns.stemsRemote(forSong: it.id) else { return nil }
        return it.id
    }

    /// The substitution the PLAYING row took (sticky for its play).
    private(set) var editionSubstitution: (uid: UUID, id: String, requested: SongVariant)?

    /// The id the CURRENT play of `it` resolves its local copy under: the rule-A base id when
    /// this play substituted, else `resolveId`.
    private func playedResolveId(_ it: Item) -> String {
        if let s = editionSubstitution, s.uid == it.uid { return s.id }
        return it.resolveId
    }

    /// The id the buffer lane should fetch for `it`: the playing row's sticky choice, else rule A
    /// as of now.
    private func laneAudioId(_ it: Item, isCurrent: Bool) -> String {
        if isCurrent { return playedResolveId(it) }
        return vocalsMutedEditionSubstitute(it) ?? it.resolveId
    }

    private func noteEditionSubstitution(_ it: Item, _ id: String, via: String) {
        guard let v = it.variant else { return }
        editionSubstitution = (it.uid, id, v)
        let played = v == .explicit ? "clean" : "explicit"
        NPMixMode.log("edition-substitute row=\(it.id) played=\(played) requested=\(v.rawValue) reason=vocals-muted via=\(via) file=\(id)")
    }

    /// The small chip note while a substituted row plays with its vocals AUDIBLE (un-muted
    /// mid-track): which edition is actually playing. nil otherwise.
    var editionSubstituteNote: String? {
        // The note is about the row; a single over it is a different song.
        guard isRunning, !isSingleActive, index < queue.count, let s = editionSubstitution, s.uid == queue[index].uid,
              !stemLockMutesVocals else { return nil }
        return s.requested == .explicit ? "Clean edition" : "Explicit edition"
    }

    /// B — will THIS row play from a local file right now (the exact lookup its start uses: the
    /// edition ladder's burned file, or — under a Stem Lock / Mix Mode — the lane's complete
    /// per-song cut of the id it would fetch)? Unmemoized on purpose: the dot must agree with
    /// the start, not with a cached answer.
    func rowWillPlayLocally(_ it: Item) -> Bool {
        if StudioFactory.isStudioId(it.id) || ProfileSourceStore.isProfileSongId(it.id) { return true }
        if let res = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision) {
            res.release?()
            return true
        }
        guard localLaneWanted || mixModeBuffering else { return false }
        return prefetchedCutFile?(laneAudioId(it, isCurrent: false)) != nil
    }

    /// Is there a burned file this row could play on device, honouring its edition decision?
    /// (The ladder — wanted edition, legacy, other edition — so a prefer-explicit row whose
    /// explicit rip hasn't landed still counts its legacy burn as playable.)
    private func hasDeviceFile(_ it: Item) -> Bool {
        EditionPolicy.resolveStored(base: it.id, decision: it.editionDecision,
                                    isStored: { self.burns.localURL(forSong: $0) != nil }) != nil
    }

    /// Own the engines' end hooks + lock-screen next/previous while running (released in
    /// `stop()`). Shared by `play()`, `resumeFromHold()`, and the held-state exits — a
    /// RESTORED (held) deck deliberately does NOT arm these until real playback starts.
    private func armEngineHooks() {
        // The lock screen / Control Center next/prev advance the SET.
        player.onTrackEnded = { [weak self] in self?.handleEnded() }
        player.onTrackFailed = { [weak self] in self?.handleFailed() }
        player.onNext = { [weak self] in self?.skipNext(fast: true) }   // lock screen / CarPlay ⏭ = the fast sweep (Mix parity)
        player.onPrevious = { [weak self] in self?.skipPrevious() }
        player.setNextPreviousEnabled(true)
        // P0-6: keep the card/remote ownership across the gap between two tracks while the set
        // runs (cleared in stop()).
        player.holdsOwnershipAcrossTracks = true
        // Lock-screen / Control Center / CarPlay repeat + shuffle (the system Now Playing card's
        // changeRepeatMode / changeShuffleMode commands) drive the SET's modes while it runs. Only
        // enabled while a set is running, so a single-song play shows no repeat/shuffle glyphs.
        player.onRepeatModeChange = { [weak self] in self?.setRepeatMode($0) }
        player.onShuffleChange = { [weak self] in self?.setShuffle($0) }
        player.setRepeatShuffleCommandsEnabled(true)
        player.setRemoteRepeatMode(effectiveRepeatMode)
        player.setRemoteShuffle(shuffleEnabled)
        // Apple Music STREAMS through MusicKit's own player, which the PlayerEngine end hook
        // above never sees — so wire its end-of-track straight into the sequencer's advance,
        // else the set freezes after the first streamed song.
        coordinator.appleMusic.onTrackEnded = { [weak self] reason in self?.handleAppleMusicEnded(reason: reason) }
        // The system remote ⏮ during a stream also lands in MusicKit (it rewinds its one-song
        // queue to 0:00); the provider detects the rewind and fires this so ⏮ steps the SET back.
        coordinator.appleMusic.onTrackRestarted = { [weak self] in self?.handleAppleMusicRestarted() }
        // An EXTERNAL interruption of the stream (Music.app taking over — e.g. a same-Mac rip
        // capture) is not the end of the track: the row holds, paused; ▶ resumes it.
        coordinator.appleMusic.onInterrupted = { [weak self] in self?.handleAppleMusicInterrupted() }
        coordinator.appleMusic.onNearEnd = { [weak self] in self?.handleAppleMusicNearEnd() }
        // YouTube plays in its own embedded player, which the PlayerEngine end hook never sees either.
        coordinator.youtube?.onTrackEnded = { [weak self] reason in self?.handleYouTubeEnded(reason: reason) }
    }

    /// Stop the sequence + clear now-playing; resets so the toolbar flips back to Play.
    func stop() {
        performanceClose(.stopped, transition: nil)
        PlayCountLedger.shared.endSet()   // nothing is a play any longer once the set stops
        callerSetSongId = nil
        clearSingleIfActive()   // Stop ends the single too (1c-i)
        blindHeld = false; blindPlayRequested = false
        if isRunning { endRipWindowSession(reason: "stop") }
        cascade.reset(); pausedByCascade = false; playbackNotice = nil
        playTask?.cancel(); playTask = nil // a resolve still in flight must not load into a stopped deck
        startQueued = false
        playGeneration &+= 1               // …and its post-await bookkeeping must stand down
        endMixEngagement()                 // F4: drop any DSP hand-off before tearing the run down
        isRunning = false
        clearFilterChoices()   // the session ends: its chip choices and set-aside rows end with it (np-filters §3.1)
        cancelSmartReplan()
        waitingForLive = false
        startStallTask?.cancel(); startStallTask = nil
        endStartWindow(reason: "stop")
        keepAlive.releaseAll(why: "stop")
        routeReconnect.noteListenerAction()
        safetyFetchTask?.cancel(); safetyFetchTask = nil
        safetySeed = nil
        DeadAirMeter.shared.transitionAbandoned(reason: "stop")
        // P0-6: release the across-tracks hold FIRST so `player.stop()` below resigns the card;
        // P0-2: and a held set that resigned is no longer the preferred remote target.
        player.holdsOwnershipAcrossTracks = false
        if NowPlayingArbiter.shared.preferred === player { NowPlayingArbiter.shared.prefer(nil) }
        player.noteListenerIntent(false)
        player.onTrackEnded = nil          // release ownership of the shared hook
        player.onTrackFailed = nil
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        endStallEpisode(reason: "stop")
        player.onNext = nil
        player.onPrevious = nil
        player.setNextPreviousEnabled(false)
        player.onRepeatModeChange = nil
        player.onShuffleChange = nil
        player.setRepeatShuffleCommandsEnabled(false)
        coordinator.appleMusic.onTrackEnded = nil
        coordinator.appleMusic.onTrackRestarted = nil
        coordinator.appleMusic.onInterrupted = nil
        coordinator.appleMusic.onNearEnd = nil
        coordinator.youtube?.onTrackEnded = nil
        player.stop()
        coordinator.stop()
        rips.setNowPlaying(nil)
        index = 0
        queue = []
        sourceSetlistId = nil
        capturedHistoryContext = nil
        capturedOrigin = nil
        // Durable session: a stopped set (natural end included) must NOT rehydrate next launch.
        positionTicker?.cancel(); positionTicker = nil
        isHeldForResume = false
        pendingResumeMs = nil
        sessionId = ""
        resetStemLock()                    // the session is over — so is its Stem Lock
        resetFXLock()                      // …and its FX Lock
        resetMixMode(to: false)            // …and its Mix Mode
        resetDJMode()                      // …and its DJ Mode
        handOffFallback = nil
        endHandOffRunway(reason: "stop")
        growingRefusedUid = nil
        growingStartPausedUid = nil
        sessionStore?.clear()
        performance?.flush()
    }

    /// Acknowledge + clear the one-shot device-unplayable banner (the surface calls this
    /// once it has shown the transient message).
    func clearDeviceUnplayable() {
        deviceQueueUnplayable = false
        deviceUnplayableSourceId = nil
    }

    /// Manually advance (used by the live-track "Next" affordance + lock-screen NEXT). With DJ
    /// Mode on it MIXES into the next row like the Mix tab's Skip (`djSkipMix`): over Settings ▸
    /// Mixing "Skip fade", or the fast 5 s sweep when `fast` (a double-tapped ⏭, the lock-screen /
    /// CarPlay / widget ⏭). Anything DJ Mode can't mix is today's immediate advance.
    func skipNext(fast: Bool = false) {
        if redirectedToRemote(.skipNext) { return }
        if singleTransport(.next) { return }   // Now Playing single: Next ends the single (1c-i)
        if blindNow(sourceSetlistId: sourceSetlistId) { postBlackOnlyNotice(Self.blackOnlyNotListedNotice); return }
        djPayOwedSkip(mix: false)              // an earlier ⏭ still waiting: both count
        DiagLog.shared.telemetry("action", "skip next from=\(queue.indices.contains(index) ? queue[index].title : "?")")
        if djSkipMix(fast: fast) { return }
        noteAdvanceAway()
        exitHoldIfNeeded()
        advanceToNext(.user)
    }

    /// Manually go back one track (lock-screen PREVIOUS). No-op past the top of the set; never
    /// goes below index 0. Re-resolves + plays the (now) current track.
    func skipPrevious() {
        guard isRunning else { return }
        if redirectedToRemote(.skipPrevious) { return }
        if singleTransport(.previous) { return }   // Now Playing single: Previous ends the single (1c-i)
        // Refuse BEFORE the hold is touched (a refused ⏮ keeps the hold and the resume position). Switch ON:
        // blind ⇒ refuse; no playable row behind (or a restart of the current row) ⇒ refuse. Otherwise the
        // walk-back below lands on the nearest playable row.
        if sessionRulesInForce {
            if isBlind, blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) != nil {
                postBlackOnlyNotice(Self.blackOnlyNotListedNotice); return
            }
            let wrap = effectiveRepeatMode == .all && queue.count > 1
            let behind = (0..<index).contains(where: { rowPlayable($0) })
            let canGoBack = behind || (wrap && queue.indices.contains(where: { rowPlayable($0) }))
                || (index == 0 && rowPlayable(0))
            if !canGoBack { postBlackOnlyNotice(Self.blackOnlyRefusedNotice); return }
        }
        DiagLog.shared.telemetry("action", "skip previous")
        djSkipPending = nil
        noteUserTransport()
        exitHoldIfNeeded()
        waitingForLive = false
        let leftUid = index < queue.count ? queue[index].uid : nil
        let originalIndex = index
        if index == 0 {
            // Repeat-ALL wraps ⏮ from the top back to the last track; otherwise stay at 0
            // (⏮ on the first track restarts it — today's `max(0, index-1)` behaviour).
            if effectiveRepeatMode == .all, queue.count > 1 { index = queue.count - 1 }
        } else {
            index -= 1
        }
        // Black-only / clean-only: never land on a refused row. Walk back to the nearest playable one;
        // none ⇒ stay put and say why.
        if !(blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) == nil || rowPlayable(index)) {
            guard let back = (0..<max(0, index)).reversed().first(where: { rowPlayable($0) }) else {
                index = originalIndex
                postBlackOnlyNotice(Self.blackOnlyRefusedNotice)
                return
            }
            index = back
        }
        // Smart Shuffle: the song the listener just went back from is their next-up pick — hold it
        // there, or the per-track re-plan files it away (it was just played, so it scores last).
        if shuffleMode == .smart, let leftUid, index + 1 < queue.count, queue[index + 1].uid == leftUid {
            setUserNext(index + 1)
        }
        noteTransition(.user)
        persistSession(positionMs: 0)
        if jumpInSameFile(backend: "album-skip") { return }
        startPlayCurrent()
    }

    // MARK: - Repeat & shuffle (Now Playing deck / widget / lock-screen)

    /// Cycle the whole-session repeat mode off → all → one → off (the Now Playing / widget repeat
    /// button). Sticky across runs; persisted; mirrored to the lock-screen / CarPlay card.
    func cycleRepeatMode() { setRepeatMode(repeatMode.next) }

    /// Set the whole-session repeat mode explicitly (the lock-screen / CarPlay changeRepeatMode
    /// command routes here). No-op when unchanged. Safe while idle/held — the mode simply rides
    /// the next run; only a running set persists it.
    ///
    /// Ignored while a Pocket Wheel run owns the sequencer (`isRepeatForcedOff`): the run's
    /// repeat is off by contract, the glyph shows off, and the listener's sticky mode must ride
    /// through the run untouched. The lock-screen card is re-asserted to off so a remote change
    /// there doesn't leave it showing a mode the run won't obey.
    func setRepeatMode(_ mode: RepeatMode) {
        if isRepeatForcedOff {
            player.setRemoteRepeatMode(.off)
            return
        }
        guard mode != repeatMode else { return }
        repeatMode = mode
        player.setRemoteRepeatMode(mode)
        persistSession()
    }

    /// Toggle live shuffle of the upcoming tail (the widget / lock-screen boolean shuffle surfaces):
    /// off ⇄ the sticky mode (`stickyShuffleMode`, Settings' last-chosen).
    func toggleShuffle() { setShuffle(!shuffleEnabled) }

    /// Whether SMART shuffle can be chosen right now: a running set that isn't a Pocket Wheel run
    /// (a run is exactly 100 derived songs — plain shuffle only, like repeat).
    var smartShuffleAvailable: Bool { isRunning && !isRepeatForcedOff }

    private func isRepeatForcedOffFor(_ sourceId: String?) -> Bool {
        sourceId?.hasPrefix(PocketWheelIds.runTagPrefix) == true
    }

    /// The Now Playing / CarPlay / tvOS shuffle button: off → shuffle → smart → off.
    func cycleShuffleMode() { setShuffleMode(shuffleMode.next(smartAvailable: smartShuffleAvailable)) }

    /// Enable/disable live shuffle of the UPCOMING tail (`queue[(index+1)...]`) as a BOOLEAN — the
    /// lock-screen / CarPlay changeShuffleMode command and the widget route here. ON means the
    /// sticky mode (smart only when available); OFF restores the pre-shuffle order.
    /// `smartOK: false` (a Remote mirror) always means the plain shuffle.
    func setShuffle(_ on: Bool, smartOK: Bool = true) {
        guard on != shuffleEnabled else { return }
        var m: ShuffleMode = .off
        if on {
            m = smartOK ? stickyShuffleMode() : .shuffle
            if m == .off { m = .shuffle }
        }
        setShuffleMode(m)
    }

    /// Set the live shuffle mode explicitly. `.shuffle` permutes the tail (remembering the
    /// pre-shuffle order the first time); `.smart` does that instantly, then plans the tail
    /// (spacing / flow / freshness / session / recs) off-main; `.off` restores the captured order
    /// and drops any not-yet-played recommendation. Never touches `queue[index]` or the played
    /// head — the same contract every live-queue edit honors.
    func setShuffleMode(_ requested: ShuffleMode) {
        var mode = requested
        if mode == .smart, !smartShuffleAvailable { mode = .shuffle }
        guard mode != shuffleMode else { return }
        let was = shuffleMode
        shuffleMode = mode
        cancelSmartReplan()
        switch mode {
        case .off:
            dropUnplayedSmartRecs()
            restoreUpcomingOrder()
        case .shuffle:
            dropUnplayedSmartRecs()
            if was == .off {
                if canonicalOrder == nil { canonicalOrder = queue.map(\.uid) }
                shuffleUpcomingTail()
            }
        case .smart:
            if was == .off {
                if canonicalOrder == nil { canonicalOrder = queue.map(\.uid) }
                shuffleUpcomingTail()
            }
            smartSalt = Self.randomSalt()
            scheduleSmartReplan(reason: "mode", debounce: 0)
        }
        onShuffleModeChosen?(mode)
        player.setRemoteShuffle(mode != .off)
        persistSession()
    }

    /// Permute the upcoming tail in place (never the current/played region).
    private func shuffleUpcomingTail() {
        guard isRunning, index + 1 < queue.count else { return }
        var tail = Array(queue[(index + 1)...])
        tail.shuffle()
        queue.replaceSubrange((index + 1)..., with: tail)
    }

    /// Restore the upcoming tail to its captured pre-shuffle relative order. Items added AFTER the
    /// shuffle (unknown to `canonicalOrder`) sort to the end, preserving their arrival order.
    private func restoreUpcomingOrder() {
        guard let canon = canonicalOrder, isRunning, index + 1 < queue.count else { return }
        let rank = Dictionary(canon.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var tail = Array(queue[(index + 1)...])
        tail.sort { (rank[$0.uid] ?? Int.max) < (rank[$1.uid] ?? Int.max) }
        queue.replaceSubrange((index + 1)..., with: tail)
    }

    /// Reshuffle the ENTIRE queue (used on a repeat-all wrap, where every item is upcoming again).
    private func reshuffleEntireQueue() {
        guard queue.count > 1 else { return }
        queue.shuffle()
    }

    // MARK: - Live queue edits (the Now Playing panel's Up-Next list)
    //
    // All three mutate ONLY the UPCOMING suffix — `queue[(index+1)...]`. Positions
    // ≤ `index` (the playing track + the played history) are never touched: the
    // end-of-track ownership guard (`handleEnded`) and the manual-jump adoption
    // (`adoptNowPlayingIfJumped`) both key off `queue[index]`, so disturbing it
    // would silently freeze auto-advance mid-set. `advance()` re-checks
    // `queue.count` fresh, so appends are picked up live; none of these restart
    // the current track or bump `CollectionsStore.nowPlayingRevision`.

    /// The not-yet-played tail of the queue (empty when idle or on the last track).
    /// An `ArraySlice` VIEW, not a copy: consumers window it (`prefix`) or read
    /// `count`/`isEmpty`, and materializing a 26k-track tail per read was the dominant
    /// main-thread cost after starting a huge set (the Now Playing panel alone read this
    /// three times per body pass — ~12 MB of array copies behind the push animation).
    /// NOTE for subscripters: a slice keeps the parent's indices — iterate/prefix it,
    /// never index it from 0.
    var upcoming: ArraySlice<Item> {
        guard isRunning, index + 1 < queue.count else { return [] }
        return queue[(index + 1)...]
    }

    /// The already-played head of the queue (`queue[0..<index]`, oldest first) — the
    /// "previously played" list behind the Now Playing panel's history toggle. Pure
    /// projection: played rows stay in the queue (`advanceToNext` only moves the index)
    /// and ride every durable-session snapshot, so a restored run keeps its history.
    var played: [Item] {
        guard isRunning, index > 0 else { return [] }
        return Array(queue[..<min(index, queue.count)])
    }

    /// The uid of the upcoming row at 0-based OFFSET (0 = the track right after the current
    /// one) — the positional→identity bridge for the panel's `.onDelete`. Exists because
    /// `upcoming` is a parent-indexed slice: subscripting it with a row offset reads the
    /// wrong element (or traps below `startIndex`), which is exactly how the full-suite
    /// crash after the slice change surfaced. nil for out-of-tail offsets (a stale render).
    func upcomingUid(atOffset offset: Int) -> UUID? {
        guard isRunning, offset >= 0 else { return nil }
        let i = index + 1 + offset
        guard i < queue.count else { return nil }
        return queue[i].uid
    }

    /// Reorder within the upcoming tail (`.onMove` shape; offsets are relative to
    /// `upcoming`, i.e. 0 = the track right after the current one). Offsets are
    /// CLAMPED to the live tail: the panel's drag ends against a render-time
    /// snapshot, and a track ending mid-drag shrinks the tail underneath it —
    /// `move(fromOffsets:toOffset:)` would trap on a stale past-the-end toOffset.
    func moveUpcoming(fromOffsets: IndexSet, toOffset: Int) {
        guard isRunning, index + 1 < queue.count else { return }
        var tail = Array(queue[(index + 1)...])
        let src = IndexSet(fromOffsets.filter(tail.indices.contains))
        guard !src.isEmpty else { return }
        for i in src { tail[i].plan?.pinned = true }   // the Pocket Wheel's re-plan never moves it
        tail.move(fromOffsets: src, toOffset: max(0, min(toOffset, tail.count)))
        // DJ Mode: a row dragged to the TOP of Up Next is the listener's next-up pick (sacred);
        // anywhere else it is planner material.
        let toTop = max(0, min(toOffset, tail.count)) == 0
        queue.replaceSubrange((index + 1)..., with: tail)
        setUserNext(toTop ? index + 1 : nil, keepingCurrentPick: !toTop)   // a drag elsewhere keeps the pick
        persistSession()
    }

    /// Remove tracks from the upcoming tail by row IDENTITY (`Item.uid`), not by
    /// position: a ✕ tap races playback by design (the queue can advance between
    /// render and delivery), and a stale positional offset would silently delete
    /// whatever shifted into that slot. Unknown uids are ignored; only rows
    /// STRICTLY after the current track are eligible.
    func removeUpcoming(uids: Set<UUID>) {
        guard isRunning, index + 1 < queue.count, !uids.isEmpty else { return }
        var tail = Array(queue[(index + 1)...])
        tail.removeAll { uids.contains($0.uid) }
        queue.replaceSubrange((index + 1)..., with: tail)
        setUserNext(nil, keepingCurrentPick: true)   // the row that slid into next wasn't chosen
        persistSession()
    }

    // MARK: Pocket Wheel re-plan (§4.4)

    /// A run row a re-plan may consider, with the facts the planner needs.
    struct ReplaceableRow: Equatable {
        var uid: UUID
        var songId: String
        var slot: Int
        var collectionId: String?
        /// A rip is in flight for it: only an instant/on-device replacement may take its place.
        var requiresInstant: Bool
        var prevSongId: String?
        var nextSongId: String?
    }

    /// Seconds of the current track that must remain for `queue[index + 1]` to be replaceable.
    static let replaceNextMinRunwaySeconds: Double = 30

    /// May the row at absolute position `i` be replaced RIGHT NOW? (§4.4 protection table.)
    private func isReplaceablePosition(_ i: Int) -> Bool {
        guard isRunning, i > index, i < queue.count else { return false }      // never the playing / played rows
        guard let plan = queue[i].plan, !plan.pinned else { return false }    // manual + moved rows are the listener's
        if i == index + 1 {
            guard let dur = currentDurationMs() else { return false }
            let remaining = Double(dur - sessionPositionMs()) / 1000
            if remaining < Self.replaceNextMinRunwaySeconds { return false }
        }
        return true
    }

    private func ripInFlight(_ it: Item) -> Bool {
        ripWindow.requested.contains(it.id) || ripWindow.requested.contains(it.resolveId)
    }

    /// The upcoming rows of run `runId` a re-plan may touch NOW (re-checked again at apply time).
    func replaceableUpcomingRows(runId: UUID) -> [ReplaceableRow] {
        guard isRunning, index + 1 < queue.count else { return [] }
        return (index + 1..<queue.count).compactMap { i in
            guard isReplaceablePosition(i), let plan = queue[i].plan, plan.runId == runId else { return nil }
            return ReplaceableRow(uid: queue[i].uid, songId: queue[i].id, slot: plan.slot, collectionId: plan.collectionId,
                                  requiresInstant: ripInFlight(queue[i]),
                                  prevSongId: queue[i - 1].id, nextSongId: i + 1 < queue.count ? queue[i + 1].id : nil)
        }
    }

    /// Swap / drop upcoming rows by IDENTITY (`Item.uid`, the `removeUpcoming` discipline). The
    /// protection rules are evaluated HERE, at apply time, because the queue may have advanced
    /// since the re-plan was computed: the playing row is never touched, the next row only with
    /// ≥ 30 s of runway, manual (`plan == nil`) and moved (`pinned`) rows never, and a row whose
    /// rip is in flight only by a replacement that starts instantly (an in-flight capture is never
    /// traded for another). A replacement takes the replaced row's place in `canonicalOrder`, so
    /// shuffle-off ordering stays coherent. Touching the prefetch window re-runs the prefetch.
    /// Returns how many rows changed. Stale uids are ignored.
    @discardableResult
    func replaceUpcoming(_ replacements: [UUID: Item], removing: Set<UUID>) -> Int {
        var replacements = replacements
        if let keep = blackOnlyKeepPredicate(sourceSetlistId: sourceSetlistId) {
            replacements = replacements.filter { keep($0.value.id) }   // a non-black swap-in is not taken
        }
        guard isRunning, index + 1 < queue.count, !(replacements.isEmpty && removing.isEmpty) else { return 0 }
        var next = queue
        var changed = 0
        var touchedPrefetch = false
        var dropped: [Int] = []
        for i in (index + 1)..<next.count {
            let row = next[i]
            if let raw = replacements[row.uid] {
                guard isReplaceablePosition(i) else { continue }
                // The same edition policy every queued row gets at play() (clean-only / prefer-explicit).
                let rep = stampEditions([raw], sourceSetlistId: sourceSetlistId).first ?? raw
                if ripInFlight(row), !(rowOnDevice(rep) || rowStartsInstantly(rep)) { continue }
                next[i] = rep
                if let c = canonicalOrder, let k = c.firstIndex(of: row.uid) { canonicalOrder![k] = rep.uid }
                changed += 1
                if i <= index + Self.prefetchAhead { touchedPrefetch = true }
            } else if removing.contains(row.uid) {
                guard isReplaceablePosition(i) else { continue }
                dropped.append(i)
                changed += 1
                if i <= index + Self.prefetchAhead { touchedPrefetch = true }
            }
        }
        guard changed > 0 else { return 0 }
        for i in dropped.reversed() { next.remove(at: i) }
        queue = next
        if touchedPrefetch { prefetchUpcoming() }
        persistSession()
        return changed
    }

    /// Append a Pocket Wheel run's top-up rows: edition-stamped exactly like the rows `play()`
    /// stamped, then appended (the run already checked it still owns the sequencer).
    func appendRunRows(_ items: [Item]) {
        guard isRunning, !items.isEmpty else { return }
        // (A run's own rows — the DJ selector may order them like any planned row.)
        appendToQueue(stampEditions(items, sourceSetlistId: sourceSetlistId), listenerPlaced: false)
    }

    /// Append tracks to the end of the running queue (the panel's add-search).
    /// No-op when idle: a stopped set has already torn down (`stop()` cleared the
    /// queue) — resurrecting it is a fresh `play(...)`, the caller's call.
    func appendToQueue(_ items: [Item]) { appendToQueue(stampListenerRows(items), listenerPlaced: true) }

    /// Listener-added rows (Add, Play Next, insert, Play Now) in a CLEAN-ONLY run get the same lock as the
    /// run's own rows, so the global preference can never swap in the explicit cut. A row whose song exists
    /// only as explicit (`CleanOnly.isSkipped`) is left as it was: it keeps today's behaviour. Outside a
    /// clean-only run nothing changes.
    func stampListenerRows(_ items: [Item], cleanRule: Bool? = nil) -> [Item] {
        guard cleanRule ?? cleanOnlyActive(sourceSetlistId: sourceSetlistId) else { return items }
        let inputs = editionStampInputs?()
        return Self.lockListenerRows(items, songsById: inputs?.songsById ?? [:],
                                     preferExplicitRaw: inputs?.preferExplicitRaw)
    }

    /// THE decision for listener adds of a song that exists only as explicit (no clean cut) inside a clean-only
    /// run. true (today's behaviour): such a row is left unlocked and plays the explicit cut. false: it is locked
    /// like every other row, so it plays nothing. Open question for Levi.
    nonisolated static let explicitOnlyListenerAddsStayExplicit = true

    /// Pure core of `stampListenerRows`: the clean-only stamp applied to each listener-added row.
    nonisolated static func lockListenerRows(_ items: [Item], songsById: [String: IndexSong],
                                             preferExplicitRaw: Bool?) -> [Item] {
        items.map { it in
            if explicitOnlyListenerAddsStayExplicit, it.variant == nil, CleanOnly.isSkipped(songsById[it.id]) {
                return it
            }
            return stampEditionsPure([it], cleanOnly: true, songsById: songsById,
                                     preferExplicitRaw: preferExplicitRaw)[0]
        }
    }

    private func appendToQueue(_ items: [Item], listenerPlaced: Bool) {
        let items = keepSessionPlayable(items)
        guard isRunning, !items.isEmpty else { return }
        // Added at the END: planner material (DJ Mode may re-order it) — only the next-up slot is
        // held. (`listenerPlaced` stays for the call sites' intent.)
        _ = listenerPlaced
        queue.append(contentsOf: items)
        persistSession()
    }

    /// Insert tracks right AFTER the current one ("Add next"). The current slot
    /// (`queue[index]`) is untouched — the insert only shifts the tail.
    func insertNextInQueue(_ items: [Item]) {
        let items = keepSessionPlayable(stampListenerRows(items))
        guard isRunning, !items.isEmpty else { return }
        queue.insert(contentsOf: items, at: min(index + 1, queue.count))
        setUserNext(index + 1)                       // Play Next: the first of them is the pick
        persistSession()
    }

    /// Insert tracks immediately before an existing upcoming row (by identity) — the Now
    /// Playing expanded view's drop target when a "previously played" row is dragged onto
    /// a specific Up Next slot. An unknown/played anchor (the tail shifted underneath a
    /// slow drag) falls back to appending at the end, same as any other stale-uid Up Next op.
    func insertInQueue(_ items: [Item], before uid: UUID) {
        let items = keepSessionPlayable(stampListenerRows(items))
        guard isRunning, !items.isEmpty else { return }
        guard index + 1 < queue.count,
              let pos = queue[(index + 1)...].firstIndex(where: { $0.uid == uid }) else {
            appendToQueue(items)
            return
        }
        queue.insert(contentsOf: items, at: pos)
        // Dropped into the next-up slot → the listener's pick; mid-queue → planner material.
        setUserNext(pos == index + 1 ? pos : nil, keepingCurrentPick: pos != index + 1)
        persistSession()
    }

    /// Insert tracks at a RANDOM slot in the upcoming tail (Jukebox Hero's "Surprise
    /// Slot"): anywhere from right after the current track to the very end, uniformly.
    /// Same contract as the other live edits — only the tail moves, never `queue[index]`.
    /// The slot is injectable so tests pin it; production uses the full-range default.
    func insertRandomInQueue(_ items: [Item],
                             slot: (ClosedRange<Int>) -> Int = { Int.random(in: $0) }) {
        let items = keepSessionPlayable(stampListenerRows(items))
        guard isRunning, !items.isEmpty else { return }
        // DJ Mode holds the listener's next-up pick: a random request never lands ahead of it.
        // (DJ off: no hold — the Surprise Slot keeps its full right-after-current range.)
        let pickHeld = djMode.enabled && index + 1 < queue.count && queue[index + 1].djUserNext
        let lo = min(index + (pickHeld ? 2 : 1), queue.count)
        let at = slot(lo...queue.count)
        queue.insert(contentsOf: items, at: at)
        // A request that lands NEXT is held there; a mid-queue one the DJ may re-order.
        setUserNext(at == index + 1 ? at : nil, keepingCurrentPick: at != index + 1)
        persistSession()
    }

    /// Bump an upcoming row (by identity) to right after the current track
    /// ("Play next"). Unknown/played uids are ignored.
    func moveUpcomingNext(uid: UUID) {
        guard isRunning, index + 1 < queue.count,
              let pos = queue[(index + 1)...].firstIndex(where: { $0.uid == uid }) else { return }
        var item = queue.remove(at: pos)
        item.plan?.pinned = true
        queue.insert(item, at: index + 1)
        setUserNext(index + 1)                       // "Play next": the listener's pick
        persistSession()
    }

    /// Send an upcoming row (by identity) to the END of the queue ("Move to end").
    func moveUpcomingToEnd(uid: UUID) {
        guard isRunning, index + 1 < queue.count,
              let pos = queue[(index + 1)...].firstIndex(where: { $0.uid == uid }) else { return }
        var item = queue.remove(at: pos)
        item.plan?.pinned = true
        queue.append(item)
        setUserNext(nil, keepingCurrentPick: true)   // sent to the end: planner material
        persistSession()
    }

    /// Up Next "Play now": the tapped row plays right away and the rows that were ahead of it stay
    /// queued after it, in order. The row moves to `index + 1` and is then jumped to. A refused
    /// target is checked BEFORE the move, so the order is left alone. Unknown/played uid: no-op.
    func playUpcomingNow(uid: UUID) {
        guard isRunning, index + 1 < queue.count,
              let pos = queue[(index + 1)...].firstIndex(where: { $0.uid == uid }) else { return }
        guard !navRefuses(target: pos) else { return }
        // A Remote controller has no queue of its own: the session moves the row, then jumps.
        if redirectedToRemote(.playUpcomingNow(uid)) { return }
        if pos != index + 1 {
            var rows = queue
            var item = rows.remove(at: pos)
            item.plan?.pinned = true                 // the listener's choice: a re-plan never moves it
            rows.insert(item, at: index + 1)
            queue = rows
        }
        // No `setUserNext`: a mark on the tapped row would stay behind on a current row, and an
        // earlier "next" pick is next again once the jump lands.
        jumpToUpcoming(uid: uid)
    }

    /// Shift playback to an upcoming row (by identity) — an Up-Next "Jump to Here". Moves the
    /// index straight onto EXACTLY the tapped row (uid, not songId — a song can repeat in a
    /// set) and starts it through the SAME play-current path a skip uses, so source routing
    /// (burned file vs stream vs Apple Music), history recording, and the system card all
    /// behave identically to a normal ⏭. `playCurrent(fresh:)` arms the row's repeat count +
    /// end boundary. Rows jumped over simply land in the played region (`queue[0..<index]`)
    /// — NOT recorded as played (history records on track start). An unknown/played uid is a
    /// safe no-op: the tap races playback by design (the queue can shift underneath it).
    func jumpToUpcoming(uid: UUID) {
        guard isRunning, index + 1 < queue.count,
              let pos = queue[(index + 1)...].firstIndex(where: { $0.uid == uid }) else { return }
        guard !navRefuses(target: pos) else { return }
        if redirectedToRemote(.jump(uid)) { return }
        clearSingleIfActive()   // a jump that is accepted ends a single (1c-i)
        DiagLog.shared.telemetry("action", "jump to upcoming \(queue[pos].title)")
        // Jumping onto ANOTHER OCCURRENCE of the same song is a restart, not a skip of it.
        if !isRestartOfCurrent(queue[pos].id) { noteAdvanceAway() }
        noteUserTransport()
        exitHoldIfNeeded()
        waitingForLive = false
        index = pos
        noteTransition(.user)
        persistSession(positionMs: 0)
        tapStartPending = true
        player.noteListenerIntent(true)
        startPlayCurrent()
    }

    /// "PLAY NOW" — start `item` immediately, interrupting whatever is playing, and let the queue
    /// carry on from where it was afterwards.
    ///
    /// Deliberately DISTINCT from `jumpToPlayed` (which is "Rewind to here"). Play-now does not move
    /// the needle backwards: it splices a FRESH copy of the track in right after the current row and
    /// steps onto it, so the interrupted track stays in the played region and the tail that was
    /// coming up is untouched. Rewinding, by contrast, replays everything from the chosen point
    /// forward. Both are offered on a played row because they answer different questions — "play
    /// that again right now" vs "take me back to there".
    ///
    /// The caller passes a fresh `Item` (a new uid): reusing the tapped row's would put a duplicate
    /// per-instance identity in the queue, which the uid-keyed live-queue edits rely on being unique.
    func playNow(_ raw: Item) {
        singleFailure = nil                 // the listener's next start clears the last single's failure
        callerSetSongId = nil
        guard isRunning else { return }
        // np-filters W2: a Previously Played tap the running queue's chips refuse is left out with its notice; the
        // current song keeps playing (no cut, no splice).
        if let notice = playedRefusalNotice(raw.id) { postBlackOnlyNotice(notice); return }
        // Stamped before a Backseat redirect, so the clean-only lock travels on the wire.
        let item = stampListenerRows([raw]).first ?? raw
        if redirectedToRemote(.playNow(item)) { return }
        clearSingleIfActive()   // an accepted play-now ends a single (1c-i)
        // Play-now of the SONG ALREADY PLAYING = "hear it from the top" — a restart the user
        // actively chose, never a skip verdict against the exact song they asked for again.
        if !isRestartOfCurrent(item.id) { noteAdvanceAway() }
        noteUserTransport()
        exitHoldIfNeeded()
        waitingForLive = false
        let at = min(index + 1, queue.count)
        queue.insert(item, at: at)
        index = at
        noteTransition(.user)
        persistSession(positionMs: 0)
        tapStartPending = true             // "Play Now" on one row is a specific-row tap
        player.noteListenerIntent(true)
        // `fresh: true` (the default) is LOAD-BEARING here, not incidental: the index moved to a
        // different track, and `fresh` is what tears down an F4 Now Playing mix engagement. Passing
        // false left the DSP rendering the INTERRUPTED track while the AVPlayer started this one —
        // two songs at once, breaking the one-audio-owner rule — and left `dsp.onReachedEnd` armed,
        // so the old track's end fired an advance that skipped the very track the user asked to
        // play now. `adoptNowPlayingIfJumped`'s double-audio guard can't rescue it either: it
        // early-returns because the index already points at the row now-playing publishes.
        // (The other `fresh: false` callers all stay on the SAME row, which is why they're safe.)
        // fresh also arms the repeat counter from `queue[index]` — which IS this item, so nothing
        // needs arming by hand.
        startPlayCurrent()
    }

    /// Shift playback BACK onto a played row (by identity) — "Rewind to here".
    /// `jumpToUpcoming` mirrored at the head: the needle lands exactly on the tapped row and
    /// the rows between it and the old current return to the upcoming tail (the same region a
    /// repeated ⏮ walks, one tap). Unknown/current/upcoming uids are a safe no-op — the tap
    /// races playback by design.
    func jumpToPlayed(uid: UUID) {
        guard isRunning, index > 0,
              let pos = queue[..<min(index, queue.count)].firstIndex(where: { $0.uid == uid }) else { return }
        guard !navRefuses(target: pos) else { return }
        if redirectedToRemote(.jump(uid)) { return }
        clearSingleIfActive()   // an accepted rewind ends a single (1c-i)
        // Rewinding onto an EARLIER OCCURRENCE of the same song is a restart, not a skip of it.
        if !isRestartOfCurrent(queue[pos].id) { noteAdvanceAway() }
        noteUserTransport()
        exitHoldIfNeeded()
        waitingForLive = false
        index = pos
        noteTransition(.user)
        persistSession(positionMs: 0)
        tapStartPending = true
        player.noteListenerIntent(true)
        startPlayCurrent()
    }

    // MARK: - F4 Mix mini-panel (AVPlayer ↔ NowPlayingDSP hand-off)

    /// Whether the CURRENT track can be mixed — i.e. the actual playing source is a LOCAL file (a
    /// burned or studio track), not Apple Music, not a live stream, not a rip STREAM of an also-burned
    /// song. Keyed off `RipsStore.nowPlaying.url` being a file URL (the source the player ACTUALLY
    /// loaded), so a stream never offers mix even when a burned copy also exists. The Mix-tab exclusion
    /// (one DSP surface at a time) is applied by the caller via `mixAvailable(mixActive:)`.
    var currentTrackMixable: Bool {
        guard isRunning, !isSingleActive, index < queue.count, !isHeldForResume else { return false }
        // Phase 4: an APPLE MUSIC row is mixable once its local copy exists (Mix Mode on) — the
        // first touch cuts over at MusicKit's position (`handOffFromAppleMusic`, Q1).
        if coordinator.activeBackend == .appleMusic { return appleMusicHandOffReady }
        guard !player.isLive else { return false }
        guard let np = rips.nowPlaying, queue[index].matches(np.songId), !np.live else { return false }
        // Phase 3: the DSP is playing this row from its growing buffer file…
        if mixEngaged, growingUid == queue[index].uid { return true }
        // …or the row streams from its presigned URL and the buffer lane's copy covers the
        // playhead: the first touch moves it onto the growing file (`engageGrowingFromStream`).
        guard np.url.isFileURL else {
            _ = prefetchRevision                 // re-read when the buffer's reach flips (below)
            return growingTouchCovers(queue[index], np)
        }
        // A local file is playing (burned OR studio). Studio ids have no BurnStore file but ARE local.
        // The burn lookup walks the row's EDITION ladder (a substituted row's file lives under the
        // variant id, a legacy burn under the base) even though `np.songId` is the base — the same
        // split `playCurrent` resolves through.
        return StudioFactory.isStudioId(np.songId) || hasDeviceFile(queue[index])
            || prefetchedCutFile?(playedResolveId(queue[index])) == np.url   // Stem Lock: a prefetched cut
    }

    /// The full F4 eligibility gate: mixable current track AND no active Mix-tab session (mutually
    /// exclusive — one DSP surface). The view passes `mix.isRunning || mix.autoMixing` for `mixActive`.
    func mixAvailable(mixActive: Bool) -> Bool { currentTrackMixable && !mixActive }

    /// FIRST touch of a mix control: swap the current track's audio off the `AVPlayer` into
    /// `NowPlayingDSP` AT the current position, and publish the DSP's card through `PlayerEngine`'s
    /// external-source path so the lock-screen/CarPlay card keeps exactly ONE writer (the same
    /// mechanism the Apple Music hand-off uses). Idempotent — a no-op once engaged, or when the track
    /// isn't mixable / the DSP isn't wired. A brief, possibly-audible transition is accepted.
    func engageMix() { engageMix(atSeconds: nil, play: nil) }

    /// `engageMix` with the position + play state stated by the caller instead of read off the
    /// AVPlayer — the Stem Lock engages in the SAME turn the AVPlayer was handed the new track,
    /// before its clock (or a resume seek) has moved and before it reports playing.
    private func engageMix(atSeconds at: Double?, play: Bool?, carryingStems: Bool = false) {
        performanceSettle()
        guard isRunning, !isSingleActive, index < queue.count, !mixEngaged, let dsp, currentTrackMixable else { return }
        // Phase 4: the row plays from APPLE MUSIC and its local copy exists — the touch cuts over.
        if coordinator.activeBackend == .appleMusic { handOffFromAppleMusic(); return }
        guard let np = rips.nowPlaying else { return }
        // Phase 3: a PRESIGNED stream whose buffer covers the playhead moves onto the growing file.
        if !np.url.isFileURL { engageGrowingFromStream(np, atSeconds: at, play: play); return }
        let it = queue[index]
        let startSec = Double(np.startMs ?? 0) / 1000
        let atSeconds = at ?? max(0, player.currentTime - startSec)   // AVPlayer clock is absolute-in-file
        let wasPlaying = play ?? player.isPlaying
        dsp.onReachedEnd = { [weak self] in self?.handleDSPEnded() }
        // 1) Open the file WITHOUT sounding yet (`play: false`) so `dsp.duration` is known — the
        //    AVPlayer is still the only voice at this instant, so no double-audio. This must precede
        //    the card publish so a per-song local track whose catalog `lengthMs` is nil still gets a
        //    real card duration (the DSP slice length) instead of a 0-length card with no scrubber.
        // A carried mute / gain must be there from the first sample: come up ON the stems when
        // they're on the device (the full song would sound the muted part until the cross).
        var stemParts: Set<String>?
        if carryingStems, !stemLock.muted.isEmpty || stemLock.volumes.values.contains(where: { $0 < 0.999 }) {
            dsp.applyCarriedStemControls(muted: Set(stemLock.muted), volumes: stemLock.volumes)
            stemParts = Set(stemLock.enabledParts)
        }
        dsp.engage(url: np.url, startMs: np.startMs, lengthMs: sliceLengthMs(it, startMs: np.startMs),
                   atSeconds: atSeconds, songId: it.id, play: false, stemKey: it.stemKey, startOnStems: stemParts)
        // The DSP REFUSED the file (AVAudioFile can't open it — it picks its decoder by extension;
        // a corrupt / mislabelled burn; an empty slice): the AVPlayer keeps the track. Idling it
        // below anyway left a "playing" card over dead air for the whole track (every FX Lock
        // track start reaches here, not just a touch).
        guard dsp.isEngaged, dsp.loadedSongId == it.id else {
            NPLog.trace("setlist ENGAGE mix REFUSED by the DSP id=\(it.id) — stays on the AVPlayer")
            DiagLog.shared.log("playback", "npmix engage refused song=\(it.id) (DSP can't open the file) — AVPlayer keeps it")
            return
        }
        // 2) Idle the AVPlayer + claim the card (beginExternalNowPlaying pauses it + replaces its item),
        //    now with the correct duration in hand — single card writer preserved.
        //    (The card's cursor moves at the DSP's tempo, and its scrubber drives the DSP.)
        publishDSPCard(it, dsp)
        // 3) Only now that the AVPlayer is idle, start the DSP audio if we were playing — so exactly one
        //    engine ever sounds during the swap — and re-publish the card from the DSP's live state
        //    at once (it was published paused a moment ago, before the DSP sounded).
        if wasPlaying { dsp.resume() }
        player.refreshExternalNowPlaying()
        mixEngaged = true
        NPLog.trace("setlist ENGAGE mix → DSP id=\(it.id) at=\(Int(atSeconds))s playing=\(wasPlaying)")
        persistSession()
    }

    // MARK: - Scratch FX (the Now Playing platter — docs/design/scratch-fx.md)

    /// A transient caption when a scratch is declined ("Scratch needs a downloaded copy…").
    private(set) var scratchNotice: String?
    @ObservationIgnored private var scratchNoticeTask: Task<Void, Never>?
    static let scratchNeedsLocalNotice = "Scratch needs a downloaded copy — turn on Mix Mode"
    static let scratchStemsNotice = "Scratch plays the full mix — un-mute the stems first"

    /// A scratch is in progress on the Now Playing DSP (the platter stops its spin).
    var isScratching: Bool { dsp?.isScratching ?? false }

    private func declineScratch(_ reason: String) {
        DiagLog.shared.log("scratch", "declined \(reason)")
        // Not a "needs a downloaded copy" case: a touch that can't take the record (mid-release at a window edge) or an engine that
        // wouldn't start says nothing misleading — the gesture is just inert.
        guard reason != "already-scratching", reason != "engine" else { return }
        scratchNotice = reason == "stems-muted" ? Self.scratchStemsNotice : Self.scratchNeedsLocalNotice
        scratchNoticeTask?.cancel()
        scratchNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.scratchNotice = nil
        }
    }

    /// Touch-down on the platter. The first scratch IS a mix touch: it hands the track off to the
    /// DSP (`engageMix`) exactly like the panel's first control. Returns false — gesture inert — when
    /// the row can't be scratched (Apple Music / a stream that isn't hand-off ready, a Mix-tab
    /// session, a Backseat controller, a held row).
    func beginScratch(mixActive: Bool) -> Bool {
        guard isRunning, index < queue.count, let dsp else { return false }
        if redirectedToRemote(.localStart) { DiagLog.shared.log("scratch", "declined remote-controller"); return false }
        guard mixAvailable(mixActive: mixActive) else { declineScratch(mixActive ? "mix-session" : "not-mixable"); return false }
        if !mixEngaged { engageMix() }
        guard mixEngaged else { declineScratch("engage-refused"); return false }
        guard dsp.beginScratch() else {
            declineScratch(dsp.lastScratchDecline ?? "dsp-declined")
            return false
        }
        player.refreshExternalNowPlaying()
        return true
    }

    func scratchMove(deltaSeconds: Double) { dsp?.scratchMove(deltaSeconds: deltaSeconds) }

    func endScratch() {
        guard let dsp, dsp.isScratching else { return }
        dsp.endScratch()
        player.refreshExternalNowPlaying()
    }

    /// The DSP's slice reached its natural end (while it owns the audio) — mirror `handleEnded`: honor
    /// the per-track repeat count, else advance. Either way the DSP is torn down first so the next
    /// track (or the repeat) plays cleanly through the AVPlayer.
    private func handleDSPEnded() {
        guard mixEngaged, isRunning, index < queue.count else { return }
        performanceEndingOnDSP = true        // cleared on every exit, after the track change has been recorded
        defer { performanceEndingOnDSP = false }
        endMixEngagement()
        // Repeat-ONE: replay the current track from the top (through the AVPlayer) instead of
        // advancing. Only on a NATURAL end — an explicit ⏭ goes through `advanceToNext`.
        // A NATURAL end, tagged exactly like `handleEnded`'s (a Remote session reads the cause:
        // `.autoSkip` here once marked a song that played in full as "can't play here").
        if effectiveRepeatMode == .one {
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: true)
            return
        }
        if currentPlaysRemaining > 1 {
            currentPlaysRemaining -= 1
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: false)   // reloads the AVPlayer for the repeat
            return
        }
        naturalEndAdvance = true
        advanceToNext()
    }

    /// Tear down the DSP hand-off WITHOUT reloading (the caller — a track change / repeat / stop — then
    /// loads the next source through the AVPlayer, which reclaims the card via `player.load`). Resets
    /// the ephemeral control state. A no-op when not engaged.
    private func endMixEngagement() {
        guard mixEngaged else { return }
        performanceSettle()
        dsp?.onReachedEnd = nil
        clearGrowingCallbacks(dsp)
        performanceTeardown = true
        dsp?.disengage()
        dsp?.resetControls()
        performanceTeardown = false
        mixEngaged = false
        growingUid = nil
        growingLeftStream = nil
        // FX LOCK: everything else reset (tempo / pitch / gain / stems) — the carried effects are
        // the control state the NEXT engage ramps in.
        stampFXLockIfIdle()
    }

    /// Observe the Mix-tab session seam; when it flips ACTIVE while the Now Playing mix panel is
    /// engaged, tear the DSP hand-off down (the panel hides in that state, so a still-rendering DSP
    /// would be a hidden second audio source alongside the Mix decks). Hands the current track's audio
    /// backend back to the idle AVPlayer via `endMixEngagement`. Self-re-arming one-shot tracking
    /// (mirrors `observeNowPlaying`), first armed by the `mixSessionActive` `didSet`. A no-op — so it
    /// never loops — when no seam is wired, nothing is engaged, or the session isn't active.
    @MainActor
    private func observeMixSessionForEngagement() {
        withObservationTracking {
            _ = mixSessionActive?()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeMixSessionForEngagement()
                if self.mixEngaged, self.mixSessionActive?() == true { self.endMixEngagement() }
                // DJ Mode waits with Mix Mode (np-dj-mode §1); the next track start resumes it.
                if self.djMode.enabled {
                    if self.mixSessionActive?() == true { self.djDropExit() }
                    DJMode.log("mix tab \(self.mixSessionActive?() == true ? "live — suspended" : "idle — resumes at the next track")")
                    self.prefetchRevision &+= 1
                }
                // Mix Mode is SUSPENDED while a Mix-tab session is live (its lane pauses) and
                // resumes on the next re-plan once it stops (np-mix-mode §4.5).
                if self.mixMode.enabled {
                    let live = self.mixSessionActive?() == true
                    NPMixMode.log("mix tab \(live ? "live — suspended" : "idle — resumed")")
                    self.prefetchRevision &+= 1
                    self.scheduleStemLockReplan()
                    // A current-row buffer that landed while suspended (a cancelled step that
                    // finished anyway) is never re-fetched — hand off onto it now.
                    if !live { self.handOffCurrentToLocal(reason: "mix-tab-idle") }
                } else if self.localLaneWanted {
                    self.scheduleStemLockReplan()     // the lock's next songs: paused with the Mix tab live, back after
                }
            }
        }
    }

    // MARK: - Stem Lock (carry the Now Playing stem set across tracks — see `StemLock`)

    /// The session's Stem Lock and the stem set it carries. Off by default; persisted in the
    /// durable session; cleared by a new session (`play`) and by `stop()`.
    private(set) var stemLock = StemLockState()
    /// The song (by row id) whose carried stems could not be brought up — drives the
    /// "unavailable" indicator. Cleared on every track start.
    private(set) var stemLockUnavailableSongId: String?
    /// The Now Playing download lane (`NowPlayingPrefetcher`): the Stem Lock's next-track songs
    /// + carried stems, and Mix Mode's current + upcoming rows (wired at app init; nil in tests
    /// that don't exercise it — the lock then only carries the stem state).
    @ObservationIgnored var prefetcher: NowPlayingPrefetcher? {
        didSet {
            prefetcher?.onStepFinished = { [weak self] step, ok in self?.prefetchStepFinished(step, ok) }
            prefetcher?.onNetworkChange = { [weak self] in self?.prefetchNetworkChanged() }
        }
    }
    /// SEAM: a COMPLETE whole-song stream file for an audio id that the burn ledger didn't adopt
    /// (an analog per-song cut) — wired to the shared `MixStreamLoader`. nil = none.
    @ObservationIgnored var prefetchedCutFile: ((String) -> URL?)?
    /// SEAM: can this audio id's whole song be fetched right now (ripped + server + network)?
    @ObservationIgnored var prefetchSongFetchable: ((String) -> Bool)?
    /// Compatibility names (one release — the lane was born as the Stem Lock's).
    var stemLockPrefetcher: NowPlayingPrefetcher? {
        get { prefetcher }
        set { prefetcher = newValue }
    }
    var stemLockStreamedFile: ((String) -> URL?)? {
        get { prefetchedCutFile }
        set { prefetchedCutFile = newValue }
    }
    var stemLockSongFetchable: ((String) -> Bool)? {
        get { prefetchSongFetchable }
        set { prefetchSongFetchable = newValue }
    }
    /// True while the lock itself drives the DSP (its stem calls must not read as user changes).
    @ObservationIgnored private var applyingStemLock = false
    /// When the lock asked the current track for its stems (the handover-timing line).
    @ObservationIgnored private var stemLockRequestedAt: (songId: String, at: Date)?
    @ObservationIgnored private var stemLockReplanQueued = false

    /// What the Now Playing surfaces show for the lock on the current track.
    var stemLockIndicator: StemLock.Indicator {
        guard stemLock.enabled else { return .off }
        // A single plays outside the mix engine, so the lock is idle until the set's row is back.
        guard stemLock.stemsOn, !isSingleActive, let id = currentSongId, !isHeldForResume else { return .idle }
        if stemLockUnavailableSongId == id { return .unavailable }
        guard mixEngaged, let dsp else { return .loading }        // the track is still starting
        if dsp.stemsOnAir { return .active }
        return dsp.stemsLoading ? .loading : .unavailable          // a request that dropped
    }

    /// Turn the session's Stem Lock on/off. ON captures the CURRENT track's stem state as the
    /// set to carry (stems off when the track isn't engaged); OFF forgets it — later tracks reset
    /// as before (the current track keeps whatever it is playing). No-op with no session.
    func setStemLock(_ on: Bool) {
        guard isRunning else { return }
        var st = StemLockState()
        if on {
            st.enabled = true
            captureStemLock(into: &st)
        }
        stemLock = st
        stemLockUnavailableSongId = nil
        if !on { prefetcher?.cancelAll(); if !fxLock.wantsFX { endLockWait() } }
        StemLock.log("lock \(on ? "ON" : "OFF") session=\(sessionId) song=\(currentSongId ?? "-")\(on ? " carry " + st.logSummary : "")")
        persistSession()
        scheduleStemLockReplan()
        applyDJSoundEnd()   // (the voice may be off now)
    }

    #if DEBUG
    /// Tests: stamp the carried Stem Lock state directly (the DSP capture can't run headless).
    func setStemLockForTesting(_ st: StemLockState) { stemLock = st }
    /// Tests: what a row's start does with the locks (an Apple Music start can't run headless).
    func applyLocksForTesting() { applyLocksOnTrackStart(resumeAtMs: nil, liveClock: true) }
    var lockIsWaitingForTesting: Bool { lockWaitUid != nil }
    #endif

    /// The current track's stem state (when the DSP owns it) into `st`.
    private func captureStemLock(into st: inout StemLockState) {
        guard mixEngaged, let dsp else { st.stemsOn = false; st.muted = []; st.volumes = [:]; return }
        // Stems a blend put there are not the listener's: locking them would keep them for good.
        st.stemsOn = dsp.stemMode && !dsp.djOwnsStems
        st.muted = dsp.mutedStems.sorted()
        st.volumes = dsp.stemVolumes
    }

    /// New session / stop: unlocked, nothing carried, nothing downloading for it.
    private func resetStemLock() {
        endLockWait()
        if stemLock.enabled { StemLock.log("lock cleared (session ended / new session)") }
        stemLock = StemLockState()
        stemLockUnavailableSongId = nil
        stemLockRequestedAt = nil
        prefetcher?.cancelAll()
    }

    /// The DSP's user-change + handover hooks (re-armed whenever the DSP seam is set).
    private func wireStemLockHooks() {
        dsp?.onUserStemChange = { [weak self] in self?.stemControlsChangedByUser() }
        dsp?.onUserEffectChange = { [weak self] in self?.effectControlsChangedByUser() }
        dsp?.onStemsOnAir = { [weak self] songId in self?.stemsWentOnAir(songId) }
        wireDJHooks()
    }

    /// The listener changed the stem state mid-track: that is what carries forward now.
    private func stemControlsChangedByUser() {
        guard stemLock.enabled, !applyingStemLock, mixEngaged, let dsp else { return }
        var st = stemLock
        captureStemLock(into: &st)
        guard st != stemLock else { return }
        stemLock = st
        // An unmuted part the partial set lacks becomes an ENABLED part: it must arrive first.
        if dsp.stemPartsRequired != nil { dsp.stemPartsRequired = Set(st.enabledParts) }
        if st.stemsOn, let id = currentSongId, stemLockUnavailableSongId == id, dsp.stemMode {
            stemLockUnavailableSongId = nil
        }
        StemLock.log("carry updated mid-track song=\(currentSongId ?? "-") \(st.logSummary)")
        persistSession()
        scheduleStemLockReplan()
    }

    private func stemsWentOnAir(_ songId: String) {
        guard stemLock.wantsStems, let req = stemLockRequestedAt, req.songId == songId else { return }
        stemLockRequestedAt = nil
        let ms = Int(Date().timeIntervalSince(req.at) * 1000)
        StemLock.log("handover song=\(songId) full mix → stems after \(ms)ms @\(String(format: "%.2f", dsp?.currentTime ?? 0))s")
    }

    /// A NEW track just started (the AVPlayer was handed its source this turn — or the stream /
    /// Apple Music resolve just landed). Locked with stems: hand it to the DSP on the full mix at
    /// once (zero dead air — it plays from its first sample) with the carried mutes/gains, and ask
    /// for the stems; the DSP's handover crosses over as soon as the ENABLED parts are buffered.
    /// A track that can't do stems keeps the full mix and flags the indicator; the lock stays.
    /// `liveClock`: the audio started earlier (an adopted row ▶) — engage at the AVPlayer's
    /// current position instead of the song's top / the resume offset.
    private func applyStemLockOnTrackStart(resumeAtMs: Int?, liveClock: Bool = false) {
        stemLockUnavailableSongId = nil
        stemLockRequestedAt = nil
        defer { scheduleStemLockReplan() }
        guard stemLock.enabled, isRunning, index < queue.count else { return }
        let it = queue[index]
        guard stemLock.stemsOn else {
            StemLock.log("carry song=\(it.id) stems=off → full mix")
            return
        }
        guard let dsp, mixSessionActive?() != true else {
            stemLockUnavailableSongId = it.id
            StemLock.log("carry song=\(it.id) \(stemLock.logSummary) → UNAVAILABLE (\(dsp == nil ? "no DSP" : "Mix tab live")) — full mix, lock kept")
            return
        }
        // Apple Music / a stream: the song plays its full mix until its local copy can take over.
        if !mixEngaged, !currentTrackMixable || coordinator.activeBackend == .appleMusic {
            if lockCanWait(it, stems: true) {
                beginLockWait(it)
                StemLock.log("carry song=\(it.id) \(stemLock.logSummary) → full mix first, waiting for its local copy")
            } else {
                stemLockUnavailableSongId = it.id
                StemLock.log("carry song=\(it.id) \(stemLock.logSummary) → UNAVAILABLE (not a local file) — full mix, lock kept")
            }
            return
        }
        if !mixEngaged {
            engageMix(atSeconds: liveClock ? nil : (resumeAtMs.map { Double($0) / 1000 } ?? 0),
                      play: !player.pausedByListener, carryingStems: !liveClock)
        }
        guard mixEngaged else {
            // A stream whose buffer isn't far enough yet is refused now and taken later; a local
            // FILE the DSP can't open never will be.
            if rips.nowPlaying?.url.isFileURL == false, lockCanWait(it, stems: true) {
                beginLockWait(it)
                StemLock.log("carry song=\(it.id) \(stemLock.logSummary) → full mix first, waiting for its local copy")
                return
            }
            stemLockUnavailableSongId = it.id
            StemLock.log("carry song=\(it.id) → UNAVAILABLE (DSP refused the file) — full mix, lock kept")
            return
        }
        applyingStemLock = true
        defer { applyingStemLock = false }
        dsp.applyCarriedStemControls(muted: Set(stemLock.muted), volumes: stemLock.volumes)
        dsp.stemPartsRequired = Set(stemLock.enabledParts)
        let t0 = Date()
        stemLockRequestedAt = (it.stemKey, t0)
        guard dsp.applyStemMode(true) else {
            stemLockRequestedAt = nil
            stemLockUnavailableSongId = it.id
            StemLock.log("carry song=\(it.id) \(stemLock.logSummary) → UNAVAILABLE (no stems) — full mix, lock kept")
            return
        }
        if dsp.stemsOnAir { stemLockRequestedAt = nil }   // came up on them: no handover to time
        let local = burns.stemPartsBurned(forSong: it.stemKey)
        StemLock.log("carry song=\(it.id) \(stemLock.logSummary) local=\(local.sorted().joined(separator: ",")) → \(dsp.stemsOnAir ? "on air" : "full mix first, stems loading")")
    }

    /// Every lock's track-start step, in order: the Stem Lock first (it may engage the DSP for its
    /// stems), then the FX Lock (engages it for effects when nothing did). Called at EVERY track
    /// start path, right after the new source was handed over (same turn).
    private func applyLocksOnTrackStart(resumeAtMs: Int?, liveClock: Bool = false) {
        let wasEngaged = mixEngaged
        endLockWait()      // the row (or its source) is new: any wait is for what played before
        // DJ Mode: a long silent opening is skipped, whichever lock engages the DSP first.
        let head = liveClock ? nil : djHeadStartMs(resumeAtMs: resumeAtMs)
        let resumeAtMs = head ?? resumeAtMs
        djStartRide(entrySeconds: Double(resumeAtMs ?? 0) / 1000)
        applyStemLockOnTrackStart(resumeAtMs: resumeAtMs, liveClock: liveClock)
        applyFXLockOnTrackStart(resumeAtMs: resumeAtMs, liveClock: liveClock)
        applyDJOnTrackStart(resumeAtMs: resumeAtMs, liveClock: liveClock)
        if let head, !wasEngaged, mixEngaged, index < queue.count { djLogOpeningSkipped(queue[index].id, to: Double(head) / 1000) }
        // The listener's next-up pick is PLAYING now — DJ Mode re-anchored on it above (if on);
        // its hold is spent at EVERY start, DJ Mode or not (a repeat-all lap, or DJ Mode turned
        // on later, must never find a played row still held).
        if index < queue.count, queue[index].djUserNext {
            djHandPickedUid = queue[index].uid
            queue[index].djUserNext = false
        }
        // A lock took a COMPLETE local file into the DSP at this start and it is playing: the DSP
        // renders at once, and the AVPlayer it idled never reports first audio — close the start
        // bookkeeping (dead-air meter, start window, stall episode) here, exactly as the Apple
        // Music hand-off does for a complete file. A growing file reports its own first audio.
        if !wasEngaged, mixEngaged, growingUid == nil, dsp?.isPlaying == true {
            DeadAirMeter.shared.trackStarting(backend: "dsp-lock")
            handleFirstAudio(source: "dsp-lock")
        }
    }

    /// A lock wants the current/next rows on a LOCAL file (the lane's per-song cut, a whole-song
    /// prefetch) — the DSP can only carry stems / effects on a file it owns.
    private var localLaneWanted: Bool { stemLock.wantsStems || fxLock.wantsFX }
    /// A lock carries something, so the PLAYING row is brought onto its local copy as well (whatever
    /// it plays from, Apple Music included): locking is the touch Levi's Q1 asks for. Works without
    /// Mix Mode (Apple TV has none). Off in the same cases as Mix Mode's buffering.
    private var lockBuffering: Bool {
        localLaneWanted && mixSessionActive?() != true && playbackMode() != .device
    }
    /// Rows may move to / start on local copies: Mix Mode buffering, or a lock that carries something.
    private var laneBuffering: Bool { mixModeBuffering || lockBuffering }

    // MARK: - Locks: the playing row waiting for its local copy

    /// The row a lock is waiting to take over: it plays on (Apple Music, or a stream) until its local
    /// copy can take the song at the playhead, then moves by itself (`takeOverForLocks`).
    @ObservationIgnored private var lockWaitUid: UUID?
    @ObservationIgnored private var lockWaitTask: Task<Void, Never>?
    /// Take-overs the DSP refused for this row, and when the next try is due.
    @ObservationIgnored private var lockWaitRefusals = 0
    @ObservationIgnored private var lockWaitNextTry = Date.distantPast
    nonisolated static let lockWaitPollNanos: UInt64 = 500_000_000
    nonisolated static let lockWaitMaxRefusals = 6

    /// Could `it` (the current row) still move onto a local copy during this play? `stems`: and does
    /// it have stems to bring up?
    private func lockCanWait(_ it: Item, stems: Bool) -> Bool {
        guard lockBuffering, dsp != nil, !player.isLive, coordinator.activeBackend != .youtube,
              lockWaitRefusals < Self.lockWaitMaxRefusals else { return false }
        let t = prefetchTrack(it, isCurrent: true)
        guard t.songLocal || t.songFetchable else { return false }
        if !t.songLocal, let pf = prefetcher,
           pf.songFailedRecently(t.audioId) || pf.songBlockedRecently(t.audioId) { return false }
        return !stems || burns.stemsBurned(forSong: it.stemKey) || t.stemsRemote || !t.stemsLocal.isEmpty
    }

    private func beginLockWait(_ it: Item) {
        guard lockWaitUid != it.uid else { return }
        endLockWait()
        lockWaitUid = it.uid
        lockWaitTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.lockWaitPollNanos)
                guard !Task.isCancelled, let self, self.lockWaitUid != nil else { return }
                self.takeOverForLocks(reason: "poll")
            }
        }
    }

    /// The playing row fell back to its plain stream: wait for its complete copy, or say it can't.
    private func resumeLockWait(_ it: Item) {
        guard localLaneWanted else { return }
        let stems = stemLock.wantsStems && lockCanWait(it, stems: true)
        if stemLock.wantsStems, !stems { stemLockUnavailableSongId = it.id }
        if stems || (fxLock.wantsFX && lockCanWait(it, stems: false)) { beginLockWait(it) }
        scheduleStemLockReplan()
    }

    private func endLockWait() {
        stemPressOwedUid = nil
        lockWaitUid = nil
        lockWaitTask?.cancel(); lockWaitTask = nil
        lockWaitRefusals = 0
        lockWaitNextTry = .distantPast
    }

    /// The waiting row's local copy may be ready: move the song onto it at the playhead and bring the
    /// carried stems / effects up. Called when a fetch lands, on first audio, as a buffer grows and
    /// twice a second while waiting; cheap when there is nothing to do. A copy that can't arrive any
    /// more ends the wait ("unavailable"); the lock itself stays for the next song.
    private func takeOverForLocks(reason: String) {
        guard let uid = lockWaitUid else { return }
        guard isRunning, index < queue.count, queue[index].uid == uid, localLaneWanted, !mixEngaged else {
            endLockWait(); return
        }
        guard !isHeldForResume, !isSingleActive, !pausedByCascade, mixSessionActive?() != true,
              resolvingGeneration == nil, !isStartPending, handOffRunway == nil,
              Date() >= lockWaitNextTry else { return }
        let it = queue[index]
        let onAppleMusic = coordinator.activeBackend == .appleMusic
        // Someone else holds the audio (a call, Siri): never move the song under it.
        if onAppleMusic {
            guard coordinator.appleMusic.isPlaying || coordinator.appleMusic.pauseIsIntentional else { return }
        } else if player.interruptionOpen { return }
        // Offline for a moment: nothing can be fetched now, but the song plays on. Keep waiting.
        if prefetcher?.network() == .offline, !currentTrackMixable, !prefetchTrack(it, isCurrent: true).songLocal { return }
        guard lockCanWait(it, stems: false) else {
            endLockWait()
            if stemLock.wantsStems { stemLockUnavailableSongId = it.id }
            StemLock.log("wait song=\(it.id) → UNAVAILABLE (its local copy can't be fetched) — full mix, lock kept")
            prefetchRevision &+= 1
            return
        }
        let tried: Bool
        if currentTrackMixable {
            tried = true
            engageMix()
            if mixEngaged {
                StemLock.log("wait song=\(it.id) → local copy took over reason=\(reason)")
                endLockWait()
                applyLocksOnTrackStart(resumeAtMs: nil, liveClock: true)
                return
            }
        } else if !onAppleMusic, rips.nowPlaying?.url.isFileURL == false,
                  hasDeviceFile(it) || prefetchedCutFile?(playedResolveId(it)) != nil {
            tried = true
            if handOffCurrentToLocal(reason: "lock-\(reason)") { return }   // (it applies the locks itself)
        } else {
            tried = false
        }
        guard tried, lockWaitUid == uid else { return }
        lockWaitRefusals += 1
        lockWaitNextTry = Date().addingTimeInterval(min(8, 0.5 * pow(2, Double(lockWaitRefusals))))
    }

    // MARK: - Held stems (surfaces with no lock button: Apple TV)

    /// The row whose stems were pressed while it was still starting: applied at its first audio.
    @ObservationIgnored private var stemPressOwedUid: UUID?

    private func applyOwedStemPress() {
        guard let uid = stemPressOwedUid else { return }
        stemPressOwedUid = nil
        guard isRunning, index < queue.count, queue[index].uid == uid, stemLock.wantsStems, !mixEngaged,
              !isHeldForResume, !isSingleActive, resolvingGeneration == nil, !isStartPending else { return }
        applyStemLockOnTrackStart(resumeAtMs: nil, liveClock: true)
    }

    /// Is this part held OFF for the session?
    func isStemHeldOff(_ name: String) -> Bool { stemLock.wantsStems && stemLock.muted.contains(name) }

    /// Turn a part off (or back on) for THIS song and every one after it: one press on Vocals is the
    /// instrumental version of whatever plays. With every part back on the songs play their full mix.
    func toggleHeldStem(_ name: String) {
        guard isRunning, MixEngine.stemNames.contains(name) else { return }
        var st = stemLock
        if !st.enabled {
            st = StemLockState()
            st.enabled = true
            captureStemLock(into: &st)
        }
        if !st.stemsOn { st.stemsOn = true; st.muted = []; st.volumes = [:] }
        st.muted = st.muted.contains(name) ? st.muted.filter { $0 != name } : (st.muted + [name]).sorted()
        if st.muted.isEmpty, st.volumes.isEmpty { st.stemsOn = false }
        stemLock = st
        StemLock.log("held session=\(sessionId) song=\(currentSongId ?? "-") \(st.logSummary)")
        if !st.stemsOn {
            stemLockUnavailableSongId = nil
            if !fxLock.wantsFX { endLockWait() }
            if mixEngaged, let dsp {
                applyingStemLock = true
                dsp.stemPartsRequired = nil
                dsp.applyCarriedStemControls(muted: [], volumes: [:])
                _ = dsp.applyStemMode(false)
                applyingStemLock = false
            }
        } else if mixEngaged, let dsp, dsp.stemMode {
            applyingStemLock = true
            dsp.applyCarriedStemControls(muted: Set(st.muted), volumes: st.volumes)
            if dsp.stemPartsRequired != nil { dsp.stemPartsRequired = Set(st.enabledParts) }
            applyingStemLock = false
        } else if !isHeldForResume, !isSingleActive {
            // A song already sounding from its file moves at its own position, in its own play state.
            if !mixEngaged, isStartPending || resolvingGeneration != nil, index < queue.count {
                // Still starting: the player's clock isn't at the song's position yet (a resumed song
                // would restart from the top). First audio moves it, or finds it has no stems.
                stemLockUnavailableSongId = nil
                stemPressOwedUid = queue[index].uid
            } else {
                if !mixEngaged, !isStartPending, resolvingGeneration == nil, currentTrackMixable { engageMix() }
                applyStemLockOnTrackStart(resumeAtMs: nil, liveClock: true)
            }
        }
        persistSession()
        scheduleStemLockReplan()
    }

    // MARK: - FX Lock (carry the Now Playing EFFECTS across tracks — see `FXLock`)

    /// The session's FX Lock and the effects it carries. Off by default; persisted in the durable
    /// session; cleared by a new session (`play`) and by `stop()`.
    private(set) var fxLock = FXLockState()
    /// True while the lock itself drives the DSP's effects (never read as a user change).
    @ObservationIgnored private var applyingFXLock = false
    /// The debounced snapshot write after a mid-track effect change (a strength drag fires per tick).
    @ObservationIgnored private var fxLockPersistTask: Task<Void, Never>?

    private func persistFXLockSoon() {
        fxLockPersistTask?.cancel()
        fxLockPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self, self.fxLock.enabled else { return }
            self.fxLockPersistTask = nil
            self.persistSession()
        }
    }

    /// What the Now Playing surfaces show for the FX Lock on the current track.
    var fxLockIndicator: FXLock.Indicator {
        guard fxLock.enabled else { return .off }
        guard fxLock.wantsFX, currentSongId != nil, !isHeldForResume else { return .idle }
        if mixEngaged { return .applied }
        if mixSessionActive?() == true { return .dormant }
        return .waiting
    }

    /// Turn the session's FX Lock on/off. ON captures the CURRENT effects state as the set to
    /// carry; OFF forgets it — later tracks reset as before (the current track keeps whatever it
    /// is playing). No-op with no session.
    func setFXLock(_ on: Bool) {
        guard isRunning else { return }
        var st = FXLockState()
        if on {
            st.enabled = true
            st.effects = dsp?.effectSettings ?? [:]
            st.eq = dsp?.eqSettings
        }
        fxLock = st
        // Off with the DSP idle: its control state may hold a stamped carry nobody hears yet —
        // the next engage must start neutral, exactly as unlocked.
        if !on, !mixEngaged { dsp?.resetControls() }
        FXLock.log("lock \(on ? "ON" : "OFF") session=\(sessionId) song=\(currentSongId ?? "-")\(on ? " carry " + st.logSummary : "")")
        persistSession()
        scheduleStemLockReplan()
    }

    #if DEBUG
    /// Tests: stamp the carried FX Lock state directly (as a restore would).
    func setFXLockForTesting(_ st: FXLockState) {
        fxLock = st
        stampFXLockIfIdle()
    }
    #endif

    /// New session / stop: unlocked, nothing carried (an idle DSP drops a stamped carry).
    private func resetFXLock() {
        guard fxLock.enabled else { return }
        FXLock.log("lock cleared (session ended / new session)")
        fxLock = FXLockState()
        if !mixEngaged { dsp?.resetControls() }
    }

    /// The DSP is idle (between engagements): its control state IS the carry, so the panel shows
    /// it and the next engage — wherever it comes from — ramps the effects in.
    private func stampFXLockIfIdle() {
        guard fxLock.enabled, !mixEngaged, let dsp else { return }
        applyingFXLock = true
        defer { applyingFXLock = false }
        dsp.applyCarriedEffects(fxLock.effects, eq: fxLock.eq)
    }

    /// The listener changed an effect or the EQ: that is what carries forward now.
    private func effectControlsChangedByUser() {
        guard fxLock.enabled, !applyingFXLock, let dsp else { return }
        let fx = dsp.effectSettings
        let eq = dsp.eqSettings
        guard fx != fxLock.effects || eq != fxLock.eq else { return }
        let wanted = fxLock.wantsFX
        fxLock.effects = fx
        fxLock.eq = eq
        FXLock.log("carry updated mid-track song=\(currentSongId ?? "-") \(fxLock.logSummary)")
        persistFXLockSoon()
        // Only a change between "carries something" and "nothing" changes
        // the lane (a strength drag fires this per tick).
        if fxLock.wantsFX != wanted { scheduleStemLockReplan() }
    }

    /// The DSP just took a track over (any path — see `mixEngaged`). The idle stamp normally means
    /// the engage already ramped the carried effects in; if anything moved the control state in
    /// between, the carry wins (ramped).
    private func fxLockDidEngage() {
        guard fxLock.enabled, let dsp else { return }
        if dsp.effectSettings != fxLock.effects || dsp.eqSettings != fxLock.eq {
            applyingFXLock = true
            dsp.applyCarriedEffects(fxLock.effects, eq: fxLock.eq)
            applyingFXLock = false
        }
        if fxLock.wantsFX, isRunning, index < queue.count {
            FXLock.log("applied song=\(queue[index].id) \(fxLock.logSummary) (DSP owns the track, ramp \(Int(NowPlayingDSP.fxRampSeconds * 1000))ms)")
        }
    }

    /// A NEW track just started (same turn as the source hand-over — see `applyLocksOnTrackStart`).
    /// Locked with at least one effect ON: a mixable row (local file / growing file) is handed to
    /// the DSP at once — the carried effects ramp in from its first second (the point of the lock;
    /// unlocked tracks keep F4's swap-on-touch). A row the DSP can't own (Apple Music — which only
    /// ever moves on a control TOUCH, Levi's Q1 — a plain stream, a live capture) plays dry under
    /// the "waiting" indicator and the lock carries on; a live Mix-tab session leaves it dormant.
    private func applyFXLockOnTrackStart(resumeAtMs: Int?, liveClock: Bool = false) {
        guard fxLock.enabled, isRunning, index < queue.count else { return }
        let it = queue[index]
        guard fxLock.wantsFX else {
            FXLock.log("carry song=\(it.id) fx=none → dry")
            return
        }
        if mixEngaged {
            FXLock.log("carry song=\(it.id) \(fxLock.logSummary) → on the DSP (engaged at start)")
            return
        }
        if mixSessionActive?() == true {
            FXLock.log("carry song=\(it.id) \(fxLock.logSummary) → DORMANT (Mix tab live) — dry, lock kept")
            return
        }
        guard dsp != nil, currentTrackMixable, coordinator.activeBackend != .appleMusic else {
            let why = coordinator.activeBackend == .appleMusic ? "Apple Music" : (player.isLive ? "live capture" : "not a local file")
            if lockCanWait(it, stems: false) { beginLockWait(it) }     // it moves by itself once its copy is ready
            FXLock.log("carry song=\(it.id) \(fxLock.logSummary) → WAITING (\(why)) — dry, lock kept")
            return
        }
        engageMix(atSeconds: liveClock ? nil : (resumeAtMs.map { Double($0) / 1000 } ?? 0),
                  play: !player.pausedByListener)
        if !mixEngaged, rips.nowPlaying?.url.isFileURL == false, lockCanWait(it, stems: false) { beginLockWait(it) }
        FXLock.log("carry song=\(it.id) \(fxLock.logSummary) → \(mixEngaged ? "engaged at start" : "WAITING (DSP refused the file) — dry, lock kept")")
    }

    /// A prefetch step finished: a stem part of the PLAYING track joins its partial set, and the
    /// playing track's whole song landing hands a presigned stream over to the local file
    /// (Mix Mode, np-mix-mode §4.2).
    private func prefetchStepFinished(_ step: NowPlayingPrefetcher.Step, _ ok: Bool) {
        prefetchRevision &+= 1
        guard ok else { return }
        switch step {
        case let .stem(songId, _):
            // A whole set landed after the song was measured: measure its parts before the mix.
            if djMode.enabled, burns.stemsBurned(forSong: songId) { djAnalyzeUpcoming() }
            // A stem step is keyed by the row's STEM key (`<base>_clean` for a locked clean row).
            guard mixEngaged, index < queue.count, queue[index].stemKey == songId else { return }
            dsp?.stemPartsLanded(songId)
        case let .song(id, _, _):
            if djMode.enabled { djAnalyzeUpcoming() }   // a next row landed: measure it before its mix
            takeOverForLocks(reason: "landed")
            guard isRunning, index < queue.count, playedResolveId(queue[index]) == id else { return }
            handOffCurrentToLocal(reason: "landed")
        }
    }

    /// Coalesce re-plans (a queue edit + a track start in one turn plan once).
    private func scheduleStemLockReplan() {
        guard let pf = prefetcher, stemLock.enabled || fxLock.enabled || mixMode.enabled || !pf.isIdle,
              !stemLockReplanQueued else { return }
        stemLockReplanQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stemLockReplanQueued = false
            self.replanPrefetch()
        }
    }

    /// The network class changed (Wi-Fi ↔ cellular ↔ Low Data ↔ offline): the window resizes.
    private func prefetchNetworkChanged() {
        if mixMode.enabled { NPMixMode.log("network → \(prefetcher?.network().rawValue ?? "-")") }
        scheduleStemLockReplan()
    }

    /// The audio id of the row last seen playing (`dropSkippedBuffer`).
    @ObservationIgnored private var lanePlayingId: String?
    /// SEAM: stop a song download only the buffer lane asked for (never a Download or a Mix deck's).
    @ObservationIgnored var cancelBufferStream: ((String) -> Void)?

    /// On cellular / Low Data a skipped song stops downloading, as the plain stream would: skipping
    /// through twenty songs must not fetch twenty whole songs. On Wi-Fi it finishes.
    private func dropSkippedBuffer(network: NowPlayingPrefetcher.Network) {
        // The id its download runs under: a row on Apple Music fetches the copy it would move onto.
        let now = isRunning && index < queue.count ? prefetchTrack(queue[index], isCurrent: true).audioId : nil
        defer { lanePlayingId = now }
        guard let old = lanePlayingId, old != now, network == .expensive || network == .constrained else { return }
        if index + 1 < queue.count, laneAudioId(queue[index + 1], isCurrent: false) == old { return }
        cancelBufferStream?(old)
    }

    /// Compatibility name (the lane's Stem Lock origin).
    func replanStemLock() { replanPrefetch() }

    /// Re-plan the Now Playing download lane from the current queue position (see
    /// `NowPlayingPrefetcher.plan(_:)` for the order). Nothing wanted (lock without stems, Mix
    /// Mode off / suspended / device mode), held, idle: cancel — the ordinary presign prefetch
    /// is all that runs then (no speculative fetch).
    func replanPrefetch() {
        guard let pf = prefetcher else { return }
        dropSkippedBuffer(network: pf.network())
        prefetchRevision &+= 1
        let buffering = mixModeBuffering
        guard stemLock.wantsStems || fxLock.wantsFX || buffering, isRunning, !isHeldForResume, index < queue.count else {
            pf.cancelAll(); return
        }
        let cfg = mixModeSettings()
        let ahead = max(Self.prefetchAhead, buffering ? cfg.ahead : 0)
        let upcoming = queue[(index + 1)..<min(queue.count, index + 1 + ahead)]
            .enumerated()
            .filter { off, row in
                mayStartRow(index + 1 + off) && !StudioFactory.isStudioId(row.id) && !ProfileSourceStore.isProfileSongId(row.id)
            }
            .map { prefetchTrack($0.element, isCurrent: false) }
        let cur = queue[index]
        let current: NowPlayingPrefetcher.Track? = StudioFactory.isStudioId(cur.id) || ProfileSourceStore.isProfileSongId(cur.id)
            ? nil : prefetchTrack(cur, isCurrent: true)
        var partial = false
        if mixEngaged, let dsp, dsp.stemMode, !dsp.unwiredStemParts.isEmpty, let t = current {
            // A missing part that is on disk by now (landed between events) joins right here.
            if !t.stemsLocal.isDisjoint(with: dsp.unwiredStemParts) { dsp.stemPartsLanded(t.songId) }
            partial = true
        }
        let input = NowPlayingPrefetchInput(
            current: current, upcoming: upcoming, stemLock: stemLock,
            mixMode: buffering ? mixMode : NPMixModeState(), network: pf.network(),
            window: cfg.ahead, stemLockWindow: Self.prefetchAhead, cellular: cfg.cellular,
            currentStemsPartial: partial, currentStemsWanted: mixEngaged && (dsp?.stemMode ?? false),
            isCatalogOwner: coordinator.isCatalogOwner(), fxLockSongs: fxLock.wantsFX,
            lockCurrentSong: lockBuffering && (lockWaitUid == cur.uid || growingUid == cur.uid),
            ripPicks: ripAheadActive ? ripAheadPicks() : nil,
            djBlendStems: buffering && djActive && djModeSettings().transitions && djModeSettings().stemBlends
                && djModeSettings().tempoMatch,   // (a stem blend needs it)
            djStemsOnCellular: djModeSettings().stemsOnCellular)
        let plan = NowPlayingPrefetcher.plan(input)
        if buffering {
            let line = "plan net=\(input.network.rawValue) song=\(cur.id) " + (plan.steps.isEmpty ? "(nothing to fetch)" : plan.steps.map(\.description).joined(separator: " → "))
            if line != lastMixPlanLine { lastMixPlanLine = line; NPMixMode.log(line) }
        }
        pf.apply(plan)
    }

    /// The song ids the temporary-asset sweep must spare for THIS session (np-mix-mode §3.5):
    /// the current row and the next `ahead` rows — both the row id and the edition-resolved id —
    /// whenever a session is running, a HELD (restored, not yet ▶) one included: a relaunch
    /// must never sweep the songs it is about to play. Default `ahead`: the Stem Lock window, or
    /// Mix Mode's (larger) buffer window while Mix Mode is on.
    func protectedWindowSongIds(ahead: Int? = nil) -> Set<String> {
        guard isRunning, index < queue.count else { return [] }
        let ahead = ahead ?? max(Self.prefetchAhead, mixMode.enabled ? mixModeSettings().ahead : 0)
        var ids = Set<String>()
        for it in queue[index..<min(queue.count, index + 1 + max(0, ahead))] {
            ids.insert(it.id)
            ids.insert(it.resolveId)
        }
        return ids
    }

    /// The audio ids of the current row + the next one — the Mix-stream loader never evicts
    /// these to make room (np-mix-mode §2.5), so the Mix tab's lane can't cancel the buffer the
    /// Now Playing hand-off is waiting on.
    var pinnedStreamIds: Set<String> {
        guard isRunning, index < queue.count else { return [] }
        return Set(queue[index..<min(queue.count, index + 2)].map(\.resolveId))
    }

    /// The rows whose file and start may already be in someone's hands: the one before (a tail
    /// still fading), the current and the next few (a mix being planned). None for a session held
    /// since launch: it has opened no file yet.
    var idsAroundPlayhead: Set<String> {
        guard isRunning, !isHeldForResume || mixEngaged, index < queue.count else { return [] }
        return Set(queue[max(0, index - 1)..<min(queue.count, index + 4)].flatMap { [$0.id, $0.resolveId] })
    }

    private func prefetchTrack(_ it: Item, isCurrent: Bool) -> NowPlayingPrefetcher.Track {
        // Device mode plays ONLY burned files — the lane never downloads a whole song into it.
        // Rule A: a vocals-muted lock fetches the BASE cut for a row whose edition isn't ripped.
        // A row on Apple Music fetches the copy it would move onto.
        let toLocalCopy = isCurrent && laneBuffering && coordinator.activeBackend == .appleMusic
        let audioId = toLocalCopy ? amHandOffTargetId(it) : laneAudioId(it, isCurrent: isCurrent)
        var fetchable = playbackMode() != .device && (prefetchSongFetchable?(audioId) ?? false)
        // The PLAYING row is fetched only when it can hand off (a presigned rip stream): an
        // Apple Music row finishes on Apple Music in phase 2 and a live capture has no file.
        // Phase 4: with Mix Mode buffering, a RIPPED row playing on Apple Music IS fetched — its
        // local copy is what the first control touch switches to (Q1). So is one under a lock that
        // carries something. Otherwise it isn't.
        if isCurrent, player.isLive || (coordinator.activeBackend == .appleMusic && !laneBuffering) { fetchable = false }
        // An UPCOMING row with an explicit Download already pending lands on its own — the lane
        // neither streams it (that would cancel the download) nor waits on it (that would stall
        // the rows behind it). Only the playing row waits on it (`NowPlayingPrefetcher.live`).
        let explicitPending = !isCurrent && burns.hasPendingExplicitDownload(songId: audioId)
        if explicitPending { fetchable = false }
        // A row on Apple Music moves only onto the SAME edition (`appleMusicLocalCopy`): another
        // edition on the device doesn't make it local, or its own copy would never be fetched.
        let onDevice = toLocalCopy
            ? EditionPolicy.resolveStored(base: it.id, decision: it.editionDecision,
                                          isStored: { self.burns.localURL(forSong: $0) != nil })?.id == audioId
            : hasDeviceFile(it)
        let local = onDevice || prefetchedCutFile?(audioId) != nil
        return .init(songId: it.stemKey, audioId: audioId, title: it.title, artist: it.artist,
                     // …but its STEMS are still planned: the download makes the song local, so it
                     // plans as local (no song step) instead of being skipped whole (the Stem
                     // Lock would otherwise lose the next track's stems to a pending download).
                     songLocal: local || explicitPending,
                     songFetchable: fetchable,
                     stemsLocal: burns.stemPartsBurned(forSong: it.stemKey),
                     stemsRemote: burns.stemsRemote(forSong: it.stemKey),
                     source: prefetchSource(it, local: local, audioId: audioId),
                     // A clean-only row's stem key is `<base>_clean`: nothing asks the cloud to separate it.
                     mayRequestSeparation: it.stemKey == it.id)
    }

    private func prefetchSource(_ it: Item, local: Bool, audioId: String) -> NowPlayingPrefetcher.Track.Source {
        if StudioFactory.isStudioId(it.id) || ProfileSourceStore.isProfileSongId(it.id) { return .studioOrProfile }
        if local { return .local }
        if AppleMusicCatalog.storeID(fromSongID: it.id) != nil { return .catalogOnly }
        if rips.manifest[audioId] != nil { return .ripped }
        // An edition-substituted row whose edition isn't ripped: only rippable when that
        // edition's CATALOG id is known (the server captures `<base>_<edition>` by it — the
        // same hard gate as `EditionPolicy.lazyRipId`); else nothing to ask for.
        if it.variant != nil, (it.editionCatalogId ?? "").isEmpty { return .unavailable }
        let src = coordinator.sourceOfSong(SongVariant.baseId(it.id))
        if src == Config.appleMusicSourceName || src == AppleMusicLibraryStore.sourceName { return .appleMusicOnly }
        return .unavailable
    }

    // MARK: - Now Playing MIX MODE (np-mix-mode phase 2 — see `NPMixMode`)

    /// The session's Mix Mode. A fresh `play` starts it from `rememberedModes` (the listener's
    /// last choice); persisted in the durable session; cleared by `stop()`, which leaves the
    /// memory alone.
    private(set) var mixMode = NPMixModeState()
    /// SEAM (wired at app init to `UserDefaults`): the last Mix / DJ choice, across sessions and
    /// launches. Default: nothing stored, writes dropped into `modeMemoryFallback`.
    @ObservationIgnored var loadModeMemory: (() -> NPModeMemory?)?
    @ObservationIgnored var saveModeMemory: ((NPModeMemory) -> Void)?
    @ObservationIgnored private var modeMemoryFallback: NPModeMemory?

    /// How the next run starts: the last choice, else the old "Start new sessions in Mix Mode"
    /// setting (someone who had it on keeps it), else both off.
    var rememberedModes: NPModeMemory {
        guard Self.mixModeSupported else { return NPModeMemory() }
        return storedModeMemory ?? NPModeMemory(mix: mixModeSettings().defaultOn)
    }
    private var storedModeMemory: NPModeMemory? { loadModeMemory?() ?? modeMemoryFallback }

    /// Record what the session's modes are NOW — called only from the explicit switches.
    private func rememberModes() {
        store(modes: NPModeMemory(mix: mixMode.enabled, dj: djMode.enabled))
    }

    private func store(modes: NPModeMemory) {
        guard storedModeMemory != modes else { return }
        modeMemoryFallback = modes
        saveModeMemory?(modes)
    }
    /// Bumped when the lane's state moves (a re-plan, a step finishing) — the buffer strip and
    /// the chip re-read the non-observable prefetcher through it.
    private(set) var prefetchRevision = 0
    @ObservationIgnored private var lastMixPlanLine = ""
    /// A hand-off that was due while the track's start window was still open (first audio
    /// not yet heard): retried on first audio. The row's uid — a track change voids it.
    @ObservationIgnored private var handOffOwedUid: UUID?
    /// The URL our own in-place re-stamp of the CURRENT row put on `rips.nowPlaying` (a hand-off)
    /// — `adoptNowPlayingIfJumped` must never read it as a jump. Cleared once `nowPlaying` moves on.
    @ObservationIgnored private var ownNowPlayingStamp: (url: URL, songId: String)?

    /// SEAM (wired at app init to `SettingsStore`): the Wi-Fi buffer window, the cellular
    /// policy, and the retired "Start new sessions in Mix Mode" (only `rememberedModes` reads it). Defaults = the shipped defaults.
    @ObservationIgnored var mixModeSettings: () -> (ahead: Int, cellular: NPMixCellularPolicy, defaultOn: Bool) = {
        (NPMixMode.defaultBufferAhead, .nextSong, false)
    }
    /// SEAM: the byte progress (0…1) of a buffer-lane stream for an audio id (the chip's
    /// "Buffering 42%"); nil = unknown. Wired to the shared `MixStreamLoader`.
    @ObservationIgnored var prefetchProgress: ((String) -> Double?)?
    /// SEAM: Mix Mode turned OFF — the storage manager runs its cap check (np-mix-mode §3.5).
    @ObservationIgnored var onMixModeOff: (() -> Void)?
    /// SEAM: the device has a network path (the chip's "Offline"). Default: assume yes.
    @ObservationIgnored var networkAvailable: () -> Bool = { true }

    /// Mix Mode is on AND allowed to download right now: not suspended by a live Mix-tab session,
    /// not in device playback mode (the lane never downloads into device mode).
    var mixModeBuffering: Bool {
        Self.mixModeSupported && mixMode.enabled && mixSessionActive?() != true && playbackMode() != .device
    }

    /// Mix Mode exists on iOS / iPadOS / macOS / visionOS — NOT tvOS in v1 (Q10): a TV never
    /// turns it on, and a synced session that carries it restores with it off there.
    nonisolated static var mixModeSupported: Bool {
        #if os(tvOS)
        return false
        #else
        return true
        #endif
    }

    /// Turn the session's Mix Mode on/off (np-mix-mode §1.4–1.5). ON: the panel auto-expands
    /// once, the lane re-plans with the current + upcoming rows. OFF: buffering stops (pending
    /// steps are cancelled; the Stem Lock's own plan, if any, carries on), the CURRENT track
    /// keeps whatever it is playing — an engaged DSP keeps its controls until the track ends —
    /// and buffered files stay temporary, expiring on schedule. No-op with no session.
    /// `remember: false` = turned on to serve another request (Siri muting a stem), not chosen.
    func setMixMode(_ on: Bool, remember: Bool = true) {
        guard isRunning, mixMode.enabled != on, Self.mixModeSupported || !on else { return }
        // Pin what is remembered BEFORE the switch: with nothing stored, the next launch's restore
        // would otherwise read this session's Mix Mode as the listener's choice.
        if !remember { store(modes: rememberedModes) }
        mixMode.enabled = on
        if remember { rememberModes() }
        handOffOwedUid = nil
        lastMixPlanLine = ""
        if on { UserDefaults.standard.set(true, forKey: "nowPlayingMixExpanded") }
        NPMixMode.log("mode \(on ? "ON" : "OFF") session=\(sessionId) song=\(currentSongId ?? "-") net=\(prefetcher?.network().rawValue ?? "-")")
        persistSession()
        if !on {
            // DJ Mode rides on Mix Mode's buffering: Mix Mode off turns DJ off (np-dj-mode §1).
            if djMode.enabled { setDJMode(false) }
            // Re-plan synchronously: the Mix Mode steps leave the lane NOW (the lock's stay).
            replanPrefetch()
            onMixModeOff?()
        } else {
            scheduleStemLockReplan()
            // The current row may already be complete on disk (a stream adopted moments ago).
            handOffCurrentToLocal(reason: "mode-on")
        }
    }

    func toggleMixMode() { setMixMode(!mixMode.enabled) }

    /// New session / stop: Mix Mode starts as `on` (what the listener last chose). Never writes the memory.
    private func resetMixMode(to on: Bool) {
        if mixMode.enabled != on { NPMixMode.log("mode \(on ? "ON (remembered)" : "cleared (session ended / new session)")") }
        mixMode = NPMixModeState(enabled: on && Self.mixModeSupported)
        handOffOwedUid = nil
        lastMixPlanLine = ""
    }

    /// What the Now Playing Mix panel's status chip shows for the current track.
    var mixModeIndicator: NPMixMode.Indicator {
        _ = prefetchRevision
        guard mixMode.enabled, isRunning, index < queue.count else { return .off }
        let it = queue[index]
        let np = rips.nowPlaying
        let streaming = np.map { it.matches($0.songId) && !$0.live && !$0.url.isFileURL } ?? false
        let pf = prefetcher
        return NPMixMode.indicator(.init(
            enabled: true, running: true, held: isHeldForResume,
            mixTabLive: mixSessionActive?() == true,
            engaged: mixEngaged, stemsLoading: dsp?.stemsLoading ?? false,
            mixable: currentTrackMixable,
            onAppleMusic: coordinator.activeBackend == .appleMusic,
            live: player.isLive || (np.map { it.matches($0.songId) && $0.live } ?? false),
            offline: !networkAvailable(),
            ripped: rips.manifest[laneAudioId(it, isCurrent: true)] != nil
                || (coordinator.activeBackend != .appleMusic && vocalsMutedEditionSubstitute(it) != nil),
            deviceMode: playbackMode() == .device,
            bufferFraction: prefetchProgress?(laneAudioId(it, isCurrent: true)),
            buffering: (streaming || coordinator.activeBackend == .appleMusic) && (pf?.isPlannedSong(laneAudioId(it, isCurrent: true)) ?? false),
            failed: pf?.songFailedRecently(laneAudioId(it, isCurrent: true)) ?? false,
            storageFull: pf?.songBlockedRecently(laneAudioId(it, isCurrent: true)) ?? false,
            cellularOff: pf.map { NowPlayingPrefetcher.mixReach(network: $0.network(), cellular: mixModeSettings().cellular,
                                                                window: mixModeSettings().ahead) == nil } ?? false,
            dspHolding: mixEngaged && growingUid == it.uid && (dsp?.isBuffering ?? false),
            // OWNER ONLY: a public / hybrid user never sees "Ripping" (they never rip).
            ripping: coordinator.isCatalogOwner() && (rips.isRipInFlight(it.resolveId) || rips.isRipInFlight(it.id)),
            rippingEdition: it.variant.flatMap { v in rips.isRipInFlight(it.resolveId) ? v.rawValue : nil }))
    }

    /// The buffer strip: the next `ahead` rows' local state (● local · ◐ buffering ·
    /// ○ queued · ⨯ unavailable). Cheap ledger lookups only (≤ 10 rows).
    func mixModeBufferStrip(ahead: Int? = nil) -> [NPMixMode.BufferRow] {
        _ = prefetchRevision
        guard mixMode.enabled, isRunning, index < queue.count else { return [] }
        let n = ahead ?? mixModeSettings().ahead
        let pf = prefetcher
        return queue[(index + 1)..<min(queue.count, index + 1 + max(0, n))].map { it in
            let dot: NPMixMode.BufferDot
            // B (edition-aware): FULL only when the file this row WILL play is local — the same
            // lookup its start uses (edition ladder + rule A), never another edition's copy the
            // start would skip. The lane's states key on the id the lane fetches for it.
            let audioId = laneAudioId(it, isCurrent: false)
            if rowWillPlayLocally(it) {
                dot = .local
            } else if pf?.isFetchingSong(audioId) == true {
                dot = .buffering
            } else if pf?.isPlannedSong(audioId) == true {
                dot = .queued
            } else if rips.manifest[audioId] != nil, playbackMode() != .device,
                      !(pf?.songFailedRecently(audioId) ?? false) {
                dot = .queued       // ripped: buffered once it enters the network's window
            } else if coordinator.isCatalogOwner(), rips.isRipInFlight(it.resolveId) || rips.isRipInFlight(it.id) {
                dot = .queued       // owner: the rip server is capturing it — buffered once it lands
            } else {
                dot = .unavailable
            }
            return NPMixMode.BufferRow(id: it.uid, title: it.title, dot: dot)
        }
    }

    /// MID-SONG HAND-OFF (np-mix-mode §1.4 / §4.2): the current track is playing from its
    /// presigned rip STREAM and the identical bytes just became a local file (the buffer lane's
    /// `.song` step adopted it). Reload the AVPlayer onto the local file AT THE SAME SONG
    /// POSITION (startMs-aware: a shared analog side and a per-song cut map through the song's
    /// own 0:00), holding the render until the seek lands so nothing of the file's top sounds.
    /// Plain playback — the DSP still engages on the first control touch (Q2) — except under a
    /// Stem Lock carrying stems, which engages the DSP right here like any track start.
    ///
    /// Never touches the generation (`playGeneration`) or the end-of-track hooks: it is the SAME
    /// track, the SAME history play (`rips.nowPlaying.songId` is unchanged, so no `onPlay`), and
    /// an end/skip/stop racing it supersedes it through the guards below. Refused while a resolve
    /// is in flight, while Apple Music / a live capture owns the audio, while the DSP is engaged,
    /// near the song's end, and while a Mix-tab session is live. Returns true when it handed off.
    @discardableResult
    func handOffCurrentToLocal(reason: String) -> Bool {
        guard mixMode.enabled || lockBuffering, isRunning, !isSingleActive, !isHeldForResume, index < queue.count, !mixEngaged,
              mixSessionActive?() != true, !pausedByCascade else { return false }
        guard coordinator.activeBackend != .appleMusic, !player.isLive, resolvingGeneration == nil else { return false }
        performanceSettle()   // shadow-DJ: the heard time up to the reload is settled before the playhead moves
        let it = queue[index]
        guard let np = rips.nowPlaying, it.matches(np.songId), !np.live, !np.url.isFileURL,
              player.hasLoadedItem, !player.trackEndAlreadySignaled else { return false }
        // An audio-session INTERRUPTION is open (a call, Siri, another app took the audio): never
        // touch the engine — a reload + seek would start our audio over the call / steal it back
        // from the other app. The track finishes on its stream; the next one plays local.
        if player.interruptionOpen {
            NPMixMode.log("handoff song=\(it.id) refused (interruption open) reason=\(reason)")
            return false
        }
        // The start window is still open (no first audio yet): the stream's clock means nothing
        // yet — try again on first audio.
        if isStartPending {
            handOffOwedUid = it.uid
            NPMixMode.log("handoff song=\(it.id) deferred (start pending) reason=\(reason)")
            return false
        }
        handOffOwedUid = nil
        // SAME BYTES only: the rip of the id the stream resolved under (`resolveId`), never
        // another edition the ladder would fall back to.
        let target: (url: URL, release: (() -> Void)?, startMs: Int?)
        if let res = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision), res.id == playedResolveId(it) {
            target = (res.url, res.release, burns.startMs(forSong: res.id))
        } else if let cut = prefetchedCutFile?(playedResolveId(it)) {
            target = (cut, nil, nil)
        } else {
            return false
        }
        let streamStartSec = Double(np.startMs ?? 0) / 1000
        let songRelMs = max(0, Int(((player.currentTime - streamStartSec) * 1000).rounded()))
        let lengthMs = it.lengthMs ?? (player.duration > 0 ? Int((player.duration - streamStartSec) * 1000) : nil)
        if let lengthMs, songRelMs > lengthMs - Self.handOffMinRemainingMs {
            target.release?()
            NPMixMode.log("handoff song=\(it.id) skipped (at=\(songRelMs)ms of \(lengthMs)ms — too near the end)")
            return false
        }
        // PAUSED = anything but "the listener wants sound": a listener pause, a route loss, an
        // interruption that ended without resume, a cascade halt. Only a playing stream resumes on
        // the local file — a hand-off must never START audio.
        let paused = player.pausedByListener || !player.listenerIntentPlaying
        if !paused {
            // The cut (load + seek) is measured like any transition; first audio closes it.
            DeadAirMeter.shared.transitionBegan(cause: "npmix-handoff")
            DeadAirMeter.shared.trackStarting(backend: "handoff")
        }
        loadedAnyDeviceTrack = true
        playLocalFile(target.url, songId: it.id, title: it.title, artist: it.artist,
                      startMs: target.startMs, rips: rips, player: player,
                      endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: target.startMs),
                      atMs: songRelMs, release: target.release, deferPlayUntilSeeked: true)
        if paused { player.pause() }
        ownNowPlayingStamp = (target.url, it.id)
        // The local file FAILING (a bad adoption, a route-dependent decode error) must not skip
        // a song that was streaming fine: `handleFailed` puts it back on this stream, once.
        handOffFallback = (it.uid, target.url, np, songRelMs)
        if !paused {
            // Nothing renders between the reload and the seek landing: hold a background runway
            // so a locked phone / CarPlay isn't suspended in that gap (first audio ends it).
            beginHandOffRunway(songId: it.id)
        }
        handOffCount &+= 1
        NPMixMode.log("handoff song=\(it.id) stream → local at=\(songRelMs)ms start=\(target.startMs ?? 0) paused=\(paused ? 1 : 0) reason=\(reason)")
        prefetchRevision &+= 1
        if stemLock.wantsStems || fxLock.wantsFX || (djMode.enabled && djActive) {
            // A lock carries stems / effects (or DJ Mode mixes out of this song): engage the DSP
            // at the same position, as at a track start.
            applyLocksOnTrackStart(resumeAtMs: songRelMs)
        } else {
            scheduleStemLockReplan()     // the current row is local now: its stems come next
        }
        return true
    }

    /// The hand-off never cuts into the last moments of a song (it would race the natural end).
    static var handOffMinRemainingMs = 3_000
    /// The last hand-off of the CURRENT row: its uid, the local file it moved onto, and the
    /// stream it left — `handleFailed` reverts onto that stream once if the local file fails.
    @ObservationIgnored private var handOffFallback: (uid: UUID, local: URL, stream: RipsStore.NowPlaying, atMs: Int)?
    /// The background runway across a hand-off's reload → seek → first audio.
    @ObservationIgnored private var handOffRunway: PlaybackRunway?
    @ObservationIgnored private var handOffRunwayCap: Task<Void, Never>?
    /// How long a hand-off runway is held at most (first audio normally ends it in < 1 s).
    static var handOffRunwayCapSeconds: Double = 10
    /// TEST PROBE: a hand-off runway is held.
    var handOffRunwayHeld: Bool { handOffRunway != nil }

    private func beginHandOffRunway(songId: String) {
        endHandOffRunway(reason: "superseded")
        let runway = PlaybackRunway("pocketdj-npmix-handoff-\(songId)")
        handOffRunway = runway
        let cap = Self.handOffRunwayCapSeconds
        handOffRunwayCap = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(cap * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self else { runway.end(reason: "owner-gone"); return }
            if self.handOffRunway === runway { self.endHandOffRunway(reason: "cap") }
        }
    }

    private func endHandOffRunway(reason: String) {
        handOffRunwayCap?.cancel(); handOffRunwayCap = nil
        handOffRunway?.end(reason: reason)
        handOffRunway = nil
    }

    /// The handed-off local file FAILED to play: put the row back on the stream it left, at the
    /// same song position (once — a second failure advances as ever). True when it reverted.
    private func revertFailedHandOff() -> Bool {
        guard let fb = handOffFallback, index < queue.count, queue[index].uid == fb.uid,
              let np = rips.nowPlaying, np.url == fb.local else { return false }
        handOffFallback = nil
        let it = queue[index]
        let wasPaused = player.pausedByListener || !player.listenerIntentPlaying
        // The local clock — or, when the file died before it ever loaded (clock at 0), where the
        // hand-off left the stream.
        let liveRelMs = Int(((player.currentTime - Double(np.startMs ?? 0) / 1000) * 1000).rounded())
        let songRelMs = liveRelMs > 0 ? liveRelMs : fb.atMs
        NPMixMode.log("handoff song=\(it.id) local file FAILED → back on the stream at=\(songRelMs)ms")
        playLocalFile(fb.stream.url, songId: it.id, title: it.title, artist: it.artist,
                      startMs: fb.stream.startMs, rips: rips, player: player,
                      endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: fb.stream.startMs),
                      atMs: songRelMs, deferPlayUntilSeeked: true)
        if wasPaused { player.pause() } else { beginHandOffRunway(songId: it.id) }
        ownNowPlayingStamp = (fb.stream.url, it.id)
        // The local copy is bad: waiting would only try it again.
        endLockWait()
        if stemLock.wantsStems { stemLockUnavailableSongId = it.id }
        prefetchRevision &+= 1
        return true
    }
    /// Hand-offs performed (diagnostics + tests).
    @ObservationIgnored private(set) var handOffCount = 0

    /// First audio of the current track: a hand-off that came due during the start retries now.
    private func retryOwedHandOff() {
        guard let uid = handOffOwedUid else { return }
        handOffOwedUid = nil
        guard isRunning, index < queue.count, queue[index].uid == uid else { return }
        handOffCurrentToLocal(reason: "after-start")
    }

    // MARK: - Now Playing DJ MODE (docs/design/np-dj-mode.md)
    //
    // Session state beside Mix Mode: DJ ⇒ Mix Mode (its buffering makes the rows local), Mix Mode
    // off ⇒ DJ off, suspended while a Mix-tab session is live or a Remote (SharePlay) session is
    // attached, cleared by `stop()` and a fresh `play` (no "default on"), persisted in the
    // snapshot (`djMode`) and restored HELD. While on:
    //  • every local row is handed to the DSP at its start (like the FX Lock) and ARMED — the
    //    DSP's lead-window watch asks `djBuildTransition` for the transition, which re-checks the
    //    next row is a COMPLETE local file and makes every decision through `AutoTransition`; any
    //    failed check declines (logged) and the song simply ends with today's normal advance;
    //  • a vinyl ALBUM RUN (this row and the next are neighbouring songs of one shared album file)
    //    is left to the AVPlayer's glide / in-place skips: not engaged, not mixed, never re-ordered;
    //  • the advance happens at the FADE START (`djAdvanceAtFadeStart` — card, index,
    //    DeadAirMeter), the incoming already on the DSP (no AVPlayer reload);
    //  • the PocketDJ selector (`DJSetPlanner`) re-orders the upcoming window on DJ on, on every
    //    advance and on queue edits (debounced) — pins, hand-placed rows, jukebox inserts, album
    //    runs, rows the rip server / buffer lane is working on, and a buffered / imminent next
    //    row hold their places;
    //  • volume leveling: `LoudnessCache` analyses each local file (its own slice of a shared
    //    side) once; the gain lands on the DSP's trim (ramped when it lands mid-play).

    /// The session's DJ Mode (+ the selector's wave / pocket state).
    private(set) var djMode = DJModeState()
    /// SEAM (wired at app init to `SettingsStore.djModeSettings`): the Settings ▸ DJ Mode toggles.
    @ObservationIgnored var djModeSettings: () -> DJModeSettings = { .allOn }
    /// SEAM: the Mix tab's lead / fade / glide lengths (shared — np-dj-mode §2).
    @ObservationIgnored var djTimings: () -> DJMode.Timings = { DJMode.Timings() }
    /// SEAM: catalog facts for a song id (BPM, Camelot, album genre, year). nil / missing parts
    /// degrade gracefully (the burned item's BPM / key fill in; the planner renormalizes).
    @ObservationIgnored var djSongFacts: ((String) -> DJMode.SongFacts?)?
    /// SEAM: song id → energy percentile from its timbre. Asked only when DJ Mode plans.
    @ObservationIgnored var djEnergy: ((String) -> Double?)?
    /// SEAM: song id → collection ids (the flattened membership — computed OFF the main actor by
    /// the app). Unwired (tests, previews) ⇒ no collection similarity: pockets lean on genre +
    /// year, exactly the planner's "parts that are known" renormalization.
    @ObservationIgnored var djMembershipProvider: (@MainActor () async -> [String: Set<String>])?
    /// SEAM (wired at app init to `RemoteSessionController.isActive`): a Remote session
    /// (SharePlay Listen Together / Backseat) is attached. DJ Mode is SUSPENDED for its whole
    /// length — no transitions, no re-ordering, no auto-engage — and resumes when it ends
    /// (np-dj-mode §9). Setting it arms the observation. nil ⇒ never attached.
    @ObservationIgnored var remoteSessionActive: (() -> Bool)? {
        didSet { observeRemoteSessionForDJ() }
    }
    /// The loudness cache (nil ⇒ `LoudnessCache.shared`; tests inject a temp one).
    @ObservationIgnored var loudnessCache: LoudnessCache?
    /// The progressive BPM / key / loudness analysis (nil ⇒ the shared ones; tests inject).
    @ObservationIgnored var analysisScheduler: AudioAnalysisScheduler?
    private var analysis: AudioAnalysisScheduler { analysisScheduler ?? .shared }
    @ObservationIgnored private var analysisObserver: NSObjectProtocol?
    @ObservationIgnored private var mapObserver: NSObjectProtocol?
    @ObservationIgnored private var djMembership: [String: Set<String>] = [:]
    @ObservationIgnored private var djMembershipTask: Task<Void, Never>?
    /// The membership provider ran for this DJ-on (an EMPTY result — no collections — isn't
    /// asked for again at every track start).
    @ObservationIgnored private var djMembershipLoaded = false
    @ObservationIgnored private var applyingDJOrder = false
    /// The playing row DJ Mode last planned after (rip ahead asks for nothing before the order is known).
    @ObservationIgnored private var djPlannedUid: UUID?
    @ObservationIgnored private var lastRipAheadLine = ""
    @ObservationIgnored private var djReplanTask: Task<Void, Never>?
    @ObservationIgnored private var djFxPrng: UInt64 = 0
    @ObservationIgnored private var djTextureRun: (effect: MixEngine.Effect, peak: Double, left: Int)?
    @ObservationIgnored private var djLastDecline: (songId: String, reason: String)?
    /// The row whose stem blend the DSP refused.
    @ObservationIgnored private var djBlendRefused: UUID?
    @ObservationIgnored private var djBlendMemo = DJBlendMemo()
    /// The same for the EQ bass swap: a row whose swap the DSP refused, and its last refusal.
    @ObservationIgnored private var djSwapRefused: UUID?
    @ObservationIgnored private var djSwapMemo = DJBlendMemo()
    /// No stem blends in Low Power Mode or when the device runs hot (§4.3). Test seam.
    @ObservationIgnored var djDeviceAllowsBlend: () -> Bool = {
        !ProcessInfo.processInfo.isLowPowerModeEnabled
            && ![.serious, .critical].contains(ProcessInfo.processInfo.thermalState)
    }
    // Leaving after the singing (np-dj-vibe §5.2).
    /// Where the playing song will be left, in song seconds; nil = at its end. The scrubber's tick.
    private(set) var djExitSeconds: Double?
    @ObservationIgnored private var djRide: DJRide?
    /// Entering at the second chorus (§5.3).
    @ObservationIgnored private var djJumps = DJJumpPacer()
    @ObservationIgnored private var djHeardMemo: (key: String, heard: Bool)?
    @ObservationIgnored private var djJumpMemo = DJBlendMemo()
    /// The row the listener picked as next (its flag is spent as it starts).
    @ObservationIgnored private var djHandPickedUid: UUID?
    /// SEAMS (wired by the app). Unwired: every song is a first listen, so none is left early.
    @ObservationIgnored var djIsLiked: (String) -> Bool = { _ in false }
    /// Was the song heard before the play in progress? (`wireDJHistory`.)
    @ObservationIgnored var djHeardBefore: (String) -> Bool = { _ in false }
    /// The song just left early (History's `djCut`).
    @ObservationIgnored var onDJCut: ((String) -> Void)?
    /// The song maps (stem power, bar lines, last word). Test seam.
    @ObservationIgnored var djSongMap: (LoudnessCache.Key) -> SongMap? = { SongMapCache.shared.map(for: $0) }
    /// A ⏭ is mixing into this song id: its fade-start advance is the listener's SKIP (tagged
    /// `.user`, repeat-one overridden), not a natural end. Cleared when the transition ends.
    @ObservationIgnored private var djSkipPending: String?
    /// A ⏭ already reported away that hasn't moved the set yet (a call or a stopped engine took
    /// its mix, or it waits for a blend to finish): paid on its row only, by ▶ at the latest.
    @ObservationIgnored private var djSkipOwed: (uid: UUID, mix: Bool, fast: Bool)?
    /// The listener paused with that ⏭ owed: only their own ▶ pays it now.
    @ObservationIgnored private var djOwedListenerPaused = false
    /// DJ transitions completed into a new song this session (diagnostics + tests).
    @ObservationIgnored private(set) var djTransitionCount = 0
    /// Re-plans applied (diagnostics + tests).
    @ObservationIgnored private(set) var djReplanCount = 0
    /// A debounced re-plan is waiting (tests).
    var djReplanPending: Bool { djReplanTask != nil }
    /// Queue edits re-plan after this quiet period (np-dj-mode §4: debounced 1 s).
    static var djReplanDebounceSeconds: Double = 1
    /// How many upcoming rows one plan re-orders (the rest of a huge queue keeps its order).
    static let djPlanWindow = 40
    /// AGING: a row the selector has pushed later this many times holds its place from then on
    /// (it can't be deferred forever in a long queue). Each deferral also raises its score
    /// (`DJSetPlanner.agingBonus`), so a poorly fitting row usually plays well before this.
    static let djMaxDeferrals = 12

    /// The rows the selector must leave where they are because the LISTENER put them there: only
    /// ever the next-up pick (`Item.djUserNext` on `index + 1` — Play Next, a drag to the top, a
    /// jukebox / remote insert at next, the stall hop's deferred row). Rides the snapshot.
    var djFixedUids: Set<UUID> {
        guard index + 1 < queue.count, queue[index + 1].djUserNext else { return [] }
        return [queue[index + 1].uid]
    }

    /// Mark the listener's NEXT-UP pick at `pos` (must be `index + 1`; nil = none) and clear the
    /// mark everywhere else — only the next slot is ever held (`Item.djUserNext`).
    /// `keepingCurrentPick`: an edit elsewhere keeps the existing pick if it is STILL next. A new
    /// pick gets the smooth-as-possible treatment (`djUserNextPlaced`).
    private func setUserNext(_ pos: Int?, keepingCurrentPick: Bool = false) {
        let keep = keepingCurrentPick && index + 1 < queue.count && queue[index + 1].djUserNext
        let target = keep ? index + 1 : (pos == index + 1 ? pos : nil)
        var rows = queue
        var changed = false
        for i in rows.indices where i > index {
            let want = i == target
            if rows[i].djUserNext != want { rows[i].djUserNext = want; changed = true }
        }
        if changed { queue = rows }
        if let target, !keep { djUserNextPlaced(queue[target]) }
    }

    /// A listener-chosen next row: make it as smooth as possible — re-plan the buffer lane and
    /// the rip window now (it is the first row after the current one, so it is first in line),
    /// and start its loudness analysis early, so it is local in time to MIX rather than cut.
    private func djUserNextPlaced(_ it: Item) {
        guard djMode.enabled else { return }
        DJMode.log("user next song=\(it.id) — held next, buffering first")
        replanPrefetch()
        reconcileRipWindow()
        djAnalyzeUpcoming()
    }

    /// A Remote session is attached right now (DJ Mode waits).
    private var djRemoteSuspended: Bool { remoteSessionActive?() == true }

    /// DJ Mode is on AND allowed to act now (supported, not suspended by a live Mix tab or an
    /// attached Remote session).
    var djActive: Bool {
        Self.mixModeSupported && djMode.enabled && mixSessionActive?() != true && !djRemoteSuspended
    }

    /// Turn the session's DJ Mode on/off. ON turns Mix Mode on (its buffering), seeds the
    /// selector, re-plans the upcoming rows, and takes the current local row into the DSP (armed,
    /// leveled). OFF disarms and levels back to 0 dB; the current track keeps playing as it is.
    func setDJMode(_ on: Bool) {
        guard isRunning, djMode.enabled != on, Self.mixModeSupported || !on else { return }
        djMode.enabled = on
        rememberModes()
        DJMode.log("mode \(on ? "ON" : "OFF") session=\(sessionId) song=\(currentSongId ?? "-")")
        if on {
            if !mixMode.enabled { setMixMode(true) }
            if djMode.planner == nil {
                djMode.planner = DJSetPlanner.State(seed: AutoTransition.fxSeed(firstSongId: queue.first?.id, count: queue.count))
            }
            djFxPrng = djMode.planner?.seed ?? 0
            djMembershipLoaded = false
            applyDJOnTrackStart(liveClock: true)   // membership, the first plan, engage + arm + level
        } else {
            djReplanTask?.cancel(); djReplanTask = nil
            (loudnessCache ?? .shared).cancelAll()
            dsp?.disarmDJ()
            djDropExit()
            dsp?.setLevelingStatus(.inactive)
            analysis.cancelPending()
            if mixEngaged { dsp?.setLevel(db: 0, ramp: true) }
        }
        scheduleStemLockReplan()   // DJ Mode orders the download lane's stems
        persistSession()
    }

    func toggleDJMode() { setDJMode(!djMode.enabled) }

    /// A new run in remembered DJ Mode: only the state — like a restored session, the first track
    /// start does the rest (`applyDJOnTrackStart`: membership, plan, engage, arm, level).
    private func startInRememberedDJMode(_ m: NPModeMemory) {
        guard m.dj, Self.mixModeSupported else { return }
        mixMode.enabled = true             // DJ implies Mix Mode
        djMode.enabled = true
        djMode.planner = DJSetPlanner.State(seed: AutoTransition.fxSeed(firstSongId: queue.first?.id, count: queue.count))
        djFxPrng = djMode.planner?.seed ?? 0
        DJMode.log("mode ON (remembered) session song=\(currentSongId ?? "-")")
    }

    /// New session / stop: DJ Mode off, its selector state forgotten. Never writes the memory.
    private func resetDJMode() {
        if djMode.enabled {
            DJMode.log("mode cleared (session ended / new session)")
            (loudnessCache ?? .shared).cancelAll()
        }
        djMode = DJModeState()
        djReplanTask?.cancel(); djReplanTask = nil
        djMembershipTask?.cancel(); djMembershipTask = nil
        djMembership = [:]
        djMembershipLoaded = false
        djTextureRun = nil
        djLastDecline = nil
        djSkipPending = nil
        djSkipOwed = nil
        djPlannedFacts = [:]
        djReplanPendingReason = nil
        dsp?.disarmDJ()
        djDropExit()
        djRide = nil
        djHandPickedUid = nil
        djRowKey = nil
        dsp?.setLevelingStatus(.inactive)
    }

    /// Observe the Remote seam: attaching SUSPENDS DJ Mode at once (the arm and any leveling
    /// go; a transition in flight finishes its cut through the host's refusal); the session
    /// ending RESUMES it on the playing row, exactly like turning DJ Mode on.
    @MainActor
    private func observeRemoteSessionForDJ() {
        withObservationTracking {
            _ = remoteSessionActive?()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeRemoteSessionForDJ()
                guard self.djMode.enabled, self.isRunning else { return }
                self.prefetchRevision &+= 1
                if self.djRemoteSuspended {
                    DJMode.log("remote session attached — DJ Mode paused")
                    self.djReplanTask?.cancel(); self.djReplanTask = nil
                    self.dsp?.disarmDJ()
                    self.djDropExit()
                    self.dsp?.setLevelingStatus(.inactive)
                    if self.mixEngaged { self.dsp?.setLevel(db: 0, ramp: true) }
                } else {
                    DJMode.log("remote session ended — DJ Mode resumes")
                    self.applyDJOnTrackStart(liveClock: true)
                }
            }
        }
    }

    /// What the Now Playing Mix panel's DJ status shows — the SAME predicates the transition
    /// decision uses (`djEndReason`), so it never promises a mix that won't happen.
    var djIndicator: DJMode.Indicator {
        _ = prefetchRevision
        guard djMode.enabled, isRunning, index < queue.count else { return .off }
        if djRemoteSuspended { return .suspendedRemote }
        guard djActive else { return .suspended }
        if dsp?.djTransitioning == true { return .mixing }
        if let reason = djEndReason() {
            switch reason {
            case .lastSong: return .lastTrack
            case .setRepeats: return .noMix("set repeats")
            default: return .noMix(reason.chipWords)
            }
        }
        let next = queue[index + 1]
        if rowWillPlayLocally(next) { return .nextReady }
        return .bufferingNext(prefetchProgress?(laneAudioId(next, isCurrent: false)))
    }

    /// Why the END of the current row will NOT be a DJ transition (nil ⇒ it can, once the next
    /// row is a complete local file). One list for the decision, the fade-start re-check and the
    /// chip.
    enum DJEndReason: String {
        case transitionsOff = "transitions off"
        case repeating = "repeat"
        case halted = "halted"
        case lastSong = "last song"
        case setRepeats = "set repeats"
        case albumRun = "album run"
        case albumStarts = "next starts an album side"
        case plain = "plain row"

        /// The chip's words after "DJ — ".
        var chipWords: String {
            switch self {
            case .transitionsOff: return "transitions off"
            case .repeating: return "repeating this song"
            case .halted: return "paused"
            case .lastSong: return "last song"
            case .setRepeats: return "set repeats"
            case .albumRun: return "album plays through"
            case .albumStarts: return "album side next"
            case .plain: return "this song ends as is"
            }
        }
    }

    /// `forSkip`: a ⏭ — an explicit skip overrides repeat-one / a row's repeat count (next means
    /// next — the Mix tab's convention) and is itself the listener lifting a cascade halt.
    private func djEndReason(forSkip: Bool = false) -> DJEndReason? {
        guard index < queue.count else { return .lastSong }
        guard djModeSettings().transitions else { return .transitionsOff }
        if !forSkip {
            guard effectiveRepeatMode != .one, currentPlaysRemaining <= 1 else { return .repeating }
            guard !pausedByCascade else { return .halted }
        }
        guard index + 1 < queue.count else { return effectiveRepeatMode == .all ? .setRepeats : .lastSong }
        if djCurrentInAlbumRun() { return .albumRun }
        if djRowStartsAlbumRun(index + 1) { return .albumStarts }
        guard mixEngaged else { return .plain }
        return nil
    }

    // MARK: DJ — vinyl album runs (np-dj-mode §9: DJ never breaks end-to-end album play)

    /// The CURRENT row plays from a shared album side (on the AVPlayer's file or the DSP's slice)
    /// and the next row is the record's next song — the side glides on (`glideInSameFile`).
    private func djCurrentInAlbumRun() -> Bool {
        guard index < queue.count, let np = rips.nowPlaying, let start = np.startMs, queue[index].matches(np.songId)
        else { return false }
        let cur = queue[index]
        guard let tl = albumTimeline(forSong: cur.id), tl.segment(for: SongVariant.baseId(cur.id))?.startMs == start
        else { return false }
        return albumRun(cur, in: tl).next != nil
    }

    /// Rows `i` and `i + 1` are neighbouring songs of ONE shared album file (in record order).
    private func djAlbumLinked(_ i: Int, timelines: inout [String: AlbumFileTimeline?]) -> Bool {
        guard i >= 0, i + 1 < queue.count else { return false }
        let a = SongVariant.baseId(queue[i].id), b = SongVariant.baseId(queue[i + 1].id)
        guard let ea = rips.manifest[a], ea.startMs != nil, let eb = rips.manifest[b], eb.startMs != nil,
              ea.key == eb.key else { return false }
        if timelines[ea.key] == nil { timelines[ea.key] = .some(albumTimeline(forSong: a)) }
        guard let tl = timelines[ea.key] ?? nil else { return false }
        return tl.next(after: a)?.songId == b
    }

    /// Row `i` begins an album run (it and the row after it are neighbouring songs on a side).
    /// A DJ transition never mixes INTO one: the side starts from the record (its lead-in, then
    /// the glide) — the one exception would cost a reload at its first song boundary.
    private func djRowStartsAlbumRun(_ i: Int) -> Bool {
        var tls: [String: AlbumFileTimeline?] = [:]
        return djAlbumLinked(i, timelines: &tls)
    }

    /// A track just started (same turn as its source hand-over — see `applyLocksOnTrackStart`):
    /// with DJ Mode on, a local row goes to the DSP at once (so its end can mix), armed and
    /// leveled. A row the DSP can't own (Apple Music, a plain stream, a live capture) plays as it
    /// is — its end is a normal advance. An album-run row stays on the AVPlayer (the glide).
    private func applyDJOnTrackStart(resumeAtMs: Int? = nil, liveClock: Bool = false, rampLevel: Bool? = nil) {
        guard djMode.enabled, isRunning, index < queue.count, !isHeldForResume else { return }
        let it = queue[index]
        guard djActive else {
            DJMode.log("track song=\(it.id) → SUSPENDED (\(djRemoteSuspended ? "Remote session" : "Mix tab live"))")
            return
        }
        // Every advance re-plans what comes next (np-dj-mode §4) — a DJ transition's, a skip's,
        // a normal end's, an album glide's, the first ▶ after a restore.
        loadDJMembership()
        djReplan(reason: "track")
        if !mixEngaged {
            if djCurrentInAlbumRun() {
                DJMode.log("track song=\(it.id) → album run (the side plays through on the record)")
                return
            }
            guard dsp != nil, currentTrackMixable, coordinator.activeBackend != .appleMusic else {
                let why = coordinator.activeBackend == .appleMusic ? "Apple Music" : (player.isLive ? "live capture" : "not a local file")
                DJMode.log("track song=\(it.id) → plain (\(why)) — its end is a normal advance")
                return
            }
            engageMix(atSeconds: liveClock ? nil : (resumeAtMs.map { Double($0) / 1000 } ?? 0),
                      play: !player.pausedByListener)
        }
        guard mixEngaged else {
            DJMode.log("track song=\(it.id) → plain (DSP refused the file)")
            return
        }
        armDJ()
        applyDJLeveling(ramp: rampLevel ?? liveClock)
        djAnalyzeUpcoming()
    }

    private func armDJ() {
        guard let dsp, mixEngaged, djActive else { return }
        dsp.armDJ(lead: djTimings().lead, begin: { [weak self] in self?.djBuildTransition() },
                  blend: djModeSettings().stemBlends || djModeSettings().bassSwap
                      ? { [weak self] in self?.djMakeTransition(skipFade: nil, blendOnly: true) } : nil)
    }

    /// The DSP's DJ hooks (re-armed whenever the DSP seam is set).
    private func wireDJHooks() {
        dsp?.onDJFadeStart = { [weak self] id in self?.djAdvanceAtFadeStart(id) ?? false }
        dsp?.onDJTouched = { [weak self] in self?.djRideOut() }
        dsp?.onDJGain = { [weak self] delta in self?.djNoteVolume(delta: delta) }
        dsp?.onDJSeek = { [weak self] seconds in self?.djNoteSeek(to: seconds) }
        dsp?.onDJJumpedAhead = { [weak self] seconds in self?.djRide?.skipped += seconds }
        // Called every watch tick near the sound's end: only an early exit is re-judged.
        dsp?.onDJEndNear = { [weak self] in
            guard let self, let dsp = self.dsp, let exit = self.djRide?.exit,
                  dsp.currentTime > exit - self.djExitMargin else { return }
            self.applyDJSoundEnd()
        }
        dsp?.onDJIncomingEngaged = { [weak self] id, url, startMs in self?.djIncomingEngaged(id, url: url, startMs: startMs) }
        dsp?.onDJIncomingFailed = { [weak self] id in self?.djIncomingFailed(id) }
        dsp?.onDJSkipCut = { [weak self] playing in
            guard let self, self.djSkipPending != nil, self.index < self.queue.count else { return }
            self.djSkipPending = nil
            self.djSkipOwed = (self.queue[self.index].uid, false, false)
            // (after the cut, and the listener's own seek or pad press, has finished)
            if playing { Task { @MainActor [weak self] in self?.djPayOwedSkipIfItMaySound() } }
        }
        dsp?.onDJResumeOwed = { [weak self] afterInterruption in
            guard let self, self.djOwedRowIsCurrent else { return false }
            if self.djOwedListenerPaused { return true }
            // A call coming in: nothing starts, the press waits for the interruption's end. At
            // that end the system's word beats `interruptionHoldsAudio`, which may lag. (The
            // listener's own ▶ pays it in `routeListenerPlayPause`.)
            if !afterInterruption, self.player.interruptionHoldsAudio {
                self.dsp?.djResumeAfterInterruption()
                return true
            }
            self.djPayOwedSkip(mix: false)
            return true
        }
        dsp?.onDJBlendDone = { [weak self] in
            guard self?.djSkipOwed?.mix == true else { return }
            Task { @MainActor [weak self] in
                // The blend's stems change back to the whole song first.
                for _ in 0..<20 where self?.dsp?.djStemsSettling == true { try? await Task.sleep(nanoseconds: 50_000_000) }
                self?.djPayOwedSkipIfItMaySound()
            }
        }
        dsp?.onDJDeclined = { [weak self] reason in
            guard let self, self.index < self.queue.count else { return }
            // A refused stem blend is not asked for again: this song ends with the crossfade.
            if reason.hasPrefix("blend:") { self.djBlendRefused = self.queue[self.index].uid }
            // (a refused bass swap: the crossfade)
            if reason.hasPrefix("swap:") { self.djSwapRefused = self.queue[self.index].uid }
            self.djDecline(self.queue[self.index].id, reason)
        }
        dsp?.onDJTransitionEnded = { [weak self] id, how in
            DJMode.log("transition end \(id.map { "song=\($0) " } ?? "")how=\(how)")
            // A cut or dropped blend never reports done: the press waiting on it is paid now.
            if self?.djSkipOwed?.mix == true, how == "cut" || how.hasPrefix("end") {
                self?.djSkipOwed?.mix = false
                Task { @MainActor [weak self] in self?.djPayOwedSkipIfItMaySound() }
            }
            self?.djSkipPending = nil
            self?.prefetchRevision &+= 1
        }
    }

    /// Test seams for the owed ⏭'s backstop.
    @ObservationIgnored var djBackstopOffForTesting = false
    func djOweSkipForTesting() {
        if index < queue.count { djSkipOwed = (queue[index].uid, false, false) }
    }

    private var djOwedRowIsCurrent: Bool {
        guard let owed = djSkipOwed, isRunning, !isSingleActive, index < queue.count else { return false }
        return queue[index].uid == owed.uid
    }

    /// A ⏭ waiting to move the set (a Remote ▶ / Next must not claim it happened).
    var isSkipOwed: Bool { djOwedRowIsCurrent }

    /// Pay it now unless that would start audio: held, paused, or the Mix tab is live.
    private func djPayOwedSkipIfItMaySound() {
        guard let owed = djSkipOwed, djOwedRowIsCurrent, !isHeldForResume, mixSessionActive?() != true,
              !player.interruptionHoldsAudio,
              mixEngaged ? dsp?.isPlaying == true : isAudiblyPlaying else { return }
        djPayOwedSkip(mix: owed.mix)
    }

    /// The press was reported when it was made: this only moves the set. `mix`: crossfade out.
    private func djPayOwedSkip(mix: Bool) {
        guard let owed = djSkipOwed, djOwedRowIsCurrent else { return }
        djSkipOwed = nil
        exitHoldIfNeeded()
        if mix, djSkipMix(fast: owed.fast, reported: true) { return }
        DJMode.log("skip owed → advance")
        dsp?.djNoteOwedPaid()
        advanceToNext(.user)
    }

    private func djDecline(_ songId: String, _ reason: String) {
        guard djLastDecline?.songId != songId || djLastDecline?.reason != reason else { return }
        djLastDecline = (songId, reason)
        DJMode.log("declined song=\(songId) \(reason) → normal advance")
    }

    // MARK: DJ — the transition decision

    /// The facts for a row: the catalog's (seam), with the burned item's BPM / Camelot filling gaps.
    private func djFacts(_ it: Item) -> DJMode.SongFacts? {
        var f = djSongFacts?(it.id) ?? DJMode.SongFacts()
        let burned = burns.items[it.resolveId] ?? burns.items[it.id]
        if f.bpm == nil || (f.bpm ?? 0) <= 0, let b = burned?.bpm, b > 0 { f.bpm = b }
        if f.camelot == nil, let c = burned?.camelot { f.camelot = c }
        // On-device analysis fills what the catalog / server lacks — full > a CONFIDENT quick
        // hint > nothing; it never overrides a measured value (`AudioAnalysis.bpm` ladder).
        if f.bpm == nil || f.camelot == nil {
            var res = analysis.cache.results(songId: it.resolveId)
            if res.full == nil, res.quick == nil { res = analysis.cache.results(songId: it.id) }
            f.bpm = AudioAnalysis.bpm(measured: f.bpm, full: res.full, quick: res.quick).value
            f.camelot = AudioAnalysis.camelot(measured: f.camelot, full: res.full, quick: res.quick).value
        }
        return f == DJMode.SongFacts() ? nil : f
    }

    /// The BPM to beat-match on: the measured grid's, else the catalog's.
    private func djBeat(_ it: Item, _ facts: DJMode.SongFacts?) -> AutoTransition.BeatRef {
        let grid = burns.beatGrid(forSong: it.resolveId) ?? burns.beatGrid(forSong: it.id)
        let bpm = grid?.bpm.flatMap { $0 > 0 ? $0 : nil } ?? facts?.bpm.flatMap { $0 > 0 ? $0 : nil }
        return AutoTransition.BeatRef(bpm: bpm, firstDownbeatMs: grid?.firstDownbeatMs)
    }

    /// The COMPLETE local file `it` would play from right now (the start's own lookup — burned
    /// edition ladder, studio / profile, the lane's finished cut), with its scope held. nil ⇒ not
    /// local (yet) — the transition declines.
    private func djLocalSource(_ it: Item) -> (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?)? {
        if StudioFactory.isStudioId(it.id) {
            guard let r = studioResolve?(it.id) else { return nil }
            return (r.url, r.release, nil, nil)
        }
        if ProfileSourceStore.isProfileSongId(it.id) {
            guard let r = profileResolve?(it.id) else { return nil }
            return (r.url, r.release, nil, nil)
        }
        if let res = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision) {
            let start = burns.startMs(forSong: res.id)
            return (res.url, res.release, start, sliceLengthMs(it, startMs: start))
        }
        if localLaneWanted || mixModeBuffering, let url = prefetchedCutFile?(laneAudioId(it, isCurrent: false)) {
            return (url, nil, nil, it.lengthMs)
        }
        return nil
    }

    /// The DJ incoming for a row. The row's STEM KEY rides with it: a locked clean-only explicit song
    /// engages (and loads stems) under `<base>_clean`, never the base song's stems.
    static func djIncoming(_ next: Item, source src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?),
                           beat: AutoTransition.BeatRef, levelDb: Double, startSeconds: Double = 0) -> NowPlayingDSP.DJIncoming {
        NowPlayingDSP.DJIncoming(songId: next.id, stemKey: next.stemKey, url: src.url, startMs: src.startMs,
                                 lengthMs: src.lengthMs, release: src.release, beat: beat, levelDb: levelDb,
                                 startSeconds: startSeconds)
    }

    /// The FX texture for this transition — the same one held for 3–5 transitions, then re-rolled
    /// (`AutoTransition.rollTexture`, deterministic from the session seed).
    private func nextDJTexture() -> (effect: MixEngine.Effect, peak: Double) {
        if djTextureRun == nil || (djTextureRun?.left ?? 0) <= 0 {
            let t = AutoTransition.rollTexture(&djFxPrng)
            djTextureRun = (MixEngine.mixEffect(t.effect), t.peak, t.run)
        }
        djTextureRun!.left -= 1
        return (djTextureRun!.effect, djTextureRun!.peak)
    }

    /// The DSP's lead-window watch asks for the transition out of the current song. nil
    /// declines (logged once per song + reason) — the song ends with the normal advance.
    private func djBuildTransition() -> NowPlayingDSP.DJTransition? { djMakeTransition(skipFade: nil) }

    /// The transition out of the current row into the next: the end-of-song mix (`skipFade` nil —
    /// `advancePlan` on the runway left) or a ⏭ (`immediatePlan`: no pre-roll, a `skipFade`
    /// crossfade — the Mix tab's Skip). nil declines (logged once per song + reason).
    private func djMakeTransition(skipFade: Double?, blendOnly: Bool = false, skipFast: Bool = false,
                                  allowBlend: Bool = true) -> NowPlayingDSP.DJTransition? {
        guard djActive, isRunning, !isHeldForResume, index < queue.count, mixEngaged, let dsp else { return nil }
        let cur = queue[index]
        let cfg = djModeSettings()
        func decline(_ r: String) -> NowPlayingDSP.DJTransition? {
            djDecline(cur.id, skipFade == nil ? r : "skip: \(r)"); return nil
        }
        // (`blendOnly`: asked ahead of the crossfade's window, which says its own declines.)
        if let reason = djEndReason(forSkip: skipFade != nil) { return blendOnly ? nil : decline(reason.rawValue) }
        let next = queue[index + 1]
        guard let src = djLocalSource(next) else { return blendOnly ? nil : decline("next not local") }
        guard mayStartRow(index + 1) else {
            src.release?()
            return blendOnly ? nil : decline("blind: incoming not allowed")
        }
        let t = djTimings()
        let mixGlide = cfg.tempoMatch || cfg.keyMatch
        let fa = djFacts(cur), fb = djFacts(next)
        let ba = djBeat(cur, fa), bb = djBeat(next, fb)
        let level = cfg.volumeLeveling ? (djLevelDb(next.id, url: src.url, startMs: src.startMs, lengthMs: src.lengthMs) ?? 0) : 0
        let head = djSpan(next.id, url: src.url, startMs: src.startMs, lengthMs: src.lengthMs)?.djStartSeconds ?? 0
        func blended(_ blend: DJBlend, _ grids: (out: BeatFit, inc: BeatFit), _ startSeconds: Double)
            -> NowPlayingDSP.DJTransition {
            var incoming = Self.djIncoming(next, source: src, beat: grids.inc.ref, levelDb: level,
                                           startSeconds: startSeconds)
            incoming.jumpSeconds = blend.entrySeconds
            incoming.chorusSeconds = blend.chorusSeconds
            incoming.topBeat = blend.topBeat?.ref ?? bb
            let plan = AutoTransition.blendPlan(lengthSeconds: blend.schedule.lengthSeconds,
                                                preRollSeconds: blend.preRollSeconds, glideSeconds: t.glide)
            return NowPlayingDSP.DJTransition(plan: plan, outRate: blend.outRate, outPitch: 0,
                                              inRate: blend.inRate, inPitch: blend.inPitch, texture: nil,
                                              outgoingBeat: grids.out.ref, incoming: incoming,
                                              locksThroughMix: cfg.locksThroughMix, blend: blend,
                                              fallbackFadeSeconds: skipFade.map {
                                                  min($0, max(1, dsp.djSecondsLeft - blend.preRollSeconds - 0.5))
                                              } ?? t.fade)
        }
        var unmeasured = false      // stems are there, their levels not yet
        // A ⏭ is blended only while the song sounds; a refusal of the end's blend isn't its own.
        if allowBlend, cfg.stemBlends,
           skipFade == nil ? djBlendRefused != cur.uid : dsp.isPlaying && !dsp.isBuffering {
            switch djStemBlend(cur, next, src: src, facts: (fa, fb), levelDb: level, head: head,
                               skip: skipFade.map { (seconds: $0, fast: skipFast) }) {
            case .go(let blend, let grids, let startSeconds):
                return blended(blend, grids, startSeconds)
            case .wait:
                src.release?()
                return nil
            case .no(let why):
                unmeasured = why == "not measured"
                if !blendOnly, why != "no stems" {
                    DJMode.log("no \(skipFade == nil ? "" : "skip ")blend song=\(cur.id) \(why)")
                }
            }
        }
        // Rung 2, at a song's end only (a ⏭ keeps the stem swap or today's crossfade).
        if allowBlend, skipFade == nil, cfg.bassSwap, djSwapRefused != cur.uid {
            switch djBassSwap(cur, next, src: src, facts: (fa, fb), levelDb: level, head: head,
                              holdForStems: unmeasured) {
            case .go(let blend, let grids, let startSeconds):
                return blended(blend, grids, startSeconds)
            case .wait:
                src.release?()
                return nil
            case .no(let why):
                if !blendOnly, why != "no beat grid" { DJMode.log("no bass swap song=\(cur.id) \(why) → crossfade") }
            }
        }
        if blendOnly {
            src.release?()
            return nil
        }
        // The outgoing's EFFECTIVE tempo (the listener may have moved its rate) meets the incoming's.
        let g = mixGlide
            ? AutoTransition.glideParams(fromCamelot: cfg.keyMatch ? fa?.camelot : nil,
                                         toCamelot: cfg.keyMatch ? fb?.camelot : nil,
                                         fromBPM: cfg.tempoMatch ? ba.bpm.map { $0 * dsp.rate } : nil,
                                         toBPM: cfg.tempoMatch ? bb.bpm : nil)
            : AutoTransition.identityGlide
        // `advancePlan`'s 1.12 headroom assumes the outgoing speeds up ≤ 12 %; a bigger tempo
        // meet (up to √2) eats the runway faster — plan on the runway it really has, so the
        // outgoing never runs out before the fade lands.
        let plan: AutoTransition.Plan
        if let skipFade {
            // Never fade longer than the outgoing has left to play (a 15 s skip 8 s from the end
            // would sweep the incoming up against silence).
            let runway = dsp.djSecondsLeft * min(1, 1.12 / max(1, g.outRate))
            plan = AutoTransition.immediatePlan(fadeSeconds: min(skipFade, max(1, runway - 0.5)), baselineFadeSeconds: t.fade,
                                                glideSeconds: t.glide, fxGlide: cfg.effectSweeps, mixGlide: mixGlide)
        } else {
            let left = dsp.djSecondsLeft * min(1, 1.12 / max(1, g.outRate))
            plan = AutoTransition.advancePlan(secondsLeft: left, fadeSeconds: t.fade,
                                              glideSeconds: t.glide, fxGlide: cfg.effectSweeps, mixGlide: mixGlide)
        }
        let incoming = Self.djIncoming(next, source: src, beat: bb, levelDb: level, startSeconds: head)
        var texture = cfg.effectSweeps ? nextDJTexture() : nil
        // A sweep never takes a locked effect: that blend goes without one.
        if cfg.locksThroughMix, fxLock.enabled, let t = texture, fxLock.effects[t.effect.rawValue]?.on == true {
            texture = nil
        }
        return NowPlayingDSP.DJTransition(plan: plan, outRate: g.outRate, outPitch: g.outPitch,
                                          inRate: g.inRate, inPitch: g.inPitch,
                                          texture: texture,
                                          outgoingBeat: ba, incoming: incoming,
                                          locksThroughMix: cfg.locksThroughMix)
    }

    // MARK: DJ — the stem blend's facts (np-dj-vibe §4.4)

    private enum DJStemBlend {
        case no(String), wait, go(DJBlend, grids: (out: BeatFit, inc: BeatFit), startSeconds: Double)
    }

    /// Rung 1 of the ladder: can the song playing leave on a stem swap into `next`, and is it time?
    private func djStemBlend(_ cur: Item, _ next: Item,
                             src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?),
                             facts: (DJMode.SongFacts?, DJMode.SongFacts?),
                             levelDb: Double, head: Double,
                             skip: (seconds: Double, fast: Bool)? = nil) -> DJStemBlend {
        let cfg = djModeSettings()
        guard let dsp, let outKeyId = dsp.stemSongId,
              burns.stemsBurned(forSong: outKeyId) || djProfileStems(outKeyId) else { return .no("no stems") }
        let lockCarries = cfg.locksThroughMix && stemLock.wantsStems
        let incParts: Set<StemPart> = djStemParts(next.stemKey)
        guard !incParts.isEmpty else { return .no("no stems") }
        guard djDeviceAllowsBlend() else { return .no("low power or heat") }
        guard cfg.tempoMatch else { return .no("tempo match off") }
        guard abs(dsp.rate - 1) < 0.005, abs(dsp.pitch) < 0.01 else { return .no("tempo or pitch moved") }
        func lock(_ muted: Set<String>, _ volumes: [String: Double]) -> [StemPart: Double] {
            Dictionary(uniqueKeysWithValues: StemPart.allCases.map {
                ($0, muted.contains($0.stemName) ? 0 : volumes[$0.stemName] ?? 1)
            })
        }
        let (pair, outMap, incMap, startSeconds) = djBlendRequest(cur, next, src: src, facts: facts,
                                                                  levelDb: levelDb, head: head)
        var r = pair
        r.outStems = djStemParts(outKeyId)
        r.incStems = incParts
        if dsp.stemsOnAir { r.outLock = lock(dsp.mutedStems, dsp.stemVolumes) }
        if lockCarries { r.incLock = lock(Set(stemLock.muted), stemLock.volumes) }
        if let skip {
            // A ⏭ leaves from here: to the sound's end (not the early exit), on whichever of the
            // song's fitted stretches holds the next few bars.
            if dsp.djSoundEnd == djExitSeconds { r.exit = dsp.duration }
            for place in ["early", "out", "in"] {
                r.outGrid = outMap?.beatFits?[place]
                r.outPower = outMap?.stemPower[place] ?? outMap?.stemPower["out"]
                guard let blend = DJBlendTiming.skip(r, fadeSeconds: skip.seconds, fast: skip.fast),
                      let out = r.outGrid, let inc = r.incGrid else { continue }
                return .go(blend, grids: (out, inc), startSeconds: startSeconds)
            }
            return .no("no beat within a bar")
        }
        // Entering for its second chorus, when every rule allows it; else from the top.
        if let m = incMap, let chorus = m.chorusEntryMs, let grid = m.beatFits?["jump"],
           let power = m.stemPower["jump"], djMayJump(into: next, after: cur) {
            var j = r
            j.chorus = Double(chorus) / 1000
            j.incGrid = grid
            j.incPower = power
            switch djJumpMemo.answer(j) {
            case .go(var blend):
                blend.topBeat = r.incGrid
                if let out = j.outGrid { return .go(blend, grids: (out, grid), startSeconds: startSeconds) }
            case .wait: return .wait
            case .no: break
            }
        }
        switch djBlendMemo.answer(r) {
        case .no(let why): return .no(why)
        case .wait: return .wait
        case .go(let blend):
            guard let out = r.outGrid, let inc = r.incGrid else { return .no("no beat grid") }
            return .go(blend, grids: (out, inc), startSeconds: startSeconds)
        }
    }

    /// Rung 2: two full songs trading their low ends. Needs beats on both, no stems.
    private func djBassSwap(_ cur: Item, _ next: Item,
                            src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?),
                            facts: (DJMode.SongFacts?, DJMode.SongFacts?),
                            levelDb: Double, head: Double, holdForStems: Bool) -> DJStemBlend {
        guard let dsp else { return .no("no deck") }
        guard djModeSettings().tempoMatch else { return .no("tempo match off") }
        guard abs(dsp.rate - 1) < 0.005, abs(dsp.pitch) < 0.01 else { return .no("tempo or pitch moved") }
        let (pair, _, _, startSeconds) = djBlendRequest(cur, next, src: src, facts: facts, levelDb: levelDb, head: head)
        var r = pair
        r.holdForStems = holdForStems
        switch djSwapMemo.answer(r, using: DJBlendTiming.bassSwap) {
        case .no(let why): return .no(why)
        case .wait: return .wait
        case .go(let blend):
            guard let out = r.outGrid, let inc = r.incGrid else { return .no("no beat grid") }
            return .go(blend, grids: (out, inc), startSeconds: startSeconds)
        }
    }

    /// What both blends know of the pair: where the deck is, the keys, the two maps' beats,
    /// word times and levels, and where the arriving song starts.
    private func djBlendRequest(_ cur: Item, _ next: Item,
                                src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?),
                                facts: (DJMode.SongFacts?, DJMode.SongFacts?), levelDb: Double, head: Double)
        -> (DJBlendTiming.Request, outMap: SongMap?, incMap: SongMap?, startSeconds: Double) {
        let cfg = djModeSettings()
        guard let dsp else { return (DJBlendTiming.Request(), nil, nil, head) }
        var r = DJBlendTiming.Request()
        r.position = dsp.currentTime
        r.exit = min(dsp.djSoundEnd ?? dsp.duration, dsp.duration)
        r.outKey = facts.0?.camelot
        r.incKey = facts.1?.camelot
        r.bendKeys = cfg.keyMatch
        let seg = djCurrentSegment(cur)
        let outMap = rips.nowPlaying.flatMap { djLoudnessKey(cur.id, url: $0.url, startMs: seg.startMs, lengthMs: seg.lengthMs) }
            .flatMap { djSongMap($0) }
        let incMap = djLoudnessKey(next.id, url: src.url, startMs: src.startMs, lengthMs: src.lengthMs)
            .flatMap { djSongMap($0) }
        if let m = outMap {
            // Leaving early: the beats and the level measured there, not at the song's end.
            let early = dsp.djSoundEnd != nil && dsp.djSoundEnd == djExitSeconds
            r.outMustHold = early   // those beats are fitted mid-song: they must reach the exit
            r.outGrid = (early ? m.beatFits?["early"] : nil) ?? m.beatFits?["out"]
            r.outBarsTrusted = m.trust.bars
            if m.trust.vocalEnd { r.vocalEnd = m.vocalEndMs.map { Double($0) / 1000 } }
            r.outPower = (early ? m.stemPower["early"] : nil) ?? m.stemPower["out"]
        }
        // The arriving song starts on a bar line of its own when one is near its entry.
        var startSeconds = head
        if let m = incMap {
            r.incPower = m.stemPower["in"]
            r.incGrid = m.beatFits?["in"]
            r.incBarsTrusted = m.trust.bars
            if let grid = r.incGrid {
                let line = grid.line(atOrAfter: head)
                if line - head < 8 { startSeconds = line }
            }
            if m.trust.vocalEnd {
                r.incFirstVocal = m.vocalSpans.first { Double($0.endMs) / 1000 > startSeconds }
                    .map { max(startSeconds, Double($0.startMs) / 1000) }   // (entered mid-phrase)
            }
        }
        r.incStart = startSeconds
        let outLevel = cfg.volumeLeveling ? dsp.levelTargetDb : 0
        r.headroomDb = BlendLoudness.maxLevelPlusMakeupDb - max(outLevel, levelDb)
        r.glideSeconds = djTimings().glide
        return (r, outMap, incMap, startSeconds)
    }

    /// May the next song start at its second chorus? Never the listener's own pick, a song they
    /// like or have not heard, a repeat, or with the voice off. (The first song of a set is never
    /// mixed into, and an album run has no DJ transition.)
    func djMayJump(into next: Item, after cur: Item) -> Bool {
        djModeSettings().jumpIn && djJumps.mayJump
            && !next.djUserNext && djHandPickedUid != next.uid
            && effectiveRepeatMode != .one && CollectionMembership.normalizedRepeat(next.repeatCount) <= 1
            && SongVariant.baseId(next.id) != SongVariant.baseId(cur.id)
            && !djVocalsOff() && !djIsLiked(next.id) && djHeardForJump(next, after: cur)
    }

    /// `djHeardBefore` reads all of History, and the plan asks about once a second.
    private func djHeardForJump(_ next: Item, after cur: Item) -> Bool {
        let key = "\(cur.uid) \(next.uid)"
        if let m = djHeardMemo, m.key == key { return m.heard }
        let heard = djHeardBefore(next.id)
        djHeardMemo = (key, heard)
        return heard
    }

    /// Test seam: a transition has been made.
    func djNoteTransitionForTesting(jumped: Bool) { djJumps.note(jumped: jumped) }
    /// Test seam: where the stretch now being heard began (song ms).
    var performanceSpanFromMsForTesting: Int? { perf.open?.spanFromMs }
    /// TEST SEAM: where the last stretch the open play counts as heard ends.
    var performanceHeardToMsForTesting: Int? { perf.open?.heard.last?.toMs }

    /// Test seam: where the open performance play begins (song ms).
    var performanceOpenFromMsForTesting: Int? {
        perf.open.map { $0.heard.first?.fromMs ?? $0.pendingFromMs ?? $0.spanFromMs }
    }

    private func djProfileStems(_ stemKey: String) -> Bool {
        ProfileSourceStore.isProfileSongId(stemKey) && dsp?.profileStemResolve?(stemKey) != nil
    }

    /// The parts of a song that are on disk.
    private func djStemParts(_ stemKey: String) -> Set<StemPart> {
        var names: [String] = []
        if ProfileSourceStore.isProfileSongId(stemKey), let u = dsp?.profileStemResolve?(stemKey) {
            names = Array(u.keys)
        } else if let got = burns.localStemPartURLs(forSong: stemKey) {
            names = Array(got.urls.keys)
            got.release?()
        }
        return Set(StemPart.allCases.filter { names.contains($0.stemName) })
    }

    /// A ⏭ now would be ignored: a skip's mix is starting, or the new song is still fading in.
    /// A remote waits for this instead of losing the skip.
    var isSkipBlending: Bool {
        guard djActive, isRunning, mixEngaged, !isHeldForResume, let dsp else { return false }
        return djSkipPending != nil || djSkipOwed?.mix == true || (dsp.djPhase == .fade && !dsp.djBlending)
    }

    /// ⏭ with DJ Mode on (np-dj-mode §3 transport) — the Mix tab's Skip on the Now Playing
    /// decks. True when the skip was taken here; false ⇒ the caller's immediate advance (DJ off or
    /// suspended, the current row not on the DSP, the next row not a complete local file, the
    /// last row, an album side, Transitions off …).
    ///  • idle — a stem blend from the next bar line when both songs have stems and beats; else a
    ///    transition NOW: no pre-roll, a `fade`-second crossfade, the glide / FX as at a song's end;
    ///  • pre-roll (the end-of-song mix is ramping in, not yet advanced) — the fade starts now;
    ///  • fade — ignored (the advance already happened; a second jump would yank the fader);
    ///    a stem blend brings the new song in; a ⏭'s own blend brings it in, then mixes out of it;
    ///  • post-roll — the glide ends (the listener wins) and the skip mixes out of the new song.
    private func djSkipMix(fast: Bool, reported: Bool = false) -> Bool {
        guard djActive, isRunning, !isHeldForResume, mixEngaged, let dsp, index < queue.count else { return false }
        let fade = fast ? DJMode.fastSkipFadeSeconds : djTimings().skipFade
        switch dsp.djPhase {
        case .fade where dsp.djSkipBlendRunning:
            // The second press: the new song comes fully in over a beat, then is mixed out of.
            guard dsp.isPlaying, djSkipOwed == nil else { return false }
            noteAdvanceAway()
            djSkipOwed = (queue[index].uid, true, fast)
            djOwedListenerPaused = false
            dsp.djRushBlend()
            return true
        case .fade where dsp.djBlending:
            // Before the vocals change hands ⏭ means "get on with it": the new song takes over.
            // After that the new song is the one playing, and ⏭ skips it.
            guard dsp.djBringBlendHome() else { return false }
            DJMode.log("skip mid-blend → the new song takes over song=\(queue[index].id)")
            return true
        case .fade:
            DJMode.log("skip ignored — fade in flight song=\(queue[index].id)")
            return true
        case .preRoll:
            // A ⏭'s blend takes up to a bar to change songs: a second press means two songs.
            if djSkipPending != nil, dsp.djSkipBlendRunning {
                DJMode.log("skip twice → both songs now song=\(queue[index].id)")
                djSkipPending = nil
                dsp.djAbandonForSkip()
                advanceToNext(.user)        // the first press (already reported away)
                return false                // the second, from there
            }
            // A skip's own mix is still landing its 60 ms handover: a second press is the same skip.
            if djSkipPending != nil {
                DJMode.log("skip ignored — a skip mix is starting song=\(queue[index].id)")
                return true
            }
            // Paused: the fade couldn't start until ▶ — drop the mix, the immediate advance skips now.
            guard dsp.isPlaying, let incoming = dsp.djIncomingSongId else {
                dsp.djAbandonForSkip()
                return false
            }
            if !reported { noteAdvanceAway() }
            // Keyed on the RUN's incoming (the queue may have changed under the pre-roll — then the
            // fade start refuses and the skip falls back to the immediate advance).
            djSkipPending = incoming
            // The fade start pins the outgoing at its glide tempo: plan on the runway it really has.
            let runway = dsp.djSecondsLeft / max(1, dsp.djOutRate ?? 1)
            dsp.djSkipDuringPreRoll(fadeSeconds: min(fade, max(1, runway - 0.5)))
            return true
        case .postRoll:
            dsp.djEndPostRollForSkip()
        case .idle:
            break
        }
        // Out of a glide, or a blend just rushed home: a crossfade (the next blend wants neutral).
        var fromGlide = reported
        if dsp.djRateOverlayActive { fromGlide = true }
        guard var spec = djMakeTransition(skipFade: fade, skipFast: fast, allowBlend: !fromGlide) else { return false }
        let from = queue[index].id
        djSkipPending = spec.incoming.songId
        var refusal = dsp.beginDJTransition(spec)
        if let reason = refusal, spec.blend != nil,
           let plain = djMakeTransition(skipFade: fade, allowBlend: false) {
            DJMode.log("skip blend refused (\(reason)) → crossfade song=\(from)")
            spec = plain
            djSkipPending = plain.incoming.songId
            refusal = dsp.beginDJTransition(plain)
        }
        if let reason = refusal {
            djSkipPending = nil
            djDecline(from, "skip: \(reason)")
            return false
        }
        // The listen ends at the press (the tracker reads the outgoing's position — the advance
        // itself lands at the fade start, ~60 ms on).
        if !reported { noteAdvanceAway() }
        DJMode.log("skip song=\(from) → \(spec.incoming.songId) mix fade=\(String(format: "%.1f", spec.plan.fadeSeconds))s\(fast ? " (fast)" : "")")
        return true
    }

    /// FADE START (np-dj-mode §3.3): the advance — the queue index, the card, DeadAirMeter and
    /// the control reset happen NOW, while the outgoing fades out on the tail deck. Refuses (the
    /// outgoing carries on) when the queue moved under the transition, or when anything the
    /// decision checked changed during the pre-roll (repeat-one / a repeat count / the cascade
    /// halt / Transitions off / DJ suspended) — the refusal cuts back cleanly.
    private func djAdvanceAtFadeStart(_ songId: String) -> Bool {
        // A ⏭'s mix: the advance is the listener's skip (np-dj-mode §3 transport).
        let skipPending = djSkipPending != nil
        let isSkip = djSkipPending == songId
        djSkipPending = nil
        if isSingleActive { return false }   // a single owns the sound; a DJ fade start must not move the set
        // A refused fade start while a SKIP is pending still skips — the cut hands the outgoing
        // back first, then the immediate advance (the outgoing was already reported skipped).
        func refuse() -> Bool {
            if skipPending { Task { @MainActor [weak self] in self?.skipAfterRefusedMix() } }
            return false
        }
        guard !skipPending || isSkip else {
            DJMode.log("fade start → \(songId) refused (a skip was pending for another row)")
            return refuse()
        }
        guard djActive, isRunning, mixEngaged, !isHeldForResume, index + 1 < queue.count,
              queue[index + 1].matches(songId), mayStartRow(index + 1) else {
            DJMode.log("fade start → \(songId) refused (the queue moved under the transition)")
            return refuse()
        }
        if let reason = djEndReason(forSkip: isSkip) {
            DJMode.log("fade start → \(songId) refused (\(reason.rawValue) since the transition began)")
            return refuse()
        }
        let from = queue[index]
        // A song left early was heard to its planned end: a play, never a skip.
        if !isSkip, let ride = djRide, ride.uid == from.uid, let exit = ride.exit {
            let ms = Int(exit * 1000) - (ride.jumped ? Int((ride.entrySeconds + ride.skipped) * 1000) : 0)
            onPositionSample?(from.id, ms, ms)
            onDJCut?(from.id)
        }
        djExitSeconds = nil
        DeadAirMeter.shared.transitionBegan(cause: isSkip ? "skip" : "dj")
        DiagLog.shared.log("playback", "advance from=\(from.id) index=\(index)/\(queue.count) via=\(isSkip ? "dj-skip" : "dj")")
        if isSkip { noteUserTransport() }
        waitingForLive = false
        performanceSettle()   // shadow-DJ: sample the outgoing song at the fade start, while it is still the current track
        index += 1
        let incomingFacts = djFacts(queue[index])
        performanceClose(.mixed, transition: isSkip ? .djSkip : .djMix, toSongId: queue[index].resolveId,
                         toBpm: incomingFacts?.bpm, toCamelot: incomingFacts?.camelot)
        noteTransition(isSkip ? .user : .naturalEnd)
        let it = queue[index]
        currentPlaysRemaining = CollectionMembership.normalizedRepeat(it.repeatCount)
        // Anything still pending for the old row stands down (the start paths' discipline).
        playTask?.cancel(); playTask = nil
        startQueued = false
        playGeneration &+= 1
        coordinator.supersedePendingPlay()
        startStallTask?.cancel(); startStallTask = nil
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        resolvingGeneration = nil
        endStartWindow(reason: "dj")
        editionSubstitution = nil
        growingRefusedUid = nil
        lastTouchCovers = false
        handOffOwedUid = nil
        handOffFallback = nil
        clearGrowingCallbacks(dsp)
        growingUid = nil
        growingLeftStream = nil
        loadedAnyDeviceTrack = true
        onTrackRestart?(it.id)
        resetTrackAudible()
        reconcileRipWindow()
        // Tempo / pitch / gain / stems reset per track; the FX Lock's carry is the incoming's.
        dsp?.resetControls()
        if fxLock.enabled, let dsp {
            applyingFXLock = true
            dsp.applyCarriedEffects(fxLock.effects, eq: fxLock.eq)
            applyingFXLock = false
        }
        // The Stem Lock too, in the same turn: the incoming starts on its stems at the locked
        // mutes and gains from its first sample (when the enabled parts are on disk).
        if djModeSettings().locksThroughMix, let dsp {
            if stemLock.wantsStems {
                applyingStemLock = true
                dsp.applyCarriedStemControls(muted: Set(stemLock.muted), volumes: stemLock.volumes)
                applyingStemLock = false
                dsp.setDJIncomingStems(Set(stemLock.enabledParts))
            } else {
                dsp.setDJIncomingStems(nil)
            }
        }
        // The incoming's play opens at the fade start: song time 0, neutral settings, and automated
        // (its glide is the DJ's, not the listener's).
        performanceBegin(it, songMs: dsp?.djPlannedEntry.map { Int($0 * 1000) } ?? 0, settings: .neutral, automated: true)
        return true
    }

    /// The incoming is on the main chain: it owns `nowPlaying` (one history play — a new song),
    /// the card, the arm; the locks apply as at any track start; the selector re-plans.
    private func djIncomingEngaged(_ songId: String, url: URL, startMs: Int?) {
        guard isRunning, index < queue.count, queue[index].matches(songId), let dsp else { return }
        let it = queue[index]
        PlayCountLedger.shared.moveRowPlay(rowUid: it.uid, songId: it.id)   // the arrival is a new play (PlayCountLedger)
        stampGrowingNowPlaying(it, url: url, startMs: startMs)
        publishDSPCard(it, dsp)
        player.refreshExternalNowPlaying()
        logTrackStart(it, backend: "dj", resumeAtMs: nil)
        handleFirstAudio(source: "dj")
        djTransitionCount &+= 1
        if dsp.djDidJump {
            DJMode.log("jump song=\(it.id) entry=\(String(format: "%.1f", dsp.currentTime))s chorus=\(String(format: "%.1f", dsp.djChorusSeconds ?? -1))s")
        } else {
            perf.rebase(songMs: 0)    // (a play opened at a chorus that was then dropped)
            if dsp.currentTime > SongAudibleSpan.minHeadSeconds - SongAudibleSpan.leadInSeconds { djLogOpeningSkipped(songId, to: dsp.currentTime) }
        }
        prefetchRevision &+= 1
        // (past a skipped silent opening, a restore comes back to the music.)
        persistSession(positionMs: dsp.currentTime > SongAudibleSpan.minHeadSeconds - SongAudibleSpan.leadInSeconds ? Int(dsp.currentTime * 1000) : 0)
        prefetchUpcoming()
        // (a new play even when the row is the same one again)
        djRide = nil
        djStartRide(entrySeconds: dsp.currentTime)
        djRide?.jumped = dsp.djDidJump
        djJumps.note(jumped: dsp.djDidJump)
        // The Stem Lock (stems on the incoming) and the DJ re-plan + arm + level, as at any start.
        applyLocksOnTrackStart(resumeAtMs: nil, liveClock: true)
        if djModeSettings().locksThroughMix, dsp.stemsOnAir { stemLockRequestedAt = nil }   // in on its stems
    }

    /// A ⏭'s mix was refused at its fade start (the queue moved, Transitions went off …): the
    /// listener still pressed ⏭ — the immediate advance (the skip was already reported away).
    private func skipAfterRefusedMix() {
        guard isRunning, !isHeldForResume else { return }
        DJMode.log("skip mix dropped → immediate advance")
        exitHoldIfNeeded()
        advanceToNext(.user)
    }

    /// The DSP couldn't take the incoming after the advance: play it the plain way.
    private func djIncomingFailed(_ songId: String) {
        guard isRunning, index < queue.count, queue[index].matches(songId) else { return }
        DJMode.log("incoming song=\(songId) refused by the DSP → plain start")
        startPlayCurrent(fresh: true)
    }

    // MARK: DJ — leveling (np-dj-mode §5)

    /// The loudness key for a local file: a song on a shared album side keys (and is measured
    /// as) its own slice `[startMs, startMs + lengthMs)`, never the whole side.
    private func djLoudnessKey(_ songId: String, url: URL, startMs: Int?, lengthMs: Int?) -> LoudnessCache.Key? {
        let length = startMs == nil ? nil : lengthMs
        let slot = "\(songId)|\(url.path)|\(startMs ?? -1)|\(length ?? -1)"
        if let key = readLoudnessKey(songId, url, startMs, length) { djKeyMemo[slot] = key; return key }
        // A burn in a listener-picked folder is unreadable once nobody holds the folder open, and
        // nobody does while the DSP plays it (the AVPlayer released it at the hand-over). Read it
        // once with the folder open, then remember it: opening resolves a bookmark.
        if let key = djKeyMemo[slot] { return key }
        guard let release = holdBurnFolder(songId, url) else { return nil }
        defer { release() }
        let key = readLoudnessKey(songId, url, startMs, length)
        if let key { djKeyMemo[slot] = key }
        return key
    }

    @ObservationIgnored private var djKeyMemo: [String: LoudnessCache.Key] = [:]
    /// The playing row's key, so re-judging the exit doesn't read the file's attributes again.
    @ObservationIgnored private var djRowKey: (slot: String, key: LoudnessCache.Key)?
    @ObservationIgnored private var djTicks = 0

    private func djPlayingKey(_ it: Item, url: URL, startMs: Int?, lengthMs: Int?) -> LoudnessCache.Key? {
        let slot = "\(it.uid)|\(url.path)|\(startMs ?? -1)|\(lengthMs ?? -1)"
        if let row = djRowKey, row.slot == slot { return row.key }
        guard let key = djLoudnessKey(it.id, url: url, startMs: startMs, lengthMs: lengthMs) else { return nil }
        djRowKey = (slot, key)
        return key
    }
    /// SEAMS (tests stand in for a folder iOS won't let us read, and for opening it).
    @ObservationIgnored var readLoudnessKey: (String, URL, Int?, Int?) -> LoudnessCache.Key? = {
        LoudnessCache.key(songId: $0, url: $1, startMs: $2, lengthMs: $3)
    }
    @ObservationIgnored lazy var holdBurnFolder: (String, URL) -> (() -> Void)? = { [weak self] in
        self?.djHoldBurnFolder($0, url: $1)
    }

    /// Open the picked folder `url` lives in, through the queued song's burn; the caller releases
    /// it. The folder is what counts: the file playing may be another edition than the burn found.
    private func djHoldBurnFolder(_ songId: String, url: URL) -> (() -> Void)? {
        guard let it = queue.first(where: { $0.id == songId }),
              let hit = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision),
              let release = hit.release else { return nil }
        func folder(_ u: URL) -> String { u.deletingLastPathComponent().standardizedFileURL.path }
        guard folder(url).hasPrefix(folder(hit.url)) else { release(); return nil }
        return release
    }

    /// Where a local file's sound starts and ends (nil until measured; the analysis is kicked
    /// once, exactly like the loudness: it is the same pass over the file).
    private func djSpan(_ songId: String, url: URL, startMs: Int?, lengthMs: Int?) -> SongAudibleSpan? {
        djLoudnessKey(songId, url: url, startMs: startMs, lengthMs: lengthMs).flatMap { djSpan($0, url: url) }
    }

    private func djSpan(_ key: LoudnessCache.Key, url: URL) -> SongAudibleSpan? {
        let cache = loudnessCache ?? .shared
        if let s = cache.span(for: key) { return s }
        if !cache.isSettledOrRunning(key) { djAnalyze(key, url: url) }
        return nil
    }

    /// Songs whose silent opening was skipped, newest last (for tests; the log says the same).
    @ObservationIgnored private(set) var djOpeningsSkipped: [String] = []

    /// Tell the DSP where the CURRENT song's sound ends, so its mix finishes before the silence
    /// (np-dj-mode §5b). Unknown (not measured yet, still downloading, DJ off) = the song's end.
    func applyDJSoundEnd() {
        guard let dsp, mixEngaged, isRunning, index < queue.count else { return }
        // (a record playing on into its next song has no end to mix out of)
        guard djActive, !isSingleActive, !dsp.isStreamingMain, !djCurrentInAlbumRun(), let url = rips.nowPlaying?.url, url.isFileURL else {
            dsp.djSoundEnd = nil
            djExitSeconds = nil
            return
        }
        let it = queue[index]
        let seg = djCurrentSegment(it)
        let key = djPlayingKey(it, url: url, startMs: seg.startMs, lengthMs: seg.lengthMs)
        let span = key.flatMap { djSpan($0, url: url) }
        let silenceAt = span?.djEndSeconds(knownEnd: seg.startMs == nil ? nil
            : albumTimeline(forSong: it.id)?.confirmedEndSeconds(of: SongVariant.baseId(it.id)))
        var end = silenceAt
        if it.matches(rips.nowPlaying?.songId ?? ""),
           let exit = djEarlyExit(it, measured: span != nil, audibleEnd: silenceAt ?? dsp.duration, key: key) {
            end = exit
        }
        guard end != dsp.djSoundEnd else { return }
        dsp.djSoundEnd = end
        if djExitSeconds == nil, let end, end < dsp.duration {
            DJMode.log("silence song=\(it.id) sound ends at \(String(format: "%.1f", end))s of \(String(format: "%.1f", dsp.duration))s")
        }
    }

    // MARK: DJ — leaving after the singing (np-dj-vibe §5.2)

    /// What is known about this play of the row, for the early exit.
    private struct DJRide {
        var uid: UUID
        var entrySeconds: Double
        /// Entered at the second chorus: the play is judged from there.
        var jumped = false
        /// Gone past unheard when a blend was rushed to the chorus.
        var skipped = 0.0
        var heardBefore: Bool?
        /// The listener touched the mixer or scrubbed: the song plays to its end.
        var touched = false
        /// The exit the DSP is mixing on.
        var exit: Double?
        /// The exit there will be if the next song is ready in time (rip ahead works to this).
        var planned: Double?
        /// For the performance log: an exit was planned at some point, and the measured end.
        var plannedEver = false
        var audibleEnd: Double?
    }

    /// "Heard before": the play counters or History, never counting the play in progress (its
    /// event is in History from the moment it starts, however long ago that was).
    func wireDJHistory(_ history: PlayHistoryStore, tracker: SkipTracker?, playCount: @escaping (String) -> Int) {
        djHeardBefore = { [weak history, weak tracker] id in
            let base = SongVariant.baseId(id)
            // (the counters may already hold this play)
            if playCount(base) >= 2 { return true }
            let current = tracker?.currentSongId.map(SongVariant.baseId) == base ? tracker?.currentEventId : nil
            return history?.events.contains { $0.songId == base && $0.id != current } ?? false
        }
        onDJCut = { [weak history, weak tracker] id in
            guard let event = tracker?.currentEventId, let current = tracker?.currentSongId,
                  SongVariant.baseId(current) == SongVariant.baseId(id) else { return }
            history?.markDJCut(eventId: event)
        }
    }

    /// This play's notes, made as the row starts so the entry is where it really came in. A row
    /// that only changes its source keeps them.
    private func djStartRide(entrySeconds: Double) {
        guard index < queue.count, djRide?.uid != queue[index].uid else { return }
        djRide = DJRide(uid: queue[index].uid, entrySeconds: entrySeconds)
        djExitSeconds = nil
        djRowKey = nil
        djHeardMemo = nil
    }

    /// DJ Mode stands down: the song is judged, ripped ahead and mixed on its full length again.
    private func djDropExit() {
        djRide?.exit = nil
        djRide?.planned = nil
        djExitSeconds = nil
        dsp?.djSoundEnd = nil
    }

    /// A like or unlike can take the early exit back (or give it).
    func djLikesChanged() { applyDJSoundEnd() }

    private func djRideFor(_ it: Item) -> DJRide {
        if let r = djRide, r.uid == it.uid { return r }
        return DJRide(uid: it.uid, entrySeconds: dsp?.currentTime ?? 0)
    }

    /// An earlier exit is only taken with this long to go: time to prepare the mix out of it.
    private var djExitNotice: Double {
        let t = djTimings()
        // (a blend is the glide plus up to sixteen bars)
        return djModeSettings().stemBlends || djModeSettings().bassSwap ? 50 : max(t.lead, t.glide + 1.5) + 5
    }

    /// Where to leave the playing song early, if at all. Reasons to stay are looked at every time,
    /// so a like, a touch or a lost next row takes the exit back.
    private func djEarlyExit(_ it: Item, measured: Bool, audibleEnd: Double, key: LoudnessCache.Key?) -> Double? {
        guard let dsp, dsp.loadedSongId.map(it.matches) == true else { return nil }
        var ride = djRideFor(it)
        // A mix under way is built on the exit it has — unless the listener just said to stay:
        // that exit is gone before their touch or scrub cuts the mix.
        guard dsp.djPhase == .idle || ride.touched else { return ride.exit }
        let before = ride.exit
        if measured { ride.audibleEnd = audibleEnd }
        defer {
            if ride.planned != nil { ride.plannedEver = true }
            djRide = ride
            performanceNoteDJ()
            if djExitSeconds != ride.exit { djExitSeconds = ride.exit }
            if ride.exit != before {
                if let exit = ride.exit {
                    DJMode.log("exit=\(String(format: "%.1f", exit))s (\(Int((audibleEnd - exit).rounded()))s early) song=\(it.id)")
                } else {
                    DJMode.log("exit → the end song=\(it.id)")
                }
            }
        }
        var exit: Double?
        if djModeSettings().leaveEarly, measured, !ride.touched, !it.djUserNext, djHandPickedUid != it.uid,
           djEndReason() == nil, !djVocalsOff(), !djIsLiked(it.id), let key {
            exit = RidePlanner.exit(map: djSongMap(key), audibleEndSeconds: audibleEnd,
                                    habitSeconds: djModeSettings().readRoom ? djRoom?.exitHabitSeconds : nil)
        }
        if exit != nil {
            if ride.heardBefore == nil { ride.heardBefore = djHeardBefore(it.id) }
            if ride.heardBefore != true { exit = nil }
        }
        // Past it, or with less than a fade to go (stems that finished late, a scratch): the song's
        // own end is the only mix point left. A hurried mix in the middle of the outro is not one.
        if let e = exit, dsp.currentTime > e - djExitMargin { exit = nil }
        let inTime = exit.map { e in ride.exit.map { e >= $0 - 0.05 } == true || e - dsp.currentTime >= djExitNotice }
        ride.planned = inTime == true ? exit : nil
        ride.exit = ride.planned != nil && djNextRowReady() ? ride.planned : nil
        return ride.exit
    }

    /// How close to an early exit is too late for it. Less than the lead, or a long crossfade
    /// would drop every exit before the watch could start on it.
    private var djExitMargin: Double {
        let t = djTimings()
        return min(t.fade, t.lead / 2)
    }

    private func djNextRowReady() -> Bool {
        guard index + 1 < queue.count, mayStartRow(index + 1), let src = djLocalSource(queue[index + 1]) else { return false }
        src.release?()
        return true
    }

    /// Stem Lock, or the stem panel, has the voice off: nobody hears the singing end.
    private func djVocalsOff() -> Bool {
        let vocals = StemPart.vocals.stemName
        if stemLock.wantsStems, stemLock.muted.contains(vocals) { return true }
        guard let dsp, dsp.stemsOnAir else { return false }
        return dsp.mutedStems.contains(vocals) || dsp.stemVolume(vocals) < 0.05
    }

    /// The listener wants this song: it plays to its end.
    private func djRideOut(cuttingTheGlide: Bool = true) {
        guard djActive, isRunning, mixEngaged, index < queue.count else { return }
        var ride = djRideFor(queue[index])
        guard !ride.touched else { return }
        let wasLeaving = ride.exit != nil
        ride.touched = true
        djRide = ride
        // Already gliding out to the early exit: that stops too (never a ⏭'s own mix).
        if cuttingTheGlide, wasLeaving, djSkipPending == nil { dsp?.djCancelPreRoll() }
        applyDJSoundEnd()
    }

    /// A scrub to past the exit, or back before where the song came in.
    private func djNoteSeek(to seconds: Double) {
        guard djActive, index < queue.count else { return }
        var ride = djRideFor(queue[index])
        if ride.jumped, seconds < ride.entrySeconds - 1 {
            // Back before the entry: the whole song is the measure from here. Say first where it
            // really was, or the tracker's last sample (counted from the entry) reads as a skip.
            if let dsp { onPositionSample?(queue[index].id, Int(dsp.currentTime * 1000), currentDurationMs()) }
            ride.jumped = false
        }
        djRide = ride
        if seconds < ride.entrySeconds - 1 || ride.planned.map({ seconds >= $0 }) == true {
            djRideOut(cuttingTheGlide: false)   // (the seek cuts it itself)
        }
    }

    /// The scrubber's marks: where the DJ came into the song (a second chorus, or any late entry
    /// of a song it will leave early) and where it leaves.
    func djScrubberTicks(songId: String) -> [Double] {
        guard djActive, mixEngaged, index < queue.count, queue[index].matches(songId),
              let ride = djRide, ride.uid == queue[index].uid else { return [] }
        var marks: [Double] = []
        if ride.jumped || (djExitSeconds != nil && ride.entrySeconds > 1) { marks.append(ride.entrySeconds) }
        if let exit = djExitSeconds { marks.append(exit) }
        return marks
    }

    /// A position and length as this play is judged: from the second chorus when it entered there.
    /// Playing what came before it makes the whole song the measure again.
    private func djJudged(positionMs: Int?, lengthMs: Int?) -> (position: Int?, length: Int?) {
        guard index < queue.count, let ride = djRide, ride.uid == queue[index].uid, ride.jumped else {
            return (positionMs, lengthMs)
        }
        let from = Int((ride.entrySeconds + ride.skipped) * 1000)
        if let p = positionMs, p < from - 1_000 {
            djRide?.jumped = false
            return (positionMs, lengthMs)
        }
        return (positionMs.map { max(0, $0 - from) }, lengthMs.map { max(1, $0 - from) })
    }

    /// The length this play is judged against: to the early exit when there is one.
    private func djPlayedLengthMs() -> Int? {
        if djActive, mixEngaged, index < queue.count, let r = djRide, r.uid == queue[index].uid, let exit = r.exit {
            return Int(exit * 1000)
        }
        return currentDurationMs()
    }

    /// Song ms a FRESH start in DJ Mode begins at when the opening is a long silence; nil =
    /// where the start asked for. Only a start inside that silence moves (a resume mid-song
    /// doesn't), and only when the measurement is already there.
    private func djHeadStartMs(resumeAtMs: Int?) -> Int? {
        guard djActive, !mixEngaged, isRunning, index < queue.count, !isHeldForResume, dsp != nil, currentTrackMixable,
              coordinator.activeBackend != .appleMusic, !djCurrentInAlbumRun(),
              let url = rips.nowPlaying?.url, url.isFileURL else { return nil }
        let it = queue[index]
        let seg = djCurrentSegment(it)
        guard let head = djSpan(it.id, url: url, startMs: seg.startMs, lengthMs: seg.lengthMs)?.djStartSeconds, head > 0,
              Double(resumeAtMs ?? 0) / 1000 < head else { return nil }
        return Int(head * 1000)
    }

    /// Logged once the song really plays from there, never while a mix is only planned.
    private func djLogOpeningSkipped(_ songId: String, to seconds: Double) {
        djOpeningsSkipped.append(songId)
        if djOpeningsSkipped.count > 20 { djOpeningsSkipped.removeFirst() }
        DJMode.log("silence song=\(songId) opening skipped to \(String(format: "%.1f", seconds))s")
    }

    /// The leveling gain for a local file (0 dB when unknown — the analysis is kicked ONCE:
    /// never while one is running for the key, never again after it failed). nil = the file can't
    /// be read at all: nothing is known, so the caller must not touch the gain.
    private func djLevelDb(_ songId: String, url: URL, startMs: Int?, lengthMs: Int?) -> Double? {
        let cache = loudnessCache ?? .shared
        guard let key = djLoudnessKey(songId, url: url, startMs: startMs, lengthMs: lengthMs) else { return nil }
        if let g = cache.gainDb(for: key) { return g }
        if !cache.isSettledOrRunning(key) { djAnalyze(key, url: url) }
        // Until the full measurement lands: the quick hint, clamped to ±4 dB (0 when none).
        return AudioAnalysis.levelGain(fullGainDb: nil, quick: analysis.cache.quick(for: key)).db ?? 0
    }

    /// The playing row's loudness slice: its shared-file start + the DSP's slice length.
    private func djCurrentSegment(_ it: Item) -> (startMs: Int?, lengthMs: Int?) {
        let start = rips.nowPlaying?.startMs
        return (start, start.flatMap { sliceLengthMs(it, startMs: $0) })
    }

    /// Tests: a late analysis landing on the playing song.
    func relevelForTesting() { applyDJLeveling(ramp: true) }

    /// Pure gain decision: may the current row be leveled? A single is never leveled (it is
    /// outside the set's mix), so a late relevel landing during a single stays at 0 dB.
    static func levelingWanted(isSingleActive: Bool, djActive: Bool, volumeLeveling: Bool, hasFile: Bool) -> Bool {
        !isSingleActive && djActive && volumeLeveling && hasFile
    }

    /// Apply the CURRENT row's leveling gain (DJ + Volume on), else 0 dB.
    private func applyDJLeveling(ramp: Bool) {
        applyDJSoundEnd()
        guard let dsp, mixEngaged, isRunning, index < queue.count else { return }
        guard Self.levelingWanted(isSingleActive: isSingleActive, djActive: djActive,
                                  volumeLeveling: djModeSettings().volumeLeveling,
                                  hasFile: rips.nowPlaying?.url.isFileURL == true),
              let url = rips.nowPlaying?.url else {
            // The readout says WHY there's no trim (never a "0 dB" that was never measured).
            dsp.setLevelingStatus(djActive && !djModeSettings().volumeLeveling ? .off : .inactive)
            dsp.setLevel(db: 0, ramp: ramp)
            return
        }
        let it = queue[index]
        // A file still DOWNLOADING isn't measured (its completion re-runs this).
        if dsp.isStreamingMain {
            // Still arriving: its head's quick hint (≈, ±4 dB) stands in until the file completes.
            let hint = analysis.cache.results(songId: it.id).quick ?? analysis.cache.results(songId: it.resolveId).quick
            if let g = AudioAnalysis.levelGain(fullGainDb: nil, quick: hint).db {
                dsp.setLevelingStatus(.estimated)
                if abs(g - dsp.levelTargetDb) > 0.01 { dsp.setLevel(db: g, ramp: ramp) }
            } else {
                dsp.setLevelingStatus(.measuring)
            }
            return
        }
        let seg = djCurrentSegment(it)
        guard let db = djLevelDb(it.id, url: url, startMs: seg.startMs, lengthMs: seg.lengthMs) else {
            // Keep the gain this song already has: falling back to 0 dB made a leveled song jump
            // up by its whole cut in the listener's ears.
            DJMode.log("level song=\(it.id) file unreadable — gain stays at \(String(format: "%+.1f", dsp.levelTargetDb))dB")
            if dsp.levelTargetDb == 0 { dsp.setLevelingStatus(.unavailable) }
            return
        }
        dsp.setLevelingStatus(djLevelingStatus(it.id, url: url, startMs: seg.startMs, lengthMs: seg.lengthMs))
        guard abs(db - dsp.levelTargetDb) > 0.01 else { return }
        dsp.setLevel(db: db, ramp: ramp)
        DJMode.log("level song=\(it.id) gain=\(String(format: "%+.1f", db))dB\(ramp ? " (ramped)" : "")")
    }

    /// What the readout says about a local file's leveling (after `djLevelDb` kicked any analysis).
    private func djLevelingStatus(_ songId: String, url: URL, startMs: Int?, lengthMs: Int?) -> NowPlayingDSP.LevelingStatus {
        let cache = loudnessCache ?? .shared
        guard let key = djLoudnessKey(songId, url: url, startMs: startMs, lengthMs: lengthMs) else { return .unavailable }
        if cache.gainDb(for: key) != nil { return .measured }
        if cache.contains(key) || cache.hasFailed(key) { return .unavailable }   // unmeasurable / failed
        if LoudnessLeveling.gainDb(lufs: analysis.cache.quick(for: key)?.lufs) != nil { return .estimated }
        return .measuring
    }

    /// Measure `key` once (background); when THIS analysis stored a result and it belongs to
    /// the PLAYING row, ramp its gain in. A cached / failed / cancelled outcome never re-applies
    /// (re-applying would re-enter `djLevelDb` and could kick again — the old busy loop).
    private func djAnalyze(_ key: LoudnessCache.Key, url: URL, release: (() -> Void)? = nil) {
        let cache = loudnessCache ?? .shared
        // The playing song comes without a hold on its folder: take one for the read.
        let release = release ?? (FileManager.default.isReadableFile(atPath: url.path) ? nil : holdBurnFolder(key.songId, url))
        Task { @MainActor [weak self] in
            let outcome = await cache.analyze(key, url: url)
            release?()
            guard let self, self.isRunning, self.index < self.queue.count,
                  self.queue[self.index].id == key.songId, self.mixEngaged,
                  self.rips.nowPlaying?.url == url else { return }
            switch outcome {
            case .measured:
                self.applyDJLeveling(ramp: true)
            case .failed:
                // Remembered — the readout says "unavailable" instead of "measuring…" forever
                // (status only: re-applying can't re-kick a failed key).
                if self.djActive, self.djModeSettings().volumeLeveling, cache.gainDb(for: key) == nil { self.dsp?.setLevelingStatus(.unavailable) }
            case .cached, .cancelled:
                break
            }
        }
    }

    /// Analyse the next local rows ahead of their starts (so their gain is known at the mix).
    private func djAnalyzeUpcoming() {
        djScheduleAnalysis()
        guard djActive, index + 1 < queue.count else { return }   // (leveling off still needs the silence)
        let cache = loudnessCache ?? .shared
        for it in queue[(index + 1)..<min(queue.count, index + 3)] {
            guard let src = djLocalSource(it) else { continue }
            guard let key = djLoudnessKey(it.id, url: src.url, startMs: src.startMs, lengthMs: src.lengthMs),
                  !cache.isSettledOrRunning(key) else {
                src.release?()
                continue
            }
            djAnalyze(key, url: src.url, release: src.release)
        }
    }

    // MARK: DJ — progressive analysis (np-dj-mode §5a)

    /// Queue the quick → full BPM / key / loudness passes: the CURRENT song first, then the next
    /// up (the listener's pick ahead of a planned next), then the rest of the plan window. Files
    /// are opened only when their pass starts (`Job.open`). A growing current file runs its head.
    private func djScheduleAnalysis() {
        guard djActive, isRunning, index < queue.count else { return }
        let sched = analysis
        sched.cancelPendingMaps()   // a skipped song's map never goes ahead of the playing one's
        // The current song (its file on the DSP / the AVPlayer; complete unless still arriving).
        let cur = queue[index]
        if let url = rips.nowPlaying?.url, url.isFileURL, queue[index].matches(rips.nowPlaying?.songId ?? "") {
            let seg = djCurrentSegment(cur)
            if let key = djLoudnessKey(cur.id, url: url, startMs: seg.startMs, lengthMs: seg.lengthMs) {
                let job = AudioAnalysisScheduler.Job(
                    key: key, open: { [weak self] in (url, self?.holdBurnFolder(cur.id, url)) },
                    sliceStartSeconds: Double(seg.startMs ?? 0) / 1000,
                    durationSeconds: (seg.lengthMs ?? cur.lengthMs).map { Double($0) / 1000 },
                    complete: !(dsp?.isStreamingMain ?? false), priority: .current)
                sched.enqueue(job)
                if let id = djFileSongId(cur, playing: url) {
                    sched.enqueueMap(job, songId: id, burns: burns, loudness: loudnessCache ?? .shared)
                }
            }
        }
        let hi = min(queue.count, index + 1 + Self.djPlanWindow)
        guard index + 1 < hi else { return }
        for i in (index + 1)..<hi {
            let it = queue[i]
            guard let src = djLocalSource(it) else { continue }
            let key = djLoudnessKey(it.id, url: src.url, startMs: src.startMs, lengthMs: src.lengthMs)
            src.release?()
            guard let key else { continue }
            let pri: AudioAnalysisScheduler.Priority = i == index + 1 ? (it.djUserNext ? .userNext : .next) : .window
            let job = AudioAnalysisScheduler.Job(
                key: key, open: { [weak self] in
                    guard let s = self?.djLocalSource(it) else { return nil }
                    return (s.url, s.release)
                },
                sliceStartSeconds: Double(src.startMs ?? 0) / 1000,
                durationSeconds: (src.lengthMs ?? it.lengthMs).map { Double($0) / 1000 },
                complete: true, priority: pri)
            sched.enqueue(job)
            if i <= index + 2 {   // maps: the playing song and the next two
                sched.enqueueMap(job, songId: djFileSongId(it) ?? it.resolveId, burns: burns, loudness: loudnessCache ?? .shared)
            }
        }
    }

    /// The id of the file a row plays (its stems and sidecars are named for it). `playing`: the
    /// current song's file; nil if it is no edition's saved or buffered file (so: no map).
    func djFileSongId(_ it: Item, playing url: URL? = nil) -> String? {
        guard let url else {
            guard let hit = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision)
            else { return laneAudioId(it, isCurrent: false) }
            hit.release?()
            return hit.id
        }
        let file = url.standardizedFileURL
        return EditionPolicy.storageIds(base: it.id, edition: .clean, allowFallback: true).first { id in   // all three
            if let saved = burns.localURLForPlayback(forSong: id) {
                saved.release?()
                if saved.url.standardizedFileURL == file { return true }
            }
            return prefetchedCutFile?(id)?.standardizedFileURL == file
        }
    }

    /// A hint / final landed: the playing song re-levels (a hint at most ±4 dB; the final ramps
    /// over 2 s — never a jump) and the plan re-reads the new tempo / key facts.
    private func djAnalysisLanded(_ key: LoudnessCache.Key) {
        guard djActive, isRunning, index < queue.count else { return }
        prefetchRevision &+= 1
        if queue[index].matches(key.songId) { applyDJLeveling(ramp: true) }
        // Re-plan ONLY when a planner fact (usable BPM / Camelot) of a row in the window actually
        // changed — a loudness-only result, or one that confirms what was planned on, is not a
        // reason to reshuffle (and analysis re-plans never count deferrals).
        let hi = min(queue.count, index + 1 + Self.djPlanWindow)
        let changed = (index..<hi).contains { i in
            let it = queue[i]
            guard it.matches(key.songId) else { return false }
            let f = djFacts(it)
            let now = DJPlannedFacts(bpm: f?.bpm, camelot: f?.camelot)
            return djPlannedFacts[it.uid] != now
        }
        if changed { scheduleDJReplan(reason: .analysis) }
    }

    // MARK: DJ — the PocketDJ selector (np-dj-mode §4)

    private func loadDJMembership() {
        guard let provider = djMembershipProvider, djMembershipTask == nil, !djMembershipLoaded else { return }
        djMembershipTask = Task { @MainActor [weak self] in
            let m = await provider()
            guard let self, !Task.isCancelled else { return }
            self.djMembershipTask = nil
            self.djMembershipLoaded = true          // an empty answer (no collections) is an answer
            self.djMembership = m
            if self.djMode.enabled, !m.isEmpty { self.djReplan(reason: "membership") }
        }
    }

    /// A queue edit while DJ Mode is on: re-plan once things settle (never for our own re-order).
    private func scheduleDJReplanOnEdit() { scheduleDJReplan(reason: .edit) }

    /// Why a debounced re-plan is pending. An EDIT counts deferrals (aging); an ANALYSIS re-plan
    /// (new tempo / key facts landed) never does. An edit pending alongside wins.
    /// A ROOM re-plan (a skip, a like, a volume turn) never counts deferrals either.
    enum DJReplanReason: String { case edit, analysis, room }
    @ObservationIgnored private var djReplanPendingReason: DJReplanReason?
    /// The facts each row was last planned on (an analysis landing re-plans only on a change).
    struct DJPlannedFacts: Equatable { var bpm: Double?; var camelot: String? }
    @ObservationIgnored private var djPlannedFacts: [UUID: DJPlannedFacts] = [:]

    private func scheduleDJReplan(reason: DJReplanReason) {
        guard djMode.enabled, !applyingDJOrder, isRunning, !djRemoteSuspended else { return }
        djReplanTask?.cancel()
        djReplanPendingReason = djReplanPendingReason == .edit ? .edit : reason
        let wait = Self.djReplanDebounceSeconds
        djReplanTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.djReplanTask = nil
            let r = self.djReplanPendingReason ?? .edit
            self.djReplanPendingReason = nil
            self.djReplan(reason: r.rawValue)
        }
    }

    // MARK: DJ — reading the room (np-dj-vibe §1.2)

    /// The system volume and Gain turns of this listening session. Memory only.
    @ObservationIgnored private var djVolumeMoves: [VolumeMove] = []
    #if os(iOS)
    /// Kept alive here; wired at app init.
    @ObservationIgnored var djVolumeWatch: VolumeWatch?
    #endif
    /// The last reading; nil with "Read the room" off.
    @ObservationIgnored private var djRoom: RoomRead?

    /// What the listening session (Smart Shuffle's: same decay, same reset) and the performance
    /// log say now. nil with the setting off.
    func djReadRoom() -> RoomRead? {
        guard djModeSettings().readRoom else { return nil }
        let session = smartShuffle?.ensureSession()
        let now = smartShuffle?.clock() ?? Date().timeIntervalSince1970 * 1000
        let since = session?.startedAtMs ?? 0
        let profile = performanceProfileId()
        return RoomReader.read(events: session?.events ?? [], volume: djVolumeMoves.filter { $0.atMs >= since },
                               habits: performance?.transitions(profileId: profile.isEmpty ? nil : profile) ?? [],
                               nowMs: now)
    }

    /// A skip, a like or a volume turn: plan what comes next again, once things settle.
    func djRoomChanged() {
        guard djModeSettings().readRoom else { return }
        scheduleDJReplan(reason: .room)
    }

    /// The listener turned the volume (system or Gain) while DJ Mode had the set.
    func djNoteVolume(delta: Double) {
        guard djModeSettings().readRoom, djActive, isRunning, isAudiblyPlaying else { return }
        _ = smartShuffle?.ensureSession()
        let now = smartShuffle?.clock() ?? Date().timeIntervalSince1970 * 1000
        djVolumeMoves = Array((djVolumeMoves + [VolumeMove(atMs: now, delta: delta)]).suffix(100))
        djRoomChanged()
    }

    /// The session's pull on a row. A song the listener likes or asked for is never pushed down.
    private func djRoomPull(_ it: Item) -> Double? {
        guard djRoom != nil, let ctrl = smartShuffle, let s = ctrl.session, !s.events.isEmpty,
              let t = ctrl.trackLookup?(SongVariant.baseId(it.id)) else { return nil }
        let pull = SmartShuffleSignals.affinity(t, s, nowMs: ctrl.clock(), ctrl.signalsConfig)
        return it.djUserNext || djHandPickedUid == it.uid || djIsLiked(it.id) ? max(0, pull) : pull
    }

    /// Room re-plans so far (tests).
    @ObservationIgnored private(set) var djRoomReplanCount = 0

    /// Analysis re-plans so far (tests).
    @ObservationIgnored private(set) var djAnalysisReplanCount = 0

    /// May the selector move the row at absolute position `i`? Never:
    ///  • the listener's NEXT-UP pick (`Item.djUserNext` at `index + 1`), or a row aged out
    ///    (deferred `djMaxDeferrals` times) — a row moved / added mid-queue is NOT held (only the
    ///    next slot is sacred; `plan.pinned` is the Pocket Wheel's own re-plan guard);
    ///  • a row the rip server or the buffer lane is working on — a playback rip in flight
    ///    (`replaceUpcoming`'s guard: moving it out of the rip window would cancel the capture),
    ///    a lane fetch, a buffer stream still downloading;
    ///  • a row of a vinyl ALBUM RUN (`albumLinked` — the side plays through in record order);
    ///  • the NEXT row once it is local or buffering, mid-transition, or no longer replaceable by
    ///    the runway rule (< 30 s left of the current song, or its length unknown).
    private func djRowFixed(_ i: Int, albumLinked: Set<Int>) -> Bool {
        let it = queue[i]
        // Only the listener's NEXT-UP pick is held; mid / end adds and moves are planner material.
        if i == index + 1, it.djUserNext { return true }
        if it.djDeferrals >= Self.djMaxDeferrals { return true }
        if albumLinked.contains(i) { return true }
        // Rip ahead places a song being ripped by when it lands (the planner keeps those first in line).
        if ripInFlight(it), !ripAheadActive { return true }
        let lane = laneAudioId(it, isCurrent: false)
        if prefetcher?.isFetchingSong(lane) == true { return true }
        if let s = bufferStream?(playedResolveId(it)), !s.failed, !s.isComplete { return true }
        guard i == index + 1 else { return false }
        if dsp?.djTransitioning == true || rowWillPlayLocally(it) { return true }
        guard let dur = currentDurationMs() else { return true }
        return Double(dur - sessionPositionMs()) / 1000 < Self.replaceNextMinRunwaySeconds
    }

    /// The absolute positions in `index...hi` that belong to an album run (each row linked to a
    /// neighbour that is the record's adjacent song) — fixed blocks the selector never splits.
    private func djAlbumLinkedRows(upTo hi: Int) -> Set<Int> {
        var out: Set<Int> = []
        var tls: [String: AlbumFileTimeline?] = [:]
        var i = index
        while i + 1 < min(queue.count, hi + 1) {
            if djAlbumLinked(i, timelines: &tls) { out.insert(i); out.insert(i + 1) }
            i += 1
        }
        return out
    }

    private func djCandidate(_ it: Item, fixed: Bool, anchor: Bool = false) -> DJSetPlanner.Candidate {
        let f = djFacts(it)
        djPlannedFacts[it.uid] = DJPlannedFacts(bpm: f?.bpm, camelot: f?.camelot)
        var c = DJSetPlanner.candidate(uid: it.uid, songId: it.id, bpm: f?.bpm, camelot: f?.camelot,
                                       rawGenre: f?.genre, year: f?.year,
                                       collections: djMembership.isEmpty ? [] : (djMembership[SongVariant.baseId(it.id)] ?? []),
                                       fixed: fixed, artists: f?.artists ?? [],
                                       energy: djEnergy?(it.id), mood: f?.mood ?? [])
        c.deferrals = it.djDeferrals
        c.anchor = anchor
        c.room = djRoomPull(it)
        if ripAheadActive {
            c.lengthMs = it.lengthMs
            c.readiness = ripReadiness(it)
        }
        return c
    }

    /// Re-plan the upcoming window now: one uid-verified, pin-respecting re-order.
    func djReplan(reason: String) {
        djReplanTask?.cancel(); djReplanTask = nil
        djReplanPendingReason = nil
        if reason == DJReplanReason.analysis.rawValue { djAnalysisReplanCount &+= 1 }
        if reason == DJReplanReason.room.rawValue { djRoomReplanCount &+= 1 }
        guard djActive, isRunning, !isHeldForResume, index < queue.count else { return }
        defer {
            applyDJSoundEnd()   // the next row changed: the current song may have joined or left an album run
            // The order is settled for this song: now its rips may be asked for.
            if djPlannedUid != queue[index].uid {
                djPlannedUid = queue[index].uid
                if ripAheadActive { scheduleStemLockReplan() }
            }
        }
        let lo = index + 1
        let hi = min(queue.count, lo + Self.djPlanWindow)
        let state = djMode.planner ?? DJSetPlanner.State(seed: AutoTransition.fxSeed(firstSongId: queue.first?.id, count: queue.count))
        djRoom = djReadRoom()
        // The listener's pick re-anchors the set — while it waits next, and when it plays.
        let current = djCandidate(queue[index], fixed: true, anchor: queue[index].djUserNext)
        let linked = djAlbumLinkedRows(upTo: hi)
        // An ALBUM the listener played stays in track order, from any source: DJ Mode blends it, never
        // re-orders it (it can now be on without having been asked for on this album).
        let albumPlay = capturedOrigin?.kind == .album
        let fixed = lo < hi ? (lo..<hi).map { albumPlay || djRowFixed($0, albumLinked: linked) } : []
        let rows = lo < hi ? (lo..<hi).map {
            djCandidate(queue[$0], fixed: fixed[$0 - lo], anchor: $0 == lo && queue[$0].djUserNext)
        } : []
        let result = DJSetPlanner.plan(current: current, upcoming: rows, state: state, options: djModeSettings().plannerOptions,
                                       ripRemainingMs: ripAheadActive ? ripRemainingMs() : nil, room: djRoom)
        djMode.planner = result.state
        let before = rows.map(\.uid)
        guard result.order != before,
              applyDJOrder(result.order, window: lo..<hi, expected: before, fixed: fixed,
                           countDeferrals: reason != DJReplanReason.analysis.rawValue
                               && reason != DJReplanReason.room.rawValue) else {
            DJMode.log("plan \(reason) song=\(current.songId) — order kept (\(rows.count) rows, \(fixed.filter { $0 }.count) fixed)")
            return
        }
        djReplanCount &+= 1
        let ids = queue[lo..<min(hi, lo + 6)].map(\.id).joined(separator: ",")
        DJMode.log("plan \(reason) song=\(current.songId) band=\(result.state.band.map(String.init) ?? "-") "
                   + "dir=\(result.state.direction == .up ? "up" : "down") next=\(ids)")
    }

    /// Apply a planner order to `window` — only if the window still holds exactly the rows it was
    /// planned from, in that order (uid-verified, no duplicate uid), and every `fixed` row stays
    /// where it was. A row placed LATER than it was counts one deferral (aging). One queue write.
    @discardableResult
    private func applyDJOrder(_ order: [UUID], window: Range<Int>, expected: [UUID], fixed: [Bool],
                              countDeferrals: Bool = true) -> Bool {
        applyUpcomingOrder(order, window: window, expected: expected, fixed: fixed,
                           countDeferrals: countDeferrals, djApply: true)
    }

    /// The shared uid-verified window re-order (DJ Mode and Smart Shuffle). `inserted` rows (smart
    /// recs) may appear in `order`; `dropped` uids (rejected recs) may be absent from it. Every
    /// other uid of the window appears exactly once, and `fixed` rows keep their slot.
    @discardableResult
    private func applyUpcomingOrder(_ order: [UUID], window: Range<Int>, expected: [UUID], fixed: [Bool],
                                    inserted: [UUID: Item] = [:], dropped: Set<UUID> = [],
                                    countDeferrals: Bool = false, djApply: Bool = false) -> Bool {
        // `window.lowerBound > index`: a plan computed asynchronously must never write over the row
        // that is playing now (or one already played) if the cursor moved while it ran.
        guard window.lowerBound > index, window.upperBound <= queue.count, fixed.count == expected.count,
              Set(expected).count == expected.count, Set(order).count == order.count,
              queue[window].map(\.uid) == expected else { return false }
        let kept = Set(expected).subtracting(dropped)
        guard Set(order).subtracting(inserted.keys) == kept else { return false }
        guard order.count == kept.count + inserted.count else { return false }
        for (k, uid) in expected.enumerated() where fixed[k] {
            guard k < order.count, order[k] == uid else { return false }
        }
        let oldSlot = Dictionary(expected.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let byUid = Dictionary(queue[window].map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var rows: [Item] = []
        rows.reserveCapacity(order.count)
        for (k, uid) in order.enumerated() {
            guard var row = byUid[uid] ?? inserted[uid] else { return false }
            if countDeferrals, let was = oldSlot[uid], k > was { row.djDeferrals += 1 }
            rows.append(row)
        }
        if djApply { applyingDJOrder = true } else { applyingSmartOrder = true }
        queue.replaceSubrange(window, with: rows)
        if djApply { applyingDJOrder = false } else { applyingSmartOrder = false }
        if window.lowerBound <= index + Self.prefetchAhead { prefetchUpcoming() }
        persistSession()
        return true
    }

    // MARK: - Smart Shuffle (apple/PocketDJ/Playback/SmartShuffle, docs/design/smart-shuffle.md)

    /// Drop the sprinkled recommendations that haven't played (`all`: every one, the wrap case).
    private func dropUnplayedSmartRecs(all: Bool = false) {
        let from = all ? 0 : index + 1
        guard from < queue.count, queue[from...].contains(where: \.smartRec) else { return }
        if all {
            let keepIdx = index
            queue.removeAll { $0.smartRec }
            index = min(keepIdx, max(0, queue.count - 1))
        } else {
            var tail = Array(queue[from...])
            tail.removeAll { $0.smartRec }
            queue.replaceSubrange(from..., with: tail)
        }
    }

    #if DEBUG
    /// Tests: drop the plan `setShuffleMode(.smart)` / `play(shuffleMode:)` scheduled, so a test can
    /// drive `smartReplanNow` itself deterministically.
    func cancelPendingSmartReplanForTesting() { cancelSmartReplan() }
    #endif

    private func cancelSmartReplan() {
        smartReplanTask?.cancel(); smartReplanTask = nil
        smartTaskGeneration &+= 1
        smartPendingReason = nil
        smartInflightReason = nil
        smartRetries = 0
    }

    /// Re-plan the smart tail after `debounce` seconds (a burst of skips plans once). Reasons
    /// "mode" / "play" / "wrap" plan the WHOLE tail (and may sprinkle recs); anything else (a
    /// skip / listen outcome) re-plans the next 500 rows only. No-op unless smart is live.
    /// The controller's session changed (a signal landed / a reset) — persist it with the snapshot.
    func smartSessionChanged() { if isRunning, shuffleMode == .smart { persistSession() } }

    func scheduleSmartReplan(reason: String, debounce: Double = 1) {
        guard shuffleMode == .smart, isRunning else { return }
        // A FULL plan (mode / play / wrap) is never downgraded by a later skip / listen outcome —
        // neither while it debounces (`smartPendingReason`) nor while it RUNS (`smartInflightReason`):
        // the outcome cancels it, so the replacement carries the full reason forward.
        let carried = smartPendingReason ?? smartInflightReason
        let why = (carried.map { Self.smartFullReasons.contains($0) } ?? false) && !Self.smartFullReasons.contains(reason)
            ? carried! : reason
        smartReplanTask?.cancel()
        smartTaskGeneration &+= 1
        let gen = smartTaskGeneration
        smartPendingReason = why
        smartInflightReason = nil
        smartReplanTask = Task { @MainActor [weak self] in
            if debounce > 0 { try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.smartPendingReason = nil
            self.smartInflightReason = why
            await self.smartReplanNow(reason: why)
            // Only the task that is still THE task clears the handles (a retry may have replaced it).
            if self.smartTaskGeneration == gen {
                self.smartReplanTask = nil
                self.smartInflightReason = nil
            }
        }
    }

    private static let smartFullReasons: Set<String> = ["mode", "play", "wrap"]
    /// Rows past `index` a skip re-plan covers.
    static let smartReplanWindow = 500
    /// How many leading upcoming rows get the (per-row costly) fixed-row check.
    private static let smartFixedProbe = 12

    /// The rows a smart plan may not move: the shared `djRowFixed` protections without the DJ-only
    /// ones (aging, album-run) — the next-up pick, a rip / lane fetch / buffer stream in flight,
    /// and the next row once local or with under 30 s of runway.
    private func smartRowFixed(_ i: Int) -> Bool {
        let it = queue[i]
        if i == index + 1, it.djUserNext { return true }
        if ripInFlight(it) { return true }
        let lane = laneAudioId(it, isCurrent: false)
        if prefetcher?.isFetchingSong(lane) == true { return true }
        if let s = bufferStream?(playedResolveId(it)), !s.failed, !s.isComplete { return true }
        guard i == index + 1 else { return false }
        if dsp?.djTransitioning == true || rowWillPlayLocally(it) { return true }
        guard let dur = currentDurationMs() else { return true }
        return Double(dur - sessionPositionMs()) / 1000 < Self.replaceNextMinRunwaySeconds
    }

    /// Plan + apply now: one detached `SmartShuffle.order`, then ONE uid-verified queue write. A
    /// stale plan (the queue moved while it ran) is dropped and re-planned (max twice).
    func smartReplanNow(reason: String) async {
        guard shuffleMode == .smart, let ctrl = smartShuffle, isRunning,
              !isRepeatForcedOff, index < queue.count else { return }
        let full = Self.smartFullReasons.contains(reason)
        let lo = index + 1
        let hi = full ? queue.count : min(queue.count, lo + Self.smartReplanWindow)
        guard lo < hi else { return }
        let st = smartShuffleSettings()
        var cfg = SmartShuffle.Config()
        cfg.artistSpacing = max(1, st.artistSpacing)
        cfg.albumSpacing = max(0, st.albumSpacing)
        cfg.recEvery = max(2, st.recEvery)
        let probeEnd = min(hi, lo + Self.smartFixedProbe)
        let fixed = (lo..<probeEnd).map { smartRowFixed($0) }
        // Context = the rows the planner must honour on the LEFT: enough for both the artist window
        // (`artistSpacing - 1` rows incl. the current one) and the album window (`albumSpacing`).
        let planIndex = index
        let ctxLo = max(0, index - max(0, max(cfg.artistSpacing - 1, cfg.albumSpacing) - 1))
        func row(_ i: Int, fixed f: Bool = false) -> SmartShuffleController.Row {
            SmartShuffleController.Row(uid: queue[i].uid, songId: queue[i].id, isRec: queue[i].smartRec, fixed: f)
        }
        let context = (ctxLo...index).map { row($0) }
        let upcoming = (lo..<hi).map { row($0, fixed: $0 - lo < fixed.count ? fixed[$0 - lo] : false) }
        // …and on the RIGHT: the first rows past the window (a 500-row skip window ends mid-queue).
        let reach = max(cfg.artistSpacing - 1, cfg.albumSpacing)
        let after = (hi..<min(queue.count, hi + max(0, reach))).map { row($0) }
        let expected = upcoming.map(\.uid)
        let fixedFlags = upcoming.map(\.fixed)
        let origin = capturedOrigin
        let recsAllowed = full && st.recs && Self.smartRecSource(origin?.kind)
        // A rec must not repeat ANY row of the run (history included), not just the planned window.
        let runSongIds = recsAllowed ? queue.map(\.id) : []
        let input = await ctrl.makeInput(context: context, upcoming: upcoming, after: after, allowRecs: recsAllowed,
                                         originId: origin?.id, runSongIds: runSongIds, config: cfg, salt: smartSalt)
        if Task.isCancelled { return }
        let out = await Task.detached(priority: .userInitiated) { SmartShuffle.order(input) }.value
        // The mode / run may have changed while planning.
        guard !Task.isCancelled, shuffleMode == .smart, isRunning, index < queue.count,
              queue.indices.contains(hi - 1) else { return }
        // The cursor moved while the plan ran (no outcome cancelled it): the window now overlaps the
        // playing / played rows. Drop the plan and re-plan from the new position — never write it.
        guard index == planIndex else { retrySmartReplan(reason); return }
        var insertedItems: [UUID: Item] = [:]
        if !out.insertedRecs.isEmpty {
            let byUid = Dictionary(input.recs.map { ($0.uid, $0.songId) }, uniquingKeysWith: { a, _ in a })
            for uid in out.insertedRecs {
                guard let sid = byUid[uid] else { continue }
                let names = catalogNames?(sid)
                var item = Item(id: sid, title: names?.title ?? sid, artist: names?.artist ?? "")
                item.smartRec = true
                insertedItems[uid] = stampEditions([item], sourceSetlistId: sourceSetlistId).first ?? item
                insertedItems[uid]?.smartRec = true
            }
        }
        // A mid-plan drop of recs that have no stamped row is impossible; verify + apply.
        let applied = applyUpcomingOrder(out.order, window: lo..<hi, expected: expected, fixed: fixedFlags,
                                         inserted: insertedItems, dropped: Set(out.droppedRecs))
        if applied {
            smartRetries = 0
            smartReplanCount &+= 1
            smartLastAppliedReason = reason
        } else {
            retrySmartReplan(reason)
        }
    }

    /// A stale / refused plan is re-planned after a beat (max twice per burst).
    private func retrySmartReplan(_ reason: String) {
        guard smartRetries < 2 else { return }
        smartRetries += 1
        smartReplanTask = nil
        scheduleSmartReplan(reason: reason, debounce: 0.5)
    }

    /// Recs sprinkle into playlist / pocket / favorites sources only (a one-album or artist run is
    /// the listener asking for exactly that).
    private static func smartRecSource(_ kind: PlayHistoryStore.PlaySource?) -> Bool {
        switch kind {
        case .playlist?, .pocket?: return true
        default: return false
        }
    }

    // MARK: Recommended rows (Up Next actions)

    /// 👍-style accept: add the sprinkled rec to its origin collection and make it an ordinary row.
    @discardableResult
    func acceptSmartRec(uid: UUID) -> Bool {
        guard isRunning, let i = queue.indices.first(where: { $0 > index && queue[$0].uid == uid }),
              queue[i].smartRec, let origin = capturedOrigin,
              addSmartRecToOrigin?(origin.kind, origin.id, SongVariant.baseId(queue[i].id)) == true else { return false }
        queue[i].smartRec = false
        smartShuffle?.noteLike(songId: queue[i].id)
        persistSession()
        return true
    }

    /// Remove a sprinkled rec (a negative signal for similar songs).
    func rejectSmartRec(uid: UUID) {
        guard let row = upcoming.first(where: { $0.uid == uid }), row.smartRec else { return }
        removeUpcoming(uids: [uid])
        smartShuffle?.noteDislike(songId: row.id)
    }

    /// The origin collection a rec would be added to (Up Next's "Add to <name>" label), if any.
    var smartRecOrigin: (kind: PlayHistoryStore.PlaySource, id: String, name: String?)? {
        guard let o = capturedOrigin, Self.smartRecSource(o.kind) else { return nil }
        return (o.kind, o.id, capturedHistoryContext?.name)
    }

    #if DEBUG
    /// Tests: stamp DJ Mode on a HELD / unsupported state without the side effects.
    func setDJModeForTesting(_ st: DJModeState) { djMode = st }
    #endif

    // MARK: - Mix Mode phase 3: the DSP plays the GROWING file (np-mix-mode §5 phase 3)
    //
    // With Mix Mode on, a ripped row that isn't local STARTS in `NowPlayingDSP` on its
    // `MixStreamLoader` buffer stream (`startOnGrowingFile`) — no presigned AVPlayer download
    // of the same bytes, and every control is live from the first second. The DSP never reads
    // past the written frontier: a start / underrun / seek without runway HOLDS ("Buffering…",
    // the card's cursor frozen) and resumes with runway. Backstops: the start watchdog (no first
    // audio by `startStallEscalateSeconds` ⇒ hop / advance, the existing rule) and a mid-song
    // hold longer than `growingHoldFallbackSeconds` ⇒ the row falls back to its plain stream at
    // the same position. A dead buffer stream falls back the same way once the audio that did
    // arrive has played. A row already streaming from its presigned URL (Mix Mode turned on
    // mid-song) moves onto the growing file on the FIRST CONTROL TOUCH (`engageMix`, Q2) once
    // the buffer covers the playhead — refused across an interruption, paused stays paused.
    // Ownership is the F4 one: the card is published through `beginExternalNowPlaying` (one
    // writer, DSP-driven position / rate / play / pause / seek), the Mix tab going live tears the
    // engagement down, and a durable restore re-enters here on ▶ at the saved position.

    /// SEAM (wired at app init to the shared `MixStreamLoader`): open — or join — the buffer
    /// lane's stream for an audio id (origin `.buffer`; nil when it can't stream: not ripped,
    /// offline, cooldown, an explicit download pending).
    @ObservationIgnored var openBufferStream: ((_ audioId: String, _ title: String, _ artist: String) -> MixStreamLoader.Stream?)?
    /// SEAM: the buffer stream already running for an audio id (never opens one).
    @ObservationIgnored var bufferStream: ((String) -> MixStreamLoader.Stream?)?
    /// The row (uid) the DSP is playing from its growing file (nil = not on one).
    @ObservationIgnored private(set) var growingUid: UUID?
    /// The presigned stream a mid-song touch hand-off left (the fallback target), by row uid.
    @ObservationIgnored private var growingLeftStream: (uid: UUID, np: RipsStore.NowPlaying)?
    /// A row whose growing file failed / stalled this play — it plays the plain way now.
    @ObservationIgnored private var growingRefusedUid: UUID?
    /// A media-services reset re-enters a PAUSED growing row paused.
    @ObservationIgnored private var growingStartPausedUid: UUID?
    @ObservationIgnored private var growingHoldTask: Task<Void, Never>?
    /// A mid-song hold this long falls back to the plain stream (the start has the watchdog).
    /// Covers an underrun AND a scrub far past the downloaded frontier (the DSP holds at the
    /// target). Levi 2026-11-02: 5 s (was 20) — the plain stream range-seeks at once, so a
    /// longer wait is only dead air.
    static var growingHoldFallbackSeconds: Double = 5
    /// Growing-file starts / fallbacks performed (diagnostics + tests).
    @ObservationIgnored private(set) var growingStartCount = 0
    @ObservationIgnored private(set) var growingFallbackCount = 0

    /// May `it` (the row about to start) start in the DSP on its growing file? Mix Mode
    /// buffering (on, not suspended by the Mix tab, not device mode), a DSP with a graph, a
    /// RIPPED row that would stream from the rip (an Apple-Music-first row stays on Apple Music
    /// until phase 4), and not refused this play.
    private func growingStartEligible(_ it: Item, resumeAtMs: Int? = nil) -> Bool {
        guard laneBuffering, dsp != nil, openBufferStream != nil, growingRefusedUid != it.uid,
              !StudioFactory.isStudioId(it.id), !ProfileSourceStore.isProfileSongId(it.id),
              let entry = rips.manifest[playedResolveId(it)], AppleMusicCatalog.storeID(fromSongID: it.id) == nil else { return false }
        // An analog song with no per-song CUT streams its whole album SIDE from byte 0: a song
        // minutes into the side would hold until the download got there, while the plain
        // AVPlayer range-seeks straight to it. It plays plain (the touch moves it over once
        // the buffer covers the playhead).
        if entry.source == "analog", entry.cutKey == nil, (entry.startMs ?? 0) > 0 { return false }
        // The network policy says Mix Mode downloads NOTHING here (cellular "Off"): the buffer
        // stream would fetch the whole song — and keep fetching it after a skip, where the plain
        // AVPlayer stops. Plain stream.
        // (A lock fetches its songs on every network that works: see `NowPlayingPrefetcher.plan`.)
        if let pf = prefetcher, !lockBuffering || pf.network() == .offline, NowPlayingPrefetcher.mixReach(network: pf.network(), cellular: mixModeSettings().cellular,
                                                             window: mixModeSettings().ahead) == nil { return false }
        // Rule A: a vocals-muted substitution never goes to Apple Music (it would sound the
        // muted vocals) — it starts on its growing file like any ripped non-AM row.
        guard coordinator.streamsAppleMusicFirst(id: it.id, title: it.title, artist: it.artist, variant: it.variant),
              playedResolveId(it) == it.resolveId else {
            return true
        }
        // Phase 4: an APPLE-MUSIC-sourced ripped row starts on its growing file only when that is
        // as fast as Apple Music — its buffer stream already holds the start runway at the start
        // position (the buffer lane fetched it ahead). Otherwise Apple Music (or the cached
        // presign, `preferLocalAudio`) starts it: never trade an instant start for a hold.
        let at = Double(resumeAtMs ?? 0) / 1000
        guard let s = bufferStream?(playedResolveId(it)), !s.failed, s.resolved, s.isCut || (s.startMs ?? 0) == 0,
              let covered = GrowingFileSchedule.coveredFileSeconds(
                bytes: s.bytesReceived, expectedBytes: s.expectedBytes, complete: s.isComplete,
                fileDurationSeconds: it.lengthMs.map { Double($0) / 1000 }),
              covered >= at + GrowingFileSchedule.startRunway else {
            NPMixMode.log("start song=\(it.id) Apple Music row — buffer not ahead of the start → Apple Music / presign")
            return false
        }
        NPMixMode.log("start song=\(it.id) Apple Music row — buffer covers the start (\(Int(covered))s) → growing file")
        return true
    }

    /// A start this far into the song that the buffer doesn't cover yet plays plain instead —
    /// the growing file would hold until the download reached it, the presigned AVPlayer seeks
    /// there at once (the dead-air rule: never trade an instant start for a slow one).
    static var growingDeepResumeMs = 15_000

    /// Start the current row in the DSP on its growing buffer stream (the cloud branch of
    /// `playCurrent`). False — touching nothing — when it isn't eligible or the DSP refused; the
    /// caller then plays the row the plain way.
    private func startOnGrowingFile(_ it: Item, gen: Int, resumeAtMs: Int?, startPaused: Bool) -> Bool {
        guard growingStartEligible(it, resumeAtMs: resumeAtMs), let dsp,
              let s = openBufferStream?(playedResolveId(it), it.title, it.artist), !s.failed else { return false }
        if let ms = resumeAtMs, ms > Self.growingDeepResumeMs {
            let covered = GrowingFileSchedule.coveredFileSeconds(
                bytes: s.bytesReceived, expectedBytes: s.expectedBytes, complete: s.isComplete,
                fileDurationSeconds: it.lengthMs.map { Double($0) / 1000 }) ?? 0
            guard covered >= Double(ms) / 1000 + GrowingFileSchedule.startRunway else {
                // (The stream keeps downloading — the first touch moves the row onto it later.)
                NPMixMode.log("start song=\(it.id) at=\(ms)ms not buffered that far → plain stream")
                return false
            }
        }
        if mixEngaged { endMixEngagement() }
        let at = Double(resumeAtMs ?? 0) / 1000
        armGrowingCallbacks(dsp, uid: it.uid)
        dsp.onFirstAudio = { [weak self] in
            guard let self, self.playGeneration == gen, self.growingUid == it.uid else { return }
            self.handleFirstAudio(source: "dsp-stream")
        }
        guard dsp.engageStreaming(s, lengthMs: sliceLengthMs(it, startMs: s.isCut ? nil : s.startMs),
                                  atSeconds: at, songId: it.id,
                                  play: false, atTrackStart: true, stemKey: it.stemKey) else {
            clearGrowingCallbacks(dsp)
            NPMixMode.log("start song=\(it.id) growing file refused by the DSP → plain stream")
            return false
        }
        // The outgoing source goes quiet first; the card + remote transport go to the DSP.
        coordinator.stopNonEngineLanes()
        // A START, like `PlayerEngine.load`: an interruption that never ended (MusicKit's own
        // start leaves one open for the whole Apple Music row before this) is over — or the
        // mid-song hold fallback (`growingBufferingChanged`) would never fire for this row.
        if !startPaused { player.clearStaleInterruptionForStart(reason: "growing-start") }
        if !startPaused { beginStartWindow(it, gen: gen) }
        growingUid = it.uid
        growingLeftStream = nil
        stampGrowingNowPlaying(it, url: s.isComplete ? (s.finalURL ?? s.fileURL) : s.fileURL,
                               startMs: s.isCut ? nil : s.startMs)
        publishDSPCard(it, dsp)
        mixEngaged = true
        if !startPaused { dsp.resume() }          // plays with runway, else HOLDS for the bytes
        player.refreshExternalNowPlaying()
        growingStartCount &+= 1
        logTrackStart(it, backend: "dsp-stream", resumeAtMs: resumeAtMs)
        NPMixMode.log("start song=\(it.id) → DSP on the growing file at=\(Int(at * 1000))ms bytes=\(s.bytesReceived)/\(s.expectedBytes.map(String.init) ?? "?") \(dsp.isBuffering ? "holding" : "playing")\(startPaused ? " paused" : "")")
        if !startPaused { armStartStall(gen: gen, songId: it.id) }   // the start watchdog is the backstop
        persistSession()
        return true
    }

    /// The row's identity on `rips.nowPlaying` for a growing-file play — the same songId as
    /// before (no second history play), the stream's local file. Our own stamp: never a jump.
    private func stampGrowingNowPlaying(_ it: Item, url: URL, startMs: Int?) {
        rips.setNowPlaying(RipsStore.NowPlaying(songId: it.id, title: it.title, artist: it.artist,
                                                url: url, live: false, startMs: startMs, seekMs: startMs,
                                                waveform: nil))
        ownNowPlayingStamp = (url, it.id)
    }

    /// Publish the system card on the DSP's behalf (one writer — `PlayerEngine`'s external
    /// path): DSP position / tempo / play / pause / SCRUB, and the honest buffering state while
    /// it holds for bytes. Also idles the AVPlayer (`beginExternalNowPlaying` pauses + empties it).
    private func publishDSPCard(_ it: Item, _ dsp: NowPlayingDSP) {
        player.beginExternalNowPlaying(
            title: it.title, artist: it.artist, songId: it.id,
            durationSeconds: it.lengthMs.map { Double($0) / 1000 } ?? dsp.duration,
            position: { [weak dsp] in dsp?.currentTime ?? 0 },
            isPlaying: { [weak dsp] in dsp?.isPlaying ?? false },
            rate: { [weak dsp] in (dsp?.isBuffering ?? false) ? 0 : (dsp?.clockRate ?? 1) },   // the TAIL's tempo in a DJ pre-roll
            seek: { [weak dsp] t in dsp?.seek(toSongSeconds: t) },
            stalled: { [weak dsp] in dsp?.isBuffering ?? false },
            play: { [weak dsp] in dsp?.resume() },
            pause: { [weak dsp] in dsp?.pause() })
    }

    private func armGrowingCallbacks(_ dsp: NowPlayingDSP, uid: UUID) {
        dsp.onReachedEnd = { [weak self] in self?.handleDSPEnded() }
        // (The DSP reports a dead stream only when the listener wanted the audio it lacks.)
        dsp.onMainStreamFailed = { [weak self] at in
            self?.growingFallBack(uid: uid, atSeconds: at, play: true, reason: "stream failed")
        }
        dsp.onMainStreamFinished = { [weak self] url in self?.growingStreamFinished(uid: uid, url: url) }
        dsp.onBufferingChange = { [weak self] holding in self?.growingBufferingChanged(uid: uid, holding) }
    }

    private func clearGrowingCallbacks(_ dsp: NowPlayingDSP?) {
        dsp?.onMainStreamFailed = nil
        dsp?.onMainStreamFinished = nil
        dsp?.onBufferingChange = nil
        dsp?.onFirstAudio = nil
        growingHoldTask?.cancel(); growingHoldTask = nil
    }

    /// The growing file completed (adopted as a burn, or a complete cut): re-stamp the row onto
    /// its final file (same song ⇒ no history play) so every later path — an F4 re-engage after
    /// the Mix tab, a media-services reset — opens a file that exists.
    private func growingStreamFinished(uid: UUID, url: URL) {
        guard growingUid == uid, isRunning, index < queue.count, queue[index].uid == uid else { return }
        let it = queue[index]
        let startMs = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision).flatMap { res -> Int? in
            res.release?()
            return res.url.standardizedFileURL == url.standardizedFileURL ? burns.startMs(forSong: res.id) : nil
        } ?? rips.nowPlaying?.startMs
        stampGrowingNowPlaying(it, url: url, startMs: startMs)
        NPMixMode.log("growing song=\(it.id) complete → \(url.lastPathComponent)")
        if djMode.enabled {
            applyDJLeveling(ramp: true)   // complete: measurable (lands ramped)
            djScheduleAnalysis()          // …and the head-only hint gets its better window + full pass
        }
        prefetchRevision &+= 1
        scheduleStemLockReplan()               // the current row is local now: its stems come next
    }

    /// A hold began / ended. A hold that outlasts its budget with the listener still wanting
    /// sound falls back to the plain stream — the supervisor's retry-in-place for the DSP lane.
    /// Mid-song: `growingHoldFallbackSeconds`. A START hold is the start watchdog's first (it
    /// escalates at `startStallEscalateSeconds`); this only backstops the watchdog standing down
    /// — a start paused and resumed while still waiting would otherwise hold forever.
    private func growingBufferingChanged(uid: UUID, _ holding: Bool) {
        growingHoldTask?.cancel(); growingHoldTask = nil
        prefetchRevision &+= 1
        player.refreshExternalNowPlaying()
        guard holding, let dsp else { return }
        let wait = dsp.awaitingFirstAudio ? Self.startStallEscalateSeconds + 2 : Self.growingHoldFallbackSeconds
        growingHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, wait) * 1_000_000_000))
            guard !Task.isCancelled, let self, let dsp = self.dsp, self.growingUid == uid, dsp.isBuffering,
                  dsp.isPlaying, !self.player.interruptionOpen else { return }
            self.growingFallBack(uid: uid, atSeconds: dsp.currentTime, play: true, reason: "held \(Int(wait))s")
        }
    }

    /// The growing file can't carry the row (its stream died after the audio it had, or a hold
    /// ran too long): leave the DSP and put the row on its PLAIN stream at the same song
    /// position — the presigned stream a touch hand-off left, else a fresh resolve (refused for
    /// the growing path this play). Paused stays paused; never claims an advance.
    private func growingFallBack(uid: UUID, atSeconds: Double, play wasPlaying: Bool, reason: String) {
        guard growingUid == uid, mixEngaged, isRunning, index < queue.count, queue[index].uid == uid else { return }
        let it = queue[index]
        let atMs = max(0, Int((atSeconds * 1000).rounded()))
        let left = growingLeftStream?.uid == uid ? growingLeftStream?.np : nil
        growingRefusedUid = uid
        growingFallbackCount &+= 1
        NPMixMode.log("growing song=\(it.id) \(reason) at=\(atMs)ms → plain stream\(left != nil ? " (the one it left)" : "")")
        endMixEngagement()
        if let left {
            DeadAirMeter.shared.transitionBegan(cause: "npmix-fallback")
            playLocalFile(left.url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: left.startMs, rips: rips, player: player,
                          endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: left.startMs),
                          atMs: atMs, deferPlayUntilSeeked: true)
            ownNowPlayingStamp = (left.url, it.id)
            if wasPlaying { beginHandOffRunway(songId: it.id) } else { player.pause() }
            resumeLockWait(it)
        } else {
            if !wasPlaying { growingStartPausedUid = uid }
            startPlayCurrent(fresh: false, resumeAtMs: atMs > 0 ? atMs : nil)
        }
        prefetchRevision &+= 1
    }

    @ObservationIgnored private var lastTouchCovers = false
    /// A buffer-lane stream progressed (wired to the loader's song fan-in): when it is the
    /// CURRENT row's and the row still streams from its presigned URL, its reach flipping
    /// "covers the playhead" re-renders the panel (the bytes themselves aren't observable).
    func noteBufferStreamProgress(_ audioId: String) {
        guard mixMode.enabled || lockBuffering, !mixEngaged, isRunning, index < queue.count,
              queue[index].resolveId == audioId || laneAudioId(queue[index], isCurrent: true) == audioId
                || vocalsMutedEditionSubstitute(queue[index]) == audioId else { return }
        // Phase 4: an Apple Music row — its local copy reaching MusicKit's playhead makes the
        // controls live ("Ready — tap a control to switch to the local copy").
        if coordinator.activeBackend == .appleMusic {
            let ready = appleMusicHandOffReady
            if ready != lastTouchCovers {
                lastTouchCovers = ready
                prefetchRevision &+= 1
                if ready { NPMixMode.log("touch-ready song=\(queue[index].id) — the local copy covers Apple Music's playhead") }
            }
            return
        }
        guard let np = rips.nowPlaying, !np.url.isFileURL, queue[index].matches(np.songId) else { return }
        let covers = growingTouchCovers(queue[index], np)
        if covers != lastTouchCovers {
            lastTouchCovers = covers
            prefetchRevision &+= 1
            if covers { NPMixMode.log("touch-ready song=\(queue[index].id) — the buffer covers the playhead") }
        }
    }

    /// Mix Mode turned on mid-song over a PRESIGNED stream: does the buffer lane's stream of the
    /// same row cover the playhead (+ the resume runway)? A cheap byte estimate (no file open —
    /// `currentTrackMixable` reads it); the DSP re-checks exactly at the touch.
    private func growingTouchCovers(_ it: Item, _ np: RipsStore.NowPlaying) -> Bool {
        guard laneBuffering, !mixEngaged, dsp != nil, growingRefusedUid != it.uid,
              let s = bufferStream?(playedResolveId(it)), !s.failed, s.resolved else { return false }
        let songRel = max(0, player.currentTime - Double(np.startMs ?? 0) / 1000)
        // A per-song CUT starts at the song's 0:00; a digital file / an analog side is the
        // presigned file the AVPlayer is playing (its duration known), offset by the side start.
        let fileDuration: Double?
        let need: Double
        if s.isCut {
            fileDuration = it.lengthMs.map { Double($0) / 1000 }
            need = songRel
        } else {
            fileDuration = player.duration > 0 ? player.duration : it.lengthMs.map { Double($0) / 1000 }
            need = Double(s.startMs ?? 0) / 1000 + songRel
        }
        guard let covered = GrowingFileSchedule.coveredFileSeconds(bytes: s.bytesReceived, expectedBytes: s.expectedBytes,
                                                                   complete: s.isComplete, fileDurationSeconds: fileDuration)
        else { return false }
        return covered >= need + GrowingFileSchedule.resumeRunway
    }

    /// The FIRST TOUCH on a row streaming from its presigned URL whose buffer covers the
    /// playhead: move it onto the growing file in the DSP at the same song position. Same rules
    /// as the phase-2 hand-off — never across an open interruption, never mid-start, a paused
    /// stream stays paused — and the DSP refuses (touching nothing) unless it can play there NOW.
    private func engageGrowingFromStream(_ np: RipsStore.NowPlaying, atSeconds at: Double?, play: Bool?) {
        guard let dsp, index < queue.count else { return }
        let it = queue[index]
        guard !player.interruptionOpen, !isStartPending, resolvingGeneration == nil,
              let s = bufferStream?(playedResolveId(it)), !s.failed else {
            NPMixMode.log("touch song=\(it.id) growing hand-off refused (interruption / start pending / no stream)")
            return
        }
        let songRel = at ?? max(0, player.currentTime - Double(np.startMs ?? 0) / 1000)
        // PAUSED = anything but "the listener wants sound" (the phase-2 rule): a hand-off never STARTS audio.
        let paused = play.map { !$0 } ?? (player.pausedByListener || !player.listenerIntentPlaying)
        armGrowingCallbacks(dsp, uid: it.uid)
        let uid = it.uid
        dsp.onFirstAudio = { [weak self] in
            guard let self, self.growingUid == uid else { return }   // (deferred: the row may have moved on)
            self.handleFirstAudio(source: "dsp-stream-handoff")
        }
        // Open WITHOUT sounding (the AVPlayer is still the only voice), and only if it can play here now.
        guard dsp.engageStreaming(s, lengthMs: sliceLengthMs(it, startMs: s.isCut ? nil : s.startMs),
                                  atSeconds: songRel, songId: it.id, play: false,
                                  atTrackStart: false, requireRunway: true, stemKey: it.stemKey) else {
            clearGrowingCallbacks(dsp)
            dsp.onReachedEnd = nil
            NPMixMode.log("touch song=\(it.id) growing hand-off refused (no runway at \(Int(songRel))s yet)")
            return
        }
        growingUid = it.uid
        growingLeftStream = (it.uid, np)
        stampGrowingNowPlaying(it, url: s.isComplete ? (s.finalURL ?? s.fileURL) : s.fileURL,
                               startMs: s.isCut ? nil : s.startMs)
        publishDSPCard(it, dsp)                   // idles the AVPlayer — exactly one voice at a time
        mixEngaged = true
        if !paused {
            DeadAirMeter.shared.transitionBegan(cause: "npmix-growing-handoff")
            DeadAirMeter.shared.trackStarting(backend: "handoff")
            dsp.resume()
        }
        player.refreshExternalNowPlaying()
        handOffCount &+= 1
        NPMixMode.log("handoff song=\(it.id) stream → DSP growing file at=\(Int(songRel * 1000))ms paused=\(paused ? 1 : 0)")
        persistSession()
    }

    // MARK: - Mix Mode phase 4: Apple Music → the local copy on the FIRST CONTROL TOUCH (Q1)
    //
    // A row already streaming from Apple Music (Mix Mode turned on mid-song, or its rip / buffer
    // landed mid-song) NEVER moves on its own — it finishes on Apple Music. Once its local copy
    // exists (a burned / buffered file, a prefetched cut, or a buffer stream that covers
    // MusicKit's playhead) the panel's controls go live ("Ready — tap a control to switch to the
    // local copy") and the first touch cuts over at MusicKit's smoothed position + the measured
    // lead (`amHandoffLeadMs`; phase 0 couldn't run headless, so 0 until a drive calibrates it —
    // a short seam is accepted per the design). Order — exactly one voice at a time, one card:
    //  1. open the DSP PAUSED at that position (refused ⇒ nothing changes, AM keeps playing),
    //  2. pre-arm a mixable session when the app isn't active (the '!int' lesson),
    //  3. STOP + RELEASE MusicKit (`stopAppleMusicIfActive` → `releaseMusicKit`: queue emptied, so
    //     no stale CarPlay / lock-screen card and nothing for a stale ▶ to resume; its end monitor
    //     is cancelled, so no stray end-of-track advance),
    //  4. re-stamp `rips.nowPlaying` onto the local file WITHOUT counting a play (Apple Music
    //     already counted it) — our own stamp, never read as a jump,
    //  5. take the card back through `beginExternalNowPlaying` (the DSP's position / play / pause
    //     / scrub), then start the DSP. Paused stays paused.
    // `DeadAirMeter` measures the seam (`npmix-am-handoff`), and the `[npmix] am-handoff` line logs
    // MusicKit's raw + smoothed clock, the lead and the target so Levi's drive measures the drift.

    /// The AM → rip lead (ms) added to MusicKit's position at the cut. UserDefaults
    /// `pdj.npmix.amHandoffLeadMs` overrides it (tunable from a drive without a build).
    static var amHandoffLeadMsDefault = 0
    static var amHandoffLeadMs: Int {
        (UserDefaults.standard.object(forKey: "pdj.npmix.amHandoffLeadMs") as? Int) ?? amHandoffLeadMsDefault
    }
    /// Never cut over this close to the end of the Apple Music track — it finishes there.
    static var amHandoffTailGuardSeconds: Double = 3
    /// SEAM (tests): MusicKit's song position, seconds. Production: the provider's smoothed clock.
    @ObservationIgnored var appleMusicPositionOverride: (() -> Double)?
    private var appleMusicPosition: Double { appleMusicPositionOverride?() ?? coordinator.appleMusic.positionSeconds }
    /// Apple Music → local hand-offs performed (diagnostics + tests).
    @ObservationIgnored private(set) var amHandOffCount = 0

    /// Where the local copy of an Apple Music row comes from at the cut.
    private enum AMLocalCopy {
        case burned, cut(URL), growing(MixStreamLoader.Stream)
    }

    /// The local copy that could take the Apple Music row over at `t` (song seconds) — cheap (no
    /// file open): a burned / adopted file, a prefetched per-song cut, or a buffer stream whose
    /// reach covers `t` + the resume runway (a per-song file / cut only: an album side's stream
    /// starts at the side's top).
    private func appleMusicLocalCopy(_ it: Item, atSongSeconds t: Double) -> AMLocalCopy? {
        // The SAME cut Apple Music is streaming: the burn this row resolves under (an
        // edition-substituted row's variant), never a fallback to the other edition.
        // Rule A: under a vocals-muted lock the BASE cut stands in for an un-ripped edition.
        let target = amHandOffTargetId(it)
        if EditionPolicy.resolveStored(base: it.id, decision: it.editionDecision,
                                       isStored: { self.burns.localURL(forSong: $0) != nil })?.id == target {
            return .burned
        }
        if let url = prefetchedCutFile?(target) { return .cut(url) }
        // A growing file that already failed / stalled THIS play (it fell back) is never offered
        // again — a second touch would only hold → fall back → re-resolve Apple Music again.
        guard growingRefusedUid != it.uid,
              let s = bufferStream?(target), !s.failed, s.resolved, s.isCut || (s.startMs ?? 0) == 0,
              let covered = GrowingFileSchedule.coveredFileSeconds(
                bytes: s.bytesReceived, expectedBytes: s.expectedBytes, complete: s.isComplete,
                fileDurationSeconds: it.lengthMs.map { Double($0) / 1000 }),
              covered >= t + GrowingFileSchedule.resumeRunway else { return nil }
        return .growing(s)
    }

    #if DEBUG
    /// Tests: which local copy would take the CURRENT row over at `t` ("burned"/"cut"/"growing").
    func amHandOffCopyKindForTests(atSongSeconds t: Double) -> String? {
        guard index < queue.count else { return nil }
        switch appleMusicLocalCopy(queue[index], atSongSeconds: t) {
        case .burned: return "burned"
        case .cut: return "cut"
        case .growing: return "growing"
        case nil: return nil
        }
    }
    #endif

    /// The id an Apple Music row's local copy must be: its own edition, or (rule A) the base cut.
    private func amHandOffTargetId(_ it: Item) -> String {
        vocalsMutedEditionSubstitute(it) ?? it.resolveId
    }

    /// The hand-off target for the current Apple Music row: MusicKit's position + the lead.
    private func appleMusicHandOffTarget() -> Double {
        max(0, appleMusicPosition + Double(Self.amHandoffLeadMs) / 1000)
    }

    /// Is the current Apple Music row ready to move to its local copy on a touch? Mix Mode
    /// buffering (on, Mix tab idle, not device mode), a DSP, the provider's now-playing IS this
    /// row, audio started, not in the last seconds, and a local copy that covers the cut.
    private var appleMusicHandOffReady: Bool {
        _ = prefetchRevision                     // re-read when a buffer / burn lands
        guard laneBuffering, dsp != nil, isRunning, index < queue.count, !isHeldForResume,
              coordinator.activeBackend == .appleMusic, !mixEngaged else { return false }
        let it = queue[index]
        let am = coordinator.appleMusic
        guard let np = am.nowPlaying, it.matches(np.songId), am.audioConfirmed else { return false }
        let pos = appleMusicPosition
        let length = am.durationSeconds > 0 ? am.durationSeconds : Double(it.lengthMs ?? 0) / 1000
        if length > 0, pos >= length - Self.amHandoffTailGuardSeconds { return false }
        return appleMusicLocalCopy(it, atSongSeconds: appleMusicHandOffTarget()) != nil
    }

    /// THE FIRST TOUCH on an Apple Music row whose local copy exists (see the MARK above).
    private func handOffFromAppleMusic() {
        guard let dsp, index < queue.count else { return }
        let it = queue[index]
        let am = coordinator.appleMusic
        // REVIEW MUST (2026-11-02): MusicKit's OWN start interrupts our session and never ends it
        // (drive logs: "AM play …" + "interruption began … external=1", no "ended"), so
        // `interruptionOpen` alone refused every hand-off of an AM row that followed a local one.
        // A real interruption (a call, Siri) pauses MusicKit too: MusicKit AUDIBLY playing — or
        // paused by the listener on purpose — proves nothing is holding the audio.
        let interruptionHolds = player.interruptionOpen
            && !((am.isPlaying && am.audioConfirmed) || am.pauseIsIntentional)
        guard !interruptionHolds, !isStartPending, resolvingGeneration == nil, appleMusicHandOffReady else {
            NPMixMode.log("am-handoff song=\(it.id) refused (interruption / start pending / not ready)")
            return
        }
        let smoothed = appleMusicPosition
        let raw = am.rawPlaybackTimeSeconds
        let leadMs = Self.amHandoffLeadMs
        let target = appleMusicHandOffTarget()
        let wasPlaying = am.isPlaying
        guard let copy = appleMusicLocalCopy(it, atSongSeconds: target) else { return }
        // 1) Open the DSP PAUSED at the target — MusicKit is still the only voice.
        let url: URL
        let startMs: Int?
        let kind: String
        switch copy {
        case .burned:
            guard let res = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision) else { return }
            guard res.id == amHandOffTargetId(it) else { res.release?(); return }
            let start = burns.startMs(forSong: res.id)
            dsp.engage(url: res.url, startMs: start, lengthMs: sliceLengthMs(it, startMs: start), atSeconds: target, songId: it.id,
                       play: false, release: res.release, stemKey: it.stemKey)
            url = res.url; startMs = start; kind = "burned"
        case let .cut(u):
            dsp.engage(url: u, startMs: nil, lengthMs: it.lengthMs, atSeconds: target, songId: it.id, play: false,
                       stemKey: it.stemKey)
            url = u; startMs = nil; kind = "cut"
        case let .growing(stream):
            armGrowingCallbacks(dsp, uid: it.uid)
            guard dsp.engageStreaming(stream, lengthMs: sliceLengthMs(it, startMs: stream.isCut ? nil : stream.startMs),
                                      atSeconds: target, songId: it.id,
                                      play: false, atTrackStart: false, requireRunway: true, stemKey: it.stemKey) else {
                clearGrowingCallbacks(dsp)
                dsp.onReachedEnd = nil
                NPMixMode.log("am-handoff song=\(it.id) refused by the DSP (no runway at \(Int(target))s) — stays on Apple Music")
                return
            }
            growingUid = it.uid
            growingLeftStream = nil                 // a fallback re-resolves the row (rip-first if instant)
            url = stream.isComplete ? (stream.finalURL ?? stream.fileURL) : stream.fileURL
            startMs = stream.isCut ? nil : stream.startMs
            kind = "growing"
        }
        guard dsp.isEngaged else {
            NPMixMode.log("am-handoff song=\(it.id) refused by the DSP (\(kind) file unreadable) — stays on Apple Music")
            return
        }
        dsp.onReachedEnd = { [weak self] in self?.handleDSPEnded() }
        if wasPlaying {
            DeadAirMeter.shared.transitionBegan(cause: "npmix-am-handoff")
            DeadAirMeter.shared.trackStarting(backend: "dsp-\(kind)")
        }
        // 2) A locked phone can't activate an exclusive session once MusicKit stops: mixable first.
        //    (MusicKit's start left our session's interruption open — it is over now: without
        //    this the growing file's hold fallback below would never fire.)
        player.clearStaleInterruptionForStart(reason: "am-handoff")
        player.prearmHandoffSession(reason: "am-handoff song=\(it.id)")
        // 3) MusicKit goes quiet and is RELEASED (queue emptied — no stale card, no stray end).
        coordinator.stopAppleMusicIfActive()
        // 4) Same song, same history play: re-stamp the source WITHOUT counting a play.
        rips.setNowPlaying(RipsStore.NowPlaying(songId: it.id, title: it.title, artist: it.artist,
                                                url: url, live: false, startMs: startMs, seekMs: startMs,
                                                waveform: nil), announce: false)
        ownNowPlayingStamp = (url, it.id)
        // 5) The card + remote transport come back to us (one writer), then the DSP sounds.
        publishDSPCard(it, dsp)
        mixEngaged = true
        if wasPlaying {
            dsp.resume()
            // A complete file renders at once; a growing one reports its own first audio.
            if case .growing = copy {
                dsp.onFirstAudio = { [weak self] in
                    guard let self, self.growingUid == it.uid else { return }
                    DeadAirMeter.shared.firstAudio()
                }
            } else {
                DeadAirMeter.shared.firstAudio()
            }
        }
        player.refreshExternalNowPlaying()
        if amHandOffTargetId(it) != it.resolveId { noteEditionSubstitution(it, amHandOffTargetId(it), via: "am-handoff") }
        amHandOffCount &+= 1
        let rawText = raw.map { String(format: "%.2f", $0) } ?? "-"
        NPMixMode.log("am-handoff song=\(it.id) Apple Music → DSP \(kind) amRaw=\(rawText)s amSmoothed=\(String(format: "%.2f", smoothed))s lead=\(leadMs)ms target=\(String(format: "%.2f", target))s paused=\(wasPlaying ? 0 : 1)")
        persistSession()
    }

    /// A rip the server finished (`RipsStore.onRipReady`, after the manifest refresh): a Mix
    /// Mode row that was Apple-Music-only is RIPPED now — re-plan so its song (+ stems) buffer.
    func noteRipLanded(_ songId: String) {
        // (the next row may be here now, or this one's file replaced)
        djRowKey = nil
        applyDJSoundEnd()
        guard mixMode.enabled || lockBuffering, isRunning, index < queue.count else { return }
        // A song further back just became mixable: DJ Mode may bring it forward.
        if ripAheadActive, djActive, queue[(index + 1)...].prefix(Self.djPlanWindow).contains(where: { $0.matches(songId) }) {
            scheduleDJReplan(reason: .analysis)
        }
        let window = protectedWindowSongIds()
        guard window.contains(songId) || window.contains(SongVariant.baseId(songId)) else { return }
        NPMixMode.log("rip landed song=\(songId) — buffering it")
        prefetchRevision &+= 1
        scheduleStemLockReplan()
    }

    /// MEDIA SERVICES RESET while the DSP owns the audio (np-mix-mode §4.4): the engine graph is
    /// gone, so tear the engagement down and put the track back on the AVPlayer at the DSP's
    /// last position (paused stays paused). No-op when nothing is engaged.
    func handleMediaServicesReset() {
        guard mixEngaged, isRunning, index < queue.count, let dsp else {
            // Nothing engaged — the DSP graph is orphaned all the same: recreate it so the next
            // engage (a control touch, every Stem Lock track start) doesn't play into nothing.
            dsp?.rebuildAfterMediaReset()
            return
        }
        let atMs = max(0, Int((dsp.currentTime * 1000).rounded()))
        let wasPlaying = dsp.isPlaying
        let it = queue[index]
        let wasGrowing = growingUid == it.uid && dsp.isStreamingMain
        NPMixMode.log("media services reset while engaged song=\(it.id) at=\(atMs)ms — \(wasGrowing ? "re-start on the growing file" : "back to the AVPlayer")")
        endMixEngagement()
        dsp.rebuildAfterMediaReset()
        if wasGrowing {
            // A still-growing partial can't go to the AVPlayer: re-enter the row (the growing
            // path again, on the fresh graph) at the same position — paused stays paused.
            if !wasPlaying { growingStartPausedUid = it.uid }
            startPlayCurrent(fresh: false, resumeAtMs: atMs)
            return
        }
        guard let np = rips.nowPlaying, it.matches(np.songId), np.url.isFileURL else {
            startPlayCurrent(fresh: false, resumeAtMs: atMs)
            return
        }
        playLocalFile(np.url, songId: it.id, title: it.title, artist: it.artist,
                      startMs: np.startMs, rips: rips, player: player,
                      endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: np.startMs),
                      atMs: atMs, deferPlayUntilSeeked: true)
        ownNowPlayingStamp = (np.url, it.id)
        if !wasPlaying { player.pause() }
        // The locks re-take the track on the FRESH graph at the same position (a reset must not
        // silently drop the carried stems / effects for the rest of the song).
        applyLocksOnTrackStart(resumeAtMs: atMs)
    }

    // MARK: - Internals

    /// The absolute position (ms) at which a track that SHARES a multi-song file should
    /// advance: its per-song start offset within the shared mp3 + its known length. Returns
    /// nil for a PER-SONG file (no shared offset → `startMs` nil): those have their OWN natural
    /// end, so we must NOT cut them at the catalog length (which can be missing/short). ONLY
    /// analog album rips share one mp3 across songs, and they carry a non-nil per-song
    /// `startMs` — so a non-nil `startMs` is exactly the signal that the length boundary is
    /// needed (the natural `.AVPlayerItemDidPlayToEndTime` would otherwise only fire at the
    /// END OF THE WHOLE album file).
    ///
    /// When the rips manifest knows the whole side (`AlbumFileTimeline`), the song ends at its
    /// own end on the record (edited, else detected + a fade grace, never past the next song's
    /// start) — never at `startMs + catalog length`, which rarely matches a vinyl pressing and
    /// cut songs off mid-phrase (Levi, 2026-11-07).
    ///
    /// ALBUM RUN (Levi, 2026-11-08: "when I play a vinyl album … it should play from the
    /// beginning of that entire album audio file to the end unless I skip"): when the queue
    /// plays the record IN ORDER, the file just keeps playing. A song whose next queued row is
    /// the next song on the same file ends exactly at that song's start (no early end, no
    /// skipped gap — the run-out between songs plays as part of the side), and the record's
    /// last song, reached through the album, plays to the file's natural end. A song played
    /// on its own (the next row is something else) keeps its own end on the record, so a
    /// playlist never sits through minutes of run-out groove.
    private func sharedFileEndBoundaryMs(_ it: Item, startMs: Int?) -> Int? {
        guard let startMs else { return nil }
        if let tl = albumTimeline(forSong: it.id), tl.segment(for: it.id)?.startMs == startMs {
            let run = albumRun(it, in: tl)
            if let next = run.next { return next.startMs }
            if run.fromPrevious, tl.isLast(SongVariant.baseId(it.id)) { return nil }
            return tl.endMs(of: it.id)
        }
        guard let len = it.lengthMs, len > 0 else { return nil }
        return startMs + len
    }

    /// How `it` sits in an in-order run of its record: `next` = the next song on the file when
    /// that is also the next row to play (and `it` won't replay — repeat-one / a per-row
    /// repeat count keep the song's own end); `fromPrevious` = the row before `it` is the
    /// record's previous song (the album is playing through).
    private func albumRun(_ it: Item, in tl: AlbumFileTimeline) -> (next: AlbumFileTimeline.Segment?, fromPrevious: Bool) {
        let base = SongVariant.baseId(it.id)
        guard let pos = queue.firstIndex(where: { $0.uid == it.uid }) ?? (queue.indices.contains(index) && queue[index].matches(it.id) ? index : nil)
        else { return (nil, false) }
        var next: AlbumFileTimeline.Segment?
        let replays = effectiveRepeatMode == .one || CollectionMembership.normalizedRepeat(it.repeatCount) > 1
        if !replays, pos + 1 < queue.count, let seg = tl.next(after: base),
           SongVariant.baseId(queue[pos + 1].id) == seg.songId {
            next = seg
        }
        let fromPrevious = pos > 0 && tl.previous(before: base).map { SongVariant.baseId(queue[pos - 1].id) == $0.songId } == true
        return (next, fromPrevious)
    }

    /// ALBUM FROM THE TOP (Levi, 2026-11-08: "from the beginning of that entire album audio
    /// file to the end"): the record's FIRST song, starting fresh with the album queued to
    /// play through, starts at the file's 0:00 — the needle drop and lead-in groove before the
    /// first detected song — instead of the detected start. The song's identity (its start for
    /// boundary and position math) is unchanged; only where playback begins moves.
    private func albumLeadIn(_ it: Item, startMs: Int?) -> Bool {
        guard let startMs, startMs > 0, let tl = albumTimeline(forSong: it.id),
              tl.segments.first?.songId == SongVariant.baseId(it.id),
              tl.segments.first?.startMs == startMs
        else { return false }
        return albumRun(it, in: tl).next != nil
    }

    /// The layout of the shared album file `songId` plays from (user boundary edits applied).
    private func albumTimeline(forSong songId: String) -> AlbumFileTimeline? {
        AlbumFileTimeline.forSong(SongVariant.baseId(songId), manifest: rips.manifest,
                                  layout: SegmentOverrides.shared.snapshot)
    }

    /// The DSP's slice length for a shared-side song: up to its timeline end (the same end the
    /// AVPlayer path's boundary uses), else the catalog length.
    private func sliceLengthMs(_ it: Item, startMs: Int?) -> Int? {
        if let startMs, let end = sharedFileEndBoundaryMs(it, startMs: startMs), end > startMs {
            return end - startMs
        }
        return it.lengthMs
    }

    /// Where the deck is inside the shared album file it's playing (absolute ms), for the album
    /// waveform's playhead — nil when the deck isn't on a shared side. The engaged DSP's clock
    /// is SONG-relative, the AVPlayer's absolute-in-file.
    func albumFilePositionMs() -> Int? {
        guard isRunning, !isHeldForResume, coordinator.activeBackend != .appleMusic,
              let np = rips.nowPlaying, !np.live, let start = np.startMs else { return nil }
        if mixEngaged, let dsp { return start + Int(dsp.currentTime * 1000) }
        return Int(player.clock.currentTime * 1000)
    }

    /// True while the AVPlayer itself plays the whole side (its duration is the FILE's length);
    /// false while the DSP owns the audio (its duration is one song's slice).
    var playerOwnsSideClock: Bool { !mixEngaged }

    /// How far past the next song's start the playhead may sit for the boundary to GLIDE onto it
    /// in place (the boundary fires on the ~4 Hz clock, so it lands a tick past). A playhead
    /// further BEFORE the next start than this (a side flip / long gap after the song's end) is
    /// skipped with an in-place seek.
    static let glideToleranceMs = 3_000

    /// ALBUM GLIDE (Levi, 2026-11-07: "when I play a vinyl album start to finish it should just
    /// play the original album file"). The song that just ended and the one the deck advanced
    /// onto are NEIGHBOURS in the same shared album file, and the playhead is at the new one's
    /// start: keep the SAME player item running — no reload, no seek, no gap — and only move
    /// the deck's identity (title, card, history, boundary) onto the new song. Any state the
    /// in-place move can't carry (a Mix/DSP engagement, a lock wanting a local lane, a held
    /// deck, a live capture, Apple Music) declines, and the normal reload start runs instead.
    private func glideInSameFile() -> Bool {
        let pos = Int(player.clock.currentTime * 1000)
        guard index > 0, index < queue.count, !mixEngaged, !localLaneWanted, !isHeldForResume,
              mayStartRow(index),
              coordinator.activeBackend != .appleMusic, !player.isLive,
              let np = rips.nowPlaying, !np.live, np.startMs != nil,
              queue[index - 1].matches(np.songId),
              let tl = albumTimeline(forSong: np.songId),
              let next = tl.next(after: SongVariant.baseId(np.songId)),
              queue[index].id == next.songId,
              let curStart = np.startMs,
              pos >= curStart, pos <= next.startMs + Self.glideToleranceMs
        else { return false }
        // A gap between this song's end and the next one's start (the record's run-out / a side
        // flip): skip it in the SAME item. Seek BEFORE re-arming the boundary, so a clock tick
        // still carrying the old position can't fire the new song's end.
        if next.startMs - pos > Self.glideToleranceMs { player.seek(to: Double(next.startMs) / 1000) }
        retargetInPlace(queue[index], startMs: next.startMs, from: np, backend: "glide")
        return true
    }

    /// ALBUM SKIP (Levi, 2026-11-08: "I get in the middle and I need to skip to get to the
    /// beginning of the next side … that should just work"): ⏭ / ⏮ onto a row that is a song
    /// in the SAME shared album file the deck is playing — seek inside the loaded file to that
    /// song's start and move the deck's identity onto it, instead of reloading the file. Run
    /// right after `index` moved; declines (→ the normal reload start) for anything the
    /// in-place move can't carry. A skip while paused starts playback, exactly as a reload would.
    private func jumpInSameFile(backend: String) -> Bool {
        guard index < queue.count, !mixEngaged, !localLaneWanted, !isHeldForResume,
              mayStartRow(index),
              coordinator.activeBackend != .appleMusic, !player.isLive,
              let np = rips.nowPlaying, !np.live, np.startMs != nil,
              let tl = albumTimeline(forSong: np.songId),
              let seg = tl.segment(for: SongVariant.baseId(queue[index].id))
        else { return false }
        // Seek FIRST: the target's end boundary must never meet the old position.
        player.seek(to: Double(seg.startMs) / 1000)
        retargetInPlace(queue[index], startMs: seg.startMs, from: np, backend: backend)
        if player.pausedByListener { player.play() }
        return true
    }

    /// Move the deck's identity onto `it` — a song inside the file the player ALREADY has
    /// loaded, starting at `startMs` — without touching the audio. The bookkeeping a normal
    /// `playCurrent` start does, minus the load: claim a generation (a stale resolve can't land
    /// over us), re-arm the skip tracker / repeat count, re-stamp now-playing (counts the play +
    /// history; marked OURS so the jump-adopter ignores it), retitle the card, and arm the new
    /// song's own end boundary.
    private func retargetInPlace(_ it: Item, startMs: Int, from np: RipsStore.NowPlaying, backend: String) {
        playTask?.cancel()
        startQueued = false                   // the cancelled start never runs `playCurrent`'s clear
        playGeneration &+= 1
        coordinator.supersedePendingPlay()
        onTrackRestart?(it.id)
        resetTrackAudible()
        reconcileRipWindow()
        currentPlaysRemaining = CollectionMembership.normalizedRepeat(it.repeatCount)
        // The CURRENT catalog title (a rename made in the waveform editor shows at once), else
        // the row's snapshot.
        let names = catalogNames?(it.id) ?? (it.title, it.artist)
        // The row is a new play (PlayCountLedger): its count and log are claimed by the stamp below.
        PlayCountLedger.shared.moveRowPlay(rowUid: it.uid, songId: it.id)
        var moved = np
        moved.songId = it.id
        moved.title = names.title
        moved.artist = names.artist
        moved.startMs = startMs
        moved.seekMs = startMs
        ownNowPlayingStamp = (np.url, it.id)
        rips.setNowPlaying(moved)
        player.retitleInPlace(title: names.title, artist: names.artist, songId: it.id)
        player.setEndBoundary(ms: sharedFileEndBoundaryMs(it, startMs: startMs), songStartMs: startMs)
        logTrackStart(it, backend: backend, resumeAtMs: nil)
        handleFirstAudio(source: backend)
        prefetchUpcoming()
        // DJ Mode: an in-place move is a track start too — re-plan, and once the side's run is
        // over (the record's last queued song) take it into the DSP so its END can mix out.
        // (A glide sits where the clock is; a jump's seek hasn't landed — the song's top.)
        if djMode.enabled {
            let rel = backend == "glide" ? max(0, Int(player.clock.currentTime * 1000) - startMs) : 0
            applyDJOnTrackStart(resumeAtMs: rel, liveClock: false, rampLevel: true)
        }
    }

    /// ALBUM WAVEFORM SCRUB: jump to absolute position `fileMs` of the shared album file the
    /// deck is playing — the song under that position becomes current (its title, card and
    /// history), and the audio seeks inside the same file. Returns false when the deck isn't
    /// on a shared album file that holds that position's song (the caller then starts the
    /// album there instead, via `cueNextStart`).
    @discardableResult
    func seekAlbumFile(toFileMs fileMs: Int) -> Bool {
        performanceSettle()   // the heard time up to the seek is settled before the playhead moves
        guard isRunning, !isSingleActive, index < queue.count, !isHeldForResume, !player.isLive,
              coordinator.activeBackend != .appleMusic,
              let np = rips.nowPlaying, !np.live, np.startMs != nil, queue[index].matches(np.songId),
              let tl = albumTimeline(forSong: np.songId), let seg = tl.segment(atMs: fileMs)
        else { return false }
        let ms = max(0, fileMs)
        DiagLog.shared.telemetry("action", "album scrub song=\(seg.songId) fileMs=\(ms)")
        if queue[index].id == seg.songId {
            // Same song: a plain seek. The DSP's clock (an engaged Mix) is SONG-relative.
            player.seek(to: Double(mixEngaged ? ms - seg.startMs : ms) / 1000)
            return true
        }
        guard let pos = nearestOccurrence(of: seg.songId, to: index), mayStartRow(pos) else { return false }
        noteAdvanceAway()
        noteUserTransport()
        waitingForLive = false
        index = pos
        persistSession(positionMs: max(0, ms - seg.startMs))
        if !mixEngaged, !localLaneWanted {
            // Seek FIRST: the new song's (earlier) end boundary must never meet the old position.
            player.seek(to: Double(ms) / 1000)
            retargetInPlace(queue[pos], startMs: seg.startMs, from: np, backend: "album-scrub")
        } else {
            startPlayCurrent(fresh: true, resumeAtMs: max(0, ms - seg.startMs))
        }
        return true
    }

    /// One-shot cue for the NEXT fresh start: when it lands on `songId`, it starts `atMs` into
    /// the song instead of at its top. The album waveform's scrub on an album that isn't
    /// playing yet arms this, then starts the album from that song. Expires after 30 s.
    func cueNextStart(songId: String, atMs: Int) {
        pendingStartCue = (songId, atMs, Date())
    }
    @ObservationIgnored private var pendingStartCue: (songId: String, atMs: Int, at: Date)?

    /// The queue index of the occurrence of `id` NEAREST to `ref`, preferring a FORWARD
    /// occurrence on a tie (the DJ usually taps a row later in the set). A setlist may repeat a
    /// song and the now-playing handoff carries no queue position, so this is the best
    /// disambiguation available from the song id alone.
    private func nearestOccurrence(of id: String, to ref: Int) -> Int? {
        var best: Int?
        for i in queue.indices where queue[i].matches(id) {
            guard let b = best else { best = i; continue }
            let di = abs(i - ref), db = abs(b - ref)
            if di < db || (di == db && i >= ref) { best = i }
        }
        return best
    }

    /// Observe `RipsStore.nowPlaying` so a manual row ▶ on a track that's IN this running set
    /// REPOSITIONS the sequencer to it (and keeps auto-advancing) instead of the set silently
    /// stopping when that manually-started track ends. One-shot tracking, re-armed on each
    /// change (the first line of `adoptNowPlayingIfJumped`). `onChange` is a nonisolated
    /// `@Sendable` closure, so it can only hop back onto the main actor — it can't re-arm
    /// synchronously; the one-turn gap is sub-millisecond and unreachable by a human tap.
    /// Armed ONCE in `init` and self-perpetuating — never re-armed from `play()` (that would
    /// stack observers and fan out). Dies when this player deallocates (`weak self`).
    private func observeNowPlaying() {
        // The change callback runs in a Task later. A single that starts or clears in between changes the token, so the
        // queued adopt is then the single's own song, not a jump (see adoptQueuedAfterChange).
        withObservationTracking {
            _ = rips.nowPlaying?.songId
            // An Apple Music row ▶ never touches `rips.nowPlaying` — its identity lands on
            // the coordinator instead. Track it (and the backend flip, which arrives one
            // main-actor turn later) so AM jumps adopt exactly like rip/burned ones.
            _ = coordinator.appleMusic.nowPlaying?.songId
            _ = coordinator.activeBackend
        } onChange: { [weak self] in
            // The stamp is taken when the adopt is queued (here, on the main actor), so a single that started earlier is
            // not a stale stamp.
            MainActor.assumeIsolated {
                let stamp = self?.singleToken.current ?? -1
                let wasSingle = self?.isSingleActive ?? false
                Task { @MainActor in self?.adoptQueuedAfterChange(stamp: stamp, wasSingle: wasSingle) }
            }
        }
    }

    /// Reacts to a `nowPlaying` change. If a set is running and the now-playing song is a
    /// DIFFERENT queue member than the current index (a manual jump from a row ▶), move the
    /// index onto it and arm its length boundary so it auto-advances. The sequencer's OWN
    /// plays set `nowPlaying` to `queue[index]`, so the equality guard makes those a no-op —
    /// no restart loop. The adopted track's boundary is keyed off `nowPlaying.startMs` (the
    /// source the row actually loaded) so a shared-album track is bounded and a per-song one
    /// keeps its natural end. (Duplicate occurrences: disambiguated by `nearestOccurrence`; an
    /// exact-tie jump to another occurrence of the CURRENT song stays put — see the guard.)
    private func adoptNowPlayingIfJumped() {
        observeNowPlaying()   // re-arm for the next change (always, even on the no-op paths)
        if isSingleActive { return }   // Now Playing single: a single's own now-playing change is not a jump (1c-i)
        guard isRunning, index < queue.count else { return }
        // OUR OWN in-place re-stamp (a Mix Mode hand-off / media-reset hand-back moved the SAME
        // row onto another URL). This observer runs a turn later — if the index moved in that
        // turn (an end / skip right after the hand-off), the stale stamp would read as a foreign
        // jump BACK to the row we just left. Never a jump.
        if let own = ownNowPlayingStamp {
            // URL *and* song: two songs of one analog side share a file — a foreign play of the
            // other song on it is a real jump (the DSP must not keep rendering ours over it).
            if rips.nowPlaying?.url == own.url, rips.nowPlaying?.songId == own.songId,
               coordinator.activeBackend != .appleMusic { return }
            ownNowPlayingStamp = nil       // someone else stamped since: judge it normally
        }
        // The manual play's identity comes from whichever backend OWNS the audio: an Apple
        // Music row ▶ sets `coordinator.appleMusic.nowPlaying`, never `rips.nowPlaying` —
        // keying off the rip path alone left AM jumps unadopted (deck + widget stale on the
        // old track, transport routed to the idle engine, end guard silently stopping the set).
        let am = coordinator.activeBackend == .appleMusic
        // `matches` (not `id ==`): the sequencer's OWN substituted play resolves under the
        // VARIANT id ("sng_…_clean"), which must stay a no-op here — treating it as a foreign
        // jump would run `endMixEngagement` against our own track.
        guard let npId = am ? coordinator.appleMusic.nowPlaying?.songId : rips.nowPlaying?.songId else { return }
        if queue[index].matches(npId) {
            // Telemetry only (no behaviour change): log the same-id case when the engine's id is a
            // variant of the row or occurs more than once in the queue. Plain repeats stay silent.
            let occurrences = queue.reduce(0) { $0 + ($1.matches(npId) ? 1 : 0) }
            if occurrences > 1 || queue[index].id != npId {
                DisplayTelemetry.trace("adopt-same index=\(index) row=\(queue[index].id) engine=\(npId) "
                    + "occurrences=\(occurrences) backend=\(coordinator.activeBackend?.rawValue ?? "none")")
            }
            return
        }
        // A CONFIRMED foreign jump — the user played another row over the current track. This
        // sits BEFORE the not-in-set early return on purpose: a NON-member single taking over
        // is also "jumping to another row". The old track's clock is already gone (now-playing
        // was re-stamped by the new play), so `liveClock: false` → the tracker's samples decide.
        // No double-fire with `playNow(_:)`: that path moves `index` first, so this guard makes
        // its adopt a no-op.
        noteAdvanceAway(liveClock: false)
        // F4 (double-audio guard): ANY nowPlaying change to a DIFFERENT track means the AVPlayer / AM
        // now owns that track's audio (its play path already reclaimed the card) — so tear down any
        // orphaned DSP engagement here, BEFORE the not-in-set early return below. Otherwise a NON-member
        // single-row play (a Browse/collection single) would return early with the DSP still rendering
        // the OLD set track → two songs at once. A non-member play thus stops the DSP while leaving the
        // set index untouched (matching pre-F4, where the single reused the same AVPlayer and stopped
        // the set audio); the in-set adopt below then proceeds unchanged.
        endMixEngagement()
        // not in set / refused: index stays on the old row (the deck keeps showing queue[index])
        guard let pos = nearestOccurrence(of: npId, to: index) else {
            DisplayTelemetry.trace("adopt-exit notInQueue index=\(index) row=\(queue[index].id) engine=\(npId) "
                + "backend=\(coordinator.activeBackend?.rawValue ?? "none")")
            return
        }
        guard mayStartRow(pos) else {
            DisplayTelemetry.trace("adopt-exit refused index=\(index) pos=\(pos) row=\(queue[pos].id) engine=\(npId) "
                + "backend=\(coordinator.activeBackend?.rawValue ?? "none")")
            return
        }
        NPLog.trace("setlist ADOPT jump → index \(pos) id=\(npId) via \(am ? "appleMusic" : "rip")")
        noteUserTransport()          // a manual member play is the listener acting
        resetTrackAudible()
        // A manual member play makes a RESTORED (held) deck live: real audio is sounding, so
        // arm the end hooks + position sampler exactly as a resume would.
        exitHoldIfNeeded()
        index = pos
        // A manual member play is a new play, and its count (and log) already happened on the surface that started it.
        PlayCountLedger.shared.moveRowPlay(rowUid: queue[pos].uid, songId: queue[pos].id, alreadyCounted: true)
        noteTransition(.user)
        waitingForLive = false
        persistSession(positionMs: 0)
        // Jumped onto a new track (a manual member play) — arm ITS repeat count, not the
        // previous track's leftover, so it loops the right number of times on natural end.
        currentPlaysRemaining = CollectionMembership.normalizedRepeat(queue[pos].repeatCount)
        reconcileRipWindow()
        if am {
            // The row ▶ started the stream but knows nothing about cards — run the same
            // handoff `playCurrent`'s AM branch does (macOS: abdicate; iOS: impersonate).
            handOffCardToAppleMusic(for: queue[pos])
        } else {
            // The EDITION ladder: a substituted row's burned file lives under the variant id,
            // a pre-edition burn under the base.
            if hasDeviceFile(queue[pos]) { loadedAnyDeviceTrack = true }
            player.setEndBoundary(ms: sharedFileEndBoundaryMs(queue[pos], startMs: rips.nowPlaying?.startMs),
                                  songStartMs: rips.nowPlaying?.startMs)
        }
        // The row's own play started the audio a hop ago: the lock takes it over from wherever
        // the AVPlayer's clock is now.
        applyLocksOnTrackStart(resumeAtMs: nil, liveClock: true)
    }

    /// Hand the system Now Playing card to the Apple Music stream for `it` — the shared tail
    /// of BOTH ways a set lands on an AM track (our own `playCurrent` and adopting a manual
    /// row ▶). On iOS/CarPlay MusicKit writes NOTHING to the card and swallows ⏭ (its queue
    /// is one song), so PlayerEngine impersonates it (title/artist/artwork + live position;
    /// ⏭/⏮/play-pause drive THIS set + the stream). On macOS MusicKit's
    /// ApplicationMusicPlayer ALREADY publishes a full Control Center entry, so a second
    /// writer would show a DUPLICATE source — there our engine only goes inert.
    private func handOffCardToAppleMusic(for it: Item) {
        #if os(macOS)
        player.idleForExternalPlayback()
        #else
        player.beginExternalNowPlaying(
            title: it.title, artist: it.artist, songId: it.id,
            durationSeconds: coordinator.appleMusic.durationSeconds > 0
                ? coordinator.appleMusic.durationSeconds
                : Double(it.lengthMs ?? 0) / 1000,
            position: { [weak coordinator] in coordinator?.appleMusic.positionSeconds ?? 0 },
            isPlaying: { [weak coordinator] in coordinator?.appleMusic.isPlaying ?? false },
            play: { [weak coordinator] in coordinator?.appleMusic.resume() },
            pause: { [weak coordinator] in coordinator?.appleMusic.pausePlayback() })
        #endif
    }

    /// Silence every lane before a single loads: the streaming lanes (whatever `activeBackend` says), then the
    /// engine and Mix. `stopNonEngineLanes` never touches the engine, so a local hand-over does not use this.
    /// `player.stop()` does not touch the DSP engine, so `endMixEngagement()` is called too.
    func silenceAllLanes() {
        logLane("stop:coordinator")
        coordinator.stopNonEngineLanes()          // clears activeBackend and stops a tracked AM or YouTube lane
        // A superseded Apple Music play (activeBackend already nil) can still sound: stop it too. `isPlaying` is a
        // mirror that can be stale, so a stamped now-playing song counts as sounding as well.
        if coordinator.appleMusic.isPlaying || coordinator.appleMusic.nowPlaying != nil {
            logLane("stop:appleMusic")
            coordinator.appleMusic.stop()
        }
        logLane("stop:burned")
        player.stop()
        endMixEngagement()
    }

    // MARK: Now Playing single — state, capture and clear (1c-i)

    /// True while a single plays over the set.
    var isSingleActive: Bool { interruptingSingle != nil }

    /// Set by RemoteSessionController while this device is a speaker or host in an active shared session. Every single
    /// exit then lands held on the interrupted row (or the continue-from row): nothing loads or sounds, and the
    /// controller's reconcile sets the row, position and play state. False outside a session.
    var singleReturnsHeld: Bool = false
    /// With `singleReturnsHeld`: the shared session is paused, so the held landing is paused.
    var singleReturnsPaused: Bool = false

    /// Bumped when the LISTENER's own action (a set start, a jump, play-now, rewind, Stop) ends a single. The Remote
    /// session reads it to tell that change apart from the single simply finishing.
    private(set) var listenerEndedSingleSeq = 0
    /// Remote-session hooks at a single's boundaries. `remoteSingleWillEnd` runs first in `endSingle`, before the single
    /// changes; `remoteSingleDidLand` runs last in `applySingleOutcome`, after the landing's own transition. The controller
    /// takes its baseline at the landing, so presses before it belong to the single and presses after it are the listener's.
    @ObservationIgnored var remoteSingleWillEnd: (() -> Void)?
    @ObservationIgnored var remoteSingleDidLand: (() -> Void)?
    /// Bumped at every single start and every single end, so a reader that looks only between ticks still sees a
    /// single that came and went in between.
    private(set) var singleEdgeSeq = 0

    /// This device became a Remote CONTROLLER: a single over the set ends silently — no command, no row start. The
    /// controller's silence then holds the row like any set (`holdSilentForRemote`).
    /// A controller ends a single silently. The set is HELD on the interrupted row at the position the single captured,
    /// not at whatever the engine reads after the silence (the single's own position on Apple Music).
    func endSingleSilentlyForRemote() {
        guard isSingleActive else { return }
        let captured = endSingle()
        guard let c = captured else { return }
        isHeldForResume = true
        heldByRemote = true
        pendingResumeMs = c.positionMs > 0 ? c.positionMs : nil
    }

    /// What the set itself is doing: while a single sounds, the state the set was captured in (the single's audio is
    /// not the set's); otherwise the live read.
    var setPlaybackForRemote: (isPlaying: Bool, positionMs: Int) {
        if isSingleActive {
            guard let c = singleCapture else { return (false, 0) }
            return (c.state == .playing, c.positionMs)
        }
        return (isAudiblyPlaying, songPositionMs)
    }

    /// Record what the set is doing before a single cancels anything. Kept across successive singles: the first
    /// capture is the one the set returns to. Returns nil when there is no row to capture.
    @discardableResult
    private func captureForSingle() -> SingleCapture? {
        if let existing = singleCapture { return existing }
        guard isRunning, index < queue.count else { return nil }
        let state: SetPlayState = isHeldForResume ? .held : (isAudiblyPlaying || isStartInFlight ? .playing : .paused)
        let capture = SingleCapture(rowUid: queue[index].uid,
                                    followingUids: queue[(index + 1)...].map(\.uid),
                                    positionMs: sessionPositionMs(),
                                    state: state,
                                    playsRemaining: currentPlaysRemaining)
        singleCapture = capture
        return capture
    }

    /// Clear a single: cancel its task, supersede its pending play, and silence every lane. The silence runs while
    /// `interruptingSingle` is still set, so the callbacks it triggers are ignored by the guards. Returns the
    /// capture the single held, for the caller that resumes the set.
    @discardableResult
    private func endSingle() -> SingleCapture? {
        remoteSingleWillEnd?()
        singleToken.advance()
        singleTask?.cancel(); singleTask = nil
        coordinator.supersedePendingPlay()
        silenceAllLanes()
        let captured = singleCapture
        coordinator.ripProvider.onPlayFailed = nil
        singleLastPositionMs = nil
        singleLoading = false
        singleSounded = false
        singleDecided = false
        singleTimer?.cancel(); singleTimer = nil
        keepAlive.release(.start, why: "single-ended")
        singleHoldSilent = false
        singleUserPaused = false
        interruptingSingle = nil
        singleCapture = nil
        return captured
    }

    // MARK: Now Playing single — playSingle and its loader (1c-ii)

    private enum SingleLoadResult { case loaded, failed, timedOut, cancelled }

    /// The start window for a single: a load that has not won by then counts as failed before sound.
    private var singleStartTimeout: UInt64 {
        #if DEBUG
        if let o = singleStartTimeoutOverrideForTests { return o }
        #endif
        return 12_000_000_000
    }

    /// A caller's tap on the song already on (Browse, Discover): pause or resume it through the lane it plays on, as the
    /// collection row does. False when that song is not the one on, so the caller starts it.
    func toggleCallerSongIfOn(_ songId: String) -> Bool {
        // The lane the song plays on: Apple Music, then YouTube, then a local file. A local file only when no cloud lane is
        // on: rips.nowPlaying can still name the previous local song.
        let onAppleMusic = coordinator.isAppleMusicNowPlaying(songId)
        // Compared by base id: a no-set start under Prefer explicit plays "<id>_explicit", and the tap is still the same song.
        let base = SongVariant.baseId(songId)
        let youTubeId: String? = coordinator.youtube?.songId
        let localId: String? = rips.nowPlaying?.songId
        let onYouTube = !onAppleMusic && coordinator.activeBackend == .youtube
            && youTubeId.map(SongVariant.baseId) == base
        let onLocal = !onAppleMusic && !onYouTube && coordinator.activeBackend != .appleMusic
            && localId.map(SongVariant.baseId) == base
        guard onAppleMusic || onYouTube || onLocal else { return false }
        // A Backseat controller sends the toggle to the session first, as CollectionSongRow does (every lane).
        if player.routeInAppToggle() { return true }
        if onAppleMusic { coordinator.togglePlayPause() }
        else if onYouTube { coordinator.youtube?.togglePlayPause() }
        else { player.toggle() }
        return true
    }

    /// Start a song over the running set as a single (design "Design" steps 1–7). A refused play changes nothing.
    /// With no set running, the song plays as a one-song set.
    /// `decided: true` ⇒ the caller already made the edition decision and the row is final (`variant` may be nil, meaning
    /// the song's own cut). Only a no-set start reads it: it keeps the row as given instead of stamping the global preference.
    func playSingle(_ raw: Item, startMs: Int? = nil, notify: Bool = false, decided: Bool = false) {
        // Over a clean-only set an undecided song (Browse, Discover) gets the lock Play Now gives it. Before the
        // redirect, so the lock travels. With no set running the last set's rule does not apply.
        // A single over a running queue follows that queue's Clean chip (np-filters W1): the clean cut, or a refusal.
        // A caller's decided row (a song row's ▶) follows it too: its explicit cut becomes the clean cut. A decided
        // song that exists only as explicit is left as it is here; `singleSongMayPlay` refuses it when the chip is on.
        let keepsCallersCut = decided && cleanOnlyDrop?(raw.id) == true
        let it = isRunning && !keepsCallersCut ? (stampListenerRows([raw]).first ?? raw) : raw
        if redirectedToRemote(.playNow(it)) { return }   // a controller hands the single to the session, as playNow does
        // A single over a RUNNING queue keeps that queue's session: its chips, set-aside rows and stamps stay as they are
        // (np-filters §3.1). With nothing running, the one-song set below is a new Play and resets in `play`.
        // Refusals first: a refused play leaves the set and any single exactly as they were.
        if StudioFactory.isStudioId(it.id) || ProfileSourceStore.isProfileSongId(it.id) {
            DiagLog.shared.log("playback", "single refused: studio/profile rows are not singles yet song=\(it.id)")
            return
        }
        guard singleSongMayPlay(it.id, proceed: { [weak self] in
            guard let self else { return }
            self.playSingle(it, startMs: startMs, notify: notify, decided: decided)
        }) else { return }
        // No set running: the song is a one-song set. A caller's row (a variant) is final: keep its edition, do not restamp.
        guard isRunning else {
            play([it], preStamped: decided)
            if isRunning { callerSetSongId = it.id; callerSetNotices = notify }   // play() clears it first, so set it after
            return
        }
        singleFailure = nil                 // the next single start clears the last failure
        callerSetSongId = nil
        singleFailureNotices = notify
        // Step 1: capture before anything is cancelled (the first capture is kept across successive singles).
        captureForSingle()
        // Shadow DJ: the set's row stops being heard now. A single is not recorded against the row: the
        // row's play closes here and a new one opens when the set returns (performanceBegin ignores singles).
        performanceClose(.stopped, transition: nil)
        PlayCountLedger.shared.beginSinglePlay(songId: it.id)   // the single is its own play; the row's play is set aside
        // A cascade halt belongs to the set's own run: a single starting ends that halt.
        cascade.reset()
        pausedByCascade = false
        // Step 2: the captured row remembers its hold; the single runs without one.
        exitHoldIfNeeded()
        // Step 3: the row's pending work.
        playTask?.cancel(); playTask = nil
        startQueued = false
        playGeneration &+= 1
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        startStallTask?.cancel(); startStallTask = nil
        endStartWindow(reason: "single")
        singleTask?.cancel()
        // Step 5: record the single BEFORE silencing, so a callback from the silence finds a single set and is ignored.
        interruptingSingle = it
        lastSingleSongId = it.id
        singleSounded = false
        singleLastPositionMs = nil
        singleHoldSilent = false
        singleUserPaused = false
        waitingForLive = false
        djSkipPending = nil
        singleToken.advance()
        let token = singleToken.current
        coordinator.supersedePendingPlay()
        // Step 4: silence every lane, then load (step 7).
        silenceAllLanes()
        singleLoading = true
        singleTask = Task { [weak self] in
            guard let self else { return }
            await self.loadSingle(it, startMs: startMs, token: token)
        }
    }

    /// The load and its start window. The first outcome to settle wins; a late one is discarded by its token. The timer
    /// is unstructured on purpose, so a load that ignores cancellation cannot hold up the timeout.
    private func loadSingle(_ it: Item, startMs: Int?, token: Int) async {
        guard singleToken.accepts(token) else { return }
        singleDecided = false
        singleTimer?.cancel()
        keepAlive.hold(.start)   // the runway: a locked phone is not suspended while the single's resolve waits
        let timeout = singleStartTimeout
        singleTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled else { return }
            self?.settleSingle(.timedOut, token: token)
        }
        let result = await attemptSingleLoad(it, startMs: startMs, token: token)
        settleSingle(result, token: token)
    }

    /// The single's one start outcome. Only the current token may settle, and only once.
    private func settleSingle(_ result: SingleLoadResult, token: Int) {
        guard singleToken.accepts(token), !singleDecided, interruptingSingle != nil else { return }
        singleDecided = true
        singleLoading = false
        singleTimer?.cancel(); singleTimer = nil
        keepAlive.release(.start, why: "single-settled")
        switch result {
        case .loaded:
            // It arrived while the listener held it or the route was gone: the lane goes silent; ▶ starts it.
            if singleHoldSilent { singleHoldSilent = false; logLane("hold:silent"); holdSingleLaneSilent() }
        case .failed, .timedOut:
            if let single = interruptingSingle {
                recordSingleFailure(songId: single.id,
                                    reason: result == .timedOut ? "Timed out starting this song." : coordinator.lastErrorMessage)
            }
            singleFailedBeforeSound(token: token)
        case .cancelled: break
        }
    }

    private func holdSingleLaneSilent() {
        player.pause()
        if coordinator.activeBackend == .appleMusic { coordinator.appleMusic.pausePlayback() }
        if coordinator.activeBackend == .youtube, coordinator.youtube?.isPlaying == true { coordinator.youtube?.togglePlayPause() }
    }

    /// Waits until this single's lane has arrived: sounding, or held silent (a held single does not wait for sound).
    private func waitForSingleArrival(token: Int) async -> Bool {
        while singleToken.accepts(token), !Task.isCancelled {
            // Sound is the single's own first audio, or the backend's playing state on the cloud lanes. AVPlayer's rate
            // is not used on the local lane: it reports a rate while still buffering.
            let cloudSounding = (coordinator.activeBackend == .appleMusic || coordinator.activeBackend == .youtube) && isAudiblyPlaying
            if SingleRules.soundedInTime(sounded: singleSounded || cloudSounding, timedOut: false) || singleHoldSilent { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// One load attempt. Every step checks the token before it starts anything, so a superseded attempt never plays.
    private func attemptSingleLoad(_ it: Item, startMs: Int?, token: Int) async -> SingleLoadResult {
        #if DEBUG
        lastSingleLoadStartMsForTests = startMs
        #endif
        logLane("start:single")
        guard singleToken.accepts(token) else { return .cancelled }
        if let res = burns.localURLForPlayback(forSong: it.id, decision: it.editionDecision) {
            guard singleToken.accepts(token) else { res.release?(); return .cancelled }
            let start = burns.startMs(forSong: res.id)
            playLocalFile(res.url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: start, rips: rips, player: player,
                          endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: start),
                          atMs: startMs, release: res.release,
                          leadIn: startMs == nil && albumLeadIn(it, startMs: start))
            return await waitForSingleArrival(token: token) ? .loaded : .cancelled
        }
        // Listening before the chain starts (and before the test stand-in for it): cleared by `endSingle`.
        coordinator.ripProvider.onPlayFailed = { [weak self] id in self?.singleRipFailed(songId: id, token: token) }
        #if DEBUG
        if let stub = singleCloudLoadStubForTests {
            let won = await stub(it)
            guard singleToken.accepts(token) else { return .cancelled }
            return won ? .loaded : .failed
        }
        #endif
        guard singleToken.accepts(token) else { return .cancelled }
        coordinator.ripProvider.singleWaitSongId = it.resolveId   // the provider compares the edition's own id
        await coordinator.play(id: it.id, title: it.title, artist: it.artist, atMs: startMs,
                               variant: it.variant, editionLocked: cleanOnlyLocked(it))
        coordinator.ripProvider.singleWaitSongId = nil
        // A stale load that already started a lane is stopped by PlaybackCoordinator.stopStaleWin (song-checked), not by supersede.
        guard singleToken.accepts(token) else { return .cancelled }
        // The error is this play's own (lastErrorMessage is cleared by the play); a row's leftover backend is not a result.
        guard SingleRules.loadSucceeded(tokenCurrent: singleToken.accepts(token), laneStarted: coordinator.activeBackend != nil,
                                        errorMessage: coordinator.lastErrorMessage) else { return .failed }
        if coordinator.activeBackend == .appleMusic { handOffCardToAppleMusic(for: it) }
        return await waitForSingleArrival(token: token) ? .loaded : .cancelled
    }

    /// The rip's real result: a resolve for the single's own song threw. The single fails at once unless a fallback lane
    /// (Apple Music, YouTube) can still take the song; then the chain's own result decides.
    private func singleRipFailed(songId: String, token: Int) {
        guard singleToken.accepts(token), let single = interruptingSingle, single.matches(songId) else { return }
        let song = coordinator.projectedSong(id: single.id, title: single.title, artist: single.artist,
                                             variant: single.variant, editionLocked: cleanOnlyLocked(single))
        guard coordinator.providers(for: song).allSatisfy({ $0.backend == .ripServer }) else { return }
        DiagLog.shared.log("playback", "single rip failed — no fallback lane for the song; failing before sound")
        recordSingleFailure(songId: single.id, reason: coordinator.lastErrorMessage)
        singleFailedBeforeSound(token: token)
    }

    /// A caller's one-song set that failed to start, held until the set has ended.
    private struct CallerSetFailure { let songId: String; let reason: String?; let notify: Bool }

    /// Takes the caller's mark for this song (a failure that arrives while it is still loading). Nil when the song is not
    /// the caller's, or it already sounded: then nothing is reported.
    private func takeCallerSetFailure(songId: String, reason: String?) -> CallerSetFailure? {
        guard callerSetSongId == songId else { return nil }
        let notify = callerSetNotices
        callerSetSongId = nil
        return CallerSetFailure(songId: songId, reason: reason, notify: notify)
    }

    /// Reports a held caller failure through the same feedback as a single's. Called after the set ends, so a deck notice
    /// is not wiped by the stop.
    private func reportCallerSetFailure(_ failure: CallerSetFailure?) {
        guard let failure else { return }
        singleFailureNotices = failure.notify
        recordSingleFailure(songId: failure.songId, reason: failure.reason)
    }

    /// One failure for the caller's feedback. The default text is for a failure with no message of its own.
    private func recordSingleFailure(songId: String, reason: String?) {
        let text = reason ?? "Couldn't play this song."
        singleFailure = SingleFailure(songId: songId, reason: text)
        if singleFailureNotices { postBlackOnlyNotice(text) }
    }

    /// A single that never started (or whose load failed) resumes the captured row, as "failed before sound" does.
    private func singleFailedBeforeSound(token: Int) {
        guard singleToken.accepts(token), interruptingSingle != nil else { return }
        DiagLog.shared.log("playback", "single failed before sound — the set resumes its row")
        // A listener pause or a route hold survives the failure: the captured row comes back HELD, not playing.
        if singleUserPaused || singleHoldSilent, let c = singleCapture {
            singleCapture = SingleCapture(rowUid: c.rowUid, followingUids: c.followingUids, positionMs: c.positionMs,
                                          state: .held, playsRemaining: c.playsRemaining)
        }
        _ = singleTransport(SingleRules.exit(forFailureAfterSound: false))
    }

    /// A lane's end while a single is set. Only the single's own song ends it; any other lane's end is ignored.
    /// Before sound, a failure resumes the row. After sound, a failure or natural end moves on as a natural end does.
    private func singleLaneEnded(songId: String?, failedBeforeSound: Bool, skip: Bool) {
        guard let single = interruptingSingle, let songId, single.matches(songId) else { return }
        if failedBeforeSound {
            recordSingleFailure(songId: single.id, reason: coordinator.lastErrorMessage)
            singleFailedBeforeSound(token: singleToken.current)
            return
        }
        _ = singleTransport(skip ? .next : .naturalEnd)
    }

    /// ▶ / idle play / a stray MusicKit play while a single is set: resume the single, never the set row. A single that
    /// is still loading or already sounding is left alone. A paused single resumes on its own lane; a single with
    /// nothing loaded starts its load again.
    @discardableResult
    private func resumeSingle(stray: Bool = false) -> Bool {
        guard let it = interruptingSingle, !singleLoading, !isAudiblyPlaying else { return false }
        // A stray MusicKit play never resumes a single the listener paused; an explicit ▶ does.
        if stray, singleUserPaused { return false }
        singleUserPaused = false
        singleHoldSilent = false
        if coordinator.activeBackend == .appleMusic { coordinator.appleMusic.resume(); return true }
        if coordinator.activeBackend == .youtube {
            if coordinator.youtube?.isPlaying == false { coordinator.youtube?.togglePlayPause() }
            return true
        }
        if player.hasLoadedItem { player.play(); return true }
        // Nothing is loaded: start the single's load again at its own saved position (0:00 only when it is unknown).
        let resumeAt = singleLastPositionMs.flatMap { $0 > 0 ? $0 : nil }
        silenceAllLanes()
        singleLoading = true
        singleToken.advance()
        let token = singleToken.current
        singleTask?.cancel()
        singleTask = Task { [weak self] in
            guard let self else { return }
            await self.loadSingle(it, startMs: resumeAt, token: token)
        }
        return true
    }

    /// The adopt task queued by a now-playing change runs after the change. It adopts only when no single was set when
    /// the change was queued and none has started or cleared since: a single's own song is not a jump. Otherwise it
    /// re-arms the observer and returns.
    private func adoptQueuedAfterChange(stamp: Int, wasSingle: Bool) {
        guard !wasSingle, !isSingleActive, singleToken.current == stamp else { observeNowPlaying(); return }
        // The single's own song reporting now is not a jump.
        if SingleRules.isOwnSong(lastSingleSongId, nowPlaying: rips.nowPlaying?.songId) { observeNowPlaying(); return }
        adoptNowPlayingIfJumped()
    }

    /// Next or Previous while a single plays: the single ends, and the set moves on per `SingleRules`. Returns false
    /// when no single is set, so the caller runs today's transport unchanged.
    private func singleTransport(_ exit: SingleExit) -> Bool {
        guard isSingleActive, let capture = singleCapture else { return false }
        // Next and Previous are listener actions: the same bookkeeping as any other skip. A failure or a natural end is not.
        if exit == .next || exit == .previous { noteUserTransport() }
        let located = SingleRules.locate(capture, in: queue.map(\.uid))
        let outcome = SingleRules.outcome(for: exit, captured: capture, located: located,
                                          repeatAll: effectiveRepeatMode == .all, repeatOne: effectiveRepeatMode == .one,
                                          returnsHeld: singleReturnsHeld, sessionPaused: singleReturnsPaused)
        endSingle()
        applySingleOutcome(outcome, located: located, capture: capture)
        return true
    }

    /// Put the set where a single's exit leaves it. A row that is no longer in the queue is never resumed: the set
    /// continues from `located.continueFrom`, or finishes (wraps on repeat-all). A paused or held outcome lands on
    /// the row without starting it, so ▶ resumes it (`resumeFromHold`).
    private func applySingleOutcome(_ outcome: SingleOutcome, located: SingleLocation, capture: SingleCapture) {
        var positionMs = 0
        var backToCaptured = false
        let target: Int?
        switch outcome.target {
        case .followingRow:
            target = located.continueFrom.flatMap { uid in queue.firstIndex { $0.uid == uid } }
        case .interruptedRow(let ms):
            target = queue.firstIndex { $0.uid == capture.rowUid }
            positionMs = ms
            backToCaptured = true
        case .wrapToFirstRow:
            // The wrap can drop smart recs; re-check emptiness after it before the row is read.
            if !queue.isEmpty { wrapRepeatAllToTop() }
            target = queue.isEmpty ? nil : 0
        case .finish:
            target = nil
        }
        guard let i = target else { stop(); return }   // nothing to continue from: the set finishes (1c-i)
        index = i
        waitingForLive = false   // a single's exit lands on a row; a wait for the old row's live state no longer applies
        noteTransition(.user)
        persistSession(positionMs: positionMs)
        // A row the set moves ONTO gets its own repeat count. The row it returns to keeps the count it had: a single
        // neither spends nor resets it.
        if backToCaptured {
            currentPlaysRemaining = capture.playsRemaining   // the count it had when the single started
        } else {
            currentPlaysRemaining = CollectionMembership.normalizedRepeat(queue[i].repeatCount)
        }
        switch outcome.state {
        case .playing:
            exitHoldIfNeeded()   // a hold set during the single must not carry onto the row
            // A return is the SAME play: the row's play comes back with the counted and logged state it had.
            startPlayCurrent(fresh: !backToCaptured, resumeAtMs: positionMs > 0 ? positionMs : nil, sameRow: backToCaptured)
        case .paused, .held:
            isHeldForResume = true
            pendingResumeMs = positionMs > 0 ? positionMs : nil
        }
        remoteSingleDidLand?()
    }

    /// The transport and row taps call this first: a single is cleared only when one is set, so with no single
    /// nothing here changes.
    private func clearSingleIfActive() {
        guard isSingleActive else { return }
        listenerEndedSingleSeq &+= 1     // the listener's own action ended it (not the single finishing)
        endSingle()
    }

    #if DEBUG
    /// Test seam: put the set in a running state (no load, no sound) and optionally a single over it.
    func seedRunningSetForTests(_ items: [Item], index i: Int = 0) {
        queue = items
        index = i
        isRunning = true
    }

    /// Test seam: a single over the set with its capture, no load.
    func setSingleForTests(_ item: Item?, capture: SingleCapture?) {
        interruptingSingle = item
        singleCapture = capture
        if let item { PlayCountLedger.shared.beginSinglePlay(songId: item.id) }
    }

    /// Test seam: the capture the set holds right now (nil when none).
    var singleCaptureForTests: SingleCapture? { singleCapture }

    /// Test seam: capture the set now, as a single would.
    func captureForSingleForTests() -> SingleCapture? { captureForSingle() }

    /// Test seam: start a set row the way the set does (a fresh start, a resumed one, or a repeat), with no lane run.
    func startRowForTests(_ i: Int, fresh: Bool = true, resumeAtMs: Int? = nil) {
        index = i
        startPlayCurrent(fresh: fresh, resumeAtMs: resumeAtMs)
    }

    /// Test seam: the natural end of the current row, as the engine reports it.
    func handleEndedForSingleTests() { handleEnded() }

    /// Test seam: an automatic advance, as a stall or a dead source makes it.
    func advanceForSingleTests() { advanceToNext() }

    /// Test seam: the plays left on the current row.
    func setPlaysRemainingForTests(_ n: Int) { currentPlaysRemaining = n }
    var playsRemainingForTests: Int { currentPlaysRemaining }

    /// Test seam: the now-playing adoption, as the now-playing observer runs it.
    func adoptForSingleTests() { adoptNowPlayingIfJumped() }

    /// Test seam: apply a single's exit outcome to the set, as a single's end would.
    func applySingleOutcomeForTests(_ outcome: SingleOutcome, located: SingleLocation, capture: SingleCapture) {
        applySingleOutcome(outcome, located: located, capture: capture)
    }

    /// Test seam: the stall hop, as the stall escalation runs it.
    func hopToOnDeviceRowForTests(reason: String) -> Bool { hopToOnDeviceRow(reason: reason) }

    /// Test seam: the waiting-for-live flag, so a test can set the state a single's exit must clear.
    func setWaitingForLiveForTests(_ value: Bool) { waitingForLive = value }

    /// Test seam: the next-skip, as the lock screen or a button runs it.
    func skipNextForTests() { skipNext() }

    /// Test seam: the single's sampled position, as the ticker would record it.
    func setSinglePositionForTests(_ ms: Int?) { singleLastPositionMs = ms }
    /// Test seam: the single is still loading (its start has not landed).
    func setSingleLoadingForTests(_ on: Bool) { singleLoading = on }
    func singleLastPositionForTests() -> Int? { singleLastPositionMs }
    /// Test seam: is the single's load still running.
    var singleLoadingForTests: Bool { singleLoading }

    /// Test seam: a caller's one-song set (no set running) fails to start. The same order as production: the set ends
    /// first (advanceToNext), then the failure is reported, so a notice must survive the set's stop.
    func failCallerSetForTests(songId: String, reason: String?) {
        let failure = takeCallerSetFailure(songId: songId, reason: reason)
        defer { reportCallerSetFailure(failure) }
        if isRunning { advanceToNext() }
    }

    /// Test seam: the first audio of the running set, as any lane reports it.
    func firstAudioForTests() { handleFirstAudio(source: "test") }
    /// Test seam: ▶ while a single is set (resumes the single or leaves a load alone).
    @discardableResult func resumeSingleForTests() -> Bool { resumeSingle() }

    /// Test seam: the single's start-window failure, as its load reports it.
    func singleFailedBeforeSoundForTests() { singleFailedBeforeSound(token: singleToken.current) }

    /// Test seam: clear a single as the single's exit does.
    func endSingleForTests() { endSingle() }
    /// A single whose audio reached its natural end (the engine's end callback goes through `singleTransport(.naturalEnd)`).
    func singleNaturalEndForTests() { _ = singleTransport(.naturalEnd) }
    /// Test seam: settle a suppressed start so nothing is left in flight (the start's load never runs under suppression).
    func settleSuppressedStartForTests() { startWindowCapTask?.cancel(); startWindow = nil; startQueued = false }
    func holdSingleSilentForTests() { singleHoldSilent = true }
    func noteSingleListenerPausedForTests() { singleUserPaused = true }
    #endif

    /// Natural end-of-track. OWNERSHIP GUARD: ignore a stray end-event from an unrelated /
    /// manual single-row play (which changes `rips.nowPlaying`), so only OUR current track
    /// auto-advances. A manual play of an IN-SET track is first adopted by
    /// `adoptNowPlayingIfJumped` (index moves onto it), so this guard then passes for it.
    private func handleEnded() {
        if isSingleActive { singleLaneEnded(songId: rips.nowPlaying?.songId, failedBeforeSound: false, skip: false); return }

        guard isRunning, index < queue.count,
              let npId = rips.nowPlaying?.songId, queue[index].matches(npId) else {
            // Display telemetry: an end the owner ignored. Without this line a silent set looks the same
            // as one that never reached its end.
            DisplayTelemetry.trace("end-rejected running=\(isRunning) index=\(index) count=\(queue.count) "
                + "npId=\(rips.nowPlaying?.songId ?? "none") rowId=\(index < queue.count ? queue[index].id : "none")")
            return
        }
        // Repeat-ONE (whole-session mode) takes precedence: replay the current track from the top.
        // Only on a NATURAL end — an explicit ⏭ / dead source goes through `advanceToNext`.
        if effectiveRepeatMode == .one, mayStartRow(index) {
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: true)
            return
        }
        // REPEAT only on a NATURAL end: a track that played through loops in place while it has
        // plays left (a performance item's repeat count) instead of advancing. `normalizedRepeat`
        // clamps to [1, 99], so this can never spin forever; `fresh: false` keeps the counter.
        // An explicit skip or a dead source does NOT go through here — it calls `advanceToNext`.
        if currentPlaysRemaining > 1, mayStartRow(index) {
            currentPlaysRemaining -= 1
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: false)
            return
        }
        // A NATURAL end may glide onto the next song of the same album file (see
        // `glideInSameFile`); a skip / dead source never does.
        glideOnNextAdvance = true
        naturalEndAdvance = true
        advanceToNext()
    }

    /// Set only by `handleEnded` for the advance it triggers (consumed at its top).
    @ObservationIgnored private var glideOnNextAdvance = false
    /// Set only by the NATURAL-end paths for the advance they trigger (the transition cause).
    @ObservationIgnored private var naturalEndAdvance = false

    /// The current item FAILED mid-song (network error on a streamed mp3): a dead source —
    /// advance (no repeat), same ownership guard as `handleEnded`.
    private func handleFailed() {
        if isSingleActive { singleLaneEnded(songId: rips.nowPlaying?.songId, failedBeforeSound: !singleSounded, skip: false); return }

        guard isRunning, index < queue.count,
              let npId = rips.nowPlaying?.songId, queue[index].matches(npId) else { return }
        if revertFailedHandOff() { return }
        DiagLog.shared.log("playback", "advance: item failed mid-song song=\(queue[index].id) index=\(index)")
        advanceToNext()
    }

    /// End of an Apple Music STREAMING track (MusicKit's player finished — or was system-⏭'d
    /// past — the song). Mirrors `handleEnded` but guards on the Apple Music now-playing id
    /// (the streaming path keys off `coordinator.appleMusic.nowPlaying`, never
    /// `rips.nowPlaying`, so the local ownership guard wouldn't match).
    ///
    /// `reason` decides the repeat semantics: only a `.natural` end honors repeat-one and the
    /// per-track repeat count. A `.systemSkip` (lock-screen/CarPlay ⏭ — iOS delivers it to
    /// MusicKit itself, which parks its one-song queue; the end-monitor detects the park) must
    /// advance exactly like the in-app ⏭. Without the discriminator, repeat-one replayed the
    /// same track on every car ⏭ — the set could never advance from the wheel.
    private func handleAppleMusicEnded(reason: AppleMusicPlaybackProvider.EndReason) {
        if isSingleActive {
            // A car / lock-screen ⏭ on an AM single is a listener skip; MusicKit refusing before sound is a failed single.
            singleLaneEnded(songId: coordinator.appleMusic.nowPlaying?.songId,
                            failedBeforeSound: reason == .neverStarted && !singleSounded, skip: reason == .systemSkip)
            return
        }

        guard isRunning, index < queue.count,
              coordinator.activeBackend == .appleMusic,
              let npId = coordinator.appleMusic.nowPlaying?.songId,
              queue[index].matches(npId) else { return }
        if reason == .neverStarted {
            // MusicKit accepted the play but the stream never started: a dead source — advance
            // (never replay it under repeat-one; that would sit silent forever).
            DiagLog.shared.log("playback", "advance: AM never started song=\(queue[index].id) index=\(index)")
            // A caller's one-song set that MusicKit never started reports after the set has ended.
            let callerFailure = takeCallerSetFailure(songId: queue[index].id, reason: nil)
            defer { reportCallerSetFailure(callerFailure) }
            advanceToNext()
            return
        }
        if reason == .systemSkip {
            NPLog.trace("setlist AM system-skip → advance from index \(index)")
            noteAdvanceAway()   // the live AM position reads ~0 here (the detection tick clobbers
                                // the clock) — SkipTracker's high-water samples carry the truth.
            advanceToNext(.user)   // the listener's ⏭ (car / lock screen) — never a cascade
            return
        }
        // Repeat-ONE (whole-session mode): replay the current AM track from the top.
        if effectiveRepeatMode == .one, mayStartRow(index) {
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: true)
            return
        }
        if currentPlaysRemaining > 1, mayStartRow(index) {
            currentPlaysRemaining -= 1
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: false)
            return
        }
        naturalEndAdvance = true
        advanceToNext()
    }

    /// A YouTube row ended (or the video refused to play): the same advance rules as an Apple Music stream.
    private func handleYouTubeEnded(reason: YouTubePlaybackProvider.EndReason) {
        if isSingleActive {
            var failed = false
            if case .failed = reason { failed = true }
            singleLaneEnded(songId: coordinator.youtube?.songId, failedBeforeSound: failed && !singleSounded, skip: false)
            return
        }

        guard isRunning, index < queue.count,
              coordinator.activeBackend == .youtube,
              let npId = coordinator.youtube?.songId,
              queue[index].matches(npId) else { return }
        if case .failed(let code) = reason {
            DiagLog.shared.log("playback", "advance: YouTube error \(code) song=\(queue[index].id) index=\(index)")
            advanceToNext()
            return
        }
        if effectiveRepeatMode == .one {
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: true)
            return
        }
        if currentPlaysRemaining > 1 {
            currentPlaysRemaining -= 1
            noteTransition(.naturalEnd)
            startPlayCurrent(fresh: false)
            return
        }
        naturalEndAdvance = true
        advanceToNext()
    }

    /// The system remote ⏮ during an Apple Music stream (detected as MusicKit's one-song-queue
    /// rewind — see `AppleMusicPlaybackProvider.trackRestarted`). Same ownership guard as
    /// `handleAppleMusicEnded`, then the in-app ⏮ semantics: step the set back one track.
    private func handleAppleMusicRestarted() {
        if isSingleActive { return }   // Now Playing single: the set does not move while a single plays (1c-i)

        guard isRunning, index < queue.count,
              coordinator.activeBackend == .appleMusic,
              let npId = coordinator.appleMusic.nowPlaying?.songId,
              queue[index].matches(npId) else { return }
        NPLog.trace("setlist AM restart → skipPrevious from index \(index)")
        skipPrevious()
    }

    /// The repeat-ALL wrap to the top of the set: the step `advanceToNext` and a single's wrap outcome both run.
    /// Reshuffles the whole queue on a shuffle wrap so the next pass differs (standard player behaviour);
    /// `canonicalOrder` is untouched so shuffle-OFF still restores. Sprinkled recs are never part of the source
    /// list: a new pass drops them whatever the mode is NOW (smart was turned off mid-run → the played ones must
    /// not replay).
    private func wrapRepeatAllToTop() {
        index = 0
        dropUnplayedSmartRecs(all: true)
        if shuffleEnabled {
            reshuffleEntireQueue()
            if shuffleMode == .smart {
                smartSalt = Self.randomSalt()
                scheduleSmartReplan(reason: "wrap", debounce: 0)
            }
        }
    }

    /// Move to the next track (or end the set) — the NON-repeating advance. Used by an explicit
    /// skip, a dead/unresolvable source, and the end of a track's repeats.
    /// WHY the set is advancing — the cascade breaker's input. `.user`: a transport the listener
    /// pressed (resets the breaker). `.auto`: the sequencer moved on by itself after a start
    /// attempt (end of track, dead source, a stream that never started) — counted. A row this
    /// device can't play at all (device mode with no burn, an unresolvable studio/profile row)
    /// is `.unplayableHere`: an instant, deliberate skip, neither counted nor resetting.
    enum AdvanceCause { case user, auto, unplayableHere }

    private func advanceToNext(_ cause: AdvanceCause = .auto) {
        djSkipPending = nil                 // any pending skip mix is superseded by this advance
        let mayGlide = glideOnNextAdvance
        glideOnNextAdvance = false
        let natural = naturalEndAdvance
        naturalEndAdvance = false
        guard isRunning else { return }
        if isSingleActive { return }   // Now Playing single: no advance while a single plays (1c-i)
        // Dead-air clock: an auto-advance is the between-tracks gap; a skip is listener-driven.
        DeadAirMeter.shared.transitionBegan(cause: cause == .user ? "skip" : "advance")
        switch cause {
        case .user:
            noteUserTransport()
        case .unplayableHere:
            break
        case .auto:
            // Halted: nothing advances by itself until the listener acts.
            if pausedByCascade { return }
            if cascade.shouldHalt(afterAudibleSeconds: trackAudibleSeconds) {
                haltCascade()
                return
            }
            // The set moves on BY ITSELF: the listener still wants sound. A DSP-engaged song left
            // the engine's intent at whatever the DSP reported at engage (often false), so every
            // dsp-lock → next transition read as "listener paused": the supervisor stood down and
            // the dead-air meter dropped the silence unrecorded (drive 2026-12-16 01:48:42
            // "[deadair] abandoned cause=advance from=dsp-lock reason=paused").
            // Never over a real stop: a held Bluetooth drop, a listener ⏸, or a call/Siri.
            if mayAssumeListenerWantsSound { player.noteListenerIntent(true) }
        }
        // The auto-advance = the "completed a track" ML signal (vs the explicit-skip lines above).
        DiagLog.shared.log("playback", "advance from=\(queue.indices.contains(index) ? queue[index].id : "?") index=\(index)/\(queue.count)")
        waitingForLive = false
        index += 1
        switch cause {
        case .user: noteTransition(.user)
        case .unplayableHere: noteTransition(.unplayable)
        case .auto: noteTransition(natural ? .naturalEnd : .autoSkip)
        }
        if index >= queue.count {
            // Repeat-ALL: wrap to the top and keep going instead of stopping. (Repeat-ONE is
            // handled on natural end in the `handle*Ended` paths, so it never reaches here; an
            // explicit ⏭ past the end with repeat-one/off still stops.)
            if effectiveRepeatMode == .all, !queue.isEmpty {
                wrapRepeatAllToTop()
                persistSession(positionMs: 0)
                startPlayCurrent(fresh: true)
                return
            }
            // CRITIC-D — a DEVICE-mode set that reached the end having never loaded a single
            // burned file: raise the one-shot banner so the surface tells the DJ nothing was
            // playable on-device (rather than silently ending with no audio).
            let unplayable = playbackMode() == .device && !loadedAnyDeviceTrack
            // CAPTURE THE RUN'S IDENTITY FIRST — `stop()` nils `sourceSetlistId`, and every screen
            // that shows this banner needs to know whether the dead run was ITS run.
            let raisedBy = sourceSetlistId
            stop()                          // reached the end — tear down cleanly (clears the session)
            if unplayable {
                deviceQueueUnplayable = true
                deviceUnplayableSourceId = raisedBy
            }
        } else {
            persistSession(positionMs: 0)
            if mayGlide, glideInSameFile() { return }
            if cause == .user, jumpInSameFile(backend: "album-skip") { return }
            startPlayCurrent(fresh: true)
        }
    }

    /// The one in-flight `playCurrent` task. Every start CANCELS the previous one — a skip
    /// storm must land on the LAST pressed row, and cancellation is what stops a superseded
    /// row's still-resolving cloud fetch from loading its (now unwanted) audio over the newer
    /// row: the URLSession awaits inside the resolve throw on cancel, so the stale path dies
    /// before it reaches `player.load`. The `playGeneration` guard inside `playCurrent` is the
    /// backstop for a resolve already past its last cancellation point.
    @ObservationIgnored private var playTask: Task<Void, Never>?
    /// A cloud resolve slower than this hops to an on-device row (seconds).
    static var resolveStallSeconds: Double = 6
    /// A live capture still playing this long past its known length is abandoned (seconds).
    static var liveEndGraceSeconds: Double = 45
    /// How many upcoming rows get their presigned URL resolved ahead of the boundary.
    static let prefetchAhead = 3
    /// How far ahead a stalled resolve looks for an on-device row to play instead.
    static let hopLookahead = 50
    @ObservationIgnored private var resolveStallTask: Task<Void, Never>?
    /// Rows (by `Item.uid`) the stall hop abandoned in the CURRENT stall episode — consecutive
    /// hops with no row reaching first audio. Never hop targets until the episode ends
    /// (`endStallEpisode`: first audio, a user transport, stop).
    @ObservationIgnored private var stallEpisodeAbandoned: Set<UUID> = []
    /// Stall hops taken this run (diagnostics + tests).
    @ObservationIgnored private(set) var stallHopCount = 0
    #if DEBUG
    /// Tests: force `rowStartsInstantly` for a song id (nil ⇒ the real answer) — models an
    /// Apple Music row whose catalog Song is prefetched but whose audio still streams.
    @ObservationIgnored var startsInstantlyOverrideForTesting: ((String) -> Bool?)?
    #endif

    /// A row produced audio (or the listener acted / the run stopped): the stall episode is
    /// over, so a later stall may hop to a row abandoned in this one again.
    private func endStallEpisode(reason: String) {
        guard !stallEpisodeAbandoned.isEmpty else { return }
        DiagLog.shared.log("playback", "stall episode end reason=\(reason) abandoned=\(stallEpisodeAbandoned.count)")
        stallEpisodeAbandoned.removeAll()
    }
    @ObservationIgnored private var liveBackstopTask: Task<Void, Never>?
    /// The generation whose cloud resolve is still awaiting (nil when none is).
    @ObservationIgnored private var resolvingGeneration: Int?

    /// Resolve the next rows' presigned URLs WHILE this one plays (cloud mode, ripped rows with
    /// no device file) — the boundary then starts the next song with no network round trip.
    /// Apple Music rows get their catalog resolve run ahead too (`prefetchAppleMusic`) — that
    /// resolve used to start only at the boundary, the AM→AM gap.
    private func prefetchUpcoming() {
        guard isRunning, playbackMode() != .device, index + 1 < queue.count else { return }
        let rows = queue[(index + 1)..<min(queue.count, index + 1 + Self.prefetchAhead)]
            .filter { !StudioFactory.isStudioId($0.id) && !ProfileSourceStore.isProfileSongId($0.id) && !hasDeviceFile($0) }
        guard !rows.isEmpty else { return }
        // AM first: the presign prefetch caches rip URLs, which would flip a fallback-only AM
        // row to rip-first — decide the AM set on the ordering the start will see NOW.
        coordinator.prefetchAppleMusic(rows.map { ($0.id, $0.title, $0.artist, $0.variant, cleanOnlyLocked($0)) })
        rips.prefetchPresigned(rows.map(\.resolveId))
    }

    /// The Apple Music track is about to end (`onNearEnd`): when the NEXT row will play through
    /// our own AVPlayer (a burned file / a cloud rip), pre-arm a mixable audio session now. A
    /// locked phone cannot ACTIVATE a non-mixable session once MusicKit's audio stops
    /// ('!int', CannotInterruptOthers) — the AM→downloaded boundary sat silent 18–38 s until
    /// the app came to the foreground (drive logs 2026-10-24).
    private func handleAppleMusicNearEnd() {
        guard isRunning, index + 1 < queue.count else { return }
        let next = queue[index + 1]
        let local = rowOnDevice(next)
            || !coordinator.streamsAppleMusicFirst(id: next.id, title: next.title, artist: next.artist, variant: next.variant,
                                                   preferLocalAudio: laneBuffering)
        guard local else { return }
        player.prearmHandoffSession(reason: "am-near-end next=\(next.id)")
    }

    /// Is this row playable from THIS device with no network (burned file / studio / profile)?
    private func rowOnDevice(_ it: Item) -> Bool {
        if StudioFactory.isStudioId(it.id) {
            guard let res = studioResolve?(it.id) else { return false }
            res.release?(); return true
        }
        if ProfileSourceStore.isProfileSongId(it.id) {
            guard let res = profileResolve?(it.id) else { return false }
            res.release?(); return true
        }
        return hasDeviceFile(it)
    }

    /// The cloud resolve for generation `gen` has run `resolveStallSeconds` with no audio (a
    /// cellular dead zone): play the next ON-DEVICE row now and DEFER the stalled row right
    /// behind it (reordered, never dropped). No on-device row ⇒ keep waiting (the request
    /// timeouts still bound it).
    private func armResolveStall(gen: Int) {
        resolveStallTask?.cancel()
        // A user start (set / tap) with a READY row in reach hands off at the fast-fallback time,
        // not the 6 s a background advance gets.
        var userWait: Double?
        if lastTransitionCause == .user, readyRowAvailable(), index < queue.count {
            let it = queue[index]
            // `coordinator.play` returns at MusicKit ACCEPTANCE (audio is confirmed later via
            // `onFirstAudio`), so an AM row's resolve is quick while its audio still takes 1-3 s.
            let am = rowInstantStart(it) == .appleMusic || coordinator.activeBackend == .appleMusic
            let ripInFlight = rips.jobs[it.resolveId].map { $0.phase != .ready && $0.phase != .error } ?? false
            userWait = Self.userStartFallbackSeconds(tap: startIsSpecificTap, appleMusicRow: am,
                                                     appleMusicFailing: coordinator.appleMusic.isFailingRecently(),
                                                     ripInFlight: ripInFlight)
        }
        let wait: Double = min(Self.resolveStallSeconds, userWait ?? Self.resolveStallSeconds)
        let fastWait = wait < Self.resolveStallSeconds
        let armedAt = Date()
        resolveStallTask = Task { [weak self] in
            // EARLY FIRE: Apple Music refused THIS row's play while we wait, and the row is not
            // ripped — its fallback is a fresh capture that takes minutes. Don't sit out the 6 s:
            // the hop (ready rows only, see `hopEligible`) runs as soon as the refusal lands.
            let step: Double = 0.1
            var waited = 0.0
            while waited < wait {
                try? await Task.sleep(nanoseconds: UInt64(min(step, max(0.01, wait - waited)) * 1_000_000_000))
                waited += step
                if Task.isCancelled { return }
                guard let self else { return }
                if let failed = self.coordinator.appleMusic.lastPlayFailureAt, failed >= armedAt,
                   self.index < self.queue.count, self.rowInstantStart(self.queue[self.index]) != .rip {
                    break
                }
            }
            guard !Task.isCancelled, let self, self.isRunning,
                  self.resolvingGeneration == gen, self.playGeneration == gen,
                  self.index < self.queue.count else { return }
            // No eligible hop target ⇒ the current row is NOT touched: its resolve keeps going
            // (no cancel, no restart from zero) and plays the moment it lands. The request
            // timeouts / the AM never-started verdict / the cascade breaker still bound it.
            let label = waited < wait ? String(format: "am refused, rip not ready %.1fs", waited) : "resolve stalled \(Int(wait))s"
            let tapTitle = self.startIsSpecificTap && self.index < self.queue.count ? self.queue[self.index].title : nil
            if self.hopToOnDeviceRow(reason: label, readyOnly: fastWait) {
                if let tapTitle { self.postBlackOnlyNotice("Couldn't reach \(tapTitle); playing from your seed") }
            } else {
                DiagLog.shared.log("playback", "\(label) song=\(self.queue[self.index].id) — no on-device/instant row to hop to (abandoned=\(self.stallEpisodeAbandoned.count)); keep buffering")
            }
        }
    }

    /// Can this row start with NO network round trip before play — on-device, a rip whose
    /// presigned URL is already cached, or an Apple Music row already pre-resolved? The stall
    /// hop's fallback when no on-device row is near: a row still waiting on a QUEUED rip sat
    /// silent 47 s with nothing to hop to (drive log 2026-10-25 05:15, "icameisaww").
    private func rowStartsInstantly(_ it: Item) -> Bool { rowInstantStart(it) != .none }

    /// A row whose edition a CLEAN-ONLY run locked: its play must never stream the explicit cut. The lock
    /// is either on a clean base (no variant) or on a frozen clean variant. A locked EXPLICIT variant is a
    /// preference row and never counts. It rides the snapshot, the remote wire and the follower resolver.
    func cleanOnlyLocked(_ it: Item) -> Bool { Self.isCleanOnlyLock(it) }

    /// Pure form of `cleanOnlyLocked`, testable without a player.
    nonisolated static func isCleanOnlyLock(_ it: Item) -> Bool {
        it.editionLocked && (it.variant == nil || it.variant == .clean)
    }

    /// `rowStartsInstantly` with the reason. The test override models a prefetched APPLE MUSIC row.
    private func rowInstantStart(_ it: Item) -> PlaybackCoordinator.InstantStart {
        #if DEBUG
        if let forced = startsInstantlyOverrideForTesting?(it.id) { return forced ? .appleMusic : .none }
        #endif
        if StudioFactory.isStudioId(it.id) || ProfileSourceStore.isProfileSongId(it.id) { return .none }
        return coordinator.instantStart(id: it.id, resolveId: it.resolveId, title: it.title,
                                        artist: it.artist, variant: it.variant,
                                        editionLocked: cleanOnlyLocked(it))
    }

    /// Pure hop-target eligibility (drive 2026-12-16 01:48, ios-3712BFDE): a row is a stall-hop
    /// target only if the set may start it at all (the Black-only gate — a gated hop target was
    /// skipped straight back to the stalled row) and, when its instant start is only a prefetched
    /// Apple Music Song, MusicKit is not refusing plays right now (every such hop failed the same
    /// way, and each one cancelled the rip capture the stalled row was waiting on).
    ///
    /// After `streamingHopLimit` hops in one episode only ON-DEVICE or RIPPED rows qualify (foreground
    /// 2026-12-16 02:04–02:08: with MusicKit refusing every play, the hop burned through the queue
    /// one streaming row every 6 s). Past that the current row holds and keeps resolving — its rip
    /// capture lands, or the watchdog retries it — instead of skipping song after song.
    nonisolated(unsafe) static var streamingHopLimit = 2
    nonisolated static func hopEligible(onDevice: Bool, instant: PlaybackCoordinator.InstantStart,
                                        mayStart: Bool, appleMusicFailing: Bool,
                                        hopsThisEpisode: Int = 0) -> (eligible: Bool, onDevice: Bool) {
        guard mayStart else { return (false, false) }
        if onDevice { return (true, true) }
        switch instant {
        // Ripped on the server: real bytes, playable without Apple Music — always a good target.
        case .rip: return (true, false)
        // Only a prefetched catalog Song: it still has to STREAM through MusicKit.
        case .appleMusic: return (!appleMusicFailing && hopsThisEpisode < streamingHopLimit, false)
        case .none: return (false, false)
        }
    }

    /// Play the next ON-DEVICE row now (else the next row that starts instantly — see
    /// `rowStartsInstantly`) and DEFER the current (stalled) row right behind it — reordered,
    /// never dropped. Shared by the resolve stall, the start watchdog, and the supervisor's L3.
    /// Returns false when no such row is within `hopLookahead`.
    ///
    /// STALL EPISODE (drive log 2026-10-27 07:12, ios-3712BFDE): "instant" only means no
    /// round trip BEFORE play — an Apple Music row whose catalog Song is prefetched still
    /// STREAMS, so on weak signal it stalls too, and two such rows hopped back and forth every
    /// 6 s, each hop cancelling the other's partial buffer. So every row a hop abandons is
    /// remembered until some row reaches first audio (or the listener transports / stops), and
    /// is never a hop target again within that episode. Several distinct hops per episode are
    /// fine; with no eligible row left the caller leaves the current row buffering.
    @discardableResult
    private func hopToOnDeviceRow(reason: String, readyOnly: Bool = false) -> Bool {
        // A single owns the sound and the set's place: a stall hop reorders the queue and would start a row under it.
        if isSingleActive { return false }
        guard index < queue.count else { return false }
        // The listener paused (or a call / a held Bluetooth drop owns the silence): a hop would
        // START a new row over that pause. The stalled row stays put; ▶ resumes it.
        guard !listenerStoppedSound else {
            DiagLog.shared.log("playback", "\(reason) song=\(queue[index].id) — no hop: listener paused / interruption / route hold")
            return false
        }
        let stalled = queue[index]
        let end = min(queue.count, index + 1 + Self.hopLookahead)
        guard index + 1 < end else { return false }
        let range = (index + 1)..<end
        let abandoned = stallEpisodeAbandoned.union([stalled.uid])
        if safetySeed == nil { refreshSafetyBuffer(reason: "hop") }
        let eligible = range.filter { !abandoned.contains(queue[$0].uid) && mayStartRow($0) }
        let amFailing = coordinator.appleMusic.isFailingRecently()
        let kind: String
        let j: Int
        let nearbyOnDevice = eligible.first(where: { rowOnDevice(queue[$0]) })
        // The standing safety buffer (songs the listener loves, already on the device) reorders
        // the set only when it must: Apple Music is refusing plays, or nothing nearby is on the
        // device. A slow resolve on a healthy Apple Music keeps the nearest-row hop.
        if amFailing || nearbyOnDevice == nil, let s = nearestReadySafetyRow(excluding: abandoned) {
            j = s; kind = "safety-buffer"
            safetyBufferUsed += 1
            DiagLog.shared.log("safetybuf", "used song=\(queue[s].id) for=\(stalled.id) reason=\(reason) used=\(safetyBufferUsed)")
        }
        else if let d = nearbyOnDevice { j = d; kind = "on-device" }
        else if !readyOnly, let c = eligible.first(where: {
            Self.hopEligible(onDevice: false, instant: rowInstantStart(queue[$0]),
                             mayStart: true, appleMusicFailing: amFailing,
                             hopsThisEpisode: stallEpisodeAbandoned.count).eligible
        }) { j = c; kind = "instant" }
        else {
            if stallEpisodeAbandoned.count >= Self.streamingHopLimit {
                DiagLog.shared.log("playback", "\(reason) song=\(stalled.id) — no hop: \(stallEpisodeAbandoned.count) hops this episode, only on-device/ripped rows now (none in range); holding the current row")
            } else if amFailing {
                DiagLog.shared.log("playback", "\(reason) song=\(stalled.id) — no hop: Apple Music refusing plays, prefetched rows are not instant; the current row keeps resolving")
            }
            return false
        }
        stallEpisodeAbandoned.insert(stalled.uid)
        stallHopCount &+= 1
        player.noteListenerIntent(true)   // a hop is the set continuing on its own (not paused: guarded above)
        // [.., stalled, x, y, row, ..] → [.., row, stalled, x, y, ..]: the hop target plays NOW
        // and the stalled row is the very next one (instant by then if its download landed).
        // The stalled row's in-flight resolve is cancelled + superseded by the restart below and
        // must NEVER start it early — it plays only when the hop target ends.
        let row = queue.remove(at: j)
        queue.insert(row, at: index)
        // DJ Mode: the deferred row stays RIGHT BEHIND the hop target (FR1) — the hop target's
        // start re-plans, and the selector must not carry the skipped song away.
        if djMode.enabled, index + 1 < queue.count, queue[index + 1].uid == stalled.uid {
            setUserNext(index + 1)
        }
        noteTransition(.stallHop)
        DiagLog.shared.log("playback", "\(reason) song=\(stalled.id) → hop to \(kind) \(row.id) (deferred stalled row) abandoned=\(stallEpisodeAbandoned.count)")
        persistSession(positionMs: 0)
        startPlayCurrent(fresh: true)
        return true
    }

    /// A LIVE capture (stream-through-rip) has no length boundary and ends only on the server's
    /// ENDLIST — a wedged capture / a playlist reload dying on cellular left the set silent on
    /// `waitingForLive` until someone pressed Next. Backstop: once it has PLAYED its known length
    /// plus `liveEndGraceSeconds` (time the listener had it paused doesn't count), advance.
    private func armLiveBackstop(gen: Int, lengthMs: Int?) {
        liveBackstopTask?.cancel()
        guard let lengthMs, lengthMs > 0 else { return }
        let budget = Double(lengthMs) / 1000 + Self.liveEndGraceSeconds
        let step = min(1.0, max(0.05, Self.liveEndGraceSeconds / 2))
        liveBackstopTask = Task { [weak self] in
            var played = 0.0
            while played < budget {
                try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isRunning, self.playGeneration == gen,
                      self.waitingForLive else { return }
                if !self.player.pausedByListener { played += step }   // a deliberate pause doesn't count
            }
            guard let self, !Task.isCancelled, self.playGeneration == gen, self.waitingForLive else { return }
            DiagLog.shared.log("playback", "advance: live capture past its length+grace song=\(self.queue.indices.contains(self.index) ? self.queue[self.index].id : "?")")
            self.advanceToNext()
        }
    }

    /// THE way to invoke `playCurrent` — every call site funnels through here so the
    /// cancel-the-previous rule can't be forgotten at one of them.
    private func startPlayCurrent(fresh: Bool = true, resumeAtMs: Int? = nil, sameRow: Bool = false) {
        djSkipPending = nil                 // a (re)start supersedes any pending skip mix
        var resumeAtMs = resumeAtMs
        if resumeAtMs == nil, fresh, let cue = pendingStartCue {
            pendingStartCue = nil   // one-shot: the next fresh start consumes it either way
            if Date().timeIntervalSince(cue.at) < 30, isRunning, index < queue.count,
               queue[index].id == cue.songId, cue.atMs > 0 { resumeAtMs = cue.atMs }
        }
        if isSingleActive { return }   // Now Playing single: the set does not move while a single plays (1c-i)
        // THE PLAY (PlayCountLedger): every start is a new play, as every start counted before, except a start that
        // continues the same play (a single's return, a held row's ▶), which brings the row's play back with its state.
        if isRunning, index < queue.count {
            let row = queue[index]
            if sameRow { PlayCountLedger.shared.resumeRowPlay(rowUid: row.uid, songId: row.id) }
            else { PlayCountLedger.shared.beginRowPlay(rowUid: row.uid, songId: row.id) }
        }
        // Every from-0:00 start announces itself to the skip tracker (a restore-resume
        // re-enters MID-song, so it must not re-zero the high-water mark). For a track change
        // this is redundant (the play hooks re-arm the tracker via `record`); for the replay
        // paths that record nothing — repeat-one / per-track repeat / duplicate row /
        // same-song play-now — it is the ONLY reset the high-water mark gets.
        if resumeAtMs == nil, isRunning, index < queue.count {
            onTrackRestart?(queue[index].id)
            if djRide?.uid == queue[index].uid { djRide?.jumped = false }   // from its top again
        }
        resetTrackAudible()
        reconcileRipWindow()     // the playhead (may have) moved: rips outside the window go
        playTask?.cancel()
        startQueued = true
        startingAtMs = resumeAtMs
        playTask = Task { await playCurrent(fresh: fresh, resumeAtMs: resumeAtMs) }
    }

    /// Resolve the SOURCE fresh each track (a burnt file may have been purged since the
    /// queue was built) and start it. Failure (no end event will ever fire) advances now.
    /// `resumeAtMs` (restore-resume only) starts the track mid-song — it rides every source
    /// branch's existing cue seam (`playLocalFile(atMs:)` / `coordinator.play(atMs:)`), so
    /// boundaries and history behave exactly like a normal start.
    private func playCurrent(fresh: Bool = true, resumeAtMs: Int? = nil) async {
        if isSingleActive { startQueued = false; return }   // a single started while this load was queued: the load ends (1c-i)
        if !Task.isCancelled { startQueued = false }
        guard isRunning, index < queue.count else { return }
        // BLIND GUARD (Black artists only): while the switch is in force, nothing sounds unless the list
        // is loaded AND this row is confirmed black. Fail closed: no audio, no skip verdict. A row held
        // because the list is still loading resumes from `reapplySessionGatesToUpcoming` when it lands.
        if !mayStartRow(index) {
            if blindNow(sourceSetlistId: sourceSetlistId) {
                blindHeld = true                       // blind: hold, never stop; resume on landing
                postBlackOnlyNotice(Self.blackOnlyNotListedNotice)
                return
            }
            if let next = (index + 1 ..< queue.count).first(where: { mayStartRow($0) }) {
                index = next
                startPlayCurrent(fresh: true)
            } else {
                blindHeld = false
                stop()
                persistSession()
            }
            return
        }
        blindHeld = false
        blindPlayRequested = false
        // F4: a NEW track (index moved) supersedes any Now Playing mix engagement — tear the DSP down
        // and reset controls BEFORE loading the new source (the load reclaims the card off the AVPlayer).
        // A repeat / hand-back (fresh: false) keeps the current engagement.
        if fresh { endMixEngagement() }
        // A fresh track (index moved) arms its repeat counter; a repeat (fresh: false) keeps the
        // already-decremented one so it counts down to a single remaining play.
        if fresh { currentPlaysRemaining = CollectionMembership.normalizedRepeat(queue[index].repeatCount) }
        // Testing seam (`PDJ_HOLD_PLAYBACK`): keep the set "running" WITHOUT resolving any
        // audio source. Fixture catalogs have no rips/burns, so every track would skip and
        // the set would stop() within a frame — a UI test could never see running-state
        // surfaces (the Now Playing panel). Holding here freezes queue/index exactly as
        // `play(...)` left them. No-op in normal use.
        if ProcessInfo.processInfo.environment["PDJ_HOLD_PLAYBACK"] != nil { return }
        // A task that was cancelled BEFORE it got to run (a skip storm enqueues many) must do
        // nothing at all — above all it must NOT claim a generation below: a dead straggler
        // bumping the counter would rob the one LIVE task of its claim, and its dead-source
        // advance/stop would then never run (a foreign single that failed to resolve kept its
        // run "running" forever — the puzzle takeover test caught exactly that).
        if Task.isCancelled { return }
        // Claim the generation for THIS start attempt — every branch, including the synchronous
        // local-file ones, so an older cloud resolve still in flight is superseded no matter
        // what kind of row the newer skip landed on (see the SUPERSEDE GUARD at the await).
        playGeneration &+= 1
        let playGen = playGeneration
        startIsSpecificTap = tapStartPending; tapStartPending = false
        // …and at the COORDINATOR too: the local-file branches below never call
        // `coordinator.play`, so without this an older row's resolve still in flight (the row the
        // stall hop just deferred) has nothing newer to be superseded by and can land its audio
        // over this row — the "jumps back to the buffered song" bug (drive log 2026-10-28 03:01).
        coordinator.supersedePendingPlay()
        let it = queue[index]
        #if DEBUG
        if suppressStartsForTests { return }
        #endif
        // Rule A's choice belongs to ONE play of one row (a fallback / hand-back keeps it).
        if fresh || editionSubstitution?.uid != it.uid { editionSubstitution = nil }
        // Phase 3 bookkeeping: a refusal / a paused re-entry belongs to ONE row's play.
        if growingRefusedUid != it.uid { growingRefusedUid = nil }
        lastTouchCovers = false
        let growingPausedStart = growingStartPausedUid == it.uid
        growingStartPausedUid = nil
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        startStallTask?.cancel(); startStallTask = nil   // the previous start's watchdog is moot
        endStartWindow(reason: "superseded")              // …and so is its runway
        DeadAirMeter.shared.transitionBegan(cause: "start")   // no-op inside an open advance/skip
        resolvingGeneration = nil
        prefetchUpcoming()   // the NEXT songs' URLs resolve while this one plays
        // P1-7: every branch that actually STARTS audio opens a start window (runway until first
        // audio) just before it loads; local-lane loads also arm the start watchdog right after.
        // (An unplayable row skips without one — a device-mode skip storm must not churn runways.)
        func startedLocal(_ backend: String) {
            logTrackStart(it, backend: backend, resumeAtMs: resumeAtMs)
            armStartStall(gen: playGen, songId: it.id)
        }

        // STUDIO rows (sample/loop/pattern — spec §8): resolved via the StudioStore seam
        // BEFORE burns/coordinator, and ABOVE the device/cloud split — a studio item is a
        // LOCAL file in both modes (there is no cloud copy of a user's sample), so mode
        // must not gate it. The item's own snapshot title/artist ("Studio") label the
        // now-playing; no startMs/end boundary — studio files are per-item with a natural
        // end. Unresolvable ⇒ skip forward like any dead source.
        if StudioFactory.isStudioId(it.id) {
            guard let res = studioResolve?(it.id) else {
                advanceToNext(.unplayableHere)
                return
            }
            // A playable studio row IS on-device audio: count it so a device-mode set
            // made of loops never raises the "no burned files" banner (CRITIC-D).
            loadedAnyDeviceTrack = true
            coordinator.stopNonEngineLanes()   // advancing off a stream → silence it
            beginStartWindow(it, gen: playGen)
            playLocalFile(res.url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: nil, rips: rips, player: player,
                          endBoundaryMs: nil, atMs: resumeAtMs, release: res.release)
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
            startedLocal("studio")
            return
        }

        // PROFILE ("Pocket DJ") rows: device-local original resolved via the profileResolve seam,
        // ABOVE the device/cloud split like studio rows — a profile item is a local file in both
        // modes. `pdj_` is outside StudioFactory.studioPrefixes, so this never collides with the
        // studio arm; unresolvable (absent asset) ⇒ skip forward.
        if ProfileSourceStore.isProfileSongId(it.id) {
            guard let res = profileResolve?(it.id) else {
                advanceToNext(.unplayableHere)
                return
            }
            loadedAnyDeviceTrack = true
            coordinator.stopNonEngineLanes()
            beginStartWindow(it, gen: playGen)
            playLocalFile(res.url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: nil, rips: rips, player: player,
                          endBoundaryMs: nil, atMs: resumeAtMs, release: res.release)
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
            startedLocal("profile")
            return
        }

        let mode = playbackMode()

        // DEVICE mode: play ONLY a burned local file. A track with no burned file is SKIPPED
        // (advance now — no end event would ever fire). If the whole queue has none, the
        // end-of-set advance raises the CRITIC-D banner. Mode-flip mid-set applies to the
        // NEXT track: the current track keeps playing under the mode it started with.
        // The EDITION this row should play (`EditionPolicy`, stamped at `play()`). Burned-file
        // lookups walk its storage ladder: the wanted edition, then — for a PREFERENCE only,
        // never for a clean-only restriction — the LEGACY un-suffixed burn, then the other
        // edition. `isWanted == false` ⇒ we degraded onto some other cut and must lazily
        // acquire the right one (`lazyRipWantedEdition`).
        let decision = it.editionDecision

        if mode == .device {
            // The DECISION (not the bare id) at every burned-file lookup: a cleanOnly
            // substitution must play the CLEAN variant's burned file — an explicit base burn
            // present on the device is deliberately not a fallback (skip-not-fallback).
            // `songId: it.id` (base) stays in playLocalFile so history/stats key the real song.
            if let res = burns.localURLForPlayback(forSong: it.id, decision: decision) {
                loadedAnyDeviceTrack = true
                coordinator.stopNonEngineLanes()   // advancing off a stream → silence it
                if !res.isWanted { lazyRipWantedEdition(it) }
                // SHARED helper so nowPlaying + the inline player + the row toggle stay
                // consistent with the single-row burned path. `res.release` keeps a user-folder
                // file's security scope open through playback.
                let start = burns.startMs(forSong: res.id)
                beginStartWindow(it, gen: playGen)
                playLocalFile(res.url, songId: it.id, title: it.title, artist: it.artist,
                              startMs: start, rips: rips, player: player,
                              endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: start),
                              atMs: resumeAtMs, release: res.release,
                              leadIn: fresh && resumeAtMs == nil && albumLeadIn(it, startMs: start))
                applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
                startedLocal("burned")
                // Finite local file → the end notification (or length boundary) advances us.
            } else {
                // Nothing on device for this edition. Device mode can't stream, so the row is
                // skipped — but ask for the wanted edition so the NEXT pass has it.
                lazyRipWantedEdition(it)
                advanceToNext(.unplayableHere)   // no on-device file for this track → skip it
            }
            return
        }

        // CLOUD mode (default): prefer a burned local file when present (zero-latency,
        // offline), else stream / rip-on-demand via the coordinator (Apple Music → rip).
        // Same edition rule as device mode — a substituted row only ever plays its variant's
        // audio (burned, streamed, or ripped), never the base explicit cut.
        // Rule A (a vocals-muted Stem Lock): an un-ripped edition plays the BASE cut + stems.
        if editionSubstitution == nil, let sub = vocalsMutedEditionSubstitute(it) {
            noteEditionSubstitution(it, sub, via: "start")
        }
        if let res = burns.localURLForPlayback(forSong: it.id, decision: decision) {
            loadedAnyDeviceTrack = true
            coordinator.stopNonEngineLanes()   // advancing off a stream → silence it
            if !res.isWanted { lazyRipWantedEdition(it) }
            let start = burns.startMs(forSong: res.id)
            beginStartWindow(it, gen: playGen)
            playLocalFile(res.url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: start, rips: rips, player: player,
                          endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: start),
                          atMs: resumeAtMs, release: res.release,
                          leadIn: fresh && resumeAtMs == nil && albumLeadIn(it, startMs: start))
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
            startedLocal("burned")
        } else if localLaneWanted, let url = prefetchedCutFile?(playedResolveId(it)) {
            // STEM LOCK: the prefetch finished this song as a per-song CUT stream (an analog cut
            // isn't adopted into the burn ledger) — play that local file, so the carried stems
            // can take it over, instead of streaming the same bytes again.
            coordinator.stopNonEngineLanes()
            beginStartWindow(it, gen: playGen)
            playLocalFile(url, songId: it.id, title: it.title, artist: it.artist,
                          startMs: nil, rips: rips, player: player,
                          endBoundaryMs: nil, atMs: resumeAtMs)
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
            startedLocal("stemcut")
        } else if startOnGrowingFile(it, gen: playGen, resumeAtMs: resumeAtMs, startPaused: growingPausedStart) {
            // MIX MODE (phase 3): the row plays in the DSP from its growing buffer file. The Stem
            // Lock takes it over on the full song, as at any track start.
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)
        } else {
            // APPLE MUSIC OUTAGE (2026-12-16: MusicKit refused every play for 20+ minutes): a row
            // that is neither on the device nor ripped would only fail Apple Music again and then
            // wait on a fresh rip capture (minutes, never inside the 6 s stall). Play an
            // already-playable row NOW (the safety buffer first) and defer this one behind it.
            // Auto starts only: a row the listener TAPPED plays (or fails) as asked.
            if lastTransitionCause != .user, coordinator.appleMusic.isFailingRecently(),
               rowInstantStart(it) != .rip, hopToOnDeviceRow(reason: "am-outage pre-hop") {
                return
            }
            // SILENCE THE OUTGOING TRACK FIRST. Resolving a cloud row is an async round-trip
            // (an Apple Music lookup, or a rip that may still be queued), and until it lands
            // the engine still holds the PREVIOUS row's item. Left running, it keeps sounding
            // under the new row's title — and then swallows the next ▶, because
            // `PlayerEngine.toggle()` resumes whatever it holds, not what the deck shows
            // (Levi, 2026-08-17: the deck read "Waiting" while "FR FR" played on). A skip that
            // goes briefly silent while the next source resolves is the honest behaviour.
            // Apple Music is left alone deliberately: when IT is the active backend the
            // provider cycle in `coordinator.play` stops it only if the backend actually
            // changes, which keeps an AM→AM advance gapless.
            if coordinator.activeBackend != .appleMusic { player.stop() }
            // INSTANT metadata: the lock-screen/CarPlay card shows THIS row's title/artist now,
            // while the audio resolves — so skipping through a set reads like seeking, not like
            // seconds of the previous song's card per press (Levi, 2026-08-19). Arbiter-guarded
            // inside; a resolve that lands on Apple Music replaces it (iOS impersonation writes
            // the real card; macOS `idleForExternalPlayback` scrubs ours for MusicKit's own).
            player.announceUpcoming(title: it.title, artist: it.artist, songId: it.id)
            // SUPERSEDE GUARD for rapid skips: this playCurrent claimed `playGen` at entry; a
            // newer skip/jump claims a newer one (every branch bumps it, including the
            // synchronous local ones). If, by the time OUR slow resolve returns, someone newer
            // has claimed the deck, this run must do NOTHING — neither advance, nor arm
            // boundaries for, nor hand the card to, a track the listener already skipped past
            // (the stems-toggle generation discipline: commit only at your own generation).
            // ZERO DEAD AIR in the gap: hold a background runway (a locked phone / CarPlay is
            // otherwise suspended here — nothing renders audio) and arm the stall hop. The runway
            // is the START WINDOW's: held across the resolve AND until first audio (P1-7).
            beginStartWindow(it, gen: playGen)
            resolvingGeneration = playGen
            armResolveStall(gen: playGen)
            let t0 = Date()
            // Phase 4: Mix Mode prefers the rip for an Apple-Music-sourced row whose rip starts
            // instantly (presign cached) — never when that would be slower than Apple Music.
            // Rule A: the substituted row resolves the BASE cut, rip-first (never Apple Music
            // first — it would sound the vocals the lock mutes); the owner still asks for the
            // wanted edition so the next play has it.
            let substituted = playedResolveId(it) != it.resolveId
            if substituted { lazyRipWantedEdition(it) }
            // An album started from its top plays the record's lead-in groove too (see
            // `albumLeadIn`); the rip provider consumes this one-shot on its next resolve.
            coordinator.ripProvider.leadInSongId =
                fresh && resumeAtMs == nil && albumLeadIn(it, startMs: rips.effectiveStartMs(it.id)) ? it.id : nil
            await coordinator.play(id: it.id, title: it.title, artist: it.artist,
                                   atMs: resumeAtMs, variant: substituted ? nil : it.variant,
                                   preferLocalAudio: laneBuffering, ripFirst: substituted,
                                   editionLocked: cleanOnlyLocked(it))
            coordinator.ripProvider.leadInSongId = nil   // one-shot: never outlives this resolve
            if resolvingGeneration == playGen { resolvingGeneration = nil }
            if playGen == playGeneration { resolveStallTask?.cancel(); resolveStallTask = nil }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if ms > 3000 || coordinator.lastErrorMessage != nil {
                DiagLog.shared.log("playback", "resolve song=\(it.id) ms=\(ms) err=\(coordinator.lastErrorMessage != nil ? 1 : 0) cancelled=\(Task.isCancelled ? 1 : 0) backend=\(coordinator.activeBackend.map { "\($0)" } ?? "-")")
            }
            // `Task.isCancelled` first: a superseding skip cancels this task, which makes the
            // resolve throw into `lastErrorMessage` — without this check the error branch below
            // would read that CANCELLATION as a dead source and spuriously advance the deck a
            // second row (the canceller may not have bumped the generation yet when we resume).
            guard !Task.isCancelled, playGen == playGeneration else { return }   // superseded
            // Dead source (no server / rip error) → no end event will fire; advance now.
            if coordinator.lastErrorMessage != nil {
                // A caller's one-song set that cannot start reports after the set has ended (the stop clears the notice).
                let callerFailure = takeCallerSetFailure(songId: it.id, reason: coordinator.lastErrorMessage)
                defer { reportCallerSetFailure(callerFailure) }
                // A TAPPED row that cannot be reached (presign timed out / server down): the ready
                // buffer plays now with the note — not whatever row happens to be next.
                if startIsSpecificTap, index < queue.count {
                    let title = queue[index].title
                    if hopToOnDeviceRow(reason: "tap-unreachable", readyOnly: true) {
                        postBlackOnlyNotice("Couldn't reach \(title); playing from your seed")
                        return
                    }
                }
                advanceToNext(); return
            }
            // Apple Music STREAM: MusicKit owns the audio. On iOS/CarPlay it writes NOTHING to
            // the system card and swallows the next button (its queue is one song), so we hand the
            // card + remote transport to PlayerEngine on MusicKit's behalf (title/artist/artwork +
            // live position; ⏭/⏮/play-pause drive THIS set + the stream). On macOS, MusicKit's
            // ApplicationMusicPlayer ALREADY publishes a full Control Center Now Playing entry, so
            // taking over would show a DUPLICATE second source — there we only idle our AVPlayer.
            // Auto-advance rides `coordinator.appleMusic.onTrackEnded` (wired in play()) either way.
            if coordinator.activeBackend == .appleMusic {
                handOffCardToAppleMusic(for: it)
                applyLocksOnTrackStart(resumeAtMs: resumeAtMs)   // (unavailable: not a local file)
                // Log the start BEFORE any first-audio close below, so the run marker's startPending
                // is set and then cleared in that order (not left stale when audio is already confirmed).
                logTrackStart(it, backend: "appleMusic", resumeAtMs: resumeAtMs)
                // The start window stays open until MusicKit REPORTS playing (`onFirstAudio`) or
                // its cap; the provider's never-started verdict owns a dead AM start.
                if coordinator.appleMusic.audioConfirmed {
                    DeadAirMeter.shared.firstAudio()
                    endStallEpisode(reason: "firstAudio.appleMusic")
                    endStartWindow(reason: "firstAudio.appleMusic")
                    // A keep-alive / hand-off left the session mixable: Apple Music renders now —
                    // take the exclusive session (card + remote commands) back.
                    player.promoteSessionAfterHandoff(by: "am.firstAudio")
                }
                return
            }
            // YouTube plays in its own embedded player (docs/design/youtube-source.md): no PlayerEngine
            // audio, no stall watchdog (the player buffers itself), end-of-track via `youtube.onTrackEnded`.
            if coordinator.activeBackend == .youtube {
                endStallEpisode(reason: "youtube")
                endStartWindow(reason: "youtube")
                // A caller's one-song set: its spinner ends once the YouTube lane accepts the start (this lane has no
                // first-audio hook). Only the mark: no play count or telemetry from handleFirstAudio.
                callerSetSongId = nil
                logTrackStart(it, backend: "youtube", resumeAtMs: resumeAtMs)
                return
            }
            applyLocksOnTrackStart(resumeAtMs: resumeAtMs)       // a stream: full mix, lock kept
            startedLocal(player.isLive ? "hls" : "presigned")
            // MIX MODE: a presigned rip stream may hand off to its local copy — the file may have
            // landed WHILE this resolve was in flight (a hand-off is refused then), so check
            // again on first audio (and the buffer lane's landing checks too).
            if mixMode.enabled || lockBuffering, !player.isLive { handOffOwedUid = it.uid }
            // A live HLS capture has no natural end → don't rely on the hook; offer "Next".
            if player.isLive {
                waitingForLive = true
                armLiveBackstop(gen: playGen, lengthMs: it.lengthMs)
            } else {
                // A cloud rip of an ANALOG album is ONE shared mp3 + per-song startMs (the rip
                // server transcodes the whole side once), so its natural end only fires at the
                // END OF THE WHOLE FILE — arm the per-song length boundary to advance at this
                // track's own end. A digital cloud rip is per-song (startMs nil → no boundary,
                // the natural end governs). `nowPlaying.startMs` is what the rip path resolved.
                player.setEndBoundary(ms: sharedFileEndBoundaryMs(it, startMs: rips.nowPlaying?.startMs),
                                      songStartMs: rips.nowPlaying?.startMs)
            }
        }
    }

    // MARK: - Durable playback session (persist + restore)

    /// Relaunch entry point (RootView's launch task): rehydrate the deck from the persisted
    /// snapshot — HELD, never auto-playing. Skipped when a set is already running or any
    /// backend already owns audio (the app was launched by an App Intent / widget that
    /// started playback first), and under the `PDJ_DISABLE_SESSION_RESTORE` seam.
    func restorePersistedSessionIfIdle() {
        guard let sessionStore else { return }
        let env = ProcessInfo.processInfo.environment
        guard env["PDJ_DISABLE_SESSION_RESTORE"] == nil else { return }
        guard !isRunning, coordinator.activeBackend == nil, !player.isPlaying else { return }
        sessionStore.seedFixtureIfRequested()
        guard let snap = sessionStore.load() else { return }
        // The run's origin (kind + collection id) is re-seeded FIRST: the black-only check below and every
        // gate on the restored rows read the origin from the collection store.
        if let ok = snap.source.originKind, let kind = PlayHistoryStore.PlaySource(rawValue: ok),
           let oid = snap.source.originId {
            restoreOrigin?(kind, oid)
        }
        // Credits are needed only if the switch is on or the restored collection carries the flag.
        if snap.blackOnlyChoice == .on || (snap.blackOnlyChoice == nil && snap.blackOnlySession == true)
            || blackOnlyOrigin?(snap.source.id) == true {
            requestBlackCredits?()
        }
        restore(from: snap)
    }

    /// Rebuild the run from a snapshot: fresh-uid queue, index cursor, source identity, and
    /// the captured history context — marked ACTIVE-BUT-HELD so the Now Playing home deck
    /// (and the widget / CarPlay Up Next) render played/current/up-next, WITHOUT starting
    /// audio, touching AVAudioSession, or claiming the system Now Playing card (the
    /// one-audio-owner rule: the card belongs to whoever is actually sounding — nobody yet).
    /// The engine hooks stay un-armed until real playback starts (`resumeFromHold` /
    /// skip / jump), mirroring the `PDJ_HOLD_PLAYBACK` discipline. First ▶ resumes AT the
    /// saved position; everything after that is a 100% normal run. No-op mid-run.
    func restore(from snap: PlaybackSessionStore.Snapshot) {
        guard !isRunning, !snap.queue.isEmpty else { return }
        // The snapshot's session switch is honoured (the device flag may be unset after a reinstall).
        // An older snapshot's single switch maps to `.on` for this one restored session.
        blackOnlyChoice = snap.blackOnlyChoice ?? (snap.blackOnlySession == true ? .on : nil)
        cleanOnlyChoice = snap.cleanOnlyChoice
        // The gates apply to restored rows too, locked/frozen ones included. The cursor stays on the
        // same row (the number of surviving rows before it). An all-filtered restore comes back empty.
        var rows = snap.queue
        var cursor = snap.index
        blindHeld = false; blindPlayRequested = false
        if !isBlind, let black = blackOnlyKeepPredicate(sourceSetlistId: snap.source.id) {
            let survivors = snap.queue.enumerated().filter { black($0.element.songId)
                && !cleanOnlyRefuses($0.element.songId, sourceSetlistId: snap.source.id) }
            cursor = survivors.filter { $0.offset < snap.index }.count
            rows = survivors.map(\.element)
            guard !rows.isEmpty else { return }
        }
        // DJ Mode: only the NEXT-UP pick is held. An older snapshot's `djPlaced` marked every
        // listener-placed row; it migrates to the pick ONLY on the row right after the current
        // one (the rest become planner material — order unchanged, nothing dropped).
        let nextPos = cursor + 1
        queue = rows.enumerated().map { i, r in
            Self.restoredItem(r, djUserNext: i == nextPos && (r.djUserNext ?? r.djPlaced ?? false))
        }
        // Set-aside rows come back with their anchors (np-filters §8.2), so turning a chip off still brings them back.
        setAside = (snap.setAside ?? []).map { sa in
            FilterSetAside(item: Self.restoredItem(sa.row, djUserNext: false), anchor: sa.anchor,
                           black: sa.black, clean: sa.clean)
        }
        index = min(max(0, cursor), queue.count - 1)
        // The snapshot's rows ARE the session projection — warm the memo with them (the queue
        // didSet above just cleared it) so the first persist after ▶ (`resumeFromHold`'s
        // adoption) stays SYNCHRONOUS instead of deferring to the detached cold build. Without
        // this, a kill right after ▶ lost the adoption entirely and the restored set never
        // persisted its position (`updatePosition` no-ops while no session is current).
        sessionRowsMemo = rows
        // engine does NOT survive a relaunch, so a restored run-tag is a ghost: it would make
        // every surface that treats the tag as "a live round owns the sequencer" (the MwF
        // queue-accepted append, for one) silently refuse forever. The QUEUE restores fine;
        // the round identity must not.
        let restoredSourceId = snap.source.id
        sourceSetlistId = restoredSourceId?.hasPrefix(CollectorsPuzzleEngine.runTagPrefix) == true
            ? nil : restoredSourceId
        // Reconstruct the run's history origin from the stored kind + name, so plays after
        // the resume are attributed to the same set the pre-kill plays were.
        capturedHistoryContext = (PlayHistoryStore.PlaySource(rawValue: snap.source.kind) ?? .setlist,
                                  snap.source.name)
        // And the NAVIGABLE origin — the Up Next collection button's ghost-state fix: a
        // restored session still knows which collection it came from.
        if let ok = snap.source.originKind, let kind = PlayHistoryStore.PlaySource(rawValue: ok),
           let oid = snap.source.originId {
            capturedOrigin = (kind, oid)
        } else {
            capturedOrigin = nil
        }
        sessionId = snap.sessionId
        pendingResumeMs = snap.positionMs > 0 ? snap.positionMs : nil
        // Repeat/shuffle ride the snapshot (optional → default off/false for pre-existing files).
        // The queue's shuffled ORDER is already baked into `snap.queue`; only the toggle state is
        // reconstructed here. Seed `canonicalOrder` from the restored order so a later shuffle-OFF
        // has a target (best-effort — the true pre-shuffle order isn't persisted). The lock-screen
        // command state is (re)pushed by `armEngineHooks` when real playback starts.
        repeatMode = RepeatMode(rawValue: snap.repeatMode ?? "") ?? .off
        // Three-state mode; a LEGACY boolean snapshot restores as the plain shuffle. Smart needs
        // a non-Pocket-Wheel run (a restored run-tag is nil'd above, so that always holds here).
        shuffleMode = ShuffleMode(persisted: snap.shuffleMode) ?? (snap.shuffleEnabled == true ? .shuffle : .off)
        if shuffleMode == .smart { smartShuffle?.adopt(snap.smartShuffle) }
        // The session's Stem Lock (and the stem set it carries) rides the snapshot too: the
        // first ▶ (`resumeFromHold` → `playCurrent`) re-applies it to the resumed track.
        stemLock = snap.stemLock ?? StemLockState()
        stemLockUnavailableSongId = nil
        // The FX Lock too: its carried effects become the (idle) DSP's control state now, so the
        // panel shows them and the first ▶'s engage ramps them in.
        fxLock = snap.fxLock ?? FXLockState()
        if !mixEngaged { dsp?.resetControls() }
        stampFXLockIfIdle()
        // Mix Mode rides it too — HELD like everything else: no buffering until the first ▶
        // (`resumeFromHold` → `playCurrent` → the track-start re-plan).
        mixMode = Self.mixModeSupported ? (snap.npMixMode ?? NPMixModeState()) : NPMixModeState()
        // DJ Mode too — HELD: nothing is planned, armed or analysed until the first ▶. DJ
        // implies Mix Mode, so a snapshot carrying it restores Mix Mode with it.
        djMode = Self.mixModeSupported ? (snap.djMode ?? DJModeState()) : DJModeState()
        if djMode.enabled { mixMode.enabled = true }
        // First launch with the memory: a session left in Mix / DJ Mode by an older build counts.
        if storedModeMemory == nil, mixMode.enabled { rememberModes() }
        djFxPrng = djMode.planner?.seed ?? 0
        djTextureRun = nil
        handOffOwedUid = nil
        canonicalOrder = shuffleEnabled ? queue.map(\.uid) : nil
        smartSalt = 0
        currentPlaysRemaining = CollectionMembership.normalizedRepeat(queue[index].repeatCount)
        deviceQueueUnplayable = false
        deviceUnplayableSourceId = nil
        loadedAnyDeviceTrack = false
        waitingForLive = false
        isHeldForResume = true
        heldByRemote = false
        isRunning = true
        // A RESTORE IS NOT A WRITE. This used to end in `persistSession()`, which re-adopted the
        // snapshot as the store's current session — and in doing so rewrote the session FILE.
        // That one line caused two user-visible bugs, because the file's mtime is the ONLY key
        // ordering the session document across devices (CloudSyncService compares mtimes; the
        // payload's own `updatedAt` is written but never read):
        //
        //  • CARPLAY WIPED A GOOD SESSION. A CarPlay scene restores without ever having pulled
        //    from iCloud first (the launch pull lives in RootView's task, which a template scene
        //    never runs), so the restore-write pushed the local copy over a newer cloud one.
        //  • A DEVICE UNTOUCHED FOR DAYS STOLE THE SESSION. Merely OPENING the app stamped the
        //    file to "now", so the stale device won the next sync and the real session was lost.
        //
        // Leaving `current` nil is what makes this safe rather than merely quieter: `flush()` and
        // `updatePosition()` both guard on `current`, so the file is untouched until playback
        // actually starts (`resumeFromHold`, or any skip/jump through the normal persist paths).
        // The mtime therefore now means "last actually played here", which is exactly the
        // liveness ordering the sync needs — no extra timestamp field required.
        NPLog.trace("setlist RESTORE held session=\(sessionId) index=\(index)/\(queue.count) resumeMs=\(pendingResumeMs ?? 0)")
        // P0-2: while nobody owns the card, the HELD set is the remote target — a parked Mix
        // snapshot must not answer the head unit's ▶ (the card itself stays untouched: the
        // engine's card writes are still idle-guarded).
        NowPlayingArbiter.shared.prefer(player)
        // P0-1: the head unit's play-on-connect often lands BEFORE this restore ran (refused and
        // latched by the idle engine) — honour it now, once, if it is recent.
        if let t = player.consumePendingRemotePlay(maxAge: Self.pendingRemotePlayMaxAge) {
            DiagLog.shared.telemetry("action", "remote play (pre-restore, \(Int(-t.timeIntervalSinceNow))s ago) → resume held session")
            resumeFromHold()
        }
    }

    /// The first ▶ after a restore: arm the engine hooks, then start REAL playback of the
    /// current track AT the saved position (local files seek via `playLocalFile(atMs:)`;
    /// Apple Music re-plays + seeks via the coordinator's cue seam). The playback surfaces
    /// (NowPlayingPanel / WidgetSync) route their play-toggle here while `isHeldForResume`.
    func resumeFromHold() {
        if isSingleActive { _ = resumeSingle(); return }   // a single is never the set's held row
        guard isRunning, isHeldForResume else { return }
        blindPlayRequested = true   // the listener pressed ▶: a blind landing may resume this hold
        if isSingleActive { return }   // Now Playing single: the set does not move while a single plays (1c-i)
        if redirectedToRemote(.setPlaying(true)) { return }
        DiagLog.shared.telemetry("action", "resume held session")
        noteUserTransport()
        isHeldForResume = false
        armEngineHooks()
        startPositionTicker()
        let at = pendingResumeMs
        #if DEBUG
        lastHeldResumeMsForTests = at
        #endif
        pendingResumeMs = nil
        // Shadow DJ: the set row is live again. A single's return by hold (or any hold) left its play closed:
        // reopen it here, at the position the hold resumes from, as a new span of the same play. The playhead has
        // not moved yet, so nothing is heard until it does.
        performanceReopenRow(atMs: at ?? 0)
        // NOW the session is live on this device, so adopt it into the store — this is the write
        // `restore(from:)` deliberately no longer makes. It must happen here and not be left to
        // the position ticker: `updatePosition` no-ops while `current` is nil, so without this the
        // resumed set would never persist its position at all. Passing the resume offset keeps a
        // kill immediately after ▶ resuming where the user actually was, not at 0:00.
        persistSession(positionMs: at)
        // fresh: false — restore() already armed the current row's repeat counter.
        player.noteListenerIntent(true)   // ▶ on a held session: start silence counts as dead air
        startPlayCurrent(fresh: false, resumeAtMs: at, sameRow: true)   // ▶ on a held row is the same play (not counted again)
    }

    /// ▶ on a deck whose CURRENT row never actually started sounding — the cloud resolve
    /// produced no audio (a rip still queued, a stream that missed), so the engine is idle
    /// and a plain `toggle()` is simply REFUSED, leaving ▶ dead until the row is skipped
    /// past. Re-resolve and start the displayed row instead, so ▶ always means "play what
    /// the deck is showing". `fresh: false` on purpose — this is a RETRY of the current row,
    /// so its repeat counter must not be re-armed. Returns false when there is nothing to
    /// start (no run, or a held deck, which routes to `resumeFromHold` instead).
    @discardableResult
    func startCurrent(by caller: String = "?") -> Bool {
        if isSingleActive { _ = resumeSingle(); return false }   // ▶ and idle play resume the single, never the set row
        guard isRunning, index < queue.count, !isHeldForResume else { return false }
        // A Backseat controller never (re)starts audio here — refused, nothing forwarded.
        if redirectedToRemote(.localStart) { return true }
        DiagLog.shared.log("playback", "start current by=\(caller) song=\(queue[index].id) pending=\(isStartPending ? 1 : 0)")
        noteUserTransport()
        player.noteListenerIntent(true)
        startPlayCurrent(fresh: false)
        return true
    }

    /// A held deck acted on by anything OTHER than ▶ (skip / jump / a manual member play):
    /// drop the pending resume position and go live — arm the hooks + position sampler so
    /// the action's playback behaves exactly like a normal run's. No-op when not held.
    private func exitHoldIfNeeded() {
        guard isHeldForResume else { return }
        isHeldForResume = false
        pendingResumeMs = nil
        armEngineHooks()
        startPositionTicker()
    }

    // MARK: Session snapshot plumbing

    /// Snapshot the ENTIRE run into the session store — called on every structural change
    /// (play / index move / live-queue edit; that's how jukebox guest requests survive a
    /// force-quit). `positionMs` nil ⇒ read the live position; index moves pass 0 so a kill
    /// right after an advance never resumes the NEW track at the OLD track's offset.
    private func persistSession(positionMs requested: Int? = nil) {
        guard sessionStore != nil, isRunning else { return }
        // While a single is set, the row's saved position is the captured one: no caller (queue edit, route loss) may write the single's clock.
        let positionMs: Int? = isSingleActive ? singleCapture?.positionMs : requested
        guard let rows = sessionRowsMemo else {
            // COLD memo — the first snapshot right after a queue commit. Projecting a 26k-track
            // queue inline was a main-actor stall landing exactly on the ▶/🔀 tap, so the map
            // runs DETACHED and its landing persists with the then-current state. The explicit
            // `positionMs` intent (play/index moves pass 0) is carried across the hop; a queue
            // that moved on invalidates the build via `queueGeneration` and re-kicks.
            if positionMs != nil {
                pendingColdPositionMs = positionMs
                pendingColdPositionGen = queueGeneration
            }
            guard !sessionRowsBuildInFlight else { return }
            sessionRowsBuildInFlight = true
            let gen = queueGeneration
            let q = queue
            Task.detached(priority: .userInitiated) { [weak self] in
                let rows = Self.projectSessionRows(q)
                await MainActor.run {
                    guard let self else { return }
                    self.sessionRowsBuildInFlight = false
                    guard self.isRunning else { self.pendingColdPositionMs = nil; return }
                    guard self.queueGeneration == gen else {
                        // Re-kick for the new queue — carrying the explicit position intent
                        // ONLY if it was stamped against that queue. A stamp from the
                        // superseded generation (the old play's 0, a pre-edit resume offset)
                        // must not ride onto the new queue's snapshot.
                        let carried = self.pendingColdPositionGen == self.queueGeneration
                            ? self.pendingColdPositionMs : nil
                        self.pendingColdPositionMs = nil
                        self.persistSession(positionMs: carried)
                        return
                    }
                    self.sessionRowsMemo = rows
                    let pos = self.pendingColdPositionMs
                    self.pendingColdPositionMs = nil
                    self.persistSnapshot(rows: rows, positionMs: pos)
                }
            }
            return
        }
        persistSnapshot(rows: rows, positionMs: positionMs)
    }

    /// Land the freshest session snapshot SYNCHRONOUSLY — the scenePhase `.background` flush.
    /// The first snapshot after a queue commit is normally deferred behind the detached 26k
    /// projection above; a suspension→kill inside that window (tap ▶ then immediately swipe
    /// home) would persist NOTHING for the new queue, so the relaunch restored the PREVIOUS
    /// session — losing durability at the exact moment durable sessions exist for. Suspension
    /// is imminent and no UI is on screen here, so paying the projection inline is correct.
    func flushSessionSnapshotNow() {
        guard sessionStore != nil, isRunning else { return }
        if sessionRowsMemo == nil { sessionRowsMemo = Self.projectSessionRows(queue) }
        // Consume the pending explicit intent (only if stamped against THIS queue); the
        // still-in-flight detached build's landing then persists a harmless live-position
        // duplicate of the same rows.
        let pos = pendingColdPositionGen == queueGeneration ? pendingColdPositionMs : nil
        pendingColdPositionMs = nil
        persistSession(positionMs: pos)
    }

    /// The pure `queue` → session-row projection (shared by the warm sync path's memo fill —
    /// historically inline — and the detached cold build above).
    private nonisolated static func projectSessionRows(_ queue: [Item]) -> [PlaybackSessionStore.Row] {
        queue.map {
            PlaybackSessionStore.Row(songId: $0.id, title: $0.title, artist: $0.artist,
                                     lengthMs: $0.lengthMs, repeatCount: $0.repeatCount,
                                     variant: $0.variant?.rawValue,
                                     editionLocked: $0.editionLocked ? true : nil,
                                     plan: $0.plan, djUserNext: $0.djUserNext ? true : nil,
                                     smartRec: $0.smartRec ? true : nil,
                                     sessionClean: $0.sessionClean ? true : nil,
                                     uid: $0.uid,
                                     preLock: $0.preLock.map {
                                         PlaybackSessionStore.PreLockRow(variant: $0.variant?.rawValue,
                                                                         editionCatalogId: $0.editionCatalogId)
                                     })
        }
    }

    /// The set-aside rows as stored (np-filters §8.2): each row with its anchor and the rules that refused it.
    private static func projectSetAside(_ aside: [FilterSetAside]) -> [PlaybackSessionStore.SetAsideRow] {
        let rows = projectSessionRows(aside.map(\.item))
        return zip(rows, aside).map { row, sa in
            PlaybackSessionStore.SetAsideRow(row: row, anchor: sa.anchor, black: sa.black, clean: sa.clean)
        }
    }

    /// One restored row (np-filters R2): the queue and the set-aside rows rebuild the same way, identity included.
    private static func restoredItem(_ r: PlaybackSessionStore.Row, djUserNext: Bool) -> Item {
        var it = Item(id: r.songId, title: r.title, artist: r.artist,
                      lengthMs: r.lengthMs, repeatCount: r.repeatCount,
                      variant: r.variant.flatMap(SongVariant.init(rawValue:)),
                      editionLocked: r.editionLocked ?? false, plan: r.plan,
                      djUserNext: djUserNext,
                      smartRec: r.smartRec ?? false, sessionClean: r.sessionClean ?? false)
        if let uid = r.uid { it.uid = uid }
        if let pre = r.preLock {
            it.preLock = Item.PreLock(variant: pre.variant.flatMap(SongVariant.init(rawValue:)),
                                      editionCatalogId: pre.editionCatalogId)
        }
        return it
    }

    /// Assemble + save the snapshot from an already-projected row array (memo-warm callers
    /// come straight here; the cold build lands here after its detached projection).
    private func persistSnapshot(rows: [PlaybackSessionStore.Row], positionMs: Int?) {
        guard let sessionStore, isRunning else { return }
        let ctx = capturedHistoryContext
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: sessionId,
            source: PlaybackSessionStore.SourceRef(kind: (ctx?.source ?? .setlist).rawValue,
                                                   id: sourceSetlistId, name: ctx?.name,
                                                   originKind: capturedOrigin?.kind.rawValue,
                                                   originId: capturedOrigin?.id),
            queue: rows, setAside: Self.projectSetAside(setAside), index: index,
            // While a single is set, the set row's saved position is the captured one, never the single's clock.
            positionMs: isSingleActive ? (singleCapture?.positionMs ?? 0) : (positionMs ?? sessionPositionMs()),
            isPlaying: sessionIsPlaying(),
            repeatMode: repeatMode.rawValue,
            shuffleEnabled: shuffleEnabled,
            shuffleMode: shuffleMode.rawValue,
            smartShuffle: shuffleMode == .smart ? smartShuffle?.session : nil,
            stemLock: stemLock.enabled ? stemLock : nil,
            npMixMode: mixMode.enabled ? mixMode : nil,
            fxLock: fxLock.enabled ? fxLock : nil,
            djMode: djMode.enabled ? djMode : nil,
            blackOnlySession: nil,
            blackOnlyChoice: blackOnlyChoice, cleanOnlyChoice: cleanOnlyChoice,
            updatedAt: Date().timeIntervalSince1970 * 1000)
        sessionStore.save(snap)
    }

    /// Whether the run is audibly playing, by whichever backend owns the audio (the
    /// NowPlayingPanel routing rule). A held (restored, not yet resumed) deck is never playing.
    /// The current song's position (ms from its own 0:00) and whether it is audibly playing —
    /// the read side the Remote session's speaker reconciles against (same truth the durable
    /// session snapshot records).
    var songPositionMs: Int { sessionPositionMs() }
    var isAudiblyPlaying: Bool { sessionIsPlaying() }
    /// Changes with every fresh `play` ("" when stopped): "is this still the set I started?"
    var runIdentity: String { sessionId }

    /// A paired remote's explicit ▶ / ⏸ (never a blind toggle: a repeated command must not flip it).
    /// Same routing as the panel's ▶ (`NowPlayingPanel.togglePlayPause`).
    func remoteSetPlaying(_ on: Bool) {
        guard isRunning else { return }
        djOwedListenerPaused = !on      // (a ⏸ over silence returns early below)
        if isHeldForResume { if on { _ = routeListenerPlayPause(.setPlaying(true)); resumeFromHold() }; return }
        // A song still starting: a plain ⏸ races the start (it stayed "loading", and ▶ then waited
        // for it forever: Neo, 2026-12-29 21:44). Cancel the start and hold the row; ▶ starts it again.
        if isStartInFlight, !on || !player.listenerIntentPlaying {
            let at = startingAtMs
            if routeListenerPlayPause(.setPlaying(on)) { return }
            cancelStartAndSilence(reason: "remote-pause")
            isHeldForResume = true
            pendingResumeMs = at
            if on { resumeFromHold() }
            return
        }
        guard on != isAudiblyPlaying, !(on && isStartInFlight) else { return }
        NowPlayingPanel.togglePlayPause(sequencer: self, coordinator: coordinator, player: player)
    }

    private func sessionIsPlaying() -> Bool {
        if isHeldForResume { return false }
        if mixEngaged, let dsp { return dsp.isPlaying }   // F4: DSP owns the audio
        if coordinator.activeBackend == .youtube { return coordinator.youtube?.isPlaying ?? false }
        return coordinator.activeBackend == .appleMusic ? coordinator.appleMusic.isPlaying
                                                        : player.isPlaying
    }

    /// The current song's position in ms FROM ITS OWN 0:00 — the restore-resume coordinate.
    /// Local/rip playback subtracts the shared-album-file `startMs` (PlayerEngine's clock is
    /// absolute within the file); Apple Music reports song-relative seconds directly. While
    /// held, the pending resume position IS the position.
    private func sessionPositionMs() -> Int {
        if isHeldForResume { return pendingResumeMs ?? 0 }
        // F4: the DSP clock is already SONG-RELATIVE (it schedules the song's slice from 0), so no
        // shared-album startMs subtraction — unlike the AVPlayer clock below.
        if mixEngaged, let dsp { return max(0, Int(dsp.currentTime * 1000)) }
        if coordinator.activeBackend == .appleMusic {
            return max(0, Int(coordinator.appleMusic.positionSeconds * 1000))
        }
        if coordinator.activeBackend == .youtube {
            return max(0, Int((coordinator.youtube?.position ?? 0) * 1000))
        }
        let start = rips.nowPlaying?.startMs ?? 0
        return max(0, Int(player.currentTime * 1000) - start)
    }

    /// The current track's duration in ms, best-effort (nil = unknown, which the SkipTracker
    /// treats as "never a skip"). Prefers the catalog length stamped on the queue row; falls
    /// back to the owning backend's clock.
    private func currentDurationMs() -> Int? {
        guard isRunning, index < queue.count else { return nil }
        if let ms = queue[index].lengthMs, ms > 0 { return ms }
        if coordinator.activeBackend == .appleMusic {
            let d = coordinator.appleMusic.durationSeconds
            return d > 0 ? Int(d * 1000) : nil
        }
        if coordinator.activeBackend == .youtube, let d = coordinator.youtube?.duration, d > 0 { return Int(d * 1000) }
        // `player.duration` is the WHOLE FILE — only trust it when this row is not a slice of
        // a shared album rip (startMs 0 ⇒ the file IS the song).
        if (rips.nowPlaying?.startMs ?? 0) == 0, player.duration > 0 { return Int(player.duration * 1000) }
        return nil
    }

    /// True when `destinationId` IS the song the deck is currently on — the transport is a
    /// RESTART ("play it from the top"), not an advance-away, so the skip hook stays silent.
    /// Base-id comparison: a substituted row plays under its variant id while the incoming
    /// destination carries the base one.
    private func isRestartOfCurrent(_ destinationId: String) -> Bool {
        guard isRunning, index < queue.count else { return false }
        return SongVariant.baseId(destinationId) == SongVariant.baseId(queue[index].id)
    }

    /// Report an advance-away to the skip hook — called by the user-initiated transports
    /// BEFORE the index moves / a hold exits, so `sessionPositionMs()` still reads the OLD
    /// track. `liveClock: false` = the old track's clock is already gone (the adopt path);
    /// the tracker falls back to its sampled high-water mark.
    private func noteAdvanceAway(liveClock: Bool = true) {
        guard isRunning, index < queue.count else { return }
        // A LIVE HLS capture has no natural end — its "Next" affordance is the ONLY way
        // forward, and the listener has heard 100% of the audio that exists so far. Advancing
        // off it sits with the length-boundary advance on the not-a-skip list.
        guard !waitingForLive else { return }
        let judged = djJudged(positionMs: liveClock ? sessionPositionMs() : nil, lengthMs: djPlayedLengthMs())
        onAdvanceAway?(queue[index].id, judged.position, judged.length)
    }

    /// ~1 Hz sampler feeding the store's position refresh while the set runs. The store
    /// throttles playing-state writes (~5 s) and passes pause/resume transitions through
    /// immediately, so this stays cheap (reads two clocks, usually writes nothing).
    private func startPositionTicker() {
        positionTicker?.cancel()
        positionTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.isRunning, !self.isHeldForResume else { continue }
                self.positionTick()
            }
        }
    }

    /// One tick of the ~1 Hz sampler. `onAudiblePlayTick` fires ONLY while audio is playing — the
    /// ticker also runs while paused, and the listening session's idle clock must not.
    private func positionTick() {
        // A single's own position is kept for its restart; the set row's saved position is not written meanwhile.
        if isSingleActive { if isAudiblyPlaying { singleLastPositionMs = sessionPositionMs() }; return }
        sampleAudible()
        let playing = sessionIsPlaying()
        sessionStore?.updatePosition(ms: sessionPositionMs(), isPlaying: playing)
        if playing { onAudiblePlayTick?() }
        // A ⏭ still owed with its song sounding and nothing under way: no event will pay it.
        if playing, djSkipOwed != nil, dsp?.djBlending != true, dsp?.djStemsSettling != true,
           !djBackstopOffForTesting {
            let row = index
            djPayOwedSkipIfItMaySound()
            if index != row { return }      // the new song has no position to report yet
        }
        // The events apply at once; this only catches what has none (a burn landing, a setting).
        djTicks &+= 1
        if djTicks % 5 == 0, playing, mixEngaged, djActive { applyDJSoundEnd() }
        if index < queue.count {
            let judged = djJudged(positionMs: sessionPositionMs(), lengthMs: djPlayedLengthMs())
            onPositionSample?(queue[index].id, judged.position ?? 0, judged.length)
        }
    }

    #if DEBUG
    func positionTickForTesting() { positionTick() }
    /// Tests: drive the smart window apply directly (uid-verified, same guards).
    @discardableResult
    func applySmartOrderForTesting(_ order: [UUID], window: Range<Int>, expected: [UUID]) -> Bool {
        applyUpcomingOrder(order, window: window, expected: expected, fixed: expected.map { _ in false })
    }
    #endif
}

// MARK: - Rip-ahead window + cascade breaker

extension SetlistPlayer {
    /// The playing row + the next `PlaybackRipWindow.ahead` rows, as rip ids (base + resolve).
    func currentRipWindowIds() -> Set<String> {
        guard isRunning, index < queue.count else { return [] }
        let end = min(queue.count, index + 1 + PlaybackRipWindow.ahead)
        return PlaybackRipWindow.windowIds(rows: queue[index..<end].map { ($0.id, $0.resolveId) }, index: 0)
    }

    /// `RipsStore.playbackRipGate`: may a playback rip for `id` be requested right now? A song
    /// that isn't in the running set (no set, or a Browse single) is not this session's call.
    func playbackRipAllowed(_ id: String) -> Bool {
        guard isRunning, !isHeldForResume, inRunningQueue(SongVariant.baseId(id)) else { return true }
        return currentRipWindowIds().contains(id)
    }

    /// `RipsStore.onPlaybackRipQueued`: the server queued a playback rip. Track it when it is
    /// this session's (a member row inside the window); one that landed after the playhead
    /// already left the window (a slow POST under a skip storm) is cancelled at once.
    func notePlaybackRipQueued(_ id: String) {
        guard isRunning, inRunningQueue(SongVariant.baseId(id)), !rips.isUserRequestedRip(id) else { return }
        if currentRipWindowIds().contains(id) {
            ripWindow.record(id)
        } else {
            cancelRipIds([id], reason: "late-outside-window")
        }
    }

    /// RIP AHEAD is choosing what the server captures: the owner's Now Playing with Mix Mode (or DJ
    /// Mode, which implies it) buffering. Only the live queue; nothing is ripped for a playlist.
    var ripAheadActive: Bool { mixModeBuffering && rips.hasServer && coordinator.isCatalogOwner() }

    /// Milliseconds left in the playing song (an unknown length counts as the default).
    func ripRemainingMs() -> Int {
        var length = RipAhead.length(currentDurationMs())
        // The next song is needed by the early exit, whether or not it is here yet.
        if djActive, mixEngaged, index < queue.count, let r = djRide, r.uid == queue[index].uid, let exit = r.planned {
            length = min(length, Int(exit * 1000))
        }
        return max(0, length - sessionPositionMs())
    }

    /// Can this row blend: now, once its rip lands, or never?
    func ripReadiness(_ it: Item) -> RipAhead.Readiness {
        let id = laneAudioId(it, isCurrent: false)
        let t = prefetchSource(it, local: hasDeviceFile(it) || prefetchedCutFile?(id) != nil, audioId: id)
        switch t {
        case .local, .ripped: return .ready
        case .appleMusicOnly:
            guard let job = rips.jobs[id] else { return .rippable }
            switch job.phase {
            case .error: return .never           // the server retries by itself; it is `.ready` if that works
            case .ready: return .rippable        // the manifest hasn't caught up, or the rip is gone
            case .uploading: return .requested(elapsedMs: RipAhead.length(it.lengthMs))
            case .queued, .searching, .ripping, .streaming: return .requested(elapsedMs: job.progress?.elapsedMs ?? 0)
            }
        default: return .never
        }
    }

    /// The rips to ask for now, in order. With DJ Mode on: none until it has planned past this song.
    func ripAheadPicks() -> [String] {
        guard isRunning, index < queue.count else { return [] }
        if djActive, djPlannedUid != queue[index].uid { return [] }
        let rows = queue[(index + 1)...].prefix(PlaybackRipWindow.ahead).map {
            RipAhead.Row(id: laneAudioId($0, isCurrent: false), lengthMs: $0.lengthMs, readiness: ripReadiness($0))
        }
        let left = ripRemainingMs()
        let picks = RipAhead.picks(remainingMs: left, rows: Array(rows))
        let line = "rip ahead song=\(queue[index].id) left=\(left / 1000)s rows=" + rows.map {
            switch $0.readiness { case .ready: return "R"; case .requested: return "w"; case .rippable: return "-"; case .never: return "x" }
        }.joined() + " ask=\(picks.joined(separator: ","))"
        if line != lastRipAheadLine { lastRipAheadLine = line; NPMixMode.log(line) }
        return picks
    }

    /// Cancel every tracked rip that is no longer inside the window.
    func reconcileRipWindow() {
        guard isRunning, !ripWindow.requested.isEmpty else { return }
        cancelRipIds(ripWindow.evict(keeping: currentRipWindowIds()), reason: "outside-window")
    }

    /// Coalesce queue-edit reconciles (a reshuffle and a track start in one turn reconcile once).
    func scheduleRipWindowReconcile() {
        guard !ripWindow.requested.isEmpty, !ripWindowReconcileQueued else { return }
        ripWindowReconcileQueued = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.ripWindowReconcileQueued = false
            self.reconcileRipWindow()
        }
    }

    /// The session is ending (stop / replaced by a fresh `play`): cancel everything it queued
    /// except the row that was sounding.
    func endRipWindowSession(reason: String) {
        let playing: Set<String> = index < queue.count ? [queue[index].id, queue[index].resolveId] : []
        cancelRipIds(ripWindow.endSession(playing: playing), reason: reason)
    }

    private func cancelRipIds(_ ids: [String], reason: String) {
        // Belt and braces: a user surface may have asked for the same song since we tracked it.
        let ids = ids.filter { !rips.isUserRequestedRip($0) }
        guard !ids.isEmpty else { return }
        DiagLog.shared.log("rip", "rip window cancel n=\(ids.count) reason=\(reason) ids=\(ids.joined(separator: ","))")
        if let cancelPlaybackRips {
            cancelPlaybackRips(ids)
        } else {
            let rips = self.rips
            Task { await rips.cancelCollection(ids) }
        }
    }

    // MARK: Audible time

    func resetTrackAudible() {
        trackAudibleSeconds = 0
        lastAudibleSample = Date()
    }

    /// Whether the CURRENT track is producing audio right now (by whichever backend owns it).
    /// Apple Music counts only once MusicKit has REPORTED playing — its `isPlaying` is set the
    /// moment `play()` is accepted, which a stream that never starts would otherwise count.
    private func currentTrackAudible() -> Bool {
        guard !isHeldForResume else { return false }
        if mixEngaged, let dsp { return dsp.isPlaying }
        if coordinator.activeBackend == .appleMusic {
            return coordinator.appleMusic.isPlaying && coordinator.appleMusic.audioConfirmed
        }
        if coordinator.activeBackend == .youtube { return coordinator.youtube?.isPlaying ?? false }
        return player.isPlaying && player.hasLoadedItem
    }

    /// One session-ticker sample: accumulate audible time; once the track has really played,
    /// the run is not a cascade (reset + clear any stale notice) and, past `heardSeconds`, its
    /// rip is exempt from window cancellation (it is a song the listener heard).
    func sampleAudible() {
        let now = Date()
        let dt = lastAudibleSample.map { now.timeIntervalSince($0) } ?? 0
        lastAudibleSample = now
        guard currentTrackAudible() else { return }
        addAudibleSeconds(min(max(0, dt), 5))
    }

    /// Test seam + the ticker's sink.
    func addAudibleSeconds(_ seconds: Double) {
        let before = trackAudibleSeconds
        trackAudibleSeconds += seconds
        if before < AutoAdvanceCascadeBreaker.minAudibleSeconds,
           trackAudibleSeconds >= AutoAdvanceCascadeBreaker.minAudibleSeconds {
            cascade.reset()
            if !pausedByCascade { playbackNotice = nil }
        }
        if before < PlaybackRipWindow.heardSeconds, trackAudibleSeconds >= PlaybackRipWindow.heardSeconds,
           isRunning, index < queue.count {
            ripWindow.keep([queue[index].id, queue[index].resolveId])
        }
    }

    // MARK: Remote session seams (SharePlay Listen Together / Backseat)

    /// WHY the current row changed (or restarted). A Remote session SPEAKER reads this so only
    /// the listener's own transport becomes a session command — a stall hop, a dead-source /
    /// cascade skip, an unplayable-here skip, or the end of a (possibly shorter) local copy
    /// must never move the set for everyone, and the session's own applies never echo back.
    enum TransitionCause: String, Equatable, Sendable {
        /// The listener: ⏭/⏮, a jump, play-now, a fresh set, an adopted row ▶.
        case user
        /// The track played to its end here (advance, repeat-one / repeat-count restart).
        case naturalEnd
        /// The sequencer moved on by itself after a start attempt (dead source, never started,
        /// start-stall escalation).
        case autoSkip
        /// A stalled resolve hopped to an on-device row (the stalled row deferred behind it).
        case stallHop
        /// A row this device can't play at all was skipped (device mode, unresolvable).
        case unplayable
        /// Applied BY a Remote session (`applyingRemote`) — never the listener's intent.
        case remote
    }


    private func noteTransition(_ cause: TransitionCause) {
        let c: TransitionCause = remoteApplyDepth > 0 ? .remote : cause
        // The row the transition lands on (the index has already moved). Not for a set that ended in place.
        // A Next past the last row under Repeat-all lands on the top row (`advanceToNext` wraps after this).
        // The wrap target is row 0 only when nothing reshuffles it and row 0 can start (Black-only may refuse it).
        let wraps = effectiveRepeatMode == .all && !queue.isEmpty && !shuffleEnabled && rowPlayable(0)
        let landing: Int? = index < queue.count ? index : (wraps ? 0 : nil)
        let next: Item? = landing.map { queue[$0] }
        let to: Item? = next?.id == perf.openBaseSongId ? nil : next
        let facts = to.flatMap { djFacts($0) }
        switch c {
        case .user, .remote:   // a Remote advance is the listener's skip
            performanceClose(.skipped, transition: .skip, toSongId: to?.resolveId, toBpm: facts?.bpm, toCamelot: facts?.camelot)
        case .naturalEnd:
            performanceClose(.ended, transition: .natural, toSongId: to?.resolveId, toBpm: facts?.bpm, toCamelot: facts?.camelot)
        default: performanceClose(.skipped, transition: nil)
        }
        transitionSeq &+= 1
        lastTransitionCause = c
        if c == .user { lastUserTransitionSeq = transitionSeq }
        // Another song, or this one again: a ⏭ pressed before it is spent.
        djOwedListenerPaused = false
        dsp?.djForgetInterruption()
        djSkipPending = nil
        djSkipOwed = nil
    }

    /// Run `body` as a Remote-session APPLY: transitions inside it are tagged `.remote`, ▶/⏸
    /// inside it are not listener intent, and the controller gate is bypassed.
    @discardableResult
    func applyingRemote<T>(_ body: () -> T) -> T {
        remoteApplyDepth += 1
        defer { remoteApplyDepth -= 1 }
        return body()
    }

    /// The listener pressed ▶ (`playing: true`) or ⏸ — recorded for the Remote session.
    func noteListenerPlayIntent(_ playing: Bool) {
        guard remoteApplyDepth == 0 else { return }
        djOwedListenerPaused = !playing
        noteListenerActedForRoute()
        userPlayIntentSeq &+= 1
        listenerActionSeq &+= 1
        lastUserPlayIntent = playing
        pausedOnTransitionSeq = playing ? nil : transitionSeq
        // ⏸ during a stalled resolve: the stall hop must not fire later and start a new row.
        if !playing { resolveStallTask?.cancel(); resolveStallTask = nil }
        // A start now sets listener intent up front, so a ⏸ while nothing sounds yet (the engine
        // has no item to pause) must clear it — the dead-air meter abandons on that, not on us.
        if !playing { player.noteListenerIntent(false) }
    }

    /// A local transport a Remote-session CONTROLLER (Backseat remote) refuses and forwards to
    /// the session instead of sounding here.
    enum RemoteRedirect: Equatable {
        case playPause
        case setPlaying(Bool)
        case skipNext
        case skipPrevious
        case play([Item], startIndex: Int)
        case playNow(Item)
        case jump(UUID)
        case playUpcomingNow(UUID)
        /// An internal (re)start of the current row (cascade retry, stray-MusicKit reclaim):
        /// refused while a controller, never forwarded.
        case localStart
    }


    /// True ⇒ `request` went to the Remote session; the caller must not touch local audio.
    func redirectedToRemote(_ request: RemoteRedirect) -> Bool {
        guard remoteApplyDepth == 0, let gate = remoteControllerGate, gate(request) else { return false }
        DiagLog.shared.log("remote", "local transport → session (this device is a controller)")
        return true
    }

    /// The listener's ▶/⏸/⏯ from the panel / widget: forwarded to the Remote session when this
    /// device is a controller (true = handled), else recorded as listener intent (false).
    func routeListenerPlayPause(_ request: RemoteRedirect = .playPause) -> Bool {
        if redirectedToRemote(request) { return true }
        if djSkipOwed != nil {
            var wantsPlay = !(isRunning && isAudiblyPlaying)
            if case .setPlaying(let on) = request { wantsPlay = on }
            if wantsPlay, djOwedRowIsCurrent {
                noteListenerPlayIntent(true)
                djPayOwedSkip(mix: false)
                return true
            }
        }
        noteSingleListenerIntent(request)
        // Blind hold (switch on, list loading or the row ruled out): a ▶ from any surface (lock screen,
        // CarPlay, headphones) re-enters the start guard. It re-holds if still blind; never sounds blind.
        if blindHeld, isRunning {
            var wantsPlay = true
            if case .setPlaying(let on) = request { wantsPlay = on }
            if wantsPlay {
                blindPlayRequested = true
                blindHeld = false
                startPlayCurrent(fresh: false)   // the start guard re-holds if still blind
                return true
            }
        }
        switch request {
        case .setPlaying(let on): noteListenerPlayIntent(on)
        default: noteListenerPlayIntent(!(isRunning && isAudiblyPlaying))
        }
        return false
    }

    /// The listener's play/pause while a single is set: a pause is remembered (a stray MusicKit play can't resume it),
    /// and a pause while the single still loads makes it arrive silent.
    private func noteSingleListenerIntent(_ request: RemoteRedirect) {
        guard isSingleActive else { return }
        // While the single loads nothing is audible, so a toggle flips the listener's flag. Otherwise the audible state decides.
        var wantsPlay = singleLoading ? singleUserPaused : !isAudiblyPlaying
        if case .setPlaying(let on) = request { wantsPlay = on }
        singleUserPaused = !wantsPlay
        if !wantsPlay, singleLoading { singleHoldSilent = true }
        if wantsPlay { singleHoldSilent = false }   // ▶ after ⏸ during the load: the arrival is not held
    }

    /// A Remote session made this device a CONTROLLER: go silent and STAY silent. A start in
    /// flight is cancelled (a plain pause raced it: the pause was a no-op while nothing sounded
    /// yet, then the start landed audibly), whichever lane holds audio is paused, and the deck
    /// parks HELD at its position — so every later ▶ (panel, widget, lock screen, CarPlay) goes
    /// through `resumeFromHold` / the gate, i.e. to the session. Idempotent.
    func holdSilentForRemote() {
        guard isRunning else { return }
        if isSingleActive {
            // A single is not the set's row: silence it and keep it set; ▶ goes to resumeSingle (see resumeFromHold).
            cancelStartAndSilence(reason: "remote-controller")
            singleUserPaused = true
            return
        }
        if isHeldForResume, !isStartInFlight, !isAudiblyPlaying { return }
        let pos = isHeldForResume ? (pendingResumeMs ?? 0) : sessionPositionMs()
        cancelStartAndSilence(reason: "remote-controller")
        isHeldForResume = true
        heldByRemote = true
        pendingResumeMs = pos > 0 ? pos : nil
    }

    /// While HELD, move the resume point (a Remote session seeking a paused/held speaker).
    func setHeldResumePosition(ms: Int) {
        guard isHeldForResume else { return }
        #if DEBUG
        lastHeldResumeMsForTests = ms
        #endif
        pendingResumeMs = ms > 0 ? ms : nil
    }

    /// Cancel any start in flight and silence every lane (no notice, no cascade flag).
    private func cancelStartAndSilence(reason: String) {
        if isSingleActive, singleLoading { singleHoldSilent = true }   // a single still loading arrives silent
        playTask?.cancel(); playTask = nil
        startQueued = false
        playGeneration &+= 1                  // a resolve still in flight must not start audio now
        coordinator.supersedePendingPlay()
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        startStallTask?.cancel(); startStallTask = nil
        endStartWindow(reason: reason)
        DeadAirMeter.shared.transitionAbandoned(reason: reason)
        waitingForLive = false
        endMixEngagement()
        performancePause()   // shadow-DJ: settle the span at the position it stopped
        if coordinator.activeBackend == .appleMusic { coordinator.appleMusic.pausePlayback() }
        if coordinator.activeBackend == .youtube, coordinator.youtube?.isPlaying == true { coordinator.youtube?.togglePlayPause() }
        player.pause()
        player.noteListenerIntent(false)
    }

    /// Replace the first `count` upcoming rows with `items` in ONE queue mutation (rows after
    /// them are kept) — a Remote speaker re-syncs the session's window without truncating the
    /// rest of a long local set.
    func replaceUpcomingSegment(count: Int, with items: [Item]) {
        guard isRunning else { return }
        let items = keepSessionPlayable(items)
        let lo = min(index + 1, queue.count)
        let hi = min(queue.count, lo + max(0, count))
        queue.replaceSubrange(lo..<hi, with: items)
        persistSession()
    }

    // MARK: Cascade breaker

    /// The listener acted: whatever happened before is not a cascade any more.
    func noteUserTransport() {
        noteListenerActedForRoute()
        listenerActionSeq &+= 1
        cascade.reset()
        endStallEpisode(reason: "user")
        pausedByCascade = false
        playbackNotice = nil
    }

    /// Stop auto-advancing: hold the CURRENT row (the queue position is kept), silence it, and
    /// say why. ▶ retries this row (`startCurrent`); ⏭/⏮/jump move on as usual.
    func haltCascade() {
        let row = index < queue.count ? queue[index].id : "?"
        let backend = coordinator.activeBackend.map { "\($0)" } ?? "-"
        DiagLog.shared.log("playback", "cascade-stop song=\(row) index=\(index)/\(queue.count) quickAdvances=\(AutoAdvanceCascadeBreaker.limit) backend=\(backend) audible=\(Int(trackAudibleSeconds))s")
        playTask?.cancel(); playTask = nil
        startQueued = false                   // the cancelled start never runs `playCurrent`'s clear
        playGeneration &+= 1                  // a resolve still in flight must not start audio now
        resolveStallTask?.cancel(); resolveStallTask = nil
        liveBackstopTask?.cancel(); liveBackstopTask = nil
        startStallTask?.cancel(); startStallTask = nil
        endStartWindow(reason: "cascade-halt")
        DeadAirMeter.shared.transitionAbandoned(reason: "cascade-halt")
        waitingForLive = false
        performancePause()   // shadow-DJ: settle the span at the position it stopped
        if coordinator.activeBackend == .appleMusic { coordinator.appleMusic.pausePlayback() }
        if coordinator.activeBackend == .youtube, coordinator.youtube?.isPlaying == true { coordinator.youtube?.togglePlayPause() }
        player.pause()
        player.noteListenerIntent(false)      // halted: nothing may "keep playing" it until ▶
        pausedByCascade = true
        playbackNotice = coordinator.appleMusic.isReady ? Self.appleMusicInterruptedNotice
                                                         : Self.cascadeGenericNotice
        persistSession()
    }

    /// The Apple Music stream was interrupted from outside (not ended): the row holds, paused at
    /// the interruption point; ▶ resumes it (the provider re-queues + seeks). Tell the listener.
    func handleAppleMusicInterrupted() {
        guard isRunning, index < queue.count, coordinator.activeBackend == .appleMusic,
              let npId = coordinator.appleMusic.nowPlaying?.songId, queue[index].matches(npId) else { return }
        DiagLog.shared.log("playback", "hold: AM interrupted song=\(queue[index].id) index=\(index) — not advancing")
        playbackNotice = Self.appleMusicInterruptedNotice
        persistSession()
    }
}
