import XCTest
@testable import PocketDJ

/// Records every call and answers from canned values.
@MainActor
final class FakeControlBackend: CLIControlBackend {
    var played: [(CLIPlayTarget, Bool)] = []
    var playError: Error?
    var enqueued: [([String], Bool, Bool)] = []
    var settingsSet: [(String, CLIJSONValue)] = []
    var settingsRead: [String] = []
    var settingsValues: [String: CLIJSONValue] = [:]
    var opened: [String] = []
    var addedTo: [(String, [String])] = []
    var collectionsOut: [CLIJSONValue] = []

    func appFacts() -> CLIJSONValue { .object(["onboardingComplete": .bool(true)]) }
    func nowPlaying() -> CLIJSONValue { .object(["running": .bool(false)]) }
    func play(_ target: CLIPlayTarget, shuffle: Bool) async throws -> CLIJSONValue {
        played.append((target, shuffle))
        if let playError { throw playError }
        return .object(["started": .bool(true), "name": .string("Mix"), "trackCount": .int(2)])
    }
    func resume() async throws -> Bool { true }
    func pause() async throws -> Bool { false }
    func transport(_ op: CLITransportOp) throws -> CLIJSONValue { .object(["playing": .bool(true)]) }
    func enqueue(songIds: [String], appleMusic: Bool, next: Bool) throws -> (queued: [String], missing: [String]) {
        enqueued.append((songIds, appleMusic, next))
        return (songIds, [])
    }
    func catalogSearch(term: String, limit: Int) -> [CLIJSONValue] { [.object(["id": .string("1"), "title": .string(term)])] }
    func collections(kind: String?) -> [CLIJSONValue] { collectionsOut }
    var imported: [(Data, Bool)] = []
    var importError: Error?
    func importCollection(data: Data, keepBoth: Bool) async throws -> CLIJSONValue {
        imported.append((data, keepBoth))
        if let importError { throw importError }
        return .object(["outcome": .string("already_imported")])
    }

    var undone: [String] = []
    func undoCollection(key: String) throws -> CLIJSONValue {
        undone.append(key)
        return .object(["outcome": .string("undone")])
    }

    func addSongs(collectionId: String, songIds: [String], appleMusic: Bool) async throws -> [CLIJSONValue] {
        addedTo.append((collectionId, songIds))
        return songIds.map { .object(["songId": .string($0), "outcome": .string("added")]) }
    }
    func settingGet(key: String) -> CLIJSONValue { settingsRead.append(key); return settingsValues[key] ?? .null }
    func settingSet(key: String, value: CLIJSONValue) -> (old: CLIJSONValue, new: CLIJSONValue) {
        let old = settingsValues[key] ?? .null
        settingsValues[key] = value
        settingsSet.append((key, value))
        return (old, value)
    }
    func openTab(_ tab: String) -> CLIJSONValue { opened.append(tab); return .object(["activated": .bool(true), "tab": .string(tab)]) }
    func quit(force: Bool) throws -> CLIJSONValue { .object(["quitting": .bool(true), "wasPlaying": .bool(false)]) }
    func authorizeMusic() -> CLIJSONValue { .object(["authorization": .string("notDetermined"), "prompted": .bool(true)]) }
}

@MainActor
final class FakeRipBackend: CLIRipBackend {
    var queued: [String] = []
    func queue(songIds: [String], appleMusicIds: [String], title: String?, artist: String?) async -> [CLIJSONValue] {
        queued += songIds
        return songIds.map { .object(["songId": .string($0), "outcome": .string("queued"), "jobId": .string("job-\($0)"), "phase": .string("queued")]) }
    }
    func status(jobIds: [String]) async -> [CLIJSONValue] { jobIds.map { .object(["jobId": .string($0), "phase": .string("ripping")]) } }
    func songJobs(songIds: [String]) -> [CLIJSONValue]? { [] }
}

@MainActor
final class CLIControlServiceTests: XCTestCase {
    private var backend = FakeControlBackend()
    private var rips = FakeRipBackend()

    private func service(full: Bool = true) -> CLIControlService {
        CLIControlService(backend: full ? backend : nil, rips: rips,
                          snapshot: { .object(["running": .bool(false), "source": .string("snapshot")]) })
    }

    private func call(_ command: String, _ args: [String: CLIJSONValue] = [:], full: Bool = true) async -> CLIResponse {
        let handlers = service(full: full).handlers()
        guard let h = handlers[command] else { return .failure(id: "x", CLIErrorBody(.unknownCommand, command)) }
        return await h(CLIRequest(command: command, args: args, id: "r"))
    }

