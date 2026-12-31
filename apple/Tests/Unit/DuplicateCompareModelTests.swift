import XCTest
@testable import PocketDJ

/// The Compare screen's model: rows, marks, flipping, the filter, the gate, the actions and their messages.
/// The store is a fake, so nothing is written.
@MainActor
final class DuplicateCompareModelTests: XCTestCase {

    // MARK: Fixtures

    private func sid(_ n: Int) -> String { String(format: "sng_%012x", n) }

    /// A playlist with one chapter per entry, each chapter a list of song numbers.
    private func playlist(_ id: String, _ name: String, chapters: [(String, [Int])], clean: Bool? = nil) -> Playlist {
        let sequences = chapters.enumerated().map { index, chapter in
            PlaylistNode(nodeId: "\(id)-seq\(index)", kind: .sequence, name: chapter.0,
                         children: chapter.1.enumerated().map { position, n in
                             PlaylistNode(nodeId: "\(id)-\(index)-\(position)", kind: .song, songId: sid(n))
                         })
        }
        var p = Playlist(id: id, name: name, sequences: sequences)
        p.cleanOnly = clean
        return p
    }

    private func songs(_ numbers: [Int], names: [Int: String] = [:]) -> PortableItems.Payload {
        PortableItems.Payload(songs: numbers.map {
            PortableItems.Song(id: sid($0), name: names[$0] ?? "Song \($0)", artist: "Artist", albumId: nil,
                               trackNumber: nil, year: nil, lengthMs: nil, bpm: nil, key: nil, camelot: nil,
                               appleMusicId: nil)
        }, albums: [])
    }

    private func group(library: Playlist, file: Playlist, fileItems: PortableItems.Payload = PortableItems.Payload()) -> DuplicateGroup {
        let lib = CollectionVersion(id: "library", origin: .library, collectionId: library.id,
                                    content: VersionContent(playlist: library), changedAt: 1_765_500_000_000)
        let imported = CollectionVersion(id: "file", origin: .importedFile, collectionId: nil,
                                         content: VersionContent(playlist: file, items: fileItems))
        return DuplicateGroup(id: "group", kind: .playlist, reason: .importConflict, survivorId: library.id,
                              versions: [lib, imported], importedFile: nil)
    }

    private func doneOutcome(added: Int = 0, undo: String? = nil, settingsKept: [String] = []) -> DuplicateOutcome {
        .done(CollectionRef(id: "pl_lib", kind: .playlist, name: "Mix"), added: added, removed: 0, leftOut: [],
              sameRecording: [], settingsKept: settingsKept, undo: undo)
    }

    private func model(_ group: DuplicateGroup, store: FakeDuplicateStore, enabled: Bool = true) -> DuplicateCompareModel {
        DuplicateCompareModel(group: group, store: store, actionsEnabled: enabled)
    }

    private func row(_ model: DuplicateCompareModel, _ n: Int) -> DuplicateCompareRow? {
        // Rows show the song's name once one is known, so find the row by its key (the id is "chapter|song:<id>|<n>").
        model.rows.first { $0.id.contains("song:\(sid(n))|") }
    }

    // MARK: Rows and marks

