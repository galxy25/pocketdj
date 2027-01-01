import XCTest
@testable import PocketDJ

/// The Now Playing listening filters, session rules (docs/design/np-filters.md §3, §8.1-8.3, §8.10 15a-15e).
/// Each test drives `SetlistPlayer` through the same seams the app wires. Black-artist songs are the ids in
/// `blackIds`; `cleanDrop` marks an explicit song with no clean cut.
@MainActor
final class NowPlayingFilterSessionTests: XCTestCase {

    private static let blackIds: Set<String> = ["sng_0000000000b1", "sng_0000000000b2"]
    private static let cleanDrop: Set<String> = ["sng_0000000000e1"]

    private func item(_ id: String) -> SetlistPlayer.Item { .init(id: id, title: id, artist: "A") }

    private func makeSequencer() -> SetlistPlayer {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoNetProtocol.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-npfilters-burn-\(UUID().uuidString).json")
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let player = PlayerEngine()
        let am = AppleMusicPlaybackProvider(provider: AppleMusicProvider())
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: am)
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        seq.blackOnlyKeep = { id in Self.blackIds.contains(id) }
        seq.cleanOnlyDrop = { id in Self.cleanDrop.contains(id) }
        return seq
    }

    // MARK: 15a. A new Play resets the session; the rows and the queue are unchanged by it

    func testNewPlayClearsBothChoicesAndSaysSoOnce() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])
        seq.setBlackOnlySession(true)
        seq.setCleanOnlySession(true)
        XCTAssertEqual(seq.blackOnlyChoice, .on)
        XCTAssertEqual(seq.cleanOnlyChoice, .on)

        seq.play([item("sng_0000000000f2"), item("sng_0000000000b2")])
        XCTAssertNil(seq.blackOnlyChoice, "a new Play starts with the chip off")
        XCTAssertNil(seq.cleanOnlyChoice, "a new Play starts with the chip off")
        XCTAssertEqual(seq.playbackNotice, "New queue. Black artists only and Clean versions only are off.")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000b2"], "the new queue plays in full")
    }

    func testNewPlayNamesOnlyTheChoiceThatWasOn() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2"), item("sng_0000000000b1")])
        seq.setCleanOnlySession(true)
        seq.play([item("sng_0000000000f2")])
        XCTAssertEqual(seq.playbackNotice, "New queue. Clean versions only is off.")
    }

    func testAddingToTheQueueKeepsTheChoices() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1")])
        seq.setBlackOnlySession(true)
        seq.appendToQueue([item("sng_0000000000b2")])
        XCTAssertEqual(seq.blackOnlyChoice, .on, "adding a song is the same session")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
    }

    func testStopEndsTheSessionAndItsChoices() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])
        seq.setBlackOnlySession(true)
        seq.stop()
        XCTAssertNil(seq.blackOnlyChoice)
        XCTAssertTrue(seq.setAside.isEmpty)
    }

    func testRefusedPlayLeavesTheOldSessionAsItWas() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])
        seq.setBlackOnlySession(true)
        seq.play([])                                     // nothing to play: the guard refuses before any reset
        XCTAssertEqual(seq.blackOnlyChoice, .on)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1"])
    }

    // MARK: 15c / Up Next. A chip changes what is upcoming, and only that.

    func testUpNextAfterTogglingBlackOnAndOffReturnsTheRowsInPlace() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000b2"), item("sng_0000000000f3")])
        XCTAssertEqual(upNext(seq), ["sng_0000000000f2", "sng_0000000000b2", "sng_0000000000f3"])

        seq.setBlackOnlySession(true)
        XCTAssertEqual(upNext(seq), ["sng_0000000000b2"], "the non-black upcoming rows are set aside")
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f2", "sng_0000000000f3"])

        seq.setBlackOnlySession(false)
        XCTAssertEqual(upNext(seq), ["sng_0000000000f2", "sng_0000000000b2", "sng_0000000000f3"],
                       "off puts the rows back where they were")
        XCTAssertTrue(seq.setAside.isEmpty)
    }

    private func upNext(_ seq: SetlistPlayer) -> [String] {
        Array(seq.queue[(seq.index + 1)...]).map(\.id)
    }

    // MARK: 15 / playlist-owned setting: the chip is lit, and off is for this session only

    func testPlaylistOwnedFilterOffIsForThisSessionOnly() {
        let seq = makeSequencer()
        seq.blackOnlyOrigin = { $0 == "pls_black" }
        let rows = [item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000b2"), item("sng_0000000000f3")]
        seq.play(rows, sourceSetlistId: "pls_black")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"], "the playlist's own setting filters it")
        XCTAssertTrue(seq.listeningFilterStatus.black.on)
        XCTAssertTrue(seq.listeningFilterStatus.black.fromPlaylist, "the chip is lit, and says why")

        seq.setBlackOnlySession(false)                   // the session-only override
        XCTAssertFalse(seq.listeningFilterStatus.black.on)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000b2", "sng_0000000000f3"],
                       "off returns the playlist's left-out rows")
        XCTAssertTrue(seq.blackOnlyOrigin?("pls_black") == true, "the playlist keeps its own saved setting")

        seq.play(rows, sourceSetlistId: "pls_black")     // the next session filters again
        XCTAssertNil(seq.blackOnlyChoice)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
    }

    // MARK: 15 / emptied queue and Undo

    func testEmptiedQueueSaysNothingLeftAndUndoPutsTheRowsBack() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000f3")])
        seq.setBlackOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1"], "the current song is not touched")
        XCTAssertEqual(seq.filterProblem, .nothingLeft)
        XCTAssertEqual(seq.listeningFilterStatus.leftOutBlack, 2)

        seq.undoFilterProblem()
        XCTAssertFalse(seq.listeningFilterStatus.black.on)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000f2", "sng_0000000000f3"])
        XCTAssertNil(seq.filterProblem)
    }

    // MARK: 15 / a single song while a filter is on plays

    // MARK: item 1: a single over a running queue keeps that queue's session

    /// A single that keeps the queue keeps its chips and set-aside rows (np-filters §3.1). Fails if playSingle resets.
    func testSingleOverARunningQueueKeepsItsChipsAndSetAside() {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2"), item("sng_0000000000b2")])
        seq.setBlackOnlySession(true)
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f2"])
        seq.playSingle(item("sng_0000000000b2"))
        XCTAssertEqual(seq.blackOnlyChoice, .on, "the queue's chip is untouched by a single over it")
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f2"], "the set-aside row stays set aside")
    }

    /// A refused single changes nothing: the running queue's chip stays on. Fails if the reset runs before the refusal.
    func testRefusedSingleOverARunningQueueChangesNothing() {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])
        seq.setBlackOnlySession(true)
        seq.playSingle(item("sng_0000000000f9"))
        XCTAssertEqual(seq.blackOnlyChoice, .on, "a refused single does not reset the session")
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.blackOnlyRefusedNotice)
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f2"])
    }

    // MARK: item 5: set-aside rows, their anchors and the original editions survive a relaunch

    /// A restored snapshot keeps set-aside rows with their anchors, row identities and pre-lock editions, so turning
    /// the chip off after a relaunch still brings the rows back. Fails if the snapshot does not carry set-aside rows.
    func testSetAsideRowsAndTheirAnchorsSurviveARestore() {
        let u1 = UUID()
        let u2 = UUID()
        var snap = PlaybackSessionStore.Snapshot(
            sessionId: "pses_aside", source: .init(kind: "playlist", id: "pls_aside", name: "Aside"),
            queue: [.init(songId: "sng_0000000000b1", title: "Golden", artist: "Jill Scott", lengthMs: nil,
                          repeatCount: nil, uid: u1, preLock: PlaybackSessionStore.PreLockRow(variant: nil, editionCatalogId: "sng_0000000000b1_cat"))],
            setAside: [PlaybackSessionStore.SetAsideRow(
                row: PlaybackSessionStore.Row(songId: "sng_0000000000f9", title: "Slow", artist: "Cobalt", lengthMs: nil,
                                              repeatCount: nil, uid: u2),
                anchor: u1, black: true, clean: false)],
            index: 0, positionMs: 0, isPlaying: false, updatedAt: 0)
        snap.blackOnlyChoice = .on
        let seq = makeSequencer()
        seq.restore(from: snap)
        XCTAssertEqual(seq.queue.first?.uid, u1, "the queue row keeps its identity")
        XCTAssertEqual(seq.queue.first?.preLock?.editionCatalogId, "sng_0000000000b1_cat", "its pre-lock edition is kept")
        XCTAssertEqual(seq.setAside.map(\.anchor), [u1])
        XCTAssertEqual(seq.setAside.first?.item.uid, u2)
        seq.setBlackOnlySession(false)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000f9"],
                       "turning the chip off after the relaunch brings the row back after its anchor")
    }

    // MARK: W1: a single over a running queue follows the Clean chip

    /// With the Clean chip on, a single with no clean cut is refused with the Clean notice, and the queue is untouched.
    /// Fails if singles ignore the Clean chip (the single would start).
    func testSingleWithNoCleanCutIsRefusedWhileTheCleanChipIsOn() {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])
        seq.setCleanOnlySession(true)
        seq.playSingle(item("sng_0000000000e1"))
        XCTAssertEqual(seq.playbackNotice, SetlistPlayer.cleanOnlyRefusedNotice)
        XCTAssertFalse(seq.isSingleActive, "the refused single does not start")
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000f2"])
        XCTAssertEqual(seq.cleanOnlyChoice, .on)
    }

    /// A song row's ▶ passes a decided edition (the explicit cut, with Prefer explicit on). With the Clean chip on it
    /// plays the clean cut. Fails if a decided row skips the clean stamp (the explicit cut would play).
    func testASongRowsDecidedExplicitCutBecomesTheCleanCutWhileTheCleanChipIsOn() throws {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let seq = makeSequencer()
        let both = try JSONDecoder().decode(IndexSong.self, from: Data(
            #"{"id":"sng_0123456789ab","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#.utf8))
        seq.editionStampInputs = { (songsById: [both.id: both], preferExplicitRaw: true) }
        let row = SetlistPlayer.Item(id: both.id, title: "N", artist: "A", variant: .explicit, editionCatalogId: "E")
        seq.play([item("sng_0000000000b1"), item("sng_0000000000f2")])

        seq.playSingle(row, decided: true)
        XCTAssertEqual(seq.interruptingSingle?.variant, .explicit, "with no chip on the row keeps the cut it decided")

        seq.setCleanOnlySession(true)
        seq.playSingle(row, decided: true)
        XCTAssertEqual(seq.interruptingSingle?.variant, .clean)
        XCTAssertEqual(seq.interruptingSingle?.editionLocked, true)
        XCTAssertEqual(seq.interruptingSingle?.editionCatalogId, "C")
    }

    // MARK: item 4: one predicate decides whether a row may start

    /// The Clean rule alone (Black off) must stop a row with no clean cut from starting. Fails if mayStartRow returns
    /// true whenever the Black rule is off.
    func testCleanRuleAloneStopsARowWithNoCleanCutFromStarting() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000e1"), item("sng_0000000000b1")])
        XCTAssertTrue(seq.mayStartRow(0), "with no filter in force every row may start")
        seq.setCleanOnlySession(true)
        XCTAssertFalse(seq.mayStartRow(0), "the sounding-or-held row with no clean cut may not start while Clean is on")
        XCTAssertTrue(seq.mayStartRow(1))
    }

    /// A listener add (Add to queue) under Clean on: the explicit row with no clean cut waits set aside, not queued.
    /// Fails if the add funnel checks only the Black rule.
    func testAddingAnExplicitRowWithNoCleanCutWhileCleanIsOnWaitsSetAside() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2")])
        seq.setCleanOnlySession(true)
        seq.appendToQueue([item("sng_0000000000e1"), item("sng_0000000000f3")])
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000f3"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000e1"])
        seq.setCleanOnlySession(false)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f2", "sng_0000000000e1", "sng_0000000000f3"],
                       "turning Clean off brings the added row back, in the order it was added")
    }

    // MARK: item 2: a NEW queue reads only its own collection's flag

    /// prepareStamped runs before a new Play. The chip of the queue being replaced must not lock the new queue's rows.
    /// Fails if prepareStamped reads cleanOnlyActive (the running queue's chip).
    func testPrepareStampedReadsOnlyTheNewCollectionsFlag() async {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f2"), item("sng_0000000000f3")])
        seq.setCleanOnlySession(true)
        seq.cleanOnlyOrigin = { id in id == "pl_clean_crate" }
        let out = await seq.prepareStamped([item("sng_0000000000f9")], sourceSetlistId: "pl_plain")
        XCTAssertFalse(out[0].editionLocked, "a collection without the flag is not locked by the old queue's chip")
        XCTAssertEqual(seq.cleanOnlyChoice, .on, "preparing does not touch the running queue")
    }

    // MARK: 8.3 Clean chip: explicit songs with a clean cut switch; explicit songs without one wait

    func testCleanChipSetsAsideTheRowsWithNoCleanCutAndTurningItOffReturnsThem() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000b1"), item("sng_0000000000e1"), item("sng_0000000000b2")])
        seq.setCleanOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000b2"])
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000e1"])
        XCTAssertEqual(seq.listeningFilterStatus.leftOutClean, 1)
        XCTAssertTrue(seq.queue[1].editionLocked, "an upcoming row the chip kept is locked to the clean rule")
        XCTAssertTrue(seq.queue[1].sessionClean, "and the chip is the one that made the lock")

        seq.setCleanOnlySession(false)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000b1", "sng_0000000000e1", "sng_0000000000b2"])
        XCTAssertFalse(seq.queue[2].editionLocked, "turning the chip off undoes only its own lock")
        XCTAssertFalse(seq.queue[2].sessionClean)
    }

    // MARK: Off, and the rows of the Black chip while Clean is on

    func testEachChipTurnsOffOnlyItsOwnRows() {
        let seq = makeSequencer()
        seq.play([item("sng_0000000000f1"), item("sng_0000000000f2"), item("sng_0000000000e1"), item("sng_0000000000b1")])
        seq.setBlackOnlySession(true)
        seq.setCleanOnlySession(true)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f1", "sng_0000000000b1"],
                       "the current row stays; Black keeps only its own songs, and Clean adds its lock to what is left")
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000f2", "sng_0000000000e1"])
        seq.setBlackOnlySession(false)
        XCTAssertEqual(seq.queue.map(\.id), ["sng_0000000000f1", "sng_0000000000f2", "sng_0000000000b1"],
                       "black off returns its rows; the explicit song with no clean cut still waits for clean")
        XCTAssertEqual(seq.setAside.map(\.item.id), ["sng_0000000000e1"])
    }
}
