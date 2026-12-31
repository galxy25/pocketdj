import Foundation

/// Collection download pipeline for the Mix tab (auto AND manual mixes): when the user picks a
/// COLLECTION to mix, pull its tracks onto the device asynchronously so the decks (which load
/// ONLY on-disk burned files — `MixResolver.isLoadable`) see more of the collection over time.
///
/// ORCHESTRATION ONLY — this type composes the EXISTING primitives and invents no downloader:
///   • `BurnStore.burn` is the download+persist funnel (in-process serial loop on macOS, background
///     `TransferCoordinator` URLSession tasks on iOS/iPadOS) with its own idempotency/freshness;
///   • `RipsStore.ripCollection` + the public manifest poll (the `CollectionRipBurnController`
///     cadence) turn not-yet-ripped songs into burnable ones as the server completes them;
///   • completion/byte telemetry rides two ADDITIVE hooks: `BurnStore.onAnyBurnFinalized` (a file
///     landed via the background path) and `TransferCoordinator.onBytes` (throttled chunk deltas).
///
/// The published surface drives the Mix screen's bottom progress bar: "N of M downloaded", an ETA
/// over the REMAINING manifest-ready tracks (assumed 256 kbps MP3 ⇒ 32 KB per playback-second,
/// divided by a 30 s rolling window of OBSERVED download throughput), and a separate "K ripping"
/// count — server rips are real-time capture, so a byte ETA over them would lie.
///
/// STREAMING MODE: the mix's queue is built from every RIPPED track (downloaded or not — a deck
/// streams what isn't on disk, `MixEngine.loadStreaming`), so a shuffle is a true shuffle of the
/// whole union from the first second. This lane then fetches in PLAY ORDER (`nextBurnId` reads
/// `MixEngine.autoUpcomingSongIds`), never burns a song a deck is already streaming (the stream IS
/// its download — adoption lands it via `onAnyBurnFinalized`), and counts streamed bytes in the
/// ETA window. Songs that still need a server rip become eligible when the manifest flips them;
/// a shuffled mix scatters them into the upcoming queue instead of stacking them at the end.
///
/// GRACEFUL DEGRADATION: the mix starts over whatever is loadable; each new arrival joins a
/// RUNNING auto-mix of this collection via the existing `autoQueueInsert`, or, when the auto-mix
/// already ended exhausted (`MixEngine.autoEndedExhausted`), the mix is re-armed with the late
/// arrivals. It never waits for the whole collection.
///
/// App-scoped (created in `PocketDJApp` next to `MixEngine`, injected via environment): a mix
/// survives leaving the Mix tab, so its download run must too. Nothing here is persisted —
/// re-selecting the collection re-seeds from what's on disk (`begin` IS resume) and
/// `BurnStore.burn`'s freshness check skips finished files, so a relaunch loses nothing.
@MainActor @Observable
final class CollectionMixDownloader {

    // MARK: Published state (the progress bar reads exactly this)

    /// A download run is in flight (drives the bar's visibility together with the counts).
    private(set) var isActive = false
    /// The collection being downloaded (nil ⇒ idle).
    /// The active run's crates. One entry for every surface but the two-deck remote Mix
    /// (CarPlay/TV deck A + B), whose run tracks the UNION of both crates' tracks — the
    /// downloader has ONE burn lane and one progress bar regardless of how many crates feed it.
    private(set) var sources: [MixSource] = []
    /// Compat readout: the first (or only) crate of the active run.
    var source: MixSource? { sources.first }
    /// M — downloadable tracks in the collection (studio/profile items never download).
    private(set) var totalCount = 0
    /// N — tracks whose burned file is on disk.
    private(set) var downloadedCount = 0
    /// Tracks not yet in the rip manifest (server-side real-time capture; excluded from the ETA).
    private(set) var rippingCount = 0
    /// Estimated seconds until the remaining MANIFEST-READY tracks are downloaded; nil until the
    /// throughput window has at least one sample (the bar shows "—").
    private(set) var etaSeconds: Double?
    /// The downloaded subset, published progressively (the eligibility set).
    private(set) var downloadedIds: Set<String> = []
    /// Non-nil exactly when this run's crates DECLARED more members than resolved (declared >
    /// `totalCount`) — the partial-catalog signature (an enabled source unsynced/still loading
    /// on THIS device), never a collection that genuinely has fewer resolvable tracks — and never
    /// cross-crate duplicates (see `effectiveDeclared`). Computed at `begin()` alongside the
    /// declared=/catalog= diagnostics line and RE-computed by `catalogDidChange()` on every
    /// catalog assign, which also folds late-resolving members into the run. Drives the UI
    /// surfaces' shortfall line (`shortfallCaption`).
    private(set) var catalogShortfall: (declared: Int, total: Int)?
    /// The shortfall was observed while the catalog was still LOADING (the honest "catalog
    /// still loading" copy); false ⇒ the catalog finished and those members are genuinely not
    /// in this device's catalog (missing/disabled source) — different copy, same number.
    private(set) var catalogStillLoading = false

    /// Why the rip/burn lanes can't make progress, or nil when they can. The "K ripping" count
    /// alone was a lie in the 2026-10-30 iPad session: every `/rip-collection` + presign 401'd
    /// (the device had no token) yet the bar sat on "4 ripping" forever. Surfaces read this to
    /// say what is actually wrong; the lanes keep retrying on a backoff underneath.
    enum LaneIssue: Equatable {
        /// 401/403 — this device's import-server token is missing or wrong.
        case tokenRejected
        /// Songs need a rip but no import server is configured on this device.
        case noServer
        /// The server refused the rip batch with a non-auth status (5xx, …); retrying.
        case ripServerRefused(Int)
        /// The batch was accepted but nothing flipped ready for the stall window; re-requested.
        case ripsStalled
    }
    /// The lane issue the rip lane last OBSERVED (auth rejection is read live — see `laneIssue`).
    private(set) var observedLaneIssue: LaneIssue?
    /// The live lane issue: a rejected token (read live off `RipsStore`, so a credsync heal or a
    /// re-typed token clears it instantly) outranks whatever the rip lane last saw.
    var laneIssue: LaneIssue? {
        guard isActive else { return nil }
        if rips.isAuthRejected { return .tokenRejected }
        return observedLaneIssue
    }

