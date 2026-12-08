import XCTest
@testable import PocketDJ

/// The skip-adaptive listening-session core: strength thresholds, decay, affinity, expiry (injected
/// clock / place), and the re-shaping of the not-yet-played tail.
final class SmartShuffleSignalsTests: XCTestCase {

    static let now = 1_800_000_000_000.0
    typealias T = SmartShuffle.Track
    private let cfg = SmartShuffleSignals.Config()

    private func session(at: Double = SmartShuffleSignalsTests.now, place: String? = nil) -> SmartShuffleSession {
        SmartShuffleSession(id: "s", startedAtMs: at, lastActiveAtMs: at, placeId: place, seed: 7)
    }

    private func event(_ artist: String, strength: Double, at: Double = SmartShuffleSignalsTests.now,
                       bpm: Double? = nil, camelot: String? = nil, genre: String? = nil) -> SmartShuffleSession.Event {
        .init(songId: "e_\(artist)", atMs: at, strength: strength, artistKeys: [artist], albumId: nil,
              genre: genre, bpm: bpm, camelot: camelot, sentiment: [])
    }

    func testStrengthThresholds() {
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: true, fraction: 0.149, cfg), -1.0, "fast skip")
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: true, fraction: 0.15, cfg), -0.6, "skip")
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: true, fraction: 0.49, cfg), -0.6)
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: false, fraction: 0.5, cfg), 0.0, "exactly half is not a skip")
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: false, fraction: 0.9, cfg), 0.5, "listened through")
        XCTAssertEqual(SmartShuffleSignals.strength(skipped: false, fraction: 1.0, cfg), 0.5)
    }

    func testAffinityHalvesAtHalfLife() {
        let s = SmartShuffleSignals.recording(session(), event("a", strength: -0.8))
        let t = T(songId: "x", artistKeys: ["a"])
        let fresh = SmartShuffleSignals.affinity(t, s, nowMs: Self.now, cfg)
        let aged = SmartShuffleSignals.affinity(t, s, nowMs: Self.now + cfg.halfLifeMs, cfg)
        XCTAssertEqual(fresh, -0.8, accuracy: 1e-9)
        XCTAssertEqual(aged, fresh / 2, accuracy: 1e-9)
    }

    func testAffinityClampsAndIgnoresUnrelated() {
        var s = session()
        for _ in 0..<5 { s = SmartShuffleSignals.recording(s, event("a", strength: -1)) }
        XCTAssertEqual(SmartShuffleSignals.affinity(T(songId: "x", artistKeys: ["a"]), s, nowMs: Self.now, cfg), -1)
        XCTAssertEqual(SmartShuffleSignals.affinity(T(songId: "y", artistKeys: ["zzz"]), s, nowMs: Self.now, cfg), 0)
    }

    func testSimilarTempoKeyGenreIsPulledWithoutSharedArtist() {
        let s = SmartShuffleSignals.recording(session(), event("a", strength: -1, bpm: 120, camelot: "8A", genre: "rock"))
        let like = T(songId: "x", artistKeys: ["b"], bpm: 122, camelot: "8A", genre: "rock")
        let unlike = T(songId: "y", artistKeys: ["c"], bpm: 90, camelot: "3B", genre: "jazz")
        XCTAssertLessThan(SmartShuffleSignals.affinity(like, s, nowMs: Self.now, cfg), -0.5)
        XCTAssertEqual(SmartShuffleSignals.affinity(unlike, s, nowMs: Self.now, cfg), 0)
    }

    func testExpiryIdleAndPlace() {
        let s = session(place: "plc_home")
        XCTAssertEqual(SmartShuffleSignals.expiry(s, nowMs: Self.now + 30 * 60_000, placeId: "plc_home", cfg), .idle)
        XCTAssertNil(SmartShuffleSignals.expiry(s, nowMs: Self.now + 30 * 60_000 - 1000, placeId: "plc_home", cfg))
        XCTAssertEqual(SmartShuffleSignals.expiry(s, nowMs: Self.now + 1000, placeId: "plc_work", cfg), .newPlace)
        XCTAssertNil(SmartShuffleSignals.expiry(s, nowMs: Self.now + 1000, placeId: nil, cfg), "unknown place / a trip never resets")
        XCTAssertNil(SmartShuffleSignals.expiry(session(place: nil), nowMs: Self.now + 1000, placeId: "plc_work", cfg),
                     "a nil session place adopts the first known one")
        XCTAssertEqual(SmartShuffleSignals.adopting(session(place: nil), placeId: "plc_work").placeId, "plc_work")
    }

    func testRecordingCapsEventsAndAdvancesActivity() {
        var s = session()
        for i in 0..<250 { s = SmartShuffleSignals.recording(s, event("a\(i)", strength: -0.6, at: Self.now + Double(i))) }
        XCTAssertEqual(s.events.count, SmartShuffleSignals.maxEvents)
        XCTAssertEqual(s.events.last?.songId, "e_a249")
        XCTAssertEqual(s.lastActiveAtMs, Self.now + 249)
    }

    func testSessionRoundTripsThroughCodable() throws {
        var s = session(place: "plc_x")
        s = SmartShuffleSignals.recording(s, event("a", strength: -1, bpm: 100, camelot: "5A", genre: "pop"))
        let back = try JSONDecoder().decode(SmartShuffleSession.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
    }

    // MARK: re-shaping the tail

    private func tail() -> [T] {
        // 10 artists x 4 songs, tempo/key clustered per artist.
        (0..<40).map { i in
            T(songId: "sng_\(i)", artistKeys: ["a\(i % 10)"], bpm: 100 + Double(i % 10) * 6,
              camelot: "\(i % 10 + 1)A", genre: "g\(i % 3)")
        }
    }

    private func meanRank(_ order: [UUID], of rows: [T]) -> Double {
        let ids = Set(rows.map(\.uid))
        let idx = order.enumerated().filter { ids.contains($0.element) }.map { Double($0.offset) }
        return idx.reduce(0, +) / Double(idx.count)
    }

    func testSkipPushesSimilarRowsLaterAndKeepsEveryRow() {
        let up = tail()
        let skippedArtist = up.filter { $0.artistKeys == ["a2"] }
        let s = SmartShuffleSignals.recording(session(), event("a2", strength: -1, bpm: 112, camelot: "3A", genre: "g2"))
        var with = 0.0, without = 0.0
        for seed in UInt64(1)...30 {
            let base = SmartShuffle.Input(upcoming: up, nowMs: Self.now, seed: seed)
            var adapted = base; adapted.signals = s
            let a = SmartShuffle.order(adapted), b = SmartShuffle.order(base)
            XCTAssertEqual(Set(a.order), Set(up.map(\.uid)), "the set of rows is unchanged")
            XCTAssertEqual(a.order.count, up.count)
            with += meanRank(a.order, of: skippedArtist); without += meanRank(b.order, of: skippedArtist)
        }
        XCTAssertGreaterThan(with / 30, without / 30 + 3, "the skipped artist's songs move later")
    }

    func testCompletedListenAndLikePullSimilarRowsEarlier() {
        let up = tail()
        let liked = up.filter { $0.artistKeys == ["a5"] }
        let s = SmartShuffleSignals.recording(session(), event("a5", strength: 1.0, bpm: 130, camelot: "6A", genre: "g2"))
        var with = 0.0, without = 0.0
        for seed in UInt64(1)...30 {
            let base = SmartShuffle.Input(upcoming: up, nowMs: Self.now, seed: seed)
            var adapted = base; adapted.signals = s
            with += meanRank(SmartShuffle.order(adapted).order, of: liked)
            without += meanRank(SmartShuffle.order(base).order, of: liked)
        }
        XCTAssertLessThan(with / 30, without / 30 - 3)
    }

    func testOldSignalsFadeAway() {
        let up = tail()
        let artist = up.filter { $0.artistKeys == ["a2"] }
        let old = SmartShuffleSignals.recording(session(at: Self.now - 8 * cfg.halfLifeMs),
                                                event("a2", strength: -1, at: Self.now - 8 * cfg.halfLifeMs))
        var withOld = 0.0, without = 0.0
        for seed in UInt64(1)...30 {
            let base = SmartShuffle.Input(upcoming: up, nowMs: Self.now, seed: seed)
            var adapted = base; adapted.signals = old
            withOld += meanRank(SmartShuffle.order(adapted).order, of: artist)
            without += meanRank(SmartShuffle.order(base).order, of: artist)
        }
        XCTAssertEqual(withOld / 30, without / 30, accuracy: 1.5)
    }
}
