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

    /// BREAK: in `BlendPlanner.schedule` make `incShelfDb` `[(0, 0), (length, 0)]` (both basses
    /// throughout), or move `mid` off the bar line.
    func testTheBassChangesHandsOverOneBeatOnTheMiddleBar() throws {
        let b = try blend(request())
        let s = b.schedule
        XCTAssertEqual(s.kind, .bassSwapEQ)
        XCTAssertEqual(s.lengthBeats, 16)
        XCTAssertEqual(s.vocalSwapBeat, 8)
        XCTAssertEqual(b.startSongSeconds, 192)
        let out = try XCTUnwrap(s.outShelfDb), inc = try XCTUnwrap(s.incShelfDb)
        XCTAssertEqual(out.gain(atBeat: 8), 0)
        XCTAssertEqual(inc.gain(atBeat: 8), -30)
        XCTAssertEqual(out.gain(atBeat: 9), -30)
        XCTAssertEqual(inc.gain(atBeat: 9), 0)
        // Never both within 12 dB of full at once for more than a beat.
        let both = stride(from: 0.0, through: 16, by: 0.05).filter {
            out.gain(atBeat: $0) > -12 && inc.gain(atBeat: $0) > -12
        }
        XCTAssertLessThanOrEqual(Double(both.count) * 0.05, 1.0)
        // The whole songs cross at equal power.
        for beat in stride(from: 0.0, through: 16, by: 1) {
            let g = s.gains(atBeat: beat)
            XCTAssertEqual(pow(g.out[.other]!, 2) + pow(g.inc[.other]!, 2), 1, accuracy: 1e-9)
        }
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

    /// A rescue moves the shelves with the gains; asking it to cross from stems is the same rescue.
    /// BREAK: remove the `guard !isBassSwap` line in `DJBlendConductor.cross`, or the rescuing
    /// branch of the shelves in `tick`.
    func testARescueHandsTheBassOverInOneBeat() throws {
        var c = DJBlendConductor(blend: try blend(request()), startSongSeconds: 192, headroomDb: 6)
        XCTAssertEqual(c.outShelfDb, 0)
        XCTAssertEqual(c.incShelfDb, -30)
        c.tick(songSeconds: 193, dt: 0.01)
        c.cross(stemsFading: false)
        XCTAssertTrue(c.rescuing)
        c.tick(songSeconds: 193.5, dt: 0.5)
        XCTAssertTrue(c.finished)
        XCTAssertEqual(c.outShelfDb, -30, accuracy: 1e-9)
        XCTAssertEqual(c.incShelfDb, 0, accuracy: 1e-9)
        XCTAssertEqual(c.gains.inc[.other]!, 1, accuracy: 1e-9)
        XCTAssertEqual(c.gains.out[.other]!, 0, accuracy: 1e-9)
        XCTAssertEqual(c.makeupDb, 0)
    }
}