    /// Honest bar copy for the rip-pending count (pure, unit-tested): "· 4 ripping" only when
    /// the server actually has them; otherwise what is really in the way.
    nonisolated static func rippingLabel(count: Int, issue: LaneIssue?) -> String? {
        guard count > 0 else {
            return issue == .tokenRejected ? "· import server rejected this device’s token" : nil
        }
        switch issue {
        case .tokenRejected?:           return "· \(count) can’t rip — import server rejected this device’s token"
        case .noServer?:                return "· \(count) need an import server to rip"
        case .ripServerRefused(let c)?:
            return c == RipsStore.transportFailureStatus
                ? "· \(count) waiting — can’t reach the import server, retrying"
                : "· \(count) waiting — import server error \(c), retrying"
        case .ripsStalled?:             return "· \(count) ripping (stalled — re-requested)"
        case nil:                       return "· \(count) ripping"
        }
    }

    /// Honest shortfall copy (pure): "still loading" only while the catalog actually is.
    nonisolated static func shortfallCaption(declared: Int, total: Int, stillLoading: Bool) -> String {
        stillLoading
            ? "Only \(total) of \(declared) songs available on this device — catalog still loading"
            : "\(declared - total) of \(declared) crate songs aren’t in this device’s catalog — a source may be missing or disabled"
    }

    // MARK: Tunables (test-dialable, mirroring CollectionRipBurnController)

    static var ripPollIntervalMs = 4500
    static var ripPollMaxTicks = 1600     // ~2 h at 4.5 s/tick — never polls forever
    static var idleWaitMs = 500           // burn-lane wait while a user burn owns the store
    /// Rip-lane watchdog: an ACCEPTED batch with no manifest flip for this many poll ticks is
    /// stalled (~10 min at 4.5 s — one real-time capture is ~4 min, so this is several songs'
    /// worth of silence) → re-POST the still-pending ids (the server dedupes: manifest skip +
    /// inflight join, so a re-request of a healthy job is a no-op) and say so.
    static var ripStallTicks = 133
    /// Refused-batch retry backoff, in poll ticks: base · 2^(attempt-1), capped (~5 min).
    static var ripRetryBaseTicks = 2
    static var ripRetryMaxTicks = 67
    nonisolated static func ripRetryDelayTicks(attempt: Int, base: Int, cap: Int) -> Int {
        let a = max(1, min(attempt, 16))
        return min(cap, base << (a - 1))
    }

    /// 256 kbps MP3 ⇒ 32 KB of file per second of playback (the spec's bytes ≈ seconds × 32 KB).
    nonisolated static let bytesPerPlaybackSecond: Double = 32_768
    nonisolated static let fallbackTrackSeconds: Double = 180
    private static let fallbackDurationMs = 180_000

    // MARK: Rolling throughput window (pure — unit-testable with a scripted clock)

    /// 30-second rolling window of observed client download throughput: bytes landed per wall
    /// second, sampled as chunks (iOS `onBytes`) and files (both paths) complete.
    struct ThroughputWindow {
        nonisolated static let span: TimeInterval = 30
        private(set) var samples: [(t: TimeInterval, bytes: Int64)] = []

        mutating func add(bytes: Int64, at t: TimeInterval) {
            samples.append((t: t, bytes: bytes))
            prune(at: t)
        }
        private mutating func prune(at t: TimeInterval) {
            samples.removeAll { $0.t < t - Self.span }
        }
        /// Σ window bytes / actual elapsed span (capped at the window, floored at 1 s so a burst
        /// in the first instant doesn't claim infinite throughput). nil until a sample lands.
        mutating func bytesPerSecond(at t: TimeInterval) -> Double? {
            prune(at: t)
            guard let oldest = samples.first?.t else { return nil }
            let span = max(min(t - oldest, Self.span), 1.0)
            let total = samples.reduce(Int64(0)) { $0 + $1.bytes }
            return Double(total) / span
        }
    }

    /// remaining playback-seconds → ETA seconds at the observed throughput. nil without a sample.
    nonisolated static func etaSeconds(remainingPlaybackSeconds: Double,
                                       bytesPerSecond: Double?) -> Double? {
        guard let bps = bytesPerSecond else { return nil }
        return remainingPlaybackSeconds * bytesPerPlaybackSecond / max(bps, 1)
    }

    /// The progress bar's ETA text: "3m 20s" / "45s", or "—" while the throughput window has no
    /// sample yet (nil). Pure so the bar's exact wording is unit-testable without a view.
    nonisolated static func etaLabel(_ seconds: Double?) -> String {
        guard let s = seconds, s.isFinite, s >= 0 else { return "—" }
        let t = Int(s.rounded())
        return t >= 60 ? "\(t / 60)m \(t % 60)s" : "\(t)s"
    }

    // MARK: Dependencies

    private let engine: MixEngine
    private let burns: BurnStore
    private let rips: RipsStore
    private let transfers: TransferCoordinator?

