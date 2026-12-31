import XCTest
@testable import PocketDJ

/// The cover-art matcher is deliberately tight: a wrong cover is worse than a blank one.
final class TightCoverMatchTests: XCTestCase {

    func testAcceptsTheSameSongAfterNormalCleanup() {
        XCTAssertTrue(TightCoverMatch.matches(title: "Café Blues", artist: "Ray Charles",
                                              candidateTitle: "Cafe Blues", candidateArtist: "ray charles"))
        XCTAssertTrue(TightCoverMatch.matches(title: "Hey Jude (Original)", artist: "The Beatles",
                                              candidateTitle: "Hey Jude", candidateArtist: "The Beatles"))
    }

    func testAcceptsWhenTheVersionMarkersAgree() {
        XCTAssertTrue(TightCoverMatch.matches(title: "Song (Live)", artist: "A",
                                              candidateTitle: "Song - Live", candidateArtist: "A"))
        XCTAssertTrue(TightCoverMatch.matches(title: "Track (Remastered 2011)", artist: "A",
                                              candidateTitle: "Track (2011 Remaster)", candidateArtist: "A"))
        // A marker-like word inside the title itself is part of the title, not a version.
        XCTAssertTrue(TightCoverMatch.matches(title: "Live and Let Die", artist: "Paul McCartney",
                                              candidateTitle: "Live and Let Die", candidateArtist: "Paul McCartney"))
    }

    func testRejectsADifferentArtist() {
        XCTAssertFalse(TightCoverMatch.matches(title: "Song", artist: "Artist A",
                                               candidateTitle: "Song", candidateArtist: "Artist B"))
        XCTAssertFalse(TightCoverMatch.matches(title: "Song", artist: "Artist",
                                               candidateTitle: "Song", candidateArtist: "Artist feat. Someone"))
    }

    func testRejectsADifferentTitle() {
        XCTAssertFalse(TightCoverMatch.matches(title: "Song", artist: "A",
                                               candidateTitle: "Other Song", candidateArtist: "A"))
    }

    func testRejectsADifferentVersion() {
        XCTAssertFalse(TightCoverMatch.matches(title: "Song", artist: "A",
                                               candidateTitle: "Song (Live)", candidateArtist: "A"))
        XCTAssertFalse(TightCoverMatch.matches(title: "Song (Remix)", artist: "A",
                                               candidateTitle: "Song", candidateArtist: "A"))
        XCTAssertFalse(TightCoverMatch.matches(title: "Song (Instrumental)", artist: "A",
                                               candidateTitle: "Song (Clean)", candidateArtist: "A"))
    }

    func testEmptyTitleOrArtistNeverMatches() {
        XCTAssertFalse(TightCoverMatch.matches(title: "", artist: "A", candidateTitle: "", candidateArtist: "A"))
        XCTAssertFalse(TightCoverMatch.matches(title: "Song", artist: "", candidateTitle: "Song", candidateArtist: ""))
    }
    // MARK: wrong-cover reject cases (a different album or a different version never matches)

    func testRejectsDifferentParentheticalEditionTitles() {
        // The old cleanup dropped every parenthetical, so these collapsed to the same string.
        XCTAssertFalse(TightCoverMatch.matches(title: "Weezer (Blue Album)", artist: "Weezer",
                                               candidateTitle: "Weezer (Green Album)", candidateArtist: "Weezer"))
    }

    func testRejectsDifferentVolumeNumbers() {
        XCTAssertFalse(TightCoverMatch.matches(title: "Best (Vol. 1)", artist: "Artist",
                                               candidateTitle: "Best (Vol. 2)", candidateArtist: "Artist"))
    }

    func testRejectsDifferentNonLatinTitles() {
        XCTAssertFalse(TightCoverMatch.matches(title: "Альбом 2", artist: "Исполнитель",
                                               candidateTitle: "Другой 2", candidateArtist: "Исполнитель"))
    }

    func testTwoDifferentNonLatinTitlesDoNotBothReduceToEmpty() {
        // Letters in any script survive the cover key, so these are never the empty string.
        XCTAssertFalse(TightCoverMatch.key("东京").isEmpty)
        XCTAssertNotEqual(TightCoverMatch.key("东京"), TightCoverMatch.key("北京"))
        XCTAssertFalse(TightCoverMatch.matches(title: "东京", artist: "歌手",
                                               candidateTitle: "北京", candidateArtist: "歌手"))
    }

    func testEmptyKeyNeverMatchesEvenWhenBothSidesAreSymbols() {
        XCTAssertTrue(TightCoverMatch.key("!!!").isEmpty)
        XCTAssertFalse(TightCoverMatch.matches(title: "!!!", artist: "A",
                                               candidateTitle: "???", candidateArtist: "A"))
    }

    func testIgnoresOnlyListedEditionTails() {
        // "(Deluxe)" and "(Remastered)" are edition words: they do not change the album key.
        XCTAssertEqual(TightCoverMatch.key("Album (Deluxe Edition)"), TightCoverMatch.key("Album"))
        // A bracket that is not an edition word is kept, so it keeps the album apart.
        XCTAssertNotEqual(TightCoverMatch.key("Album (Blue)"), TightCoverMatch.key("Album"))
    }
}

/// Which played catalog track may save its cover for OUR album (`ArtworkCertainty`).
final class CertainCatalogMatchTests: XCTestCase {

    @MainActor
    private func certainty(songId: String = "sng_1", ownID: String? = nil, playedID: String = "999",
                           songTitle: String = "Song X", playedTitle: String = "Song X",
                           playedAlbum: String?) -> ArtworkCertainty {
        AppleMusicPlaybackProvider.artworkCertainty(
            songId: songId, ownStoreID: ownID, playedStoreID: playedID,
            songTitle: songTitle, songArtist: "Artist",
            playedTitle: playedTitle, playedArtist: "Artist",
            playedAlbumTitle: playedAlbum)
    }

