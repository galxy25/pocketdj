import Foundation
import Observation

/// Everything the smart-shuffle input builder reads off the catalog, as ONE plain value taken on
/// the main actor and then read from a detached task (a 26k-row queue never builds on main).
struct SmartShuffleFacts: Sendable {
    var songs: [String: IndexSong] = [:]
    var albums: [String: IndexAlbum] = [:]
    var timbre: [String: SimilarityFamilies.TimbreVector] = [:]
    var lastPlayedMs: [String: Double] = [:]
    /// Songs played in THIS app (small); the effective last-played is the later of the two maps.
    var lastPlayedLocalMs: [String: Double] = [:]
    var plays: [String: Int] = [:]
    var skips: [String: Int] = [:]
    var availability = CollectorsPuzzleEngine.AudioAvailability()

    /// The `SmartShuffle.Track` for a queue row (features degrade to nil/empty when unknown).
    func track(uid: UUID = UUID(), songId: String, isRec: Bool = false, fixed: Bool = false) -> SmartShuffle.Track {
        let base = SongVariant.baseId(songId)
        var t = SmartShuffle.Track(uid: uid, songId: base, isRec: isRec, fixed: fixed)
        switch (lastPlayedMs[base], lastPlayedLocalMs[base]) {
        case let (a?, b?): t.lastPlayedMs = max(a, b)
        case let (a?, nil): t.lastPlayedMs = a
        case let (nil, b?): t.lastPlayedMs = b
        case (nil, nil): t.lastPlayedMs = nil
        }
        t.plays = plays[base] ?? 0
        t.skips = skips[base] ?? 0
        t.timbre = timbre[base]
        guard let s = songs[base] else { return t }
        let keys = RecVersionIdentity.creditArtistKeys(s.artist)
        t.artistKeys = keys.isEmpty ? [s.artist.lowercased()] : keys
        t.albumId = s.albumId
        t.bpm = s.bpm.flatMap { $0 > 0 ? $0 : nil }
        t.camelot = s.camelot
        t.year = s.year
        t.sentiment = s.sentimentKeywords ?? []
        if let aid = s.albumId {
            let cat = Genre.category(albums[aid]?.genre)
            t.genre = cat == Genre.other ? nil : cat.lowercased()
        }
        return t
    }

    /// May the listener actually hear `id` right now (rip, burn, or a streamable Apple Music id)?
    func isPlayable(_ id: String) -> Bool {
        guard let s = songs[id] else { return false }
        if availability.ripManifest[id] != nil || availability.burnedIds.contains(id) { return true }
        return availability.canStreamAppleMusic && s.appleMusicId != nil
    }
}

/// The play-history maps a plan reads, built so a plan never pays a ~56k-entry dictionary build on
/// the main actor: the Apple Music baseline's last-played map (the big one) is memoized on the
/// BASELINE's own revision (it moves only on an Apple Music capture, not on every play), the local
/// last-played / skip maps are small (songs played in this app) and ride separately, and play
/// counts come from `PlayCountService.snapshot()` (already memoized per revision for the badges).
@MainActor
final class SmartPlayFactsMemo {
    private var baselineRevision: Int?
    private var baselineLastPlayed: [String: Double] = [:]
    /// How many times the baseline map was actually rebuilt (tests).
    private(set) var baselineRebuilds = 0

    func fill(_ facts: inout SmartShuffleFacts, from pc: PlayCountService) {
        if baselineRevision != pc.baseline.revision {
            baselineLastPlayed = pc.baseline.lastPlayedSnapshot()
            baselineRevision = pc.baseline.revision
            baselineRebuilds += 1
        }
        facts.lastPlayedMs = baselineLastPlayed
        facts.lastPlayedLocalMs = pc.localLastPlayedSnapshot()
        facts.plays = pc.snapshot()
        facts.skips = pc.skipCounts()
    }
}

/// The app-scoped owner of the LISTENING SESSION (outlives every run — `SetlistPlayer.stop()`
/// clears the durable snapshot, so the session can't live there) and the builder of
/// `SmartShuffle.Input`. All time and place reads go through injected seams so the whole
/// lifecycle is testable without a clock or a GPS.
@MainActor
@Observable
final class SmartShuffleController {
    /// Epoch ms (injectable).
    @ObservationIgnored var clock: () -> Double = { Date().timeIntervalSince1970 * 1000 }
    /// The id of the known place the listener is at right now, nil when unknown / off / on a trip.
    @ObservationIgnored var place: () -> String? = { nil }
    /// The active profile's id: another profile starts a new session.
    @ObservationIgnored var profile: () -> String = { "" }
    @ObservationIgnored private var sessionProfile: String?
    /// One song's features, synchronously (events carry a snapshot of them). nil ⇒ unknown song.
    @ObservationIgnored var trackLookup: ((String) -> SmartShuffle.Track?)?
    /// The catalog / history snapshot the input builder reads.
    @ObservationIgnored var factsProvider: (@MainActor () async -> SmartShuffleFacts)?
    /// Recommendation candidate ids for a run's origin collection (best first), already filtered
    /// for the user's rejects and the collection's "recommendations on" switch — NOT yet for
    /// playability (that is applied here, off-main, against `SmartShuffleFacts`).
    @ObservationIgnored var recIdsProvider: ((_ originId: String?) -> [String])?
    /// Fired whenever the session changes (the player persists it with the durable snapshot).
    @ObservationIgnored var onSessionChanged: (() -> Void)?

    var signalsConfig = SmartShuffleSignals.Config()
    /// The live session (nil until the first activity / a restore).
    private(set) var session: SmartShuffleSession?
    /// Why the last session ended (tests / diagnostics).
    @ObservationIgnored private(set) var lastReset: SmartShuffleSignals.Reset?
    @ObservationIgnored private(set) var resetCount = 0

