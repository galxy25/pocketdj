import XCTest
@testable import PocketDJ

/// Rip ahead that can keep up (Levi, 2026-12-31): which songs of the live queue to rip in time, and
/// a DJ order that plays longer songs first while nothing can blend yet.
@MainActor
final class RipAheadTests: XCTestCase {
    typealias Row = RipAhead.Row
    typealias C = DJSetPlanner.Candidate

    override func tearDown() async throws {
        RipServerPlaybackProvider.yieldSeconds = 60
        IdleRipStub.reset()
    }

    private func row(_ id: String, _ seconds: Int?, _ r: RipAhead.Readiness = .rippable) -> Row {
        Row(id: id, lengthMs: seconds.map { $0 * 1000 }, readiness: r)
    }

    // MARK: picks

    func testASongThatCannotFinishInTimeIsSkippedForOnesThatCan() {
        // 200 s left. a needs 200+15+40 and is next: too late. b starts at 400 s, c at 600 s.
        let p = RipAhead.picks(remainingMs: 200_000, rows: [row("a", 200), row("b", 200), row("c", 200)])
        XCTAssertEqual(p, ["b", "c"])
    }

    func testAShortNextSongMakesItBehindALongOne() {
        XCTAssertEqual(RipAhead.picks(remainingMs: 300_000, rows: [row("a", 120)]), ["a"])
        // The edge: 120 + 15 + 40 = 175 s.
        XCTAssertEqual(RipAhead.picks(remainingMs: 175_000, rows: [row("a", 120)]), ["a"])
        XCTAssertEqual(RipAhead.picks(remainingMs: 174_999, rows: [row("a", 120)]), [])
    }

    func testRipsAlreadyAskedForTakeTheirMacFirst() {
        // One Mac, busy 215 s with w. x starts at 400 s and would land at 215+215+40 = 470: too late.
        let rows = [row("w", 200, .requested(elapsedMs: 0)), row("x", 200), row("y", 200)]
        XCTAssertEqual(RipAhead.picks(remainingMs: 200_000, rows: rows, lanes: 1), ["y"])
        // 190 s of w is already captured: x makes it, and then y does not (one Mac).
        let late = [row("w", 200, .requested(elapsedMs: 190_000)), row("x", 200), row("y", 200)]
        XCTAssertEqual(RipAhead.picks(remainingMs: 200_000, rows: late, lanes: 1), ["x", "y"])
    }

    func testReadyAndUnrippableRowsAreNeverAskedFor() {
        let rows = [row("a", 300, .ready), row("b", 300, .never), row("c", 200)]
        XCTAssertEqual(RipAhead.picks(remainingMs: 1, rows: rows), ["c"])
    }

    func testNeverMoreThanSixOutstanding() {
        let busy = (0..<4).map { row("w\($0)", 60, .requested(elapsedMs: 0)) }
        let rows = [row("long", 480, .ready)] + busy + (0..<6).map { row("r\($0)", 60) }
        XCTAssertEqual(RipAhead.picks(remainingMs: 480_000, rows: rows), ["r0", "r1"])
    }

    func testAnUnknownLengthCountsAsTheDefault() {
        XCTAssertEqual(RipAhead.picks(remainingMs: 264_999, rows: [row("a", nil)]), [])
        XCTAssertEqual(RipAhead.picks(remainingMs: 265_000, rows: [row("a", nil)]), ["a"])
    }

    // MARK: DJ order

    private func cand(_ id: String, _ seconds: Int, _ r: RipAhead.Readiness = .rippable, bpm: Double? = nil,
                      artist: String? = nil, fixed: Bool = false) -> C {
        var c = C(songId: id, bpm: bpm, camelot: nil, genre: nil, year: nil, collections: [], fixed: fixed)
        c.artists = [artist ?? id]
        c.lengthMs = seconds * 1000
        c.readiness = r
        return c
    }

