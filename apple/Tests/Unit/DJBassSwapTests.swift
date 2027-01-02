import XCTest
@testable import PocketDJ

/// The EQ bass swap's plan (np-dj-vibe §4.4 rung 2): where it starts, how long it is, and what the
/// two low shelves do. Pure; the engine's half is in `BlendEngineLoudnessTests`.
final class DJBassSwapTests: XCTestCase {
    private let grid = BeatFit(beatSeconds: 0.5, originSeconds: 0, onBar: true, residualSeconds: 0)

    /// A 120 BPM pair, 182 s into a 200 s song. No stems, no shares.
    private func request() -> DJBlendTiming.Request {
        var r = DJBlendTiming.Request()
        r.position = 182
        r.exit = 200
        r.outGrid = grid
        r.incGrid = grid
        r.outBarsTrusted = true
        r.incBarsTrusted = true
        return r
    }

    private func blend(_ r: DJBlendTiming.Request, file: StaticString = #filePath, line: UInt = #line) throws -> DJBlend {
        guard case .go(let b) = DJBlendTiming.bassSwap(r) else {
            XCTFail("no swap: \(DJBlendTiming.bassSwap(r))", file: file, line: line)
            throw CancellationError()
        }
        return b
    }

    /// The two decks' lows (shelf x fader) as a share of one song's power.
    private func lows(_ shelf: (out: Double, inc: Double), _ g: BlendGains) -> (out: Double, inc: Double) {
        (pow(10, shelf.out / 20) * (g.out[.other] ?? 0), pow(10, shelf.inc / 20) * (g.inc[.other] ?? 0))
    }

    private func assertOneBass(_ l: (out: Double, inc: Double), _ at: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(10 * log10(l.out * l.out + l.inc * l.inc), 0, accuracy: 1, at, file: file, line: line)
        XCTAssertLessThanOrEqual(l.out, 1 + 1e-9, at, file: file, line: line)
        XCTAssertLessThanOrEqual(l.inc, 1 + 1e-9, at, file: file, line: line)
    }

    /// BREAK: in `BlendSchedule.shelfDb(low:fade:)` use `20 * log10(low)` (no making up for the
    /// fader: the bass dips 3 dB at the middle).
    func testTheLowEndStaysAtOneSongsPowerAllTheWay() throws {
        let s = try blend(request()).schedule
        // 0.01 beat is 5 ms at 120 BPM.
        for beat in stride(from: 0.0, through: s.lengthBeats, by: 0.01) {
            assertOneBass(lows(s.shelfDb(atBeat: beat), s.gains(atBeat: beat)), "beat \(beat)")
        }
    }

    /// BREAK: in `lowAngle(atBeat:)` drop `- vocalSwapBeat` (the bass changes hands on beat 0),
    /// or divide by 4 instead of clamping to one beat.
    func testTheBassChangesHandsOverOneBeatOnTheMiddleBar() throws {
        let b = try blend(request())
        let s = b.schedule
        XCTAssertEqual(s.kind, .bassSwapEQ)
        XCTAssertEqual(s.lengthBeats, 16)
        XCTAssertEqual(s.vocalSwapBeat, 8)
        XCTAssertEqual(b.startSongSeconds, 192)
        XCTAssertEqual(s.shelfDb(atBeat: 0).out, 0, accuracy: 1e-9)
        XCTAssertEqual(s.shelfDb(atBeat: 8).out, 3.01, accuracy: 0.01)
        XCTAssertEqual(s.shelfDb(atBeat: 8).inc, -30)
        XCTAssertEqual(s.shelfDb(atBeat: 9).out, -30)
        XCTAssertGreaterThan(s.shelfDb(atBeat: 9).inc, 2)
        XCTAssertEqual(s.shelfDb(atBeat: 16).inc, 0, accuracy: 1e-9)
        // Never both basses within 12 dB of full at once for more than a beat.
        let both = stride(from: 0.0, through: 16, by: 0.05).filter {
            let l = lows(s.shelfDb(atBeat: $0), s.gains(atBeat: $0))
            return l.out > 0.25 && l.inc > 0.25
        }
        XCTAssertLessThanOrEqual(Double(both.count) * 0.05, 1.0)
        // The whole songs cross at equal power.
        for beat in stride(from: 0.0, through: 16, by: 1) {
            let g = s.gains(atBeat: beat)
            XCTAssertEqual(pow(g.out[.other]!, 2) + pow(g.inc[.other]!, 2), 1, accuracy: 1e-9)
        }
    }

    /// BREAK: in the bass-swap branch of `DJBlendConductor.tick` start a rescue's angle from 0
    /// instead of `rescueAngle`, or keep the schedule's angle while rescuing.
    func testARescueKeepsOneBassFromWhereverItStarts() throws {
        let b = try blend(request())
        for from in [0.0, 3, 7.9, 8.25, 8.5, 9, 12, 15.5] {
            var c = DJBlendConductor(blend: b, startSongSeconds: 192, headroomDb: 6)
            c.tick(songSeconds: 192 + from * 0.5, dt: 0.01)
            c.rescue()
            for i in 0...102 {     // (a beat is 100 ticks)
                if i > 0 { c.tick(songSeconds: nil, dt: 0.005) }
                assertOneBass(lows((c.outShelfDb, c.incShelfDb), c.gains), "from \(from), tick \(i)")
            }
            XCTAssertTrue(c.finished)
            XCTAssertEqual(c.outShelfDb, -30, "from \(from)")
            XCTAssertEqual(c.incShelfDb, 0, accuracy: 1e-9, "from \(from)")
        }
    }

