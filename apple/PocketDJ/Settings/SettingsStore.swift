import SwiftUI
import Observation

/// Global device/cloud playback mode (Item 7 — fully wired by Native2/Server). Defined
/// here as the natural home; the `SetlistPlayer.playbackMode` seam already consumes it.
///   • `.cloud`  — stream (Apple Music → rip-on-demand fallback), today's behaviour.
///   • `.device` — play from burned local files (fall back to cloud for a missing file).
enum PlaybackMode: String, Codable, Hashable, Sendable { case cloud, device }

/// Whole-session repeat mode for the `SetlistPlayer` run — surfaced on the Now Playing deck,
/// the widget, and the system lock-screen / CarPlay card. DISTINCT from `SetlistPlayer.Item.repeatCount`
/// (a per-track performance loop count): this governs what happens at the END of the whole queue.
///   • `.off` — stop at the end of the queue (today's behaviour).
///   • `.all` — wrap to the top and keep going (repeat the whole session).
///   • `.one` — replay the CURRENT track on its natural end (an explicit ⏭ still advances).
/// Raw values are persisted in the durable playback session — never rename them.
enum RepeatMode: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case off, all, one
    var id: String { rawValue }
    /// off → all → one → off — the Now Playing / widget repeat button's cycle.
    var next: RepeatMode { self == .off ? .all : (self == .all ? .one : .off) }
}

/// Which output channel the Mix CUE / monitor bus is sent to (the other side carries the house mix).
/// Used by the two-deck Mix board's pre-fade-listen: e.g. `.right` ⇒ cue on the right channel, house
/// on the left — the standard "send main out one channel, cue out the other" booth wiring.
enum CueChannel: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case right, left
    var id: String { rawValue }
    var label: String { self == .right ? "Right (main on left)" : "Left (main on right)" }
    /// True when the cue bus pans to the RIGHT — the form the engine consumes.
    var onRight: Bool { self == .right }
}

/// How the two Mix decks are arranged (an iOS-only "view mode" — macOS always uses side-by-side,
/// there's room). iPhone portrait crams two decks into a narrow width, so this lets you trade the
/// two-up board for taller, finger-friendly controls:
///   • `.sideBySide` — the classic two decks side by side (A left, B right).
///   • `.stacked`    — full-width decks, one above the other. The DEFAULT (best in portrait).
///   • `.single`     — one deck at a time, flanked by ‹ › buttons that flip to the other deck.
/// Consumed by `MixView.deckArea`; the picker lives in Settings ▸ Mix (iOS only).
enum MixDeckLayout: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case sideBySide, stacked, single
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sideBySide: return "Side by side"
        case .stacked:    return "Stacked"
        case .single:     return "Single deck"
        }
    }
    var systemImage: String {
        switch self {
        case .sideBySide: return "rectangle.split.2x1"
        case .stacked:    return "rectangle.split.1x2"
        case .single:     return "rectangle.portrait"
        }
    }
}

/// How the Playlists screen orders the user's collections (and each Shared-tab source group).
/// Persisted in `SettingsStore.collectionSort` as the raw string; `.name` (A–Z) is the default
/// on a fresh install AND on upgrade (a missing key coalesces to it). Mirrors `MixDeckLayout`.
enum CollectionSortOrder: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case recentlyPlayed, name, lastUpdated
    var id: String { rawValue }
    var label: String {
        switch self {
        case .recentlyPlayed: return "Recently played"
        case .name:           return "A–Z"
        case .lastUpdated:    return "Last updated"
        }
    }
    var systemImage: String {
        switch self {
        case .recentlyPlayed: return "clock.arrow.circlepath"
        case .name:           return "textformat"
        case .lastUpdated:    return "pencil.and.list.clipboard"
        }
    }

    /// Order a list of collections by this sort. `.name` = localizedCaseInsensitiveCompare;
    /// `.lastUpdated` = newest `updatedAt` first (tie-break name); `.recentlyPlayed` = newest
    /// `lastPlayedAt` first — never-played (nil ⇒ 0) sort LAST — then `updatedAt`, then name.
    func sorted<T: CollectionSortable>(_ items: [T]) -> [T] {
        switch self {
        case .name:
            return items.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .lastUpdated:
            return items.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        case .recentlyPlayed:
            return items.sorted { lhs, rhs in
                let l = lhs.lastPlayedAt ?? 0, r = rhs.lastPlayedAt ?? 0
                if l != r { return l > r }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }
}

/// A configurable catalog source (name + index URL + whether it's shown).
struct SourceConfig: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var urlString: String
    var enabled: Bool = true

    /// The URL to fetch. A built-in source persisted with a catalog host baked in
    /// (`https://<cloudfront>/current-index.json`) follows the LIVE endpoint config — the stored
    /// string is left as-is, the host is rebased at read time (see
    /// `EndpointResolver.rebasedCatalogURL`). Custom user sources pass through untouched.
    var url: URL? {
        URL(string: urlString.trimmingCharacters(in: .whitespaces))
            .map { Config.endpoints.rebasedCatalogURL($0) }
    }
}

