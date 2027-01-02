import XCTest
@testable import PocketDJ

/// When a stem swap starts (`DJBlendTiming`) and how it is conducted (`DJBlendConductor`). Pure.
final class DJBlendTests: XCTestCase {
    private static let shares = StemPower(share: [.vocals: 0.30, .drums: 0.30, .bass: 0.20, .other: 0.20])

    private static func grid(_ beat: Double) -> BeatFit {
        BeatFit(beatSeconds: beat, originSeconds: 0, onBar: true, residualSeconds: 0)
    }

    /// Two 120 BPM songs in one key with every stem; the leaving one ends at 240 s.
    private func request(position: Double) -> DJBlendTiming.Request {
        var r = DJBlendTiming.Request()
        r.position = position
        r.exit = 240
        r.outGrid = Self.grid(0.5); r.incGrid = Self.grid(0.5)
        r.outBarsTrusted = true; r.incBarsTrusted = true
        r.outKey = "8A"; r.incKey = "8A"
        r.outStems = Set(StemPart.allCases); r.incStems = Set(StemPart.allCases)
        r.outPower = Self.shares; r.incPower = Self.shares
        return r
    }

    /// A rushed chorus: the full song rises over the stems' 60 ms while the leaving song is still
    /// there. The two decks together, times the makeup, stay level.
    /// BREAK: call `rescue()` instead of `cross(stemsFading:)`, or drop the makeup from `tickCross`.
    func testTheLevelHoldsWhileARushedBlendCrossesToTheFullSong() throws {
        let b = try blend()
        func power(_ g: [StemPart: Double]) -> Double {
            StemPart.allCases.reduce(0) { $0 + (g[$1] ?? 0) * (g[$1] ?? 0) * Self.shares.weight($1) }
        }
        let steady = power(Dictionary(uniqueKeysWithValues: StemPart.allCases.map { ($0, 1) }))
        for beat in stride(from: 2.0, to: b.schedule.vocalSwapBeat, by: 2) {
            var c = DJBlendConductor(blend: b, startSongSeconds: 208, headroomDb: 6)
            for _ in 0..<40 { c.tick(songSeconds: 208 + beat * 0.5, dt: 0.05) }
            let from = c.gains
            c.cross(stemsFading: true)
            for n in 1...60 {
                c.tick(songSeconds: 208 + beat * 0.5, dt: 0.005)
                let x = min(1, max(0, (Double(n) * 0.005 - StemSync.startLead) / StemSync.handoverFade))
                let arriving = power(from.inc) * pow(cos(x * .pi / 2), 2) + steady * pow(sin(x * .pi / 2), 2)
                let level = (power(c.gains.out) + arriving) * pow(10, c.makeupDb / 10)
                XCTAssertEqual(10 * log10(level / steady), 0, accuracy: 1.5, "beat \(beat), \(n * 5) ms")
            }
            XCTAssertTrue(c.finished)
            XCTAssertEqual(power(c.gains.out), 0, accuracy: 1e-9)
        }
    }

    // MARK: Entering at the second chorus (§5.3)

    /// BREAK: remove `entry = at` from `DJBlendTiming.answer`.
    func testALateEntryIsOnABarAndItsChorusLandsOnTheVocalSwap() throws {
        for chorus in [100.0, 100.3] {
            var r = request(position: 200)
            r.chorus = chorus
            guard case .go(let b) = DJBlendTiming.answer(r) else { return XCTFail("no blend for \(chorus)") }
            let entry = try XCTUnwrap(b.entrySeconds)
            let swap = b.schedule.vocalSwapBeat
            XCTAssertEqual(entry.truncatingRemainder(dividingBy: 2), 0, accuracy: 1e-6, "on a bar line")
            XCTAssertEqual(entry + swap * 0.5, chorus, accuracy: 0.5, "the chorus lands on the swap")
            // The verse before the chorus: its voice is off at every beat of the lead-in.
            for beat in stride(from: 0, through: swap, by: 0.25) {
                XCTAssertEqual(b.schedule.gains(atBeat: beat).inc[.vocals] ?? 0, 0, accuracy: 1e-9, "beat \(beat)")
            }
        }
    }

