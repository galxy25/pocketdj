import XCTest
@testable import PocketDJ

/// Durable Playback Sessions — the store. A single overwrite-in-place snapshot
/// (`pocketdj-playback-session.json`) written in real time as playback happens: structural
/// saves immediate, position refreshes throttled while playing and immediate on a
/// pause/resume transition, lenient load (any decode failure → nil), clear-on-stop.
@MainActor
final class PlaybackSessionStoreTests: XCTestCase {

    private func makeStore() -> (PlaybackSessionStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-psession-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (PlaybackSessionStore(fileURL: url), url)
    }

    private func snapshot(index: Int = 1, positionMs: Int = 42_000,
                          isPlaying: Bool = true) -> PlaybackSessionStore.Snapshot {
        PlaybackSessionStore.Snapshot(
            sessionId: "pses_test",
            source: .init(kind: "playlist", id: "pls_1", name: "Roadtrip"),
            queue: [
                .init(songId: "sng_a", title: "Alpha", artist: "Aria", lengthMs: 200_000, repeatCount: nil),
                .init(songId: "sng_b", title: "Beta", artist: "Bea", lengthMs: nil, repeatCount: 3),
                // DUPLICATE songId — a set can repeat a song; both rows must survive.
                .init(songId: "sng_a", title: "Alpha", artist: "Aria", lengthMs: 200_000, repeatCount: nil),
            ],
            index: index, positionMs: positionMs, isPlaying: isPlaying,
            updatedAt: 0)
    }

    /// Poll until `predicate` holds (the store's writes land via an off-main actor Task).
    private func waitUntil(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<400 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting: \(message)")
    }

    // MARK: Round trip

    func testSaveThenLoadRoundTripsEverything() async {
        let (store, _) = makeStore()
        store.save(snapshot(), now: 1_000)
        await waitUntil("snapshot lands on disk") { store.load() != nil }
        let loaded = store.load()!
        XCTAssertEqual(loaded.sessionId, "pses_test")
        XCTAssertEqual(loaded.source.kind, "playlist")
        XCTAssertEqual(loaded.source.id, "pls_1")
        XCTAssertEqual(loaded.source.name, "Roadtrip")
        XCTAssertEqual(loaded.queue.map(\.songId), ["sng_a", "sng_b", "sng_a"],
                       "duplicate songIds + order preserved exactly")
        XCTAssertEqual(loaded.queue.map(\.title), ["Alpha", "Beta", "Alpha"])
        XCTAssertEqual(loaded.queue.map(\.repeatCount), [nil, 3, nil])
        XCTAssertEqual(loaded.queue.map(\.lengthMs), [200_000, nil, 200_000])
        XCTAssertEqual(loaded.index, 1)
        XCTAssertEqual(loaded.positionMs, 42_000)
        XCTAssertTrue(loaded.isPlaying)
    }

    // MARK: Lenient load

    func testLoadIsLenientOnMissingGarbageSchemaAndEmptyQueue() async {
        let (store, url) = makeStore()
        XCTAssertNil(store.load(), "missing file → nil")

        try? Data("NOT JSON {{{".utf8).write(to: url)
        XCTAssertNil(store.load(), "garbage bytes → nil, never throws")

        // A DIFFERENT (future/old) schema version must not restore.
        var wrongVersion = snapshot()
        wrongVersion.schemaVersion = playbackSessionSchemaVersion + 1
        try? JSONEncoder().encode(wrongVersion).write(to: url)
        XCTAssertNil(store.load(), "schema mismatch → nil (no migration)")

        var empty = snapshot()
        empty.queue = []
        try? JSONEncoder().encode(empty).write(to: url)
        XCTAssertNil(store.load(), "empty queue → nothing to restore")
    }

    // MARK: Position throttle

    func testPositionWritesThrottledWhilePlayingAndImmediateOnTransition() async {
        let (store, _) = makeStore()
        store.save(snapshot(positionMs: 0, isPlaying: true), now: 1_000)
        await waitUntil("initial save lands") { store.load()?.positionMs == 0 }

        // 1 s later, still playing → INSIDE the 5 s throttle window: no disk write.
        store.updatePosition(ms: 1_000, isPlaying: true, now: 1_001)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.load()?.positionMs, 0, "throttled — the 1 s tick did not hit disk")

        // 6 s after the last write → past the interval: the refresh lands.
        store.updatePosition(ms: 6_000, isPlaying: true, now: 1_006)
        await waitUntil("throttled refresh lands after the interval") { store.load()?.positionMs == 6_000 }

        // PAUSE transition (playing → paused) writes immediately, throttle ignored.
        store.updatePosition(ms: 6_500, isPlaying: false, now: 1_006.5)
        await waitUntil("pause transition lands immediately") {
            store.load()?.positionMs == 6_500 && store.load()?.isPlaying == false
        }

