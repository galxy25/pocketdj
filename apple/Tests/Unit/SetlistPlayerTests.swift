import XCTest
@testable import PocketDJ

/// Feature 3 — Setlist PLAY ALL. `SetlistPlayer` sequences a setlist's tracks in order,
/// choosing the SOURCE per track: a BURNT local file (`BurnStore.localURL`) is played
/// directly through the shared `PlayerEngine`; otherwise the track STREAMS via the
/// `PlaybackCoordinator` (cached rip → S3 mp3 here). It AUTO-ADVANCES on the engine's
/// `onTrackEnded` hook and SKIPS an unplayable track (coordinator error) immediately.
///
/// These tests use the real (final) `PlayerEngine` / `PlaybackCoordinator` /
/// `RipServerPlaybackProvider` wired to a `RipsStore` whose manifest + `URLProtocol` stub
/// make the rip path resolve deterministically offline, plus a real `BurnStore` that has
/// actually burned a file (so `localURL` returns it). `sourceOfSong` is left at its nil
/// default, so the coordinator only ever uses the rip-server provider — no Apple Music
/// authorization is involved. The engine's natural end is simulated by invoking its public
/// `onTrackEnded` hook (the same callback `.AVPlayerItemDidPlayToEndTime` fires).
@MainActor
final class SetlistPlayerTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!

    // MARK: Fixtures

    private func makeRips(serverURL: String = "") -> RipsStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SetlistStubURLProtocol.self]
        let rips = RipsStore(ripsBase: ripsBase, session: URLSession(configuration: config))
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.ripServerURL = serverURL
        settings.ripToken = ""
        rips.settings = settings
        return rips
    }

    private func makeBurns(_ rips: RipsStore) -> BurnStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-setlistburn-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    private func makeCoordinator(rips: RipsStore, player: PlayerEngine) -> PlaybackCoordinator {
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        return PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: am)
        // sourceOfSong defaults to { _ in nil } → Apple Music is never first → rip-only.
    }

    private func cleanBurnedFiles(_ names: [String]) {
        guard let dir = try? RipsStore.burnsDirectory() else { return }
        for n in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
    }

    /// Actually burn `songId` so `BurnStore.localURL(forSong:)` returns a real on-disk file.
    private func burn(_ rips: RipsStore, _ burns: BurnStore, songId: String) async {
        rips.setManifest([songId: .init(key: "rips/\(songId).mp3", source: "digital")])
        SetlistStubURLProtocol.body = Data("BURNT-MP3".utf8)
        _ = await burns.burn([(id: songId, title: songId, artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: songId), "precondition: \(songId) is burned")
    }

    /// Poll the main actor until `predicate` holds or a short timeout elapses — used to await
    /// `SetlistPlayer`'s fire-and-forget `Task { await playCurrent() }` (no awaitable handle).
    private func waitUntil(_ message: String, _ predicate: () -> Bool) async {
        for _ in 0..<200 {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)   // 5 ms
        }
        XCTFail("timed out waiting: \(message)")
    }

    // MARK: Empty list is a no-op

    func testPlayEmptyIsNoOp() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([])
        XCTAssertFalse(seq.isRunning)
        XCTAssertTrue(seq.queue.isEmpty)
    }

    // MARK: Source tracking — a fresh play REPLACES the running set

    /// `play(_:sourceSetlistId:)` tags the run, and playing a DIFFERENT collection REPLACES
    /// the first (queue + index + source swap). Nothing else stops a set — that contract is
    /// what lets one set keep playing (the player is app-scoped) while you build others,
    /// until you explicitly play another collection.
    func testNewPlayReplacesRunningSetAndTracksSource() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)

        seq.play([.init(id: "sng_a1", title: "A1", artist: "A"),
                  .init(id: "sng_a2", title: "A2", artist: "A")], sourceSetlistId: "set_A")
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(seq.sourceSetlistId, "set_A")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_a1", "sng_a2"])

        // Playing another collection swaps the queue + source (the first set is replaced).
        seq.play([.init(id: "sng_b1", title: "B1", artist: "B")], sourceSetlistId: "set_B")
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(seq.sourceSetlistId, "set_B")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_b1"])
        XCTAssertEqual(seq.index, 0)
        seq.stop()
    }

    /// Play-History attribution seam: `inRunningQueue` recognizes ANY member of the running set
    /// (so a member-row jump isn't mislabeled a Browser single), and `capturedHistoryContext` is
    /// snapshotted at play() time from the wired provider (so a later playNow can't retag this run).
    func testInRunningQueueAndCapturedHistoryContext() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.historyContextProvider = { id in id == "set_A" ? (.playlist, "Roadtrip") : (.setlist, nil) }

        seq.play([.init(id: "t1", title: "T1", artist: "A"),
                  .init(id: "t5", title: "T5", artist: "A")], sourceSetlistId: "set_A")
        // Every member — not just the current track — attributes to the set.
        XCTAssertTrue(seq.inRunningQueue("t1"))
        XCTAssertTrue(seq.inRunningQueue("t5"))
        XCTAssertFalse(seq.inRunningQueue("not_in_set"))
        // Origin captured from the provider at play() time.
        XCTAssertEqual(seq.capturedHistoryContext?.source, .playlist)
        XCTAssertEqual(seq.capturedHistoryContext?.name, "Roadtrip")

        seq.stop()
        XCTAssertFalse(seq.inRunningQueue("t1"))         // nothing is "in the running queue" when idle
        XCTAssertNil(seq.capturedHistoryContext)
    }

    /// A GAME's run tag names no collection, so the collections lookup alone answers
    /// (.setlist, nil) and History labelled every Gem Collector play "Set list". With the real
    /// composition-root provider installed, the run captures (.game, "Gem Collector") instead.
    func testPuzzleRunCapturesTheGameHistoryContext() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let app = AppModel(loader: TestData.StubLoader())
        await app.loadIfNeeded()
        let colURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-seqgame-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: colURL) }
        let collections = CollectionsStore(fileURL: colURL)
        collections.app = app
        // The EXACT provider PocketDJApp installs — not a stand-in, so this can't drift from it.
        seq.historyContextProvider = { [weak collections] in
            PocketDJApp.historyContext(forSourceSetlistId: $0, collections: collections)
        }

        seq.play([.init(id: "t1", title: "T1", artist: "A")],
                 sourceSetlistId: "\(CollectorsPuzzleEngine.runTagPrefix)\(UUID().uuidString)")
        XCTAssertEqual(seq.capturedHistoryContext?.source, .game)
        XCTAssertEqual(seq.capturedHistoryContext?.name, GameKind.collectorsPuzzle.label)
        seq.stop()

        // An ordinary run through the SAME provider is untouched by the game branch.
        guard let sl = collections.realize(songIds: ["sng_1"], name: "Friday Night") else {
            return XCTFail("realize failed")
        }
        seq.play([.init(id: "sng_1", title: "One", artist: "A")], sourceSetlistId: sl.id)
        XCTAssertEqual(seq.capturedHistoryContext?.source, .setlist)
        XCTAssertEqual(seq.capturedHistoryContext?.name, "Friday Night")
        seq.stop()
    }

    /// Stop clears the source id, so no detail screen mistakes itself for the one playing.
    func testStopClearsSourceSetlistId() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "sng_1", title: "1", artist: "A")], sourceSetlistId: "set_1")
        XCTAssertEqual(seq.sourceSetlistId, "set_1")
        seq.stop()
        XCTAssertNil(seq.sourceSetlistId)
        XCTAssertFalse(seq.isRunning)
    }

    // MARK: Burnt local file WINS over streaming

    /// A track with a burnt local file plays that file directly through the `PlayerEngine`
    /// (nowPlaying.url == the burnt file, NOT live) and never engages the coordinator
    /// (activeBackend stays nil — the streaming path was not taken).
    func testPicksBurntLocalFileOverStreaming() async {
        cleanBurnedFiles(["sng_b.mp3", "sng_b.txt"])
        // Server configured so streaming WOULD work — proving the burnt file is preferred.
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_b")
        let local = burns.localURL(forSong: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "sng_b", title: "Burned", artist: "A")])

        await waitUntil("burnt file becomes now-playing") { rips.nowPlaying?.songId == "sng_b" }
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(rips.nowPlaying?.url, local, "the BURNT local file is played, not a stream")
        XCTAssertEqual(rips.nowPlaying?.live, false)
        XCTAssertNil(coord.activeBackend, "the coordinator/stream path was NOT engaged")
        seq.stop()
        cleanBurnedFiles(["sng_b.mp3", "sng_b.txt"])
    }

    // MARK: Streams via the coordinator when there's no burnt file

    /// A track with NO burnt file but a cached rip streams via the coordinator: the rip
    /// provider wins (activeBackend == .ripServer), no error is surfaced, and now-playing is
    /// the cached S3 mp3 (not live).
    func testStreamsViaCoordinatorWhenNoBurntFile() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        // Cached (in the manifest) but NOT burned → the coordinator resolves the S3 mp3.
        rips.setManifest(["sng_s": .init(key: "rips/sng_s.mp3", source: "digital")])
        XCTAssertNil(burns.localURL(forSong: "sng_s"), "precondition: not burned")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "sng_s", title: "Streamed", artist: "A")])

        await waitUntil("coordinator backend becomes active") { coord.activeBackend == .ripServer }
        XCTAssertNil(coord.lastErrorMessage, "a resolvable stream surfaces no error")
        XCTAssertEqual(rips.nowPlaying?.songId, "sng_s")
        // MUST-1: the bucket is private now — the durable URL is a presigned one from
        // `/rips/presign` (SetlistStubURLProtocol echoes the server host, not ripsBase).
        XCTAssertEqual(rips.nowPlaying?.url.absoluteString, "https://imac.test/rips/sng_s.mp3")
        XCTAssertEqual(rips.nowPlaying?.live, false)
        seq.stop()
    }

    // MARK: AUTO-ADVANCE on the engine's natural end

    /// When the current (burnt) track ends, the engine's `onTrackEnded` hook fires and the
    /// sequencer advances to the next queued track.
    func testAutoAdvancesOnTrackEnded() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_1", title: "One", artist: "A"),
            .init(id: "sng_2", title: "Two", artist: "A"),
        ])

        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_1" }
        XCTAssertEqual(seq.index, 0)

        // Simulate the finite item playing to its natural end (the same callback
        // .AVPlayerItemDidPlayToEndTime invokes). The sequencer must advance to track 1.
        player.onTrackEnded?()
        await waitUntil("auto-advanced to track 1") { rips.nowPlaying?.songId == "sng_2" }
        XCTAssertEqual(seq.index, 1)
        XCTAssertTrue(seq.isRunning)

        // Ending the LAST track stops the sequence cleanly.
        player.onTrackEnded?()
        await waitUntil("sequence stops at the end") { !seq.isRunning }
        XCTAssertNil(rips.nowPlaying, "now-playing cleared when the set finishes")
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    // MARK: cleanOnly substitution — a variant play advances at its natural end

    /// REGRESSION (critical, cleanOnly stall): a substituted row's stream/rip resolves under
    /// the VARIANT id ("sng_…_clean" — the rip pipeline keys variant audio by it) while the
    /// queue row keeps the BASE id. The end-of-track ownership guard must recognize that
    /// play as its own (`Item.matches`) — comparing the base id alone made the guard fail,
    /// so every substituted track silently STOPPED the set at its natural end. Also proves
    /// the stats hook fires the BASE id (no ghost "sng_…_clean" history/stats rows) and
    /// that the sequencer's own variant play is not adopted as a foreign jump.
    func testVariantTrackAutoAdvancesOnNaturalEndAndReportsBaseIdToStats() async {
        cleanBurnedFiles(["sng_2.mp3", "sng_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_2")
        // The clean variant's rip is cached (manifest keyed by the VARIANT id) but NOT
        // burned → the coordinator streams it via the rip provider under the variant id.
        // AFTER burn(): setManifest REPLACES the manifest wholesale (test seam), and
        // burn() uses it for its own song.
        rips.setManifest([
            "sng_1a7f6bc854af_clean": .init(key: "rips/sng_1a7f6bc854af_clean.mp3", source: "digital"),
            "sng_2": .init(key: "rips/sng_2.mp3", source: "digital"),
        ])
        var statsIds: [String] = []
        rips.onPlay = { statsIds.append($0) }

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_1a7f6bc854af", title: "Substituted", artist: "A", variant: .clean),
            .init(id: "sng_2", title: "Two", artist: "A"),
        ])

        await waitUntil("variant streams under its variant id") {
            rips.nowPlaying?.songId == "sng_1a7f6bc854af_clean"
        }
        XCTAssertEqual(seq.index, 0, "the sequencer's own variant play is not a foreign jump")
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(statsIds, ["sng_1a7f6bc854af"],
                       "the stats hook reports the BASE id — never the variant ghost id")

        // Natural end of the substituted track: the ownership guard matches the row via its
        // resolving identity and ADVANCES — pre-fix it returned early and the set stalled.
        player.onTrackEnded?()
        await waitUntil("advanced past the substituted track") { rips.nowPlaying?.songId == "sng_2" }
        XCTAssertEqual(seq.index, 1)
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(statsIds, ["sng_1a7f6bc854af", "sng_2"])
        seq.stop()
        cleanBurnedFiles(["sng_2.mp3", "sng_2.txt"])
    }

    // MARK: Repeat count — a track loops N times before advancing

    /// A track with `repeatCount` loops IN PLACE on each natural end until its plays are used up,
    /// then advances. The index logic is synchronous in `handleEnded`/`advanceToNext`, so the
    /// per-end index is asserted deterministically (no timing).
    func testRepeatCountLoopsTrackBeforeAdvancing() async {
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "rp_1")
        await burn(rips, burns, songId: "rp_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "rp_1", title: "One", artist: "A", repeatCount: 3),   // plays 3×
            .init(id: "rp_2", title: "Two", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "rp_1" }
        XCTAssertEqual(seq.index, 0)

        player.onTrackEnded?(); XCTAssertEqual(seq.index, 0, "1st repeat — stays on the track")
        player.onTrackEnded?(); XCTAssertEqual(seq.index, 0, "2nd repeat — stays on the track")
        player.onTrackEnded?()                                             // 3rd play done → advance
        await waitUntil("advanced after all 3 plays") { seq.index == 1 && rips.nowPlaying?.songId == "rp_2" }
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
    }

    /// An explicit SKIP ignores the repeat count — a repeating track moves on immediately rather
    /// than looping (only a NATURAL end repeats).
    func testSkipNextIgnoresRepeatCount() async {
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "rp_1")
        await burn(rips, burns, songId: "rp_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "rp_1", title: "One", artist: "A", repeatCount: 5),
            .init(id: "rp_2", title: "Two", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "rp_1" }
        seq.skipNext()
        XCTAssertEqual(seq.index, 1, "skip advances immediately, never repeats")
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
    }

    // MARK: SKIP an unplayable track

    /// An unplayable track (no burnt file, not cached, no rip server → the coordinator
    /// surfaces an error and no end event will ever fire) is SKIPPED immediately, so the
    /// next (playable, burnt) track plays without manual intervention.
    func testSkipsUnplayableTrackAndPlaysNext() async {
        cleanBurnedFiles(["sng_ok.mp3", "sng_ok.txt"])
        // No rip server → an un-burned, un-cached track can't be streamed (rips.play throws).
        let rips = makeRips(serverURL: "")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        // Burn ONLY the second track; the first is unplayable.
        await burn(rips, burns, songId: "sng_ok")
        // burn() set the manifest to just sng_ok; sng_dead is neither burned nor cached.
        XCTAssertNil(burns.localURL(forSong: "sng_dead"))
        XCTAssertNil(rips.cachedURL("sng_dead"))

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_dead", title: "Dead", artist: "A"),
            .init(id: "sng_ok", title: "OK", artist: "A"),
        ])

        // The dead track is skipped; the burnt track becomes now-playing at index 1.
        await waitUntil("skipped to the playable burnt track") { rips.nowPlaying?.songId == "sng_ok" }
        XCTAssertEqual(seq.index, 1, "advanced past the unplayable track")
        XCTAssertEqual(rips.nowPlaying?.url, burns.localURL(forSong: "sng_ok"))
        XCTAssertTrue(seq.isRunning)
        seq.stop()
        cleanBurnedFiles(["sng_ok.mp3", "sng_ok.txt"])
    }

    // MARK: lock-screen NEXT / PREVIOUS drive the set (Feature: background audio)

    /// `play()` assigns the engine's `onNext`/`onPrevious` hooks (which the lock-screen /
    /// Control Center commands call) and `stop()` releases them. `skipNext` advances the set;
    /// `skipPrevious` steps back (never below index 0).
    func testNextPreviousHooksDriveTheSet() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")

        // Before a set runs, the engine has no next/previous consumer.
        XCTAssertNil(player.onNext)
        XCTAssertNil(player.onPrevious)

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_1", title: "One", artist: "A"),
            .init(id: "sng_2", title: "Two", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_1" }
        XCTAssertNotNil(player.onNext, "play() wires the lock-screen NEXT hook")
        XCTAssertNotNil(player.onPrevious, "play() wires the lock-screen PREVIOUS hook")

        // Simulate the lock-screen NEXT command target firing the engine hook.
        player.onNext?()
        await waitUntil("NEXT advanced to track 1") { rips.nowPlaying?.songId == "sng_2" }
        XCTAssertEqual(seq.index, 1)

        // Simulate lock-screen PREVIOUS → step back to track 0.
        player.onPrevious?()
        await waitUntil("PREVIOUS stepped back to track 0") { rips.nowPlaying?.songId == "sng_1" }
        XCTAssertEqual(seq.index, 0)

        // PREVIOUS at the top is clamped (stays at index 0).
        player.onPrevious?()
        XCTAssertEqual(seq.index, 0)

        seq.stop()
        XCTAssertNil(player.onNext, "stop() releases the NEXT hook")
        XCTAssertNil(player.onPrevious, "stop() releases the PREVIOUS hook")
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    // MARK: JUMP to an upcoming row (CarPlay Up-Next "Play now")

    /// `jumpToUpcoming(uid:)` shifts playback straight onto the tapped row: the index moves to
    /// that exact position, the row starts playing through the same play-current path a skip
    /// uses, jumped-over rows land in the played region (`queue[0..<index]`), and the queue's
    /// order is untouched (a jump repositions the needle, it never reorders).
    func testJumpToUpcomingMovesToExactRowAndPlaysIt() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_3.mp3", "sng_3.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_3")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_1", title: "One", artist: "A"),
            .init(id: "sng_2", title: "Two", artist: "A"),
            .init(id: "sng_3", title: "Three", artist: "A"),
            .init(id: "sng_4", title: "Four", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_1" }

        seq.jumpToUpcoming(uid: seq.queue[2].uid)                 // tap "Three" in Up Next
        XCTAssertEqual(seq.index, 2, "index moves straight onto the tapped row")
        await waitUntil("jumped row becomes now-playing") { rips.nowPlaying?.songId == "sng_3" }
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(rips.nowPlaying?.url, burns.localURL(forSong: "sng_3"),
                       "the jump routes through the same burned-file play path a skip uses")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_1", "sng_2", "sng_3", "sng_4"],
                       "a jump repositions the needle — it never reorders the queue")
        XCTAssertEqual(seq.queue[0..<seq.index].map(\.id), ["sng_1", "sng_2"],
                       "jumped-over rows land in the played region")
        XCTAssertEqual(seq.upcoming.map(\.id), ["sng_4"])
        seq.stop()
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_3.mp3", "sng_3.txt"])
    }

    /// The jump targets the EXACT tapped row by uid, never a songId nearest-occurrence: with the
    /// CURRENT track's songId repeated later in the queue, tapping the later duplicate must land
    /// on IT (a songId-based resolution would stay put on the nearer occurrence at index 0) —
    /// and the adopt observer must not yank the index back afterwards.
    func testJumpToUpcomingTargetsExactUidWithDuplicateSongIds() async {
        cleanBurnedFiles(["sng_dup.mp3", "sng_dup.txt", "sng_x.mp3", "sng_x.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_dup")
        await burn(rips, burns, songId: "sng_x")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_dup", title: "Dup (first)", artist: "A"),
            .init(id: "sng_x", title: "Filler", artist: "A"),
            .init(id: "sng_dup", title: "Dup (second)", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_dup" }

        seq.jumpToUpcoming(uid: seq.queue[2].uid)                 // tap the SECOND "sng_dup"
        XCTAssertEqual(seq.index, 2, "lands on the exact tapped row, not the nearest songId match")
        // Let the async play + the now-playing adopt observer settle — the index must HOLD.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(seq.index, 2, "the adopt observer must not reposition a uid-exact jump")
        XCTAssertTrue(seq.isRunning)
        XCTAssertTrue(seq.upcoming.isEmpty, "everything before the tapped row is now played")
        seq.stop()
        cleanBurnedFiles(["sng_dup.mp3", "sng_dup.txt", "sng_x.mp3", "sng_x.txt"])
    }

    /// A vanished uid (the queue was edited/advanced under the tap) — and the current row's own
    /// uid, which is not "upcoming" — are safe no-ops: no index move, no restart, still running.
    func testJumpToUpcomingUnknownOrCurrentUidIsNoOp() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "sng_1", title: "One", artist: "A"),
                  .init(id: "sng_2", title: "Two", artist: "A")])

        seq.jumpToUpcoming(uid: UUID())                           // vanished row
        XCTAssertEqual(seq.index, 0)
        XCTAssertTrue(seq.isRunning)

        seq.jumpToUpcoming(uid: seq.queue[0].uid)                 // the CURRENT row isn't upcoming
        XCTAssertEqual(seq.index, 0)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_1", "sng_2"])
        seq.stop()
    }

    /// A jump arms the LANDED row's repeat count (like any fresh track start): a repeatCount-3
    /// row jumped onto loops in place on its natural ends before advancing.
    func testJumpToUpcomingArmsRepeatCount() async {
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt", "rp_3.mp3", "rp_3.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "rp_1")
        await burn(rips, burns, songId: "rp_2")
        await burn(rips, burns, songId: "rp_3")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "rp_1", title: "One", artist: "A"),
            .init(id: "rp_2", title: "Two", artist: "A", repeatCount: 3),
            .init(id: "rp_3", title: "Three", artist: "A"),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "rp_1" }

        seq.jumpToUpcoming(uid: seq.queue[1].uid)
        await waitUntil("jumped onto the repeating row") { rips.nowPlaying?.songId == "rp_2" }
        player.onTrackEnded?(); XCTAssertEqual(seq.index, 1, "1st repeat — stays on the row")
        player.onTrackEnded?(); XCTAssertEqual(seq.index, 1, "2nd repeat — stays on the row")
        player.onTrackEnded?()                                    // 3rd play done → advance
        await waitUntil("advanced after all 3 plays") { seq.index == 2 && rips.nowPlaying?.songId == "rp_3" }
        seq.stop()
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt", "rp_3.mp3", "rp_3.txt"])
    }

    // MARK: Item 7 — DEVICE mode skips streamable-only tracks + advances

    /// In DEVICE mode a track with NO burned file is SKIPPED (even though it WOULD stream in
    /// cloud mode), and the next BURNED track plays. The coordinator/stream path is never
    /// engaged for the skipped track.
    func testDeviceModeSkipsUnburnedTrackAndPlaysNextBurned() async {
        cleanBurnedFiles(["sng_ok.mp3", "sng_ok.txt"])
        // A working rip server: in CLOUD mode the first track WOULD stream — device mode must
        // still skip it because it has no burned file.
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_ok")            // only the 2nd track is burned
        rips.setManifest([                                    // both cached (streamable)
            "sng_stream": .init(key: "rips/sng_stream.mp3", source: "digital"),
            "sng_ok": .init(key: "rips/sng_ok.mp3", source: "digital"),
        ])
        XCTAssertNil(burns.localURL(forSong: "sng_stream"), "precondition: 1st track not burned")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.playbackMode = { .device }
        seq.play([
            .init(id: "sng_stream", title: "Streamable", artist: "A"),
            .init(id: "sng_ok", title: "Burned", artist: "A"),
        ])

        await waitUntil("skipped the un-burned track to the burned one") { rips.nowPlaying?.songId == "sng_ok" }
        XCTAssertEqual(seq.index, 1, "device mode skipped the streamable-but-unburned track")
        XCTAssertEqual(rips.nowPlaying?.url, burns.localURL(forSong: "sng_ok"), "played from the burned file")
        XCTAssertNil(coord.activeBackend, "device mode never engaged the stream/coordinator")
        XCTAssertFalse(seq.deviceQueueUnplayable, "at least one track was playable → no banner")
        seq.stop()
        cleanBurnedFiles(["sng_ok.mp3", "sng_ok.txt"])
    }

    /// CRITIC-D — a DEVICE-mode set whose WHOLE queue has no burned files plays nothing,
    /// stops, and raises the one-shot `deviceQueueUnplayable` banner signal.
    func testDeviceModeWholeQueueUnplayableRaisesBanner() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        // Both cached (would stream in cloud mode) but NEITHER is burned.
        rips.setManifest([
            "sng_a": .init(key: "rips/sng_a.mp3", source: "digital"),
            "sng_b": .init(key: "rips/sng_b.mp3", source: "digital"),
        ])

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.playbackMode = { .device }
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),
            .init(id: "sng_b", title: "B", artist: "A"),
        ])

        await waitUntil("device set with no burned files stops") { !seq.isRunning }
        XCTAssertNil(rips.nowPlaying, "nothing ever played on-device")
        XCTAssertNil(coord.activeBackend, "the stream path was never engaged")
        XCTAssertTrue(seq.deviceQueueUnplayable, "the whole-queue-unplayable banner is raised")

        // Acknowledging clears it; a fresh play resets it.
        seq.clearDeviceUnplayable()
        XCTAssertFalse(seq.deviceQueueUnplayable)
    }

    /// **THE BANNER MUST BE ABLE TO REACH A SCREEN**, which for four months it could not.
    ///
    /// Every consumer binds on `deviceQueueUnplayable && sourceSetlistId == <this screen's id>`.
    /// But the flag is raised at the END of `advanceToNext`, and the line immediately before it is
    /// `stop()` — which sets `sourceSetlistId = nil`. So the comparison was nil-vs-id for EVERY
    /// run, on every screen: the alert that exists specifically to stop device mode dead-ending in
    /// silence could never once have fired. (The review that found this thought it was New-only,
    /// because New starts with no id at all. It is universal.)
    ///
    /// So the raising run's identity is captured BEFORE the teardown and published beside the flag.
    /// That is the pair a surface binds on.
    func testTheUnplayableBannerCarriesTheIdOfTheRunThatRaisedIt() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest(["sng_c": .init(key: "rips/sng_c.mp3", source: "digital")])

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.playbackMode = { .device }
        seq.play([.init(id: "sng_c", title: "C", artist: "A")], sourceSetlistId: "set_probe")

        await waitUntil("device set with no burned files stops") { !seq.isRunning }
        XCTAssertTrue(seq.deviceQueueUnplayable, "precondition: the banner signal is up")
        XCTAssertNil(seq.sourceSetlistId,
                     "stop() has already torn the run down — this is WHY the id must be carried separately")
        XCTAssertEqual(seq.deviceUnplayableSourceId, "set_probe",
                       "the screen that started the run has to be able to recognise its own banner")

        seq.clearDeviceUnplayable()
        XCTAssertNil(seq.deviceUnplayableSourceId, "acknowledging clears both halves")
    }

    /// A New-tile run carries no collection, and that is exactly the case the banner has to survive:
    /// these are records the owner does not own, so device mode is the likeliest mode to play
    /// nothing at all.
    func testANewTileRunIsRecognisableByItsOwnBanner() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.playbackMode = { .device }
        seq.play(ReleaseStreaming.items([ReleaseStreamTrack(storeID: "9000000001", title: "New",
                                                            artist: "A", lengthMs: nil)]),
                 sourceSetlistId: ReleaseStreaming.runTag)

        await waitUntil("an unowned release has no burned file, so device mode stops") { !seq.isRunning }
        XCTAssertTrue(seq.deviceQueueUnplayable)
        XCTAssertEqual(seq.deviceUnplayableSourceId, ReleaseStreaming.runTag,
                       "the New screen (and the For You grid) bind on exactly this")
    }

    // MARK: PERSISTENT play state — adopt a manual mid-set jump and keep auto-advancing

    /// While a set runs, manually starting a DIFFERENT in-set track (a row ▶, which just sets
    /// `RipsStore.nowPlaying` via the shared burned path) REPOSITIONS the sequencer onto that
    /// track, so when it ends the set advances to the NEXT track instead of stopping. Proves
    /// the "persistent play state" tweak: starting another song mid-set no longer dead-ends.
    func testAdoptsManualJumpAndKeepsAutoAdvancing() async {
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_b.mp3","sng_b.txt","sng_c.mp3","sng_c.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")
        await burn(rips, burns, songId: "sng_c")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),
            .init(id: "sng_b", title: "B", artist: "A"),
            .init(id: "sng_c", title: "C", artist: "A"),
        ])
        await waitUntil("track 0 (A) playing") { rips.nowPlaying?.songId == "sng_a" }
        XCTAssertEqual(seq.index, 0)

        // Simulate a manual row ▶ on the MIDDLE track (B): the shared single-row burned path
        // just sets nowPlaying to B's burned file — exactly what RowTransport.doPlay does.
        playLocalFile(burns.localURL(forSong: "sng_b")!, songId: "sng_b", title: "B", artist: "A",
                      startMs: nil, rips: rips, player: player)

        // The sequencer observes the nowPlaying jump and repositions onto B (index 1).
        await waitUntil("sequencer adopted the manual jump to B") { seq.index == 1 }
        XCTAssertTrue(seq.isRunning)

        // B ending now advances to C — the set did NOT stop at the manually-started track.
        player.onTrackEnded?()
        await waitUntil("advanced past the adopted track to C") { rips.nowPlaying?.songId == "sng_c" }
        XCTAssertEqual(seq.index, 2)
        XCTAssertTrue(seq.isRunning)

        seq.stop()
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_b.mp3","sng_b.txt","sng_c.mp3","sng_c.txt"])
    }

    /// The SAME adoption for an APPLE MUSIC row ▶: a manual play of an in-set track that
    /// streams via MusicKit stamps `coordinator.appleMusic.nowPlaying` (never
    /// `rips.nowPlaying`), and the sequencer must reposition onto it all the same. This was
    /// the trace-confirmed desync: the deck + widget stayed on the previous song, the deck's
    /// toggle hit the idle engine ("engine.toggle REFUSED"), and the set would have silently
    /// stopped at the track's end (the AM end guard compares against `queue[index]`).
    func testAdoptsAppleMusicRowPlayAndKeepsAutoAdvancing() async {
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_c.mp3","sng_c.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_c")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),
            .init(id: "sng_b", title: "B", artist: "A"),
            .init(id: "sng_c", title: "C", artist: "A"),
        ])
        await waitUntil("track 0 (A) playing") { rips.nowPlaying?.songId == "sng_a" }
        XCTAssertEqual(seq.index, 0)

        // Simulate a manual row ▶ on B that WINS via Apple Music — the provider stamps its
        // now-playing, then the coordinator records the backend, the same order
        // `PlaybackCoordinator.play` produces (nowPlaying inside tryPlay, backend after).
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_b", title: "B", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)

        // The sequencer observes the coordinator jump and repositions onto B (index 1).
        await waitUntil("sequencer adopted the Apple Music jump to B") { seq.index == 1 }
        XCTAssertTrue(seq.isRunning)

        // B's stream ending advances to C (burned → local) — the set did NOT stop.
        coord.appleMusic.onTrackEnded?(.natural)
        await waitUntil("advanced past the adopted AM track to C") { rips.nowPlaying?.songId == "sng_c" }
        XCTAssertEqual(seq.index, 2)
        XCTAssertTrue(seq.isRunning)
        XCTAssertNil(coord.activeBackend, "advancing to a burned local track silenced the AM backend")

        seq.stop()
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_c.mp3","sng_c.txt"])
    }

    // MARK: Repeat-one vs. the system remote ⏭ during an Apple Music stream

    /// REGRESSION (CarPlay repeat-one deadlock): iOS delivers the lock-screen/CarPlay ⏭ to
    /// MusicKit itself; the end monitor detects the skip-park and reports the end with reason
    /// `.systemSkip`. With repeat-one ON, that reason must advance the set exactly like the
    /// in-app ⏭ — the pre-fix code treated every AM end as natural, so repeat-one replayed
    /// the same song on every car ⏭ and the set could never advance from the wheel. A
    /// `.natural` end under repeat-one still replays. Queue edits (remove/reorder of the
    /// upcoming rows) beforehand must not change either behavior.
    func testRepeatOneAdvancesOnSystemSkipButReplaysOnNaturalEnd() async {
        cleanBurnedFiles(["sng_b.mp3","sng_b.txt","sng_c.mp3","sng_c.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_b")
        await burn(rips, burns, songId: "sng_c")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),   // the AM-streamed row (not burned)
            .init(id: "sng_b", title: "B", artist: "A"),
            .init(id: "sng_c", title: "C", artist: "A"),
            .init(id: "sng_d", title: "D", artist: "A"),
        ])
        seq.setRepeatMode(.one)
        // Put the deck in the "streaming A via Apple Music" state (the unit-test seam — the
        // real provider chain can't run MusicKit headless).
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_a", title: "A", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)
        await waitUntil("deck settled on A") { seq.index == 0 }

        // The user re-arranges what plays next from the phone — remove one upcoming row,
        // reorder the rest — the reported repro's preconditions.
        let upcoming = seq.upcoming
        if let d = upcoming.first(where: { $0.title == "D" }) { seq.removeUpcoming(uids: [d.uid]) }
        seq.moveUpcoming(fromOffsets: IndexSet(integer: 1), toOffset: 0)

        // CarPlay ⏭ (system skip): repeat-one must NOT swallow it — the set advances.
        coord.appleMusic.onTrackEnded?(.systemSkip)
        await waitUntil("system skip advanced the set") { seq.index == 1 }
        XCTAssertTrue(seq.isRunning)

        seq.stop()
        cleanBurnedFiles(["sng_b.mp3","sng_b.txt","sng_c.mp3","sng_c.txt"])
    }

    /// The natural-end half: repeat-one replays the SAME AM row (index stays put), proving
    /// the discriminator didn't break repeat-one itself. The row is BURNED so the
    /// fire-and-forget replay actually resolves in this harness (an unresolvable replay
    /// would advance as a dead source and fail the assertion for the wrong reason).
    func testRepeatOneStillReplaysOnNaturalAppleMusicEnd() async {
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),
            .init(id: "sng_b", title: "B", artist: "A"),
        ])
        seq.setRepeatMode(.one)
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_a", title: "A", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)
        await waitUntil("deck settled on A") { seq.index == 0 }

        coord.appleMusic.onTrackEnded?(.natural)
        // Give the fire-and-forget replay a beat, then assert the deck did NOT advance.
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(seq.index, 0, "natural end under repeat-one replays the same row")
        XCTAssertTrue(seq.isRunning)
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt"])
    }

    /// A manual play of a song that is NOT in the running set must NOT reposition the
    /// sequencer (its index/queue stay put) — only in-set jumps are adopted.
    func testManualPlayOfOutOfSetSongDoesNotReposition() async {
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_b.mp3","sng_b.txt","sng_x.mp3","sng_x.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")
        await burn(rips, burns, songId: "sng_x")   // NOT in the set

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A"),
            .init(id: "sng_b", title: "B", artist: "A"),
        ])
        await waitUntil("track 0 (A) playing") { rips.nowPlaying?.songId == "sng_a" }

        // Manually play an OUT-OF-SET song.
        playLocalFile(burns.localURL(forSong: "sng_x")!, songId: "sng_x", title: "X", artist: "A",
                      startMs: nil, rips: rips, player: player)
        // Give the observation a turn to (not) fire.
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(seq.index, 0, "an out-of-set manual play does not move the sequencer")
        XCTAssertEqual(seq.queue.count, 2)
        XCTAssertTrue(seq.isRunning)

        seq.stop()
        cleanBurnedFiles(["sng_a.mp3","sng_a.txt","sng_b.mp3","sng_b.txt","sng_x.mp3","sng_x.txt"])
    }

    // MARK: Requirement 1 over the CLOUD STREAM path — shared-album rip advances at track length

    /// A cloud rip of an ANALOG album is ONE shared mp3 + per-song startMs, so its natural end
    /// only fires at the WHOLE-file end. A streamed (not-yet-burned) Play-All must still advance
    /// at each track's OWN length: we arm the boundary off `nowPlaying.startMs` and prove a
    /// boundary tick at startMs+lengthMs advances the streamed set.
    func testCloudStreamAnalogArmsLengthBoundaryAndAdvances() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        // Two analog songs SHARING one album mp3 (cached, NOT burned), each with its own startMs.
        rips.setManifest([
            "an_1": .init(key: "rips/sideA.mp3", source: "analog", startMs: 0),
            "an_2": .init(key: "rips/sideA.mp3", source: "analog", startMs: 180_000),
        ])
        XCTAssertNil(burns.localURL(forSong: "an_1"), "precondition: not burned → streams")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "an_1", title: "A1", artist: "A", lengthMs: 180_000),  // 0:00–3:00 of the file
            .init(id: "an_2", title: "A2", artist: "A", lengthMs: 120_000),
        ])
        await waitUntil("streamed track 0 playing") { rips.nowPlaying?.songId == "an_1" }
        XCTAssertEqual(coord.activeBackend, .ripServer, "streamed via the rip server (shared file)")
        XCTAssertEqual(seq.index, 0)

        // The whole-file natural end is at the END of sideA.mp3 — far past track 0's 3:00. The
        // armed length boundary (startMs 0 + 180s) must advance at 3:00 instead.
        player.checkEndBoundary(atSeconds: 180.0)
        await waitUntil("advanced at the track's own length, not the album end") { rips.nowPlaying?.songId == "an_2" }
        XCTAssertEqual(seq.index, 1)
        XCTAssertTrue(seq.isRunning)

        seq.stop()
    }

    /// A vinyl song ends where the NEXT song on the record starts — not at `startMs + catalog
    /// length` (Levi 2026-11-07: catalog lengths cut songs off mid-phrase). And when the playhead
    /// is at that start, the set GLIDES onto the next song inside the SAME player item: no
    /// reload, no re-resolve — only Now Playing moves.
    func testAnalogSideGlidesAtTheNextSongsStartWithoutReloading() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "gl_1": .init(key: "rips/sideG.mp3", source: "analog", startMs: 0),
            "gl_2": .init(key: "rips/sideG.mp3", source: "analog", startMs: 180_000),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "gl_1", title: "G1", artist: "A", lengthMs: 150_000),   // catalog length too SHORT
            .init(id: "gl_2", title: "G2", artist: "A", lengthMs: 120_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "gl_1" }
        let url = rips.nowPlaying?.url

        // The catalog length (2:30) is NOT the end any more — the record's next song (3:00) is.
        player.checkEndBoundary(atSeconds: 150.0)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(seq.index, 0, "no cut at the catalog length")

        player.clock.currentTime = 180.2
        player.checkEndBoundary(atSeconds: 180.2)
        XCTAssertEqual(seq.index, 1, "glided synchronously — no async re-resolve")
        XCTAssertEqual(rips.nowPlaying?.songId, "gl_2")
        XCTAssertEqual(rips.nowPlaying?.startMs, 180_000)
        XCTAssertEqual(rips.nowPlaying?.url, url, "the same file keeps playing")
        seq.stop()
    }

    /// ALBUM RUN (Levi 2026-11-08: "it should play from the beginning of that entire album audio
    /// file to the end unless I skip"): with the record queued in order, a song plays through its
    /// detected end AND the gap after it — the side just keeps playing — and the deck glides onto
    /// the next song exactly at that song's start, with no seek and no reload.
    func testAlbumRunPlaysThroughTheGapAfterADetectedEnd() async {
        SegmentOverrides.shared.update(.init(detectedEndMs: ["gp_1": 150_000]))
        defer { SegmentOverrides.shared.update(.init()) }
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "gp_1": .init(key: "rips/sideP.mp3", source: "analog", startMs: 0),
            "gp_2": .init(key: "rips/sideP.mp3", source: "analog", startMs: 240_000),   // 90 s gap
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "gp_1", title: "P1", artist: "A", lengthMs: 150_000),
            .init(id: "gp_2", title: "P2", artist: "A", lengthMs: 120_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "gp_1" }
        let url = rips.nowPlaying?.url
        // Past the detected end + grace (2:45): still song 1, still the same audio.
        player.clock.currentTime = 165.1
        player.checkEndBoundary(atSeconds: 165.1)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(seq.index, 0, "the gap after the detected end plays — nothing is cut")
        // At the next song's start the deck glides onto it in place.
        player.clock.currentTime = 240.1
        player.checkEndBoundary(atSeconds: 240.1)
        XCTAssertEqual(seq.index, 1)
        XCTAssertEqual(rips.nowPlaying?.songId, "gp_2")
        XCTAssertEqual(rips.nowPlaying?.url, url, "the same file keeps playing")
        XCTAssertEqual(player.clock.currentTime, 240.1, accuracy: 0.01, "no seek — the playhead just rolled on")
        seq.stop()
    }

    /// A vinyl song played ON ITS OWN (the next row is another file) keeps its own end on the
    /// record — detected end + the fade grace — so a playlist never sits through the run-out.
    func testLoneVinylSongEndsAtItsDetectedEndPlusGrace() async {
        SegmentOverrides.shared.update(.init(detectedEndMs: ["lo_1": 150_000]))
        defer { SegmentOverrides.shared.update(.init()) }
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "lo_1": .init(key: "rips/sideL.mp3", source: "analog", startMs: 0),
            "lo_2": .init(key: "rips/sideL.mp3", source: "analog", startMs: 240_000),
            "lo_x": .init(key: "rips/other.mp3", source: "analog", startMs: 0),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "lo_1", title: "L1", artist: "A", lengthMs: 150_000),
            .init(id: "lo_x", title: "X", artist: "B", lengthMs: 120_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "lo_1" }
        player.clock.currentTime = 165.1
        player.checkEndBoundary(atSeconds: 165.1)
        await waitUntil("advanced at detected end + grace") { seq.index == 1 }
        seq.stop()
    }

    /// The record's LAST song, reached through the album, plays to the file's natural end —
    /// its detected end arms no boundary.
    func testAlbumRunLastSongPlaysToTheEndOfTheFile() async {
        SegmentOverrides.shared.update(.init(detectedEndMs: ["en_2": 300_000]))
        defer { SegmentOverrides.shared.update(.init()) }
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "en_1": .init(key: "rips/sideE.mp3", source: "analog", startMs: 0),
            "en_2": .init(key: "rips/sideE.mp3", source: "analog", startMs: 180_000),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "en_1", title: "E1", artist: "A", lengthMs: 180_000),
            .init(id: "en_2", title: "E2", artist: "A", lengthMs: 100_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "en_1" }
        player.clock.currentTime = 180.1
        player.checkEndBoundary(atSeconds: 180.1)
        XCTAssertEqual(seq.index, 1)
        // Way past the last song's detected end + grace and its catalog length: still playing.
        player.clock.currentTime = 400
        player.checkEndBoundary(atSeconds: 400)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(seq.index, 1)
        XCTAssertTrue(seq.isRunning, "the side plays out to the file's end")
        seq.stop()
    }

    /// ⏭ / ⏮ onto another song of the SAME album file seeks inside the loaded file — no reload.
    func testSkipWithinTheAlbumFileSeeksInPlace() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "sk_1": .init(key: "rips/sideK.mp3", source: "analog", startMs: 0),
            "sk_2": .init(key: "rips/sideK.mp3", source: "analog", startMs: 180_000),
            "sk_3": .init(key: "rips/sideK.mp3", source: "analog", startMs: 400_000),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sk_1", title: "K1", artist: "A", lengthMs: 180_000),
            .init(id: "sk_2", title: "K2", artist: "A", lengthMs: 220_000),
            .init(id: "sk_3", title: "K3", artist: "A", lengthMs: 200_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sk_1" }
        let url = rips.nowPlaying?.url
        player.clock.currentTime = 60
        seq.skipNext()
        XCTAssertEqual(seq.index, 1, "moved synchronously — no async re-resolve")
        XCTAssertEqual(rips.nowPlaying?.songId, "sk_2")
        XCTAssertEqual(rips.nowPlaying?.url, url, "the same file keeps playing")
        seq.skipNext()
        XCTAssertEqual(rips.nowPlaying?.songId, "sk_3")
        seq.skipPrevious()
        XCTAssertEqual(seq.index, 1)
        XCTAssertEqual(rips.nowPlaying?.songId, "sk_2")
        XCTAssertEqual(rips.nowPlaying?.startMs, 180_000)
        seq.stop()
    }

    /// An album started from its TOP begins at the file's 0:00 (the needle drop / lead-in groove);
    /// the first song keeps its own start for boundary math. The same song played alone starts at
    /// its detected start.
    func testAlbumFromTheTopStartsAtTheFilesLeadIn() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "li_1": .init(key: "rips/sideI.mp3", source: "analog", startMs: 8_000),
            "li_2": .init(key: "rips/sideI.mp3", source: "analog", startMs: 190_000),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "li_1", title: "I1", artist: "A", lengthMs: 180_000),
            .init(id: "li_2", title: "I2", artist: "A", lengthMs: 120_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "li_1" }
        XCTAssertEqual(rips.nowPlaying?.seekMs, 0, "the album starts at the file's 0:00")
        XCTAssertEqual(rips.nowPlaying?.startMs, 8_000, "the song's own start is unchanged")
        seq.stop()

        let lone = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        lone.play([.init(id: "li_1", title: "I1", artist: "A", lengthMs: 180_000)])
        await waitUntil("lone track playing") { rips.nowPlaying?.songId == "li_1" && rips.nowPlaying?.seekMs == 8_000 }
        lone.stop()
    }

    /// The album waveform's scrub: a position inside ANOTHER song of the playing side moves the
    /// deck onto that song in place (and an unknown position / not-a-side declines).
    func testAlbumScrubMovesTheDeckOntoTheSongUnderThePosition() async {
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        rips.setManifest([
            "sc_1": .init(key: "rips/sideS.mp3", source: "analog", startMs: 0),
            "sc_2": .init(key: "rips/sideS.mp3", source: "analog", startMs: 180_000),
            "sc_3": .init(key: "rips/sideS.mp3", source: "analog", startMs: 400_000),
        ])
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "sc_1", title: "S1", artist: "A", lengthMs: 180_000),
            .init(id: "sc_2", title: "S2", artist: "A", lengthMs: 220_000),
            .init(id: "sc_3", title: "S3", artist: "A", lengthMs: 200_000),
        ])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sc_1" }
        XCTAssertTrue(seq.seekAlbumFile(toFileMs: 450_000))
        XCTAssertEqual(seq.index, 2)
        XCTAssertEqual(rips.nowPlaying?.songId, "sc_3")
        XCTAssertTrue(seq.seekAlbumFile(toFileMs: 10_000))
        XCTAssertEqual(seq.index, 0, "scrubbing back onto an earlier song of the side")
        seq.stop()
        XCTAssertFalse(seq.seekAlbumFile(toFileMs: 10_000), "not running → the caller starts the album instead")
    }

    // MARK: Duplicate-song disambiguation — adopt the NEAREST-FORWARD occurrence

    /// A setlist that repeats a song: a manual jump to a later occurrence repositions to the
    /// nearest-FORWARD occurrence (not always the first), so the set advances correctly from it.
    func testDuplicateSongJumpPrefersNearestForwardOccurrence() async {
        cleanBurnedFiles(["d_a.mp3","d_a.txt","d_b.mp3","d_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "d_a")
        await burn(rips, burns, songId: "d_b")

        // Queue [A, B, A] — A repeats. Start at index 0 (first A).
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([
            .init(id: "d_a", title: "A", artist: "A"),
            .init(id: "d_b", title: "B", artist: "A"),
            .init(id: "d_a", title: "A", artist: "A"),
        ])
        await waitUntil("first A playing") { rips.nowPlaying?.songId == "d_a" && seq.index == 0 }

        // Manually play B (index 1) → adopt to 1.
        playLocalFile(burns.localURL(forSong: "d_b")!, songId: "d_b", title: "B", artist: "A",
                      startMs: nil, rips: rips, player: player)
        await waitUntil("adopted B at index 1") { seq.index == 1 }

        // Now manually play A again — from index 1 the nearest A is index 2 (forward on the tie),
        // NOT index 0. The set repositions FORWARD to the last A, not back to the first.
        playLocalFile(burns.localURL(forSong: "d_a")!, songId: "d_a", title: "A", artist: "A",
                      startMs: nil, rips: rips, player: player)
        await waitUntil("adopted the FORWARD A occurrence (index 2)") { seq.index == 2 }
        XCTAssertEqual(seq.index, 2, "nearest-forward occurrence chosen over the earlier duplicate")

        // Ending the last A stops the set cleanly (it was the final track).
        player.onTrackEnded?()
        await waitUntil("set ends after the final track") { !seq.isRunning }
        cleanBurnedFiles(["d_a.mp3","d_a.txt","d_b.mp3","d_b.txt"])
    }

    // MARK: stop() tears down and resets

    func testStopResetsSequenceAndNowPlaying() async {
        cleanBurnedFiles(["sng_z.mp3", "sng_z.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_z")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "sng_z", title: "Z", artist: "A")])
        await waitUntil("playing") { rips.nowPlaying?.songId == "sng_z" }

        seq.stop()
        XCTAssertFalse(seq.isRunning)
        XCTAssertTrue(seq.queue.isEmpty)
        XCTAssertEqual(seq.index, 0)
        XCTAssertNil(rips.nowPlaying, "now-playing cleared on stop")
        cleanBurnedFiles(["sng_z.mp3", "sng_z.txt"])
    }

    // MARK: Repeat mode (whole-session) — wrap-ALL + repeat-ONE

    /// Repeat-ALL wraps at the end of the queue instead of stopping: the last track's natural end
    /// loops back to the top (index 0) and keeps running. Flipping back to OFF restores the
    /// stop-at-end behaviour.
    func testRepeatAllWrapsAtEndOfQueue() async {
        cleanBurnedFiles(["ra_1.mp3","ra_1.txt","ra_2.mp3","ra_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "ra_1")
        await burn(rips, burns, songId: "ra_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "ra_1", title: "One", artist: "A"),
                  .init(id: "ra_2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "ra_1" }
        seq.setRepeatMode(.all)
        XCTAssertEqual(seq.repeatMode, .all)

        // Each synthetic end below stands for a track that PLAYED (the stub files are silent):
        // report real audible time first, or four ends in a row with no audio would — rightly —
        // trip the auto-advance cascade breaker (`AutoAdvanceCascadeBreaker`).
        seq.addAudibleSeconds(30)
        player.onTrackEnded?()   // end track 0 → advance to 1
        await waitUntil("advanced to track 1") { rips.nowPlaying?.songId == "ra_2" && seq.index == 1 }

        seq.addAudibleSeconds(30)
        player.onTrackEnded?()   // end LAST track → repeat-all WRAPS to 0 (does NOT stop)
        await waitUntil("wrapped to the top") { rips.nowPlaying?.songId == "ra_1" && seq.index == 0 }
        XCTAssertTrue(seq.isRunning, "repeat-all keeps the set running past the end")

        // OFF again → the next end walks to the last track, then stops at the boundary.
        seq.setRepeatMode(.off)
        seq.addAudibleSeconds(30)
        player.onTrackEnded?()
        await waitUntil("advanced to last track") { rips.nowPlaying?.songId == "ra_2" && seq.index == 1 }
        seq.addAudibleSeconds(30)
        player.onTrackEnded?()
        await waitUntil("stops at end with repeat off") { !seq.isRunning }
        cleanBurnedFiles(["ra_1.mp3","ra_1.txt","ra_2.mp3","ra_2.txt"])
    }

    /// Repeat-ONE replays the CURRENT track on its natural end (index holds, set keeps running);
    /// an explicit ⏭ still advances — only a NATURAL end repeats.
    func testRepeatOneReplaysCurrentAndSkipStillAdvances() async {
        cleanBurnedFiles(["ro_1.mp3","ro_1.txt","ro_2.mp3","ro_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "ro_1")
        await burn(rips, burns, songId: "ro_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.play([.init(id: "ro_1", title: "One", artist: "A"),
                  .init(id: "ro_2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "ro_1" }
        seq.setRepeatMode(.one)

        player.onTrackEnded?()   // natural end → replay the SAME track (no advance)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(seq.index, 0, "repeat-one replays the current track (no advance)")
        XCTAssertTrue(seq.isRunning)
        await waitUntil("track 0 replaying") { rips.nowPlaying?.songId == "ro_1" }

        seq.skipNext()           // explicit skip overrides repeat-one
        XCTAssertEqual(seq.index, 1, "explicit skip advances even under repeat-one")
        seq.stop()
        cleanBurnedFiles(["ro_1.mp3","ro_1.txt","ro_2.mp3","ro_2.txt"])
    }

    /// Repeat mode round-trips through the durable session snapshot (restore reads it back), and
    /// the shuffle toggle rides it too. Optional/defaulted so pre-existing snapshots still decode.
    func testRestoreReadsRepeatAndShuffleState() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_x",
            source: .init(kind: PlayHistoryStore.PlaySource.setlist.rawValue, id: "set_1", name: "S"),
            queue: [.init(songId: "sng_1", title: "One", artist: "A"),
                    .init(songId: "sng_2", title: "Two", artist: "A")],
            index: 0, positionMs: 0, isPlaying: false,
            repeatMode: "all", shuffleEnabled: true, updatedAt: 0)
        seq.restore(from: snap)
        XCTAssertEqual(seq.repeatMode, .all, "restore reads the persisted repeat mode")
        XCTAssertTrue(seq.shuffleEnabled, "restore reads the persisted shuffle state")
        XCTAssertTrue(seq.isRunning)
        XCTAssertTrue(seq.isHeldForResume, "a restored deck is held, not auto-playing")
        XCTAssertEqual(seq.sourceSetlistId, "set_1", "an ordinary source id restores as-is")
        seq.stop()
    }

    /// A snapshot written mid-Collectors-Puzzle carries the round's `puzzle_<id>` run tag —
    /// but the round engine does not survive a relaunch, so restoring the tag would leave a
    /// GHOST round owning the sequencer forever (the MwF queue-accepted append, among other
    /// surfaces, silently refuses while that prefix stands). The queue restores; the tag dies.
    func testRestoreDropsAPuzzleRunTag() {
        let rips = makeRips(); let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_puz",
            source: .init(kind: PlayHistoryStore.PlaySource.setlist.rawValue,
                          id: "\(CollectorsPuzzleEngine.runTagPrefix)\(UUID().uuidString)", name: "Round"),
            queue: [.init(songId: "sng_1", title: "One", artist: "A"),
                    .init(songId: "sng_2", title: "Two", artist: "A")],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
        seq.restore(from: snap)
        XCTAssertTrue(seq.isRunning)
        XCTAssertEqual(seq.queue.count, 2, "the queue itself restores fine")
        XCTAssertNil(seq.sourceSetlistId, "the dead round's tag must not outlive the relaunch")
        seq.stop()
    }

    // MARK: Shuffle — live upcoming-tail reorder + restore

    /// Toggling shuffle permutes ONLY the upcoming tail; toggling it back off restores the tail's
    /// original order. The current track (queue[index]) is never touched.
    func testShuffleReordersUpcomingTailThenRestores() async {
        cleanBurnedFiles(["sh_0.mp3","sh_0.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sh_0")   // only the current track needs to be playable

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let ids = ["sh_0","sh_1","sh_2","sh_3","sh_4","sh_5","sh_6","sh_7"]
        seq.play(ids.map { .init(id: $0, title: $0, artist: "A") })
        await waitUntil("current track playing") { rips.nowPlaying?.songId == "sh_0" && seq.index == 0 }

        let originalUpcoming = seq.upcoming.map(\.id)
        XCTAssertEqual(originalUpcoming, Array(ids[1...]))

        seq.toggleShuffle()
        XCTAssertTrue(seq.shuffleEnabled)
        XCTAssertEqual(seq.queue[0].id, "sh_0", "the current track is never shuffled")
        XCTAssertEqual(Set(seq.upcoming.map(\.id)), Set(ids[1...]), "shuffle preserves tail membership")

        seq.toggleShuffle()
        XCTAssertFalse(seq.shuffleEnabled)
        XCTAssertEqual(seq.upcoming.map(\.id), originalUpcoming, "shuffle-off restores the original tail order")
        seq.stop()
        cleanBurnedFiles(["sh_0.mp3","sh_0.txt"])
    }

    // MARK: - Skip tracking: `onAdvanceAway` fires ONLY for user-initiated advances

    /// The advance-away payloads recorded by the hook (skip CLASSIFICATION lives in
    /// SkipTracker; the player's contract is only WHEN the hook fires and with WHAT).
    private var advanceAways: [(id: String, pos: Int?, dur: Int?)] = []

    private func armAdvanceAway(_ seq: SetlistPlayer) {
        advanceAways = []
        seq.onAdvanceAway = { [weak self] id, pos, dur in
            self?.advanceAways.append((id: id, pos: pos, dur: dur))
        }
    }

    /// In-app / lock-screen / CarPlay ⏭: fires ONCE, with the PRE-advance song + its catalog
    /// length (the row's `lengthMs`), before the index moves.
    func testSkipNextFiresAdvanceAwayWithCurrentSong() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([
            .init(id: "sng_a", title: "A", artist: "A", lengthMs: 200_000),
            .init(id: "sng_b", title: "B", artist: "A"),
        ])
        XCTAssertTrue(advanceAways.isEmpty, "a fresh play from IDLE advances away from nothing")
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        seq.skipNext()
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "the OLD current song, exactly once")
        XCTAssertEqual(advanceAways.first?.dur, 200_000, "the row's catalog length")
        XCTAssertNotNil(advanceAways.first?.pos, "the live clock was still readable")
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
    }

    /// A NATURAL end must stay silent — and the setlist length-boundary auto-advance arrives
    /// through the SAME `signalTrackEnded` funnel (`player.onTrackEnded`), so this one test
    /// pins both not-skip paths.
    func testNaturalEndAndBoundaryAdvanceDoNotFireAdvanceAway() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A"),
                  .init(id: "sng_b", title: "B", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        player.onTrackEnded?()   // natural end → auto-advance
        await waitUntil("advanced to track 1") { seq.index == 1 }
        XCTAssertTrue(advanceAways.isEmpty, "playing a song to its end is never a skip")
        seq.stop()
        XCTAssertTrue(advanceAways.isEmpty, "stop() is never a skip either")
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
    }

    /// Repeat-one's replay and a row's per-track repeat both loop on NATURAL ends — silent.
    func testRepeatReplaysDoNotFireAdvanceAway() async {
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "rp_1")
        await burn(rips, burns, songId: "rp_2")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "rp_1", title: "One", artist: "A", repeatCount: 2),
                  .init(id: "rp_2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "rp_1" }

        player.onTrackEnded?()   // per-track repeat: replay, stays on the row
        XCTAssertEqual(seq.index, 0)
        XCTAssertTrue(advanceAways.isEmpty, "a per-track repeat replay is not an advance")

        seq.setRepeatMode(.one)
        player.onTrackEnded?()   // repeat-one replay
        XCTAssertEqual(seq.index, 0)
        XCTAssertTrue(advanceAways.isEmpty, "a repeat-one replay is not an advance")
        seq.stop()
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt", "rp_2.mp3", "rp_2.txt"])
    }

    /// The Apple-Music remote ⏭ (`systemSkip` end reason) IS an advance-away; a `.natural`
    /// AM end is not. (The AM position clock reads ~0 at systemSkip time — the SkipTracker's
    /// high-water samples absorb that; here only the firing contract is pinned.)
    func testAMSystemSkipFiresAdvanceAwayButNaturalEndDoesNot() async {
        cleanBurnedFiles(["sng_b.mp3", "sng_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A", lengthMs: 180_000),
                  .init(id: "sng_b", title: "B", artist: "A")])
        // The unit-test seam: put the deck in the "streaming A via Apple Music" state.
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_a", title: "A", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)
        await waitUntil("deck settled on A") { seq.index == 0 }

        coord.appleMusic.onTrackEnded?(.systemSkip)
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "CarPlay/lock-screen ⏭ advances away")
        XCTAssertEqual(advanceAways.first?.dur, 180_000)

        // Track 1 (burned local) — a NATURAL AM end on a re-adopted stream stays silent. Wait
        // for the fire-and-forget playCurrent to settle on B FIRST (it clears the AM backend),
        // then rebuild the AM state on the new row and end it naturally: no new advance-away.
        await waitUntil("advanced to B") { seq.index == 1 && rips.nowPlaying?.songId == "sng_b" }
        advanceAways = []
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_b", title: "B", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)
        coord.appleMusic.onTrackEnded?(.natural)
        XCTAssertTrue(advanceAways.isEmpty, "a natural AM end is never a skip")
        seq.stop()
        cleanBurnedFiles(["sng_b.mp3", "sng_b.txt"])
    }

    /// Jumping to an UPCOMING row fires with the OLD current song (before the index moves).
    func testJumpToUpcomingFiresBeforeIndexMoves() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_c.mp3", "sng_c.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_c")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A", lengthMs: 240_000),
                  .init(id: "sng_b", title: "B", artist: "A"),
                  .init(id: "sng_c", title: "C", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        let target = seq.upcoming.first { $0.id == "sng_c" }!
        seq.jumpToUpcoming(uid: target.uid)
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "the song jumped AWAY FROM")
        XCTAssertEqual(seq.index, 2)
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_c.mp3", "sng_c.txt"])
    }

    /// Rewinding to a PLAYED row is also an advance-away from the current track.
    func testJumpToPlayedFires() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A"),
                  .init(id: "sng_b", title: "B", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }
        seq.skipNext()
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_b" }
        advanceAways = []

        let target = seq.played.first { $0.id == "sng_a" }!
        seq.jumpToPlayed(uid: target.uid)
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_b"], "rewinding advances away from B")
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
    }

    /// Play-now (splice + step) and a FRESH play over a running set both advance away from
    /// the interrupted track; skipPrevious and a dead-source auto-advance never do.
    func testPlayNowAndFreshPlayFireButSkipPreviousAndDeadSourceDoNot() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
        // No rip server: `sng_dead` (un-burned, un-cached) is genuinely unresolvable, so the
        // play-now of it is followed by a real dead-source auto-advance (the silent path).
        let rips = makeRips(serverURL: "")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A"),
                  .init(id: "sng_b", title: "B", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        // skipPrevious on the first row restarts it — going BACK is never an advance-away.
        seq.skipPrevious()
        XCTAssertTrue(advanceAways.isEmpty, "⏮ is not a skip")

        // Play-now interrupts A → fires for A. (`sng_dead` is unresolvable, so the follow-up
        // dead-source advance back onto the queue also proves ITS silence right after.)
        seq.playNow(.init(id: "sng_dead", title: "Dead", artist: "A"))
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "play-now advances away from A")
        advanceAways = []
        await waitUntil("dead source auto-advanced onto B") { rips.nowPlaying?.songId == "sng_b" }
        XCTAssertTrue(advanceAways.isEmpty, "a dead-source auto-advance is not a user skip")

        // A fresh play() over the RUNNING set advances away from its current track (B).
        seq.play([.init(id: "sng_a", title: "A", artist: "A")], sourceSetlistId: "set_2")
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_b"], "replacing the set advances away")
        seq.stop()
        XCTAssertEqual(advanceAways.count, 1, "stop() adds nothing")
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
    }

    /// The ADOPT path (a manual row ▶ over a running set): fires for the interrupted track
    /// with a NIL position — the old clock is already gone, so the SkipTracker's sampled
    /// high-water mark must decide.
    func testAdoptForeignJumpFiresAdvanceAwayWithNilPosition() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_c.mp3", "sng_c.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_c")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A", lengthMs: 200_000),
                  .init(id: "sng_b", title: "B", artist: "A"),
                  .init(id: "sng_c", title: "C", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        // A manual row ▶ on B wins via Apple Music (the adopt seam from the AM-adopt test).
        coord.appleMusic.setNowPlayingForTests(.init(songId: "sng_b", title: "B", artist: "A"))
        coord.setActiveBackendForTests(.appleMusic)
        await waitUntil("sequencer adopted the jump to B") { seq.index == 1 }

        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "the interrupted track")
        XCTAssertNil(advanceAways.first?.pos, "old clock gone → nil, the tracker's samples decide")
        XCTAssertEqual(advanceAways.first?.dur, 200_000, "the row's catalog length still known")
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_c.mp3", "sng_c.txt"])
    }

    /// Restart gestures — play-now of the SONG ALREADY PLAYING and a fresh play() whose first
    /// row is that song — are "hear it from the top", never an advance-away (never a skip
    /// verdict against the exact song the user actively chose again).
    func testSameSongRestartsDoNotFireAdvanceAway() async {
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_a")
        await burn(rips, burns, songId: "sng_b")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_a", title: "A", artist: "A"),
                  .init(id: "sng_b", title: "B", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_a" }

        // Play-now of the current song = restart from the top.
        seq.playNow(.init(id: "sng_a", title: "A", artist: "A"))
        XCTAssertTrue(advanceAways.isEmpty, "restarting the current song is not a skip")

        // A fresh play() OPENING ON the current song (replaying the set) = restart too.
        seq.play([.init(id: "sng_a", title: "A", artist: "A"),
                  .init(id: "sng_b", title: "B", artist: "A")], sourceSetlistId: "set_2")
        XCTAssertTrue(advanceAways.isEmpty, "replaying the set from its current song is not a skip")

        // …but a fresh play() opening on a DIFFERENT song still fires (the guard is narrow).
        seq.play([.init(id: "sng_b", title: "B", artist: "A")], sourceSetlistId: "set_3")
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_a"], "a real replace still advances away")
        seq.stop()
        cleanBurnedFiles(["sng_a.mp3", "sng_a.txt", "sng_b.mp3", "sng_b.txt"])
    }

    /// The replays that record NOTHING (per-track repeat / repeat-one) announce themselves via
    /// `onTrackRestart` so the SkipTracker can re-zero its high-water mark — without it, pass
    /// 1's peak shielded every genuine ⏭ during pass 2 from counting.
    func testRepeatReplaysFireTrackRestart() async {
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "rp_1")

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        var restarts: [String] = []
        seq.onTrackRestart = { restarts.append($0) }
        seq.play([.init(id: "rp_1", title: "One", artist: "A", repeatCount: 2)])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "rp_1" }
        restarts = []   // the initial play() start also announces — only the replays are under test

        player.onTrackEnded?()   // per-track repeat: replay, stays on the row
        XCTAssertEqual(restarts, ["rp_1"], "the repeat pass restarts from 0:00")

        seq.setRepeatMode(.one)
        player.onTrackEnded?()   // repeat-one replay
        XCTAssertEqual(restarts, ["rp_1", "rp_1"], "the repeat-one replay restarts from 0:00")
        seq.stop()
        cleanBurnedFiles(["rp_1.mp3", "rp_1.txt"])
    }

    /// A LIVE HLS capture has no natural end — its "Next" affordance is the only way forward,
    /// and the listener has heard 100% of the audio that exists. Advancing off it must stay
    /// silent (it sits with the length-boundary advance on the not-a-skip list).
    func testNextOffLiveCaptureDoesNotFireAdvanceAway() async {
        cleanBurnedFiles(["sng_after.mp3", "sng_after.txt"])
        let rips = makeRips(serverURL: "https://imac.test")
        let burns = makeBurns(rips)
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        await burn(rips, burns, songId: "sng_after")
        // An HLS manifest key resolves under /hls/ → `NowPlaying.live` → `waitingForLive`.
        rips.setManifest(["sng_live": .init(key: "hls/sng_live/stream.m3u8", source: "digital"),
                          "sng_after": rips.manifest["sng_after"]!])

        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        armAdvanceAway(seq)
        seq.play([.init(id: "sng_live", title: "Live", artist: "A", lengthMs: 300_000),
                  .init(id: "sng_after", title: "After", artist: "A")])
        await waitUntil("live capture playing") { seq.waitingForLive }

        seq.skipNext()   // the "Next" affordance — the ONLY advance a live row offers
        XCTAssertTrue(advanceAways.isEmpty, "advancing off a live capture is never a skip")
        await waitUntil("advanced onto the burned row") { rips.nowPlaying?.songId == "sng_after" }

        seq.skipNext()   // …while a normal row's ⏭ right after still fires as usual
        XCTAssertEqual(advanceAways.map { $0.id }, ["sng_after"])
        seq.stop()
        cleanBurnedFiles(["sng_after.mp3", "sng_after.txt"])
    }

    // MARK: Shadow DJ, stage A: SetlistPlayer-level performance tests (docs/design/shadow-dj.md §3)

    /// A test clock the performance log reads: wall time and song position move together unless a test
    /// moves one of them on its own.
    private final class PerfClock {
        var ms: Int64 = 1_000_000
        var song = 0
        func advance(_ by: Int) { ms += Int64(by); song += by }
    }

    private func installPerfClock() -> PerfClock {
        let c = PerfClock()
        PerformanceClock.now = { c.ms }
        PerformanceClock.songMs = { c.song }
        addTeardownBlock { @MainActor in
            PerformanceClock.now = { Int64(Date().timeIntervalSince1970 * 1000) }
            PerformanceClock.songMs = nil
        }
        return c
    }

    private func makePerformanceDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-perf-seq-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Skip A to B after `ms` of song A. Returns the stored play for A.
    private func skipPlayAfter(ms: Int) async -> PerformancePlay? {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        await burn(rips, burns, songId: "sng_0000000000a2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A"),
                  .init(id: "sng_0000000000a2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(ms)
        seq.playNow(.init(id: "sng_0000000000a2", title: "Two", artist: "A"))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_0000000000a2" }
        seq.stop()
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt", "sng_0000000000a2.mp3", "sng_0000000000a2.txt"])
        return store.plays.first
    }

    /// The outgoing play closes where the listener left it (1.5 s), not at the last 2 s tick.
    func testSkipAt1500MsClosesTheOutgoingPlayAtThatPosition() async {
        let first = await skipPlayAfter(ms: 1_500)
        XCTAssertEqual(first?.heard.map { [$0.fromMs, $0.toMs] }, [[0, 1_500]])
    }

    /// A skip at 11.9 s, just before the 12 s tick.
    func testSkipAt11900MsClosesTheOutgoingPlayAtThatPosition() async {
        let first = await skipPlayAfter(ms: 11_900)
        XCTAssertEqual(first?.heard.map { [$0.fromMs, $0.toMs] }, [[0, 11_900]])
    }

    /// A vinyl side (startMs 600 000) seeks to its own start. The seek lands at file 630 000 = song 30 000,
    /// so the heard time is recorded in song coordinates, not the file's.
    func testVinylSeekIsRecordedInSideCoordinates() async {
        let rips = makeRips(serverURL: "https://imac.test"); let burns = makeBurns(rips)
        rips.setManifest([
            "vy_1": .init(key: "rips/sideV.mp3", source: "analog", startMs: 600_000),
            "vy_2": .init(key: "rips/sideV.mp3", source: "analog", startMs: 780_000),
        ])
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "vy_1", title: "V1", artist: "A", lengthMs: 180_000),
                  .init(id: "vy_2", title: "V2", artist: "A", lengthMs: 120_000)])
        await waitUntil("streamed track 0 playing") { rips.nowPlaying?.songId == "vy_1" }
        seq.performanceSeek(engineToMs: 630_000)   // 30 s into the side, in file time
        clock.song = 30_000
        clock.advance(1_500)
        seq.playNow(.init(id: "vy_2", title: "V2", artist: "A", lengthMs: 120_000))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "vy_2" }
        let last = store.plays.first?.heard.last
        XCTAssertEqual([last?.fromMs, last?.toMs], [30_000, 31_500])
        seq.stop()
    }

    /// A checkpoint left by a play that then closed normally is spent by the commit that writes that play.
    /// A relaunch must not recover it again, or count the same play twice.
    func testStopAfterACheckpointLeavesNoPhantomPlayOnRelaunch() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let dir = makePerformanceDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(60_000)
        seq.performanceWillBackground()     // checkpoint the play in flight
        seq.stop()                          // closes it untouched: tallied, not kept
        store.flushSynchronously()          // the commit that writes the tally spends the checkpoint

        let reloaded = PerformanceStore(directory: dir)
        reloaded.loadNow()
        XCTAssertEqual(reloaded.tally[PerformanceFiles.tallyKey(songId: "sng_0000000000a1", profileId: nil)]?.plays, 1,
                       "the play is counted once")
        XCTAssertFalse(reloaded.plays.contains { $0.endReason == .recovered }, "no phantom play")
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt"])
    }

    /// Erase everything with a play open: the play in flight is discarded, so a stop after the erase
    /// records nothing into the cleared log.
    func testEraseWithAPlayOpenRecordsNothingAfterward() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(60_000)
        seq.discardOpenPerformance()
        await store.clear()
        seq.stop()
        store.flushSynchronously()
        XCTAssertTrue(store.plays.isEmpty)
        XCTAssertTrue(store.tally.isEmpty)
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt"])
    }

    /// A skip from A to B names B as the transition's target.
    func testSkipARecordsBAsItsTransitionTarget() async {
        let first = await skipPlayAfter(ms: 60_000)
        XCTAssertEqual(first?.transition?.toSongId, "sng_0000000000a2")
    }

    /// MusicKit resets its playhead at the end of a track. The reset must not become the exit position: a
    /// skip after the reset still stores the 3:00 the play reached. (A natural end with no listener event is
    /// not stored at all, so its exit is covered through the same settle, not by a stored play.)
    func testPlayheadResetBeforeASkipKeepsTheExitPosition() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        await burn(rips, burns, songId: "sng_0000000000a2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A"),
                  .init(id: "sng_0000000000a2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(180_000)
        seq.performanceWillBackground()     // the last tick: the playhead is sampled at 3:00
        clock.song = 0                      // then MusicKit resets it
        seq.playNow(.init(id: "sng_0000000000a2", title: "Two", artist: "A"))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_0000000000a2" }
        let first = store.plays.first
        XCTAssertEqual(first?.transition?.atMs, 180_000, "the reset is not the exit")
        XCTAssertEqual(first?.heard.map { [$0.fromMs, $0.toMs] }, [[0, 180_000]])
        seq.stop()
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt", "sng_0000000000a2.mp3", "sng_0000000000a2.txt"])
    }

    /// A scrub back that no seek reported (Apple Music and YouTube scrub inside their own players) is still
    /// the listener's position: the skip after it stores the position they scrubbed to, not the old high one.
    func testBackwardScrubWithoutASeekReportIsTheExit() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        await burn(rips, burns, songId: "sng_0000000000a2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A"),
                  .init(id: "sng_0000000000a2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(120_000)
        seq.performanceWillBackground()     // sampled at 2:00
        clock.song = 10_000                 // scrubbed back to 0:10 with no seek() report
        seq.performanceWillBackground()     // the next sample reads 0:10
        clock.advance(30_000)               // listened to 0:40
        seq.playNow(.init(id: "sng_0000000000a2", title: "Two", artist: "A"))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_0000000000a2" }
        XCTAssertEqual(store.plays.first?.transition?.atMs, 40_000, "the scrubbed position, not the old 2:00")
        seq.stop()
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt", "sng_0000000000a2.mp3", "sng_0000000000a2.txt"])
    }

    /// A seek back is a real move: a skip after it stores the later, smaller position.
    func testSeekBackThenSkipStoresTheLaterPosition() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        await burn(rips, burns, songId: "sng_0000000000a2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A"),
                  .init(id: "sng_0000000000a2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        clock.advance(180_000)
        seq.performanceSeek(engineToMs: 60_000)   // a seek back to 1:00
        clock.song = 60_000
        clock.advance(30_000)                     // 1:30
        seq.playNow(.init(id: "sng_0000000000a2", title: "Two", artist: "A"))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_0000000000a2" }
        XCTAssertEqual(store.plays.first?.transition?.atMs, 90_000, "the later, smaller position is the exit")
        XCTAssertEqual(store.plays.first?.heard.last.map { [$0.fromMs, $0.toMs] }, [60_000, 90_000])
        seq.stop()
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt", "sng_0000000000a2.mp3", "sng_0000000000a2.txt"])
    }

    /// Next on the last row under Repeat-all wraps to the top row, and the play names that row as its target.
    func testRepeatAllWrapStoresTheTopRowAsTheTarget() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_0000000000a1")
        await burn(rips, burns, songId: "sng_0000000000a2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store
        seq.setRepeatMode(.all)
        seq.play([.init(id: "sng_0000000000a1", title: "One", artist: "A"),
                  .init(id: "sng_0000000000a2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        seq.skipNext()      // not Play Now, which would insert a second copy of the row and leave nothing to wrap
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_0000000000a2" }
        clock.advance(60_000)
        seq.skipNext()
        await waitUntil("wrapped to the top") { rips.nowPlaying?.songId == "sng_0000000000a1" }
        let last = store.plays.first { $0.songId == "sng_0000000000a2" }
        XCTAssertEqual(last?.transition?.toSongId, "sng_0000000000a1")
        seq.stop()
        cleanBurnedFiles(["sng_0000000000a1.mp3", "sng_0000000000a1.txt", "sng_0000000000a2.mp3", "sng_0000000000a2.txt"])
    }

    /// Natural end on the engine's finite-item callback: the outgoing play closes as `ended`.
    func testNaturalEndClosesThePlayAsEnded() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let dir = makePerformanceDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A"),
                  .init(id: "sng_2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(60_000)
        player.onTrackEnded?()
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_2" }

        // An untouched natural end is not stored (it feeds the tally only).
        XCTAssertEqual(store.tally[PerformanceFiles.tallyKey(songId: "sng_1", profileId: nil)]?.plays, 1)
        seq.stop()
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    /// A seek while playing: the stretch before the seek is heard, the jump is not, and the stretch after
    /// it is heard from the new position.
    func testSeekWhilePlayingSplitsTheHeardSpans() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A"), .init(id: "sng_2", title: "Two", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(40_000)
        player.onWillSeek?(40_000, 90_000)
        clock.song = 90_000
        clock.advance(10_000)
        seq.playNow(.init(id: "sng_2", title: "Two", artist: "A"))   // a manual skip ends the play
        await waitUntil("track 2 playing") { rips.nowPlaying?.songId == "sng_2" }
        seq.stop()

        let heard = store.plays.first?.heard.map { [$0.fromMs, $0.toMs] } ?? []
        XCTAssertEqual(heard, [[0, 40_000], [90_000, 100_000]], "the jump is not heard time")
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    /// A touched open play (a listener move) is recovered into the plays, not only counted in the tally.
    func testATouchedOpenPlayIsRecoveredIntoThePlays() {
        var t: Int64 = 1_000_000
        var acc = PerformanceAccumulator(clock: { t })
        let neutral = PerformanceSettings.neutral
        _ = acc.begin(songId: "sng_0000000000a1", baseSongId: "sng_0000000000a1", songMs: 0, settings: neutral, automated: false)
        t += 30_000
        var tempo = neutral
        tempo.rate = 1.1
        acc.move(ListenerMove(kind: .tempo, param: nil, value: 1.1, flag: nil), songMs: 30_000, settings: tempo, automated: false)
        t += 30_000
        let snap = acc.snapshot(songMs: 60_000, settings: tempo, automated: false)
        let dir = makePerformanceDir()
        let writer = PerformanceStore(directory: dir)
        writer.loadNow()
        writer.checkpointSynchronously(snap)     // the kill happens here: the checkpoint is what is left

        let reloaded = PerformanceStore(directory: dir)
        reloaded.loadNow()
        let recovered = reloaded.plays.first { $0.songId == "sng_0000000000a1" }
        XCTAssertEqual(recovered?.endReason, .recovered, "a touched open play is kept as recovered")
        XCTAssertEqual(recovered?.events.count, 1, "the listener's move survives the kill")
    }

    /// Backgrounding checkpoints the open play; the next load recovers it as `recovered`, not lost.
    func testBackgroundingCheckpointsAndNextLoadRecoversThePlay() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let dir = makePerformanceDir()
        let store = PerformanceStore(directory: dir)
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(60_000)
        seq.performanceWillBackground()

        let reloaded = PerformanceStore(directory: dir)
        reloaded.loadNow()
        // An untouched play is not stored (it feeds the tally only), so the recovery shows in the tally.
        XCTAssertEqual(reloaded.tally[PerformanceFiles.tallyKey(songId: "sng_1", profileId: nil)]?.plays, 1,
                       "the open play survives a kill and is counted once")
        seq.stop()
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt"])
    }

    /// A row play (the listener picks another track) closes the outgoing play at the position it reached.
    func testRowPlayJumpClosesTheOutgoingPlayAtItsPosition() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A"),
                  .init(id: "sng_2", title: "Two", artist: "A")])
        await waitUntil("track 0 playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(60_000)
        seq.playNow(.init(id: "sng_2", title: "Two", artist: "A"))
        await waitUntil("track 1 playing") { rips.nowPlaying?.songId == "sng_2" }

        let first = store.plays.first
        XCTAssertEqual(first?.songId, "sng_1")
        XCTAssertEqual(first?.endReason, .skipped)
        XCTAssertEqual(first?.heard.map { [$0.fromMs, $0.toMs] }, [[0, 60_000]])
        seq.stop()
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    /// A seek while paused: the paused stretch adds no heard time, and the jump is not heard either.
    func testSeekWhilePausedAddsNoHeardTime() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A"), .init(id: "sng_2", title: "Two", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(40_000)
        player.pause()
        clock.ms += 30_000                       // paused: wall time moves, the playhead does not
        player.onWillSeek?(40_000, 90_000)
        clock.song = 90_000
        clock.advance(10_000)
        seq.playNow(.init(id: "sng_2", title: "Two", artist: "A"))   // a manual skip ends the play
        await waitUntil("track 2 playing") { rips.nowPlaying?.songId == "sng_2" }
        seq.stop()

        let heard = store.plays.first?.heard.map { [$0.fromMs, $0.toMs] } ?? []
        XCTAssertEqual(heard, [[0, 40_000], [90_000, 100_000]], "paused time and the jump are not heard time")
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }

    /// A refused play (an empty list is a no-op) leaves the play in flight open: it is not closed, and
    /// its heard time is kept when it ends later.
    func testRefusedPlayLeavesTheOpenPlayOpen() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        await burn(rips, burns, songId: "sng_1")
        await burn(rips, burns, songId: "sng_2")
        let player = PlayerEngine()
        let coord = makeCoordinator(rips: rips, player: player)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let clock = installPerfClock()
        let store = PerformanceStore(directory: makePerformanceDir())
        store.loadNow()
        seq.performance = store

        seq.play([.init(id: "sng_1", title: "One", artist: "A"), .init(id: "sng_2", title: "Two", artist: "A")])
        await waitUntil("track playing") { rips.nowPlaying?.songId == "sng_1" }
        clock.advance(20_000)
        seq.play([])
        XCTAssertTrue(store.plays.isEmpty, "a refused play closes nothing")
        clock.advance(40_000)
        seq.playNow(.init(id: "sng_2", title: "Two", artist: "A"))   // a manual skip ends the play
        await waitUntil("track 2 playing") { rips.nowPlaying?.songId == "sng_2" }
        seq.stop()
        let heard = store.plays.first?.heard.map { [$0.fromMs, $0.toMs] }
        XCTAssertEqual(heard, [[0, 60_000]])
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt", "sng_2.mp3", "sng_2.txt"])
    }
}

