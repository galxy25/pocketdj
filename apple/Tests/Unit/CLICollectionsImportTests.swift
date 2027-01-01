import XCTest
@testable import PocketDJ

/// `pocketdj collections import`: argument handling, the 4 MiB frame budget, binary stdin, the sandbox
/// permission message, rendering, exit codes, and the MCP tool schema. Pure: no app, no socket.
final class CLICollectionsImportTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private func parse(_ argv: [String], stdinIsTTY: Bool = true, stdin: Data? = nil) throws -> CLIInvocation {
        var inv = try CLIArgumentParser.parse(argv)
        inv.stdinIsTTY = stdinIsTTY
        if let stdin { inv.stdinData = { stdin } }
        return inv
    }

    private func request(_ argv: [String], stdinIsTTY: Bool = true, stdin: Data? = nil) throws -> CLIRequest? {
        let inv = try parse(argv, stdinIsTTY: stdinIsTTY, stdin: stdin)
        return try inv.commandType!.request(inv, stdin: { [] })
    }

    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cli-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        MainActor.assumeIsolated { CollectionsStore.versionActionsEnabled = true }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated { CollectionsStore.versionActionsEnabled = false }
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: collections undo (the user-facing subcommand)

    func testCollectionsUndoIsRegisteredAndParsesItsKey() throws {
        let type = try XCTUnwrap(CLICommandRegistry().resolve(["collections", "undo"])?.0)
        XCTAssertTrue(type == CollectionsUndoCommand.self)
        XCTAssertEqual(type.wireCommand, "collections.undo")
        let r = try XCTUnwrap(try request(["collections", "undo", "0123456789ab"]))
        XCTAssertEqual(r.command, "collections.undo")
        XCTAssertEqual(r.args["undo"]?.stringValue, "0123456789ab")
    }

    func testCollectionsUndoRefusesAKeyThatIsNotTwelveHex() {
        XCTAssertThrowsError(try request(["collections", "undo", "nope"]))
        XCTAssertThrowsError(try request(["collections", "undo", "0123456789abcd"]))
        XCTAssertThrowsError(try request(["collections", "undo"]))
    }

    // MARK: Registry and wire

    func testCommandIsRegisteredAndNotReadOnly() throws {
        let type = try XCTUnwrap(CLICommandRegistry().resolve(["collections", "import"])?.0)
        XCTAssertTrue(type == CollectionsImportCommand.self)
        XCTAssertEqual(type.wireCommand, "collections.import")
        XCTAssertFalse(type.readOnly, "an import writes, so the MCP hint must not claim it is read-only")
        XCTAssertTrue(type.needsFullApp)
    }

    func testConflictExitCodeIsDocumentedAsEight() {
        XCTAssertEqual(CLIExitCode.conflict.rawValue, 8)
        XCTAssertTrue(CLICommandRegistry().helpText().contains("8 conflict"))
    }

    // MARK: Input

    func testContentBase64BecomesTheWireBytes() throws {
        let data = Data("PK-fake-bytes".utf8)
        let r = try XCTUnwrap(try request(["collections", "import", "--content", data.base64EncodedString()]))
        XCTAssertEqual(r.command, "collections.import")
        XCTAssertEqual(r.args["bytes"]?.stringValue.flatMap { Data(base64Encoded: $0) }, data)
        XCTAssertEqual(r.args["keepBoth"]?.boolValue, false)
    }

    func testKeepBothIsSentOnTheWire() throws {
        let r = try XCTUnwrap(try request(["collections", "import", "--content", "AAAA", "--keep-both"]))
        XCTAssertEqual(r.args["keepBoth"]?.boolValue, true)
    }

    func testDashReadsBinaryStdinWhenItIsAPipe() throws {
        let bytes = Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0xFF])
        let r = try XCTUnwrap(try request(["collections", "import", "-"], stdinIsTTY: false, stdin: bytes))
        XCTAssertEqual(r.args["bytes"]?.stringValue.flatMap { Data(base64Encoded: $0) }, bytes)
    }

    func testDashWithATerminalIsAUsageErrorWithTheRedirectHint() {
        XCTAssertThrowsError(try request(["collections", "import", "-"], stdinIsTTY: true)) { error in
            let e = error as? CLIUsageError
            XCTAssertEqual(e?.message, "nothing on stdin")
            XCTAssertEqual(e?.hint, "pocketdj collections import - < FILE")
        }
    }

    func testNoFileAndNoContentIsAUsageError() {
        XCTAssertThrowsError(try request(["collections", "import"])) { error in
            XCTAssertTrue(error is CLIUsageError)
            XCTAssertTrue((error as? CLIUsageError)?.hint?.contains("< my-playlist") == true)
        }
    }

    func testMoreThanOneFileIsAUsageError() {
        XCTAssertThrowsError(try parse(["collections", "import", "a.zip", "b.zip"]))
    }

    func testBadBase64IsRefused() {
        XCTAssertThrowsError(try request(["collections", "import", "--content", "!!!not base64!!!"])) { error in
            XCTAssertTrue(error is CLIUsageError)
        }
    }

    func testOversizeFileIsRefusedWithTheAppHint() {
        // One byte over the budget: the base64 text would exceed the 4 MiB frame.
        let raw = Data(count: CollectionImportLimits.maxBytes + 1)
        XCTAssertThrowsError(try request(["collections", "import", "-"], stdinIsTTY: false, stdin: raw)) { error in
            let e = error as? CLIUsageError
            XCTAssertEqual(e?.message, CollectionImportLimits.tooLargeMessage)
            XCTAssertEqual(e?.hint, CollectionImportLimits.tooLargeHint)
        }
    }

    func testBudgetEncodesARealFrameAtTheLimit() throws {
        // Worst case for the frame: every byte 0xFF, whose base64 is all slashes, at the largest size accepted.
        // A frame that escapes each slash would be about 4 MB larger and fail here.
        let bytes = Data(repeating: 0xFF, count: CollectionImportLimits.maxBytes)
        let req = CLIRequest(command: "collections.import",
                             args: ["bytes": .string(bytes.base64EncodedString()), "keepBoth": .bool(false)])
        let frame = try CLIFrame.encode(req)
        XCTAssertLessThanOrEqual(frame.count, CLIFrame.headerBytes + CLIProtocol.maxFrameBytes)
    }

    func testBudgetFitsTheFrameLimitWithBase64AndEnvelope() {
        let base64 = (CollectionImportLimits.maxBytes + 2) / 3 * 4
        XCTAssertLessThanOrEqual(base64 + 64 * 1024, CLIProtocol.maxFrameBytes)
        XCTAssertEqual(CollectionImportLimits.maxBytes, 3_096_576)
    }

    func testMissingPathNamesTheFileAndTheRedirectForm() {
        let missing = tmp.appendingPathComponent("nope.playlist.pocketdj.zip").path
        XCTAssertThrowsError(try request(["collections", "import", missing])) { error in
            let e = error as? CLIUsageError
            XCTAssertEqual(e?.message, "can't read \(missing)")
            XCTAssertTrue(e?.hint?.contains("< FILE") == true)
        }
    }

    func testPermissionDeniedSaysTheSandboxAndGivesTheRedirectForm() throws {
        // An unreadable file: the same EACCES the sandboxed tool gets for a path it may not open.
        let locked = tmp.appendingPathComponent("locked.playlist.pocketdj.zip")
        try Data("x".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        XCTAssertThrowsError(try request(["collections", "import", locked.path])) { error in
            let e = error as? CLIUsageError
            XCTAssertEqual(e?.message, "the command-line tool can't open \(locked.path) (macOS sandbox)")
            XCTAssertEqual(e?.hint, "pipe the file instead: pocketdj collections import - < \(locked.path)")
        }
    }

    func testPermissionErrorsAreRecognised() {
        XCTAssertTrue(CollectionsImportCommand.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))))
        XCTAssertTrue(CollectionsImportCommand.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertFalse(CollectionsImportCommand.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))))
    }

    // MARK: Output

    private func response(_ data: CLIJSONValue) -> CLIResponse {
        CLIResponse(v: 1, id: "t", ok: true, data: data, error: nil, agent: nil)
    }

    func testImportedRendersAndExitsOk() {
        let r = response(.object([
            "outcome": .string("imported"), "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "songCount": .int(3), "unresolved": .object(["count": .int(0), "songs": .array([])]),
        ]))
        XCTAssertTrue(CollectionsImportCommand.render(r).contains("imported \"Set\" (3 songs) as playlist:pls_1"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .ok)
    }

    func testImportedWithMissingSongsIsPartialAndListsThem() {
        let r = response(.object([
            "outcome": .string("imported"), "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "songCount": .int(3),
            "unresolved": .object(["count": .int(1), "songs": .array([.object(["id": .string("sng_9"), "title": .string("sng_9")])])]),
        ]))
        XCTAssertTrue(CollectionsImportCommand.render(r).contains("sng_9"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .partial)
    }

    func testAlreadyImportedIsOkAndSaysNothingChanged() {
        let r = response(.object(["outcome": .string("already_imported"), "collection": .string("playlist:pls_1"), "name": .string("Set")]))
        XCTAssertTrue(CollectionsImportCommand.render(r).contains("nothing changed"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .ok)
    }

    func testConflictRendersTheDifferenceAndExitsEight() {
        let songs: (String) -> CLIJSONValue = { .object(["id": .string($0), "title": .string($0)]) }
        let r = response(.object([
            "outcome": .string("conflict"), "reason": .string("changed_since_import"),
            "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "fileSongCount": .int(4), "librarySongCount": .int(3),
            "onlyInFile": .object(["count": .int(1), "songs": .array([songs("sng_new")])]),
            "onlyInLibrary": .object(["count": .int(0), "songs": .array([])]),
        ]))
        let text = CollectionsImportCommand.render(r)
        XCTAssertTrue(text.contains("nothing was written"))
        XCTAssertTrue(text.contains("only in the file: sng_new"))
        XCTAssertTrue(text.contains("--keep-both"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .conflict)
    }

    func testConflictOmitsEmptySongListsAndNamesWhatDiffers() {
        let r = response(.object([
            "outcome": .string("conflict"), "reason": .string("changed_since_import"),
            "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "fileSongCount": .int(0), "librarySongCount": .int(0),
            "onlyInFile": .object(["count": .int(0), "songs": .array([])]),
            "onlyInLibrary": .object(["count": .int(0), "songs": .array([])]),
            "orderDiffers": .bool(true), "detailsDiffer": .bool(false),
            "differences": .array([.string("order")]),
        ]))
        let text = CollectionsImportCommand.render(r)
        XCTAssertTrue(text.contains("with different order"))
        XCTAssertFalse(text.contains("different songs"))
        XCTAssertFalse(text.contains("only in the file"))
        XCTAssertFalse(text.contains("only in yours"))
        XCTAssertFalse(text.contains("file 0 songs"))
    }

    func testMergeThatOnlyUpdatedSaysSoAndExitsOk() {
        let r = response(.object([
            "outcome": .string("merged_collections"), "playlists": .int(0), "pockets": .int(0), "updated": .int(2),
        ]))
        XCTAssertTrue(CollectionsImportCommand.render(r).contains("updated 2 collections"))
        XCTAssertTrue(CollectionsImportCommand.render(r).contains("nothing new was added"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .ok)
    }

    func testJSONCarriesUpdatedAndDifferences() {
        guard case .object(let merged) = CollectionImportJSON.value(.mergedCollectionsFile(playlists: 0, pockets: 0, updated: 1, opened: nil)) else {
            return XCTFail()
        }
        XCTAssertEqual(merged["updated"]?.intValue, 1)
        let c = CollectionImportConflict(
            reason: .differentContent, existing: CollectionRef(id: "pls_1", kind: .playlist, name: "Set"),
            fileSongCount: 0, librarySongCount: 0, onlyInFile: [], onlyInFileCount: 0, onlyInLibrary: [], onlyInLibraryCount: 0,
            albumsOrPocketsOnlyInFile: 0, albumsOrPocketsOnlyInLibrary: 0, orderDiffers: false, detailsDiffer: true)
        guard case .object(let conflict) = CollectionImportJSON.value(.conflict(c)) else { return XCTFail() }
        XCTAssertEqual(conflict["differences"]?.arrayValue?.compactMap(\.stringValue), ["names, notes, repeats, targets or duplicates"])
        XCTAssertEqual(conflict["detailsDiffer"], .bool(true))
    }

    func testFailureUsesTheErrorExitCode() {
        let r = CLIResponse.failure(id: "t", CLIErrorBody(.badRequest, "this file is too large"))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .usage)
    }

    // MARK: MCP tool

    func testMCPSchemaTakesAPathOrContentAndNeitherIsRequired() throws {
        let schema = MCPToolCatalog.inputSchema(for: CollectionsImportCommand.self)
        let props = try XCTUnwrap(schema["properties"]?.objectValue)
        XCTAssertNotNil(props["file"])
        XCTAssertNotNil(props["content"])
        XCTAssertEqual(props["keep-both"]?["type"]?.stringValue, "boolean")
        let required = schema["required"]?.arrayValue ?? []
        XCTAssertFalse(required.contains { $0.stringValue == "file" }, "a content-only call must be valid")
    }

    func testMCPToolIsNamedAndNotMarkedReadOnly() throws {
        let tool = try XCTUnwrap(MCPToolCatalog.tools(registry: CLICommandRegistry()).first { $0.name == "collections_import" })
        XCTAssertFalse(tool.readOnly)
    }

    func testMCPContentArgumentReachesTheParserAsAnOption() throws {
        let argv = MCPToolCatalog.argv(for: CollectionsImportCommand.self, arguments: [
            "content": .string("AAAA"), "keep-both": .bool(true),
        ])
        XCTAssertTrue(argv.contains("--content=AAAA"))
        XCTAssertTrue(argv.contains("--keep-both"))
        let inv = try CLIArgumentParser.parse(argv)
        let r = try XCTUnwrap(try inv.commandType!.request(inv, stdin: { [] }))
        XCTAssertEqual(r.args["bytes"]?.stringValue, "AAAA")
        XCTAssertEqual(r.args["keepBoth"]?.boolValue, true)
    }

    func testMCPNeverReadsStdin() throws {
        // The MCP tool leaves stdinData nil, so "-" is refused instead of reading the protocol stream.
        let argv = MCPToolCatalog.argv(for: CollectionsImportCommand.self, arguments: ["file": .string("-")])
        var inv = try CLIArgumentParser.parse(argv)
        inv.stdinIsTTY = true
        XCTAssertThrowsError(try inv.commandType!.request(inv, stdin: { [] }))
    }

    // MARK: --merge, --replace, --keep-both (docs/design/playlist-duplicates.md, CLI)

    func testMergeAndKeepBothTogetherIsAUsageError() {
        XCTAssertThrowsError(try request(["collections", "import", "--content", "AAAA", "--merge", "--keep-both"]))
        XCTAssertThrowsError(try request(["collections", "import", "--content", "AAAA", "--replace", "--merge"]))
    }

    func testEachResolveFlagSendsItsWireValueAndNoFlagSendsNone() throws {
        let merge = try XCTUnwrap(try request(["collections", "import", "--content", "AAAA", "--merge"]))
        XCTAssertEqual(merge.args["resolve"]?.stringValue, "merge")
        let replace = try XCTUnwrap(try request(["collections", "import", "--content", "AAAA", "--replace"]))
        XCTAssertEqual(replace.args["resolve"]?.stringValue, "replace")
        let both = try XCTUnwrap(try request(["collections", "import", "--content", "AAAA", "--keep-both"]))
        XCTAssertEqual(both.args["resolve"]?.stringValue, "keepBoth")
        let plain = try XCTUnwrap(try request(["collections", "import", "--content", "AAAA"]))
        XCTAssertNil(plain.args["resolve"], "no flag: the wire carries no resolve, and the conflict still exits 8")
    }

    func testMergedRendersWhatChangedAndExitsOk() {
        let r = response(.object([
            "outcome": .string("merged"), "collection": .string("playlist:pls_1"), "name": .string("Family BBQ"),
            "added": .int(9), "removed": .int(0), "sameRecording": .array([]),
            "leftOut": .object(["count": .int(0), "songs": .array([])]),
            "settingsKept": .array([.string("blackOnly")]),
            "unresolved": .object(["count": .int(0), "songs": .array([])]),
        ]))
        let text = CollectionsImportCommand.render(r)
        XCTAssertTrue(text.contains("merged into \"Family BBQ\" (playlist:pls_1): 9 songs added"), text)
        XCTAssertTrue(text.contains("Black artists only stays on"), text)
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .ok)
    }

    func testMergedWithMissingSongsExitsPartial() {
        let r = response(.object([
            "outcome": .string("merged"), "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "added": .int(1), "removed": .int(0), "sameRecording": .array([]),
            "leftOut": .object(["count": .int(0), "songs": .array([])]),
            "settingsKept": .array([]),
            "unresolved": .object(["count": .int(1), "songs": .array([.object(["id": .string("sng_9"), "title": .string("X")])])]),
        ]))
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .partial)
    }

    func testReplacedNamesTheStoredVersionAndItsDate() {
        let r = response(.object([
            "outcome": .string("replaced"), "collection": .string("playlist:pls_1"), "name": .string("Set"),
            "added": .int(0), "removed": .int(2), "sameRecording": .array([]),
            "leftOut": .object(["count": .int(0), "songs": .array([])]), "settingsKept": .array([]),
            "unresolved": .object(["count": .int(0), "songs": .array([])]),
            "undoUntil": .string("2027-06-29"),
        ]))
        let text = CollectionsImportCommand.render(r)
        XCTAssertTrue(text.contains("replaced \"Set\" (playlist:pls_1) with the file: 2 songs removed"), text)
        XCTAssertTrue(text.contains("until 2027-06-29"), text)
        XCTAssertEqual(CollectionsImportCommand.exitCode(r), .ok)
    }

    func testChangedAndNotReadableWriteNothingAndExitNonZero() {
        let changed = response(.object(["outcome": .string("changed")]))
        XCTAssertTrue(CollectionsImportCommand.render(changed).contains("nothing was written"))
        XCTAssertNotEqual(CollectionsImportCommand.exitCode(changed), .ok)
        let newer = response(.object(["outcome": .string("not_readable")]))
        XCTAssertTrue(CollectionsImportCommand.render(newer).contains("newer PocketDJ"))
        XCTAssertNotEqual(CollectionsImportCommand.exitCode(newer), .ok)
    }

    func testMCPSchemaOffersMergeAndReplaceBesideKeepBoth() throws {
        let schema = MCPToolCatalog.inputSchema(for: CollectionsImportCommand.self)
        let props = try XCTUnwrap(schema["properties"]?.objectValue)
        XCTAssertEqual(props["merge"]?["type"]?.stringValue, "boolean")
        XCTAssertEqual(props["replace"]?["type"]?.stringValue, "boolean")
    }
}
