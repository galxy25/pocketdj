import Foundation
import Observation

/// Cross-device sync of the user's SESSION DATA — document-level, CloudKit private DB.
///
/// The app's per-user state already lives as single-file JSON documents in Application
/// Support (collections, edits, play stats/history, the durable playback + mix-deck
/// sessions, recorded mix-session logs, the profile). This service syncs those FILES
/// whole-document, last-writer-wins, against one `PDJDoc` record each in the user's
/// PRIVATE CloudKit database (`iCloud.com.levi.pocketdj`) — so a beta tester's data
/// follows their Apple ID across devices with zero server cost and zero shared storage.
///
/// Doctrine:
///   • PULL applies only when the cloud copy is strictly newer than the local file
///     (mtime vs the writer's recorded mtime, ±`skewMs` slack). Before overwriting, the
///     local file is backed up to `<name>.pre-cloud` (the user-data-safety rule).
///   • After a pull the owning store's `reload` seam re-decodes from disk — stores read
///     their documents in App.init, so a pull without a reload would only apply next
///     launch. The two restore-later stores (playback-session / mix-decks) have NO
///     reload: their files are pulled BEFORE RootView's restore calls read them
///     (`syncAtLaunch` is awaited first, with a deadline so launch never hangs on CK).
///   • PUSH sends any file whose mtime advanced past the last push — at launch, on
///     foregrounding (throttled), on backgrounding, and from Settings ▸ Profile's
///     "Sync Now".
///   • Whole-document LWW is deliberately simple: the most recently active device wins
///     per document. Media files (burns, studio audio) never sync — documents that
///     reference device-local media are excluded from the registry by design.
///
/// Sync is gated on the injected `enabled` closure (in the app: the Settings toggle AND
/// no PDJ_USE_FIXTURE — tests must never touch a real account) + iCloud account
/// availability, re-checked every pass.
@MainActor
@Observable
final class CloudSyncService {

    /// One registered document: the on-disk file + how to apply a fresh pull.
    struct Entry {
        var key: String
        var fileURL: URL
        /// Re-decode the (just-overwritten) file into the live store. nil ⇒ file-only
        /// (the restore-later stores, whose files are read after `syncAtLaunch`).
        var reload: (() -> Void)?
        /// OPTIONAL write seam for the pulled payload. When set, `applyPull` hands the
        /// bytes HERE instead of writing `fileURL` itself — for a store whose own writer
        /// runs off-main on a serial queue (`PuzzleDecisionStore`), an unordered direct
        /// file write could land between an in-flight coalesced snapshot and the reload's
        /// read, letting a STALE snapshot clobber the pulled document before the merge
        /// ever saw it. The seam routes the pull through the store's queue, restoring a
        /// total order. The closure MUST write the payload to `fileURL` synchronously
        /// (the mtime watermark is read immediately after).
        var applyPayload: ((Data) -> Void)?
        /// Called right before a pulled copy replaces the file, on the main actor with no suspension until `reload` returns.
        /// The store finishes or drops its queued saves, so an older one cannot land on the pulled copy; a waiting edit is
        /// written first, which makes the file newer. Not used with a merge seam (it has its own barrier).
        var settle: (() -> Void)?
        /// OPTIONAL merge seam (collections, imported songs). When set, the document is merged
        /// three-way against the base snapshot instead of compared by file time: see `MergeSeam`.
        var merge: MergeSeam? = nil
    }

    /// The result of one merge computation (see `computeMerge`).
    /// What the pure merge step produced: a merge to apply and push, or the reason the pass defers.
    enum MergeAttempt: Sendable {
        case merged(MergeOutcome)
        case deferred(DeferReason)
    }

    struct MergeOutcome: Sendable {
        /// What this device applies locally (may carry the device's own applied set).
        let mergedBytes: Data
        /// What leaves this device: the merged copy without the applied set. Pushed and kept as the base.
        let pushBytes: Data
        let localChanged: Bool
        let differsFromCloud: Bool
    }

    /// How a merge-synced document is merged. The engine owns the cloud side; the store owns its
    /// file and its in-memory state, and reaches them only through these two closures.
    struct MergeSeam {
        /// The last bytes known to be in the cloud. A sibling of the document, so it never syncs.
        var baseURL: URL
        /// Flush the store's pending in-memory state to the document file (synchronously), so the
        /// merge reads what the user sees. nil ⇒ the file is already current.
        var prepareLocal: (() -> Bool)?
        /// The readable part of a copy, as bytes: its items this build reads whole (nil when none is). Used only to restore a
        /// copy onto an empty device, so the unread items are not shown as removals and nothing is written over the cloud copy.
        var readablePart: ((Data) -> Data?)? = nil
        /// Whether a copy holds no collection content (the file's bytes). nil ⇒ never empty (no partial restore).
        var holdsNothing: ((Data) -> Bool)? = nil
        /// Applies the readable part only if the store still holds nothing (rechecked at the write). nil ⇒ no partial restore.
        var applyPartial: ((Data) -> Bool)? = nil
        /// Put merged bytes into the live store and onto disk, synchronously (the store's own
        /// writer is barriered first, so a queued older save cannot land on top). Must leave the
        /// document file holding the merged content when it returns. Returns false when nothing was applied.
        var applyMerged: (Data) -> Bool
        /// The store's change counter, read on the main actor right after `prepareLocal`. A merge pass whose
        /// result was computed off the main actor applies nothing if this moved while it ran. nil ⇒ the
        /// file's bytes are the only change signal.
        var version: (() -> Int)? = nil
        /// The store's erase counter. Erase (clear) bumps it; a merge pass that started before an erase writes nothing after
        /// it: no apply, no upload, no base. nil ⇒ the store has no erase.
        var eraseCount: (() -> Int)? = nil
        /// Bring any copy (local, base or cloud) to the store's canonical form before it is merged: its canonical bytes and the
        /// value they parse to, so the copy is parsed once. The collections seam decodes and re-encodes through the store's own
        /// codec; without that an older build's bytes (no default-filled fields) would look like edits to every entity on a first
        /// merge. nil ⇒ the copy is unreadable and the pass defers. Default: parse and canonical bytes, no other change.
        var normalize: (Data) -> CollectionsSyncMerge.NormalizedCopy? = { CollectionsSyncMerge.parsedCopy($0) }
        /// The document merge: (base, local, cloud, context) → merged document. Default: the
        /// collections merge. Other merge-synced documents bring their own (imported songs: a union).
        var merge: (SyncJSON?, SyncJSON, SyncJSON?, CollectionsSyncMerge.Context) -> SyncJSON = { base, local, cloud, context in
            CollectionsSyncMerge.merge(base: base, local: local, cloud: cloud, context: context).document
        }
        /// True when a merged document would lose data through this build's typed model (item 6): the pass defers
        /// without applying or pushing it. Default: never.
        var losesData: (SyncJSON) -> Bool = { _ in false }
        /// The copy that leaves this device (pushed and kept as the base), from a merged document: the local-only fields
        /// stripped. Default: identity.
        var outgoing: (SyncJSON) -> SyncJSON = { $0 }
        /// The form the upload decision compares (expired entries counted as absent).
        var comparable: (SyncJSON, Double) -> SyncJSON = { document, _ in document }
        /// Asked before a merge that would change this device's copy or the cloud copy is applied or pushed: (local bytes, cloud bytes
        /// or nil, music or a set playing). The collections seam backs up here (CollectionsBackups.gate). nil ⇒ no gate.
        var changeGate: (@Sendable (Data, Data?, Bool) async -> CollectionsBackups.Gate)? = nil
    }

