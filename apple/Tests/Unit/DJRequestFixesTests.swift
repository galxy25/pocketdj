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

    /// "Drake" and "Drake & Future" are one artist: "play drake" plays the artist and does not ask between them.
    func testDrakeAndDrakeAndFuturePlaysTheArtistWithoutAsking() {
        let albums = [
            DJRequestResolver.AlbumRow(id: "alb-d1", name: "Scorpion", artist: "Drake", songIds: []),
            DJRequestResolver.AlbumRow(id: "alb-d2", name: "Collab", artist: "Drake & Future", songIds: []),
        ]
        XCTAssertEqual(resolve("play drake", albums: albums), .play(.artist(name: "Drake")))
    }

    /// Saying "album" plays the album, even when its artist has only that one album.
    func testSayingAlbumPlaysTheAlbumOfAOneAlbumArtist() {
        let albums = [DJRequestResolver.AlbumRow(id: "alb-views", name: "Views", artist: "Drake", songIds: [])]
        XCTAssertEqual(resolve("play the album views", albums: albums), .play(.album(id: "alb-views")))
    }
}