/// The position-based END BOUNDARY (tweak 1): a track inside a shared album-rip mp3 must
/// advance at its OWN length, not the whole file's end. The fire lives in the AVPlayer
/// periodic observer (not exercisable headlessly), so it is extracted into the callable
/// `checkEndBoundary(atSeconds:)` — these tests drive it directly to prove arming, the
/// one-shot latch shared with the natural end, the live-stream skip, and the resets.
@MainActor
final class PlayerEngineBoundaryTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-boundary.mp3")

    /// Counts `onTrackEnded` fires for a freshly-loaded engine with a boundary armed via `load`.
    private func makeEngine(boundaryMs: Int?, live: Bool = false) -> (PlayerEngine, () -> Int) {
        let engine = PlayerEngine()
        var fires = 0
        engine.onTrackEnded = { fires += 1 }
        engine.load(url: url, live: live, startMs: nil, endBoundaryMs: boundaryMs)
        return (engine, { fires })
    }

    /// Below the boundary → no fire; at/after it → fires EXACTLY once; further ticks are latched.
    func testBoundaryFiresOnceWhenPositionPassesIt() {
        let (engine, fires) = makeEngine(boundaryMs: 5_000)   // 5.0 s
        engine.checkEndBoundary(atSeconds: 4.9)
        XCTAssertEqual(fires(), 0, "before the boundary: no advance")
        engine.checkEndBoundary(atSeconds: 5.0)
        XCTAssertEqual(fires(), 1, "at the boundary: advance once")
        engine.checkEndBoundary(atSeconds: 7.0)
        XCTAssertEqual(fires(), 1, "after the boundary: latched, no second advance")
    }

    /// A live stream is NEVER armed — even when `load`/`setEndBoundary` is handed a boundary.
    func testBoundaryNeverFiresForLiveStream() {
        let (engine, fires) = makeEngine(boundaryMs: 1_000, live: true)
        engine.checkEndBoundary(atSeconds: 9_999)
        XCTAssertEqual(fires(), 0, "live load ignored the boundary")
        engine.setEndBoundary(ms: 1_000)   // arming while live is also a no-op
        engine.checkEndBoundary(atSeconds: 9_999)
        XCTAssertEqual(fires(), 0, "setEndBoundary is a no-op for a live stream")
    }

    /// `setEndBoundary` arms WITHOUT a reload (the adoption path); nil disarms it.
    func testSetEndBoundaryArmsAndDisarmsWithoutReload() {
        let engine = PlayerEngine()
        var fires = 0
        engine.onTrackEnded = { fires += 1 }
        engine.load(url: url, live: false, startMs: nil)   // no boundary at load

        engine.checkEndBoundary(atSeconds: 100)
        XCTAssertEqual(fires, 0, "no boundary armed → never fires")

        engine.setEndBoundary(ms: 3_000)
        engine.checkEndBoundary(atSeconds: 3.0)
        XCTAssertEqual(fires, 1, "armed via setEndBoundary → fires")

        // Disarm, then a fresh load resets the latch so a NEW boundary can fire again.
        engine.setEndBoundary(ms: nil)
        engine.load(url: url, live: false, startMs: nil, endBoundaryMs: 2_000)
        engine.checkEndBoundary(atSeconds: 2.0)
        XCTAssertEqual(fires, 2, "load reset the one-shot latch → the new boundary fires")
    }

    /// `stop()` disarms the boundary so a stale tick can't advance a torn-down set.
    func testStopResetsBoundary() {
        let (engine, fires) = makeEngine(boundaryMs: 1_000)
        engine.stop()
        engine.checkEndBoundary(atSeconds: 9_999)
        XCTAssertEqual(fires(), 0, "stop() disarmed the boundary")
    }
}

