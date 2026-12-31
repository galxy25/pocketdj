import Foundation

/// Resolves a spoken DJ request ("play that K le Maestro album I added a few weeks ago") to ONE
/// album, song, artist or collection, or asks. Pure and nonisolated: `IntentServices+DJ` feeds it
/// the live catalog; the unit tests drive it with small fixtures.
///
/// The governing rule is "when unsure, ask". A confident wrong album is the failure to avoid, so
/// every path that cannot name exactly one candidate returns `.ask` (at most 5, with dates) or `.none`.
///
/// Parse order (see `parse`): wake words and verbs → "something by" / "some" → determiners → time
/// phrase at the end (optionally "I added …" before it) → kind word ("album", "song", "playlist" …).
/// Before any of that, the whole remainder is tried as a literal title, so "Last Year Was Weird,
/// Vol. 2" and "Yesterday Was Forever" are titles, never dates.
///
/// Artist tiers: exact (compact names equal, ignoring a leading "the") · strong (within
/// `FuzzyMatch.errorBudget` edits of the whole name AND the same first consonant sound) · weak (same
/// full consonant sound, ≥5 consonants, over budget: always asks). Artist matching includes the lead
/// name of a collaboration. Sound alone is never enough: Charlie Wilson and Keri Hilson share no
/// first sound, so they cannot match each other, and "the maestro" cannot reach "K le Maestro".
enum DJRequestResolver {

    // MARK: Inputs and outputs

    struct AlbumRow: Equatable, Sendable {
        let id: String
        let name: String
        let artist: String
        /// Catalog song ids on this album across sources. Used only to date the album.
        let songIds: [String]
    }

    struct SongRow: Equatable, Sendable {
        let id: String
        let name: String
        let artist: String
    }

    struct CollectionRow: Equatable, Sendable {
        let id: String
        let name: String
    }

    enum Target: Equatable, Sendable {
        case album(id: String)
        case song(id: String)
        case artist(name: String)
        case collection(id: String)
    }

    struct Choice: Equatable, Sendable {
        let target: Target
        let title: String
        let artist: String
        /// Whole calendar days since it was added (0 = today); nil when undated.
        let daysAgo: Int?
    }

    enum Outcome: Equatable, Sendable {
        case play(Target)
        case ask([Choice])
        case none
    }

    enum Kind: Equatable, Sendable { case any, album, song, artist, collection }

    struct Parsed: Equatable, Sendable {
        var kind: Kind = .any
        /// Folded words left to match, after time phrase and kind word are removed.
        var text: String = ""
        /// Literal title candidates (compact), tried before anything is parsed away.
        var literal: [String] = []
        var window: ClosedRange<Int>?
        var newest = false
        var shuffle = false
        var hasTimeWords: Bool { window != nil || newest }
    }

    // MARK: Vocabulary

    /// Time phrases and the days-ago window each one means. Checked at the end of the request.
    static let timePhrases: [(words: [String], window: ClosedRange<Int>?, newest: Bool)] = [
        (["today"], 0...0, false),
        (["yesterday"], 1...1, false),
        (["the", "other", "day"], 1...7, false),
        (["last", "week"], 5...16, false),
        (["a", "couple", "of", "weeks"], 9...24, false),
        (["a", "couple", "weeks"], 9...24, false),
        (["a", "few", "weeks"], 12...56, false),
        (["last", "month"], 20...65, false),
        (["a", "few", "months"], 50...190, false),
        (["recently"], nil, true),
        (["latest"], nil, true),
        (["newest"], nil, true),
    ]

    /// Verbs that introduce "when I got it"; removed together with the time phrase.
    static let addVerbs: [[String]] = [
        ["i", "added"], ["added"], ["i", "got"], ["got"], ["i", "bought"], ["bought"],
        ["i", "saved"], ["saved"], ["i", "grabbed"], ["grabbed"], ["i", "downloaded"], ["downloaded"],
        ["i", "picked", "up"], ["picked", "up"],
    ]

