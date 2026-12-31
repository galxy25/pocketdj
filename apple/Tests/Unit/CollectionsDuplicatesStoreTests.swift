import XCTest
@testable import PocketDJ

/// The store's duplicate writes (docs/design/playlist-duplicates.md §7.3, §8). Groups are built from a parsed value,
/// so no file is read here. Each test here fails without the fix it names (see the comments on the review items).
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

    private var now: Double { Date().timeIntervalSince1970 * 1000 }

    private func songs(_ playlist: Playlist?) -> [String] {
        (playlist?.sequences ?? []).flatMap { $0.children ?? [] }.compactMap(\.songId)
    }

    /// A playlist in the shape a duplicate group's file has: one chapter, the given nodes, and a name.
    private func filePlaylist(id: String = "pl_filecopy", name: String = "Mix", chapterId: String = "fc",
                              nodes: [PlaylistNode]) -> Playlist {
        var p = Playlist(id: id, name: name, sequences: [PlaylistNode(nodeId: chapterId, kind: .sequence, name: "Main",
                                                                      children: nodes)])
        p.createdAt = 5
        p.importSourceId = "pls_x"
        p.importFingerprint = "fp"
        return p
    }

    /// The group for a playlist file that conflicts with the library copy `libraryId`, as the importer builds it.
    private func group(_ store: CollectionsStore, _ libraryId: String, file: Playlist, pockets: [Pocket] = []) -> DuplicateGroup {
        let libraryVersion = store.libraryVersion(kind: .playlist, id: libraryId)!
        let parsed = ParsedCollectionImport(kind: .playlist, name: file.name, sourceId: "pls_x", fingerprint: "fp",
                                            songIds: [], memberKeys: [], playlist: file, pocket: nil, pockets: pockets,
                                            items: PortableItems.Payload())
        let fileVersion = CollectionVersion(id: "file", origin: .importedFile, collectionId: nil,
                                            content: VersionContent(playlist: file, pockets: pockets,
                                                                    items: PortableItems.Payload()))
        return DuplicateGroup(id: "g", kind: .playlist, reason: .importConflict, survivorId: libraryId,
                              versions: [libraryVersion, fileVersion], importedFile: parsed)
    }

    /// A library playlist with songs 1 and 2, and an import group whose file has songs 1 and 3.
    private func fixture(_ tag: String) -> (CollectionsStore, Playlist, DuplicateGroup) {
        let store = CollectionsStore(fileURL: tempURL(tag))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                        PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        return (store, library, group(store, library.id, file: file))
    }

    /// The library playlist of the rich fixture: a song, a pocket node (pocket "Dance"), an Apple Music id and
    /// the clean switch on. The file has the same pocket under another id, a black switch, and one new song.
    private func richFixture(_ tag: String) -> (CollectionsStore, libraryId: String, file: Playlist, filePocket: Pocket) {
        let store = CollectionsStore(fileURL: tempURL(tag))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let dance = store.createPocket("Dance", songIds: [songId(2)])
        var p = store.playlist(library.id)!
        p.amPlaylistId = "p.AM1"
        p.cleanOnly = true
        p.sequences[0].children = (p.sequences[0].children ?? []) + [PlaylistNode(nodeId: "lp", kind: .pocket, pocketId: dance.id)]
        store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: p, pockets: [dance]), at: now)
        store.save()

        var file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                        PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3)),
                                        PlaylistNode(nodeId: "fp", kind: .pocket, pocketId: "pf")])
        file.blackOnly = true
        let filePocket = Pocket(id: "pf", name: "Dance", songIds: [songId(2)])
        return (store, library.id, file, filePocket)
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

    /// Review item 1: a replaced chapter is removed with the member keys this write saw in it (seenMembers), and the
    /// count is the songs that really went away, not the removal records.
    func testRemovedChapterCarriesItsSeenMembersAndTheCountIsOnlyTheSongsGone() {
        let store = CollectionsStore(fileURL: tempURL("chapter"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let chapterId = store.playlist(library.id)!.sequences[0].nodeId
        let newChapter = PlaylistNode(nodeId: "other", kind: .sequence, name: "Other",
                                      children: [PlaylistNode(nodeId: "n1", kind: .song, songId: songId(1))])
        var p = store.playlist(library.id)!
        p.sequences = [newChapter]
        let gone = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: p), at: now)
        XCTAssertEqual(gone, 1, "song 2 really went away; song 1 did not")
        let chapterRecord = store.syncMemberRecords["playlists/\(library.id)/sequences"]?.values.first { !$0.present }
        XCTAssertNotNil(chapterRecord, "the removed chapter has a removal record")
        XCTAssertNotNil(chapterRecord?.seenMembers, "a removed chapter records the members it held")
        XCTAssertNotEqual(chapterId, "other")
    }

    /// Review item 1 end to end: keeping the file keeps the survivor's chapter id, so the next sync does not see the
    /// chapter as removed and re-added.
    func testKeepFileKeepsTheSurvivorsChapterIdAndCountsOnlyRealRemovals() async {
        let (store, library, group) = fixture("keepids")
        let chapterId = store.playlist(library.id)!.sequences[0].nodeId
        let outcome = await store.resolve(group, .keep(version: "file"))
        guard case .done(_, _, let removed, _, _, _, let undo) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertNotNil(undo)
        XCTAssertEqual(removed, 1, "only song 2 went away")
        XCTAssertEqual(store.playlist(library.id)?.sequences[0].nodeId, chapterId)
    }

    /// Review item 2: keep-file starts from the library object. Its own fields stay; only content comes from the file.
    func testKeepFileKeepsTheLibrarysOwnFieldsAndTheSwitchesOnInEither() async {
        let (store, libraryId, file, pocket) = richFixture("shell")
        let createdAt = store.playlist(libraryId)!.createdAt
        let g = group(store, libraryId, file: file, pockets: [pocket])
        let outcome = await store.resolve(g, .keep(version: "file"))
        guard case .done(_, _, _, _, _, let kept, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        let p = store.playlist(libraryId)!
        XCTAssertEqual(p.amPlaylistId, "p.AM1", "the library's Apple Music id is not the file's to drop")
        XCTAssertEqual(p.cleanOnly, true, "clean on in the library stays on")
        XCTAssertEqual(p.blackOnly, true, "black on in the file is on")
        XCTAssertTrue(kept.contains("cleanOnly"))
        XCTAssertEqual(p.createdAt, createdAt, "the library's created date is kept")
    }

    /// Review item 3: pockets map by content, so a file's pocket becomes the library's pocket, and a second run of the
    /// same merge changes nothing, writes nothing, and stores no second version.
    func testRunningTheSameMergeTwiceChangesNothingTheSecondTime() async {
        let (store, libraryId, file, pocket) = richFixture("twice")
        let first = await store.resolve(group(store, libraryId, file: file, pockets: [pocket]),
                                        .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, let added, _, _, _, _, let undo) = first else { return XCTFail("expected done, got \(first)") }
        XCTAssertEqual(added, 1, "song 3 is new; the pocket and song 1 are already here")
        XCTAssertNotNil(undo)
        let p = store.playlist(libraryId)!
        XCTAssertEqual(p.amPlaylistId, "p.AM1")
        XCTAssertEqual(p.cleanOnly, true)
        XCTAssertEqual(p.blackOnly, true, "the strictest setting wins")
        XCTAssertEqual(store.pockets.filter { $0.name == "Dance" }.count, 1, "the file's pocket is the library's")

        let contentAfterFirst = store.libraryVersion(kind: .playlist, id: libraryId)!.contentKey
        let conflictsAfterFirst = store.syncConflicts.count
        let second = await store.resolve(group(store, libraryId, file: file, pockets: [pocket]),
                                         .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, let added2, _, _, _, _, let undo2) = second else { return XCTFail("expected done, got \(second)") }
        XCTAssertEqual(added2, 0)
        XCTAssertNil(undo2, "a merge that changes nothing stores no version")
        XCTAssertEqual(store.libraryVersion(kind: .playlist, id: libraryId)!.contentKey, contentAfterFirst)
        XCTAssertEqual(store.syncConflicts.count, conflictsAfterFirst)
    }

    /// Review item 4: an undo stores the current contents first, and keeps a child pocket changed after the entry's
    /// `at` (reporting its id) instead of overwriting it.
    func testUndoAfterALaterEditKeepsTheNewerChildPocketAndStoresWhatItReplaced() {
        let store = CollectionsStore(fileURL: tempURL("undo-child"))
        let child = store.createPocket("Child", songIds: [songId(2)])
        var root = store.createPocket("Root", songIds: [songId(1)])
        root.childPocketIds = [child.id]
        let t1 = now
        store.replaceContents(kind: .pocket, id: root.id, with: VersionContent(pocket: root, pockets: [child]), at: t1)
        let key = store.storeVersion(kind: .pocket, id: root.id, content: VersionContent(pocket: root, pockets: [child]),
                                     resolution: "kept", at: t1)
        XCTAssertNotNil(key)

        var newer = child
        newer.songIds = [songId(2), songId(3)]
        newer.updatedAt = t1 + 1_000
        var renamed = store.pocket(root.id)!
        renamed.name = "Renamed"
        store.replaceContents(kind: .pocket, id: root.id, with: VersionContent(pocket: renamed, pockets: [newer]), at: t1 + 1_000)
        store.save()

        let kept = store.undoVersion(key!)
        XCTAssertEqual(kept, [child.id], "the child changed after the entry is kept, and reported")
        XCTAssertEqual(store.pocket(root.id)?.name, "Root")
        XCTAssertEqual(Set(store.pocket(child.id)?.songIds ?? []), [songId(2), songId(3)])
        XCTAssertTrue(store.syncConflicts.contains { $0.objectValue?["resolution"]?.stringValue == "replaced" },
                      "the contents the undo replaced are stored as a version")
    }

    func testMergeAndReplaceAreRefusedWhenVersionActionsAreOff() async {
        let (store, library, group) = fixture("off")
        CollectionsStore.versionActionsEnabled = false
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        XCTAssertEqual(outcome, .disabled)
        XCTAssertEqual(songs(store.playlist(library.id)), [songId(1), songId(2)])
    }

    func testMergeFromLibraryAddsTheFileSongAndStoresTheLibraryCopyForUndo() async {
        let (store, library, group) = fixture("merge")
        let before = store.playlist(library.id)!
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(let ref, let added, _, _, _, _, let undo) = outcome else {
            return XCTFail("expected done, got \(outcome)")
        }
        XCTAssertEqual(ref.id, library.id)
        XCTAssertEqual(added, 1)
        XCTAssertEqual(store.playlists.count, 1, "the library copy is written into, never replaced by a new id")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2), songId(3)])
        guard let key = undo else { return XCTFail("merge stores the library version") }

        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertEqual(songs(store.playlist(library.id)), songs(before))
        XCTAssertEqual(store.playlist(library.id)?.name, before.name)
    }

    func testResolveRefusesWhenTheLibraryCopyMovedOnAndWritesNothing() async {
        let (store, library, group) = fixture("changed")
        store.renamePlaylist(library.id, "Renamed while the screen was open")
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(store.playlist(library.id)?.name, "Renamed while the screen was open")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
    }

    func testKeepFileStoresTheLibraryCopyAndUndoBringsItBack() async {
        let (store, library, group) = fixture("keepfile")
        let outcome = await store.resolve(group, .keep(version: "file"))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let key = undo else {
            return XCTFail("expected done with an undo key, got \(outcome)")
        }
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(3)])
        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
    }

    func testKeepLibraryWritesNothingToTheCollectionAndStoresTheFile() async {
        let (store, library, group) = fixture("keeplib")
        let outcome = await store.resolve(group, .keep(version: "library"))
        guard case .done(_, _, _, _, _, _, let undo) = outcome else { return XCTFail("expected done") }
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
        XCTAssertNotNil(undo, "the file version is stored so it can be brought back")
    }

    func testKeepAllAddsACopyAndRecordsTheTwoAsDistinct() async {
        let (store, library, group) = fixture("keepall")
        let outcome = await store.resolve(group, .keepAll)
        guard case .done(let ref, _, _, _, _, _, let undo) = outcome else { return XCTFail("expected done") }
        XCTAssertNil(undo)
        XCTAssertNotEqual(ref.id, library.id)
        XCTAssertEqual(store.playlists.count, 2)
        XCTAssertTrue(store.syncConflicts.contains { $0.objectValue?["reason"]?.stringValue == "distinct" })
    }

    /// Review item 9: a second keep-both of the same file adds nothing (the copy from the file is found by its source
    /// id and fingerprint).
    func testKeepAllTwiceAddsNothingTheSecondTime() async {
        let (store, _, group) = fixture("keepall2")
        let first = await store.resolve(group, .keepAll)
        guard case .done(let firstRef, _, _, _, _, _, _) = first else { return XCTFail("expected done") }
        let second = await store.resolve(group, .keepAll)
        guard case .done(let secondRef, let added, _, _, _, _, _) = second else { return XCTFail("expected done") }
        XCTAssertEqual(secondRef.id, firstRef.id)
        XCTAssertEqual(added, 0)
        XCTAssertEqual(store.playlists.count, 2)
    }

    /// Review addition a: a stored version (a replaced copy in `conflicts`) is a group too. Its other version comes
    /// from the stored entry, so the merge works without an import. Fails without the fix: resolve returned .changed.
    func testAStoredVersionMergesIntoTheLibraryThroughResolve() async {
        let store = CollectionsStore(fileURL: tempURL("stored-merge"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let other = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                         PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        guard let key = store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: other),
                                           resolution: "kept", at: now) else { return XCTFail("the version is stored") }
        let version = CollectionVersion(id: "version", origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: other))
        let group = DuplicateGroup(id: "stored", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, let added, _, _, _, _, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(added, 1)
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2), songId(3)])
    }

    /// Review addition a, the fingerprint: a stored version whose content moved on (the group's copy differs from the
    /// entry) is refused, and nothing is written. Fails without the fingerprint check.
    func testAStoredVersionWhoseContentMovedOnIsRefused() async {
        let store = CollectionsStore(fileURL: tempURL("stored-moved"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let stored = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                          PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        guard let key = store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: stored),
                                           resolution: "kept", at: now) else { return XCTFail("the version is stored") }
        let shown = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1))])
        let version = CollectionVersion(id: "version", origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: shown))
        let group = DuplicateGroup(id: "moved", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        XCTAssertEqual(outcome, .changed)
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)])
    }

    /// Review addition b: keeping the library copy turns on a switch that is on only in the other version, and the
    /// outcome says so. Fails without the carry: blackOnly stayed nil and settingsKept was empty.
    func testKeepLibraryTurnsOnTheSwitchTheOtherVersionHasAndSaysSo() async {
        let store = CollectionsStore(fileURL: tempURL("keep-lib-switch"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                        PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        file.blackOnly = true
        let outcome = await store.resolve(group(store, library.id, file: file), .keep(version: "library"))
        guard case .done(_, _, _, _, _, let kept, let undo) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(kept, ["blackOnly"])
        XCTAssertEqual(store.playlist(library.id)?.blackOnly, true)
        XCTAssertNotNil(undo, "the file's version is still stored so it can be brought back")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)], "the songs are the library's")
    }
}