    /// BREAK: remove the `no clean jump` guard from `DJBlendTiming.answer` (the first two), or the
    /// `abs(…) <= grid.beatSeconds` clause from `RidePlanner.entry` (the last).
    func testNoVocalStemNoBarsOrNoBarNearEnoughIsNoJump() {
        func refused(_ change: (inout DJBlendTiming.Request) -> Void) -> Bool {
            var r = request(position: 200)
            r.chorus = 100
            change(&r)
            if case .no = DJBlendTiming.answer(r) { return true }
            return false
        }
        XCTAssertTrue(refused { $0.incStems = [.drums, .bass, .other]; $0.incLock = [.vocals: 0] })
        XCTAssertTrue(refused { $0.incBarsTrusted = false })
        XCTAssertTrue(refused { $0.chorus = 101 }, "half a bar off every bar line")
        XCTAssertFalse(refused { _ in })
    }

    private struct NoBlend: Error { let answer: DJBlendTiming.Answer }

    private func blend(position: Double = 200) throws -> DJBlend {
        let answer = DJBlendTiming.answer(request(position: position))
        guard case .go(let b) = answer else { throw NoBlend(answer: answer) }
        return b
    }

    func testTheSwapStartsSixteenBarsBeforeTheExitAndWaitsUntilTheGlideIsDue() throws {
        XCTAssertEqual(DJBlendTiming.answer(request(position: 10)), .wait)
        let b = try blend()
        XCTAssertEqual(b.schedule.lengthBeats, 64)
        XCTAssertEqual(b.startSongSeconds, 208, accuracy: 1e-6)
        XCTAssertEqual(b.preRollSeconds, 6.5, accuracy: 1e-6)
    }

    func testABlendStaysWhereTheBeatsWereMeasured() throws {
        var r = request(position: 200)
        r.glideSeconds = 30
        r.outGrid?.holdsFrom = 215                 // 16 bars would start at 208
        guard case .go(let late) = DJBlendTiming.answer(r) else { return XCTFail("no blend") }
        XCTAssertEqual(late.schedule.lengthBeats, 32)
        r.outGrid?.holdsFrom = 0
        r.incGrid?.holdsTo = 17                    // 16 bars would run to 32
        guard case .go(let early) = DJBlendTiming.answer(r) else { return XCTFail("no blend") }
        XCTAssertEqual(early.schedule.lengthBeats, 32)
        r.outGrid?.holdsFrom = 239
        XCTAssertEqual(DJBlendTiming.answer(r), .no("beats drift"))
    }

    /// 75 into 150 BPM: 16 of the leaving song's bars play 51 s of the arriving one, not 26.
    /// BREAK: count the arriving song's stretch as `beats * into.beatSeconds`.
    func testAnOctavePairIsCheckedOverTheArrivingSongsOwnSeconds() throws {
        var r = request(position: 185)
        r.glideSeconds = 60
        r.outGrid = Self.grid(0.8); r.incGrid = Self.grid(0.4)
        guard case .go(let whole) = DJBlendTiming.answer(r) else { return XCTFail("no blend") }
        XCTAssertEqual(whole.schedule.lengthBeats, 64)
        r.incGrid?.holdsTo = 30
        guard case .go(let held) = DJBlendTiming.answer(r) else { return XCTFail("no blend") }
        XCTAssertEqual(held.schedule.lengthBeats, 32)
    }

    /// An early exit's beats are fitted mid-song: a blend may not run past them on a guess.
    /// BREAK: remove the `outMustHold` line from `DJBlendTiming.answer`.
    func testBeatsFittedForAnEarlyExitMustReachIt() {
        var r = request(position: 200)
        r.outGrid?.holdsTo = 233
        guard case .go = DJBlendTiming.answer(r) else { return XCTFail("a natural end is judged as before") }
        r.outMustHold = true
        XCTAssertEqual(DJBlendTiming.answer(r), .no("beats drift"))
    }

