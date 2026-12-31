import XCTest
@testable import PocketDJ

/// `DJRequestResolver` ties, date-window edges and misheard names. Complements
/// `DJRequestResolverTests` (utterance table) with cases that pin the decision rule itself:
/// a tie asks, a date picks the one copy inside its window, and the window edges are exact.
/// Fixed "now" (2026-12-31 noon, Pacific) and sng_ song ids throughout.
final class DJRequestTiesAndWindowTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    private lazy var now: Date = {
        var c = DateComponents()
        c.year = 2026; c.month = 12; c.day = 31; c.hour = 12; c.minute = 0
        return cal.date(from: c)!
    }()

    /// Noon of the day `n` days before `now`, in epoch milliseconds.
    private func ms(daysAgo n: Int) -> Double {
        cal.date(byAdding: .day, value: -n, to: now)!.timeIntervalSince1970 * 1000
    }

    private func album(_ id: String, _ name: String, _ artist: String, _ songIds: [String]) -> DJRequestResolver.AlbumRow {
        .init(id: id, name: name, artist: artist, songIds: songIds)
    }

    private func resolve(_ text: String,
                         albums: [DJRequestResolver.AlbumRow] = [],
                         songs: [DJRequestResolver.SongRow] = [],
                         dates: [String: Double] = [:]) -> DJRequestResolver.Outcome {
        DJRequestResolver.resolve(text, albums: albums, songs: songs, collections: [],
                                  dates: dates, now: now, calendar: cal)
    }

    private func askTargets(_ o: DJRequestResolver.Outcome) -> [DJRequestResolver.Target] {
        if case .ask(let c) = o { return c.map(\.target) }
        return []
    }

    // MARK: Ties

    /// Two albums by one artist, both added 20 days ago (inside "a few weeks"): a tie, so ask.
    /// Removing the "several inside the window: ask" branch would play one of them.
    func testTwoAlbumsAddedTheSameDayInWindowAskNotPlay() {
        let albums = [
            album("alb_sunset", "Sunset", "Ren Vale", ["sng_1a2b3c4d5e6f"]),
            // Same title, a different credit: a real tie. ("Sunset Park" was a strong prefix match, not a tie.)
            album("alb_park", "Sunset", "Ren Vale feat. Lio", ["sng_2b3c4d5e6f70"]),
        ]
        let dates = ["sng_1a2b3c4d5e6f": ms(daysAgo: 20), "sng_2b3c4d5e6f70": ms(daysAgo: 20)]
        let o = resolve("play sunset by ren vale i added a few weeks ago", albums: albums, dates: dates)
        let targets = askTargets(o)
        XCTAssertEqual(targets.count, 2, "a tie must ask with both candidates, got \(o)")
        XCTAssertTrue(targets.contains(.album(id: "alb_sunset")), "\(o)")
        XCTAssertTrue(targets.contains(.album(id: "alb_park")), "\(o)")
    }

    /// Two songs with the same title by different artists, no time words: nothing says which one, so ask.
    /// Removing the "no time words and several: ask" branch would play whichever sorts first.
    func testSameTitleSongsByTwoArtistsWithoutTimeAsk() {
        let songs = [
            DJRequestResolver.SongRow(id: "sng_4d5e6f708192", name: "Rain Check", artist: "Mira Holt"),
            DJRequestResolver.SongRow(id: "sng_5e6f70819203", name: "Rain Check", artist: "Dez Orr"),
        ]
        let o = resolve("play rain check", songs: songs)
        let targets = askTargets(o)
        XCTAssertEqual(targets.count, 2, "got \(o)")
        XCTAssertTrue(targets.contains(.song(id: "sng_4d5e6f708192")), "got \(o)")
        XCTAssertTrue(targets.contains(.song(id: "sng_5e6f70819203")), "got \(o)")
    }

    // MARK: Dates pick between matches

    /// Same title, two artists: one was added 8 days ago, the other 40 days ago. "last week" (5–16 days)
    /// has exactly one copy inside it, so that copy plays. Removing the window filter would ask instead.
    func testDateWindowPicksTheOneCopyInsideIt() {
        let songs = [
            DJRequestResolver.SongRow(id: "sng_4d5e6f708192", name: "Rain Check", artist: "Mira Holt"),
            DJRequestResolver.SongRow(id: "sng_5e6f70819203", name: "Rain Check", artist: "Dez Orr"),
        ]
        let dates = ["sng_4d5e6f708192": ms(daysAgo: 8), "sng_5e6f70819203": ms(daysAgo: 40)]
        XCTAssertEqual(resolve("play rain check last week", songs: songs, dates: dates),
                       .play(.song(id: "sng_4d5e6f708192")))
    }

    /// "a few weeks" is 12–56 days. Added 11 days ago is outside it, so the request asks (nearest first)
    /// rather than playing. Removing the lower bound would play it.
    func testAddedElevenDaysAgoIsNotAFewWeeks() {
        let albums = [album("alb_glass", "Glass", "Ibe Marsh", ["sng_3c4d5e6f7081"])]
        let o = resolve("play glass by ibe marsh a few weeks ago",
                        albums: albums, dates: ["sng_3c4d5e6f7081": ms(daysAgo: 11)])
        XCTAssertEqual(askTargets(o), [.album(id: "alb_glass")], "outside the window must ask, got \(o)")
        if case .play = o { XCTFail("11 days is outside 'a few weeks' and must not play") }
    }

    /// The same album at 12 days is the first day of "a few weeks": it plays. Pairs with the test above,
    /// so the boundary is pinned from both sides.
    func testAddedTwelveDaysAgoIsAFewWeeks() {
        let albums = [album("alb_glass", "Glass", "Ibe Marsh", ["sng_3c4d5e6f7081"])]
        XCTAssertEqual(resolve("play glass by ibe marsh a few weeks ago",
                               albums: albums, dates: ["sng_3c4d5e6f7081": ms(daysAgo: 12)]),
                       .play(.album(id: "alb_glass")))
    }

    // MARK: Misheard names

    /// "rain chek" (one letter dropped) and "mira hold" (one letter off) still find the song: the title is
    /// within the edit budget, and the artist is a strong match (same first sound, within 2 edits).
    /// Removing the fuzzy title or artist tier would make this .none.
    func testMishearingOfSongAndArtistStillPlays() {
        let songs = [DJRequestResolver.SongRow(id: "sng_4d5e6f708192", name: "Rain Check", artist: "Mira Holt")]
        XCTAssertEqual(resolve("play rain chek by mira hold", songs: songs),
                       .play(.song(id: "sng_4d5e6f708192")))
    }

    // MARK: No match

    /// Nothing in the catalog resembles the request, so the answer is .none and nothing is offered.
    /// Removing the fallback to "none" (for example, returning the nearest album) would fail this.
    func testNothingResemblingTheRequestIsNone() {
        let albums = [album("alb_glass", "Glass", "Ibe Marsh", ["sng_3c4d5e6f7081"])]
        let songs = [DJRequestResolver.SongRow(id: "sng_4d5e6f708192", name: "Rain Check", artist: "Mira Holt")]
        XCTAssertEqual(resolve("play zzqxv wyrmbleth", albums: albums, songs: songs,
                               dates: ["sng_3c4d5e6f7081": ms(daysAgo: 3)]),
                       .none)
    }
}
