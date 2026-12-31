import XCTest
@testable import PocketDJ

/// Pure display comparer, look tracker, timeline and redaction (docs/design/display-telemetry.md §10).
/// No simulator, no UI. Written before the first compile; not yet built.
final class DisplayComparerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func model(_ id: String = "s1", title: String = "Pulse", album: String = "a1",
                       at: Date? = nil) -> DisplayLayer {
        DisplayLayer(songId: id, title: title, coverAlbumId: album, at: at ?? t0)
    }

    private func shown(_ surface: DisplaySurface, _ id: String = "s1", title: String = "Pulse",
                       album: String = "a1") -> DisplayShown {
        DisplayShown(surface: surface, songId: id, title: title, coverAlbumId: album, at: t0)
    }

    private func compare(model m: DisplayLayer? = nil,
                         audio: DisplayLayer? = nil,
                         card: DisplayLayer? = nil,
                         widget: DisplayLayer? = nil,
                         shown s: [DisplayShown],
                         visible: Set<DisplaySurface> = [.deck],
                         expect: DisplayExpectations = .none) -> [DisplayFinding] {
        DisplayComparer.compare(model: m ?? model(), audio: audio, card: card, widget: widget,
                                shown: s, visible: visible, expect: expect)
    }

    // MARK: Quiet when things agree

    func testAgreeingLayersAndSurfacesAreQuiet() {
        let m = model()
        let f = compare(model: m, audio: model(), card: model(), widget: model(),
                        shown: [shown(.deck), shown(.miniBar)], visible: [.deck, .miniBar])
        XCTAssertEqual(f, [])
    }

    func testNothingQueuedIsQuiet() {
        let f = compare(model: DisplayLayer(songId: nil, title: nil, coverAlbumId: nil, at: t0),
                        shown: [shown(.deck, "old")], visible: [.deck])
        XCTAssertEqual(f, [])
    }

    func testOffScreenSurfaceIsNotCompared() {
        // The mini bar is stale, but it is not on screen, so it is not checked.
        let f = compare(shown: [shown(.deck), shown(.miniBar, "old")], visible: [.deck])
        XCTAssertEqual(f, [])
    }

    // MARK: Expected differences stay quiet

    func testDetailsSheetIsNeverComparedToTheModel() {
        let f = compare(shown: [shown(.deck), shown(.details, "other", title: "Other")],
                        visible: [.deck, .details])
        XCTAssertEqual(f, [])
    }

    func testMixOwnedCardIsNotCompared() {
        let f = compare(card: DisplayLayer(songId: "mixSong", title: nil, coverAlbumId: nil, at: t0),
                        shown: [shown(.deck)], visible: [.deck],
                        expect: DisplayExpectations(mixOwnsCard: true))
        XCTAssertEqual(f, [])
    }

    func testResolvingAppleMusicStartIsNotCompared() {
        let f = compare(audio: DisplayLayer(songId: "prev", title: nil, coverAlbumId: nil, at: t0),
                        shown: [shown(.deck)], visible: [.deck],
                        expect: DisplayExpectations(audioResolving: true))
        XCTAssertEqual(f, [])
    }

    func testHeldDeckWithDifferentSongIsNotReported() {
        let f = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck],
                        expect: DisplayExpectations(deckHeld: true))
        XCTAssertEqual(f, [])
    }

    // MARK: Real differences are reported

    func testWrongSongOnDeckIsReported() {
        let f = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck])
        XCTAssertEqual(f.count, 1)
        XCTAssertEqual(f.first?.place, "deck")
        XCTAssertEqual(f.first?.field, .song)
        XCTAssertEqual(f.first?.expected, "s1")
        XCTAssertEqual(f.first?.actual, "old")
    }

    func testWrongTitleSameSongIsReported() {
        let f = compare(shown: [shown(.deck, "s1", title: "Pulse (Live)")], visible: [.deck])
        XCTAssertEqual(f.map(\.field), [.title])
    }

    func testWrongCoverSameSongIsReported() {
        let f = compare(shown: [shown(.deck, "s1", album: "a2")], visible: [.deck])
        XCTAssertEqual(f.map(\.field), [.cover])
    }

    func testStaleLayersAreReported() {
        let f = compare(audio: DisplayLayer(songId: "old", title: nil, coverAlbumId: nil, at: t0),
                        card: DisplayLayer(songId: "old", title: nil, coverAlbumId: nil, at: t0),
                        widget: DisplayLayer(songId: "old", title: nil, coverAlbumId: nil, at: t0),
                        shown: [shown(.deck)], visible: [.deck])
        XCTAssertEqual(Set(f.map(\.place)), ["audio", "card", "widget"])
    }

    func testVisibleSurfaceWithNoReportIsMissing() {
        let f = compare(shown: [], visible: [.expanded])
        XCTAssertEqual(f.first?.kind, .missing)
        XCTAssertEqual(f.first?.place, "expanded")
    }

    // MARK: Two looks

    func testLateUpdateIsNotConfirmed() {
        var tracker = DisplayLookTracker()
        let bad = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck])
        XCTAssertEqual(tracker.observe(bad, at: t0), [])
        // The view caught up before the second look.
        XCTAssertEqual(tracker.observe([], at: t0.addingTimeInterval(2)), [])
        XCTAssertEqual(tracker.observe(bad, at: t0.addingTimeInterval(4)), [], "new episode starts")
    }

    func testStillWrongAfterThreeSecondsIsConfirmedOnce() {
        var tracker = DisplayLookTracker()
        let bad = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck])
        XCTAssertEqual(tracker.observe(bad, at: t0), [])
        XCTAssertEqual(tracker.observe(bad, at: t0.addingTimeInterval(1)), [])
        XCTAssertEqual(tracker.observe(bad, at: t0.addingTimeInterval(3)).count, 1)
        XCTAssertEqual(tracker.observe(bad, at: t0.addingTimeInterval(6)), [], "reported once per episode")
    }

    func testAChangedProblemStartsANewEpisode() {
        var tracker = DisplayLookTracker()
        let first = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck])
        let second = compare(shown: [shown(.deck, "older", title: "Older", album: "x")], visible: [.deck])
        _ = tracker.observe(first, at: t0)
        XCTAssertEqual(tracker.observe(second, at: t0.addingTimeInterval(3)), [], "different key starts over")
    }

    func testResetForgetsPendingLooks() {
        var tracker = DisplayLookTracker()
        let bad = compare(shown: [shown(.deck, "old", title: "Old", album: "x")], visible: [.deck])
        _ = tracker.observe(bad, at: t0)
        tracker.reset()
        XCTAssertEqual(tracker.observe(bad, at: t0.addingTimeInterval(5)), [])
    }

    // MARK: Timeline and redaction

    func testTimelineIsCapped() {
        var tl = DisplayTimeline()
        for i in 0..<(DisplayTimeline.capacity + 50) {
            tl.append("entry \(i)", at: t0.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(tl.entries.count, DisplayTimeline.capacity)
        XCTAssertEqual(tl.entries.first?.text, "entry 50")
    }

    func testTimelineLinesAreOldestFirst() {
        var tl = DisplayTimeline()
        tl.append("first", at: t0)
        tl.append("second", at: t0.addingTimeInterval(1))
        let lines = tl.lines()
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasSuffix("first"))
        XCTAssertTrue(lines[1].hasSuffix("second"))
    }

    func testRedactCutsWebAddressesAndLongText() {
        let out = DisplayRedact.clean("open https://example.com/x?token=abc now", limit: 160)
        XCTAssertFalse(out.contains("example.com"))
        XCTAssertFalse(out.contains("token=abc"))
        XCTAssertTrue(out.contains("<url>"))
        let long = DisplayRedact.clean(String(repeating: "a", count: 400), limit: 20)
        XCTAssertLessThanOrEqual(long.count, 21)
    }

    func testTimelineLinesNeverCarryAUrl() {
        var tl = DisplayTimeline()
        tl.append("cover from http://cdn.example.com/art.jpg", at: t0)
        XCTAssertFalse(tl.lines().joined().contains("cdn.example.com"))
    }
}

final class DisplayHealPolicyTests: XCTestCase {
    func testHealsOncePerSong() {
        var p = DisplayHealPolicy()
        XCTAssertTrue(p.mayHeal(songId: "s1", fingerDown: false, sheetOpen: false))
        XCTAssertFalse(p.mayHeal(songId: "s1", fingerDown: false, sheetOpen: false))
        XCTAssertTrue(p.mayHeal(songId: "s2", fingerDown: false, sheetOpen: false))
    }

    func testNeverWhileAFingerIsDownOrASheetIsOpen() {
        var p = DisplayHealPolicy()
        XCTAssertFalse(p.mayHeal(songId: "s1", fingerDown: true, sheetOpen: false))
        XCTAssertFalse(p.mayHeal(songId: "s1", fingerDown: false, sheetOpen: true))
        // A refused attempt does not use up the song's one heal.
        XCTAssertTrue(p.mayHeal(songId: "s1", fingerDown: false, sheetOpen: false))
    }

    func testResultLogValues() {
        XCTAssertEqual(DisplayHealResult.healed.logValue, "true")
        XCTAssertEqual(DisplayHealResult.stillStale.logValue, "false")
    }
}
