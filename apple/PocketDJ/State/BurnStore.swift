import AVFoundation
import Foundation
import Observation

/// App-side BURN (Feature 2): a SERIAL, one-by-one download queue that persists each
/// song's durable mp3 PLUS a human-readable `.txt` metadata sidecar into app-managed
/// storage, recording each item in a versioned local index — the machine-readable
/// source of truth a FUTURE offline player / live-mixer will enumerate.
///
/// Offline playback and live mixing are explicitly NOT implemented here; this only
/// establishes the download queue + local persistence + sidecar layer they consume.
///
/// Design notes (resolving the reviewer issues baked into the spec):
///   • Files are keyed by songId (digital → `<songId>.mp3`) / albumId (analog →
///     `<albumId>.mp3`, ONE shared file per album), so no Artist-Title collisions and
///     no N duplicate whole-album downloads.
///   • Burn NEVER blocks on the 30-min rip-on-demand path — it downloads ONLY songs
///     already in the manifest (`RipsStore.downloadDataIfCached`); not-yet-ripped songs
///     are reported and optionally enqueued via `RipsStore.ripCollection` for a later pass.
///   • The burn INDEX (pocketdj-burns.json) carries the analyzed bpm/key/camelot/
///     durationMs/startMs actually used (preferring the ManifestEntry over the catalog),
///     so a consumer reads it directly instead of parsing the prose `.txt`.
///   • Mirrors CollectionsStore/EditsStore durable-JSON persistence (atomic save,
///     decode-on-init, PDJ_USE_FIXTURE test seam).
@MainActor
@Observable
final class BurnStore {
    /// Per-item lifecycle state.
    enum State: String, Codable { case queued, downloading, ready, error }

    /// One burned (or attempted) track. The MACHINE-READABLE record a future offline
    /// player / live-mixer reads — it carries the analyzed values + the analog seek
    /// offset, so consumers never parse the prose sidecar.
    struct BurnItem: Codable, Identifiable, Equatable {
        var songId: String
        var title: String
        var artist: String
        /// `<songId>.mp3` (digital) or `<albumId>.mp3` (analog, shared across the album).
        var audioFileName: String
        /// `<songId>.txt`.
        var sidecarFileName: String
        /// "analog" | "digital".
        var source: String
        var bpm: Double?
        var musicalKey: String?
        var camelot: String?
        var durationMs: Int?
        /// Analog: the seek offset within the shared album mp3 (nil for digital).
        var startMs: Int?
        var bytes: Int
        /// From the ManifestEntry (when present) — staleness check vs. `downloadedAt`.
        var rippedAt: Double?
        var downloadedAt: Double
        var state: State
        var error: String?
        /// Feature 2 (burnt-music FOLDER): whether this item's files were written to the
        /// app-managed Application Support `burns/` dir (true) vs. the user-picked folder
        /// (false). Each item is resolved against the dir it was ACTUALLY written to, so a
        /// later folder switch never mis-resolves or prunes an item against the wrong dir.
        /// Optional for backward-compat decode of older index json — coalesced nil → true
        /// (every pre-feature burn lives in Application Support).
        var wasAppStorage: Bool?
        /// ANALOG cut export: the individual per-song cut chunk's filename in the burn folder
        /// (paired with the per-song sidecar) — the single-track view for DJ software, alongside
        /// the whole-album backcase. nil ⇒ no cut exported. `cutDownloadedAt` is the S3
        /// Last-Modified epoch-ms at download, so a later burn re-pulls when the S3 cut is newer
        /// (the manual-recut auto-repull). Both optional for back-compat decode.
        var cutFileName: String? = nil
        var cutDownloadedAt: Double? = nil
        /// An explicit download is replacing an older RECORDING of this song, since this time
        /// (epoch ms). What was made from the old audio is dropped when the new file lands.
        var replacingSince: Double? = nil
        /// The library date this file was checked against and found to be the same recording: a library
        /// that was copied elsewhere dates every file anew. `rippedAt` stays, so stems keep their age.
        var sameAsRippedAt: Double? = nil

        var id: String { songId }
    }

    /// The persisted, versioned index document.
    struct Document: Codable {
        var schemaVersion: Int = burnSchemaVersion
        var items: [BurnItem] = []
        /// Songs the user asked to download that weren't ripped yet — the rip was started and the
        /// burn owes them. ADDITIVE-OPTIONAL so an older document decodes unchanged.
        var pendingAfterRip: [PendingBurn]? = nil
        /// Assets the BUFFER lane created (np-mix-mode §3.1). ADDITIVE-OPTIONAL: no
        /// `burnSchemaVersion` bump, and an older document decodes with NO holds — i.e. every
        /// file already on the device stays pinned. Absence of a hold = pinned, always.
        var temporaryHolds: [TemporaryHold]? = nil
        /// Boundary corrections this device has taken over (see `Realignment`). ADDITIVE-OPTIONAL.
        var realignments: [Realignment]? = nil
    }

    /// A song on a vinyl side whose boundaries were CORRECTED in the library after files were
    /// saved from it (`ManifestEntry.realignedAt`; docs/design/np-dj-mode.md §5b). Everything cut
    /// from the old boundaries (the per-song cut, stems, beat grid) belongs to the old start, so
    /// the start and those files change over together, once: the saved start moves to the
    /// corrected one and every derived file already on disk counts as absent from then on. The
    /// files stay where they are until their replacements are in hand.
    /// Also written when a DIGITAL song's saved file is replaced by a newer recording: same rule
    /// for its stems and beat grid, with the recording's `rippedAt` as the marker.
    struct Realignment: Codable, Equatable {
        var songId: String
        /// The library's `realignedAt` this device follows.
        var marker: Double
        /// When this device changed over (epoch ms): a derived file older than this is the old cut's.
        var followedAt: Double
    }

    /// TEMPORARY HOLD (docs/design/np-mix-mode.md §3): the assets of ONE song id that the
    /// buffer lane downloaded on its own (Stem Lock prefetch today; Mix Mode in phase 2). Only
    /// what the lane CREATED is listed — a file that was already on disk is never added — and
    /// the expiry sweep deletes exactly these, nothing else. Promotion (`pin`) drops the hold
    /// and keeps the files. Per device: the ledger is not cloud-synced.
    struct TemporaryHold: Codable, Equatable, Identifiable {
        var id: String { songId }
        /// The id the files are named under (variant-aware: an audio hold is keyed by the burn
        /// ledger's id, a stem hold by the stem id — the two can differ for a substituted row).
        var songId: String
        /// The burned audio (ledger row + sidecar) was created by the buffer lane.
        var audio: Bool
        /// Stem parts the buffer lane created.
        var stemParts: [String]
        /// Reserved (phase 2): a Caches/mixstream analog cut played via the prefetched-cut seam.
        var cutFile: String? = nil
        var createdAtMs: Double
        /// FIXED at landing (Q3): `createdAtMs + TTL`. A later asset landing for the same song
        /// moves it LATER, never earlier (the newest asset gets its full window).
        var expiresAtMs: Double
        /// Bytes credited to the audio file at creation (cap planning reads the ledger, never
        /// the disk). For a shared analog side only the creator credits it.
        var audioBytes: Int? = nil
        /// Bytes per stem part at creation.
        var stemBytes: [String: Int]? = nil
        /// Stem parts written to the USER-picked burn folder (the rest live in app storage) —
        /// the sweep deletes each part from the root it was actually written to, never a
        /// same-named explicit copy in the other root.
        var stemPartsInUserFolder: [String]? = nil
        /// The user-picked folder (standardized path) the user-folder assets above were written
        /// to. The sweep deletes a user-folder asset ONLY while that same folder is the active
        /// one — after a folder switch a same-named file in the NEW folder is not ours, so the
        /// asset is released (kept, pinned) instead.
        var userFolderPath: String? = nil
        /// FILE identity of each user-folder asset this hold lists: file name → its modification
        /// time (epoch ms) when the buffer lane wrote it. The sweep deletes a user-folder file only
        /// while it is still THAT file — one rewritten since (another device's download into a
        /// shared folder, a user edit) is not ours any more and is released (kept). nil for app
        /// storage and for holds written before 2026-11-02 (path + folder checks only).
        var userFolderFiles: [String: Double]? = nil

        /// The bytes this hold accounts for (cap planning / the Storage section).
        var bytes: Int {
            (audio ? (audioBytes ?? 0) : 0)
                + stemParts.reduce(0) { $0 + (stemBytes?[$1] ?? 0) }
        }
        var isEmpty: Bool { !audio && stemParts.isEmpty && cutFile == nil }
    }

    /// Who is asking for an asset (np-mix-mode §3.3).
    enum AssetOrigin: Equatable {
        /// An EXPLICIT Download / Mix action (the label is the reason in the `[storage]` log).
        /// Pins whatever it touches — including files that are already on disk.
        case explicit(String)
        /// The buffer lane (speculative prefetch): creates a temporary hold for what it creates.
        case buffer
        /// Neither (legacy permanent behaviour, no pin): the Now Playing stems toggle — a
        /// control touch, which the design does not count as an explicit action.
        case incidental

        var isExplicit: Bool { if case .explicit = self { return true } else { return false } }
        /// Join rule: explicit wins; incidental (permanent) beats buffer (temporary).
        func merged(with other: AssetOrigin) -> AssetOrigin {
            if isExplicit { return self }
            if other.isExplicit { return other }
            if self == .incidental || other == .incidental { return .incidental }
            return .buffer
        }
    }

    /// A download the user asked for before the song existed as a file. Persisted, because the rip
    /// can take minutes and the user will leave the screen — and the app — while it runs. Carrying
    /// title/artist means the burn needs no catalog lookup when it finally fires.
    struct PendingBurn: Codable, Equatable, Identifiable {
        var id: String { songId }
        var songId: String
        var title: String
        var artist: String
        var requestedAtMs: Double
    }

    /// Bulk progress for the collection UI ({done,total,label}); nil when idle.
    struct Progress: Equatable {
        var done: Int
        var total: Int
        var label: String
    }

    /// The outcome of a `burn(...)` run, for the partial-success summary.
    struct BurnResult: Equatable {
        var burned = 0          // newly downloaded + persisted (or already ready)
        var notRipped = 0       // skipped — not in the manifest yet
        var failed = 0          // per-item download/write errors
        var total = 0
        var outOfSpace = false  // disk filled — remaining items aborted
        var folderUnavailable = false // the chosen burnt-music folder couldn't be written
        var stopped = false     // the user pressed STOP — remaining items not attempted
        var stemmedSongs = 0    // songs whose 4 stems are now fully on-disk (offline-mixable)
        var beatGridded = 0     // songs whose per-beat grid sidecar is now on-disk (offline beat pulse)
    }

    // MARK: Observed state

    private(set) var items: [String: BurnItem] = [:] {
        // Any items change invalidates the resolved-URL memo below (a burn landing, a delete,
        // a relaunch load) — the memo must never outlive the record set it was built against.
        didSet { localURLMemo = [:] }
    }
    /// Per-song memo of `localURL(forSong:)` — that resolver does a security-scoped bookmark
    /// resolution + `fileExists` PER CALL, and every rendered row's `hasBurnedFile` calls it
    /// per render: 150 windowed rows × 3+ syscalls on every rips-store tick was a steady
    /// idle-stall amplifier. `nil` values are cached too (the common no-burn case). Staleness
    /// bound: an EXTERNAL purge of a cached-present file isn't seen until the next items
    /// change — the moment of use re-resolves via `localURLForPlayback`, which stays uncached.
    @ObservationIgnored private var localURLMemo: [String: URL?] = [:]
    /// Drives the collection screen's progress UI; nil when no burn is running.
    private(set) var progress: Progress?
    /// Live BACKGROUND-burn progress (enqueued, finished) for the current run, MIRRORED from the
    /// coordinator on the main actor. The collection overlay reads THIS `@Observable` value (this
    /// store is `@MainActor @Observable`) rather than the coordinator's `progressSnapshot` — the
    /// coordinator is a plain `NSObject` (background-session delegate), so a view bound to it would
    /// never re-render as each download finishes (the "burning number doesn't update" bug). (0,0)
    /// when idle / between runs (`beginRun` republishes 0,0).
    private(set) var backgroundProgress: (enqueued: Int, finished: Int) = (0, 0)

    /// Feature 1 (STOP burn): set by `requestStop()`; checked at the TOP of each burn-loop
    /// iteration (never mid-item, so each item is fully written+recorded or never started —
    /// no orphan sidecar). Reset at the start of every `burn(...)` run.
    private(set) var stopRequested = false

    private let fileURL: URL
    /// Catalog lookup wired at launch (mirrors CollectionsStore.app) so the sidecar can
    /// resolve the IndexSong / IndexAlbum for a songId.
    var lookup: ((String) -> (song: IndexSong?, album: IndexAlbum?))?

    /// Feature 2 (burnt-music FOLDER): supplies the security-scoped bookmark for the
    /// user-picked burn folder. `nil` in tests / before wiring → app-storage fallback.
    var settings: SettingsStore?

    /// TEST SEAM: overrides the app-managed burns root (`RipsStore.burnsDirectory()`) so
    /// the storage tests (bulk delete / usage / prune) are hermetic and can never touch
    /// this machine's real burned files. nil in production.
    @ObservationIgnored var appBurnsDirOverride: URL?
    private func appBurnsDir() -> URL? { appBurnsDirOverride ?? (try? RipsStore.burnsDirectory()) }

    private let rips: RipsStore

    /// ADDITIVE fan-out (collection mix downloader): fired AFTER a background burn download is
    /// finalized (`finalizeBurn` upserted the `.ready` item + saved), with the landed byte count.
    /// Distinct from the coordinator's single-subscriber `onBurnFinalized` wiring (`wireTransfers`),
    /// which THIS store owns — downstream observers hook here instead of clobbering that. nil-safe;
    /// unset in every existing test (byte-for-byte unchanged behavior).
    var onAnyBurnFinalized: ((_ songId: String, _ bytes: Int) -> Void)?

    /// Feature (backgrounded burning): when set, `burn(...)` hands each song to a BACKGROUND
    /// download task (via the coordinator) that survives suspend, persisting the `.downloading`
    /// item IMMEDIATELY and finalizing each `.ready` item from the delegate callback. When nil
    /// (all existing tests), `burn(...)` uses today's in-process serial loop unchanged.
    let transfers: TransferCoordinator?

    init(rips: RipsStore, transfers: TransferCoordinator? = nil,
         fileURL: URL = BurnStore.defaultURL(),
         legacyFileURL: URL? = BurnStore.legacyLedgerURL()) {
        self.rips = rips
        self.transfers = transfers
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let doc = try? JSONDecoder().decode(Document.self, from: data) {
            items = Dictionary(doc.items.map { ($0.songId, $0) }, uniquingKeysWith: { first, _ in first })
            pendingAfterRip = Dictionary((doc.pendingAfterRip ?? []).map { ($0.songId, $0) },
                                         uniquingKeysWith: { first, _ in first })
            temporaryHolds = Dictionary((doc.temporaryHolds ?? []).map { ($0.songId, $0) },
                                        uniquingKeysWith: { first, _ in first })
            realignments = Dictionary((doc.realignments ?? []).map { ($0.songId, $0) },
                                      uniquingKeysWith: { first, _ in first })
        } else if let legacyFileURL,
                  let data = try? Data(contentsOf: legacyFileURL),
                  let doc = try? JSONDecoder().decode(Document.self, from: data) {
            // Ledger re-home (task #53): nothing at the new (Caches) path but a pre-#53
            // ledger exists in App Support (tvOS SIMULATOR installs; any TV whose App
            // Support happened to work) — adopt it once and re-persist at the new home.
            // The legacy file is deliberately left in place (read-only migration: if this
            // build is rolled back, the old build still finds its ledger).
            items = Dictionary(doc.items.map { ($0.songId, $0) }, uniquingKeysWith: { first, _ in first })
            pendingAfterRip = Dictionary((doc.pendingAfterRip ?? []).map { ($0.songId, $0) },
                                         uniquingKeysWith: { first, _ in first })
            save()
        }
        rips.onManifestLoaded = { [weak self] in
            self?.followRealignments()
            self?.refreshReplacedRips()
        }
        // Wire the coordinator's finalize hooks back to this store (the delegate calls these on
        // the main actor when a background download finishes / fails). `wireTransfers()` also
        // supplies the burn-folder bookmark the nonisolated delegate re-resolves.
        wireTransfers()
        seedForUITestsIfRequested()
    }

    /// Testing seam: `PDJ_SEED_BURNS=1` (alongside PDJ_USE_FIXTURE) writes a real 2 s tone
    /// as the burned file for every fixture song, so a UI test can drive AUDIO THAT ACTUALLY
    /// PLAYS on a Simulator with no network, no rip server, and no Apple Music subscription.
    /// Without it the fixture catalog resolves to no source at all, which is exactly why the
    /// puzzle round test had to run under `PDJ_HOLD_PLAYBACK` and could assert nothing about
    /// playback. No-op in normal use.
    private func seedForUITestsIfRequested() {
        let env = ProcessInfo.processInfo.environment
        // BOTH vars required: the fixture flag is what redirects this store to a throwaway
        // index (`launchURL`), so seeding can never write tone files into a real library.
        let mode = env["PDJ_SEED_BURNS"]
        guard mode == "1" || mode == "showcase", env["PDJ_USE_FIXTURE"] != nil,
              let dir = appBurnsDir() else { return }
        if mode == "showcase" {
            seedShowcaseBurns(dir: dir)
            return
        }
        // A SUBSET on purpose, not all 7. If every fixture song had audio, a round would
        // sound fine even with the playability filter removed, and the UI test that asserts
        // "the card on screen plays" would stay green against the broken sampler. With a mix,
        // an unfiltered draw lands on a silent card and the test goes red — which is the only
        // reason to have the test.
        for i in [2, 3, 5, 7] {
            let songId = "sng_\(i)"
            // `.wav`, NOT `.mp3`: AVAudioFile picks its writer from the EXTENSION and cannot
            // write mp3, so a `.mp3` name silently produced no file and seeded nothing.
            let file = "\(songId).wav"
            let url = dir.appendingPathComponent(file)
            guard Self.writeSeedTone(to: url, seconds: 2.0) > 0 else { continue }
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            items[songId] = BurnItem(
                songId: songId, title: "Fixture \(i)", artist: "Fixture",
                audioFileName: file, sidecarFileName: "\(songId).txt", source: "digital",
                bpm: nil, musicalKey: nil, camelot: nil, durationMs: 2_000, startMs: nil,
                bytes: bytes ?? 0, rippedAt: nil, downloadedAt: now, state: .ready,
                error: nil, wasAppStorage: true)
        }
        save()
    }

    /// App Store screenshot burns (`PDJ_SEED_BURNS=showcase`): the exact `screenshot-index` songs
    /// the Mix and Now Playing showcases put on a deck, each with its REAL catalog title/artist/
    /// BPM/key and a tone as long as the real track.
    ///
    /// Full length is not cosmetic: `MixEngine.loadFile` takes the deck's duration from the AUDIO
    /// FILE, so a 2 s tone renders "0:00 / 0:02" under a title claiming 2:44, and any seeded
    /// playhead past 2 s gets clamped to the end. The tone is also amplitude-MODULATED with a
    /// song-shaped envelope, because `WaveformExtractor` normalizes against the loudest bucket —
    /// a constant-amplitude tone yields 200 identical buckets, i.e. a solid block where the
    /// waveform should be.
    private func seedShowcaseBurns(dir: URL) {
        // Catalog truth for the showcase songs (screenshot-index.json). Deck/queue-head tracks get
        // a full-length body; the rest only have to resolve, so they stay short and cheap.
        let songs: [(id: String, title: String, artist: String, bpm: Double, key: String,
                     camelot: String, ms: Int, full: Bool)] = [
            // Mix — deck A / deck B: a genuine harmonic pair (both 1A, 122.6 vs 124.0 BPM).
            ("sng_16", "Elevator to the Moon", "DJ Meridian West", 122.6, "Ab minor", "1A", 164_663, true),
            ("sng_18", "Midnight Lemonade", "DJ Meridian West", 124.0, "Ab minor", "1A", 318_519, true),
            // Now Playing — the track on the deck.
            ("sng_5", "Golden Hour", "Aria", 124.3, "G major", "9B", 222_926, true),
            // Auto-DJ queue + Up Next rows.
            // Terrace Groove is the Auto-DJ's next load (onto the deck a Skip frees): full length so
            // a mid-crossfade capture never shows a 0:02 blip with a solid-block waveform.
            ("sng_17", "Terrace Groove", "DJ Meridian West", 122.1, "F# minor", "11A", 205_307, true),
            ("sng_19", "Skyline Shuffle", "DJ Meridian West", 122.0, "E minor", "9A", 297_159, false),
            ("sng_20", "Fifth Floor Funk", "DJ Meridian West", 127.2, "F# minor", "11A", 254_700, false),
            // Tidal is Now Playing's NEXT row: full length so a DJ Mode ⏭ (a 15 s skip mix) has a
            // real incoming body to crossfade, tempo-match and level into.
            ("sng_24", "Tidal", "Luna Vale", 101.6, "Ab minor", "1A", 328_706, true),
            ("sng_23", "Sleepwalker's Waltz", "Luna Vale", 109.9, "E major", "12B", 288_704, false),
            ("sng_2", "Afterglow", "Aria", 119.4, "B major", "1B", 292_964, false),
            ("sng_21", "Featherweight", "Luna Vale", 94.8, "Db minor", "12A", 162_351, false),
        ]
        for s in songs {
            let file = "\(s.id).wav"
            let url = dir.appendingPathComponent(file)
            // 22.05 kHz mono keeps a full 5-minute body around 13 MB — the body is only ever a
            // meter/waveform carrier, so fidelity is irrelevant and the simulator's temp dir
            // shouldn't carry 4× that for nothing.
            let seconds = s.full ? Double(s.ms) / 1000.0 : 2.0
            guard Self.writeSeedTone(to: url, seconds: seconds,
                                     sr: s.full ? 22_050 : 44_100,
                                     shaped: s.full) > 0 else { continue }
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            items[s.id] = BurnItem(
                songId: s.id, title: s.title, artist: s.artist,
                audioFileName: file, sidecarFileName: "\(s.id).txt", source: "digital",
                bpm: s.bpm, musicalKey: s.key, camelot: s.camelot,
                durationMs: s.ms, startMs: nil,
                bytes: bytes ?? 0, rippedAt: nil, downloadedAt: now, state: .ready,
                error: nil, wasAppStorage: true)
        }
        save()
    }