/// Persisted app settings (UserDefaults). Mirrors the PWA's Settings: data
/// sources, online-search credentials, and the rip-server config. Refresh /
/// data migrations are intentionally omitted — the App Store handles app updates
/// and any data migration ships inside a new version.
@MainActor
@Observable
final class SettingsStore {
    var sources: [SourceConfig]
    var ripServerURL: String
    var ripToken: String
    /// Jukebox Hero session broker base URL (Tailscale Funnel path mount — PUBLIC, unlike
    /// the rip server, since guests post requests from their own phones). See JukeboxClient.
    var jukeboxServerURL: String
    /// Optional server-level bearer for creating jukeboxes (JUKEBOX_TOKEN on the server).
    var jukeboxToken: String
    /// Default for whether a NEW jukebox session requires a per-session guest access token
    /// (each session's create-view toggle seeds from this and can override it). ON by default
    /// so a session is admits-only by default rather than open to anyone with the link.
    /// #TOUPDATE: the server (jukebox-server.mjs) must mint the guest token, bake it into the
    /// guest URL, and refuse tokenless guest requests — until then this flag rides the create
    /// call as intent but does not yet gate anyone.
    var jukeboxTokensRequiredByDefault: Bool
    /// When on, every rip the app requests asks the server to try capturing the song from
    /// the Apple Music library on the iMac (cloud), falling back to the analog (vinyl)
    /// source when there's no Apple Music match or the capture fails. No-op for songs that
    /// already rip from Apple Music (digital sources).
    var ripFromCloud: Bool
    /// Item 7 — global device/cloud playback mode. `.cloud` (default) streams via the
    /// coordinator (Apple Music → rip-on-demand); `.device` plays burned local files,
    /// falling back to cloud for a missing file. Read by `SetlistPlayer.playbackMode`
    /// + the single-row transport; toggled by the per-screen `PlaybackModeToggle`.
    var playbackMode: PlaybackMode
    var searchAccessKeyID: String
    var searchSecretKey: String
    var searchEndpoint: String
    /// Feature 2 (burnt-music FOLDER): a SECURITY-SCOPED bookmark to the user-picked folder
    /// burnt audio + sidecars are written into (so the files are browsable in Finder/Files).
    /// `nil` → BurnStore falls back to the app-managed Application Support `burns/` dir.
    var burnFolderBookmark: Data?
    /// Mix SESSION FOLDER: a SECURITY-SCOPED bookmark to the user-picked folder each mix session's
    /// data (recorded audio, and future per-session files) is written into — one subfolder per
    /// session. `nil` → app-managed Application Support `mix-sessions/` dir. Mirrors
    /// `burnFolderBookmark`; see `SessionFolders`.
    var sessionFolderBookmark: Data?
    /// Auto-Mix (Mix tab): seconds BEFORE a track ends to begin crossfading to the next deck.
    /// Default 15. Read when the user starts an auto-mix; clamped to a sane range in the UI.
    var autoMixLeadSeconds: Double
    /// Auto-Mix (Mix tab): duration in seconds of the crossfade (volume sweep) between decks.
    /// Default 3.
    var autoMixFadeSeconds: Double
    /// Auto-Mix (Mix tab): duration in seconds of the crossfade when the user TAPS the manual Skip
    /// button (a longer, deliberate transition than the automatic `autoMixFadeSeconds`). Default 15.
    /// A double-tap on Skip always uses a fast 5 s sweep regardless of this value.
    var skipFadeSeconds: Double
    /// Mix Glide length (Mix tab): seconds the tempo/pitch/effect eases in + back out per transition —
    /// longer = a smoother glide. Default 10. Pushed into `MixEngine.setMixGlideSeconds`.
    var mixGlideSeconds: Double
    /// Mix sessions: when on (default), the track loader HIDES songs already played in the current
    /// session; when off, they still show but with a ✓ checkmark. See `MixSessionStore`.
    var mixAutoHidePlayed: Bool
    /// Which output channel the Mix CUE / pre-fade-listen bus is sent to (default `.right`). Pushed
    /// into `MixEngine.setCueOnRight`. See `CueChannel`.
    var cueOutputChannel: CueChannel
    /// Mix decks flash a ring on each beat when ON; OFF (default) ⇒ no pulse. See `BeatPulseView`.
    var beatPulseEnabled: Bool
    /// SCRATCH FX (docs/design/scratch-fx.md): drag the Now Playing platter / a Mix deck's waveform to
    /// scratch. OFF (default) ⇒ no gesture is attached and behaviour is identical to before.
    var scratchEnabled: Bool
    /// iOS-only "view mode": how the two Mix decks are laid out — side-by-side, stacked (the
    /// default, best in portrait), or one-at-a-time with ‹ › switchers. macOS ignores it (always
    /// side-by-side). See `MixDeckLayout` + `MixView.deckArea`.
    var mixDeckLayout: MixDeckLayout
    /// Settings ▸ Mixing ▸ Now Playing controls: the order of the mix panel's groups.
    var npMixOrder: [NPMixGroup] = NPMixGroup.standard
    /// How the Playlists screen orders the user's collections + each Shared-tab source group.
    /// Persisted (per-device — Settings isn't CloudSync-registered); default `.name` (A–Z).
    var collectionSort: CollectionSortOrder
    /// For You ▸ New: which releases show and in what order (albums vs singles). Per-install like
    /// `collectionSort` — UI prefs never ride the credentials sync. Default `.all` (today's list).
    var newReleaseKindFilter: NewReleaseKindFilter
    /// The last-visited section's rawValue ("" = the home menu) — iOS relaunches
    /// reopen there ("open to wherever you last left off"); macOS ignores it
    /// (always lands on Mix). Written by RootView on every section change.
    var lastSection: String?
    /// Storage manager SOFT CAP (decimal GB). UNSET (nil, the default) means the app never
    /// deletes media on its own — storage is managed manually with the delete tools. When
    /// set, a once-a-day prune evicts least-recently-played burned media until the burned
    /// footprint fits under the cap. See `StorageManager`.
    var storageSoftCapGB: Double?
    /// Epoch ms of the last completed daily prune (the once-a-day gate). nil = never.
    var lastStoragePruneAt: Double?
    /// Storage manager SONGS cap — the #-of-songs twin of `storageSoftCapGB` (nil = unset).
    /// When set, the daily prune also evicts least-recently-played burns until at most this
    /// many burned songs remain. The TV cap picker sets exactly ONE of the two (picking a
    /// size clears the songs cap and vice versa); the engine enforces whichever is present
    /// (both, if both are somehow set). See `StorageManager`.
    var storageSoftCapSongs: Int?
    /// tvOS auto-managed storage MASTER SWITCH (TV Settings ▸ Storage). ON by default on
    /// tvOS ONLY — TV burns live in Caches and must keep themselves bounded — and OFF (with
    /// no UI) everywhere else, where the original cap-set ⇒ prune contract is unchanged.
    /// While ON with no explicit cap the default TV cap applies
    /// (`StorageManager.tvDefaultCapGB`); the gate itself lives in
    /// `StorageManager.autoManageGate` so only tvOS pruning consults this switch.
    var storageAutoManage: Bool
    /// NOW PLAYING MIX MODE buffer (docs/design/np-mix-mode.md §3.2): how long an asset the
    /// buffer lane downloaded on its own (Stem Lock prefetch today, Mix Mode later) stays on the
    /// device before the expiry sweep removes it — FIXED from the moment it landed. nil ⇒ the
    /// default (`npMixBufferDefaultTTLHours`, 48 h). `npMixBufferKeepSentinel` (0) is the "Keep
    /// (treat as downloads)" option: new buffer assets are pinned at creation. A change applies to
    /// assets buffered AFTER it (existing holds keep their expiry). See `BurnStore.TemporaryHold`.
    var npMixBufferTTLHours: Double?
    /// Cap (decimal GB) on the TEMPORARY buffer footprint: over it, the sweep removes the
    /// soonest-expiring unprotected holds first. nil ⇒ `npMixBufferDefaultCapGB` (2 GB).
    var npMixBufferCapGB: Double?
    /// Mix Mode: rows buffered AHEAD of the current one on Wi-Fi (np-mix-mode §2.3). nil ⇒
    /// `NPMixMode.defaultBufferAhead` (3); the picker offers 1 / 3 / 5 / 10.
    var npMixBufferAhead: Int?
    /// Mix Mode on a cellular path (`NPMixCellularPolicy` raw value). nil ⇒ `.nextSong`.
    var npMixCellular: String?
    /// "Start new sessions in Mix Mode" (Levi's Q4 default: OFF — Mix Mode is per session).
    var npMixModeDefaultOn: Bool?
    /// "Keep buffered files in shared/picked folders" (Levi 2026-11-02: default OFF). OFF ⇒ a
    /// buffer asset the lane CREATED in a user-picked burn folder is temporary like one in app
    /// storage (its folder + file identity recorded in the hold) and expires on schedule — "it's
    /// up to the user to know it is shared". ON ⇒ those assets are pinned at creation (the phase-1
    /// review rule). App storage is unaffected either way. nil ⇒ off.
    var npMixKeepPickedFolderBuffers: Bool?
    // Settings ▸ DJ Mode (np-dj-mode §6): which parts of Now Playing DJ Mode are on. All default
    // ON (a missing blob key ⇒ true). Read by the player through `djModeSettings`.
    /// DJ transitions (the Auto-DJ crossfade orchestration). OFF ⇒ a normal advance.
    var djTransitions: Bool
    /// The FX texture sweep (filter / reverb / flanger) during a DJ transition.
    var djEffectSweeps: Bool
    /// Tempo meet-in-the-middle during a DJ transition (OFF ⇒ rate targets 1).
    var djTempoMatch: Bool
    /// ±1 key pitch bend during a DJ transition (OFF ⇒ pitch 0).
    var djKeyMatch: Bool
    /// Volume leveling toward −14 LUFS on every track the DSP plays in DJ Mode.
    var djVolumeLeveling: Bool
    /// The PocketDJ selector's 10-BPM tempo waves.
    var djTempoWaves: Bool
    /// Mix tab Auto-DJ VOLUME GLIDE (loudness leveling on each deck's trim) — opt-in, off by default.
    var mixVolumeGlide: Bool
    /// SMART SHUFFLE (docs/design/smart-shuffle.md): sprinkle recommended songs into the queue
    /// (default ON), one per `smartShuffleRecEvery` rows (3…10, default 5), and the artist / album
    /// spacing it keeps (1…6 default 4, 0…4 default 2). `lastShuffleMode` is the sticky mode the
    /// boolean shuffle surfaces (lock screen, widget, Siri) turn on ("shuffle" | "smart").
    var smartShuffleRecs: Bool
    /// Settings ▸ Playback ▸ "Resume when speaker reconnects" (default ON): a Bluetooth / CarPlay
    /// output that drops mid-set resumes the set at the same song + position when it returns
    /// within 30 minutes, unless the listener paused / played / skipped in between.
    var resumeOnSpeakerReconnect: Bool
    var smartShuffleRecEvery: Int
    var smartShuffleArtistSpacing: Int
    var smartShuffleAlbumSpacing: Int
    var lastShuffleMode: String
    /// The PocketDJ selector's genre / year / collection pockets.
    var djPockets: Bool
    /// Stem mutes and locked effects hold through a DJ transition.
    var djLocksThroughMix: Bool
    var djStemBlends: Bool
    var djBassSwap: Bool
    var djLeaveEarly: Bool
    var djJumpIn: Bool
    /// "Read the room": skips, likes and volume steer the set.
    var djReadRoom: Bool
    /// Fetch stems for blends on cellular too (off unless turned on).
    var djStemsOnCellular: Bool
    /// A DJ Mode switch was flipped: the download lane plans again.
    @ObservationIgnored var onDJSettingsChanged: (() -> Void)?
    /// Epoch ms of the last temporary-asset sweep START (stamped first — the 10-23 lesson).
    var lastTemporarySweepAt: Double?

    /// The DJ Mode toggles as one value (np-dj-mode §6) — what the player's `djModeSettings`
    /// closure returns.
    var djModeSettings: DJModeSettings {
        DJModeSettings(transitions: djTransitions, effectSweeps: djEffectSweeps,
                       tempoMatch: djTempoMatch, keyMatch: djKeyMatch,
                       volumeLeveling: djVolumeLeveling, tempoWaves: djTempoWaves,
                       pockets: djPockets, locksThroughMix: djLocksThroughMix,
                       stemBlends: djStemBlends, bassSwap: djBassSwap, leaveEarly: djLeaveEarly, jumpIn: djJumpIn, readRoom: djReadRoom,
                       stemsOnCellular: djStemsOnCellular)
    }

    nonisolated static let npMixBufferDefaultTTLHours: Double = 48
    nonisolated static let npMixBufferDefaultCapGB: Double = 2
    /// The stored TTL value meaning "Keep (treat as downloads)".
    nonisolated static let npMixBufferKeepSentinel: Double = 0
    /// The Settings ▸ Storage TTL picker: 6 h / 12 h / 24 h / 48 h / 3 days / 7 days / Keep.
    nonisolated static let npMixBufferTTLOptions: [Double] = [6, 12, 24, 48, 72, 168, npMixBufferKeepSentinel]
    nonisolated static let npMixBufferCapOptions: [Double] = [0.5, 1, 2, 5, 10, 20]

