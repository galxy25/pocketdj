import Foundation

/// SMART SHUFFLE — the pure ordering core. One function (`order`) re-orders a run's UPCOMING rows;
/// the initial smart play, toggling to smart, a repeat-all wrap and every skip-adaptive re-plan
/// all call it. History and the current row are never passed in (only a short `context` tail,
/// read-only), so they cannot move.
///
/// What it does, in order of authority:
///  1. SPACING — no artist (credit keys) inside `artistSpacing - 1` slots of itself and no album
///     inside `albumSpacing` slots, with a relaxation ladder when the set can't satisfy it, plus a
///     feasibility rule (an artist holding ≥ ceil(remaining/2) of the rows is placed now) so there
///     is never an avoidable adjacent pair.
///  2. FLOW — among the best-scored `lookahead` eligible rows, prefer the one that follows the
///     previous song best: tempo (half/double aware), Camelot adjacency, energy (timbre), mood,
///     genre. Parts that aren't known drop out of the weighted mean, so a feature-less library
///     degrades to freshness-weighted random with spacing.
///  3. FRESHNESS — recently played songs score lower (`recentDays` ramp); skip-heavy songs a bit lower.
///  4. SESSION — `SmartShuffleSignals.affinity` pulls songs like the ones just listened to earlier
///     and songs like the ones just skipped later (never dropped: every source row survives).
///  5. SPRINKLE — optionally one recommended song after every `recEvery` rows.
///
/// Randomness is a per-song JITTER, `unit(SplitMix64(seed ^ fnv1a(songId)))`, not a draw
/// sequence: re-planning with unchanged signals returns the SAME order, and a different seed
/// (new session / repeat wrap) returns a different one.
enum SmartShuffle {

    struct Track: Sendable, Equatable {
        var uid: UUID
        var songId: String
        var artistKeys: [String] = []
        var albumId: String? = nil
        var bpm: Double? = nil
        var camelot: String? = nil
        var genre: String? = nil
        var year: Int? = nil
        var sentiment: [String] = []
        var timbre: SimilarityFamilies.TimbreVector? = nil
        var lastPlayedMs: Double? = nil
        var plays: Int = 0
        var skips: Int = 0
        /// A sprinkled recommendation (not part of the source list).
        var isRec = false
        /// Pinned to its absolute slot (the next-up pick, a row mid-rip …).
        var fixed = false

        init(uid: UUID = UUID(), songId: String, artistKeys: [String] = [], albumId: String? = nil,
             bpm: Double? = nil, camelot: String? = nil, genre: String? = nil, year: Int? = nil,
             sentiment: [String] = [], timbre: SimilarityFamilies.TimbreVector? = nil,
             lastPlayedMs: Double? = nil, plays: Int = 0, skips: Int = 0,
             isRec: Bool = false, fixed: Bool = false) {
            self.uid = uid; self.songId = songId; self.artistKeys = artistKeys; self.albumId = albumId
            self.bpm = bpm; self.camelot = camelot; self.genre = genre; self.year = year
            self.sentiment = sentiment; self.timbre = timbre; self.lastPlayedMs = lastPlayedMs
            self.plays = plays; self.skips = skips; self.isRec = isRec; self.fixed = fixed
        }
    }

    struct Config: Sendable, Equatable {
        var artistSpacing = 4
        var albumSpacing = 2
        var lookahead = 32
        var recEvery = 5
        var recLeadIn = 3
        var maxRecs = 30
        var recentDays = 14.0
        var wFresh = 0.8
        var wJitter = 0.6
        var wSkipHistory = 0.3
        var wFlow = 1.0
        var wSession = 1.5
        var wOrder = 0.05
        var recDropAffinity = -0.4
        /// Skip / listen thresholds + decay used for the session affinity.
        var signals = SmartShuffleSignals.Config()
    }

    struct Input: Sendable {
        /// The last `artistSpacing - 1` PLAYED rows + the current one (oldest first). Read-only.
        var context: [Track]
        var upcoming: [Track]
        /// The first rows AFTER the planned window (read-only), so the last planned rows are
        /// spacing-checked against what follows them. Empty when the window ends the queue.
        var after: [Track]
        /// Recommendation candidates (best first). Empty ⇒ no sprinkle.
        var recs: [Track]
        var signals: SmartShuffleSession?
        var config: Config
        var nowMs: Double
        var seed: UInt64