    // MARK: ⏭

    /// BREAK: in `skip`, take `wanted` as 16.
    func testASkipBlendsFromTheNextBarLineOverTheSkipFade() throws {
        let r = request(position: 100.3)              // 120 BPM: a bar is 2 s
        let tap = try XCTUnwrap(DJBlendTiming.skip(r, fadeSeconds: 15, fast: false))
        XCTAssertEqual(tap.startSongSeconds, 101, accuracy: 1e-6, "the bar at 102 is 1.7 s off: the half-bar")
        XCTAssertEqual(tap.preRollSeconds, 0.7, accuracy: 1e-6)
        XCTAssertEqual(tap.schedule.lengthBeats, 32, "15 s is 8 bars")
        XCTAssertTrue(tap.isSkip)
        XCTAssertEqual(tap.outRate, 1)
        XCTAssertEqual(DJBlendTiming.skip(r, fadeSeconds: 5, fast: true)?.schedule.lengthBeats, 8, "2 bars")
    }

    /// BREAK: drop the `skipMostWaitSeconds` test (always take the bar line).
    func testASkipStartsWithinASecondAndAHalf() throws {
        func start(_ position: Double, beat: Double) throws -> Double {
            var r = request(position: position)
            r.outGrid = Self.grid(beat); r.incGrid = Self.grid(beat)
            return try XCTUnwrap(DJBlendTiming.skip(r, fadeSeconds: 5, fast: true)).startSongSeconds
        }
        XCTAssertEqual(try start(100.8, beat: 0.5), 102, accuracy: 1e-6, "the bar line, 1.2 s off")
        XCTAssertEqual(try start(100.3, beat: 0.5), 101, accuracy: 1e-6, "the half-bar")
        XCTAssertEqual(try start(98.9, beat: 0.8), 100, accuracy: 1e-6, "the next beat")
    }

    /// No time to glide, so only the arriving song is stretched.
    /// BREAK: remove the `stretchCap` condition in `skip`.
    func testASkipBlendStretchesOnlyTheArrivingSongAndNotFar() throws {
        var r = request(position: 100)
        r.incGrid = Self.grid(0.51)
        XCTAssertEqual(try XCTUnwrap(DJBlendTiming.skip(r, fadeSeconds: 15, fast: false)).inRate, 1.02, accuracy: 1e-6)
        r.incGrid = Self.grid(0.53)
        XCTAssertNil(DJBlendTiming.skip(r, fadeSeconds: 15, fast: false))
    }

    /// BREAK: remove `end <= out.holdsTo + 0.05` in `skip`.
    func testASkipBlendNeedsBeatsWhereItIs() {
        var r = request(position: 100)
        r.outGrid?.holdsTo = 104
        XCTAssertNil(DJBlendTiming.skip(r, fadeSeconds: 5, fast: true))
    }

    func testLessRunwayTakesAShorterBlendAndNoneSaysSo() throws {
        XCTAssertEqual(try blend(position: 220).schedule.lengthBeats, 32)
        XCTAssertEqual(DJBlendTiming.answer(request(position: 239)), .no("too little left"))
    }

    func testABlendNeverTakesMoreThanTheSecondHalfOfAShortSong() {
        var r = request(position: 18)
        r.exit = 40
        guard case .go(let b) = DJBlendTiming.answer(r) else { return XCTFail("no blend") }
        XCTAssertGreaterThanOrEqual(b.startSongSeconds, 20)
    }

    func testAPairWithoutAGridOrTooFarApartGetsTheCrossfade() {
        var r = request(position: 200)
        r.incGrid = nil
        XCTAssertEqual(DJBlendTiming.answer(r), .no("no beat grid"))
        r.incGrid = Self.grid(0.4)
        XCTAssertEqual(DJBlendTiming.answer(r), .no("tempo"))
    }

