import XCTest
@testable import PocketDJ

/// The pure set-aside rules behind the Now Playing listening filters (docs/design/np-filters.md §8.2, §8.10 1-4).
/// No player: these fail if `partition` or `restore` stops keeping order, anchors, or the discard rule.
final class ListeningFiltersTests: XCTestCase {

    private func row(_ id: String) -> SetlistPlayer.Item { .init(id: id, title: id, artist: "A") }

    /// Refuses the ids in `black` (Black rule) and `clean` (Clean rule).
    private func refuses(black: Set<String>, clean: Set<String> = []) -> (SetlistPlayer.Item) -> (black: Bool, clean: Bool) {
        { item in (black.contains(item.id), clean.contains(item.id)) }
    }

    // MARK: partition

    func testPartitionKeepsOrderAndRecordsAnchors() {
        let current = row("sng_0000000000c0")
        let tail = [row("sng_0000000000f1"), row("sng_0000000000b1"), row("sng_0000000000f2"), row("sng_0000000000b2")]
        let r = ListeningFilters.partition(previous: current.uid, tail: tail,
                                           refuses: refuses(black: ["sng_0000000000f1", "sng_0000000000f2"]))
        XCTAssertEqual(r.kept.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"], "kept rows keep their order")
        XCTAssertEqual(r.aside.map(\.item.id), ["sng_0000000000f1", "sng_0000000000f2"], "set-aside rows keep their order")
        XCTAssertEqual(r.aside[0].anchor, current.uid, "the first row's anchor is the current row")
        XCTAssertEqual(r.aside[1].anchor, tail[1].uid, "the second row's anchor is the kept row before it")
        XCTAssertTrue(r.aside[0].black)
        XCTAssertFalse(r.aside[0].clean)
    }

    func testPartitionChainsAnchorsThroughConsecutiveSetAsideRows() {
        let current = row("sng_0000000000c0")
        let tail = [row("sng_0000000000f1"), row("sng_0000000000f2"), row("sng_0000000000b1")]
        let r = ListeningFilters.partition(previous: current.uid, tail: tail,
                                           refuses: refuses(black: ["sng_0000000000f1", "sng_0000000000f2"]))
        XCTAssertEqual(r.aside.count, 2)
        XCTAssertEqual(r.aside[0].anchor, current.uid)
        XCTAssertEqual(r.aside[1].anchor, tail[0].uid, "the anchor of the second row is the first row, even though it is set aside")
    }

    func testPartitionKeepsEverythingWhenNothingIsRefused() {
        let tail = [row("sng_0000000000b1"), row("sng_0000000000b2")]
        let r = ListeningFilters.partition(previous: UUID(), tail: tail, refuses: refuses(black: []))
        XCTAssertEqual(r.kept.map(\.uid), tail.map(\.uid), "the same rows, the same instances")
        XCTAssertTrue(r.aside.isEmpty)
    }

    func testPartitionRecordsWhichRuleRefusedEachRow() {
        let tail = [row("sng_0000000000f1"), row("sng_0000000000e1")]
        let r = ListeningFilters.partition(previous: UUID(), tail: tail,
                                           refuses: refuses(black: ["sng_0000000000f1"], clean: ["sng_0000000000e1"]))
        XCTAssertTrue(r.aside[0].black && !r.aside[0].clean)
        XCTAssertFalse(r.aside[1].black)
        XCTAssertTrue(r.aside[1].clean)
    }

    // MARK: restore

    func testRestoreReturnsRowsDirectlyAfterTheirAnchor() {
        let queue = [row("sng_0000000000c0"), row("sng_0000000000b1"), row("sng_0000000000b2")]
        let aside = [FilterSetAside(item: row("sng_0000000000f1"), anchor: queue[0].uid, black: true, clean: false)]
        let r = ListeningFilters.restore(queue: queue, index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000c0", "sng_0000000000f1", "sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertTrue(r.aside.isEmpty)
    }

    func testRestoreKeepsTheSameInstanceUid() {
        let queue = [row("sng_0000000000c0"), row("sng_0000000000b1")]
        let waiting = row("sng_0000000000f1")
        let aside = [FilterSetAside(item: waiting, anchor: queue[0].uid, black: true, clean: false)]
        let r = ListeningFilters.restore(queue: queue, index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue[1].uid, waiting.uid, "the same Item comes back, so shuffle-off ordering still knows it")
    }

    func testRestoreRoundTripWithPartitionGivesTheIdenticalQueue() {
        // On, then off, with no playback movement: the queue (order and uids) is unchanged.
        let current = row("sng_0000000000c0")
        let tail = [row("sng_0000000000f1"), row("sng_0000000000b1"), row("sng_0000000000f2"), row("sng_0000000000b2")]
        let original = [current] + tail
        let p = ListeningFilters.partition(previous: current.uid, tail: tail,
                                           refuses: refuses(black: ["sng_0000000000f1", "sng_0000000000f2"]))
        let afterOn = [current] + p.kept
        let back = ListeningFilters.restore(queue: afterOn, index: 0, aside: p.aside, stillRefused: { _ in false })
        XCTAssertEqual(back.queue.map(\.uid), original.map(\.uid))
        XCTAssertTrue(back.aside.isEmpty)
    }

    func testRestoreDiscardsRowsWhoseAnchorHasAlreadyPlayed() {
        // [played p0, current c1, upcoming b2]. A row that waited after p0 has missed its turn.
        let p0 = row("sng_0000000000p0"), c1 = row("sng_0000000000c1"), b2 = row("sng_0000000000b2")
        let aside = [FilterSetAside(item: row("sng_0000000000f1"), anchor: p0.uid, black: true, clean: false)]
        let r = ListeningFilters.restore(queue: [p0, c1, b2], index: 1, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000p0", "sng_0000000000c1", "sng_0000000000b2"],
                       "a played anchor means the row's turn has passed; it does not jump back in")
        XCTAssertTrue(r.aside.isEmpty)
    }

    func testRestoreAppendsRowsWhoseAnchorIsGone() {
        let queue = [row("sng_0000000000c0"), row("sng_0000000000b1")]
        let aside = [FilterSetAside(item: row("sng_0000000000f1"), anchor: UUID(), black: true, clean: false)]
        let r = ListeningFilters.restore(queue: queue, index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000c0", "sng_0000000000b1", "sng_0000000000f1"])
    }

    func testRestoreLeavesRowsStillRefusedByAnActiveFilter() {
        let queue = [row("sng_0000000000c0"), row("sng_0000000000b1")]
        let f1 = FilterSetAside(item: row("sng_0000000000f1"), anchor: queue[0].uid, black: true, clean: true)
        let f2 = FilterSetAside(item: row("sng_0000000000f2"), anchor: queue[0].uid, black: false, clean: true)
        // Clean is still on: a row it refuses stays set aside; the Black-only row comes back.
        let r = ListeningFilters.restore(queue: queue, index: 0, aside: [f1, f2],
                                         stillRefused: { $0.clean })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000c0", "sng_0000000000b1"],
                       "neither row returns: f1 is still refused, and f2 is refused by clean too")
        XCTAssertEqual(r.aside.map(\.item.id), ["sng_0000000000f1", "sng_0000000000f2"])
    }

    func testRestoreChainedRowsKeepTheirOrder() {
        let current = row("sng_0000000000c0")
        let a = row("sng_0000000000f1"), b = row("sng_0000000000f2")
        let aside = [FilterSetAside(item: a, anchor: current.uid, black: true, clean: false),
                     FilterSetAside(item: b, anchor: a.uid, black: true, clean: false)]
        let r = ListeningFilters.restore(queue: [current, row("sng_0000000000b1")], index: 0, aside: aside,
                                         stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000c0", "sng_0000000000f1", "sng_0000000000f2", "sng_0000000000b1"])
    }

    // MARK: order after a chip goes off (np-filters order fix)

    /// A new queue whose first row is refused by Clean: it waits on the queue-start anchor, so it returns BEFORE the
    /// first kept row (not at the end) and the current song keeps playing (its index moves past the returned row).
    func testLeadingRefusedRowComesBackFirstAndTheCurrentSongKeepsPlaying() {
        let noCleanCut = row("sng_0000000000n0"), b = row("sng_0000000000b1"), c = row("sng_0000000000c2")
        let split = ListeningFilters.partition(previous: ListeningFilters.queueStart, tail: [noCleanCut, b, c],
                                               refuses: refuses(black: [], clean: [noCleanCut.id]))
        XCTAssertEqual(split.kept.map(\.id), ["sng_0000000000b1", "sng_0000000000c2"])
        XCTAssertEqual(split.aside.map(\.anchor), [ListeningFilters.queueStart])
        let r = ListeningFilters.restore(queue: split.kept, index: 0, aside: split.aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000n0", "sng_0000000000b1", "sng_0000000000c2"])
        XCTAssertEqual(r.index, 1, "b is still the current song")
        XCTAssertEqual(r.queue[r.index].uid, b.uid)
        XCTAssertTrue(r.aside.isEmpty)
    }

    /// A leading row is discarded once the first row has played (index > 0): the run is past its start.
    func testLeadingRowsAreDiscardedOnceTheFirstRowHasPassed() {
        let hidden = row("sng_0000000000n0"), b = row("sng_0000000000b1"), c = row("sng_0000000000c2")
        let aside = [FilterSetAside(item: hidden, anchor: ListeningFilters.queueStart, black: false, clean: true)]
        let r = ListeningFilters.restore(queue: [b, c], index: 1, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000c2"])
        XCTAssertEqual(r.index, 1)
        XCTAssertEqual(r.queue[r.index].uid, c.uid)
        XCTAssertTrue(r.aside.isEmpty)
    }

    /// The queue-start anchor survives a save and load (the snapshot stores anchors as UUIDs), and the rows still
    /// return first after the round trip.
    func testLeadingRowsStillComeBackFirstAfterASnapshotRoundTrip() throws {
        let b = row("sng_0000000000b1")
        let hidden = row("sng_0000000000n0")
        let saved = try JSONDecoder().decode(UUID.self, from: JSONEncoder().encode(ListeningFilters.queueStart))
        XCTAssertEqual(saved, ListeningFilters.queueStart)
        let aside = [FilterSetAside(item: hidden, anchor: saved, black: false, clean: true)]
        let r = ListeningFilters.restore(queue: [b], index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000n0", "sng_0000000000b1"])
        XCTAssertEqual(r.index, 1)
    }

    /// A snapshot written before this fix hangs its leading rows on a random anchor. They still restore, appended
    /// at the end as before.
    func testOldSnapshotWithARandomLeadingAnchorStillAppendsAtTheEnd() {
        let b = row("sng_0000000000b1"), hidden = row("sng_0000000000n0")
        let aside = [FilterSetAside(item: hidden, anchor: UUID(), black: false, clean: true)]
        let r = ListeningFilters.restore(queue: [b], index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000n0"])
        XCTAssertEqual(r.index, 0)
    }

    // MARK: item 6: no recursion, however many rows wait

    /// 20,000 rows hidden in one run, each waiting on the row before it: they all come back in order, and the
    /// placement does not recurse (a recursive walk would exhaust the stack long before this size).
    func testTwentyThousandRowsHiddenInOneRunComeBackInOrder() {
        let current = row("sng_000000000000")
        let hidden = (1...20_000).map { row(String(format: "sng_%012x", $0)) }
        var anchor = current.uid
        var aside: [FilterSetAside] = []
        for item in hidden {
            aside.append(FilterSetAside(item: item, anchor: anchor, black: true, clean: false))
            anchor = item.uid
        }
        let r = ListeningFilters.restore(queue: [current], index: 0, aside: aside, stillRefused: { _ in false })
        XCTAssertEqual(r.queue.count, 20_001)
        XCTAssertEqual(r.queue.dropFirst().map(\.id), hidden.map(\.id), "the chain comes back in its original order")
        XCTAssertTrue(r.aside.isEmpty)
    }

    /// The same 20,000 refused rows are split without recursion either.
    func testTwentyThousandRefusedRowsArePartitionedInOneRun() {
        let current = row("sng_000000000000")
        let tail = (1...20_000).map { row(String(format: "sng_%012x", $0)) }
        let r = ListeningFilters.partition(previous: current.uid, tail: tail,
                                           refuses: { _ in (black: true, clean: false) })
        XCTAssertTrue(r.kept.isEmpty)
        XCTAssertEqual(r.aside.count, 20_000)
        XCTAssertEqual(r.aside.last?.anchor, tail[19_998].uid, "each row is anchored to the one before it")
    }
}
