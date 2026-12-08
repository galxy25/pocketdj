import XCTest
@testable import PocketDJ

/// The pure Smart Shuffle ordering core (`SmartShuffle.order`): permutation invariant, spacing,
/// flow, freshness, determinism, recs sprinkle, fixed rows. Everything is seeded.
final class SmartShuffleTests: XCTestCase {

    static let now = 1_800_000_000_000.0
    typealias T = SmartShuffle.Track

    private func track(_ i: Int, artist: String? = nil, album: String? = nil, bpm: Double? = nil,
                       camelot: String? = nil, last: Double? = nil, fixed: Bool = false) -> T {
        T(songId: "sng_\(i)", artistKeys: artist.map { [$0] } ?? [], albumId: album, bpm: bpm, camelot: camelot,
          lastPlayedMs: last, fixed: fixed)
    }

    private func input(_ up: [T], recs: [T] = [], seed: UInt64 = 1, signals: SmartShuffleSession? = nil,
                       context: [T] = [], config: SmartShuffle.Config = .init()) -> SmartShuffle.Input {
        SmartShuffle.Input(context: context, upcoming: up, recs: recs, signals: signals, config: config,
                           nowMs: Self.now, seed: seed)
    }

    /// 60 artists x 2 songs, 12 albums.
    private func diverse() -> [T] {
        (0..<120).map { track($0, artist: "a\($0 % 60)", album: "alb\($0 % 12)") }
    }

    func testOrderIsAPermutation() {
        let up = diverse()
        for seed in UInt64(1)...10 {
            let out = SmartShuffle.order(input(up, seed: seed))
            XCTAssertEqual(out.order.count, up.count)
            XCTAssertEqual(Set(out.order), Set(up.map(\.uid)))
            XCTAssertTrue(out.insertedRecs.isEmpty)
        }
    }