    /// Why a pass deferred a document. `unsupported`: the cloud copy is one this build cannot read whole, so nothing was written
    /// or pushed. `busy`: an edit, a save conflict, a missing or failed local write, or an erase stopped the pass; nothing was
    /// pushed, and it runs again.
    enum DeferReason: Equatable { case unsupported, busy }

    /// What one merge pass did for a merge-synced document.
    /// `waiting`: there is something to merge, but a while-active tick leaves it for later (`mergeTickGapMs`).
    enum MergeStep: Equatable { case idle, pulled, pushed, waiting, deferred(DeferReason) }

    /// Clock/mtime slack under which two copies count as "the same write".
    nonisolated static let skewMs: Double = 2_000
    /// Foreground re-syncs are throttled to this gap (launch/manual syncs ignore it).
    nonisolated static let foregroundGapMs: Double = 5 * 60_000

    private(set) var syncing = false
    /// Set by account deletion (pauseForErase): no pass or push starts while it is true. Cleared by resumeAfterErase().
    private(set) var erasing = false
    /// Bumped by every pauseForErase. A pass or restore that began before it stops before it applies or uploads anything, even when
    /// the erase has already finished by the time its fetch returns (`erasing` is cleared by then, the generation is not).
    private var eraseGeneration = 0
    /// Pushes running. pushDirty is not a pass, so it is counted on its own for the erase pause.
    private var pushesInFlight = 0
    private(set) var lastSyncAt: Date?
    private(set) var lastSummary: String?
    /// Keys whose last restore showed only the readable part of the cloud copy (items a newer build wrote). Cleared when the
    /// whole copy is read and merged.
    private(set) var partialKeys: Set<String> = []
    var needsNewerVersion: Bool { !partialKeys.isEmpty }
    /// Whether the last restore brought in a readable part of a copy with items this build cannot read (the card and the summary line).
    private(set) var restoreShowedPartial = false
    /// Set with `restoreShowedPartial` when the collections copy is unreadable to this build and this device holds no collections
    /// (other documents, such as the profile, may still have been restored). The card then says "Update PocketDJ" and never "Restored".
    private(set) var restoreFoundNothingReadable = false
    /// Set when the collections copy is unreadable to this build but this device already holds its own collections. Nothing was
    /// lost: the card says the device's playlists were kept and that an update combines them with the cloud copy (never "Restored").
    private(set) var restoreKeptLocalCollections = false
    /// Why the last changing merge was held back because its backup could not be taken (shown in Settings). nil when none.
    private(set) var mergeBlockedReason: String?
    /// True while music or a set is playing. The first changing merge on a device waits for an idle moment (the app sets this).
    var playbackActive: () -> Bool = { false }
    /// The shipped value of "Merge playlists across devices". OFF: every document syncs as the last-writer-wins build did.
    nonisolated static let mergeAcrossDevicesShipped = false
    /// The value the switch starts from: `mergeAcrossDevicesShipped`. The app reads Settings through `mergeAcrossDevices`; the
    /// merge test classes set this to true in setUp and restore it in tearDown.
    nonisolated(unsafe) static var mergeAcrossDevicesDefault = mergeAcrossDevicesShipped
    /// Whether merge-synced documents use the merge (ON) or whole-document last-writer-wins (OFF). The app sets it from Settings.
    var mergeAcrossDevices: () -> Bool = { CloudSyncService.mergeAcrossDevicesDefault }
    /// The merge seam an entry uses this pass. nil while the switch is OFF: the entry then syncs exactly as before the merge.
    private func activeMerge(_ entry: Entry) -> MergeSeam? { mergeAcrossDevices() ? entry.merge : nil }
    /// OFF: drops a merge document's merge state, so turning the switch back ON starts a clean first pass (no base, nothing known).
    private func clearMergeState(_ entry: Entry) {
        guard let seam = entry.merge else { return }
        try? FileManager.default.removeItem(at: seam.baseURL)
        knownCloudMs[entry.key] = nil
        knownTags[entry.key] = nil
    }
    private(set) var lastError: String?
    /// Last observed account availability (drives the Settings ▸ Profile status line).
    private(set) var accountAvailable: Bool?

    @ObservationIgnored private let database: any CloudDocDatabase
    @ObservationIgnored private let enabled: () -> Bool
    /// ONBOARDING PUSH GATE (R1): while the zero-to-hero flow is unresolved, NO push may
    /// run — a store file materialized mid-onboarding (an empty mix-session flush, an
    /// intent-written collections doc) must never LWW-overwrite a returning user's cloud
    /// data. nil ⇒ always allowed (tests / pre-onboarding builds). Wired in PocketDJApp
    /// to `{ onboarding.isComplete }`; pulls are deliberately NOT gated.
    @ObservationIgnored var pushAllowed: (() -> Bool)?
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private let stateURL: URL
    /// key → file mtime (epoch ms) at the last successful push/pull (the in-sync watermark).
    @ObservationIgnored private var pushedMtimeMs: [String: Double] = [:]
    /// Merge documents only: the cloud `modifiedAtMs` and change tag last seen or written.
    /// A probe that matches these means the cloud is unchanged since the base snapshot.
    @ObservationIgnored private var knownCloudMs: [String: Double] = [:]
    @ObservationIgnored private var knownTags: [String: String] = [:]
    @ObservationIgnored private var lastPassAt: Double = 0

    private struct StateFile: Codable {
        var pushedMtimeMs: [String: Double] = [:]
        var lastSyncAtMs: Double?
        // Additive-optional: an older state file without these decodes with nothing known.
        var knownCloudMs: [String: Double]?
        var knownTags: [String: String]?
    }

    init(database: any CloudDocDatabase,
         enabled: @escaping () -> Bool,
         stateURL: URL = CloudSyncService.defaultStateURL()) {
        self.database = database
        self.enabled = enabled
        self.stateURL = stateURL
        if let data = try? Data(contentsOf: stateURL),
           let st = try? JSONDecoder().decode(StateFile.self, from: data) {
            pushedMtimeMs = st.pushedMtimeMs
            knownCloudMs = st.knownCloudMs ?? [:]
            knownTags = st.knownTags ?? [:]
            if let ms = st.lastSyncAtMs { lastSyncAt = Date(timeIntervalSince1970: ms / 1000) }
        }
    }