    private func order(_ rows: [C], left: Int?) -> [String] {
        let r = DJSetPlanner.plan(current: nil, upcoming: rows, state: DJSetPlanner.State(seed: 7),
                                  options: DJSetPlanner.Options(tempoWaves: true, pockets: false, key: false),
                                  ripRemainingMs: left.map { $0 * 1000 })
        let names = Dictionary(uniqueKeysWithValues: rows.map { ($0.uid, $0.songId) })
        return r.order.map { names[$0]! }
    }

    func testTheLongestSongPlaysFirstWhenNothingCanBlend() {
        let o = order([cand("s1", 150), cand("s2", 160), cand("long", 400), cand("s3", 170)], left: 60)
        XCTAssertEqual(o.first, "long")
        XCTAssertEqual(Set(o), ["s1", "s2", "long", "s3"], "every song keeps its place in the set")
    }

    func testAVeryLongSongIsNotTheFillerWhileAShorterOneExists() {
        XCTAssertEqual(order([cand("s", 150), cand("epic", 1_200), cand("l", 400)], left: 30).first, "l")
        XCTAssertEqual(order([cand("epic", 1_200)], left: 30), ["epic"])
    }

    func testASongWithItsAudioBeatsALongerOneWithout() {
        XCTAssertEqual(order([cand("long", 400), cand("have", 150, .ready)], left: 60).first, "have")
    }

    func testARipThatLandsInTimePlaysNextAndOneThatDoesNotWaits() {
        // w has 10 s + overhead + margin to go: in time for a slot 100 s away, not for one 30 s away.
        let w = cand("w", 200, .requested(elapsedMs: 190_000))
        XCTAssertEqual(order([cand("have", 150, .ready), w], left: 100).first, "w")
        XCTAssertEqual(order([w, cand("long", 400)], left: 30), ["long", "w"])
    }

    func testFixedRowsKeepTheirSlot() {
        let o = order([cand("next", 120, fixed: true), cand("s", 150), cand("long", 400)], left: 20)
        XCTAssertEqual(o.first, "next")
    }

    func testArtistSpacingHoldsWhileChoosingMixableSongs() {
        let rows = [cand("a1", 150, .ready, artist: "A"), cand("a2", 150, .ready, artist: "A"), cand("b", 150, .ready, artist: "B")]
        let o = order(rows, left: 60)
        XCTAssertEqual(o[1], "b", "two songs by one artist stay apart")
    }

    func testWithoutRipTimingTheOrderIsTheOldOne() {
        let rows = (0..<12).map { cand("s\($0)", 100 + $0 * 20, $0 % 3 == 0 ? .ready : .rippable, bpm: $0 % 2 == 0 ? 92 : 126) }
        let plain = rows.map { c -> C in var d = c; d.lengthMs = nil; d.readiness = .never; return d }
        XCTAssertEqual(order(rows, left: nil), order(plain, left: nil))
        XCTAssertNotEqual(order(rows, left: 60), order(rows, left: nil), "precondition: timing changes this queue")
    }

    /// A whole never-played playlist, played with the plan's own timing: blends start by the third song.
    func testAFreshPlaylistStartsBlendingByTheThirdSong() {
        let lengths = [215, 188, 305, 242, 176, 264, 198, 331, 224, 207, 251, 189]
        var rows = lengths.enumerated().map { cand("s\($0)", $1) }
        rows = { let r = order(rows, left: 210); return r.map { id in rows.first { $0.songId == id }! } }()
        let picks = RipAhead.picks(remainingMs: 210_000, rows: rows.map { .init(id: $0.songId, lengthMs: $0.lengthMs, readiness: $0.readiness) })
        let upNext = rows.map(\.songId)
        XCTAssertTrue(picks.contains(upNext[1]), "picks \(picks) next \(upNext)")
        XCTAssertTrue(picks.contains(upNext[2]), "picks \(picks) next \(upNext)")
        XCTAssertGreaterThanOrEqual(picks.count, 4)
    }

    // MARK: the prefetch plan

