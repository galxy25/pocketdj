import XCTest
@testable import PocketDJ

final class CLIOutputTests: XCTestCase {

    private let cli = CLIBuildInfo(version: "1.0.6", build: "1")
    private let agent = CLIAgentInfo(version: "1.0.6", build: "1", mode: "app")

    // MARK: table

    func testTableAlignsColumnsAndTrimsTrailingBlanks() {
        let t = CLITable.render(headers: ["ID", "OUTCOME", "TITLE"],
                                rows: [["1", "added", "Song A"], ["22222", "not_found", ""]])
        XCTAssertEqual(t, """
        ID     OUTCOME    TITLE
        1      added      Song A
        22222  not_found
        """)
    }

    func testTableTruncatesLongCellsAndFlattensNewlines() {
        let t = CLITable.render(headers: ["A"], rows: [[String(repeating: "x", count: 100)], ["a\nb"]], maxCell: 10)
        let lines = t.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], String(repeating: "x", count: 9) + "…")
        XCTAssertEqual(lines[2], "a b")
    }

    // MARK: JSON envelope goldens

    func testEnvelopeSuccessGolden() throws {
        var r = CLIResponse.success(id: "1", data: .object(["storefront": .string("us"), "results": .array([])]))
        r.agent = agent
        let json = String(decoding: CLIJSON.envelope(command: "library.has", response: r, cli: cli), as: UTF8.self)
        XCTAssertEqual(json, """
        {
          "command" : "library.has",
          "data" : {
            "results" : [

            ],
            "storefront" : "us"
          },
          "meta" : {
            "agent" : {
              "build" : "1",
              "version" : "1.0.6"
            },
            "agentMode" : "app",
            "cli" : {
              "build" : "1",
              "version" : "1.0.6"
            },
            "protocol" : 1
          },
          "ok" : true
        }
        """)
    }

    func testEnvelopeFailureHasErrorAndNullAgent() throws {
        let r = CLIResponse.failure(id: "1", CLIErrorBody(.accessDisabled, "off", hint: "turn it on"))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(
            with: CLIJSON.envelope(command: "status", response: r, cli: cli)) as? [String: Any])
        XCTAssertEqual(obj["ok"] as? Bool, false)
        XCTAssertEqual(obj["command"] as? String, "status")
        let e = try XCTUnwrap(obj["error"] as? [String: Any])
        XCTAssertEqual(e["code"] as? String, "access_disabled")
        XCTAssertEqual(e["hint"] as? String, "turn it on")
        let meta = try XCTUnwrap(obj["meta"] as? [String: Any])
        XCTAssertTrue(meta["agent"] is NSNull)
        XCTAssertTrue(meta["agentMode"] is NSNull)
        XCTAssertTrue(obj["data"] is NSNull)
    }

    func testEnvelopeNeverContainsTokenLikeKeys() {
        let r = CLIResponse.success(id: "1", data: .object(["ripServer": .object(["url": .string("http://x"), "reachable": .bool(true), "ok": .bool(true)])]))
        let s = String(decoding: CLIJSON.envelope(command: "status", response: r, cli: cli), as: UTF8.self).lowercased()
        XCTAssertFalse(s.contains("token"))
    }

    // MARK: renderers + exit codes

    private func addResponse(_ rows: [(String, String, String)]) -> CLIResponse {
        var s = (a: 0, i: 0, n: 0, e: 0)
        let results: [CLIJSONValue] = rows.map { id, kind, outcome in
            switch outcome { case "added": s.a += 1; case "already_in_library": s.i += 1
            case "not_found": s.n += 1; default: s.e += 1 }
            var o: [String: CLIJSONValue] = ["id": .string(id), "kind": .string(kind), "outcome": .string(outcome),
                                            "title": .string("T\(id)"), "artist": .string("A")]
            if outcome == "error" { o["httpStatus"] = .int(500); o["message"] = .string("boom") }
            return .object(o)
        }
        return .success(id: "1", data: .object([
            "storefront": .string("us"), "results": .array(results),
            "summary": .object(["added": .int(s.a), "alreadyInLibrary": .int(s.i), "notFound": .int(s.n), "errors": .int(s.e)])]))
    }

    func testLibraryAddRenderAndExitCodes() {
        let ok = addResponse([("1", "song", "added"), ("2", "song", "already_in_library")])
        XCTAssertEqual(LibraryAddCommand.exitCode(ok), .ok)
        let text = LibraryAddCommand.render(ok)
        XCTAssertTrue(text.contains("added"))
        XCTAssertTrue(text.contains("added 1, already in library 1, not found 0, errors 0"), text)

        XCTAssertEqual(LibraryAddCommand.exitCode(addResponse([("1", "song", "added"), ("2", "song", "not_found")])), .partial)
        let err = addResponse([("1", "song", "error")])
        XCTAssertEqual(LibraryAddCommand.exitCode(err), .partial)
        XCTAssertTrue(LibraryAddCommand.render(err).contains("boom"))

        let denied = CLIResponse.failure(id: "1", CLIErrorBody(.notAuthorized, "no", hint: "open PocketDJ"))
        XCTAssertEqual(LibraryAddCommand.exitCode(denied), .notAuthorized)
        XCTAssertEqual(LibraryAddCommand.render(denied), "error: no\nhint: open PocketDJ")
    }

    func testLibraryHasExitCodeTreatsAnythingNotConfirmedAsMissing() {
        func has(_ rows: [[String: CLIJSONValue]]) -> CLIResponse {
            .success(id: "1", data: .object(["storefront": .string("us"), "results": .array(rows.map { .object($0) })]))
        }
        let yes: [String: CLIJSONValue] = ["id": .string("1"), "kind": .string("song"), "found": .bool(true), "inLibrary": .bool(true)]
        let no: [String: CLIJSONValue] = ["id": .string("2"), "kind": .string("song"), "found": .bool(true), "inLibrary": .bool(false)]
        let unknown: [String: CLIJSONValue] = ["id": .string("3"), "kind": .string("song"), "found": .bool(true), "inLibrary": .null]
        let missing: [String: CLIJSONValue] = ["id": .string("4"), "kind": .string("song"), "found": .bool(false), "inLibrary": .bool(false)]
        XCTAssertEqual(LibraryHasCommand.exitCode(has([yes])), .ok)
        XCTAssertEqual(LibraryHasCommand.exitCode(has([yes, no])), .partial)
        XCTAssertEqual(LibraryHasCommand.exitCode(has([yes, unknown])), .partial)
        XCTAssertEqual(LibraryHasCommand.exitCode(has([yes, missing])), .partial)
        let text = LibraryHasCommand.render(has([yes, no, unknown, missing]))
        for word in ["yes", "no", "unknown", "not found"] { XCTAssertTrue(text.contains(word), word) }
    }

    func testSearchRender() {
        let r = CLIResponse.success(id: "1", data: .object(["storefront": .string("us"), "term": .string("x"), "results": .array([
            .object(["id": .string("9"), "title": .string("One More Time"), "artist": .string("Daft Punk"),
                     "album": .string("Discovery"), "durationSeconds": .int(320)])])]))
        let text = SearchCommand.render(r)
        XCTAssertTrue(text.contains("5:20"), text)
        XCTAssertTrue(text.contains("Daft Punk"))
        XCTAssertEqual(SearchCommand.exitCode(r), .ok)
        let empty = CLIResponse.success(id: "1", data: .object(["results": .array([])]))
        XCTAssertEqual(SearchCommand.render(empty), "no results")
    }

    func testStatusRenderAndExit() {
        func status(auth: String, play: Bool) -> CLIResponse {
            var r = CLIResponse.success(id: "1", data: .object([
                "agent": .object(["reachable": .bool(true), "mode": .string("app"), "version": .string("1.0.6"), "build": .string("1")]),
                "appleMusic": .object(["enabled": .bool(true), "authorization": .string(auth), "canPlayCatalog": .bool(play), "storefront": .string("us")]),
                "ripServer": .object(["url": .string("http://localhost:8787"), "reachable": .bool(true), "ok": .bool(true)])]))
            r = StatusCommand.finalize(r, cli: cli)
            return r
        }
        let good = status(auth: "authorized", play: true)
        XCTAssertEqual(StatusCommand.exitCode(good), .ok)
        let text = StatusCommand.render(good)
        XCTAssertTrue(text.contains("reachable, app mode"), text)
        XCTAssertTrue(text.contains("healthy"), text)
        XCTAssertEqual(StatusCommand.exitCode(status(auth: "denied", play: false)), .notAuthorized)
        XCTAssertEqual(StatusCommand.exitCode(status(auth: "authorized", play: false)), .notAuthorized)
    }

    func testStatusWhenUnreachableStillAnswers() throws {
        let r = try XCTUnwrap(StatusCommand.whenUnreachable(CLIErrorBody(.agentUnreachable, "not running"), cli: cli))
        XCTAssertFalse(r.ok)
        XCTAssertEqual(StatusCommand.exitCode(r), .agentUnreachable)
        XCTAssertEqual(r.data?["agent"]?["reachable"]?.boolValue, false)
        XCTAssertTrue(StatusCommand.render(r).contains("not reachable"))
    }

    func testVersionWorksWithoutAgentAndWithOne() throws {
        let local = try XCTUnwrap(VersionCommand.whenUnreachable(CLIErrorBody(.agentUnreachable, "x"), cli: cli))
        XCTAssertTrue(local.ok)
        XCTAssertEqual(VersionCommand.exitCode(local), .ok)
        XCTAssertTrue(VersionCommand.render(local).contains("agent: not running"))

        var served = CLIResponse.success(id: "1", data: .object(["protocol": .int(1)]))
        served.agent = agent
        let merged = VersionCommand.finalize(served, cli: cli)
        XCTAssertEqual(merged.data?["cli"]?["version"]?.stringValue, "1.0.6")
        XCTAssertEqual(merged.data?["agent"]?["mode"]?.stringValue, "app")
        XCTAssertTrue(VersionCommand.render(merged).contains("PocketDJ 1.0.6"))
        // An agent error (e.g. protocol mismatch) degrades to the local answer, never a failure.
        let bad = CLIResponse.failure(id: "1", CLIErrorBody(.protocolMismatch, "v"))
        XCTAssertTrue(VersionCommand.finalize(bad, cli: cli).ok)
    }
}