    /// A 2 s 440 Hz tone (LPCM) — the seeded burn's audio body. Returns the frames written.
    private static func writeSeedTone(to url: URL, seconds: Double,
                                      sr hz: Double = 44_100, shaped: Bool = false) -> Int64 {
        let sr = hz
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sr,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        try? FileManager.default.removeItem(at: url)
        guard let file = try? AVAudioFile(forWriting: url, settings: settings) else { return 0 }
        let frames = AVAudioFrameCount(sr * seconds)
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
        else { return 0 }
        buf.frameLength = frames
        if let p = buf.floatChannelData?[0] {
            let n = Int(frames)
            for i in 0..<n {
                let base = sinf(Float(i) * 2 * .pi * 440 / Float(sr)) * 0.5
                p[i] = shaped ? base * Self.showcaseEnvelope(at: Double(i) / Double(max(n, 1))) : base
            }
        }
        guard (try? file.write(from: buf)) != nil else { return 0 }
        return Int64(frames)
    }

    /// A song-shaped amplitude envelope over normalized position `t` (0…1), so the burned
    /// showcase body draws like a track instead of a rectangle: quiet intro, build, two loud
    /// drops split by a breakdown, fade-out — with a 16th-note pulse on top so neighbouring
    /// waveform buckets differ. Pure and deterministic (identical screenshots every run).
    private static func showcaseEnvelope(at t: Double) -> Float {
        let section: Double
        switch t {
        case ..<0.06:  section = 0.22 + t / 0.06 * 0.18          // intro
        case ..<0.20:  section = 0.40 + (t - 0.06) / 0.14 * 0.55 // build
        case ..<0.46:  section = 1.00                            // first drop
        case ..<0.58:  section = 0.42                             // breakdown
        case ..<0.62:  section = 0.42 + (t - 0.58) / 0.04 * 0.58 // riser
        case ..<0.90:  section = 1.00                            // second drop
        default:       section = max(0.18, 1.0 - (t - 0.90) / 0.10 * 0.82)
        }
        // ~120 BPM sixteenths across a nominal 3-minute body: enough cycles that each of the
        // extractor's 200 buckets lands on a different part of the pulse.
        let pulse = 0.72 + 0.28 * abs(sin(t * .pi * 2 * 360))
        return Float(min(1.0, section * pulse))
    }

    /// Connect the (optional) coordinator's main-actor finalize callbacks to this store, and
    /// give it the burn-folder bookmark accessor. Safe when `transfers == nil`.
    private func wireTransfers() {
        guard let transfers else { return }
        transfers.onBurnFinalized = { [weak self] record, bytes in
            self?.finalizeBurn(record: record, bytes: bytes)
        }
        transfers.onBurnFailed = { [weak self] record, message in
            self?.items[record.songId] = self?.errorItem(
                (id: record.songId, title: record.title, artist: record.artist), message: message)
            self?.save()
        }
        // Mirror the coordinator's run-scoped progress into this @Observable store so the
        // collection overlay re-renders as each background download finishes (the coordinator
        // itself isn't observable). Fires on the main actor (see TransferCoordinator.publishProgress).
        transfers.onProgress = { [weak self] enqueued, finished in
            self?.backgroundProgress = (enqueued, finished)
        }
        // NOTE: the burn-folder bookmark is NOT exposed to the coordinator via a closure anymore.
        // The delegate runs off the main actor (and may run cold-relaunched before this store
        // exists), so a `@MainActor` closure read would TRAP. Instead `burn(...)` captures the
        // bookmark Data onto each TransferRecord at enqueue time (below), and the delegate
        // resolves the destination purely from `record.burnFolderBookmark` with no main-actor hop.
    }