    // MARK: Session lifecycle

    /// Reset the session when it has expired (idle / new place), adopt a first-known place, and
    /// make sure one exists. Every entry point runs this first.
    @discardableResult
    func ensureSession() -> SmartShuffleSession {
        let now = clock()
        let pid = place()
        let who = profile()
        let switched = sessionProfile.map { $0 != who } ?? false
        sessionProfile = who
        if let s = session {
            if let why = switched ? SmartShuffleSignals.Reset.newProfile : SmartShuffleSignals.expiry(s, nowMs: now, placeId: pid, signalsConfig) {
                lastReset = why
                resetCount += 1
                session = Self.fresh(now: now, placeId: pid)
                onSessionChanged?()
            } else if s.placeId == nil, pid != nil {
                session = SmartShuffleSignals.adopting(s, placeId: pid)
            }
        } else {
            session = Self.fresh(now: now, placeId: pid)
        }
        return session!
    }

    private static func fresh(now: Double, placeId: String?) -> SmartShuffleSession {
        var g = SystemRandomNumberGenerator()
        return SmartShuffleSession(id: "sss_" + UUID().uuidString, startedAtMs: now, lastActiveAtMs: now,
                                   placeId: placeId, seed: g.next())
    }

    /// Adopt a restored session unless it is already over by the clock / place rules.
    func adopt(_ restored: SmartShuffleSession?) {
        guard let restored else { return }
        let now = clock()
        if SmartShuffleSignals.expiry(restored, nowMs: now, placeId: place(), signalsConfig) != nil { return }
        session = SmartShuffleSignals.adopting(restored, placeId: place())
        sessionProfile = profile()
    }

    /// Music is playing — keep the idle clock fresh. (~1 Hz; cheap and silent.)
    func touch() {
        guard let s = session else { return }
        let now = clock()
        guard now - s.lastActiveAtMs >= 1000 else { return }   // no churn: at most ~1 write / s
        // Music resuming after the idle window starts a NEW session (the place check is left to
        // the signal / plan entry points — a 1 Hz tick must not poll the location engine).
        if now - s.lastActiveAtMs >= signalsConfig.idleResetMs { _ = ensureSession(); return }
        session = SmartShuffleSignals.touching(s, nowMs: now)
    }

    // MARK: Signals

    /// A playback finished (natural end, or advanced away). `skipped` is SkipTracker's verdict.
    func noteOutcome(songId: String, fraction: Double, skipped: Bool) {
        let strength = SmartShuffleSignals.strength(skipped: skipped, fraction: fraction, signalsConfig)
        record(songId: songId, strength: strength, skipped: skipped)
    }

    func noteLike(songId: String) { record(songId: songId, strength: signalsConfig.like) }
    func noteDislike(songId: String) { record(songId: songId, strength: signalsConfig.dislike) }

    private func record(songId: String, strength: Double, skipped: Bool? = nil) {
        guard strength != 0 else { _ = ensureSession(); touch(); return }
        let s = ensureSession()
        let base = SongVariant.baseId(songId)
        let t = trackLookup?(base)
        let e = SmartShuffleSession.Event(
            songId: base, atMs: clock(), strength: strength, artistKeys: t?.artistKeys ?? [],
            albumId: t?.albumId, genre: t?.genre, bpm: t?.bpm, camelot: t?.camelot, sentiment: t?.sentiment ?? [], skipped: skipped)
        session = SmartShuffleSignals.recording(s, e)
        onSessionChanged?()
    }

    // MARK: Input

    /// A queue row as the builder needs it.
    struct Row: Sendable {
        var uid: UUID
        var songId: String
        var isRec = false
        var fixed = false
    }

    /// Build the pure input off the main actor from `context` (last played rows + current, oldest
    /// first) and `upcoming`. `allowRecs` turns the sprinkle candidates on (caller already
    /// checked the setting and the source kind); `salt` varies the jitter per run / wrap.
    /// `after` = the first rows past the window (read-only right context). `runSongIds` = every row
    /// of the run (played ones too): a recommendation never repeats one of them.
    func makeInput(context: [Row], upcoming: [Row], after: [Row] = [], allowRecs: Bool, originId: String?,
                   runSongIds: [String] = [], config: SmartShuffle.Config, salt: UInt64 = 0) async -> SmartShuffle.Input {
        let s = ensureSession()
        let now = clock()
        let facts = await factsProvider?() ?? SmartShuffleFacts()
        let recIds = allowRecs ? (recIdsProvider?(originId) ?? []) : []
        let signals: SmartShuffleSession? = s.events.isEmpty ? nil : s
        let seed = s.seed &+ salt
        return await Task.detached(priority: .userInitiated) {
            let ctx = context.map { facts.track(uid: $0.uid, songId: $0.songId, isRec: $0.isRec) }
            let up = upcoming.map { facts.track(uid: $0.uid, songId: $0.songId, isRec: $0.isRec, fixed: $0.fixed) }
            let aft = after.map { facts.track(uid: $0.uid, songId: $0.songId, isRec: $0.isRec) }
            var exclude = Set((context + upcoming + after).map { SongVariant.baseId($0.songId) })
            for id in runSongIds { exclude.insert(SongVariant.baseId(id)) }
            var recs: [SmartShuffle.Track] = []
            for id in recIds where !exclude.contains(id) && facts.isPlayable(id) {
                recs.append(facts.track(songId: id, isRec: true))
                if recs.count >= 120 { break }
            }
            return SmartShuffle.Input(context: ctx, upcoming: up, after: aft, recs: recs, signals: signals,
                                      config: config, nowMs: now, seed: seed)
        }.value
    }
}
