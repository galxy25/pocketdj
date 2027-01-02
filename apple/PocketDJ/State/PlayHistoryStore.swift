import Foundation
import Observation

/// The where/when/what-context of every song play on this device — a durable, APPEND-ONLY
/// event log that powers the History mode (a scrollable timeline of everything you've played,
/// in whichever Mix / Playlist / Pocket / Set list / Browser it happened in).
///
/// This is deliberately NOT `PlayStatsStore` (which is an AGGREGATE — one count + one
/// last-played per song, all the storage prune needs). History needs per-event granularity:
/// the SAME song played three times in three different sessions is three timeline rows, each
/// carrying its own timestamp and the name of the set/mix it played in.
///
/// ── Future cross-profile merge ──────────────────────────────────────────────────────────
/// History is device-local today, but it is shaped so profiles can be merged later WITHOUT
/// rework: every event has a stable `UUID` and the document carries an `installId`. A merge is
/// then just `union(events, by: id)` across installs, re-sorted by `playedAt` — dedupe is by
/// event id, so re-importing the same log twice is idempotent. (Aggregate counters can't merge
/// like this — you can't un-double a summed count — which is the other reason this is its own
/// append-only store.)
///
/// Persists to Application Support `pocketdj-play-history.json` (mirrors CollectionsStore /
/// PlayStatsStore durable-JSON: atomic save, decode-on-init, PDJ_USE_FIXTURE test seam).
@MainActor
@Observable
final class PlayHistoryStore {

    /// Which surface a play happened in. Raw values are the persisted tokens — never rename.
    ///
    /// ADDING a case is safe in both directions: an OLDER build meeting a newer token drops
    /// that one event (the `LenientEvent` per-element decode below), never the whole log.
    enum PlaySource: String, Codable, CaseIterable, Hashable {
        case browser, playlist, pocket, album, setlist, mix, artist
        /// Played by a GAME (Gem Collector, Music with Friends) rather than by a collection.
        /// Deliberately ONE case for all games — the game's own name rides in `contextName`,
        /// so a new game needs no new token and no migration of already-written history.
        case game

        /// Human label for the timeline accessory ("in <label>").
        var label: String {
            switch self {
            case .browser:  return "Browser"
            case .playlist: return "Playlist"
            case .pocket:   return "Pocket"
            case .album:    return "Album"
            case .setlist:  return "Set list"
            case .mix:      return "Mix"
            case .artist:   return "Artist"
            case .game:     return "Game"
            }
        }

        /// SF Symbol for the timeline accessory.
        var symbol: String {
            switch self {
            case .browser:  return "list.bullet"
            case .playlist: return "music.note.list"
            case .pocket:   return "square.stack"
            case .album:    return "square.stack.fill"
            case .setlist:  return "music.note.list"
            case .mix:      return "slider.horizontal.3"
            case .artist:   return "music.mic"
            case .game:     return "gamecontroller"
            }
        }
    }