    /// Catalog/resolver seams, closure-injected like `MixEngine.studioResolve` (the app wires the
    /// real `CollectionsStore`/`MixResolver`; tests script them):
    /// the collection's downloadable song ids (rip funnel order — `CollectionsStore.ripIds`)…
    @ObservationIgnored var resolveRipIds: (@MainActor (MixSource) -> [String])?
    /// …the collection's currently LOADABLE tracks (`MixResolver.loadables(for:)`)…
    @ObservationIgnored var resolveLoadables: (@MainActor (MixSource) -> [MixLoadable])?
    /// A source's display (crate) name — provenance for queue rows appended by the
    /// progressive-eligibility pass. Wired at app init next to `resolveLoadables`.
    @ObservationIgnored var resolveSourceName: (@MainActor (MixSource) -> String?)?
    /// A source's DECLARED (pre-catalog) member count and the device's total catalog size —
    /// diagnostics only (`begin`'s log), so a field "total=1 from two crates" line names its
    /// cause: crate empty vs. catalog partial (unsynced source / purged tvOS cache). Wired at
    /// app init; nil in tests (the line simply omits the extra fields).
    @ObservationIgnored var declaredMemberCount: (@MainActor (MixSource) -> Int)?
    @ObservationIgnored var catalogSongCount: (@MainActor () -> Int)?
    /// The device catalog is still loading (AppModel.state != .loaded) — picks the shortfall copy.
    @ObservationIgnored var catalogIsLoading: (@MainActor () -> Bool)?
    /// Another audio owner (Now Playing's sequencer) is running. A BACKGROUND event — a landing,
    /// a catalog re-resolve — must never start a mix over it (the one-audio-owner rule).
    @ObservationIgnored var otherAudioActive: (@MainActor () -> Bool)?
    /// …a song's catalog length in seconds (ETA input; manifest `durationMs` is the fallback)…
    @ObservationIgnored var songLengthSeconds: (@MainActor (String) -> Double?)?
    /// …and a song's display title/artist for `BurnStore.burn`'s item tuple.
    @ObservationIgnored var songTitleArtist: (@MainActor (String) -> (title: String, artist: String))?
    /// Injectable clock (tests script the rolling window).
    @ObservationIgnored var now: () -> TimeInterval = { Date().timeIntervalSince1970 }

    init(engine: MixEngine, burns: BurnStore, rips: RipsStore, transfers: TransferCoordinator?) {
        self.engine = engine
        self.burns = burns
        self.rips = rips
        self.transfers = transfers
    }

    // MARK: Run internals

    @ObservationIgnored private var orderedIds: [String] = []
    @ObservationIgnored private var trackedIds: Set<String> = []
    @ObservationIgnored private var window = ThroughputWindow()
    /// Serial burn lane (collection order, front-first so early tracks land first). The rip poll
    /// appends ids as their manifest entries flip ready.
    @ObservationIgnored private var burnQueue: [String] = []
    @ObservationIgnored private var driveTask: Task<Void, Never>?
    /// Bumped per drive/rip-lane task start: an exiting task only clears its OWN handle, so a
    /// cancelled-then-restarted run can't have its new task's handle nilled by the old one
    /// (which would let the next `driveTask == nil` check start a SECOND burn loop).
    @ObservationIgnored private var driveGeneration = 0
    @ObservationIgnored private var ripGeneration = 0
    /// Max continuous time the burn lane parks on a rejected token before ending (it's cheap —
    /// no network — but never unbounded). Test-dialable.
    static var authParkMaxMs = 2 * 60 * 60 * 1000
    @ObservationIgnored private var ripPollTask: Task<Void, Never>?
    /// Ids the rip lane is still waiting on (instance state so a catalog re-resolution can feed
    /// newly-resolved rip-needing songs into a RUNNING lane).
    @ObservationIgnored private var ripPending: Set<String> = []
    /// A (re)POST of `ripPending` is due on the lane's next tick (new ids merged in).
    @ObservationIgnored private var ripRequestDue = false

    // Auto-mix continuation bookkeeping (armed by `noteAutoStarted`).
    @ObservationIgnored private var autoArmed = false
    /// The user pressed ▶/🔀 on a collection with NOTHING downloaded yet, so the engine's
    /// empty-queue guard meant no mix ever started. The FIRST landing starts it (the zero-start
    /// twin of the `autoEndedExhausted` pickup — "never stalls waiting for the whole collection").
    @ObservationIgnored private var autoStartPending = false
    /// `engine.deckGestureGeneration` at arm time: the zero-start pickup only fires while it is
    /// unmoved — any manual deck load/play after ▶ means the DJ took the decks by hand, and a
    /// background landing must never seize them (the exhausted pickup's twin guard lives in the
    /// engine: manual load/play clears `autoEndedExhausted`).
    @ObservationIgnored private var armGestureGeneration = 0
    /// Count of burn attempts that produced no file this run (field-telemetry cap counter).
    @ObservationIgnored private var burnMisses = 0
    /// One-shot: the drive loop's end-of-run second sweep over missed (state=error) tracks.
    @ObservationIgnored private var retriedMisses = false
    @ObservationIgnored private var initialAutoIds: Set<String> = []
    @ObservationIgnored private var appendedIds: Set<String> = []
    @ObservationIgnored private var autoLead: Double = 15
    @ObservationIgnored private var autoFade: Double = 3
    @ObservationIgnored private var autoLabel: String?
    /// The armed mix was started shuffled: late arrivals scatter (`.random`) rather than append.
    @ObservationIgnored private var autoShuffled = false

    // MARK: Begin / resume

    /// Start (or resume) downloading `source`'s tracks. Idempotent per source: calling again while
    /// the same source is active is a no-op; after a cancel/finish it re-seeds from disk (that IS
    /// the resume path — `BurnStore.burn` skips fresh files, background tasks reconcile at launch).
    /// A DIFFERENT source cancels the old run first (collection switch).
    func begin(source: MixSource) { begin(sources: [source]) }

