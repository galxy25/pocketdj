import XCTest
@testable import PocketDJ

/// Ask the DJ review fixes (artist-first, kind-scoped titles, whole joined credits). Each test fails without its fix.
final class DJRequestFixesTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }

    private var now: Date {
        cal.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 12))!
    }

    private func resolve(_ text: String,
                         albums: [DJRequestResolver.AlbumRow] = [],
                         songs: [DJRequestResolver.SongRow] = [],
                         collections: [DJRequestResolver.CollectionRow] = []) -> DJRequestResolver.Outcome {
        DJRequestResolver.resolve(text, albums: albums, songs: songs, collections: collections,
                                  dates: [:], now: now, calendar: cal)
    }

    /// B: "play Drake" with only artist-name matches plays the artist, not three albums to choose from.
    func testPlayArtistNameWithSeveralAlbumsPlaysTheArtist() {
        let albums = [
            DJRequestResolver.AlbumRow(id: "alb-d1", name: "Scorpion", artist: "Drake", songIds: []),
            DJRequestResolver.AlbumRow(id: "alb-d2", name: "Views", artist: "Drake", songIds: []),
            DJRequestResolver.AlbumRow(id: "alb-d3", name: "Take Care", artist: "Drake", songIds: []),
        ]
        XCTAssertEqual(resolve("play drake", albums: albums), .play(.artist(name: "Drake")))
    }

    /// C: "the song Jolene" plays the song even though an album of the same title exists.
    func testPlaySongKindWinsOverSameNamedAlbum() {
        let albums = [DJRequestResolver.AlbumRow(id: "alb-hits", name: "Jolene", artist: "Joleen", songIds: [])]
        let songs = [DJRequestResolver.SongRow(id: "sng_6f708192a3b4", name: "Jolene", artist: "Dolly Parton")]
        XCTAssertEqual(resolve("play the song Jolene", albums: albums, songs: songs),
                       .play(.song(id: "sng_6f708192a3b4")))
    }

    /// C: "the playlist Thriller" with only a song named Thriller says nothing was found; it does not play the song.
    func testPlaylistKindWithOnlyASongOfThatNameSaysNone() {
        let songs = [DJRequestResolver.SongRow(id: "sng_7a8b9c0d1e2f", name: "Thriller", artist: "Michael Jackson")]
        XCTAssertEqual(resolve("play the playlist Thriller", songs: songs), .none)
    }

    /// G: a joined credit that exists as a whole artist is its own artist group; it does not fold into the lead.
    func testWholeJoinedCreditIsItsOwnArtistGroup() {
        let index = DJRequestResolver.Index(
            albums: [DJRequestResolver.AlbumRow(id: "alb-sg", name: "Bridge", artist: "Simon and Garfunkel", songIds: [])],
            songs: [DJRequestResolver.SongRow(id: "sng_1a2b3c4d5e6f", name: "Scarborough", artist: "Simon")])
        XCTAssertEqual(index.groupKey("Simon and Garfunkel"), IntentSongMatcher.compact("Simon and Garfunkel"))
        XCTAssertEqual(index.groupKey("Simon"), IntentSongMatcher.compact("Simon"))
        XCTAssertEqual(index.artistGroups.count, 2)
    }

    /// G: a joined credit with no whole match still splits to its lead, as before.
    func testUnmatchedJoinedCreditStillGroupsUnderItsLead() {
        let index = DJRequestResolver.Index(
            albums: [DJRequestResolver.AlbumRow(id: "alb-d", name: "Collab", artist: "Drake and Future", songIds: [])],
            songs: [DJRequestResolver.SongRow(id: "sng_1a2b3c4d5e6f", name: "Hotline", artist: "Drake")])
        XCTAssertEqual(index.groupKey("Drake and Future"), IntentSongMatcher.compact("Drake"))
        XCTAssertEqual(index.artistGroups.count, 1)
    }
}