    func testThePlanUsesThePicksAndKeepsItsGuards() {
        let ups = ["x", "y", "z"].map {
            NowPlayingPrefetcher.Track(songId: $0, audioId: $0, title: $0, artist: "A", songLocal: false, songFetchable: false,
                                       stemsLocal: [], stemsRemote: true, source: .appleMusicOnly)
        }
        func rips(_ picks: [String]?, owner: Bool = true, net: NowPlayingPrefetcher.Network = .unmetered,
                  mix: Bool = true) -> [String] {
            NowPlayingPrefetcher.plan(.init(current: nil, upcoming: ups, stemLock: StemLockState(),
                                            mixMode: NPMixModeState(enabled: mix), network: net, window: 3, stemLockWindow: 3,
                                            cellular: .nextSong, isCatalogOwner: owner, ripPicks: picks)).rips
        }
        XCTAssertEqual(rips(["z", "far"]), ["z", "far"])
        XCTAssertEqual(rips([]), [], "nothing can land in time: nothing is asked for")
        XCTAssertEqual(rips(nil), ["x", "y"])
        XCTAssertEqual(rips(["z"], owner: false), [])
        XCTAssertEqual(rips(["z"], net: .offline), [])
        XCTAssertEqual(rips(["z"], mix: false), [])
    }

    // MARK: the sequencer

    private struct Rig { let rips: RipsStore; let seq: SetlistPlayer; let pf: NowPlayingPrefetcher; let coord: PlaybackCoordinator; let asked: Asked }
    private final class Asked { var ids: [String] = [] }

    /// "cur" has its audio; every other song is Apple Music only.
    private func rig(owner: Bool = true) throws -> Rig {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IdleRipStub.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = "https://server.test"
        settings.ripToken = ""
        rips.settings = settings
        rips.setManifest(["cur": .init(key: "rips/cur.mp3", source: "digital")])
        let burns = try MixBurnFixture.burnStore(ids: ["cur"], rips: rips, lengths: ["cur": 8])
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        coord.isCatalogOwner = { owner }
        coord.sourceOfSong = { _ in Config.appleMusicSourceName }
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let pf = NowPlayingPrefetcher()
        let asked = Asked()
        pf.requestRip = { asked.ids.append($0) }
        seq.prefetcher = pf
        addTeardownBlock { @MainActor in seq.stop() }
        return Rig(rips: rips, seq: seq, pf: pf, coord: coord, asked: asked)
    }

