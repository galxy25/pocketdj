import Foundation

// MARK: - MusicSeed (the reusable model)

/// A small, serialisable "seed" of someone's musical identity: a representative, READY-TO-PLAY set
/// of their songs, drawn from what they play and keep, filtered for one context.
///
/// Today it is the STANDING SAFETY BUFFER of a playback session (Levi, 2026-12-15): ~10-15 songs
/// (30+ minutes) kept on the device; on any failure (an Apple Music refusal, a stalled resolve, a
/// watchdog trip) the set plays from it at once instead of hopping to another Apple-Music-only row
/// that is about to fail the same way. Field 2026-12-16 (ios-3712BFDE): MusicKit refused every play
/// for 20+ minutes; recovery only came when rips finished on the server.
///
/// It is deliberately decoupled from playback internals (ids + filters + provenance only) so a later
/// "musical garden" can share a seed that a friend plants to grow their own library. No sharing yet.
struct MusicSeed: Codable, Equatable {
    /// The picks, in play-preference order.
    var songIds: [String]
    /// Where it was grown from: the playback session and/or its collection (pocket / playlist).
    var sourceSessionId: String?
    var sourceCollectionId: String?
    var filters: Filters
    var createdAt: Date

    struct Filters: Codable, Equatable {
        /// The Black-only switch was in force (only verified Black-artist rows qualified).
        var blackOnly: Bool
        /// The edition policy in force ("clean-only" / "explicit-ok" / … — opaque here).
        var editionPolicy: String?
    }

    var isEmpty: Bool { songIds.isEmpty }
}

// MARK: - Selector

/// Picks a seed from a session: the songs the listener actually LOVES (play counts, recent plays,
/// favorites, library membership — the existing PlayStats / Favorites stores, no new tracking),
/// intersected with the session's eligibility (its gates: Black-only, edition policy), and ONLY
/// songs that are ready without Apple Music (burned on the device, or ripped on the server).
/// Pure — the sequencer supplies the candidates.
struct MusicSeedSelector {
    static var minCount = 10
    static var maxCount = 15
    static var targetMinutes: Double = 30
    /// The same artist is not picked twice within this many consecutive picks.
    static var artistSpacing = 2
    /// Rows without a known length count as this long.
    static var defaultLengthMs = 210_000

    struct Candidate: Equatable {
        var id: String
        var artist: String
        var lengthMs: Int?
        /// The rip exists on the server (one presign away).
        var ripped: Bool
        /// Already playable from this device.
        var onDevice: Bool
        /// Passes the session's gates (Black-only switch, clean-only / edition policy).
        var mayStart: Bool
        /// In the session's own collection (preferred over the wider pool).
        var inSession: Bool = true
        /// The listener's own affinity (`affinity(...)`): higher = loved more.
        var affinity: Double = 0
    }

    /// The listener's affinity for a song from the stats the app already keeps.
    static func affinity(playCount: Int, lastPlayedAtMs: Double?, favorite: Bool, inLibrary: Bool,
                         nowMs: Double) -> Double {
        var a = log2(Double(max(0, playCount)) + 1)            // most played (diminishing)
        if let t = lastPlayedAtMs {                            // recently played: decays over ~30 days
            let days = max(0, (nowMs - t) / 86_400_000)
            a += 2 * exp(-days / 30)
        }
        if favorite { a += 3 }
        if inLibrary { a += 1 }
        return a
    }

    struct Plan: Equatable {
        var seed: MusicSeed
        /// Picks already on the device (usable right now).
        var ready: [String]
        /// Picks to download (ripped, not on device).
        var toFetch: [String]
        var minutes: Double
        var readyMinutes: Double
    }

    /// Rank: in-session before the wider pool, then on-device before ripped, then affinity, then
    /// session order. Honour artist spacing; stop at `maxCount`, or once `minCount` rows AND
    /// `targetMinutes` are covered.
    static func select(_ candidates: [Candidate], sessionId: String?, collectionId: String?,
                       filters: MusicSeed.Filters, now: Date = Date()) -> Plan {
        let usable = candidates.enumerated().filter { $0.element.mayStart && ($0.element.onDevice || $0.element.ripped) }
        let ranked = usable.sorted { l, r in
            let a = l.element, b = r.element
            if a.inSession != b.inSession { return a.inSession }
            if a.onDevice != b.onDevice { return a.onDevice }
            if a.affinity != b.affinity { return a.affinity > b.affinity }
            return l.offset < r.offset
        }.map(\.element)
        var picks: [Candidate] = []
        var seen = Set<String>()
        var ms = 0
        // A row held back by artist spacing waits (in rank order) and is taken as soon as spacing allows.
        var waiting: [Candidate] = []
        func spaced(_ c: Candidate) -> Bool {
            c.artist.isEmpty || !picks.suffix(artistSpacing).contains { $0.artist.lowercased() == c.artist.lowercased() }
        }
        func full() -> Bool {
            picks.count >= maxCount || (picks.count >= minCount && Double(ms) / 60_000 >= targetMinutes)
        }
        func take(_ c: Candidate) {
            seen.insert(c.id); picks.append(c); ms += c.lengthMs ?? defaultLengthMs
        }
        func drainWaiting() {
            while !full(), let i = waiting.firstIndex(where: spaced) { take(waiting.remove(at: i)) }
        }
        for c in ranked {
            drainWaiting()
            if full() { break }
            guard !seen.contains(c.id), !waiting.contains(where: { $0.id == c.id }) else { continue }
            if spaced(c) { take(c) } else { waiting.append(c) }
        }
        drainWaiting()
        let ready = picks.filter(\.onDevice)
        let seed = MusicSeed(songIds: picks.map(\.id), sourceSessionId: sessionId, sourceCollectionId: collectionId,
                             filters: filters, createdAt: now)
        return Plan(seed: seed, ready: ready.map(\.id), toFetch: picks.filter { !$0.onDevice }.map(\.id),
                    minutes: Double(ms) / 60_000,
                    readyMinutes: Double(ready.reduce(0) { $0 + ($1.lengthMs ?? defaultLengthMs) }) / 60_000)
    }
}