    /// One play. `contextName` is what the user recognizes ("Friday Night Mix", "Roadtrip"),
    /// resolved at record time from the live set/mix — a snapshot so history stays readable
    /// even after the set is renamed or deleted. `title`/`artist` are snapshotted for the same
    /// reason (a played song can later leave the catalog).
    struct PlayEvent: Codable, Identifiable, Equatable, Hashable {
        var id: UUID
        var songId: String
        /// Epoch ms of the play.
        var playedAt: Double
        var source: PlaySource
        /// The set/mix collection id this played in (nil for Browser singles).
        var contextId: String?
        /// The set/mix display name this played in (nil for Browser singles).
        var contextName: String?
        var title: String?
        var artist: String?
        /// The `installId` of the device that ORIGINATED this play, stamped at record time.
        /// ADDITIVE-OPTIONAL (older/peer events have none → nil, read as "this device").
        ///
        /// Load-bearing for two things once the log is UNIONed across devices: History can say
        /// where a play happened, and `rebuildIndexes` can keep the 30-second re-count window
        /// LOCAL — a play that arrived from another device must never suppress a genuine play here.
        var originInstallId: String?
        /// True when this playback was ADVANCED AWAY FROM with less than half the song played
        /// (the SkipTracker verdict). ADDITIVE-OPTIONAL, no schema bump (precedent:
        /// `originInstallId`): older/peer documents decode to nil, which reads as "not skipped".
        /// Stamped by `markSkipped(eventId:)` after the fact — the event is appended at track
        /// START (the live History row) and only later classified.
        var wasSkipped: Bool? = nil
        /// High-water played fraction (0…1) of this playback, MAX-merged (never decreases). nil =
        /// unknown. ADDITIVE-OPTIONAL like `wasSkipped`; written by `noteListened(eventId:fraction:)`
        /// (SkipTracker for set playback, `MixPlayOutcomeBridge` for the Mix decks).
        var listenedFraction: Double? = nil
        /// Local UTC offset in minutes at play time (`TimeZone.current.secondsFromGMT(for:)/60`),
        /// stamped by `record()`. Listening pockets bucket plays by LOCAL time of day, and the
        /// device's zone at upload time is wrong for a play made before a trip across zones.
        var tzOffsetMin: Int? = nil
        /// Settled location context (see ListeningContext.swift) — opaque place/trip ids only.
        /// nil = not (yet) resolved / not applicable. WRITE-ONCE: `stampContexts` fills it only
        /// while nil, and only for this install's own plays.
        var listeningContext: ListeningContextTag? = nil
        /// True when a CarPlay scene was connected at record time (iOS); nil elsewhere / unknown.
        var carPlay: Bool? = nil
        /// The pocket / playlist / setlist the run STARTED FROM, when `contextId` is only the
        /// reserved Now Playing queue (`set_now_playing`) — the sequencer's captured origin.
        /// ADDITIVE-OPTIONAL like `carPlay` (older/peer events decode to nil). Feeds the pockets
        /// upload's `contextId` (pockets × collections); History keeps grouping by `contextId`.
        var originCollectionId: String? = nil
        /// Dominant CoreMotion activity over this play's audible window — "running" | "walking" |
        /// "cycling" | "automotive" | "stationary" — settled WRITE-ONCE by `stampMotion` (own
        /// install only, like `listeningContext`). The raw token is stored; the Pocket Wheel MODE
        /// is derived at aggregation time so the mapping can change without a migration. nil =
        /// unknown / not opted in / not yet settled. ADDITIVE-OPTIONAL (the `carPlay` precedent).
        var motion: String? = nil
        /// Set only for plays started by a Pocket Wheel run (`PocketRunTag`). ADDITIVE-OPTIONAL.
        /// `source` stays `.pocket` for these plays on purpose: a new `PlaySource` case would make
        /// older builds DROP the event (`LenientEvent`) and then push a log without it.
        var pocketRun: PocketRunTag? = nil
        /// DJ Mode left this play after the singing ended (np-dj-vibe §5.4). A play, not a skip.
        /// ADDITIVE-OPTIONAL.
        var djCut: Bool? = nil

        /// What happened to this playback, DERIVED (never stored) so a future outcome token can
        /// never make an event fail to decode: the skip flag wins, then the played fraction.
        enum PlayOutcome: String { case completed, skipped, partial, unknown }
        var outcome: PlayOutcome {
            if wasSkipped == true { return .skipped }
            guard let f = listenedFraction else { return .unknown }
            return f >= 0.5 ? .completed : .partial
        }

        enum CodingKeys: String, CodingKey {
            case id, songId, playedAt, source, contextId, contextName, title, artist
            case originInstallId, wasSkipped, listenedFraction, tzOffsetMin, listeningContext, carPlay
            case originCollectionId, motion, pocketRun, djCut
        }
    }

    /// The persisted, versioned document.
    struct Document: Codable {
        var schemaVersion: Int = playHistorySchemaVersion
        /// Stable identity of THIS install — the merge attribution key (see class doc).
        var installId: String
        var events: [PlayEvent] = []

        init(schemaVersion: Int = playHistorySchemaVersion, installId: String, events: [PlayEvent] = []) {
            self.schemaVersion = schemaVersion; self.installId = installId; self.events = events
        }

        enum CodingKeys: String, CodingKey { case schemaVersion, installId, events }