/// EXTERNAL now-playing (Apple Music streaming). During a streamed setlist track MusicKit's
/// `ApplicationMusicPlayer` produces the audio but writes nothing to the lock-screen / CarPlay
/// card and swallows the system next button. `PlayerEngine.beginExternalNowPlaying` makes the
/// engine OWN the card + remote transport on MusicKit's behalf: it publishes state, routes
/// play/pause to the stream's closures, and its ⏭/⏮ still drive the set. These tests drive that
/// surface directly (the real MusicKit path needs authorization + a live catalog, so it can't
/// run headlessly).
@MainActor
final class PlayerEngineExternalNowPlayingTests: XCTestCase {
    private let localURL = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-ext.mp3")

    /// Handles to observe how the remote transport routes while external.
    private struct ExternalProbe {
        var plays = 0
        var pauses = 0
        var streamPlaying = true
        var position = 12.0
    }

    private func beginExternal(_ engine: PlayerEngine, probe: @escaping () -> ExternalProbe,
                               mutate: @escaping ((inout ExternalProbe) -> Void) -> Void,
                               durationSeconds: Double = 200) {
        engine.beginExternalNowPlaying(
            title: "Streamed", artist: "AM", songId: "am:123", durationSeconds: durationSeconds,
            position: { probe().position },
            isPlaying: { probe().streamPlaying },
            play: { mutate { $0.plays += 1; $0.streamPlaying = true } },
            pause: { mutate { $0.pauses += 1; $0.streamPlaying = false } })
    }