    /// The TTL in force, in hours — nil ⇒ "Keep" (buffer assets are pinned at creation). A
    /// corrupt/negative stored value reads as the default, never as Keep or as "expire now".
    var npMixBufferEffectiveTTLHours: Double? {
        guard let v = npMixBufferTTLHours else { return Self.npMixBufferDefaultTTLHours }
        if v == Self.npMixBufferKeepSentinel { return nil }
        return v > 0 && v.isFinite ? v : Self.npMixBufferDefaultTTLHours
    }
    /// The temporary-footprint cap in force, in bytes (decimal GB, like the soft cap).
    /// The Wi-Fi buffer window in force (1…10 rows past the current one).
    var npMixBufferAheadEffective: Int {
        guard let v = npMixBufferAhead, v > 0 else { return NPMixMode.defaultBufferAhead }
        return min(v, NPMixMode.bufferAheadOptions.max() ?? 10)
    }
    /// The cellular policy in force (an unknown raw value — a newer build's — reads as default).
    var npMixCellularPolicy: NPMixCellularPolicy {
        npMixCellular.flatMap(NPMixCellularPolicy.init(rawValue:)) ?? .nextSong
    }
    var npMixBufferCapBytes: Int {
        let gb = npMixBufferCapGB.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? Self.npMixBufferDefaultCapGB
        return Int(gb * StorageManager.bytesPerGB)
    }
    /// Platform default for `storageAutoManage`: tvOS manages its own storage out of the
    /// box; every other platform stays fully user-managed until a cap is set.
    nonisolated static var storageAutoManageDefault: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }
    /// Settings ▸ Debug: record the mix engine's diagnostic log (`MixDiag`) so a remote tester
    /// can export it and ship it back. OFF (default) ⇒ os_log only, nothing buffered.
    var debugLoggingEnabled: Bool
    /// Settings ▸ Debug: stream rich remote telemetry (every user action + screen presentation)
    /// to the private diag S3 bucket while driving/testing, so a CarPlay or TV session can be
    /// debugged from outside. OFF (default). Consumed by `DiagLog` (pushed at launch + on
    /// toggle — the store is the truth, the logger just mirrors it); the TestFlight/DEBUG
    /// channel gate still applies on top.
    var remoteTelemetryEnabled: Bool
    /// Settings ▸ Music services ▸ YouTube (docs/design/youtube-source.md): YouTube search + playback. On by default.
    var youtubeEnabled: Bool
    /// "I subscribe to YouTube Music" (phase 6b): search lists YouTube Music's own tracks first. Off by default.
    var youtubeMusicSubscriber: Bool
    /// "Apple Music" master switch ("YouTube only" mode, docs/design/youtube-source.md ▸ Service modes).
    /// Off → never ask for Apple Music, no AM sync/write-back/favorites, AM provider skipped. On by default.
    var useAppleMusic: Bool
    /// Studio SAMPLES folder: a SECURITY-SCOPED bookmark to the user-picked folder rendered
    /// sample audio is written into (browsable in Finder/Files). `nil` → the app-managed
    /// Application Support `studio/samples/` dir. Mirrors `burnFolderBookmark`; see `StudioFolders`.
    var samplesFolderBookmark: Data?
    /// Studio LOOPS folder: same pattern for rendered loop files (`loop-<id>.caf`). `nil` →
    /// app-managed Application Support `studio/loops/`. See `StudioFolders`.
    var loopsFolderBookmark: Data?
    /// Studio SEQUENCES folder: same pattern for bounced sequencer patterns
    /// (`pattern-<id>.m4a`). `nil` → app-managed Application Support `studio/sequences/`.
    var sequencesFolderBookmark: Data?
    /// Studio INSTRUMENTALS (takes) folder: same pattern for recorded instrumentals
    /// (`take-<id>.m4a`). `nil` → app-managed Application Support `studio/takes/`. Instrument
    /// packs remain ALWAYS app-managed (no bookmark). See `StudioFolders`.
    var takesFolderBookmark: Data?
    /// The user's "PocketDJ name" — the ARTIST shown on their performance items (samples, loops,
    /// sequences, instrumentals) across collections + Now Playing, and written as the ID3 artist
    /// when those items are burned. Empty ⇒ the generic "Studio" label.
    var pocketDJName: String
    /// The last-visited Performance sub-tab's rawValue (Samples/Loops/Sequencer/Instruments/
    /// Cues) so the tab reopens where you left off — the Studio twin of `lastSection`.
    /// nil = never visited ⇒ the view's own default.
    var studioTab: String?
    /// Studio ▸ Instruments: metronome CLICK during take recording. ON by default; the click
    /// joins the graph downstream of the take-capture tap so it is never recorded.
    var studioClickEnabled: Bool
    /// Studio ▸ Instruments: 1-bar COUNT-IN before take recording starts (beat 1 = end of
    /// count-in = the score quantizer's anchor). ON by default.
    var studioCountInEnabled: Bool
    /// Studio ▸ Instruments arpeggiator knobs — persisted like the click/count-in toggles
    /// (every write persists immediately; the panel mirrors them into `InstrumentEngine.arpSettings`).
    /// `studioArpOrder` is an `ArpOrder` rawValue; unknown strings degrade to "up" at the read site.
    var studioArpOrder: String
    /// `ArpStepLength` rawValue (the note DENOMINATOR: 4/8/16/32); unknown values degrade to 16.
    var studioArpLength: Int
    /// Octave replication 1…4 (clamped at the read site — the `ArpPattern.pool` clamp's twin).
    var studioArpOctaves: Int
    /// Swing 50…75 % (clamped at the read site — the `ArpPattern.onsetMs` clamp's twin).
    var studioArpSwing: Double
    /// Latch ON ⇒ arp play loops until toggled off; OFF ⇒ exactly one cycle.
    var studioArpLatch: Bool
    /// Studio ▸ Instruments: the MONITORING metronome for free play + overdub passes (the
    /// take-recording click is `studioClickEnabled`). OFF by default; persisted like the arp
    /// knobs (every write persists). Monitoring only — it never reaches a take, a render, or a
    /// score.
    var studioOverdubClickEnabled: Bool
    /// Studio ▸ Instruments: an overdub pass LOOPS its confined region (anchor → the score's
    /// end), so notes can be layered pass after pass. OFF by default = one single pass that ends
    /// at the region's end.
    var studioOverdubLoop: Bool
    /// GLOBAL gate for converted-collection source sync (ON by default): when on, every
    /// catalog refresh reconciles each source-converted pocket AND source-duplicated
    /// playlist with its source playlist (adds/removals propagate; the user's own edits
    /// survive). Per-item opt-outs live on the items (`sourceSyncEnabled`, the detail ⋯
    /// menus); the manual "Sync from source now" actions ignore both gates. See
    /// `CollectionsStore.syncConvertedCollections`. (Field name predates playlist support —
    /// kept for the persisted-blob key.)
    var syncConvertedPockets: Bool
    /// iCloud sync of profile + session data (CloudSyncService) — ON by default; the
    /// service still degrades to a no-op without a signed-in iCloud account. The toggle
    /// lives in Settings ▸ Profile.
    var cloudSyncEnabled: Bool
    /// "Merge playlists across devices" (Settings ▸ Profile, under iCloud sync). OFF = last-writer-wins sync as before the merge.
    /// The person's explicit choice for "Merge playlists across devices". nil = never chosen, so the shipped default applies and
    /// no value is written (a later build that ships a different default still reaches the person). Set only by the toggle.
    var mergeAcrossDevicesChoice: Bool?
    var mergeAcrossDevices: Bool {
        get { mergeAcrossDevicesChoice ?? CloudSyncService.mergeAcrossDevicesShipped }
        set { mergeAcrossDevicesChoice = newValue }
    }
    /// PRIVATE Apple Music syncing (Settings ▸ Apple Music ▸ Syncing): OFF (public, the default
    /// for everyone) = syncing talks to Apple Music directly with a token minted on this device;
    /// ON (private — Levi's iMac setup) = syncing runs through the user's own PocketDJ server +
    /// catalog, and the pane reveals the server-credential fields. ONE set of sync verbs either
    /// way — this only picks the backend. The default is CAPTURED ONCE at store construction
    /// (private iff an import server is configured) so later `ripServerURL` edits — shared
    /// plumbing that changes for reasons unrelated to Apple Music — can never silently flip a
    /// state the user has already seen.
    var appleMusicPrivateSyncRaw: Bool?
    var appleMusicPrivateSync: Bool {
        get { appleMusicPrivateSyncRaw ?? !ripServerURL.isEmpty }
        set { appleMusicPrivateSyncRaw = newValue }
    }
    /// EXPLICIT-VERSIONS preference (Settings ▸ Apple Music ▸ Syncing ▸ Explicit versions),
    /// stored TRI-STATE on purpose:
    ///   • nil (UNSET, the shipped default) — the user has never touched the toggle. NEW-song
    ///     discovery/recognizer picks and future catalog resolutions default to the CLEAN
    ///     edition, but streaming/playback of EXISTING catalog songs keeps playing each
    ///     song's primary cut untouched — so the variant re-index can never silently switch
    ///     the whole library's streams to clean out from under anyone's muscle memory.
    ///   • false (explicitly set) — prefer clean everywhere (streams substitute the clean
    ///     edition of an explicit-primary song when one is resolved).
    ///   • true — prefer explicit everywhere (Levi's restore: streams resolve
    ///     `appleMusicIdExplicit` first).
    /// The UI binds the Bool projection below; flipping the toggle EITHER way sets the raw.
    var preferExplicitVersionsRaw: Bool?
    var preferExplicitVersions: Bool {
        get { preferExplicitVersionsRaw ?? false }
        set { preferExplicitVersionsRaw = newValue }
    }
    /// TWO-WAY FAVORITES sync opt-in (Settings ▸ Apple Music ▸ Syncing ▸ Favorites): OFF by
    /// default — ♥ stays in the PocketDJ profile. ON pushes/pulls the user's OWN hearts with
    /// their OWN Music-User-Token (parity review: the old owner-allowlist gate made the verb a
    /// permanent no-op for everyone but the library owner, who stays always-on regardless).
    var favoritesTwoWaySync: Bool
    /// Adopt the library owner's shipped ♥ SEED onto this install (integrity audit): OFF by
    /// default so a public user's favorites are never silently seeded with someone else's picks.
    var applyOwnerFavoritesSeed: Bool
    /// DAILY AUTO-SYNC of Apple Music collections (Levi 2026-07-29): ON by default — the sync
    /// must not require sitting on the Settings screen. Fires once per day at
    /// `amAutoSyncMinutes` local time (launch/foreground/periodic catch-up; a missed slot runs
    /// at the next opportunity).
    var amAutoSyncEnabled: Bool
    /// Should a sync IMPORT Apple Music playlists that have no local counterpart?
    ///
    /// OFF by default, and deliberately so. The pull used to import EVERY Apple Music library
    /// playlist that wasn't already present locally, which meant an automatic 4:20 pass could copy
    /// the user's whole Apple Music library onto the device as PocketDJ playlists — including ones
    /// they never asked for. Levi 2026-08-02: "I only wanted to sync a playlist that I've added and
    /// that [is] sourced from an Apple Music playlist. I don't want it to automatically sync over
    /// every playlist in Apple Music."
    ///
    /// With this off, sync only touches collections the user EXPLICITLY linked — converted pockets
    /// and duplicated playlists. Turning it on restores the import-everything behaviour.
    var amImportNewPlaylists: Bool
    /// Use the cloud PocketDJ RECOMMENDATION ENGINE (Settings ▸ Recommendations). OFF by
    /// default — while off, NOTHING leaves the device: `RecommendationService` gates every
    /// network call on this flag and no other code can reach its client. ON sends listening
    /// history / favorites / collection updates / Collector's Puzzle results to
    /// `Config.recEngineBase` to compute the For You + Suggested-collections surfaces.
    var recEngineEnabled: Bool
    /// Include LIFETIME play counts — Apple's imported baseline included — in what the
    /// recommendation engine receives. Sub-toggle of `recEngineEnabled`: with the engine off this
    /// is inert, because nothing is uploaded at all.
    ///
    /// Defaults TRUE, and that is a considered choice rather than an oversight: the engine is
    /// itself a deliberate opt-in whose entire purpose is ranking by what you listen to, and a
    /// 30-day play window is structurally blind to the decade Apple recorded before this app
    /// existed. The separate toggle exists because the Apple baseline is a much older and more
    /// complete record than anything else here, and someone may reasonably want it to stay on the
    /// device while cloud recommendations stay on.
    var shareLifetimePlayCounts: Bool
    /// "Find my listening pockets" (Settings ▸ Recommendations) — upload per-play outcomes
    /// (finished / skipped, local time of day, surface) so the cloud can find the stretches
    /// where you were in a groove. Sub-toggle of `recEngineEnabled` (it rides that consent and
    /// that bearer key; with the engine off nothing is uploaded at all).
    ///
    /// Its OWN opt-in, default OFF — NOT the `shareLifetimePlayCounts` precedent: the engine's
    /// consent predates this category of data (skip outcomes, time of day), so a user who said
    /// yes to the engine has not said yes to pockets, and the first flush would otherwise send
    /// 90 days of it unasked. `nil` = never asked (History ▸ Pockets offers it once, with the
    /// disclosure); `false` = declined; `true` = opted in.
    var listeningPocketsChoice: Bool?
    /// The effective switch (`listeningPocketsChoice ?? false`). Setting it records a choice.
    var listeningPocketsEnabled: Bool {
        get { listeningPocketsChoice ?? false }
        set { listeningPocketsChoice = newValue }
    }
    /// HOW OFTEN History ▸ For You RE-RANKS ITSELF (Settings ▸ For You). Default WEEKLY — Friday
    /// 16:20 local, per the owner's ask. `.manual` preserves the shipped refresh-on-demand
    /// behaviour as an explicit choice; the ⋯ ▸ Refresh works under every cadence. Due-ness is
    /// evaluated at READ time against `ForYouFeedSnapshot.refreshedAtMs` — there is no timer and
    /// no second stamp. See `ForYouRefreshSchedule`.
    var forYouRefreshCadence: ForYouRefreshCadence
    /// Minutes past local midnight for the For You refresh (default 4:20 PM = 980). Under
    /// `.hourly` only the MINUTE half is used (":20 past every hour"). Clamped.
    var forYouRefreshMinutes: Int {
        didSet {
            let c = min(max(forYouRefreshMinutes, 0), 1439)
            if c != forYouRefreshMinutes { forYouRefreshMinutes = c }
        }
    }
    /// Weekday for the `.weekly` cadence in `Calendar`'s numbering (1 = Sunday … 7 = Saturday).
    /// Default 6 = Friday. Clamped; ignored by every other cadence.
    var forYouRefreshWeekday: Int {
        didSet {
            let c = min(max(forYouRefreshWeekday, 1), 7)
            if c != forYouRefreshWeekday { forYouRefreshWeekday = c }
        }
    }
    /// Minutes past local midnight for the daily auto-sync (default 4:20 PM = 980). Clamped.
    var amAutoSyncMinutes: Int {
        didSet {
            let c = min(max(amAutoSyncMinutes, 0), 1439)
            if c != amAutoSyncMinutes { amAutoSyncMinutes = c }
        }
    }
    /// Epoch ms of the last auto-sync CLAIM (stamped before the pass runs — the single-flight
    /// across triggers). nil = never.
    var lastAMAutoSyncAtMs: Double?
    /// How many days of collection ADD history the Apple Music write-back BACKFILL re-drives
    /// (Settings ▸ Apple Music ▸ Syncing, and History ▸ Collection). Default 2, clamped to 1…90
    /// so a corrupt or out-of-range value can never make the backfill scan nothing (or the whole
    /// log). The didSet ONLY clamps — persistence rides `AppleMusicSettingsView`'s
    /// `.onDisappear { persist() }` like every other control in that pane; a persisting didSet
    /// would re-write the blob during `resetEverything`'s reload right after it cleared it. See
    /// `CollectionsStore.backfillSourceWriteBacks`.
    var writeBackBackfillDays: Int {
        didSet {
            let c = min(max(writeBackBackfillDays, 1), CollectionsStore.writeBackBackfillMaxDays)
            if c != writeBackBackfillDays { writeBackBackfillDays = c }
        }
    }

    /// How many items the "Recently added" virtual playlist shows — the last N the profile added to
    /// its library (Apple Music library adds ranked by `dateAdded`, unioned with in-app ＋Add /
    /// imports / custom audio). Configurable in Settings ▸ Collections. Device-global like every
    /// SettingsStore value; the clamping didSet keeps a bad value from breaking the consumer. See
    /// `AppModel.recentlyAddedSongIds(limit:)`.
    var defaultRecentlyAddedCount: Int {
        didSet {
            let c = min(max(defaultRecentlyAddedCount, 1), Self.recentlyAddedMaxCount)
            if c != defaultRecentlyAddedCount { defaultRecentlyAddedCount = c }
        }
    }
    static let recentlyAddedDefaultCount = 3650
    static let recentlyAddedMaxCount = 100_000

    private let defaults: UserDefaults
    private static let key = "pdj.settings.v1"

    /// Settings ▸ Command-Line Tool ▸ "Allow command-line control". Gates the macOS agent listener
    /// and the CLI's headless launch (see CLIAgentBootstrap). Persisted under its OWN key rather
    /// than in the settings blob so toggling it can never rewrite (or race) the blob, and so the
    /// OnboardingStore "init never persists" invariant is untouched. The app wires
    /// `onCLIAccessChange` to publish `enabled.json` + start/stop the listener.
    var cliAccessEnabled: Bool = false {
        didSet {
            guard cliAccessEnabled != oldValue else { return }
            defaults.set(cliAccessEnabled, forKey: Self.cliAccessKey)
            onCLIAccessChange?(cliAccessEnabled)
        }
    }
    @ObservationIgnored var onCLIAccessChange: ((Bool) -> Void)?
    static let cliAccessKey = "pdj.cli.accessEnabled"
    /// Set when a PERSON turned access off in Settings (epoch seconds). A Terminal turn-on is refused
    /// while it is set: only Settings can turn it back on (see CLIConsent).
    static let cliUserDisabledKey = "pdj.cli.userDisabledAt"
    /// Who last changed access (`settings` or `terminal`) and when, shown in the Settings row.
    static let cliAccessSourceKey = "pdj.cli.accessSource"
    static let cliAccessSourceAtKey = "pdj.cli.accessSourceAt"
    /// Set when a Terminal run turned access ON (epoch seconds). Settings shows a notice until a person
    /// acknowledges it, so an unattended enable never goes unnoticed (see CLIConsentRunner).
    static let cliTerminalEnableUnseenKey = "pdj.cli.terminalEnableUnseenAt"

    enum CLIAccessSource: String { case settings, terminal }

    /// `pdj.cli.userDisabledAt` from a defaults object (nil when no person has turned access off).
    nonisolated static func userDisabledAt(_ defaults: UserDefaults) -> Double? {
        defaults.object(forKey: cliUserDisabledKey) as? Double
    }

    private(set) var cliUserDisabledAt: Double?
    private(set) var cliAccessSource: String?
    private(set) var cliAccessSourceAt: Double?
    private(set) var cliTerminalEnableUnseenAt: Double?

    /// The person has seen the "turned on from Terminal" notice in Settings.
    func acknowledgeTerminalEnable() {
        defaults.removeObject(forKey: Self.cliTerminalEnableUnseenKey)
        cliTerminalEnableUnseenAt = nil
    }

    /// The ONE way to change CLI access from inside the app. Turning it OFF from Settings records
    /// that a person decided (`userDisabledAt`); turning it ON clears that record.
    func setCLIAccess(_ on: Bool, source: CLIAccessSource) {
        let now = Date().timeIntervalSince1970
        if on {
            defaults.removeObject(forKey: Self.cliUserDisabledKey)
            cliUserDisabledAt = nil
        } else if source == .settings {
            defaults.set(now, forKey: Self.cliUserDisabledKey)
            cliUserDisabledAt = now
        }
        defaults.set(source.rawValue, forKey: Self.cliAccessSourceKey)
        defaults.set(now, forKey: Self.cliAccessSourceAtKey)
        cliAccessSource = source.rawValue
        cliAccessSourceAt = now
        cliAccessEnabled = on
    }

    /// Re-read access from the defaults (a Terminal consent wrote them while this app was running).
    func reloadCLIAccessFromDefaults() {
        cliUserDisabledAt = Self.userDisabledAt(defaults)
        cliAccessSource = defaults.string(forKey: Self.cliAccessSourceKey)
        cliAccessSourceAt = defaults.object(forKey: Self.cliAccessSourceAtKey) as? Double
        cliTerminalEnableUnseenAt = defaults.object(forKey: Self.cliTerminalEnableUnseenKey) as? Double
        let on = defaults.bool(forKey: Self.cliAccessKey)
        if on != cliAccessEnabled { cliAccessEnabled = on }
    }

    /// On-disk mirror of the iCloud-SYNCED credential subset (the "settings-credentials"
    /// cloud doc) — see SettingsCredentialsSync.swift for the doctrine. Registration reads
    /// this SAME URL (never re-derives it), the ProfileStore.syncFileURL pattern.
    @ObservationIgnored let credentialsSyncFileURL: URL

    /// Whether a persisted settings blob existed when THIS store was constructed — the
    /// existing-user signal OnboardingStore's decision tree reads (an update must never
    /// show the first-run flow). Captured before anything can persist; App.init on a
    /// fresh install never persists settings (verified invariant — see OnboardingStore).
    @ObservationIgnored let hadPersistedSettings: Bool

    init(defaults: UserDefaults = .standard,
         credentialsFileURL: URL = SettingsStore.credentialsSyncLaunchURL()) {
        self.defaults = defaults
        self.credentialsSyncFileURL = credentialsFileURL
        self.hadPersistedSettings = defaults.data(forKey: SettingsStore.key) != nil
        self.cliAccessEnabled = defaults.bool(forKey: SettingsStore.cliAccessKey)
        self.cliUserDisabledAt = SettingsStore.userDisabledAt(defaults)
        self.cliAccessSource = defaults.string(forKey: SettingsStore.cliAccessSourceKey)
        self.cliAccessSourceAt = defaults.object(forKey: SettingsStore.cliAccessSourceAtKey) as? Double
        self.cliTerminalEnableUnseenAt = defaults.object(forKey: SettingsStore.cliTerminalEnableUnseenKey) as? Double
        let data = SettingsStore.load(from: defaults)
        self.sources = data.sources
        self.ripServerURL = data.ripServerURL
        // UI-test seam: the shipping default rip-server URL is blank (features stay
        // dormant until the user configures a server), so tests that exercise a
        // configured-server state seed one via PDJ_RIP_SERVER_URL. No env var → no
        // change, so this is inert in every real build. (Mirrors PDJ_MIX_DECK_LAYOUT.)
        if let fixtureRip = ProcessInfo.processInfo.environment["PDJ_RIP_SERVER_URL"],
           !fixtureRip.isEmpty {
            self.ripServerURL = fixtureRip
        }
        self.ripToken = data.ripToken
        self.jukeboxServerURL = data.jukeboxServerURL ?? ""
        self.jukeboxToken = data.jukeboxToken ?? ""
        self.jukeboxTokensRequiredByDefault = data.jukeboxTokensRequiredByDefault ?? true
        self.ripFromCloud = data.ripFromCloud ?? false
        self.playbackMode = data.playbackMode.flatMap(PlaybackMode.init(rawValue:)) ?? .cloud
        self.searchAccessKeyID = data.searchAccessKeyID
        self.searchSecretKey = data.searchSecretKey
        self.searchEndpoint = data.searchEndpoint
        self.burnFolderBookmark = data.burnFolderBookmark
        self.sessionFolderBookmark = data.sessionFolderBookmark
        self.autoMixLeadSeconds = data.autoMixLeadSeconds ?? 15
        self.autoMixFadeSeconds = data.autoMixFadeSeconds ?? 3
        self.skipFadeSeconds = data.skipFadeSeconds ?? 15
        self.mixGlideSeconds = data.mixGlideSeconds ?? 10
        self.mixAutoHidePlayed = data.mixAutoHidePlayed ?? true
        self.cueOutputChannel = data.cueOutputChannel.flatMap(CueChannel.init(rawValue:)) ?? .right
        self.beatPulseEnabled = data.beatPulseEnabled ?? false
        self.scratchEnabled = data.scratchEnabled ?? false
        self.mixDeckLayout = data.mixDeckLayout.flatMap(MixDeckLayout.init(rawValue:)) ?? .stacked
        self.npMixOrder = NPMixGroup.order(from: data.npMixOrder)
        self.collectionSort = data.collectionSort.flatMap(CollectionSortOrder.init(rawValue:)) ?? .name
        self.newReleaseKindFilter = NewReleaseKindFilter.from(data.newReleaseKindFilter)
        self.lastSection = data.lastSection
        self.storageSoftCapGB = data.storageSoftCapGB
        self.lastStoragePruneAt = data.lastStoragePruneAt
        self.storageSoftCapSongs = data.storageSoftCapSongs
        self.storageAutoManage = data.storageAutoManage ?? Self.storageAutoManageDefault
        self.npMixBufferTTLHours = data.npMixBufferTTLHours
        self.npMixBufferCapGB = data.npMixBufferCapGB
        self.npMixBufferAhead = data.npMixBufferAhead
        self.npMixCellular = data.npMixCellular
        self.npMixModeDefaultOn = data.npMixModeDefaultOn
        self.npMixKeepPickedFolderBuffers = data.npMixKeepPickedFolderBuffers
        self.djTransitions = data.djTransitions ?? true
        self.djEffectSweeps = data.djEffectSweeps ?? true
        self.djTempoMatch = data.djTempoMatch ?? true
        self.djKeyMatch = data.djKeyMatch ?? true
        self.djVolumeLeveling = data.djVolumeLeveling ?? true
        self.djTempoWaves = data.djTempoWaves ?? true
        self.djPockets = data.djPockets ?? true
        self.djLocksThroughMix = data.djLocksThroughMix ?? true
        self.djStemBlends = data.djStemBlends ?? true
        self.djBassSwap = data.djBassSwap ?? true
        self.djLeaveEarly = data.djLeaveEarly ?? true
        self.djJumpIn = data.djJumpIn ?? true
        self.djReadRoom = data.djReadRoom ?? true
        self.djStemsOnCellular = data.djStemsOnCellular ?? false
        self.mixVolumeGlide = data.mixVolumeGlide ?? false
        self.resumeOnSpeakerReconnect = data.resumeOnSpeakerReconnect ?? true
        self.smartShuffleRecs = data.smartShuffleRecs ?? true
        self.smartShuffleRecEvery = min(10, max(3, data.smartShuffleRecEvery ?? 5))
        self.smartShuffleArtistSpacing = min(6, max(1, data.smartShuffleArtistSpacing ?? 4))
        self.smartShuffleAlbumSpacing = min(4, max(0, data.smartShuffleAlbumSpacing ?? 2))
        self.lastShuffleMode = data.lastShuffleMode == "smart" ? "smart" : "shuffle"
        self.lastTemporarySweepAt = data.lastTemporarySweepAt
        self.debugLoggingEnabled = data.debugLoggingEnabled ?? false
        self.remoteTelemetryEnabled = data.remoteTelemetryEnabled ?? false
        self.youtubeEnabled = data.youtubeEnabled ?? true
        self.youtubeMusicSubscriber = data.youtubeMusicSubscriber ?? false
        self.useAppleMusic = data.useAppleMusic ?? true
        self.samplesFolderBookmark = data.samplesFolderBookmark
        self.loopsFolderBookmark = data.loopsFolderBookmark
        self.sequencesFolderBookmark = data.sequencesFolderBookmark
        self.takesFolderBookmark = data.takesFolderBookmark
        self.pocketDJName = data.pocketDJName ?? ""
        self.studioTab = data.studioTab
        self.studioClickEnabled = data.studioClickEnabled ?? true
        self.studioCountInEnabled = data.studioCountInEnabled ?? true
        self.studioArpOrder = data.studioArpOrder ?? "up"
        self.studioArpLength = data.studioArpLength ?? 16
        self.studioArpOctaves = data.studioArpOctaves ?? 1
        self.studioArpSwing = data.studioArpSwing ?? 50
        self.studioArpLatch = data.studioArpLatch ?? true
        self.studioOverdubClickEnabled = data.studioOverdubClickEnabled ?? false
        self.studioOverdubLoop = data.studioOverdubLoop ?? false
        self.syncConvertedPockets = data.syncConvertedPockets ?? true
        self.cloudSyncEnabled = data.cloudSyncEnabled ?? true
        self.mergeAcrossDevicesChoice = data.mergeAcrossDevices
        // Legacy migration: pre-rename check builds persisted "local"/"remote" — map to the Bool.
        self.appleMusicPrivateSyncRaw = data.appleMusicPrivateSync
            ?? data.appleMusicSyncMode.map { $0 == "local" }
        // Tri-state on purpose: a missing key stays nil (UNSET) — never coalesced here.
        self.preferExplicitVersionsRaw = data.preferExplicitVersions
        self.favoritesTwoWaySync = data.favoritesTwoWaySync ?? false
        self.applyOwnerFavoritesSeed = data.applyOwnerFavoritesSeed ?? false
        self.amAutoSyncEnabled = data.amAutoSyncEnabled ?? true
        self.amImportNewPlaylists = data.amImportNewPlaylists ?? false
        self.recEngineEnabled = data.recEngineEnabled ?? false
        self.shareLifetimePlayCounts = data.shareLifetimePlayCounts ?? true
        self.listeningPocketsChoice = data.listeningPocketsEnabled   // nil stays "never asked"
        self.forYouRefreshCadence = data.forYouRefreshCadence
            .flatMap(ForYouRefreshCadence.init(rawValue:)) ?? ForYouRefreshSchedule.defaultCadence
        self.forYouRefreshMinutes = min(max(data.forYouRefreshMinutes ?? ForYouRefreshSchedule.defaultMinutes, 0), 1439)
        self.forYouRefreshWeekday = min(max(data.forYouRefreshWeekday ?? ForYouRefreshSchedule.defaultWeekday, 1), 7)
        self.amAutoSyncMinutes = min(max(data.amAutoSyncMinutes ?? AppleMusicAutoSync.defaultMinutes, 0), 1439)
        self.lastAMAutoSyncAtMs = data.lastAMAutoSyncAtMs
        self.writeBackBackfillDays = min(max(data.writeBackBackfillDays ?? CollectionsStore.writeBackBackfillDefaultDays,
                                             1), CollectionsStore.writeBackBackfillMaxDays)
        self.defaultRecentlyAddedCount = min(max(data.defaultRecentlyAddedCount ?? Self.recentlyAddedDefaultCount,
                                                 1), Self.recentlyAddedMaxCount)

        // UI-test seam: pin the Mix deck layout deterministically, independent of the persisted
        // value, so a test can exercise a specific arrangement (or hold the classic side-by-side
        // board while asserting on both decks). No-op in the shipping app (env unset).
        if let forced = ProcessInfo.processInfo.environment["PDJ_MIX_DECK_LAYOUT"],
           let layout = MixDeckLayout(rawValue: forced) {
            self.mixDeckLayout = layout
        }

        // Same seam for the Producer sub-tab (`PDJ_STUDIO_TAB=sequencer`): the Studio shell restores
        // `studioTab` in a `.task`, and under the fixture's ephemeral defaults that value is always
        // nil — so every screenshot/test run lands on the Samples list. Pinning it here (before any
        // view reads it) is what lets the App Store driver shoot the step grid.
        if let tab = ProcessInfo.processInfo.environment["PDJ_STUDIO_TAB"], !tab.isEmpty {
            self.studioTab = tab
        }

        // CAPTURE the private-sync default now (after the PDJ_RIP_SERVER_URL seam so a seeded
        // server derives private): an unset value must become a fixed install-time choice, not a
        // live derivation that flips when ripServerURL is edited later. In-memory only — init
        // must never persist (the OnboardingStore fresh-install invariant); the value rides the
        // next natural persist().
        if appleMusicPrivateSyncRaw == nil {
            appleMusicPrivateSyncRaw = !ripServerURL.isEmpty
        }

        // Materialize/refresh the synced credential mirror (SettingsCredentialsSync.swift):
        // an already-configured device materializes the doc on its first launch after the
        // update, without waiting for the next settings edit. Content-compared, so an
        // unchanged launch never bumps the file's mtime (no spurious cloud pushes), and an
        // all-blank fresh install never creates the file at all (a blank local must ADOPT
        // the cloud credentials under LWW, never race them). NOT a UserDefaults persist —
        // the OnboardingStore fresh-install invariant (init never writes the blob) holds.
        syncCredentialsDocumentIfChanged()
    }

    /// Under UI tests (PDJ_USE_FIXTURE) use an isolated, freshly-cleared store so
    /// runs are deterministic and never touch the user's real settings.
    nonisolated static func launchDefaults() -> UserDefaults {
        let env = ProcessInfo.processInfo.environment
        if env["PDJ_USE_FIXTURE"] != nil || env["PDJ_INTEGRATION_PLAYBACK"] == "1" {
            let name = "pdj.uitest.ephemeral"
            let d = UserDefaults(suiteName: name) ?? .standard
            d.removePersistentDomain(forName: name)
            return d
        }
        return .standard
    }

    var enabledSourceURLs: [URL] { sources.filter { $0.enabled }.compactMap { $0.url } }
    var searchConfigured: Bool { !searchAccessKeyID.isEmpty && !searchSecretKey.isEmpty }

    func addSource() {
        sources.append(SourceConfig(name: "New source", urlString: ""))
        persist()
    }

    var hasAppleMusic: Bool { sources.contains { $0.name == Config.appleMusicSourceName } }

    /// Opt-in: add the Apple Music (Local) source (same behavior as the PWA — not
    /// loaded by default; one tap adds it).
    func loadAppleMusic() {
        guard !hasAppleMusic else { return }
        sources.append(SourceConfig(name: Config.appleMusicSourceName,
                                    urlString: Config.appleMusicIndexURL.absoluteString,
                                    enabled: true))
        persist()
    }
    /// Match by name OR url so a renamed "My Digital" source still suppresses the one-tap
    /// loader (and can't be double-added with the same index URL).
    var hasMyDigital: Bool {
        let url = Config.digitalIndexURL.absoluteString
        let name = Config.digitalSourceName
        return sources.contains { $0.name == name || $0.url?.absoluteString == url }
    }

    /// Opt-in: add the "My Digital" source (raw digital audio files indexed + uploaded to
    /// the rips bucket; pre-ripped, so they stream/burn with no rip step). One tap adds it.
    func loadMyDigital() {
        guard !hasMyDigital else { return }
        sources.append(SourceConfig(name: Config.digitalSourceName,
                                    urlString: Config.digitalIndexURL.absoluteString,
                                    enabled: true))
        persist()
    }
    func removeSource(_ id: UUID) {
        sources.removeAll { $0.id == id }
        persist()
    }

    /// Onboarding stage 3 ("Import your music"): reconcile the sources list to EXACTLY
    /// the chosen built-in set. The default blob pre-seeds "My Vinyl", so an unticked
    /// Vinyl must REMOVE it — one-tap loaders alone can't express that. Built-ins are
    /// matched by name OR index URL (the `hasMyDigital` doctrine); any custom source the
    /// user somehow already has is left untouched. At least one must be chosen — with
    /// Zero picks are legitimate since the zero-source boot fix: AppModel.fetchIndexes returns []
    /// with no enabled sources and the catalog builds from injection sources alone (the user's own
    /// Apple Music library, Discover adds, imports) — the own-library-only public configuration.
    func applyOnboardingSources(vinyl: Bool, digital: Bool, streaming: Bool) {
        // ZERO picks are legitimate since the zero-source catalog boot fix: the catalog builds
        // from injection sources alone (the user's own on-device Apple Music library, Discover
        // adds, imports) — an own-library-only install is exactly the public-user configuration.
        let builtins: [(want: Bool, name: String, url: String)] = [
            (vinyl, "My Vinyl", Config.indexURL.absoluteString),
            (digital, Config.digitalSourceName, Config.digitalIndexURL.absoluteString),
            (streaming, Config.appleMusicSourceName, Config.appleMusicIndexURL.absoluteString),
        ]
        for b in builtins {
            let present = sources.contains { $0.name == b.name || $0.url?.absoluteString == b.url }
            if b.want && !present {
                sources.append(SourceConfig(name: b.name, urlString: b.url, enabled: true))
            } else if !b.want && present {
                sources.removeAll { $0.name == b.name || $0.url?.absoluteString == b.url }
            }
        }
        persist()
    }

    /// Merge backup sources in: add any whose (name, urlString) pair isn't already
    /// present (a fresh UUID is minted so it can't collide). Returns the count added.
    @discardableResult
    func addSources(_ incoming: [SourceConfig]) -> Int {
        var added = 0
        for s in incoming {
            let dup = sources.contains { $0.name == s.name && $0.urlString == s.urlString }
            guard !dup else { continue }
            sources.append(SourceConfig(name: s.name, urlString: s.urlString, enabled: s.enabled))
            added += 1
        }
        if added > 0 { persist() }
        return added
    }

    func persist() {
        let snapshot = SettingsData(
            sources: sources, ripServerURL: ripServerURL, ripToken: ripToken,
            jukeboxServerURL: jukeboxServerURL, jukeboxToken: jukeboxToken,
            jukeboxTokensRequiredByDefault: jukeboxTokensRequiredByDefault,
            ripFromCloud: ripFromCloud, playbackMode: playbackMode.rawValue,
            searchAccessKeyID: searchAccessKeyID, searchSecretKey: searchSecretKey,
            searchEndpoint: searchEndpoint, burnFolderBookmark: burnFolderBookmark,
            sessionFolderBookmark: sessionFolderBookmark,
            autoMixLeadSeconds: autoMixLeadSeconds, autoMixFadeSeconds: autoMixFadeSeconds,
            skipFadeSeconds: skipFadeSeconds, mixGlideSeconds: mixGlideSeconds,
            mixAutoHidePlayed: mixAutoHidePlayed,
            cueOutputChannel: cueOutputChannel.rawValue,
            beatPulseEnabled: beatPulseEnabled,
            scratchEnabled: scratchEnabled,
            mixDeckLayout: mixDeckLayout.rawValue,
            npMixOrder: npMixOrder == NPMixGroup.standard ? nil : npMixOrder.map(\.rawValue),
            collectionSort: collectionSort.rawValue,
            newReleaseKindFilter: newReleaseKindFilter.rawValue,
            lastSection: lastSection,
            storageSoftCapGB: storageSoftCapGB,
            lastStoragePruneAt: lastStoragePruneAt,
            storageSoftCapSongs: storageSoftCapSongs,
            storageAutoManage: storageAutoManage,
            debugLoggingEnabled: debugLoggingEnabled,
            remoteTelemetryEnabled: remoteTelemetryEnabled,
            youtubeEnabled: youtubeEnabled,
            youtubeMusicSubscriber: youtubeMusicSubscriber,
            useAppleMusic: useAppleMusic,
            samplesFolderBookmark: samplesFolderBookmark,
            loopsFolderBookmark: loopsFolderBookmark,
            sequencesFolderBookmark: sequencesFolderBookmark,
            takesFolderBookmark: takesFolderBookmark,
            pocketDJName: pocketDJName,
            studioTab: studioTab,
            studioClickEnabled: studioClickEnabled,
            studioCountInEnabled: studioCountInEnabled,
            studioArpOrder: studioArpOrder,
            studioArpLength: studioArpLength,
            studioArpOctaves: studioArpOctaves,
            studioArpSwing: studioArpSwing,
            studioArpLatch: studioArpLatch,
            studioOverdubClickEnabled: studioOverdubClickEnabled,
            studioOverdubLoop: studioOverdubLoop,
            syncConvertedPockets: syncConvertedPockets,
            cloudSyncEnabled: cloudSyncEnabled,
            mergeAcrossDevices: mergeAcrossDevicesChoice,
            writeBackBackfillDays: writeBackBackfillDays,
            defaultRecentlyAddedCount: defaultRecentlyAddedCount,
            appleMusicSyncMode: nil,   // legacy field — decode-only since the private-toggle rename
            appleMusicPrivateSync: appleMusicPrivateSyncRaw,
            preferExplicitVersions: preferExplicitVersionsRaw,
            favoritesTwoWaySync: favoritesTwoWaySync,
            applyOwnerFavoritesSeed: applyOwnerFavoritesSeed,
            amAutoSyncEnabled: amAutoSyncEnabled,
            amImportNewPlaylists: amImportNewPlaylists,
            amAutoSyncMinutes: amAutoSyncMinutes,
            lastAMAutoSyncAtMs: lastAMAutoSyncAtMs,
            recEngineEnabled: recEngineEnabled,
            shareLifetimePlayCounts: shareLifetimePlayCounts,
            forYouRefreshCadence: forYouRefreshCadence.rawValue,
            forYouRefreshMinutes: forYouRefreshMinutes,
            forYouRefreshWeekday: forYouRefreshWeekday,
            listeningPocketsEnabled: listeningPocketsChoice,
            npMixBufferTTLHours: npMixBufferTTLHours,
            npMixBufferCapGB: npMixBufferCapGB,
            lastTemporarySweepAt: lastTemporarySweepAt,
            npMixBufferAhead: npMixBufferAhead,
            npMixCellular: npMixCellular,
            npMixModeDefaultOn: npMixModeDefaultOn,
            npMixKeepPickedFolderBuffers: npMixKeepPickedFolderBuffers,
            djTransitions: djTransitions,
            djEffectSweeps: djEffectSweeps,
            djTempoMatch: djTempoMatch,
            djKeyMatch: djKeyMatch,
            djVolumeLeveling: djVolumeLeveling,
            djTempoWaves: djTempoWaves,
            djPockets: djPockets,
            djLocksThroughMix: djLocksThroughMix,
            djStemBlends: djStemBlends, djBassSwap: djBassSwap,
            djLeaveEarly: djLeaveEarly,
            djJumpIn: djJumpIn,
            djReadRoom: djReadRoom,
            djStemsOnCellular: djStemsOnCellular,
            mixVolumeGlide: mixVolumeGlide,
            resumeOnSpeakerReconnect: resumeOnSpeakerReconnect,
            smartShuffleRecs: smartShuffleRecs,
            smartShuffleRecEvery: smartShuffleRecEvery,
            smartShuffleArtistSpacing: smartShuffleArtistSpacing,
            smartShuffleAlbumSpacing: smartShuffleAlbumSpacing,
            lastShuffleMode: lastShuffleMode)
        if let encoded = try? JSONEncoder().encode(snapshot) {
            defaults.set(encoded, forKey: SettingsStore.key)
        }
        // Mirror the SYNCED credential subset to its cloud-doc file (content-compared — a
        // lastSection tab switch persisting must not bump the doc's mtime and push it).
        syncCredentialsDocumentIfChanged()
    }

    /// Wipe ALL on-device state: settings, the URL cache (covers + index), the per-source
    /// catalog disk cache, back to defaults.
    func resetEverything() {
        defaults.removeObject(forKey: SettingsStore.key)
        // Drop the synced-credentials mirror too: a reset device must look like a fresh
        // install to the "settings-credentials" cloud doc (blank ⇒ adopt, never race).
        try? FileManager.default.removeItem(at: credentialsSyncFileURL)
        // Force the zero-to-hero flow on next launch. An explicit `pending` marker — NOT
        // blob-absence — because leaving the Settings tab after the reset re-persists the
        // blob via RootView's lastSection onChange, which would mask a blob-absence signal.
        OnboardingStore.markPendingAfterReset(in: defaults)
        URLCache.shared.removeAllCachedResponses()
        // Also drop CatalogService's persistent offline cache — otherwise a "reset" still
        // serves the last-good index for each source on the next failed fetch.
        if let dir = CatalogService.cacheDirectory() { try? FileManager.default.removeItem(at: dir) }
        let d = SettingsData.default
        sources = d.sources
        ripServerURL = d.ripServerURL; ripToken = d.ripToken
        jukeboxServerURL = d.jukeboxServerURL ?? ""
        jukeboxToken = d.jukeboxToken ?? ""
        jukeboxTokensRequiredByDefault = d.jukeboxTokensRequiredByDefault ?? true
        ripFromCloud = d.ripFromCloud ?? false
        playbackMode = d.playbackMode.flatMap(PlaybackMode.init(rawValue:)) ?? .cloud
        searchAccessKeyID = d.searchAccessKeyID; searchSecretKey = d.searchSecretKey
        searchEndpoint = d.searchEndpoint
        burnFolderBookmark = d.burnFolderBookmark
        sessionFolderBookmark = d.sessionFolderBookmark
        autoMixLeadSeconds = d.autoMixLeadSeconds ?? 15
        autoMixFadeSeconds = d.autoMixFadeSeconds ?? 3
        skipFadeSeconds = d.skipFadeSeconds ?? 15
        mixGlideSeconds = d.mixGlideSeconds ?? 10
        mixAutoHidePlayed = d.mixAutoHidePlayed ?? true
        cueOutputChannel = d.cueOutputChannel.flatMap(CueChannel.init(rawValue:)) ?? .right
        beatPulseEnabled = d.beatPulseEnabled ?? false
        scratchEnabled = d.scratchEnabled ?? false
        mixDeckLayout = d.mixDeckLayout.flatMap(MixDeckLayout.init(rawValue:)) ?? .stacked
        npMixOrder = NPMixGroup.order(from: d.npMixOrder)
        collectionSort = d.collectionSort.flatMap(CollectionSortOrder.init(rawValue:)) ?? .name
        newReleaseKindFilter = NewReleaseKindFilter.from(d.newReleaseKindFilter)
        lastSection = d.lastSection
        storageSoftCapGB = d.storageSoftCapGB
        lastStoragePruneAt = d.lastStoragePruneAt
        storageSoftCapSongs = d.storageSoftCapSongs
        storageAutoManage = d.storageAutoManage ?? Self.storageAutoManageDefault
        npMixBufferTTLHours = d.npMixBufferTTLHours
        npMixBufferCapGB = d.npMixBufferCapGB
        npMixBufferAhead = d.npMixBufferAhead
        npMixCellular = d.npMixCellular
        npMixModeDefaultOn = d.npMixModeDefaultOn
        npMixKeepPickedFolderBuffers = d.npMixKeepPickedFolderBuffers
        djTransitions = d.djTransitions ?? true
        djEffectSweeps = d.djEffectSweeps ?? true
        djTempoMatch = d.djTempoMatch ?? true
        djKeyMatch = d.djKeyMatch ?? true
        djVolumeLeveling = d.djVolumeLeveling ?? true
        djTempoWaves = d.djTempoWaves ?? true
        djPockets = d.djPockets ?? true
        djLocksThroughMix = d.djLocksThroughMix ?? true
        djStemBlends = d.djStemBlends ?? true
        djBassSwap = d.djBassSwap ?? true
        djLeaveEarly = d.djLeaveEarly ?? true
        djJumpIn = d.djJumpIn ?? true
        djReadRoom = d.djReadRoom ?? true
        djStemsOnCellular = d.djStemsOnCellular ?? false
        mixVolumeGlide = d.mixVolumeGlide ?? false
        resumeOnSpeakerReconnect = d.resumeOnSpeakerReconnect ?? true
        smartShuffleRecs = d.smartShuffleRecs ?? true
        smartShuffleRecEvery = d.smartShuffleRecEvery ?? 5
        smartShuffleArtistSpacing = d.smartShuffleArtistSpacing ?? 4
        smartShuffleAlbumSpacing = d.smartShuffleAlbumSpacing ?? 2
        lastShuffleMode = "shuffle"
        lastTemporarySweepAt = d.lastTemporarySweepAt
        debugLoggingEnabled = d.debugLoggingEnabled ?? false
        // The capture buffer follows its setting on reset, exactly as DebugView's toggle does —
        // a nuclear reset must not leave diagnostics RUNNING while their toggles read off.
        if MixDiag.shared.isCapturing { MixDiag.shared.stop() }
        remoteTelemetryEnabled = d.remoteTelemetryEnabled ?? false
        youtubeEnabled = d.youtubeEnabled ?? true
        youtubeMusicSubscriber = d.youtubeMusicSubscriber ?? false
        useAppleMusic = d.useAppleMusic ?? true
        // The logger mirrors the store (push model, same as the toggles) — without this push a
        // nuclear reset left telemetry streaming until relaunch while the toggle read off.
        DiagLog.shared.telemetryEnabled = remoteTelemetryEnabled
        samplesFolderBookmark = d.samplesFolderBookmark
        loopsFolderBookmark = d.loopsFolderBookmark
        sequencesFolderBookmark = d.sequencesFolderBookmark
        takesFolderBookmark = d.takesFolderBookmark
        pocketDJName = d.pocketDJName ?? ""
        studioTab = d.studioTab
        studioClickEnabled = d.studioClickEnabled ?? true
        studioCountInEnabled = d.studioCountInEnabled ?? true
        studioArpOrder = d.studioArpOrder ?? "up"
        studioArpLength = d.studioArpLength ?? 16
        studioArpOctaves = d.studioArpOctaves ?? 1
        studioArpSwing = d.studioArpSwing ?? 50
        studioArpLatch = d.studioArpLatch ?? true
        studioOverdubClickEnabled = d.studioOverdubClickEnabled ?? false
        studioOverdubLoop = d.studioOverdubLoop ?? false
        syncConvertedPockets = d.syncConvertedPockets ?? true
        cloudSyncEnabled = d.cloudSyncEnabled ?? true
        mergeAcrossDevicesChoice = d.mergeAcrossDevices
        // Mirror init's capture (reset clears ripServerURL, so the derived default is public) —
        // leaving this nil would revive the live-derivation behavior until the next launch.
        appleMusicPrivateSyncRaw = false
        // Back to UNSET (the fresh-install tri-state default), not false — a reset install
        // must behave exactly like a new one (no stream substitution until the user chooses).
        preferExplicitVersionsRaw = nil
        favoritesTwoWaySync = d.favoritesTwoWaySync ?? false
        applyOwnerFavoritesSeed = d.applyOwnerFavoritesSeed ?? false
        amAutoSyncEnabled = d.amAutoSyncEnabled ?? true
        amImportNewPlaylists = d.amImportNewPlaylists ?? false
        recEngineEnabled = d.recEngineEnabled ?? false
        shareLifetimePlayCounts = d.shareLifetimePlayCounts ?? true
        listeningPocketsChoice = d.listeningPocketsEnabled
        forYouRefreshCadence = d.forYouRefreshCadence
            .flatMap(ForYouRefreshCadence.init(rawValue:)) ?? ForYouRefreshSchedule.defaultCadence
        forYouRefreshMinutes = min(max(d.forYouRefreshMinutes ?? ForYouRefreshSchedule.defaultMinutes, 0), 1439)
        forYouRefreshWeekday = min(max(d.forYouRefreshWeekday ?? ForYouRefreshSchedule.defaultWeekday, 1), 7)
        amAutoSyncMinutes = d.amAutoSyncMinutes ?? AppleMusicAutoSync.defaultMinutes
        lastAMAutoSyncAtMs = d.lastAMAutoSyncAtMs
        writeBackBackfillDays = min(max(d.writeBackBackfillDays ?? CollectionsStore.writeBackBackfillDefaultDays,
                                        1), CollectionsStore.writeBackBackfillMaxDays)
        defaultRecentlyAddedCount = min(max(d.defaultRecentlyAddedCount ?? Self.recentlyAddedDefaultCount,
                                            1), Self.recentlyAddedMaxCount)
    }

    private static func load(from defaults: UserDefaults) -> SettingsData {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(SettingsData.self, from: data)
        else { return .default }
        return decoded
    }
}

