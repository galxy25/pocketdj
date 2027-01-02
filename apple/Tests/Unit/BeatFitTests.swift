import XCTest
@testable import PocketDJ

/// The local beat line a blend counts on (`BeatFit`). Pure.
final class BeatFitTests: XCTestCase {
    private static let frame = 512.0 / 22_050          // 23 ms, the analyser's
    private static let phase = 0.137

    /// A true 120 BPM song as the sidecar stores it: every beat on the nearest 23 ms frame.
    private func beats(_ count: Int = 440) -> [Int] {
        (0..<count).map { Int(((Self.phase + 0.5 * Double($0)) / Self.frame).rounded() * Self.frame * 1000) }
    }
    private var downbeats: [Int] { beats().enumerated().filter { $0.offset % 4 == 0 }.map(\.element) }

    private func assertTrueGrid(_ f: BeatFit, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(f.bpm, 120, accuracy: 0.12, file: file, line: line)
        let beat = Self.phase + 0.5 * 400              // 200 s
        let predicted = f.originSeconds + ((beat - f.originSeconds) / f.beatSeconds).rounded() * f.beatSeconds
        XCTAssertEqual(predicted, beat, accuracy: 0.015, file: file, line: line)
    }

    func testQuantisedBeatsGiveTheTrueTempoAndPhase() throws {
        let f = try XCTUnwrap(BeatFit.fit(beatsMs: beats(), downbeatsMs: downbeats, near: 184))
        assertTrueGrid(f)
        XCTAssertTrue(f.onBar)
        let beatsFromTheFirstBar = (f.originSeconds - Self.phase) / 0.5
        XCTAssertEqual(beatsFromTheFirstBar / 4, (beatsFromTheFirstBar / 4).rounded(), accuracy: 0.02)
    }

    func testADroppedBeatAndDoubledOnesDoNotMoveIt() throws {
        var odd = beats()
        for i in [379, 366, 355] { odd.insert(odd[i] + 250, at: i + 1) }
        odd.remove(at: 362)
        assertTrueGrid(try XCTUnwrap(BeatFit.fit(beatsMs: odd, downbeatsMs: downbeats, near: 184)))
    }

    func testTheLineHoldsOnlyAsFarAsTheBeatsStayOnIt() throws {
        // Everything before beat 340 (170 s) sits 120 ms late.
        let moved = beats().enumerated().map { $0.offset < 340 ? $0.element + 120 : $0.element }
        let f = try XCTUnwrap(BeatFit.fit(beatsMs: moved, downbeatsMs: downbeats, near: 184))
        XCTAssertEqual(f.holdsFrom, 170.6, accuracy: 1.5)
        XCTAssertEqual(f.holdsTo, Double(try XCTUnwrap(moved.last)) / 1000, accuracy: 0.001)
    }

    func testAHalfTimeListIsCountedAtTheSongsBeat() throws {
        let slow = (0..<100).map { 200 + 1_000 * $0 }
        let bars = slow.enumerated().filter { $0.offset % 4 == 0 }.map(\.element)
        let f = try XCTUnwrap(BeatFit.fit(beatsMs: slow, downbeatsMs: bars, near: 60))
        XCTAssertEqual(f.bpm, 120, accuracy: 0.12)
        XCTAssertTrue(f.onBar)
        let fromADownbeat = (f.originSeconds - 0.2) / 4
        XCTAssertEqual(fromADownbeat, fromADownbeat.rounded(), accuracy: 0.01)
    }

    func testEveryFourthDetectedBeatAfterADroppedOneIsNotABarLine() throws {
        var detected = beats()
        detected.remove(at: 41)
        let counted = detected.enumerated().filter { $0.offset % 4 == 0 }.map(\.element)
        XCTAssertFalse(try XCTUnwrap(BeatFit.fit(beatsMs: detected, downbeatsMs: counted, near: 184)).onBar)
    }

    func testADriftingStretchOrTooFewBeatsHaveNoGrid() {
        var t = 0.0
        let drifting = (0..<48).map { i -> Int in
            t += 0.5 + 0.08 * Double(i) / 47
            return Int(t * 1000)
        }
        XCTAssertNil(BeatFit.fit(beatsMs: drifting, downbeatsMs: [], near: 13))
        XCTAssertNil(BeatFit.fit(beatsMs: beats(20), downbeatsMs: [], near: 5))
    }
}
