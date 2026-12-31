import XCTest
@testable import PocketDJ

/// PlayHistoryStore — the device-local, APPEND-ONLY play timeline behind History mode.
/// Unlike PlayStatsStore (aggregate), each play is its own event with source + set/mix context.
@MainActor
final class PlayHistoryStoreTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private func makeStore() -> (store: PlayHistoryStore, url: URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-playhistory-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (PlayHistoryStore(fileURL: url), url)
    }

    private func ctx(_ source: PlayHistoryStore.PlaySource, _ name: String? = nil,
                    id: String? = nil) -> PlayHistoryStore.PlayContext {
        PlayHistoryStore.PlayContext(source: source, contextId: id, contextName: name)
    }

    func testRecordsEventWithContext() {
        let (store, _) = makeStore()
        let ev = store.record(songId: "s1", title: "Song One", artist: "Artist",
                              context: ctx(.setlist, "Friday Mix", id: "set_1"), at: 1_000)
        XCTAssertNotNil(ev)
        XCTAssertEqual(store.events.count, 1)
        let e = store.events[0]
        XCTAssertEqual(e.songId, "s1")
        XCTAssertEqual(e.playedAt, 1_000)
        XCTAssertEqual(e.source, .setlist)
        XCTAssertEqual(e.contextName, "Friday Mix")
        XCTAssertEqual(e.contextId, "set_1")
        XCTAssertEqual(e.title, "Song One")
        XCTAssertEqual(store.lastPlayedAt("s1"), 1_000)
        XCTAssertEqual(store.playCount("s1"), 1)
    }

    /// The same song played 3× (in different sets) is 3 timeline rows — NOT deduped like the
    /// aggregate stats — as long as each is outside the re-count window.
    func testSameSongMultiplePlaysAreDistinctEvents() {
        let (store, _) = makeStore()
        store.record(songId: "s1", context: ctx(.setlist, "Set A"), at: 1_000)
        store.record(songId: "s1", context: ctx(.mix, "Session 2"),
                     at: 1_000 + PlayHistoryStore.recountWindowMs)
        store.record(songId: "s1", context: ctx(.browser),
                     at: 1_000 + 2 * PlayHistoryStore.recountWindowMs)
        XCTAssertEqual(store.events.count, 3)
        XCTAssertEqual(store.playCount("s1"), 3)
        XCTAssertEqual(store.events.map(\.source), [.setlist, .mix, .browser])
        XCTAssertEqual(store.lastPlayedAt("s1"), 1_000 + 2 * PlayHistoryStore.recountWindowMs)
    }

    /// A re-note inside the 30 s window (seek/restart, or the burned-play double-hook where
    /// rips + coordinator both fire) collapses to ONE event.
    func testRecountWindowCollapsesDoubleHook() {
        let (store, _) = makeStore()
        let a = store.record(songId: "s1", context: ctx(.browser), at: 1_000)
        let b = store.record(songId: "s1", context: ctx(.browser),
                             at: 1_000 + PlayHistoryStore.recountWindowMs - 1)
        XCTAssertNotNil(a)
        XCTAssertNil(b)                      // deduped
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.playCount("s1"), 1)
    }

    /// An OLDER play of the same song (out-of-order / clock-skew) is a DISTINCT event, not a
    /// window-collapsed re-note — a negative time delta must never read as "within the window".
    func testOutOfOrderOlderPlayIsRecordedAsDistinctEvent() {
        let (store, _) = makeStore()
        store.record(songId: "s1", context: ctx(.mix, "Now"), at: 100_000)
        let older = store.record(songId: "s1", context: ctx(.browser), at: 10_000)   // long before
        XCTAssertNotNil(older)
        XCTAssertEqual(store.events.count, 2)
        XCTAssertEqual(store.playCount("s1"), 2)
        XCTAssertEqual(store.lastPlayedAt("s1"), 100_000)   // last-played never regresses
    }

    func testEmptyIdIsIgnored() {
        let (store, _) = makeStore()
        XCTAssertNil(store.record(songId: "", context: ctx(.browser), at: 1_000))
        XCTAssertTrue(store.events.isEmpty)
    }

    func testPersistsAndReloadsIncludingInstallId() {
        let (store, url) = makeStore()
        store.record(songId: "s1", context: ctx(.setlist, "Set A", id: "set_1"), at: 1_000)
        store.record(songId: "s2", context: ctx(.mix, "Session 1"), at: 2_000)
        let install = store.installId
        let reloaded = PlayHistoryStore(fileURL: url)
        XCTAssertEqual(reloaded.events.count, 2)
        XCTAssertEqual(reloaded.installId, install)          // stable identity for merge
        XCTAssertEqual(reloaded.events[0].contextName, "Set A")
        XCTAssertEqual(reloaded.playCount("s2"), 1)
        XCTAssertEqual(reloaded.lastPlayedAt("s1"), 1_000)
    }

    /// Event ids are stable + unique — the dedupe key a future cross-profile merge unions on.
    func testEventIdsAreUnique() {
        let (store, _) = makeStore()
        store.record(songId: "s1", context: ctx(.browser), at: 1_000)
        store.record(songId: "s2", context: ctx(.browser), at: 2_000)
        XCTAssertNotEqual(store.events[0].id, store.events[1].id)
    }

    func testClearWipesEventsButKeepsInstall() {
        let (store, _) = makeStore()
        store.record(songId: "s1", context: ctx(.browser), at: 1_000)
        let install = store.installId
        store.clear()
        XCTAssertTrue(store.events.isEmpty)
        XCTAssertEqual(store.playCount("s1"), 0)
        XCTAssertNil(store.lastPlayedAt("s1"))
        XCTAssertEqual(store.installId, install)
    }

    // ── The zone projection covers the window the ZONE actually uses ─────────────────────────

    /// `ZoneEngine` leans on one constant doing two jobs: `rediscoveryQuietDays` is both the
    /// window whose plays build the taste profile and the gate admitting a song to the
    /// rediscovery pool — which is what makes the two pools exactly complementary. A flat
    /// 2,000-event tail broke that for a heavy listener: 2,000 plays can span far less than 60
    /// days, so a song played 45 days ago fell outside the profile while still being inside the
    /// "played recently" gate, and landed in neither pool.
    func testZoneProjectionReachesBackAcrossTheWholeRediscoveryWindow() {
        let (store, _) = makeStore()
        let now: Double = 1_800_000_000_000
        let day: Double = 86_400_000
        // 3,000 plays crammed into the last 20 days — the tail alone would start ~13 days back.
        var events: [PlayHistoryStore.PlayEvent] = []
        for i in 0..<3000 {
            let at = now - (20 * day) * (Double(3000 - i) / 3000)
            events.append(PlayHistoryStore.PlayEvent(id: UUID(), songId: "s\(i)", playedAt: at,
                                                     source: .setlist))
        }
        // …plus one play 45 days ago: inside the 60-day window, far outside the 2,000 tail.
        events.insert(PlayHistoryStore.PlayEvent(id: UUID(), songId: "buried",
                                                 playedAt: now - 45 * day, source: .setlist),
                      at: 0)
        store.replaceAll(events)

        let plays = store.recentPlaysForZone(nowMs: now)
        XCTAssertTrue(plays.contains { $0.songId == "buried" },
                      "a play inside rediscoveryQuietDays must reach the profile, tail or not")
        XCTAssertGreaterThan(plays.count, 2000, "the tail is a FLOOR, not a ceiling")
    }

    /// …and the window is still a bound: plays older than it are not dragged in, so the
    /// projection cannot quietly become "the whole log".
    func testZoneProjectionStillStopsAtTheEdgeOfTheWindow() {
        let (store, _) = makeStore()
        let now: Double = 1_800_000_000_000
        let day: Double = 86_400_000
        store.replaceAll([
            PlayHistoryStore.PlayEvent(id: UUID(), songId: "ancient", playedAt: now - 400 * day,
                                       source: .setlist),
            PlayHistoryStore.PlayEvent(id: UUID(), songId: "recent", playedAt: now - day,
                                       source: .setlist),
        ])
        let plays = store.recentPlaysForZone(limit: 1, nowMs: now)
        XCTAssertEqual(plays.map(\.songId), ["recent"],
                       "a year-old play is outside the window and stays out")
    }

    // ── Skip tracking: the live-append + update-on-end lifecycle ─────────────────────────────

    /// The live-History guarantee: `record` appends at track START, returns the event, bumps
    /// `revision` (the History view's recompute key) and fires `onRecord` (the SkipTracker's
    /// arm signal) — all before any classification exists.
    func testRecordAppendsAtStartAndBumpsRevision() {
        let (store, _) = makeStore()
        var recorded: [PlayHistoryStore.PlayEvent] = []
        store.onRecord = { recorded.append($0) }
        let r0 = store.revision
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)
        XCTAssertNotNil(ev)
        XCTAssertTrue(store.events.contains { $0.id == ev?.id }, "the live row IS a normal event")
        XCTAssertNotEqual(store.revision, r0, "History re-renders the moment playback starts")
        XCTAssertEqual(recorded.map(\.id), [ev?.id], "onRecord fired with the appended event")
        XCTAssertNil(ev?.wasSkipped, "unclassified at start")
    }

    /// The update-on-end half: `markSkipped` flips the flag in place, bumps revision, saves —
    /// a fresh store from the same file decodes the flag (relaunch survival).
    func testMarkSkippedSetsFlagBumpsRevisionAndPersists() {
        let (store, url) = makeStore()
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        var onRecordFires = 0
        store.onRecord = { _ in onRecordFires += 1 }
        let r0 = store.revision
        store.markSkipped(eventId: ev.id)
        XCTAssertEqual(store.events.first { $0.id == ev.id }?.wasSkipped, true)
        XCTAssertNotEqual(store.revision, r0, "the flag is a real mutation — History recomputes")
        XCTAssertEqual(onRecordFires, 0, "marking is NOT a new play — no onRecord")
        let reloaded = PlayHistoryStore(fileURL: url)
        XCTAssertEqual(reloaded.events.first { $0.id == ev.id }?.wasSkipped, true,
                       "the per-playback flag survives relaunch")
    }

    func testMarkSkippedUnknownOrAlreadySkippedIsNoOp() {
        let (store, _) = makeStore()
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        store.markSkipped(eventId: ev.id)
        let r0 = store.revision
        store.markSkipped(eventId: ev.id)          // already true
        XCTAssertEqual(store.revision, r0, "double classification cannot dirty the file")
        store.markSkipped(eventId: UUID())          // unknown id
        XCTAssertEqual(store.revision, r0)
    }

    /// ADDITIVE-OPTIONAL compat, both directions: a legacy document without the key decodes
    /// with every event intact and `wasSkipped == nil`; a document WITH the key survives the
    /// `LenientEvent` per-element path with the flag intact.
    func testLegacyDocumentDecodesWithNilWasSkipped() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-hist-legacy-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let legacy = """
        {"schemaVersion":1,"installId":"old-install","events":[
          {"id":"\(UUID().uuidString)","songId":"s_old","playedAt":1000,"source":"browser"},
          {"id":"\(UUID().uuidString)","songId":"s_new","playedAt":2000,"source":"browser","wasSkipped":true}
        ]}
        """
        try Data(legacy.utf8).write(to: url, options: .atomic)
        let store = PlayHistoryStore(fileURL: url)
        XCTAssertEqual(store.events.map(\.songId), ["s_old", "s_new"],
                       "no event was dropped or the log discarded")
        XCTAssertNil(store.events[0].wasSkipped, "legacy = unclassified = not skipped")
        XCTAssertEqual(store.events[1].wasSkipped, true, "a stamped flag round-trips")
    }

    /// The union merge keeps the IN-MEMORY copy on an event-id conflict, so a cloud pull that
    /// lands an older (unstamped) copy of the same event cannot wipe a local skip verdict.
    func testMarkSkippedSurvivesReloadFromDisk() throws {
        let (store, url) = makeStore()
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        store.markSkipped(eventId: ev.id)
        // A peer's pull writes the SAME event, without the flag (the peer never saw the skip).
        var unstamped = ev
        unstamped.wasSkipped = nil
        let doc = PlayHistoryStore.Document(installId: "peer", events: [unstamped])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        store.reloadFromDisk()
        XCTAssertEqual(store.events.first { $0.id == ev.id }?.wasSkipped, true,
                       "the local verdict wins the union")
    }

    /// …and survives it ON DISK, not just in memory: a peer doc with the SAME row count but no
    /// flags used to skip the conditional save (count-based), so the flagless peer bytes sat on
    /// disk and the next launch decoded them — the verdicts silently evaporated. Holding a flag
    /// the pulled document lacks is a superset worth publishing.
    func testLocalSkipFlagIsRepublishedOverAFlaglessPeerDoc() throws {
        let (store, url) = makeStore()
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        store.markSkipped(eventId: ev.id)
        var unstamped = ev
        unstamped.wasSkipped = nil
        let doc = PlayHistoryStore.Document(installId: "peer", events: [unstamped])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)

        XCTAssertTrue(store.reloadFromDisk(), "a flag the doc lacks IS a superset — publish it")

        let relaunched = PlayHistoryStore(fileURL: url)
        XCTAssertEqual(relaunched.events.first { $0.id == ev.id }?.wasSkipped, true,
                       "the verdict survives a relaunch — the flagged log reached the disk")
    }

    /// The flag is monotone the OTHER way too: a peer that classified a shared play pushes its
    /// verdict into our union (no publish needed — the pulled doc already carries the flag, so
    /// there is nothing it lacks; a save here would ping-pong the file between devices).
    func testPeerSkipFlagIsAbsorbedIntoTheUnion() throws {
        let (store, url) = makeStore()
        let ev = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        var flagged = ev
        flagged.wasSkipped = true
        let doc = PlayHistoryStore.Document(installId: "peer", events: [flagged])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)

        XCTAssertFalse(store.reloadFromDisk(), "the doc holds everything we do — no publish")
        XCTAssertEqual(store.events.first { $0.id == ev.id }?.wasSkipped, true,
                       "the peer's verdict was absorbed")
    }

    // MARK: The collapse-resume hook (live-row tracking through the 30 s window)

    /// A play the window collapses is still the LIVE playback — `onResume` hands the surviving
    /// row over (the SkipTracker re-arms on it), while `onRecord` stays silent (not a new play).
    func testCollapsedReplayFiresOnResumeWithTheExistingEvent() {
        let (store, _) = makeStore()
        var resumed: [UUID] = []
        var recorded: [UUID] = []
        store.onResume = { resumed.append($0.id) }
        let first = store.record(songId: "s1", context: ctx(.browser), at: 1_000)!
        store.onRecord = { recorded.append($0.id) }
        let collapsed = store.record(songId: "s1", context: ctx(.browser), at: 20_000)
        XCTAssertNil(collapsed)
        XCTAssertEqual(resumed, [first.id], "the collapse re-points the live row at its event")
        XCTAssertTrue(recorded.isEmpty, "a collapsed re-note is never a new record")
    }

    /// The resume hook is LOCAL-only, like the window it rides: a peer's newer row for the same
    /// song must not become this device's "playing now".
    func testOnResumePicksTheLocalEventOverANewerPeerRow() throws {
        let (store, url) = makeStore()
        let local = store.record(songId: "s1", context: ctx(.browser), at: 10_000)!
        // A peer row for the SAME song, newer than ours, merges in underneath.
        let peer = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s1", playedAt: 15_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil,
            originInstallId: "peer-install")
        var mine = store.events
        mine.append(peer)
        let doc = PlayHistoryStore.Document(installId: "peer-install", events: mine)
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        store.reloadFromDisk()

        var resumed: [UUID] = []
        store.onResume = { resumed.append($0.id) }
        XCTAssertNil(store.record(songId: "s1", context: ctx(.browser), at: 20_000))
        XCTAssertEqual(resumed, [local.id], "the LOCAL row resumes, not the peer's newer one")
    }
}

