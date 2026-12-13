import XCTest
@testable import PocketDJ

/// Parsing → request → render → exit code → JSON envelope, for every control command.
final class CLIControlCommandTests: XCTestCase {
    private func parse(_ argv: [String]) throws -> CLIInvocation {
        var inv = try CLIArgumentParser.parse(argv)
        inv.stdinIsTTY = true
        return inv
    }

    private func request(_ argv: [String]) throws -> CLIRequest? {
        let inv = try parse(argv)
        return try inv.commandType!.request(inv, stdin: { [] })
    }

    private func usageError(_ argv: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try request(argv), file: file, line: line) { error in
            XCTAssertTrue(error is CLIUsageError, "\(argv): \(error)")
        }
    }

    // MARK: playback

    func testPlayResumeWithNoTarget() throws {
        let r = try XCTUnwrap(try request(["playback", "play"]))
        XCTAssertEqual(r.command, "playback.play")
        XCTAssertEqual(r.args["mode"]?.stringValue, "resume")
        XCTAssertEqual(r.args["shuffle"]?.boolValue, false)
    }

    func testPlaySongsAndShuffle() throws {
        let r = try XCTUnwrap(try request(["playback", "play", "--song", "a1", "b2", "--shuffle"]))
        XCTAssertEqual(r.args["mode"]?.stringValue, "songs")
        XCTAssertEqual(r.strings("ids"), ["a1", "b2"])
        XCTAssertEqual(r.args["shuffle"]?.boolValue, true)
    }

    func testPlayAppleMusicIdsAreValidatedAsNumbers() throws {
        let r = try XCTUnwrap(try request(["playback", "play", "--apple-music-id=1440857781"]))
        XCTAssertEqual(r.args["mode"]?.stringValue, "appleMusicIds")
        usageError(["playback", "play", "--apple-music-id=abc"])
    }

    func testPlayCollectionForms() throws {
        let r = try XCTUnwrap(try request(["playback", "play", "--collection=pocket:p1"]))
        XCTAssertEqual(r.args["kind"]?.stringValue, "pocket")
        XCTAssertEqual(r.args["id"]?.stringValue, "p1")
        usageError(["playback", "play", "--collection=album:x"])
    }

    func testPlayRejectsTwoTargets() {
        usageError(["playback", "play", "--song=a", "--playlist=p"])
    }

    func testPlayRejectsBadPocketIds() {
        usageError(["playback", "play", "--song=bad id!"])
    }

    func testEnqueueNeedsExactlyOneKind() throws {
        let r = try XCTUnwrap(try request(["playback", "enqueue", "--apple-music-id=123", "--next"]))
        XCTAssertEqual(r.args["kind"]?.stringValue, "appleMusic")
        XCTAssertEqual(r.args["next"]?.boolValue, true)
        usageError(["playback", "enqueue"])
        usageError(["playback", "enqueue", "--song=a", "--apple-music-id=1"])
    }

    func testTransportAndPauseRequests() throws {
        XCTAssertEqual(try request(["playback", "toggle"])?.command, "playback.toggle")
        XCTAssertEqual(try request(["playback", "next"])?.command, "playback.next")
        XCTAssertEqual(try request(["playback", "previous"])?.command, "playback.previous")
        XCTAssertEqual(try request(["playback", "pause"])?.command, "playback.pause")
    }

    func testNowPlayingIsReadOnly() {
        XCTAssertTrue(PlaybackNowPlayingCommand.readOnly)
        XCTAssertFalse(PlaybackPlayCommand.readOnly)
    }

    // MARK: catalog and library

    func testCatalogFindTakesOneQueryAndALimit() throws {
        let r = try XCTUnwrap(try request(["catalog", "find", "daft punk", "--limit", "5"]))
        XCTAssertEqual(r.args["term"]?.stringValue, "daft punk")
        XCTAssertEqual(r.args["limit"]?.intValue, 5)
        XCTAssertEqual(try request(["catalog", "find", "x"])?.args["limit"]?.intValue, 10)
        usageError(["catalog", "find", "x", "--limit", "26"])
        usageError(["catalog", "find", "x", "--limit", "0"])
    }

    func testLibraryEnsureHasNoForceAndSameIDs() throws {
        XCTAssertFalse(LibraryEnsureCommand.options.contains { $0.name == "force" })
        let r = try XCTUnwrap(try request(["library", "ensure", "--song", "1", "2"]))
        XCTAssertEqual(r.command, "library.ensure")
        XCTAssertEqual(r.strings("songs"), ["1", "2"])
        XCTAssertNil(r.args["force"])
    }

    // MARK: rip

    func testRipQueueRules() throws {
        let r = try XCTUnwrap(try request(["rip", "queue", "--song", "s1", "--apple-music-id", "111", "--title", "T", "--artist", "A"]))
        XCTAssertEqual(r.strings("songs"), ["s1"])
        XCTAssertEqual(r.strings("appleMusicIds"), ["111"])
        XCTAssertEqual(r.args["title"]?.stringValue, "T")
        usageError(["rip", "queue"])
        usageError(["rip", "queue", "--song", "a", "b", "--apple-music-id", "1"])          // one Apple id per song
        usageError(["rip", "queue", "--song", "a", "b", "--title", "T"])                    // title needs one song
    }

    func testRipStatusNeedsJobsOrSongs() throws {
        XCTAssertEqual(try request(["rip", "status", "--job", "j1"])?.strings("jobs"), ["j1"])
        XCTAssertEqual(try request(["rip", "status", "--song", "s1"])?.strings("songs"), ["s1"])
        usageError(["rip", "status"])
        usageError(["rip", "status", "--job", "j1", "--song", "s1"])
    }

    // MARK: collections

    func testCollectionsListKindIsEnumerated() throws {
        XCTAssertEqual(try request(["collections", "list", "--kind", "pocket"])?.args["kind"]?.stringValue, "pocket")
        usageError(["collections", "list", "--kind", "folder"])
    }

    func testCollectionsAddNeedsACollectionAndExactlyOneKind() throws {
        let r = try XCTUnwrap(try request(["collections", "add", "--collection", "playlist:pl1", "--song", "s1", "s2"]))
        XCTAssertEqual(r.args["collection"]?.stringValue, "playlist:pl1")
        XCTAssertEqual(r.strings("ids"), ["s1", "s2"])
        usageError(["collections", "add", "--song", "s1"])
        usageError(["collections", "add", "--collection", "playlist:x"])
        usageError(["collections", "add", "--collection", "folder:x", "--song", "s1"])
    }

    // MARK: settings

    func testSettingsGetRefusesProtectedKeys() throws {
        XCTAssertEqual(try request(["settings", "get", "scratchEnabled"])?.strings("keys"), ["scratchEnabled"])
        usageError(["settings", "get", "ripToken"])
        let all = try XCTUnwrap(try request(["settings", "get"]))
        XCTAssertEqual(all.strings("keys"), CLISettingsAllowlist.keys)
    }

    func testSettingsSetRefusesProtectedKeysInTheTool() {
        usageError(["settings", "set", "--key=ripToken", "--value=x"])
        usageError(["settings", "set", "--key=scratchEnabled", "--value=maybe"])
        usageError(["settings", "set", "--key=autoMixFadeSeconds", "--value=40"])
        usageError(["settings", "set", "--key=scratchEnabled"])
    }

    func testSettingsSetCarriesTheCoercedValue() throws {
        let r = try XCTUnwrap(try request(["settings", "set", "--key=scratchEnabled", "--value=off"]))
        XCTAssertEqual(r.args["key"]?.stringValue, "scratchEnabled")
        XCTAssertEqual(r.args["value"]?.boolValue, false)
    }

    func testSettingsListIsLocal() {
        XCTAssertFalse(SettingsListCommand.launchesAgent)
        let r = SettingsListCommand.runLocal(try! parse(["settings", "list"]), cli: CLIBuildInfo(version: "1", build: "1"))
        XCTAssertTrue(r.ok)
        XCTAssertTrue(SettingsListCommand.render(r).contains("scratchEnabled"))
    }

    // MARK: app

    func testAppOpenDefaultsToBrowserAndValidatesTheTab() throws {
        XCTAssertEqual(try request(["app", "open"])?.args["tab"]?.stringValue, "browser")
        XCTAssertEqual(try request(["app", "open", "--tab", "producer"])?.args["tab"]?.stringValue, "producer")
        usageError(["app", "open", "--tab", "nope"])
    }

    func testAppQuitForce() throws {
        XCTAssertEqual(try request(["app", "quit", "--force"])?.args["force"]?.boolValue, true)
        XCTAssertEqual(try request(["app", "quit"])?.args["force"]?.boolValue, false)
    }

    // MARK: exit codes

    func testNewErrorCodesMapToExitCodes() {
        XCTAssertEqual(CLIExitCode.from(.appRequired), .agentUnreachable)
        XCTAssertEqual(CLIExitCode.from(.notFound), .partial)
        XCTAssertEqual(CLIExitCode.from(.busy), .partial)
        XCTAssertEqual(CLIExitCode.from(.setupIncomplete), .notAuthorized)
    }

    func testUnknownErrorCodesDecodeLeniently() throws {
        let data = Data("\"future_code\"".utf8)
        XCTAssertEqual(try JSONDecoder().decode(CLIErrorCode.self, from: data), .internalError)
        XCTAssertEqual(try JSONDecoder().decode(CLIErrorCode.self, from: Data("\"app_required\"".utf8)), .appRequired)
    }

    func testPartialPoliciesOfTheNewCommands() {
        let partialRip = CLIResponse.success(id: "1", data: .object(["results": .array([
            .object(["songId": .string("a"), "outcome": .string("queued")]),
            .object(["songId": .string("b"), "outcome": .string("failed")]),
        ])]))
        XCTAssertEqual(RipQueueCommand.exitCode(partialRip), .partial)
        let okRip = CLIResponse.success(id: "1", data: .object(["results": .array([
            .object(["songId": .string("a"), "outcome": .string("ready")]),
        ])]))
        XCTAssertEqual(RipQueueCommand.exitCode(okRip), .ok)

        let missingEnqueue = CLIResponse.success(id: "1", data: .object(["queued": .array([]), "missing": .array([.string("x")])]))
        XCTAssertEqual(PlaybackEnqueueCommand.exitCode(missingEnqueue), .partial)

        let ensure = CLIResponse.success(id: "1", data: .object(["results": .array([]),
            "summary": .object(["present": .int(1), "added": .int(0), "notFound": .int(1), "errors": .int(0)])]))
        XCTAssertEqual(LibraryEnsureCommand.exitCode(ensure), .partial)
        let allThere = CLIResponse.success(id: "1", data: .object(["results": .array([]),
            "summary": .object(["present": .int(2), "added": .int(1), "notFound": .int(0), "errors": .int(0)])]))
        XCTAssertEqual(LibraryEnsureCommand.exitCode(allThere), .ok)
    }

    // MARK: render

    func testRenderNowPlayingAndPlay() {
        let started = CLIResponse.success(id: "1", data: .object(["started": .bool(true), "name": .string("Mix"), "trackCount": .int(3)]))
        XCTAssertEqual(PlaybackPlayCommand.render(started), "playing Mix (3 songs)")
        let resumed = CLIResponse.success(id: "1", data: .object(["started": .bool(false)]))
        XCTAssertEqual(PlaybackPlayCommand.render(resumed), "resumed")
        let np = CLIResponse.success(id: "1", data: .object([
            "running": .bool(false), "playing": .bool(false), "owner": .null, "song": .null,
            "shuffle": .bool(false), "repeat": .string("off"), "upNext": .array([]), "source": .string("snapshot"),
        ]))
        XCTAssertTrue(PlaybackNowPlayingCommand.render(np).contains("nothing playing"))
    }

    func testRenderSettingsSet() {
        let r = CLIResponse.success(id: "1", data: .object(["key": .string("skipFadeSeconds"),
                                                             "old": .double(15), "new": .double(20)]))
        XCTAssertEqual(SettingsSetCommand.render(r), "skipFadeSeconds: 15.0 → 20.0")
    }

    // MARK: envelope

    func testEveryCommandProducesAnEnvelopeWithItsWireName() throws {
        for command in CLICommandRegistry.all {
            let response = CLIResponse.success(id: "x", data: .object(["ok": .bool(true)]))
            let env = try JSONDecoder().decode(CLIJSONValue.self, from: CLIJSON.envelope(
                command: command.wireCommand, response: response, cli: CLIBuildInfo(version: "1", build: "2")))
            XCTAssertEqual(env["command"]?.stringValue, command.wireCommand)
            XCTAssertEqual(env["ok"]?.boolValue, true)
            XCTAssertNotNil(env["meta"])
        }
    }

    // MARK: registry facts

    func testFullAppAndWireCommandLists() {
        let full = Set(CLICommandRegistry.fullAppWireCommands)
        for c in ["playback.play", "playback.toggle", "catalog.find", "settings.set", "app.authorize-music", "collections.list"] {
            XCTAssertTrue(full.contains(c), c)
        }
        for c in ["rip.queue", "rip.status", "library.ensure", "playback.pause", "app.quit", "playback.now-playing", "settings.list"] {
            XCTAssertFalse(full.contains(c), c)
        }
        XCTAssertFalse(CLICommandRegistry.wireCommands.contains("setup"), "setup is local")
        XCTAssertFalse(CLICommandRegistry.wireCommands.contains("mcp"))
    }

    func testReadOnlyCommandsAreMarked() {
        let commands: [any CLICommand.Type] = [PlaybackNowPlayingCommand.self, CatalogFindCommand.self, RipStatusCommand.self,
                  CollectionsListCommand.self, SettingsListCommand.self, SettingsGetCommand.self, SetupCommand.self]
        for c in commands {
            XCTAssertTrue(c.readOnly, c.wireCommand)
        }
        XCTAssertFalse(SettingsSetCommand.readOnly)
    }
}