    nonisolated static func defaultStateURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-cloudsync-state.json")
    }

    func register(_ key: String, fileURL: URL, reload: (() -> Void)? = nil,
                  applyPayload: ((Data) -> Void)? = nil, settle: (() -> Void)? = nil, merge: MergeSeam? = nil) {
        entries.append(Entry(key: key, fileURL: fileURL, reload: reload,
                             applyPayload: applyPayload, settle: settle, merge: merge))
    }

    /// True when a pass may run at all (account availability is checked async per pass).
    /// The PDJ_USE_FIXTURE guard lives in the APP's `enabled` closure (PocketDJApp.init),
    /// not here — the unit-test scheme sets that env var globally, and the sync engine
    /// itself must stay drivable by tests (against the in-memory database).
    private var mayRun: Bool { enabled() && !entries.isEmpty && !erasing }

    /// The launch pass — awaited by RootView's task BEFORE the durable-session restores so
    /// a fresh device restores CLOUD session files, not empty ones. Bounded by `deadline`:
    /// if CloudKit is slow the pass keeps running in the background and this returns, so
    /// launch never hangs on the network (a late pull still lands for next launch).
    func syncAtLaunch(deadline: TimeInterval = 8) async {
        guard mayRun else { return }
        let pass = Task { await self.runPass(manual: false) }
        _ = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await pass.value; return true }
            group.addTask { try? await Task.sleep(for: .seconds(deadline)); return false }
            let first = await group.next() ?? false
            group.cancelAll()   // cancels the TIMER; runPass itself checks cancellation between docs
            return first
        }
    }

    /// Foreground re-sync (throttled) — freshness beyond launch without churning every activation.
    func syncOnForeground() {
        let now = Date().timeIntervalSince1970 * 1000
        guard now - lastPassAt > Self.foregroundGapMs else { return }
        Task { await runPass(manual: false) }
    }

    /// WHILE-ACTIVE freshness tick — what makes a merged history actually arrive.
    ///
    /// The trigger set was launch, a 5-minute-throttled foreground transition, and backgrounding.
    /// For the case this exists for — playing on the Mac while carrying the phone around — NONE of
    /// them fire: the Mac stays foregrounded and playing, so it never transitions, so it never
    /// pushes, so the plays never propagate AT ALL. Not "slowly": never, until the app is
    /// backgrounded or quit.
    ///
    /// A pass while active closes that on both ends at once — the Mac publishes what it's playing,
    /// and the phone picks it up. Deliberately cheap: a pass opens with ONE `fetchMeta` over the
    /// registered keys (modification times, no asset payloads) and does nothing further unless a
    /// document actually differs, so a quiet minute costs three metadata reads and no transfers.
    /// Foreground only — `scenePhase == .active` gates the caller, so a backgrounded or suspended
    /// app never ticks.
    nonisolated static let activeTickGapMs: Double = 20_000

    func syncTick() {
        let now = Date().timeIntervalSince1970 * 1000
        guard now - lastPassAt > Self.activeTickGapMs else { return }
        Task { await tickPass() }
    }

    /// The pass a tick runs. Internal so tests can await it.
    func tickPass() async { await runPass(manual: false, tick: true) }

    /// Merge documents are megabytes, and one merge parses three copies and uploads one. While the app is open, ticks merge a
    /// document at most this often, so a run of edits does not merge and upload it every 20 s. Launch, foreground, background
    /// and Sync Now are not held back. Settable for tests.
    @ObservationIgnored var mergeTickGapMs: Double = 2 * 60_000
    /// Merge documents: when each last started a merge (epoch ms, this run of the app only).
    @ObservationIgnored private var lastMergeAt: [String: Double] = [:]
    /// Merge documents whose last merge did not finish, and why. Kept until the document is next processed, so a problem stays on
    /// screen while its retry waits for the merge gap, whatever other passes and documents do meanwhile.
    @ObservationIgnored private var unsettled: [String: Unsettled] = [:]
    private enum Unsettled { case failed(String), deferred(DeferReason) }

    /// Settings ▸ Profile "Sync Now".
    func syncNow() async { await runPass(manual: true) }

    /// Account deletion, before its cloud delete: blocks new passes and pushes, then waits (bounded by `timeout`) for a running
    /// one. Returns true when nothing was running at the end of the wait. Always paired with `resumeAfterErase()`. A pass that
    /// outlives the wait can still save (a save already in flight can still land after the cloud delete: an existing limit). The
    /// erase's own check (CollectionsStore.eraseCount) keeps a merge from applying or recording anything after the erase.
    func pauseForErase(timeout: TimeInterval = 10) async -> Bool {
        erasing = true
        eraseGeneration += 1
        let deadline = Date().addingTimeInterval(timeout)
        while (syncing || pushesInFlight > 0) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !syncing && pushesInFlight == 0
    }

    /// Ends the erase pause. Account deletion calls it from a defer, so it runs on every exit.
    func resumeAfterErase() { erasing = false }

    /// True when an erase started after `generation` was taken, including one that began and ended while a fetch was held open.
    private func erasedSince(_ generation: Int) -> Bool { erasing || eraseGeneration != generation }

    // MARK: - Onboarding (zero-to-hero stage 1)

    /// What the stage-1 "Link with iCloud" probe found in the cloud.
    enum ProfileProbe: Equatable {
        /// Sync is disabled (fixture run / toggle off) — the probe never touches CloudKit.
        case disabled
        /// No iCloud account signed in / reachable.
        case noAccount
        /// Account is up but the probe errored or timed out — NOT the same as `.fresh`:
        /// treating a slow network as "no profile" would let a typed name LWW-clobber the
        /// real cloud identity. UX: continue with sync enabled, no name entry, no
        /// start-fresh — a later successful pass reconciles.
        case unknown
        /// Account is up and no profile doc exists — a genuinely new iCloud user.
        case fresh
        /// A profile doc exists; `name` decoded from it ("" when unnamed).
        case existing(name: String)
    }

    /// Probe the cloud for an existing profile, bounded by `deadline` (a probe must never
    /// hang the first-run flow; timeout ⇒ `.unknown`, never `.fresh`).
    func probeCloudProfile(deadline: TimeInterval = 10) async -> ProfileProbe {
        guard enabled() else { return .disabled }
        let db = database
        let work = Task { () -> ProfileProbe in
            guard await db.accountAvailable() else { return .noAccount }
            do {
                guard let doc = try await db.fetch("profile") else { return .fresh }
                let decoded = try? JSONDecoder().decode(ProfileStore.Document.self, from: doc.payload)
                return .existing(name: decoded?.name ?? "")
            } catch {
                return .unknown
            }
        }
        let result = await withTaskGroup(of: ProfileProbe?.self) { group -> ProfileProbe in
            group.addTask { await work.value }
            group.addTask { try? await Task.sleep(for: .seconds(deadline)); return nil }
            let first = await group.next().flatMap { $0 }
            group.cancelAll()
            work.cancel()
            return first ?? .unknown
        }
        switch result {
        case .noAccount:          accountAvailable = false
        case .fresh, .existing:   accountAvailable = true
        case .disabled, .unknown: break   // nothing learned about the account
        }
        return result
    }

    /// Stage-1 "Restore my stuff": pull-FORCED, no deadline. Applies EVERY cloud doc
    /// regardless of local mtimes — the launch-pass LWW comparison would skip a doc
    /// whose local file was just materialized (an intent-written collections file, a
    /// backgrounding flush), which on a fresh install is always junk relative to the
    /// cloud copy the user explicitly asked to restore. `.pre-cloud` backups still
    /// taken (the user-data-safety rule). The restore is a pull plus a merge, and the merge
    /// pass itself may push the merged union (syncMergeEntry is called with mayPush: true).
    /// That is the union the user asked for by choosing Restore. Returns the pulled doc keys; nil ⇒ the
    /// pass couldn't run (disabled / no account) — the UI returns to the choice rather
    /// than advancing (an incomplete restore must never look complete).
    func restoreForOnboarding() async -> [String]? {
        guard mayRun, !syncing else { return nil }
        syncing = true
        defer { syncing = false }
        let generation = eraseGeneration
        lastError = nil
        restoreShowedPartial = false
        restoreFoundNothingReadable = false
        restoreKeptLocalCollections = false
        lastPassAt = Date().timeIntervalSince1970 * 1000
        let available = await database.accountAvailable()
        accountAvailable = available
        guard available else {
            lastSummary = "iCloud account unavailable"
            return nil
        }
        var pulled: [String] = []
        var deferred: [(key: String, reason: DeferReason)] = []
        // A cloud copy with nothing this build can read: nothing is pulled, but the restore must say so (the update card).
        var unreadableKeys: [String] = []
        do {
            let meta = try await database.fetchMeta(keys: entries.map(\.key))
            for entry in entries where meta[entry.key] != nil {
                if erasedSince(generation) { break }
                // A merge-synced document this device already holds is UNIONED with the cloud copy (a merge pass that may push),
                // never replaced: local items the cloud lacks stay and go up. Only a device with no local copy pulls.
                if let seam = activeMerge(entry), fileMtimeMs(entry.fileURL) != nil {
                    switch try await syncMergeEntry(entry, seam: seam, cloudMs: meta[entry.key], mayPush: true) {
                    case .deferred(let reason):
                        deferred.append((key: entry.key, reason: reason))
                        // The cloud copy is one this build cannot read whole, and the local copy was kept (not replaced): the update card still shows.
                        if reason == .unsupported { unreadableKeys.append(entry.key) }
                    case .pulled, .pushed: pulled.append(entry.key)
                    case .idle, .waiting: break      // only a tick waits, and a restore is not one
                    }
                } else {
                    // The erase count is taken BEFORE the fetch: an erase during the fetch makes the copy stale, so nothing is applied.
                    // An entry with no merge seam has no counter of its own: the generation check covers it.
                    let erasedBefore = activeMerge(entry)?.eraseCount?()
                    guard let doc = try await database.fetch(entry.key) else { continue }
                    if erasedSince(generation) || activeMerge(entry)?.eraseCount?() != erasedBefore { break }
                    if activeMerge(entry) == nil { entry.settle?() }
                    switch try applyPull(doc, to: entry) {
                    case .applied: pulled.append(entry.key)
                    case .unreadable:
                        let step: MergeStep
                        if let seam = activeMerge(entry) {
                            step = await showReadablePart(entry.key, seam: seam, payload: doc.payload,
                                                          stillValid: { !erasedSince(generation) && seam.eraseCount?() == erasedBefore })
                        } else {
                            step = .deferred(.unsupported)
                        }
                        switch step {
                        case .pulled: pulled.append(entry.key)
                        case .deferred(let reason):
                            deferred.append((key: entry.key, reason: reason))
                            if reason == .unsupported { unreadableKeys.append(entry.key) }
                        default: break
                        }
                    case .writeFailed: deferred.append((key: entry.key, reason: .busy))
                    }
                }
            }
            lastSyncAt = Date()
            // Nothing pulled while something was deferred is not "nothing to restore": the copy is there, this build cannot take it yet.
            restoreShowedPartial = pulled.contains { partialKeys.contains($0) } || !unreadableKeys.isEmpty
            // The update card (nothing readable) is decided by the collections copy alone: the profile document is always pulled, so
            // "nothing pulled" can never be the test. The card says "bring them in", so it needs collections unreadable AND this
            // device holding none of them (an earlier pass may already have applied the readable part).
            let collectionsEntry = entries.first { $0.key == "collections" }
            let holdsNoCollections: Bool = {
                guard let entry = collectionsEntry, let holds = activeMerge(entry)?.holdsNothing else { return false }
                guard let local = try? Data(contentsOf: entry.fileURL) else { return true }   // no local file: nothing held
                return holds(local)
            }()
            let collectionsUnreadable = unreadableKeys.contains("collections")
            restoreFoundNothingReadable = collectionsUnreadable && holdsNoCollections
            restoreKeptLocalCollections = collectionsUnreadable && !holdsNoCollections
            var text: String
            if restoreKeptLocalCollections {
                text = "Kept this device's playlists. iCloud has a copy from a newer version of PocketDJ; update PocketDJ to combine them."
            } else if !pulled.isEmpty {
                text = "Restored \(pulled.joined(separator: ", "))"
            } else {
                text = deferred.isEmpty ? "Nothing to restore" : "Nothing could be restored yet"
            }
            if let notice = Self.deferredNotice(deferred) { text += ". " + notice }
            if restoreShowedPartial && !restoreKeptLocalCollections {
                text += ". Some items need a newer version of PocketDJ. Update PocketDJ on this device to see everything."
            }
            lastSummary = text
            saveState()
            return pulled
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Backgrounding: push-only, fire-and-forget (the OS gives seconds — pulls can wait).
    func pushOnBackground() {
        guard mayRun else { return }
        Task { await pushDirty() }
    }

    // MARK: - The pass

    private func runPass(manual: Bool, tick: Bool = false) async {
        guard mayRun, !syncing else { return }
        syncing = true
        defer { syncing = false }
        let generation = eraseGeneration
        lastError = nil
        lastPassAt = Date().timeIntervalSince1970 * 1000

        let available = await database.accountAvailable()
        accountAvailable = available
        guard available else {
            lastSummary = "iCloud account unavailable"
            return
        }
        var merging: String?
        var pulled: [String] = [], pushed: [String] = []
        var deferred: [(key: String, reason: DeferReason)] = []
        var waiting = false
        do {
            let meta = try await database.fetchMeta(keys: entries.map(\.key))
            for entry in entries {
                if erasedSince(generation) || (Task.isCancelled && !manual) { break }
                if let seam = activeMerge(entry) {
                    merging = entry.key
                    let step = try await syncMergeEntry(entry, seam: seam, cloudMs: meta[entry.key],
                                                        mayPush: pushAllowed?() ?? true, tick: tick)
                    merging = nil
                    if step == .waiting {
                        waiting = true
                        switch unsettled[entry.key] {
                        case .failed(let message): lastError = message
                        case .deferred(let reason): deferred.append((key: entry.key, reason: reason))
                        case nil: break
                        }
                        continue
                    }
                    unsettled[entry.key] = nil
                    if step == .pulled { pulled.append(entry.key) }
                    if step == .pushed { pushed.append(entry.key) }
                    if case .deferred(let reason) = step {
                        deferred.append((key: entry.key, reason: reason))
                        unsettled[entry.key] = .deferred(reason)
                    }
                    continue
                }
                if entry.merge != nil, activeMerge(entry) == nil { clearMergeState(entry) }
                let localMs = fileMtimeMs(entry.fileURL)
                let cloudMs = meta[entry.key]
                if let cloudMs, cloudMs > (localMs ?? 0) + Self.skewMs {
                    if let doc = try await database.fetch(entry.key) {
                        // Erased during the fetch: the copy is from before the erase, so nothing is applied (and the loop stops).
                        if erasedSince(generation) { break }
                        entry.settle?()
                        // An edit was still waiting to be written: this device's file is now the newer one, and the next pass uploads it.
                        if let settledMs = fileMtimeMs(entry.fileURL), cloudMs <= settledMs + Self.skewMs { continue }
                        if try applyPull(doc, to: entry) == .applied { pulled.append(entry.key) }
                    }
                } else if let localMs,
                          localMs > (cloudMs ?? 0) + Self.skewMs,
                          localMs > (pushedMtimeMs[entry.key] ?? 0) + 1,
                          pushAllowed?() ?? true {
                    try await push(entry, mtimeMs: localMs)
                    pushed.append(entry.key)
                }
            }
            // With a merge still waiting and nothing else done, "Everything in sync" would be false: the last summary and time stay.
            if !waiting || !pulled.isEmpty || !pushed.isEmpty || !deferred.isEmpty {
                lastSyncAt = Date()
                lastSummary = Self.summary(pulled: pulled, pushed: pushed, deferred: deferred)
            }
            saveState()
            DiagLog.shared.log("sync", "pass ok manual=\(manual) pulled=[\(pulled.joined(separator: ","))] pushed=[\(pushed.joined(separator: ","))]")
        } catch {
            lastError = error.localizedDescription
            if let merging { unsettled[merging] = .failed(error.localizedDescription) }
            DiagLog.shared.log("error", "sync pass failed: \((error as NSError).domain)#\((error as NSError).code) \(error.localizedDescription)")
        }
    }

    /// The backgrounding push. This used to upload BLIND — any file newer than this device's own
    /// last-push watermark went up, with no idea what was already in the cloud. That is how a
    /// device could publish a stale document over a strictly newer one from another device: the
    /// watermark only says "what I last sent", never "what someone else has since sent".
    ///
    /// One `fetchMeta` probe fixes it. It fetches modification times only — no asset payloads —
    /// so this stays a cheap, single round trip on the way to the background.
    /// Internal (not private) so tests can await the push directly — `pushOnBackground` is
    /// deliberately fire-and-forget and gives them nothing to synchronize on.
    func pushDirty() async {
        guard !erasing, pushAllowed?() ?? true else { return }
        pushesInFlight += 1
        defer { pushesInFlight -= 1 }
        let generation = eraseGeneration
        guard await database.accountAvailable() else { return }
        let candidates = entries.filter { entry in
            guard let localMs = fileMtimeMs(entry.fileURL) else { return false }
            return localMs > (pushedMtimeMs[entry.key] ?? 0) + 1
        }
        guard !candidates.isEmpty else { return }

        // A probe FAILURE — offline on the way to the background is the common case — falls back to
        // the old blind push. Losing a set the user just played offline is worse than the narrow
        // risk of overwriting: the local file is only a candidate here because it advanced past
        // this device's own last push, i.e. the user really did something on this device.
        var cloud: [String: Double] = [:]
        var probeFailed = false
        do { cloud = try await database.fetchMeta(keys: candidates.map(\.key)) }
        catch { cloud = [:]; probeFailed = true }

        var pushed = false
        for entry in candidates {
            // The probe is an await: an erase during it (even one that has already ended) means nothing is uploaded from it.
            if erasedSince(generation) { break }
            if let seam = activeMerge(entry) {
                // A merge document never falls back to a blind push: without a probe it waits for the
                // next pass (its file stays dirty, so it is still a candidate then).
                guard !probeFailed else { continue }
                if let step = try? await syncMergeEntry(entry, seam: seam, cloudMs: cloud[entry.key], mayPush: true),
                   step == .pushed { pushed = true }
                continue
            }
            guard let localMs = fileMtimeMs(entry.fileURL) else { continue }
            // Absent from the probe ⇒ never uploaded ⇒ push. Only a strictly newer cloud copy skips.
            if let cloudMs = cloud[entry.key], cloudMs > localMs + Self.skewMs { continue }
            if (try? await push(entry, mtimeMs: localMs)) != nil { pushed = true }
        }
        if pushed { saveState() }
    }

    /// What a pull did with a cloud copy. `unreadable`: this build cannot read the copy whole, so nothing was written. `writeFailed`:
    /// the copy was readable but the local write failed; nothing was recorded, and the next pass pulls it again.
    enum PullOutcome: Equatable { case applied, unreadable, writeFailed }

    /// Applies a pulled copy. Returns what happened to the copy; `applied` means it was written and this build reads it whole. A merge copy this build
    /// cannot read whole is shown as far as it reads, but it is never made the base, and nothing is pushed for it: the device
    /// stays deferred until it is updated (the merge pass defers on the same check, see computeMerge).
    @discardableResult
    private func applyPull(_ doc: CloudDoc, to entry: Entry) throws -> PullOutcome {
        // Data safety: the pre-pull local copy survives as <name>.pre-cloud.
        let fm = FileManager.default
        if fm.fileExists(atPath: entry.fileURL.path) {
            let backup = entry.fileURL.appendingPathExtension("pre-cloud")
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: entry.fileURL, to: backup)
        }
        if let seam = activeMerge(entry) {
            // A merge document goes through its store, so the live state and the file both change. An unreadable copy is never
            // written: a lossy write would reach the store before the report says nothing changed.
            guard Self.pullReadable(seam, doc.payload) else { return .unreadable }
            guard seam.applyMerged(doc.payload) else { return .writeFailed }
        } else if let applyPayload = entry.applyPayload {
            applyPayload(doc.payload)   // the store's serialized writer — see Entry.applyPayload
        } else {
            try doc.payload.write(to: entry.fileURL, options: .atomic)
        }
        // Watermark the mtime of the bytes we JUST PULLED, and do it BEFORE `reload()`.
        //
        // The watermark's job is "don't bounce the identical bytes straight back up". Reading the
        // mtime AFTER reload broke that for any store whose reload MERGES rather than replaces:
        // `CollectionActivityStore.reloadFromDisk` unions the peer's events with this device's and
        // SAVES the superset, so the post-reload mtime belongs to a file that is strictly newer
        // than what the cloud has. Watermarking that value told the next pass "already pushed",
        // and the merged superset was never published — each device kept its own union privately
        // and the peers never learned the other's rows. Capturing it here means a merge-on-reload
        // legitimately leaves the file dirty, so it rides the next push exactly as it should.
        let pulledMtime = fileMtimeMs(entry.fileURL) ?? doc.modifiedAtMs
        if let seam = activeMerge(entry) {
            // The pulled bytes ARE the cloud copy now: they become the base for the next merge.
            writeBase(doc.payload, to: seam)
            knownCloudMs[entry.key] = doc.modifiedAtMs
            knownTags[entry.key] = doc.changeTag
        }
        entry.reload?()
        if let afterReload = fileMtimeMs(entry.fileURL), afterReload != pulledMtime {
            // The reload MERGED and re-saved: this file is now a superset of what the cloud holds,
            // and it must go back up. Clear the watermark outright rather than recording the
            // pre-reload mtime — the push gate is `localMs > watermark + 1`, and a merge-save lands
            // well under a millisecond after the pull for a small log (measured: ~0.35 ms at 10
            // events), so an mtime-based watermark would silently fail to clear that epsilon and
            // the superset would never publish. A cleared watermark doesn't depend on timing at all.
            pushedMtimeMs[entry.key] = nil
        } else {
            // Nothing changed on reload — watermark the bytes we just pulled so the next pass
            // doesn't bounce them straight back up.
            pushedMtimeMs[entry.key] = pulledMtime
        }
        partialKeys.remove(entry.key)
        return .applied
    }

    // MARK: - Merge documents

    /// One merge pass for a merge-synced document. Quiet passes cost nothing beyond the probe the
    /// caller already did: the cloud is unchanged since the base AND the local file is not dirty.
    ///
    /// Otherwise: fetch the cloud copy (only if it changed, or the base is missing), merge it with
    /// the flushed local file against the base, apply the merged result locally through the store,
    /// and push it CONDITIONALLY on the change tag that was fetched. A conflicting write (someone
    /// else pushed between fetch and save) refetches and merges again, up to three attempts; after
    /// that the pass defers and the file stays dirty for the next pass. Nothing is ever overwritten.
    private func syncMergeEntry(_ entry: Entry, seam: MergeSeam, cloudMs: Double?,
                                mayPush: Bool, tick: Bool = false) async throws -> MergeStep {
        let key = entry.key
        // Gated (onboarding unresolved): a merge would fold junk local content into the cloud copy,
        // so the document is left alone. Restores go through `restoreForOnboarding` (a forced pull).
        guard mayPush else { return .idle }
        let baseExists = FileManager.default.fileExists(atPath: seam.baseURL.path)
        let cloudChanged = cloudMs != nil && (cloudMs != knownCloudMs[key] || knownTags[key] == nil || !baseExists)

        guard fileMtimeMs(entry.fileURL) != nil else {
            // No local copy (fresh device): a cloud copy is simply pulled, as before.
            guard cloudMs != nil else { return .idle }
            // The erase count is taken BEFORE the fetch (see restoreForOnboarding): an erase during the fetch leaves nothing applied.
            let generation = eraseGeneration
            let erasedBefore = seam.eraseCount?()
            guard let doc = try await database.fetch(key) else { return .idle }
            if erasedSince(generation) || seam.eraseCount?() != erasedBefore { return .deferred(.busy) }
            switch try applyPull(doc, to: entry) {
            case .applied: return .pulled
            case .unreadable:
                return await showReadablePart(key, seam: seam, payload: doc.payload,
                                              stillValid: { !erasedSince(generation) && seam.eraseCount?() == erasedBefore })
            case .writeFailed: return .deferred(.busy)
            }
        }
        let localDirty = (fileMtimeMs(entry.fileURL) ?? 0) > (pushedMtimeMs[key] ?? 0) + 1
        if !cloudChanged && !localDirty { return .idle }
        let startedAt = Date().timeIntervalSince1970 * 1000
        if tick, let last = lastMergeAt[key], startedAt - last < mergeTickGapMs { return .waiting }
        lastMergeAt[key] = startedAt

        let baseData = baseExists ? try? Data(contentsOf: seam.baseURL) : nil
        // An erase after this point cancels the pass: nothing it computed may be applied, uploaded or recorded as the base.
        // "Erasing" (the pause is on) counts too, so a pass held past the pause's wait stops at its next check.
        // Both checks are kept: the generation covers every pause, and the store's own count also moves on its erase, which does not
        // depend on the pause having run.
        let generationAtStart = eraseGeneration
        let erasedAtStart = seam.eraseCount?()
        func erasedSinceStart() -> Bool { erasedSince(generationAtStart) || seam.eraseCount?() != erasedAtStart }
        var attempt = 0
        var editRetries = 0
        while attempt < 3 {
            attempt += 1
            // The cloud copy to merge against. Unchanged since the base ⇒ the base IS the cloud copy.
            var cloud: CloudDoc?
            if cloudMs == nil {
                cloud = nil                                             // nothing in the cloud yet
            } else if cloudChanged || attempt > 1 || baseData == nil {
                cloud = try await database.fetch(key)                   // nil if removed meanwhile
            } else {
                cloud = CloudDoc(key: key, payload: baseData ?? Data(), modifiedAtMs: cloudMs ?? 0,
                                 deviceName: "", changeTag: knownTags[key])
            }

            // Flush the store first, so the merge reads exactly what the user sees. The store version is
            // read right after the flush: any change after this point is an edit the merge must not overwrite.
            if erasedSinceStart() { return .deferred(.busy) }
            // A flush that fails leaves an unsaved edit in memory: the pass defers rather than merge over it.
            if seam.prepareLocal?() == false { return .deferred(.busy) }
            let version = seam.version?()
            guard let localData = try? Data(contentsOf: entry.fileURL) else { return .deferred(.busy) }
            // Only onto a store with nothing in it and no base: a partial apply replaces the whole local copy. Both the holds-nothing
            // check (it parses the whole local file) and the readable check (it parses the whole cloud copy) run in one detached hop,
            // off the main actor. The hop returns nil when the local copy holds something, and then nothing below runs. When it
            // holds nothing, the await is a suspension point, so the same checks run again after it.
            func localMovedSince() -> Bool {
                seam.version?() != version || (try? Data(contentsOf: entry.fileURL)) != localData
            }
            if let cloud, !baseExists {
                let payload = cloud.payload
                let readable: Bool? = await Task.detached(priority: .userInitiated) {
                    guard seam.holdsNothing?(localData) == true else { return nil }
                    return Self.pullReadable(seam, payload)
                }.value
                if let readable {
                    if erasedSinceStart() { return .deferred(.busy) }
                    // The local copy changed during the check: the decision above is stale, so the pass defers and the next one decides again.
                    if localMovedSince() { return .deferred(.busy) }
                    if !readable {
                        return await showReadablePart(key, seam: seam, payload: cloud.payload, stillValid: { !erasedSinceStart() })
                    }
                }
            }
            let nowMs = Date().timeIntervalSince1970 * 1000
            let context = CollectionsSyncMerge.Context(
                localDevice: Self.deviceName, cloudDevice: cloud?.deviceName ?? "",
                localModifiedAtMs: fileMtimeMs(entry.fileURL) ?? 0,
                cloudModifiedAtMs: cloud?.modifiedAtMs ?? 0, nowMs: nowMs, deviceId: DeviceIdentity.current)
            // The merge itself (parse, normalize, merge, typed-model check) runs OFF the main actor on
            // Sendable value inputs. A large library takes about half a second, and nothing in it touches
            // the store; the apply below stays on the main actor.
            let cloudPayload = cloud?.payload
            let computed = await Task.detached(priority: .userInitiated) {
                Self.computeMerge(seam: seam, base: baseData, local: localData, cloud: cloudPayload,
                                  context: context)
            }.value
            let outcome: MergeOutcome
            switch computed {
            case .merged(let merged): outcome = merged
            case .deferred(let reason): return .deferred(reason)
            }
            // Erased while the merge ran: the result is for a store that no longer exists. Drop it.
            if erasedSinceStart() {
                DiagLog.shared.log("sync", "erase during merge on \(key), pass cancelled")
                return .deferred(.busy)
            }

            // The store changed while the merge ran: the result is stale. Discard it and rerun once on the
            // edited copy; a second change defers to the next pass. The file bytes are checked too, for
            // stores that have no version (the imported-songs store writes its file on every mutation).
            // Both nil (no version counter) compares equal, so the byte check alone decides for those stores.
            let storeChanged = seam.version?() != version
                || (try? Data(contentsOf: entry.fileURL)) != localData
            if storeChanged {
                editRetries += 1
                if editRetries > 1 { return .deferred(.busy) }
                DiagLog.shared.log("sync", "edit during merge on \(key), rerunning")
                continue
            }

            // A changing merge is backed up first (see CollectionsBackups.gate). Nothing is applied or pushed unless the gate proceeds.
            if outcome.localChanged || outcome.differsFromCloud, let gate = seam.changeGate {
                switch await gate(localData, cloud?.payload, playbackActive()) {
                case .proceed: mergeBlockedReason = nil
                case .wait: return .deferred(.busy)
                case .blocked(let reason):
                    mergeBlockedReason = reason
                    DiagLog.shared.log("sync", "merge held on \(key): backup not taken")
                    return .deferred(.busy)
                }
                // The gate can take a while: an erase or an edit during it makes this result stale.
                if erasedSinceStart() { return .deferred(.busy) }
                if seam.version?() != version || (try? Data(contentsOf: entry.fileURL)) != localData { return .deferred(.busy) }
            }

            partialKeys.remove(key)
            if let cloud, !outcome.differsFromCloud {
                // The cloud already holds exactly this content: adopt it locally, push nothing.
                if outcome.localChanged, !seam.applyMerged(outcome.mergedBytes) { return .deferred(.busy) }
                writeBase(cloud.payload, to: seam)
                knownCloudMs[key] = cloud.modifiedAtMs
                knownTags[key] = cloud.changeTag
                pushedMtimeMs[key] = fileMtimeMs(entry.fileURL) ?? nowMs
                return outcome.localChanged ? .pulled : .idle
            }

            // Local first, so this device shows the merged result even if the push defers.
            if outcome.localChanged, !seam.applyMerged(outcome.mergedBytes) { return .deferred(.busy) }
            let stamp = max(nowMs, (knownCloudMs[key] ?? 0) + 1)
            let outgoing = CloudDoc(key: key, payload: outcome.pushBytes, modifiedAtMs: stamp,
                                    deviceName: Self.deviceName, changeTag: cloud?.changeTag)
            // The watermark is taken BEFORE the upload: an edit saved while the upload is in flight
            // is newer than it, so it stays dirty and rides the next pass. Reading it after the save
            // would mark that edit as already pushed and lose it.
            let uploadWatermark = fileMtimeMs(entry.fileURL) ?? stamp
            if erasing || erasedSinceStart() { return .deferred(.busy) }
            switch try await database.saveIfUnchanged(outgoing) {
            case .saved(let tag):
                // Erased while the upload was in flight: the copy is already in the cloud and cannot be recalled, but this
                // device must not record a base or a watermark after its erase. The next pass starts from no base.
                if erasedSinceStart() {
                    DiagLog.shared.log("sync", "erase during upload on \(key), base not written")
                    return .deferred(.busy)
                }
                writeBase(outcome.pushBytes, to: seam)
                knownCloudMs[key] = stamp
                knownTags[key] = tag
                pushedMtimeMs[key] = uploadWatermark
                return .pushed
            case .conflict:
                // The cloud moved between our fetch and save. Do not trust the probe next time.
                knownCloudMs[key] = nil
                DiagLog.shared.log("sync", "merge conflict on \(key), attempt \(attempt)")
                continue
            }
        }
        return .deferred(.busy)
    }

    /// A restore from a copy this build reads only in part (items a newer build wrote). The readable items become the local copy,
    /// through the store, so the applied set comes from the typed document and the unread items are never read as removals.
    /// No base is written and no cloud record is kept, so the next pass fetches the cloud copy again and merges it once it reads
    /// whole. A copy with nothing readable writes nothing and defers.
    /// `stillValid` is checked after the hop off the main actor: an erase that started while it ran must not be applied over.
    private func showReadablePart(_ key: String, seam: MergeSeam, payload: Data, stillValid: () -> Bool) async -> MergeStep {
        guard let apply = seam.applyPartial, let readable = seam.readablePart else { return .deferred(.unsupported) }
        // The readable part decodes and re-encodes the whole copy item by item: computed off the main actor.
        let part = await Task.detached(priority: .utility) { readable(payload) }.value
        guard stillValid() else { return .deferred(.busy) }
        guard let part else { return .deferred(.unsupported) }
        guard apply(part) else { return .deferred(.busy) }
        knownCloudMs[key] = nil
        knownTags[key] = nil
        pushedMtimeMs[key] = nil
        partialKeys.insert(key)
        return .pulled
    }

    /// True when this build reads a copy whole: it normalizes and parses, and the typed model keeps every value.
    /// A copy that fails this is a newer build's (or unreadable) and is never pulled as a clean restore or a base.
    nonisolated static func pullReadable(_ seam: MergeSeam, _ payload: Data) -> Bool {
        guard let copy = seam.normalize(payload) else { return false }
        return !seam.losesData(copy.json)
    }

    /// The pure half of a merge pass: parse and normalize the copies, merge them, and run the typed-model check.
    /// Says why the pass must defer: a cloud copy this build cannot read or a merge the typed model would lose (unsupported),
    /// or a local copy that cannot be read (busy).
    /// Touches no state, so it can run off the main actor.
    nonisolated static func computeMerge(seam: MergeSeam, base: Data?, local: Data, cloud: Data?,
                                         context: CollectionsSyncMerge.Context) -> MergeAttempt {
        let baseJSON = base.flatMap { seam.normalize($0) }?.json
        var cloudJSON: SyncJSON?
        if let cloud {
            // Never overwrite a cloud copy we cannot read.
            guard let copy = seam.normalize(cloud) else { return .deferred(.unsupported) }
            cloudJSON = copy.json
        }
        guard let localCopy = seam.normalize(local) else { return .deferred(.busy) }
        let localJSON = localCopy.json
        let mergedDocument = seam.merge(baseJSON, localJSON, cloudJSON, context)
        if seam.losesData(mergedDocument) { return .deferred(.unsupported) }
        let mergedBytes = mergedDocument.canonicalData
        let outgoingMerged = seam.outgoing(mergedDocument)
        let pushBytes = outgoingMerged.canonicalData
        // Compared as the seam's comparable form (expired entries count as absent), so pruning alone never pushes. When nothing
        // is expired the comparable form is the push itself, so its bytes are reused.
        let comparableMerged = seam.comparable(outgoingMerged, context.nowMs)
        let mergedComparableBytes = comparableMerged == outgoingMerged ? pushBytes : comparableMerged.canonicalData
        let cloudBytes = cloudJSON.map { seam.comparable(seam.outgoing($0), context.nowMs).canonicalData } ?? Data()
        return .merged(MergeOutcome(mergedBytes: mergedBytes, pushBytes: pushBytes,
                                    localChanged: mergedBytes != localCopy.bytes,
                                    differsFromCloud: mergedComparableBytes != cloudBytes))
    }

    /// Write the base snapshot. Errors are swallowed like the other sync state files: a missing
    /// base only makes the next merge a first-run union (safe, just noisier).
    private func writeBase(_ data: Data, to seam: MergeSeam) {
        try? data.write(to: seam.baseURL, options: .atomic)
    }

    @discardableResult
    private func push(_ entry: Entry, mtimeMs: Double) async throws -> Bool {
        guard let payload = try? Data(contentsOf: entry.fileURL) else { return false }
        try await database.save(CloudDoc(key: entry.key, payload: payload,
                                         modifiedAtMs: mtimeMs, deviceName: Self.deviceName))
        pushedMtimeMs[entry.key] = mtimeMs
        return true
    }

    private func fileMtimeMs(_ url: URL) -> Double? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return date.timeIntervalSince1970 * 1000
    }

    private func saveState() {
        let st = StateFile(pushedMtimeMs: pushedMtimeMs,
                           lastSyncAtMs: lastSyncAt.map { $0.timeIntervalSince1970 * 1000 },
                           knownCloudMs: knownCloudMs, knownTags: knownTags)
        if let data = try? JSONEncoder().encode(st) { try? data.write(to: stateURL, options: .atomic) }
    }

    /// Full local reset (Settings ▸ Storage "Erase everything" / re-onboarding): drop the
    /// in-sync watermark and delete the persisted state file, then sweep every
    /// `<name>.pre-cloud` backup that `applyPull` left in Application Support. Without this a
    /// document the user just erased would be resurrected — either re-pushed off a stale
    /// watermark or restored from its `.pre-cloud` copy. The synced docs themselves are NOT
    /// removed here (the orchestrator clears those via each store); CloudKit is untouched.
    /// File-not-found is swallowed, matching `applyPull` / `saveState`.
    func clearLocalSyncState() {
        let fm = FileManager.default
        pushedMtimeMs = [:]
        knownCloudMs = [:]
        knownTags = [:]
        partialKeys = []                 // the partly-readable state is local sync state too: an erase clears it
        unsettled = [:]
        lastMergeAt = [:]
        try? fm.removeItem(at: stateURL)
        for entry in entries {
            let backup = entry.fileURL.appendingPathExtension("pre-cloud")
            try? fm.removeItem(at: backup)
            if let seam = entry.merge { try? fm.removeItem(at: seam.baseURL) }
        }
        lastSyncAt = nil
        lastSummary = nil
        lastError = nil
    }

    private nonisolated static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        ProcessInfo.processInfo.hostName
        #endif
    }

    private static func summary(pulled: [String], pushed: [String], deferred: [(key: String, reason: DeferReason)] = []) -> String {
        var parts: [String] = []
        if !pulled.isEmpty { parts.append("pulled \(pulled.joined(separator: ", "))") }
        if !pushed.isEmpty { parts.append("pushed \(pushed.joined(separator: ", "))") }
        // Never "Everything in sync" over a document this pass did not sync.
        if let notice = deferredNotice(deferred) { parts.append(notice) }
        if parts.isEmpty { return "Everything in sync" }
        return parts.joined(separator: " · ").capitalizedFirst
    }

    /// The line for documents a pass deferred, worded by reason and naming what was deferred. It never says whether anything
    /// changed: a restore's summary says what was restored, and a deferred copy may be partly applied in some stores.
    nonisolated static func deferredNotice(_ deferred: [(key: String, reason: DeferReason)]) -> String? {
        guard !deferred.isEmpty else { return nil }
        func names(_ reason: DeferReason) -> String? {
            var out: [String] = []
            for item in deferred where item.reason == reason {
                let name: String
                switch item.key {
                case "collections": name = "playlists"
                case "imported-songs": name = "imported songs"
                default: name = "some PocketDJ data"
                }
                if !out.contains(name) { out.append(name) }
            }
            return out.isEmpty ? nil : out.joined(separator: " and ").capitalizedFirst
        }
        // Each sentence is true on its own: "Update PocketDJ" only where a copy could not be read, "will try again" only where
        // a local write or a pass stopped. Nothing is said about whether anything changed.
        var sentences: [String] = []
        if let what = names(.unsupported) { sentences.append("\(what) not synced yet. Update PocketDJ on all your devices.") }
        if let what = names(.busy) { sentences.append("\(what) not synced yet. PocketDJ will try again soon.") }
        return sentences.joined(separator: " ")
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
