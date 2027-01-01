import XCTest
@testable import PocketDJ

/// Playing is not an edit (Levi 2026-12-31). Sync compares the playlists file's modified time between devices, so a play
/// that moved it made the playing device's old copy the newest, and it overwrote another device's edit. Two stores and an
/// in-memory cloud stand in for two devices; nothing here touches a real library or iCloud.
@MainActor
final class PlayIsNotAnEditTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        CloudSyncService.mergeAcrossDevicesDefault = false      // the sync that ships
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-play-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() async throws {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        try? FileManager.default.removeItem(at: dir)
    }

    private struct Device { let store: CollectionsStore; let sync: CloudSyncService; let url: URL }

    private func device(_ name: String, _ db: CloudSyncServiceTests.MemoryCloudDB) -> Device {
        let url = dir.appendingPathComponent("\(name).json")
        let store = CollectionsStore(fileURL: url)
        let sync = CloudSyncService(database: db, enabled: { true }, stateURL: dir.appendingPathComponent("\(name)-state.json"))
        sync.register("collections", fileURL: url, reload: { [weak store] in store?.reloadFromDisk() },
                      settle: { [weak store] in store?.settleBeforePull() })
        return Device(store: store, sync: sync, url: url)
    }

    private func mtime(_ url: URL) throws -> Double {
        var s = stat()
        guard stat(url.path, &s) == 0 else { throw CocoaError(.fileNoSuchFile) }
        return Double(s.st_mtimespec.tv_sec) * 1000 + Double(s.st_mtimespec.tv_nsec) / 1_000_000
    }

    /// Move a file's time into the past, so the test doesn't depend on how fast it runs (sync allows 2 s of clock slack).
    private func age(_ url: URL, ms: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -ms / 1000)], ofItemAtPath: url.path)
    }

    private func fileDoc(_ url: URL) throws -> CollectionsDocument { try CollectionsCodec.decode(Data(contentsOf: url)) }

    /// The playlist's stored songs. (`songIds(forPlaylist:)` resolves through the song catalogue, which these stores don't have.)
    private func songs(_ d: Device, _ list: String) -> [String] {
        (d.store.playlist(list)?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId)
    }

    /// Wait for the store's off-main writer to put `ok` on disk.
    private func onDisk(_ url: URL, _ ok: (CollectionsDocument) -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if let d = try? fileDoc(url), ok(d) { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("the save never reached the disk")
    }

    /// Both devices in sync on one playlist, with files and cloud 60 s old.
    private func pair() async throws -> (a: Device, b: Device, db: CloudSyncServiceTests.MemoryCloudDB, list: String) {
        let db = CloudSyncServiceTests.MemoryCloudDB()
        let a = device("a", db), b = device("b", db)
        let list = a.store.createPlaylist("Crate").id
        a.store.addSong("sng_aaaaaaaaaaaa", toPlaylist: list)
        a.store.flushDocumentNow()
        try age(a.url, ms: 60_000)
        await a.sync.syncNow()
        await b.sync.syncNow()
        XCTAssertEqual(songs(b, list), ["sng_aaaaaaaaaaaa"], "the pair starts in sync")
        try age(b.url, ms: 60_000)
        // Sync remembers the time of the copy it just pulled and treats a file within 1 ms of it as that same copy. Nobody edits
        // that fast, but this test can, so step past it.
        try await Task.sleep(nanoseconds: 10_000_000)
        return (a, b, db, list)
    }

    func testAnEditMadeOfflineSurvivesALaterPlayOnAnotherDevice() async throws {
        let (a, b, _, list) = try await pair()
        // A edits while offline, 30 s ago.
        a.store.addSong("sng_bbbbbbbbbbbb", toPlaylist: list)
        a.store.flushDocumentNow()
        try age(a.url, ms: 30_000)
        // B then plays the same list, goes to the background and syncs first.
        _ = b.store.playNow(playlistId: list)
        b.store.flushDocumentNow()
        await b.sync.pushDirty()
        await b.sync.syncNow()
        await a.sync.syncNow()
        await b.sync.syncNow()
        XCTAssertEqual(songs(a, list), ["sng_aaaaaaaaaaaa", "sng_bbbbbbbbbbbb"], "A keeps its edit")
        XCTAssertEqual(songs(b, list), ["sng_aaaaaaaaaaaa", "sng_bbbbbbbbbbbb"], "and B receives it")
        XCTAssertNotNil(b.store.playlist(list)?.lastPlayedAt, "B still knows it played the list")
    }

    func testAPlayUploadsNothing() async throws {
        let (_, b, db, list) = try await pair()
        let pocket = b.store.createPocket("Pocket", songIds: ["sng_aaaaaaaaaaaa"]).id
        b.store.flushDocumentNow()
        try age(b.url, ms: 10_000)
        await b.sync.syncNow()
        let before = await db.saveCount, time = try mtime(b.url)
        b.store.markPlayed(playlistId: list)
        b.store.markPlayed(pocketId: pocket)
        _ = b.store.playNowPrepared([], totalMs: 0, name: "Now Playing")
        try await onDisk(b.url) { $0.pockets.first?.lastPlayedAt != nil && $0.setlists.contains { $0.id == nowPlayingSetlistId } }
        b.store.flushDocumentNow()
        XCTAssertEqual(try mtime(b.url), time, accuracy: 0.001, "the file's time did not move")
        XCTAssertNotNil(try fileDoc(b.url).playlists.first?.lastPlayedAt, "the play is still saved")
        await b.sync.pushDirty()
        await b.sync.syncNow()
        let after = await db.saveCount
        XCTAssertEqual(after, before, "nothing was uploaded")
    }

    /// The play's save carries the edit made just before it, and may be the only one of the two that reaches the disk.
    func testAnEditRightBeforeAPlayIsStillUploaded() async throws {
        let (a, b, _, list) = try await pair()
        let old = try mtime(b.url)
        b.store.addSong("sng_cccccccccccc", toPlaylist: list)
        b.store.markPlayed(playlistId: list)
        b.store.flushDocumentNow()
        XCTAssertGreaterThan(try mtime(b.url), old + 10_000)
        await b.sync.syncNow()
        await a.sync.syncNow()
        XCTAssertEqual(songs(a, list), ["sng_aaaaaaaaaaaa", "sng_cccccccccccc"])
    }

    func testAnEditAfterAPlayMovesTheTime() async throws {
        let (_, b, _, list) = try await pair()
        b.store.markPlayed(playlistId: list)
        b.store.flushDocumentNow()
        let played = try mtime(b.url)
        b.store.renamePlaylist(list, "Renamed")
        try await onDisk(b.url) { $0.playlists.first?.name == "Renamed" }
        XCTAssertGreaterThan(try mtime(b.url), played + 10_000)
    }

    /// The stamp rule itself, with the writes arriving in the order that loses an edit if only the save's kind is looked at.
    func testAPlayWriteCarryingAnUnwrittenEditIsStampedAsAnEdit() throws {
        let url = dir.appendingPathComponent("x.json"), stamp = DocumentEditStamp()
        XCTAssertTrue(stamp.write(Data("1".utf8), to: url, editVersion: 1))
        try age(url, ms: 60_000)
        let old = try mtime(url)
        XCTAssertTrue(stamp.write(Data("2".utf8), to: url, editVersion: 1))
        XCTAssertEqual(try mtime(url), old, accuracy: 0.001)
        XCTAssertEqual(try Data(contentsOf: url), Data("2".utf8))
        XCTAssertTrue(stamp.write(Data("3".utf8), to: url, editVersion: 3))
        XCTAssertGreaterThan(try mtime(url), old + 10_000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["x.json"], "no temporary file is left")
    }

    /// Plays still being written when a pull lands must not put the old list back over it, in memory or in the file.
    func testAPullIsNotOverwrittenByPlaysStillBeingSaved() async throws {
        let (a, b, _, list) = try await pair()
        a.store.addSong("sng_bbbbbbbbbbbb", toPlaylist: list)
        a.store.flushDocumentNow()
        await a.sync.syncNow()
        for _ in 0..<200 { b.store.markPlayed(playlistId: list) }
        await b.sync.syncNow()
        b.store.settleBeforePull()      // every queued save has now landed or been dropped
        let both = ["sng_aaaaaaaaaaaa", "sng_bbbbbbbbbbbb"]
        XCTAssertEqual(songs(b, list), both, "the pulled list is on screen")
        let file = try fileDoc(b.url).playlists.first { $0.id == list }
        XCTAssertEqual((file?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId), both, "and in the file")
        XCTAssertNotNil(b.store.playlist(list)?.lastPlayedAt, "the play is kept")
    }

    /// An edit still being written when a pull lands is newer than the pulled copy: it stays and is uploaded.
    func testAnEditStillBeingSavedIsNotReplacedByAPull() async throws {
        let (a, b, _, list) = try await pair()
        a.store.addSong("sng_bbbbbbbbbbbb", toPlaylist: list)
        a.store.flushDocumentNow()
        try age(a.url, ms: 30_000)
        await a.sync.syncNow()
        for _ in 0..<200 { b.store.markPlayed(playlistId: list) }
        b.store.addSong("sng_cccccccccccc", toPlaylist: list)
        await b.sync.syncNow()
        XCTAssertTrue(songs(b, list).contains("sng_cccccccccccc"))
        await b.sync.syncNow()
        await a.sync.syncNow()
        XCTAssertTrue(songs(a, list).contains("sng_cccccccccccc"), "and the other device receives it")
    }

    /// A pull can now land while a set plays: the playing device keeps its own Now Playing set.
    func testAPullDuringAPlayKeepsThisDevicesNowPlayingSet() async throws {
        let (a, b, _, list) = try await pair()
        a.store.addSong("sng_bbbbbbbbbbbb", toPlaylist: list)
        a.store.flushDocumentNow()
        await a.sync.syncNow()
        _ = b.store.playNowPrepared([], totalMs: 0, name: "B's set")
        await b.sync.syncNow()
        XCTAssertEqual(b.store.nowPlayingSetlist()?.name, "B's set")
        XCTAssertEqual(songs(b, list).count, 2)
    }
}
