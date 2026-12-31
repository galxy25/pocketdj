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
}
