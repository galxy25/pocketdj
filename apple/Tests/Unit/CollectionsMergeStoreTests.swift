import XCTest
@testable import PocketDJ

/// The store side of the collections merge: deletes record tombstones, the document carries them,
/// and a merged document adopted from the cloud keeps this device's Now Playing entities.
/// NOT RUN YET (needs xcodebuild, which is held until the lead says go).
@MainActor
final class CollectionsMergeStoreTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-collections-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() -> CollectionsStore {
        CollectionsStore(fileURL: dir.appendingPathComponent("collections.json"))
    }

    func testDeletePlaylistRecordsTombstoneAndWritesIt() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Gone")
        store.deletePlaylist(pl.id)
        store.flushDocumentNow()
        XCTAssertNotNil(store.syncTombstones["playlists"]?[pl.id])
        let data = try Data(contentsOf: store.syncFileURL)
        let doc = try CollectionsCodec.decode(data)
        XCTAssertNotNil(doc.tombstones?["playlists"]?[pl.id], "the tombstone reaches the document")
    }

    func testDeleteFolderAndPocketRecordTombstones() {
        let store = makeStore()
        let folder = store.createFolder("F")
        store.deleteFolder(folder.id)
        let pocket = store.createPocket("P")
        store.deletePocket(pocket.id)
        XCTAssertNotNil(store.syncTombstones["folders"]?[folder.id])
        XCTAssertNotNil(store.syncTombstones["pockets"]?[pocket.id])
    }

    func testApplyCloudDocumentAdoptsMergedContent() throws {
        let store = makeStore()
        let kept = store.createPlaylist("Local")
        var incoming = CollectionsDocument()
        let remote = CollectionsFactory.makePlaylist("Remote", now: 1)
        incoming.playlists = [remote]
        let data = try CollectionsCodec.encode(incoming)
        store.applyCloudDocument(data)
        XCTAssertNotNil(store.playlist(remote.id), "the merged playlist is adopted")
        XCTAssertNil(store.playlist(kept.id), "a playlist absent from the merged document is gone")
        XCTAssertFalse(store.playlists.contains { $0.id == nowPlayingPlaylistId },
                       "no Now Playing playlist is invented from the cloud")
    }

    func testCanonicalCloudBytesRoundTripsTheDocument() throws {
        var doc = CollectionsDocument()
        doc.tombstones = ["playlists": ["pls_x": 5]]
        let data = try CollectionsCodec.encode(doc)
        let canonical = try XCTUnwrap(CollectionsStore.canonicalCloudBytes(data))
        let back = try CollectionsCodec.decode(canonical)
        XCTAssertEqual(back.tombstones?["playlists"]?["pls_x"], 5)
    }

    // MARK: Restore / import of a deleted playlist (sync-merge fix 1)

    /// One sync pass as the app runs it: this store's own file is the local side, `cloud` is the last merged copy.
    private func syncPass(_ store: CollectionsStore, cloud: SyncJSON?, base: SyncJSON?) throws -> SyncJSON {
        store.flushDocumentNow()
        let local = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        let ctx = CollectionsSyncMerge.Context(localDevice: "this", cloudDevice: "other", localModifiedAtMs: 1,
                                               cloudModifiedAtMs: 1, nowMs: Date().timeIntervalSince1970 * 1000)
        return CollectionsSyncMerge.merge(base: base, local: local, cloud: cloud, context: ctx).document
    }

    private func playlistIds(_ doc: SyncJSON) -> [String] {
        (doc.objectValue?["playlists"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }
    }

    /// Delete a playlist, sync the delete, then restore it from a backup copy (importCollection). The next sync must
    /// keep the restored playlist with its songs: the delete record and tombstone must not win over the restore.
    func testRestoredPlaylistSurvivesTheNextSyncAfterItsDelete() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Kept", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)           // a copy that holds the playlist
        let synced = try SyncJSON.parse(backup)                         // the cloud copy before the delete

        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: synced, base: synced)
        XCTAssertFalse(playlistIds(afterDelete).contains(pl.id), "the delete syncs")
        store.applyCloudDocument(afterDelete.canonicalData)
        XCTAssertNil(store.playlist(pl.id))

        try store.importCollection(data: backup)
        XCTAssertNotNil(store.playlist(pl.id), "the restore brings the playlist back on this device")

        let next = try syncPass(store, cloud: afterDelete, base: afterDelete)
        XCTAssertTrue(playlistIds(next).contains(pl.id), "the next sync keeps the restored playlist")
        let restored = (next.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertNotNil(restored)
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", restored ?? .null).count, 2,
                       "the restored playlist keeps both songs (no member removal wins)")
    }

    /// The same restore through mergeBackupCollections (the backup-restore path).
    func testRestoredPlaylistFromBackupSurvivesTheNextSync() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Backed up", songIds: ["s1"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let synced = try SyncJSON.parse(backup)

        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(afterDelete.canonicalData)

        let decoded = try CollectionsCodec.decode(backup)
        _ = store.mergeBackupCollections(pockets: [], playlists: decoded.playlists ?? [], setlists: [])
        XCTAssertNotNil(store.playlist(pl.id))

        let next = try syncPass(store, cloud: afterDelete, base: afterDelete)
        XCTAssertTrue(playlistIds(next).contains(pl.id), "a backup restore survives the next sync")
    }

    /// A member removed and synced before the delete (its removal record already in the cloud) comes back in a restore
    /// and stays: the restore revives every keyed item of the restored copy, not only the ones the device had recorded.
    func testRestoreKeepsAMemberThatWasRemovedBeforeTheDelete() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Two songs", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let synced = try SyncJSON.parse(backup)

        store.removeSong("s2", fromPlaylist: pl.id)
        let afterRemove = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(afterRemove.canonicalData)

        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: afterRemove, base: afterRemove)
        store.applyCloudDocument(afterDelete.canonicalData)

        try store.importCollection(data: backup)
        let next = try syncPass(store, cloud: afterDelete, base: afterDelete)
        let restored = (next.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertNotNil(restored, "the restored playlist survives")
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", restored ?? .null).count, 2,
                       "the member removed before the delete is back")
    }

    /// Every keyed item of every list in a restored copy is a scope the restore revives: chapters, chapter members and notes.
    func testMemberScopesCoverChaptersChapterMembersAndNotes() {
        let entity: SyncJSON = .object([
            "id": .string("P"),
            "sequences": .array([.object([
                "nodeId": .string("c1"),
                "children": .array([.object(["songId": .string("s1")]), .object(["songId": .string("s2")])]),
            ])]),
            "notes": .array([.object(["id": .string("n1")])]),
        ])
        let scopes = CollectionsSyncMerge.memberScopes(kind: "playlists", id: "P", entity)
        func has(_ scope: String, _ key: String) -> Bool { scopes.contains { $0.scope == scope && $0.key == key } }
        XCTAssertTrue(has("playlists/P/sequences", "nodeId:c1#0"), "the chapter")
        XCTAssertTrue(has("playlists/P/sequences/nodeId:c1#0/children", "songId:s1#0"), "a chapter member")
        XCTAssertTrue(has("playlists/P/sequences/nodeId:c1#0/children", "songId:s2#0"), "a chapter member")
        XCTAssertTrue(has("playlists/P/notes", "id:n1#0"), "a note")
    }

    /// An older build saved the file (no writer marker), so its copy may be a stale re-save. The base a current build left
    /// behind is then not trusted: a stale base would read the older build's missing members as removals. The store drops it
    /// at load, before any save can re-stamp the marker, so the next merge is a first-run union.
    func testUnmarkedLocalFileDropsTheSyncBaseAtLoad() throws {
        let store = makeStore()
        _ = store.createPlaylist("Kept by a current build")
        store.flushDocumentNow()
        try Data("{\"base\":true}".utf8).write(to: store.syncBaseURL)
        // Marked file: the base stays.
        _ = makeStore()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.syncBaseURL.path), "a marked file keeps its base")

        // The same document as an older build saves it: no marker.
        guard case .object(var o) = try SyncJSON.parse(Data(contentsOf: store.syncFileURL)) else { return XCTFail("shape") }
        o["syncFormat"] = nil
        try SyncJSON.object(o).canonicalData.write(to: store.syncFileURL, options: .atomic)
        _ = makeStore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.syncBaseURL.path),
                       "an unmarked local file drops the base at load")
    }
}
