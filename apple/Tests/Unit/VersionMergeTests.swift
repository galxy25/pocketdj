import XCTest
@testable import PocketDJ

final class VersionMergeTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }
    private func songId(_ n: Int) -> String { String(format: "sng_%012x", n) }

    private func song(_ n: Int, repeats: Int? = nil) -> PlaylistNode {
        PlaylistNode(nodeId: "n\(n)-\(repeats ?? 0)", kind: .song, songId: songId(n), repeatCount: repeats)
    }

    private func chapter(_ name: String, _ children: [PlaylistNode], nodeId: String? = nil) -> PlaylistNode {
        PlaylistNode(nodeId: nodeId ?? "c-" + name, kind: .sequence, name: name, children: children)
    }

    private func content(_ chapters: [PlaylistNode], cleanOnly: Bool? = nil, blackOnly: Bool? = nil,
                         description: String? = nil) -> VersionContent {
        var p = Playlist(id: "pl_a", name: "A", description: description, sequences: chapters)
        p.cleanOnly = cleanOnly
        p.blackOnly = blackOnly
        return VersionContent(playlist: p)
    }

    /// Facts for song n: names come from `names`, explicit from `explicit`.
    private func facts(_ names: [Int: String], explicit: Set<Int> = []) -> (String) -> SongFacts? {
        return { id in
            guard let n = Int(id.dropFirst(4), radix: 16), let name = names[n] else { return nil }
            // One album for every song: the exact tier needs the same album (or the same Apple Music id).
            return SongFacts(identity: SongDuplicateJudge.Identity(name: name, artist: "Artist", album: "Album"),
                             explicit: explicit.contains(n))
        }
    }

    private func merge(_ base: VersionContent, _ other: VersionContent, removed: Set<String> = [],
                       names: [Int: String] = [:], explicit: Set<Int> = [],
                       putBack: Bool = false) -> VersionMerge.Result {
        VersionMerge.merge(base: base, others: [other], removedKeys: removed,
                           facts: facts(names, explicit: explicit),
                           options: VersionMerge.Options(putBackRemoved: putBack))
    }

    private func songNodeIds(_ c: VersionContent) -> [String] {
        (c.playlist?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId)
    }

    private func chapterNames(_ c: VersionContent) -> [String] {
        (c.playlist?.sequences ?? []).map { $0.name ?? "" }
    }

    /// A song both versions have in "Open", and the other version has again in "Late": the copy in "Late" is kept. Fails when
    /// the matching chapter does not spend the song's budget (the second copy is then taken for the first, and dropped).
    func testASongInAMatchingChapterDoesNotSwallowItsCopyInAnotherChapter() {
        let base = content([chapter("Open", [song(1)]), chapter("Late", [song(2)])])
        let other = content([chapter("Open", [song(1)]), chapter("Late", [song(2), song(1)])])
        XCTAssertEqual(songNodeIds(merge(base, other).content), [songId(1), songId(2), songId(1)])
    }

    func testSameSongIdIsOneMemberAndRepeatsTakeTheLargerCount() {
        let base = content([chapter("Open", [song(1), song(1)])])
        let other = content([chapter("Open", [song(1), song(1), song(1)])])
        let result = merge(base, other)
        XCTAssertEqual(songNodeIds(result.content), [songId(1), songId(1), songId(1)],
                       "the other's third copy is added once, not summed with the base")
        XCTAssertEqual(result.added, 1)
    }

    func testRepeatCountTakesTheLargerValueOfASharedNode() {
        let base = content([chapter("Open", [song(1, repeats: 2)])])
        let other = content([chapter("Open", [song(1, repeats: 4)])])
        let result = merge(base, other)
        XCTAssertEqual(result.content.playlist?.sequences.first?.children?.first?.repeatCount, 4)
        XCTAssertEqual(result.added, 0)
    }

    func testSameRecordingWithDifferentIdsKeepsTheBaseOne() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(2)])])
        let result = merge(base, other, names: [1: "Same Song", 2: "Same Song"])
        XCTAssertEqual(result.sameRecording, [SameRecording(kept: "song:" + songId(1), other: "song:" + songId(2))])
        XCTAssertEqual(songNodeIds(result.content), [songId(1)])
        XCTAssertEqual(result.added, 0)
    }

    func testCleanAndExplicitVersionsOfOneSongBothStay() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(2)])])
        let result = merge(base, other, names: [1: "Same Song", 2: "Same Song"], explicit: [2])
        XCTAssertEqual(result.sameRecording, [])
        // No earlier shared neighbour: the extra member goes first in its chapter, as in the sync merge (mergeArrays anchor 0).
        XCTAssertEqual(songNodeIds(result.content), [songId(2), songId(1)])
    }

    func testExtraMemberGoesAfterItsNearestEarlierSharedNeighbour() {
        let base = content([chapter("Open", [song(1), song(2), song(3)])])
        let other = content([chapter("Open", [song(1), song(9), song(2), song(8), song(3)])])
        let result = merge(base, other)
        XCTAssertEqual(songNodeIds(result.content), [songId(1), songId(9), songId(2), songId(8), songId(3)])
    }

    func testExtraMemberWithNoEarlierSharedNeighbourGoesFirstInItsChapter() {
        let base = content([chapter("Open", [song(1), song(2)])])
        let other = content([chapter("Open", [song(9), song(1)])])
        let result = merge(base, other)
        XCTAssertEqual(songNodeIds(result.content), [songId(9), songId(1), songId(2)])
    }

    func testChapterOnlyTheOtherVersionHasGoesAtTheEndWhole() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(1)]), chapter("Late", [song(5), song(6)])])
        let result = merge(base, other)
        XCTAssertEqual(chapterNames(result.content), ["Open", "Late"])
        XCTAssertEqual(songNodeIds(result.content), [songId(1), songId(5), songId(6)])
    }

    func testRemovedEarlierSongIsLeftOutUnlessPutBack() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(1), song(7)])])
        let removed: Set<String> = ["song:" + songId(7)]

        let left = merge(base, other, removed: removed)
        XCTAssertEqual(songNodeIds(left.content), [songId(1)])
        XCTAssertEqual(left.leftOutAsRemoved, ["song:" + songId(7)])

        let back = merge(base, other, removed: removed, putBack: true)
        XCTAssertEqual(songNodeIds(back.content), [songId(1), songId(7)])
        XCTAssertEqual(back.leftOutAsRemoved, [])
    }

    func testNotesEqualOneEmptyOrDifferentAreHandledInOrder() {
        XCTAssertEqual(VersionMerge.mergeText("Same", "Same"), "Same")
        XCTAssertEqual(VersionMerge.mergeText("", "Other"), "Other")
        XCTAssertEqual(VersionMerge.mergeText("Mine", nil), "Mine")
        XCTAssertEqual(VersionMerge.mergeText("Mine", "Theirs"), "Mine\nTheirs")
        let result = merge(content([chapter("Open", [])], description: "Mine"),
                           content([chapter("Open", [])], description: "Theirs"))
        XCTAssertEqual(result.content.playlist?.description, "Mine\nTheirs")
    }

    func testSwitchOnInEitherVersionStaysOnAndIsReported() {
        let base = content([chapter("Open", [song(1)])], cleanOnly: nil, blackOnly: true)
        let other = content([chapter("Open", [song(1)])], cleanOnly: true, blackOnly: false)
        let result = merge(base, other)
        XCTAssertEqual(result.content.playlist?.cleanOnly, true)
        XCTAssertEqual(result.content.playlist?.blackOnly, true)
        XCTAssertEqual(result.settingsKept, ["cleanOnly"], "blackOnly was already on in the base, so it is not reported")
    }

    func testPocketMembersMergeAsSetsWithTheSameRules() {
        var base = Pocket(id: "pk_a", name: "A")
        base.songIds = [songId(1), songId(2)]
        base.cleanOnly = nil
        var other = Pocket(id: "pk_a", name: "A")
        other.songIds = [songId(2), songId(3), songId(4)]
        other.cleanOnly = true
        other.notes = [PocketNote(id: "pnt_x", text: "cue")]
        let result = VersionMerge.merge(base: VersionContent(pocket: base), others: [VersionContent(pocket: other)],
                                        removedKeys: ["song:" + songId(4)], facts: { _ in nil },
                                        options: VersionMerge.Options())
        XCTAssertEqual(result.content.pocket?.songIds, [songId(1), songId(2), songId(3)])
        XCTAssertEqual(result.leftOutAsRemoved, ["song:" + songId(4)])
        XCTAssertEqual(result.content.pocket?.cleanOnly, true)
        XCTAssertEqual(result.content.pocket?.notes.map(\.text), ["cue"])
    }

    func testPropertyNoSongOfAnyVersionIsLost() {
        var state: UInt64 = 0x5EED
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
        for _ in 0..<200 {
            // Ids 1...12 are in the catalog; 0xff01...0xff03 are not (no facts), so only the id check applies.
            let names: [Int: String] = (1...12).reduce(into: [:]) { $0[$1] = "Song \($1 % 5)" }
            func randomVersion(extraChapter: Bool) -> VersionContent {
                var chapters: [PlaylistNode] = []
                let chapterNames = ["Open", "Middle", "Close", extraChapter ? "Late" : "Open"]
                for name in chapterNames.prefix(1 + next(3)) {
                    var leaves: [PlaylistNode] = []
                    for _ in 0..<next(8) {
                        switch next(10) {
                        case 0: leaves.append(PlaylistNode(nodeId: "a\(next(99))", kind: .album, albumId: "alb_\(next(3))"))
                        case 1: leaves.append(PlaylistNode(nodeId: "t\(next(99))", kind: .text, text: "cue \(next(2))"))
                        case 2: leaves.append(song(0xff01 + next(3)))
                        default: leaves.append(song(1 + next(12), repeats: next(3) == 0 ? 2 : nil))
                        }
                    }
                    chapters.append(PlaylistNode(nodeId: "c-\(name)", kind: .sequence, name: name, children: leaves))
                }
                return content(chapters, cleanOnly: next(2) == 0 ? true : nil)
            }
            let base = randomVersion(extraChapter: false)
            let other = randomVersion(extraChapter: true)
            var removed = Set<String>()
            for n in 1...12 where next(4) == 0 { removed.insert("song:" + songId(n)) }
            let result = VersionMerge.merge(base: base, others: [other], removedKeys: removed,
                                            facts: facts(names), options: VersionMerge.Options(putBackRemoved: next(2) == 0))

            let resultSongs = Set(songNodeIds(result.content))
            let accounted = Set(result.sameRecording.map(\.other)).union(result.leftOutAsRemoved)
            for id in Set(songNodeIds(base) + songNodeIds(other)) {
                XCTAssertTrue(resultSongs.contains(id) || accounted.contains("song:" + id),
                              "song \(id) was lost from the merge")
            }
            // Every base member is still in the result at least as often as it was in the base.
            func counts(_ c: VersionContent) -> [String: Int] {
                let keys = (c.playlist?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(VersionMerge.memberKey)
                return keys.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            }
            let baseCounts = counts(base), resultCounts = counts(result.content)
            for (key, n) in baseCounts {
                XCTAssertGreaterThanOrEqual(resultCounts[key] ?? 0, n, "base member \(key) was dropped")
            }
        }
    }

    func testFiveThousandRowsMergeQuickly() {
        let base = content([chapter("Big", (0..<5_000).map { song($0 + 1) })])
        let other = content([chapter("Big", (0..<5_000).reversed().map { song($0 + 1) } + [song(9_000)])])
        let started = Date()
        let result = merge(base, other, names: [:])
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
        XCTAssertEqual(result.added, 1)
        XCTAssertEqual(result.sameRecording, [])
        XCTAssertEqual(songNodeIds(result.content).count, 5_001)
    }

    // MARK: - Review item 5: the exact tier needs the same album or Apple Music id; explicit is Bool?

    private func table(_ rows: [(n: Int, name: String, artist: String, album: String?, apple: String?, explicit: Bool?)])
        -> (String) -> SongFacts? {
        var byId: [String: SongFacts] = [:]
        for r in rows {
            byId[songId(r.n)] = SongFacts(identity: SongDuplicateJudge.Identity(name: r.name, artist: r.artist,
                                                                                album: r.album, appleMusicId: r.apple),
                                          explicit: r.explicit)
        }
        return { byId[$0] }
    }

    func testSameNameAndArtistInAnotherAlbumWithNoAppleIdIsNotTheSameRecording() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(2)])])
        let facts = table([(1, "Same Song", "Artist", "Album A", nil, false),
                           (2, "Same Song", "Artist", "Album B", nil, false)])
        let result = VersionMerge.merge(base: base, others: [other], removedKeys: [], facts: facts,
                                        options: VersionMerge.Options())
        XCTAssertEqual(result.sameRecording, [])
        // No earlier shared neighbour: the extra member goes first in its chapter (as in the sync merge).
        XCTAssertEqual(songNodeIds(result.content), [songId(2), songId(1)])
    }

    func testSameNameAndAlbumWithTheSameAppleIdIsTheSameRecording() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(2)])])
        let facts = table([(1, "Same Song", "Artist", "Album A", "am.1", false),
                           (2, "Same Song", "Artist", "Album B", "am.1", false)])
        let result = VersionMerge.merge(base: base, others: [other], removedKeys: [], facts: facts,
                                        options: VersionMerge.Options())
        XCTAssertEqual(result.sameRecording.count, 1)
        XCTAssertEqual(result.added, 0)
    }

    func testAnUnknownExplicitFlagMatchesOnlyAnUnknownOne() {
        let base = content([chapter("Open", [song(1)])])
        let other = content([chapter("Open", [song(2)])])
        let unknownBoth = table([(1, "Same Song", "Artist", "Album", nil, nil), (2, "Same Song", "Artist", "Album", nil, nil)])
        let unknownVsClean = table([(1, "Same Song", "Artist", "Album", nil, nil), (2, "Same Song", "Artist", "Album", nil, false)])
        let same = VersionMerge.merge(base: base, others: [other], removedKeys: [], facts: unknownBoth,
                                      options: VersionMerge.Options())
        XCTAssertEqual(same.sameRecording.count, 1, "two unknowns are the same recording")
        let apart = VersionMerge.merge(base: base, others: [other], removedKeys: [], facts: unknownVsClean,
                                       options: VersionMerge.Options())
        XCTAssertEqual(apart.sameRecording, [], "an unknown never matches a known flag")
        XCTAssertEqual(apart.added, 1)
    }

    /// Review item 9 scale check: 5,000 songs with real-looking names through the matcher. 2,500 of the other side's
    /// songs are the same recordings as base songs under new ids: they are matched, not added, and nothing is lost.
    func testFiveThousandRealNamesThroughTheMatcherMatchTheSameRecordingsAndAddNothing() {
        var rows: [(n: Int, name: String, artist: String, album: String?, apple: String?, explicit: Bool?)] = []
        for n in 1...5_000 {
            rows.append((n, "Song \(n) (Radio Edit)", "Artist \(n % 40)", "Album \((n - 1) / 10)", nil, false))
        }
        for n in 1...2_500 {
            // A copy of song n under a new id.
            let src = rows[n - 1]
            rows.append((5_000 + n, src.name, src.artist, src.album, nil, false))
        }
        let base = content([chapter("Big", (1...5_000).map { song($0) })])
        let other = content([chapter("Big", (5_001...7_500).map { song($0) })])
        let started = Date()
        let result = VersionMerge.merge(base: base, others: [other], removedKeys: [], facts: table(rows),
                                        options: VersionMerge.Options())
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
        XCTAssertEqual(result.sameRecording.count, 2_500)
        XCTAssertEqual(result.added, 0)
        XCTAssertEqual(songNodeIds(result.content).count, 5_000)
    }
}