    static let kindWords: [String: Kind] = [
        "album": .album, "albums": .album, "record": .album, "records": .album, "lp": .album, "ep": .album,
        "song": .song, "songs": .song, "track": .song, "tracks": .song,
        "playlist": .collection, "playlists": .collection, "pocket": .collection, "pockets": .collection,
    ]

    private static let wakeWords: Set<String> = ["hey", "ok", "okay", "yo", "dj"]
    private static let verbWords: Set<String> = ["play", "put", "throw", "on", "shuffle", "listen"]
    private static let determiners: Set<String> = ["that", "the", "my", "a", "an", "this"]

    // MARK: Public entry points

    /// Parse the request into its kind, time window and the text left to match.
    static func parse(_ raw: String) -> Parsed {
        var p = Parsed()
        var w = words(raw)

        // 1. Wake words and verbs (keep determiners so a title like "A Tribe Called Quest" survives).
        w = stripLeading(w, filler: wakeWords.union(verbWords), parsed: &p)
        let verbsOnly = w
        // 2. "something by X" / "some X" are artist requests.
        if w.count >= 2, w[0] == "something", w[1] == "by" {
            p.kind = .artist; w.removeFirst(2)
        } else if w.first == "some", w.count >= 2 {
            p.kind = .artist; w.removeFirst()
        }
        // 3. Determiners.
        w = stripLeading(w, filler: determiners, parsed: &p)
        let determinersStripped = w
        // Literal title candidates: the remainder with and without determiners.
        p.literal = Array(Set([verbsOnly, determinersStripped].map { IntentSongMatcher.compact($0.joined(separator: " ")) }))
            .filter { !$0.isEmpty }

        // 4. Time phrase at the end.
        if let t = stripTime(w) {
            w = t.words
            p.window = t.window
            p.newest = t.newest
        }

        // 5. Kind word: first, last, or directly before "by".
        if let idx = kindIndex(w) {
            if p.kind == .any, let k = kindWords[w[idx]] { p.kind = k }
            w.remove(at: idx)
        }
        if w.first == "called" || w.first == "named" { w.removeFirst() }
        w = stripLeading(w, filler: determiners, parsed: &p)
        p.text = w.joined(separator: " ")
        return p
    }

    /// The decision for one request. `dates` maps a song id to epoch milliseconds it was added.
    /// The catalog as the resolver reads it: folded keys, the exact-title set and the artist groups, built once
    /// per catalog revision (the app caches it). A request then does no per-song folding. Playlists are passed per
    /// request because they change without a catalog revision. Session filters apply per request, to hits only.
    struct Index: Sendable {
        let albums: [AlbumRow]
        let songs: [SongRow]
        let albumKeys: [Keys]
        let songKeys: [Keys]
        /// Compact album titles (with and without the version marker) and compact song titles.
        let exactTitles: Set<String>
        let artistGroups: [ArtistGroup]
        /// Compact joined credits ("&" or " and ") that exist in the catalog as a whole artist.
        let wholeKeys: Set<String>

        /// The artist group of a credit (see `DJRequestResolver.groupKey`).
        func groupKey(_ artist: String) -> String { DJRequestResolver.groupKey(artist, whole: wholeKeys) }

        init(albums: [AlbumRow], songs: [SongRow]) {
            self.albums = albums
            self.songs = songs
            albumKeys = albums.map { DJRequestResolver.keysFor(name: $0.name, artist: $0.artist) }
            songKeys = songs.map { DJRequestResolver.keysFor(name: $0.name, artist: $0.artist) }
            var titles = Set<String>()
            for a in albums {
                titles.insert(IntentSongMatcher.compact(a.name))
                titles.insert(IntentSongMatcher.compact(IntentSongMatcher.stripVersion(a.name)))
            }
            for song in songs { titles.insert(IntentSongMatcher.compact(song.name)) }
            exactTitles = titles
            let credits = Set(albums.map(\.artist) + songs.map(\.artist))
            let whole = Set(credits.filter(DJRequestResolver.isJoinedCredit).map { IntentSongMatcher.compact($0) })
            wholeKeys = whole
            var groups: [String: [String]] = [:]
            for name in credits.sorted() {
                groups[DJRequestResolver.groupKey(name, whole: whole), default: []].append(name)
            }
            artistGroups = groups.sorted { $0.key < $1.key }.map { entry -> ArtistGroup in
                let names = entry.value
                let members = names.map { name -> ArtistMember in
                    let keys = DJRequestResolver.artistKeys(name)
                    return ArtistMember(keys: keys, sounds: keys.map { DJRequestResolver.soundKey(DJRequestResolver.dropThe($0)) })
                }
                let display = names.first { IntentSongMatcher.compact($0) == entry.key }
                    ?? DJRequestResolver.leadArtist(names[0])
                return ArtistGroup(key: entry.key, display: display, members: members)
            }
        }
    }