    @MainActor
    func testOwnCatalogIdStillNeedsTheSameAlbum() {
        // The own id proves the SONG, not the album: the album title must match ours.
        let same = certainty(ownID: "111", playedID: "111", playedAlbum: "Abbey Road")
        XCTAssertEqual(same, .ownCatalogId(catalogAlbumTitle: "Abbey Road"))
        XCTAssertTrue(same.mayStoreAlbumCover(ourAlbumTitle: "Abbey Road"))
        // The same song on a compilation, with its own id: not saved for our album.
        XCTAssertFalse(certainty(ownID: "111", playedID: "111", playedAlbum: "Greatest Hits")
            .mayStoreAlbumCover(ourAlbumTitle: "Abbey Road"))
        // Own id but no album title: not saved.
        XCTAssertFalse(certainty(ownID: "111", playedID: "111", playedAlbum: nil)
            .mayStoreAlbumCover(ourAlbumTitle: "Abbey Road"))
    }

    @MainActor
    func testSameTitleAndArtistOnGreatestHitsIsNotCertainForOurAlbum() {
        // "Song X" by the same artist, but the played track is from a compilation.
        let c = certainty(playedAlbum: "Greatest Hits")
        XCTAssertFalse(c.mayStoreAlbumCover(ourAlbumTitle: "Abbey Road"))
    }

    @MainActor
    func testAmSongIsExemptFromTheAlbumCheck() {
        // An am: song's album record came from its own catalog id, so "Greatest Hits" is saved.
        let c = certainty(songId: "am:123", ownID: "123", playedID: "123", playedAlbum: "Greatest Hits")
        XCTAssertEqual(c, .amSong)
        XCTAssertTrue(c.mayStoreAlbumCover(ourAlbumTitle: "Abbey Road"))
    }

    @MainActor
    func testSameAlbumWithDeluxeEditionIsCertain() {
        let c1 = certainty(playedAlbum: "Album")
        XCTAssertTrue(c1.mayStoreAlbumCover(ourAlbumTitle: "Album (Deluxe Edition)"))
        let c2 = certainty(playedAlbum: "Album (Deluxe Edition)")
        XCTAssertTrue(c2.mayStoreAlbumCover(ourAlbumTitle: "Album"))
    }

    @MainActor
    func testMissingAlbumTitleIsNotCertain() {
        XCTAssertFalse(certainty(playedAlbum: nil).mayStoreAlbumCover(ourAlbumTitle: "Album"))
        XCTAssertFalse(certainty(playedAlbum: "").mayStoreAlbumCover(ourAlbumTitle: "Album"))
    }

    @MainActor
    func testLooseFirstSearchHitIsNeverCertain() {
        // Different id and a different title: a loose first-search result.
        let c = certainty(ownID: "111", playedID: "222", playedTitle: "Song Two", playedAlbum: "Album")
        XCTAssertEqual(c, .loose)
        XCTAssertFalse(c.mayStoreAlbumCover(ourAlbumTitle: "Album"))
    }

    @MainActor
    func testDifferentParentheticalAlbumIsNotTheSameAlbum() {
        // "(Blue Album)" must not be saved as "(Green Album)".
        let c = certainty(playedAlbum: "Weezer (Green Album)")
        XCTAssertFalse(c.mayStoreAlbumCover(ourAlbumTitle: "Weezer (Blue Album)"))
    }
}

/// Album naming: near-misses of ONE album agree; different releases of the same songs do not.
final class AlbumKeyMatchTests: XCTestCase {

    func testNamingNearMissesOfTheSameAlbumMatch() {
        XCTAssertTrue(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X - EP"))
        XCTAssertTrue(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X (Deluxe Version)"))
        XCTAssertTrue(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X (Super Deluxe Edition)",
                                                  catalogAlbumTitle: "X (Super Deluxe)"))
        XCTAssertTrue(TightCoverMatch.isSameAlbum(ourAlbumTitle: "B'Day (Deluxe Edition)",
                                                  catalogAlbumTitle: "B'Day Deluxe Edition"))
    }

    func testSingleOfTheSameNameIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X - Single"))
    }

    func testKaraokeEditionIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X (Karaoke Edition)"))
    }

    func testInstrumentalsIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X (Instrumentals)"))
    }

    func testCommentaryAlbumIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(
            ourAlbumTitle: "Kind of Blue",
            catalogAlbumTitle: "Track by Track Commentary: Blue Train on Kind of Blue"))
    }

    func testDJMixIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X (DJ Mix)"))
    }

    func testLiveIsNotTheAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: "X (Live)"))
    }

    func testDifferentParentheticalAlbumsAreNotTheSame() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "Weezer (Blue Album)",
                                                   catalogAlbumTitle: "Weezer (Green Album)"))
    }

    func testMissingOrEmptyAlbumTitleIsNeverTheSameAlbum() {
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: nil))
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "X", catalogAlbumTitle: ""))
        XCTAssertFalse(TightCoverMatch.isSameAlbum(ourAlbumTitle: "", catalogAlbumTitle: ""))
    }

    func testAlbumLookupMatchesNamingVariantsButNotOtherReleases() {
        XCTAssertTrue(TightCoverMatch.matchesAlbum(title: "B'Day (Deluxe Edition)", artist: "Beyoncé",
                                                   candidateTitle: "B'Day", candidateArtist: "Beyonce"))
        XCTAssertFalse(TightCoverMatch.matchesAlbum(title: "X", artist: "A",
                                                    candidateTitle: "X - Single", candidateArtist: "A"))
    }
}
