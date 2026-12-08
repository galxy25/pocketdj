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

    /// Seeds the greedy pass alone used to miss (two of one artist / album jammed at the tail), found by
    /// sweeping 1...3000; the swap-repair pass must keep them clean.
    private static let formerlyBadDiverse: [UInt64] = [87, 415, 676, 737, 859]
    private static let formerlyBadAlbum: [UInt64] = [688, 1072, 1249, 1281, 1498]
    private static let formerlyBadTight: [UInt64] = [38, 60, 145, 157, 252]

    func testArtistSpacingWindowHoldsOnDiverseSet() {
        let up = diverse()
        for seed in Array(1...150) .map(UInt64.init) + Self.formerlyBadDiverse {
            let out = SmartShuffle.order(input(up, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            var violations = 0
            for i in 0..<seq.count { for d in 1..<4 where i - d >= 0 && seq[i - d] == seq[i] { violations += 1 } }
            XCTAssertEqual(violations, 0, "seed \(seed)")
        }
    }

    func testTightArtistSetStaysSpacedAcrossManySeeds() {
        // 8 artists x 5 songs, spacing 4: feasible, and tight at the tail.
        let up = (0..<40).map { track($0, artist: "a\($0 % 8)") }
        for seed in Array(1...150).map(UInt64.init) + Self.formerlyBadTight {
            let out = SmartShuffle.order(input(up, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            for i in 0..<seq.count { for d in 1..<4 where i - d >= 0 { XCTAssertNotEqual(seq[i - d], seq[i], "seed \(seed) slot \(i)") } }
        }
    }

    func testAlbumSpacingWiderThanArtistSpacingHoldsAcrossTheSeam() {
        // albumSpacing 4 (5-slot album distance) with artistSpacing 2: the album window reaches PAST the
        // artist context, so the planner needs the last 4 played rows, not 1.
        var cfg = SmartShuffle.Config(); cfg.artistSpacing = 2; cfg.albumSpacing = 4
        let up = (0..<40).map { track($0, artist: "x\($0)", album: "alb\($0 % 10)") }
        let ctx = (0..<4).map { track(900 + $0, artist: "c\($0)", album: "alb\(7 + $0 % 3)") }   // alb7 alb8 alb9 alb7
        for seed in UInt64(1)...40 {
            let out = SmartShuffle.order(input(up, seed: seed, context: ctx, config: cfg))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.albumId!) })
            let seq = ctx.map { $0.albumId! } + out.order.map { by[$0]! }
            for i in ctx.count..<seq.count { for d in 1...4 where i - d >= 0 { XCTAssertNotEqual(seq[i - d], seq[i], "seed \(seed) slot \(i)") } }
        }
    }

    func testRightContextRowsAreHonouredAtTheWindowEnd() {
        // The rows AFTER the planned window (the 500-row skip window ends mid-queue) are read-only
        // neighbours: the last planned rows may not share an artist with them.
        let up = (0..<30).map { track($0, artist: "a\($0)") }
        let after = [track(900, artist: "a5"), track(901, artist: "a6"), track(902, artist: "a7")]
        for seed in UInt64(1)...60 {
            let out = SmartShuffle.order(SmartShuffle.Input(upcoming: up, after: after, config: .init(), nowMs: Self.now, seed: seed))
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            for k in 0..<after.count {
                for i in 0..<seq.count where (seq.count - 1 - i) + k + 1 < 4 {
                    XCTAssertNotEqual(seq[i], after[k].artistKeys[0], "seed \(seed): planned row \(i) vs after[\(k)]")
                }
            }
        }
    }

    func testRepairNeverMovesFixedRowsOrContext() {
        // A fixed slot row shares an artist with its free neighbours: the free rows must dodge it.
        var up = (0..<24).map { track($0, artist: "a\($0 % 12)") }
        up[4].fixed = true                       // artist a4 pinned at slot 4
        for seed in UInt64(1)...80 {
            let out = SmartShuffle.order(input(up, seed: seed))
            XCTAssertEqual(out.order[4], up[4].uid)
            let by = Dictionary(uniqueKeysWithValues: up.map { ($0.uid, $0.artistKeys[0]) })
            let seq = out.order.map { by[$0]! }
            for i in 0..<seq.count { for d in 1..<4 where i - d >= 0 { XCTAssertNotEqual(seq[i - d], seq[i], "seed \(seed) slot \(i)") } }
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
        for seed in Array(1...150).map(UInt64.init) + Self.formerlyBadAlbum {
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

    // MARK: Recs already in the queue

    private func queued(_ rec: T, at i: Int, in rows: [T]) -> [T] {
        var up = rows; var r = rec; r.isRec = true; up.insert(r, at: i); return up
    }

    func testAQueuedRecKeepsItsSlotOnEveryReplan() {
        // A rec three rows in must NOT be sent back behind a fresh lead-in by a re-plan — the
        // skip/listen re-plan after every song used to move it one row later each time, so it never played.
        let src = (0..<40).map { track($0, artist: "a\($0)") }
        let rec = track(500, artist: "recA")
        for at in [0, 1, 2, 3, 6, 11] {
            for seed in UInt64(1)...25 {
                let out = SmartShuffle.order(input(queued(rec, at: at, in: src), recs: recPool(10), seed: seed))
                XCTAssertEqual(out.order.firstIndex(of: queued(rec, at: at, in: src)[at].uid) ?? -1, at,
                               "rec at \(at) seed \(seed)")
                XCTAssertTrue(out.insertedRecs.isEmpty)
            }
        }
    }

    func testAQueuedRecIsNeverDroppedForWantOfASeat() {
        // Few source rows remain after the rec: it keeps its seat (it used to land in droppedRecs).
        let src = (0..<3).map { track($0, artist: "a\($0)") }
        var up = queued(track(500, artist: "recA"), at: 1, in: src)
        let out = SmartShuffle.order(input(up, seed: 4))
        XCTAssertTrue(out.droppedRecs.isEmpty)
        XCTAssertEqual(out.order.count, 4)
        XCTAssertEqual(out.order[1], up[1].uid)
        // …even at the very end of the window.
        up = queued(track(501, artist: "recB"), at: 3, in: src)
        let out2 = SmartShuffle.order(input(up, seed: 4))
        XCTAssertTrue(out2.droppedRecs.isEmpty)
        XCTAssertEqual(out2.order.last, up[3].uid)
    }

    func testAQueuedRecSlidesOffASameArtistNeighbourButIsKept() {
        // The rec's artist is "a1": whichever source row lands at its slot's neighbours, a clash
        // slides it at most a few rows later — never drops it, never moves it earlier.
        let src = (0..<30).map { track($0, artist: "a\($0 % 15)") }
        let rec = track(500, artist: "a1")
        for seed in UInt64(1)...40 {
            let up = queued(rec, at: 3, in: src)
            let out = SmartShuffle.order(input(up, seed: seed))
            let at = out.order.firstIndex(of: up[3].uid)!
            XCTAssertTrue((3...6).contains(at), "seed \(seed) rec at \(at)")
            XCTAssertTrue(out.droppedRecs.isEmpty)
        }
    }

    func testSprinkledRecNeverSitsBesideItsOwnArtistOrAlbumInTheSource() {
        // Recs by artists / albums that are ALSO in the source (a playlist's For You crate does
        // this): none may land within the spacing window of a same-artist / same-album source row,
        // before OR after it.
        let src = (0..<60).map { track($0, artist: "a\($0 % 30)", album: "alb\($0 % 20)") }
        let pool = (0..<20).map { track(1000 + $0, artist: "a\($0)", album: "alb\($0 % 20)") }
        for seed in UInt64(1)...40 {
            let out = SmartShuffle.order(input(src, recs: pool, seed: seed))
            let all = Dictionary(uniqueKeysWithValues: (src + pool).map { ($0.uid, $0) })
            let seq = out.order.map { all[$0]! }
            let recs = Set(out.insertedRecs)
            XCTAssertFalse(recs.isEmpty)
            for (i, t) in seq.enumerated() where recs.contains(t.uid) {
                for d in 1...3 {
                    for j in [i - d, i + d] where seq.indices.contains(j) {
                        XCTAssertFalse(t.artistKeys.contains(where: seq[j].artistKeys.contains), "seed \(seed) artist @\(i)/\(j)")
                    }
                }
                for d in 1...2 {
                    for j in [i - d, i + d] where seq.indices.contains(j) {
                        XCTAssertNotEqual(t.albumId, seq[j].albumId, "seed \(seed) album @\(i)/\(j)")
                    }
                }
            }
        }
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