    private func code(_ r: CLIResponse) -> CLIErrorCode? { r.error?.code }

    // MARK: handler coverage

    func testHandlersCoverEveryControlCommandAndNothingElse() {
        let expected: Set<String> = [
            "playback.now-playing", "playback.play", "playback.pause", "playback.toggle", "playback.next",
            "playback.previous", "playback.enqueue", "catalog.find", "rip.queue", "rip.status",
            "collections.list", "collections.add", "collections.import", "collections.undo", "settings.get", "settings.set",
            "app.open", "app.quit", "app.authorize-music",
        ]
        XCTAssertEqual(Set(service().handlers().keys), expected)
    }

    // MARK: playback

    func testPlayMapsEachTargetToItsPlayTarget() async throws {
        _ = await call("playback.play", ["mode": .string("resume")])
        _ = await call("playback.play", ["mode": .string("songs"), "ids": .array([.string("a"), .string("b")]), "shuffle": .bool(true)])
        _ = await call("playback.play", ["mode": .string("album"), "id": .string("al1")])
        _ = await call("playback.play", ["mode": .string("collection"), "kind": .string("pocket"), "id": .string("p1")])
        XCTAssertEqual(backend.played.map(\.0), [.resume, .songs(["a", "b"]), .album("al1"), .collection(kind: "pocket", id: "p1")])
        XCTAssertEqual(backend.played[1].1, true)
    }

    func testRawRequestsAreRevalidated() async {
        let bad = await call("playback.play", ["mode": .string("songs"), "ids": .array([.string("bad id!")])])
        XCTAssertEqual(code(bad), .badRequest)
        let notNumeric = await call("playback.play", ["mode": .string("appleMusicIds"), "ids": .array([.string("x1")])])
        XCTAssertEqual(code(notNumeric), .badRequest)
        let tooMany = await call("playback.play", ["mode": .string("songs"),
                                                  "ids": .array((0..<501).map { .string("s\($0)") })])
        XCTAssertEqual(code(tooMany), .badRequest)
        let unknownMode = await call("playback.play", ["mode": .string("shell")])
        XCTAssertEqual(code(unknownMode), .badRequest)
        XCTAssertTrue(backend.played.isEmpty, "a rejected request never reaches the backend")
    }

    func testPlayErrorsMapToTypedCodes() async {
        backend.playError = PocketDJIntentError.songNotFound
        let r1 = await call("playback.play", ["mode": .string("songs"), "ids": .array([.string("a")])])
        XCTAssertEqual(code(r1), .notFound)
        backend.playError = PocketDJIntentError.setupIncomplete
        let r2 = await call("playback.play", ["mode": .string("resume")])
        XCTAssertEqual(code(r2), .setupIncomplete)
        backend.playError = PocketDJIntentError.mixTogetherActive("x")
        let r3 = await call("playback.play", ["mode": .string("resume")])
        XCTAssertEqual(code(r3), .busy)
    }

    func testHeadlessAnswersAppRequiredForFullAppCommands() async {
        for command in ["playback.play", "playback.toggle", "playback.next", "catalog.find", "settings.set", "app.open"] {
            let r = await call(command, full: false)
            XCTAssertEqual(code(r), .appRequired, command)
        }
    }

    func testHeadlessNowPlayingAnswersFromTheSnapshot() async {
        let r = await call("playback.now-playing", full: false)
        XCTAssertEqual(r.ok, true)
        XCTAssertEqual(r.data?["source"]?.stringValue, "snapshot")
    }

    func testPauseIsIdempotentWithNothingPlayingHeadless() async {
        let r = await call("playback.pause", full: false)
        XCTAssertEqual(r.data?["changed"]?.boolValue, false)
    }

    func testEnqueueChecksTheKindAndReportsMissing() async {
        let bad = await call("playback.enqueue", ["kind": .string("album"), "ids": .array([.string("1")])])
        XCTAssertEqual(code(bad), .badRequest)
        let ok = await call("playback.enqueue", ["kind": .string("appleMusic"), "ids": .array([.string("123")]), "next": .bool(true)])
        XCTAssertEqual(ok.data?["queued"]?.arrayValue?.compactMap(\.stringValue), ["123"])
        XCTAssertEqual(backend.enqueued.first?.2, true)
    }

    // MARK: catalog

