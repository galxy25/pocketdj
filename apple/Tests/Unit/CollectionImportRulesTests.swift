import XCTest
import ZIPFoundation
@testable import PocketDJ

/// Store-level rules of the one import path: keep-both and re-import, pockets by content, the round trip of
/// a real re-export, older copies whose pockets were reminted, native collections files, and what a zip must
/// hold to count as PocketDJ's. Temp stores only; every fixture is built here.
@MainActor
final class CollectionImportRulesTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("collection-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    private func makeStore(_ name: String = UUID().uuidString) -> CollectionsStore {
        CollectionsStore(fileURL: dir.appendingPathComponent("\(name).json"))
    }

    /// One chapter. Songs first, then (optionally) a pocket node. Node ids are stable per call.
    private func playlist(id: String = "pls_src", name: String = "Set", songs: [String] = [],
                          pocketId: String? = nil) -> Playlist {
        var nodes = songs.enumerated().map { PlaylistNode(nodeId: "s\($0.offset)-\(id)", kind: .song, songId: $0.element) }
        if let pocketId { nodes.append(PlaylistNode(nodeId: "p-\(pocketId)", kind: .pocket, pocketId: pocketId)) }
        let chapter = PlaylistNode(nodeId: "seq-\(id)", kind: .sequence, name: "Main", children: nodes)
        return Playlist(id: id, name: name, sequences: [chapter], createdAt: 1, updatedAt: 1)
    }

    private func pocket(id: String, songs: [String]) -> Pocket {
        // The name is content, so it must not carry the id; otherwise two ids would differ by content.
        Pocket(id: id, name: "Pocket", songIds: songs)
    }

    private func playlistFile(_ pl: Playlist, pockets: [Pocket] = []) throws -> Data {
        try PlaylistZip.export(playlist: pl, pocketsById: Dictionary(uniqueKeysWithValues: pockets.map { ($0.id, $0) }))
    }

    /// A zip with the given entries (no other content).
    private func zip(_ files: [String: Data]) throws -> Data {
        let archive = try XCTUnwrap(try? Archive(accessMode: .create))
        for (name, data) in files {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                let start = data.index(data.startIndex, offsetBy: Int(position))
                return data[start..<data.index(start, offsetBy: size)]
            }
        }
        return try XCTUnwrap(archive.data)
    }

    // MARK: Keep both, then re-import

    func testReImportingAKeptBothCopyIsAlreadyImportedAndAddsNothing() throws {
        let store = makeStore()
        let v1 = try playlistFile(playlist(songs: ["s1"]))
        let v2 = try playlistFile(playlist(songs: ["s1", "s2"]))

        guard case .imported = try store.importCollectionFile(data: v1) else { return XCTFail() }
        guard case .imported(let kept) = try store.importCollectionFile(data: v2, keepBoth: true) else { return XCTFail() }
        XCTAssertTrue(kept.keptBoth)
        XCTAssertEqual(store.playlists.count, 2)

        // The v2 copy is the one that matches v2, even though v1 is the first copy from this source.
        guard case .alreadyImported(let ref) = try store.importCollectionFile(data: v2) else {
            return XCTFail("re-importing the kept copy must be recognised")
        }
        XCTAssertEqual(ref.id, kept.ref.id)
        XCTAssertEqual(store.playlists.count, 2, "re-importing adds no third copy")

        guard case .alreadyImported = try store.importCollectionFile(data: v1) else { return XCTFail() }
        XCTAssertEqual(store.playlists.count, 2)
    }

    // MARK: Pockets are compared by content

    func testAChangedPocketIsAConflictThatNamesItsSongs() throws {
        let store = makeStore()
        let original = try playlistFile(playlist(songs: ["s1"], pocketId: "pkt_a"),
                                        pockets: [pocket(id: "pkt_a", songs: ["p1", "p2"])])
        guard case .imported(let done) = try store.importCollectionFile(data: original) else { return XCTFail() }
        XCTAssertEqual(done.songCount, 3, "the pocket's songs are songs of the playlist")

        let changed = try playlistFile(playlist(songs: ["s1"], pocketId: "pkt_a"),
                                       pockets: [pocket(id: "pkt_a", songs: ["p1", "p2", "p3"])])
        guard case .conflict(let c) = try store.importCollectionFile(data: changed) else {
            return XCTFail("a pocket that gained a song is a changed file")
        }
        XCTAssertEqual(c.onlyInFile.map(\.id), ["p3"])
        XCTAssertEqual(c.onlyInLibraryCount, 0)
        XCTAssertEqual(store.playlists.count, 1)
    }

    func testPocketIdsDoNotChangeTheFingerprint() {
        let a = CollectionFingerprint.playlist(playlist(songs: ["s1"], pocketId: "pkt_a"), pockets: [pocket(id: "pkt_a", songs: ["p1"])])
        let b = CollectionFingerprint.playlist(playlist(songs: ["s1"], pocketId: "pkt_zz"), pockets: [pocket(id: "pkt_zz", songs: ["p1"])])
        XCTAssertEqual(a, b, "ids are minted per device; the same pocket content must hash the same")

        let c = CollectionFingerprint.playlist(playlist(songs: ["s1"], pocketId: "pkt_a"), pockets: [pocket(id: "pkt_a", songs: ["p2"])])
        XCTAssertNotEqual(a, c)
    }

    func testAPocketCycleDoesNotHangTheFingerprint() {
        var a = pocket(id: "pkt_a", songs: ["p1"])
        var b = pocket(id: "pkt_b", songs: ["p2"])
        a.childPocketIds = ["pkt_b"]
        b.childPocketIds = ["pkt_a"]
        let first = CollectionFingerprint.pocket(a, children: [b])
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, CollectionFingerprint.pocket(a, children: [b]), "deterministic, and it terminates")
    }

    // MARK: Round trips

    func testReExportOfAnImportedCopyIsAlreadyImported() throws {
        let store = makeStore()
        let pk = pocket(id: "pkt_a", songs: ["p1"])
        _ = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1"], pocketId: "pkt_a"), pockets: [pk]))

        // The copy as this device holds it (reminted ids), exported and imported back.
        let copy = try XCTUnwrap(store.playlists.first)
        let reExport = try PlaylistZip.export(playlist: copy,
                                              pocketsById: Dictionary(uniqueKeysWithValues: store.pockets.map { ($0.id, $0) }))
        guard case .alreadyImported(let ref) = try store.importCollectionFile(data: reExport) else {
            return XCTFail("a re-export of a copy is the same collection")
        }
        XCTAssertEqual(ref.id, copy.id)
        XCTAssertEqual(store.playlists.count, 1)
    }

    func testOlderCopyWithRemintedPocketsIsAlreadyImported() throws {
        // An import from before identity fields: same content, but its pocket was given a new id on import.
        let store = makeStore()
        let src = playlist(songs: ["s1"], pocketId: "pkt_a")
        let pk = pocket(id: "pkt_a", songs: ["p1"])
        let bundle = PlaylistZip.remintBundle(playlist: src, pockets: [pk])
        store.insertImported(playlist: bundle.playlist, pockets: bundle.pockets)

        guard case .alreadyImported(let ref) = try store.importCollectionFile(data: try playlistFile(src, pockets: [pk])) else {
            return XCTFail("the pocket's content is the same, whatever its id")
        }
        XCTAssertEqual(ref.id, bundle.playlist.id)
        XCTAssertEqual(store.playlists.count, 1)
    }

    // MARK: Native collections files

    func testNativeCollectionsFileOpensTheNewPlaylistAndSavesOnlyWhenItChanges() throws {
        let source = makeStore("source")
        source.insertImported(playlist: playlist(id: "pls_native", name: "Native", songs: ["s1"]), pockets: [])
        source.flushDocumentNow()
        let native = try Data(contentsOf: dir.appendingPathComponent("source.json"))

        let target = makeStore("target")
        guard case .mergedCollectionsFile(let added, let pockets, _, let opened) = try target.importCollectionFile(data: native) else {
            return XCTFail()
        }
        XCTAssertEqual(added, 1)
        XCTAssertEqual(pockets, 0)
        XCTAssertEqual(opened?.id, "pls_native", "a collections file still opens what it added")

        let revision = target.membershipRevision
        let updatedAt = target.playlists.first?.updatedAt
        guard case .mergedCollectionsFile(0, 0, 0, nil) = try target.importCollectionFile(data: native) else {
            return XCTFail("a second import adds nothing and opens nothing")
        }
        XCTAssertEqual(target.membershipRevision, revision, "a merge that changes nothing does not save")
        XCTAssertEqual(target.playlists.first?.updatedAt, updatedAt, "and does not bump updatedAt")
    }

    func testNativeFileThatOnlyAddsSongsToAnItemHereSaysItUpdatedIt() throws {
        let source = makeStore("source")
        source.insertImported(playlist: playlist(id: "pls_grow", name: "Grow", songs: ["s1", "s2"]), pockets: [])
        source.flushDocumentNow()
        let native = try Data(contentsOf: dir.appendingPathComponent("source.json"))

        let target = makeStore("target")
        target.insertImported(playlist: playlist(id: "pls_grow", name: "Grow", songs: ["s1"]), pockets: [])
        guard case .mergedCollectionsFile(0, 0, 1, nil) = try target.importCollectionFile(data: native) else {
            return XCTFail("the same playlist gaining a song is an update, not a new item")
        }
        XCTAssertEqual(target.playlists.count, 1)
        XCTAssertEqual(target.playlists.first?.orderedSongIds, ["s1", "s2"])
    }

    // MARK: What a conflict says differs, from a real plan

    func testARenameWithNewSongsNamesBothDifferences() throws {
        let store = makeStore()
        guard case .imported = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1"]))) else {
            return XCTFail()
        }
        let changed = try playlistFile(playlist(name: "Renamed", songs: ["s1", "s2"]))
        guard case .conflict(let c) = try store.importCollectionFile(data: changed) else {
            return XCTFail("a renamed file with new songs is a changed file")
        }
        XCTAssertEqual(c.differences, ["songs", "names, notes, repeats, targets or duplicates"])
        XCTAssertFalse(c.orderDiffers)
    }

    func testAddingOneSongReportsOnlySongs() throws {
        let store = makeStore()
        guard case .imported = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1"]))) else {
            return XCTFail()
        }
        guard case .conflict(let c) = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1", "s2"]))) else {
            return XCTFail("an added song is a changed file")
        }
        XCTAssertEqual(c.differences, ["songs"], "an added plain song is not a detail difference")
    }

    func testAddingASongWithANoteReportsDetailsToo() throws {
        let store = makeStore()
        guard case .imported = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1"]))) else {
            return XCTFail()
        }
        let noted = Playlist(id: "pls_src", name: "Set", sequences: [
            PlaylistNode(nodeId: "seq-pls_src", kind: .sequence, name: "Main", children: [
                PlaylistNode(nodeId: "s0-pls_src", kind: .song, songId: "s1"),
                PlaylistNode(nodeId: "s1-pls_src", kind: .song, songId: "s2", note: "cue here"),
            ]),
        ], createdAt: 1, updatedAt: 1)
        guard case .conflict(let c) = try store.importCollectionFile(data: try playlistFile(noted)) else {
            return XCTFail("an added song with a note is a changed file")
        }
        XCTAssertEqual(c.differences, ["songs", "names, notes, repeats, targets or duplicates"])
    }

    func testReorderedSongsAreOrderOnly() throws {
        let store = makeStore()
        guard case .imported = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1", "s2"]))) else {
            return XCTFail()
        }
        guard case .conflict(let c) = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s2", "s1"]))) else {
            return XCTFail("a reordered file is a changed file")
        }
        XCTAssertEqual(c.differences, ["order"])
    }

    func testASongListedTwiceIsADuplicateNotAReordering() throws {
        let store = makeStore()
        guard case .imported = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1", "s2"]))) else {
            return XCTFail()
        }
        guard case .conflict(let c) = try store.importCollectionFile(data: try playlistFile(playlist(songs: ["s1", "s2", "s1"]))) else {
            return XCTFail("a file with a repeated entry is a changed file")
        }
        XCTAssertFalse(c.orderDiffers, "a repeated song is not a different order")
        XCTAssertEqual(c.differences, ["names, notes, repeats, targets or duplicates"])
    }

    func testAJSONObjectWithNoCollectionsIsNotAPocketDJFile() {
        let store = makeStore()
        let revision = store.membershipRevision
        XCTAssertThrowsError(try store.importCollectionFile(data: Data("{}".utf8))) { error in
            XCTAssertEqual(error as? CollectionImportError, .notPocketDJFile)
        }
        XCTAssertEqual(store.membershipRevision, revision)
    }

    // MARK: What counts as PocketDJ's zip

    func testAZipThatIsNotPocketDJsIsRefusedNotTakenForABackup() throws {
        let data = try zip(["hello.txt": Data("hi".utf8)])
        XCTAssertEqual(CollectionFileKind.of(data), .notPocketDJ)
        XCTAssertThrowsError(try makeStore().importCollectionFile(data: data)) { error in
            XCTAssertEqual(error as? CollectionImportError, .notPocketDJFile)
        }
    }

    func testAPWABackupWithoutAKindIsStillABackup() throws {
        // A PWA backup omits `kind` and has no playlist.json or pocket.json; it must keep working.
        let data = try zip([
            "manifest.json": Data(#"{"app":"pocketdj","schemaVersion":2,"counts":{}}"#.utf8),
            "sources.json": Data("[]".utf8),
            "items.json": Data("[]".utf8),
        ])
        XCTAssertEqual(CollectionFileKind.of(data), .backup)
        XCTAssertThrowsError(try makeStore().importCollectionFile(data: data)) { error in
            XCTAssertEqual(error as? CollectionImportError, .fullBackup)
        }
    }
}
