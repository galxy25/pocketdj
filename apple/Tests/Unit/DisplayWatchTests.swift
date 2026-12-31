import XCTest
@testable import PocketDJ

/// The display watch's timing and the comparer rules changed by review: variant ids, titles only
/// when the layer names no song, the follow-up look, and no comparison while Mix plays.
/// No simulator, no UI: the watch is driven with `tick(_:)` and fake sources.
@MainActor
final class DisplayWatchTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    // MARK: Comparer rules

    func testVariantIdIsTheSameSong() {
        let model = DisplayLayer(songId: "sng_1a7f6bc854af", title: "Pulse", coverAlbumId: nil, at: t0)
        let audio = DisplayLayer(songId: "sng_1a7f6bc854af_clean", title: nil, coverAlbumId: nil, at: t0)
        XCTAssertEqual(DisplayComparer.compare(model: model, audio: audio, card: nil, widget: nil,
                                               shown: [], visible: []), [])
    }

    func testDifferentSongIsStillAMismatchWhenAVariantIsInvolved() {
        let model = DisplayLayer(songId: "sng_1a7f6bc854af", title: "Pulse", coverAlbumId: nil, at: t0)
        let audio = DisplayLayer(songId: "sng_2b8e7d965bbf_clean", title: nil, coverAlbumId: nil, at: t0)
        let findings = DisplayComparer.compare(model: model, audio: audio, card: nil, widget: nil,
                                               shown: [], visible: [])
        XCTAssertEqual(findings.map(\.field), [.song])
    }

    func testCardTitleMayBeTheQueueTitleWhenTheModelShowsTheCatalogName() {
        let model = DisplayLayer(songId: "s1", title: "Catalog Name", coverAlbumId: nil, at: t0,
                                 altTitle: "Queue Title")
        let card = DisplayLayer(songId: nil, title: "Queue Title", coverAlbumId: nil, at: t0)
        XCTAssertEqual(DisplayComparer.compare(model: model, audio: nil, card: card, widget: nil,
                                               shown: [], visible: []), [])
    }

    func testCardTitleThatIsNeitherNameIsAMismatch() {
        let model = DisplayLayer(songId: "s1", title: "Catalog Name", coverAlbumId: nil, at: t0,
                                 altTitle: "Queue Title")
        let card = DisplayLayer(songId: nil, title: "Some Other Song", coverAlbumId: nil, at: t0)
        let findings = DisplayComparer.compare(model: model, audio: nil, card: card, widget: nil,
                                               shown: [], visible: [])
        XCTAssertEqual(findings.map(\.field), [.title])
    }

    func testLayerThatNamesTheSongIsNotCheckedByTitle() {
        let model = DisplayLayer(songId: "s1", title: "Catalog Name", coverAlbumId: nil, at: t0,
                                 altTitle: "Queue Title")
        let audio = DisplayLayer(songId: "s1", title: "Unrelated", coverAlbumId: nil, at: t0)
        XCTAssertEqual(DisplayComparer.compare(model: model, audio: audio, card: nil, widget: nil,
                                               shown: [], visible: []), [])
    }

    /// The pending flag is what schedules the follow-up look. Before the fix nothing scheduled it.
    func testFirstSightingIsPendingUntilItsSecondLook() {
        var tracker = DisplayLookTracker()
        let f = DisplayFinding(kind: .mismatch, place: "audio", field: .song, expected: "s1", actual: "s2")
        XCTAssertEqual(tracker.observe([f], at: t0), [])
        XCTAssertTrue(tracker.hasPending, "a first sighting must ask for a look")
        XCTAssertEqual(tracker.observe([f], at: t0.addingTimeInterval(3)), [f])
        XCTAssertFalse(tracker.hasPending)
    }

    /// The CarPlay watch keeps running in the background; the stop on background is skipped while connected.
    func testCarPlayKeepsTheWatchRunningInTheBackground() {
        let w = watch(model: { nil }, audio: { nil })
        w.setCarPlayConnected(true, appActive: false)
        w.stop()
        XCTAssertTrue(w.carPlayConnected)
        w.setCarPlayConnected(false, appActive: false)
        XCTAssertFalse(w.carPlayConnected)
    }

    // MARK: Look timing

    private func watch(model: @escaping () -> DisplayLayer?, audio: @escaping () -> DisplayLayer?,
                       mixOwnsCard: Bool = false) -> DisplayWatch {
        let w = DisplayWatch()
        w.sources = DisplayWatch.Sources(
            model: model, audio: audio, card: { nil },
            expect: { DisplayExpectations(mixOwnsCard: mixOwnsCard, audioResolving: false, deckHeld: false) },
            playing: { false })
        DisplayTelemetry.shared.resetLooks()
        return w
    }

    /// A difference seen for the first time gets its follow-up look 3 s later, not at the 30 s periodic
    /// look, and it does not depend on playback (this model is paused).
    func testFirstSightingGetsItsSecondLookThreeSecondsLater() {
        let w = watch(model: { DisplayLayer(songId: "s1", title: "Pulse", coverAlbumId: nil, at: .distantPast) },
                      audio: { DisplayLayer(songId: "s2", title: nil, coverAlbumId: nil, at: .distantPast) })
        w.tick(t0)                         // song and audio change: looks due in 1 s and 2 s
        w.tick(t0.addingTimeInterval(2.1)) // first look: the difference is seen, pending
        XCTAssertEqual(w.lookCount, 1)
        w.tick(t0.addingTimeInterval(4))   // not yet: the follow-up is due at 2.1 + 3
        XCTAssertEqual(w.lookCount, 1)
        w.tick(t0.addingTimeInterval(5.2)) // second look
        XCTAssertEqual(w.lookCount, 2)
        DisplayTelemetry.shared.resetLooks()
    }

    /// While Mix plays, the setlist model is not what sounds: no look compares anything.
    func testNoComparisonWhileMixOwnsTheCard() {
        let w = watch(model: { DisplayLayer(songId: "s1", title: "Pulse", coverAlbumId: nil, at: .distantPast) },
                      audio: { DisplayLayer(songId: "s2", title: nil, coverAlbumId: nil, at: .distantPast) },
                      mixOwnsCard: true)
        w.tick(t0)
        w.tick(t0.addingTimeInterval(2.1))
        w.tick(t0.addingTimeInterval(5.2))
        XCTAssertEqual(w.lookCount, 0)
        DisplayTelemetry.shared.resetLooks()
    }
}