        init(context: [Track] = [], upcoming: [Track], after: [Track] = [], recs: [Track] = [],
             signals: SmartShuffleSession? = nil, config: Config = Config(), nowMs: Double, seed: UInt64) {
            self.context = context; self.upcoming = upcoming; self.after = after; self.recs = recs; self.signals = signals
            self.config = config; self.nowMs = nowMs; self.seed = seed
        }
    }

    struct Output: Sendable, Equatable {
        /// The new upcoming order — every non-dropped input uid once, plus `insertedRecs`.
        var order: [UUID]
        var insertedRecs: [UUID]
        var droppedRecs: [UUID]
    }

    // MARK: - Scoring

    static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    /// The per-song random draw in [0, 1) — stable for (seed, songId).
    static func jitter(seed: UInt64, songId: String) -> Double {
        var g = SplitMix64(seed: seed ^ fnv1a(songId))
        return g.nextUnit()
    }

    /// 0 for a never-played song, ramping to 1 for one played just now, 0 again past `recentDays`.
    static func recency(_ t: Track, nowMs: Double, _ c: Config) -> Double {
        guard let last = t.lastPlayedMs, last > 0, c.recentDays > 0 else { return 0 }
        let ageDays = max(0, nowMs - last) / 86_400_000
        return max(0, 1 - ageDays / c.recentDays)
    }

    /// Source-order-independent part of a row's score (flow is added during placement).
    static func base(_ t: Track, rank: Int, input: Input) -> Double {
        let aff = input.signals.map { SmartShuffleSignals.affinity(t, $0, nowMs: input.nowMs, input.config.signals) } ?? 0
        return baseScore(t, rank: rank, n: max(1, input.upcoming.count), affinity: aff, input: input)
    }

    private static func baseScore(_ t: Track, rank: Int, n: Int, affinity: Double, input: Input) -> Double {
        let c = input.config
        let skipRate = Double(t.skips) / Double(t.plays + t.skips + 2)
        return c.wJitter * jitter(seed: input.seed, songId: t.songId)
            + c.wFresh * (1 - recency(t, nowMs: input.nowMs, c))
            - c.wSkipHistory * skipRate
            + c.wSession * affinity
            - c.wOrder * Double(rank) / Double(n)
    }

    /// How well `c` follows `p`, 0…1 — the weighted mean of the parts both sides know
    /// (tempo .35, key .25, energy .20, mood .10, genre .10); 0.5 when nothing is comparable.
    static func flow(_ c: Track, after p: Track?) -> Double {
        guard let p else { return 0.5 }
        var sum = 0.0, w = 0.0
        if let a = InThePocketScorer.foldBpm(c.bpm), let b = InThePocketScorer.foldBpm(p.bpm) {
            sum += 0.35 * exp(-abs(a - b) / 10); w += 0.35
        }
        if let a = c.camelot, let b = p.camelot {
            sum += 0.25 * SimilarityFamilies.camelotRelatedness(a, b); w += 0.25
        }
        if let a = c.timbre, let b = p.timbre, let d = energyDistance(a, b) {
            sum += 0.20 * exp(-d / SimilarityFamilies.timbreDecay); w += 0.20
        }
        if !c.sentiment.isEmpty, !p.sentiment.isEmpty {
            sum += 0.10 * (1 - Harmonics.sentimentDistance(c.sentiment, p.sentiment)); w += 0.10
        }
        if let a = c.genre, let b = p.genre {
            sum += 0.10 * (a == b ? 1 : 0); w += 0.10
        }
        return w > 0 ? sum / w : 0.5
    }

    private static let energyAxes = ["loud", "punch", "busy", "dynamic"]

    /// RMS distance over the energy axes both vectors carry (≥ 2 shared), else nil.
    static func energyDistance(_ a: SimilarityFamilies.TimbreVector, _ b: SimilarityFamilies.TimbreVector) -> Double? {
        var s = 0.0, n = 0
        for k in energyAxes {
            guard let x = a[k], let y = b[k], x.isFinite, y.isFinite else { continue }
            s += (x - y) * (x - y); n += 1
        }
        guard n >= 2 else { return nil }
        return (s / Double(n)).squareRoot()
    }

    // MARK: - Ordering

