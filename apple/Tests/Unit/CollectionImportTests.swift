import XCTest
import ZIPFoundation
@testable import PocketDJ

/// The one import path for playlist and pocket files: identity, fingerprints, the plan, the commit, and the
/// export round trip. Every store is a temp file; fixtures are built here from the model, never copied from
/// real app data.
@MainActor
final class CollectionImportTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    // MARK: Fixtures

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("collection-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() -> CollectionsStore {
        CollectionsStore(fileURL: dir.appendingPathComponent("collections-\(UUID().uuidString).json"))
    }

    /// A one-chapter playlist of the given songs. Node ids are derived from the position so two calls with
    /// the same songs produce the same content (node ids are excluded from the fingerprint anyway).
    private func makePlaylist(id: String = "pls_src_a", name: String = "Kwanzaa Set", songs: [String],
                              importSourceId: String? = nil, importFingerprint: String? = nil,
                              createdAt: Double = 1) -> Playlist {
        let nodes = songs.enumerated().map { i, sid in
            PlaylistNode(nodeId: "n\(i)-\(id)", kind: .song, songId: sid)
        }
        let chapter = PlaylistNode(nodeId: "seq-\(id)", kind: .sequence, name: "Main", children: nodes)
        var pl = Playlist(id: id, name: name, sequences: [chapter], createdAt: createdAt, updatedAt: createdAt)
        pl.importSourceId = importSourceId
        pl.importFingerprint = importFingerprint
        return pl
    }

    /// A `.playlist.pocketdj.zip` exported by the real exporter (slim: no catalog, so no items.json).
    private func playlistFile(_ pl: Playlist, pockets: [Pocket] = []) throws -> Data {
        try PlaylistZip.export(playlist: pl, pocketsById: Dictionary(uniqueKeysWithValues: pockets.map { ($0.id, $0) }))
    }

    private func pocketFile(_ p: Pocket, children: [Pocket] = []) throws -> Data {
        try PocketZip.export(pocket: p, pocketsById: Dictionary(uniqueKeysWithValues: children.map { ($0.id, $0) }))
    }

    /// A zip with the given manifest kind and no other content (for the backup refusal).
    private func zip(manifestKind: String) throws -> Data {
        let archive = try Archive(accessMode: .create)
        let body = Data("{\"app\":\"pocketdj\",\"kind\":\"\(manifestKind)\",\"schemaVersion\":1}".utf8)
        try archive.addEntry(with: "manifest.json", type: .file, uncompressedSize: Int64(body.count),
                             compressionMethod: .deflate) { pos, size in
            body[body.index(body.startIndex, offsetBy: Int(pos))..<body.index(body.startIndex, offsetBy: Int(pos) + size)]
        }
        return try XCTUnwrap(archive.data)
    }

    private func songs(_ n: Int, prefix: String = "sng") -> [String] {
        (0..<n).map { "\(prefix)_\($0)" }
    }

    // MARK: 1. Same file twice

    func testSameFileTwiceAddsOnePlaylistAndWritesNothingSecondTime() throws {
        let store = makeStore()
        let data = try playlistFile(makePlaylist(songs: songs(3)))

        let first = try store.importCollectionFile(data: data)
        guard case .imported(let done) = first else { return XCTFail("first import: \(first)") }
        XCTAssertEqual(store.playlists.count, 1)
        XCTAssertEqual(done.songCount, 3)
        store.flushDocumentNow()
        let stateAfterFirst = try documentState()
        let revision = store.membershipRevision

        let second = try store.importCollectionFile(data: data)
        guard case .alreadyImported(let ref) = second else { return XCTFail("second import: \(second)") }
        XCTAssertEqual(ref.id, done.ref.id)
        XCTAssertEqual(store.playlists.count, 1, "the same file must not make a second playlist")
        // save() is the only thing that bumps the revision, and it is what writes the document. Asserting
        // on the revision (not a second flush, which always rewrites) is what proves nothing was saved.
        XCTAssertEqual(store.membershipRevision, revision, "an already-imported file must not save")
        XCTAssertEqual(try documentState().modified, stateAfterFirst.modified)
    }

    /// The document file's bytes and modification date in this test's temp directory.
    private func documentState() throws -> (bytes: Data, modified: Date?) {
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        let doc = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        let date = try doc.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return (try Data(contentsOf: doc), date)
    }

    // MARK: 2. Changed file, conflict, keep-both

    func testChangedFileIsAConflictAndWritesNothing() throws {
        let store = makeStore()
        _ = try store.importCollectionFile(data: try playlistFile(makePlaylist(songs: songs(3))))

        // The same source (same id), different songs: the file changed since it was imported.
        let changed = try playlistFile(makePlaylist(songs: songs(3) + ["sng_new"]))
        let outcome = try store.importCollectionFile(data: changed)
        guard case .conflict(let c) = outcome else { return XCTFail("expected conflict: \(outcome)") }
        XCTAssertEqual(c.reason, .changedSinceImport)
        XCTAssertEqual(c.onlyInFile.map(\.id), ["sng_new"])
        XCTAssertEqual(c.onlyInFileCount, 1)
        XCTAssertEqual(c.onlyInLibraryCount, 0)
        XCTAssertEqual(store.playlists.count, 1, "a conflict writes nothing")
    }

    func testKeepBothAddsASeparateCopy() throws {
        let store = makeStore()
        _ = try store.importCollectionFile(data: try playlistFile(makePlaylist(songs: songs(3))))
        let changed = try playlistFile(makePlaylist(songs: songs(2)))

        let outcome = try store.importCollectionFile(data: changed, keepBoth: true)
        guard case .imported(let done) = outcome else { return XCTFail("expected imported: \(outcome)") }
        XCTAssertTrue(done.keptBoth)
        XCTAssertEqual(store.playlists.count, 2)
        XCTAssertNotEqual(store.playlists[0].id, store.playlists[1].id, "the copy gets fresh ids")
    }

    func testEditedImportedCopyStillCountsAsAlreadyImported() throws {
        let store = makeStore()
        let data = try playlistFile(makePlaylist(songs: songs(2)))
        guard case .imported(let done) = try store.importCollectionFile(data: data) else { return XCTFail() }
        // The person edits the copy (a rename). The stored source fingerprint does not change.
        store.renamePlaylist(done.ref.id, "My edit")

        let again = try store.importCollectionFile(data: data)
        guard case .alreadyImported(let ref) = again else { return XCTFail("expected alreadyImported: \(again)") }
        XCTAssertEqual(ref.id, done.ref.id)
        XCTAssertEqual(store.playlists.count, 1)
    }

    // MARK: 3. Older imports (no identity fields) and same names

    func testOlderImportWithoutFieldsIsAlreadyImportedWhenSongsMatch() throws {
        let store = makeStore()
        // A playlist imported before identity fields existed: same name, same songs, no stamps.
        let legacy = makePlaylist(id: "pls_legacy", name: "Kwanzaa Set", songs: songs(3))
        store.insertImported(playlist: legacy, pockets: [])

        let outcome = try store.importCollectionFile(data: try playlistFile(makePlaylist(songs: songs(3))))
        guard case .alreadyImported(let ref) = outcome else { return XCTFail("expected alreadyImported: \(outcome)") }
        XCTAssertEqual(ref.id, "pls_legacy")
        XCTAssertEqual(store.playlists.count, 1)
    }

    func testOlderImportWithDifferentSongsIsAConflictWithTheNameMatch() throws {
        let store = makeStore()
        store.insertImported(playlist: makePlaylist(id: "pls_legacy", name: "  kwanzaa set ", songs: songs(3)), pockets: [])

        let outcome = try store.importCollectionFile(data: try playlistFile(makePlaylist(songs: songs(2) + ["sng_x"])))
        guard case .conflict(let c) = outcome else { return XCTFail("expected conflict: \(outcome)") }
        XCTAssertEqual(c.reason, .differentContent)
        XCTAssertEqual(c.existing.id, "pls_legacy", "a trimmed, case-insensitive name match is the same collection")
        XCTAssertEqual(c.onlyInLibrary.map(\.id), ["sng_2"])
        XCTAssertEqual(c.onlyInFile.map(\.id), ["sng_x"])
        XCTAssertEqual(store.playlists.count, 1)
    }

    func testTwoDifferentPlaylistsWithTheSameNameAreBothKept() throws {
        let store = makeStore()
        let a = try playlistFile(makePlaylist(id: "pls_a", name: "Late Set", songs: songs(3, prefix: "a")))
        let b = try playlistFile(makePlaylist(id: "pls_b", name: "Late Set", songs: songs(3, prefix: "b")))

        guard case .imported = try store.importCollectionFile(data: a) else { return XCTFail() }
        let second = try store.importCollectionFile(data: b)
        guard case .imported = second else { return XCTFail("two different sources, same name: \(second)") }
        XCTAssertEqual(store.playlists.filter { $0.name == "Late Set" }.count, 2)
    }

    // MARK: 4. Errors

    func testGarbageIsNotAPocketDJFile() {
        let store = makeStore()
        XCTAssertThrowsError(try store.importCollectionFile(data: Data("not a file".utf8))) { error in
            XCTAssertEqual(error as? CollectionImportError, .notPocketDJFile)
        }
        XCTAssertEqual(store.playlists.count, 0)
    }

    func testEmptyPlaylistIsRefused() throws {
        let store = makeStore()
        let data = try playlistFile(makePlaylist(songs: []))
        XCTAssertThrowsError(try store.importCollectionFile(data: data)) { error in
            XCTAssertEqual(error as? CollectionImportError, .empty)
        }
        XCTAssertEqual(store.playlists.count, 0)
    }

    func testFullBackupIsRefusedWithAClearMessage() throws {
        let store = makeStore()
        let data = try zip(manifestKind: "backup")
        XCTAssertThrowsError(try store.importCollectionFile(data: data)) { error in
            XCTAssertEqual(error as? CollectionImportError, .fullBackup)
            XCTAssertTrue((error as? LocalizedError)?.errorDescription?.contains("Settings") == true)
        }
        XCTAssertEqual(store.playlists.count, 0)
    }

    // MARK: 5. Unresolved songs

    func testUnresolvedSongsAreCountedAndListedUpToTwenty() throws {
        let store = makeStore()
        // A slim file with 25 songs and no catalog: every song is unresolved (store.app is nil in tests).
        let outcome = try store.importCollectionFile(data: try playlistFile(makePlaylist(songs: songs(25))))
        guard case .imported(let done) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(done.songCount, 25)
        XCTAssertEqual(done.unresolvedCount, 25)
        XCTAssertEqual(done.unresolved.count, CollectionImportPlanner.listLimit)
        XCTAssertEqual(store.playlists.count, 1, "unresolved songs do not stop the import")
    }

    // MARK: 6. Pockets

    func testPocketFileFollowsTheSameRules() throws {
        let store = makeStore()
        let pocket = Pocket(id: "pk_src", name: "Late Pocket", songIds: songs(2), createdAt: 1, updatedAt: 1)
        let data = try pocketFile(pocket)

        guard case .imported = try store.importCollectionFile(data: data) else { return XCTFail() }
        guard case .alreadyImported = try store.importCollectionFile(data: data) else { return XCTFail() }
        XCTAssertEqual(store.pockets.count, 1)

        var changed = pocket
        changed.songIds.append("sng_more")
        guard case .conflict(let c) = try store.importCollectionFile(data: try pocketFile(changed)) else {
            return XCTFail("changed pocket should conflict")
        }
        XCTAssertEqual(c.existing.kind, .pocket)
        XCTAssertEqual(store.pockets.count, 1)
    }

    // MARK: 7. Export round trip and identity stamps

    func testExportStampsTheLineageIdAndAFingerprint() throws {
        let original = makePlaylist(songs: songs(2))
        let src = try PlaylistZip.readSource(data: try playlistFile(original))
        XCTAssertEqual(src.playlist.importSourceId, original.id)
        XCTAssertNotNil(src.playlist.importFingerprint)
    }

    func testReExportOfACopyKeepsTheFirstId() throws {
        let store = makeStore()
        guard case .imported(let done) = try store.importCollectionFile(data: try playlistFile(makePlaylist(id: "pls_origin", songs: songs(2)))) else {
            return XCTFail()
        }
        let copy = try XCTUnwrap(store.playlist(done.ref.id))
        XCTAssertEqual(copy.importSourceId, "pls_origin")
        let reExported = try PlaylistZip.readSource(data: try playlistFile(copy))
        XCTAssertEqual(reExported.playlist.importSourceId, "pls_origin", "the lineage id survives a re-export")
    }

    func testFingerprintIgnoresTimestampsAndNodeIdsButNotSongs() {
        let a = makePlaylist(songs: songs(3), createdAt: 1)
        var b = makePlaylist(id: "pls_other", songs: songs(3), createdAt: 999)   // other id, node ids, timestamps
        b.sequences[0].children = b.sequences[0].children?.map { var n = $0; n.nodeId = "x-" + n.nodeId; return n }
        XCTAssertEqual(CollectionFingerprint.playlist(a, pockets: []), CollectionFingerprint.playlist(b, pockets: []))

        let c = makePlaylist(songs: songs(3) + ["sng_extra"])
        XCTAssertNotEqual(CollectionFingerprint.playlist(a, pockets: []), CollectionFingerprint.playlist(c, pockets: []))
    }

    func testOldJSONWithoutIdentityFieldsDecodesAndEncodesWithoutThem() throws {
        let legacy = makePlaylist(songs: songs(1))
        let encoded = try JSONEncoder().encode(legacy)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("importSourceId"), "nil identity fields must not appear in the bytes")
        XCTAssertFalse(text.contains("importFingerprint"))

        let decoded = try JSONDecoder().decode(Playlist.self, from: encoded)
        XCTAssertNil(decoded.importSourceId)
        XCTAssertNil(decoded.importFingerprint)

        var stamped = legacy
        stamped.importSourceId = "pls_src"
        stamped.importFingerprint = "abc"
        let roundTrip = try JSONDecoder().decode(Playlist.self, from: try JSONEncoder().encode(stamped))
        XCTAssertEqual(roundTrip.importSourceId, "pls_src")
        XCTAssertEqual(roundTrip.importFingerprint, "abc")
    }
}

