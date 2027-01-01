import XCTest
@testable import PocketDJ

/// The words a person reads for each import outcome. The copy must be accurate: unresolved songs are in the
/// playlist (not "left out"), and a conflict says "different songs" only when songs differ.
@MainActor
final class CollectionImportNoticeTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private let ref = CollectionRef(id: "pls_1", kind: .playlist, name: "Kwanzaa Set")

    private func conflict(songsOnlyInFile: [String] = [], songsOnlyInLibrary: [String] = [],
                          albumsOrPocketsOnlyInFile: Int = 0, albumsOrPocketsOnlyInLibrary: Int = 0,
                          orderDiffers: Bool = false, detailsDiffer: Bool = false,
                          reason: CollectionConflictReason = .differentContent) -> CollectionImportConflict {
        CollectionImportConflict(
            reason: reason, existing: ref, fileSongCount: 3, librarySongCount: 3,
            onlyInFile: songsOnlyInFile.map { CollectionSongRef(id: $0, title: $0) }, onlyInFileCount: songsOnlyInFile.count,
            onlyInLibrary: songsOnlyInLibrary.map { CollectionSongRef(id: $0, title: $0) }, onlyInLibraryCount: songsOnlyInLibrary.count,
            albumsOrPocketsOnlyInFile: albumsOrPocketsOnlyInFile, albumsOrPocketsOnlyInLibrary: albumsOrPocketsOnlyInLibrary,
            orderDiffers: orderDiffers, detailsDiffer: detailsDiffer)
    }

    // MARK: run() on a collections file: one import, one outcome

    private func tempStore(_ name: String) -> (store: CollectionsStore, url: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notice-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).json")
        return (CollectionsStore(fileURL: url), url)
    }

    private func playlistNamed(_ id: String, _ name: String, songs: [String]) -> Playlist {
        let nodes = songs.enumerated().map { PlaylistNode(nodeId: "s\($0.offset)-\(id)", kind: .song, songId: $0.element) }
        let chapter = PlaylistNode(nodeId: "seq-\(id)", kind: .sequence, name: "Main", children: nodes)
        return Playlist(id: id, name: name, sequences: [chapter], createdAt: 1, updatedAt: 1)
    }

    private func nativeBytes(_ pl: Playlist) throws -> Data {
        let (source, url) = tempStore("source")
        source.insertImported(playlist: pl, pockets: [])
        source.flushDocumentNow()
        return try Data(contentsOf: url)
    }

    func testRunOnANativeFileThatAddsAPlaylistOpensIt() throws {
        let data = try nativeBytes(playlistNamed("pls_new", "New Set", songs: ["s1"]))
        let result = CollectionImportNotices.run(data: data, store: tempStore("target").store)
        XCTAssertEqual(result.open?.id, "pls_new")
        XCTAssertNil(result.notice)
    }

    func testRunOnANativeFileThatOnlyAddsSongsSaysItUpdatedTheItem() throws {
        let data = try nativeBytes(playlistNamed("pls_grow", "Grow", songs: ["s1", "s2"]))
        let target = tempStore("target").store
        target.insertImported(playlist: playlistNamed("pls_grow", "Grow", songs: ["s1"]), pockets: [])
        let result = CollectionImportNotices.run(data: data, store: target)
        XCTAssertNil(result.open)
        guard case .updated(let count)? = result.notice?.kind else {
            return XCTFail("expected an update notice, got \(String(describing: result.notice))")
        }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(target.playlists.count, 1)
        XCTAssertEqual(target.playlists.first?.orderedSongIds, ["s1", "s2"])
    }

    private func message(_ kind: CollectionImportNotice.Kind) -> String {
        CollectionImportNotices.message(for: CollectionImportNotice(kind: kind))
    }

    func testUnresolvedSongsAreInThePlaylistNotLeftOut() {
        let one = message(.importedWithMissing(ref, count: 1))
        XCTAssertEqual(one, "\"Kwanzaa Set\" is in your library. 1 song is in the playlist but not available in your library yet.")
        let two = message(.importedWithMissing(ref, count: 2))
        XCTAssertTrue(two.contains("2 songs are in the playlist but not available in your library yet."))
        XCTAssertFalse(one.contains("left out") || two.contains("left out"))
        XCTAssertEqual(CollectionImportNotices.title(for: CollectionImportNotice(kind: .importedWithMissing(ref, count: 1))),
                       "Imported with songs missing")
    }

    func testAConflictWithDifferentSongsSaysSoAndNamesThem() {
        let text = message(.conflict(conflict(songsOnlyInFile: ["Song A"], songsOnlyInLibrary: ["Song B"]), data: Data()))
        XCTAssertTrue(text.contains("is already in your library with different songs."))
        XCTAssertTrue(text.contains("Only in the file: Song A."))
        XCTAssertTrue(text.contains("Only in yours: Song B."))
    }

    func testSameSongsInADifferentOrderNeverSaysDifferentSongs() {
        let text = message(.conflict(conflict(orderDiffers: true), data: Data()))
        XCTAssertTrue(text.contains("The songs are in a different order."))
        XCTAssertFalse(text.contains("different songs"))
    }

    func testSameSongsAndOrderSaysTheContentsDifferNeverDifferentSongs() {
        let text = message(.conflict(conflict(), data: Data()))
        XCTAssertTrue(text.contains("and its contents differ."))
        XCTAssertFalse(text.contains("different songs"))
        XCTAssertFalse(text.contains("different order"))
    }

    func testAnAlbumOnlyDifferenceNamesWhatDiffersAndNeverSaysDifferentSongs() {
        let text = message(.conflict(conflict(albumsOrPocketsOnlyInFile: 1), data: Data()))
        XCTAssertTrue(text.contains("with different albums or pockets."))
        XCTAssertFalse(text.contains("different songs"))
        XCTAssertFalse(text.contains("file 0 songs"), "a zero song count is not worth a line")
    }

    func testANameOrNoteDifferenceIsNamed() {
        let text = message(.conflict(conflict(detailsDiffer: true), data: Data()))
        XCTAssertTrue(text.contains("with different names, notes, repeats, targets or duplicates."))
        XCTAssertFalse(text.contains("different songs"))
    }

    func testSongsAndOrderAreBothNamedInTheHeadline() {
        let c = conflict(songsOnlyInFile: ["Song A"], orderDiffers: true)
        XCTAssertEqual(c.differences, ["songs", "order"])
        XCTAssertTrue(message(.conflict(c, data: Data())).contains("with different songs and order."))
    }

    func testAMergeThatOnlyUpdatedItemsSaysSo() {
        XCTAssertEqual(message(.updated(count: 1)), "Updated 1 collection from this file. Nothing new was added.")
        XCTAssertEqual(message(.updated(count: 2)), "Updated 2 collections from this file. Nothing new was added.")
        XCTAssertEqual(CollectionImportNotices.title(for: CollectionImportNotice(kind: .updated(count: 1))), "Collections updated")
    }

    func testAlbumsAndPocketsAreCountedInTheConflict() {
        let text = message(.conflict(conflict(albumsOrPocketsOnlyInFile: 1, albumsOrPocketsOnlyInLibrary: 2), data: Data()))
        XCTAssertTrue(text.contains("Albums or pockets: 1 only in the file, 2 only in yours."))
    }

    func testAChangedFileConflictExplainsTheChange() {
        let text = message(.conflict(conflict(songsOnlyInFile: ["Song A"], reason: .changedSinceImport), data: Data()))
        XCTAssertTrue(text.hasPrefix("\"Kwanzaa Set\" came from this file before, and the file has changed since."))
    }

    func testAlreadyInAndNothingNewSayWhatHappened() {
        XCTAssertEqual(message(.alreadyIn(ref)), "\"Kwanzaa Set\" is already in your library. Nothing was changed.")
        XCTAssertEqual(message(.nothingNew), "Nothing new was added from this collections file.")
        XCTAssertEqual(CollectionImportNotices.title(for: CollectionImportNotice(kind: .nothingNew)), "Nothing new")
        XCTAssertEqual(CollectionImportNotices.title(for: CollectionImportNotice(kind: .alreadyIn(ref))), "Already in your library")
    }

    func testFailuresShowTheirOwnPlainMessage() {
        XCTAssertEqual(message(.failed("This isn't a PocketDJ playlist or pocket file.")), "This isn't a PocketDJ playlist or pocket file.")
        XCTAssertEqual(CollectionImportNotices.title(for: CollectionImportNotice(kind: .failed("x"))), "Can't import this file")
    }
}
