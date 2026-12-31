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
}