    /// The multi-crate variant (two-deck remote Mix). Idempotent per source SET; a different
    /// set cancels the old run first. A song in more than one crate is tracked once.
    func begin(sources newSources: [MixSource]) {
        if isActive, self.sources == newSources { return }
        if isActive { cancel() }

        // Studio (`smp_`/`lp_`/`ptn_`/`tk_`) and profile (`pdj_`) items never download — they are
        // device-local by construction. Mirrors the ripIds funnel's own fences. Cross-crate
        // duplicates collapse to their first appearance.
        let resolved = resolveDownloadable(newSources)
        let ids = resolved.ids
        self.sources = newSources
        burnMisses = 0
        retriedMisses = false
        orderedIds = ids
        trackedIds = Set(ids)
        totalCount = ids.count
        window = ThroughputWindow()
        etaSeconds = nil

        // ONE seed pass over the memoized resolver (never rescan on ticks — BurnStore hot-path
        // lesson): what's already on disk is downloaded; the remainder partitions into the burn
        // lane (manifest-ready) and the rip lane (needs the server's real-time capture).
        downloadedIds = Set(ids.filter { burns.localURL(forSong: $0) != nil })
        // The Mix download lane is an EXPLICIT Mix action: songs it counts as already downloaded
        // never reach `burn(...)` (which pins), so a buffered copy is pinned right here.
        burns.pin(songIds: downloadedIds, reason: "mix-download")
        downloadedCount = downloadedIds.count
        let remainder = ids.filter { !downloadedIds.contains($0) }
        burnQueue = remainder.filter { rips.cachedURL($0) != nil }
        let needsRip = remainder.filter { rips.cachedURL($0) == nil }
        rippingCount = needsRip.count
        observedLaneIssue = nil
        ripPending = []
        ripRequestDue = false

        // Field diagnosability (Levi's live TV stall, "0 of 391" with no evidence trail): the
        // partition IS the diagnosis — cached-on-disk vs burn-lane vs rip-lane, plus whether the
        // manifest had even loaded. Telemetry-gated like every routine line.
        // A crate that DECLARES members but RESOLVES to far fewer is the partial-catalog
        // signature (device tvos-8E34293E: two multi-song crates → total=1 because the TV's
        // catalog didn't have their source loaded — NOT an empty crate). Log both so the field
        // line is self-diagnosing instead of an investigation.
        let declared = effectiveDeclared(sources: newSources, resolved: resolved)
        // Levi's "ship everything" call on tonight's TV field work: a shortfall is INFORMATION,
        // not silence — declared > total means real crate members got dropped for a catalog
        // reason (device mid-load / source still syncing), not legitimate filtering, so publish
        // it for the UI surfaces below `guard` to render even when nothing ends up downloadable
        // this run (e.g. the resolvable subset is already fully on disk).
        updateShortfall(declared: declared)
        DiagLog.shared.telemetry(
            "mixdl", "begin sources=\(newSources.count) total=\(totalCount) onDisk=\(downloadedCount)"
            + " burnQ=\(burnQueue.count) needsRip=\(needsRip.count) manifest=\(rips.manifest.count)"
            + (declared.map { " declared=\($0)" } ?? "")
            + (catalogSongCount.map { " catalog=\($0())" } ?? ""))
        if let declared, declared > 0, totalCount < declared {
            DiagLog.shared.log("warn",
                "mixdl \(declared - totalCount)/\(declared) crate members unresolved (cross-crate dupes excluded) — partial catalog"
                + " (catalogLoading=\(catalogStillLoading); re-resolves on the next catalog assign)")
        }
        guard totalCount > 0, !remainder.isEmpty else {
            isActive = false        // nothing to do — everything is already on disk
            return
        }
        isActive = true
        installHooks()
        if !needsRip.isEmpty { startRipLane(needsRip) }
        startDrive()
    }

    private func startDrive() {
        driveGeneration &+= 1
        let gen = driveGeneration
        driveTask = Task { [weak self] in await self?.drive(generation: gen) }
    }

    /// Resolve `sources` to their downloadable ids: per-source lists (studio/profile fenced) and
    /// the cross-crate UNION in first-appearance order.
    private func resolveDownloadable(_ sources: [MixSource]) -> (ids: [String], perSourceCount: Int) {
        var seen = Set<String>()
        var ids: [String] = []
        var perSource = 0
        for src in sources {
            var own = Set<String>()
            for id in resolveRipIds?(src) ?? []
            where !StudioFactory.isStudioId(id) && !ProfileSourceStore.isProfileSongId(id) && own.insert(id).inserted {
                perSource += 1
                if seen.insert(id).inserted { ids.append(id) }
            }
        }
        return (ids, perSource)
    }

    /// The crates' declared member count, CORRECTED for cross-crate overlap. The raw per-crate
    /// sum double-counts a song that lives in both crates, while `totalCount` is the deduped
    /// union — so two overlapping, fully-resolved crates read as a "partial catalog". That was
    /// the 2026-10-30 iPad report verbatim: After Midnight (279) + Moon Walk (139) share 14
    /// songs → "14/418 crate members unresolved — partial catalog" / "Only 404 of 418 songs
    /// available on this device — catalog still loading" with EVERY member resolved. The
    /// overlap is exactly Σ per-source resolved − |union|; subtracting it leaves only members
    /// that genuinely failed to resolve.
    private func effectiveDeclared(sources: [MixSource],
                                   resolved: (ids: [String], perSourceCount: Int)) -> Int? {
        guard let f = declaredMemberCount else { return nil }
        let raw = sources.reduce(0) { $0 + f($1) }
        let overlap = max(0, resolved.perSourceCount - resolved.ids.count)
        return max(0, raw - overlap)
    }

    private func updateShortfall(declared: Int?) {
        catalogShortfall = declared.flatMap { $0 > totalCount ? (declared: $0, total: totalCount) : nil }
        catalogStillLoading = catalogShortfall != nil && (catalogIsLoading?() ?? false)
    }

    // MARK: Catalog re-resolution (auto-recover members that resolved late)