    /// The burn LEDGER's home. It must live WITH the media it indexes: tvOS media moved to
    /// Caches (316cc3cd) while the ledger stayed in App Support — which is exactly the dir
    /// tvOS hardware refuses to write — so every TV relaunch dropped the ledger to the tmp
    /// fallback and the burned files in Caches went invisible/orphaned (task #53). Same
    /// `preferCaches` seam as `RipsStore.burnsDirectory` so the tvOS branch is testable
    /// from the iOS bundle.
    nonisolated static func defaultURL(preferCaches: Bool = RipsStore.platformStoresInCaches) -> URL {
        let dir = (try? FileManager.default.url(for: preferCaches ? .cachesDirectory : .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-burns.json")
    }

    /// The pre-#53 ledger location (Application Support) — a READ-ONCE migration source on
    /// the platforms whose ledger moved to Caches, nil where the location didn't change (no
    /// migration to do). `create: false`: a migration probe must never mutate the filesystem
    /// (App-Support creation is the very thing that fails on TV hardware).
    nonisolated static func legacyLedgerURL(preferCaches: Bool = RipsStore.platformStoresInCaches) -> URL? {
        guard preferCaches else { return nil }
        let dir = try? FileManager.default.url(for: .applicationSupportDirectory,
                                               in: .userDomainMask, appropriateFor: nil, create: false)
        return dir?.appendingPathComponent("pocketdj-burns.json")
    }

    /// UI tests get an isolated, fresh burn index (mirrors CollectionsStore.launchURL).
    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-burns.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    private var now: Double { Date().timeIntervalSince1970 * 1000 }

    // MARK: Feature 1 — STOP a running burn

    /// Request the in-flight `burn(...)` serial loop to stop after the current item. The loop
    /// checks this (and `Task.isCancelled`) ONLY at the top of each iteration, so the item
    /// being written when STOP is pressed completes (fully written + recorded) and no orphan
    /// half-written sidecar is left behind. Idempotent.
    func requestStop() {
        stopRequested = true
        // Background path: cancel any in-flight background download tasks for items still
        // downloading (so a Stop during a backgrounded burn actually halts the transfers) +
        // drop those items so they don't linger as `.downloading`.
        if let transfers {
            let pending = items.values.filter { $0.state == .downloading }.map { $0.songId }
            if !pending.isEmpty {
                transfers.cancelAll(songIds: pending)
                for id in pending { items[id] = nil }
                save()
            }
        }
    }

    /// Called by the `TransferCoordinator` (on the main actor) when a background burn download
    /// finishes: the delegate already moved the file + wrote the sidecar, so upsert the `.ready`
    /// BurnItem from the record + persist. Idempotent (a duplicate callback re-writes the same
    /// ready item).
    func finalizeBurn(record: TransferCoordinator.TransferRecord, bytes: Int) {
        // Preserve any per-song cut export already written for this song (the cut pass runs
        // in-process during burn(); this album-finalize fires later from the background download
        // and would otherwise rebuild the item and drop the cut fields).
        let prevCut = items[record.songId]
        items[record.songId] = BurnItem(
            songId: record.songId, title: record.title, artist: record.artist,
            audioFileName: record.audioFileName, sidecarFileName: record.sidecarFileName,
            source: record.source,
            bpm: record.bpm, musicalKey: record.musicalKey, camelot: record.camelot,
            durationMs: record.durationMs, startMs: record.startMs,
            bytes: bytes, rippedAt: record.rippedAt, downloadedAt: now,
            state: .ready, error: nil, wasAppStorage: record.wasAppStorage,
            cutFileName: prevCut?.cutFileName, cutDownloadedAt: prevCut?.cutDownloadedAt)
        if let since = prevCut?.replacingSince { recordingReplaced(record.songId, rippedAt: record.rippedAt, since: since) }
        followRealignments(landed: record.songId)
        save()
        // Every background burn record comes from `burn(...)` — an explicit download.
        pin(songIds: [record.songId], reason: "download")
        onAnyBurnFinalized?(record.songId, bytes)   // fan-out AFTER the .ready item landed
    }

    /// MIX STREAMING adoption (`MixStreamLoader`): a deck streamed this song's durable mp3 to
    /// completion — the same bytes a burn would have fetched — so land it as a normal `.ready`
    /// burn instead of downloading it a second time. Mirrors the in-process burn's write tail:
    /// descriptive file names, the shared analog side written once, the sidecar, the ledger
    /// upsert, then the `onAnyBurnFinalized` fan-out (the collection downloader counts it).
    /// The file is MOVED (a deck's open `AVAudioFile`s keep reading the same inode). Returns the
    /// adopted audio URL, or nil when there was nothing to adopt (already burned, not in the
    /// manifest, no writable folder, empty file) — the caller keeps playing its own copy.
    ///
    /// `origin` (np-mix-mode §3.3): `.explicit` (the default — every Mix-deck stream) pins the
    /// song even when nothing is adopted; `.buffer` (the Now Playing prefetch lane) writes a
    /// TEMPORARY HOLD for what this call created — but never when the song was already
    /// downloaded (a `.ready` row, even one whose file is purged or on an unplugged folder), nor
    /// while an explicit download of it is in flight (`.downloading`) or owed (`pendingAfterRip`):
    /// those bytes belong to the explicit action.
    ///
    /// `streamedRippedAt`: the library's `rippedAt` when the stream began. A song re-recorded
    /// since is saved under THAT date, so the newer recording still replaces it.
    @discardableResult
    func adoptStreamedFile(songId: String, title: String, artist: String, from tempURL: URL,
                           origin: AssetOrigin = .explicit("mix"), streamedRippedAt: Double? = nil) -> URL? {
        if case let .explicit(why) = origin { pin(songIds: [songId], reason: why) }
        guard var entry = rips.manifest[songId] else { return nil }
        var isOldAudio = false
        if let streamedRippedAt, let latest = entry.rippedAt, streamedRippedAt < latest {
            entry.rippedAt = streamedRippedAt
            isOldAudio = true
        }
        if items[songId]?.state == .ready, localURL(forSong: songId) != nil { return nil }
        // ANY existing ledger row — ready (purged / unreachable folder), downloading (an explicit
        // burn in flight), error (an explicit attempt that failed) — or an owed download means
        // the user already asked for this song: the landing bytes are never temporary.
        let explicitOwned = items[songId] != nil || pendingAfterRip[songId] != nil
        guard let folder = resolveBurnFolder(allowRePersist: true) else { return nil }
        let dir = folder.url
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: tempURL.path))?[.size] as? Int, size > 0 else { return nil }
        let (s, a) = lookup?(SongVariant.baseId(songId)) ?? (nil, nil)
        let (audioName, sidecarName) = fileNames(for: songId, entry: entry, song: s, album: a)
        let audioURL = dir.appendingPathComponent(audioName)
        do {
            // Analog: a sibling song already wrote the shared side — keep it (same object).
            // REVIEW MUST (2026-11-02): a file already at this name with no ledger row (a lost or
            // purged ledger, a tvOS orphan, a pre-feature download) was NOT created by this call.
            // The bytes are replaced as before, but the buffer lane never makes it temporary.
            // …and an EVICTED iCloud copy at that name (another device's download, not on this
            // device yet: only its `.<name>.icloud` placeholder is here) is pre-existing too.
            let preExisting = fm.fileExists(atPath: audioURL.path)
            let evictedCopy = folder.isUserFolder && Self.hasEvictedICloudPlaceholder(audioURL)
            let analogShared = entry.source == "analog" && preExisting
            if !analogShared {
                if preExisting { try fm.removeItem(at: audioURL) }
                try fm.moveItem(at: tempURL, to: audioURL)
            }
            let sidecar = Self.buildSidecar(songId: songId, fallback: (id: songId, title: title, artist: artist),
                                            song: s, album: a, entry: entry)
            try Data(sidecar.utf8).write(to: dir.appendingPathComponent(sidecarName), options: .atomic)
            let prev = items[songId]
            if let prev, !isOldAudio, prev.replacingSince != nil || Self.isNewerRecording(entry, than: prev) {
                recordingReplaced(songId, rippedAt: entry.rippedAt, since: prev.replacingSince)
            }
            items[songId] = BurnItem(
                songId: songId, title: title, artist: artist,
                audioFileName: audioName, sidecarFileName: sidecarName,
                source: entry.source ?? "digital",
                bpm: entry.bpm, musicalKey: entry.musicalKey, camelot: entry.camelot,
                durationMs: entry.durationMs,
                startMs: entry.source == "analog" ? entry.startMs : nil,
                bytes: size, rippedAt: entry.rippedAt, downloadedAt: now,
                state: .ready, error: nil, wasAppStorage: !folder.isUserFolder,
                cutFileName: prev?.cutFileName, cutDownloadedAt: prev?.cutDownloadedAt,
                replacingSince: isOldAudio ? prev?.replacingSince : nil)   // (the download may still be on its way)
            followRealignments(landed: songId)
            save()
            if origin == .buffer && !explicitOwned {
                if preExisting || evictedCopy {
                    // Already on disk (a sibling's shared analog side, or an orphaned earlier
                    // download): not created here, so never temporary — an orphan side with no
                    // other row referencing it would otherwise be deleted by the sweep.
                    DiagLog.shared.log("storage", "buffer keep \(songId) (audio already on disk)")
                } else {
                    noteBufferCreated(songId: songId, audioBytes: size,
                                      inUserFolder: folder.isUserFolder, folderURL: dir, fileURL: audioURL)
                }
            }
            onAnyBurnFinalized?(songId, size)
            return audioURL
        } catch {
            DiagLog.shared.log("error", "mixstream adopt \(songId) failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// MIX STREAMING: a deck is about to stream this song — cancel a still-pending BACKGROUND
    /// burn of it (the iOS lane enqueues a whole collection at once) so the file isn't fetched
    /// twice. The stream's adoption lands the same `.ready` item. No-op on the in-process path.
    /// Returns true when an (EXPLICIT) background burn was yielded — the stream then carries
    /// that explicit origin, so its adoption is a pinned download, never a temporary one.
    /// An EXPLICIT background Download of `songId` is queued / in flight on the iOS transfer lane
    /// (`TransferCoordinator`) — the only download `yieldBackgroundDownload` can cancel. The Now
    /// Playing buffer lane never streams such a song (np-mix-mode review SHOULD): it would
    /// cancel the user's download, and a stream that then failed lost it silently.
    func hasPendingExplicitDownload(songId: String) -> Bool {
        transfers != nil && items[songId]?.state == .downloading
    }

    @discardableResult
    func yieldBackgroundDownload(songId: String) -> Bool {
        guard let transfers, items[songId]?.state == .downloading else { return false }
        transfers.cancelAll(songIds: [songId])
        items[songId] = nil
        save()
        return true
    }

    // MARK: Temporary holds — the temporary-vs-pinned asset ledger (np-mix-mode phase 1)
    //
    // ABSENCE OF A HOLD = PINNED. Every file that predates this feature, every explicit
    // Download / Mix result, and everything not created by the buffer lane has no hold and is
    // never touched by the expiry sweep. A hold lists only what the buffer lane CREATED.

    /// Song id → hold. Observed: the Storage section + the song-row "buffered" badge read it.
    private(set) var temporaryHolds: [String: TemporaryHold] = [:]
    /// Injected clock for hold creation (tests). Production: wall clock, epoch ms.
    @ObservationIgnored var clockMs: () -> Double = { Date().timeIntervalSince1970 * 1000 }
    /// Fired after a hold is created or grows (the storage manager's cap check). nil-safe.
    @ObservationIgnored var onTemporaryHoldsChanged: (() -> Void)?

    /// The TTL for NEW holds, hours; nil ⇒ "Keep" (buffer assets are pinned at creation).
    /// No settings wired (tests) ⇒ the 48 h default.
    private var bufferTTLHours: Double? {
        guard let settings else { return SettingsStore.npMixBufferDefaultTTLHours }
        return settings.npMixBufferEffectiveTTLHours
    }

    /// This song's AUDIO is a temporary buffer (not a download).
    func isTemporary(_ songId: String) -> Bool { temporaryHolds[songId]?.audio == true }
    /// Epoch ms at which this song's hold expires (nil = pinned / nothing buffered).
    func temporaryExpiry(_ songId: String) -> Double? { temporaryHolds[songId]?.expiresAtMs }
    /// Bytes the holds account for (ledger credits — no disk scan).
    var temporaryFootprintBytes: Int { temporaryHolds.values.reduce(0) { $0 + $1.bytes } }

    /// PROMOTE (pin): drop the holds of `songIds` and keep their files. The ONE funnel every
    /// explicit Download / Mix action calls — including when the file is already there. Matches
    /// by BASE song id, so pinning a row also pins its edition variants' holds (over-pinning only
    /// ever keeps a file; under-pinning could delete an explicit download). No-op for ids without
    /// a hold. Returns how many holds were dropped.
    @discardableResult
    func pin(songIds: some Sequence<String>, reason: String) -> Int {
        guard !temporaryHolds.isEmpty else { return 0 }
        var bases = Set<String>()
        for id in songIds where !id.isEmpty { bases.insert(SongVariant.baseId(id)) }
        guard !bases.isEmpty else { return 0 }
        let hit = temporaryHolds.keys.filter { bases.contains(SongVariant.baseId($0)) }
        guard !hit.isEmpty else { return 0 }
        for id in hit { temporaryHolds[id] = nil }
        save()
        DiagLog.shared.log("storage", "pin n=\(hit.count) reason=\(reason) ids=\(hit.sorted().prefix(5).joined(separator: ","))")
        return hit.count
    }

    /// STANDING SAFETY BUFFER (SetlistPlayer): download these ripped songs so a failing stream
    /// always has something ready — but as TEMPORARY HOLDS with the buffer TTL, never pins (a
    /// pinned buffer grew the library by about a song per song played). Only songs with no
    /// ledger row and no owed download are touched — anything the user already asked for keeps
    /// its explicit status. Analog sides are skipped (shared files; a sweep must never take one).
    /// Playing a song from the buffer does not pin it; an explicit Download does (`pin`).
    /// Returns how many landed as temporary holds.
    @discardableResult
    func bufferForSafety(_ songs: [(id: String, title: String, artist: String)]) async -> Int {
        let fresh = orderedUnique(songs).filter {
            items[$0.id] == nil && pendingAfterRip[$0.id] == nil && rips.manifest[$0.id]?.source != "analog"
        }
        guard !fresh.isEmpty else { return 0 }
        _ = await burn(fresh, automatic: true)
        var n = 0
        for s in fresh {
            guard let it = items[s.id], it.state == .ready, temporaryHolds[s.id] == nil,
                  let url = localURL(forSong: s.id) else { continue }
            noteBufferCreated(songId: s.id, audioBytes: it.bytes, inUserFolder: it.wasAppStorage == false,
                              folderURL: url.deletingLastPathComponent(), fileURL: url)
            if temporaryHolds[s.id] != nil { n += 1 }
        }
        DiagLog.shared.log("storage", "safety buffer landed=\(n)/\(fresh.count) as temporary holds")
        return n
    }

    /// Settings ▸ Storage ▸ "Keep all": every buffered asset becomes a normal download.
    @discardableResult
    func pinAllTemporary(reason: String) -> Int {
        let n = temporaryHolds.count
        guard n > 0 else { return 0 }
        temporaryHolds = [:]
        save()
        DiagLog.shared.log("storage", "pin all n=\(n) reason=\(reason)")
        return n
    }

    /// The buffer lane CREATED an asset for `songId` (audio and/or one stem part): add it to
    /// the song's hold with expiry `now + TTL` (moving an existing hold's expiry later, never
    /// earlier). TTL "Keep" ⇒ no hold: the asset is a normal download from birth.
    private func noteBufferCreated(songId: String, audioBytes: Int? = nil, stemPart: String? = nil,
                                   stemBytes: Int = 0, inUserFolder: Bool = false,
                                   folderURL: URL? = nil, fileURL: URL? = nil) {
        guard let ttl = bufferTTLHours else {
            DiagLog.shared.log("storage", "buffer keep \(songId) (TTL=Keep — pinned at creation)")
            return
        }
        // USER-PICKED burn folders (Levi 2026-11-02, reversing the phase-1 review's "pinned at
        // creation"): by default what OUR buffer lane created there is tracked exactly like app
        // storage — the folder (path) and each file's identity (name + modification time) go in
        // the hold, and the sweep cleans them up on expiry. A picked folder may be shared with
        // another device; "it's up to the user to know it is shared". Still never temporary: a
        // file that pre-existed (callers never report one), anything an explicit action on THIS
        // device pinned (`pin`), and — at sweep time — a file rewritten since we wrote it. The
        // Settings ▸ Storage switch "Keep buffered files in shared/picked folders" restores the
        // old rule (pinned at creation).
        if inUserFolder, settings?.npMixKeepPickedFolderBuffers == true {
            DiagLog.shared.log("storage", "buffer keep \(songId) (picked folder — Keep buffered files in picked folders is on)")
            return
        }
        // A picked-folder file whose identity can't be read can't be proven ours at sweep time:
        // never temporary (the sweep would otherwise fall back to path-only rules).
        var mtime: Double = 0
        if inUserFolder, let fileURL {
            guard let m = Self.modificationMs(fileURL) else {
                DiagLog.shared.log("storage", "buffer keep \(songId) (picked-folder file identity unreadable — pinned at creation)")
                return
            }
            mtime = m
        }
        let now = clockMs()
        let expires = now + ttl * 3_600_000
        var h = temporaryHolds[songId]
            ?? TemporaryHold(songId: songId, audio: false, stemParts: [], createdAtMs: now, expiresAtMs: expires)
        h.expiresAtMs = max(h.expiresAtMs, expires)
        if inUserFolder {
            let path = folderURL?.standardizedFileURL.path
            if let old = h.userFolderPath, old != path {
                // The burn folder changed since the earlier user-folder assets landed: release
                // those (kept on disk, pinned) — the sweep must never resolve them in the new one.
                h.stemParts.removeAll { (h.stemPartsInUserFolder ?? []).contains($0) }
                h.stemPartsInUserFolder = nil
                if h.audio, items[songId]?.wasAppStorage == false { h.audio = false; h.audioBytes = nil }
                h.userFolderFiles = nil
            }
            h.userFolderPath = path
            if let fileURL {
                var files = h.userFolderFiles ?? [:]
                files[fileURL.lastPathComponent] = mtime
                h.userFolderFiles = files
            }
        }
        if let audioBytes { h.audio = true; h.audioBytes = audioBytes }
        if let part = stemPart {
            if !h.stemParts.contains(part) { h.stemParts.append(part) }
            var sb = h.stemBytes ?? [:]; sb[part] = stemBytes; h.stemBytes = sb
            var uf = Set(h.stemPartsInUserFolder ?? [])
            if inUserFolder { uf.insert(part) } else { uf.remove(part) }
            h.stemPartsInUserFolder = uf.isEmpty ? nil : uf.sorted()
        }
        temporaryHolds[songId] = h
        save()
        DiagLog.shared.log("storage", "hold \(songId) audio=\(h.audio ? 1 : 0) stems=\(h.stemParts.joined(separator: ",")) expires=\(Int(h.expiresAtMs))")
        onTemporaryHoldsChanged?()
    }

    /// iCloud Drive keeps an EVICTED file (synced from another device, its bytes not on this one)
    /// as a hidden `.<name>.icloud` placeholder: `fileExists` at the real name says no, yet the
    /// file exists — writing it here REPLACES the other device's copy in the shared folder.
    /// The buffer lane therefore never makes such a file temporary (deleting it would delete
    /// theirs everywhere).
    nonisolated static func hasEvictedICloudPlaceholder(_ url: URL) -> Bool {
        let stub = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: stub.path)
    }

    /// An EXPLICIT action on THIS device claims a file that already sits in a picked folder (an
    /// explicit stems download reuses existing parts as-is): bump its modification time, so
    /// another device that buffered the same file into the shared folder sees it REWRITTEN and
    /// its sweep releases it instead of deleting this device's download
    /// (`userFolderFileIsOurs`). App storage is per device: never touched.
    private func claimExistingPickedFolderFiles(_ urls: some Sequence<URL>) {
        let app = appBurnsDir()?.standardizedFileURL.path
        let fm = FileManager.default
        var n = 0
        for u in urls {
            let p = u.standardizedFileURL.path
            if let app, p == app || p.hasPrefix(app + "/") { continue }
            // Strictly past the identity tolerance (± 2 s) even right after the other write.
            let was = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date
            let stamp = max(Date(), (was ?? .distantPast).addingTimeInterval(3))
            if (try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: u.path)) != nil { n += 1 }
        }
        if n > 0 { DiagLog.shared.log("storage", "claim n=\(n) picked-folder file(s) for an explicit action") }
    }

    /// A file's modification time, epoch ms (nil when it can't be read).
    nonisolated static func modificationMs(_ url: URL) -> Double? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date)
            .map { $0.timeIntervalSince1970 * 1000 }
    }

    /// Is the user-folder file at `url` still the one this hold's buffer lane wrote? A recorded
    /// identity must match (± 2 s — coarse filesystems); a file rewritten since is someone
    /// else's. A hold with no recorded identity for it (pre-2026-11-02) keeps the old
    /// path-only rule. A missing file is trivially "ours" (deleting nothing is safe).
    private static func userFolderFileIsOurs(_ url: URL, in h: TemporaryHold) -> Bool {
        guard let files = h.userFolderFiles else { return true }   // a pre-identity hold: path rules only
        guard let recorded = files[url.lastPathComponent] else { return false }   // never recorded: not provably ours
        guard let now = modificationMs(url) else { return true }
        return abs(now - recorded) <= 2_000
    }

    /// What one `removeTemporaryAssets` call did.
    struct TemporaryRemoval: Equatable {
        var songs = 0      // holds fully removed
        var bytes = 0      // ledger-credited bytes of what was deleted
        var kept = 0       // holds kept (in part) because their folder is unreachable right now
    }

    /// THE SWEEP PRIMITIVE: delete exactly what each listed song's hold lists — the buffered
    /// audio (shared-analog-aware: a side another ledger row still references survives; sidecar
    /// too; a per-song CUT is never touched, cuts only come from explicit burns) and the listed
    /// stem parts, each from the root it was written to — then drop the holds (and the audio
    /// ledger rows) and save ONCE. Pinned files are never named by a hold, so they cannot be
    /// deleted here. An unreachable user folder keeps its row, its files and that part of the
    /// hold (retried next sweep). The CALLER owns the protected set (`StorageManager`).
    /// Synchronous on the main actor ON PURPOSE: validation → delete → ledger commit happen in
    /// one turn, so no pin / burn / adoption can interleave between them.
    @discardableResult
    func removeTemporaryAssets(songIds: [String]) -> TemporaryRemoval {
        let ids = Set(songIds).filter { temporaryHolds[$0] != nil }
        guard !ids.isEmpty else { return TemporaryRemoval() }
        var out = TemporaryRemoval()
        let fm = FileManager.default
        // AUDIO: resolve reachability first (an unreachable item is a survivor).
        var goners: [String: (url: URL, scoped: Bool)] = [:]
        var audioDone = Set<String>()
        for id in ids {
            guard let h = temporaryHolds[id], h.audio else { audioDone.insert(id); continue }
            guard let item = items[id] else { audioDone.insert(id); continue }   // dangling hold
            // Not a ready buffer row any more (an explicit burn took it over): drop the flag only.
            guard item.state == .ready else { audioDone.insert(id); continue }
            guard let resolved = itemDir(item) else { continue }                  // unreachable → keep
            if item.wasAppStorage == false,
               resolved.url.standardizedFileURL.path != h.userFolderPath {
                // The burn folder changed since this landed: not provably ours here — release it.
                if resolved.scoped { resolved.url.stopAccessingSecurityScopedResource() }
                audioDone.insert(id)
                continue
            }
            if item.wasAppStorage == false, !item.audioFileName.isEmpty,
               !Self.userFolderFileIsOurs(resolved.url.appendingPathComponent(item.audioFileName), in: h) {
                // Rewritten since our buffer lane wrote it (another device's download into a
                // shared folder): not ours any more — release (keep the file and its row).
                DiagLog.shared.log("storage", "sweep release \(id) audio (picked-folder file changed since buffered)")
                if resolved.scoped { resolved.url.stopAccessingSecurityScopedResource() }
                audioDone.insert(id)
                continue
            }
            goners[id] = resolved
        }
        let survivorAudio = Set(items.values.filter { goners[$0.songId] == nil }.map(\.audioFileName))
        for (id, resolved) in goners {
            guard let item = items[id] else { continue }
            let dir = resolved.url
            if !item.audioFileName.isEmpty && !survivorAudio.contains(item.audioFileName) {
                try? fm.removeItem(at: dir.appendingPathComponent(item.audioFileName))
            }
            if !item.sidecarFileName.isEmpty {
                try? fm.removeItem(at: dir.appendingPathComponent(item.sidecarFileName))
            }
            if resolved.scoped { dir.stopAccessingSecurityScopedResource() }
            items[id] = nil
            audioDone.insert(id)
        }
        // STEMS: each listed part from the root it was written to.
        let appDir = appBurnsDir()
        var user: (url: URL, scoped: Bool, isUserFolder: Bool)?
        if settings?.burnFolderBookmark != nil,
           let r = resolveBurnFolder(allowRePersist: false, requireWritable: false), r.isUserFolder {
            user = r
        }
        defer { if let user, user.scoped { user.url.stopAccessingSecurityScopedResource() } }
        let userPath = user?.url.standardizedFileURL.path
        for id in ids {
            guard var h = temporaryHolds[id] else { continue }
            let inUser = Set(h.stemPartsInUserFolder ?? [])
            var keptParts: [String] = []
            for part in h.stemParts {
                guard Self.stemNames.contains(part) else { continue }   // unknown name: release
                if inUser.contains(part), user != nil, userPath != h.userFolderPath { continue }   // folder switched: release
                guard let root = inUser.contains(part) ? user?.url : appDir else { keptParts.append(part); continue }
                let partURL = root.appendingPathComponent(Self.stemFileName(id, part))
                if inUser.contains(part), !Self.userFolderFileIsOurs(partURL, in: h) {
                    DiagLog.shared.log("storage", "sweep release \(id) \(part) (picked-folder file changed since buffered)")
                    continue                                    // released: kept on disk, dropped from the hold
                }
                try? fm.removeItem(at: partURL)
                out.bytes += h.stemBytes?[part] ?? 0
            }
            if audioDone.contains(id) {
                if h.audio, goners[id] != nil { out.bytes += h.audioBytes ?? 0 }
                h.audio = false
                h.audioBytes = nil
            }
            h.stemParts = keptParts
            h.stemBytes = h.stemBytes?.filter { keptParts.contains($0.key) }
            h.stemPartsInUserFolder = h.stemPartsInUserFolder?.filter { keptParts.contains($0) }
            if h.isEmpty {
                h.userFolderFiles = nil
                temporaryHolds[id] = nil
                out.songs += 1
            } else {
                temporaryHolds[id] = h
                out.kept += 1
            }
        }
        save()
        return out
    }

    /// Drop holds whose assets an explicit DELETE just removed (no dangling holds).
    private func forgetHolds(_ ids: some Sequence<String>, stemsOnly: Bool = false, audioOnly: Bool = false) {
        var changed = false
        for id in ids {
            guard var h = temporaryHolds[id] else { continue }
            if audioOnly {
                guard h.audio else { continue }
                h.audio = false; h.audioBytes = nil
                temporaryHolds[id] = h.isEmpty ? nil : h
            } else if stemsOnly {
                guard !h.stemParts.isEmpty else { continue }
                h.stemParts = []; h.stemBytes = nil; h.stemPartsInUserFolder = nil
                temporaryHolds[id] = h.isEmpty ? nil : h
            } else {
                temporaryHolds[id] = nil
            }
            changed = true
        }
        if changed { save() }
    }

    /// TEST SEAM: plant a hold directly (sweep tests fabricate thousands of them).
    func injectHoldForTesting(_ hold: TemporaryHold) {
        temporaryHolds[hold.songId] = hold
    }

    // MARK: Feature 2 — burnt-music folder resolution (security-scoped)

    /// Resolve the ACTIVE burn folder: the user-picked security-scoped folder when a bookmark
    /// is set AND it resolves to a writable directory, else the app-managed Application
    /// Support `burns/` dir. Returns the dir + whether security-scoped access was started
    /// (the caller must `stopAccessingSecurityScopedResource()` then) + whether it is the
    /// user folder. Falls back on ANY problem (denied access / unmounted / not writable) so a
    /// burn never writes to an inaccessible path. `allowRePersist` re-creates + re-persists a
    /// stale bookmark (only on the write path; the read path resolves read-only). `requireWritable`
    /// (true on the WRITE path, false on the READ/playback path): PLAYBACK only needs the folder
    /// READABLE, so a Files-provider folder that resolves but isn't currently writable (e.g. an
    /// offline iCloud Drive folder) must still satisfy a read — gating reads on writability was a
    /// second way burned songs failed to resolve.
    private func resolveBurnFolder(allowRePersist: Bool, requireWritable: Bool = true) -> (url: URL, scoped: Bool, isUserFolder: Bool)? {
        if let data = settings?.burnFolderBookmark {
            var stale = false
            #if os(macOS)
            let opts: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let opts: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(resolvingBookmarkData: data, options: opts,
                                  relativeTo: nil, bookmarkDataIsStale: &stale) {
                let ok = url.startAccessingSecurityScopedResource()
                if ok && (!requireWritable || FileManager.default.isWritableFile(atPath: url.path)) {
                    if stale && allowRePersist, let fresh = Self.makeBookmark(for: url) {
                        settings?.burnFolderBookmark = fresh
                        settings?.persist()
                    }
                    return (url, true, true)
                }
                if ok { url.stopAccessingSecurityScopedResource() }   // resolved but unusable
            }
        }
        return appBurnsDir().map { ($0, false, false) }
    }

    /// Create a security-scoped bookmark for a folder URL (macOS adds `.withSecurityScope`;
    /// iOS uses a plain bookmark). The caller must hold access while creating it.
    nonisolated static func makeBookmark(for url: URL) -> Data? {
        #if os(macOS)
        return try? url.bookmarkData(options: .withSecurityScope,
                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try? url.bookmarkData()
        #endif
    }

    /// The base dir a given item's files live in — resolved by the dir it was ACTUALLY
    /// written to (`wasAppStorage`), never assuming the current setting. Returns the dir +
    /// whether security-scoped access was started (caller must stop it). For an app-storage
    /// item this is always Application Support (no scope); for a user-folder item it resolves
    /// the bookmark read-only (falling back to app storage only if the folder is gone).
    private func itemDir(_ item: BurnItem) -> (url: URL, scoped: Bool)? {
        // nil coalesces to true: every pre-feature burn lives in Application Support.
        if item.wasAppStorage ?? true {
            return appBurnsDir().map { ($0, false) }
        }
        // READ/playback path: the folder only needs to be READABLE, not writable.
        guard let resolved = resolveBurnFolder(allowRePersist: false, requireWritable: false),
              resolved.isUserFolder else {
            return nil   // the user folder is gone — the item can't be resolved right now
        }
        return (resolved.url, resolved.scoped)
    }

    // MARK: Future-consumer seam (designed-for, NOT used here)

    /// The persisted audio file URL for a ready item — ONLY when the file still exists
    /// on disk (nil if iOS purged it). A future offline player feeds this (+ `startMs`
    /// for analog) into `PlayerEngine.load`; this store does NOT play anything.
    func localURL(forSong songId: String) -> URL? {
        if let memo = localURLMemo[songId] { return memo }
        let resolved: URL?
        if let item = items[songId], item.state == .ready, let (dir, scoped) = itemDir(item) {
            defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
            let url = dir.appendingPathComponent(item.audioFileName)
            resolved = FileManager.default.fileExists(atPath: url.path) ? url : nil
        } else {
            resolved = nil
        }
        localURLMemo[songId] = resolved
        return resolved
    }

    /// Like `localURL`, but for PLAYBACK: when the burned file lives in a USER-PICKED
    /// (security-scoped) folder, this KEEPS the scoped access OPEN and returns a `release`
    /// closure for the player to call when it's done. `localURL` stops the scope immediately in
    /// its `defer` — fine for an existence check, but it leaves AVPlayer unable to READ the file
    /// during playback (a silent 0:00 / no audio). `release` is nil for app-storage files (no
    /// scope needed). Returns nil when the item isn't ready / the file is missing (then the
    /// caller skips or streams).
    func localURLForPlayback(forSong songId: String) -> (url: URL, release: (() -> Void)?)? {
        guard let item = items[songId], item.state == .ready,
              let (dir, scoped) = itemDir(item) else { return nil }
        let url = dir.appendingPathComponent(item.audioFileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if scoped { dir.stopAccessingSecurityScopedResource() }   // missing → don't leak scope
            return nil
        }
        // KEEP the scope open; the player releases it on the next load / stop.
        return (url, scoped ? { dir.stopAccessingSecurityScopedResource() } : nil)
    }

    /// Like `localURLForPlayback`, but PREFERS the per-song CUT file (`cuts/<songId>.mp3` — a
    /// standalone slice that plays from 0:00) when one was exported, falling back to the (possibly
    /// shared, analog whole-side) main audio file. Returns the url, an optional scope-release
    /// closure, and `isCut` (true when the returned file is the standalone per-song cut). For a
    /// consumer that CAN'T seek into a shared analog album mp3 (the Mix decks): a cut plays the
    /// RIGHT song; the shared fallback plays from the side's start. When `isCut` is true the caller
    /// must NOT apply a `startMs` offset/window — the cut already IS the song. nil when the item
    /// isn't ready or no file is on disk.
    func localURLForPlaybackPreferringCut(forSong songId: String) -> (url: URL, release: (() -> Void)?, isCut: Bool)? {
        guard let item = items[songId], item.state == .ready,
              let (dir, scoped) = itemDir(item) else { return nil }
        let releaseClosure: (() -> Void)? = scoped ? { dir.stopAccessingSecurityScopedResource() } : nil
        // Prefer the standalone per-song cut. Trust the recorded `cutFileName` first; if it's
        // absent or its file is gone — a STALE in-memory record that predates the cut landing (the
        // in-process cut pass races the background album-download `finalizeBurn`, which rebuilds the
        // item and can drop the cut fields) — SELF-HEAL by finding the cut on disk by its
        // deterministic `-<songId>.mp3` suffix. Without this, a no-seek Mix deck silently loads the
        // whole shared-album mp3 from 0:00 (the wrong song).
        if let cut = resolveCutFileName(for: item, in: dir) {
            return (dir.appendingPathComponent(cut), releaseClosure, true)   // scope stays open; caller releases
        }
        // Fall back to the (possibly shared) main audio file — same dir, scope still held.
        let url = dir.appendingPathComponent(item.audioFileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            if scoped { dir.stopAccessingSecurityScopedResource() }   // missing → don't leak scope
            return nil
        }
        return (url, releaseClosure, false)
    }

    // MARK: Stem cache (SongDetail stem-audition + future Mix stem decks)
    //
    // Stems are BURNED to the SAME user-managed burn folder as everything else — the user-picked
    // security-scoped folder when one is configured (so the user can define + manage where stems
    // land, right alongside their other burns), else the app-managed Application Support `burns/`
    // dir. Never streamed: once auditioned, a song's stems play fully offline (and the Mix tab's
    // stem decks reuse the same local-file model). Deterministic names; existence-checked on disk.
    // Not tracked in the BurnItem ledger (their `stem-…` names don't match the cut/audio suffixes,
    // so they never collide with it / its dedup / its reconcile). When the burn folder is
    // security-scoped, the read/burn calls KEEP the scope open and hand back a `release` closure
    // the player calls on stop (mirroring `localURLForPlayback`) — AVAudioFile must read the file
    // for the whole session.

    // nonisolated: read by the nonisolated `auxFileSongId` parser (immutable + Sendable,
    // so this is safe under Swift 6 isolation checking).
    private nonisolated static let stemNames = ["vocals", "drums", "bass", "other"]
    private static func stemFileName(_ songId: String, _ stem: String) -> String { "stem-\(songId)-\(stem).mp3" }

    /// Local URLs for ALL 4 stems iff every one already exists on disk in the ACTIVE burn folder
    /// (user-picked when set, else Application Support). Returns the urls + a scope-release closure
    /// (nil for app storage) the caller must invoke when done reading. nil if any stem is missing
    /// (→ the caller burns first) or the folder is unresolvable. READ path: folder need only be
    /// readable.
    func localStemURLs(forSong songId: String) -> (urls: [String: URL], release: (() -> Void)?)? {
        guard let folder = resolveBurnFolder(allowRePersist: false, requireWritable: false) else { return nil }
        let dir = folder.url
        var urls: [String: URL] = [:]
        for name in Self.stemNames {
            let u = dir.appendingPathComponent(Self.stemFileName(songId, name))
            guard isCurrent(u, songId: songId) else {
                if folder.scoped { dir.stopAccessingSecurityScopedResource() }   // missing → don't leak scope
                return nil
            }
            urls[name] = u
        }
        return (urls, folder.scoped ? { dir.stopAccessingSecurityScopedResource() } : nil)
    }

    /// Are this song's stems already burned locally (offline-ready)? Existence check only —
    /// opens + immediately releases any scope.
    func stemsBurned(forSong songId: String) -> Bool {
        guard let got = localStemURLs(forSong: songId) else { return false }
        got.release?()
        return true
    }

    /// Does the catalog have stems for this song at all (separated server-side — they can be
    /// streamed or burned on demand)? Manifest check only, no I/O.
    func stemsRemote(forSong songId: String) -> Bool { rips.stemURLs(forSong: songId) != nil }

    /// Every song id whose 4 stems are on disk in the ACTIVE burn folder — powers the Tracks
    /// stem-import picker. Scans every reachable burn root for `stem-<id>-<part>.mp3` names to
    /// gather candidates, then keeps only those with all four parts present in the active folder
    /// (the folder the import will read from). Read-only; scope opened/released per check.
    func localStemSongIds() -> [String] {
        var candidates = Set<String>()
        forEachBurnRoot { dir, _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names where n.hasPrefix("stem-") && n.hasSuffix(".mp3") {
                if let id = Self.auxFileSongId(n) { candidates.insert(id) }
            }
        }
        return candidates.filter { stemsBurned(forSong: $0) }
    }

    /// BURN the 4 stems into the active burn folder (download once → persists). Idempotent: returns
    /// the existing local files (scope held) without re-downloading. Returns the local urls + a
    /// scope-release closure (nil for app storage), or nil if the song isn't stemmed in the manifest
    /// / the folder is unwritable / a download failed. No streaming.
    ///
    /// `origin`: `.explicit` (default — Song Detail, Studio, Demux, Mix decks) pins the song's
    /// hold before AND after (a buffer part landing mid-burn can't stay temporary);
    /// `.incidental` (the Now Playing stems toggle) neither pins nor holds; `.buffer` holds each
    /// part it creates.
    func burnStems(forSong songId: String, origin: AssetOrigin = .explicit("stems")) async -> (urls: [String: URL], release: (() -> Void)?)? {
        if case let .explicit(why) = origin { pin(songIds: [songId], reason: why) }
        defer { if case let .explicit(why) = origin { pin(songIds: [songId], reason: why) } }
        if let existing = localStemURLs(forSong: songId) {                 // scope held by the read
            if case .explicit = origin { claimExistingPickedFolderFiles(existing.urls.values) }
            return existing
        }
        guard let remote = rips.stemURLs(forSong: songId),
              let folder = resolveBurnFolder(allowRePersist: true) else { return nil }
        let dir = folder.url
        func bail() -> (urls: [String: URL], release: (() -> Void)?)? {
            if folder.scoped { dir.stopAccessingSecurityScopedResource() }
            return nil
        }
        var local: [String: URL] = [:]
        for name in Self.stemNames {
            guard let url = remote[name] else { return bail() }
            let dest = dir.appendingPathComponent(Self.stemFileName(songId, name))
            if isCurrent(dest, songId: songId) {
                if case .explicit = origin, folder.isUserFolder { claimExistingPickedFolderFiles([dest]) }
                local[name] = dest; continue
            }
            // An EVICTED iCloud copy (another device's file, not downloaded here) is already there.
            let evicted = folder.isUserFolder && Self.hasEvictedICloudPlaceholder(dest)
            do {
                let data = try await derivedBytes(url, songId: songId)
                let kept = evicted || isKeptStem(songId, name, at: dest, inUserFolder: folder.isUserFolder)
                // Landed by someone else while we downloaded: theirs stands (and keeps its status).
                if isCurrent(dest, songId: songId) { local[name] = dest; continue }
                try data.write(to: dest, options: .atomic)
                local[name] = dest
                if origin == .buffer, kept {
                    DiagLog.shared.log("storage", "buffer keep \(songId) \(name) (a kept copy was already there)")
                } else if origin == .buffer {
                    noteBufferCreated(songId: songId, stemPart: name, stemBytes: data.count,
                                      inUserFolder: folder.isUserFolder, folderURL: dir, fileURL: dest)
                }
            } catch { return bail() }
        }
        return (local, folder.scoped ? { dir.stopAccessingSecurityScopedResource() } : nil)
    }

    /// A stem file is at `dest` (of old audio, about to be replaced) that the buffer lane does not
    /// own: a download. Its replacement is a download too, never a temporary hold.
    private func isKeptStem(_ songId: String, _ part: String, at dest: URL, inUserFolder: Bool) -> Bool {
        guard FileManager.default.fileExists(atPath: dest.path) else { return false }
        guard let h = temporaryHolds[songId], h.stemParts.contains(part),
              (h.stemPartsInUserFolder ?? []).contains(part) == inUserFolder else { return true }
        return inUserFolder && !Self.userFolderFileIsOurs(dest, in: h)
    }

    // MARK: Stem PARTS (Now Playing Stem Lock — one part at a time, in priority order)

    /// Local URLs for the stem parts of `songId` that are ALREADY on disk in the active burn
    /// folder — any subset of the four (`localStemURLs` is the all-or-nothing read). nil when no
    /// part is present / the folder is unresolvable. Same scope contract: the caller invokes
    /// `release` when done reading.
    func localStemPartURLs(forSong songId: String) -> (urls: [String: URL], release: (() -> Void)?)? {
        guard let folder = resolveBurnFolder(allowRePersist: false, requireWritable: false) else { return nil }
        let dir = folder.url
        var urls: [String: URL] = [:]
        for name in Self.stemNames {
            let u = dir.appendingPathComponent(Self.stemFileName(songId, name))
            if isCurrent(u, songId: songId) { urls[name] = u }
        }
        guard !urls.isEmpty else {
            if folder.scoped { dir.stopAccessingSecurityScopedResource() }
            return nil
        }
        return (urls, folder.scoped ? { dir.stopAccessingSecurityScopedResource() } : nil)
    }

    /// The stem part names of `songId` on disk (existence only; scope released at once).
    func stemPartsBurned(forSong songId: String) -> Set<String> {
        guard let got = localStemPartURLs(forSong: songId) else { return [] }
        got.release?()
        return Set(got.urls.keys)
    }

    /// BURN ONE stem part (download once → persists under the same name `burnStems` uses, so a
    /// part-by-part burn and a whole-set burn / a streamed-set adoption all land on the same
    /// file). Idempotent: an existing part returns true with no network. False when the song
    /// isn't stemmed in the manifest, the folder is unwritable, or the download failed (a
    /// cancelled task included — the partial download is never written).
    ///
    /// `origin`: `.buffer` (the Stem Lock / Mix Mode lane) records a TEMPORARY hold for a part it
    /// creates — a part already on disk is never added; `.explicit` pins the song's hold even
    /// when the part already exists.
    func burnStemPart(forSong songId: String, part: String,
                      origin: AssetOrigin = .explicit("stems")) async -> Bool {
        if case let .explicit(why) = origin { pin(songIds: [songId], reason: why) }
        guard Self.stemNames.contains(part),
              let url = rips.stemURLs(forSong: songId)?[part],
              let folder = resolveBurnFolder(allowRePersist: true) else { return false }
        let dir = folder.url
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }
        let dest = dir.appendingPathComponent(Self.stemFileName(songId, part))
        if isCurrent(dest, songId: songId) {
            if case .explicit = origin, folder.isUserFolder { claimExistingPickedFolderFiles([dest]) }
            return true
        }
        // An EVICTED iCloud copy (another device's file, not downloaded here) is already there.
        let evicted = folder.isUserFolder && Self.hasEvictedICloudPlaceholder(dest)
        do {
            let data = try await derivedBytes(url, songId: songId)
            guard !Task.isCancelled else { return false }
            // Someone else (an explicit burn) landed this part while we downloaded: theirs
            // stands — the check and the write share one main-actor turn, so it can't race.
            if isCurrent(dest, songId: songId) { return true }
            let kept = evicted || isKeptStem(songId, part, at: dest, inUserFolder: folder.isUserFolder)
            try data.write(to: dest, options: .atomic)
            if origin == .buffer, kept {
                DiagLog.shared.log("storage", "buffer keep \(songId) \(part) (a kept copy was already there)")
            } else if origin == .buffer {
                noteBufferCreated(songId: songId, stemPart: part, stemBytes: data.count,
                                  inUserFolder: folder.isUserFolder, folderURL: dir, fileURL: dest)
            }
            return true
        } catch { return false }
    }

    /// MIX STREAMING: a deck streamed this song's 4 stems to completion — MOVE them into the
    /// active burn folder under their burned names, exactly as `burnStems` would have left them
    /// (a deck's open `AVAudioFile`s keep reading the same inodes). A part already burned keeps
    /// the existing file. Returns part → burned URL, or nil (no writable folder / a move failed —
    /// the caller keeps playing its own copies). ALL OR NOTHING: a move that fails part-way moves
    /// the parts already moved back, so the caller's files are exactly where it left them.
    ///
    /// `origin`: `.explicit` (a Mix deck's set) pins the song; `.buffer` holds each part MOVED
    /// here (a part already burned is not created by this call and is never held).
    @discardableResult
    func adoptStreamedStems(songId: String, files: [String: URL],
                            origin: AssetOrigin = .explicit("mix")) -> [String: URL]? {
        if case let .explicit(why) = origin { pin(songIds: [songId], reason: why) }
        guard Set(files.keys) == Set(Self.stemNames),
              let folder = resolveBurnFolder(allowRePersist: true) else { return nil }
        let dir = folder.url
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        var out: [String: URL] = [:]
        var moved: [(from: URL, to: URL)] = []
        var replaced = Set<URL>()
        var kept = Set<String>()
        for (name, src) in files {
            let dest = dir.appendingPathComponent(Self.stemFileName(songId, name))
            if isCurrent(dest, songId: songId) {
                if case .explicit = origin, folder.isUserFolder { claimExistingPickedFolderFiles([dest]) }
                out[name] = dest; continue
            }
            // A download of old audio, or an EVICTED iCloud copy, is already there: replaced here,
            // but never ours to expire.
            if isKeptStem(songId, name, at: dest, inUserFolder: folder.isUserFolder)
                || (folder.isUserFolder && Self.hasEvictedICloudPlaceholder(dest)) { kept.insert(name) }
            do {
                // Stems of the old boundaries: replaced only now that the new ones are here.
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: src, options: .usingNewMetadataOnly)
                    replaced.insert(dest)
                } else { try fm.moveItem(at: src, to: dest) }
            } catch {
                DiagLog.shared.log("error", "mixstream adopt stems \(songId)/\(name) failed: \(error.localizedDescription)")
                // Roll back: no half-adopted set. (A part that replaced an old one also stays.)
                for m in moved {
                    if replaced.contains(m.to) { try? fm.copyItem(at: m.to, to: m.from) }
                    else { try? fm.moveItem(at: m.to, to: m.from) }
                }
                return nil
            }
            moved.append((src, dest))
            out[name] = dest
        }
        if origin == .buffer {
            for m in moved {
                guard let name = Self.stemNames.first(where: { m.to.lastPathComponent == Self.stemFileName(songId, $0) })
                else { continue }
                if kept.contains(name) {
                    DiagLog.shared.log("storage", "buffer keep \(songId) \(name) (a kept copy was already there)")
                    continue
                }
                let size = ((try? fm.attributesOfItem(atPath: m.to.path))?[.size] as? Int) ?? 0
                noteBufferCreated(songId: songId, stemPart: name, stemBytes: size,
                                  inUserFolder: folder.isUserFolder, folderURL: dir, fileURL: m.to)
            }
        }
        return out
    }

    // MARK: Timed lyrics (the song map's sidecar, fetched like the beat grid)

    private static func lyricsFileName(_ songId: String) -> String { "lyrics-\(songId).json" }

    /// The timed-lyrics sidecar: the saved copy, else downloaded once and saved. nil if the song has
    /// none or is withheld, the folder is unwritable, or the download isn't a sidecar. Only the song
    /// map asks, so it never downloads on a metered network, and a failure waits before a retry.
    func burnLyrics(forSong songId: String) async -> Data? {
        guard !rips.withheldIds.contains(songId) else { return nil }   // another recording's words
        guard let folder = resolveBurnFolder(allowRePersist: true) else { return nil }
        let dir = folder.url
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }
        let dest = dir.appendingPathComponent(Self.lyricsFileName(songId))
        if isCurrent(dest, songId: songId), let data = try? Data(contentsOf: dest) { return data }
        let retry = "lyrics:" + songId
        guard let url = rips.lyricsSidecarURL(forSong: songId), sidecarDue(retry) else { return nil }
        guard let data = try? await derivedBytes(url, songId: songId, unmeteredOnly: true),
              (try? JSONDecoder().decode(RipsStore.TimedLyricsSidecar.self, from: data)) != nil else {
            sidecarFailed(retry)
            return nil
        }
        do { try data.write(to: dest, options: .atomic) } catch {
            sidecarFailed(retry)   // unsaved, it would download again at every track
            return nil
        }
        sidecarFailures[retry] = nil
        return data
    }

    /// What the song map has on disk, and whether a sidecar is still worth asking for.
    func mapSidecars(forSong songId: String) -> (lyrics: Bool, grid: Bool, fetchDue: Bool) {
        var lyrics = false
        let withheld = rips.withheldIds.contains(songId)
        if !withheld, let folder = resolveBurnFolder(allowRePersist: false, requireWritable: false) {
            lyrics = isCurrent(folder.url.appendingPathComponent(Self.lyricsFileName(songId)), songId: songId)
            if folder.scoped { folder.url.stopAccessingSecurityScopedResource() }
        }
        let grid = beatgridBurned(forSong: songId)
        let due = (!lyrics && !withheld && rips.lyricsSidecarURL(forSong: songId) != nil && sidecarDue("lyrics:" + songId))
            || (!grid && rips.beatgridSidecarURL(forSong: songId) != nil && sidecarDue("grid:" + songId))
        return (lyrics, grid, due)
    }

    /// Failed map downloads: 1 minute, doubling, up to 6 hours. Forgotten at relaunch.
    @ObservationIgnored private var sidecarFailures: [String: (count: Int, until: Double)] = [:]
    private func sidecarDue(_ key: String) -> Bool { clockMs() >= (sidecarFailures[key]?.until ?? 0) }
    private func sidecarFailed(_ key: String) {
        let n = (sidecarFailures[key]?.count ?? 0) + 1
        sidecarFailures[key] = (n, clockMs() + min(60_000 * pow(2, Double(n - 1)), 21_600_000))
    }

    /// The library's length for the song (on a shared side: its own, not up to the next song).
    func manifestLengthMs(forSong songId: String) -> Int? { rips.manifest[songId]?.durationMs }

    /// How sure the server's analysis is of the song's tempo (gates its bar lines).
    func tempoConfidence(forSong songId: String) -> Double? { rips.manifest[songId]?.tempoConfidence }

    // MARK: Beat grid (per-beat analysis sidecar) — burned + dynamically fetched like stems

    private static func beatgridFileName(_ songId: String) -> String { "analysis-\(songId).json" }

    /// Local per-beat sidecar URL iff already on disk in the ACTIVE burn folder (READ path). Returns
    /// the url + scope-release closure; nil if absent / folder unresolvable.
    func localBeatgridURL(forSong songId: String) -> (url: URL, release: (() -> Void)?)? {
        guard let folder = resolveBurnFolder(allowRePersist: false, requireWritable: false) else { return nil }
        let dir = folder.url
        let u = dir.appendingPathComponent(Self.beatgridFileName(songId))
        guard isCurrent(u, songId: songId) else {
            if folder.scoped { dir.stopAccessingSecurityScopedResource() }   // missing → don't leak scope
            return nil
        }
        return (u, folder.scoped ? { dir.stopAccessingSecurityScopedResource() } : nil)
    }

    /// Is this song's per-beat grid already burned locally? Existence check only.
    func beatgridBurned(forSong songId: String) -> Bool {
        guard let got = localBeatgridURL(forSong: songId) else { return false }
        got.release?()
        return true
    }

    /// Parse the LOCAL per-beat sidecar (no network). nil if not burned / unreadable / malformed.
    func localBeatGrid(forSong songId: String) -> RipsStore.BeatGridSidecar? {
        guard let got = localBeatgridURL(forSong: songId) else { return nil }
        defer { got.release?() }
        guard let data = try? Data(contentsOf: got.url),
              let sidecar = try? JSONDecoder().decode(RipsStore.BeatGridSidecar.self, from: data) else { return nil }
        return sidecar
    }

    /// BURN (download once → persist) the per-beat sidecar, then parse it. Idempotent: returns the
    /// local parse without re-downloading. nil if the song has no sidecar server-side / the folder is
    /// unwritable / the download or parse failed. The JSON is validated BEFORE it's cached, so a
    /// truncated/garbage body is never written.
    /// `forMap`: nobody asked for it, so unmetered only, and a failure waits before a retry.
    func burnBeatGrid(forSong songId: String, forMap: Bool = false) async -> RipsStore.BeatGridSidecar? {
        if let local = localBeatGrid(forSong: songId) { return local }
        let retry = "grid:" + songId
        guard let url = rips.beatgridSidecarURL(forSong: songId), !forMap || sidecarDue(retry),
              let folder = resolveBurnFolder(allowRePersist: true) else { return nil }
        let dir = folder.url
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }
        do {
            let data = try await derivedBytes(url, songId: songId, unmeteredOnly: forMap)
            let sidecar = try JSONDecoder().decode(RipsStore.BeatGridSidecar.self, from: data)   // validate first
            try data.write(to: dir.appendingPathComponent(Self.beatgridFileName(songId)), options: .atomic)
            sidecarFailures[retry] = nil
            return sidecar
        } catch {
            if forMap { sidecarFailed(retry) }
            return nil
        }
    }

    /// The per-song cut filename for a ready item, or nil if there genuinely is no cut on disk.
    /// Prefers the recorded `cutFileName`; if that's missing or its file is gone, scans the burn
    /// dir for the cut by its deterministic `-<songId>.mp3` suffix and HEALS the record (so the
    /// next load is O(1) and the ledger becomes correct). Caller must already hold the dir's scope.
    private func resolveCutFileName(for item: BurnItem, in dir: URL,
                                    listing: (() -> [String])? = nil, heal: Bool = true) -> String? {
        // A cut from boundaries since corrected is no cut (`heal: false` = the deletion path,
        // which wants whatever is there).
        func usable(_ name: String) -> Bool {
            let url = dir.appendingPathComponent(name)
            return heal ? isCurrent(url, songId: item.songId) : FileManager.default.fileExists(atPath: url.path)
        }
        if let cut = item.cutFileName, usable(cut) { return cut }
        // Cuts are an ANALOG-only concept (a per-song slice out of the shared whole-album mp3). A
        // DIGITAL item's audio file IS the song — and a re-rip writes a NEW descriptive name (the
        // prefix embeds re-analyzed bpm/key) without deleting the old one, so a sibling
        // "-<songId>.mp3" would be an ORPHAN from a prior burn, not a cut. Never scan/heal for
        // digital: fall back to the current audioFileName.
        guard item.source == "analog" else { return nil }
        guard let names = listing?() ?? (try? FileManager.default.contentsOfDirectory(atPath: dir.path)),
              let found = Self.cutFileName(amongst: names.filter { !$0.hasSuffix("\(item.songId).mp3") || usable($0) }, songId: item.songId,
                                           audioFileName: item.audioFileName) else { return nil }
        guard heal else { return found }
        items[item.songId]?.cutFileName = found   // self-heal the stale record + persist
        save()
        return found
    }

    /// Pick the per-song CUT out of a burn dir's listing. Every exported cut is named
    /// `<prefix>-<songId>.mp3` (or bare `<songId>.mp3` with no prefix), so the cut is the file
    /// ending in `-<songId>.mp3` that is NOT the item's own `audioFileName` — the exclusion matters
    /// because a DIGITAL per-song file ALSO ends `-<songId>.mp3` but IS the song (no separate cut),
    /// whereas an analog shared-album file ends `-<albumId>.mp3` and never matches. Pure + testable.
    nonisolated static func cutFileName(amongst names: [String], songId: String,
                                        audioFileName: String) -> String? {
        guard !songId.isEmpty else { return nil }
        let suffix = "-\(songId).mp3"
        let exact = "\(songId).mp3"
        return names.first { $0 != audioFileName && ($0.hasSuffix(suffix) || $0 == exact) }
    }

    /// The analog seek offset (ms) within a shared album mp3 for a ready burned song, so a
    /// player seeks to the song's start inside the whole-album file. nil for digital
    /// (per-song file) burns or songs that aren't burned.
    /// A user's boundary edit on the side (the album waveform editor) wins over the burned
    /// start — every player that opens the burned side (set, rows, Mix decks) agrees.
    func startMs(forSong songId: String) -> Int? {
        guard let item = items[songId], item.state == .ready else { return nil }
        return item.startMs.map {
            SegmentOverrides.shared.startMs(SongVariant.baseId(songId)) ?? $0
        }
    }

    // MARK: Corrected boundaries (see `Realignment`)

    /// The app's `songsInUse`: the set's rows around the playhead, the loaded row (paused too), the
    /// Mix decks and the songs streaming to them.
    static func songsInUse(setlist: SetlistPlayer?, player: PlayerEngine?, mix: MixEngine?,
                           streamer: MixStreamLoader?) -> Set<String> {
        var ids = setlist?.idsAroundPlayhead ?? []
        if let id = player?.nowPlayingSongId { ids.insert(id) }
        ids.formUnion(mix?.loadedSongIds ?? [])
        if let streamer { ids.formUnion(streamer.stemSets.keys); ids.formUnion(streamer.streams.keys) }
        return ids
    }

    private(set) var realignments: [String: Realignment] = [:]
    /// Songs playing, coming up or loaded on a deck: their boundaries never move under them. They
    /// change over at a later manifest load. Wired by the app.
    @ObservationIgnored var songsInUse: () -> Set<String> = { [] }

    /// Change over to the library's corrected boundaries, for every song it marks. Runs in the
    /// same turn a manifest is adopted. A song that can't change over yet (in use, or its saved
    /// side is another recording) keeps its saved start AND its saved files, and the library's new
    /// stems / cut / grid are withheld from it, so the two never mix. `landed`: this song's audio
    /// was just saved with the library's current start.
    private func followRealignments(landed: String? = nil) {
        let inUse = landed == nil ? songsInUse().union(editedSongIds) : []
        var held = landed == nil ? [] : rips.withheldIds
        var changed = false
        func visit(_ id: String, _ e: RipsStore.ManifestEntry) {
            held.remove(id)
            guard let marker = e.realignedAt, e.source == "analog", let start = e.startMs,
                  realignments[id]?.marker != marker else { return }
            if inUse.contains(id) { held.insert(id); return }
            if let item = items[id], item.source == "analog", item.state != .error {
                guard item.state == .ready, Self.isSameRecording(item, e) else { held.insert(id); return }
                items[id]?.startMs = start
            }
            realignments[id] = Realignment(songId: id, marker: marker, followedAt: now)
            changed = true
        }
        if let landed {
            if let e = rips.manifest[landed] { visit(landed, e) }
            if isReplaced(landed) { held.insert(landed) }   // re-recorded again while this one downloaded
        } else {
            for (id, e) in rips.manifest where e.realignedAt != nil { visit(id, e) }
            // A saved file the library has since re-recorded keeps its own stems until it is replaced.
            // (One of the very same size is most likely the same recording under a new date: it keeps
            // the library's stems and grid while it waits for its check.)
            held.formUnion(replacedSongIds().filter { !mayBeSameRecording($0) })
        }
        if rips.withheldIds != held { rips.withheldIds = held }
        if changed { save() }
    }

    /// Does the library entry describe the very recording this saved side holds? A newer
    /// recording has its own offsets, which don't fit the file. Unknown dates prove nothing.
    private static func isSameRecording(_ item: BurnItem, _ e: RipsStore.ManifestEntry) -> Bool {
        guard let a = e.rippedAt, let b = item.rippedAt, a == b else { return false }
        let side = ((e.key as NSString).lastPathComponent as NSString).deletingPathExtension
        let saved = (item.audioFileName as NSString).deletingPathExtension
        return saved == side || saved.hasSuffix("-\(side)")
    }

    /// Is a DERIVED file (cut, stem, beat grid) on disk and made from the boundaries — and the
    /// recording — in use?
    private func isCurrent(_ url: URL, songId: String) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        if let r = realignments[songId], (Self.modificationMs(url) ?? 0) < r.followedAt { return false }
        // (an explicit download of a newer recording is on its way: only files made for that one)
        if let item = items[songId], item.state != .ready, let since = item.replacingSince,
           (Self.modificationMs(url) ?? 0) < since { return false }
        guard let recorded = recordingDate(songId), let made = Self.modificationMs(url) else { return true }
        return made >= recorded - Self.clockSlackMs
    }

    /// When the DIGITAL recording this song plays from was made: the saved file's, else the
    /// library's (streamed). nil = unknown, or a vinyl side (`Realignment` covers those).
    private func recordingDate(_ songId: String) -> Double? {
        if let item = items[songId], localURL(forSong: songId) != nil {
            return item.source == "analog" ? nil : item.rippedAt
        }
        guard let e = rips.manifest[songId], e.source != "analog" else { return nil }
        return e.rippedAt
    }

    /// Download a derived file; refused if the song changed over meanwhile (old bytes, new start).
    private func derivedBytes(_ url: URL, songId: String, unmeteredOnly: Bool = false) async throws -> Data {
        let before = realignments[songId], started = now
        let data = try await rips.downloadBytes(url, unmeteredOnly: unmeteredOnly)
        // (a replacement that began before this download did already had the new bytes to offer)
        guard realignments[songId] == before || (realignments[songId]?.followedAt ?? .infinity) <= started
        else { throw CancellationError() }
        return data
    }

    // MARK: Re-recorded songs (the library's recording is newer than the saved file)
    //
    // The saved file plays until the new bytes are in hand and the song is free, then file, ledger
    // row and everything made from the old audio change over in one turn. Vinyl sides are left
    // alone: one file serves many songs, each with offsets that only fit that recording.

    /// May a re-recorded song be downloaded now? Nobody asked for these bytes: the app answers
    /// yes on an unmetered network only.
    @ObservationIgnored var mayRefreshReplacedRips: () -> Bool = { true }
    /// A song's audio is now another recording: forget what was measured on the old one.
    @ObservationIgnored var onRecordingReplaced: ((_ songId: String) -> Void)?
    /// The running pass (tests await it). One pass at a time, one song at a time.
    @ObservationIgnored private(set) var refreshPass: Task<Void, Never>?
    @ObservationIgnored private var refreshRecheck: Task<Void, Never>?
    /// Songs whose refresh failed: how often, and when to try again (this launch only).
    @ObservationIgnored private var refreshFailures: [String: (count: Int, retryAt: Double)] = [:]
    /// Length of an audio file's bytes, ms; nil = not audio (test seam).
    @ObservationIgnored var audioLengthMs: @MainActor (Data, String) async -> Double? = { await BurnStore.decodedLengthMs($0, ext: $1) }
    /// The downloaded bytes aren't what the library describes: this song's own failure.
    private struct Refusal: LocalizedError { let errorDescription: String? }
    @ObservationIgnored private var lastRefreshSummary = ""
    private static let refreshMaxPerPass = 25
    private static let refreshRecheckSeconds: UInt64 = 300
    private static let refreshRetryMs: Double = 10 * 60_000        // doubles per failure…
    private static let refreshRetryMaxMs: Double = 6 * 3_600_000   // …up to this
    /// How far this device's clock may be off from the server's.
    private static let clockSlackMs: Double = 5 * 60_000

    /// Is the library's recording newer than the one this row was saved from? Two server dates
    /// compare directly; against this device's own download date the clocks may differ. Unknown
    /// dates prove nothing.
    private static func isNewerRecording(_ e: RipsStore.ManifestEntry, than item: BurnItem) -> Bool {
        guard item.state == .ready, item.source != "analog", e.source != "analog",
              let new = e.rippedAt else { return false }
        if let same = item.sameAsRippedAt, new <= same { return false }
        if let old = item.rippedAt { return new > old }
        return new > item.downloadedAt + clockSlackMs
    }

    private func isReplaced(_ songId: String) -> Bool {
        guard let item = items[songId], let e = rips.manifest[songId],
              Self.isNewerRecording(e, than: item) else { return false }
        return localURL(forSong: songId) != nil
    }

    /// Latest recordings first: those are the repairs someone is waiting for.
    private func replacedSongIds() -> [String] {
        items.keys.filter { isReplaced($0) }
            .map { (id: $0, at: rips.manifest[$0]?.rippedAt ?? 0) }
            .sorted { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }.map(\.id)
    }

    /// A newer date on the same recording? Same size, and the same bytes in the middle of the song
    /// (two captures never encode alike; the length alone can match). Costs one small request
    /// instead of the whole song. false = different, or the server didn't answer with just that part;
    /// throws = couldn't ask. The caller stamps the row (`stampSame`).
    private func isSameBytes(_ item: BurnItem, _ entry: RipsStore.ManifestEntry, unmeteredOnly: Bool) async throws -> Bool {
        let id = item.songId
        guard let size = entry.bytes, size > 0, size == item.bytes, let at = entry.rippedAt,
              let (dir, scoped) = itemDir(item) else { return false }
        let n = min(size, Self.sameRecordingSample), from = (size - n) / 2
        let mine: Data? = {
            defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
            let url = dir.appendingPathComponent(item.audioFileName)
            guard (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) == size,
                  let h = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? h.close() }
            guard (try? h.seek(toOffset: UInt64(from))) != nil else { return nil }
            return try? h.read(upToCount: n)
        }()
        guard let mine, mine.count == n else { return false }
        let theirs = try await rips.currentRipPart(id, from: from, count: n, unmeteredOnly: unmeteredOnly)
        guard theirs == mine else {
            provenDifferent[id] = at
            if rips.manifest[id]?.rippedAt == at, isReplaced(id), !rips.withheldIds.contains(id) { rips.withheldIds.insert(id) }
            return false
        }
        return true
    }
    /// One write of `items` for a batch: each write makes every list on screen look at its files again.
    private func stampSame(_ checked: [(item: BurnItem, at: Double)]) {
        var rows = items
        for c in checked where rows[c.item.songId] == c.item { rows[c.item.songId]?.sameAsRippedAt = c.at }
        items = rows
        save()
    }
    private static let sameRecordingSample = 16_384
    /// Library dates whose bytes were compared with the saved file and differed (or couldn't be).
    @ObservationIgnored private var provenDifferent: [String: Double] = [:]
    private func mayBeSameRecording(_ id: String) -> Bool {
        guard let item = items[id], let e = rips.manifest[id], let size = e.bytes, size > 0 else { return false }
        return size == item.bytes && provenDifferent[id] != e.rippedAt
    }

    /// In use under any edition: the queue may name the base song while a variant's file plays.
    private func isInUse(_ songId: String) -> Bool {
        let base = SongVariant.baseId(songId)
        return songsInUse().union(editedSongIds).contains { SongVariant.baseId($0) == base }
    }

    /// The song an editor (sample from track, Demuxer, Cues) has in/out points or cues on. Kept by
    /// the editor and registered here weakly: the song is free when the editor is gone.
    @MainActor final class EditorHold { var songId: String? }
    private struct WeakEditorHold { weak var hold: EditorHold? }
    @ObservationIgnored private var editorHolds: [WeakEditorHold] = []
    private var editedSongIds: Set<String> { Set(editorHolds.compactMap { $0.hold?.songId }) }
    func hold(_ songId: String?, for editor: EditorHold) {
        editor.songId = songId
        editorHolds.removeAll { $0.hold == nil || $0.hold === editor }
        editorHolds.append(WeakEditorHold(hold: editor))
    }

    /// Everything made from the old audio (stems, beat grid, measurements) counts as absent from
    /// here on, and the library's new ones are offered again.
    private func recordingReplaced(_ songId: String, rippedAt: Double?, since: Double? = nil) {
        realignments[songId] = Realignment(songId: songId, marker: rippedAt ?? 0, followedAt: since ?? now)
        if rips.withheldIds.contains(songId) { rips.withheldIds.remove(songId) }
        onRecordingReplaced?(songId)
    }

    /// Start a pass when a saved song has been re-recorded. Called at every manifest load, and
    /// every few minutes while one is still waiting (in use, offline, on cellular, failed).
    func refreshReplacedRips() {
        guard refreshPass == nil, !replacedSongIds().isEmpty || !owedDerived().isEmpty else { return }
        refreshRecheck?.cancel(); refreshRecheck = nil
        refreshPass = Task { [weak self] in
            await self?.runRefreshPass()
            self?.refreshPass = nil
            self?.scheduleRefreshRecheck()
        }
    }

    private func scheduleRefreshRecheck() {
        guard !replacedSongIds().isEmpty || !owedDerived().isEmpty else { return }
        refreshRecheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.refreshRecheckSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshReplacedRips()
        }
    }

    private func runRefreshPass() async {
        var replaced = 0, same = 0, derived = 0, failed = 0, waiting = 0, tries = 0
        func mayTry(_ key: String) -> Bool { (refreshFailures[key]?.retryAt ?? 0) <= clockMs() }
        func mayGoOn() -> Bool { tries < Self.refreshMaxPerPass && mayRefreshReplacedRips() && !rips.authHoldoff }
        /// Returns whether the pass goes on. No network / no space: the next song would fail too.
        /// A server answer or a refused file is this song's own.
        func noteFailure(_ key: String, _ error: Error) -> Bool {
            failed += 1
            let n = (refreshFailures[key]?.count ?? 0) + 1
            refreshFailures[key] = (n, clockMs() + min(Self.refreshRetryMaxMs, Self.refreshRetryMs * pow(2, Double(n - 1))))
            DiagLog.shared.log("error", "re-recorded \(key): refresh failed (\(n)), old file kept — \(error.localizedDescription)")
            return error is RipsStore.RipError || error is Refusal
        }
        var goOn = true
        var checked: [(item: BurnItem, at: Double)] = []
        // The stems and beat grid that were saved with the old audio, once the library has them again.
        func refetchOwed() async {
            for (id, files) in goOn ? owedDerived() : [] where goOn && mayGoOn() {
                let key = "stems of \(id)"
                guard mayTry(key) else { continue }
                guard !isInUse(id) else { waiting += 1; continue }
                tries += 1
                do {
                    for f in files { try await refetchDerived(f, songId: id) }
                    refreshFailures[key] = nil
                    derived += 1
                } catch is CancellationError { waiting += 1    // replaced again meanwhile
                } catch { goOn = noteFailure(key, error) }
            }
        }
        await refetchOwed()     // first: songs replaced earlier are without their stems until then
        let ids = replacedSongIds()
        for id in ids where goOn && mayGoOn() {
            guard isReplaced(id), let item = items[id], let entry = rips.manifest[id], mayTry(id) else { continue }
            let file = savedFile(item)
            guard file.exists else { localURLMemo.removeValue(forKey: id); continue }   // gone: nothing to replace
            do {
                // (only the row's date changes, so a song in use can be checked too)
                if let at = entry.rippedAt, try await isSameBytes(item, entry, unmeteredOnly: true) {
                    same += 1; refreshFailures[id] = nil
                    checked.append((item, at))
                    if checked.count == 50 { stampSame(checked); checked = [] }
                    continue
                }
            } catch { goOn = noteFailure(id, error); continue }
            guard file.writable, !isInUse(id) else { waiting += 1; continue }
            tries += 1
            do {
                let data = try await rips.downloadCurrentRip(id)
                try await checkRecording(data, entry, ext: (item.audioFileName as NSString).pathExtension)
                if try placeNewRecording(data, over: item, entry: entry) { replaced += 1 } else { waiting += 1 }
                refreshFailures[id] = nil
            } catch { goOn = noteFailure(id, error) }
        }
        if !checked.isEmpty { stampSame(checked) }
        if same > 0 { followRealignments() }
        await refetchOwed()
        let summary = "re-recorded songs: found=\(ids.count) replaced=\(replaced) same=\(same) stems=\(derived) waiting=\(waiting) failed=\(failed)"
        if summary != lastRefreshSummary { DiagLog.shared.log("storage", summary) }
        lastRefreshSummary = summary
    }

    /// The saved file as it is on disk NOW (`localURL` remembers its answer).
    private func savedFile(_ item: BurnItem) -> (exists: Bool, writable: Bool) {
        guard let (dir, scoped) = itemDir(item) else { return (false, false) }
        defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        return (fm.fileExists(atPath: dir.appendingPathComponent(item.audioFileName).path), fm.isWritableFile(atPath: dir.path))
    }

    /// Never trade a playable file for bytes that aren't the song: the size the library recorded
    /// (0 / absent = unknown), and real audio of about the right length.
    private func checkRecording(_ data: Data, _ entry: RipsStore.ManifestEntry, ext: String) async throws {
        if let want = entry.bytes, want > 0, want != data.count {
            throw Refusal(errorDescription: "\(data.count) bytes, the library says \(want)")
        }
        guard let ms = await audioLengthMs(data, ext), ms > 0 else { throw Refusal(errorDescription: "not readable as audio") }
        // Loose on purpose: an older entry's length may be the catalog's, not the recording's.
        if let want = entry.durationMs, want > 0, abs(ms - Double(want)) > max(10_000, Double(want) * 0.1) {
            throw Refusal(errorDescription: "\(Int(ms)) ms long, the library says \(want)")
        }
    }

    nonisolated static func decodedLengthMs(_ data: Data, ext: String) async -> Double? {
        await Task.detached(priority: .utility) { () -> Double? in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-rerip-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: url) }
            guard (try? data.write(to: url)) != nil, let file = try? AVAudioFile(forReading: url),
                  file.fileFormat.sampleRate > 0 else { return nil }
            return Double(file.length) / file.fileFormat.sampleRate * 1000
        }.value
    }

    private struct DerivedFile { var name: String; var part: String?; var url: URL }   // part nil = the beat grid

    /// Saved stems / beat grids left over from replaced audio that the library offers anew. The old
    /// file still on disk IS the record that this device had one (the expiry sweep deletes a
    /// temporary one, and with it the claim).
    private func owedDerived() -> [(id: String, files: [DerivedFile])] {
        var offered: [(id: String, files: [DerivedFile])] = []
        for id in realignments.keys.sorted() {
            guard let item = items[id], item.state == .ready, item.source != "analog" else { continue }
            let stems = rips.stemURLs(forSong: id) ?? [:]
            var files = Self.stemNames.compactMap { part in
                stems[part].map { DerivedFile(name: Self.stemFileName(id, part), part: part, url: $0) }
            }
            if let grid = rips.beatgridSidecarURL(forSong: id) {
                files.append(DerivedFile(name: Self.beatgridFileName(id), part: nil, url: grid))
            }
            if !files.isEmpty { offered.append((id, files)) }
        }
        guard !offered.isEmpty, let folder = resolveBurnFolder(allowRePersist: false) else { return [] }
        defer { if folder.scoped { folder.url.stopAccessingSecurityScopedResource() } }
        return offered.compactMap { id, files in
            let owed = files.filter { isLeftover(folder.url.appendingPathComponent($0.name), songId: id) }
            return owed.isEmpty ? nil : (id: id, files: owed)
        }
    }

    private func isLeftover(_ url: URL, songId: String) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && !isCurrent(url, songId: songId)
    }

    /// Replace one leftover file. It stays what it was: a download, or part of the song's
    /// temporary hold with its expiry.
    private func refetchDerived(_ f: DerivedFile, songId: String) async throws {
        let data = try await derivedBytes(f.url, songId: songId, unmeteredOnly: true)
        if f.part == nil, (try? JSONDecoder().decode(RipsStore.BeatGridSidecar.self, from: data)) == nil {
            throw Refusal(errorDescription: "unreadable beat grid")
        }
        guard !data.isEmpty else { throw Refusal(errorDescription: "empty stem") }
        guard let folder = resolveBurnFolder(allowRePersist: false) else { return }
        defer { if folder.scoped { folder.url.stopAccessingSecurityScopedResource() } }
        let dest = folder.url.appendingPathComponent(f.name)
        guard isLeftover(dest, songId: songId) else { return }   // swept, or landed by someone else
        let kept = f.part.map { isKeptStem(songId, $0, at: dest, inUserFolder: folder.isUserFolder) } ?? true
        try data.write(to: dest, options: .atomic)
        guard !kept, let part = f.part, var hold = temporaryHolds[songId] else { return }
        hold.stemBytes?[part] = data.count
        if hold.userFolderFiles?[f.name] != nil, let m = Self.modificationMs(dest) { hold.userFolderFiles?[f.name] = m }
        temporaryHolds[songId] = hold
        save()
    }

    /// Put the new recording where the saved one is, in one turn: same folder, same file name, so
    /// the row stays what it was (a download, or a temporary hold with its expiry). The write is
    /// atomic: if it fails the old file is untouched. False = the song changed or came into use
    /// while the bytes arrived; nothing was written.
    private func placeNewRecording(_ data: Data, over item: BurnItem, entry: RipsStore.ManifestEntry) throws -> Bool {
        let id = item.songId
        guard items[id] == item, !isInUse(id), rips.manifest[id]?.rippedAt == entry.rippedAt,
              let (dir, scoped) = itemDir(item) else { return false }
        defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
        let url = dir.appendingPathComponent(item.audioFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { throw Refusal(errorDescription: "the saved file is gone") }
        // (a picked-folder file another device rewrote is no longer the hold's: it stays that way)
        let wasOurs = temporaryHolds[id].map { Self.userFolderFileIsOurs(url, in: $0) } ?? false
        try data.write(to: url, options: .atomic)

        if !item.sidecarFileName.isEmpty {
            let (s, a) = lookup?(SongVariant.baseId(id)) ?? (nil, nil)
            let sidecar = Self.buildSidecar(songId: id, fallback: (id: id, title: item.title, artist: item.artist),
                                            song: s, album: a, entry: entry)
            try? Data(sidecar.utf8).write(to: dir.appendingPathComponent(item.sidecarFileName), options: .atomic)
        }
        var row = item
        row.bpm = entry.bpm; row.musicalKey = entry.musicalKey; row.camelot = entry.camelot
        row.durationMs = entry.durationMs
        row.bytes = data.count; row.rippedAt = entry.rippedAt; row.downloadedAt = now
        row.replacingSince = nil
        items[id] = row
        // A hold knows its file by size and modification time: still ours, same expiry.
        if var hold = temporaryHolds[id], hold.audio {
            hold.audioBytes = data.count
            if wasOurs, hold.userFolderFiles?[item.audioFileName] != nil, let m = Self.modificationMs(url) {
                hold.userFolderFiles?[item.audioFileName] = m
            }
            temporaryHolds[id] = hold
        }
        recordingReplaced(id, rippedAt: entry.rippedAt)
        followRealignments(landed: id)
        save()
        DiagLog.shared.log("storage", "re-recorded \(id): saved file replaced (\(item.bytes) → \(data.count) bytes)")
        return true
    }

    // MARK: EDITION-KEYED resolution (clean + explicit side by side)

    /// Is a READY burned file actually on disk for this id? (The probe `EditionStorage`
    /// walks its ladder with.)
    func hasLocalFile(forSong songId: String) -> Bool { localURL(forSong: songId) != nil }

    /// The burned file to play for `base` under an edition `decision`, walking
    /// `EditionPolicy.storageIds`:
    ///   • no substitution  → the base id (byte-for-byte today's behaviour),
    ///   • clean-only       → ONLY `<base>_clean` (skip-not-fallback: an explicit burn on the
    ///                        device is deliberately not a stand-in),
    ///   • a preference     → the wanted edition, else the LEGACY un-suffixed burn (every burn
    ///                        that predates edition keying — never orphaned), else the other
    ///                        edition. `isWanted == false` tells the caller it played something
    ///                        else and should lazily acquire the wanted one.
    func localURLForPlayback(forSong base: String, decision: EditionPolicy.Decision)
        -> (url: URL, release: (() -> Void)?, id: String, isWanted: Bool)? {
        guard let hit = EditionPolicy.resolveStored(base: base, decision: decision,
                                                    isStored: { self.hasLocalFile(forSong: $0) }),
              let file = localURLForPlayback(forSong: hit.id) else { return nil }
        return (file.url, file.release, hit.id, hit.isWanted)
    }

    /// `startMs` for whichever edition `localURLForPlayback(forSong:decision:)` resolved.
    func startMs(forSong base: String, decision: EditionPolicy.Decision) -> Int? {
        guard let hit = EditionPolicy.resolveStored(base: base, decision: decision,
                                                    isStored: { self.hasLocalFile(forSong: $0) })
        else { return nil }
        return startMs(forSong: hit.id)
    }

    /// The measured beat grid for a song (from the rips manifest), if the indexer has analyzed it.
    /// `bpm` (preferred over the catalog BPM for beat-matching) + the `firstDownbeatMs` phase
    /// reference + the `steady` gate. nil when there's no grid yet (engine falls back to catalog
    /// BPM + a downbeat-at-0 assumption). The grid is measured on the file the deck opens, so the
    /// downbeat is relative to the song's 0:00 either way (cut from 0; windowed album from startMs).
    func beatGrid(forSong songId: String) -> (bpm: Double?, firstDownbeatMs: Int?, steady: Bool?)? {
        // (withheld: the library's grid was measured on a recording this device hasn't got yet)
        guard !rips.withheldIds.contains(songId),
              let e = rips.manifest[songId], e.beatGridBpm != nil || e.firstDownbeatMs != nil else { return nil }
        return (e.beatGridBpm, e.firstDownbeatMs, e.steady)
    }

    /// Total bytes burned to disk (eviction-ready: a future cap policy reads this).
    var totalBytes: Int { items.values.filter { $0.state == .ready }.reduce(0) { $0 + $1.bytes } }

    /// Remove a burned item + its files (eviction-ready; not wired to any UI yet).
    func remove(_ songId: String) {
        if let item = items[songId], let (dir, scoped) = itemDir(item) {
            defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
            // The analog album mp3 is shared — only delete it if no other ready item uses it.
            let shared = items.values.contains { $0.songId != songId && $0.audioFileName == item.audioFileName }
            if !shared { try? FileManager.default.removeItem(at: dir.appendingPathComponent(item.audioFileName)) }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(item.sidecarFileName))
        }
        items[songId] = nil
        forgetHolds([songId])
        save()
    }

    // MARK: Storage manager — bulk delete + usage (downloaded media ONLY)
    //
    // Everything here operates on the DOWNLOADED files + the burn ledger and never touches
    // the catalog or the user's collections — a deleted song stays in the library and can
    // always be re-burned later.

    /// Remove a batch of burned songs: each item's audio file (shared-analog-aware — the
    /// whole-album mp3 survives while any SURVIVING item still references it), sidecar,
    /// per-song cut, stems, and beat-grid sidecar, then drop the ledger entries and save
    /// ONCE. Unknown ids are ignored. An item whose dir is UNRESOLVABLE right now (a
    /// user-folder burn on an unplugged drive / offline provider) is SKIPPED entirely —
    /// dropping its ledger entry without deleting its files would orphan them forever
    /// (the same "no data destruction" rule `reconcileOnLaunch` follows).
    func removeBurns(songIds: [String]) {
        let requested = Set(songIds).filter { items[$0] != nil }
        guard !requested.isEmpty else { return }
        // Resolve reachability first: only reachable items are actually removed, and the
        // shared-audio survivor check must treat skipped (unreachable) items as survivors.
        var goners: [String: (url: URL, scoped: Bool)] = [:]
        for id in requested {
            guard let item = items[id] else { continue }
            guard let resolved = itemDir(item) else { continue }   // unreachable → keep
            goners[id] = resolved
        }
        let gonerIds = Set(goners.keys)
        guard !gonerIds.isEmpty else { return }
        // Audio files still referenced by a surviving (or skipped) item must not be deleted.
        let survivorAudio = Set(items.values.filter { !gonerIds.contains($0.songId) }.map(\.audioFileName))
        // One listing per dir for the whole batch: an analog cut lookup otherwise re-lists the
        // (thousands-of-files) burns dir PER SONG, and its self-heal re-saves the ledger per
        // song — for records this very call is about to drop.
        var listings: [String: [String]] = [:]
        for (id, resolved) in goners {
            guard let item = items[id] else { continue }
            let dir = resolved.url
            if !item.audioFileName.isEmpty && !survivorAudio.contains(item.audioFileName) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(item.audioFileName))
            }
            if !item.sidecarFileName.isEmpty {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(item.sidecarFileName))
            }
            let listing = {
                if let cached = listings[dir.path] { return cached }
                let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                listings[dir.path] = names
                return names
            }
            if let cut = resolveCutFileName(for: item, in: dir, listing: listing, heal: false) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(cut))
            }
            if resolved.scoped { dir.stopAccessingSecurityScopedResource() }
            removeAuxFiles(forSong: id)
            items[id] = nil
        }
        // Its audio AND all four stems are gone — no dangling hold (`forgetHolds` saves).
        forgetHolds(gonerIds)
        save()
    }

    /// Remove EVERY burned song, then sweep any aux leftovers (the stem cache isn't
    /// ledger-tracked, so stems for never-burned songs linger otherwise). Cancels any
    /// in-flight burn first — otherwise a background download finalizing later would
    /// resurrect its ledger entry + file. Items in an unreachable user folder are kept
    /// (see `removeBurns`). Only files this app provably wrote are touched.
    func removeAllBurns() {
        requestStop()   // halt an in-process burn loop + cancel pending background downloads
        removeBurns(songIds: Array(items.keys))
        sweepAuxFiles { _ in true }
    }

    /// Delete aux files (stems / beat grids) whose parsed songId passes `shouldSweep`,
    /// in every reachable root — subject to the per-root ownership rule (`ownsAuxFile`),
    /// so a user folder's own files are never touched.
    private func sweepAuxFiles(_ shouldSweep: (String) -> Bool) {
        forEachBurnRoot { dir, isUserFolder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names {
                guard let id = Self.auxFileSongId(n), shouldSweep(id),
                      ownsAuxFile(n, inUserFolder: isUserFolder) else { continue }
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            }
        }
    }

    /// Storage-manager prune pre-pass: delete ORPHAN aux files — stems / beat grids for
    /// songs with no ledger entry (auditioned-but-never-burned cache). Cheap space that
    /// should go before any real burned song is evicted.
    func sweepOrphanAuxFiles() {
        sweepAuxFiles { self.items[$0] == nil }
    }

    // MARK: Orphan ADOPTION (tvOS ledger recovery — task #53)

    /// Rebuild ledger entries for burned files found in the app-managed burns dir with NO
    /// ledger record. The tvOS failure mode this heals: media lives in Caches (316cc3cd)
    /// but the pre-#53 ledger lived in App Support — the dir TV hardware refuses to write —
    /// so a relaunch lost the ledger while every burned file survived. Wired at tvOS launch
    /// (PocketDJApp); a healthy launch touches nothing (every sidecar is ledger-claimed, so
    /// the scan is one directory listing and zero file reads).
    ///
    /// Recovery sources, per the burn write path's own contract:
    ///   • songId — the sidecar filename's stable id suffix (`…-<songId>.txt`, task
    ///     CRITIC-A: the descriptive prefix is sanitized so "-" never appears inside a
    ///     token; older/seeded burns are bare `<songId>.txt`).
    ///   • title/artist — the sidecar's first line ("Artist — Title", `buildSidecar`).
    ///   • bpm/key/camelot/duration/startMs/source — the sidecar's "-- Raw JSON --"
    ///     `manifestEntry` block, when present.
    ///   • audio file — digital: the `…-<songId>.mp3` twin; analog: the shared album file
    ///     via the manifest key's basename (`…-<albumId>.mp3`), with the per-song cut
    ///     (also suffixed `-<songId>.mp3`) recorded as `cutFileName`, never as the audio.
    /// CONSERVATIVE by design: a sidecar with no locatable audio adopts nothing (the song
    /// simply re-burns), and an id already in the ledger is never overwritten. Returns the
    /// number of songs adopted.
    @discardableResult
    func adoptOrphanedBurns() -> Int {
        guard let dir = appBurnsDir(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        // Audio candidates by their stable id suffix. Stems ("stem-<id>-<part>.mp3") can
        // never collide with a songId suffix, but exclude them anyway — belt and braces.
        var audioBySuffix: [String: String] = [:]
        for name in names where (name.hasSuffix(".mp3") || name.hasSuffix(".wav")) && !name.hasPrefix("stem-") {
            let base = (name as NSString).deletingPathExtension
            // First writer wins — identical suffixes should not exist; determinism matters more.
            let suffix = Self.stableIdSuffix(ofBaseName: base)
            if audioBySuffix[suffix] == nil { audioBySuffix[suffix] = name }
        }
        let claimedSidecars = Set(items.values.map(\.sidecarFileName))
        var adopted = 0
        for name in names where name.hasSuffix(".txt") {
            guard !claimedSidecars.contains(name) else { continue }
            let songId = Self.stableIdSuffix(ofBaseName: (name as NSString).deletingPathExtension)
            guard !songId.isEmpty, items[songId] == nil else { continue }
            guard let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            else { continue }
            let parsed = Self.parseSidecarForAdoption(text)
            let entry = parsed.entry
            let source = entry?.source ?? "digital"
            var audioName: String?
            var cutName: String?
            if source == "analog", let entry {
                // The playback source is the SHARED album file (seek via startMs) — the
                // per-song cut is export-only and must not be adopted as the audio.
                let albumToken = ((entry.key as NSString).lastPathComponent as NSString).deletingPathExtension
                if !albumToken.isEmpty { audioName = audioBySuffix[albumToken] }
                if audioBySuffix[songId] != audioName { cutName = audioBySuffix[songId] }
            } else {
                audioName = audioBySuffix[songId]
            }
            guard let audioName else { continue }
            let audioURL = dir.appendingPathComponent(audioName)
            let attrs = try? FileManager.default.attributesOfItem(atPath: audioURL.path)
            let bytes = (attrs?[.size] as? Int) ?? 0
            guard bytes > 0 else { continue }
            let downloadedMs = ((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970).map { $0 * 1000 } ?? now
            items[songId] = BurnItem(
                songId: songId,
                title: parsed.title ?? songId, artist: parsed.artist ?? "",
                audioFileName: audioName, sidecarFileName: name,
                source: source,
                bpm: entry?.bpm, musicalKey: entry?.musicalKey, camelot: entry?.camelot,
                durationMs: entry?.durationMs,
                startMs: source == "analog" ? entry?.startMs : nil,
                bytes: bytes, rippedAt: entry?.rippedAt,
                downloadedAt: downloadedMs, state: .ready, error: nil,
                wasAppStorage: true,
                cutFileName: cutName,
                // The true S3 Last-Modified is gone with the ledger; the file's own mtime
                // keeps the "re-pull when S3 is newer" comparison working (a genuinely
                // newer remote cut still re-downloads on the next burn pass).
                cutDownloadedAt: cutName == nil ? nil : downloadedMs)
            adopted += 1
            // Recovered media is treated as a download: never let a stale hold expire it.
            forgetHolds([songId], audioOnly: true)
        }
        if adopted > 0 { save() }
        return adopted
    }

    /// The stable id token a burned filename ends in: everything after the LAST "-" of the
    /// basename — safe because `sanitizeToken` strips "-" INSIDE descriptive tokens (a value
    /// containing "-" can't fake extra tokens) — or the whole basename for suffix-only names
    /// (`<songId>.mp3`, older burns + seeded fixtures).
    nonisolated static func stableIdSuffix(ofBaseName base: String) -> String {
        if let r = base.range(of: "-", options: .backwards) { return String(base[r.upperBound...]) }
        return base
    }

    /// What `adoptOrphanedBurns` recovers from one sidecar. Header parse only — the ledger
    /// stays the machine contract; this is disaster recovery, not a data path.
    struct AdoptedSidecar {
        var artist: String?
        var title: String?
        var entry: RipsStore.ManifestEntry?
    }

    /// Parse a sidecar for adoption: first line "Artist — Title" (the em-dash separator
    /// `buildSidecar` writes; split on the FIRST occurrence so a title containing " — "
    /// survives) + the trailing "-- Raw JSON --" block's `manifestEntry` (bpm/key/camelot/
    /// startMs/source), which `buildSidecar` embeds precisely so header and JSON agree.
    nonisolated static func parseSidecarForAdoption(_ text: String) -> AdoptedSidecar {
        var out = AdoptedSidecar()
        if let first = text.split(separator: "\n", omittingEmptySubsequences: false).first {
            let line = String(first)
            if let r = line.range(of: " — ") {
                let artist = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let title = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                out.artist = artist.isEmpty || artist == "—" ? nil : artist
                out.title = title.isEmpty || title == "—" ? nil : title
            }
        }
        if let marker = text.range(of: "-- Raw JSON --") {
            let jsonText = String(text[marker.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = jsonText.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let entryObj = obj["manifestEntry"],
               JSONSerialization.isValidJSONObject(entryObj),
               let entryData = try? JSONSerialization.data(withJSONObject: entryObj) {
                out.entry = try? JSONDecoder().decode(RipsStore.ManifestEntry.self, from: entryData)
            }
        }
        return out
    }

    /// Total on-disk bytes of burned media (audio + sidecars + cuts + stems + beat grids)
    /// across both roots. Counts ONLY files this app provably wrote — ledger-recorded
    /// names + owned aux files — never a user folder's unrelated files.
    func burnedUsageBytes() -> Int {
        var ledgerNames = Set<String>()
        for it in items.values {
            if !it.audioFileName.isEmpty { ledgerNames.insert(it.audioFileName) }
            if !it.sidecarFileName.isEmpty { ledgerNames.insert(it.sidecarFileName) }
            if let c = it.cutFileName { ledgerNames.insert(c) }
        }
        var total = 0
        forEachBurnRoot { dir, isUserFolder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names where ledgerNames.contains(n) || ownsAuxFile(n, inUserFolder: isUserFolder) {
                let path = dir.appendingPathComponent(n).path
                if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
                    total += size
                }
            }
        }
        return total
    }

    /// The prune planner's output: the burned footprint measured by ONE disk scan, and the
    /// songs to evict (in eviction order) to fit the cap(s), with the projected footprint.
    struct EvictionPlan: Equatable {
        var usageBytes: Int          // measured footprint BEFORE any eviction
        var projectedBytes: Int      // footprint once `evict` is gone (estimate; re-measure after)
        var evict: [String]
    }

    /// Plan a soft-cap prune with ONE scan of each burn root: walk `order` (eviction
    /// priority), crediting each song the bytes `removeBurns` would actually free — its
    /// sidecar, cut, stems and beat grid, plus the audio file only once no other ledger item
    /// still references it (a shared analog album mp3 frees with its LAST song) — until the
    /// footprint fits `capBytes` and the ready count fits `capSongs`. Pure planning; deletes
    /// nothing. Replaces re-measuring the whole disk after every single eviction, which on a
    /// 35 GB library pinned the main thread long enough for the watchdog to kill the app on
    /// every launch (the stamp that would have stopped the retry never got written).
    func planEviction(order: [String], capBytes: Int, capSongs: Int) -> EvictionPlan {
        var ledgerNames = Set<String>()
        var audioRefs: [String: Int] = [:]
        for it in items.values {
            if !it.audioFileName.isEmpty {
                ledgerNames.insert(it.audioFileName)
                audioRefs[it.audioFileName, default: 0] += 1
            }
            if !it.sidecarFileName.isEmpty { ledgerNames.insert(it.sidecarFileName) }
            if let c = it.cutFileName { ledgerNames.insert(c) }
        }
        var sizes: [String: [String: Int]] = [:]   // root path → counted file name → bytes
        var listings: [String: [String]] = [:]
        var appRoot: String?
        var userRoot: String?
        var usage = 0
        forEachBurnRoot { dir, isUserFolder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            if isUserFolder { userRoot = dir.path } else { appRoot = dir.path }
            listings[dir.path] = names
            var counted: [String: Int] = [:]
            for n in names where ledgerNames.contains(n) || ownsAuxFile(n, inUserFolder: isUserFolder) {
                let path = dir.appendingPathComponent(n).path
                if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
                    counted[n] = size
                    usage += size
                }
            }
            sizes[dir.path] = counted
        }
        var projected = usage
        var songCount = readyBurnedIds.count
        var evict: [String] = []
        for id in order {
            guard projected > capBytes || songCount > capSongs else { break }
            guard let item = items[id] else { continue }
            // Same reachability rule as `removeBurns`: an unresolvable root's item is kept.
            guard let root = (item.wasAppStorage ?? true) ? appRoot : userRoot,
                  let counted = sizes[root] else { continue }
            var freed = 0
            if !item.sidecarFileName.isEmpty { freed += counted[item.sidecarFileName] ?? 0 }
            if let cut = item.cutFileName, let size = counted[cut] {
                freed += size
            } else if item.source == "analog",
                      let cut = Self.cutFileName(amongst: listings[root] ?? [], songId: id,
                                                 audioFileName: item.audioFileName) {
                freed += counted[cut] ?? 0
            }
            if !item.audioFileName.isEmpty {
                let left = (audioRefs[item.audioFileName] ?? 1) - 1
                audioRefs[item.audioFileName] = left
                if left <= 0 { freed += counted[item.audioFileName] ?? 0 }
            }
            // Aux files go from EVERY root (`removeAuxFiles`).
            let auxNames = Self.stemNames.map { Self.stemFileName(id, $0) } + [Self.beatgridFileName(id), Self.lyricsFileName(id)]
            for (_, rootCounted) in sizes {
                for n in auxNames { freed += rootCounted[n] ?? 0 }
            }
            projected -= freed
            evict.append(id)
            if item.state == .ready { songCount -= 1 }
        }
        return EvictionPlan(usageBytes: usage, projectedBytes: projected, evict: evict)
    }

    /// Ready burned songs grouped by artist with APPROXIMATE attributable bytes (each
    /// unique audio file counted once within the group — a shared analog album mp3 may
    /// survive a per-artist delete if another artist's song on the same record still
    /// references it). Sorted by artist for the Storage manager list.
    struct ArtistUsage: Identifiable, Equatable {
        let artist: String
        let songIds: [String]
        let bytes: Int
        var id: String { artist }
    }
    func usageByArtist() -> [ArtistUsage] {
        let ready = items.values.filter { $0.state == .ready }
        let groups = Dictionary(grouping: ready) { $0.artist.isEmpty ? "Unknown artist" : $0.artist }
        return groups.map { artist, group in
            ArtistUsage(artist: artist,
                        songIds: group.map(\.songId).sorted(),
                        bytes: Self.uniqueAudioBytes(group))
        }
        .sorted { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
    }

    /// The subset of `ids` that are burned + ready (what a per-collection delete removes).
    func readyBurnedIds(in ids: [String]) -> [String] {
        ids.filter { items[$0]?.state == .ready }
    }

    /// EVERY song with a burned file ready on this device — audio that can start with no
    /// network at all. (The Collectors Puzzle sampler takes this to guarantee the card it
    /// shows is a card you can hear.)
    var readyBurnedIds: Set<String> {
        Set(items.compactMap { $0.value.state == .ready ? $0.key : nil })
    }

    /// Approximate on-disk bytes attributable to a set of burned songs (unique audio files
    /// counted once). For the Storage manager's per-collection rows.
    func approximateBytes(forSongs ids: [String]) -> Int {
        Self.uniqueAudioBytes(ids.compactMap { items[$0] }.filter { $0.state == .ready })
    }

    /// Sum each DISTINCT audio file's recorded bytes once (analog albums share one mp3
    /// across their songs, each carrying the whole file's byte count).
    private static func uniqueAudioBytes(_ group: [BurnItem]) -> Int {
        var seen = Set<String>(); var total = 0
        for it in group where !it.audioFileName.isEmpty && seen.insert(it.audioFileName).inserted {
            total += it.bytes
        }
        return total
    }

    /// Parse a non-ledger companion file this app writes, returning the embedded songId
    /// iff `name` matches an EXACT deterministic shape — a stem
    /// `stem-<songId>-<part>.mp3` (part ∈ vocals/drums/bass/other) or a beat-grid sidecar
    /// `analysis-<songId>.json`. A loose prefix match isn't enough: a user's own
    /// `stem-loop.mp3` in their picked folder must never parse.
    nonisolated static func auxFileSongId(_ name: String) -> String? {
        if name.hasPrefix("stem-") && name.hasSuffix(".mp3") {
            let core = String(name.dropFirst("stem-".count).dropLast(".mp3".count))
            for part in stemNames where core.hasSuffix("-\(part)") {
                let id = String(core.dropLast(part.count + 1))
                return id.isEmpty ? nil : id
            }
            return nil
        }
        for prefix in ["analysis-", "lyrics-"] where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            let id = String(name.dropFirst(prefix.count).dropLast(".json".count))
            return id.isEmpty ? nil : id
        }
        return nil
    }

    /// Whether an aux file BELONGS TO THIS APP in the given root. In the app-managed root
    /// any exact-shaped name qualifies (the dir is app-private, so everything there is
    /// ours). In a USER-PICKED folder the embedded songId must additionally be one the
    /// app knows (burn ledger or rips manifest) — a user's own coincidentally-named file
    /// is never counted or deleted. Conservative when offline (unknown id → not ours).
    private func ownsAuxFile(_ name: String, inUserFolder: Bool) -> Bool {
        guard let id = Self.auxFileSongId(name) else { return false }
        guard inUserFolder else { return true }
        return items[id] != nil || rips.manifest[id] != nil
    }

    /// Delete a song's non-ledger companion files (4 stems + beat-grid sidecar) from BOTH
    /// possible roots — they're written to the ACTIVE folder, which may have changed since.
    /// Exact deterministic names only, so this is safe in a user-picked folder.
    private func removeAuxFiles(forSong songId: String) {
        forEachBurnRoot { dir, _ in
            for name in Self.stemNames {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.stemFileName(songId, name)))
            }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.beatgridFileName(songId)))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.lyricsFileName(songId)))
        }
    }

    // MARK: Stem usage + cleanup (Settings ▸ Storage — MISC1)

    /// A `stem-<id>-<part>.mp3` name (part ∈ stemNames). Stricter than the caller checking
    /// `auxFileSongId != nil` alone would be — it must NEVER match a beat-grid
    /// `analysis-<id>.json`, so "remove stems" can't wipe beat grids.
    private static func isStemFile(_ name: String) -> Bool {
        name.hasPrefix("stem-") && name.hasSuffix(".mp3") && auxFileSongId(name) != nil
    }

    /// On-disk bytes of just the owned STEM files across both roots — broken out of
    /// `burnedUsageBytes()` so Storage shows stems as a separate, independently-clearable line.
    func stemUsageBytes() -> Int { stemBytesMatching { _ in true } }

    /// Owned stem bytes for a specific set of songIds (both roots).
    private func stemBytes(forSongs ids: [String]) -> Int {
        let want = Set(ids)
        return stemBytesMatching { want.contains($0) }
    }

    /// Sum owned stem-file bytes whose parsed songId passes `include`, in every reachable root.
    private func stemBytesMatching(_ include: (String) -> Bool) -> Int {
        var total = 0
        forEachBurnRoot { dir, isUserFolder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names where Self.isStemFile(n) && ownsAuxFile(n, inUserFolder: isUserFolder) {
                guard let id = Self.auxFileSongId(n), include(id) else { continue }
                let path = dir.appendingPathComponent(n).path
                if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
                    total += size
                }
            }
        }
        return total
    }

    /// Stem bytes attributed to each artist whose songs are burned + ready (grouped like
    /// `usageByArtist`). Only ledgered songs carry an artist; orphan (auditioned-only) stems
    /// have none — those are reachable solely via `removeAllStems`. Artists with no stems on
    /// disk are omitted.
    func stemUsageByArtist() -> [ArtistUsage] {
        let ready = items.values.filter { $0.state == .ready }
        let groups = Dictionary(grouping: ready) { $0.artist.isEmpty ? "Unknown artist" : $0.artist }
        return groups.compactMap { artist, group in
            let ids = group.map(\.songId)
            let bytes = stemBytes(forSongs: ids)
            guard bytes > 0 else { return nil }
            return ArtistUsage(artist: artist, songIds: ids.sorted(), bytes: bytes)
        }
        .sorted { $0.artist.localizedCaseInsensitiveCompare($1.artist) == .orderedAscending }
    }

    /// Delete EVERY owned stem file (both roots), leaving beat grids and burned audio intact.
    /// Gated on the stem name shape (never `analysis-*.json`). `protecting` skips songIds whose
    /// stems are loaded in a live player.
    func removeAllStems(protecting: Set<String> = []) {
        forEachBurnRoot { dir, isUserFolder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for n in names where Self.isStemFile(n) && ownsAuxFile(n, inUserFolder: isUserFolder) {
                if let id = Self.auxFileSongId(n), protecting.contains(id) { continue }
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            }
        }
        forgetHolds(temporaryHolds.keys.filter { !protecting.contains($0) }, stemsOnly: true)
    }

    /// Delete just the stem files (the 4 parts) for the given songs, both roots — beat grids
    /// stay. Deterministic names only, so this is safe in a user-picked folder.
    func removeStems(forSongs ids: [String], protecting: Set<String> = []) {
        forEachBurnRoot { dir, _ in
            for songId in ids where !protecting.contains(songId) {
                for part in Self.stemNames {
                    try? FileManager.default.removeItem(
                        at: dir.appendingPathComponent(Self.stemFileName(songId, part)))
                }
            }
        }
        forgetHolds(ids.filter { !protecting.contains($0) }, stemsOnly: true)
    }

    /// Visit each possible burn root once — the app-managed `burns/` dir, then the
    /// user-picked folder (when its bookmark resolves) with `isUserFolder: true`. Holds
    /// the security scope around the visit.
    private func forEachBurnRoot(_ body: (URL, _ isUserFolder: Bool) -> Void) {
        var visited = Set<String>()
        if let app = appBurnsDir(), visited.insert(app.path).inserted { body(app, false) }
        guard settings?.burnFolderBookmark != nil,
              let user = resolveBurnFolder(allowRePersist: false, requireWritable: false),
              user.isUserFolder else { return }
        defer { if user.scoped { user.url.stopAccessingSecurityScopedResource() } }
        if visited.insert(user.url.path).inserted { body(user.url, true) }
    }

    /// Prune index entries whose audio file vanished (iOS purges Application Support
    /// under storage pressure without touching the index). Call at launch.
    func reconcileOnLaunch() {
        var changed = false
        for (songId, item) in items where item.state == .ready {
            // Resolve per-item against the dir it was ACTUALLY written to. If that dir is
            // currently unresolvable (a user folder that's unmounted/ejected), SKIP the item
            // — never prune based on a folder it was never written to (no data destruction).
            guard let (dir, scoped) = itemDir(item) else { continue }
            let url = dir.appendingPathComponent(item.audioFileName)
            let exists = FileManager.default.fileExists(atPath: url.path)
            if !exists {
                if scoped { dir.stopAccessingSecurityScopedResource() }
                items[songId] = nil; changed = true
                continue
            }
            // SELF-HEAL poisoned items (2026-09-01): a build shipped that finalized S3's
            // ~536-byte "400 InvalidArgument" XML body as the downloaded mp3 — a .ready item
            // whose file can never play (rows list, decks silently refuse). Detect by the two
            // facts that separate it from ANY real audio: implausibly small, and starting with
            // an XML/HTML error document. Delete both record and file so the normal download
            // path re-fetches through the fixed request. The 4 KB floor is far below any real
            // capture (a 1-second 256 kbps mp3 is ~32 KB) and far above the error bodies.
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            var poisoned = false
            if size < 4_096 {
                if let fh = FileManager.default.contents(atPath: url.path) {
                    let head = String(decoding: fh.prefix(16), as: UTF8.self)
                    poisoned = head.hasPrefix("<?xml") || head.hasPrefix("<Error") || head.hasPrefix("<!DOCT") || head.hasPrefix("<html")
                }
            }
            if poisoned {
                try? FileManager.default.removeItem(at: url)
                items[songId] = nil; changed = true
            }
            if scoped { dir.stopAccessingSecurityScopedResource() }
        }
        // A dropped row's audio is gone: no hold may outlive it (a later re-landing of the same
        // id must start from "pinned unless the buffer creates it").
        forgetHolds(temporaryHolds.keys.filter { temporaryHolds[$0]?.audio == true && items[$0] == nil }, audioOnly: true)
        if changed { save() }
    }

    /// TEST SEAM: insert a `.ready` app-storage item directly — the reconcile/self-heal tests
    /// fabricate on-disk states (a poisoned error-body "mp3") that no real burn flow produces.
    func injectItemForTesting(songId: String, audioFileName: String) {
        items[songId] = BurnItem(songId: songId, title: songId, artist: "T",
                                 audioFileName: audioFileName, sidecarFileName: "",
                                 source: "digital", bpm: nil, musicalKey: nil, camelot: nil,
                                 durationMs: nil, startMs: nil, bytes: 0, rippedAt: nil,
                                 downloadedAt: Date().timeIntervalSince1970 * 1000,
                                 state: .ready, error: nil, wasAppStorage: true)
    }

    // MARK: Recognizer "add to Apple Music → burn to device"

    /// One recognized track to rip + burn (the ＋ flow's payload).
    struct RipBurnTrack { let id, title, artist: String; let appleMusicId: String?; let lengthMs: Int? }

    /// Per-flow rip→burn lifecycles, owned by the store so they SURVIVE the Shazam result
    /// sheet being dismissed (a view-owned `Task` would cancel on disappear). Just the
    /// Task handles — the OBSERVED progress lives in `ripBurning`/`ripBurnError`.
    @ObservationIgnored private var ripBurnTasks: [String: Task<Void, Never>] = [:]

    /// Observed: songs with a recognizer rip→burn in flight. Drives the section's
    /// spinner — a plain @ObservationIgnored dict would not invalidate the view when it
    /// clears, leaving a stuck spinner on a silent failure.
    private(set) var ripBurning: Set<String> = []
    /// Observed: last rip→burn failure message per song (cleared on a new start / success).
    private(set) var ripBurnError: [String: String] = [:]

    /// True while a recognizer-initiated rip→burn for this song is still running.
    func isRipBurning(_ songId: String) -> Bool { ripBurning.contains(songId) }
    /// A surfaced rip→burn failure message for this song, if any.
    func ripBurnErrorMessage(_ songId: String) -> String? { ripBurnError[songId] }
    /// True while the (background) device download of an already-ripped song is in flight —
    /// covers the window after the rip task hands off to the transfer coordinator but before
    /// the file finalizes, so the UI doesn't briefly read as idle.
    func isDownloadingToDevice(_ songId: String) -> Bool { items[songId]?.state == .downloading }

    /// The recognizer's ＋ path AFTER the catalog add: rip the track (real-time capture on
    /// the rip server) then burn the result into the user's burn folder so it plays/mixes
    /// fully offline. Idempotent per song; the Task is store-owned so it outlives the sheet.
    func startRipAndBurn(songId: String, title: String, artist: String,
                         appleMusicId: String?, lengthMs: Int?) {
        pin(songIds: [songId], reason: "rip-burn")   // explicit — even when already on device
        guard ripBurnTasks[songId] == nil, localURL(forSong: songId) == nil else { return }
        ripBurning.insert(songId); ripBurnError[songId] = nil
        ripBurnTasks[songId] = Task { [weak self] in
            await self?.ripAndBurn(songId: songId, title: title, artist: artist,
                                   appleMusicId: appleMusicId, lengthMs: lengthMs)
            self?.ripBurning.remove(songId)
            self?.ripBurnTasks[songId] = nil
        }
    }

    /// Batched album variant: enqueue every track ONCE, then run a SINGLE shared poll loop
    /// (one manifest refresh per tick) that burns each as it lands — so a 12-track album
    /// doesn't fan out 12 independent 30-min timers + 12 simultaneous manifest GETs against
    /// the concurrency-1 real-time ripper. Budget scales with track count (serial capture).
    func startRipAndBurnAlbum(_ tracks: [RipBurnTrack]) {
        pin(songIds: tracks.map(\.id), reason: "rip-burn")
        let todo = tracks.filter { localURL(forSong: $0.id) == nil }
        guard !todo.isEmpty else { return }
        let key = "album:" + todo.map(\.id).sorted().joined(separator: ",")
        guard ripBurnTasks[key] == nil else { return }
        todo.forEach { ripBurning.insert($0.id); ripBurnError[$0.id] = nil }
        ripBurnTasks[key] = Task { [weak self] in
            await self?.ripAndBurnAlbum(todo)
            self?.ripBurnTasks[key] = nil
        }
    }

    private func ripAndBurn(songId: String, title: String, artist: String,
                            appleMusicId: String?, lengthMs: Int?) async {
        if localURL(forSong: songId) != nil { return }   // already on device

        // Capture first when it isn't already in the S3 manifest.
        if rips.cachedURL(songId) == nil {
            switch await rips.requestRip(songId: songId, title: title, artist: artist,
                                         appleMusicId: appleMusicId, lengthMs: lengthMs) {
            case .ready, .queued, .inflight: break
            case .noServer: ripBurnError[songId] = "No rip server — can’t download"; return
            case .unknown:  ripBurnError[songId] = "Rip server can’t capture this track"; return
            case .failed:   ripBurnError[songId] = "Couldn’t start the download"; return
            }
            // Real-time capture: poll the manifest AND the job until the rip lands. The job
            // poll lets a worker error short-circuit instead of waiting out the cap.
            let start = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
                await rips.refreshManifest()
                if rips.cachedURL(songId) != nil { break }
                if await rips.refreshJob(songId) == .error {
                    ripBurnError[songId] = "The rip failed on the server"; return
                }
                if Date().timeIntervalSince(start) > 30 * 60 {
                    ripBurnError[songId] = "Download timed out"; return
                }
            }
        }

        guard rips.cachedURL(songId) != nil else { return }
        _ = await burn([(id: songId, title: title, artist: artist)])
    }

    private func ripAndBurnAlbum(_ tracks: [RipBurnTrack]) async {
        let byId = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var pending = Set<String>()
        for t in tracks {
            if rips.cachedURL(t.id) != nil { pending.insert(t.id); continue }
            switch await rips.requestRip(songId: t.id, title: t.title, artist: t.artist,
                                         appleMusicId: t.appleMusicId, lengthMs: t.lengthMs) {
            case .ready, .queued, .inflight: pending.insert(t.id)
            case .noServer, .unknown, .failed:
                ripBurnError[t.id] = "Couldn’t queue the download"; ripBurning.remove(t.id)
            }
        }
        // One shared loop. Budget accounts for SERIAL real-time capture (concurrency-1).
        let start = Date()
        let cap = TimeInterval(max(pending.count, 1)) * 15 * 60
        while !pending.isEmpty && !Task.isCancelled {
            let ready = pending.filter { rips.cachedURL($0) != nil }
            for id in ready {
                if let t = byId[id] { _ = await burn([(id: t.id, title: t.title, artist: t.artist)]) }
                ripBurning.remove(id)
            }
            pending.subtract(ready)
            if pending.isEmpty { break }
            if Date().timeIntervalSince(start) > cap { break }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await rips.refreshManifest()
        }
        for id in pending { ripBurning.remove(id); ripBurnError[id] = "Download timed out" }
    }

    // MARK: The serial download queue

    /// BURN a collection's songs ONE BY ONE: download each already-ripped song's durable
    /// mp3 + write its `.txt` sidecar, persisting both into app-managed storage and
    /// recording the result in the index. NEVER blocks on a live rip (skips not-yet-ripped
    /// songs). Per-item try/catch → partial success; disk-full aborts the remainder.
    /// Empty input is a no-op.
    @discardableResult
    /// `automatic`: a background caller (the Mix download lane) — honours the rejected-token
    /// re-probe hold. A USER burn always probes immediately (the user may have just fixed it).
    func burn(_ songs: [(id: String, title: String, artist: String)], automatic: Bool = false) async -> BurnResult {
        stopRequested = false   // Feature 1: fresh STOP signal for this run.
        // Reset the coordinator's run-scoped progress counters so a 2nd burn doesn't show
        // "Burning 4 of 5" (the totals are NOT monotonic across runs).
        transfers?.beginRun()
        let unique = orderedUnique(songs)
        var result = BurnResult(total: unique.count)
        guard !unique.isEmpty else { return result }
        // EXPLICIT Download / Mix-lane action (np-mix-mode §3.3): pin FIRST — the freshness
        // check below skips files that are already there, and a buffered (temporary) copy must
        // become a download either way. Pinned again per landed item and at the end, so a
        // buffer asset that lands mid-run can never stay temporary.
        let pinReason = automatic ? "mix-download" : "download"
        pin(songIds: unique.map(\.id), reason: pinReason)
        defer { pin(songIds: unique.map(\.id), reason: pinReason) }

        // Feature 2: resolve the active burn folder ONCE for the whole run (user-picked +
        // security-scoped when set, else Application Support). Bracket scoped access around
        // the entire loop; re-persist a stale bookmark on this (write) path.
        guard let folder = resolveBurnFolder(allowRePersist: true) else {
            // A run that dies HERE records no items — invisible in the UI beyond a frozen
            // counter (the TV "0 of 391" hunt). Name it in the stream.
            DiagLog.shared.log("error", "burn run: NO writable burn folder — \(unique.count) songs dropped")
            result.failed = unique.count; return result
        }
        let dir = folder.url
        let isUserFolder = folder.isUserFolder
        defer { if folder.scoped { dir.stopAccessingSecurityScopedResource() } }

        // Background path: capture the user folder's security-scoped bookmark ONCE for this run,
        // to STORE on each TransferRecord. The off-main delegate resolves the destination from
        // this Data (not a @MainActor closure), so a cold-relaunched delegate writes to the right
        // folder without ever touching the main actor. nil for app-storage (the delegate then
        // resolves Application Support directly). We're holding scoped access to `dir` here, so
        // this is the moment the bookmark can be minted.
        let runBookmark: Data? = (isUserFolder && transfers != nil) ? Self.makeBookmark(for: dir) : nil

        // Feature 2: PROBE the folder ONCE with a sentinel write+delete. If it fails, abort
        // with a single clear message (mirroring the out-of-space abort) instead of N
        // per-item errors.
        let sentinel = dir.appendingPathComponent(".pdj-burn-probe-\(UUID().uuidString)")
        do {
            try Data("ok".utf8).write(to: sentinel, options: .atomic)
            try? FileManager.default.removeItem(at: sentinel)
        } catch {
            try? FileManager.default.removeItem(at: sentinel)
            DiagLog.shared.log("error", "burn run: folder probe write failed — \(error.localizedDescription)")
            result.folderUnavailable = true
            return result
        }

        var done = 0
        for song in unique {
            // Feature 1: STOP / cancel is checked ONLY here (loop top) — never mid-item, so
            // each item is fully written+recorded or never started (no orphan sidecar).
            if stopRequested || Task.isCancelled { result.stopped = true; break }

            // ONE progress counter for the whole burn. The IN-PROCESS path drives the single
            // "Burning X of N" pill off `progress`; the BACKGROUND (iOS) path drives it off the
            // coordinator's `backgroundProgress` instead, so don't set `progress` there (it would
            // race the async download counter and make the number jump).
            if transfers == nil {
                progress = Progress(done: done, total: unique.count, label: "\(song.artist) — \(song.title)")
            }
            defer { done += 1 }

            // (1) Idempotency: already burned, file present, right size, not stale → skip.
            // Resolve freshness against the dir the EXISTING item was actually written to.
            if let existing = items[song.id], existing.state == .ready,
               let (exDir, exScoped) = itemDir(existing) {
                var replaced = false, newerDate = false
                if let e = rips.manifest[song.id], Self.isNewerRecording(e, than: existing) {
                    newerDate = true
                    do {
                        replaced = try await !isSameBytes(existing, e, unmeteredOnly: false)
                        if !replaced, let at = e.rippedAt { stampSame([(existing, at)]) }
                    } catch {}      // couldn't ask: the playable file stays, and is checked again later
                }
                // (past the byte check only the file itself counts, not the library's date)
                let byFile = newerDate || existing.sameAsRippedAt != nil
                let fresh = !replaced && isFresh(existing, dir: exDir, rippedAt: byFile ? nil : rips.manifest[song.id]?.rippedAt)
                if exScoped { exDir.stopAccessingSecurityScopedResource() }
                if fresh {
                    result.burned += 1
                    // Even when the album audio is already fresh, make sure the per-song analog cut
                    // is present/current (in-process path only — background runs a post-pass).
                    if transfers == nil, let e = rips.manifest[song.id] {
                        await exportAnalogCut(songId: song.id, entry: e, dir: dir)
                    }
                    continue
                }
            }

            // (2) Not-ripped short-circuit — Burn never blocks on the 30-min ensureURL.
            guard let entry = rips.manifest[song.id] else {
                let why = rips.hasServer ? "not ripped — Rip first" : "not ripped (no rip server)"
                items[song.id] = errorItem(song, message: why)
                result.notRipped += 1
                continue
            }
            // This download replaces an older recording: what was made from that one goes when the
            // new file lands (a failed attempt leaves the mark for the next one).
            if let old = items[song.id], old.replacingSince == nil, Self.isNewerRecording(entry, than: old) {
                items[song.id]?.replacingSince = now
            }
            // MUST-1: the rips bucket is private — a playable URL costs a presign round
            // trip. Longer TTL than interactive playback (6h): this download may sit
            // queued behind others in `transfers` for a while before its turn runs.
            // Serverless falls back to the direct URL (see RipsStore.ensureURL) — there's
            // no rip-server to presign against.
            // An AUTOMATIC burn inside a rejected token's re-probe window: don't spend a guaranteed 401.
            var presigned = rips.hasServer
                ? (automatic && rips.authHoldoff ? nil : try? await rips.presignedURL(for: song.id, ttlSeconds: 21_600))
                : rips.cachedURL(song.id)
            // FUNNEL FLAKINESS (TV field 2026-09-03): a presign occasionally eats its full 12 s
            // timeout on a cold ingress path while the immediate retry rides a warm one — and on
            // this serial lane one slow track dams the whole run. One retry, then the error.
            // …but never retry a REJECTED token: the second 401 is guaranteed and only doubles
            // the server-side noise (the 2026-10-30 iPad run: 2 presigns × every track).
            if presigned == nil, rips.hasServer, !rips.isAuthRejected {
                presigned = try? await rips.presignedURL(for: song.id, ttlSeconds: 21_600)
            }
            guard let durableURL = presigned else {
                // An older recording that plays is better than an error row; it is replaced later.
                if let old = items[song.id], old.state == .ready, old.replacingSince != nil, hasLocalFile(forSong: song.id) {
                    result.failed += 1
                    continue
                }
                items[song.id] = errorItem(song, message: rips.isAuthRejected
                    ? "import server rejected this device's token — re-enter it in Settings ▸ Import server"
                    : "couldn't get a playback URL — check the rip server")
                result.notRipped += 1
                continue
            }

            // (the old file is out of play from here, so the new stems are offered)
            let replacingSince = items[song.id]?.replacingSince
            if replacingSince != nil, rips.withheldIds.contains(song.id) { rips.withheldIds.remove(song.id) }

            // BACKGROUND PATH: hand the durable mp3 to a background download task that survives
            // suspend. Pre-render the sidecar HERE (on the main actor) so the nonisolated
            // delegate can finish a cold-launch file with no catalog lookup, persist the
            // `.downloading` item IMMEDIATELY (incremental — a relaunch knows what's pending),
            // and DON'T await bytes (the delegate finalizes via `finalizeBurn`).
            if let transfers {
                // CRITIC-A — resolve the catalog lookup BEFORE building the filenames so the
                // descriptive name can use the IndexSong/IndexAlbum. BASE id: a VARIANT burn
                // ("sng_…_clean") isn't in the catalog — its base song names the file, while
                // the filename's trailing "-<songId>" keeps the VARIANT id (distinct file,
                // self-heal scan safe).
                let (s, a) = lookup?(SongVariant.baseId(song.id)) ?? (nil, nil)
                let (audioName, sidecarName) = fileNames(for: song.id, entry: entry, song: s, album: a)
                let sidecar = Self.buildSidecar(songId: song.id, fallback: song, song: s, album: a, entry: entry)
                let record = TransferCoordinator.TransferRecord(
                    taskIdentifier: 0, songId: song.id, kind: .burn,
                    audioFileName: audioName, sidecarFileName: sidecarName, sidecarText: sidecar,
                    wasAppStorage: !isUserFolder, burnFolderBookmark: runBookmark, expectedBytes: nil,
                    manifestKey: entry.key, source: entry.source ?? "digital",
                    bpm: entry.bpm, musicalKey: entry.musicalKey, camelot: entry.camelot,
                    durationMs: entry.durationMs,
                    startMs: entry.source == "analog" ? entry.startMs : nil,
                    rippedAt: entry.rippedAt, title: song.title, artist: song.artist,
                    createdAt: now)
                items[song.id] = BurnItem(
                    songId: song.id, title: song.title, artist: song.artist,
                    audioFileName: audioName, sidecarFileName: sidecarName,
                    source: entry.source ?? "digital",
                    bpm: entry.bpm, musicalKey: entry.musicalKey, camelot: entry.camelot,
                    durationMs: entry.durationMs,
                    startMs: entry.source == "analog" ? entry.startMs : nil,
                    bytes: 0, rippedAt: entry.rippedAt, downloadedAt: now,
                    state: .downloading, error: nil, wasAppStorage: !isUserFolder,
                    replacingSince: replacingSince)
                save()   // incremental persistence — survive relaunch mid-flight
                transfers.enqueueDownload(url: durableURL, token: rips.token,
                                          profileId: rips.profileIdProvider(), record: record)
                result.burned += 1   // "enqueued" — the overlay tracks completion via the coordinator
                continue
            }

            items[song.id]?.state = .downloading

            do {
                guard let (data, entry) = try await rips.downloadDataIfCached(song) else {
                    // Manifest changed out from under us mid-run — treat as not ripped.
                    items[song.id] = errorItem(song, message: "not ripped — Rip first")
                    result.notRipped += 1
                    continue
                }

                // CRITIC-A — resolve the catalog lookup BEFORE building the filenames so the
                // descriptive name can use the IndexSong/IndexAlbum. BASE id — see the
                // background-path twin above.
                let (s, a) = lookup?(SongVariant.baseId(song.id)) ?? (nil, nil)
                let (audioName, sidecarName) = fileNames(for: song.id, entry: entry, song: s, album: a)
                let audioURL = dir.appendingPathComponent(audioName)

                // Analog: the whole-album mp3 is stored ONCE and shared across the album's
                // songs — don't re-download/re-write it if a sibling already wrote it.
                let analogShared = entry.source == "analog" && FileManager.default.fileExists(atPath: audioURL.path)
                if !analogShared {
                    try data.write(to: audioURL, options: .atomic)
                }

                let sidecar = Self.buildSidecar(songId: song.id, fallback: song, song: s, album: a, entry: entry)
                try Data(sidecar.utf8).write(to: dir.appendingPathComponent(sidecarName), options: .atomic)

                items[song.id] = BurnItem(
                    songId: song.id, title: song.title, artist: song.artist,
                    audioFileName: audioName, sidecarFileName: sidecarName,
                    source: entry.source ?? "digital",
                    bpm: entry.bpm, musicalKey: entry.musicalKey, camelot: entry.camelot,
                    durationMs: entry.durationMs,
                    startMs: entry.source == "analog" ? entry.startMs : nil,
                    bytes: data.count, rippedAt: entry.rippedAt, downloadedAt: now,
                    state: .ready, error: nil,
                    wasAppStorage: !isUserFolder)
                if let replacingSince { recordingReplaced(song.id, rippedAt: entry.rippedAt, since: replacingSince) }
                followRealignments(landed: song.id)
                pin(songIds: [song.id], reason: pinReason)
                result.burned += 1
                // Export this analog song's per-song cut INLINE (keeps a single progress counter —
                // no separate "making cuts" phase). No-op for digital / cutless songs.
                await exportAnalogCut(songId: song.id, entry: entry, dir: dir)
            } catch let err as NSError where err.code == NSFileWriteOutOfSpaceError {
                // Disk full — every remaining item would fail too. Abort the rest.
                items[song.id] = errorItem(song, message: "out of space")
                result.outOfSpace = true
                result.failed += 1
                break
            } catch {
                items[song.id] = errorItem(song, message: error.localizedDescription)
                result.failed += 1
            }
        }

        // ANALOG CUT EXPORT. The IN-PROCESS path already exported each cut INLINE (one progress
        // counter). The BACKGROUND (iOS) path only ENQUEUED downloads, so it had no audio in-hand
        // to pair a cut with — run a SILENT post-pass here (no `progress` writes, so the only pill
        // stays the background "Burning X of N" counter). Both run inside burn()'s held folder scope.
        if transfers != nil {
            await exportAnalogCuts(unique, dir: dir)
        }

        // STEM BURN: pull every server-stemmed song's 4 stems into the burn folder (idempotent), so a
        // burned collection plays AND mixes ENTIRELY offline. Runs for both paths; a re-burn of an
        // already-audio-burned collection picks up stems that became available since. Skipped on STOP.
        if !result.stopped && !Task.isCancelled {
            result.stemmedSongs = await burnCollectionStems(unique, dir: dir)
        }

        // BEAT-GRID BURN: pull every analyzed song's per-beat sidecar (idempotent), so a burned
        // collection's beat pulse works fully offline. Same shape as stems; skipped on STOP.
        if !result.stopped && !Task.isCancelled {
            result.beatGridded = await burnCollectionBeatgrids(unique, dir: dir)
        }

        save()
        progress = nil
        return result
    }

    /// Download every server-stemmed song's 4 stems (the ones missing on disk) into the burn folder,
    /// under the deterministic `stem-<songId>-<part>.mp3` names the Mix decks + audition panel read.
    /// Drives the single "Burning stems X of N" pill, is STOP-aware, idempotent (skips present stems),
    /// and best-effort (a stem failure never fails the burn). Returns how many songs ended fully
    /// stemmed on disk (so a burned collection is offline-mixable). Only songs the server has stemmed
    /// (`manifest.stemVersion`) are considered — burning never triggers separation, only fetches it.
    private func burnCollectionStems(_ songs: [(id: String, title: String, artist: String)], dir: URL) async -> Int {
        let stemmed = songs.filter { rips.manifest[$0.id]?.stemVersion != nil }
        guard !stemmed.isEmpty else { return 0 }
        let pending = stemmed.filter { !stemFilesPresent($0.id, dir: dir) }
        var done = 0
        for s in pending {
            if stopRequested || Task.isCancelled { break }
            progress = Progress(done: done, total: pending.count, label: "Stems · \(s.artist) — \(s.title)")
            await downloadStems(songId: s.id, dir: dir)
            done += 1
        }
        // Count every stemmed song now fully present (the just-fetched ones + any already on disk).
        return stemmed.reduce(into: 0) { acc, s in if stemFilesPresent(s.id, dir: dir) { acc += 1 } }
    }

    /// Download the 4 stems for one song into `dir` (skipping any already on disk). Best-effort.
    private func downloadStems(songId: String, dir: URL) async {
        guard let remote = rips.stemURLs(forSong: songId) else { return }
        for name in Self.stemNames {
            if stopRequested || Task.isCancelled { return }
            guard let url = remote[name] else { return }
            let dest = dir.appendingPathComponent(Self.stemFileName(songId, name))
            if isCurrent(dest, songId: songId) { continue }   // idempotent
            do {
                let data = try await derivedBytes(url, songId: songId)
                try data.write(to: dest, options: .atomic)
            } catch { return }   // a stem failure never fails the burn (album audio still plays)
        }
    }

    /// All 4 stem files for a song present on disk in `dir`?
    private func stemFilesPresent(_ songId: String, dir: URL) -> Bool {
        for name in Self.stemNames {
            if !isCurrent(dir.appendingPathComponent(Self.stemFileName(songId, name)), songId: songId) {
                return false
            }
        }
        return true
    }

    /// Download every analyzed song's per-beat sidecar (the ones missing on disk) into the burn
    /// folder as `analysis-<songId>.json`, so a burned collection's beat pulse works fully offline.
    /// STOP-aware, idempotent (skips present), best-effort (a sidecar failure never fails the burn).
    /// Returns how many songs ended with a sidecar on disk. Only songs the indexer has analyzed
    /// (`manifest.beatgrid`) are considered — burning fetches an existing grid, never triggers analysis.
    private func burnCollectionBeatgrids(_ songs: [(id: String, title: String, artist: String)], dir: URL) async -> Int {
        let analyzed = songs.filter { rips.hasBeatgridSidecar($0.id) }
        guard !analyzed.isEmpty else { return 0 }
        let pending = analyzed.filter { !beatgridFilePresent($0.id, dir: dir) }
        var done = 0
        for s in pending {
            if stopRequested || Task.isCancelled { break }
            progress = Progress(done: done, total: pending.count, label: "Beat grid · \(s.artist) — \(s.title)")
            await downloadBeatgrid(songId: s.id, dir: dir)
            done += 1
        }
        return analyzed.reduce(into: 0) { acc, s in if beatgridFilePresent(s.id, dir: dir) { acc += 1 } }
    }

    /// Download one song's per-beat sidecar into `dir` (skip if present). Validates the JSON before
    /// caching so a truncated/garbage body is never written. Best-effort.
    private func downloadBeatgrid(songId: String, dir: URL) async {
        let dest = dir.appendingPathComponent(Self.beatgridFileName(songId))
        if isCurrent(dest, songId: songId) { return }   // idempotent
        guard let url = rips.beatgridSidecarURL(forSong: songId) else { return }
        do {
            let data = try await derivedBytes(url, songId: songId)
            _ = try JSONDecoder().decode(RipsStore.BeatGridSidecar.self, from: data)   // validate before caching
            try data.write(to: dest, options: .atomic)
        } catch { return }   // a sidecar failure never fails the burn
    }

    /// Is the per-beat sidecar present on disk in `dir`?
    private func beatgridFilePresent(_ songId: String, dir: URL) -> Bool {
        isCurrent(dir.appendingPathComponent(Self.beatgridFileName(songId)), songId: songId)
    }

    /// BACKGROUND-path post-pass: export EVERY analog song's cut (`cuts/<songId>.mp3`) into the
    /// burn folder. SILENT (no `progress` writes) so the only pill stays the background
    /// "Burning X of N" counter; the in-process path exports each cut INLINE instead (one counter).
    /// Stop-aware; a cut failure never fails the burn.
    private func exportAnalogCuts(_ songs: [(id: String, title: String, artist: String)], dir: URL) async {
        for s in songs {
            if stopRequested || Task.isCancelled { break }
            guard let e = rips.manifest[s.id] else { continue }
            await exportAnalogCut(songId: s.id, entry: e, dir: dir)
        }
    }

    /// Download ONE analog song's server-sliced cut (`cuts/<songId>.mp3`) into the burn folder
    /// under a per-song descriptive name (pairing with the per-song sidecar), so other DJ software
    /// gets the individual track alongside the whole-album backcase. No-op for digital / cutless
    /// songs. Auto-repull: re-download only when the S3 cut is NEWER than the device's copy (a
    /// manual re-upload bumps the S3 Last-Modified). Offline / HEAD-miss keeps any existing cut.
    /// A cut failure NEVER fails the burn (the album entry alone still plays + is the backcase).
    private func exportAnalogCut(songId: String, entry: RipsStore.ManifestEntry, dir: URL) async {
        guard entry.source == "analog", let cutKey = entry.cutKey, !rips.withheldIds.contains(songId) else { return }
        let (s, a) = lookup?(SongVariant.baseId(songId)) ?? (nil, nil)
        let cutName = Self.descriptiveName(
            prefix: Self.digitalSongPrefix(song: s, album: a, entry: entry),
            idSuffix: songId, ext: "mp3")
        let cutFileURL = dir.appendingPathComponent(cutName)
        let remoteMs = await rips.remoteLastModifiedMs(rips.url(forKey: cutKey))
        let exists = isCurrent(cutFileURL, songId: songId)
        // Up-to-date (local present + last download timestamp ≥ the current S3 one) → keep.
        if exists, let remoteMs, let storedMs = items[songId]?.cutDownloadedAt, storedMs >= remoteMs {
            items[songId]?.cutFileName = cutName
            return
        }
        // Offline (HEAD failed) but a local cut already exists → keep it; don't clobber.
        if remoteMs == nil, exists { items[songId]?.cutFileName = cutName; return }
        do {
            let data = try await derivedBytes(rips.url(forKey: cutKey), songId: songId)
            // DELETE the old cut before placing the updated (re-tagged) one — both the
            // previously-recorded name (in case the descriptive name changed) AND the current
            // target — so an updated version cleanly replaces the prior file. Done AFTER the
            // new bytes are in hand, so a download failure never loses the existing cut.
            if let old = items[songId]?.cutFileName, old != cutName {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(old))
            }
            try? FileManager.default.removeItem(at: cutFileURL)
            try data.write(to: cutFileURL, options: .atomic)
            items[songId]?.cutFileName = cutName
            items[songId]?.cutDownloadedAt = remoteMs ?? now
        } catch { /* best-effort — a cut export failure never fails the burn */ }
    }

    // MARK: Helpers

    /// A ready burn is fresh when its audio file exists, is the recorded size (catches a
    /// zero-byte / partial prior write), AND the source rip hasn't been re-ripped since we
    /// downloaded it. `rippedAt` is the manifest entry's epoch-ms rip completion time:
    /// a burn is STALE (=> re-download) when that is newer than the burn's `downloadedAt`.
    /// Backward-compat: when `rippedAt` is nil (older manifest entries / older burns) the
    /// staleness-by-time signal is skipped and only the size check applies.
    private func isFresh(_ item: BurnItem, dir: URL, rippedAt: Double?) -> Bool {
        let url = dir.appendingPathComponent(item.audioFileName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int, size == item.bytes else { return false }
        // Re-ripped after we last burned it → stale (skipped when rippedAt is unknown).
        if let rippedAt, rippedAt > item.downloadedAt { return false }
        return true
    }

    /// CRITIC-A — the burned filenames. The audio name carries a SANITIZED, descriptive
    /// prefix ("Artist-Song-Album-Year-Genre-Camelot-Key-BPM" for digital per-song, or
    /// "Artist-Album-Year-Genre" for the analog SHARED album file) so the files read in
    /// Finder/Files, but ALWAYS ends in the stable id suffix + extension so the keying scheme
    /// (analog → one shared `…-<albumId>.mp3`; digital → per-song `…-<songId>.mp3`) and the
    /// existing dedup/isFresh/finalize logic are unchanged. The PREFIX is truncated to a cap;
    /// the id suffix + extension are NEVER truncated.
    ///
    /// `song`/`album` come from the catalog lookup (passed in — the call sites resolve them
    /// BEFORE calling this); `entry` supplies analyzed bpm/key/camelot (preferred over the
    /// catalog, mirroring `buildSidecar`). The id suffix is the manifest key's basename
    /// (albumId for analog, songId for digital) so it matches the server's S3 key scheme.
    private func fileNames(for songId: String, entry: RipsStore.ManifestEntry,
                           song: IndexSong?, album: IndexAlbum?) -> (audio: String, sidecar: String) {
        let isAnalog = entry.source == "analog"
        // The stable id token preserved as the audio suffix (album-shared for analog).
        let idToken = Self.idToken(entry: entry, songId: songId)
        let prefix = isAnalog
            ? Self.analogAlbumPrefix(song: song, album: album)
            : Self.digitalSongPrefix(song: song, album: album, entry: entry)
        let audio = Self.descriptiveName(prefix: prefix, idSuffix: idToken, ext: "mp3")
        // The sidecar is ALWAYS per-song (even for an analog shared album file): a full
        // descriptive name suffixed with the songId so every song reads standalone.
        let sidecarPrefix = Self.digitalSongPrefix(song: song, album: album, entry: entry)
        let sidecar = Self.descriptiveName(prefix: sidecarPrefix, idSuffix: songId, ext: "txt")
        return (audio, sidecar)
    }

    /// The id token from the manifest key's basename (albumId for analog / songId for
    /// digital), falling back to the songId. e.g. "rips/alb_1.mp3" → "alb_1".
    private nonisolated static func idToken(entry: RipsStore.ManifestEntry, songId: String) -> String {
        let base = ((entry.key as NSString).lastPathComponent as NSString).deletingPathExtension
        return base.isEmpty ? songId : base
    }

    /// "Artist-Song-Album-Year-Genre-Camelot-Key-BPM" for a digital per-song file.
    /// Missing fields are dropped (no empty placeholder tokens). entry precedence for the
    /// analyzed bpm/key/camelot (like `buildSidecar`).
    private nonisolated static func digitalSongPrefix(song: IndexSong?, album: IndexAlbum?,
                                                      entry: RipsStore.ManifestEntry?) -> String {
        let bpm = entry?.bpm ?? song?.bpm
        let parts: [String?] = [
            song?.artist, song?.name, album?.name,
            (song?.year ?? album?.year).map(String.init),
            album?.genre,
            entry?.camelot ?? song?.camelot,
            entry?.musicalKey ?? song?.key,
            bpm.map { String(Int($0.rounded())) },
        ]
        return joinTokens(parts)
    }

    /// "Artist-Album-Year-Genre" for the ANALOG shared album file — ALBUM-LEVEL so every
    /// song of the album maps to the SAME audio name (keeps analogShared/isFresh/dedup
    /// correct). No per-song bpm/key here (it's a whole-album file).
    private nonisolated static func analogAlbumPrefix(song: IndexSong?, album: IndexAlbum?) -> String {
        let artist = album?.artist ?? song?.artist
        let parts: [String?] = [
            artist, album?.name,
            album?.year.map(String.init),
            album?.genre,
        ]
        return joinTokens(parts)
    }

    /// Join descriptive tokens with "-", dropping empties + per-token sanitizing/capping.
    private nonisolated static func joinTokens(_ parts: [String?]) -> String {
        parts.compactMap { sanitizeToken($0) }.filter { !$0.isEmpty }.joined(separator: "-")
    }

    /// Sanitize a single token for a filesystem: strip path/illegal characters, collapse
    /// whitespace + separators to a single space, then cap the token length.
    private nonisolated static func sanitizeToken(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        // Illegal / reserved filename characters + our own separator (so a value containing
        // "-" can't fake extra tokens) → spaces; collapse runs of whitespace.
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|-").union(.controlCharacters).union(.newlines)
        let cleaned = raw.components(separatedBy: illegal).joined(separator: " ")
        let collapsed = cleaned.split(whereSeparator: { $0 == " " }).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(tokenCap))
    }

    private nonisolated static let tokenCap = 40
    private nonisolated static let prefixCap = 150

    /// Assemble "<prefix>-<idSuffix>.<ext>", truncating ONLY the prefix to `prefixCap` (the
    /// id suffix + extension are always kept whole so keying/dedup/finalize are stable). A
    /// blank prefix yields just "<idSuffix>.<ext>".
    private nonisolated static func descriptiveName(prefix: String, idSuffix: String, ext: String) -> String {
        let safeId = idSuffix.isEmpty ? "audio" : idSuffix
        let cappedPrefix = String(prefix.prefix(prefixCap))
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        return cappedPrefix.isEmpty
            ? "\(safeId).\(ext)"
            : "\(cappedPrefix)-\(safeId).\(ext)"
    }

    private func errorItem(_ song: (id: String, title: String, artist: String), message: String) -> BurnItem {
        BurnItem(songId: song.id, title: song.title, artist: song.artist,
                 audioFileName: "", sidecarFileName: "", source: "digital",
                 bpm: nil, musicalKey: nil, camelot: nil, durationMs: nil, startMs: nil,
                 bytes: 0, rippedAt: nil, downloadedAt: now, state: .error, error: message,
                 wasAppStorage: nil, replacingSince: items[song.id]?.replacingSince)   // (a retry still replaces it)
    }

    /// Stable de-dupe preserving first-seen order (don't double-download a repeated song).
    private func orderedUnique(_ songs: [(id: String, title: String, artist: String)]) -> [(id: String, title: String, artist: String)] {
        var seen = Set<String>(); var out: [(id: String, title: String, artist: String)] = []
        for s in songs where !s.id.isEmpty && seen.insert(s.id).inserted { out.append(s) }
        return out
    }

    /// Downloads waiting on a rip, keyed by songId. Drives the row's "Ripping…/Waiting" state and
    /// survives a force-quit.
    private(set) var pendingAfterRip: [String: PendingBurn] = [:]

    /// The user tapped ⤓ on a song that has no file yet. Remember the intent durably, then let the
    /// rip run; `drainPendingAfterRip` finishes the job whenever the file appears — this pass, or
    /// three launches from now.
    func burnWhenRipped(songId: String, title: String, artist: String,
                        nowMs: Double = Date().timeIntervalSince1970 * 1000) {
        pin(songIds: [songId], reason: "download")
        guard pendingAfterRip[songId] == nil else { return }
        pendingAfterRip[songId] = PendingBurn(songId: songId, title: title, artist: artist,
                                              requestedAtMs: nowMs)
        save()
    }

    func cancelPendingBurn(songId: String) {
        guard pendingAfterRip.removeValue(forKey: songId) != nil else { return }
        save()
    }

    /// Is this song waiting on (or in the middle of) a requested download?
    func isAwaitingBurn(_ songId: String) -> Bool { pendingAfterRip[songId] != nil }

    /// Burn every pending song whose rip has since landed. Safe to call often — the ones that
    /// aren't ready yet simply stay pending. Called when a rip reports ready and at launch, so a
    /// rip that completed while the app was closed still gets its download.
    @discardableResult
    func drainPendingAfterRip() async -> Int {
        let ready = pendingAfterRip.values.filter { rips.cachedURL($0.songId) != nil }
        guard !ready.isEmpty else { return 0 }
        var burned = 0
        for p in ready {
            let r = await burn([(id: p.songId, title: p.title, artist: p.artist)])
            // Only clear the intent when the file really landed. A transient failure (offline,
            // folder briefly unavailable) keeps it queued for the next drain rather than silently
            // dropping a download the user asked for.
            if r.burned > 0 {
                pendingAfterRip.removeValue(forKey: p.songId)
                burned += 1
            }
        }
        save()
        return burned
    }

    private func save() {
        let doc = Document(items: items.values.sorted { $0.downloadedAt < $1.downloadedAt },
                           pendingAfterRip: pendingAfterRip.values.sorted { $0.requestedAtMs < $1.requestedAtMs },
                           temporaryHolds: temporaryHolds.isEmpty ? nil
                               : temporaryHolds.values.sorted { ($0.createdAtMs, $0.songId) < ($1.createdAtMs, $1.songId) },
                           realignments: realignments.isEmpty ? nil
                               : realignments.values.sorted { $0.songId < $1.songId })
        if let data = try? JSONEncoder().encode(doc) { try? data.write(to: fileURL, options: .atomic) }
    }

    // MARK: Sidecar (human-readable companion; the INDEX is the machine contract)

    /// The `.txt` sidecar — mirrors burn-setlist.mjs `buildSidecar` HEADER ORDER
    /// (BPM · Key+Camelot · Sentiment · Album) as a HUMAN companion. Prefers the
    /// ManifestEntry analyzed bpm/musicalKey/camelot over catalog values (as
    /// SongRowView.effBpm/effKey/effCamelot does). The Raw JSON embeds the entry so the
    /// prose header and JSON agree. Omits the burn-setlist "Segment" block (no pointer
    /// offsets on IndexSong — the analog seek offset lives in the burn INDEX `startMs`).
    nonisolated static func buildSidecar(songId: String,
                                         fallback: (id: String, title: String, artist: String),
                                         song: IndexSong?,
                                         album: IndexAlbum?,
                                         entry: RipsStore.ManifestEntry?) -> String {
        let artist = song?.artist ?? fallback.artist
        let title = song?.name ?? fallback.title
        let bpm = entry?.bpm ?? song?.bpm
        let key = entry?.musicalKey ?? song?.key
        let camelot = entry?.camelot ?? song?.camelot
        let sentiment = (song?.sentimentKeywords ?? []).joined(separator: ", ")
        let albumName = album?.name

        func dash(_ s: String?) -> String { (s?.isEmpty == false) ? s! : "—" }
        func num(_ n: Double?) -> String { n.map { String($0) } ?? "—" }

        var L: [String] = []
        L.append("\(artist) — \(title)")
        L.append(String(repeating: "=", count: 60))
        L.append("")
        L.append("BPM:        \(num(bpm))")
        L.append("Key:        \(dash(key))  (Camelot \(dash(camelot)))")
        L.append("Sentiment:  \(sentiment.isEmpty ? "—" : sentiment)")
        L.append("Album:      \(dash(albumName))")
        L.append("")
        L.append("-- Song metadata --")
        if let song {
            for (k, v) in songFields(song) { L.append("  \(k): \(v)") }
        } else {
            L.append("  (song not found in index)")
        }
        L.append("")
        L.append("-- Album metadata --")
        if let album {
            for (k, v) in albumFields(album) { L.append("  \(k): \(v)") }
        } else {
            L.append("  (album not found in index)")
        }
        L.append("")
        L.append("-- Raw JSON --")
        L.append(rawJSON(song: song, album: album, entry: entry))
        L.append("")
        return L.joined(separator: "\n")
    }

    private nonisolated static func songFields(_ s: IndexSong) -> [(String, String)] {
        func d(_ v: String?) -> String { (v?.isEmpty == false) ? v! : "—" }
        return [
            ("id", s.id),
            ("artist", d(s.artist)),
            ("name", d(s.name)),
            ("albumId", d(s.albumId)),
            ("trackNumber", s.trackNumber.map(String.init) ?? "—"),
            ("year", s.year.map(String.init) ?? "—"),
            ("sentimentKeywords", (s.sentimentKeywords ?? []).joined(separator: ", ").ifEmpty("—")),
            ("explicit", s.explicit.map { String($0) } ?? "—"),
            ("bpm", s.bpm.map { String($0) } ?? "—"),
            ("key", d(s.key)),
            ("camelot", d(s.camelot)),
            ("length", s.length.map(String.init) ?? "—"),
            ("fileType", d(s.fileType)),
            ("appleMusicId", d(s.appleMusicId)),
        ]
    }

    private nonisolated static func albumFields(_ a: IndexAlbum) -> [(String, String)] {
        func d(_ v: String?) -> String { (v?.isEmpty == false) ? v! : "—" }
        return [
            ("id", a.id),
            ("artist", d(a.artist)),
            ("name", d(a.name)),
            ("genre", d(a.genre)),
            ("year", a.year.map(String.init) ?? "—"),
            ("country", d(a.country)),
            ("fileType", d(a.fileType)),
            ("trackList", "[\(a.trackList.count) entries]"),
            ("audioTracks", "[\((a.audioTracks ?? []).count) entries]"),
        ]
    }

    /// The Raw JSON block — {song, album, manifestEntry} so the prose header (which
    /// prefers analyzed values) and the JSON agree. Built field-by-field because the
    /// catalog models are Decodable-only (no `Encodable` to round-trip through).
    private nonisolated static func rawJSON(song: IndexSong?, album: IndexAlbum?, entry: RipsStore.ManifestEntry?) -> String {
        var obj: [String: Any] = [:]
        if let song { obj["song"] = songJSON(song) }
        if let album { obj["album"] = albumJSON(album) }
        if let entry { obj["manifestEntry"] = entryJSON(entry) }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private nonisolated static func songJSON(_ s: IndexSong) -> [String: Any] {
        var o: [String: Any] = ["id": s.id, "artist": s.artist, "name": s.name]
        o["albumId"] = s.albumId; o["trackNumber"] = s.trackNumber; o["year"] = s.year
        o["sentimentKeywords"] = s.sentimentKeywords; o["explicit"] = s.explicit
        o["bpm"] = s.bpm; o["key"] = s.key; o["camelot"] = s.camelot; o["length"] = s.length
        o["fileType"] = s.fileType; o["lyricsStatus"] = s.lyricsStatus; o["appleMusicId"] = s.appleMusicId
        return o.compactMapValues { $0 }
    }

    private nonisolated static func albumJSON(_ a: IndexAlbum) -> [String: Any] {
        var o: [String: Any] = ["id": a.id, "artist": a.artist, "name": a.name,
                                "trackList": a.trackList, "trackCount": a.trackList.count]
        o["genre"] = a.genre; o["year"] = a.year; o["country"] = a.country; o["fileType"] = a.fileType
        o["audioDurationSec"] = a.audioDurationSec; o["audioTrackCount"] = (a.audioTracks ?? []).count
        return o.compactMapValues { $0 }
    }

    private nonisolated static func entryJSON(_ e: RipsStore.ManifestEntry) -> [String: Any] {
        var o: [String: Any] = ["key": e.key]
        o["ext"] = e.ext; o["source"] = e.source; o["startMs"] = e.startMs; o["durationMs"] = e.durationMs
        o["bpm"] = e.bpm; o["musicalKey"] = e.musicalKey; o["camelot"] = e.camelot
        o["waveform"] = e.waveform; o["analyzed"] = e.analyzed
        return o.compactMapValues { $0 }
    }
}

let burnSchemaVersion = 1

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
