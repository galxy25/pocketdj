import XCTest
@testable import PocketDJ

/// The store's duplicate writes (docs/design/playlist-duplicates.md §7.3, §8). Groups are built from a parsed value,
/// so no file is read here. Each test here fails without the fix it names (see the comments on the review items).
@MainActor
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
    override func setUp() async throws {
        try await super.setUp()
        CollectionsStore.versionActionsEnabled = true
    }

    override func tearDown() async throws {
        CollectionsStore.versionActionsEnabled = false
        try await super.tearDown()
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
        // Nothing of the library changed, so there is no undo that would not write the file over it (item 13). The
        // file's version is still stored (its entry is in the conflicts list).
        XCTAssertNil(undo)
        XCTAssertFalse(store.syncConflicts.isEmpty, "the file version is stored")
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

    // MARK: - Review items 1-8 (each test fails without its fix)

    /// Item 1: a plain library copy is readable (the round-trip check wraps the one collection in a document).
    func testAPlainLibraryCopyResolvesAndIsNotRefusedAsUnreadable() async {
        let (store, library, group) = fixture("readable")
        XCTAssertTrue(store.libraryVersion(kind: .playlist, id: library.id)?.readable ?? false)
        let outcome = await store.resolve(group, .keep(version: "file"))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
    }

    /// Items 3 and 4: the merged pocket is kept (not the library's copy of it), and a switch on in either copy stays on.
    func testAMergedPocketKeepsItsStricterSwitchFromTheFile() async {
        let (store, library, file, filePocket) = richFixture("pocket-switch")
        var fp = filePocket
        fp.blackOnly = true
        let outcome = await store.resolve(group(store, library, file: file, pockets: [fp]),
                                          .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(store.pockets.first { $0.name == "Dance" }?.blackOnly, true)
    }

    /// Item 8: a song the library has in one chapter, and the file has in another, is one song, not two.
    func testASongMovedToAnotherChapterIsNotAddedTwice() async {
        let store = CollectionsStore(fileURL: tempURL("moved-chapter"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        var file = filePlaylist(nodes: [])
        file.sequences = [
            PlaylistNode(nodeId: "fa", kind: .sequence, name: "Main", children: []),
            PlaylistNode(nodeId: "fb", kind: .sequence, name: "Encore",
                         children: [PlaylistNode(nodeId: "fs", kind: .song, songId: songId(1))]),
        ]
        let outcome = await store.resolve(group(store, library.id, file: file), .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(songs(store.playlist(library.id)).filter { $0 == songId(1) }.count, 1)
    }

    /// Item B: a song the file moved to another chapter is one song, and the file's note and larger repeat count stay on
    /// the library's node. Fails if the skipped copy's note and repeat are dropped.
    func testAMovedChapterKeepsTheOtherCopysNoteAndRepeat() async {
        let store = CollectionsStore(fileURL: tempURL("moved-note"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        var base = store.playlist(library.id)!
        base.sequences = [
            PlaylistNode(nodeId: "ca", kind: .sequence, name: "Main", children: []),
            PlaylistNode(nodeId: "cb", kind: .sequence, name: "Encore",
                         children: [PlaylistNode(nodeId: "sb", kind: .song, songId: songId(1))]),
        ]
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: base), at: now - 4000)
        var moved = PlaylistNode(nodeId: "fs", kind: .song, songId: songId(1))
        moved.note = "moved note"
        moved.repeatCount = 2
        var file = filePlaylist(nodes: [])
        file.sequences = [PlaylistNode(nodeId: "fa", kind: .sequence, name: "Main", children: [moved])]
        let outcome = await store.resolve(group(store, library.id, file: file), .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        let nodes = (store.playlist(library.id)?.sequences ?? []).flatMap { $0.children ?? [] }.filter { $0.songId == songId(1) }
        XCTAssertEqual(nodes.count, 1, "one song, not two")
        XCTAssertEqual(nodes.first?.note, "moved note")
        XCTAssertEqual(nodes.first?.repeatCount, 2)
    }

    /// Item B: the base holds a song once, in Encore; the file holds it in Main and in Encore. Same-chapter matches are
    /// spent first, so the file keeps two copies whatever the chapter order. Fails if Main's copy takes the one budget.
    func testAMemberInTwoChaptersOfTheFileStaysTwo() async {
        let store = CollectionsStore(fileURL: tempURL("two-chapters"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        var base = store.playlist(library.id)!
        base.sequences = [
            PlaylistNode(nodeId: "ca", kind: .sequence, name: "Main", children: []),
            PlaylistNode(nodeId: "cb", kind: .sequence, name: "Encore",
                         children: [PlaylistNode(nodeId: "sb", kind: .song, songId: songId(1))]),
        ]
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: base), at: now - 4000)
        var file = filePlaylist(nodes: [])
        file.sequences = [
            PlaylistNode(nodeId: "fa", kind: .sequence, name: "Main",
                         children: [PlaylistNode(nodeId: "fs1", kind: .song, songId: songId(1))]),
            PlaylistNode(nodeId: "fb", kind: .sequence, name: "Encore",
                         children: [PlaylistNode(nodeId: "fs2", kind: .song, songId: songId(1))]),
        ]
        let outcome = await store.resolve(group(store, library.id, file: file), .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(songs(store.playlist(library.id)).filter { $0 == songId(1) }.count, 2)
    }

    /// Item C: an undo that overwrites a child pocket the collection no longer references first stores that pocket's live
    /// copy, so its content is not lost. Fails if the overwritten pocket is not stored.
    func testAnUndoStoresTheChildPocketItOverwritesEvenWhenNoLongerReferenced() {
        let store = CollectionsStore(fileURL: tempURL("overwrite-stored"))
        let child = store.createPocket("Dance", songIds: [songId(1)])
        let library = store.createPlaylist("Mix", songIds: [songId(9)])
        var p = store.playlist(library.id)!
        p.sequences[0].children = (p.sequences[0].children ?? []) + [PlaylistNode(nodeId: "pk", kind: .pocket, pocketId: child.id)]
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: p, pockets: [child]), at: now - 9000)
        guard let key = store.storeVersion(kind: .playlist, id: library.id,
                                           content: VersionContent(playlist: store.playlist(library.id)!, pockets: [child]),
                                           resolution: "kept", at: now - 5000) else { return XCTFail("stored") }
        // The child is edited (stamped before the version), then the playlist stops referencing it.
        var edited = store.pocket(child.id)!
        edited.songIds = [songId(3)]
        _ = store.replaceContents(kind: .pocket, id: child.id, with: VersionContent(pocket: edited), at: now - 9000)
        var unreferenced = store.playlist(library.id)!
        unreferenced.sequences[0].children = (unreferenced.sequences[0].children ?? []).filter { $0.pocketId == nil }
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: unreferenced), at: now - 8000)

        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertEqual(store.pocket(child.id)?.songIds, [songId(1)], "the undo puts the stored pocket back")
        let kept = store.syncConflicts.contains { entry in
            let o = entry.objectValue
            return o?["kind"]?.stringValue == "pockets" && o?["id"]?.stringValue == child.id
                && o?["reason"]?.stringValue == "version"
                && (o?["payload"]?.objectValue?["songIds"]?.arrayValue?.compactMap { $0.stringValue } ?? []) == [songId(3)]
        }
        XCTAssertTrue(kept, "the pocket's edited content is stored before it is overwritten")
    }

    /// Item D(1): a playlist that holds both pockets (the survivor's and the folded copy's) ends with one node for the survivor.
    /// Fails if the re-point leaves two nodes.
    func testAPlaylistHoldingBothPocketsEndsWithOneNode() async {
        let store = CollectionsStore(fileURL: tempURL("fold-both-nodes"))
        let a = store.createPocket("Dance", songIds: [songId(2)])
        let b = store.createPocket("Dance", songIds: [songId(2)])
        let playlist = store.createPlaylist("Mix", songIds: [songId(1)])
        var pl = store.playlist(playlist.id)!
        pl.sequences[0].children = (pl.sequences[0].children ?? []) + [
            PlaylistNode(nodeId: "na", kind: .pocket, pocketId: a.id),
            PlaylistNode(nodeId: "nb", kind: .pocket, pocketId: b.id),
        ]
        _ = store.replaceContents(kind: .playlist, id: playlist.id, with: VersionContent(playlist: pl), at: now)
        let group = DuplicateGroup(id: "pk", kind: .pocket, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .pocket, id: a.id)!,
                                              store.libraryCopyVersion(kind: .pocket, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        let pocketNodes = (store.playlist(playlist.id)?.sequences ?? []).flatMap { $0.children ?? [] }.filter { $0.kind == .pocket }
        XCTAssertEqual(pocketNodes.map(\.pocketId), [a.id], "one node for the survivor")
    }

    /// Item D(2)+(3): the survivor's own child list names neither itself nor the folded copy after the fold, and the undo
    /// restores the survivor's link to the folded copy. Fails if the survivor's list is not cleaned or not stored first.
    func testUndoOfAFoldLeavesAnUnrelatedPocketWhoseStoredVersionSharesTheStamp() async {
        let store = CollectionsStore(fileURL: tempURL("fold-stamp"))
        let a = store.createPocket("Dance", songIds: [songId(2)])
        let b = store.createPocket("Dance", songIds: [songId(2)])
        let c = store.createPocket("Other", songIds: [songId(3)])
        let group = DuplicateGroup(id: "pk", kind: .pocket, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .pocket, id: a.id)!,
                                              store.libraryCopyVersion(kind: .pocket, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        // An unrelated pocket with a stored version stamped with the same time as the fold.
        guard let foldAt = store.syncConflicts.compactMap(\.objectValue).first(where: { $0["from"] != nil })?["at"]?.numberValue
        else { return XCTFail("the fold stored no entry") }
        let original = store.pocket(c.id)!
        store.storeVersion(kind: .pocket, id: c.id, content: VersionContent(pocket: original), resolution: "replaced", at: foldAt)
        var renamed = original
        renamed.name = "Renamed"
        _ = store.replaceContents(kind: .pocket, id: c.id, with: VersionContent(pocket: renamed), at: now)

        XCTAssertNotNil(store.undoVersion(undoKey))
        XCTAssertEqual(store.pocket(c.id)?.name, "Renamed",
                       "undo restores only the folded survivor, never another collection's stored version")
    }

    func testAPocketFoldCleansTheSurvivorsChildListAndUndoRestoresTheLink() async {
        let store = CollectionsStore(fileURL: tempURL("fold-children"))
        let a = store.createPocket("Dance", songIds: [songId(2)])
        let b = store.createPocket("Dance", songIds: [songId(2)])
        var survivor = store.pocket(a.id)!
        survivor.childPocketIds = [b.id, a.id]
        _ = store.replaceContents(kind: .pocket, id: a.id, with: VersionContent(pocket: survivor), at: now)
        let group = DuplicateGroup(id: "pk", kind: .pocket, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .pocket, id: a.id)!,
                                              store.libraryCopyVersion(kind: .pocket, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        XCTAssertEqual(store.pocket(a.id)?.childPocketIds, [], "no self link, no link to the folded copy")
        XCTAssertEqual(store.undoVersion(undoKey), [])
        XCTAssertEqual(store.pocket(a.id)?.childPocketIds, [b.id, a.id],
                       "undo restores the survivor's child list exactly as it was before the fold")
    }

    /// Item E: a copy of a pocket made by keep both is a new pocket: no Apple Music link, and created now. Fails if the
    /// copy keeps the original's amPlaylistId or createdAt.
    func testAPocketCopyIsNewAndHasNoAppleMusicLink() {
        let store = CollectionsStore(fileURL: tempURL("copy-pocket"))
        var original = store.createPocket("Dance", songIds: [songId(1)])
        original.amPlaylistId = "p.AMPOCKET"
        original.createdAt = 5
        let content = VersionContent(pocket: original)
        let t = now
        guard let copyId = store.insertCopyRecords(kind: .pocket, content: content, name: "Dance (other version)", at: t) else {
            return XCTFail("no copy")
        }
        let copy = store.pocket(copyId)
        XCTAssertNil(copy?.amPlaylistId, "the Apple Music link belongs to the original")
        XCTAssertEqual(copy?.createdAt, t, "the copy is created now")
        XCTAssertEqual(copy?.songIds, [songId(1)])
    }

    /// A child pocket that a replace writes unchanged keeps its stamp; only a changed child is stamped now. Fails if every
    /// child is stamped with the write's time.
    func testAnUnchangedChildPocketKeepsItsStamp() {
        let store = CollectionsStore(fileURL: tempURL("unchanged-child"))
        let child = store.createPocket("Dance", songIds: [songId(1)])
        let library = store.createPlaylist("Mix", songIds: [songId(9)])
        let stamp = store.pocket(child.id)!.updatedAt
        let past = stamp - 1000
        var p = store.playlist(library.id)!
        p.sequences[0].children = (p.sequences[0].children ?? []) + [PlaylistNode(nodeId: "pk", kind: .pocket, pocketId: child.id)]
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: p, pockets: [store.pocket(child.id)!]), at: past)
        XCTAssertEqual(store.pocket(child.id)?.updatedAt, stamp, "the unchanged child keeps its stamp")
    }

    /// Item 5: a child pocket written by a replace is stamped with the write's time (so a sync does not take the old one).
    func testAChangedChildPocketIsStampedWhenItIsWritten() {
        let store = CollectionsStore(fileURL: tempURL("child-stamp"))
        let child = store.createPocket("Kid", songIds: [songId(1)])
        var parent = store.createPocket("Parent", songIds: [])
        parent.childPocketIds = [child.id]
        var changed = child
        changed.songIds = [songId(1), songId(2)]
        let t: Double = 1_000_000
        _ = store.replaceContents(kind: .pocket, id: parent.id, with: VersionContent(pocket: parent, pockets: [changed]), at: t)
        XCTAssertEqual(store.pocket(child.id)?.updatedAt, t)
        XCTAssertEqual(store.pocket(child.id)?.songIds.count, 2)
    }

    /// Item 6(b): undo of a version whose child was deleted since revives the child over its delete record, so its
    /// tombstone does not delete it again at the next sync.
    func testUndoRevivesAChildPocketDeletedSinceTheVersion() {
        let store = CollectionsStore(fileURL: tempURL("revive-child"))
        let child = store.createPocket("Kid", songIds: [songId(1)])
        var parent = store.createPocket("Parent", songIds: [])
        parent.childPocketIds = [child.id]
        let key = store.storeVersion(kind: .pocket, id: parent.id, content: VersionContent(pocket: parent, pockets: [child]),
                                     resolution: "replaced", at: now - 5000)!
        store.deletePocket(child.id)
        XCTAssertNotNil(store.syncTombstones["pockets"]?[child.id])
        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertNil(store.syncTombstones["pockets"]?[child.id], "the child is revived over its delete record")
        XCTAssertNotNil(store.pocket(child.id))
    }

    /// Item 6(a): a child pocket no longer referenced, but edited after the version, is kept as it is now.
    func testUndoKeepsAChildPocketEditedSinceTheVersionEvenWhenNoLongerReferenced() {
        let store = CollectionsStore(fileURL: tempURL("keep-edited-child"))
        let child = store.createPocket("Kid", songIds: [songId(1)])
        var parent = store.createPocket("Parent", songIds: [])
        parent.childPocketIds = [child.id]
        let key = store.storeVersion(kind: .pocket, id: parent.id, content: VersionContent(pocket: parent, pockets: [child]),
                                     resolution: "replaced", at: now - 5000)!
        var edited = child
        edited.songIds = [songId(1), songId(2)]
        _ = store.replaceContents(kind: .pocket, id: child.id, with: VersionContent(pocket: edited), at: now)
        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertEqual(store.pocket(child.id)?.songIds, [songId(1), songId(2)])
    }

    // MARK: - Review items 9-15 and the same-name fold

    /// Item 14: a stored version with the same payload but other pockets is a separate stored version (its own key), and
    /// the same version twice is still one entry. Fails without the pockets' key: both would share one key.
    func testAStoredVersionWithOtherPocketsIsASeparateVersion() {
        let store = CollectionsStore(fileURL: tempURL("dedupe-pockets"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        let p = filePlaylist(nodes: [])
        let at = now - 5000
        XCTAssertNotNil(store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: p),
                                           resolution: "kept", at: at))
        let child = Pocket(id: "pk_child", name: "Kid", songIds: [])
        let withPockets = VersionContent(playlist: p, pockets: [child])
        let second = store.storeVersion(kind: .playlist, id: library.id, content: withPockets, resolution: "kept", at: at)
        XCTAssertNotNil(second)
        XCTAssertNotEqual(second, store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: p),
                                                     resolution: "kept", at: at))
        XCTAssertEqual(store.syncConflicts.count, 2, "two versions, one entry each")
        XCTAssertEqual(store.storeVersion(kind: .playlist, id: library.id, content: withPockets, resolution: "kept", at: at),
                       second, "the same version again is the same entry")
        XCTAssertEqual(store.syncConflicts.count, 2)
    }

    /// Item 9: keep both on a stored version (a clash) adds the other version as "NAME (other version)" and records it.
    func testKeepBothOfAStoredVersionAddsTheOtherAsANamedCopy() async {
        let store = CollectionsStore(fileURL: tempURL("clash-keepboth"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let other = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                         PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        guard let key = store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: other),
                                           resolution: "kept", at: now - 5000) else { return XCTFail("stored") }
        let version = CollectionVersion(id: "version:" + key, origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: other))
        let group = DuplicateGroup(id: "clash", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version], importedFile: nil)
        let outcome = await store.resolve(group, .keepAll)
        guard case .done(let ref, _, _, _, _, _, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(ref.name, "Mix (other version)")
        XCTAssertEqual(store.playlists.count, 2)
        XCTAssertEqual(Set(songs(store.playlist(ref.id))), [songId(1), songId(3)], "the other version's songs")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)], "the library's are unchanged")
        XCTAssertTrue(store.syncConflicts.contains { $0.objectValue?["reason"]?.stringValue == "distinct" })
    }

    /// Item 12: keep both on a switch-only conflict makes a copy (the survivor is not its own copy).
    func testKeepBothOfASwitchOnlyConflictMakesACopy() async {
        let store = CollectionsStore(fileURL: tempURL("switch-only-keepboth"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var lp = store.playlist(library.id)!
        lp.importSourceId = "pls_x"
        lp.importFingerprint = "fp"
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: lp), at: now)
        var file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                        PlaylistNode(nodeId: "f2", kind: .song, songId: songId(2))])
        file.blackOnly = true
        let outcome = await store.resolve(group(store, library.id, file: file), .keepAll)
        guard case .done(let ref, _, _, _, _, _, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertNotEqual(ref.id, library.id)
        XCTAssertEqual(store.playlists.count, 2)
    }

    /// Item 13: keep the library, with a switch turned on from the other, then undo: the library comes back as it was
    /// (not the file written over it).
    func testKeepLibraryThenUndoPutsTheLibraryBackAsItWas() async {
        let store = CollectionsStore(fileURL: tempURL("keeplib-undo"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1)),
                                        PlaylistNode(nodeId: "f3", kind: .song, songId: songId(3))])
        file.blackOnly = true
        let outcome = await store.resolve(group(store, library.id, file: file), .keep(version: "library"))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let key = undo else { return XCTFail("expected an undo") }
        XCTAssertEqual(store.playlist(library.id)?.blackOnly, true)
        XCTAssertNotNil(store.undoVersion(key))
        XCTAssertNotEqual(store.playlist(library.id)?.blackOnly, true, "the switch goes back off")
        XCTAssertEqual(Set(songs(store.playlist(library.id))), [songId(1), songId(2)], "the library's songs, not the file's")
    }

    /// Item 15: a sync clash never forces a switch on the library copy (spec 5.8).
    /// A sync clash: a reason-less conflict entry (as the sync merge writes it), loaded through the cloud document. Its
    /// switches are not forced on the library copy (spec §5.8). Fails if the gate is widened to stored versions too.
    func testASyncClashDoesNotForceASwitchOnTheLibraryCopy() async throws {
        let store = CollectionsStore(fileURL: tempURL("clash-no-switch"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var clash = filePlaylist(id: library.id, nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1))])
        clash.blackOnly = true
        XCTAssertTrue(store.applyCloudDocument(try clashDocument(store.playlist(library.id)!, clash: clash, at: now - 5000)))
        guard let entry = store.syncConflicts.first else { return XCTFail("the clash was not loaded") }
        let key = CollectionsSyncMerge.conflictKey(entry)
        let version = CollectionVersion(id: "version:" + key, origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: clash))
        let group = DuplicateGroup(id: "clash", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version], importedFile: nil)
        let outcome = await store.resolve(group, .keep(version: "library"))
        guard case .done(_, _, _, _, _, let kept, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertNotEqual(store.playlist(library.id)?.blackOnly, true)
        XCTAssertEqual(kept, [])
    }

    /// A stored version (reason "version") keeps the stricter-switch rule: its black switch is carried to the library.
    func testAStoredVersionKeepsTheStricterSwitchRule() async {
        let store = CollectionsStore(fileURL: tempURL("stored-switch"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var other = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1))])
        other.blackOnly = true
        guard let key = store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: other),
                                           resolution: "kept", at: now - 5000) else { return XCTFail("stored") }
        let version = CollectionVersion(id: "version:" + key, origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: other))
        let group = DuplicateGroup(id: "stored", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version], importedFile: nil)
        let outcome = await store.resolve(group, .keep(version: "library"))
        guard case .done(_, _, _, _, _, let kept, _) = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertEqual(kept, ["blackOnly"])
        XCTAssertEqual(store.playlist(library.id)?.blackOnly, true)
    }

    /// Item 10: resolving a sync clash settles it (its entry gets a resolvedAt and the resolution). Fails if the clash is
    /// not settled by resolve.
    func testSettlingAClashMarksItResolved() async throws {
        let store = CollectionsStore(fileURL: tempURL("settle-clash"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        let clash = filePlaylist(id: library.id, nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1))])
        XCTAssertTrue(store.applyCloudDocument(try clashDocument(store.playlist(library.id)!, clash: clash, at: now - 5000)))
        guard let entry = store.syncConflicts.first else { return XCTFail("the clash was not loaded") }
        XCTAssertNil(entry.objectValue?["resolvedAt"], "open before it is resolved")
        let key = CollectionsSyncMerge.conflictKey(entry)
        let version = CollectionVersion(id: "version:" + key, origin: .conflict(key: key), collectionId: library.id,
                                        content: VersionContent(playlist: clash))
        let group = DuplicateGroup(id: "clash", kind: .playlist, reason: .syncClash, survivorId: library.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: library.id)!, version], importedFile: nil)
        let outcome = await store.resolve(group, .keep(version: "library"))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        let settled = store.syncConflicts.first { CollectionsSyncMerge.conflictKey($0) == key }
        XCTAssertNotNil(settled?.objectValue?["resolvedAt"], "the clash is settled")
        XCTAssertEqual(settled?.objectValue?["resolution"]?.stringValue, "kept")
    }

    /// Item 11: a song the library holds now is not subtracted, even when a removal record for it exists from an earlier
    /// replace (addNode writes no member record, so the removal is still on file). Fails if the subtraction ignores
    /// what the library holds.
    func testASongTheLibraryHoldsNowIsNotSubtracted() async {
        let store = CollectionsStore(fileURL: tempURL("subtract-held"))
        let library = store.createPlaylist("Mix", songIds: [songId(1), songId(2)])
        var without = store.playlist(library.id)!
        without.sequences[0].children = (without.sequences[0].children ?? []).filter { $0.songId != songId(2) }
        _ = store.replaceContents(kind: .playlist, id: library.id, with: VersionContent(playlist: without), at: now - 4000)
        let sequenceId = store.playlist(library.id)!.sequences[0].nodeId
        store.addNode(PlaylistNode(nodeId: "n2", kind: .song, songId: songId(2)), toPlaylist: library.id, sequenceId: sequenceId)
        XCTAssertTrue(songs(store.playlist(library.id)).contains(songId(2)))

        let file = filePlaylist(nodes: [PlaylistNode(nodeId: "f1", kind: .song, songId: songId(1))])
        let outcome = await store.resolve(group(store, library.id, file: file), .merge(baseVersion: "file", putBackRemoved: false))
        guard case .done = outcome else { return XCTFail("expected done, got \(outcome)") }
        XCTAssertTrue(songs(store.playlist(library.id)).contains(songId(2)), "the library holds song 2 now, so it stays")
    }

    /// A same-name playlist fold moves the folded copy's setlists to the survivor; undo moves them back.
    func testAPlaylistFoldMovesItsSetlistAndUndoMovesItBack() async throws {
        let store = CollectionsStore(fileURL: tempURL("fold-setlist"))
        let a = store.createPlaylist("Mix", songIds: [songId(1)])
        let b = store.createPlaylist("Mix", songIds: [songId(2)])
        let setlist = Setlist(id: "sl_1", playlistId: b.id, name: "Set", seed: "seed")
        var doc = CollectionsDocument()
        doc.playlists = [store.playlist(a.id)!, store.playlist(b.id)!]
        doc.setlists = [setlist]
        XCTAssertTrue(store.applyCloudDocument(try CollectionsCodec.encode(doc)))
        let group = DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: a.id)!,
                                              store.libraryCopyVersion(kind: .playlist, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        XCTAssertEqual(store.setlists.first { $0.id == "sl_1" }?.playlistId, a.id)
        XCTAssertEqual(store.undoVersion(undoKey), [])
        XCTAssertEqual(store.setlists.first { $0.id == "sl_1" }?.playlistId, b.id)
    }

    /// A pocket fold re-points each playlist node and each parent's child list at the survivor; undo points them back.
    func testAPocketFoldRepointsPlaylistNodesAndChildPocketsAndUndoRestoresThem() async {
        let store = CollectionsStore(fileURL: tempURL("fold-pocket"))
        let dA = store.createPocket("Dance", songIds: [songId(2)])
        let dB = store.createPocket("Dance", songIds: [songId(2)])
        let parent = store.createPocket("Parent", songIds: [])
        var pp = store.pocket(parent.id)!
        pp.childPocketIds = [dB.id]
        _ = store.replaceContents(kind: .pocket, id: parent.id, with: VersionContent(pocket: pp), at: now)
        let playlist = store.createPlaylist("Mix", songIds: [songId(1)])
        var pl = store.playlist(playlist.id)!
        pl.sequences[0].children = (pl.sequences[0].children ?? []) + [PlaylistNode(nodeId: "pk", kind: .pocket, pocketId: dB.id)]
        _ = store.replaceContents(kind: .playlist, id: playlist.id, with: VersionContent(playlist: pl), at: now)

        let group = DuplicateGroup(id: "pk", kind: .pocket, reason: .sameName, survivorId: dA.id,
                                   versions: [store.libraryVersion(kind: .pocket, id: dA.id)!,
                                              store.libraryCopyVersion(kind: .pocket, id: dB.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        XCTAssertNil(store.pocket(dB.id))
        XCTAssertTrue(store.playlist(playlist.id)?.sequences.first?.children?.contains { $0.pocketId == dA.id } ?? false)
        XCTAssertEqual(store.pocket(parent.id)?.childPocketIds, [dA.id])

        XCTAssertEqual(store.undoVersion(undoKey), [])
        XCTAssertNotNil(store.pocket(dB.id))
        XCTAssertTrue(store.playlist(playlist.id)?.sequences.first?.children?.contains { $0.pocketId == dB.id } ?? false)
        XCTAssertEqual(store.pocket(parent.id)?.childPocketIds, [dB.id])
    }

    /// The merge changes the survivor AND the survivor lists the folded copy as a child: one version of the survivor is
    /// stored, the one from before the merge, and undo restores exactly that. Fails when the fold also stores the merged
    /// content (the two then compete, and the list order decides which one undo leaves).
    func testAPocketFoldThatChangesTheSurvivorStoresItOnceAndUndoRestoresItsOldSongs() async {
        let store = CollectionsStore(fileURL: tempURL("fold-once"))
        let a = store.createPocket("Dance", songIds: [songId(1)])
        let b = store.createPocket("Dance", songIds: [songId(2)])
        var survivor = store.pocket(a.id)!
        survivor.childPocketIds = [b.id]
        _ = store.replaceContents(kind: .pocket, id: a.id, with: VersionContent(pocket: survivor), at: now)
        let group = DuplicateGroup(id: "pk", kind: .pocket, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .pocket, id: a.id)!,
                                              store.libraryCopyVersion(kind: .pocket, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        XCTAssertEqual(Set(store.pocket(a.id)?.songIds ?? []), [songId(1), songId(2)])
        let marked = store.syncConflicts.filter { $0.objectValue?["foldPair"]?.stringValue == b.id }
        XCTAssertEqual(marked.count, 1, "the survivor is stored once, as it was before the merge")

        XCTAssertEqual(store.undoVersion(undoKey), [])
        XCTAssertEqual(store.pocket(a.id)?.songIds, [songId(1)])
        XCTAssertEqual(store.pocket(a.id)?.childPocketIds, [b.id])
        XCTAssertEqual(store.pocket(b.id)?.songIds, [songId(2)])
    }

    /// Item A: the undo key the CLI prints is a 12-hex handle of the stored version's conflict key. It names that version,
    /// and an unknown handle names none. Fails if the handle is not derived from the key or is not looked up.
    func testAnUndoHandleNamesItsVersionAndAnUnknownOneNamesNone() throws {
        let store = CollectionsStore(fileURL: tempURL("undo-handle"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        let key = try XCTUnwrap(store.storeVersion(kind: .playlist, id: library.id, content: VersionContent(playlist: filePlaylist(nodes: [])),
                                                   resolution: "kept", at: now - 5000))
        let handle = CollectionsStore.undoHandle(for: key)
        XCTAssertEqual(handle.count, 12)
        XCTAssertEqual(try store.undoKey(forHandle: handle), key)
        XCTAssertEqual(try store.undoKey(forHandle: handle.uppercased()), key, "the handle is case-insensitive")
        XCTAssertThrowsError(try store.undoKey(forHandle: "000000000000")) { error in
            XCTAssertEqual(error as? UndoHandleError, .unknown)
        }
    }

    /// A re-save of the same version replaces its entry: the stamp and resolvedAt are the latest save's. Fails if the first
    /// save's stamp is kept.
    func testAResaveOfTheSameVersionCarriesTheLatestStamp() {
        let store = CollectionsStore(fileURL: tempURL("resave"))
        let library = store.createPlaylist("Mix", songIds: [songId(1)])
        let content = VersionContent(playlist: filePlaylist(nodes: []))
        let first = store.storeVersion(kind: .playlist, id: library.id, content: content, resolution: "kept", at: 1000)
        let second = store.storeVersion(kind: .playlist, id: library.id, content: content, resolution: "kept", at: 2000)
        XCTAssertEqual(first, second, "the same version has the same key")
        XCTAssertEqual(store.syncConflicts.count, 1)
        XCTAssertEqual(store.syncConflicts.first?.objectValue?["resolvedAt"]?.numberValue, 2000)
        XCTAssertEqual(store.syncConflicts.first?.objectValue?["at"]?.numberValue, 2000)
    }

    /// The version group exposes which entries are sync clashes: a conflict entry that is not stored is a clash, a stored
    /// version and a library copy are not. Fails if isClash is not derived from the origin and the stored flag.
    func testOnlyAnUnstoredConflictEntryIsAClash() {
        let clash = CollectionVersion(id: "c", origin: .conflict(key: "k"), collectionId: "x", content: VersionContent())
        let stored = CollectionVersion(id: "s", origin: .conflict(key: "k"), collectionId: "x", content: VersionContent(),
                                       isStored: true)
        let library = CollectionVersion(id: "l", origin: .library, collectionId: "x", content: VersionContent())
        XCTAssertTrue(clash.isClash)
        XCTAssertFalse(stored.isClash)
        XCTAssertFalse(library.isClash)
        XCTAssertTrue(DuplicateGroup(id: "g", kind: .playlist, reason: .syncClash, survivorId: "x",
                                     versions: [library, clash], importedFile: nil).hasSyncClash)
    }

    /// The cloud document that carries one clash: the library copy, and the conflict entry for the other version.
    private func clashDocument(_ library: Playlist, clash: Playlist, at t: Double) throws -> Data {
        let payload = try SyncJSON.parse(JSONEncoder().encode(clash))
        var doc = CollectionsDocument()
        doc.playlists = [library]
        doc.conflicts = [.object(["kind": .string("playlists"), "id": .string(library.id), "at": .number(t), "payload": payload])]
        return try CollectionsCodec.encode(doc)
    }

    /// Two live copies that share a name: the second is folded into the survivor (its songs, and a version entry with
    /// `from`). The undo brings it back under its own id and puts the survivor back as it was.
    func testTwoLivePlaylistsWithOneNameFoldTheOtherIntoTheSurvivor() async {
        let store = CollectionsStore(fileURL: tempURL("same-name-fold"))
        let a = store.createPlaylist("Mix", songIds: [songId(1)])
        let b = store.createPlaylist("Mix", songIds: [songId(2)])
        let group = DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: a.id,
                                   versions: [store.libraryVersion(kind: .playlist, id: a.id)!,
                                              store.libraryCopyVersion(kind: .playlist, id: b.id)!],
                                   importedFile: nil)
        let outcome = await store.resolve(group, .merge(baseVersion: "library", putBackRemoved: false))
        guard case .done(_, _, _, _, _, _, let undo) = outcome, let undoKey = undo else {
            return XCTFail("expected done with an undo, got \(outcome)")
        }
        XCTAssertEqual(Set(songs(store.playlist(a.id))), [songId(1), songId(2)])
        XCTAssertNil(store.playlist(b.id), "the second copy is folded away")
        XCTAssertEqual(store.undoVersion(undoKey), [])
        XCTAssertEqual(Set(songs(store.playlist(b.id))), [songId(2)], "undo brings the second copy back under its id")
        XCTAssertEqual(Set(songs(store.playlist(a.id))), [songId(1)], "the survivor is back as it was")
    }
}