    /// beginExternalNowPlaying publishes playing state + the stream's duration, and marks the
    /// engine playing (so the card shows ▶ and the scrubber has a range).
    func testBeginExternalPublishesPlayingStateAndDuration() {
        let engine = PlayerEngine()
        var box = ExternalProbe()
        beginExternal(engine, probe: { box }, mutate: { $0(&box) }, durationSeconds: 200)
        XCTAssertTrue(engine.isPlaying, "external track shows as playing")
        XCTAssertEqual(engine.duration, 200, accuracy: 0.001, "the stream's duration drives the card range")
    }

    /// While external, the remote play/pause commands drive the STREAM's closures (not the idle
    /// AVPlayer), and `toggle()` respects the stream's real play state.
    func testExternalTransportRoutesToStreamClosures() {
        let engine = PlayerEngine()
        var box = ExternalProbe()
        beginExternal(engine, probe: { box }, mutate: { $0(&box) })

        engine.pause()
        XCTAssertEqual(box.pauses, 1, "remote pause paused the STREAM")
        XCTAssertFalse(engine.isPlaying)

        engine.play()
        XCTAssertEqual(box.plays, 1, "remote play resumed the STREAM")
        XCTAssertTrue(engine.isPlaying)

        // toggle() reads the stream's real state: now playing → toggle pauses it.
        engine.toggle()
        XCTAssertEqual(box.pauses, 2, "toggle paused the playing stream")
    }