    func testCatalogFindRevalidatesLimitAndTerm() async {
        let tooBig = await call("catalog.find", ["term": .string("x"), "limit": .int(26)])
        XCTAssertEqual(code(tooBig), .badRequest)
        let empty = await call("catalog.find", ["term": .string(""), "limit": .int(5)])
        XCTAssertEqual(code(empty), .badRequest)
        let ok = await call("catalog.find", ["term": .string("daft"), "limit": .int(5)])
        XCTAssertEqual(ok.data?["results"]?.arrayValue?.first?["title"]?.stringValue, "daft")
    }

    // MARK: rips

    func testRipQueueValidatesAndReturnsResults() async {
        let mismatch = await call("rip.queue", ["songs": .array([.string("a"), .string("b")]),
                                                "appleMusicIds": .array([.string("1")])])
        XCTAssertEqual(code(mismatch), .badRequest)
        let ok = await call("rip.queue", ["songs": .array([.string("a")])])
        XCTAssertEqual(ok.data?["results"]?.arrayValue?.first?["outcome"]?.stringValue, "queued")
        XCTAssertEqual(rips.queued, ["a"])
    }

    func testRipStatusByJob() async {
        let r = await call("rip.status", ["jobs": .array([.string("j9")])])
        XCTAssertEqual(r.data?["jobs"]?.arrayValue?.first?["phase"]?.stringValue, "ripping")
        let bad = await call("rip.status", ["jobs": .array([.string("no good")])])
        XCTAssertEqual(code(bad), .badRequest)
    }

    // MARK: collections

    func testCollectionsAddAcceptsOnlyPlaylistAndPocketIds() async {
        let bad = await call("collections.add", ["collection": .string("folder:x"), "ids": .array([.string("s1")]), "kind": .string("song")])
        XCTAssertEqual(code(bad), .badRequest)
        let ok = await call("collections.add", ["collection": .string("playlist:pl1"), "ids": .array([.string("s1")]), "kind": .string("song")])
        XCTAssertEqual(backend.addedTo.first?.0, "playlist:pl1")
        XCTAssertEqual(ok.data?["results"]?.arrayValue?.first?["outcome"]?.stringValue, "added")
    }

    // MARK: collections import (the bytes, the frame budget, the error mapping)

    func testCollectionsImportPassesTheBytesAndKeepBoth() async {
        let r = await call("collections.import", ["bytes": .string(Data("hello".utf8).base64EncodedString()),
                                                   "keepBoth": .bool(true)])
        XCTAssertEqual(backend.imported.first?.0, Data("hello".utf8))
        XCTAssertEqual(backend.imported.first?.1, true)
        XCTAssertEqual(r.data?["outcome"]?.stringValue, "already_imported")
    }

    /// The undo key a resolved import reports goes to the backend unchanged; without a key nothing is called.
    func testCollectionsUndoPassesTheKeyToTheBackend() async {
        let was = CollectionsStore.versionActionsEnabled
        CollectionsStore.versionActionsEnabled = true
        defer { CollectionsStore.versionActionsEnabled = was }
        let r = await call("collections.undo", ["undo": .string("pl|key")])
        XCTAssertEqual(backend.undone, ["pl|key"])
        XCTAssertEqual(r.data?["outcome"]?.stringValue, "undone")
        let missing = await call("collections.undo", [:])
        XCTAssertEqual(code(missing), .badRequest)
        XCTAssertEqual(backend.undone, ["pl|key"], "no key, nothing reaches the backend")
    }

    func testMergeAndReplaceAreRefusedBeforeTheBackendWhileVersionActionsAreOff() async {
        let was = CollectionsStore.versionActionsEnabled
        CollectionsStore.versionActionsEnabled = false
        defer { CollectionsStore.versionActionsEnabled = was }
        for resolve in ["merge", "replace"] {
            let r = await call("collections.import", ["bytes": .string(Data("hello".utf8).base64EncodedString()),
                                                       "resolve": .string(resolve)])
            XCTAssertEqual(code(r), .badRequest, "\(resolve) is refused")
            XCTAssertTrue(r.error?.message.contains("not in this build") ?? false)
        }
        XCTAssertTrue(backend.imported.isEmpty, "nothing reaches the store")
        let keep = await call("collections.import", ["bytes": .string(Data("hello".utf8).base64EncodedString()),
                                                     "resolve": .string("keepBoth")])
        XCTAssertEqual(keep.data?["outcome"]?.stringValue, "already_imported", "keep-both still works as the plain import")
    }

