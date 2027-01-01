import Foundation

/// Version stamp on the persisted snapshot — bump on breaking shape changes. A mismatched
/// (older/newer) file simply doesn't restore (`load()` → nil); it is never migrated.
let playbackSessionSchemaVersion = 1

/// Off-main, serialized, last-writer-wins JSON writer (the `MixSessionWriter` pattern): the
/// atomic file write runs on a background executor, and a monotonic `version` guard means a
/// late-arriving stale snapshot can never clobber a newer one — including the DELETE that
/// `clear()` issues (a nil payload removes the file). `markWritten` advances the watermark
/// for a write `flush()` already performed synchronously.
private actor PlaybackSessionWriter {
    private var written = 0
    func write(_ data: Data?, version: Int, to url: URL) {
        guard version > written else { return }
        written = version
        if let data {
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
    /// ENCODE-inside-the-actor variant: for a large queue (a 26k-song source playlist) the
    /// JSONEncode itself is the expensive half — encoding it on the main actor made every
    /// skip/play snapshot a main-thread stall. The snapshot value rides over (cheap COW copy);
    /// the version guard is checked again AFTER the encode so a newer write that landed while
    /// this one was encoding still wins.
    func write(snapshot: PlaybackSessionStore.Snapshot, version: Int, to url: URL) {
        guard version > written else { return }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        guard version > written else { return }
        written = version
        try? data.write(to: url, options: .atomic)
    }
    func markWritten(_ version: Int) { written = max(written, version) }
}

/// Durable Playback Sessions — the single overwrite-in-place snapshot of the app-scoped
/// `SetlistPlayer` run, written IN REAL TIME as playback happens (never at exit): the full
/// queue (played + current + up next, including shuffle order and live-queue edits such as
/// jukebox guest requests), the index cursor, and the current song's position. Force-quit or
/// restart the phone, reopen, and `SetlistPlayer.restore(from:)` rebuilds the Now Playing
/// deck exactly as it was — held, never auto-playing.
///
/// Each queue row snapshots title/artist/lengthMs so a restore is SELF-CONTAINED and instant:
/// no catalog lookup happens at launch (the catalog may not even be loaded yet). The file is
/// ~KBs (`pocketdj-playback-session.json` in Application Support); structural changes write
/// immediately, position refreshes are throttled (~5 s) while playing and immediate on a
/// pause/resume transition. `load()` is deliberately lenient — ANY decode failure returns nil
/// so a corrupt/old file can never block or crash launch.
@MainActor
final class PlaybackSessionStore {

    /// The run's origin collection. `kind` is a `PlayHistoryStore.PlaySource` rawValue
    /// (persisted token — never rename); `id` is the sequencer's `sourceSetlistId`; `name`
    /// the captured display name ("Friday Night Mix").
    struct SourceRef: Codable, Equatable {
        var kind: String
        var id: String?
        var name: String?
        /// NAVIGABLE origin collection (the Up Next header's collection button target):
        /// a `PlaySource` rawValue + the origin collection's id. Optional so pre-existing
        /// snapshots (which lack the keys) still decode and restore.
        var originKind: String?
        var originId: String?
    }

    /// One queue row — a self-contained snapshot of `SetlistPlayer.Item` (fresh `uid`s are
    /// minted on restore; a uid is per-instance row identity, not durable data).
    struct Row: Codable, Equatable {
        var songId: String
        var title: String
        var artist: String
        var lengthMs: Int?
        var repeatCount: Int?
        /// Edition override (`SongVariant` rawValue) for a cleanOnly-substituted row.
        /// Optional/defaulted — additive, `playbackSessionSchemaVersion` stays 1, so
        /// pre-existing session files (which lack the key) still restore. Without this
        /// a relaunch restore of a cleanOnly set would silently play explicit editions.
        var variant: String? = nil
        /// Was `variant` a content RESTRICTION (clean-only) rather than the global
        /// prefer-explicit preference? Same additive-optional discipline as `variant`; without
        /// it a restored clean-only run would be allowed to fall back to an explicit-edition
        /// file when its clean rip is missing (`EditionPolicy.Decision.allowsStoredFallback`).
        var editionLocked: Bool? = nil
        /// Pocket Wheel run provenance (`SetlistPlayer.Item.plan`). Additive-optional — the
        /// mix-deck-loop "optional fields, no schema bump" lesson.
        var plan: SetlistPlayer.PlanTag? = nil
        /// The Apple Music store id when the catalog knows it — rides REMOTE (SharePlay) rows
        /// only, so a device without this songId can still play the track through its own
        /// Apple Music. Additive-optional like the fields above; never written by the session.
        var appleMusicId: String? = nil
        /// LEGACY (1.0.5 betas): "the listener placed this row" on ANY row. Read-only now — a
        /// restore maps it to `djUserNext` only on the next-up row; never written again.
        var djPlaced: Bool? = nil
        /// DJ Mode: the listener's NEXT-UP pick (`SetlistPlayer.Item.djUserNext`) — held next
        /// across a relaunch too. Additive-optional; nil = not a pick.
        var djUserNext: Bool? = nil
        /// SMART SHUFFLE: a sprinkled recommendation row. Additive-optional; nil = a source row.
        var smartRec: Bool? = nil
        /// A clean stamp the Clean versions chip made (np-filters §8.3), so turning the chip off clears exactly it.
        var sessionClean: Bool? = nil
        /// The row's identity (`SetlistPlayer.Item.uid`), so set-aside anchors still point at it after a relaunch.
        var uid: UUID? = nil
        /// The edition the row had before a Clean lock (`SetlistPlayer.Item.preLock`), back when the chip turns off.
        var preLock: PreLockRow? = nil
    }

    /// The pre-lock edition of a row (np-filters R2). Additive-optional, like the Row fields around it.
    struct PreLockRow: Codable, Equatable {
        var variant: String?
        var editionCatalogId: String?
    }

    /// A row the listening filters have set aside (np-filters §8.2), with the anchor it returns after.
    struct SetAsideRow: Codable, Equatable {
        var row: Row
        var anchor: UUID
        var black: Bool
        var clean: Bool
    }

    struct Snapshot: Codable, Equatable {
        var schemaVersion: Int = playbackSessionSchemaVersion
        /// Identity of ONE run — fresh per `play()`, re-adopted by a restore.
        var sessionId: String
        var source: SourceRef
        var queue: [Row]
        /// Rows the listening filters set aside (np-filters §8.2). Additive-optional: nil or empty = none.
        var setAside: [SetAsideRow]? = nil
        /// The cursor: `queue[0..<index]` = played this run, `queue[index]` = current.
        var index: Int
        /// Position within the CURRENT song (ms from the song's own 0:00 — never a
        /// shared-album-file offset), so restore can resume mid-song.
        var positionMs: Int
        var isPlaying: Bool
        /// Whole-session repeat mode (`RepeatMode` rawValue). Optional/defaulted so pre-existing
        /// snapshots (written before this field) still decode without a schema bump — the same
        /// forward-compat discipline `SourceRef.originKind/originId` follow.
        var repeatMode: String? = nil
        /// Whether the running queue's upcoming tail is live-shuffled. Optional/defaulted so
        /// pre-existing snapshots still decode.
        var shuffleEnabled: Bool? = nil
        /// The three-state shuffle mode (`ShuffleMode` rawValue). Additive-optional; `shuffleEnabled`
        /// is still written so an older build restores the boolean. Restore reads
        /// `shuffleMode ?? (shuffleEnabled ? "shuffle" : "off")`.
        var shuffleMode: String? = nil
        /// The listening session's learned skip / listen signals (SMART shuffle only), so a
        /// relaunch inside the same session keeps them. Additive-optional.
        var smartShuffle: SmartShuffleSession? = nil
        /// The session's Stem Lock + the stem set it carries (`StemLockState`). Optional/defaulted
        /// like the two above (nil = lock off), so no schema bump.
        var stemLock: StemLockState? = nil
        /// The session's NOW PLAYING MIX MODE (np-mix-mode §4.6) — optional/defaulted like the
        /// Stem Lock (nil = off), so no schema bump. The flag only: buffers are per device.
        var npMixMode: NPMixModeState? = nil
        /// The session's FX LOCK + the effects it carries (`FXLockState`) — optional/defaulted
        /// like the Stem Lock (nil = lock off), so no schema bump.
        var fxLock: FXLockState? = nil
        /// The session's NOW PLAYING DJ MODE (np-dj-mode §1) + the selector's wave / pocket state —
        /// optional/defaulted like Mix Mode (nil = off), so no schema bump. Restored HELD.
        var djMode: DJModeState? = nil
        /// The session's "Black artists only" switch (`SetlistPlayer.blackOnlySession`). Optional and
        /// absent ⇒ off, so pre-feature snapshots decode unchanged. No schema bump.
        var blackOnlySession: Bool? = nil
        /// The Now Playing listening filters' chip choices for THIS session (np-filters §8.1). nil = untouched:
        /// the playing collection's saved setting decides. Optional, so older snapshots decode with both absent.
        var blackOnlyChoice: FilterChoice? = nil
        var cleanOnlyChoice: FilterChoice? = nil
        /// Epoch ms of the last write (informational — a session never expires on its own).
        var updatedAt: Double
    }

    /// Min seconds between position-only writes while playing (injectable for tests).
    var positionWriteInterval: TimeInterval = 5

    private let fileURL: URL
    /// The on-disk document CloudSyncService syncs (registration reads the SAME URL the
    /// store was constructed with — never re-derives it, so fixture seams stay intact).
    var syncFileURL: URL { fileURL }
    private let writer = PlaybackSessionWriter()
    /// The in-memory truth of the current run's snapshot (nil = no active session).
    private var current: Snapshot?
    private var version = 0
    private var lastWriteAt: TimeInterval = 0

    /// NO disk read here — construction happens in `PocketDJApp.init()`, before the first
    /// frame (the visionOS first-frame lesson). The snapshot is READ later, by `load()`
    /// from RootView's launch task.
    init(fileURL: URL = PlaybackSessionStore.defaultURL()) {
        self.fileURL = fileURL
    }

    nonisolated static func defaultURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-playback-session.json")
    }

    /// Under UI tests use an isolated, freshly-cleared file (deterministic, never touches the
    /// user's real session — and existing UI tests see no leftover deck). Mirrors
    /// `MixSessionStore.launchURL` / `PlayHistoryStore.launchURL`.
    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-playback-session.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    // MARK: - Writes

    /// A STRUCTURAL change (play, index move, live-queue edit) — persists immediately.
    func save(_ snapshot: Snapshot, now: TimeInterval = Date().timeIntervalSince1970) {
        current = snapshot
        current?.updatedAt = now * 1000
        writeNow(at: now)
    }

    /// A position/play-state refresh for the CURRENT session. Throttled to one write per
    /// `positionWriteInterval` while playing; a pause/resume TRANSITION writes immediately
    /// (the position a restore resumes at must be the paused one, not up to 5 s stale).
    /// Steady paused state writes nothing (the position can't move). No-op when no session
    /// is active (`save`/`load-adopt` establish one).
    func updatePosition(ms: Int, isPlaying: Bool, now: TimeInterval = Date().timeIntervalSince1970) {
        guard var snap = current else { return }
        let wasPlaying = snap.isPlaying
        snap.positionMs = ms
        snap.isPlaying = isPlaying
        snap.updatedAt = now * 1000
        current = snap
        if isPlaying != wasPlaying {
            writeNow(at: now)
        } else if isPlaying, now - lastWriteAt >= positionWriteInterval {
            writeNow(at: now)
        }
    }

    /// End of the session (stop / natural end-of-set): forget it and delete the file — a
    /// finished set must not rehydrate on the next launch.
    func clear() {
        current = nil
        version += 1
        let v = version
        let url = fileURL
        let w = writer
        Task { await w.write(nil, version: v, to: url) }
    }

    // MARK: - Read

    /// The current + next `ahead` rows of the live (or, before any restore ran, the PERSISTED)
    /// session — row ids and edition-variant ids. The temporary-asset sweep spares these, so a
    /// cold-launch sweep that runs before `SetlistPlayer.restore` can't delete what the restored
    /// session is about to play. A few-KB read at most; never throws.
    func windowSongIds(ahead: Int) -> Set<String> {
        guard let snap = current ?? load(), snap.index >= 0, snap.index < snap.queue.count else { return [] }
        var ids = Set<String>()
        for row in snap.queue[snap.index..<min(snap.queue.count, snap.index + 1 + max(0, ahead))] {
            ids.insert(row.songId)
            if let v = row.variant.flatMap(SongVariant.init(rawValue:)) {
                ids.insert(SongVariant.variantId(row.songId, v))
            }
        }
        return ids
    }

    /// The persisted snapshot, or nil. LENIENT: any read/decode failure, a schema-version
    /// mismatch, or an empty queue → nil — never throws, never blocks launch on repair.
    func load() -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data),
              snap.schemaVersion == playbackSessionSchemaVersion,
              !snap.queue.isEmpty
        else { return nil }
        return snap
    }

    /// Force-persist now (scene → background). SYNCHRONOUS (encode + atomic write inline) so
    /// an OS suspension right after `.background` can't drop the latest position — then the
    /// writer watermark advances so an in-flight async save carrying an older snapshot can't
    /// regress what was just written (the `MixSessionStore.flush` doctrine).
    func flush(now: TimeInterval = Date().timeIntervalSince1970) {
        guard let current else { return }
        version += 1
        let v = version
        lastWriteAt = now
        var snap = current
        snap.updatedAt = now * 1000
        self.current = snap
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: fileURL, options: .atomic)
        }
        let w = writer
        Task { await w.markWritten(v) }
    }

    // MARK: - Test seam

    /// UI-test seam: when `PDJ_SEED_PLAYBACK_SESSION` is set, write a canned mid-set snapshot
    /// (3 rows, index 1, 42 s in, was playing) to the session file — so a UI test can launch
    /// "as if" the app was killed mid-set and assert the restored deck. Exercises the REAL
    /// load path (the file on disk is what restores). No-op outside the seam.
    func seedFixtureIfRequested() {
        guard let mode = ProcessInfo.processInfo.environment["PDJ_SEED_PLAYBACK_SESSION"] else { return }
        if mode == "showcase" { seedShowcaseSnapshot(); return }
        let snap = Snapshot(sessionId: "pses_fixture",
                            source: SourceRef(kind: "playlist", id: "pls_fixture", name: "Warmup"),
                            queue: [
                                Row(songId: "sng_1", title: "Neon", artist: "Aria", lengthMs: 200_000, repeatCount: nil),
                                Row(songId: "sng_2", title: "Pulse", artist: "Aria", lengthMs: 210_000, repeatCount: nil),
                                Row(songId: "sng_3", title: "Drift", artist: "Cass", lengthMs: 190_000, repeatCount: nil),
                            ],
                            index: 1, positionMs: 42_000, isPlaying: true,
                            updatedAt: Date().timeIntervalSince1970 * 1000)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// The showcase set's rows — shared with the Remote tab's `PDJ_SEED_REMOTE=showcase` seed.
    nonisolated static let showcaseRows: [Row] = [
        Row(songId: "sng_5", title: "Golden Hour", artist: "Aria",
            lengthMs: 222_926, repeatCount: nil),
        Row(songId: "sng_24", title: "Tidal", artist: "Luna Vale",
            lengthMs: 328_706, repeatCount: nil),
        Row(songId: "sng_23", title: "Sleepwalker's Waltz", artist: "Luna Vale",
            lengthMs: 288_704, repeatCount: nil),
        Row(songId: "sng_2", title: "Afterglow", artist: "Aria",
            lengthMs: 292_964, repeatCount: nil),
        Row(songId: "sng_21", title: "Featherweight", artist: "Luna Vale",
            lengthMs: 162_351, repeatCount: nil),
    ]

    /// App Store screenshot snapshot (`PDJ_SEED_PLAYBACK_SESSION=showcase`): a real set from the
    /// `screenshot-index` catalog, parked mid-track with two songs already played and two still to
    /// come — so the deck shows a title, a swept tonearm, "Previously played" and a populated
    /// "Up next" instead of an idle platter.
    ///
    /// `index` lands on `sng_5`, which `PDJ_SEED_BURNS=showcase` gives a full-length body, so the
    /// driver can press ▶ and get GENUINE playback: a spinning record, a live progress sweep and a
    /// ⏸ glyph, none of it faked (`restore(from:)` alone leaves the deck held at 0:00).
    private func seedShowcaseSnapshot() {
        let snap = Snapshot(
            sessionId: "pses_showcase",
            source: SourceRef(kind: "playlist", id: "pls_showcase", name: "Golden Hour Rooftop"),
            queue: Self.showcaseRows,
            // index 0 — the set starts HERE on purpose. The expanded deck's "Previously played"
            // flank is unconditional (no toggle), and at full height its header scrolls up under
            // the floating ＋ button and visibly collides with it; with nothing played the flank
            // renders empty, the record cluster centres, and Up Next still carries the queue.
            index: 0, positionMs: 97_000, isPlaying: true,
            updatedAt: Date().timeIntervalSince1970 * 1000)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: - Internals

    /// Immediate, versioned write of the in-memory snapshot; BOTH the encode and the I/O are
    /// off-main (see the writer's `write(snapshot:)` doc — encoding a huge queue inline here
    /// was a per-skip main-thread stall).
    private func writeNow(at now: TimeInterval) {
        guard let current else { return }
        version += 1
        let v = version
        lastWriteAt = now
        let url = fileURL
        let w = writer
        let snap = current
        Task { await w.write(snapshot: snap, version: v, to: url) }
    }
}