// MARK: - Universal history: union merge across devices (R8)

@MainActor
final class PlayHistoryMergeTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private func store(_ tag: String) -> (PlayHistoryStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-hist-\(tag)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (PlayHistoryStore(fileURL: url), url)
    }

    /// THE BUG: history synced whole-document last-writer-wins, so plays made on the Mac simply
    /// OVERWROTE plays made on the phone. A union keeps both.
    func testReloadUnionsPeerPlaysInsteadOfReplacingLocalOnes() throws {
        let (mine, url) = store("mine")
        mine.record(songId: "s_local", context: .browser, at: 2_000)
        XCTAssertEqual(mine.events.map(\.songId), ["s_local"])

        // A peer's document lands on disk (what CloudSyncService's pull writes).
        let peerEvent = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_peer", playedAt: 1_000, source: .browser,
            contextId: nil, contextName: nil, title: "Peer", artist: "A",
            originInstallId: "peer-install")
        let doc = PlayHistoryStore.Document(installId: "peer-install", events: [peerEvent])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)

        mine.reloadFromDisk()

        XCTAssertEqual(mine.events.map(\.songId), ["s_peer", "s_local"],
                       "both devices' plays survive, in chronological order")
    }

    /// The merge must be IDEMPOTENT — the same document applied twice adds nothing. This is what
    /// keeps a repeated pull (or a device restore) from double-counting plays.
    func testMergeIsIdempotent() throws {
        let (mine, url) = store("idem")
        mine.record(songId: "s_local", context: .browser, at: 2_000)
        let peerEvent = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_peer", playedAt: 1_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        let doc = PlayHistoryStore.Document(installId: "peer", events: [peerEvent])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)

        mine.reloadFromDisk()
        let afterFirst = mine.events.count
        mine.reloadFromDisk()
        XCTAssertEqual(mine.events.count, afterFirst, "re-applying the same document is a no-op")
    }

    /// This install keeps its OWN identity through a merge. Adopting the peer's would misattribute
    /// every future play here to whichever device we last pulled from.
    func testMergeKeepsThisInstallsIdentity() throws {
        let (mine, url) = store("ident")
        let myId = mine.installId
        let doc = PlayHistoryStore.Document(installId: "someone-else", events: [])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)

        mine.reloadFromDisk()

        XCTAssertEqual(mine.installId, myId, "a pull does not change who this device is")
    }

    /// A peer's play must NOT suppress a real play here seconds later. The 30 s re-count window
    /// exists to collapse THIS device's double-hooks, so it has to stay local-only.
    func testAPeerPlayDoesNotSwallowALocalPlayOfTheSameSong() throws {
        let (mine, url) = store("window")
        let peerEvent = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_x", playedAt: 10_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        let doc = PlayHistoryStore.Document(installId: "peer", events: [peerEvent])
        try JSONEncoder().encode(doc).write(to: url, options: .atomic)
        mine.reloadFromDisk()

        // Ten seconds after the PEER played it — inside the re-count window, but a genuine listen.
        let recorded = mine.record(songId: "s_x", context: .browser, at: 20_000)

        XCTAssertNotNil(recorded, "a play here is real even if another device just played the song")
        XCTAssertEqual(mine.events.filter { $0.songId == "s_x" }.count, 2)
    }

    /// …while this device's OWN double-hook is still collapsed.
    func testLocalDoubleHookIsStillCollapsed() {
        let (mine, _) = store("dbl")
        XCTAssertNotNil(mine.record(songId: "s_y", context: .browser, at: 10_000))
        XCTAssertNil(mine.record(songId: "s_y", context: .browser, at: 20_000),
                     "the same listen, re-noted — one row")
    }

    /// A NO-OP merge must not rewrite the file: save() re-stamps this install's id, so the bytes
    /// always differ, and an unconditional save would leave the document dirty after every pull —
    /// two devices then push the whole log back and forth forever (the Stage 3 lesson).
    func testNoOpMergeDoesNotRewriteTheFile() throws {
        let (mine, url) = store("noop")
        mine.record(songId: "s_a", context: .browser, at: 1_000)
        let before = try Data(contentsOf: url)

        XCTAssertFalse(mine.reloadFromDisk(), "the disk doc holds exactly what we hold")
        XCTAssertEqual(try Data(contentsOf: url), before, "a no-op merge leaves the file untouched")
    }

    /// One unreadable event must not take the whole log with it. Without a lenient decode the log
    /// reads as EMPTY and the next record() saves and pushes that emptiness to every device.
    func testAnUnknownSourceDropsOneEventNotTheDocument() throws {
        let (mine, url) = store("lenient")
        let good = UUID().uuidString
        let json = """
        {"schemaVersion":1,"installId":"peer","events":[
          {"id":"\(good)","songId":"s_ok","playedAt":1000,"source":"browser"},
          {"id":"\(UUID().uuidString)","songId":"s_bad","playedAt":2000,"source":"teleportation"}
        ]}
        """
        try Data(json.utf8).write(to: url, options: .atomic)

        mine.reloadFromDisk()

        XCTAssertEqual(mine.events.map(\.songId), ["s_ok"],
                       "the readable event survives; the unknown one is dropped, not the log")
    }

    /// Attribution drives the "on another device" hint.
    func testOriginAttribution() throws {
        let (mine, url) = store("attr")
        mine.record(songId: "s_here", context: .browser, at: 1_000)
        let local = mine.events[0]
        XCTAssertFalse(mine.isFromAnotherDevice(local))

        let peer = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_there", playedAt: 2_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        XCTAssertTrue(mine.isFromAnotherDevice(peer))

        // A LEGACY event (recorded before attribution existed) reads as local, not foreign.
        var legacy = peer
        legacy.originInstallId = nil
        XCTAssertFalse(mine.isFromAnotherDevice(legacy))
        _ = url
    }
}