/// Codable snapshot persisted to UserDefaults.
struct SettingsData: Codable {
    var sources: [SourceConfig]
    var ripServerURL: String
    var ripToken: String
    /// Optional so older `pdj.settings.v1` blobs (which lack this key) still decode —
    /// Jukebox Hero server base (nil ⇒ blank, i.e. no server configured) + creation token.
    var jukeboxServerURL: String?
    var jukeboxToken: String?
    /// Optional so older blobs decode (a missing key ⇒ nil ⇒ the `?? true` default applies).
    var jukeboxTokensRequiredByDefault: Bool?
    /// Optional so older `pdj.settings.v1` blobs (which lack this key) still decode — a
    /// non-optional Bool would fail decode and silently reset ALL settings to defaults
    /// (load() falls back to .default via `try?`). Coalesced to false at the read sites.
    var ripFromCloud: Bool?
    /// Optional so older `pdj.settings.v1` blobs (which lack this key) still decode — same
    /// backward-compat rationale as `ripFromCloud`. Stored as the enum's raw string;
    /// coalesced to `.cloud` at the read sites.
    var playbackMode: String?
    var searchAccessKeyID: String
    var searchSecretKey: String
    var searchEndpoint: String
    /// Optional so older `pdj.settings.v1` blobs (which lack this key) still decode — same
    /// backward-compat rationale as `ripFromCloud` above.
    var burnFolderBookmark: Data?
    /// Optional so older blobs still decode — same backward-compat rationale as `burnFolderBookmark`.
    var sessionFolderBookmark: Data?
    /// Optional so older blobs still decode (coalesced to 15 / 3 at the read sites).
    var autoMixLeadSeconds: Double?
    var autoMixFadeSeconds: Double?
    /// Optional so older blobs still decode (coalesced to 15 at the read sites).
    var skipFadeSeconds: Double?
    /// Optional so older blobs still decode (coalesced to 10 at the read sites).
    var mixGlideSeconds: Double?
    /// Optional so older blobs still decode (coalesced to true at the read sites).
    var mixAutoHidePlayed: Bool?
    /// Optional so older blobs still decode (coalesced to `.right` at the read sites).
    var cueOutputChannel: String?
    /// Optional so older blobs still decode (coalesced to false at the read sites).
    var beatPulseEnabled: Bool?
    /// Optional so older blobs still decode (coalesced to false at the read sites).
    var scratchEnabled: Bool?
    /// Optional so older blobs still decode — the iOS Mix deck-layout "view mode". Stored as the
    /// enum's raw string; coalesced to `.stacked` at the read sites.
    var mixDeckLayout: String?
    /// `NPMixGroup` raw values; nil = the standard order.
    var npMixOrder: [String]? = nil
    /// Optional so older blobs still decode — the Playlists collection sort. Stored as the
    /// enum's raw string; coalesced to `.name` (A–Z) at the read sites (default on upgrade).
    var collectionSort: String?
    /// Optional so older blobs still decode — `NewReleaseKindFilter` raw; missing/unknown → `.all`.
    var newReleaseKindFilter: String?
    /// Optional so older blobs still decode (nil = never persisted = home).
    var lastSection: String?
    /// Storage soft cap in decimal GB. Optional-by-design even when current: nil IS the
    /// meaningful default (no cap ⇒ no automatic storage management).
    var storageSoftCapGB: Double?
    /// Optional so older blobs still decode (nil = the daily prune has never run).
    var lastStoragePruneAt: Double?
    /// Optional so older blobs still decode — the #-of-songs cap twin of `storageSoftCapGB`.
    /// nil IS the meaningful default (no songs cap).
    var storageSoftCapSongs: Int?
    /// Optional so older blobs still decode — the tvOS auto-manage master switch (nil ⇒ the
    /// platform default applies: ON on tvOS, OFF everywhere else).
    var storageAutoManage: Bool?
    /// Optional so older blobs still decode — Settings ▸ Debug capture toggle (nil = off).
    var debugLoggingEnabled: Bool?
    var remoteTelemetryEnabled: Bool?
    var youtubeEnabled: Bool?
    var youtubeMusicSubscriber: Bool?
    var useAppleMusic: Bool?
    /// Optional so older blobs still decode — Studio samples folder bookmark (nil = app-managed).
    var samplesFolderBookmark: Data?
    /// Optional so older blobs still decode — Studio loops folder bookmark (nil = app-managed).
    var loopsFolderBookmark: Data?
    /// Optional so older blobs still decode — Studio sequences folder bookmark (nil = app-managed).
    var sequencesFolderBookmark: Data?
    /// Optional so older blobs still decode — Studio instrumentals (takes) folder bookmark (nil = app-managed).
    var takesFolderBookmark: Data?
    /// Optional so older blobs still decode — the user's PocketDJ (performer) name (nil/"" = "Studio").
    var pocketDJName: String?
    /// Optional so older blobs still decode (nil = never visited ⇒ the view's default sub-tab).
    var studioTab: String?
    /// Optional so older blobs still decode (coalesced to true at the read sites).
    var studioClickEnabled: Bool?
    /// Optional so older blobs still decode (coalesced to true at the read sites).
    var studioCountInEnabled: Bool?
    /// Optional so older blobs still decode — arp order rawValue (nil = "up").
    var studioArpOrder: String?
    /// Optional so older blobs still decode — arp step length denominator (nil = 16).
    var studioArpLength: Int?
    /// Optional so older blobs still decode — arp octave count (nil = 1).
    var studioArpOctaves: Int?
    /// Optional so older blobs still decode — arp swing percent (nil = 50).
    var studioArpSwing: Double?
    /// Optional so older blobs still decode — arp latch (nil = true).
    var studioArpLatch: Bool?
    /// Optional so older blobs still decode — monitoring metronome (nil = OFF).
    var studioOverdubClickEnabled: Bool?
    /// Optional so older blobs still decode — overdub looper (nil = OFF, a single pass).
    var studioOverdubLoop: Bool?
    /// Optional so older blobs still decode (coalesced to TRUE at the read sites — converted
    /// pockets sync with their source unless turned off).
    var syncConvertedPockets: Bool?
    /// Optional so older blobs still decode (coalesced to TRUE at the read sites — iCloud
    /// profile/session sync is on unless turned off in Settings ▸ Profile).
    var cloudSyncEnabled: Bool?
    /// Optional so older blobs still decode (coalesced to the shipped default at the read sites).
    var mergeAcrossDevices: Bool?
    /// Optional so older blobs still decode (coalesced + clamped to 1…90 at the read sites,
    /// default 2 — the Apple Music write-back backfill look-back window).
    var writeBackBackfillDays: Int?
    /// Optional so older blobs still decode (coalesced + clamped at the read sites, default 3650 —
    /// how many items the "Recently added" virtual playlist shows).
    var defaultRecentlyAddedCount: Int?
    /// LEGACY (pre-rename check builds persisted "local"/"remote") — decode-only; new blobs
    /// write `appleMusicPrivateSync` and nil here.
    var appleMusicSyncMode: String?
    /// Optional so older blobs still decode (nil ⇒ captured at init: private iff an import
    /// server is configured). The Private-syncing toggle.
    var appleMusicPrivateSync: Bool?
    /// Optional AND tri-state-meaningful: nil = the user never touched the Explicit-versions
    /// toggle (UNSET — existing songs stream their primary cut untouched); false/true = an
    /// explicit clean/explicit preference. Never coalesced at the persistence layer.
    var preferExplicitVersions: Bool?
    /// Optional so older blobs still decode (coalesced to FALSE — two-way favorites sync is a
    /// deliberate opt-in).
    var favoritesTwoWaySync: Bool?
    /// Optional so older blobs still decode (coalesced to FALSE — owner-seed adoption is opt-in).
    var applyOwnerFavoritesSeed: Bool?
    /// Optional so older blobs still decode (coalesced to TRUE — daily auto-sync is on unless
    /// turned off).
    var amAutoSyncEnabled: Bool?
    var amImportNewPlaylists: Bool?
    /// Optional so older blobs still decode (coalesced to 980 = 4:20 PM local).
    var amAutoSyncMinutes: Int?
    /// Optional — epoch ms of the last auto-sync claim.
    var lastAMAutoSyncAtMs: Double?
    /// Optional so older `pdj.settings.v1` blobs (which lack this key) still decode — a
    /// non-optional Bool would fail decode and silently reset ALL settings to defaults.
    /// Coalesced to FALSE at the read sites: the recommendation engine is a deliberate opt-in
    /// (nothing leaves the device while off).
    var recEngineEnabled: Bool?
    /// Optional so older blobs still decode. Coalesced to TRUE at the read sites — see
    /// `SettingsStore.shareLifetimePlayCounts`; it only ever matters while the engine is on.
    var shareLifetimePlayCounts: Bool?
    /// Optional so older blobs still decode — `ForYouRefreshCadence` raw value. An unrecognised
    /// string (a cadence written by a NEWER build) falls back to the default rather than failing
    /// the decode, which would silently reset every other setting.
    var forYouRefreshCadence: String?
    /// Optional so older blobs still decode (coalesced to 980 = 4:20 PM local).
    var forYouRefreshMinutes: Int?
    /// Optional so older blobs still decode (coalesced to 6 = Friday, `Calendar` numbering).
    var forYouRefreshWeekday: Int?
    /// Optional so older blobs still decode — and nil is meaningful: "never asked", which reads
    /// as OFF (see `SettingsStore.listeningPocketsChoice`); inert while the rec engine is off.
    /// Defaulted so the memberwise call sites that predate it compile unchanged.
    var listeningPocketsEnabled: Bool? = nil
    /// Optional so older blobs still decode — the Mix Mode buffer TTL (nil ⇒ 48 h, 0 ⇒ Keep).
    var npMixBufferTTLHours: Double? = nil
    /// Optional so older blobs still decode — the temporary-buffer cap (nil ⇒ 2 GB).
    var npMixBufferCapGB: Double? = nil
    /// Optional so older blobs still decode — epoch ms of the last temporary sweep start.
    var lastTemporarySweepAt: Double? = nil
    /// Optional so older blobs still decode — Mix Mode's Wi-Fi buffer window (nil ⇒ 3).
    var npMixBufferAhead: Int? = nil
    /// Optional so older blobs still decode — Mix Mode's cellular policy raw value (nil ⇒ next song).
    var npMixCellular: String? = nil
    /// Optional so older blobs still decode — start new sessions in Mix Mode (nil ⇒ off).
    var npMixModeDefaultOn: Bool? = nil
    /// Optional so older blobs still decode — keep buffered files in a picked folder (nil ⇒ off).
    var npMixKeepPickedFolderBuffers: Bool? = nil
    /// Optional so older blobs still decode — the DJ Mode toggles (nil ⇒ on).
    var djTransitions: Bool? = nil
    var djEffectSweeps: Bool? = nil
    var djTempoMatch: Bool? = nil
    var djKeyMatch: Bool? = nil
    var djVolumeLeveling: Bool? = nil
    var djTempoWaves: Bool? = nil
    var djPockets: Bool? = nil
    var djLocksThroughMix: Bool? = nil
    var djStemBlends: Bool? = nil
    var djBassSwap: Bool? = nil
    var djLeaveEarly: Bool? = nil
    var djJumpIn: Bool? = nil
    var djReadRoom: Bool? = nil
    var djStemsOnCellular: Bool? = nil
    /// Optional so older blobs still decode (coalesced to false — opt-in).
    var mixVolumeGlide: Bool? = nil
    /// Optional so older blobs decode (nil ⇒ ON): resume when the dropped speaker reconnects.
    var resumeOnSpeakerReconnect: Bool? = nil
    /// Smart Shuffle (all optional so older blobs decode: recs ON, every 5, spacing 4 / 2, sticky "shuffle").
    var smartShuffleRecs: Bool? = nil
    var smartShuffleRecEvery: Int? = nil
    var smartShuffleArtistSpacing: Int? = nil
    var smartShuffleAlbumSpacing: Int? = nil
    var lastShuffleMode: String? = nil