    func testNoAdjacentArtistWhenFeasible() {
        // 4 artists x 8 songs: tight, but alternation is feasible.
        let up = (0..<32).map { track($0, artist: "a\($0 % 4)") }
        for seed in UInt64(1)...30 {
            let out = SmartShuffle.order(input(up, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            for i in 1..<seq.count { XCTAssertNotEqual(seq[i], seq[i - 1], "seed \(seed) slot \(i)") }
        }
        // A majority artist (5 of 9) still never touches itself: it takes every other slot.
        let tight = (0..<9).map { track($0, artist: $0 < 5 ? "big" : "o\($0)") }
        for seed in UInt64(1)...30 {
            let out = SmartShuffle.order(input(tight, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: tight.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            for i in 1..<seq.count { XCTAssertFalse(seq[i] == "big" && seq[i - 1] == "big", "seed \(seed)") }
        }
    }

    func testArtistSpacingWindowHoldsOnDiverseSet() {
        let up = diverse()
        for seed in UInt64(1)...20 {
            let out = SmartShuffle.order(input(up, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            var violations = 0
            for i in 0..<seq.count { for d in 1..<4 where i - d >= 0 && seq[i - d] == seq[i] { violations += 1 } }
            XCTAssertEqual(violations, 0, "seed \(seed)")
        }
    }

    func testContextRowsAreHonouredAtTheSeam() {
        // The current track's artist must not open the tail.
        let up = (0..<20).map { track($0, artist: "a\($0 % 10)") }
        let current = track(900, artist: "a3")
        for seed in UInt64(1)...20 {
            let out = SmartShuffle.order(input(up, seed: seed, context: [current]))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            XCTAssertNotEqual(by[out.order[0]], "a3")
        }
    }

    func testAlbumSpacingHolds() {
        // 10 albums x 6 songs, every song its own artist, so only the album rule binds.
        let up = (0..<60).map { track($0, artist: "x\($0)", album: "alb\($0 % 10)") }
        for seed in UInt64(1)...20 {
            let out = SmartShuffle.order(input(up, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.albumId!) })
            let seq = out.order.map { by[$0]! }
            for i in 0..<seq.count { for d in 1...2 where i - d >= 0 { XCTAssertNotEqual(seq[i - d], seq[i], "seed \(seed) slot \(i)") } }
        }
    }

    func testSameSeedSameOrderDifferentSeedDiffers() {
        let up = diverse()
        let a = SmartShuffle.order(input(up, seed: 42))
        let b = SmartShuffle.order(input(up, seed: 42))
        let c = SmartShuffle.order(input(up, seed: 43))
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a.order, c.order)
    }

    func testRePlanWithUnchangedSignalsIsDeterministic() {
        let up = diverse()
        var s = SmartShuffleSession(id: "s", startedAtMs: Self.now - 1000, lastActiveAtMs: Self.now - 1000,
                                    placeId: nil, seed: 5)
        s = SmartShuffleSignals.recording(s, .init(songId: "sng_0", atMs: Self.now - 1000, strength: -1,
                                                   artistKeys: ["a0"], albumId: nil, genre: nil, bpm: nil,
                                                   camelot: nil, sentiment: []))
        XCTAssertEqual(SmartShuffle.order(input(up, signals: s)), SmartShuffle.order(input(up, signals: s)))
    }

    func testAllFeaturesNilIsStillAValidPermutation() {
        let up = (0..<200).map { track($0) }
        let out = SmartShuffle.order(input(up, seed: 9))
        XCTAssertEqual(Set(out.order), Set(up.map(\.uid)))
        XCTAssertEqual(out.order.count, 200)
        XCTAssertNotEqual(out.order, up.map(\.uid), "still shuffled")
        XCTAssertEqual(SmartShuffle.flow(up[0], after: up[1]), 0.5, "nothing known => neutral")
    }

    func testRecentlyPlayedSurfacesLater() {
        let recent = Self.now - 86_400_000   // yesterday
        let up = (0..<40).map { track($0, artist: "x\($0)", last: $0 < 20 ? recent : nil) }
        let recentIds = Set(up.prefix(20).map(\.uid))
        var recentRank = 0.0, freshRank = 0.0
        for seed in UInt64(1)...50 {
            let out = SmartShuffle.order(input(up, seed: seed))
            for (i, u) in out.order.enumerated() {
                if recentIds.contains(u) { recentRank += Double(i) } else { freshRank += Double(i) }
            }
        }
        XCTAssertGreaterThan(recentRank / 50 / 20, freshRank / 50 / 20, "recently played songs sit later on average")
    }

    func testFlowLowersTempoDistance() {
        var rng = SplitMix64(seed: 77)
        let up = (0..<100).map { i -> T in
            track(i, artist: "x\(i)", bpm: 80 + Double(rng.next() % 80))
        }
        func meanDist(_ order: [UUID]) -> Double {
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, InThePocketScorer.foldBpm($0.bpm)!) })
            var s = 0.0
            for i in 1..<order.count { s += abs(by[order[i]]! - by[order[i - 1]]!) }
            return s / Double(order.count - 1)
        }
        var smart = 0.0, plain = 0.0
        for seed in UInt64(1)...10 {
            smart += meanDist(SmartShuffle.order(input(up, seed: seed)).order)
            var g = SplitMix64(seed: seed)
            plain += meanDist(up.map(\.uid).shuffled(using: &g))
        }
        XCTAssertLessThan(smart, plain * 0.85, "flow ordering keeps neighbours closer in tempo than a plain shuffle")
    }

    func testHalfDoubleTempoCountsAsCompatible() {
        let a = track(1, bpm: 70), b = track(2, bpm: 140), c = track(3, bpm: 110)
        XCTAssertGreaterThan(SmartShuffle.flow(a, after: b), SmartShuffle.flow(a, after: c))
    }

    // MARK: Recs

    private func recPool(_ n: Int, startingAt: Int = 1000) -> [T] {
        (0..<n).map { track(startingAt + $0, artist: "r\($0)") }
    }

    func testRecsAreMarkedUniqueNonAdjacentAndOnCadence() {
        let up = (0..<50).map { track($0, artist: "a\($0 % 25)") }
        var pool = recPool(20)
        // A rec that duplicates a source song's base id (an edition variant) must be dropped.
        pool.insert(T(songId: SongVariant.variantId("sng_3", .clean), artistKeys: ["dup"]), at: 0)
        let out = SmartShuffle.order(input(up, recs: pool, seed: 3))
        let srcIds = Set(up.map(\.uid))
        let recUids = Set(out.insertedRecs)
        XCTAssertFalse(recUids.isEmpty)
        XCTAssertEqual(out.order.count, up.count + recUids.count)
        XCTAssertTrue(srcIds.isSubset(of: Set(out.order)), "every source row exactly once")
        let isRec = out.order.map { recUids.contains($0) }
        for i in 1..<isRec.count { XCTAssertFalse(isRec[i] && isRec[i - 1], "no two recs adjacent") }
        XCTAssertGreaterThanOrEqual(isRec.firstIndex(of: true)!, 3, "never before the lead-in")
        // ~1 per 5: 50 source rows => about 8-10 recs.
        XCTAssertTrue((7...10).contains(recUids.count), "got \(recUids.count)")
        let recSongs = pool.filter { recUids.contains($0.uid) }.map { SongVariant.baseId($0.songId) }
        XCTAssertEqual(Set(recSongs).count, recSongs.count, "no duplicate rec")
        XCTAssertFalse(recSongs.contains("sng_3"), "a rec never duplicates a source base id")
    }

    func testNoRecsWhenPoolEmptyOrAlreadyPresent() {
        let up = (0..<30).map { track($0, artist: "a\($0)") }
        XCTAssertTrue(SmartShuffle.order(input(up, recs: [], seed: 1)).insertedRecs.isEmpty)
        // A re-plan that already holds a rec inserts no NEW ones (it only re-seats the kept one).
        var withRec = up
        var r = track(500, artist: "rr"); r.isRec = true
        withRec.insert(r, at: 8)
        let out = SmartShuffle.order(input(withRec, recs: recPool(10), seed: 1))
        XCTAssertTrue(out.insertedRecs.isEmpty)
        XCTAssertTrue(out.order.contains(r.uid))
        XCTAssertEqual(out.order.count, withRec.count)
    }

    func testRecWithNegativeAffinityIsDroppedButSourceRowsNever() {
        var r = track(500, artist: "bad"); r.isRec = true
        let up = (0..<20).map { track($0, artist: "a\($0)") } + [r]
        var s = SmartShuffleSession(id: "s", startedAtMs: Self.now, lastActiveAtMs: Self.now, placeId: nil, seed: 1)
        s = SmartShuffleSignals.recording(s, .init(songId: "x", atMs: Self.now, strength: -1, artistKeys: ["bad"],
                                                   albumId: nil, genre: nil, bpm: nil, camelot: nil, sentiment: []))
        let out = SmartShuffle.order(input(up, signals: s))
        XCTAssertEqual(out.droppedRecs, [r.uid])
        XCTAssertFalse(out.order.contains(r.uid))
        XCTAssertEqual(Set(out.order), Set(up.dropFirst(0).filter { !$0.isRec }.map(\.uid)))
    }

    // MARK: Fixed rows

    func testFixedRowsKeepTheirSlots() {
        var up = diverse().prefix(40).map { $0 }
        up[0].fixed = true
        up[2].fixed = true
        let ids = up.map(\.uid)
        for seed in UInt64(1)...10 {
            let out = SmartShuffle.order(input(up, recs: recPool(10), seed: seed))
            XCTAssertEqual(out.order[0], ids[0])
            XCTAssertEqual(out.order[2], ids[2])
            XCTAssertTrue(Set(ids).isSubset(of: Set(out.order)))
        }
    }

    func testLargeQueuePlansQuicklyAndStaysAPermutation() {
        var rng = SplitMix64(seed: 5)
        let up = (0..<26_000).map { i in
            T(songId: "sng_\(i)", artistKeys: ["a\(rng.next() % 4000)"], albumId: "alb\(i / 12)",
              bpm: 80 + Double(rng.next() % 80), camelot: "\(rng.next() % 12 + 1)\(rng.next() % 2 == 0 ? "A" : "B")")
        }
        let t0 = Date()
        let out = SmartShuffle.order(input(up, recs: recPool(40), seed: 11))
        XCTAssertLessThan(Date().timeIntervalSince(t0), 8, "a 26k-row plan stays interactive off-main")
        XCTAssertTrue(Set(up.map(\.uid)).isSubset(of: Set(out.order)))
        XCTAssertEqual(out.order.count, up.count + out.insertedRecs.count)
    }

    func testShuffleModeCycleAndBooleanLiteral() {
        XCTAssertEqual(ShuffleMode.off.next, .shuffle)
        XCTAssertEqual(ShuffleMode.shuffle.next, .smart)
        XCTAssertEqual(ShuffleMode.smart.next, .off)
        XCTAssertEqual(ShuffleMode.shuffle.next(smartAvailable: false), .off)
        XCTAssertEqual(ShuffleMode.off.next(smartAvailable: false), .shuffle)
        let t: ShuffleMode = true, f: ShuffleMode = false
        XCTAssertEqual(t, .shuffle); XCTAssertEqual(f, .off)
    }
}