// MARK: - Peer plays drive the storage prune (Levi's Q2)

@MainActor
final class PeerPlayPruneTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private func stores(_ tag: String) -> (PlayStatsStore, PlayHistoryStore) {
        let s = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-stats-\(tag)-\(UUID().uuidString).json")
        let h = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-hist-\(tag)-\(UUID().uuidString).json")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: s); try? FileManager.default.removeItem(at: h)
        }
        let stats = PlayStatsStore(fileURL: s)
        let history = PlayHistoryStore(fileURL: h)
        stats.peerLastPlayedAt = { [weak history] in history?.lastPlayedAtAnyDevice($0) }
        return (stats, history)
    }

    /// The prune evicts least-recently-PLAYED downloads. A track played constantly on the Mac must
    /// not be first out of the phone's cache just because the phone wasn't the one playing it.
    func testAPeerPlayCountsAsRecentForThePrune() throws {
        let (stats, history) = stores("peer")
        // Never played on THIS device.
        XCTAssertNil(stats.lastPlayedAtLocally("s_mac"))

        // A play arrives from another device via the merged history.
        let peer = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_mac", playedAt: 9_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        let doc = PlayHistoryStore.Document(installId: "peer", events: [peer])
        try JSONEncoder().encode(doc).write(to: history.syncFileURL, options: .atomic)
        history.reloadFromDisk()

        XCTAssertEqual(stats.lastPlayedAt("s_mac"), 9_000,
                       "a play on another device protects this device's download")
        XCTAssertNil(stats.lastPlayedAtLocally("s_mac"),
                     "…without pretending this device played it")
    }

    /// The later of the two wins — a local play still counts when it is the more recent one.
    func testTheMostRecentPlayWinsWhicheverDeviceItWasOn() throws {
        let (stats, history) = stores("recent")
        stats.notePlayed("s_x", at: 20_000)

        let peer = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_x", playedAt: 9_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        let doc = PlayHistoryStore.Document(installId: "peer", events: [peer])
        try JSONEncoder().encode(doc).write(to: history.syncFileURL, options: .atomic)
        history.reloadFromDisk()

        XCTAssertEqual(stats.lastPlayedAt("s_x"), 20_000, "the local play is newer, so it wins")
    }

    /// THE REASON THIS IS DERIVED RATHER THAN ACCUMULATED: merging the same log twice — a re-pull,
    /// a device restore, a backup import — must not move the eviction order at all.
    func testRepeatedMergesDoNotDriftTheEvictionOrder() throws {
        let (stats, history) = stores("idem")
        let peer = PlayHistoryStore.PlayEvent(
            id: UUID(), songId: "s_y", playedAt: 5_000, source: .browser,
            contextId: nil, contextName: nil, title: nil, artist: nil, originInstallId: "peer")
        let doc = PlayHistoryStore.Document(installId: "peer", events: [peer])
        try JSONEncoder().encode(doc).write(to: history.syncFileURL, options: .atomic)

        history.reloadFromDisk()
        let once = stats.lastPlayedAt("s_y")
        history.reloadFromDisk()
        history.reloadFromDisk()
        XCTAssertEqual(stats.lastPlayedAt("s_y"), once, "replaying the log changes nothing")
        XCTAssertEqual(history.events.count, 1)
    }

    /// With no seam wired (tests, older builds) behaviour is exactly as before.
    func testWithoutTheSeamOnlyLocalPlaysCount() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-stats-solo-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let stats = PlayStatsStore(fileURL: url)
        stats.notePlayed("s_z", at: 1_000)
        XCTAssertEqual(stats.lastPlayedAt("s_z"), 1_000)
        XCTAssertNil(stats.lastPlayedAt("never"))
    }
}