    /// The device catalog was (re)assigned — wired to `AppModel.onCatalogAssigned`. A run that
    /// started while the catalog was partial (cache seed, a source still syncing) re-resolves
    /// its crates and folds every newly-resolved member in: on-disk → downloaded, ripped →
    /// burn lane (and straight into a running auto-mix — it can stream now), un-ripped → the rip
    /// lane. Before this the shortfall was "a start-time snapshot … never hot-updated": the
    /// missing songs stayed missing until the user re-picked the crates.
    func catalogDidChange() {
        guard !sources.isEmpty else { return }
        let resolved = resolveDownloadable(sources)
        let fresh = resolved.ids.filter { !trackedIds.contains($0) }
        let declared = effectiveDeclared(sources: sources, resolved: resolved)
        guard !fresh.isEmpty else {
            if let had = catalogShortfall {
                // The catalog may have finished loading (copy flips from "still loading" to
                // "not in this device's catalog") even though no member moved.
                updateShortfall(declared: declared)
                if catalogShortfall == nil {
                    DiagLog.shared.log("mixdl", "catalog caught up — shortfall \(had.declared - had.total) cleared")
                }
            }
            return
        }
        DiagLog.shared.log("mixdl", "catalog re-resolve: +\(fresh.count) member(s) now in the catalog (total \(totalCount) → \(totalCount + fresh.count))")
        if !isActive {
            // The run had finished (everything resolvable was on disk) or never had work. Only
            // re-seed when OUR auto-mix is still RUNNING (late members then feed it). A finished
            // or exhausted mix is never revived by a catalog event — that could start Auto-DJ
            // hours later over Now Playing; the next ▶ picks the late members up instead.
            guard autoArmed, engine.autoMixing, engine.autoSourceLabel == autoLabel else {
                updateShortfall(declared: declared)
                return
            }
            let srcs = sources
            sources = []
            begin(sources: srcs)
            continueAutoMixIfArmed(allowRestart: false)
            return
        }
        orderedIds.append(contentsOf: fresh)
        trackedIds.formUnion(fresh)
        totalCount = orderedIds.count
        var newRips: [String] = []
        for id in fresh {
            if burns.localURL(forSong: id) != nil {
                downloadedIds.insert(id)
                burns.pin(songIds: [id], reason: "mix-download")   // explicit, already on disk
            } else if rips.cachedURL(id) != nil {
                burnQueue.append(id)
            } else {
                newRips.append(id)
            }
        }
        downloadedCount = downloadedIds.count
        updateShortfall(declared: declared)
        if !newRips.isEmpty { startRipLane(newRips) }
        if driveTask == nil { startDrive() }
        recomputeETA()
        continueAutoMixIfArmed(allowRestart: false)
    }

    /// Called when an auto-mix over this downloader's collection starts: seeds the append-dedupe
    /// sets (the queue already contains `initialIds`) and captures the mix parameters a later
    /// exhaustion re-arm must reuse. The engine API stays untouched — dedupe lives here.
    func noteAutoStarted(initialIds: Set<String>, lead: Double, fade: Double, label: String?,
                         shuffled: Bool = false) {
        autoArmed = true
        autoShuffled = shuffled
        initialAutoIds = initialIds
        appendedIds = []
        autoLead = lead
        autoFade = fade
        autoLabel = label
        // ▶ on a collection with nothing downloaded yet: the engine's empty-queue guard means no
        // mix started — arm the FIRST landing to start it (the zero-start exhaustion twin).
        autoStartPending = initialIds.isEmpty && !engine.autoMixing
        armGestureGeneration = engine.deckGestureGeneration
    }

    // MARK: Cancel / leave

    /// Tear the run down (mirrors `CollectionRipBurnController.stop`): cancel the drive + poll
    /// tasks, stop the burn loop AND its in-flight background tasks, cancel the server-side jobs
    /// still queued for rip, and clear the published bar state. NEVER touches the engine — a
    /// running mix keeps playing whatever it already has.
    func cancel() {
        driveTask?.cancel(); driveTask = nil
        ripPollTask?.cancel(); ripPollTask = nil
        let pending = orderedIds.filter { !downloadedIds.contains($0) }
        if !pending.isEmpty {
            burns.requestStop()                       // stops the loop + in-flight background tasks
            transfers?.cancelAll(songIds: pending)
            engine.streamer?.cancel(songIds: pending) // streams no deck is playing
            let stillRipping = pending.filter { rips.cachedURL($0) == nil }
            if !stillRipping.isEmpty {
                let rips = self.rips
                Task { await rips.cancelCollection(stillRipping) }
            }
        }
        removeHooks()
        // A cancelled run must never surprise-start (or keep feeding) a mix later: kill the WHOLE
        // continuation arm, not just the pending zero-start — otherwise tab-leave-cancel followed
        // by re-picking the same collection restarts the old mix on a landing with no ▶ pressed.
        autoStartPending = false
        autoArmed = false
        initialAutoIds = []
        appendedIds = []
        autoLabel = nil
        autoShuffled = false
        isActive = false
        sources = []
        totalCount = 0
        downloadedCount = 0
        rippingCount = 0
        etaSeconds = nil
        downloadedIds = []
        catalogShortfall = nil
        catalogStillLoading = false
        observedLaneIssue = nil
        ripPending = []
        ripRequestDue = false
        orderedIds = []
        trackedIds = []
        burnQueue = []
        window = ThroughputWindow()
    }

    /// Mix-tab `.onDisappear` hook: cancel ONLY when no mix is running. A live mix (auto or
    /// manual decks) keeps its downloads feeding the queue across tab switches — this respects
    /// the tab's load-bearing no-teardown-on-disappear rule by touching only the downloader.
    func handleMixLeave(engineActive: Bool) {
        guard !engineActive else { return }
        cancel()
    }

    // MARK: Hooks (completion + byte telemetry)

