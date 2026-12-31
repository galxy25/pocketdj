import XCTest
@testable import PocketDJ

/// The store side of the collections merge: deletes record tombstones, the document carries them,
/// and a merged document adopted from the cloud keeps this device's Now Playing entities.
/// NOT RUN YET (needs xcodebuild, which is held until the lead says go).
@MainActor
final class CollectionsMergeStoreTests: XCTestCase {

    /// The merge tests exercise the merge: the switch's default is ON for this class (the shipped default is OFF).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private var dir: URL!
    /// The build number the trust tests pin (the test host's own build number may be missing or not a whole number).
    private let pinnedBuild = 500
    private var savedBuild: Int?

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-collections-merge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        savedBuild = CollectionsSyncMerge.writerBuild
        CollectionsSyncMerge.writerBuild = pinnedBuild
        CollectionsStore.versionActionsEnabled = true
    }

    override func tearDown() async throws {
        CollectionsSyncMerge.writerBuild = savedBuild
        CollectionsStore.versionActionsEnabled = false
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() -> CollectionsStore {
        CollectionsStore(fileURL: dir.appendingPathComponent("collections.json"))
    }

    /// Restoring a playlist this device deleted (switch ON): the tombstone is cleared and the playlist has a present record, so the
    /// next merge keeps it. Breakage: drop the reviveInSyncLedger call from mergeBackupCollections → the tombstone survives and
    /// the present record is missing, so both asserts fail.
    func testRestoreWithSwitchOnRevivesADeletedPlaylistWithPresentRecords() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Keep")
        store.flushDocumentNow()
        let backup = try CollectionsCodec.decode(Data(contentsOf: store.syncFileURL))
        store.deletePlaylist(pl.id)
        store.flushDocumentNow()
        XCTAssertNotNil(store.syncTombstones["playlists"]?[pl.id], "precondition: the delete left a tombstone")
        _ = store.mergeBackupCollections(pockets: backup.pockets, playlists: backup.playlists,
                                         setlists: backup.setlists, folders: backup.folders)
        XCTAssertTrue(store.playlists.contains { $0.id == pl.id }, "the restored playlist is back")
        XCTAssertNil(store.syncTombstones["playlists"]?[pl.id], "the restore clears the delete")
        XCTAssertEqual(store.syncMemberRecords["playlists"]?[pl.id]?.present, true, "the restore writes a present record")
    }

    /// X restores a playlist that X and Y both deleted, with the switch ON. Both devices then sync (X, Y, X, Y), and both keep the
    /// playlist: the restore's present record is above both removal records, so the merge does not remove it again.
    /// Breakage: restore without reviving the ledger (drop reviveInSyncLedger from mergeBackupCollections) → the removal wins
    /// on X and the playlist is missing after the syncs, so the asserts fail.
    func testRestoreOnOneDeviceKeepsAPlaylistBothDevicesDeleted() throws {
        let x = makeStore(named: "restore-x.json"), y = makeStore(named: "restore-y.json")
        let pl = x.createPlaylist("Shared", songIds: ["s1", "s2"])
        x.flushDocumentNow()
        let seed = try SyncJSON.parse(Data(contentsOf: x.syncFileURL))
        XCTAssertTrue(y.applyCloudDocument(seed.canonicalData))
        let copy = try CollectionsCodec.decode(Data(contentsOf: x.syncFileURL))
        x.deletePlaylist(pl.id)
        y.deletePlaylist(pl.id)
        var baseX: SyncJSON? = seed, baseY: SyncJSON? = seed
        var cloud: SyncJSON? = seed
        _ = try devicePass(x, device: "x", base: &baseX, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &baseY, cloud: &cloud)
        _ = try devicePass(x, device: "x", base: &baseX, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &baseY, cloud: &cloud)
        XCTAssertFalse(playlistIds(try XCTUnwrap(cloud)).contains(pl.id), "precondition: both deletes reached the cloud")

        _ = x.mergeBackupCollections(pockets: copy.pockets, playlists: copy.playlists, setlists: copy.setlists, folders: copy.folders)
        x.flushDocumentNow()
        XCTAssertTrue(x.playlists.contains { $0.id == pl.id }, "X has the restored playlist")

        _ = try devicePass(x, device: "x", base: &baseX, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &baseY, cloud: &cloud)
        _ = try devicePass(x, device: "x", base: &baseX, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &baseY, cloud: &cloud)
        XCTAssertTrue(x.playlists.contains { $0.id == pl.id }, "X keeps it after the syncs")
        XCTAssertTrue(y.playlists.contains { $0.id == pl.id }, "Y gets it back and keeps it")
        XCTAssertTrue(playlistIds(try XCTUnwrap(cloud)).contains(pl.id), "the cloud holds it")
    }

    /// Restoring with the switch OFF: the playlist is back on this device and the file carries no merge keys, so the push is the
    /// last-writer-wins bytes. Breakage: make the store always write merge keys (ignore writesMergeRecords) → the file has the keys
    /// and the last assert fails.
    func testRestoreWithSwitchOffBringsThePlaylistBackWithoutMergeKeys() throws {
        let store = makeStore()
        store.writesMergeRecords = { false }
        let pl = store.createPlaylist("Keep")
        store.flushDocumentNow()
        let backup = try CollectionsCodec.decode(Data(contentsOf: store.syncFileURL))
        store.deletePlaylist(pl.id)
        store.flushDocumentNow()
        _ = store.mergeBackupCollections(pockets: backup.pockets, playlists: backup.playlists,
                                         setlists: backup.setlists, folders: backup.folders)
        XCTAssertTrue(store.playlists.contains { $0.id == pl.id }, "the restored playlist is back")
        store.flushDocumentNow()
        let object = try SyncJSON.parse(Data(contentsOf: store.syncFileURL)).objectValue ?? [:]
        XCTAssertTrue((object["playlists"]?.arrayValue ?? []).contains { $0.objectValue?["id"]?.stringValue == pl.id },
                      "the file holds the restored playlist")
        for key in ["syncFormat", "tombstones", "memberRecords", "appliedMembers", "conflicts"] {
            XCTAssertNil(object[key], "OFF writes no \(key) for the restore")
        }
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
        return CollectionsSyncMerge.mergeAppliedFromBase(base: base, local: local, cloud: cloud, context: ctx).document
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

    private func makeStore(named name: String) -> CollectionsStore {
        CollectionsStore(fileURL: dir.appendingPathComponent(name))
    }

    /// A removal made on this device after a restore applies: the restore revision is below it.
    func testRemovalAfterRestoreApplies() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Restored then edited", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let synced = try SyncJSON.parse(backup)
        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(afterDelete.canonicalData)
        try store.importCollection(data: backup)
        let restored = try syncPass(store, cloud: afterDelete, base: afterDelete)
        store.applyCloudDocument(restored.canonicalData)

        store.removeSong("s2", fromPlaylist: pl.id)
        let edited = try syncPass(store, cloud: restored, base: restored)
        let playlist = (edited.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", playlist ?? .null).count, 1,
                       "a song removed after the restore stays removed")
    }

    /// A stale device that still holds a song removed before the restore keeps it, and so does the cloud.
    func testStaleDeviceKeepsASongRemovedBeforeTheRestore() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Stale copy", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let synced = try SyncJSON.parse(backup)
        store.removeSong("s2", fromPlaylist: pl.id)
        let removed = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(removed.canonicalData)
        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: removed, base: removed)
        store.applyCloudDocument(afterDelete.canonicalData)
        try store.importCollection(data: backup)
        let cloud = try syncPass(store, cloud: afterDelete, base: afterDelete)

        // The stale device never saw the removal: it still has both songs, with the pre-removal copy as its base.
        let stale = makeStore(named: "stale.json")
        try backup.write(to: stale.syncFileURL, options: .atomic)
        let stale2 = makeStore(named: "stale.json")
        let merged = try syncPass(stale2, cloud: cloud, base: synced)
        let playlist = (merged.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", playlist ?? .null).count, 2,
                       "the stale device's pre-removal copy does not bring the removed song back over the restore")
    }

    /// Restoring twice, with syncs between, keeps the playlist with all its songs.
    func testRestoreTwiceKeepsEverything() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Twice", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        var cloud = try SyncJSON.parse(backup)
        for _ in 0..<2 {
            store.deletePlaylist(pl.id)
            cloud = try syncPass(store, cloud: cloud, base: cloud)
            store.applyCloudDocument(cloud.canonicalData)
            try store.importCollection(data: backup)
            cloud = try syncPass(store, cloud: cloud, base: cloud)
            store.applyCloudDocument(cloud.canonicalData)
        }
        let playlist = (cloud.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", playlist ?? .null).count, 2)
    }

    /// Restoring a 160 x 200 library after 200 past removals writes one kind record per playlist (160) and keeps one record per
    /// removal it undoes (200): 360 records. Budget: 160 bytes per record written, so at most 160 x 360 = 57,600 bytes. The record
    /// count is asserted too, so a per-member regression (32,000 member records) fails on count before it fails on bytes.
    func testRestoreOfALargeLibraryWritesAtMost160BytesPerRecord() throws {
        let store = makeStore()
        var ids: [String] = []
        for i in 0..<160 {
            ids.append(store.createPlaylist("P\(i)", songIds: (0..<200).map { "s\(i)-\($0)" }).id)
        }
        store.flushDocumentNow()
        // The exact encoded size of the library before any delete or removal: the baseline the restore is measured against.
        let backup = try Data(contentsOf: store.syncFileURL)
        // Outgoing bytes: the applied set is per device and is not sent, so it is not counted.
        let baselineDoc = try SyncJSON.parse(backup)
        let baseline = try CollectionsSyncMerge.outgoing(baselineDoc).canonicalData.count
        let baselineRecords = recordCount(baselineDoc)
        var cloud = try SyncJSON.parse(backup)
        for i in 0..<200 { store.removeSong("s\(i % 160)-\(i / 160)", fromPlaylist: ids[i % 160]) }
        cloud = try syncPass(store, cloud: cloud, base: cloud)
        store.applyCloudDocument(cloud.canonicalData)
        for id in ids { store.deletePlaylist(id) }
        store.flushDocumentNow()
        try store.importCollection(data: backup)
        store.flushDocumentNow()
        let afterDoc = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        let after = try CollectionsSyncMerge.outgoing(afterDoc).canonicalData.count
        let written = recordCount(afterDoc) - baselineRecords
        // Measured against the pre-delete baseline, not against the post-delete file (whose delete records hold every member
        // key, so it is larger and would hide growth). Outgoing bytes: the applied set is per device and is not sent.
        let growth = after - baseline
        XCTAssertEqual(written, 360, "one record per playlist (160) and one per undone removal (200)")
        XCTAssertLessThanOrEqual(growth, 160 * 360,
                                 "the restore adds \(growth) bytes for \(written) records: at most 160 bytes per record")
    }

    /// The marker is read from the document decode as a top-level key only: a playlist named syncFormat is not the marker.
    func testWriterMarkerIsOnlyATopLevelKey() throws {
        let store = makeStore()
        _ = store.createPlaylist("syncFormat")
        store.flushDocumentNow()
        let marked = try Data(contentsOf: store.syncFileURL)
        XCTAssertEqual(try CollectionsCodec.decode(marked).syncFormat, CollectionsSyncMerge.writerFormat, "the real marker counts")
        guard case .object(var o) = try SyncJSON.parse(marked) else { return XCTFail("shape") }
        o["syncFormat"] = nil
        let unmarked = try SyncJSON.object(o).canonicalData
        XCTAssertNil(try CollectionsCodec.decode(unmarked).syncFormat, "a playlist named syncFormat is not the marker")
    }

    /// A corrupt local file drops the base at load, so an older backup restored over it cannot turn a newer song into a removal.
    func testCorruptFileDropsTheBaseAndAnOlderRestoreLosesNoSong() throws {
        let s1 = makeStore()
        let pl = s1.createPlaylist("P", songIds: ["a"])
        s1.flushDocumentNow()
        let older = try Data(contentsOf: s1.syncFileURL)
        s1.addSong("b", toPlaylist: pl.id)
        s1.flushDocumentNow()
        let cloud = try syncPass(s1, cloud: nil, base: nil)
        try cloud.canonicalData.write(to: s1.syncBaseURL, options: .atomic)
        // The local file is corrupt; the base beside it is a valid, marked base from the last sync.
        try Data("{ not json".utf8).write(to: s1.syncFileURL, options: .atomic)

        let s2 = makeStore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: s2.syncBaseURL.path),
                       "an unreadable local file drops the base at load")
        // The base the store would really use: whatever the file holds now (nil once dropped).
        let baseNow = try? SyncJSON.parse(Data(contentsOf: s2.syncBaseURL))
        try s2.importCollection(data: older)
        let merged = try syncPass(s2, cloud: cloud, base: baseNow)
        XCTAssertTrue(songIdsIn(merged).contains("b"), "the newer song survives the older restore")
    }

    private func songIdsIn(_ doc: SyncJSON) -> Set<String> {
        var out = Set<String>()
        func walk(_ v: SyncJSON) {
            switch v {
            case .object(let o):
                if let s = o["songId"]?.stringValue { out.insert(s) }
                o.values.forEach(walk)
            case .array(let a): a.forEach(walk)
            default: break
            }
        }
        walk(doc)
        return out
    }

    /// Two devices restore the same backup while each has the same removals behind it: both restored songs survive the merge.
    func testTwoConcurrentRestoresOnDifferentDevicesKeepBothSongs() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Shared", songIds: ["x", "y"])
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let synced = try SyncJSON.parse(backup)
        store.removeSong("x", fromPlaylist: pl.id)
        store.removeSong("y", fromPlaylist: pl.id)
        let removed = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(removed.canonicalData)
        store.deletePlaylist(pl.id)
        let deleted = try syncPass(store, cloud: removed, base: removed)
        store.applyCloudDocument(deleted.canonicalData)

        // Device A restores and syncs first.
        try store.importCollection(data: backup)
        let merged = try syncPass(store, cloud: deleted, base: deleted)

        // Device B holds the same pre-restore state, restores the same backup, then syncs against A's result.
        let other = makeStore(named: "other.json")
        try (try deleted.canonicalData).write(to: other.syncFileURL, options: .atomic)
        let deviceB = makeStore(named: "other.json")
        try deviceB.importCollection(data: backup)
        let mergedB = try syncPass(deviceB, cloud: merged, base: deleted)

        let playlist = (mergedB.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", playlist ?? .null).count, 2,
                       "both restored songs survive the second device's merge")
    }

    /// A stale device that still holds a song removed before a restore whose backup does NOT hold that song keeps it removed:
    /// the removal record is untouched by the restore.
    func testStaleDeviceKeepsASongTheRestoredCopyLacks() throws {
        let store = makeStore()
        let pl = store.createPlaylist("Lacks", songIds: ["z", "a"])
        store.flushDocumentNow()
        let synced = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        let staleFile = try synced.canonicalData
        store.removeSong("z", fromPlaylist: pl.id)
        let removed = try syncPass(store, cloud: synced, base: synced)
        store.applyCloudDocument(removed.canonicalData)
        let backup = try Data(contentsOf: store.syncFileURL)      // the backup holds the removal: no z
        store.deletePlaylist(pl.id)
        let afterDelete = try syncPass(store, cloud: removed, base: removed)
        store.applyCloudDocument(afterDelete.canonicalData)
        try store.importCollection(data: backup)
        let cloud = try syncPass(store, cloud: afterDelete, base: afterDelete)

        let stale = makeStore(named: "stale-lacks.json")
        try staleFile.write(to: stale.syncFileURL, options: .atomic)
        let stale2 = makeStore(named: "stale-lacks.json")
        let merged = try syncPass(stale2, cloud: cloud, base: synced)
        let playlist = (merged.objectValue?["playlists"]?.arrayValue ?? []).first { $0.objectValue?["id"]?.stringValue == pl.id }
        XCTAssertEqual(CollectionsSyncMerge.memberKeys(kind: "playlists", playlist ?? .null).count, 1,
                       "a song the restored copy lacks stays removed on the stale device")
    }

    /// Pure merge: a delete at the same revision as a restore is a tie, and the present record wins.
    func testDeleteTiedWithARestorePresentWins() {
        let (local, cloud) = racingRecords(localPresent: false, localRev: 2, cloudPresent: true, cloudRev: 2)
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud,
                                                context: racingContext).document
        XCTAssertEqual(playlistIds(merged), ["P"], "a tie keeps the playlist")
    }

    /// Pure merge: a delete above the restore wins, and the playlist goes.
    func testHigherDeleteWinsOverARestore() {
        let (local, cloud) = racingRecords(localPresent: false, localRev: 3, cloudPresent: true, cloudRev: 2)
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud,
                                                context: racingContext).document
        XCTAssertEqual(playlistIds(merged), [], "a delete above the restore removes the playlist")
    }

    private var racingContext: CollectionsSyncMerge.Context {
        CollectionsSyncMerge.Context(localDevice: "this", cloudDevice: "other", localModifiedAtMs: 1, cloudModifiedAtMs: 1,
                                     nowMs: Date().timeIntervalSince1970 * 1000)
    }

    /// Two documents holding playlist P, each with one kind record for it.
    private func racingRecords(localPresent: Bool, localRev: Int, cloudPresent: Bool, cloudRev: Int) -> (SyncJSON, SyncJSON) {
        func doc(present: Bool, rev: Int) -> SyncJSON {
            .object([
                "schemaVersion": .number(1),
                "playlists": .array([.object(["id": .string("P"), "name": .string("P"), "createdAt": .number(1),
                                              "updatedAt": .number(1), "sequences": .array([])])]),
                "memberRecords": .object(["playlists": .object(["P": .object([
                    "rev": .number(Double(rev)), "present": .bool(present), "at": .number(nowMs)])])]),
            ])
        }
        return (doc(present: localPresent, rev: localRev), doc(present: cloudPresent, rev: cloudRev))
    }

    /// A playlist P with its kind record (rev, present, restoredAt), optional member removal records and optional delete
    /// seen-members. `copy: false` leaves P out of the playlists array, as a real delete does.
    private func conflictDoc(songs: [String], present: Bool, rev: Int, restoredAt: Double?,
                             removed: [String] = [], seen: [String]? = nil, copy: Bool = true, at: Double? = nil) -> SyncJSON {
        let children: [SyncJSON] = songs.map { .object(["songId": .string($0)]) }
        let stamp = at ?? nowMs   // one instant per document: nowMs is a live clock, and its digits change the byte count
        var kind: [String: SyncJSON] = ["rev": .number(Double(rev)), "present": .bool(present), "at": .number(stamp)]
        if let restoredAt { kind["restoredAt"] = .number(restoredAt) }
        if let seen { kind["seenMembers"] = .array(seen.map { .string($0) }) }
        var records: [String: SyncJSON] = [:]
        for song in removed {
            records["songId:\(song)#0"] = .object(["rev": .number(1), "present": .bool(false), "at": .number(stamp)])
        }
        var memberRecords: [String: SyncJSON] = ["playlists": .object(["P": .object(kind)])]
        if !records.isEmpty { memberRecords["playlists/P/sequences/nodeId:c1#0/children"] = .object(records) }
        let playlist: SyncJSON = .object([
            "id": .string("P"), "name": .string("P"), "createdAt": .number(1), "updatedAt": .number(1),
            "sequences": .array([.object(["nodeId": .string("c1"), "children": .array(children)])]),
        ])
        return .object([
            "schemaVersion": .number(1),
            "playlists": .array(copy ? [playlist] : []),
            "memberRecords": .object(memberRecords),
        ])
    }

    /// A delete that wins over a playlist restored within the retention window puts the whole copy in conflicts.
    func testDeleteOverARecentRestoreGoesToConflicts() {
        let now = Date().timeIntervalSince1970 * 1000
        let local = conflictDoc(songs: [], present: false, rev: 3, restoredAt: now, seen: ["songId:s1#0"], copy: false)
        let cloud = conflictDoc(songs: ["s1"], present: true, rev: 2, restoredAt: now)
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        XCTAssertEqual(playlistIds(merged), [])
        XCTAssertGreaterThanOrEqual(merged.objectValue?["conflicts"]?.arrayValue?.count ?? 0, 1,
                                    "the deleted copy is kept in conflicts for recovery")
    }

    /// A removal that applies to a member of a playlist restored within the retention window puts that member in conflicts.
    func testRemovalFromARecentRestoreGoesToConflicts() {
        let now = Date().timeIntervalSince1970 * 1000
        let local = conflictDoc(songs: ["s1"], present: true, rev: 2, restoredAt: now)
        let cloud = conflictDoc(songs: [], present: true, rev: 2, restoredAt: now, removed: ["s1"])
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        XCTAssertGreaterThanOrEqual(merged.objectValue?["conflicts"]?.arrayValue?.count ?? 0, 1,
                                    "the removed member is kept in conflicts for recovery")
    }

    // MARK: Chapters (the sequences of a playlist)

    private func songNode(_ s: String) -> SyncJSON {
        .object(["nodeId": .string("n-\(s)"), "kind": .string("song"), "songId": .string(s)])
    }

    /// One playlist P with the given chapters (their children as nodes), its kind record (restored when restoredAt is set),
    /// and optional member records by scope.
    private func chapterDocNodes(_ chapters: [(id: String, children: [SyncJSON])],
                                 records: [String: [String: SyncJSON]] = [:], restoredAt: Double? = nil) -> SyncJSON {
        let seqs: [SyncJSON] = chapters.map { ch in
            SyncJSON.object(["nodeId": .string(ch.id), "kind": .string("sequence"), "name": .string(ch.id),
                             "children": .array(ch.children)])
        }
        var kind: [String: SyncJSON] = ["rev": .number(1), "present": .bool(true), "at": .number(nowMs)]
        if let restoredAt { kind["restoredAt"] = .number(restoredAt) }
        var memberRecords: [String: SyncJSON] = ["playlists": .object(["P": .object(kind)])]
        for (scope, members) in records { memberRecords[scope] = .object(members) }
        return .object([
            "schemaVersion": .number(1),
            "playlists": .array([.object(["id": .string("P"), "name": .string("P"), "createdAt": .number(1),
                                          "updatedAt": .number(1), "sequences": .array(seqs)])]),
            "memberRecords": .object(memberRecords),
        ])
    }

    private func chapterDoc(_ chapters: [(id: String, songs: [String])],
                            records: [String: [String: SyncJSON]] = [:], restoredAt: Double? = nil) -> SyncJSON {
        chapterDocNodes(chapters.map { (id: $0.id, children: $0.songs.map { songNode($0) }) },
                        records: records, restoredAt: restoredAt)
    }

    private var nowMs: Double { Date().timeIntervalSince1970 * 1000 }

    private func removalRecord(rev: Int = 1, at: Double? = nil) -> SyncJSON {
        let at = at ?? nowMs
        return .object(["rev": .number(Double(rev)), "present": .bool(false), "at": .number(at)])
    }

    private func conflictEntries(_ doc: SyncJSON) -> [SyncJSON] { doc.objectValue?["conflicts"]?.arrayValue ?? [] }

    /// The (scope, key) of every removed member the conflict entries hold.
    private func removedSlots(_ doc: SyncJSON) -> [(scope: String, key: String)] {
        conflictEntries(doc).compactMap { e -> (scope: String, key: String)? in
            guard let o = e.objectValue, o["reason"]?.stringValue == "removal",
                  let s = o["scope"]?.stringValue, let k = o["key"]?.stringValue else { return nil }
            return (scope: s, key: k)
        }
    }

    private func chapterIds(_ doc: SyncJSON) -> [String] {
        (doc.objectValue?["playlists"]?.arrayValue?.first?.objectValue?["sequences"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["nodeId"]?.stringValue }
    }

    private func chapterSongs(_ doc: SyncJSON, _ chapter: String) -> Set<String> {
        let seqs = doc.objectValue?["playlists"]?.arrayValue?.first?.objectValue?["sequences"]?.arrayValue ?? []
        guard let ch = seqs.first(where: { $0.objectValue?["nodeId"]?.stringValue == chapter }) else { return [] }
        return Set((ch.objectValue?["children"]?.arrayValue ?? []).compactMap { $0.objectValue?["songId"]?.stringValue })
    }

    /// Chapter B is deleted on this device (it saw s2 only); a stale device added s3 to B. s3 moves to the end of the previous
    /// chapter A, s2 is removed, and the stale chapter copy goes to conflicts.
    func testChapterDeleteKeepsAnUnseenMemberInThePreviousChapter() {
        let local = chapterDoc([(id: "a", songs: ["s1"])], records: [
            "playlists/P/sequences": ["nodeId:b#0": .object(["rev": .number(1), "present": .bool(false), "at": .number(nowMs),
                                                           "seenMembers": .array([.string("songId:s2#0")])])],
            "playlists/P/sequences/nodeId:b#0/children":
                ["songId:s2#0": .object(["rev": .number(1), "present": .bool(false), "at": .number(nowMs)])],
        ])
        let cloud = chapterDoc([(id: "a", songs: ["s1"]), (id: "b", songs: ["s2", "s3"])])
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        XCTAssertEqual(chapterIds(merged), ["a"], "the deleted chapter is gone")
        XCTAssertEqual(chapterSongs(merged, "a"), ["s1", "s3"], "the unseen member moves to the end of the previous chapter")
        XCTAssertGreaterThanOrEqual(merged.objectValue?["conflicts"]?.arrayValue?.count ?? 0, 1,
                                    "the stale chapter copy goes to conflicts")
    }

    /// Deleting a chapter writes its removal with the members the deleter saw, and a removal record for each of them.
    func testRemovingAChapterWritesItsRemovalAndMemberRecords() throws {
        let store = makeStore()
        let pid = store.createPlaylist("P", songIds: ["s1"]).id
        store.addSequence("B", toPlaylist: pid)
        let bId = try XCTUnwrap(store.playlist(pid)?.sequences.last?.nodeId)
        store.addSong("s2", toPlaylist: pid, sequenceId: bId)
        store.removeSequence(bId, fromPlaylist: pid)
        store.flushDocumentNow()
        let doc = try CollectionsCodec.decode(Data(contentsOf: store.syncFileURL))
        let chapter = try XCTUnwrap(doc.memberRecords?["playlists/\(pid)/sequences"]?["nodeId:\(bId)#0"])
        XCTAssertFalse(chapter.present)
        XCTAssertEqual(chapter.seenMembers, ["songId:s2#0"])
        XCTAssertEqual(doc.memberRecords?["playlists/\(pid)/sequences/nodeId:\(bId)#0/children"]?["songId:s2#0"]?.present, false)
    }

    // MARK: Removal conflicts: small, deterministic, pruned

    /// A removal that beats a restore keeps only the member it took away, not the whole playlist.
    func testRemovalConflictIsOnlyTheLostMember() {
        let now = Date().timeIntervalSince1970 * 1000
        let local = conflictDoc(songs: ["s1"], present: true, rev: 2, restoredAt: now)
        let cloud = conflictDoc(songs: [], present: true, rev: 2, restoredAt: now, removed: ["s1"])
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        let entries = conflictEntries(merged)
        XCTAssertEqual(entries.count, 1)
        XCTAssertNil(entries.first?.objectValue?["payload"]?.objectValue?["sequences"], "the whole playlist is not stored")
        XCTAssertEqual(removedSlots(merged).map { $0.key }, ["songId:s1#0"], "only the lost member is stored")
    }

    /// The same removal pulled on two devices is one entry: no device name or time is in its key.
    func testSameRemovalPulledOnTwoDevicesIsOneEntry() {
        let now = Date().timeIntervalSince1970 * 1000
        let local = conflictDoc(songs: ["s1"], present: true, rev: 2, restoredAt: now)
        let cloud = conflictDoc(songs: [], present: true, rev: 2, restoredAt: now, removed: ["s1"])
        let otherDevice = CollectionsSyncMerge.Context(localDevice: "this", cloudDevice: "third", localModifiedAtMs: 1,
                                                       cloudModifiedAtMs: 1, nowMs: now)
        let a = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        let b = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: otherDevice).document
        let both = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: a, cloud: b, context: racingContext).document
        XCTAssertEqual(conflictEntries(both).count, 1)
    }

    /// An entry whose removal is older than the retention window is pruned; a fresh one is kept (the control).
    func testRemovalConflictIsPrunedAfter180Days() {
        let now = Date().timeIntervalSince1970 * 1000
        func entry(at: Double) -> SyncJSON {
            .object(["kind": .string("playlists"), "id": .string("P"), "at": .number(at),
                     "reason": .string("removal"), "rev": .number(1),
                     "scope": .string("playlists/P/sequences/nodeId:c1#0/children"),
                     "key": .string("songId:s1#0"), "after": .null])
        }
        func doc(_ e: SyncJSON) -> SyncJSON {
            guard case .object(var o) = conflictDoc(songs: [], present: true, rev: 2, restoredAt: nil) else { return .null }
            o["conflicts"] = .array([e])
            return .object(o)
        }
        let old = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: doc(entry(at: now - 181 * 24 * 3600 * 1000)), cloud: nil,
                                             context: racingContext).document
        XCTAssertEqual(conflictEntries(old).count, 0, "older than 180 days is pruned")
        let fresh = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: doc(entry(at: now - 24 * 3600 * 1000)), cloud: nil,
                                               context: racingContext).document
        XCTAssertEqual(conflictEntries(fresh).count, 1, "a fresh entry is kept")
    }

    /// A member the merged playlist holds again drops its entry.
    func testReAddedMemberDropsItsConflict() {
        let now = Date().timeIntervalSince1970 * 1000
        let entry: SyncJSON = .object(["kind": .string("playlists"), "id": .string("P"), "at": .number(now),
                                       "reason": .string("removal"), "rev": .number(1),
                                       "scope": .string("playlists/P/sequences/nodeId:c1#0/children"),
                                       "key": .string("songId:s1#0"), "after": .null])
        guard case .object(var o) = conflictDoc(songs: ["s1"], present: true, rev: 2, restoredAt: nil) else { return XCTFail("shape") }
        o["conflicts"] = .array([entry])
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: .object(o), cloud: nil, context: racingContext).document
        XCTAssertEqual(conflictEntries(merged).count, 0, "the member is present again, so its entry goes")
    }

    /// A song held in two chapters, removed from one: the removed occurrence is the conflict.
    func testRemovalFromOneChapterOfASongHeldInTwoIsAConflict() {
        let now = Date().timeIntervalSince1970 * 1000
        let local = chapterDoc([(id: "a", songs: ["s1"]), (id: "b", songs: ["s1"])], restoredAt: now)
        let cloud = chapterDoc([(id: "a", songs: ["s1"]), (id: "b", songs: [])], records: [
            "playlists/P/sequences/nodeId:b#0/children": ["songId:s1#0": removalRecord()],
        ], restoredAt: now)
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        XCTAssertTrue(removedSlots(merged).contains { $0.scope.contains("nodeId:b#0") }, "chapter b's occurrence is recoverable")
    }

    /// A removed note (a text node, keyed by its nodeId) is a conflict too.
    func testRemovedNoteIsAConflict() {
        let now = Date().timeIntervalSince1970 * 1000
        let note: SyncJSON = .object(["nodeId": .string("note1"), "kind": .string("text"), "text": .string("hi")])
        let local = chapterDocNodes([(id: "a", children: [note])], restoredAt: now)
        let cloud = chapterDocNodes([(id: "a", children: [])], records: [
            "playlists/P/sequences/nodeId:a#0/children": ["nodeId:note1#0": removalRecord()],
        ], restoredAt: now)
        let merged = CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: local, cloud: cloud, context: racingContext).document
        XCTAssertTrue(removedSlots(merged).contains { $0.key == "nodeId:note1#0" }, "the removed note is recoverable")
    }

    /// The whole real pass (computeMerge: parse of the three copies, merge, typed-model check, output bytes) at 160 playlists x
    /// 200 songs with the applied set present. The shipped target is about 0.5 s in an optimized build, off the main actor
    /// (measured 0.50 s; see the design doc). Unit tests run unoptimized, so the bound here is a guard, not that target: the
    /// JSONEncoder/JSONDecoder path this replaced took 6.4 s in this test. The parts are printed by name. The applied-set
    /// assertion reads computeMerge's own output; the count and typed-model assertions check the part-by-part merge, which runs
    /// the same calls.
    func testMergePassOf160PlaylistsBy200SongsStaysFast() {
        func song(_ i: Int, _ j: Int) -> SyncJSON {
            .object(["kind": .string("song"), "nodeId": .string("n-\(i)-\(j)"), "songId": .string("s\(i)-\(j)")])
        }
        let playlists: [SyncJSON] = (0..<160).map { i in
            .object(["id": .string("P\(i)"), "name": .string("P\(i)"), "createdAt": .number(1), "updatedAt": .number(1),
                     "sequences": .array([.object(["nodeId": .string("c1"), "kind": .string("sequence"),
                                                   "children": .array((0..<200).map { song(i, $0) })])])])
        }
        let doc: SyncJSON = .object(["syncFormat": .number(2), "playlists": .array(playlists), "memberRecords": .object([:])])
        var local = doc
        if case .object(var o) = doc {
            // One local change per playlist, so the merge does real work on every list.
            o["playlists"] = .array((0..<160).map { i in
                .object(["id": .string("P\(i)"), "name": .string("Renamed \(i)"), "createdAt": .number(1), "updatedAt": .number(2),
                         "sequences": .array([.object(["nodeId": .string("c1"), "kind": .string("sequence"),
                                                       "children": .array((0..<200).map { song(i, $0) })])])])
            })
            local = .object(o)
        }
        // A real pass, as CloudSyncService.computeMerge runs it through the collections seam: parse of the three copies, the merge,
        // the typed-model check, and the output bytes. This device's applied set is present in its local copy, as it is in the app.
        let withSet = localWithApplied(local, applied: doc, device: "timing")
        let baseBytes = doc.canonicalData, cloudBytes = doc.canonicalData, localBytes = withSet.canonicalData
        let seam = CloudSyncService.MergeSeam(
            baseURL: FileManager.default.temporaryDirectory.appendingPathComponent("timing-unused.sync-base"),
            applyMerged: { _ in true },
            normalize: { CollectionsSyncMerge.normalized($0) },
            losesData: { CollectionsSyncMerge.typedRoundTripLoses($0) },
            outgoing: { CollectionsSyncMerge.outgoing($0) },
            comparable: { CollectionsSyncMerge.comparable($0, nowMs: $1) })
        let context = CollectionsSyncMerge.Context(localDevice: "timing", cloudDevice: "other", localModifiedAtMs: 2,
                                                   cloudModifiedAtMs: 1, nowMs: nowMs, deviceId: "timing")

        // Each part of the pass, timed on its own (the same calls computeMerge makes), so a slow part shows by name.
        var mark = Date()
        func lap() -> Double { let ms = Date().timeIntervalSince(mark) * 1000; mark = Date(); return ms }
        let baseJSON = seam.normalize(baseBytes)?.json
        let cloudJSON = seam.normalize(cloudBytes)?.json
        let localJSON = seam.normalize(localBytes)?.json
        let parseMs = lap()
        let merged = CollectionsSyncMerge.merge(base: baseJSON, local: localJSON ?? .null, cloud: cloudJSON, context: context).document
        let mergeMs = lap()
        let loses = seam.losesData(merged)
        let roundTripMs = lap()
        let outgoing = seam.outgoing(merged)
        _ = merged.canonicalData
        _ = outgoing.canonicalData
        _ = seam.comparable(outgoing, context.nowMs).canonicalData
        let bytesMs = lap()
        print("PASS_PARTS_MS parse \(Int(parseMs)) merge \(Int(mergeMs)) typedRoundTrip \(Int(roundTripMs)) outputBytes \(Int(bytesMs))")

        // The whole pass, from bytes, through the seam's computeMerge.
        let start = Date()
        let attempt = CloudSyncService.computeMerge(seam: seam, base: baseBytes, local: localBytes, cloud: cloudBytes, context: context)
        let elapsed = Date().timeIntervalSince(start)
        print("PASS_TOTAL_MS \(Int(elapsed * 1000)) at 160 x 200 with the applied set")
        guard case .merged(let outcome) = attempt else { return XCTFail("the pass deferred") }
        XCTAssertFalse(loses, "the typed model keeps the merged copy")
        XCTAssertEqual(merged.objectValue?["playlists"]?.arrayValue?.count, 160, "every playlist is merged")
        XCTAssertNotNil(try? SyncJSON.parse(outcome.mergedBytes).objectValue?[CollectionsSyncMerge.appliedMembersKey],
                        "the local copy keeps this device's applied set")
        XCTAssertLessThan(elapsed, 3, "the whole pass takes \(Int(elapsed * 1000)) ms at 160 x 200 (parts printed above)")
    }

    /// The number of member and kind records in a document's memberRecords (each is an object with a rev and a present flag).
    private func recordCount(_ doc: SyncJSON) -> Int {
        func count(_ value: SyncJSON) -> Int {
            guard let object = value.objectValue else { return 0 }
            if object["rev"] != nil && object["present"] != nil { return 1 }
            return object.values.reduce(0) { $0 + count($1) }
        }
        return count(doc.objectValue?["memberRecords"] ?? .null)
    }

    /// Bytes added by pulling `removals` removals into a device that restored the whole 160 x 200 library, and the member-record
    /// counts before the pull and added by it (a per-member regression shows as a count, not just as bytes).
    private func removalGrowth(removals: Int) throws -> (growth: Int, recordsBefore: Int, recordsAdded: Int, conflicts: Int) {
        let store = makeStore(named: "removals-\(removals).json")
        var ids: [String] = []
        for i in 0..<160 {
            ids.append(store.createPlaylist("P\(i)", songIds: (0..<200).map { "s\(i)-\($0)" }).id)
        }
        store.flushDocumentNow()
        let backup = try Data(contentsOf: store.syncFileURL)
        let cloud0 = try syncPass(store, cloud: nil, base: nil)
        for id in ids { store.deletePlaylist(id) }
        let cloud1 = try syncPass(store, cloud: cloud0, base: cloud0)
        store.applyCloudDocument(cloud1.canonicalData)
        try store.importCollection(data: backup)
        let cloud2 = try syncPass(store, cloud: cloud1, base: cloud1)
        store.applyCloudDocument(cloud2.canonicalData)

        // Another device removes `removals` songs (one per list, round the playlists) and syncs.
        let other = makeStore(named: "other-\(removals).json")
        other.applyCloudDocument(cloud2.canonicalData)
        for i in 0..<removals { other.removeSong("s\(i % 160)-\(i / 160)", fromPlaylist: ids[i % 160]) }
        let cloudOther = try syncPass(other, cloud: cloud2, base: cloud2)
        other.applyCloudDocument(cloudOther.canonicalData)

        // This device pulls those removals.
        store.flushDocumentNow()
        let before = try Data(contentsOf: store.syncFileURL).count
        let recordsBefore = recordCount(try SyncJSON.parse(Data(contentsOf: store.syncFileURL)))
        let pulled = try syncPass(store, cloud: cloudOther, base: cloud2)
        store.applyCloudDocument(pulled.canonicalData)
        store.flushDocumentNow()
        let after = try Data(contentsOf: store.syncFileURL).count
        let recordsAdded = recordCount(try SyncJSON.parse(Data(contentsOf: store.syncFileURL))) - recordsBefore
        // Each removal from a playlist restored just now is one removal conflict entry (its own scope and key).
        return (growth: after - before, recordsBefore: recordsBefore, recordsAdded: recordsAdded,
                conflicts: removedSlots(pulled).count)
    }

    /// Removals pulled into a restored library cost at most 400 bytes each (200 removals: 80,000 bytes). The cost follows the
    /// removals, not the library: 400 removals must not cost more per removal than 200 do (within 5%). They cost less: both pulls
    /// touch the same 160 playlists, and each playlist's own record scope is written once.
    func testRemovalsWriteAtMost400BytesEachAndNeverCostMoreAtScale() throws {
        let two = try removalGrowth(removals: 200)
        let four = try removalGrowth(removals: 400)
        XCTAssertEqual(two.recordsBefore, 160, "before the pull: one kind record per restored playlist")
        XCTAssertEqual(two.recordsAdded, 200, "the pull adds exactly one record per removal")
        XCTAssertEqual(two.conflicts, 200, "the pulled document holds one removal conflict entry per removal")
        XCTAssertEqual(four.recordsBefore, 160, "before the pull: one kind record per restored playlist")
        XCTAssertEqual(four.recordsAdded, 400, "the pull adds exactly one record per removal")
        XCTAssertEqual(four.conflicts, 400, "the pulled document holds one removal conflict entry per removal")
        XCTAssertLessThanOrEqual(two.growth, 200 * 400, "200 removals add \(two.growth) bytes: at most 400 per removal")
        XCTAssertLessThanOrEqual(four.growth, 400 * 400, "400 removals add \(four.growth) bytes: at most 400 per removal")
        let perTwo = Double(two.growth) / 200, perFour = Double(four.growth) / 400
        XCTAssertLessThanOrEqual(perFour, perTwo * 1.05,
                                 "per-removal cost is \(perTwo) at 200 and \(perFour) at 400")
    }

    // MARK: Joined ties, moved members, and the applied set (failing first; not type-checked, not run)

    private func jsonOf(_ text: String) throws -> SyncJSON { try SyncJSON.parse(Data(text.utf8)) }

    /// A playlist with chapter-less songs, as a merged cloud document holds it.
    private func songsDoc(_ songs: [String], records: String = "{}") throws -> SyncJSON {
        let children = songs.map { "{\"kind\":\"song\",\"nodeId\":\"n-\($0)\",\"songId\":\"\($0)\"}" }.joined(separator: ",")
        let doc = try jsonOf("{\"syncFormat\":2,\"playlists\":[{\"id\":\"P\",\"name\":\"P\",\"createdAt\":1,\"updatedAt\":1,\"sequences\":[{\"nodeId\":\"c1\",\"kind\":\"sequence\",\"children\":[\(children)]}]}],\"memberRecords\":\(records)}")
        try assertShape(doc, songs: songs)
        return doc
    }

    /// The fixture, decoded by the real typed codec, holds exactly `songs` in P's first chapter. A wrong shape fails here.
    private func assertShape(_ doc: SyncJSON, songs: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        let typed = try CollectionsCodec.decode(doc.canonicalData)
        let chapter = try XCTUnwrap(typed.playlists.first?.sequences.first, "P has a chapter", file: file, line: line)
        XCTAssertEqual(chapter.children?.compactMap(\.songId), songs, "the fixture's songs", file: file, line: line)
    }

    /// The children of P's first chapter, as JSON (a shape the typed codec may not read, such as an unknown node kind).
    private func firstChapterChildren(_ doc: SyncJSON) -> [SyncJSON] {
        doc.objectValue?["playlists"]?.arrayValue?.first?.objectValue?["sequences"]?.arrayValue?.first?
            .objectValue?["children"]?.arrayValue ?? []
    }

    /// A playlist with chapters (sequences), each holding songs.
    private func chaptersDoc(_ chapters: [(id: String, songs: [String])], records: String = "{}") throws -> SyncJSON {
        let seqs = chapters.map { ch -> String in
            let kids = ch.songs.map { "{\"kind\":\"song\",\"nodeId\":\"n-\($0)\",\"songId\":\"\($0)\"}" }.joined(separator: ",")
            return "{\"nodeId\":\"\(ch.id)\",\"kind\":\"sequence\",\"children\":[\(kids)]}"
        }.joined(separator: ",")
        return try jsonOf("{\"syncFormat\":2,\"playlists\":[{\"id\":\"P\",\"name\":\"P\",\"createdAt\":1,\"updatedAt\":1,\"sequences\":[\(seqs)]}],\"memberRecords\":\(records)}")
    }

    /// A local copy whose applied set is the one `applied` gives on `device` (the state this device last applied).
    private func localWithApplied(_ local: SyncJSON, applied: SyncJSON, device: String) -> SyncJSON {
        guard case .object(var o) = local else { return local }
        o[CollectionsSyncMerge.appliedMembersKey] = CollectionsSyncMerge.appliedObject(of: applied, device: device)
        return .object(o)
    }

    private func mergeAs(_ device: String, base: SyncJSON?, local: SyncJSON, cloud: SyncJSON?) -> CollectionsSyncMerge.Output {
        let ctx = CollectionsSyncMerge.Context(localDevice: device, cloudDevice: "cloud", localModifiedAtMs: 1,
                                               cloudModifiedAtMs: 1, nowMs: Date().timeIntervalSince1970 * 1000,
                                               deviceId: device)
        return CollectionsSyncMerge.merge(base: base, local: local, cloud: cloud, context: ctx)
    }

    /// The collections seam as PocketDJApp registers it.
    private func collectionsSeam(_ store: CollectionsStore) -> CloudSyncService.MergeSeam {
        CloudSyncService.MergeSeam(
            baseURL: store.syncBaseURL,
            prepareLocal: { store.flushDocumentNow() },
            applyMerged: { store.applyCloudDocument($0) },
            version: { store.saveVersion },
            normalize: { CollectionsSyncMerge.normalized($0) },
            losesData: { CollectionsSyncMerge.typedRoundTripLoses($0) },
            outgoing: { CollectionsSyncMerge.outgoing($0) },
            comparable: { CollectionsSyncMerge.comparable($0, nowMs: $1) })
    }

    /// One pass of one device through CloudSyncService.computeMerge with the real seam, as the app runs it. Nil when the pass
    /// defers. Otherwise the merge is applied to the store, and base and cloud move to what was pushed.
    private func runPass(_ store: CollectionsStore, device: String, base: inout SyncJSON?, cloud: inout SyncJSON?)
        throws -> CloudSyncService.MergeOutcome? {
        let seam = collectionsSeam(store)
        _ = seam.prepareLocal?()
        let local = try Data(contentsOf: store.syncFileURL)
        let ctx = CollectionsSyncMerge.Context(localDevice: device, cloudDevice: "cloud", localModifiedAtMs: 1,
                                               cloudModifiedAtMs: 1, nowMs: nowMs, deviceId: device)
        guard case .merged(let out) = CloudSyncService.computeMerge(seam: seam, base: base?.canonicalData, local: local,
                                                                    cloud: cloud?.canonicalData, context: ctx) else { return nil }
        if out.localChanged { XCTAssertTrue(seam.applyMerged(out.mergedBytes)) }
        let pushed = try SyncJSON.parse(out.pushBytes)
        base = pushed
        if out.differsFromCloud { cloud = pushed }
        return out
    }

    /// As runPass, but a deferred pass fails the test and reports no push.
    private func devicePass(_ store: CollectionsStore, device: String, base: inout SyncJSON?, cloud: inout SyncJSON?) throws -> Bool {
        guard let out = try runPass(store, device: device, base: &base, cloud: &cloud) else {
            XCTFail("the pass deferred")
            return false
        }
        return out.differsFromCloud
    }

    /// Tied records (same revision, same presence) join the same way whichever is read first.
    func testTiedRecordsJoinTheSameInEitherOrder() throws {
        let a = try jsonOf(#"{"playlists":{"p1":{"rev":2,"present":false,"at":100,"seenMembers":["x"]}}}"#)
        let b = try jsonOf(#"{"playlists":{"p1":{"rev":2,"present":false,"at":200,"seenMembers":["y"],"unfinished":true}}}"#)
        let ab = CollectionsSyncMerge.MemberLedger(nowMs: 300)
        ab.absorb(a); ab.absorb(b)
        let ba = CollectionsSyncMerge.MemberLedger(nowMs: 300)
        ba.absorb(b); ba.absorb(a)
        XCTAssertEqual(ab.json(), ba.json(), "the same bytes whichever record is read first")
        XCTAssertEqual(ab.record("playlists", "p1")?.at, 200)
        XCTAssertEqual(Set(ab.record("playlists", "p1")?.seen ?? []), ["x", "y"], "the seen sets are joined")
        XCTAssertEqual(ab.record("playlists", "p1")?.unfinished, false, "unfinished only when both sides are")
    }

    /// A present record beats a removal at the same revision, whichever is read first.
    func testPresentBeatsRemovedAtTheSameRevisionInEitherOrder() throws {
        let gone = try jsonOf(#"{"playlists":{"p1":{"rev":4,"present":false,"at":100}}}"#)
        let back = try jsonOf(#"{"playlists":{"p1":{"rev":4,"present":true,"at":50}}}"#)
        let ab = CollectionsSyncMerge.MemberLedger(nowMs: 300)
        ab.absorb(gone); ab.absorb(back)
        let ba = CollectionsSyncMerge.MemberLedger(nowMs: 300)
        ba.absorb(back); ba.absorb(gone)
        XCTAssertEqual(ab.json(), ba.json())
        XCTAssertFalse(ab.isRemoved("playlists", "p1"))
    }

    /// Two devices delete the same playlist and sync alternately: once both hold the same record, nothing is pushed again.
    func testTwoDevicesDeletingTheSamePlaylistStopUploading() throws {
        let x = makeStore(named: "x.json"), y = makeStore(named: "y.json")
        _ = x.createPlaylist("Shared", songIds: ["s1", "s2"])
        x.flushDocumentNow()
        let seed = try SyncJSON.parse(Data(contentsOf: x.syncFileURL))
        XCTAssertTrue(y.applyCloudDocument(seed.canonicalData))
        let pid = try XCTUnwrap(playlistIds(seed).first)
        x.deletePlaylist(pid)
        y.deletePlaylist(pid)
        var base: SyncJSON? = seed, cloud: SyncJSON? = seed
        var pushed: [Bool] = []
        for (store, device) in [(x, "x"), (y, "y"), (x, "x"), (y, "y")] {
            pushed.append(try devicePass(store, device: device, base: &base, cloud: &cloud))
        }
        XCTAssertFalse(pushed[2], "the third pass pushes nothing: \(pushed)")
        XCTAssertFalse(pushed[3], "the fourth pass pushes nothing: \(pushed)")
        XCTAssertFalse(playlistIds(try XCTUnwrap(cloud)).contains(pid))
    }

    /// Y deletes chapter B without having seen X move song s3 from chapter A into B. The song must stay in the playlist
    /// through every later sync, including a sync on X, which still holds the old removal of s3 from A.
    func testMemberMovedIntoADeletedChapterSurvivesLaterSyncs() throws {
        let doc0 = try chaptersDoc([(id: "A", songs: ["s3"]), (id: "B", songs: ["s9"])])
        // X moves s3 from A to B.
        let xLocal = localWithApplied(try chaptersDoc([(id: "A", songs: []), (id: "B", songs: ["s9", "s3"])]),
                                      applied: doc0, device: "x")
        let doc1 = mergeAs("x", base: doc0, local: xLocal, cloud: doc0).document
        // Y deletes B (its record holds the one member it saw, s9) and never saw the move.
        let stampNow = Int(Date().timeIntervalSince1970 * 1000)   // recent: records older than the retention are pruned at merge
        let yRecords = #"{"playlists/P/sequences":{"nodeId:B#0":{"rev":1,"present":false,"at":\#(stampNow),"seenMembers":["songId:s9#0"]}}}"#
        let yLocal = localWithApplied(try chaptersDoc([(id: "A", songs: ["s3"])], records: yRecords),
                                      applied: doc0, device: "y")
        let doc2 = mergeAs("y", base: doc0, local: yLocal, cloud: doc1).document
        XCTAssertEqual(songIdsIn(doc2, chapter: "A"), ["s3"], "the song survives the delete of its new chapter")
        // Round 3: X pulls doc2 and syncs again.
        let xLocal3 = localWithApplied(doc1, applied: doc1, device: "x")
        let doc3 = mergeAs("x", base: doc1, local: xLocal3, cloud: doc2).document
        XCTAssertEqual(songIdsIn(doc3, chapter: "A"), ["s3"], "still in chapter A after X's next sync")
        // Round 4: Y syncs the result again.
        let doc4 = mergeAs("y", base: doc2, local: localWithApplied(doc2, applied: doc2, device: "y"), cloud: doc3).document
        XCTAssertEqual(songIdsIn(doc4, chapter: "A"), ["s3"], "and after Y's sync too")
    }

    private func songIdsIn(_ doc: SyncJSON, chapter: String) -> [String] {
        let seqs = doc.objectValue?["playlists"]?.arrayValue?.first?.objectValue?["sequences"]?.arrayValue ?? []
        let ch = seqs.first { $0.objectValue?["nodeId"]?.stringValue == chapter }
        return (ch?.objectValue?["children"]?.arrayValue ?? []).compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    // MARK: The applied set (decision c)

    /// Killed after a pull was applied and before anything was pushed: the pulled songs are not seen as removed.
    func testKilledAfterApplyingAPullDerivesNoRemovalForPulledItems() throws {
        let base = try songsDoc(["s1"])
        let cloud = try songsDoc(["s1", "s2"])
        let pulled = mergeAs("x", base: base, local: localWithApplied(base, applied: base, device: "x"), cloud: cloud).document
        // Applied to the file, then killed: the base is still the old copy.
        let relaunched = mergeAs("x", base: base, local: pulled, cloud: cloud).document
        let songs = playlistSongs(relaunched)
        XCTAssertEqual(songs, ["s1", "s2"], "nothing pulled is seen as removed after a relaunch")
        XCTAssertNil(relaunched.objectValue?[CollectionsSyncMerge.memberRecordsKey]?.objectValue?["playlists/P/sequences/nodeId:c1#0/children"],
                     "no removal record is written for a pulled song")
    }

    /// A hand-written fixture as a real device would have uploaded it: one pass of the real merge, so the cloud copy carries
    /// every key the merge always writes (empty lists, schemaVersion, the writer marker) and none it never writes.
    private func asUploaded(_ doc: SyncJSON, context: CollectionsSyncMerge.Context) -> SyncJSON {
        CollectionsSyncMerge.outgoing(CollectionsSyncMerge.merge(base: nil, local: doc, cloud: nil, context: context).document)
    }

    /// The first path (in key order) where two documents differ, or nil when they are the same bytes.
    private func firstDifference(_ a: SyncJSON, _ b: SyncJSON, path: String = "$") -> String? {
        if a.canonicalData == b.canonicalData { return nil }
        if let oa = a.objectValue, let ob = b.objectValue {
            for k in Set(oa.keys).union(ob.keys).sorted() {
                guard let x = oa[k], let y = ob[k] else { return "\(path).\(k) (on one side only)" }
                if let d = firstDifference(x, y, path: "\(path).\(k)") { return d }
            }
            return path
        }
        if let aa = a.arrayValue, let ab = b.arrayValue, aa.count == ab.count {
            for i in aa.indices {
                if let d = firstDifference(aa[i], ab[i], path: "\(path)[\(i)]") { return d }
            }
            return path
        }
        return path
    }

    private func playlistSongs(_ doc: SyncJSON) -> [String] {
        firstChapterChildren(doc).compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    /// A push failed after a pull was applied, then this device removed a pulled song locally: the removal is still derived,
    /// although the base (the last pushed copy) never held the song.
    func testFailedPushThenLocalRemovalStillDerivesIt() throws {
        let base = try songsDoc(["s1"])
        let cloud = try songsDoc(["s1", "s2"])                    // another device pushed s2
        let pulled = mergeAs("x", base: base, local: localWithApplied(base, applied: base, device: "x"), cloud: cloud).document
        XCTAssertEqual(playlistSongs(pulled), ["s1", "s2"])        // applied; the push that would follow fails, so base stays
        let removedHere = try songsDoc(["s1"])                    // the local edit: s2 removed here
        let next = mergeAs("x", base: base, local: localWithApplied(removedHere, applied: pulled, device: "x"), cloud: cloud).document
        XCTAssertEqual(playlistSongs(next), ["s1"], "the local removal of a pulled song wins")
        XCTAssertTrue(next.objectValue?[CollectionsSyncMerge.memberRecordsKey]?.objectValue?["playlists/P/sequences/nodeId:c1#0/children"]?.objectValue?["songId:s2#0"] != nil)
    }

    /// A copy whose applied set is tagged with another device derives no removals: a song it lacks stays.
    func testCopiedFileWithAnotherDeviceIdDerivesNothing() throws {
        let base = try songsDoc(["s1", "s2"])
        let cloud = try songsDoc(["s1", "s2"])
        let local = localWithApplied(try songsDoc(["s1"]), applied: base, device: "some-other-device")
        let out = mergeAs("x", base: base, local: local, cloud: cloud).document
        XCTAssertEqual(playlistSongs(out), ["s1", "s2"], "a foreign applied set derives no removal")
    }

    /// The first merge after the upgrade has no applied set, so it derives no removal, even against a base that held the song.
    func testFirstRunWithoutAnAppliedSetDerivesNothing() throws {
        let base = try songsDoc(["s1", "s2"])
        let local = try songsDoc(["s1"])
        let out = mergeAs("x", base: base, local: local, cloud: base).document
        XCTAssertEqual(playlistSongs(out), ["s1", "s2"])
        XCTAssertEqual(out.objectValue?[CollectionsSyncMerge.appliedMembersKey]?.objectValue?["device"]?.stringValue, "x",
                       "the merge writes its applied set for the next pass")
    }

    /// Seed 346: an old build's push dropped playlist P from the cloud copy, so this pass has no base for P. This device applied
    /// s7 under P and then removed it. The removal must still be derived (a removal record for s7), or the next pass forgets it
    /// and another device's copy brings s7 back.
    func testOneSidedCopyWithNoBaseStillDerivesItsAppliedRemovals() throws {
        let applied = try songsDoc(["s6", "s7"])
        let local = try songsDoc(["s6"])
        let out = mergeAs("x", base: nil, local: localWithApplied(local, applied: applied, device: "x"), cloud: nil)
        XCTAssertEqual(playlistSongs(out.document), ["s6"], "s7 stays removed")
        // The outgoing copy, not the whole document: the applied set lists s7 by design and would hide the difference.
        let outgoing = String(decoding: CollectionsSyncMerge.outgoing(out.document).canonicalData, as: UTF8.self)
        XCTAssertTrue(outgoing.contains("songId:s7#0"), "the removal of s7 is written down, so the next pass keeps it")
    }

    /// Seed 346, negative: no base and no applied scopes for the playlist derives nothing.
    func testOneSidedCopyWithNoBaseAndNoAppliedSetDerivesNothing() throws {
        let local = try songsDoc(["s6"])
        let out = mergeAs("x", base: nil, local: local, cloud: nil)
        XCTAssertEqual(playlistSongs(out.document), ["s6"])
        let outgoing = String(decoding: CollectionsSyncMerge.outgoing(out.document).canonicalData, as: UTF8.self)
        XCTAssertFalse(outgoing.contains("songId:s7#0"), "nothing was applied under the playlist, so nothing is derived")
    }

    /// Seed 346, negative: applied scopes with nothing removed leave the playlist unchanged.
    func testAppliedScopesWithNothingRemovedLeaveTheCopyUnchanged() throws {
        let both = try songsDoc(["s6", "s7"])
        let out = mergeAs("x", base: nil, local: localWithApplied(both, applied: both, device: "x"), cloud: nil)
        XCTAssertEqual(playlistSongs(out.document), ["s6", "s7"])
        let outgoing = String(decoding: CollectionsSyncMerge.outgoing(out.document).canonicalData, as: UTF8.self)
        XCTAssertFalse(outgoing.contains("songId:s7#0"), "no removal record for s7")
    }

    /// A delete cut off before anything is saved to the cloud (the app dies after the local delete): on relaunch the delete
    /// finishes once, the playlist stays deleted on this device, and the cloud copy does not bring it back.
    /// s3 was synced (it is in the base and in this device's applied set) and then removed locally, unsynced, before the delete.
    /// The delete records only the keys the local copy held (s1, s2), so the finish step must derive s3's removal and mark the
    /// record finished (no `unfinished`, s3 in seenMembers). Removing the `finishUnfinishedDeletes` call in merge leaves the
    /// record unfinished with no s3 removal, and this test fails.
    func testDeleteCutOffBeforeTheUploadStaysDeletedAfterRelaunch() throws {
        let store = makeStore(named: "cut-before-upload.json")
        let p = store.createPlaylist("P", songIds: ["s1", "s2", "s3"])
        store.flushDocumentNow()
        var base: SyncJSON? = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        var cloud = base
        _ = try runPass(store, device: DeviceIdentity.current, base: &base, cloud: &cloud)   // syncs s1, s2, s3
        store.removeSong("s3", fromPlaylist: p.id)                                            // unsynced removal
        store.deletePlaylist(p.id)
        store.flushDocumentNow()   // the crash comes here: no pass has run
        let relaunched = makeStore(named: "cut-before-upload.json")
        _ = try runPass(relaunched, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        XCTAssertFalse(relaunched.playlists.contains { $0.id == p.id }, "the playlist stays deleted on this device")
        let cloudHoldsP = (cloud?.objectValue?["playlists"]?.arrayValue ?? []).contains { $0.objectValue?["id"]?.stringValue == p.id }
        XCTAssertFalse(cloudHoldsP, "the cloud copy does not bring the deleted playlist back")
        let records = cloud?.objectValue?[CollectionsSyncMerge.memberRecordsKey]?.objectValue ?? [:]
        let kindRecord = records["playlists"]?.objectValue?[p.id]?.objectValue ?? [:]
        XCTAssertNil(kindRecord["unfinished"], "the delete record is finished before it is pushed")
        let seen = (kindRecord["seenMembers"]?.arrayValue ?? []).compactMap(\.stringValue)
        XCTAssertTrue(seen.contains { $0.contains("s3") }, "the finished record holds the base member s3: \(seen)")
        let removedS3 = records.values.flatMap { ($0.objectValue ?? [:]).filter { key, rec in
            key.contains("s3") && rec.objectValue?["present"] == .bool(false) } }
        XCTAssertFalse(removedS3.isEmpty, "s3's removal, which the deleter did not sync, is derived and written")
    }

    /// A delete uploaded, then cut off before this device wrote its base (the app dies after the upload): on relaunch the base
    /// is the copy from before the delete. The cloud copy is put back to the pre-delete copy before the relaunch pass, as a stale
    /// device would read it, so the cloud alone cannot keep the playlist deleted: the local tombstone and kind record must. The
    /// playlist stays deleted and the pass writes the delete back over the stale copy. (Traced by reading, not run.) Either the
    /// local tombstone or the kind delete record alone keeps the playlist deleted, so dropping one of them does not fail this
    /// test. It fails only when both are ignored, and then the stale cloud copy brings the playlist back.
    func testDeleteUploadedButBaseNotWrittenStaysDeletedAfterRelaunch() throws {
        let store = makeStore(named: "cut-after-upload.json")
        let p = store.createPlaylist("P", songIds: ["s1", "s2"])
        store.flushDocumentNow()
        let before: SyncJSON = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        var base: SyncJSON? = before
        var cloud: SyncJSON? = before
        store.deletePlaylist(p.id)
        store.flushDocumentNow()
        _ = try runPass(store, device: DeviceIdentity.current, base: &base, cloud: &cloud)   // uploaded; the base write is lost
        let relaunched = makeStore(named: "cut-after-upload.json")
        var lostBase: SyncJSON? = before   // the base from before the delete
        cloud = before                     // a stale device sees the pre-delete copy in the cloud again, as it would after a stale read
        _ = try runPass(relaunched, device: DeviceIdentity.current, base: &lostBase, cloud: &cloud)
        XCTAssertFalse(relaunched.playlists.contains { $0.id == p.id }, "the playlist stays deleted after the relaunch")
        let cloudHoldsP = (cloud?.objectValue?["playlists"]?.arrayValue ?? []).contains { $0.objectValue?["id"]?.stringValue == p.id }
        XCTAssertFalse(cloudHoldsP, "the uploaded delete is not undone by the relaunch")
    }

    /// The later of two deletions of one playlist is the one kept, whichever side holds it. A min() in mergedTombstones keeps the
    /// earlier stamp in one of the two orders, so this test fails then. (Traced by reading, not run.)
    func testLaterTombstoneWinsWhicheverSideHoldsIt() {
        let now = nowMs
        let early = now - 2 * 3600 * 1000, late = now - 3600 * 1000
        func tombstoneDoc(_ at: Double) -> SyncJSON {
            .object(["tombstones": .object(["playlists": .object(["T": .number(at)])])])
        }
        func context(_ device: String) -> CollectionsSyncMerge.Context {
            CollectionsSyncMerge.Context(localDevice: device, cloudDevice: "other", localModifiedAtMs: 1,
                                         cloudModifiedAtMs: 1, nowMs: now, deviceId: device)
        }
        func stamp(_ d: SyncJSON) -> Double? {
            d.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue?["T"]?.numberValue
        }
        let fromLocal = CollectionsSyncMerge.merge(base: nil, local: tombstoneDoc(early), cloud: tombstoneDoc(late),
                                                   context: context("A")).document
        let fromCloud = CollectionsSyncMerge.merge(base: nil, local: tombstoneDoc(late), cloud: tombstoneDoc(early),
                                                   context: context("B")).document
        XCTAssertEqual(stamp(fromLocal), late, "the later deletion wins when the earlier one is local")
        XCTAssertEqual(stamp(fromCloud), late, "the later deletion wins when the later one is local")
    }

    /// The normalized value is the value its canonical bytes parse to, and the canonical bytes are a fixed point: normalizing them again
    /// gives the same bytes and the same value. The copy covers unicode (escaped and literal), integers small and beyond 2^53, a
    /// fraction, an exponent, negative zero, nulls, empty arrays and objects, and keys this build does not know. If a number form
    /// broke this equality, the merge would work on a different value than the bytes it writes (the merge uses the parsed value).
    func testNormalizedValueIsWhatItsCanonicalBytesParseTo() throws {
        let raw = Data(#"""
        {"schemaVersion": 7, "name": "Caf\u00e9 \u2713 🎧 literal é", "int": 42, "neg": -3, "big": 9007199254740993,
         "huge": 12345678901234567890, "frac": 0.1, "exp": 1e-7, "zero": 0, "negZero": -0.0, "nothing": null,
         "emptyArr": [], "emptyObj": {}, "unknownKey": {"future": [1, "two", null, true, 2.5e10]}, "playlists": []}
        """#.utf8)
        let copy = try XCTUnwrap(CollectionsSyncMerge.normalized(raw))
        let reparsed = try SyncJSON.parse(copy.bytes)
        XCTAssertEqual(reparsed, copy.json, "the value parsed from the canonical bytes is the value the copy was normalized to")
        let again = try XCTUnwrap(CollectionsSyncMerge.normalized(copy.bytes))
        XCTAssertEqual(again.bytes, copy.bytes, "the canonical bytes are a fixed point")
        XCTAssertEqual(again.json, copy.json, "normalizing the canonical bytes gives the same value")
        XCTAssertEqual(copy.json.objectValue?["unknownKey"], .object(["future": .array([.number(1), .string("two"), .null, .bool(true), .number(2.5e10)])]),
                       "unknown keys survive normalization")
    }

    /// The hand-written reader and writer agree with the Codable ones they replaced: each reads the other's bytes to the same
    /// value, for random values that include the forms that are easy to get wrong (long fractions, huge integers, control
    /// characters, combining accents). Seeded, so a failure repeats.
    func testFastReaderAndWriterAgreeWithCodable() throws {
        struct Seeded: RandomNumberGenerator {
            var s: UInt64
            mutating func next() -> UInt64 {
                s &+= 0x9E37_79B9_7F4A_7C15
                var z = s
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        var rng = Seeded(s: 20_261_231)
        let pool = ["", "a", "/", "\\", "\"", "\n", "\u{0}", "\u{1f}", "\u{7f}", "é", "e\u{301}", "😀", "\u{2028}", "\u{fffd}", "\u{feff}", "漢"]
        func text() -> String { (0..<Int.random(in: 0...6, using: &rng)).map { _ in pool.randomElement(using: &rng)! }.joined() }
        func random(_ depth: Int) -> SyncJSON {
            switch Int.random(in: 0..<(depth > 3 ? 7 : 9), using: &rng) {
            case 0: return .null
            case 1: return .bool(Bool.random(using: &rng))
            case 2: return .number(Double(Int.random(in: -3...3, using: &rng)))
            case 3: return .number(Double(Int64.random(in: .min ... .max, using: &rng)))
            case 4:
                let d = Double(bitPattern: UInt64.random(in: .min ... .max, using: &rng))
                return .number(d.isFinite ? d : 0.1)
            case 5: return .number(Double.random(in: -1...1, using: &rng) * pow(10, Double(Int.random(in: -6...15, using: &rng))))
            case 6: return .string(text())
            case 7: return .array((0..<Int.random(in: 0...4, using: &rng)).map { _ in random(depth + 1) })
            default:
                var o: [String: SyncJSON] = [:]
                for _ in 0..<Int.random(in: 0...4, using: &rng) { o[text()] = random(depth + 1) }
                return .object(o)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for i in 0..<20_000 {
            let value = random(0)
            let new = value.canonicalData, old = try encoder.encode(value)
            guard try SyncJSON.parse(new) == value, try SyncJSON.parse(old) == value,
                  try JSONDecoder().decode(SyncJSON.self, from: new) == value,
                  try SyncJSON.parse(new).canonicalData == new else {
                return XCTFail("sample \(i) differs: \(String(decoding: old, as: UTF8.self).prefix(300))")
            }
        }
        for junk in ["", "{", "{\"a\":}", "nul", "[1] x"] {
            XCTAssertThrowsError(try SyncJSON.parse(Data(junk.utf8)), "refused: \(junk)")
        }
        let literal: SyncJSON = .object(["b": .array([.number(1), .bool(true), .null, .number(0.5)]), "a": .string("x/\"\n"), "C": .number(-2)])
        XCTAssertEqual(String(decoding: literal.canonicalData, as: UTF8.self), #"{"C":-2,"a":"x/\"\u000a","b":[1,true,null,0.5]}"#,
                       "keys are sorted and nothing is padded")
        for text in ["\u{feff}Name", "\u{feff}\u{feff}Name", "Na\u{feff}me"] {
            guard case .string(let back) = try SyncJSON.parse(SyncJSON.string(text).canonicalData) else { return XCTFail("a string") }
            XCTAssertEqual(Array(back.utf8), Array(text.utf8), "a byte-order mark in a name is kept")
        }
        XCTAssertEqual(try SyncJSON.parse(Data(#"["\ufeffName"]"#.utf8)), .array([.string("\u{feff}Name")]), "an escaped mark too")
        XCTAssertEqual(SyncJSON.array([.number(.nan)]).canonicalData, Data(), "a number JSON cannot hold gives no bytes")
    }

    /// Two spellings of one accented key in one object (hand-made input; our writers cannot produce it) are read, not a crash.
    func testParseSurvivesTwoSpellingsOfOneKey() throws {
        let parsed = try SyncJSON.parse(Data(#"{"\u00e9":1,"e\u0301":2}"#.utf8))
        XCTAssertEqual(parsed.objectValue?.count, 1, "Swift treats the two keys as one")
    }

    /// The Now Playing setlist is scratch: a store holding only it counts as empty, a real setlist does not.
    func testNowPlayingSetlistDoesNotCountAsCollections() {
        let store = makeStore()
        _ = store.playNowPrepared([], totalMs: 0, name: "Now Playing")
        XCTAssertTrue(store.holdsNoCollections, "only the Now Playing setlist is held")
        _ = store.createPlaylist("Real", songIds: [])
        XCTAssertFalse(store.holdsNoCollections, "a playlist is held")
    }

    /// The file-level check gives the same answer as the live one for a document holding only the Now Playing setlist.
    func testFileWithOnlyTheNowPlayingSetlistHoldsNoCollections() throws {
        let scratch = try jsonOf(#"{"syncFormat":2,"playlists":[],"setlists":[{"id":"set_now_playing","playlistId":"pls_now_playing","name":"Now","seed":"now-playing","tracks":[]}],"memberRecords":{}}"#)
        XCTAssertTrue(CollectionsSyncMerge.holdsNoCollections(scratch.canonicalData))
        let real = try jsonOf(#"{"syncFormat":2,"playlists":[],"setlists":[{"id":"S1","playlistId":"P","name":"Real","seed":"x","tracks":[]}],"memberRecords":{}}"#)
        XCTAssertFalse(CollectionsSyncMerge.holdsNoCollections(real.canonicalData))
    }

    /// A partial apply over a store holding only the Now Playing setlist goes through, and the setlist survives it.
    func testPartialApplyKeepsTheNowPlayingSetlist() throws {
        let store = makeStore()
        _ = store.playNowPrepared([], totalMs: 0, name: "Now Playing")
        let readable = try songsDoc(["s1"])
        XCTAssertTrue(store.applyPartialCloudDocument(readable.canonicalData), "a Now Playing setlist alone does not block the apply")
        XCTAssertNotNil(store.nowPlayingSetlist(), "the device's Now Playing setlist is kept through the partial apply")
    }

    /// The applied set never leaves the device: the outgoing copy has no applied set, and the cloud comparison ignores it.
    func testOutgoingPayloadNeverCarriesTheAppliedSet() throws {
        let base = try songsDoc(["s1"])
        let cloud = asUploaded(try songsDoc(["s1", "s2"]), context: racingContext)
        XCTAssertEqual(playlistSongs(cloud), ["s1", "s2"], "the cloud copy holds s1 and s2 before the merge")
        let out = mergeAs("x", base: base, local: localWithApplied(base, applied: base, device: "x"), cloud: cloud)
        XCTAssertNotNil(out.document.objectValue?[CollectionsSyncMerge.appliedMembersKey], "the local copy keeps the set")
        let outgoing = CollectionsSyncMerge.outgoing(out.document)
        XCTAssertNil(outgoing.objectValue?[CollectionsSyncMerge.appliedMembersKey], "the outgoing copy has no set")
        XCTAssertFalse(out.differsFromCloud, "the merge equals the cloud copy except for the set; first difference: \(firstDifference(out.outgoingDocument, CollectionsSyncMerge.outgoing(cloud)) ?? "none")")
    }

    /// The set changes only when a merge is applied: a local edit keeps the stored set as it was.
    func testLocalEditKeepsTheAppliedSet() throws {
        let store = makeStore()
        _ = store.createPlaylist("Before", songIds: ["s1"])
        store.flushDocumentNow()
        let doc = try SyncJSON.parse(Data(contentsOf: store.syncFileURL))
        XCTAssertTrue(store.applyCloudDocument(CollectionsSyncMerge.mergeAppliedFromBase(base: nil, local: doc, cloud: nil,
            context: CollectionsSyncMerge.Context(localDevice: "this", cloudDevice: "other", localModifiedAtMs: 1,
                                                  cloudModifiedAtMs: 1, nowMs: 1, deviceId: "this")).document.canonicalData))
        let before = try SyncJSON.parse(Data(contentsOf: store.syncFileURL)).objectValue?[CollectionsSyncMerge.appliedMembersKey]
        XCTAssertNotNil(before)
        _ = store.createPlaylist("After", songIds: ["s2"])
        store.flushDocumentNow()
        let after = try SyncJSON.parse(Data(contentsOf: store.syncFileURL)).objectValue?[CollectionsSyncMerge.appliedMembersKey]
        XCTAssertEqual(before, after, "a local edit does not change the applied set")
    }

    // MARK: - Per-member conflict entries

    /// Two devices, each holding a different half of the same removal entries, merge in either order to the same bytes, and
    /// neither then has anything more to upload.
    func testTwoDevicesPullingDifferentHalvesMergeToIdenticalBytes() {
        let now = nowMs
        let local = conflictDoc(songs: ["s1", "s2", "s3", "s4"], present: true, rev: 2, restoredAt: now)
        let cloud = conflictDoc(songs: [], present: true, rev: 2, restoredAt: now, removed: ["s1", "s2", "s3", "s4"])
        let whole = CollectionsSyncMerge.merge(base: nil, local: local, cloud: cloud, context: racingContext).document
        let all = conflictEntries(whole)
        XCTAssertEqual(all.count, 4, "one entry per lost member")
        func withEntries(_ d: SyncJSON, _ entries: [SyncJSON]) -> SyncJSON {
            guard case .object(var o) = d else { return d }
            o["conflicts"] = .array(entries)
            return .object(o)
        }
        let mine = withEntries(whole, Array(all.prefix(2)))
        let theirs = withEntries(whole, Array(all.suffix(2)))
        let ab = CollectionsSyncMerge.merge(base: nil, local: mine, cloud: theirs, context: racingContext).document
        let ba = CollectionsSyncMerge.merge(base: nil, local: theirs, cloud: mine, context: racingContext).document
        XCTAssertEqual(CollectionsSyncMerge.outgoing(ab).canonicalData, CollectionsSyncMerge.outgoing(ba).canonicalData,
                       "merged in either order: identical bytes")
        XCTAssertEqual(conflictEntries(ab).count, 4, "the halves together are all four entries")
        let settled = CollectionsSyncMerge.outgoing(ab)
        let again = CollectionsSyncMerge.merge(base: settled, local: settled, cloud: settled, context: racingContext)
        XCTAssertFalse(again.differsFromCloud, "nothing more to upload after the merge")
    }

    /// A chapter deleted on another device, against a playlist this device restored: the chapter's own entry is kept, and so is
    /// an entry for each member it held.
    func testChapterDeleteAgainstARestoreKeepsRecoveryEntries() {
        let now = nowMs
        let local = chapterDoc([(id: "a", songs: ["s1"]), (id: "b", songs: ["s2"])], restoredAt: now)
        let cloud = chapterDoc([(id: "a", songs: ["s1"])], records: [
            "playlists/P/sequences": ["nodeId:b#0": removalRecord()],
            "playlists/P/sequences/nodeId:b#0/children": ["songId:s2#0": removalRecord()],
        ], restoredAt: now)
        let merged = CollectionsSyncMerge.merge(base: nil, local: local, cloud: cloud, context: racingContext).document
        let slots = removedSlots(merged)
        XCTAssertTrue(slots.contains { $0.scope == "playlists/P/sequences" && $0.key == "nodeId:b#0" }, "the chapter's own entry")
        XCTAssertTrue(slots.contains { $0.key == "songId:s2#0" }, "an entry for the member the chapter held")
        XCTAssertEqual(chapterIds(merged), ["a"], "chapter b stays deleted")
    }

    /// Two devices an hour apart, one entry exactly at the 180-day edge: the later device prunes it, the earlier keeps it, and
    /// neither uploads for the prune alone.
    func testEntryAtTheEdgeTriggersNoUploadOnEitherDevice() {
        let stamp = 1_000_000_000_000.0
        let hour = 3600.0 * 1000
        let edge = stamp + CollectionsSyncMerge.memberRecordRetentionMs
        let entry: SyncJSON = .object(["kind": .string("playlists"), "id": .string("P"), "at": .number(stamp),
                                       "reason": .string("removal"), "rev": .number(1),
                                       "scope": .string("playlists/P/sequences/nodeId:c1#0/children"),
                                       "key": .string("songId:s1#0"), "after": .null])
        guard case .object(var o) = conflictDoc(songs: [], present: true, rev: 2, restoredAt: nil, at: stamp) else { return XCTFail("shape") }
        o["conflicts"] = .array([entry])
        // A tombstone of the same age: merge prunes it at the same edge, so it must not make B upload either.
        o["tombstones"] = .object(["playlists": .object(["T": .number(stamp)])])
        func context(_ device: String, at now: Double) -> CollectionsSyncMerge.Context {
            CollectionsSyncMerge.Context(localDevice: device, cloudDevice: "other", localModifiedAtMs: 1,
                                         cloudModifiedAtMs: 1, nowMs: now, deviceId: device)
        }
        let doc = asUploaded(.object(o), context: context("other", at: edge))
        XCTAssertEqual(conflictEntries(doc).count, 1, "the cloud copy holds the entry")
        func merge(_ device: String, at now: Double) -> CollectionsSyncMerge.Output {
            CollectionsSyncMerge.merge(base: doc, local: doc, cloud: doc, context: context(device, at: now))
        }
        let early = merge("A", at: edge)
        let late = merge("B", at: edge + hour)
        XCTAssertEqual(conflictEntries(early.document).count, 1, "exactly at the edge is still kept")
        // The tombstone and the kind record stamped at the edge are kept by the same rule: the input copy, A's merged copy and A's
        // outgoing copy all still hold both. Pruning them at the edge (a strict > in keepsStamp) fails this.
        func holdsEdgeRecords(_ d: SyncJSON) -> Bool {
            d.objectValue?["tombstones"]?.objectValue?["playlists"]?.objectValue?["T"] != nil
                && d.objectValue?[CollectionsSyncMerge.memberRecordsKey]?.objectValue?["playlists"]?.objectValue?["P"] != nil
        }
        XCTAssertTrue(holdsEdgeRecords(doc), "the input copy holds the edge tombstone and kind record")
        XCTAssertTrue(holdsEdgeRecords(early.document), "A's merged copy keeps the edge tombstone and kind record")
        XCTAssertTrue(holdsEdgeRecords(early.outgoingDocument), "A's outgoing copy keeps the edge tombstone and kind record")
        XCTAssertEqual(conflictEntries(late.document).count, 0, "an hour past the edge is pruned")
        XCTAssertFalse(early.differsFromCloud, "A uploads nothing; first difference: \(firstDifference(early.outgoingDocument, doc) ?? "none")")
        XCTAssertFalse(late.differsFromCloud, "B uploads nothing for the prune alone; first difference: \(firstDifference(late.outgoingDocument, doc) ?? "none")")
        XCTAssertNil(late.outgoingDocument.objectValue?["tombstones"], "the same-age tombstone is pruned from B's outgoing copy")

        // Counter-case: past the edge, a real edit on B does upload, and the uploaded copy holds none of the pruned records.
        // B's edit adds s9, so differsFromCloud is true whether or not the keep rule prunes: the first assertion does not depend on
        // pruning. The last three (no expired conflict, tombstone or kind record in the uploaded copy) do: they fail if merge stops
        // pruning those entries by age.
        guard case .object(var edited) = doc else { return XCTFail("shape") }
        edited["playlists"] = conflictDoc(songs: ["s9"], present: true, rev: 2, restoredAt: nil, at: stamp).objectValue?["playlists"]
        let editedB = CollectionsSyncMerge.merge(base: doc, local: .object(edited), cloud: doc, context: context("B", at: edge + hour))
        XCTAssertTrue(editedB.differsFromCloud, "B's real edit past the edge uploads")
        XCTAssertEqual(conflictEntries(editedB.outgoingDocument).count, 0, "the uploaded copy has no expired conflict entry")
        XCTAssertNil(editedB.outgoingDocument.objectValue?["tombstones"], "the uploaded copy has no expired tombstone")
        XCTAssertNil(editedB.outgoingDocument.objectValue?[CollectionsSyncMerge.memberRecordsKey]?.objectValue?["playlists"],
                     "the uploaded copy has no expired kind record")
    }

    /// The same five removals cost the same bytes in a 20-song playlist and a 200-song playlist.
    func testFiveRemovalsCostTheSameInA20SongAndA200SongPlaylist() {
        let fixedNow = nowMs.rounded(.down)   // one whole-millisecond instant for both sizes: fixed-width digits, equal bytes
        func entryBytes(_ n: Int) -> Int {
            let songs = (0..<n).map { String(format: "s%03d", $0) }
            let removed = Array(songs.prefix(5))
            let now = fixedNow
            let local = conflictDoc(songs: songs, present: true, rev: 2, restoredAt: now, at: now)
            let cloud = conflictDoc(songs: Array(songs.dropFirst(5)), present: true, rev: 2, restoredAt: now, removed: removed, at: now)
            let out = CollectionsSyncMerge.merge(base: nil, local: local, cloud: cloud, context: racingContext).document
            XCTAssertEqual(conflictEntries(out).count, 5)
            return conflictEntries(out).reduce(0) { $0 + $1.canonicalData.count }
        }
        XCTAssertEqual(entryBytes(20), entryBytes(200), "the cost follows the removals, not the playlist size")
    }

    /// The tie join is commutative, associative and idempotent over random records (the same bytes whichever order).
    func testTieJoinIsCommutativeAssociativeAndIdempotent() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ n: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(n))
        }
        func randomRecord() -> CollectionsSyncMerge.MemberLedger.Record {
            // Records are written sorted and without repeats (the join normalises them), so the generator does the same.
            let seen: [String]? = next(3) == 0 ? nil : Array(Set((0..<next(3)).map { _ in "k\(next(4))" })).sorted()
            return .init(rev: next(2), present: next(2) == 0, at: Double(next(3)), seen: seen,
                         unfinished: next(2) == 0, restoredAt: next(3) == 0 ? nil : Double(next(3)))
        }
        typealias R = CollectionsSyncMerge.MemberLedger.Record
        for _ in 0..<500 {
            let a = randomRecord(), b = randomRecord(), c = randomRecord()
            XCTAssertEqual(R.joined(a, b), R.joined(b, a), "commutative")
            XCTAssertEqual(R.joined(R.joined(a, b), c), R.joined(a, R.joined(b, c)), "associative")
            XCTAssertEqual(R.joined(a, a), a, "idempotent")
        }
    }

    /// A member a chapter delete takes is stamped by that delete, not by its own older present record: the entry is still there
    /// 30 days after the delete and gone after 180.
    func testChapterDeleteStampsTheEntryNotAnOlderRecord() {
        let now = nowMs
        let day = 24.0 * 3600 * 1000
        let oldPresent: SyncJSON = .object(["rev": .number(1), "present": .bool(true), "at": .number(now - 170 * day)])
        let seen: SyncJSON = .object(["rev": .number(2), "present": .bool(false), "at": .number(now),
                                      "seenMembers": .array([.string("songId:s2#0")])])
        let local = chapterDoc([(id: "a", songs: ["s1"]), (id: "b", songs: ["s2"])], records: [
            "playlists/P/sequences/nodeId:b#0/children": ["songId:s2#0": oldPresent],
        ], restoredAt: now - 175 * day)
        let cloud = chapterDoc([(id: "a", songs: ["s1"])], records: [
            "playlists/P/sequences": ["nodeId:b#0": seen],
        ], restoredAt: now - 175 * day)
        let merged = CollectionsSyncMerge.merge(base: nil, local: local, cloud: cloud, context: racingContext).document
        let entry = conflictEntries(merged).first { $0.objectValue?["key"]?.stringValue == "songId:s2#0" }
        XCTAssertEqual(entry?.objectValue?["at"]?.numberValue, now, "stamped by the chapter delete")
        func later(_ days: Double) -> SyncJSON {
            let ctx = CollectionsSyncMerge.Context(localDevice: "x", cloudDevice: "y", localModifiedAtMs: 1, cloudModifiedAtMs: 1,
                                                   nowMs: now + days * day)
            return CollectionsSyncMerge.merge(base: merged, local: merged, cloud: merged, context: ctx).document
        }
        XCTAssertTrue(conflictEntries(later(30)).contains { $0.objectValue?["key"]?.stringValue == "songId:s2#0" },
                      "still there 30 days after the delete")
        XCTAssertFalse(conflictEntries(later(181)).contains { $0.objectValue?["key"]?.stringValue == "songId:s2#0" },
                       "gone after 180 days")
    }

    /// A removed song that holds a performer note keeps its item in the entry; a plain song does not.
    func testRemovedSongWithANoteKeepsItsItem() {
        let now = nowMs
        let noted: SyncJSON = .object(["nodeId": .string("n-s1"), "kind": .string("song"), "songId": .string("s1"),
                                       "note": .string("cue at the drop")])
        let local = chapterDocNodes([(id: "c1", children: [noted])], restoredAt: now)
        let cloud = chapterDocNodes([(id: "c1", children: [])], records: [
            "playlists/P/sequences/nodeId:c1#0/children": ["songId:s1#0": removalRecord()],
        ], restoredAt: now)
        let merged = CollectionsSyncMerge.merge(base: nil, local: local, cloud: cloud, context: racingContext).document
        let entry = conflictEntries(merged).first { $0.objectValue?["key"]?.stringValue == "songId:s1#0" }
        XCTAssertEqual(entry?.objectValue?["item"]?.objectValue?["note"]?.stringValue, "cue at the drop",
                       "the note is recoverable")
    }

    // MARK: - Applied set built from what the file holds (through the real store)

    private func holdsNode(_ doc: SyncJSON?, _ nodeId: String) -> Bool {
        guard let doc else { return false }
        return String(decoding: doc.canonicalData, as: UTF8.self).contains("\"\(nodeId)\"")
    }

    private let playlistWithFutureNode = #"{"syncFormat":2,"playlists":[{"id":"P","name":"P","createdAt":1,"updatedAt":1,"sequences":[{"nodeId":"c1","kind":"sequence","children":[{"kind":"song","nodeId":"n-s1","songId":"s1"},{"kind":"song","nodeId":"n-s2","songId":"s2"},{"kind":"futureKind","nodeId":"fut1","payload":{"x":1}}]}]}],"memberRecords":{}}"#

    private let playlistWithSongs = #"{"syncFormat":2,"playlists":[{"id":"P","name":"P","createdAt":1,"updatedAt":1,"sequences":[{"nodeId":"c1","kind":"sequence","children":[{"kind":"song","nodeId":"n-s1","songId":"s1"},{"kind":"song","nodeId":"n-s2","songId":"s2"}]}]}],"memberRecords":{}}"#

    /// A pulled playlist holds a node this build cannot decode. The whole document defers: nothing is pushed or applied, so the
    /// node survives. The pull is applied first, so the store really holds the playlist; the applied set must not list the node
    /// (else the pass would derive it as removed, and the deferral would not happen).
    func testUnknownNodeKindDefersTheWholeDocument() throws {
        let fixtureKids = firstChapterChildren(try jsonOf(playlistWithFutureNode))
        XCTAssertEqual(fixtureKids.map { $0.objectValue?["songId"]?.stringValue ?? $0.objectValue?["kind"]?.stringValue ?? "?" },
                       ["s1", "s2", "futureKind"], "the fixture's shape: two songs, then the unknown node in the first chapter")
        let x = makeStore(named: "unknown-defer.json")
        XCTAssertTrue(x.applyCloudDocument(Data(playlistWithFutureNode.utf8)), "the pull applies")
        x.renamePlaylist("P", "Renamed")
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = try jsonOf(playlistWithFutureNode)
        let before = cloud
        let out = try runPass(x, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        XCTAssertNil(out, "a copy with a node this build cannot decode defers")
        XCTAssertEqual(cloud, before, "the cloud copy is unchanged")
        XCTAssertTrue(holdsNode(cloud, "fut1"))
    }

    /// A pulled copy of P (songs s1, s2). This device removes s1 and flushes (not pushed), then the file's applied set is stamped
    /// by `stamp`. The file no longer holds s1 but the set still does (a local edit keeps the set). The store reopens and runs
    /// a pass with no base against the cloud copy that still holds s1. Returns the cloud copy after the pass.
    private func cloudAfterRemovalThenStampAndReopen(named name: String, stamp: (inout [String: SyncJSON]) -> Void) throws -> SyncJSON? {
        let cloudDoc = try jsonOf(playlistWithSongs)
        try assertShape(cloudDoc, songs: ["s1", "s2"])
        let x = makeStore(named: name)
        XCTAssertTrue(x.applyCloudDocument(cloudDoc.canonicalData))
        x.flushDocumentNow()
        x.removeSong("s1", fromPlaylist: "P")
        x.flushDocumentNow()
        let written = try Data(contentsOf: x.syncFileURL)
        let text = String(decoding: written, as: UTF8.self)
        XCTAssertFalse(text.contains("\"s1\""), "the file no longer holds the song")
        guard case .object(var o) = try SyncJSON.parse(written),
              case .object(var applied)? = o[CollectionsSyncMerge.appliedMembersKey] else { XCTFail("no applied set in the file"); return nil }
        let heldBefore = (applied["scopes"]?.objectValue ?? [:]).values.contains { ($0.arrayValue ?? []).contains { $0.stringValue == "songId:s1#0" } }
        XCTAssertTrue(heldBefore, "the applied set still holds the removed song before it is stamped")
        stamp(&applied)
        o[CollectionsSyncMerge.appliedMembersKey] = .object(applied)
        try SyncJSON.object(o).canonicalData.write(to: x.syncFileURL)
        let y = makeStore(named: name)
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = cloudDoc
        _ = try runPass(y, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        return cloud
    }

    /// The applied set's trust rule on reopen: an older build's set (an update after an unpushed removal) keeps the removal; a
    /// newer build's set, another schema, or no build number derives nothing, so the removed song comes back from the cloud.
    func testAppliedSetTrustOnReopen() throws {
        let current = pinnedBuild
        let same = try cloudAfterRemovalThenStampAndReopen(named: "trust-same.json") { _ in }
        XCTAssertFalse(holdsNode(same, "n-s1"), "the same build's set: the unpushed removal is followed (the paired positive)")
        let older = try cloudAfterRemovalThenStampAndReopen(named: "trust-older.json") { $0["build"] = .number(Double(current - 1)) }
        XCTAssertFalse(holdsNode(older, "n-s1"), "an older build's set: the unpushed removal is followed")
        let newer = try cloudAfterRemovalThenStampAndReopen(named: "trust-newer.json") { $0["build"] = .number(Double(current + 1)) }
        XCTAssertTrue(holdsNode(newer, "n-s1"), "a newer build's set derives nothing")
        let schema = try cloudAfterRemovalThenStampAndReopen(named: "trust-schema.json") {
            $0["schema"] = .number(Double(collectionsSchemaVersion + 1))
        }
        XCTAssertTrue(holdsNode(schema, "n-s1"), "another schema derives nothing")
        let unnumbered = try cloudAfterRemovalThenStampAndReopen(named: "trust-nobuild.json") { $0["build"] = .string("not a number") }
        XCTAssertTrue(holdsNode(unnumbered, "n-s1"), "a set without a whole-number build derives nothing")
        let otherFormat = try cloudAfterRemovalThenStampAndReopen(named: "trust-format.json") {
            $0["format"] = .number(Double(appliedSetFormatVersion + 1))
        }
        XCTAssertTrue(holdsNode(otherFormat, "n-s1"), "another applied-set format derives nothing")
        let noFormat = try cloudAfterRemovalThenStampAndReopen(named: "trust-noformat.json") { $0["format"] = nil }
        XCTAssertTrue(holdsNode(noFormat, "n-s1"), "a set with no format derives nothing")
    }

    /// The reopen-then-remove order: a pulled copy of P (songs s1, s2) is flushed and its applied set stamped by `stamp`. The store
    /// then reopens, this device removes s1 after reopening, and a pass runs against the cloud copy that still holds s1, with the
    /// base the cloud copy when `withBase`, else nil. Returns the cloud copy after the pass.
    private func cloudAfterStampReopenRemove(named name: String, withBase: Bool,
                                             stamp: (inout [String: SyncJSON]) -> Void) throws -> SyncJSON? {
        let cloudDoc = try jsonOf(playlistWithSongs)
        try assertShape(cloudDoc, songs: ["s1", "s2"])
        let x = makeStore(named: name)
        XCTAssertTrue(x.applyCloudDocument(cloudDoc.canonicalData))
        x.flushDocumentNow()
        guard case .object(var o) = try SyncJSON.parse(Data(contentsOf: x.syncFileURL)),
              case .object(var applied)? = o[CollectionsSyncMerge.appliedMembersKey] else { XCTFail("no applied set in the file"); return nil }
        stamp(&applied)
        o[CollectionsSyncMerge.appliedMembersKey] = .object(applied)
        try SyncJSON.object(o).canonicalData.write(to: x.syncFileURL)
        let y = makeStore(named: name)
        y.removeSong("s1", fromPlaylist: "P")
        var base: SyncJSON? = withBase ? cloudDoc : nil
        var cloud: SyncJSON? = cloudDoc
        _ = try runPass(y, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        return cloud
    }

    /// The other order (reopen, then remove, then pass): a removal made after reopening is followed whatever the set's stamp, with
    /// no base (an untrusted set is rebuilt from the file, which still holds s1, so the removal is the device's own) and with a base.
    func testARemovalMadeAfterReopeningIsFollowedWhateverTheStamp() throws {
        let current = pinnedBuild
        let cases: [(label: String, stamp: (inout [String: SyncJSON]) -> Void)] = [
            ("same build", { _ in }),
            ("newer build", { $0["build"] = .number(Double(current + 1)) }),
            ("other schema", { $0["schema"] = .number(Double(collectionsSchemaVersion + 1)) }),
            ("no build number", { $0["build"] = .string("not a number") }),
            ("other format", { $0["format"] = .number(Double(appliedSetFormatVersion + 1)) }),
            ("no format", { $0["format"] = nil }),
        ]
        for (index, testCase) in cases.enumerated() {
            let noBaseCloud = try cloudAfterStampReopenRemove(named: "trust-reopen-\(index).json", withBase: false, stamp: testCase.stamp)
            XCTAssertFalse(holdsNode(noBaseCloud, "n-s1"), "\(testCase.label), no base: the removal made after reopening is followed")
            let withCloudBase = try cloudAfterStampReopenRemove(named: "trust-reopen-base-\(index).json", withBase: true, stamp: testCase.stamp)
            XCTAssertFalse(holdsNode(withCloudBase, "n-s1"), "\(testCase.label), with a base: the removal made after reopening is followed")
        }
    }

    /// Every member kind and scope in one fixed document, with its applied keys written out. A change to how members are keyed
    /// changes this list. If that was meant, raise appliedSetFormatVersion (CollectionsSchema.swift), so no old set is trusted.
    func testAppliedKeysOfAFixedDocumentAreWrittenOut() throws {
        let fixed = try jsonOf(#"""
        {"syncFormat":2,
         "pockets":[{"id":"K","name":"K","songIds":["s1"],"albumIds":["a1"],"childPocketIds":["k2"],"sourceSongIds":["s9"],"notes":[{"id":"pn1","text":"x"},{"text":"no id"}]}],
         "playlists":[{"id":"P","name":"P","createdAt":1,"updatedAt":1,"sourceSongIds":["s8"],"sequences":[{"nodeId":"c1","kind":"sequence","children":[
             {"kind":"song","nodeId":"n1","songId":"s2"},{"kind":"album","nodeId":"n2","albumId":"a2"},
             {"kind":"pocket","nodeId":"n3","pocketId":"k1"},{"kind":"text","nodeId":"n4","text":"hi"},
             {"kind":"song","nodeId":"n5","songId":"s2"}]}]}],
         "setlists":[{"id":"S1","playlistId":"P","seed":"x","tracks":[{"songId":"s2","mixSuggestions":[{"songId":"s3","artist":"A","name":"N"}]}]}],
         "folders":[{"id":"F1","name":"F"}],
         "memberRecords":{}}
        """#)
        let typed = try CollectionsCodec.decode(fixed.canonicalData)
        XCTAssertEqual(typed.setlists.first?.tracks.first?.mixSuggestions?.count, 1, "the fixture decodes: one mix suggestion")
        XCTAssertEqual(typed.playlists.first?.sourceSongIds, ["s8"], "the fixture decodes: the playlist's source songs")
        let set = CollectionsSyncMerge.appliedObject(of: fixed, device: "fixed")
        let actual = (set.objectValue?["scopes"]?.objectValue ?? [:]).mapValues { ($0.arrayValue ?? []).compactMap(\.stringValue) }
        let expected: [String: [String]] = [
            "pockets/K/songIds": ["s:s1#0"],
            "pockets/K/albumIds": ["s:a1#0"],
            "pockets/K/childPocketIds": ["s:k2#0"],
            "pockets/K/notes": ["id:pn1#0", "j:{\"text\":\"no id\"}#0"],
            "pockets/K/sourceSongIds": ["s:s9#0"],
            "playlists/P/sourceSongIds": ["s:s8#0"],
            "playlists/P/sequences": ["nodeId:c1#0"],
            "playlists/P/sequences/nodeId:c1#0/children": ["albumId:a2#0", "nodeId:n4#0", "pocketId:k1#0", "songId:s2#0", "songId:s2#1"],
            "setlists/S1/tracks": ["songId:s2#0"],
            "setlists/S1/tracks/songId:s2#0/mixSuggestions": ["songId:s3#0"],
        ]
        XCTAssertEqual(actual, expected,
                       "if you meant to change how members are keyed, raise the applied-set format number (appliedSetFormatVersion in CollectionsSchema.swift)")
        XCTAssertEqual(set.objectValue?["format"]?.numberValue, Double(appliedSetFormatVersion))
    }

    /// After a rebuild on load, the first save writes this build's number, so the next launch trusts the file's set.
    func testFirstSaveAfterAForeignSetWritesThisBuildsNumber() throws {
        let current = pinnedBuild
        let x = makeStore(named: "foreign-then-save.json")
        XCTAssertTrue(x.applyCloudDocument(try jsonOf(playlistWithSongs).canonicalData))
        x.flushDocumentNow()
        guard case .object(var o) = try SyncJSON.parse(Data(contentsOf: x.syncFileURL)),
              case .object(var applied)? = o[CollectionsSyncMerge.appliedMembersKey] else { return XCTFail("no applied set") }
        applied["build"] = .number(Double(current + 1))
        o[CollectionsSyncMerge.appliedMembersKey] = .object(applied)
        try SyncJSON.object(o).canonicalData.write(to: x.syncFileURL)
        let reopened = makeStore(named: "foreign-then-save.json")
        XCTAssertEqual(reopened.syncApplied?.build, current, "rebuilt as this build's set")
        reopened.flushDocumentNow()
        let written = try SyncJSON.parse(Data(contentsOf: reopened.syncFileURL))
        XCTAssertEqual(written.objectValue?[CollectionsSyncMerge.appliedMembersKey]?.objectValue?["build"]?.numberValue,
                       Double(current), "the save writes this build's number")
    }

    /// A removal this device really makes of a song it applied is followed through the real seam, on a playlist with plain songs.
    func testRemovalOfAnAppliedSongIsFollowed() throws {
        let x = makeStore(named: "unknown-remove.json")
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = try jsonOf(playlistWithSongs)
        _ = try devicePass(x, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        x.removeSong("s1", fromPlaylist: "P")
        _ = try devicePass(x, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        _ = try devicePass(x, device: DeviceIdentity.current, base: &base, cloud: &cloud)
        XCTAssertFalse(holdsNode(cloud, "n-s1"), "the song this device removed is removed in the cloud")
        XCTAssertTrue(holdsNode(cloud, "n-s2"))
    }

    // MARK: Setlist updatedAt (the stale-revert rule)

    /// A setlist edit stamps its updatedAt: a rename through the store leaves a number on the setlist in the file.
    func testRenamingASetlistStampsItsUpdatedAt() throws {
        let x = makeStore(named: "setlist-stamp.json")
        let seeded = #"{"schemaVersion":7,"pockets":[],"playlists":[{"id":"P","name":"P","sequences":[],"createdAt":1,"updatedAt":1}],"setlists":[{"id":"S1","playlistId":"P","name":"Old","seed":"x","tracks":[]}],"folders":[]}"#
        try Data(seeded.utf8).write(to: x.syncFileURL)
        let reopened = makeStore(named: "setlist-stamp.json")
        _ = reopened.renameSetlist("S1", "New")
        reopened.flushDocumentNow()
        let written = try SyncJSON.parse(Data(contentsOf: reopened.syncFileURL))
        let setlist = written.objectValue?["setlists"]?.arrayValue?.first?.objectValue
        XCTAssertEqual(setlist?["name"]?.stringValue, "New")
        XCTAssertNotNil(setlist?["updatedAt"]?.numberValue, "the rename stamps the setlist's updatedAt")
    }

    /// A device whose clock runs slow stamps its edit just past the setlist's own stamp, so its later edit is not reverted.
    func testALaterEditOnASlowClockStampsAfterTheEarlierOne() throws {
        let x = makeStore(named: "setlist-slow-clock.json")
        let earlier = Date().timeIntervalSince1970 * 1000 + 3_600_000   // an edit stamped an hour ahead, by a fast clock
        let seeded = #"{"schemaVersion":7,"pockets":[],"playlists":[{"id":"P","name":"P","sequences":[],"createdAt":1,"updatedAt":1}],"setlists":[{"id":"S1","playlistId":"P","name":"Old","seed":"x","tracks":[],"updatedAt":\#(earlier)}],"folders":[]}"#
        try Data(seeded.utf8).write(to: x.syncFileURL)
        let reopened = makeStore(named: "setlist-slow-clock.json")
        _ = reopened.renameSetlist("S1", "New")
        reopened.flushDocumentNow()
        let written = try SyncJSON.parse(Data(contentsOf: reopened.syncFileURL))
        let stamp = written.objectValue?["setlists"]?.arrayValue?.first?.objectValue?["updatedAt"]?.numberValue
        XCTAssertGreaterThan(stamp ?? 0, earlier, "the later edit stamps after the earlier one, whatever this device's clock says")
    }

    /// A copy that cannot be written is reported as not applied, so the pass says "will try again soon" and never "applied".
    func testAFailedLocalWriteIsReportedAsFailure() throws {
        let missing = dir.appendingPathComponent("no-such-folder", isDirectory: true).appendingPathComponent("collections.json")
        let x = CollectionsStore(fileURL: missing)
        let copy = try CollectionsCodec.encode(CollectionsDocument())
        XCTAssertFalse(x.applyCloudDocument(copy), "a copy the store cannot write is not reported as applied")
    }

    /// The imported-songs store reports a failed write the same way.
    func testAFailedImportedSongsWriteIsReportedAsFailure() {
        let missing = dir.appendingPathComponent("no-such-folder", isDirectory: true).appendingPathComponent("songs.json")
        let songs = ImportedSongsStore(fileURL: missing)
        XCTAssertFalse(songs.applyMergedDocument(Data("{\"songs\":[],\"albums\":[]}".utf8)),
                       "a merged copy the store cannot write is not reported as applied")
    }

    /// A device whose clock is behind the base cannot revert a newer rename of a setlist: the stale side's scalar change is
    /// ignored. Without a setlist updatedAt every side reads as 0, so the clash went to whichever copy's bytes sorted higher.
    func testAStaleSetlistRenameDoesNotRevertANewerOne() {
        func setlistDoc(_ name: String, updatedAt: Double) -> SyncJSON {
            .object(["schemaVersion": .number(7), "syncFormat": .number(2), "pockets": .array([]), "playlists": .array([]),
                     "folders": .array([]),
                     "setlists": .array([.object(["id": .string("S1"), "playlistId": .string("P"), "name": .string(name),
                                                  "seed": .string("x"), "updatedAt": .number(updatedAt), "tracks": .array([])])])])
        }
        let base = setlistDoc("Base", updatedAt: 100)
        let cloud = setlistDoc("Renamed on B", updatedAt: 300)
        let local = setlistDoc("Renamed on A with a stale clock", updatedAt: 50)
        let ctx = CollectionsSyncMerge.Context(localDevice: "A", cloudDevice: "B", localModifiedAtMs: 50,
                                               cloudModifiedAtMs: 300, nowMs: 400)
        let merged = CollectionsSyncMerge.merge(base: base, local: local, cloud: cloud, context: ctx).document
        let name = merged.objectValue?["setlists"]?.arrayValue?.first?.objectValue?["name"]?.stringValue
        XCTAssertEqual(name, "Renamed on B", "the stale device's rename does not revert the newer one")
    }

    /// A setlist written by the shipped build carries no updatedAt. Its rename, track removal and track note edit survive a
    /// merge with a stamped copy; and a shipped build that only strips the stamp does not undo a newer stamped rename.
    func testShippedSetlistEditsSurviveAStampedCopy() {
        func setlistDoc(_ name: String, updatedAt: Double?, tracks: [(id: String, note: String?)]) -> SyncJSON {
            let trackObjects: [SyncJSON] = tracks.map { t in
                var o: [String: SyncJSON] = ["songId": .string(t.id), "artist": .string("A"), "name": .string("T" + t.id)]
                if let n = t.note { o["note"] = .string(n) }
                return .object(o)
            }
            var s: [String: SyncJSON] = ["id": .string("S1"), "playlistId": .string("P"), "name": .string(name),
                                         "seed": .string("x"), "tracks": .array(trackObjects)]
            if let u = updatedAt { s["updatedAt"] = .number(u) }
            return .object(["schemaVersion": .number(7), "syncFormat": .number(2), "pockets": .array([]),
                            "playlists": .array([]), "folders": .array([]), "setlists": .array([.object(s)])])
        }
        func merged(_ local: SyncJSON, _ cloud: SyncJSON, base: SyncJSON) -> SyncJSON {
            let ctx = CollectionsSyncMerge.Context(localDevice: "A", cloudDevice: "B", localModifiedAtMs: 50,
                                                   cloudModifiedAtMs: 300, nowMs: 400)
            return CollectionsSyncMerge.merge(base: base, local: local, cloud: cloud, context: ctx).document
        }
        func setlist(_ doc: SyncJSON) -> [String: SyncJSON]? { doc.objectValue?["setlists"]?.arrayValue?.first?.objectValue }
        func trackIds(_ s: [String: SyncJSON]?) -> [String] { (s?["tracks"]?.arrayValue ?? []).compactMap { $0.objectValue?["songId"]?.stringValue } }

        let tracks: [(id: String, note: String?)] = [("t1", "keep"), ("t2", nil)]
        let base = setlistDoc("Base", updatedAt: 100, tracks: tracks)

        // The shipped build renames, removes t2 and edits t1's note, and strips updatedAt. This device has no edit.
        let shipped = setlistDoc("Shipped rename", updatedAt: nil, tracks: [("t1", "edited")])
        let kept = setlist(merged(base, shipped, base: base))
        XCTAssertEqual(kept?["name"]?.stringValue, "Shipped rename", "the shipped build's rename survives a stamped copy")
        // A missing member is not a removal by itself: with no applied set, t2 stays. A shipped build's removals are not
        // followed (by design); the rename and the note edit are the losses this rule fixes.
        XCTAssertEqual(trackIds(kept), ["t1", "t2"], "a missing track is not a removal without a record: t2 stays")
        let t1Note = (kept?["tracks"]?.arrayValue ?? []).first?.objectValue?["note"]?.stringValue
        XCTAssertEqual(t1Note, "edited", "the shipped build's track note edit survives a stamped copy")

        // The reverse: this device renamed (stamped 300); the shipped build's copy only lost the stamp, with no edit.
        let stampedRename = setlistDoc("Local rename", updatedAt: 300, tracks: tracks)
        let unedited = setlistDoc("Base", updatedAt: nil, tracks: tracks)
        let newer = setlist(merged(stampedRename, unedited, base: base))
        XCTAssertEqual(newer?["name"]?.stringValue, "Local rename", "a stamp-stripping copy with no edit does not undo the newer rename")
    }

    // MARK: Duplicates: a replaced collection reaches other devices (spec §10.3)

    private let dupSong1 = "sng_0a1b2c3d4e5f", dupSong2 = "sng_1a1b2c3d4e5f", dupSong3 = "sng_2a1b2c3d4e5f"

    /// The song ids of a playlist, in playback order.
    private func songIds(of pl: Playlist?) -> [String] {
        func walk(_ nodes: [PlaylistNode]) -> [String] {
            nodes.flatMap { n in [n.songId].compactMap { $0 } + walk(n.children ?? []) }
        }
        return walk(pl?.sequences ?? [])
    }

    /// The playlist with one song's nodes taken out, as a duplicate merge would produce it.
    private func withoutSong(_ songId: String, _ pl: Playlist) -> Playlist {
        func strip(_ nodes: [PlaylistNode]) -> [PlaylistNode] {
            nodes.compactMap { n in
                if n.songId == songId { return nil }
                var m = n
                if let c = n.children { m.children = strip(c) }
                return m
            }
        }
        var out = pl
        out.sequences = strip(pl.sequences)
        return out
    }

    /// Device Y removes a song by replacing the playlist's contents (the path a duplicate merge takes), then saves,
    /// as `resolve` does. Its removal record is at revision 1 and stamped now, inside the retention window.
    private func replaceWithoutSong(_ store: CollectionsStore, _ id: String, _ songId: String) -> Int {
        let edited = withoutSong(songId, store.playlist(id)!)
        let removed = store.replaceContents(kind: .playlist, id: id, with: VersionContent(playlist: edited), at: nowMs)
        store.save()
        return removed
    }

    /// A device with no applied set (a fresh copy of the playlist, with the song still in it) pulls the cloud copy that
    /// carries Y's removal. The removal wins: the song does not come back.
    func testFreshDeviceWithNoAppliedSetTakesAReplacedRemoval() throws {
        let x = makeStore(named: "dup-fresh-x.json")
        let pl = x.createPlaylist("Shared", songIds: [dupSong1, dupSong2])
        x.flushDocumentNow()
        let backup = try Data(contentsOf: x.syncFileURL)           // X's file before any sync: no applied set

        // Y edits: it pulls the playlist, then replaces its contents without the first song, and pushes.
        var xBase: SyncJSON? = nil, yBase: SyncJSON? = nil, cloud: SyncJSON? = nil
        let y = makeStore(named: "dup-fresh-y.json")
        _ = try devicePass(x, device: "x", base: &xBase, cloud: &cloud)   // X pushes the playlist with both songs
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &cloud)   // Y pulls it
        XCTAssertEqual(songIds(of: y.playlist(pl.id)), [dupSong1, dupSong2])
        XCTAssertEqual(replaceWithoutSong(y, pl.id, dupSong1), 1)
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &cloud)   // Y pushes the removal
        let cloudAfterRemoval = try XCTUnwrap(cloud)

        // Z is a fresh device: its file holds the playlist with both songs from the backup, and no applied set.
        let zURL = dir.appendingPathComponent("dup-fresh-z.json")
        try backup.write(to: zURL)
        let z = CollectionsStore(fileURL: zURL)
        XCTAssertEqual(songIds(of: z.playlist(pl.id)), [dupSong1, dupSong2])
        var zBase: SyncJSON? = nil
        var zCloud: SyncJSON? = cloudAfterRemoval
        _ = try devicePass(z, device: "z", base: &zBase, cloud: &zCloud)

        XCTAssertEqual(songIds(of: z.playlist(pl.id)), [dupSong2],
                       "the replaced removal reaches a device with no applied set, and the song stays out")
    }

    /// Y removes a song by replacing the contents while X adds another song to the same playlist. Both syncs merge:
    /// the removal and the addition both hold, on X and on Y.
    func testReplacedRemovalAndAConcurrentAddBothSurviveOnEitherDevice() throws {
        let x = makeStore(named: "dup-concurrent-x.json")
        let y = makeStore(named: "dup-concurrent-y.json")
        let pl = x.createPlaylist("Shared", songIds: [dupSong1, dupSong2])
        x.flushDocumentNow()

        var xBase: SyncJSON? = nil, yBase: SyncJSON? = nil, cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &xBase, cloud: &cloud)   // X pushes the shared playlist
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &cloud)   // Y pulls it

        // At the same time: Y replaces the contents without song 1; X adds song 3.
        XCTAssertEqual(replaceWithoutSong(y, pl.id, dupSong1), 1)
        x.addSong(dupSong3, toPlaylist: pl.id)
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &cloud)   // Y pushes its removal
        _ = try devicePass(x, device: "x", base: &xBase, cloud: &cloud)   // X merges the removal with its addition

        XCTAssertEqual(songIds(of: x.playlist(pl.id)), [dupSong2, dupSong3],
                       "X keeps its addition and takes the removal")

        _ = try devicePass(y, device: "y", base: &yBase, cloud: &cloud)   // Y pulls the addition
        XCTAssertEqual(songIds(of: y.playlist(pl.id)), [dupSong2, dupSong3],
                       "Y keeps its removal and takes the addition")
    }

    /// Review item 1 and required tests: device X resolves a duplicate (keep the file) with the real resolve, then syncs
    /// with base = cloud = the document from before the resolve. Device Y, holding that same pre-resolve document, pulls
    /// what X pushed. Both must end with the file's songs: the replace is not undone by the next sync.
    func testResolvedKeepFileSurvivesTheNextSyncOnBothDevices() async throws {
        let x = makeStore(named: "dupres-x.json")
        let lib = x.createPlaylist("Shared", songIds: [dupSong1, dupSong2])
        x.flushDocumentNow()
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        let pre = try XCTUnwrap(base, "the first pass pushes the pre-resolve document")
        let chapterId = x.playlist(lib.id)!.sequences[0].nodeId

        let file = Playlist(id: "pl_file", name: "Shared",
                            sequences: [PlaylistNode(nodeId: "fc", kind: .sequence, name: "Main", children: [
                                PlaylistNode(nodeId: "f1", kind: .song, songId: dupSong1),
                                PlaylistNode(nodeId: "f3", kind: .song, songId: dupSong3)])])
        var fileP = file
        fileP.importSourceId = "pls_x"
        fileP.importFingerprint = "fp"
        let libraryVersion = x.libraryVersion(kind: .playlist, id: lib.id)!
        let fileVersion = CollectionVersion(id: "file", origin: .importedFile, collectionId: nil,
                                            content: VersionContent(playlist: fileP, items: PortableItems.Payload()))
        let parsed = ParsedCollectionImport(kind: .playlist, name: "Shared", sourceId: "pls_x", fingerprint: "fp",
                                            songIds: [dupSong1, dupSong3], memberKeys: [], playlist: fileP, pocket: nil,
                                            pockets: [], items: PortableItems.Payload())
        let group = DuplicateGroup(id: "g", kind: .playlist, reason: .importConflict, survivorId: lib.id,
                                   versions: [libraryVersion, fileVersion], importedFile: parsed)
        let outcome = await x.resolve(group, .keep(version: "file"))
        guard case .done(_, _, let gone, _, _, _, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(gone, 1, "song 2 went away and nothing else")
        XCTAssertEqual(x.playlist(lib.id)?.sequences[0].nodeId, chapterId, "the survivor's chapter id is kept")

        // X syncs with the pre-resolve document as base and cloud, as the next pass would see it.
        base = pre
        cloud = pre
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        XCTAssertEqual(resolvedSongs(x.playlist(lib.id)), [dupSong1, dupSong3], "the next sync does not undo the replace")

        // Y holds the pre-resolve document and pulls the cloud copy X pushed.
        let yPre = makeStore(named: "dupres-y.json")
        try pre.canonicalData.write(to: yPre.syncFileURL, options: .atomic)
        let y = makeStore(named: "dupres-y.json")
        var yBase: SyncJSON? = pre
        var yCloud: SyncJSON? = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertEqual(resolvedSongs(y.playlist(lib.id)), [dupSong1, dupSong3], "device Y takes the replace")
    }

    /// A same-name fold reaches the other device, and the undo of it brings the second copy back on both devices.
    /// Fails without the fold's delete record (Y would keep the second copy) or without the undo's revive (X and Y
    /// would delete it again at the next pass).
    /// Two devices that store the same version (same playlist, same pockets, same stamp) keep one entry in the synced
    /// document after the merge: the entry's key and its pockets are derived the same way on both.
    func testTwoDevicesStoringTheSameVersionKeepOneEntry() throws {
        let x = makeStore(named: "ver-x.json")
        let y = makeStore(named: "ver-y.json")
        // A current stamp: version entries older than the 180-day retention are pruned by the merge (1970 would be).
        let stamp = nowMs
        let lib = x.createPlaylist("Mix", songIds: [dupSong1])
        x.flushDocumentNow()
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &base, cloud: &cloud)
        let p = try XCTUnwrap(x.playlist(lib.id))
        let child = Pocket(id: "pk_child", name: "Kid", songIds: [])
        let content = VersionContent(playlist: p, pockets: [child])
        let key = x.storeVersion(kind: .playlist, id: lib.id, content: content, resolution: "kept", at: stamp)
        _ = y.storeVersion(kind: .playlist, id: lib.id, content: content, resolution: "kept", at: stamp)
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &base, cloud: &cloud)
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        let doc = try CollectionsCodec.decode(try XCTUnwrap(cloud).canonicalData)
        let matching = (doc.conflicts ?? []).filter { CollectionsSyncMerge.conflictKey($0) == key }
        XCTAssertEqual(matching.count, 1, "one entry for the one version")
    }

    /// Item 0 (digest key): two devices store the same payload with other pockets. Neither collides locally, but the
    /// pockets digest keeps the two keys apart, so both versions survive the merge on both devices. Fails if the key
    /// ignores the pockets (the merge would keep one).
    func testSamePayloadWithOtherPocketsSurvivesTheMergeOnBothDevices() throws {
        let x = makeStore(named: "pk-x.json")
        let y = makeStore(named: "pk-y.json")
        // A current stamp: version entries older than the 180-day retention are pruned by the merge (1970 would be).
        let stamp = nowMs
        let lib = x.createPlaylist("Mix", songIds: [dupSong1])
        x.flushDocumentNow()
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &base, cloud: &cloud)
        let p = try XCTUnwrap(x.playlist(lib.id))
        let kx = x.storeVersion(kind: .playlist, id: lib.id, content: VersionContent(playlist: p, pockets: [Pocket(id: "pk_a", name: "Kid", songIds: [])]),
                                resolution: "kept", at: stamp)
        let ky = y.storeVersion(kind: .playlist, id: lib.id, content: VersionContent(playlist: p, pockets: [Pocket(id: "pk_b", name: "Kid", songIds: [])]),
                                resolution: "kept", at: stamp)
        let keyX = try XCTUnwrap(kx)
        let keyY = try XCTUnwrap(ky)
        XCTAssertNotEqual(keyX, keyY, "other pockets give other keys")
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        _ = try devicePass(y, device: "y", base: &base, cloud: &cloud)
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        let doc = try CollectionsCodec.decode(try XCTUnwrap(cloud).canonicalData)
        let keys = Set((doc.conflicts ?? []).map { CollectionsSyncMerge.conflictKey($0) })
        XCTAssertTrue(keys.contains(keyX), "device x's version is in the cloud")
        XCTAssertTrue(keys.contains(keyY), "device y's version is in the cloud")
        for store in [x, y] {
            let local = Set(store.syncConflicts.map { CollectionsSyncMerge.conflictKey($0) })
            XCTAssertTrue(local.contains(keyX) && local.contains(keyY), "both versions survive on every device")
        }
    }

    func testAFoldReachesTheOtherDeviceAndItsUndoBringsTheCopyBack() async throws {
        let x = makeStore(named: "fold-x.json")
        let a = x.createPlaylist("Shared", songIds: [dupSong1])
        let b = x.createPlaylist("Shared", songIds: [dupSong2])
        x.flushDocumentNow()
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        let pre = try XCTUnwrap(base, "the first pass pushes the pre-fold document")

        let group = DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: a.id,
                                   versions: [x.libraryVersion(kind: .playlist, id: a.id)!,
                                              x.libraryCopyVersion(kind: .playlist, id: b.id)!],
                                   importedFile: nil)
        let outcome = await x.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        base = pre
        cloud = pre
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        XCTAssertNil(x.playlist(b.id), "X keeps the fold after its own pass")

        let yPre = makeStore(named: "fold-y.json")
        try pre.canonicalData.write(to: yPre.syncFileURL, options: .atomic)
        let y = makeStore(named: "fold-y.json")
        var yBase: SyncJSON? = pre
        var yCloud: SyncJSON? = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertNil(y.playlist(b.id), "device Y follows the fold")
        XCTAssertEqual(resolvedSongs(y.playlist(a.id)), [dupSong1, dupSong2])

        // Undo on X, then both devices pass.
        XCTAssertEqual(x.undoVersion(undoKey), [])
        x.flushDocumentNow()
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        XCTAssertNotNil(x.playlist(b.id), "X keeps the restored copy after its pass")
        yCloud = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertNotNil(y.playlist(b.id), "device Y takes the undo: the second copy is back")
        XCTAssertEqual(resolvedSongs(y.playlist(b.id)), [dupSong2])
        XCTAssertEqual(resolvedSongs(y.playlist(a.id)), [dupSong1], "the survivor is back as it was on Y")
    }

    /// Fold, undo, fold again: the second fold re-saves the same stored entry at a later time, so the entry's resolvedAt
    /// follows the latest fold and another device follows it. Fails if the first save's stamp is kept (the second fold's
    /// delete would then be newer than the entry, and the other device would keep the copy).
    func testAReFoldAfterUndoIsFollowedOnAnotherDevice() async throws {
        let x = makeStore(named: "refold-x.json")
        let a = x.createPlaylist("Shared", songIds: [dupSong1])
        let b = x.createPlaylist("Shared", songIds: [dupSong2])
        x.flushDocumentNow()
        var base: SyncJSON? = nil
        var cloud: SyncJSON? = nil
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        let y = makeStore(named: "refold-y.json")
        var yBase: SyncJSON? = nil
        var yCloud: SyncJSON? = nil
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)

        func fold() async -> String {
            let group = DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: a.id,
                                       versions: [x.libraryVersion(kind: .playlist, id: a.id)!,
                                                  x.libraryCopyVersion(kind: .playlist, id: b.id)!],
                                       importedFile: nil)
            let outcome = await x.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
            guard case .done(_, _, _, _, _, _, let undo) = outcome, let key = undo else {
                XCTFail("expected done with an undo, got \(outcome)")
                return ""
            }
            return key
        }
        let firstKey = await fold()
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        yCloud = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertNil(y.playlist(b.id), "device Y follows the first fold")

        XCTAssertEqual(x.undoVersion(firstKey), [])
        x.flushDocumentNow()
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        yCloud = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertNotNil(y.playlist(b.id), "device Y takes the undo")

        Thread.sleep(forTimeInterval: 0.02)   // the second fold is stamped later than the first
        _ = await fold()
        _ = try devicePass(x, device: "x", base: &base, cloud: &cloud)
        yCloud = cloud
        _ = try devicePass(y, device: "y", base: &yBase, cloud: &yCloud)
        XCTAssertNil(y.playlist(b.id), "device Y follows the second fold")
    }

    /// The songs a playlist holds, direct song nodes only (the fixture has no pockets).
    private func resolvedSongs(_ pl: Playlist?) -> Set<String> {
        Set((pl?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId))
    }
}

extension CollectionsSyncMerge {
    /// Test seam for the merges written before the applied set. The local copy is taken to have been applied from `base`: its
    /// applied set is base's member keys, tagged with this device (nil base: no applied set, as on a first run).
    static func mergeAppliedFromBase(base: SyncJSON?, local: SyncJSON, cloud: SyncJSON?, context: Context) -> Output {
        guard let base, case .object(var o) = local, o[appliedMembersKey] == nil else {
            return merge(base: base, local: local, cloud: cloud, context: context)
        }
        o[appliedMembersKey] = appliedObject(of: base, device: context.deviceId ?? context.localDevice)
        return merge(base: base, local: .object(o), cloud: cloud, context: context)
    }
}