    func testAnUnmeasuredSongGetsTheCrossfade() {
        var r = request(position: 200)
        r.incPower = nil
        XCTAssertEqual(DJBlendTiming.answer(r), .no("not measured"))
    }

    func testARefusedPairIsNotPlannedAgainUntilASeekBack() {
        var memo = DJBlendMemo()
        var r = request(position: 200)
        r.incGrid = Self.grid(0.4)
        XCTAssertEqual(memo.answer(r), .no("tempo"))
        r.position = 201
        XCTAssertEqual(memo.answer(r), .no("tempo"))
        XCTAssertEqual(memo.computed, 1)
        r.position = 100
        _ = memo.answer(r)
        XCTAssertEqual(memo.computed, 2)
    }

    func testMakeupFollowsTheMutesAsTheyAreNowAndStaysInTheHeadroom() throws {
        let b = try blend()
        func makeup(_ headroom: Double, _ outLock: [StemPart: Double]?) -> Double {
            var c = DJBlendConductor(blend: b, startSongSeconds: 208, headroomDb: headroom)
            c.tick(songSeconds: 220, dt: 1, outLock: outLock)
            return c.makeupDb
        }
        XCTAssertEqual(makeup(6, nil), 0, accuracy: 0.05)
        XCTAssertGreaterThan(makeup(6, [.vocals: 0]), 0.2)
        XCTAssertEqual(makeup(0, [.vocals: 0]), 0, accuracy: 1e-9)
    }

    func testALateTickLandsOnTheGainsOfTheSongsOwnBeat() throws {
        let b = try blend()
        var c = DJBlendConductor(blend: b, startSongSeconds: 208, headroomDb: 6)
        c.tick(songSeconds: 208 + 20, dt: 0.02)                  // 40 beats in one late tick
        XCTAssertEqual(c.beat, 40, accuracy: 1e-6)
        XCTAssertEqual(c.gains, b.schedule.gains(atBeat: 40))
        c.tick(songSeconds: 208 + 10, dt: 0.02)
        XCTAssertEqual(c.beat, 40, accuracy: 1e-6, "the blend never runs backwards")
        XCTAssertFalse(c.finished)
        c.tick(songSeconds: 208 + 32, dt: 0.02)
        XCTAssertTrue(c.finished)
    }

    func testARescueBringsTheNewSongToFullInOneBeatEvenOnAStoppedClock() throws {
        var c = DJBlendConductor(blend: try blend(), startSongSeconds: 208, headroomDb: 6)
        c.tick(songSeconds: 212, dt: 0.02)
        c.rescue()
        for _ in 0..<30 { c.tick(songSeconds: 212, dt: 0.02) }    // 0.6 s: over a beat of 0.5 s
        XCTAssertTrue(c.finished)
        for p in StemPart.allCases {
            XCTAssertEqual(c.gains.inc[p] ?? 0, 1, accuracy: 1e-6, p.rawValue)
            XCTAssertEqual(c.gains.out[p] ?? 1, 0, accuracy: 1e-6, p.rawValue)
        }
    }

    func testSilenceForAQuarterSecondTripsTheFloorAndASoundResetsIt() throws {
        var c = DJBlendConductor(blend: try blend(), startSongSeconds: 208, headroomDb: 6)
        XCTAssertFalse(c.fellThrough(loudestApplied: 0.05, dt: 0.2))
        XCTAssertFalse(c.fellThrough(loudestApplied: 0.5, dt: 0.1))
        XCTAssertFalse(c.fellThrough(loudestApplied: 0.05, dt: 0.2))
        XCTAssertTrue(c.fellThrough(loudestApplied: 0.05, dt: 0.1))
    }

    func testAQuietWindowWeighsLessThanAFullOne() {
        var quiet = Self.shares
        quiet.levelDb = -10
        XCTAssertEqual(quiet.weight(.drums), 0.03, accuracy: 1e-9)
        XCTAssertEqual(Self.shares.weight(.drums), 0.30, accuracy: 1e-9)
    }
}