// MARK: - Pure planner (no store)

final class CollectionImportPlannerTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private func parsed(name: String = "Set", sourceId: String = "pls_a", fingerprint: String = "fp1",
                        songs: [String]) -> ParsedCollectionImport {
        ParsedCollectionImport(kind: .playlist, name: name, sourceId: sourceId, fingerprint: fingerprint,
                               songIds: songs, memberKeys: songs.map { "song:\($0)" },
                               playlist: nil, pocket: nil, pockets: [],
                               items: PortableItems.Payload())
    }

    private func library(_ playlists: [Playlist]) -> CollectionLibrarySnapshot {
        CollectionLibrarySnapshot(playlists: playlists, pockets: [], catalogContains: { _ in true }, catalogTitle: { _ in nil })
    }

    private func stamped(id: String, name: String = "Set", songs: [String], source: String?, fingerprint: String?) -> Playlist {
        let nodes = songs.map { PlaylistNode(nodeId: "n-\(id)-\($0)", kind: .song, songId: $0) }
        var p = Playlist(id: id, name: name, sequences: [PlaylistNode(nodeId: "s-\(id)", kind: .sequence, name: "Main", children: nodes)],
                         createdAt: 1, updatedAt: 1)
        p.importSourceId = source
        p.importFingerprint = fingerprint
        return p
    }

    func testEmptyLibraryCreates() {
        XCTAssertEqual(CollectionImportPlanner.plan(parsed(songs: ["s1"]), in: library([])), .create)
    }

    func testSameSourceAndFingerprintIsAlreadyImported() {
        let lib = library([stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")])
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(parsed(songs: ["s1"]), in: lib) else {
            return XCTFail()
        }
        XCTAssertEqual(ref.id, "pls_copy")
    }

    func testSameSourceDifferentFingerprintIsAChangedConflict() {
        let lib = library([stamped(id: "pls_copy", songs: ["s1", "s2"], source: "pls_a", fingerprint: "old")])
        guard case .conflict(let c) = CollectionImportPlanner.plan(parsed(songs: ["s1", "s3"]), in: lib) else {
            return XCTFail()
        }
        XCTAssertEqual(c.reason, .changedSinceImport)
        XCTAssertEqual(c.onlyInFile.map(\.id), ["s3"])
        XCTAssertEqual(c.onlyInLibrary.map(\.id), ["s2"])
        XCTAssertEqual(c.fileSongCount, 2)
        XCTAssertEqual(c.librarySongCount, 2)
    }

    func testAnotherSourceWithTheSameNameIsCreatedWhenTheExistingOneIsStamped() {
        let lib = library([stamped(id: "pls_copy", name: "Set", songs: ["s9"], source: "pls_other", fingerprint: "x")])
        XCTAssertEqual(CollectionImportPlanner.plan(parsed(name: "Set", sourceId: "pls_a", songs: ["s1"]), in: lib), .create)
    }

    func testUnstampedSameNameWithIdenticalContentIsAlreadyImported() {
        // A native (or older) collection whose CURRENT content is the file's content: same fingerprint.
        let native = Playlist(id: "pls_native", name: "Set", sequences: [chapter(["s1", "s2"])], createdAt: 1, updatedAt: 1)
        let file = parsed(name: "Set", fingerprint: CollectionFingerprint.playlist(native, pockets: []), songs: ["s1", "s2"])
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(file, in: library([native])) else {
            return XCTFail()
        }
        XCTAssertEqual(ref.id, "pls_native")
    }

    func testUnstampedSameSongsDifferentContentIsAConflictNotAMatch() {
        // Same songs, but the native copy is in another order: the content differs, so it is a conflict.
        let native = Playlist(id: "pls_native", name: "Set", sequences: [chapter(["s2", "s1"])], createdAt: 1, updatedAt: 1)
        let file = parsed(name: "Set", fingerprint: CollectionFingerprint.playlist(
            Playlist(id: "x", name: "Set", sequences: [chapter(["s1", "s2"])], createdAt: 1, updatedAt: 1), pockets: []),
            songs: ["s1", "s2"])
        guard case .conflict(let c) = CollectionImportPlanner.plan(file, in: library([native])) else { return XCTFail() }
        XCTAssertEqual(c.reason, .differentContent)
        XCTAssertTrue(c.onlyInFile.isEmpty && c.onlyInLibrary.isEmpty, "the songs are the same")
        XCTAssertTrue(c.orderDiffers)
    }

    func testAnyCopyFromTheSameSourceMatchesNotOnlyTheFirst() {
        // Import v1, keep both v2, then v2 again: the v2 copy is the match, even though v1 comes first.
        let lib = library([
            stamped(id: "pls_v1", songs: ["s1"], source: "pls_a", fingerprint: "fp1"),
            stamped(id: "pls_v2", songs: ["s1", "s2"], source: "pls_a", fingerprint: "fp2"),
        ])
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(parsed(fingerprint: "fp2", songs: ["s1", "s2"]), in: lib) else {
            return XCTFail("the second copy matches its own fingerprint")
        }
        XCTAssertEqual(ref.id, "pls_v2")
    }

    func testSameSourceWithNoMatchingCopyIsAConflictAgainstTheFirst() {
        let lib = library([
            stamped(id: "pls_v1", songs: ["s1"], source: "pls_a", fingerprint: "fp1"),
            stamped(id: "pls_v2", songs: ["s1", "s2"], source: "pls_a", fingerprint: "fp2"),
        ])
        guard case .conflict(let c) = CollectionImportPlanner.plan(parsed(fingerprint: "fp3", songs: ["s1", "s9"]), in: lib) else {
            return XCTFail()
        }
        XCTAssertEqual(c.reason, .changedSinceImport)
        XCTAssertEqual(c.existing.id, "pls_v1")
    }

    func testCurrentContentMatchesWhenTheStoredFingerprintIsStale() {
        // The copy's stored fingerprint is old, but its content now fingerprints like the file (an edit
        // was undone, or the stamp predates a change in how content is described). That is the same content.
        let copy = Playlist(id: "pls_copy", name: "Set", sequences: [chapter(["s1"])], createdAt: 1, updatedAt: 1)
        var stamp = copy
        stamp.importSourceId = "pls_a"
        stamp.importFingerprint = "stale"
        let file = parsed(fingerprint: CollectionFingerprint.playlist(copy, pockets: []), songs: ["s1"])
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(file, in: library([stamp])) else {
            return XCTFail()
        }
        XCTAssertEqual(ref.id, "pls_copy")
    }

    // MARK: Switches (Clean only, Black artists only) and the closest copy

    /// A parsed playlist file whose switches are set, with the same songs and chapter as `stamped(id: "file", songs:)`.
    private func switched(songs: [String], clean: Bool? = nil, black: Bool? = nil, fingerprint: String = "fp1") -> ParsedCollectionImport {
        var file = parsed(fingerprint: fingerprint, songs: songs)
        var pl = stamped(id: "file", songs: songs, source: nil, fingerprint: nil)
        pl.cleanOnly = clean
        pl.blackOnly = black
        file.playlist = pl
        return file
    }

    func testCleanOnlyFileIsAConflictWhenTheMatchingCopyHasItOff() {
        // The stored fingerprint matches (the shortcut), but the file turns Clean only on and the copy has it off.
        let lib = library([stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")])
        guard case .conflict(let c) = CollectionImportPlanner.plan(switched(songs: ["s1"], clean: true), in: lib) else {
            return XCTFail("a stricter switch must not be reported as already imported")
        }
        XCTAssertEqual(c.reason, .changedSinceImport)
        XCTAssertEqual(c.switchesOnlyInFile, ["Clean only"])
        XCTAssertEqual(c.differences, ["Clean only"], "the switch is named, and nothing else differs")
    }

    func testBlackOnlyFileIsAConflictWhenTheMatchingCopyHasItOff() {
        let lib = library([stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")])
        guard case .conflict(let c) = CollectionImportPlanner.plan(switched(songs: ["s1"], black: true), in: lib) else {
            return XCTFail()
        }
        XCTAssertEqual(c.differences, ["Black artists only"])
    }

    func testSwitchOnTheFileWhereTheCopyAlreadyHasItIsStillAlreadyImported() {
        var copy = stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")
        copy.cleanOnly = true
        copy.blackOnly = true
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(switched(songs: ["s1"], clean: true, black: true),
                                                                            in: library([copy])) else {
            return XCTFail("the copy already has both switches")
        }
        XCTAssertEqual(ref.id, "pls_copy")
    }

    func testSwitchOffInTheFileWhereTheCopyHasItOnIsStillAlreadyImported() {
        var copy = stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")
        copy.cleanOnly = true
        guard case .alreadyImported = CollectionImportPlanner.plan(switched(songs: ["s1"], clean: false), in: library([copy])) else {
            return XCTFail("a looser file is the same import")
        }
    }

    /// A library with one playlist copy (matching by fingerprint, no pockets of its own) and one library pocket.
    private func libraryWithPocket(_ pocket: Pocket) -> CollectionLibrarySnapshot {
        CollectionLibrarySnapshot(playlists: [stamped(id: "pls_copy", songs: ["s1"], source: "pls_a", fingerprint: "fp1")],
                                  pockets: [pocket], catalogContains: { _ in true }, catalogTitle: { _ in nil })
    }

    /// The matching playlist file, with `pocket` embedded in it (its reminted copy is what the parser puts in `pockets`).
    private func embedding(_ pocket: Pocket) -> ParsedCollectionImport {
        var file = parsed(fingerprint: "fp1", songs: ["s1"])
        // A real playlist file always carries its playlist; without it the details never match a library copy.
        file.playlist = stamped(id: "file", songs: ["s1"], source: nil, fingerprint: nil)
        file.pockets = [pocket]
        return file
    }

    func testEmbeddedCleanOnlyPocketIsAConflictWhenItsLibraryTwinHasItOff() {
        // The file's playlist matches, but an embedded pocket is Clean only and the library pocket with the same
        // content is not. The file is stricter, so it is a conflict that names the switch.
        let twin = Pocket(id: "pk_lib", name: "Warm", songIds: ["s1"])
        let file = embedding(Pocket(id: "pk_file", name: "Warm", songIds: ["s1"], cleanOnly: true))
        guard case .conflict(let c) = CollectionImportPlanner.plan(file, in: libraryWithPocket(twin)) else {
            return XCTFail("an embedded pocket's stricter switch must not be reported as already imported")
        }
        XCTAssertEqual(c.switchesOnlyInFile, ["Clean only"])
        XCTAssertEqual(c.differences, ["Clean only"], "the switch is named, and nothing else differs")
    }

    func testEmbeddedBlackOnlyPocketIsAConflictWhenItsLibraryTwinHasItOff() {
        let twin = Pocket(id: "pk_lib", name: "Warm", songIds: ["s1"])
        let file = embedding(Pocket(id: "pk_file", name: "Warm", songIds: ["s1"], blackOnly: true))
        guard case .conflict(let c) = CollectionImportPlanner.plan(file, in: libraryWithPocket(twin)) else {
            return XCTFail("an embedded pocket's stricter switch must not be reported as already imported")
        }
        XCTAssertEqual(c.switchesOnlyInFile, ["Black artists only"])
        XCTAssertEqual(c.differences, ["Black artists only"])
    }

    func testEmbeddedPocketSwitchIsAlreadyImportedWhenItsLibraryTwinHasItOn() {
        let twin = Pocket(id: "pk_lib", name: "Warm", songIds: ["s1"], cleanOnly: true)
        let file = embedding(Pocket(id: "pk_file", name: "Warm", songIds: ["s1"], cleanOnly: true))
        guard case .alreadyImported(let ref) = CollectionImportPlanner.plan(file, in: libraryWithPocket(twin)) else {
            return XCTFail("the twin already has the switch")
        }
        XCTAssertEqual(ref.id, "pls_copy")
    }

    func testEmbeddedPocketWithNoLibraryTwinIsNotASwitchConflict() {
        // A pocket the library does not have yet is new: there is nothing for its switch to be stricter than.
        let twin = Pocket(id: "pk_lib", name: "Other", songIds: ["s9"])
        let file = embedding(Pocket(id: "pk_file", name: "Warm", songIds: ["s1"], cleanOnly: true))
        guard case .alreadyImported = CollectionImportPlanner.plan(file, in: libraryWithPocket(twin)) else {
            return XCTFail("an embedded pocket with no twin is not a stricter switch")
        }
    }

    func testClosestSameSourceCopyIsReportedNotTheFirst() {
        // The first copy differs by three songs, the second by one. The conflict names the second.
        let lib = library([
            stamped(id: "pls_far", songs: ["s1", "x1", "x2", "x3"], source: "pls_a", fingerprint: "old1"),
            stamped(id: "pls_near", songs: ["s1", "s2", "s3"], source: "pls_a", fingerprint: "old2"),
        ])
        guard case .conflict(let c) = CollectionImportPlanner.plan(parsed(fingerprint: "fp3", songs: ["s1", "s2"]), in: lib) else {
            return XCTFail()
        }
        XCTAssertEqual(c.existing.id, "pls_near")
    }

    func testClosestCopyTiesGoToTheOldestThenTheSmallestId() {
        var older = stamped(id: "pls_x", songs: ["s1", "s2", "s3"], source: "pls_a", fingerprint: "o1")
        older.createdAt = 5
        var newer = stamped(id: "pls_a", songs: ["s1", "s2", "s3"], source: "pls_a", fingerprint: "o2")
        newer.createdAt = 9
        guard case .conflict(let byAge) = CollectionImportPlanner.plan(parsed(fingerprint: "fp3", songs: ["s1", "s2"]),
                                                                       in: library([newer, older])) else { return XCTFail() }
        XCTAssertEqual(byAge.existing.id, "pls_x", "equal distance: the oldest copy")

        var sameAgeA = older
        sameAgeA.id = "pls_a"
        guard case .conflict(let byId) = CollectionImportPlanner.plan(parsed(fingerprint: "fp3", songs: ["s1", "s2"]),
                                                                      in: library([older, sameAgeA])) else { return XCTFail() }
        XCTAssertEqual(byId.existing.id, "pls_a", "equal distance and age: the smallest id")
    }

    private func chapter(_ songIds: [String]) -> PlaylistNode {
        PlaylistNode(nodeId: "seq-main", kind: .sequence, name: "Main",
                     children: songIds.enumerated().map { PlaylistNode(nodeId: "n\($0.offset)", kind: .song, songId: $0.element) })
    }

    func testListsAreCappedButCountedInFull() {
        let file = songs(30, prefix: "f")
        let lib = library([stamped(id: "pls_copy", songs: songs(30, prefix: "l"), source: nil, fingerprint: nil)])
        guard case .conflict(let c) = CollectionImportPlanner.plan(parsed(songs: file), in: lib) else { return XCTFail() }
        XCTAssertEqual(c.onlyInFile.count, CollectionImportPlanner.listLimit)
        XCTAssertEqual(c.onlyInFileCount, 30)
        XCTAssertEqual(c.onlyInLibraryCount, 30)
    }

    func testUnresolvedSongsAreNotInTheCatalogOrTheSnapshot() {
        var p = parsed(songs: ["catalog", "snapshot", "nowhere"])
        p.items = PortableItems.Payload(songs: [PortableItems.Song(id: "snapshot", name: "Snap", artist: "A", albumId: nil,
                                                                  trackNumber: nil, year: nil, lengthMs: nil, bpm: nil,
                                                                  key: nil, camelot: nil, appleMusicId: nil)],
                                        albums: [])
        let lib = CollectionLibrarySnapshot(playlists: [], pockets: [], catalogContains: { $0 == "catalog" }, catalogTitle: { _ in nil })
        XCTAssertEqual(CollectionImportPlanner.unresolved(p, in: lib).map(\.id), ["nowhere"])
    }

    private func songs(_ n: Int, prefix: String) -> [String] { (0..<n).map { "\(prefix)\($0)" } }
}