        // RESUME transition writes immediately too.
        store.updatePosition(ms: 6_500, isPlaying: true, now: 1_007)
        await waitUntil("resume transition lands immediately") { store.load()?.isPlaying == true }
    }

    func testUpdatePositionWithoutActiveSessionIsNoOp() async {
        let (store, url) = makeStore()
        store.updatePosition(ms: 9_999, isPlaying: true, now: 1_000)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "no session established → nothing written")
    }

    // MARK: Clear + flush

    func testClearDeletesTheFile() async {
        let (store, url) = makeStore()
        store.save(snapshot(), now: 1_000)
        await waitUntil("saved") { store.load() != nil }
        store.clear()
        await waitUntil("file removed") { !FileManager.default.fileExists(atPath: url.path) }
        XCTAssertNil(store.load())
    }

    func testFlushLandsLatestInMemoryStateSynchronously() {
        let (store, _) = makeStore()
        store.save(snapshot(positionMs: 0, isPlaying: true), now: 1_000)
        // A throttled tick updates memory but not disk; flush must land it SYNCHRONOUSLY
        // (the scene → background suspension race — no polling allowed here).
        store.updatePosition(ms: 3_333, isPlaying: true, now: 1_002)
        store.flush(now: 1_002)
        XCTAssertEqual(store.load()?.positionMs, 3_333, "flush wrote the freshest position inline")
    }
}