        /// LENIENT per-element decode, copied from `CollectionActivityStore`. Without it a single
        /// event carrying an unknown `PlaySource` raw value — written by a NEWER build and synced
        /// down to an older one — throws, the caller's `try?` yields nil, the log reads as EMPTY,
        /// and the next `record()` SAVES and PUSHES that empty log, destroying the real history on
        /// every device. Dropping the one unreadable event keeps everything this build understands.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? playHistorySchemaVersion
            installId = (try? c.decode(String.self, forKey: .installId)) ?? UUID().uuidString
            events = ((try? c.decode([LenientEvent].self, forKey: .events)) ?? []).compactMap(\.event)
        }
    }

    /// Per-element tolerant wrapper: yields nil instead of throwing, so one bad row can't take the
    /// whole log with it.
    private struct LenientEvent: Decodable {
        let event: PlayEvent?
        init(from decoder: Decoder) throws { event = try? PlayEvent(from: decoder) }
    }

    /// The append-only log, oldest → newest (insertion order == chronological for live plays).
    private(set) var events: [PlayEvent] = []
    /// Stable id of this install (for a future cross-profile merge).
    private(set) var installId: String
    /// Monotonic, bumped on every real mutation — the History view keys its recompute on this so
    /// a new play refreshes the timeline even when `events.count` is pinned at the cap.
    private(set) var revision = 0

    /// Fired for every play that is actually RECORDED — never for one the 30 s re-count window
    /// collapsed. This is the single choke point every play surface (rips, coordinator, Mix)
    /// already funnels through, which is why the release feed hangs off it instead of off the
    /// three separate call sites in `PocketDJApp`.
    ///
    /// Keep handlers CHEAP and non-blocking: this runs inline with starting a song.
    @ObservationIgnored var onRecord: ((PlayEvent) -> Void)?
    /// Fired when a play was COLLAPSED by the 30 s re-count window into an event already in the
    /// log — the same listen, one timeline row, but the live playback has moved onto that row:
    /// the SkipTracker re-arms on it so History's "playing now" indicator follows the audio
    /// instead of staying stuck on whatever recorded last. Payload: the existing LOCAL event
    /// the play collapsed into. Same cheapness contract as `onRecord`.
    @ObservationIgnored var onResume: ((PlayEvent) -> Void)?
    /// "Is a CarPlay scene connected right now?" — read once per `record()` and stamped onto the
    /// event (`PlayEvent.carPlay`). Wired in `PocketDJApp` on iOS only; nil ⇒ the field stays nil.
    @ObservationIgnored var carPlayProbe: (() -> Bool)?

    @ObservationIgnored private let fileURL: URL
    /// The on-disk document CloudSyncService syncs (registration reads the SAME URL the
    /// store was constructed with — never re-derives it, so fixture seams stay intact).
    var syncFileURL: URL { fileURL }
    /// O(1) dedupe + last-played reads: songId → most-recent playedAt. Rebuilt from `events`.
    @ObservationIgnored private var lastPlayedIndex: [String: Double] = [:]
    /// songId → number of events (History's group-by-song count). Rebuilt from `events`.
    @ObservationIgnored private var countIndex: [String: Int] = [:]
    /// songId → most-recent `playedAt` ACROSS EVERY DEVICE. Distinct from `lastPlayedIndex`, which
    /// is deliberately local-only (it drives the 30 s re-count window). This one answers "when was
    /// this song last listened to, anywhere", which is what the storage prune wants.
    @ObservationIgnored private var lastPlayedAnyDeviceIndex: [String: Double] = [:]

    /// Repeated plays of the SAME song inside this window collapse to one event (a seek /
    /// restart, or the burned-play double-hook where rips + coordinator both fire, isn't a
    /// second listen). Matches PlayStatsStore.recountWindowMs so the two stores agree.
    nonisolated static let recountWindowMs: Double = 30_000

    /// The log is append-only and would otherwise grow without bound (unlike the aggregate
    /// stats, which are bounded by song count). Cap it and drop the oldest events past the cap.
    nonisolated static let maxEvents = 20_000

    init(fileURL: URL = PlayHistoryStore.defaultURL()) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let doc = try? JSONDecoder().decode(Document.self, from: data) {
            events = doc.events
            installId = doc.installId
        } else {
            installId = UUID().uuidString
        }
        rebuildIndexes()
    }

    nonisolated static func defaultURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-play-history.json")
    }

    /// Under UI tests use an isolated, freshly-cleared file (deterministic, never touches the
    /// user's real history). Mirrors PlayStatsStore.launchURL / CollectionsStore.launchURL.
    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-play-history.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    /// Context describing WHERE a play happened, resolved at the hook site.
    struct PlayContext {
        var source: PlaySource
        var contextId: String?
        var contextName: String?
        /// The collection the run started from (see `PlayEvent.originCollectionId`).
        var originCollectionId: String? = nil
        /// Set for a Pocket Wheel run row (`PlayEvent.pocketRun`).
        var pocketRun: PocketRunTag? = nil

        static let browser = PlayContext(source: .browser, contextId: nil, contextName: nil)
    }

    /// Record a play. `at` is injectable for tests; callers use the default (now).
    /// Returns the appended event, or nil if it was deduped / ignored.
    @discardableResult
    func record(songId: String, title: String? = nil, artist: String? = nil,
                context: PlayContext,
                at nowMs: Double = Date().timeIntervalSince1970 * 1000) -> PlayEvent? {
        guard !songId.isEmpty else { return nil }
        // Collapse the double-hook / seek-restart re-notes: if this song was JUST played (this
        // play lands within the window AT OR AFTER the last one), it's the same listen — add
        // nothing (one timeline row). An OLDER timestamp (nowMs < last, e.g. an out-of-order or
        // clock-skewed play) is a genuinely distinct play and IS recorded — `nowMs >= last`
        // guards that so a negative delta never reads as "within the window".
        if let last = lastPlayedIndex[songId], nowMs >= last, nowMs - last < Self.recountWindowMs {
            // Collapsed, but the audio really did move onto this song — hand the surviving row
            // to `onResume` so the live-playback tracking follows it. LOCAL events only (the
            // tail search mirrors `lastPlayedIndex`'s locality): a peer's newer row for the
            // same song must not become this device's "playing now".
            if let i = events.lastIndex(where: { $0.songId == songId
                    && ($0.originInstallId == nil || $0.originInstallId == installId) }) {
                onResume?(events[i])
            }
            return nil
        }
        let playedAtDate = Date(timeIntervalSince1970: nowMs / 1000)
        var event = PlayEvent(id: UUID(), songId: songId, playedAt: nowMs,
                              source: context.source, contextId: context.contextId,
                              contextName: context.contextName, title: title, artist: artist,
                              originInstallId: installId,
                              tzOffsetMin: TimeZone.current.secondsFromGMT(for: playedAtDate) / 60,
                              carPlay: carPlayProbe?(),
                              originCollectionId: context.originCollectionId)
        event.pocketRun = context.pocketRun
        events.append(event)
        lastPlayedIndex[songId] = max(lastPlayedIndex[songId] ?? 0, nowMs)
        countIndex[songId, default: 0] += 1
        if events.count > Self.maxEvents { trimToCap() }
        revision &+= 1
        save()
        onRecord?(event)
        return event
    }

    /// Mark an already-recorded event as a SKIP (advanced away from under 50% played) — the
    /// update-on-end half of the live-row lifecycle (`record` appended it at track start).
    /// In-place edit + revision bump + save; deliberately NO `onRecord` fire (it is not a new
    /// play — firing would re-trigger the release feed). Unknown id / already-true = no-op, so
    /// a double classification can't dirty the file or re-render History for nothing.
    /// Searches from the tail: the live event is always at/near the end of the log.
    func markSkipped(eventId: UUID) {
        guard let i = events.lastIndex(where: { $0.id == eventId }),
              events[i].wasSkipped != true else { return }
        events[i].wasSkipped = true
        revision &+= 1
        save()
    }

    /// DJ Mode is leaving this playback early. Same contract as `markSkipped`.
    func markDJCut(eventId: UUID) {
        guard let i = events.lastIndex(where: { $0.id == eventId }), events[i].djCut != true else { return }
        events[i].djCut = true
        revision &+= 1
        save()
    }

    /// Record how much of an already-recorded playback was heard — the "completed vs partial"
    /// half of the outcome (`markSkipped` is the other). Clamped to 0…1 and MAX-merged: a later,
    /// smaller report (a restart's fresh pass, a stale checkpoint) never lowers it. Changes under
    /// one percentage point are dropped so the ~1 Hz-fed reporters can't churn the file. Same
    /// contract as `markSkipped`: in-place edit + revision bump + save, NO `onRecord`.
    func noteListened(eventId: UUID, fraction: Double) {
        guard fraction.isFinite else { return }
        let f = min(1, max(0, fraction))
        guard let i = events.lastIndex(where: { $0.id == eventId }) else { return }
        if let old = events[i].listenedFraction, f < old + 0.01 { return }
        events[i].listenedFraction = f
        revision &+= 1
        save()
    }

    /// Fill in settled location contexts (the listening-pockets settle pass). WRITE-ONCE and
    /// LOCAL-ONLY: an event that already carries a context keeps it, and a peer's play is never
    /// tagged with where THIS device was. One save for the whole batch.
    func stampContexts(_ tags: [UUID: ListeningContextTag]) {
        guard !tags.isEmpty else { return }
        var changed = false
        for i in events.indices {
            guard events[i].listeningContext == nil, let tag = tags[events[i].id],
                  !isFromAnotherDevice(events[i]) else { continue }
            events[i].listeningContext = tag
            changed = true
        }
        guard changed else { return }
        revision &+= 1
        save()
    }

    /// Fill in settled MOTION tokens (the Pocket Wheel's running/walking settle pass). Same
    /// discipline as `stampContexts`: WRITE-ONCE (a settled token is never overwritten) and
    /// LOCAL-ONLY (a peer's play is never tagged with how THIS device was moving). One save.
    func stampMotion(_ tokens: [UUID: String]) {
        guard !tokens.isEmpty else { return }
        var changed = false
        for i in events.indices {
            guard events[i].motion == nil, let token = tokens[events[i].id], !token.isEmpty,
                  !isFromAnotherDevice(events[i]) else { continue }
            events[i].motion = token
            changed = true
        }
        guard changed else { return }
        revision &+= 1
        save()
    }

    /// Tag an already-recorded play as part of a Pocket Wheel run (write-once: a play belongs
    /// to at most one run). Local-only like the other stamps. Unknown id / already tagged = no-op.
    func stampPocketRun(eventId: UUID, tag: PocketRunTag) {
        guard let i = events.lastIndex(where: { $0.id == eventId }), events[i].pocketRun == nil,
              !isFromAnotherDevice(events[i]) else { return }
        events[i].pocketRun = tag
        revision &+= 1
        save()
    }

    /// The newest LOCAL event for `songId` (tail search) — the Mix bridge's fallback when a
    /// play was collapsed by the 30 s window and `record` returned nil.
    func lastLocalEvent(forSongId songId: String) -> PlayEvent? {
        events.last { $0.songId == songId && !isFromAnotherDevice($0) }
    }

    /// Recent plays projected for the For You ranking (`ZoneEngine`).
    ///
    /// Takes the TAIL of the log — the newest `limit` events — because the engine's recency decay
    /// makes anything older contribute a rounding error, and scanning the full capped log on
    /// every rebuild is wasted work. Events are appended in play order, so the tail IS the
    /// recent window; no sort is needed.
    ///
    /// This is the reason the ranking reads THIS store and not the library XML: "Play Date UTC"
    /// there keeps only the last play per track, which erases exactly the repeat listening that
    /// makes a zone a zone.
    ///
    /// ── WHY THE TAIL IS EXTENDED, NOT JUST TRUNCATED (load-bearing) ─────────────────────────
    /// `ZoneEngine` uses ONE constant for two jobs: `rediscoveryQuietDays` is both the window
    /// whose plays build the taste profile and the gate that admits a song to the rediscovery
    /// pool. That identity is what makes the two pools exactly complementary — but only if the
    /// profile actually SEES the whole window. A flat 2,000-event tail does not: for a heavy
    /// listener 2,000 plays can span well under 60 days, and a song played 45 days ago then falls
    /// outside the profile while still being inside the "played recently" gate. It ends up in
    /// neither pool. (It is never MISLABELLED — the combined last-played guard catches it — it
    /// simply sits the queue out, which is a quieter kind of wrong.)
    ///
    /// So the tail is a FLOOR, not a ceiling: take the newest `limit` events, then keep walking
    /// back while the events are still inside the coverage window. The log is capped at
    /// `maxEvents` anyway, so the worst case is one linear pass over a bounded array, once per
    /// rebuild.
    func recentPlaysForZone(limit: Int = 2000,
                            coverageDays: Double = ZoneEngine.Tuning().rediscoveryQuietDays,
                            nowMs: Double = Date().timeIntervalSince1970 * 1000) -> [ZoneEngine.Play] {
        var start = max(0, events.count - limit)
        let cutoff = nowMs - coverageDays * 86_400_000
        // Events are appended in play order, so this walk stops at the first event older than the
        // window rather than scanning the whole log.
        while start > 0, events[start - 1].playedAt >= cutoff { start -= 1 }
        return events[start...].map { ZoneEngine.Play(songId: $0.songId, playedAtMs: $0.playedAt) }
    }

    /// Epoch ms of the last play of this song, or nil if never played.
    func lastPlayedAt(_ songId: String) -> Double? { lastPlayedIndex[songId] }
    /// Number of recorded plays of this song.
    func playCount(_ songId: String) -> Int { countIndex[songId] ?? 0 }

    /// Test/merge seam: replace the whole log (rebuilds indexes + persists).
    func replaceAll(_ newEvents: [PlayEvent]) {
        events = newEvents
        if events.count > Self.maxEvents { trimToCap() }
        rebuildIndexes()
        revision &+= 1
        save()
    }

    /// UI-test / demo seam: when `PDJ_SEED_HISTORY` is set and the log is empty, seed a handful
    /// of varied plays (distinct sources + set names, spread over the last week) so History
    /// renders populated deterministically. Self-contained (title/artist snapshots render even
    /// before the catalog loads) and bypasses the re-count window (distinct times). No-op outside
    /// the seam / when the log already has events.
    func seedDemoIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard env["PDJ_SEED_HISTORY"] != nil, events.isEmpty else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let hour = 60.0 * 60 * 1000
        // Large-set knob (PDJ_SEED_HISTORY_COUNT=N) for exercising incremental paging: N distinct
        // plays, each a distinct song + timestamp, cycling the source templates.
        if let raw = env["PDJ_SEED_HISTORY_COUNT"], let n = Int(raw), n > 0 {
            let templates: [(PlayContext, String)] = [
                (PlayContext(source: .mix, contextId: "d", contextName: "Friday Night Mix"), "Track"),
                (PlayContext(source: .playlist, contextId: "d", contextName: "Roadtrip"), "Song"),
                (PlayContext(source: .pocket, contextId: "d", contextName: "Warmup"), "Cut"),
                (PlayContext.browser, "Single"),
                (PlayContext(source: .setlist, contextId: "d", contextName: "Saturday Set"), "Number"),
            ]
            for i in 0..<n {
                let t = templates[i % templates.count]
                record(songId: "seed_\(i)", title: "\(t.1) \(i + 1)", artist: "Artist \(i % 20)",
                       context: t.0, at: now - Double(i + 1) * hour)
            }
            return
        }
        // FIXTURE variant (PDJ_SEED_HISTORY=fixture): plays of songs that exist in the bundled
        // fixture catalog, so a test can act on a History row against real catalog state —
        // add the selection to a playlist and see the playlist's song count move. The default
        // seed below deliberately uses ids the catalog does NOT know (it proves the snapshot
        // fallback renders), which no collection can resolve.
        if env["PDJ_SEED_HISTORY"] == "fixture" {
            let fixtures: [(id: String, title: String, artist: String, ago: Double)] = [
                ("sng_2", "Pulse", "Aria", 2 * hour),
                ("sng_3", "Drift", "Aria", 26 * hour),
                ("sng_4", "Swing Low", "Bento", 50 * hour),
            ]
            for f in fixtures {
                record(songId: f.id, title: f.title, artist: f.artist,
                       context: PlayContext(source: .playlist, contextId: "d", contextName: "Roadtrip"),
                       at: now - f.ago)
            }
            return
        }
        let demos: [(id: String, title: String, artist: String, ctx: PlayContext, ago: Double)] = [
            ("seed_1", "Midnight City", "M83", PlayContext(source: .mix, contextId: "d", contextName: "Friday Night Mix"), 2 * hour),
            ("seed_2", "Roygbiv", "Boards of Canada", PlayContext(source: .playlist, contextId: "d", contextName: "Roadtrip"), 26 * hour),
            ("seed_3", "Teardrop", "Massive Attack", PlayContext(source: .pocket, contextId: "d", contextName: "Warmup"), 50 * hour),
            ("seed_1", "Midnight City", "M83", PlayContext.browser, 74 * hour),
            ("seed_4", "Xtal", "Aphex Twin", PlayContext(source: .setlist, contextId: "d", contextName: "Saturday Set"), 100 * hour),
        ]
        for d in demos {
            record(songId: d.id, title: d.title, artist: d.artist, context: d.ctx, at: now - d.ago)
        }
    }

    /// Wipe the log (Settings ▸ Storage "clear history"). Keeps the install identity.
    func clear() {
        events = []
        rebuildIndexes()
        revision &+= 1
        save()
    }

    // MARK: - Internals

    private func trimToCap() {
        let overflow = events.count - Self.maxEvents
        if overflow > 0 {
            events.removeFirst(overflow)
            rebuildIndexes()
        }
    }

    /// Did this play happen on a DIFFERENT device? A nil origin is a legacy event from before
    /// attribution existed — this device's own, so it reads as local.
    func isFromAnotherDevice(_ e: PlayEvent) -> Bool {
        guard let origin = e.originInstallId else { return false }
        return origin != installId
    }

    private func rebuildIndexes() {
        var last: [String: Double] = [:]
        var counts: [String: Int] = [:]
        var lastAnywhere: [String: Double] = [:]
        for e in events {
            // COUNTS span every device — that is the point of a merged history.
            counts[e.songId, default: 0] += 1
            lastAnywhere[e.songId] = max(lastAnywhere[e.songId] ?? 0, e.playedAt)
            // The RE-COUNT WINDOW does not. `lastPlayedIndex` exists solely to collapse this
            // device's double-hook/seek re-notes within 30 s; folding a peer's play into it would
            // let a play on the Mac silently swallow a real play here seconds later. A nil origin
            // is a legacy event from before attribution — this device's own, so it counts.
            guard e.originInstallId == nil || e.originInstallId == installId else { continue }
            last[e.songId] = max(last[e.songId] ?? 0, e.playedAt)
        }
        lastPlayedIndex = last
        countIndex = counts
        lastPlayedAnyDeviceIndex = lastAnywhere
    }

    /// When this song was last played on ANY device, or nil if never. O(1).
    ///
    /// The storage prune evicts least-recently-PLAYED downloads, and Levi's call is that a play on
    /// another device counts: a track you listen to constantly on the Mac should not be first out
    /// of the phone's cache just because the phone wasn't the one playing it.
    func lastPlayedAtAnyDevice(_ songId: String) -> Double? { lastPlayedAnyDeviceIndex[songId] }

    private func save() {
        let doc = Document(installId: installId, events: events)
        if let data = try? JSONEncoder().encode(doc) { try? data.write(to: fileURL, options: .atomic) }
    }

    /// UNION the on-disk document into the live log after CloudSyncService pulled a peer's copy.
    ///
    /// THIS USED TO BE A WHOLESALE REPLACE, and that is why history never worked across devices:
    /// the sync is whole-document last-writer-wins, so plays made on the Mac simply OVERWROTE the
    /// plays made on the phone. Union-by-event-id keeps both (idempotent — the same document
    /// applied twice changes nothing), which is exactly what `CollectionActivityStore` already
    /// does for the activity log.
    ///
    /// It also no longer adopts the pulled document's `installId`: this install continues to exist
    /// and is now merging peers IN, so its own identity must survive — otherwise its future plays
    /// would be attributed to whichever device it last pulled from.
    ///
    /// THE SAVE IS CONDITIONAL, for the reason Stage 3 established the hard way: `save()`
    /// re-encodes with THIS install's id, so its bytes always differ from the pulled payload. An
    /// unconditional save would leave the file dirty after EVERY pull, and since the sync compares
    /// mtimes and never content, two devices would push the whole log back and forth forever.
    @discardableResult
    func reloadFromDisk() -> Bool {
        guard let data = try? Data(contentsOf: fileURL),
              let doc = try? JSONDecoder().decode(Document.self, from: data) else { return false }
        var byId = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var addedFromDisk = 0
        var absorbedPeerFields = false
        for e in doc.events {
            guard let mine = byId[e.id] else { byId[e.id] = e; addedFromDisk += 1; continue }
            // Shared row: keep OUR copy, but OR the skip flag in — the verdict is monotone
            // (false→true only, `markSkipped` never clears it), so the union converges instead
            // of ping-ponging, and the device that classified the play doesn't lose to one
            // that merely synced it.
            if e.wasSkipped == true, mine.wasSkipped != true {
                byId[e.id]?.wasSkipped = true
                absorbedPeerFields = true
            }
            if e.djCut == true, mine.djCut != true {
                byId[e.id]?.djCut = true
                absorbedPeerFields = true
            }
            // The outcome fields converge the same way: fraction is MAX-merged, the rest are
            // first-writer-wins (ours if set, else theirs). Each rule is monotone, so two devices
            // applying each other's docs reach the same row instead of trading values forever.
            if let theirs = e.listenedFraction, theirs > (mine.listenedFraction ?? -1) {
                byId[e.id]?.listenedFraction = theirs
                absorbedPeerFields = true
            }
            if mine.listeningContext == nil, let ctx = e.listeningContext {
                byId[e.id]?.listeningContext = ctx
                absorbedPeerFields = true
            }
            if mine.tzOffsetMin == nil, let tz = e.tzOffsetMin {
                byId[e.id]?.tzOffsetMin = tz
                absorbedPeerFields = true
            }
            if mine.carPlay == nil, let cp = e.carPlay {
                byId[e.id]?.carPlay = cp
                absorbedPeerFields = true
            }
            if mine.motion == nil, let m = e.motion {
                byId[e.id]?.motion = m
                absorbedPeerFields = true
            }
            if mine.pocketRun == nil, let r = e.pocketRun {
                byId[e.id]?.pocketRun = r
                absorbedPeerFields = true
            }
        }
        // A superset worth publishing exists if WE hold ROWS the pulled document lacks — or
        // per-row SKIP FLAGS it lacks. The flag check closes the relaunch hole: a peer doc
        // with identical row COUNT but no flags used to skip the save, leaving flagless bytes
        // on disk for the next launch to decode (the flags silently evaporated). The outcome
        // fields (fraction / context / tz / CarPlay) have the identical hole, so they ride the
        // same check: any row where ours carries something the doc's copy lacks.
        let docById = Dictionary(doc.events.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let weHoldFlagsTheDocLacks = byId.values.contains { mine in
            guard let theirs = docById[mine.id] else { return false }   // a row-level gap, counted below
            return Self.holdsFieldsMissing(from: theirs, mine: mine)
        }
        let weHoldRowsTheDocLacks = byId.count > doc.events.count
        events = byId.values.sorted { $0.playedAt < $1.playedAt }
        if events.count > Self.maxEvents { trimToCap() }
        rebuildIndexes()
        if addedFromDisk > 0 || absorbedPeerFields || weHoldRowsTheDocLacks || weHoldFlagsTheDocLacks {
            revision &+= 1
        }
        guard weHoldRowsTheDocLacks || weHoldFlagsTheDocLacks else { return false }
        save()
        return true
    }

    /// Does `mine` carry a per-row field the document's copy of the same event lacks? Mirrors the
    /// merge rules above exactly — anything a merge would ADD to `theirs` is "lacking".
    private static func holdsFieldsMissing(from theirs: PlayEvent, mine: PlayEvent) -> Bool {
        if mine.wasSkipped == true, theirs.wasSkipped != true { return true }
        if mine.djCut == true, theirs.djCut != true { return true }
        if let f = mine.listenedFraction, f > (theirs.listenedFraction ?? -1) { return true }
        if mine.listeningContext != nil, theirs.listeningContext == nil { return true }
        if mine.tzOffsetMin != nil, theirs.tzOffsetMin == nil { return true }
        if mine.carPlay != nil, theirs.carPlay == nil { return true }
        if mine.motion != nil, theirs.motion == nil { return true }
        if mine.pocketRun != nil, theirs.pocketRun == nil { return true }
        return false
    }
}