    static func order(_ input: Input) -> Output {
        let cfg = input.config
        let up = input.upcoming
        let n = up.count
        guard n > 0 else { return Output(order: [], insertedRecs: [], droppedRecs: []) }
        let hasSignals = !(input.signals?.events.isEmpty ?? true)
        func affinity(_ t: Track) -> Double {
            guard hasSignals, let s = input.signals else { return 0 }
            return SmartShuffleSignals.affinity(t, s, nowMs: input.nowMs, cfg.signals)
        }

        // Rows before the last fixed one keep their slot count: a free rec in that zone is
        // pinned too (only recs AFTER it may be dropped / re-seated).
        let lastFixed = up.lastIndex(where: \.fixed) ?? -1
        // A rec that is already in the queue keeps its place: `srcBefore` = how many source rows
        // precede it (a re-plan never pushes it back behind a lead-in).
        var keptRecs: [(t: Track, srcBefore: Int)] = []
        var removedBefore = 0
        var dropped: [UUID] = []
        var slotRows: [Track?] = Array(repeating: nil, count: max(0, lastFixed + 1))   // fixed rows at their slot
        var free: [(t: Track, rank: Int, base: Double)] = []
        free.reserveCapacity(n)
        var hadRecs = false
        for (i, t) in up.enumerated() {
            if t.isRec { hadRecs = true }
            if t.fixed || (t.isRec && i <= lastFixed) {
                if i <= lastFixed { slotRows[i] = t }
                continue
            }
            if t.isRec {
                if affinity(t) <= cfg.recDropAffinity { dropped.append(t.uid) } else { keptRecs.append((t, i - removedBefore)) }
                removedBefore += 1
                continue
            }
            free.append((t, i, baseScore(t, rank: i, n: n, affinity: affinity(t), input: input)))
        }
        // `fixed` rows beyond lastFixed can't exist (lastFixed is the last), so slotRows covers them all.
        var seq = place(free: free.sorted { a, b in
            a.base != b.base ? a.base > b.base : (a.t.songId != b.t.songId ? a.t.songId < b.t.songId : a.rank < b.rank)
        }, slotRows: slotRows, input: input)
        // The greedy pass can still end a tail with two of one artist / album jammed together:
        // swap-repair it (pinned slot rows and the read-only context / `after` rows never move).
        repair(&seq, pinned: (0..<seq.count).map { $0 < slotRows.count && slotRows[$0] != nil },
               left: input.context, right: input.after, cfg: cfg)

        // ── Sprinkle ────────────────────────────────────────────────────────────────────────
        if hadRecs {
            let out = reseat(keptRecs, in: seq, context: input.context, cfg: cfg)
            return Output(order: out.map(\.uid), insertedRecs: [], droppedRecs: dropped)
        }
        var recPool: [Track] = []
        if !input.recs.isEmpty, cfg.recEvery > 0 {
            var seen = Set(seq.map { SongVariant.baseId($0.songId) })
            for t in input.context { seen.insert(SongVariant.baseId(t.songId)) }
            for r in input.recs {
                let b = SongVariant.baseId(r.songId)
                if seen.insert(b).inserted { var x = r; x.isRec = true; x.fixed = false; recPool.append(x) }
            }
        }
        guard !recPool.isEmpty, cfg.recEvery > 0 else {
            return Output(order: seq.map(\.uid), insertedRecs: [], droppedRecs: dropped)
        }
        let cap = min(cfg.maxRecs, seq.count / max(1, cfg.recEvery))
        var out: [Track] = []
        out.reserveCapacity(seq.count + min(cap, recPool.count))
        var inserted: [UUID] = []
        var placedRecs = 0
        var sinceRec = 0
        let minInsert = lastFixed + 1
        let leadIn = max(1, cfg.recLeadIn), every = max(1, cfg.recEvery)
        let reach = max(cfg.artistSpacing - 1, cfg.albumSpacing, 0)
        for (k, t) in seq.enumerated() {
            out.append(t)
            sinceRec += 1
            let threshold = placedRecs == 0 ? leadIn : every
            guard sinceRec >= threshold, out.count >= max(minInsert, leadIn), k < seq.count - 1,
                  placedRecs < cap, !recPool.isEmpty,
                  let pick = pickRec(&recPool, after: out, ahead: seq[(k + 1)..<min(seq.count, k + 1 + reach)],
                                     context: input.context, cfg: cfg) else { continue }
            out.append(pick)
            inserted.append(pick.uid)
            placedRecs += 1
            sinceRec = 0
        }
        return Output(order: out.map(\.uid), insertedRecs: inserted, droppedRecs: dropped)
    }