    private func installHooks() {
        // File landed via the BACKGROUND path (`finalizeBurn` upserted the .ready item). Window
        // bytes for this path arrive via the chunk hook below — adding the whole file here too
        // would double-count throughput.
        burns.onAnyBurnFinalized = { [weak self] songId, _ in
            guard let self, self.isActive, self.trackedIds.contains(songId) else { return }
            self.noteDownloaded(songId)
        }
        // Chunk-level deltas (iOS, throttled ≥0.5 s per task in the coordinator) — a live ETA
        // between file completions.
        transfers?.onBytes = { [weak self] songId, delta in
            guard let self, self.isActive, self.trackedIds.contains(songId), delta > 0 else { return }
            self.window.add(bytes: delta, at: self.now())
            self.recomputeETA()
        }
        // Streamed bytes are download bytes (a completed stream is adopted as this run's burn).
        engine.streamer?.onBytes = { [weak self] songId, delta in
            guard let self, self.isActive, self.trackedIds.contains(songId), delta > 0 else { return }
            self.window.add(bytes: delta, at: self.now())
            self.recomputeETA()
        }
        // A stream that died (or was evicted for a newer one) hands the song back to the lane.
        engine.streamer?.onFailed = { [weak self] songId in
            guard let self, self.isActive, self.trackedIds.contains(songId),
                  !self.downloadedIds.contains(songId), !self.burnQueue.contains(songId),
                  self.rips.cachedURL(songId) != nil else { return }
            self.burnQueue.append(songId)
            if self.driveTask == nil { self.startDrive() }
        }
    }

    private func removeHooks() {
        burns.onAnyBurnFinalized = nil
        transfers?.onBytes = nil
        engine.streamer?.onBytes = nil
        engine.streamer?.onFailed = nil
    }

    // MARK: Drive (serial burn lane)

    private func drive(generation: Int) async {
        var parkedMs = 0
        while !Task.isCancelled {
            if !burnQueue.isEmpty, rips.authHoldoff {
                // Rejected token: every presign is a guaranteed 401 — park the lane instead of
                // burning 400 rejections in a row. `authHoldoff` lapses after the re-probe
                // window (one burn then probes) and clears at once on a token change.
                if parkedMs >= Self.authParkMaxMs {
                    DiagLog.shared.log("warn", "mixdl burn lane: token still rejected after \(parkedMs / 60_000) min — lane ended (\(burnQueue.count) queued)")
                    break
                }
                try? await RipsStore.sleep(ms: Self.idleWaitMs * 4)
                parkedMs += Self.idleWaitMs * 4
                continue
            }
            parkedMs = 0
            if let id = nextBurnId() {
                burnQueue.removeAll { $0 == id }
                await burnOne(id)
            } else if !burnQueue.isEmpty {
                // Everything left is streaming onto a deck right now — the stream IS the download
                // (adoption lands it; a failure hands it back via `onFailed`). Wait it out.
                try? await RipsStore.sleep(ms: Self.idleWaitMs)
            } else if ripPollTask != nil {
                // The rip lane is still flipping songs ready — idle-wait for it to feed the queue.
                try? await RipsStore.sleep(ms: Self.idleWaitMs)
            } else if !retriedMisses {
                // SECOND SWEEP: a presign-timeout victim stays state=error after its one serial
                // shot (TV field 2026-09-03: cold funnel paths ate the 12 s timeout while warm
                // retries flew). Re-run the misses once now that the lane is idle — structural
                // failures just error again and stand.
                retriedMisses = true
                let missed = orderedIds.filter { !downloadedIds.contains($0) && burns.items[$0]?.state == .error }
                if missed.isEmpty { break }
                DiagLog.shared.telemetry("mixdl", "re-queue \(missed.count) missed for a second sweep")
                burnQueue.append(contentsOf: missed)
            } else {
                break        // queue drained, no more rips coming, second sweep done
            }
        }
        if generation == driveGeneration { driveTask = nil }
    }

    /// The next song to fetch: the first one the running mix will PLAY (live slot onward), else
    /// collection order — skipping songs a deck is streaming (their stream is their download).
    private func nextBurnId() -> String? {
        let streamer = engine.streamer
        let queued = Set(burnQueue)
        for id in engine.autoUpcomingSongIds where queued.contains(id) && streamer?.isStreaming(id) != true {
            return id
        }
        return burnQueue.first { streamer?.isStreaming($0) != true }
    }

    private func burnOne(_ id: String) async {
        guard !downloadedIds.contains(id) else { return }
        // A USER-initiated collection burn owns the BurnStore serial loop (its `progress` +
        // `beginRun` counters assume ONE run) — wait for it rather than interleave.
        while burns.progress != nil {
            try? await RipsStore.sleep(ms: Self.idleWaitMs)
            if Task.isCancelled { return }
        }
        let meta = songTitleArtist?(id) ?? (title: id, artist: "")
        _ = await burns.burn([(id: id, title: meta.title, artist: meta.artist)], automatic: true)
        if Task.isCancelled { return }
        if burns.localURL(forSong: id) != nil {
            // IN-PROCESS completion (macOS / already-fresh): the await WAS the download — sample
            // the landed bytes. (Background path: localURL is still nil here; `finalizeBurn` →
            // `onAnyBurnFinalized` completes it later, with bytes sampled by the chunk hook.)
            let bytes = Int64(burns.items[id]?.bytes ?? 0)
            if bytes > 0 { window.add(bytes: bytes, at: now()) }
            noteDownloaded(id)
        } else {
            // Field diagnosability (the TV "0 of 391" hunt): a burn that produced no file is a
            // MISS whose error string names the failing step (presign / manifest / write). The
            // first five stream verbatim, then every 25th — enough to see the shape without
            // flooding a 375-track run.
            if rips.isAuthRejected, !burnQueue.contains(id) {
                // Not this song's fault — the credential is. Keep it queued (front) so it lands
                // the moment the token heals, instead of falling out of the run.
                burnQueue.insert(id, at: 0)
            }
            burnMisses += 1
            if burnMisses <= 5 || burnMisses % 25 == 0 {
                DiagLog.shared.log("error",
                    "mixdl burn MISS #\(burnMisses) \(id): \(burns.items[id]?.error ?? "no item recorded") state=\(burns.items[id]?.state.rawValue ?? "nil")")
            }
            recomputeETA()
        }
    }

