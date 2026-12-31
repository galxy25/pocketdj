import XCTest
@testable import PocketDJ

/// The Duplicates list's sections: what needs review, what is only a shared name, and replaced versions with
/// their "Kept until" date. Pure values, no store.
final class DuplicateListTests: XCTestCase {

    private func playlistVersion(_ id: String, _ name: String, origin: CollectionVersion.Origin = .library,
                                 changedAt: Double? = nil) -> CollectionVersion {
        CollectionVersion(id: id, origin: origin, collectionId: id,
                          content: VersionContent(playlist: Playlist(id: id, name: name, sequences: [])),
                          changedAt: changedAt)
    }

    private func group(_ id: String, _ name: String, reason: DuplicateReason) -> DuplicateGroup {
        DuplicateGroup(id: id, kind: .playlist, reason: reason, survivorId: id,
                       versions: [playlistVersion(id, name), playlistVersion(id + "-other", name)], importedFile: nil)
    }

    func testSameNameIsListedQuietlyAndNeverCountedAsToReview() {
        let sections = DuplicateList.sections(
            groups: [group("a", "Party", reason: .sameName), group("b", "Brunch", reason: .importConflict)],
            replaced: [])

        XCTAssertEqual(sections.map(\.kind), [.toReview, .sameName])
        XCTAssertEqual(sections.first { $0.kind == .toReview }?.items.map(\.title), ["Brunch"])
        XCTAssertEqual(sections.first { $0.kind == .sameName }?.items.map(\.title), ["Party"])
    }

    func testEmptySectionsAreLeftOut() {
        XCTAssertTrue(DuplicateList.sections(groups: [], replaced: []).isEmpty)

        let onlyReplaced = DuplicateList.sections(
            groups: [], replaced: [playlistVersion("old", "Old mix", origin: .conflict(key: "k"), changedAt: 1_765_500_000_000)])
        XCTAssertEqual(onlyReplaced.map(\.kind), [.replaced])
    }

    func testItemsAreSortedByTitleInEachSection() {
        let sections = DuplicateList.sections(
            groups: [group("c", "chill", reason: .syncClash), group("a", "Apple", reason: .syncClash),
                     group("b", "banjo", reason: .syncClash)],
            replaced: [])

        XCTAssertEqual(sections.first?.items.map(\.title), ["Apple", "banjo", "chill"],
                       "localized, case-insensitive order")
    }

    func testReplacedVersionSaysWhenItIsKeptUntilItsDecisionPlus180Days() {
        let decidedMs: Double = 1_765_500_000_000
        let item = DuplicateList.replacedItem(playlistVersion("old", "Old mix", origin: .conflict(key: "k"),
                                                              changedAt: decidedMs))

        let decided = Date(timeIntervalSince1970: decidedMs / 1000)
        let until = decided.addingTimeInterval(180 * 86_400)
        XCTAssertTrue(item.detail.contains("Kept until " + until.formatted(.dateTime.month(.wide).day())),
                      "got: \(item.detail)")
        XCTAssertNotEqual(until.formatted(.dateTime.month(.wide).day()), decided.formatted(.dateTime.month(.wide).day()),
                          "the window is not zero days")
        XCTAssertNil(item.group, "a replaced version has no group to compare with yet")
        XCTAssertNotNil(item.version)
    }

    func testReplacedVersionsGoToTheirOwnSectionEvenWithoutAGroup() {
        let sections = DuplicateList.sections(
            groups: [group("a", "Mix", reason: .importConflict)],
            replaced: [playlistVersion("old", "Old mix", origin: .conflict(key: "k"), changedAt: 1_765_500_000_000)])

        XCTAssertEqual(sections.map(\.kind), [.toReview, .replaced])
        XCTAssertEqual(sections.last?.items.map(\.title), ["Old mix"])
    }
}
