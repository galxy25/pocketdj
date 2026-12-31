import XCTest
@testable import PocketDJ

/// `DJRequestResolver`: the "hey DJ, play that …" utterance table from docs/design/ask-dj.md, plus
/// month and DST boundaries. Pure logic: no catalog, no audio. The fixture is a small slice of
/// a real library with the look-alikes that matter (K, Le Maestro vs The Maestro / Mozart /
/// Charlie Wilson vs Keri Hilson / Kaylee vs Kylie Minogue).
final class DJRequestResolverTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    /// 2026-12-30 12:00 Pacific.
    private lazy var now: Date = date(2026, 12, 30, 12, 0)

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        var c = DateComponents()
        c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = min
        return cal.date(from: c)!
    }

    private func ms(daysAgo n: Int) -> Double {
        // Noon of the day n days before `now`.
        let d = cal.date(byAdding: .day, value: -n, to: now)!
        return d.timeIntervalSince1970 * 1000
    }

    // MARK: Fixture

    private let newId = "alb-new"
    private lazy var albums: [DJRequestResolver.AlbumRow] = [
        .init(id: newId, name: "New", artist: "K, Le Maestro", songIds: ["s-new-1", "s-new-2"]),
        .init(id: "alb-whip", name: "Whip Music", artist: "K, Le Maestro", songIds: ["s-whip-1"]),
        .init(id: "alb-hue", name: "Hue.", artist: "K, Le Maestro", songIds: ["s-hue-1"]),
        .init(id: "alb-kylie", name: "Fever", artist: "Kylie Minogue", songIds: ["s-fever-1"]),
        .init(id: "alb-keri", name: "No Boys Allowed", artist: "Keri Hilson", songIds: ["s-keri-1"]),
        .init(id: "alb-lyw", name: "Last Year Was Weird, Vol. 2", artist: "Fall Out Boy", songIds: ["s-lyw-1"]),
        .init(id: "alb-ywf", name: "Yesterday Was Forever", artist: "Kovacs", songIds: ["s-ywf-1"]),
        .init(id: "alb-vinyl", name: "Dusk Sessions", artist: "Nia Vale", songIds: ["s-dusk-1"]),
    ]

    /// Dates: New was added 24 days ago (two tracks, both that day); Whip Music and Hue. long ago;
    /// the others are undated (no entry) except Dusk Sessions, which is undated too.
    private lazy var dates: [String: Double] = [
        "s-new-1": ms(daysAgo: 24),
        "s-new-2": ms(daysAgo: 24),
        "s-whip-1": ms(daysAgo: 1_900),
        "s-hue-1": ms(daysAgo: 2_600),
        "s-fever-1": ms(daysAgo: 400),
        "s-lyw-1": ms(daysAgo: 3),
    ]

    private lazy var songs: [DJRequestResolver.SongRow] = [
        .init(id: "t-keri", name: "Knock You Down", artist: "Keri Hilson"),
        .init(id: "t-charlie", name: "Charlie Wilson", artist: "Charlie Wilson"),
    ]

    private let collections: [DJRequestResolver.CollectionRow] = [
        .init(id: "pl-gym", name: "Gym Mix"),
        .init(id: "pl-gymmer", name: "Gym Mixer"),
    ]

    private func resolve(_ text: String, dates d: [String: Double]? = nil,
                         albums a: [DJRequestResolver.AlbumRow]? = nil) -> DJRequestResolver.Outcome {
        DJRequestResolver.resolve(text, albums: a ?? albums, songs: songs, collections: collections,
                                  dates: d ?? dates, now: now, calendar: cal)
    }

    private func isPlay(_ o: DJRequestResolver.Outcome, album id: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(o, .play(.album(id: id)), file: file, line: line)
    }

    private func isAsk(_ o: DJRequestResolver.Outcome, file: StaticString = #filePath, line: UInt = #line) {
        if case .ask = o { return }
        XCTFail("expected .ask, got \(o)", file: file, line: line)
    }

    private func askIds(_ o: DJRequestResolver.Outcome) -> [DJRequestResolver.Target] {
        if case .ask(let c) = o { return c.map(\.target) }
        return []
    }

    // MARK: Utterance table

    func testHeyDJAlbumAddedAFewWeeksAgoPlaysNew() {
        isPlay(resolve("hey dj play that k le maestro album i added a few weeks ago"), album: newId)
    }

    func testSameUtteranceWithMisheardArtistStillPlaysNew() {
        isPlay(resolve("hey dj play that kaylee maestro album i added a few weeks ago"), album: newId)
        isPlay(resolve("hey dj play that k the maestro album i added a few weeks ago"), album: newId)
    }

    func testAlbumWithoutTimeAsksWhenSeveralAlbumsMatch() {
        isAsk(resolve("play the k le maestro album"))
    }

    func testWholeTitleByArtistPlaysIt() {
        isPlay(resolve("play whip music by k le maestro"), album: "alb-whip")
    }

    func testTwoAlbumsInWindowAsk() {
        var more = albums
        more.append(.init(id: "alb-new-2", name: "Blue Season", artist: "K, Le Maestro", songIds: ["s-bs"]))
        var d = dates
        d["s-bs"] = ms(daysAgo: 20)
        isAsk(resolve("play the k le maestro album i added a few weeks ago", dates: d, albums: more))
    }

    func testNoneInWindowAsksWithDates() {
        let o = resolve("play the k le maestro album i added last week")
        isAsk(o)
        if case .ask(let c) = o {
            XCTAssertTrue(c.contains { $0.daysAgo == 24 }, "choices carry the add date")
        }
    }

    func testOnlyUndatedMatchPlays() {
        // Dusk Sessions has no add date at all. It is never dropped: as the only candidate it plays.
        isPlay(resolve("play the nia vale album i added last week"), album: "alb-vinyl")
        isPlay(resolve("play dusk sessions by nia vale"), album: "alb-vinyl")
    }

    func testSameAlbumInTwoSourcesIsOneResult() {
        var more = albums
        more.append(.init(id: "alb-new-copy", name: "New", artist: "K, Le Maestro", songIds: ["s-new-copy"]))
        var d = dates
        d["s-new-copy"] = ms(daysAgo: 24)
        isPlay(resolve("play the k le maestro album i added a few weeks ago", dates: d, albums: more), album: newId)
    }

    func testTitleWithTimeWordsIsATitleNotADate() {
        isPlay(resolve("play last year was weird vol 2"), album: "alb-lyw")
        isPlay(resolve("play yesterday was forever"), album: "alb-ywf")
    }

    func testKaylieMinogueArtistNeverMatchesKMaestro() {
        // "Kaylee" is one strong edit-tier away from "Kylie"; K, Le Maestro is nowhere near.
        // One album by the artist: the artist plays, and the album does not compete with it.
        XCTAssertEqual(resolve("play kaylee minogue"), .play(.artist(name: "Kylie Minogue")))
    }

    func testTheMaestroNeverReachesKLeMaestro() {
        let o = resolve("play the maestro")
        XCTAssertFalse(askIds(o).contains(.album(id: newId)))
        XCTAssertEqual(o, .none)
    }

    func testAbsentArtistIsNone() {
        XCTAssertEqual(resolve("play mozart"), .none)
    }

    /// With the song titled "Charlie Wilson" removed, nothing in the catalog is Charlie Wilson. Keri Hilson
    /// shares his sound key but is six edits away, beyond the weak tier, so the answer is none (not a play,
    /// and not an offer of Keri). Removing the distance cap on weak artists would make this ask.
    func testCharlieWilsonNeverPlaysKeriHilson() {
        let withoutCharlie = songs.filter { $0.id != "t-charlie" }
        XCTAssertEqual(resolveWith("play charlie wilson", albums: albums, songs: withoutCharlie,
                                   collections: collections, dates: dates), .none)
    }

    func testHeyDJAloneOrSilenceNeverPlays() {
        XCTAssertEqual(resolve("hey dj"), .none)
        XCTAssertEqual(resolve(""), .none)
        XCTAssertEqual(resolve("   "), .none)
    }

    // MARK: Time windows

    func testEachTimePhraseWindow() {
        let win: [(String, ClosedRange<Int>?)] = [
            ("today", 0...0), ("yesterday", 1...1), ("the other day", 1...7), ("last week", 5...16),
            ("a couple of weeks", 9...24), ("a few weeks", 12...56), ("last month", 20...65),
            ("a few months", 50...190),
        ]
        for (phrase, expected) in win {
            XCTAssertEqual(DJRequestResolver.parse("play that album i added \(phrase) ago").window, expected, phrase)
            XCTAssertEqual(DJRequestResolver.parse("play that album \(phrase)").window, expected, phrase)
        }
    }

    func testRecentlyIsNewestNotAWindow() {
        let p = DJRequestResolver.parse("play the album i added recently")
        XCTAssertTrue(p.newest)
        XCTAssertNil(p.window)
        XCTAssertEqual(p.kind, .album)
        XCTAssertEqual(p.text, "")
    }

    func testShuffleFlag() {
        XCTAssertTrue(DJRequestResolver.parse("shuffle the k le maestro album").shuffle)
        XCTAssertFalse(DJRequestResolver.parse("play whip music").shuffle)
    }

    func testSomethingByIsArtistKind() {
        XCTAssertEqual(DJRequestResolver.parse("play something by k le maestro").kind, .artist)
        XCTAssertEqual(DJRequestResolver.parse("play some kylie minogue").kind, .artist)
    }

    // MARK: Month and DST boundaries (calendar days, not 24-hour spans)

    func testYesterdayAcrossMonthBoundary() {
        // now = 2027-01-01 09:00; added 2026-12-31 23:50 → "yesterday", even though only ~9 hours apart.
        let nowJan = date(2027, 1, 1, 9, 0)
        let added = date(2026, 12, 31, 23, 50).timeIntervalSince1970 * 1000
        let rows = [DJRequestResolver.AlbumRow(id: "alb-ny", name: "Turning", artist: "Ivo Lam", songIds: ["s-t"])]
        let o = DJRequestResolver.resolve("play the ivo lam album i added yesterday", albums: rows, songs: [],
                                          collections: [], dates: ["s-t": added], now: nowJan, calendar: cal)
        isPlay(o, album: "alb-ny")
    }

    func testYesterdayAcrossSpringForwardDST() {
        // 2026-03-08 is the US spring-forward day (a 23-hour day). Added 23:50 on the 9th, now 00:10 on the 10th.
        let nowDST = date(2026, 3, 10, 0, 10)
        let added = date(2026, 3, 9, 23, 50).timeIntervalSince1970 * 1000
        let rows = [DJRequestResolver.AlbumRow(id: "alb-dst", name: "Clock", artist: "Ivo Lam", songIds: ["s-c"])]
        let o = DJRequestResolver.resolve("play the ivo lam album i added yesterday", albums: rows, songs: [],
                                          collections: [], dates: ["s-c": added], now: nowDST, calendar: cal)
        isPlay(o, album: "alb-dst")
    }

    func testDaysAgoCountsCalendarDaysAcrossDST() {
        // 2026-03-07 noon to 2026-03-10 noon is 3 calendar days, though it spans one 23-hour day.
        let a = date(2026, 3, 7, 12, 0).timeIntervalSince1970 * 1000
        XCTAssertEqual(DJRequestResolver.daysAgo(a, now: date(2026, 3, 10, 12, 0), calendar: cal), 3)
    }

    // MARK: Dedupe and tiers

    func testStrongArtistTiers() {
        XCTAssertEqual(DJRequestResolver.artistTier("kayleemaestro", keys: ["klemaestro"]), .strong)
        XCTAssertEqual(DJRequestResolver.artistTier("kthemaestro", keys: ["klemaestro"]), .strong)
        XCTAssertEqual(DJRequestResolver.artistTier("klemaestro", keys: ["klemaestro"]), .exact)
        XCTAssertNil(DJRequestResolver.artistTier("themaestro", keys: ["klemaestro"]))
        XCTAssertNil(DJRequestResolver.artistTier("maestro", keys: ["klemaestro"]))
    }

    func testCollaborationLeadNameMatches() {
        let keys = DJRequestResolver.artistKeys("K, Le Maestro & Riian Raquel")
        XCTAssertEqual(DJRequestResolver.artistTier("klemaestro", keys: keys), .exact)
        // The resolver compacts the request before matching; the tier takes the compact form.
        XCTAssertEqual(DJRequestResolver.artistTier("kayleemaestro", keys: keys), .strong)
    }

    /// "bracklane" is a WEAK artist match for "Brakeline" (same sound key, three edits, past the budget of two).
    /// A one-word request never gets a weak match, so it is none. Removing the one-word rule would offer Brakeline.
    func testOneWordOnlyExactOrStrong() {
        let rows = [DJRequestResolver.AlbumRow(id: "alb-fog", name: "Fog", artist: "Brakeline", songIds: [])]
        XCTAssertEqual(resolve("play bracklane", albums: rows), .none)
    }

    func testSongKindPlaysOneSong() {
        let o = resolve("play the song knock you down by keri hilson", albums: [])
        XCTAssertEqual(o, .play(.song(id: "t-keri")))
    }

    /// "Gym Mix" is an exact name; "Gym Mixer" only starts with it. The playlist plays, with no question.
    func testCollectionKind() {
        XCTAssertEqual(resolve("play the playlist gym mix"), .play(.collection(id: "pl-gym")))
    }

    private func isAskOrPlayCollection(_ o: DJRequestResolver.Outcome, id: String) {
        switch o {
        case .play(let t): XCTAssertEqual(t, .collection(id: id))
        case .ask(let c): XCTAssertTrue(c.map(\.target).contains(.collection(id: id)))
        case .none: XCTFail("expected a collection match")
        }
    }

    // MARK: Matching rules from the Siri review (each fails without its fix)

    private func resolveWith(_ text: String, albums a: [DJRequestResolver.AlbumRow] = [],
                             songs sg: [DJRequestResolver.SongRow] = [],
                             collections c: [DJRequestResolver.CollectionRow] = [],
                             dates d: [String: Double] = [:]) -> DJRequestResolver.Outcome {
        DJRequestResolver.resolve(text, albums: a, songs: sg, collections: c, dates: d, now: now, calendar: cal)
    }

    /// "play yesterday" is a title first. Two songs were added yesterday; the title "Yesterday" wins over the
    /// date. Without the title-first step both songs are candidates and the answer asks.
    func testPlayYesterdayIsTheTitleNotTheDate() {
        let sg = [DJRequestResolver.SongRow(id: "sng_1a2b3c4d5e6f", name: "Yesterday", artist: "Kovacs"),
                  DJRequestResolver.SongRow(id: "sng_2b3c4d5e6f70", name: "Sunrise", artist: "Ibe Marsh")]
        let d = ["sng_1a2b3c4d5e6f": ms(daysAgo: 1), "sng_2b3c4d5e6f70": ms(daysAgo: 1)]
        XCTAssertEqual(resolveWith("play yesterday", songs: sg, dates: d), .play(.song(id: "sng_1a2b3c4d5e6f")))
    }

    /// "play On My Mama" keeps its leading "on" and "my". The song "Mama" is also in the catalog; without the
    /// longest-first literal that keeps "on", the request plays Mama.
    func testPlayOnMyMamaKeepsItsLeadingWords() {
        let sg = [DJRequestResolver.SongRow(id: "sng_3c4d5e6f7081", name: "On My Mama", artist: "Lena Dove"),
                  DJRequestResolver.SongRow(id: "sng_4d5e6f708192", name: "Mama", artist: "Vio Reyes")]
        XCTAssertEqual(resolveWith("play On My Mama", songs: sg), .play(.song(id: "sng_3c4d5e6f7081")))
    }

    /// "home by Drake": the song "Home" by Drake is an exact title; the album "Homecoming" only starts with
    /// "home". The exact song wins. Without quality ranking across kinds, the loose album plays.
    func testExactSongBeatsLooseAlbum() {
        let al = [DJRequestResolver.AlbumRow(id: "alb-home", name: "Homecoming", artist: "Drake", songIds: [])]
        let sg = [DJRequestResolver.SongRow(id: "sng_5e6f70819203", name: "Home", artist: "Drake")]
        XCTAssertEqual(resolveWith("play home by Drake", albums: al, songs: sg),
                       .play(.song(id: "sng_5e6f70819203")))
    }

    /// "Jolene" the song beats the artist Joleen (a strong artist match). Artists now compete with albums and
    /// songs on one scale, so without that the artist's album would win.
    /// Corrected: the old test (a song beating a strong artist) passed without any fix. The kind-scoped
    /// case is the one that needs one: "the song Jolene" must not stop at the same-named album.
    func testSongKindWithSameNamedAlbumAndStrongArtistPlaysTheSong() {
        let al = [DJRequestResolver.AlbumRow(id: "alb-hits", name: "Jolene", artist: "Joleen", songIds: [])]
        let sg = [DJRequestResolver.SongRow(id: "sng_6f708192a3b4", name: "Jolene", artist: "Dolly Parton")]
        XCTAssertEqual(resolveWith("play the song Jolene", albums: al, songs: sg),
                       .play(.song(id: "sng_6f708192a3b4")))
    }

    /// "play Gym Mix" with no "playlist" word still finds the playlist.
    func testPlayGymMixWithoutTheWordPlaylist() {
        XCTAssertEqual(resolveWith("play Gym Mix", collections: collections), .play(.collection(id: "pl-gym")))
    }

    /// "something by Drake": "Drake" and "Drake feat. Future" are one artist under the lead name. Without grouping
    /// by lead, the two exact matches ask forever.
    func testSomethingByDrakeGroupsCollaborationsUnderTheLead() {
        let al = [DJRequestResolver.AlbumRow(id: "alb-h", name: "Homecoming", artist: "Drake", songIds: []),
                  DJRequestResolver.AlbumRow(id: "alb-hl", name: "Hotline", artist: "Drake feat. Future", songIds: [])]
        XCTAssertEqual(resolveWith("something by Drake", albums: al), .play(.artist(name: "Drake")))
    }

    /// "Pocket Change" and "Track Star" are titles: the kind word inside the title does not narrow the search.
    /// Without the title-first step, "pocket" reads as a playlist kind and "track" as a song kind, and both fail.
    func testKindWordInsideATitleIsNotAKind() {
        let sg = [DJRequestResolver.SongRow(id: "sng_7081929304a5", name: "Pocket Change", artist: "Ivo Lane"),
                  DJRequestResolver.SongRow(id: "sng_8192a3b4c5d6", name: "Track Star", artist: "Ivo Lane")]
        XCTAssertEqual(resolveWith("play Pocket Change", songs: sg), .play(.song(id: "sng_7081929304a5")))
        XCTAssertEqual(resolveWith("play Track Star", songs: sg), .play(.song(id: "sng_8192a3b4c5d6")))
    }

    /// "the playlist Gym Mix" plays Gym Mix. "Gym Mixer" only starts with the request, so it is strong, not exact.
    func testExactPlaylistNameWinsOverLongerName() {
        XCTAssertEqual(resolveWith("the playlist Gym Mix", collections: collections),
                       .play(.collection(id: "pl-gym")))
    }
}