    /// BREAK: remove the `at < min(last, …)` line in `DJBlendTiming.bassSwap`.
    func testWordTimesThatPutTwoVoicesTogetherRefuseEveryLength() {
        var r = request()
        r.vocalEnd = 198            // singing to near the end
        r.incFirstVocal = 2         // and the new song two seconds in: 194 on the old one's clock
        XCTAssertEqual(DJBlendTiming.bassSwap(r), .no("two voices"))
        r.incFirstVocal = 7         // 199: after the last word
        guard case .go(let late) = DJBlendTiming.bassSwap(r) else { return XCTFail("no swap") }
        XCTAssertEqual(late.schedule.lengthBeats, 16)
        r.incFirstVocal = nil
        guard case .go = DJBlendTiming.bassSwap(r) else { return XCTFail("unknown times: four bars") }
    }

    /// BREAK: remove `guard key.fit != .clash`.
    func testKeysThatClashCrossfade() {
        var r = request()
        r.outKey = "8A"
        r.incKey = "11A"
        XCTAssertEqual(DJBlendTiming.bassSwap(r), .no("keys clash"))
        r.incKey = "8A"
        guard case .go = DJBlendTiming.bassSwap(r) else { return XCTFail("no swap") }
    }

    /// BREAK: remove the `r.holdForStems` line.
    func testUnmeasuredStemsHoldTheSwapToItsLatestStart() {
        var r = request()           // starts at 192; 182 is early enough to go at once
        r.holdForStems = true
        XCTAssertEqual(DJBlendTiming.bassSwap(r), .wait)
        r.position = 188.9
        XCTAssertEqual(DJBlendTiming.bassSwap(r), .wait)
        r.position = 189.5          // within the slack of the latest start (190.5)
        guard case .go = DJBlendTiming.bassSwap(r) else { return XCTFail("held past its start") }
    }

    /// BREAK: remove `guard leavingDone || arrivingWaits else { continue }` (always 8 bars).
    func testEightBarsOnlyWhenOneSongIsNotSinging() throws {
        XCTAssertEqual(try blend(request()).schedule.lengthBeats, 16, "word times say nothing")
        var done = request()
        done.vocalEnd = 180                      // the last word is over before eight bars start (184)
        XCTAssertEqual(try blend(done).schedule.lengthBeats, 32)
        XCTAssertEqual(try blend(done).startSongSeconds, 184)
        var late = request()
        late.vocalEnd = 190                      // still singing into them
        XCTAssertEqual(try blend(late).schedule.lengthBeats, 16)
        var intro = request()
        intro.incFirstVocal = 20                 // the new song sings after the overlap
        XCTAssertEqual(try blend(intro).schedule.lengthBeats, 32)
        intro.incFirstVocal = 6
        XCTAssertEqual(try blend(intro).schedule.lengthBeats, 16)
    }

    /// BREAK: drop the tempo guard in `DJBlendTiming.bassSwap`.
    func testNoGridOrTemposTooFarApartHaveNoSwap() {
        var none = request()
        none.incGrid = nil
        XCTAssertEqual(DJBlendTiming.bassSwap(none), .no("no beat grid"))
        var far = request()
        far.incGrid = BeatFit(beatSeconds: 60.0 / 140, originSeconds: 0, onBar: true, residualSeconds: 0)
        XCTAssertEqual(DJBlendTiming.bassSwap(far), .no("tempo"))
        var short = request()
        short.position = 199
        XCTAssertEqual(DJBlendTiming.bassSwap(short), .no("too little left"))
        var early = request()
        early.position = 100
        XCTAssertEqual(DJBlendTiming.bassSwap(early), .wait)
    }

    /// Asked to cross from stems, a swap is rescued: there are none.
    /// BREAK: remove the `guard !isBassSwap` line in `DJBlendConductor.cross`.
    func testCrossingFromStemsIsAPlainRescue() throws {
        var c = DJBlendConductor(blend: try blend(request()), startSongSeconds: 192, headroomDb: 6)
        XCTAssertEqual(c.outShelfDb, 0, accuracy: 1e-9)
        XCTAssertEqual(c.incShelfDb, -30)
        c.tick(songSeconds: 193, dt: 0.01)
        c.cross(stemsFading: false)
        XCTAssertTrue(c.rescuing)
        c.tick(songSeconds: 193.5, dt: 0.5)
        XCTAssertTrue(c.finished)
        XCTAssertEqual(c.outShelfDb, -30)
        XCTAssertEqual(c.incShelfDb, 0, accuracy: 1e-9)
        XCTAssertEqual(c.gains.inc[.other]!, 1, accuracy: 1e-9)
        XCTAssertEqual(c.gains.out[.other]!, 0, accuracy: 1e-9)
        XCTAssertEqual(c.makeupDb, 0)
    }
}
