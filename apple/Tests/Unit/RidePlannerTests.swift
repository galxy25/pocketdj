import XCTest
@testable import PocketDJ

/// Where DJ Mode may leave a song early (np-dj-vibe §5.2).
final class RidePlannerTests: XCTestCase {

    /// 2 s bars (120 bpm) for `seconds`, phrase lines every fourth.
    private func map(vocalEndMs: Int?, seconds: Int = 240, bars: Bool = true, trusted: Bool = true) -> SongMap {
        var m = SongMap(lengthMs: seconds * 1000)
        m.vocalEndMs = vocalEndMs
        m.trust.vocalEnd = trusted
        if bars {
            m.barLinesMs = stride(from: 0, to: seconds * 1000, by: 2000).map { $0 }
            m.phraseLinesMs = stride(from: 0, to: seconds * 1000, by: 8000).map { $0 }
            m.trust.bars = true
        }
        return m
    }

    func testFourBarsAfterTheFirstPhraseLineAfterTheSinging() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 201_000), audibleEndSeconds: 240), 216)
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 208_000), audibleEndSeconds: 240), 216, "on the line")
    }

    func testWithoutBarsItIsEightSecondsAfterTheSinging() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 201_000, bars: false), audibleEndSeconds: 240), 209)
        var untrusted = map(vocalEndMs: 201_000)
        untrusted.trust.bars = false
        XCTAssertEqual(RidePlanner.exit(map: untrusted, audibleEndSeconds: 240), 209)
    }

    func testNeverEarlierThan45SecondsBeforeTheAudibleEnd() {
        for seconds in stride(from: 100, through: 400, by: 37) {
            for vocal in stride(from: 1_000, to: seconds * 1000, by: 3_300) {
                for bars in [true, false] {
                    for end in [Double(seconds), Double(seconds) - 12.3] {
                        guard let exit = RidePlanner.exit(map: map(vocalEndMs: vocal, seconds: seconds, bars: bars),
                                                          audibleEndSeconds: end) else { continue }
                        XCTAssertGreaterThanOrEqual(exit, end - 45, "vocal \(vocal) of \(seconds)")
                        XCTAssertLessThanOrEqual(exit, end - RidePlanner.minEarlySeconds)
                    }
                }
            }
        }
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 30_000), audibleEndSeconds: 240), 195)
    }

    func testAShortSongKeepsHalf() {
        XCTAssertEqual(RidePlanner.exit(map: map(vocalEndMs: 5_000, seconds: 60, bars: false), audibleEndSeconds: 60), 30)
    }

    func testNoTrustedVocalEndIsTodaysExit() {
        XCTAssertNil(RidePlanner.exit(map: nil, audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: nil), audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: 200_000, trusted: false), audibleEndSeconds: 240))
        XCTAssertNil(RidePlanner.exit(map: map(vocalEndMs: 236_000), audibleEndSeconds: 240), "sung to the end")
    }
}
