import XCTest
@testable import PocketDJ

final class CLIArgumentParserTests: XCTestCase {

    private func parse(_ a: [String]) throws -> CLIInvocation { try CLIArgumentParser.parse(a) }

    func testGlobalFlagsAnywhere() throws {
        let inv = try parse(["--json", "library", "add", "--song", "1", "--timeout", "5", "--no-launch"])
        XCTAssertTrue(inv.json)
        XCTAssertTrue(inv.noLaunch)
        XCTAssertEqual(inv.timeout, 5)
        XCTAssertEqual(inv.commandPath, ["library", "add"])
        XCTAssertEqual(inv.commandID, "library.add")
        XCTAssertEqual(inv.values("song"), ["1"])
    }

    func testTimeoutEqualsFormAndBounds() throws {
        XCTAssertEqual(try parse(["version", "--timeout=2.5"]).timeout, 2.5)
        XCTAssertThrowsError(try parse(["version", "--timeout", "0"]))
        XCTAssertThrowsError(try parse(["version", "--timeout", "abc"]))
        XCTAssertThrowsError(try parse(["version", "--timeout"]))
        XCTAssertThrowsError(try parse(["version", "--timeout", "99999"]))
    }

    func testRepeatedAndGreedyIDs() throws {
        let inv = try parse(["library", "add", "--song", "1", "2", "--song", "3", "--album", "9", "--force"])
        XCTAssertEqual(inv.values("song"), ["1", "2", "3"])
        XCTAssertEqual(inv.values("album"), ["9"])
        XCTAssertTrue(inv.flag("force"))
        XCTAssertFalse(inv.flag("kind"))
    }

    func testValueOptionAndEqualsForm() throws {
        let inv = try parse(["library", "has", "--storefront=gb", "--song", "5"])
        XCTAssertEqual(inv.value("storefront"), "gb")
        let inv2 = try parse(["library", "add", "--from-file", "-"])
        XCTAssertEqual(inv2.value("from-file"), "-")
    }