    // MARK: Rip lane (enqueue once + manifest poll, CollectionRipBurnController cadence)

    /// Start the rip lane for `ids`, or feed them into the running one.
    private func startRipLane(_ ids: [String]) {
        ripPending.formUnion(ids)
        ripRequestDue = true
        if ripPollTask == nil {
            ripGeneration &+= 1
            let gen = ripGeneration
            ripPollTask = Task { [weak self] in await self?.ripAndPoll(generation: gen) }
        }
    }

    /// Enqueue + manifest poll with a WATCHDOG. The old lane POSTed once, ignored the answer and
    /// polled for 2 h: a refused batch (every call 401'd on the 2026-10-30 iPad) read as
    /// "4 ripping" forever. Now every (re)request's outcome is classified —
    ///   • refused (401/403 → `.tokenRejected`, other → `.ripServerRefused`): retry on an
    ///     exponential backoff, and never while the auth holdoff says a 401 is guaranteed;
    ///   • accepted: clear the issue, then the stall watchdog — no manifest flip for
    ///     `ripStallTicks` ⇒ `.ripsStalled` + re-POST (server-side dedupe makes it safe);
    ///   • no server: `.noServer`, still poll the public manifest (another device may rip them).
    /// A flip moves the song to the burn lane and joins the running mix (it can stream now).
    private func ripAndPoll(generation: Int) async {
        let rips = self.rips
        if !rips.hasServer {
            DiagLog.shared.log("error", "mixdl rip lane: \(ripPending.count) tracks need rip but NO SERVER configured (settings.ripServerURL empty on this device)")
        } else {
            DiagLog.shared.telemetry("mixdl", "rip lane start ids=\(ripPending.count)")
        }
        var ticks = 0
        var nextRequestTick = 0
        var attempts = 0
        var lastProgressTick = 0
        var accepted = false
        while !ripPending.isEmpty, ticks < Self.ripPollMaxTicks, !Task.isCancelled {
            if !rips.hasServer {
                observedLaneIssue = .noServer
            } else if ripRequestDue || ticks >= nextRequestTick, !rips.authHoldoff {
                ripRequestDue = false
                let ids = orderedIds.filter { ripPending.contains($0) }
                let r = await rips.ripCollection(ids)
                if Task.isCancelled { return }
                if let status = r.refusedStatus {
                    attempts += 1
                    accepted = false
                    observedLaneIssue = r.unauthorized ? .tokenRejected : .ripServerRefused(status)
                    let delay = Self.ripRetryDelayTicks(attempt: attempts, base: Self.ripRetryBaseTicks,
                                                         cap: Self.ripRetryMaxTicks)
                    nextRequestTick = ticks + delay
                    DiagLog.shared.log("error",
                        "mixdl rip lane: batch of \(ids.count) REFUSED status=\(status) attempt=\(attempts) — retry in \(delay) ticks")
                } else {
                    if attempts > 0 {
                        DiagLog.shared.log("mixdl", "rip lane: batch of \(ids.count) accepted after \(attempts) refusal(s)")
                    }
                    attempts = 0
                    // A stall re-request stays "stalled" until a song actually lands.
                    if observedLaneIssue != .ripsStalled { observedLaneIssue = nil }
                    accepted = true
                    lastProgressTick = ticks
                    nextRequestTick = ticks + Self.ripStallTicks
                }
            }
            ticks += 1
            try? await RipsStore.sleep(ms: Self.ripPollIntervalMs)
            if Task.isCancelled { return }
            await rips.refreshManifest()
            if Task.isCancelled { return }
            // Each id whose manifest entry flipped ready moves into the burn lane (order kept).
            var flipped = false
            for id in orderedIds where ripPending.contains(id) && rips.cachedURL(id) != nil {
                ripPending.remove(id)
                burnQueue.append(id)
                flipped = true
            }
            if flipped {
                lastProgressTick = ticks
                if observedLaneIssue == .ripsStalled { observedLaneIssue = nil }
                if accepted { nextRequestTick = ticks + Self.ripStallTicks }
                if driveTask == nil { startDrive() }
            } else if accepted, !ripPending.isEmpty, ticks - lastProgressTick >= Self.ripStallTicks,
                      observedLaneIssue != .ripsStalled {
                observedLaneIssue = .ripsStalled
                DiagLog.shared.log("warn",
                    "mixdl rip lane STALLED: \(ripPending.count) pending, no rip landed in \(ticks - lastProgressTick) ticks — re-requesting")
            }
            recomputeETA()        // also refreshes rippingCount
            // Streaming mode: a freshly-ripped song is STREAMABLE now — it can join the mix
            // without waiting for its download.
            if flipped { continueAutoMixIfArmed() }
        }
        if !ripPending.isEmpty, ticks >= Self.ripPollMaxTicks {
            DiagLog.shared.log("warn", "mixdl rip lane gave up after \(ticks) ticks — \(ripPending.count) never ripped")
        }
        if generation == ripGeneration { ripPollTask = nil }
    }

    // MARK: Landing → progress + progressive eligibility

    private func noteDownloaded(_ id: String) {
        guard isActive, trackedIds.contains(id), !downloadedIds.contains(id) else { return }
        // A song this explicit lane is fetching landed by ANY path (its own burn, or a Now
        // Playing buffer stream adopting the same bytes — `onAnyBurnFinalized` fires after the
        // hold is written): it is a Mix download now, never a temporary buffer.
        burns.pin(songIds: [id], reason: "mix-download")
        downloadedIds.insert(id)
        downloadedCount = downloadedIds.count
        // First landing = the zero-start moment; then a breadcrumb every 25 so a stall's LAST
        // GOOD position is in the stream without flooding it.
        if downloadedCount == 1 || downloadedCount % 25 == 0 {
            DiagLog.shared.telemetry("mixdl", "landed \(downloadedCount)/\(totalCount) rip=\(rippingCount)")
        }
        recomputeETA()
        continueAutoMixIfArmed()
        if downloadedCount >= totalCount { finishRun() }
    }