extension PlayHistoryStore.PlayEvent {
    /// The pre-pockets fields decode exactly as the synthesized decoder did (a malformed one
    /// still drops this ONE event via `LenientEvent`). The outcome fields added for listening
    /// pockets decode with `try?`: a value a newer build shapes differently — or garbage — reads
    /// as nil instead of throwing the whole play out of history. Lives in an extension so the
    /// memberwise initializer survives.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        songId = try c.decode(String.self, forKey: .songId)
        playedAt = try c.decode(Double.self, forKey: .playedAt)
        source = try c.decode(PlayHistoryStore.PlaySource.self, forKey: .source)
        contextId = try c.decodeIfPresent(String.self, forKey: .contextId)
        contextName = try c.decodeIfPresent(String.self, forKey: .contextName)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        artist = try c.decodeIfPresent(String.self, forKey: .artist)
        originInstallId = try c.decodeIfPresent(String.self, forKey: .originInstallId)
        wasSkipped = try c.decodeIfPresent(Bool.self, forKey: .wasSkipped)
        listenedFraction = (try? c.decodeIfPresent(Double.self, forKey: .listenedFraction)) ?? nil
        tzOffsetMin = (try? c.decodeIfPresent(Int.self, forKey: .tzOffsetMin)) ?? nil
        listeningContext = (try? c.decodeIfPresent(ListeningContextTag.self, forKey: .listeningContext)) ?? nil
        carPlay = (try? c.decodeIfPresent(Bool.self, forKey: .carPlay)) ?? nil
        originCollectionId = (try? c.decodeIfPresent(String.self, forKey: .originCollectionId)) ?? nil
        motion = (try? c.decodeIfPresent(String.self, forKey: .motion)) ?? nil
        pocketRun = (try? c.decodeIfPresent(PocketRunTag.self, forKey: .pocketRun)) ?? nil
        djCut = (try? c.decodeIfPresent(Bool.self, forKey: .djCut)) ?? nil
    }
}

let playHistorySchemaVersion = 1
