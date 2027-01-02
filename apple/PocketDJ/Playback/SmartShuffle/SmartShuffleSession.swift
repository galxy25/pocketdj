import Foundation

/// The LISTENING SESSION a smart shuffle learns inside: a bag of decayed skip / listen / like
/// events that shape the not-yet-played tail, which ends (signals reset) when the listener is at
/// a different known place or after `idleResetMs` with no music. Pure value types + a pure
/// signals core — the clock and the place are always passed in (injectable, testable).
struct SmartShuffleSession: Codable, Equatable, Sendable {
    struct Event: Codable, Equatable, Sendable {
        var songId: String
        var atMs: Double
        /// Signed: negative = skip / dislike, positive = full listen / like.
        var strength: Double
        var artistKeys: [String]
        var albumId: String?
        var genre: String?
        var bpm: Double?
        var camelot: String?
        var sentiment: [String]
        /// SkipTracker's verdict: a real skip (a 👎 is negative too, but is not one).
        var skipped: Bool? = nil
    }

    var id: String
    var startedAtMs: Double
    var lastActiveAtMs: Double
    var placeId: String?
    var seed: UInt64
    var events: [Event] = []   // capped at `SmartShuffleSignals.maxEvents`
}

enum SmartShuffleSignals {
    static let maxEvents = 200

    struct Config: Sendable, Equatable {
        /// Below this played fraction a skip is a FAST skip (strongest negative).
        var fastSkipFraction = 0.15
        /// Below this fraction an advance-away is a skip (SkipTracker's rule, strict `<`).
        var skipFraction = 0.5
        /// At or above this fraction a track counts as listened through.
        var completeFraction = 0.9
        var fastSkip = -1.0
        var skip = -0.6
        var partial = 0.0
        var complete = 0.5
        var like = 1.0
        var dislike = -1.0
        /// An event's weight halves every `halfLifeMs`.
        var halfLifeMs = 30.0 * 60_000
        /// No music for this long ends the listening session.
        var idleResetMs = 30.0 * 60_000
        /// Similarity floor: below it a song is "unrelated" to an event (0 pull).
        var minSim = 0.5
    }

    enum Reset: Equatable, Sendable { case idle, newPlace, newProfile }

    /// The signed strength of one playback outcome (the explicit, testable threshold).
    static func strength(skipped: Bool, fraction: Double, _ c: Config = Config()) -> Double {
        let f = fraction.isFinite ? min(1, max(0, fraction)) : 0
        if f < c.fastSkipFraction { return c.fastSkip }
        if skipped || f < c.skipFraction { return c.skip }
        if f >= c.completeFraction { return c.complete }
        return c.partial
    }

    /// Has the session ended? `.idle` at `idleResetMs` of silence; `.newPlace` only when BOTH
    /// place ids are known and differ — a nil place (location off / unknown) or a trip never
    /// resets. (A nil session place adopting the first known one is `adopting`'s job.)
    static func expiry(_ s: SmartShuffleSession, nowMs: Double, placeId: String?,
                       _ c: Config = Config()) -> Reset? {
        if nowMs - s.lastActiveAtMs >= c.idleResetMs { return .idle }
        if let a = s.placeId, let b = placeId, a != b { return .newPlace }
        return nil
    }

    /// The session with a first-known place adopted (nil stays nil; a known place is never replaced here).
    static func adopting(_ s: SmartShuffleSession, placeId: String?) -> SmartShuffleSession {
        guard s.placeId == nil, let placeId else { return s }
        var n = s
        n.placeId = placeId
        return n
    }

    /// Pull of the session on `t`, in -1…1: Σ strength · 0.5^(age/halfLife) · sim, clamped.
    static func affinity(_ t: SmartShuffle.Track, _ s: SmartShuffleSession, nowMs: Double,
                         _ c: Config = Config()) -> Double {
        guard !s.events.isEmpty else { return 0 }
        var sum = 0.0
        for e in s.events {
            let age = max(0, nowMs - e.atMs)
            let decay = pow(0.5, age / c.halfLifeMs)
            let w = e.strength * decay
            if abs(w) < 1e-4 { continue }
            let sim = similarity(t, e, c)
            if sim > 0 { sum += w * sim }
        }
        return min(1, max(-1, sum))
    }

    /// 1 for a shared artist key, 0.8 for the same album, else the mean of the known parts
    /// (genre, tempo, key, sentiment — `PocketRunPlanner.musicalSim`'s shape), rescaled so the
    /// `minSim` floor maps to 0 and a perfect match to 1.
    static func similarity(_ t: SmartShuffle.Track, _ e: SmartShuffleSession.Event, _ c: Config) -> Double {
        if !t.artistKeys.isEmpty, !e.artistKeys.isEmpty, !Set(t.artistKeys).isDisjoint(with: e.artistKeys) { return 1 }
        if let a = t.albumId, let b = e.albumId, a == b { return 0.8 }
        var parts: [Double] = []
        if let a = t.genre, let b = e.genre { parts.append(a == b ? 1 : 0) }
        if let a = InThePocketScorer.foldBpm(t.bpm), let b = InThePocketScorer.foldBpm(e.bpm) {
            parts.append(exp(-abs(a - b) / 10))
        }
        if let a = t.camelot, let b = e.camelot { parts.append(SimilarityFamilies.camelotRelatedness(a, b)) }
        if !t.sentiment.isEmpty, !e.sentiment.isEmpty {
            parts.append(1 - Harmonics.sentimentDistance(t.sentiment, e.sentiment))
        }
        guard !parts.isEmpty else { return 0 }
        let m = parts.reduce(0, +) / Double(parts.count)
        guard m > c.minSim else { return 0 }
        return (m - c.minSim) / max(1e-9, 1 - c.minSim)
    }

    /// The session with `e` appended (capped, oldest dropped) and the activity clock advanced.
    static func recording(_ s: SmartShuffleSession, _ e: SmartShuffleSession.Event) -> SmartShuffleSession {
        var n = s
        n.events.append(e)
        if n.events.count > maxEvents { n.events.removeFirst(n.events.count - maxEvents) }
        n.lastActiveAtMs = max(n.lastActiveAtMs, e.atMs)
        return n
    }

    /// The session's activity clock advanced (music is playing) — never backwards.
    static func touching(_ s: SmartShuffleSession, nowMs: Double) -> SmartShuffleSession {
        guard nowMs > s.lastActiveAtMs else { return s }
        var n = s
        n.lastActiveAtMs = nowMs
        return n
    }
}