    private func item(_ id: String, _ seconds: Int) -> SetlistPlayer.Item {
        var i = SetlistPlayer.Item(id: id, title: id, artist: id)
        i.lengthMs = seconds * 1000
        return i
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while !predicate() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), "timed out waiting: \(message)")
    }

    func testMixModeKeepsTheOrderAndAsksForTheSongsThatCanLand() async throws {
        let r = try rig()
        r.seq.play([item("cur", 200), item("a", 210), item("b", 220), item("c", 230)])
        r.seq.setMixMode(true)
        await waitUntil("rips asked for") { !r.asked.ids.isEmpty }
        XCTAssertEqual(r.asked.ids, ["b", "c"], "a starts before its rip could land")
        XCTAssertEqual(r.seq.queue.map(\.id), ["cur", "a", "b", "c"])
    }

    func testDJModePutsTheLongSongFirstAndRipsTheOnesBehindIt() async throws {
        let r = try rig()
        r.seq.play([item("cur", 200), item("a", 180), item("b", 190), item("long", 420), item("c", 185)])
        r.seq.setDJMode(true)
        await waitUntil("rips asked for") { !r.asked.ids.isEmpty }
        let q = r.seq.queue.map(\.id)
        XCTAssertEqual(q[1], "long")
        XCTAssertEqual(r.asked.ids, Array(q[2...]), "the songs behind it, in the order they will play")
    }

    /// With DJ Mode remembered, nothing is asked for in the order the DJ is about to change.
    func testDJModeAsksForNothingBeforeItHasPlanned() throws {
        let r = try rig()
        r.seq.play([item("cur", 200), item("a", 180), item("b", 190), item("long", 420)])
        r.seq.setMixMode(true)
        XCTAssertEqual(r.seq.ripAheadPicks(), ["b", "long"], "precondition: Mix Mode alone asks")
        r.seq.setDJModeForTesting(DJModeState(enabled: true))
        XCTAssertEqual(r.seq.ripAheadPicks(), [])
        r.seq.djReplan(reason: "test")
        XCTAssertFalse(r.seq.ripAheadPicks().isEmpty)
    }

    func testAPublicInstallNeverTimesOrAsksForRips() async throws {
        let r = try rig(owner: false)
        r.seq.play([item("cur", 200), item("a", 180), item("long", 420), item("b", 190)])
        r.seq.setDJMode(true)
        XCTAssertFalse(r.seq.ripAheadActive)
        r.seq.replanPrefetch()
        XCTAssertEqual(r.asked.ids, [])
    }

    func testReadinessFollowsTheRip() throws {
        let r = try rig()
        let a = item("a", 180)
        r.seq.play([item("cur", 200), a])
        XCTAssertEqual(r.seq.ripReadiness(a), .rippable)
        r.rips.setJobForTesting("a", phase: .queued)
        XCTAssertEqual(r.seq.ripReadiness(a), .requested(elapsedMs: 0))
        r.rips.setJobForTesting("a", phase: .uploading)
        XCTAssertEqual(r.seq.ripReadiness(a), .requested(elapsedMs: 180_000))
        r.rips.setJobForTesting("a", phase: .error)
        XCTAssertEqual(r.seq.ripReadiness(a), .never)
        r.rips.setManifest(["a": .init(key: "rips/a.mp3", source: "digital")])
        XCTAssertEqual(r.seq.ripReadiness(a), .ready)
    }

    /// A rip that lands far down the queue is brought forward by DJ Mode.
    func testALandedRipFurtherBackIsBroughtForward() async throws {
        let r = try rig()
        let ids = (0..<9).map { "s\($0)" }
        r.seq.play([item("cur", 100)] + ids.map { item($0, 200) })
        r.seq.setDJMode(true)
        let last = try XCTUnwrap(r.seq.queue.last?.id)
        r.rips.setManifest(["cur": .init(key: "rips/cur.mp3", source: "digital"), last: .init(key: "rips/x.mp3", source: "digital")])
        r.seq.noteRipLanded(last)
        await waitUntil("\(last) is next") { r.seq.queue[1].id == last }
    }

    // MARK: the song now playing

    func testThePlayingSongWaitsAndTakesTheIdleLane() async throws {
        let r = try rig()
        RipServerPlaybackProvider.yieldSeconds = 0
        r.seq.play([item("cur", 200), item("a", 180)])
        r.seq.setMixMode(true)
        await r.coord.ripProvider.requestAsyncRip("gone")
        XCTAssertEqual(IdleRipStub.posts, [], "a song that is no longer playing is not ripped")
        r.rips.setManifest([:])
        await r.rips.requestIdleRip("a")
        XCTAssertEqual(IdleRipStub.posts, ["/rip-collection a ahead=true"])
    }

    func testWithoutMixModeThePlayingSongIsRippedAtOnceAsBefore() async throws {
        let r = try rig()
        r.seq.play([item("cur", 200), item("a", 180)])
        await r.coord.ripProvider.requestAsyncRip("a")
        XCTAssertEqual(IdleRipStub.posts.first, "/rip a ahead=false")
    }
}

/// Records the rip POSTs: path, song, lane.
private final class IdleRipStub: URLProtocol {
    nonisolated(unsafe) private static var seen: [String] = []
    private static let lock = NSLock()
    static var posts: [String] { lock.lock(); defer { lock.unlock() }; return seen }
    static func reset() { lock.lock(); seen = []; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        if request.httpMethod == "POST", url.path.hasPrefix("/rip") {
            var data = request.httpBody ?? Data()
            if let s = request.httpBodyStream {
                s.open(); var buf = [UInt8](repeating: 0, count: 4096)
                while case let n = s.read(&buf, maxLength: buf.count), n > 0 { data.append(buf, count: n) }
                s.close()
            }
            let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let id = j["songId"] as? String ?? (j["songIds"] as? [String])?.joined(separator: ",") ?? "?"
            Self.lock.lock(); Self.seen.append("\(url.path) \(id) ahead=\(j["ahead"] as? Bool ?? false)"); Self.lock.unlock()
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"phase":"ready"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