    // MARK: - Recs

    /// Does `r` break the artist / album spacing against the `back` rows before it or the `ahead`
    /// rows after it (nearest first on both sides)?
    private static func recClashes(_ r: Track, back: [Track], ahead: ArraySlice<Track>, cfg: Config) -> Bool {
        let aN = max(0, cfg.artistSpacing - 1), bN = max(0, cfg.albumSpacing)
        func hits(_ t: Track, _ d: Int) -> Bool {
            if d <= aN, !r.artistKeys.isEmpty, t.artistKeys.contains(where: r.artistKeys.contains) { return true }
            if d <= bN, let a = r.albumId, a == t.albumId { return true }
            return false
        }
        for (d, t) in back.suffix(max(aN, bN)).reversed().enumerated() where hits(t, d + 1) { return true }
        for (d, t) in ahead.prefix(max(aN, bN)).enumerated() where hits(t, d + 1) { return true }
        return false
    }

    /// Put the recs that are ALREADY in the queue back at the same source-row offset they had (a
    /// re-plan never sends one behind a fresh lead-in, and never drops one for want of a seat). A
    /// rec whose slot now clashes with its neighbours slides up to three rows later.
    private static func reseat(_ recs: [(t: Track, srcBefore: Int)], in seq: [Track], context: [Track],
                               cfg: Config) -> [Track] {
        guard !recs.isEmpty else { return seq }
        let reach = max(cfg.artistSpacing - 1, cfg.albumSpacing, 0)
        var out: [Track] = []
        out.reserveCapacity(seq.count + recs.count)
        var ri = 0, waited = 0
        for k in 0...seq.count {
            while ri < recs.count, recs[ri].srcBefore <= k {
                let back = (context + out).suffix(reach)
                let clash = k < seq.count
                    && recClashes(recs[ri].t, back: Array(back), ahead: seq[k..<min(seq.count, k + reach)], cfg: cfg)
                if clash, waited < 3 { waited += 1; break }
                out.append(recs[ri].t); ri += 1; waited = 0
            }
            if k < seq.count { out.append(seq[k]) }
        }
        return out
    }

    /// The best flow fit among the first four spacing-eligible candidates (removed from the pool).
    private static func pickRec(_ pool: inout [Track], after out: [Track], ahead: ArraySlice<Track>,
                                context: [Track], cfg: Config) -> Track? {
        let reach = max(cfg.artistSpacing - 1, cfg.albumSpacing, 0)
        let back = Array((context + out).suffix(reach))
        var cands: [Int] = []
        for (i, r) in pool.enumerated() {
            if recClashes(r, back: back, ahead: ahead, cfg: cfg) { continue }
            cands.append(i)
            if cands.count == 4 { break }
        }
        guard !cands.isEmpty else { return nil }
        let prev = out.last
        let best = cands.max { a, b in
            let fa = flow(pool[a], after: prev), fb = flow(pool[b], after: prev)
            return fa != fb ? fa < fb : pool[a].songId > pool[b].songId
        }!
        return pool.remove(at: best)
    }

    // MARK: - Repair

