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

/// Which played catalog track may save its artwork for the album (`onArtwork` certain flag).
final class CertainCatalogMatchTests: XCTestCase {

    @MainActor
    func testOwnCatalogIdIsCertainEvenWhenTitlesDiffer() {
        XCTAssertTrue(AppleMusicPlaybackProvider.isCertainCatalogMatch(
            ownStoreID: "111", playedStoreID: "111",
            songTitle: "Song", songArtist: "A", playedTitle: "Other", playedArtist: "B"))
    }

    @MainActor
    func testLooseFirstSearchHitIsNotCertain() {
        // The search returned a different song's track (a different id, a different title).
        XCTAssertFalse(AppleMusicPlaybackProvider.isCertainCatalogMatch(
            ownStoreID: "111", playedStoreID: "222",
            songTitle: "Song", songArtist: "A", playedTitle: "Song Two", playedArtist: "A"))
    }

    @MainActor
    func testStrictMatchWithADifferentIdIsCertain() {
        XCTAssertTrue(AppleMusicPlaybackProvider.isCertainCatalogMatch(
            ownStoreID: nil, playedStoreID: "333",
            songTitle: "Café Blues", songArtist: "Ray Charles", playedTitle: "Cafe Blues", playedArtist: "Ray Charles"))
    }

    @MainActor
    func testWrongVersionFromSearchIsNotCertain() {
        XCTAssertFalse(AppleMusicPlaybackProvider.isCertainCatalogMatch(
            ownStoreID: nil, playedStoreID: "444",
            songTitle: "Song", songArtist: "A", playedTitle: "Song (Live)", playedArtist: "A"))
    }
}