    func testMarksSayWhatIsOnlyHereAndWhatIsMissing() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1, 2, 3])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 3, 4])])
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())

        XCTAssertEqual(row(model, 1)?.words, "")
        XCTAssertEqual(row(model, 2)?.words, "Only here")
        XCTAssertEqual(row(model, 4)?.words, "Missing here")
        XCTAssertEqual(model.onlyHereCount, 1)
        XCTAssertEqual(model.missingHereCount, 1)
    }

    func testFlippingSwapsTheWordsAndKeepsEveryRowId() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1, 2, 3])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 3, 4])])
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())
        let idsBefore = model.rows.map(\.id)

        model.select(1)

        XCTAssertEqual(model.selected, 1)
        XCTAssertEqual(row(model, 2)?.words, "Missing here", "flipped: song 2 is now the one the other version lacks")
        XCTAssertEqual(row(model, 4)?.words, "Only here")
        XCTAssertEqual(Set(model.rows.map(\.id)), Set(idsBefore), "a flip must not move or rename any row")
    }

    func testStepWrapsBetweenTwoVersions() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [2])])
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())

        model.step(by: 1)
        XCTAssertEqual(model.selected, 1)
        model.step(by: 1)
        XCTAssertEqual(model.selected, 0)
    }

    func testDifferencesFilterKeepsAHeaderForEachChapterThatStillShows() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Arrivals", [1, 2]), ("Closing", [3])])
        let file = playlist("pl_file", "Mix", chapters: [("Arrivals", [1]), ("Closing", [3, 4])])
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())

        XCTAssertEqual(model.visibleRows.map(\.startsChapter), [true, false, true, false], "all songs: 4 rows")

        model.setFilter(.differences)

        XCTAssertEqual(model.visibleRows.map(\.title), [sid(2), sid(4)])
        XCTAssertEqual(model.visibleRows.map(\.startsChapter), [true, true], "each chapter that still shows gets its header")
    }

    func testNextDifferenceWrapsAtBothEnds() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1, 2, 3, 4])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 3])])
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())
        guard let first = row(model, 2)?.id, let second = row(model, 4)?.id else {
            return XCTFail("expected rows for songs 2 and 4")
        }

        XCTAssertEqual(model.nextDifference(after: nil, forward: true), first)
        XCTAssertEqual(model.nextDifference(after: first, forward: true), second)
        XCTAssertEqual(model.nextDifference(after: second, forward: true), first, "wraps to the start")
        XCTAssertEqual(model.nextDifference(after: first, forward: false), second, "wraps to the end")
    }

    func testTitlesUseTheLiveLibraryFirstAndTheFileForSongsOnlyInTheFile() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 4])])
        let store = FakeDuplicateStore()
        store.songs[sid(1)] = DuplicateLiveSong(name: "Live Name", artist: "Live Artist", appleMusicId: nil, explicit: false)
        let model = model(group(library: lib, file: file, fileItems: songs([1, 4], names: [1: "File Name", 4: "File Only"])),
                          store: store)

        XCTAssertEqual(row(model, 1)?.title, "Live Name")
        XCTAssertEqual(row(model, 1)?.detail, "Live Artist")
        XCTAssertEqual(row(model, 4)?.title, "File Only")
    }

    // MARK: The gate and the actions

    func testWithTheGateOffTheModelRefusesToAct() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [2])])
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome(added: 1, undo: "k1")
        let model = model(group(library: lib, file: file), store: store, enabled: false)

        XCTAssertFalse(model.canAct)
        await model.mergeUnique()
        await model.keepBoth()
        XCTAssertTrue(store.actions.isEmpty, "no store write while the gate is off")
    }

    func testMergeUniqueSendsTheLibraryAsBaseAndSaysWhatWasAdded() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 2])])
        let store = FakeDuplicateStore()
        store.library = CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                          content: VersionContent(playlist: lib))
        store.outcome = doneOutcome(added: 1, undo: "k1")
        let model = model(group(library: lib, file: file), store: store)

        XCTAssertTrue(model.canAct)
        await model.mergeUnique()

        XCTAssertEqual(store.actions, [.merge(baseVersion: "library", putBackRemoved: false)])
        XCTAssertEqual(model.message, "Merged. 1 song added.")
        XCTAssertEqual(model.undoKey, "k1")

        model.undo()
        XCTAssertEqual(store.undone, ["k1"])
        XCTAssertEqual(model.message, "Undone.")
        XCTAssertNil(model.undoKey)
    }

    func testAChangedVersionWritesNothingAndRefreshesTheCopyOnScreen() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [2])])
        let store = FakeDuplicateStore()
        store.outcome = .changed
        let renamed = playlist("pl_lib", "Renamed while open", chapters: [("Main", [1, 9])])
        store.library = CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                          content: VersionContent(playlist: renamed))
        let model = model(group(library: lib, file: file), store: store)

        await model.keepBoth()

        XCTAssertEqual(model.message, "This playlist changed while you were comparing. Have another look.")
        XCTAssertEqual(model.group.versions[0].content.playlist?.name, "Renamed while open")
    }

    func testKeepThisIsNotOfferedOnTheMergedTab() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [2])])
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome()
        let model = model(group(library: lib, file: file), store: store)

        model.showTab(.merged)
        await model.keepSelected()

        XCTAssertTrue(store.actions.isEmpty)
    }

    // MARK: Merged preview and the lines under the buttons

    func testMergePreviewSaysWhenASwitchStaysOnAndWhichVersionHasIt() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1, 2])], clean: true)
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())

        model.showTab(.merged)
        await model.loadPreview()

        XCTAssertEqual(model.preview?.settingLines, ["Clean only stays on. It is on in Imported file."])
        XCTAssertEqual(model.preview?.result.added, 1)
    }

    func testKeepBothIsOfferedOnAStoredVersionAndSaysNothingToUndoAfterKeepingTheLibrary() async {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let stored = playlist("pl_stored", "Mix", chapters: [("Main", [2])])
        let storedVersion = CollectionVersion(id: "stored", origin: .conflict(key: "k"), collectionId: nil,
                                              content: VersionContent(playlist: stored))
        let group = DuplicateGroup(id: "clash", kind: .playlist, reason: .syncClash, survivorId: "pl_lib",
                                   versions: [CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                                                content: VersionContent(playlist: lib)), storedVersion],
                                   importedFile: nil)
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome(undo: nil)
        let model = model(group, store: store)

        XCTAssertTrue(model.canAct)
        await model.keepBoth()

        XCTAssertEqual(store.actions, [.keepAll])
        XCTAssertNil(model.undoKey, "keep-library with no switch change has nothing to undo, so Undo is hidden")
    }

    /// A group whose other version is a sync clash (`isStored` false) or a stored version (`isStored` true).
    private func switchGroup(stored: Bool, otherClean: Bool) -> DuplicateGroup {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let other = playlist("pl_other", "Mix", chapters: [("Main", [1, 2])], clean: otherClean)
        let version = CollectionVersion(id: "stored", origin: .conflict(key: "k"), collectionId: "pl_lib",
                                        content: VersionContent(playlist: other), isStored: stored)
        return DuplicateGroup(id: "g", kind: .playlist, reason: .syncClash, survivorId: "pl_lib",
                              versions: [CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                                           content: VersionContent(playlist: lib)), version],
                              importedFile: nil)
    }

    func testAStoredVersionShowsTheStricterSwitchStaysOnInThePreviewAndTheKeepLine() async {
        let model = model(switchGroup(stored: true, otherClean: true), store: FakeDuplicateStore())

        model.showTab(.merged)
        await model.loadPreview()

        XCTAssertEqual(model.preview?.settingLines, ["Clean only stays on. It is on in Stored version."])
        XCTAssertTrue(model.keepLine.contains("Clean only stays on. It is on in Stored version."), "got: \(model.keepLine)")
    }

    func testASyncClashForcesNoSwitchSoNoStaysOnLineInThePreviewOrTheKeepLine() async {
        let model = model(switchGroup(stored: false, otherClean: true), store: FakeDuplicateStore())

        model.showTab(.merged)
        await model.loadPreview()

        XCTAssertEqual(model.preview?.settingLines, [])
        XCTAssertFalse(model.keepLine.contains("stays on"), "got: \(model.keepLine)")
    }

    /// Two live copies with one name: the survivor is "library", the other is "copy:pl_copy" (one song).
    private func sameNameGroup() -> DuplicateGroup {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let copy = playlist("pl_copy", "Mix", chapters: [("Main", [2])])
        return DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: "pl_lib",
                              versions: [CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                                           content: VersionContent(playlist: lib)),
                                         CollectionVersion(id: "copy:pl_copy", origin: .library, collectionId: "pl_copy",
                                                           content: VersionContent(playlist: copy))],
                              importedFile: nil)
    }

    func testKeepThisInASameNameGroupWaitsForAConfirmationThatNamesTheCopy() async {
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome()
        let model = model(sameNameGroup(), store: store)

        XCTAssertTrue(model.confirmsRemoval)
        await model.keepSelected()
        XCTAssertTrue(store.actions.isEmpty, "nothing is removed before the confirmation")
        XCTAssertEqual(model.pendingRemoval, .keep(version: "library"))
        XCTAssertEqual(model.removedCopy?.name, "Mix")
        XCTAssertEqual(model.removedCopy?.songs, 1)

        await model.confirmRemoval()
        XCTAssertEqual(store.actions, [.keep(version: "library")])
        XCTAssertNil(model.pendingRemoval)
        XCTAssertEqual(model.message, "Kept this version. Removed the copy \"Mix\" (1 song). Undo brings it back.")
    }

    /// Fails when a change of what is on screen leaves the old question open: confirming would then run the earlier choice.
    func testTheRemovalQuestionIsDroppedWhenTheScreenChanges() async {
        let changes: [(DuplicateCompareModel) -> Void] = [
            { $0.select(1) }, { $0.showTab(.merged) }, { $0.setPutBackRemoved(true) }, { $0.setMergeBase(1) },
        ]
        for (i, change) in changes.enumerated() {
            let store = FakeDuplicateStore()
            store.outcome = doneOutcome()
            let model = model(sameNameGroup(), store: store)
            await model.keepSelected()
            XCTAssertNotNil(model.pendingRemoval, "change \(i): the question is open")
            change(model)
            XCTAssertNil(model.pendingRemoval, "change \(i): the question is dropped")
            await model.confirmRemoval()
            XCTAssertTrue(store.actions.isEmpty, "change \(i): nothing runs")
        }
    }

    func testMergeUniqueInASameNameGroupSaysWhatIsRemovedAfterTheTap() async {
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome(added: 0, undo: "k1")
        let model = model(sameNameGroup(), store: store)

        await model.mergeUnique()
        XCTAssertTrue(store.actions.isEmpty)
        await model.confirmRemoval()

        XCTAssertEqual(model.message,
                       "Merged. 0 songs added. Removed the copy \"Mix\" (1 song). Undo brings it back.")
        XCTAssertEqual(model.undoKey, "k1")
    }

    func testKeepBothInASameNameGroupIsTheDefaultAndNeedsNoConfirmation() async {
        let store = FakeDuplicateStore()
        store.outcome = doneOutcome()
        let model = model(sameNameGroup(), store: store)

        await model.keepBoth()

        XCTAssertEqual(store.actions, [.keepAll])
        XCTAssertNil(model.pendingRemoval)
    }

    func testTheKeepLineNamesTheCopyThatKeepThisRemovesWhenTheLibraryIsSelected() {
        let model = model(sameNameGroup(), store: FakeDuplicateStore())

        XCTAssertEqual(model.keepLine, "Keep this removes the copy \"Mix\" (1 song). Undo brings it back.")
    }

    func testKeepLineOnACopySaysTheMainPlaylistTakesItsSongsAndTheCopyIsRemoved() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let copy = playlist("pl_copy", "Mix", chapters: [("Main", [2])])
        let group = DuplicateGroup(id: "same", kind: .playlist, reason: .sameName, survivorId: "pl_lib",
                                   versions: [CollectionVersion(id: "library", origin: .library, collectionId: "pl_lib",
                                                                content: VersionContent(playlist: lib)),
                                              CollectionVersion(id: "copy:pl_copy", origin: .library, collectionId: "pl_copy",
                                                                content: VersionContent(playlist: copy))],
                                   importedFile: nil)
        let model = model(group, store: FakeDuplicateStore())

        model.select(1)

        XCTAssertEqual(model.keepLine, "Keep this makes your main playlist take this copy's songs and removes the copy "
                       + "\"Mix\" (1 song). Undo brings it back.")
    }

    func testKeepLineSaysASwitchThatIsOnInTheOtherVersionStaysOn() {
        let lib = playlist("pl_lib", "Mix", chapters: [("Main", [1])])
        let file = playlist("pl_file", "Mix", chapters: [("Main", [1])], clean: true)
        let model = model(group(library: lib, file: file), store: FakeDuplicateStore())

        XCTAssertTrue(model.keepLine.contains("Clean only stays on. It is on in Imported file."),
                      "got: \(model.keepLine)")
    }
}

// MARK: - Fake store

@MainActor
final class FakeDuplicateStore: DuplicateCompareStore {
    var outcome: DuplicateOutcome = .disabled
    var library: CollectionVersion?
    var songs: [String: DuplicateLiveSong] = [:]
    var removed: Set<String> = []
    private(set) var actions: [DuplicateAction] = []
    private(set) var undone: [String] = []

    func resolve(_ group: DuplicateGroup, _ action: DuplicateAction) async -> DuplicateOutcome {
        actions.append(action)
        return outcome
    }

    func undoVersion(_ key: String) -> [String]? {
        undone.append(key)
        return [key]
    }

    func removedMemberKeys(kind: CollectionImportKind, id: String) -> Set<String> { removed }

    func libraryVersion(kind: CollectionImportKind, id: String) -> CollectionVersion? { library }

    var copy: CollectionVersion?
    func libraryCopyVersion(kind: CollectionImportKind, id: String) -> CollectionVersion? { copy }

    func liveSong(_ id: String) -> DuplicateLiveSong? { songs[id] }
}
