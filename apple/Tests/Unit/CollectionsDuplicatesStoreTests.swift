import XCTest
@testable import PocketDJ

/// The store's duplicate writes (docs/design/playlist-duplicates.md §7.3, §8). Groups are built from a parsed value,
/// so no file is read here.
final class CollectionsDuplicatesStoreTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }
    override func setUp() {
        super.setUp()
        CollectionsStore.versionActionsEnabled = true
    }

    override func tearDown() {
        CollectionsStore.versionActionsEnabled = false
        super.tearDown()
    }

    private func tempURL(_ tag: String) -> URL {
        let u = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-\(tag)-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }

    private func songId(_ n: Int) -> String { String(format: "sng_%012x", n) }

    private func songs(_ playlist: Playlist?) -> [String] {
        (playlist?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId)
    }

    /// A library playlist with songs 1 and 2, and an import group whose file has songs 1 and 3.
    private func fixture(_ tag: String) -> (CollectionsStore, Playlist, DuplicateGroup) {
        let store = CollectionsStore(fileURL: tempURL(tag))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var fileP = Playlist(id: "pl_filecopy", name: "Mix",
                             sequences: [PlaylistNode(nodeId: "fc", kind: .sequence, name: "Main",
                                                      children: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                                                 PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])])
        fileP.createdAt = 5
        let parsed = ParsedCollectionImport(kind: .playlist, name: "Mix", sourceId: "pls_x", fingerprint: "fp",
                                            songIds: [songId(1), songId(3)],
                                            memberKeys: ["song:\(songId(1))", "song:\(songId(3))"],
                                            playlist: fileP, pocket: nil, pockets: [], items: PortableItems.Payload())
        let libraryVersion = store.libraryVersion(kind: .playlist, id: library.id)!
        let fileVersion = CollectionVersion(id: "file", origin: .importedFile, collectionId: nil,
                                            content: VersionContent(playlist: fileP, items: PortableItems.Payload()))
        let group = DuplicateGroup(id: "g", kind: .playlist, reason: .importConflict, survivorId: library.id,
                                   versions: [libraryVersion, fileVersion], importedFile: parsed)
        return (store, library, group)
    }

    func testReplaceContentsWritesRemovalThenPresentOverItAndKeepsTheSurvivorIds() {
        let (store, library, _) = fixture("replace")
        let original = store.playlist(library.id)!
        let firstNodeId = original.sequences.first?.children?.first?.nodeId

        var kept = original
        kept.sequences[0].children = [original.sequences[0].children![0]]
        store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: kept), at: 1_000)

        let removal = store.syncMemberRecords.values.flatMap { $0 }
            .first { $0.key.hasPrefix("songId:\(songId(2))#") }
        XCTAssertNotNil(removal)
        XCTAssertEqual(removal?.value.present, false)
        XCTAssertEqual(removal?.value.rev, 1)
        XCTAssertEqual(songs(store.playlist(library.id)), [songId(1)])
        XCTAssertEqual(store.playlist(library.id)?.sequences.first?.children?.first?.nodeId, firstNodeId,
                       "the matched node keeps the survivor's id")

        store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: original), at: 2_000)
        let back = store.syncMemberRecords.values.flatMap { $0 }
            .first { $0.key.hasPrefix("songId:\(songId(2))#") }
        XCTAssertEqual(back?.value.present, true, "a member that comes back over a removal is written present")
        XCTAssertEqual(back?.value.rev, 2)
    }

    func testMergeKeepsTheSurvivorIdStoresTheLibraryCopyAndUndoRestoresItExactly() {
        let (store, library, group) = fixture("merge")
        let before = store.playlist(library.id)!
        let outcome = store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(let ref, let added, _, _, _, _, let undo) = outcome else {
            return XCTFail("expected done, got \(outcome)")
        }
        XCTAssertEqual(ref.id, library.id)
        XCTAssertEqual(added, 1)
        XCTAssertEqual(store.playlists.count, 1, "the library copy is written into, never replaced by a new id")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2), songId(3)])
        guard let key = undo else { return XCTFail("merge stores the library version") }

        XCTAssertTrue(store.undoVersion(key))
        XCTAssertEqual(songs(store.playlist(library.id)), songs(before))
        XCTAssertEqual(store.playlist(library.id)?.name, before.name)
    }

    func testResolveRefusesWhenTheLibraryCopyMovedOnAndWritesNothing() {
        let (store, library, group) = fixture("changed")
        store.renamePlaylist(library.id, "Renamed while the screen was open")
        let outcome = store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(store.playlist(library.id)?.name, "Renamed while the screen was open")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
    }

    func testKeepFileStoresTheLibraryCopyAndUndoBringsItBack() {
        let (store, library, group) = fixture("keepfile")
        let outcome = store.resolve(group, .keep(version: "file"))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let key = undo else {
            return XCTFail("expected done with an undo key, got \(outcome)")
        }
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(3)])
        XCTAssertTrue(store.undoVersion(key))
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
    }

    func testKeepLibraryWritesNothingToTheCollectionAndStoresTheFile() {
        let (store, library, group) = fixture("keeplib")
        let outcome = store.resolve(group, .keep(version: "library"))
        guard case .done(_, _, _, _, _, _, let undo) = outcome else { return XCTFail("expected done") }
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
        XCTAssertNotNil(undo, "the file version is stored so it can be brought back")
    }

    func testKeepAllAddsACopyAndRecordsTheTwoAsDistinct() {
        let (store, library, group) = fixture("keepall")
        let outcome = store.resolve(group, .keepAll)
        guard case .done(let ref, _, _, _, _, _, let undo) = outcome else { return XCTFail("expected done") }
        XCTAssertNil(undo)
        XCTAssertNotEqual(ref.id, library.id)
        XCTAssertEqual(store.playlists.count, 2)
        XCTAssertTrue(store.syncConflicts.contains { $0.objectValue?["reason"]?.stringValue == "distinct" })
    }
}