    /// Loading a REAL local item ends external impersonation: transport goes back to the AVPlayer,
    /// so the stream's pause closure is no longer called.
    func testLoadingLocalItemEndsExternalMode() {
        let engine = PlayerEngine()
        var box = ExternalProbe()
        beginExternal(engine, probe: { box }, mutate: { $0(&box) })

        engine.load(url: localURL, live: false, startMs: nil)   // a real (local) track supersedes
        engine.pause()
        XCTAssertEqual(box.pauses, 0, "after loading a local track, pause no longer routes to the stream")
    }

    /// stop() ends external impersonation too (nothing routes to the stream afterward).
    func testStopEndsExternalMode() {
        let engine = PlayerEngine()
        var box = ExternalProbe()
        beginExternal(engine, probe: { box }, mutate: { $0(&box) })

        engine.stop()
        engine.pause()
        XCTAssertEqual(box.pauses, 0, "after stop, pause no longer routes to the stream")
    }

    /// An IDLE engine (no item loaded, not external) must REFUSE transport: a blind play()
    /// used to re-claim the Now Playing card with the previous track's stale title (the macOS
    /// "ghost second card" bug) and flip `isPlaying` with no audio behind it (the widget
    /// play-state mismatch). The tap probe still counts (`toggleCount`).
    func testIdleEngineTransportIsNoOp() {
        let engine = PlayerEngine()
        engine.play()
        XCTAssertFalse(engine.isPlaying, "idle play() is refused")
        engine.toggle()
        XCTAssertFalse(engine.isPlaying, "idle toggle() is refused")
        XCTAssertEqual(engine.toggleCount, 1, "the tap is still counted (test probe)")
        engine.pause()
        XCTAssertFalse(engine.isPlaying)
    }

    /// idleForExternalPlayback (the macOS Apple Music branch) leaves the engine inert: not
    /// playing, and transport still refused afterward (no item was re-loaded).
    func testIdleForExternalPlaybackLeavesEngineInert() {
        let engine = PlayerEngine()
        engine.load(url: localURL, live: false, startMs: nil, title: "Prev", artist: "A")
        engine.idleForExternalPlayback()
        XCTAssertFalse(engine.isPlaying)
        engine.play()
        XCTAssertFalse(engine.isPlaying, "post-idle play() is refused (no item)")
    }
}

/// Minimal `URLProtocol` serving HTTP 200 + a fixed body (the durable mp3 bytes for the
/// burn download, and any rip-server fetch in these tests resolves to a cached S3 mp3 that
/// is never actually loaded by AVPlayer in a headless unit run).
private final class SetlistStubURLProtocol: URLProtocol {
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
