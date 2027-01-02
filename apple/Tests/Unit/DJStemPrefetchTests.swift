import XCTest
@testable import PocketDJ

/// DJ Mode's stem downloads (np-dj-vibe §4.4): the next row's song, then its drums, bass, vocals
/// and other, then the playing row's.
@MainActor
final class DJStemPrefetchTests: XCTestCase {
    private typealias Track = NowPlayingPrefetcher.Track

    private func t(_ id: String, local: Bool = false, stems: Set<String> = []) -> Track {
        .init(songId: id, audioId: id, title: id, artist: "A", songLocal: local, songFetchable: !local,
              stemsLocal: stems, stemsRemote: true)
    }

    private func input(current: Track, upcoming: [Track], lock: StemLockState = StemLockState(),
                       net: NowPlayingPrefetcher.Network = .unmetered,
                       cellular: NPMixCellularPolicy = .nextSong, wanted: Bool = false,
                       dj: Bool = true, onCellular: Bool = false) -> NowPlayingPrefetchInput {
        NowPlayingPrefetchInput(current: current, upcoming: upcoming, stemLock: lock,
                                mixMode: NPMixModeState(enabled: true), network: net, window: 3,
                                stemLockWindow: 3, cellular: cellular, currentStemsWanted: wanted,
                                djBlendStems: dj, djStemsOnCellular: onCellular)
    }

    private func names(_ i: NowPlayingPrefetchInput) -> [String] {
        NowPlayingPrefetcher.plan(i).steps.map(\.description)
    }

    private func mixNames(_ i: NowPlayingPrefetchInput) -> [String] {
        NowPlayingPrefetcher.mixPlan(i).steps.map(\.description)
    }

    /// BREAK: move `if let c = i.current { add(stems(c)) }` above the `i.upcoming.first` block in `djOrdered`.
    func testTheNextRowComesFirstInBlendOrderThenThePlayingRow() {
        let i = input(current: t("cur"), upcoming: [t("n1"), t("n2", local: true)])
        XCTAssertEqual(Array(names(i).prefix(10)), [
            "song:cur", "song:n1", "drums:n1", "bass:n1", "vocals:n1", "other:n1",
            "drums:cur", "bass:cur", "vocals:cur", "other:cur",
        ])
        XCTAssertEqual(Set(names(i)), Set(mixNames(i)), "Wi-Fi: the same downloads, in DJ Mode's order")
        XCTAssertEqual(names(input(current: t("cur"), upcoming: [t("n1")], dj: false)),
                       ["song:cur", "vocals:cur", "drums:cur", "other:cur", "bass:cur",
                        "song:n1", "vocals:n1", "drums:n1", "other:n1", "bass:n1"])
    }

    /// BREAK: remove `guard i.djStemsOnCellular || i.cellular == .full` from the `.expensive` case.
    func testCellularAddsStemsOnlyWithTheSwitch() {
        let off = input(current: t("cur"), upcoming: [t("n1")], net: .expensive)
        XCTAssertEqual(names(off), ["song:cur", "song:n1"])
        let on = input(current: t("cur"), upcoming: [t("n1"), t("n2")], net: .expensive, onCellular: true)
        XCTAssertEqual(names(on), ["song:cur", "song:n1", "drums:n1", "bass:n1", "vocals:n1", "other:n1",
                                   "drums:cur", "bass:cur", "vocals:cur", "other:cur"], "the next row only")
    }

    /// Mix Mode "Off" on cellular downloads no songs: only songs already here get their stems.
    /// BREAK: drop `t.songLocal || planned.contains(song(t))` from `stems` in `djOrdered`.
    func testCellularWithoutSongDownloadsFetchesStemsOnlyForSongsAlreadyHere() {
        XCTAssertEqual(names(input(current: t("cur", local: true), upcoming: [t("n1")], net: .expensive,
                                   cellular: .off, onCellular: true)),
                       ["drums:cur", "bass:cur", "vocals:cur", "other:cur"])
    }

    /// Nothing will download the playing song, so its stream keeps the link to itself.
    /// BREAK: remove the `.expensive … !c.songLocal` return in `djOrdered`.
    func testCellularStemsNeverRunBesideAPlayingStream() {
        XCTAssertEqual(names(input(current: t("cur"), upcoming: [t("n1", local: true)], net: .expensive,
                                   cellular: .off, onCellular: true)), [])
    }

    /// The playing song's download fails (or storage refuses it): no stems run beside its stream,
    /// now or on the next plan. BREAK: remove `dropPending(needing:)` after the failure / the
    /// refusal; for the re-plan, remove `(plan.needs[$0] ?? []).allSatisfy(ready)` from `apply`.
    func testStemsWaitWhenThePlayingSongsDownloadFails() async {
        for refused in [false, true] {
            let pf = NowPlayingPrefetcher()
            var started: [String] = [], finished: [String] = []
            pf.fetchSong = { started.append($0.description); return $0.description != "song:cur" }
            pf.fetchStemPart = { id, part in started.append("\(part):\(id)"); return true }
            pf.diskGuard = { !refused || $0.description != "song:cur" }
            pf.onStepFinished = { s, _ in finished.append(s.description) }
            let plan = NowPlayingPrefetcher.plan(input(current: t("cur"), upcoming: [t("n1")]))
            pf.apply(plan)
            await waitUntil("lane drained") { pf.isIdle && finished.contains("song:n1") }
            XCTAssertEqual(started, refused ? ["song:n1"] : ["song:cur", "song:n1"])
            pf.apply(NowPlayingPrefetcher.plan(input(current: t("cur"), upcoming: [t("n1", local: true)])))
            XCTAssertTrue(pf.isIdle, "refused=\(refused)")
        }
    }