    func testCollectionsImportRejectsBadBase64BeforeTheBackend() async {
        let r = await call("collections.import", ["bytes": .string("not base64!!")])
        XCTAssertEqual(code(r), .badRequest)
        XCTAssertTrue(backend.imported.isEmpty)
    }

    func testCollectionsImportRefusesAFileOverTheBudgetBeforeTheBackend() async {
        let big = Data(count: CollectionImportLimits.maxBytes + 1).base64EncodedString()
        let r = await call("collections.import", ["bytes": .string(big)])
        XCTAssertEqual(code(r), .badRequest)
        XCTAssertEqual(r.error?.message, CollectionImportLimits.tooLargeMessage)
        XCTAssertTrue(backend.imported.isEmpty)
    }

    func testCollectionsImportMapsAFileErrorToABadRequestWithItsMessage() async {
        backend.importError = CollectionImportError.notPocketDJFile
        let r = await call("collections.import", ["bytes": .string(Data("x".utf8).base64EncodedString())])
        XCTAssertEqual(code(r), .badRequest)
        XCTAssertEqual(r.error?.message, CollectionImportError.notPocketDJFile.errorDescription)
    }

    func testCollectionsImportNeedsTheFullApp() async {
        let r = await call("collections.import", ["bytes": .string("")], full: false)
        XCTAssertEqual(code(r), .appRequired)
    }

    func testCollectionsListRejectsUnknownKind() async {
        let r = await call("collections.list", ["kind": .string("folder")])
        XCTAssertEqual(code(r), .badRequest)
    }

    // MARK: settings (the agent's own allowlist check)

    func testRawSettingsRequestForARipTokenIsRefusedBeforeTheBackend() async {
        let get = await call("settings.get", ["keys": .array([.string("ripToken")])])
        XCTAssertEqual(code(get), .badRequest)
        let set = await call("settings.set", ["key": .string("ripToken"), "value": .string("abc")])
        XCTAssertEqual(code(set), .badRequest)
        XCTAssertTrue(backend.settingsSet.isEmpty)
        XCTAssertTrue(backend.settingsRead.isEmpty)
    }

    func testSettingsSetCoercesAgainstTheRange() async {
        let tooBig = await call("settings.set", ["key": .string("autoMixFadeSeconds"), "value": .string("40")])
        XCTAssertEqual(code(tooBig), .badRequest)
        let ok = await call("settings.set", ["key": .string("autoMixFadeSeconds"), "value": .string("4")])
        XCTAssertEqual(ok.ok, true)
        XCTAssertEqual(backend.settingsSet.last?.1, .double(4))
        let flag = await call("settings.set", ["key": .string("scratchEnabled"), "value": .bool(true)])
        XCTAssertEqual(flag.data?["key"]?.stringValue, "scratchEnabled")
        XCTAssertEqual(backend.settingsSet.last?.1, .bool(true))
    }

    func testSettingsGetDefaultsToTheWholeAllowlist() async {
        let r = await call("settings.get")
        let keys = Set(r.data?["settings"]?.objectValue?.keys ?? [:].keys)
        XCTAssertEqual(keys, Set(CLISettingsAllowlist.keys))
    }

    // MARK: app

    func testAppOpenValidatesTheTab() async {
        let r = await call("app.open", ["tab": .string("shell")])
        XCTAssertEqual(code(r), .badRequest)
        let ok = await call("app.open", ["tab": .string("mix")])
        XCTAssertEqual(ok.data?["tab"]?.stringValue, "mix")
        XCTAssertEqual(backend.opened, ["mix"])
    }

    // MARK: failure mapping

    func testIntentErrorsMapToControlFailures() {
        XCTAssertEqual(CLIControlFailure.from(PocketDJIntentError.setupIncomplete), .setupIncomplete)
        XCTAssertEqual(CLIControlFailure.from(PocketDJIntentError.playlistNotFound).body.code, .notFound)
        XCTAssertEqual(CLIControlFailure.from(PocketDJIntentError.collectionNotFound).body.code, .notFound)
        XCTAssertEqual(CLIControlFailure.from(PocketDJIntentError.mixTogetherActive("x")).body.code, .busy)
        XCTAssertEqual(CLIControlFailure.from(PocketDJIntentError.noPocketFits).body.code, .internalError)
        XCTAssertEqual(CLIControlFailure.nothingPlaying.body.code, .notFound)
    }
}