    /// Swap-repair a placed sequence: while some movable row sits inside another's artist / album
    /// spacing, try to swap it with the nearest other movable row that STRICTLY lowers the weighted
    /// violation count (pinned rows, `left` context and `right` rows never move). Monotone, so it
    /// terminates; bounded by a work budget and a search radius so an infeasible 26k-row queue stays
    /// cheap. A set the spacing can satisfy therefore ends clean — the greedy's tail-end misses are
    /// fixed here.
    private static func repair(_ seq: inout [Track], pinned: [Bool], left: [Track], right: [Track], cfg: Config) {
        let aDist = max(1, cfg.artistSpacing), bDist = max(1, cfg.albumSpacing + 1)
        let reach = max(aDist, bDist)
        let n = seq.count, L = left.count
        guard reach >= 2, n >= 2 else { return }
        // Compact integer keys (one pass) so the swap search never touches a Track.
        var artistIds: [String: Int32] = [:], albumIds: [String: Int32] = [:]
        func ints(_ t: Track) -> (artists: [Int32], album: Int32) {
            let a = t.artistKeys.map { k -> Int32 in
                if let v = artistIds[k] { return v }
                let v = Int32(artistIds.count); artistIds[k] = v; return v
            }
            var b: Int32 = -1
            if let al = t.albumId {
                if let v = albumIds[al] { b = v } else { b = Int32(albumIds.count); albumIds[al] = b }
            }
            return (a, b)
        }
        let rows = left + seq + right
        let keyed = rows.map(ints)
        var perm = Array(0..<rows.count)             // position -> row index (swapped, never the rows)
        let hiMovable = L + n
        func movable(_ i: Int) -> Bool { i >= L && i < hiMovable && !pinned[i - L] }
        @inline(__always) func clash(_ x: Int, _ y: Int) -> Int {
            let a = keyed[perm[x]], b = keyed[perm[y]]
            let d = abs(x - y)
            var w = 0
            if d < aDist, !a.artists.isEmpty, !b.artists.isEmpty, a.artists.contains(where: b.artists.contains) { w += aDist - d }
            if d < bDist, a.album >= 0, a.album == b.album { w += bDist - d }
            return w
        }
        /// Violations touching position `x`, skipping the pair with `skip`.
        func touch(_ x: Int, skip: Int) -> Int {
            var c = 0
            let lo = max(0, x - reach + 1), hi = min(rows.count - 1, x + reach - 1)
            if lo <= hi { for y in lo...hi where y != x && y != skip { c += clash(x, y) } }
            return c
        }
        var budget = 150_000
        let radius = 2_000
        var changed = false
        for _ in 0..<6 {
            changed = false
            var i = L
            while i < hiMovable, budget > 0 {
                defer { i += 1 }
                guard movable(i) else { continue }
                let before0 = touch(i, skip: -1)
                guard before0 > 0 else { continue }
                var off = 1
                search: while off <= radius, budget > 0, i - off >= L || i + off < hiMovable {
                    for q in [i - off, i + off] where movable(q) {
                        budget -= 1
                        let before = before0 + touch(q, skip: i)
                        perm.swapAt(i, q)
                        let after = touch(i, skip: -1) + touch(q, skip: i)
                        if after < before { changed = true; break search }
                        perm.swapAt(i, q)
                    }
                    off += 1
                }
            }
            if !changed { break }
        }
        if changed || perm != Array(0..<rows.count) { seq = (L..<hiMovable).map { rows[perm[$0]] } }
    }