    static let `default` = SettingsData(
        // No shipped default catalog source — same reasoning as the blank rip/jukebox URLs
        // just below: a fresh install must not seed straight into the developer's own
        // vinyl/digital/Apple Music catalog. A new user adds their own source(s) in
        // Settings ▸ Sources; the app shows its existing empty/no-catalog state until then.
        sources: [],
        // #TOUPDATE: no shipped default rip/jukebox server URL — seeded BLANK so `hasServer`
        // is honestly false out of the box (server features show "No rip server configured"
        // until the user sets a URL). This also keeps the old personal-tailnet hostname out of
        // the shipped binary. Set these to the first-party PocketDJ cloud endpoint once it exists.
        ripServerURL: "",
        ripToken: "",
        jukeboxServerURL: "",
        jukeboxToken: "",
        jukeboxTokensRequiredByDefault: true,
        ripFromCloud: false,
        playbackMode: PlaybackMode.cloud.rawValue,
        searchAccessKeyID: "",
        searchSecretKey: "",
        searchEndpoint: "",
        burnFolderBookmark: nil,
        sessionFolderBookmark: nil,
        autoMixLeadSeconds: 15,
        autoMixFadeSeconds: 3,
        skipFadeSeconds: 15,
        mixGlideSeconds: 10,
        mixAutoHidePlayed: true,
        cueOutputChannel: CueChannel.right.rawValue,
        beatPulseEnabled: false,
        scratchEnabled: nil,
        mixDeckLayout: MixDeckLayout.stacked.rawValue,
        collectionSort: nil,
        newReleaseKindFilter: nil,
        lastSection: nil,
        storageSoftCapGB: nil,
        lastStoragePruneAt: nil,
        storageSoftCapSongs: nil,
        storageAutoManage: nil,
        debugLoggingEnabled: nil,
        remoteTelemetryEnabled: nil,
        youtubeEnabled: nil,
        youtubeMusicSubscriber: nil,
        useAppleMusic: nil,
        samplesFolderBookmark: nil,
        loopsFolderBookmark: nil,
        sequencesFolderBookmark: nil,
        takesFolderBookmark: nil,
        pocketDJName: nil,
        studioTab: nil,
        studioClickEnabled: nil,
        studioCountInEnabled: nil,
        studioArpOrder: nil,
        studioArpLength: nil,
        studioArpOctaves: nil,
        studioArpSwing: nil,
        studioArpLatch: nil,
        studioOverdubClickEnabled: nil,
        studioOverdubLoop: nil,
        syncConvertedPockets: nil,
        cloudSyncEnabled: nil,
        mergeAcrossDevices: nil,
        writeBackBackfillDays: nil,
        defaultRecentlyAddedCount: nil,
        appleMusicSyncMode: nil,
        appleMusicPrivateSync: nil,
        preferExplicitVersions: nil,
        favoritesTwoWaySync: nil,
        applyOwnerFavoritesSeed: nil,
        amAutoSyncEnabled: nil,
        amImportNewPlaylists: nil,
        amAutoSyncMinutes: nil,
        lastAMAutoSyncAtMs: nil,
        recEngineEnabled: nil,
        shareLifetimePlayCounts: nil,
        forYouRefreshCadence: nil,
        forYouRefreshMinutes: nil,
        forYouRefreshWeekday: nil)
}