    /// Progressive eligibility: a landing makes the track mixable NOW. If OUR auto-mix is running,
    /// append every newly-loadable track to the end of its queue (existing `autoQueueInsert`, which
    /// respects `autoNextToLoad`); if the mix already ended exhausted, re-arm it with the late
    /// arrivals so it continues instead of staying silent. Dedupe lives here (`appendedIds`) —
    /// the engine API is untouched.
    /// `allowRestart: false` (catalog events) only ever FEEDS a running mix — never revives an
    /// exhausted one nor fires the zero-start. Landings keep the restart, but never over another
    /// audio owner (`otherAudioActive`).
    private func continueAutoMixIfArmed(allowRestart: Bool = true) {
        guard autoArmed, !sources.isEmpty, let resolve = resolveLoadables else { return }
        // Per-source pass (not a flatMap) so each appended row carries ITS crate's name; the
        // cross-source dedup keeps the flatMap's first-source-wins order.
        var seen = Set<String>()
        var fresh: [(loadable: MixLoadable, label: String?, origin: String)] = []
        // Dedupe on the BASE song: one song as its explicit base in a crate and as `<base>_clean` in another is one song.
        let initialBase = Set(initialAutoIds.map(SongVariant.baseId))
        let appendedBase = Set(appendedIds.map(SongVariant.baseId))
        for source in sources {
            let label = resolveSourceName?(source)
            for l in resolve(source) where seen.insert(SongVariant.baseId(l.songId)).inserted
                && !initialBase.contains(SongVariant.baseId(l.songId)) && !appendedBase.contains(SongVariant.baseId(l.songId)) {
                fresh.append((l, label, source.collectionId))
            }
        }
        guard !fresh.isEmpty else { return }
        if engine.autoMixing {
            autoStartPending = false                                    // a mix is running — nothing pending
            guard engine.autoSourceLabel == autoLabel else { return }   // someone else's mix
            for f in fresh {
                engine.autoQueueInsert(
                    MixEngine.AutoMixItem(loadable: f.loadable,
                                          durationMs: f.loadable.lengthMs ?? Self.fallbackDurationMs,
                                          sourceLabel: f.label, originCollectionId: f.origin),
                    placement: autoShuffled ? .random : .end)
                appendedIds.insert(f.loadable.songId)
            }
        } else if allowRestart, engine.autoEndedExhausted || autoStartPending {
            // Now Playing owns the audio (e.g. the "Play in Now Playing" hand-off, or the user
            // simply moved on): a background landing must not start Auto-DJ over it.
            if otherAudioActive?() == true {
                autoStartPending = false
                return
            }
            // A DJ hand-mixing owns the decks — a background landing must never seize them.
            // A playing deck (manual — `autoMixing` is false here) or any deck gesture since the
            // zero-start arm kills the pickup for good. (`autoEndedExhausted` needs no generation
            // check: the engine clears it on any manual load/play.)
            if engine.isRunning ||
                (autoStartPending && engine.deckGestureGeneration != armGestureGeneration) {
                autoStartPending = false
                return
            }
            autoStartPending = false
            for f in fresh { appendedIds.insert(f.loadable.songId) }
            engine.startAutoMix(
                fresh.map { MixEngine.AutoMixItem(loadable: $0.loadable,
                                                  durationMs: $0.loadable.lengthMs ?? Self.fallbackDurationMs,
                                                  sourceLabel: $0.label, originCollectionId: $0.origin) },
                shuffled: false, lead: autoLead, fade: autoFade, label: autoLabel)
        }
    }

    private func finishRun() {
        driveTask?.cancel(); driveTask = nil
        ripPollTask?.cancel(); ripPollTask = nil
        burnQueue = []
        ripPending = []
        rippingCount = 0
        etaSeconds = nil
        removeHooks()
        isActive = false
    }

    // MARK: ETA

    /// Recompute the ETA over the remaining MANIFEST-READY tracks (rip-pending ids are excluded —
    /// they surface as `rippingCount` instead) using catalog length ?? manifest duration ?? 180 s.
    private func recomputeETA() {
        var remainingSeconds = 0.0
        var ripping = 0
        for id in orderedIds where !downloadedIds.contains(id) {
            guard rips.cachedURL(id) != nil else { ripping += 1; continue }
            let catalog = songLengthSeconds.flatMap { $0(id) }
            let manifest = (rips.manifest[id]?.durationMs).map { Double($0) / 1000 }
            remainingSeconds += catalog ?? manifest ?? Self.fallbackTrackSeconds
        }
        rippingCount = ripping
        etaSeconds = remainingSeconds > 0
            ? Self.etaSeconds(remainingPlaybackSeconds: remainingSeconds,
                              bytesPerSecond: window.bytesPerSecond(at: now()))
            : nil
    }

    // MARK: Test seams

    /// Script a file landing (the burn-finalized path) without a real download.
    func simulateLandingForTesting(_ id: String, bytes: Int64 = 0) {
        if bytes > 0 { window.add(bytes: bytes, at: now()) }
        noteDownloaded(id)
    }
    /// Feed the rolling window directly + recompute (ETA assertions with a scripted clock).
    func addThroughputSampleForTesting(bytes: Int64) {
        window.add(bytes: bytes, at: now())
        recomputeETA()
    }
    var burnQueueForTesting: [String] { burnQueue }
    var appendedIdsForTesting: Set<String> { appendedIds }
    var autoArmedForTesting: Bool { autoArmed }
    var autoStartPendingForTesting: Bool { autoStartPending }
    var initialAutoIdsForTesting: Set<String> { initialAutoIds }
    var autoLabelForTesting: String? { autoLabel }
    var nextBurnIdForTesting: String? { nextBurnId() }
}