    /// Greedy placement of the free rows (already sorted by base, best first) into the slots the
    /// fixed rows leave open. Returns the full source sequence (fixed rows at their slots).
    private static func place(free sorted: [(t: Track, rank: Int, base: Double)], slotRows: [Track?],
                              input: Input) -> [Track] {
        let cfg = input.config
        let total = slotRows.count + max(0, sorted.count - slotRows.filter { $0 == nil }.count)
        var taken = [Bool](repeating: false, count: sorted.count)
        var head = 0
        var remaining = sorted.count
        var hist: [Track] = input.context
        var out: [Track] = []
        out.reserveCapacity(total)

        // Remaining count per primary artist (feasibility rule).
        var artistLeft: [String: Int] = [:]
        for r in sorted { if let k = r.t.artistKeys.first { artistLeft[k, default: 0] += 1 } }
        var maxLeftBound = artistLeft.values.max() ?? 0
        // …and per album (the spacing-urgency rule below).
        var albumLeft: [String: Int] = [:]
        for r in sorted { if let a = r.t.albumId { albumLeft[a, default: 0] += 1 } }
        var maxAlbumBound = albumLeft.values.max() ?? 0
        let artistDist = max(1, cfg.artistSpacing)        // min distance between two songs of an artist
        let albumDist = max(1, cfg.albumSpacing + 1)

        func take(_ i: Int) {
            taken[i] = true
            remaining -= 1
            if let k = sorted[i].t.artistKeys.first { artistLeft[k, default: 0] -= 1 }
            if let a = sorted[i].t.albumId { albumLeft[a, default: 0] -= 1 }
            while head < sorted.count, taken[head] { head += 1 }
        }

        for pos in 0..<total {
            if pos < slotRows.count, let f = slotRows[pos] {
                out.append(f); hist.append(f)
                continue
            }
            guard remaining > 0 else { break }
            let prev = hist.last
            let artistWin = Set(hist.suffix(max(0, cfg.artistSpacing - 1)).flatMap(\.artistKeys))
            let albumWin = Set(hist.suffix(max(0, cfg.albumSpacing)).compactMap(\.albumId))
            let prevKeys = Set(prev?.artistKeys ?? [])

            func eligible(_ t: Track, level: Int) -> Bool {
                switch level {
                case 0:
                    if !t.artistKeys.isEmpty, t.artistKeys.contains(where: artistWin.contains) { return false }
                    if let a = t.albumId, albumWin.contains(a) { return false }
                    return true
                case 1:
                    return t.artistKeys.isEmpty || !t.artistKeys.contains(where: prevKeys.contains)
                default:
                    return true
                }
            }
            func scan(level: Int, where pred: ((Track) -> Bool)? = nil, limit: Int = 600) -> [Int] {
                var picks: [Int] = []
                var scanned = 0
                var i = head
                while i < sorted.count, picks.count < cfg.lookahead, scanned < limit {
                    if !taken[i] {
                        scanned += 1
                        let t = sorted[i].t
                        if pred?(t) ?? true, eligible(t, level: level) { picks.append(i) }
                    }
                    i += 1
                }
                return picks
            }

            var candidates: [Int] = []
            // Feasibility: an artist holding ≥ ceil(remaining/2) of what is left must go NOW.
            if remaining >= 2, remaining <= 2 * maxLeftBound + 1, pos >= slotRows.count {
                let need = (remaining + 1) / 2
                var mx = 0
                var must: (key: String, count: Int)?
                for (k, c) in artistLeft where c > 0 {
                    mx = max(mx, c)
                    guard c >= need, !prevKeys.contains(k) else { continue }
                    if must == nil || c > must!.count || (c == must!.count && k < must!.key) { must = (k, c) }
                }
                maxLeftBound = mx
                if let must { candidates = scan(level: 1, where: { $0.artistKeys.first == must.key }) }
            }
            // URGENCY: a group (artist at `artistSpacing`, album at `albumSpacing + 1`) holding as
            // many songs as the remaining slots can still seat at its spacing must keep taking its
            // slots, or the tail ends with two of it jammed together. Only groups that can still be
            // placed spacing-clean right now are considered; none ⇒ the normal pick below.
            if candidates.isEmpty, remaining >= 2 {
                var urgentArtists = Set<String>(), urgentAlbums = Set<String>()
                if artistDist >= 2, remaining <= artistDist * maxLeftBound {
                    let need = (remaining + artistDist - 1) / artistDist
                    var mx = 0
                    for (k, c) in artistLeft where c > 0 { mx = max(mx, c); if c >= need { urgentArtists.insert(k) } }
                    maxLeftBound = mx
                }
                if albumDist >= 2, remaining <= albumDist * maxAlbumBound {
                    let need = (remaining + albumDist - 1) / albumDist
                    var mx = 0
                    for (k, c) in albumLeft where c > 0 { mx = max(mx, c); if c >= need { urgentAlbums.insert(k) } }
                    maxAlbumBound = mx
                }
                if !urgentArtists.isEmpty || !urgentAlbums.isEmpty {
                    candidates = scan(level: 0, where: { t in
                        (t.artistKeys.first.map { urgentArtists.contains($0) } ?? false)
                            || (t.albumId.map { urgentAlbums.contains($0) } ?? false)
                    }, limit: 4000)
                }
            }
            if candidates.isEmpty {
                candidates = scan(level: 0)
                if candidates.isEmpty { candidates = scan(level: 1) }
                if candidates.isEmpty { candidates = scan(level: 2) }
            }
            guard !candidates.isEmpty else { break }
            var bestI = candidates[0]
            var bestScore = -Double.infinity
            for i in candidates {
                let t = sorted[i].t
                let s = sorted[i].base + cfg.wFlow * flow(t, after: prev)
                if s > bestScore || (s == bestScore && t.songId < sorted[bestI].t.songId) {
                    bestScore = s; bestI = i
                }
            }
            let t = sorted[bestI].t
            take(bestI)
            out.append(t); hist.append(t)
        }
        return out
    }
}