    struct ArtistMember: Sendable {
        let keys: [String]
        let sounds: [String]
    }

    /// One artist under its lead name: every credit that leads to it, and the name to say when it plays.
    struct ArtistGroup: Sendable {
        let key: String
        let display: String
        let members: [ArtistMember]
    }

    static func resolve(_ raw: String,
                        albums: [AlbumRow],
                        songs: [SongRow],
                        collections: [CollectionRow],
                        dates: [String: Double],
                        now: Date,
                        calendar: Calendar) -> Outcome {
        resolve(raw, index: Index(albums: albums, songs: songs), collections: collections,
                allowed: { _ in true }, dates: dates, now: now, calendar: calendar)
    }

    /// The decision over a prebuilt index. `allowed` is the session filter (Black-only, clean-only), applied to
    /// the candidates that hit, so a refused song or album never becomes an answer.
    static func resolve(_ raw: String,
                        index: Index,
                        collections: [CollectionRow],
                        allowed: (String) -> Bool,
                        dates: [String: Double],
                        now: Date,
                        calendar: Calendar) -> Outcome {
        // The whole request as a title comes first: "play yesterday", "play On My Mama", "play Pocket Change".
        // A title hit ignores time words and kind words, and never pools artists. When the title has no
        // playable hit (the session filter refused it), the request is read as usual.
        if let title = titleReading(raw, index: index, collections: collections) {
            var p = Parsed()
            p.text = title.reading
            p.literal = [title.reading]
            let out = decideAny(p, index: index, collections: collections, allowed: allowed, dates: dates,
                                now: now, calendar: calendar, oneWord: false, artists: false, only: title.kind)
            if out != .none { return out }
        }
        let p = parse(raw)
        let oneWord = p.text.split(separator: " ").count <= 1
        if p.text.isEmpty && !p.hasTimeWords && p.kind != .collection { return .none }

        switch p.kind {
        case .collection:
            return decideNoTime(collectionCands(p, collections: collections))
        case .artist:
            return decideNoTime(artistCands(p, index: index), oneWord: oneWord)
        case .album:
            return decide(albumCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar),
                          p: p, oneWord: oneWord)
        case .song:
            return decide(songCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar),
                          p: p, oneWord: oneWord)
        case .any:
            return decideAny(p, index: index, collections: collections, allowed: allowed, dates: dates,
                             now: now, calendar: calendar, oneWord: oneWord, artists: true)
        }
    }

    // MARK: Outcomes per kind

    private struct Cand {
        let target: Target
        let title: String
        let artist: String
        let tier: Tier
        let days: Int?
        let single: Bool
    }

    enum Tier: Int, Comparable {
        case exact = 0, strong = 1, weak = 2
        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    /// No kind word: albums, songs, playlists/pockets and artists all compete on ONE quality scale, so an
    /// exact song beats a loose album and an exact playlist name beats a longer one. Several at the best
    /// quality ask. Time words only narrow albums and songs (collections and artists have no add date).
    private static func decideAny(_ p: Parsed, index: Index, collections: [CollectionRow],
                                  allowed: (String) -> Bool, dates: [String: Double], now: Date, calendar: Calendar,
                                  oneWord: Bool, artists: Bool, only: Kind? = nil) -> Outcome {
        // A kind word that named the title ("the song Thriller", "the playlist Thriller") pools only that kind.
        switch only {
        case .song?:
            return decide(songCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar),
                          p: p, oneWord: oneWord)
        case .album?:
            return decide(albumCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar),
                          p: p, oneWord: oneWord)
        case .collection?:
            return decide(collectionCands(p, collections: collections), p: p, oneWord: oneWord)
        case .artist?:
            return decide(artistCands(p, index: index), p: p, oneWord: oneWord)
        case .any?, nil:
            break
        }
        var pool = dedupe(albumCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar)
                          + songCands(p, index: index, allowed: allowed, dates: dates, now: now, calendar: calendar)) {
            IntentSongDedupeKey.key($0.title, $0.artist)
        }
        if !p.hasTimeWords {
            pool += collectionCands(p, collections: collections)
            if artists { pool = artistFirst(pool, artists: artistCands(p, index: index), index: index) }
        }
        return decide(pool, p: p, oneWord: oneWord)
    }

    /// "play Drake": when the best matches are artist names, the artist is the answer, and that artist's own
    /// albums and songs leave the pool so they do not compete with it. An artist with exactly one album keeps the
    /// old behaviour, where the album and the artist compete as before.
    private static func artistFirst(_ pool: [Cand], artists arts: [Cand], index: Index) -> [Cand] {
        guard let artBest = arts.map(\.tier).min() else { return pool }
        if let poolBest = pool.map(\.tier).min(), poolBest < artBest { return pool + arts }
        let winners = Set(arts.filter { $0.tier == artBest }.map { index.groupKey($0.title) })
        let drop = winners.filter { key in index.albums.filter { index.groupKey($0.artist) == key }.count != 1 }
        guard !drop.isEmpty else { return pool + arts }
        return pool.filter { !drop.contains(index.groupKey($0.artist)) } + arts
    }

    private static func albumCands(_ p: Parsed, index: Index, allowed: (String) -> Bool,
                                   dates: [String: Double], now: Date, calendar: Calendar) -> [Cand] {
        var cands: [Cand] = []
        for (i, tier) in hitsFor(p, keys: index.albumKeys) {
            let al = index.albums[i]
            // An album counts when at least one of its tracks may play; only those tracks date it.
            let playable = al.songIds.filter(allowed)
            if !al.songIds.isEmpty && playable.isEmpty { continue }
            cands.append(Cand(target: .album(id: al.id), title: al.name, artist: al.artist, tier: tier,
                              days: albumDays(playable, dates: dates, now: now, calendar: calendar),
                              single: IntentSongMatcher.fold(al.name).hasSuffix("- single")))
        }
        return dedupe(cands) { IntentSongDedupeKey.key($0.title, $0.artist) }
    }

    private static func songCands(_ p: Parsed, index: Index, allowed: (String) -> Bool,
                                  dates: [String: Double], now: Date, calendar: Calendar) -> [Cand] {
        var cands: [Cand] = []
        for (i, tier) in hitsFor(p, keys: index.songKeys) {
            let s = index.songs[i]
            guard allowed(s.id) else { continue }
            let days = dates[s.id].flatMap { ms -> Int? in ms > 0 ? daysAgo(ms, now: now, calendar: calendar) : nil }
            cands.append(Cand(target: .song(id: s.id), title: s.name, artist: s.artist, tier: tier,
                              days: days, single: false))
        }
        return dedupe(cands) { IntentSongDedupeKey.key($0.title, $0.artist) }
    }

    /// A playlist or pocket by name: exact name is exact; a longer name that starts with the request is strong,
    /// so "the playlist Gym Mix" plays Gym Mix and does not ask because "Gym Mixer" exists.
    private static func collectionCands(_ p: Parsed, collections: [CollectionRow]) -> [Cand] {
        guard !p.text.isEmpty else { return [] }
        let q = IntentSongMatcher.compact(p.text)
        var out: [Cand] = []
        for c in collections {
            let n = IntentSongMatcher.compact(c.name)
            if n == q {
                out.append(Cand(target: .collection(id: c.id), title: c.name, artist: "", tier: .exact,
                                days: nil, single: false))
            } else if q.count >= 3 && n.hasPrefix(q) {
                out.append(Cand(target: .collection(id: c.id), title: c.name, artist: "", tier: .strong,
                                days: nil, single: false))
            }
        }
        return out
    }

    /// A credit with "&" or " and " (not feat/with/x/;). Such a credit that exists in the catalog as a whole
    /// artist is that artist; only other joined credits split to their lead.
    static func isJoinedCredit(_ artist: String) -> Bool {
        artist.contains("&") || artist.range(of: " and ", options: .caseInsensitive) != nil
    }

    /// The artist group a credit belongs to: a whole joined credit present in the catalog, else its lead name.
    static func groupKey(_ artist: String, whole: Set<String>) -> String {
        let full = IntentSongMatcher.compact(artist)
        if isJoinedCredit(artist), whole.contains(full) { return full }
        return IntentSongMatcher.compact(leadArtist(artist))
    }

    /// Artists grouped under their LEAD name, so "Drake" and "Drake feat. Future" are one artist. The exact
    /// credit wins as the name to play; a collaboration alone plays under its lead.
    private static func artistCands(_ p: Parsed, index: Index) -> [Cand] {
        guard !p.text.isEmpty else { return [] }
        let q = IntentSongMatcher.compact(p.text)
        var out: [Cand] = []
        for group in index.artistGroups {
            var best: Tier?
            for m in group.members {
                if let t = artistTier(q, keys: m.keys, sounds: m.sounds) { best = min(best ?? t, t) }
            }
            guard let tier = best else { continue }
            out.append(Cand(target: .artist(name: group.display), title: group.display, artist: "", tier: tier,
                            days: nil, single: false))
        }
        return out
    }

    /// The request as one literal title, if it is one. Candidates: the words after the wake word and one verb,
    /// with and without leading determiners, and with a leading kind word dropped. Longest first, so
    /// "On My Mama" keeps its "on". Nil when nothing in the catalog has that exact title.
    /// The title and, when a leading kind word had to be dropped to find it, that kind.
    private static func titleReading(_ raw: String, index: Index,
                                     collections: [CollectionRow]) -> (reading: String, kind: Kind?)? {
        var scratch = Parsed()
        var w = stripLeading(words(raw), filler: wakeWords, parsed: &scratch)
        if let f = w.first, verbWords.contains(f) { w.removeFirst() }
        var forms: [(words: [String], kind: Kind?)] = [(w, nil),
                                                       (stripLeading(w, filler: determiners, parsed: &scratch), nil)]
        for f in forms {
            if let first = f.words.first, let k = kindWords[first] { forms.append((Array(f.words.dropFirst()), k)) }
        }
        // Longest first; for equal text, the reading without a kind word wins.
        let ordered = forms.map { (key: IntentSongMatcher.compact($0.words.joined(separator: " ")), kind: $0.kind) }
            .filter { !$0.key.isEmpty }
            .sorted { a, b in
                if a.key.count != b.key.count { return a.key.count > b.key.count }
                if a.key != b.key { return a.key < b.key }
                return a.kind == nil && b.kind != nil
            }
        for r in ordered {
            let isTitle = index.exactTitles.contains(r.key)
                || collections.contains { IntentSongMatcher.compact($0.name) == r.key }
            if isTitle { return (r.key, r.kind) }
        }
        return nil
    }

    // MARK: Decision

    /// Time-free decision for collections and artists: one candidate plays, several ask.
    private static func decideNoTime(_ cands: [Cand], oneWord: Bool = false) -> Outcome {
        guard let best = cands.map(\.tier).min() else { return .none }
        if best == .weak { return oneWord ? .none : .ask(choices(cands)) }
        let top = cands.filter { $0.tier == best }
        if top.count == 1 { return .play(top[0].target) }
        return .ask(choices(top))
    }

    private static func decide(_ all: [Cand], p: Parsed, oneWord: Bool) -> Outcome {
        guard let best = all.map(\.tier).min() else { return .none }
        if best == .weak {
            // Weak artist matches always ask, and a one-word request never gets a weak match.
            return oneWord ? .none : .ask(choices(all))
        }
        let top = all.filter { $0.tier == best }
        if let w = p.window {
            let inside = top.filter { c in c.days.map { w.contains($0) } ?? false }
            if inside.count == 1 { return .play(inside[0].target) }
            if inside.count > 1 { return .ask(choices(inside)) }
            // Undated is never dropped: it plays only when it is the sole candidate at all.
            if top.count == 1, top[0].days == nil { return .play(top[0].target) }
            return .ask(choices(top))            // none inside: nearest first, with dates
        }
        if top.count == 1 { return .play(top[0].target) }
        return .ask(choices(top))                 // no time words and several: ask
    }

    /// Up to 5 choices: non-single releases first, then nearest first, undated last.
    private static func choices(_ cands: [Cand]) -> [Choice] {
        cands.sorted {
            if $0.single != $1.single { return !$0.single }
            switch ($0.days, $1.days) {
            case let (a?, b?): if a != b { return a < b }
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): break
            }
            return $0.title < $1.title
        }
        .prefix(5)
        .map { Choice(target: $0.target, title: $0.title, artist: $0.artist, daysAgo: $0.days) }
    }

    /// One candidate per recording: the best tier wins; the most recent add date is kept.
    private static func dedupe(_ cands: [Cand], key: (Cand) -> String) -> [Cand] {
        var groups: [String: [Cand]] = [:]
        var order: [String] = []
        for c in cands {
            let k = key(c)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(c)
        }
        return order.compactMap { k -> Cand? in
            guard let g = groups[k] else { return nil }
            let lead = g.min { a, b in
                if a.tier != b.tier { return a.tier < b.tier }
                switch (a.days, b.days) {
                case let (x?, y?): return x < y              // smaller days ago = more recent
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return false
                }
            }!
            let days = g.compactMap(\.days).min()
            return Cand(target: lead.target, title: lead.title, artist: lead.artist,
                        tier: g.map(\.tier).min()!, days: days, single: lead.single)
        }
    }

    // MARK: Matching

    /// Index → best tier, for the request's readings. Literal title hits short-circuit.
    private static func hitsFor(_ p: Parsed, keys: [Keys]) -> [(Int, Tier)] {
        if p.text.isEmpty {
            // Time only: every item is a candidate; the window decides.
            return keys.indices.map { ($0, Tier.exact) }
        }
        let literal = p.literal.flatMap { q in keys.indices.filter { keys[$0].title == q || keys[$0].base == q } }
        if !literal.isEmpty { return Array(Set(literal)).sorted().map { ($0, Tier.exact) } }

        var best: [Int: Tier] = [:]
        func put(_ i: Int, _ t: Tier) {
            if let cur = best[i], cur <= t { return }
            best[i] = t
        }
        for reading in readings(p.text) {
            let qT = reading.title.map(IntentSongMatcher.compact)
            let qA = reading.artist.map(IntentSongMatcher.compact)
            let qW = reading.title.map { " " + IntentSongMatcher.wordKey($0) + " " }
            for (i, k) in keys.enumerated() {
                switch (qT, qA) {
                case let (t?, a?):
                    guard titleLoose(t, qW ?? "", k),
                          let at = artistTier(a, keys: k.artistKeys, sounds: k.artistSounds) else { continue }
                    // Quality is the WORSE of the title (exact, or loose = strong) and the artist.
                    let tt: Tier = (k.title == t || k.base == t) ? .exact : .strong
                    put(i, max(tt, at))
                case let (t?, nil):
                    if k.title == t || k.base == t { put(i, .exact) }
                case let (nil, a?):
                    if let tier = artistTier(a, keys: k.artistKeys, sounds: k.artistSounds) { put(i, tier) }
                case (nil, nil):
                    continue
                }
            }
        }
        return best.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// "<title> by <artist>" reads the title before the LAST " by " and the artist after it; the
    /// whole remainder also stays a title-only reading; and the bare remainder is an artist or a title.
    private static func readings(_ text: String) -> [(title: String?, artist: String?)] {
        if let r = text.range(of: " by ", options: .backwards) {
            let t = String(text[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            let a = String(text[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, !a.isEmpty { return [(title: t, artist: a), (title: text, artist: nil)] }
        }
        return [(title: text, artist: nil), (title: nil, artist: text)]
    }

    /// Loose title match, used only together with an artist: exact, base, prefix / whole-word (≥4
    /// letters), or a typo within the error budget.
    private static func titleLoose(_ q: String, _ qWords: String, _ k: Keys) -> Bool {
        if k.title == q || k.base == q { return true }
        if q.count >= 4, k.title.hasPrefix(q) || k.base.hasPrefix(q) { return true }
        if q.count >= 4, k.words.contains(qWords) { return true }
        let budget = FuzzyMatch.errorBudget(q.count)
        if budget > 0, abs(k.base.count - q.count) <= budget {
            return editDistance(Array(q), Array(k.base)) <= budget
        }
        return false
    }

    /// Exact / strong / weak artist tier against the artist's compact keys (full name, lead name).
    /// Weak needs the same full sound key AND no more than two edits past the budget, so "Charlie
    /// Wilson" (sound-equal to "Keri Hilson", six edits apart) can never be offered as a neighbor.
    static func artistTier(_ query: String, keys: [String], sounds: [String]? = nil) -> Tier? {
        let qn = dropThe(query)
        guard !qn.isEmpty else { return nil }
        let budget = FuzzyMatch.errorBudget(qn.count)
        let qs = soundKey(qn)
        var best: Tier?
        for (idx, raw) in keys.enumerated() {
            let an = dropThe(raw)
            if an == qn { return .exact }
            let asnd = sounds?[idx] ?? soundKey(an)
            if budget > 0, let f = qs.first, f == asnd.first, editDistance(Array(qn), Array(an)) <= budget {
                best = min(best ?? .weak, .strong)
            } else if qs.count >= 5, qs == asnd, editDistance(Array(qn), Array(an)) <= budget + 2 {
                best = min(best ?? .weak, .weak)
            }
        }
        return best
    }

    static func artistKeys(_ artist: String) -> [String] {
        let full = IntentSongMatcher.compact(artist)
        return Array(Set([full, IntentSongMatcher.compact(leadArtist(artist))])).filter { !$0.isEmpty }
    }

    /// The first credited name of a collaboration ("K, Le Maestro & Riian Raquel" → "K, Le Maestro").
    static func leadArtist(_ artist: String) -> String {
        var parts = [IntentSongMatcher.fold(artist)]
        for sep in [" and ", " feat", " with ", " x ", ";"] {
            parts = parts.flatMap { $0.components(separatedBy: sep) }
        }
        return parts.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces) ?? artist
    }

    /// A consonant skeleton that folds the common ways a name is typed or heard: "c" before e/i/y
    /// reads as s, other "c" and "q" as k, "ph" as f. Vowels, y, h and w are dropped; repeats collapse.
    static func soundKey(_ compact: String) -> String {
        var t = compact.lowercased()
        t = t.replacingOccurrences(of: "ph", with: "f").replacingOccurrences(of: "ck", with: "k")
        let chars = Array(t)
        var out: [Character] = []
        for (i, c) in chars.enumerated() {
            var x = c
            if c == "c" {
                let next: Character = i + 1 < chars.count ? chars[i + 1] : "a"
                x = "eiy".contains(next) ? "s" : "k"
            } else if c == "q" {
                x = "k"
            }
            if "aeiouyhw".contains(x) { continue }
            if out.last == x { continue }
            out.append(x)
        }
        return String(out)
    }

    /// Whole-string optimal-string-alignment distance (adjacent transposition counts as one).
    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev2 = [Int](repeating: 0, count: b.count + 1)
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    v = min(v, prev2[j - 2] + 1)
                }
                cur[j] = v
            }
            prev2 = prev
            prev = cur
        }
        return prev[b.count]
    }

    private static func dropThe(_ s: String) -> String {
        s.hasPrefix("the") && s.count > 3 ? String(s.dropFirst(3)) : s
    }

    struct Keys: Sendable {
        let title: String
        let base: String
        let words: String
        let artistKeys: [String]
        /// soundKey of each artist key (leading "the" dropped), precomputed so a request does not fold them again.
        let artistSounds: [String]
    }

    static func keysFor(name: String, artist: String) -> Keys {
        let ak = artistKeys(artist)
        return Keys(title: IntentSongMatcher.compact(name),
                    base: IntentSongMatcher.compact(IntentSongMatcher.stripVersion(name)),
                    words: " " + IntentSongMatcher.wordKey(name) + " ",
                    artistKeys: ak,
                    artistSounds: ak.map { soundKey(dropThe($0)) })
    }

    // MARK: Dates

    /// Median add date of the album's dated tracks, so one late track does not make an old album new.
    private static func albumDays(_ songIds: [String], dates: [String: Double], now: Date, calendar: Calendar) -> Int? {
        let ds = songIds.compactMap { dates[$0] }.filter { $0 > 0 }.sorted()
        guard !ds.isEmpty else { return nil }
        let m = ds.count / 2
        let ms = ds.count % 2 == 1 ? ds[m] : (ds[m - 1] + ds[m]) / 2
        return daysAgo(ms, now: now, calendar: calendar)
    }

    /// Whole calendar days between the add day and today, in the given calendar (DST-safe).
    static func daysAgo(_ ms: Double, now: Date, calendar: Calendar) -> Int {
        let added = Date(timeIntervalSince1970: ms / 1000)
        let n = calendar.dateComponents([.day], from: calendar.startOfDay(for: added),
                                        to: calendar.startOfDay(for: now)).day ?? 0
        return max(0, n)
    }

    // MARK: Parsing helpers

    private static func words(_ raw: String) -> [String] {
        IntentSongMatcher.wordKey(raw).split(separator: " ").map(String.init)
    }

    private static func stripLeading(_ words: [String], filler: Set<String>, parsed: inout Parsed) -> [String] {
        var w = words
        while let f = w.first, filler.contains(f) {
            if f == "shuffle" { parsed.shuffle = true }
            w.removeFirst()
        }
        return w
    }

    /// Removes a time phrase at the end (with optional "ago", "from", and "I added" before it).
    private static func stripTime(_ words: [String]) -> (words: [String], window: ClosedRange<Int>?, newest: Bool)? {
        var w = words
        if w.last == "ago" { w.removeLast() }
        for t in timePhrases where w.count >= t.words.count && Array(w.suffix(t.words.count)) == t.words {
            w.removeLast(t.words.count)
            if w.last == "from" { w.removeLast() }
            for verb in addVerbs where w.count >= verb.count && Array(w.suffix(verb.count)) == verb {
                w.removeLast(verb.count)
                break
            }
            return (w, t.window, t.newest)
        }
        return nil
    }

    /// The kind word, when it is the first or last word or sits directly before "by".
    private static func kindIndex(_ w: [String]) -> Int? {
        guard !w.isEmpty else { return nil }
        if kindWords[w[0]] != nil { return 0 }
        if kindWords[w[w.count - 1]] != nil { return w.count - 1 }
        for i in 0..<max(0, w.count - 1) where kindWords[w[i]] != nil && w[i + 1] == "by" { return i }
        return nil
    }
}

/// Same-recording key for albums and songs: the one `SongDuplicateJudge` uses, so an album that
/// is indexed from two sources is one choice.
enum IntentSongDedupeKey {
    static func key(_ name: String, _ artist: String) -> String {
        SongDuplicateJudge.key(name: name, artist: artist)
    }
}