/// Durable Playback Sessions — the `SetlistPlayer` integration. Every structural change
/// (play, every index move, every live-queue edit) snapshots into the wired store;
/// stop/natural-end clear it; `restore(from:)` rebuilds the deck HELD (active, rendered,
/// but silent — no audio, no hooks armed) and `resumeFromHold()` starts real playback at
/// the saved position. Uses the same offline rips/burns/coordinator rig as
/// `SetlistPlayerTests`.
@MainActor
final class SetlistPlayerSessionTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!

    // MARK: Rig (mirrors SetlistPlayerTests)

    private func makeRips(serverURL: String = "https://imac.test") -> RipsStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionStubURLProtocol.self]
        let rips = RipsStore(ripsBase: ripsBase, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = serverURL
        settings.ripToken = ""
        rips.settings = settings
        return rips
    }

    private func makeBurns(_ rips: RipsStore) -> BurnStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-psessionburn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    private func makeStore() -> PlaybackSessionStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-psession-seq-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return PlaybackSessionStore(fileURL: url)
    }

    private func makeSequencer(rips: RipsStore, burns: BurnStore, player: PlayerEngine,
                               store: PlaybackSessionStore,
                               youtube: YouTubePlaybackProvider? = nil) -> (SetlistPlayer, PlaybackCoordinator) {
        let coord = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        // Attached before the sequencer is built: its end hooks are wired at init (armEngineHooks).
        coord.youtube = youtube
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.sessionStore = store
        return (seq, coord)
    }

    private func cleanBurnedFiles(_ names: [String]) {
        guard let dir = try? RipsStore.burnsDirectory() else { return }
        for n in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
    }

    private func burn(_ rips: RipsStore, _ burns: BurnStore, songId: String) async {
        rips.setManifest([songId: .init(key: "rips/\(songId).mp3", source: "digital")])
        SessionStubURLProtocol.body = Data("BURNT-MP3".utf8)
        _ = await burns.burn([(id: songId, title: songId, artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: songId), "precondition: \(songId) is burned")
    }

    private func waitUntil(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<400 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out waiting: \(message)")
    }

    /// Await the on-disk snapshot matching `predicate` (writes land via an off-main actor).
    private func waitSnapshot(_ store: PlaybackSessionStore, _ message: String,
                              _ predicate: (PlaybackSessionStore.Snapshot) -> Bool) async {
        await waitUntil(message) { store.load().map(predicate) ?? false }
    }

    // MARK: play() writes a full snapshot

    func testPlayWritesFullSnapshotWithSourceAndRows() async {
        cleanBurnedFiles(["ps_1.mp3", "ps_1.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_1")
        seq.historyContextProvider = { _ in (.pocket, "Warmup") }

        seq.play([.init(id: "ps_1", title: "One", artist: "A", lengthMs: 111_000),
                  .init(id: "ps_2", title: "Two", artist: "B", repeatCount: 2)],
                 sourceSetlistId: "set_A")
        await waitSnapshot(store, "play() snapshot") { $0.index == 0 && $0.queue.count == 2 }
        let snap = store.load()!
        XCTAssertTrue(snap.sessionId.hasPrefix("pses_"), "fresh session identity per play()")
        XCTAssertEqual(snap.source.kind, "pocket")
        XCTAssertEqual(snap.source.id, "set_A")
        XCTAssertEqual(snap.source.name, "Warmup")
        XCTAssertEqual(snap.queue.map(\.songId), ["ps_1", "ps_2"])
        XCTAssertEqual(snap.queue[0].title, "One")
        XCTAssertEqual(snap.queue[0].artist, "A")
        XCTAssertEqual(snap.queue[0].lengthMs, 111_000)
        XCTAssertEqual(snap.queue[1].repeatCount, 2, "self-contained rows — no catalog needed to restore")
        XCTAssertEqual(snap.positionMs, 0)

        seq.stop()
        cleanBurnedFiles(["ps_1.mp3", "ps_1.txt"])
    }

    // MARK: background flush lands a COLD (still-deferred) snapshot synchronously

    /// The first snapshot after a queue commit is deferred behind a DETACHED row projection;
    /// a suspension→kill inside that window (tap ▶ then immediately swipe home) must not lose
    /// the new queue. The scenePhase `.background` hook calls `flushSessionSnapshotNow()`,
    /// which projects + persists INLINE — this test never yields to the detached build (no
    /// awaits between play and flush), so a pass proves the synchronous path alone suffices.
    func testFlushSessionSnapshotNowLandsColdQueueSynchronously() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)

        seq.play([.init(id: "ps_c1", title: "One", artist: "A"),
                  .init(id: "ps_c2", title: "Two", artist: "B")], sourceSetlistId: "set_C")
        seq.flushSessionSnapshotNow()   // the .background hook
        store.flush()                   // land the store's own async write, as the app does next
        let snap = store.load()
        XCTAssertEqual(snap?.queue.map(\.songId), ["ps_c1", "ps_c2"],
                       "the new queue must be on disk without waiting for the detached build")
        XCTAssertEqual(snap?.index, 0)
        seq.stop()
    }

    // MARK: every index-move trigger persists

    func testIndexMovesPersist_SkipAutoAdvanceJumpAndPrevious() async {
        cleanBurnedFiles(["ps_a.mp3","ps_a.txt","ps_b.mp3","ps_b.txt","ps_c.mp3","ps_c.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_a")
        await burn(rips, burns, songId: "ps_b")
        await burn(rips, burns, songId: "ps_c")

        seq.play([.init(id: "ps_a", title: "A", artist: "X"),
                  .init(id: "ps_b", title: "B", artist: "X"),
                  .init(id: "ps_c", title: "C", artist: "X")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "ps_a" }

        // Manual skip (lock-screen ⏭ rides the same method).
        seq.skipNext()
        await waitSnapshot(store, "skipNext persisted") { $0.index == 1 && $0.positionMs == 0 }

        // AUTO-advance (natural end).
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "ps_b" }
        player.onTrackEnded?()
        await waitSnapshot(store, "auto-advance persisted") { $0.index == 2 }

        // skipPrevious.
        seq.skipPrevious()
        await waitSnapshot(store, "skipPrevious persisted") { $0.index == 1 }

        // jumpToUpcoming (CarPlay "Play now").
        await waitUntil("back on track 1") { rips.nowPlaying?.songId == "ps_b" }
        seq.jumpToUpcoming(uid: seq.queue[2].uid)
        await waitSnapshot(store, "jumpToUpcoming persisted") { $0.index == 2 }

        seq.stop()
        cleanBurnedFiles(["ps_a.mp3","ps_a.txt","ps_b.mp3","ps_b.txt","ps_c.mp3","ps_c.txt"])
    }

    // MARK: every live-queue edit persists (jukebox guest requests survive)

    func testAllSevenLiveQueueEditsPersist() async {
        cleanBurnedFiles(["ps_e1.mp3", "ps_e1.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_e1")

        seq.play([.init(id: "ps_e1", title: "Cur", artist: "X"),
                  .init(id: "up_1", title: "U1", artist: "X"),
                  .init(id: "up_2", title: "U2", artist: "X")])
        await waitUntil("running") { rips.nowPlaying?.songId == "ps_e1" }

        // appendToQueue (the panel's ＋ / a jukebox append).
        seq.appendToQueue([.init(id: "add_1", title: "Added", artist: "G")])
        await waitSnapshot(store, "append persisted") { $0.queue.map(\.songId).contains("add_1") }

        // insertNextInQueue ("Add next").
        seq.insertNextInQueue([.init(id: "next_1", title: "Next", artist: "G")])
        await waitSnapshot(store, "insertNext persisted") { $0.queue.map(\.songId)[1] == "next_1" }

        // insertRandomInQueue (Jukebox Hero's Surprise Slot; slot pinned for determinism).
        seq.insertRandomInQueue([.init(id: "rand_1", title: "Rand", artist: "G")], slot: { $0.lowerBound })
        await waitSnapshot(store, "insertRandom persisted") { $0.queue.map(\.songId)[1] == "rand_1" }

        // moveUpcomingNext ("Play next").
        let addUid = seq.queue.first { $0.id == "add_1" }!.uid
        seq.moveUpcomingNext(uid: addUid)
        await waitSnapshot(store, "moveUpcomingNext persisted") { $0.queue.map(\.songId)[1] == "add_1" }

        // moveUpcomingToEnd ("Move to end").
        seq.moveUpcomingToEnd(uid: addUid)
        await waitSnapshot(store, "moveUpcomingToEnd persisted") { $0.queue.map(\.songId).last == "add_1" }

        // moveUpcoming (drag reorder): move the first upcoming row to the end of the tail.
        seq.moveUpcoming(fromOffsets: IndexSet(integer: 0), toOffset: seq.upcoming.count)
        let orderAfterMove = seq.queue.map(\.id)
        await waitSnapshot(store, "moveUpcoming persisted") { $0.queue.map(\.songId) == orderAfterMove }

        // removeUpcoming (✕ — and jukebox request removal).
        seq.removeUpcoming(uids: [addUid])
        await waitSnapshot(store, "removeUpcoming persisted") { !$0.queue.map(\.songId).contains("add_1") }

        seq.stop()
        cleanBurnedFiles(["ps_e1.mp3", "ps_e1.txt"])
    }

    // MARK: cleared on stop + natural end-of-set

    func testStopAndNaturalEndClearTheSession() async {
        cleanBurnedFiles(["ps_z.mp3", "ps_z.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_z")

        // Explicit stop.
        seq.play([.init(id: "ps_z", title: "Z", artist: "X")])
        await waitSnapshot(store, "play persisted") { $0.queue.count == 1 }
        seq.stop()
        await waitUntil("stop cleared the session") { store.load() == nil }

        // Natural end-of-set (last track's natural end → advanceToNext → stop → clear).
        seq.play([.init(id: "ps_z", title: "Z", artist: "X")])
        await waitUntil("playing again") { rips.nowPlaying?.songId == "ps_z" }
        await waitSnapshot(store, "second run persisted") { $0.queue.count == 1 }
        player.onTrackEnded?()
        await waitUntil("set ended") { !seq.isRunning }
        await waitUntil("end-of-set cleared the session") { store.load() == nil }
        cleanBurnedFiles(["ps_z.mp3", "ps_z.txt"])
    }

    // MARK: adoption of a manual member play persists

    func testManualJumpAdoptionPersistsNewIndex() async {
        cleanBurnedFiles(["ps_m1.mp3","ps_m1.txt","ps_m2.mp3","ps_m2.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_m1")
        await burn(rips, burns, songId: "ps_m2")

        seq.play([.init(id: "ps_m1", title: "M1", artist: "X"),
                  .init(id: "ps_m2", title: "M2", artist: "X")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "ps_m1" }

        // A manual row ▶ on the second member (the RowTransport path).
        playLocalFile(burns.localURL(forSong: "ps_m2")!, songId: "ps_m2", title: "M2", artist: "X",
                      startMs: nil, rips: rips, player: player)
        await waitUntil("adopted") { seq.index == 1 }
        await waitSnapshot(store, "adoption persisted") { $0.index == 1 }

        seq.stop()
        cleanBurnedFiles(["ps_m1.mp3","ps_m1.txt","ps_m2.mp3","ps_m2.txt"])
    }

    // MARK: REPRO — a non-member single over a running set (EXPECTED TO FAIL until the fix lands)

    /// REPRO (expected to FAIL today, deliberately left failing). A single song that is NOT in the
    /// running set starts (Browse ▶, a collection row). The engine and the lock screen move to it.
    /// `adoptNowPlayingIfJumped` finds no queue row for it and returns, so `index` stays on the old
    /// row. The deck reads `queue[index]` only, so it keeps the old song while the audio plays the
    /// single. The assertion below is what the deck SHOULD show: the song that is actually playing.
    func testREPRO_NonMemberSinglePlayLeavesDeckOnOldRow() async {
        let names = ["ps_m1.mp3","ps_m1.txt","ps_m2.mp3","ps_m2.txt","ps_x.mp3","ps_x.txt"]
        cleanBurnedFiles(names)
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_m1")
        await burn(rips, burns, songId: "ps_m2")
        await burn(rips, burns, songId: "ps_x")

        seq.play([.init(id: "ps_m1", title: "M1", artist: "X"),
                  .init(id: "ps_m2", title: "M2", artist: "X")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "ps_m1" }

        // The single: ps_x is NOT a member of the running set.
        playLocalFile(burns.localURL(forSong: "ps_x")!, songId: "ps_x", title: "X1", artist: "X",
                      startMs: nil, rips: rips, player: player)
        await waitUntil("set saw the single and logged its exit") {
            DisplayTelemetry.shared.timeline.lines(last: 5).contains {
                $0.contains("adopt-exit notInQueue") && $0.contains("engine=ps_x")
            }
        }

        let engineSong = rips.nowPlaying?.songId ?? "nil"
        let deckSong = seq.nowShowing?.id ?? "nil"  // exactly what the deck and every Now Playing surface read
        XCTAssertEqual(deckSong, engineSong,
                       "REPRO: deck shows \(deckSong) (index \(seq.index)) while \(engineSong) plays")

        seq.stop()
        cleanBurnedFiles(names)
    }

    // MARK: a single over a running set (fix/now-playing-single)

    /// A three-row set (m1, m2, m3) started at `startIndex`, then a burned single (x, not in the set)
    /// takes over. Returns once the sequencer has recorded the takeover.
    /// The running set (ps_m1..ps_m3) with its row at `startIndex` playing from burned files, before any single.
    private struct RunningSet {
        let seq: SetlistPlayer
        let player: PlayerEngine
        let rips: RipsStore
        let burns: BurnStore
        let coord: PlaybackCoordinator
        let reported: ReportedIds
    }

    private func startSet(_ names: [String], startIndex: Int = 0,
                          youtube: YouTubePlaybackProvider? = nil) async -> RunningSet {
        cleanBurnedFiles(names)
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, coord) = makeSequencer(rips: rips, burns: burns, player: player, store: store, youtube: youtube)
        for id in ["ps_m1", "ps_m2", "ps_m3", "ps_x"] { await burn(rips, burns, songId: id) }
        let reported = ReportedIds()
        seq.onAdvanceAway = { id, _, _ in reported.ids.append(id) }

        seq.play([.init(id: "ps_m1", title: "M1", artist: "X"),
                  .init(id: "ps_m2", title: "M2", artist: "X"),
                  .init(id: "ps_m3", title: "M3", artist: "X")], startIndex: startIndex)
        let rowSong = "ps_m\(startIndex + 1)"
        await waitUntil("row \(rowSong) playing") { rips.nowPlaying?.songId == rowSong }
        return RunningSet(seq: seq, player: player, rips: rips, burns: burns, coord: coord, reported: reported)
    }

    private func singleOverSet(_ names: [String], startIndex: Int = 0) async
        -> (seq: SetlistPlayer, player: PlayerEngine, rips: RipsStore, reported: ReportedIds) {
        let s = await startSet(names, startIndex: startIndex)
        playLocalFile(s.burns.localURL(forSong: "ps_x")!, songId: "ps_x", title: "X1", artist: "X",
                      startMs: nil, rips: s.rips, player: s.player)
        await waitUntil("single took over") { s.seq.interruptingSingle?.id == "ps_x" }
        return (s.seq, s.player, s.rips, s.reported)
    }

    /// Collects `onAdvanceAway` ids from a non-Sendable closure without a capture warning.
    private final class ReportedIds { var ids: [String] = [] }

    // MARK: Takeovers by each backend. The single's identity comes from whichever provider owns the audio.

    func testStreamRipTakeoverShowsTheSingleAndEndContinuesTheSet() async {
        let s = await startSet(singleNames)
        s.coord.setActiveBackendForTests(.ripServer)
        s.rips.setNowPlaying(RipsStore.NowPlaying(songId: "ps_r", title: "R1", artist: "X",
                                                  url: URL(string: "https://example.invalid/ps_r.mp3")!,
                                                  live: false, startMs: nil, waveform: nil))
        await waitUntil("stream rip took over") { s.seq.interruptingSingle?.id == "ps_r" }
        XCTAssertEqual(s.seq.index, 0, "the queue does not move")
        XCTAssertEqual(s.seq.nowShowing?.id, "ps_r")
        XCTAssertEqual(s.seq.nowShowing?.title, "R1")
        XCTAssertFalse(s.reported.ids.contains("ps_m1"), "the interrupted row is not reported as skipped")
        s.player.onTrackEnded?()                      // the stream plays out
        await waitUntil("queue continued on m2") { s.rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(s.seq.index, 1)
        XCTAssertNil(s.seq.interruptingSingle)
        s.seq.stop()
        cleanBurnedFiles(singleNames)
    }

    func testAppleMusicTakeoverShowsTheSingleAndEndContinuesTheSet() async {
        let s = await startSet(singleNames)
        s.coord.setActiveBackendForTests(.appleMusic)
        s.coord.appleMusic.setNowPlayingForTests(.init(songId: "ps_am", title: "AM1", artist: "X"))
        await waitUntil("Apple Music single took over") { s.seq.interruptingSingle?.id == "ps_am" }
        XCTAssertEqual(s.seq.index, 0, "the queue does not move")
        XCTAssertEqual(s.seq.nowShowing?.id, "ps_am")
        XCTAssertEqual(s.seq.nowShowing?.title, "AM1", "the title comes from the Apple Music provider")
        XCTAssertFalse(s.reported.ids.contains("ps_m1"))
        s.coord.appleMusic.onTrackEnded?(.natural)
        await waitUntil("queue continued on m2") { s.rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(s.seq.index, 1)
        XCTAssertNil(s.seq.interruptingSingle)
        s.seq.stop()
        cleanBurnedFiles(singleNames)
    }

    func testYouTubeTakeoverShowsTheSingleAndEndContinuesTheSet() async {
        let yt = YouTubePlaybackProvider()
        let s = await startSet(singleNames, youtube: yt)
        yt.setSongForTests(id: "ps_yt", title: "YT1", artist: "X")
        s.coord.setActiveBackendForTests(.youtube)
        await waitUntil("YouTube single took over") { s.seq.interruptingSingle?.id == "ps_yt" }
        XCTAssertEqual(s.seq.index, 0, "the queue does not move")
        XCTAssertEqual(s.seq.nowShowing?.id, "ps_yt")
        XCTAssertEqual(s.seq.nowShowing?.title, "YT1", "the title comes from the YouTube provider")
        XCTAssertFalse(s.reported.ids.contains("ps_m1"))
        yt.onTrackEnded?(.finished)
        await waitUntil("queue continued on m2") { s.rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(s.seq.index, 1)
        XCTAssertNil(s.seq.interruptingSingle)
        s.seq.stop()
        cleanBurnedFiles(singleNames)
    }

    /// DJ and Mix may be switched on over a single (the setting is remembered), but neither engages on
    /// the single: the DSP would render the single's file under the interrupted row's plan.
    func testDJAndMixDoNotEngageOverASingle() async {
        let (seq, _, _, _) = await singleOverSet(singleNames)
        seq.setDJMode(true)
        seq.engageMix()
        XCTAssertFalse(seq.mixEngaged, "no DSP engagement while the single sounds")
        XCTAssertNotNil(seq.interruptingSingle, "the single is still what sounds")
        XCTAssertTrue(seq.djMode.enabled, "the DJ setting is remembered")
        seq.stop()
        cleanBurnedFiles(singleNames)
    }

    private let singleNames = ["ps_m1.mp3","ps_m1.txt","ps_m2.mp3","ps_m2.txt","ps_m3.mp3","ps_m3.txt",
                               "ps_x.mp3","ps_x.txt"]

    func testSingleTakeoverKeepsQueueAndShowsTheSingle() async {
        let (seq, _, _, reported) = await singleOverSet(singleNames)
        XCTAssertEqual(seq.index, 0, "the queue does not move")
        XCTAssertEqual(seq.queue.count, 3)
        XCTAssertEqual(seq.nowShowing?.id, "ps_x", "every Now Playing surface shows the single")
        XCTAssertEqual(seq.nowShowing?.title, "X1")
        XCTAssertFalse(reported.ids.contains("ps_m1"), "the interrupted row is not reported as skipped")
        seq.stop()
        cleanBurnedFiles(singleNames)
    }

    func testSingleEndContinuesWithTheRowAfterTheInterruptedOne() async {
        let (seq, player, rips, _) = await singleOverSet(singleNames)
        player.onTrackEnded?()                       // the single plays out
        await waitUntil("queue continued on m2") { rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(seq.index, 1)
        XCTAssertNil(seq.interruptingSingle)
        XCTAssertEqual(seq.nowShowing?.id, "ps_m2")
        seq.stop()
        cleanBurnedFiles(singleNames)
    }

    func testNextDuringSingleGoesToTheRowAfterTheInterruptedOne() async {
        let (seq, _, rips, reported) = await singleOverSet(singleNames)
        seq.skipNext()
        await waitUntil("next landed on m2") { rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(seq.index, 1)
        XCTAssertNil(seq.interruptingSingle)
        XCTAssertFalse(reported.ids.contains("ps_m1"), "the interrupted row is not reported as skipped")
        seq.stop()
        cleanBurnedFiles(singleNames)
    }

    func testPreviousDuringSingleReturnsToTheInterruptedRow() async {
        let (seq, _, rips, _) = await singleOverSet(singleNames, startIndex: 1)
        seq.skipPrevious()
        await waitUntil("previous returned to m2") { rips.nowPlaying?.songId == "ps_m2" }
        XCTAssertEqual(seq.index, 1, "Previous goes back to the interrupted row, not the row before it")
        XCTAssertNil(seq.interruptingSingle)
        seq.stop()
        cleanBurnedFiles(singleNames)
    }

    // MARK: restore fidelity

    func testRestoreRebuildsDeckHeldWithoutAudio() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, coord) = makeSequencer(rips: rips, burns: burns, player: player, store: store)

        // Shuffle-ordered queue with a DUPLICATE songId and a repeat count, killed at index 2.
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_restored",
            source: .init(kind: "playlist", id: "pls_9", name: "Roadtrip"),
            queue: [
                .init(songId: "s_c", title: "C", artist: "X", lengthMs: 100_000, repeatCount: nil),
                .init(songId: "s_a", title: "A", artist: "X", lengthMs: nil, repeatCount: nil),
                .init(songId: "s_b", title: "B", artist: "X", lengthMs: 90_000, repeatCount: 3),
                .init(songId: "s_a", title: "A", artist: "X", lengthMs: nil, repeatCount: nil),
            ],
            index: 2, positionMs: 42_000, isPlaying: true, updatedAt: 0)

        seq.restore(from: snap)

        XCTAssertTrue(seq.isRunning, "deck is ACTIVE — the home panel renders")
        XCTAssertTrue(seq.isHeldForResume, "…but HELD: nothing is sounding")
        XCTAssertEqual(seq.queue.map(\.id), ["s_c", "s_a", "s_b", "s_a"],
                       "shuffle order + duplicate songIds preserved")
        XCTAssertEqual(seq.index, 2)
        XCTAssertEqual(seq.queue[0..<seq.index].map(\.id), ["s_c", "s_a"],
                       "played region = exactly the pre-kill played region (this run, not History)")
        XCTAssertEqual(seq.upcoming.map(\.id), ["s_a"])
        XCTAssertEqual(seq.currentSongId, "s_b")
        XCTAssertEqual(seq.queue[seq.index].repeatCount, 3, "repeat counts survive")
        XCTAssertEqual(seq.sourceSetlistId, "pls_9")
        XCTAssertEqual(seq.capturedHistoryContext?.source, .playlist,
                       "history origin reconstructed from the stored kind")
        XCTAssertEqual(seq.capturedHistoryContext?.name, "Roadtrip")
        // NO audio started, no engine hooks armed, no card claimed via play state.
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(rips.nowPlaying, "restore never touches now-playing")
        XCTAssertNil(coord.activeBackend)
        XCTAssertNil(player.onTrackEnded, "hooks stay un-armed until real playback starts")
        XCTAssertNil(player.onNext)

        seq.stop()
    }

    func testRestoreClampsOutOfRangeIndex() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        var snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_x", source: .init(kind: "setlist", id: nil, name: nil),
            queue: [.init(songId: "s_1", title: "1", artist: "X", lengthMs: nil, repeatCount: nil)],
            index: 99, positionMs: 0, isPlaying: false, updatedAt: 0)
        seq.restore(from: snap)
        XCTAssertEqual(seq.index, 0, "corrupt index clamps into the queue")
        seq.stop()

        snap.index = -3
        seq.restore(from: snap)
        XCTAssertEqual(seq.index, 0)
        seq.stop()
    }

    // MARK: restore is skipped when playback is already live

    func testRestoreSkippedWhenAlreadyRunningOrBackendActive() async {
        cleanBurnedFiles(["ps_r1.mp3", "ps_r1.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, coord) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_r1")

        // Mid-run: restore(from:) is a no-op.
        seq.play([.init(id: "ps_r1", title: "R1", artist: "X")])
        await waitUntil("running") { rips.nowPlaying?.songId == "ps_r1" }
        let liveSession = store.load()?.sessionId
        seq.restore(from: PlaybackSessionStore.Snapshot(
            sessionId: "pses_stale", source: .init(kind: "setlist", id: nil, name: nil),
            queue: [.init(songId: "other", title: "O", artist: "X", lengthMs: nil, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0))
        XCTAssertEqual(seq.queue.map(\.id), ["ps_r1"], "a running set is never clobbered by a restore")
        XCTAssertFalse(seq.isHeldForResume)
        XCTAssertEqual(store.load()?.sessionId, liveSession)
        seq.stop()

        // A backend already owning audio (an intent/widget launch beat the launch task):
        // restorePersistedSessionIfIdle refuses even with a valid snapshot on disk.
        store.save(PlaybackSessionStore.Snapshot(
            sessionId: "pses_disk", source: .init(kind: "setlist", id: nil, name: nil),
            queue: [.init(songId: "s_1", title: "1", artist: "X", lengthMs: nil, repeatCount: nil)],
            index: 0, positionMs: 0, isPlaying: true, updatedAt: 0))
        await waitUntil("disk snapshot present") { store.load()?.sessionId == "pses_disk" }
        coord.setActiveBackendForTests(.appleMusic)
        seq.restorePersistedSessionIfIdle()
        XCTAssertFalse(seq.isRunning, "active backend → no restore")
        coord.setActiveBackendForTests(nil)

        // Idle + snapshot present → restores (the normal launch path).
        seq.restorePersistedSessionIfIdle()
        XCTAssertTrue(seq.isRunning)
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertEqual(seq.currentSongId, "s_1")
        seq.stop()
        cleanBurnedFiles(["ps_r1.mp3", "ps_r1.txt"])
    }

    // MARK: A RESTORE IS NOT A WRITE (R2 / R6)

    /// THE RULE, and the whole fix for two user-visible bugs: rehydrating the deck must leave the
    /// session FILE byte-for-byte untouched. That file's mtime is the only key ordering the session
    /// across devices, so a restore-write meant (a) a CarPlay scene — which never runs the launch
    /// pull — could push a stale local session over a newer cloud one, and (b) merely OPENING the
    /// app on a device untouched for days stamped it "now" and stole the session.
    func testRestoreDoesNotTouchTheSessionFile() async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-psession-notouch-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }

        // Seed the file DIRECTLY rather than through a store: a store's `save` schedules an async
        // actor write that would land during this test and re-stamp the mtime by itself, which
        // would make the assertion below fail for a reason that has nothing to do with restoring.
        let seeded = PlaybackSessionStore.Snapshot(
            sessionId: "pses_cold", source: .init(kind: "playlist", id: "pls_1", name: "Roadtrip"),
            queue: [.init(songId: "s_1", title: "One", artist: "X", lengthMs: 200_000, repeatCount: nil),
                    .init(songId: "s_2", title: "Two", artist: "X", lengthMs: 180_000, repeatCount: nil)],
            index: 1, positionMs: 42_000, isPlaying: true, updatedAt: 1_000_000)
        try? JSONEncoder().encode(seeded).write(to: url, options: .atomic)
        let before = try? FileManager.default.attributesOfItem(atPath: url.path)
        let beforeDate = before?[.modificationDate] as? Date
        let beforeBytes = try? Data(contentsOf: url)
        XCTAssertNotNil(beforeDate)

        // A cold launch: fresh store on the same file, restore through the real entry point.
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let store = PlaybackSessionStore(fileURL: url)
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        seq.restorePersistedSessionIfIdle()

        XCTAssertTrue(seq.isRunning, "the deck DID restore — this test must not pass by not restoring")
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertEqual(seq.index, 1)

        // Give any stray async write a chance to land, so this fails loudly rather than racing.
        try? await Task.sleep(nanoseconds: 100_000_000)
        let afterDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        XCTAssertEqual(beforeDate, afterDate, "a restore must not re-stamp the session file's mtime")
        XCTAssertEqual(beforeBytes, try? Data(contentsOf: url), "…nor rewrite its contents")

        seq.stop()
    }

    /// The other half of the rule: once the user actually presses ▶, the session IS live on this
    /// device and must be adopted — otherwise `updatePosition` (which no-ops while no session is
    /// current) would never persist the resumed set's position at all.
    func testResumeFromHoldAdoptsTheSessionAndPersists() async {
        cleanBurnedFiles(["ps_adopt.mp3", "ps_adopt.txt"])
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-psession-adopt-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let store = PlaybackSessionStore(fileURL: url)
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_adopt")

        seq.restore(from: PlaybackSessionStore.Snapshot(
            sessionId: "pses_adopt", source: .init(kind: "setlist", id: "set_a", name: "Set A"),
            queue: [.init(songId: "ps_adopt", title: "Adopt", artist: "X", lengthMs: 200_000, repeatCount: nil)],
            index: 0, positionMs: 42_000, isPlaying: true, updatedAt: 0))
        XCTAssertNil(store.load(), "nothing on disk yet — the restore wrote nothing")

        seq.resumeFromHold()
        // `resumeFromHold` adopts SYNCHRONOUSLY (the actual playback is a detached Task, so it
        // cannot interleave before the next line). Flushing here therefore lands exactly the
        // snapshot the adoption established — deterministic, unlike polling for the async write,
        // which the position ticker would have already overwritten with the live clock.
        store.flush(now: 2_000)
        XCTAssertEqual(store.load()?.sessionId, "pses_adopt",
                       "the resumed session is adopted — without this, updatePosition no-ops forever")
        XCTAssertEqual(store.load()?.positionMs, 42_000,
                       "adopted AT the resume offset — a kill right after ▶ resumes where the user was")

        // And it keeps tracking: once playback is really going, the live position takes over.
        await waitUntil("playback started from the resume offset") { rips.nowPlaying?.songId == "ps_adopt" }
        XCTAssertEqual(rips.nowPlaying?.seekMs, 42_000)

        seq.stop()
        cleanBurnedFiles(["ps_adopt.mp3", "ps_adopt.txt"])
    }

    // MARK: first ▶ resumes at the saved position

    func testResumeFromHoldStartsCurrentTrackAtSavedPosition() async {
        cleanBurnedFiles(["ps_res.mp3", "ps_res.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_res")

        seq.restore(from: PlaybackSessionStore.Snapshot(
            sessionId: "pses_res", source: .init(kind: "setlist", id: "set_r", name: "Set R"),
            queue: [.init(songId: "ps_res", title: "Res", artist: "X", lengthMs: 200_000, repeatCount: nil)],
            index: 0, positionMs: 42_000, isPlaying: true, updatedAt: 0))
        XCTAssertNil(rips.nowPlaying, "held — nothing started yet")

        seq.resumeFromHold()
        await waitUntil("resume started the burned file") { rips.nowPlaying?.songId == "ps_res" }
        XCTAssertEqual(rips.nowPlaying?.seekMs, 42_000,
                       "playback resumes AT the saved position (the cue-seek seam)")
        XCTAssertFalse(seq.isHeldForResume)
        XCTAssertNotNil(player.onTrackEnded, "hooks armed — auto-advance works from here on")
        XCTAssertNotNil(player.onNext)

        seq.stop()
        cleanBurnedFiles(["ps_res.mp3", "ps_res.txt"])
    }

    /// A skip on a HELD deck goes live like any normal run (hooks armed) and drops the
    /// pending resume offset — the NEXT track starts from its top, not 42 s in.
    func testSkipOnHeldDeckGoesLiveFromTrackTop() async {
        cleanBurnedFiles(["ps_h2.mp3", "ps_h2.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine(); let store = makeStore()
        let (seq, _) = makeSequencer(rips: rips, burns: burns, player: player, store: store)
        await burn(rips, burns, songId: "ps_h2")

        seq.restore(from: PlaybackSessionStore.Snapshot(
            sessionId: "pses_h", source: .init(kind: "setlist", id: nil, name: nil),
            queue: [.init(songId: "ps_h1", title: "H1", artist: "X", lengthMs: nil, repeatCount: nil),
                    .init(songId: "ps_h2", title: "H2", artist: "X", lengthMs: nil, repeatCount: nil)],
            index: 0, positionMs: 42_000, isPlaying: true, updatedAt: 0))

        seq.skipNext()
        await waitUntil("skip started the next track") { rips.nowPlaying?.songId == "ps_h2" }
        XCTAssertNil(rips.nowPlaying?.seekMs, "pending resume offset dropped on skip — plays from the top")
        XCTAssertFalse(seq.isHeldForResume)
        XCTAssertNotNil(player.onTrackEnded)

        seq.stop()
        cleanBurnedFiles(["ps_h2.mp3", "ps_h2.txt"])
    }
}

/// Minimal `URLProtocol` serving HTTP 200 + a fixed body (mirrors `SetlistStubURLProtocol` —
/// stubs are private per file).
private final class SessionStubURLProtocol: URLProtocol {
    static var body = Data("MP3-DATA".utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        // MUST-1: ensureURL's cached fast path asks this first — echo a stub-servable URL
        // (this same protocol answers it too, falling through to the fixed body below).
        if url.path.hasSuffix("/rips/presign") {
            let song = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "songId" })?.value ?? "song"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"url":"https://imac.test/rips/\#(song).mp3"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