    /// The next song's own download fails: its stems would be no use, the playing song's still are.
    /// BREAK: leave `own` out of `needs` in `djOrdered`.
    func testStemsWaitForTheirOwnSong() async {
        let pf = NowPlayingPrefetcher()
        var started: [String] = []
        pf.fetchSong = { started.append($0.description); return false }
        pf.fetchStemPart = { id, part in started.append("\(part):\(id)"); return true }
        pf.apply(NowPlayingPrefetcher.plan(input(current: t("cur", local: true), upcoming: [t("n1")])))
        await waitUntil("lane drained") { pf.isIdle && started.contains("other:cur") }
        XCTAssertEqual(started, ["song:n1", "drums:cur", "bass:cur", "vocals:cur", "other:cur"])
    }

    /// Stems the listener turned on for the playing song don't wait for its download.
    /// BREAK: drop `!free.contains(s)` in `djOrdered`.
    func testStemsTurnedOnForThePlayingSongWaitForNothing() {
        let plan = NowPlayingPrefetcher.plan(input(current: t("cur"), upcoming: [t("n1")], wanted: true))
        XCTAssertNil(plan.needs[.stem(songId: "cur", part: "drums")])
        XCTAssertEqual(plan.needs[.stem(songId: "n1", part: "drums")]?.map(\.description), ["song:cur", "song:n1"])
    }

    /// BREAK: move `.constrained` from the `return plan` case to the `break` case in `djOrdered`.
    func testLowDataAndOfflineAddNothing() {
        for net in [NowPlayingPrefetcher.Network.constrained, .offline] {
            let i = input(current: t("cur", local: true), upcoming: [t("n1", local: true)], net: net,
                          onCellular: true)
            XCTAssertEqual(names(i), mixNames(i), "\(net)")
            XCTAssertEqual(names(i), [], "\(net)")
        }
    }

    /// BREAK: remove `!i.stemLock.wantsStems` from the guard in `djOrdered`.
    func testAStemLocksOrderWins() {
        let lock = StemLockState(enabled: true, stemsOn: true, muted: ["vocals"], volumes: [:])
        let i = input(current: t("cur", local: true), upcoming: [t("n1")], lock: lock)
        XCTAssertEqual(names(i), mixNames(i))
        XCTAssertEqual(names(i).last, "vocals:n1", "the muted part stays last")
    }

    /// BREAK: remove the `currentStemsWanted || currentStemsPartial` line in `djOrdered`.
    func testStemsAskedForOnThePlayingSongStillLead() {
        let i = input(current: t("cur", local: true), upcoming: [t("n1", local: true)], wanted: true)
        XCTAssertEqual(Array(names(i).prefix(4)), ["drums:cur", "bass:cur", "vocals:cur", "other:cur"])
    }

    /// The sequencer tells the lane DJ Mode is on, and "Stem blends" off takes the order back.
    /// BREAK: pass `djBlendStems: false` in `replanPrefetch`.
    func testDJModeOrdersTheLane() async throws {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        rips.setManifest(Dictionary(uniqueKeysWithValues: ["a", "b"].map { id in
            (id, RipsStore.ManifestEntry(key: "rips/\(id).mp3", source: "digital",
                                         stems: .init(vocals: "stems/\(id)/vocals.mp3", drums: "stems/\(id)/drums.mp3",
                                                      bass: "stems/\(id)/bass.mp3", other: "stems/\(id)/other.mp3")))
        }))
        let burns = try MixBurnFixture.burnStore(ids: ["a", "b"], rips: rips, lengths: ["a": 12, "b": 12])
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        addTeardownBlock { @MainActor in seq.stop() }
        var cfg = DJModeSettings.allOn
        seq.djModeSettings = { cfg }
        let pf = NowPlayingPrefetcher()
        pf.network = { .unmetered }
        var gates: [CheckedContinuation<Bool, Never>] = []
        pf.fetchStemPart = { _, _ in await withCheckedContinuation { gates.append($0) } }
        seq.prefetcher = pf
        seq.play(["a", "b"].map { SetlistPlayer.Item(id: $0, title: $0, artist: "A") })
        await waitUntil("a playing") { rips.nowPlaying?.songId == "a" }
        func order() -> [String] { ((pf.inFlight.map { [$0] } ?? []) + pf.pending).map(\.description) }

        seq.setDJMode(true)
        await waitUntil("DJ order") { order().first == "drums:b" }
        XCTAssertEqual(order(), ["drums:b", "bass:b", "vocals:b", "other:b",
                                 "drums:a", "bass:a", "vocals:a", "other:a"])
        cfg.tempoMatch = false          // (no stem blend without it)
        seq.replanPrefetch()
        XCTAssertEqual(order().filter { $0.hasSuffix(":a") }, ["vocals:a", "drums:a", "other:a", "bass:a"])
        cfg.tempoMatch = true
        seq.replanPrefetch()
        XCTAssertEqual(order().filter { $0.hasSuffix(":a") }, ["drums:a", "bass:a", "vocals:a", "other:a"])
        cfg.stemBlends = false
        seq.replanPrefetch()
        XCTAssertEqual(order().filter { $0.hasSuffix(":a") }, ["vocals:a", "drums:a", "other:a", "bass:a"])
        XCTAssertLessThan(order().firstIndex(of: "vocals:a") ?? 9, order().firstIndex(of: "vocals:b") ?? 0,
                          "Mix Mode's own order again")
        gates.forEach { $0.resume(returning: false) }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(cond(), what)
    }
}