    func testUsageErrors() {
        func usage(_ a: [String], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try parse(a), "\(a)", file: file, line: line) { e in
                XCTAssertTrue(e is CLIUsageError, "\(e)", file: file, line: line)
            }
        }
        usage([])                                          // no command
        usage(["frobnicate"])                              // unknown command
        usage(["library"])                                 // group without a verb
        usage(["library", "add", "--bogus"])               // unknown option
        usage(["library", "add", "--song"])                // missing values
        usage(["library", "add", "--force=yes"])           // flag with a value
        usage(["library", "add", "stray"])                 // unexpected positional
        usage(["search"])                                  // missing term
        usage(["search", "a", "b"])                        // two positionals (unquoted)
        usage(["status", "extra"])
    }

    func testSearchPositionalAndLimit() throws {
        let inv = try parse(["search", "daft punk one more time", "--limit", "5"])
        XCTAssertEqual(inv.positionals, ["daft punk one more time"])
        let req = try SearchCommand.request(inv, stdin: { [] })
        XCTAssertEqual(req?.int("limit"), 5)
        XCTAssertEqual(req?.string("term"), "daft punk one more time")
        for bad in ["0", "26", "x", "-1"] {
            let i = try parse(["search", "x", "--limit=\(bad)"])
            XCTAssertThrowsError(try SearchCommand.request(i, stdin: { [] }), bad)
        }
        XCTAssertEqual(try SearchCommand.request(try parse(["search", "x"]), stdin: { [] })?.int("limit"), 10)
    }

    func testDoubleDashEndsOptions() throws {
        let inv = try parse(["search", "--", "--weird term"])
        XCTAssertEqual(inv.positionals, ["--weird term"])
    }

    func testHelpForms() throws {
        XCTAssertTrue(try parse(["help"]).isHelp)
        XCTAssertEqual(try parse(["help", "library", "add"]).positionals, ["library", "add"])
        let viaFlag = try parse(["library", "add", "--help"])
        XCTAssertTrue(viaFlag.isHelp)
        XCTAssertEqual(viaFlag.positionals, ["library", "add"])
        XCTAssertEqual(try parse(["--version"]).commandPath, ["version"])
    }

    // MARK: ids

    func testIDLines() throws {
        let ids = try CLIIDInput.parse(lines: ["", "# header", "123", "song:456  # trailing", "album:789", "123", "  42  "],
                                       defaultKind: .song)
        XCTAssertEqual(ids, [.init(kind: .song, id: "123"), .init(kind: .song, id: "456"),
                             .init(kind: .album, id: "789"), .init(kind: .song, id: "42")])
        let albums = try CLIIDInput.parse(lines: ["5", "song:6"], defaultKind: .album)
        XCTAssertEqual(albums, [.init(kind: .album, id: "5"), .init(kind: .song, id: "6")])
    }

    func testInvalidIDLinesAreRejectedWithLineNumbers() {
        for bad in ["abc", "12x", "song:", "playlist:1", "-5", "1.5", "１２"] {
            XCTAssertThrowsError(try CLIIDInput.parse(lines: ["1", bad], defaultKind: .song), bad) { e in
                XCTAssertTrue((e as? CLIUsageError)?.message.contains("line 2") == true, "\(e)")
            }
        }
        XCTAssertFalse(CLIIDInput.isValidID(String(repeating: "1", count: 21)))
        XCTAssertTrue(CLIIDInput.isValidID("1440857781"))
    }

    func testCollectFlagsDedupeAndKinds() throws {
        var inv = try parse(["library", "add", "--song", "1,2", "--album", "3", "--song", "1"])
        inv.stdinIsTTY = true
        let ids = try CLIIDInput.collect(inv, stdin: { XCTFail("stdin must not be read"); return [] })
        XCTAssertEqual(ids, [.init(kind: .song, id: "1"), .init(kind: .song, id: "2"), .init(kind: .album, id: "3")])
    }

    func testCollectReadsStdinOnlyWhenNeeded() throws {
        // No ids + piped stdin → read it.
        var inv = try parse(["library", "has"])
        inv.stdinIsTTY = false
        XCTAssertEqual(try CLIIDInput.collect(inv, stdin: { ["7", "album:8"] }),
                       [.init(kind: .song, id: "7"), .init(kind: .album, id: "8")])
        // No ids + a TTY → nothing to read → usage error.
        var tty = try parse(["library", "has"])
        tty.stdinIsTTY = true
        XCTAssertThrowsError(try CLIIDInput.collect(tty, stdin: { ["7"] }))
        // Ids given → piped stdin is ignored.
        var both = try parse(["library", "has", "--song", "1"])
        both.stdinIsTTY = false
        XCTAssertEqual(try CLIIDInput.collect(both, stdin: { XCTFail("must not read"); return [] }).count, 1)
        // --from-file - reads stdin with the --kind default.
        var dash = try parse(["library", "add", "--from-file", "-", "--kind", "album"])
        dash.stdinIsTTY = true
        XCTAssertEqual(try CLIIDInput.collect(dash, stdin: { ["10"] }), [.init(kind: .album, id: "10")])
    }

    func testCollectFromFileAndMissingFile() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pdjcli-\(UUID().uuidString).txt")
        try "1\n# c\nalbum:2\n".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let inv = try parse(["library", "add", "--from-file", tmp.path])
        XCTAssertEqual(try CLIIDInput.collect(inv, stdin: { [] }),
                       [.init(kind: .song, id: "1"), .init(kind: .album, id: "2")])
        let missing = try parse(["library", "add", "--from-file", tmp.path + ".nope"])
        XCTAssertThrowsError(try CLIIDInput.collect(missing, stdin: { [] })) { e in
            XCTAssertTrue(e is CLIUsageError)
        }
        XCTAssertThrowsError(try CLIIDInput.collect(try parse(["library", "add", "--song", "1", "--kind", "track"]), stdin: { [] }))
    }

    func testTooManyIDs() throws {
        var inv = try parse(["library", "add", "--from-file", "-"])
        inv.stdinIsTTY = true
        let lines = (1...(CLIIDInput.maxIDs + 1)).map(String.init)
        XCTAssertThrowsError(try CLIIDInput.collect(inv, stdin: { lines }))
    }

    func testStorefrontValidation() throws {
        XCTAssertEqual(try LibraryArgs.storefront(try parse(["library", "add", "--storefront", "US", "--song", "1"])), "us")
        XCTAssertNil(try LibraryArgs.storefront(try parse(["library", "add", "--song", "1"])))
        XCTAssertThrowsError(try LibraryArgs.storefront(try parse(["library", "add", "--storefront", "u$", "--song", "1"])))
    }

    func testAddRequestShape() throws {
        var inv = try parse(["library", "add", "--song", "1", "--album", "2", "--storefront", "jp", "--force"])
        inv.stdinIsTTY = true
        let req = try XCTUnwrap(try LibraryAddCommand.request(inv, stdin: { [] }))
        XCTAssertEqual(req.command, "library.add")
        XCTAssertEqual(req.strings("songs"), ["1"])
        XCTAssertEqual(req.strings("albums"), ["2"])
        XCTAssertEqual(req.string("storefront"), "jp")
        XCTAssertTrue(req.bool("force"))
        XCTAssertEqual(req.v, 1)
    }
}
