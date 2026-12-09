import XCTest
@testable import PocketDJ

/// The web-add result mapping + batch driver behind `pocketdj library add|has` and the Mac app's
/// own Add buttons (macOS has no native `MusicLibrary.add`).
@MainActor
final class AppleMusicLibraryBatchAddTests: XCTestCase {

    // MARK: scaffolding

    /// Scripted sender: a handler maps each request to (status, body); every request is recorded.
    @MainActor final class FakeSender: AppleMusicWebSender {
        var canSend = true
        var retryAfter: TimeInterval?
        var lastRetryAfter: TimeInterval? { retryAfter }
        var handler: (URLRequest) -> (Int, Data) = { _ in (200, Data()) }
        private(set) var sent: [URLRequest] = []
        func send(_ request: URLRequest) async throws -> (data: Data, status: Int) {
            sent.append(request)
            let (s, d) = handler(request)
            return (d, s)
        }
        var posts: [URLRequest] { sent.filter { $0.httpMethod == "POST" } }
        func urls(containing s: String) -> [String] { sent.compactMap { $0.url?.absoluteString }.filter { $0.contains(s) } }
    }

    private func catalog(_ rows: [(id: String, inLib: Bool?)]) -> Data {
        let data: [[String: Any]] = rows.map { r in
            var o: [String: Any] = ["id": r.id, "attributes": ["name": "Title \(r.id)", "artistName": "Artist"]]
            if let l = r.inLib { o["relationships"] = ["library": ["data": l ? [["id": "i.\(r.id)", "type": "library-songs"]] : []]] }
            return o
        }
        return try! JSONSerialization.data(withJSONObject: ["data": data])
    }
    private func isLookup(_ r: URLRequest) -> Bool {
        r.httpMethod != "POST" && (r.url?.path.contains("/v1/catalog/") ?? false) && !(r.url?.path.hasSuffix("/library") ?? false)
    }
    private func ids(_ r: URLRequest) -> [String] {
        URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "ids" }?.value?
            .split(separator: ",").map(String.init) ?? []
    }
    private let noSleep: @Sendable (TimeInterval) async -> Void = { _ in }

    // MARK: pure mapping

    func testOutcomeMapping() {
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 202, body: Data()), .added)
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 200, body: Data()), .added)
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 404, body: Data()), .notFound)
        let body = Data(#"{"errors":[{"title":"Forbidden","detail":"Missing subscription"}]}"#.utf8)
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 403, body: body),
                       .error(status: 403, message: "Forbidden: Missing subscription"))
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 500, body: Data()), .error(status: 500, message: "HTTP 500"))
        XCTAssertEqual(AppleMusicLibraryBatchAdd.outcome(status: 400, body: Data("plain".utf8)), .error(status: 400, message: "plain"))
    }

    func testPlan() {
        let p: [String: AppleMusicWebAPI.CatalogPresence] = [
            "1": .init(title: nil, artist: nil, inLibrary: true),
            "2": .init(title: nil, artist: nil, inLibrary: false),
            "3": .init(title: nil, artist: nil, inLibrary: nil),
        ]
        XCTAssertEqual(AppleMusicLibraryBatchAdd.plan(ids: ["1", "2", "3", "4"], presence: p, force: false),
                       [.skip(id: "1", .alreadyInLibrary), .post(id: "2"), .post(id: "3"), .skip(id: "4", .notFound)])
        XCTAssertEqual(AppleMusicLibraryBatchAdd.plan(ids: ["1", "4"], presence: p, force: true),
                       [.post(id: "1"), .skip(id: "4", .notFound)])
    }

    func testRequestAndParserShapes() throws {
        let r = AppleMusicWebAPI.catalogLookupRequest(kind: .albums, storefront: "us", ids: ["1", "2"], includeLibrary: true)
        XCTAssertEqual(r.url?.path, "/v1/catalog/us/albums")
        XCTAssertEqual(URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems?.map { "\($0.name)=\($0.value ?? "")" },
                       ["ids=1,2", "include=library"])
        let plain = AppleMusicWebAPI.catalogLookupRequest(kind: .songs, storefront: "us", ids: ["1"], includeLibrary: false)
        XCTAssertFalse(plain.url!.absoluteString.contains("include"))
        XCTAssertEqual(AppleMusicWebAPI.catalogLibraryRelationshipRequest(kind: .songs, storefront: "gb", id: "9").url?.path,
                       "/v1/catalog/gb/songs/9/library")
        // storefront / id cannot splice path segments
        let spliced = AppleMusicWebAPI.catalogLibraryRelationshipRequest(kind: .songs, storefront: "us/../x", id: "9")
        XCTAssertTrue(spliced.url!.absoluteString.contains("/v1/catalog/us%2F..%2Fx/songs/9/library"), spliced.url!.absoluteString)
        let parsed = AppleMusicWebAPI.parseCatalogLookup(catalog([("1", true), ("2", false), ("3", nil)]))
        XCTAssertEqual(parsed["1"]?.inLibrary, true)
        XCTAssertEqual(parsed["2"]?.inLibrary, false)
        XCTAssertNil(parsed["3"]?.inLibrary)
        XCTAssertEqual(parsed["1"]?.title, "Title 1")
        XCTAssertEqual(AppleMusicWebAPI.parseCatalogLookup(Data("junk".utf8)), [:])
        XCTAssertEqual(AppleMusicWebAPI.parseLibraryRelationship(Data(#"{"data":[{"id":"x"}]}"#.utf8)), true)
        XCTAssertEqual(AppleMusicWebAPI.parseLibraryRelationship(Data(#"{"data":[]}"#.utf8)), false)
        XCTAssertNil(AppleMusicWebAPI.parseLibraryRelationship(Data("x".utf8)))
    }

    // MARK: driver

    func testAddedAlreadyNotFoundAndNoPostForSkipped() async throws {
        let s = FakeSender()
        s.handler = { [self] r in
            if r.httpMethod == "POST" { return (202, Data()) }
            return (200, catalog([("10", false), ("11", true)]))   // 12 is absent → not found
        }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["10", "11", "12"], storefront: "us",
                                                            force: false, sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.added, .alreadyInLibrary, .notFound])
        XCTAssertEqual(items.map(\.id), ["10", "11", "12"])
        XCTAssertEqual(items[0].title, "Title 10")
        XCTAssertEqual(s.posts.count, 1, "only the id that needs adding is POSTed")
        XCTAssertEqual(s.posts[0].url?.path, "/v1/me/library")
        XCTAssertEqual(URLComponents(url: s.posts[0].url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.name, "ids[songs]")
        XCTAssertEqual(s.posts[0].url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }, "10")
    }

    func testForcePostsEvenWhenAlreadyInLibrary() async throws {
        let s = FakeSender()
        s.handler = { [self] r in r.httpMethod == "POST" ? (202, Data()) : (200, catalog([("1", true)])) }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .albums, ids: ["1"], storefront: "us", force: true,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.added])
        XCTAssertEqual(s.posts.count, 1)
        XCTAssertTrue(s.posts[0].url!.absoluteString.contains("ids[albums]") || s.posts[0].url!.absoluteString.contains("ids%5Balbums%5D"))
    }

    func testPostErrorsArePerIdAndDoNotStopTheBatch() async throws {
        let s = FakeSender()
        s.handler = { [self] r in
            if r.httpMethod == "POST" {
                let id = ids(r).first ?? URLComponents(url: r.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
                switch id { case "1": return (500, Data()); case "2": return (404, Data()); case "3": return (400, Data(#"{"errors":[{"title":"Bad"}]}"#.utf8)); default: return (202, Data()) }
            }
            return (200, catalog([("1", false), ("2", false), ("3", false), ("4", false)]))
        }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1", "2", "3", "4"], storefront: "us",
                                                            force: false, sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.error(status: 500, message: "HTTP 500"), .notFound,
                                              .error(status: 400, message: "Bad"), .added])
        XCTAssertEqual(s.posts.count, 4)
    }

    func testAuthFailureOnPostAbortsTheRun() async {
        let s = FakeSender()
        s.handler = { [self] r in r.httpMethod == "POST" ? (403, Data()) : (200, catalog([("1", false), ("2", false)])) }
        do {
            _ = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1", "2"], storefront: "us", force: false,
                                                        sender: s, sleep: noSleep)
            XCTFail("expected notAuthorized")
        } catch {
            guard case PlaylistWriteBackError.notAuthorized = error else { return XCTFail("\(error)") }
            XCTAssertEqual(s.posts.count, 1, "stop at the first 403 rather than hammering every id")
        }
    }

    func testLookup5xxMarksTheWholeChunkAsErrorWithoutPosting() async throws {
        let s = FakeSender()
        s.handler = { _ in (503, Data()) }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1", "2"], storefront: "us", force: false,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.count, 2)
        for it in items {
            guard case .error(let st, _) = it.outcome else { return XCTFail("\(it)") }
            XCTAssertEqual(st, 503)
        }
        XCTAssertTrue(s.posts.isEmpty)
    }

    func test404LookupMeansNotFound() async throws {
        let s = FakeSender()
        s.handler = { _ in (404, Data()) }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1"], storefront: "us", force: false,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.notFound])
        XCTAssertTrue(s.posts.isEmpty)
    }

    func test429IsRetriedOnceHonouringRetryAfter() async throws {
        let s = FakeSender()
        s.retryAfter = 7
        var postAttempts = 0
        s.handler = { [self] r in
            if r.httpMethod == "POST" { postAttempts += 1; return postAttempts == 1 ? (429, Data()) : (202, Data()) }
            return (200, catalog([("1", false)]))
        }
        let slept = SleepLog()
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1"], storefront: "us", force: false,
                                                            sender: s, sleep: { await slept.add($0) })
        XCTAssertEqual(items.map(\.outcome), [.added])
        XCTAssertEqual(s.posts.count, 2)
        let waits = await slept.values
        XCTAssertEqual(waits, [7])
    }

    func testSecond429IsNotRetriedAgainAndRetryAfterIsCapped() async throws {
        let s = FakeSender()
        s.retryAfter = 9999
        s.handler = { [self] r in r.httpMethod == "POST" ? (429, Data()) : (200, catalog([("1", false)])) }
        let slept = SleepLog()
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1"], storefront: "us", force: false,
                                                            sender: s, sleep: { await slept.add($0) })
        XCTAssertEqual(items.map(\.outcome), [.error(status: 429, message: "HTTP 429")])
        XCTAssertEqual(s.posts.count, 2)
        let waits = await slept.values
        XCTAssertEqual(waits, [AppleMusicLibraryBatchAdd.maxRetryAfter])
    }

    func testLookupIsChunkedBy100() async throws {
        let s = FakeSender()
        s.handler = { [self] r in r.httpMethod == "POST" ? (202, Data()) : (200, catalog(ids(r).map { ($0, true) })) }
        let all = (1...250).map(String.init)
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: all, storefront: "us", force: false,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.count, 250)
        XCTAssertEqual(s.sent.map { ids($0).count }, [100, 100, 50])
        XCTAssertTrue(s.posts.isEmpty, "all already in library")
    }

    // U5 fallback ---------------------------------------------------------------------------

    func testU5IncludeLibraryRejectedFallsBackToPlainLookupPlusPerIdMembership() async throws {
        let s = FakeSender()
        s.handler = { [self] r in
            let u = r.url!.absoluteString
            if r.httpMethod == "POST" { return (202, Data()) }
            if u.hasSuffix("/library") { return u.contains("/songs/1/") ? (200, Data(#"{"data":[{"id":"i.1"}]}"#.utf8)) : (200, Data(#"{"data":[]}"#.utf8)) }
            if u.contains("include=library") { return (400, Data()) }
            return (200, catalog([("1", nil), ("2", nil)]))
        }
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1", "2"], storefront: "us", force: false,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.alreadyInLibrary, .added])
        XCTAssertEqual(s.urls(containing: "/library").filter { !$0.contains("/v1/me/library") }.count, 2)
        XCTAssertEqual(s.posts.count, 1)
    }

    func testU5WhenMembershipCannotBeDeterminedWePostAnyway() async throws {
        let s = FakeSender()
        s.handler = { [self] r in
            let u = r.url!.absoluteString
            if r.httpMethod == "POST" { return (202, Data()) }
            if u.hasSuffix("/library") { return (500, Data()) }    // relationship route also broken
            return (200, catalog([("1", nil)]))
        }
        let lk = try await AppleMusicLibraryBatchAdd.lookup(kind: .songs, ids: ["1"], storefront: "us", sender: s, sleep: noSleep)
        XCTAssertNil(lk.presence["1"]?.inLibrary)
        let items = try await AppleMusicLibraryBatchAdd.run(kind: .songs, ids: ["1"], storefront: "us", force: false,
                                                            sender: s, sleep: noSleep)
        XCTAssertEqual(items.map(\.outcome), [.added], "an add is idempotent, so unknown membership must still add")
    }

    // The macOS native-closure route -------------------------------------------------------------

    func testNativeUnavailableGoesStraightToTheWebRoute() async throws {
        let s = FakeSender()
        s.handler = { _ in (202, Data()) }
        var diag: [String] = []
        let result = try await AppleMusicLibraryAddFallback.run(
            kind: .songs, storeID: "55", sender: s, diag: { diag.append($0) },
            native: { throw AppleMusicLibraryAddFallback.NativeUnavailable() }, probe: { false })
        XCTAssertEqual(result, .webAccepted)
        XCTAssertEqual(s.posts.count, 1)
        XCTAssertEqual(s.posts[0].url?.path, "/v1/me/library")
    }

    func testNativeUnavailableWithWebFailureThrowsTheWebStatus() async {
        let s = FakeSender()
        s.handler = { _ in (403, Data()) }
        do {
            _ = try await AppleMusicLibraryAddFallback.run(
                kind: .albums, storeID: "55", sender: s, diag: { _ in },
                native: { throw AppleMusicLibraryAddFallback.NativeUnavailable() }, probe: { false })
            XCTFail("expected failure")
        } catch {
            let ns = error as NSError
            XCTAssertEqual(ns.domain, AppleMusicLibraryAddFallback.webFallbackErrorDomain)
            XCTAssertEqual(ns.code, 403)
        }
    }

    // service ----------------------------------------------------------------------------------

    private func service(_ s: FakeSender, auth: String = "authorized", canPlay: Bool = true,
                         rip: CLIAppleMusicService.RipServerTarget? = nil,
                         health: (Bool, Bool) = (false, false)) -> CLIAppleMusicService {
        CLIAppleMusicService(sender: s, environment: .init(
            appleMusicEnabled: { true }, authorization: { auth }, canPlayCatalog: { canPlay },
            ripServer: { rip }, ripHealth: { _, _ in health }, agentMode: { "app" }), sleep: noSleep)
    }

    func testServiceAddResolvesStorefrontAndSummarizes() async throws {
        let s = FakeSender()
        s.handler = { [self] r in
            let u = r.url!.absoluteString
            if u.contains("/v1/me/storefront") { return (200, Data(#"{"data":[{"id":"gb"}]}"#.utf8)) }
            if r.httpMethod == "POST" { return (202, Data()) }
            return (200, catalog([("1", false), ("2", true)]))
        }
        let resp = await service(s).add(CLIRequest(command: "library.add", args: ["songs": .array([.string("1"), .string("2"), .string("3")])]))
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.data?["storefront"]?.stringValue, "gb")
        let sum = try XCTUnwrap(resp.data?["summary"])
        XCTAssertEqual(sum["added"]?.intValue, 1)
        XCTAssertEqual(sum["alreadyInLibrary"]?.intValue, 1)
        XCTAssertEqual(sum["notFound"]?.intValue, 1)
        XCTAssertEqual(sum["errors"]?.intValue, 0)
        XCTAssertEqual(resp.data?["results"]?.arrayValue?.first?["outcome"]?.stringValue, "added")
        XCTAssertTrue(s.urls(containing: "/v1/catalog/gb/songs").count >= 1)
    }

    func testServiceRefusesWhenNotAuthorizedOrNoSubscription() async {
        let s = FakeSender()
        let req = CLIRequest(command: "library.add", args: ["songs": .array([.string("1")])])
        let unauth = await service(s, auth: "notDetermined").add(req)
        XCTAssertEqual(unauth.error?.code, .notAuthorized)
        XCTAssertTrue(unauth.error?.hint?.contains("open PocketDJ") == true)
        let nosub = await service(s, canPlay: false).add(req)
        XCTAssertEqual(nosub.error?.code, .noSubscription)
        s.canSend = false
        let cant = await service(s).has(req)
        XCTAssertEqual(cant.error?.code, .notAuthorized)
        XCTAssertTrue(s.sent.isEmpty, "no network when refused")
    }

    func testServiceAuth403MapsToNotAuthorizedWithoutLeakingBodies() async {
        let s = FakeSender()
        s.handler = { _ in (403, Data("secret-body-token-xyz".utf8)) }
        let resp = await service(s).search(CLIRequest(command: "search", args: ["term": .string("x"), "storefront": .string("us")]))
        XCTAssertEqual(resp.error?.code, .notAuthorized)
        let encoded = String(decoding: (try? JSONEncoder().encode(resp)) ?? Data(), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret-body-token-xyz"))
    }

    func testServiceHasReportsFoundAndMembership() async throws {
        let s = FakeSender()
        s.handler = { [self] _ in (200, catalog([("1", true), ("2", false)])) }
        let resp = await service(s).has(CLIRequest(command: "library.has", args: [
            "songs": .array([.string("1"), .string("2"), .string("3")]), "storefront": .string("us")]))
        let rows = try XCTUnwrap(resp.data?["results"]?.arrayValue)
        XCTAssertEqual(rows.map { $0["found"]?.boolValue }, [true, true, false])
        XCTAssertEqual(rows[0]["inLibrary"]?.boolValue, true)
        XCTAssertEqual(rows[1]["inLibrary"]?.boolValue, false)
        XCTAssertEqual(rows[2]["inLibrary"]?.boolValue, false)
    }

    func testServiceSearchShape() async throws {
        let s = FakeSender()
        let body = #"{"results":{"songs":{"data":[{"id":"5","attributes":{"name":"One More Time","artistName":"Daft Punk","albumName":"Discovery","durationInMillis":320000}}]}}}"#
        s.handler = { _ in (200, Data(body.utf8)) }
        let resp = await service(s).search(CLIRequest(command: "search", args: ["term": .string("daft"), "limit": .int(3), "storefront": .string("us")]))
        let row = try XCTUnwrap(resp.data?["results"]?.arrayValue?.first)
        XCTAssertEqual(row["id"]?.stringValue, "5")
        XCTAssertEqual(row["durationSeconds"]?.intValue, 320)
        XCTAssertEqual(row["album"]?.stringValue, "Discovery")
        XCTAssertTrue(s.sent[0].url!.absoluteString.contains("limit=3"))
    }

    func testStatusReportsRipServerWithoutTheToken() async throws {
        let s = FakeSender()
        s.handler = { _ in (200, Data(#"{"data":[{"id":"us"}]}"#.utf8)) }
        let svc = service(s, rip: .init(url: "http://rip.example:8787", token: "SUPER-SECRET-TOKEN"), health: (true, true))
        let resp = await svc.status(CLIRequest(command: "status"))
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.data?["ripServer"]?["url"]?.stringValue, "http://rip.example:8787")
        XCTAssertEqual(resp.data?["ripServer"]?["ok"]?.boolValue, true)
        XCTAssertEqual(resp.data?["appleMusic"]?["storefront"]?.stringValue, "us")
        let encoded = String(decoding: try JSONEncoder().encode(resp), as: UTF8.self)
        XCTAssertFalse(encoded.contains("SUPER-SECRET-TOKEN"))
    }

    func testStatusRipServerNullWhenNothingConfiguredOrListening() async {
        let s = FakeSender()
        s.canSend = false
        let none = await service(s, auth: "denied", health: (false, false)).status(CLIRequest(command: "status"))
        XCTAssertEqual(none.data?["ripServer"], .null)
        XCTAssertEqual(none.data?["appleMusic"]?["authorization"]?.stringValue, "denied")
        // Nothing configured but localhost:8787 answers → reported.
        let local = await service(s, health: (true, true)).status(CLIRequest(command: "status"))
        XCTAssertEqual(local.data?["ripServer"]?["url"]?.stringValue, CLIAppleMusicService.defaultRipURL)
    }

    func testRouterStampsAgentAndRejectsBadRequests() async {
        let router = CLIAgentRouter(info: CLIAgentInfo(version: "1", build: "2", mode: "headless"))
        router.register("ping") { _ in .success(id: "ignored", data: .string("pong")) }
        let ok = await router.handle(CLIRequest(command: "ping", id: "r1"))
        XCTAssertTrue(ok.ok)
        XCTAssertEqual(ok.id, "r1")
        XCTAssertEqual(ok.agent?.mode, "headless")
        let unknown = await router.handle(CLIRequest(command: "nope"))
        XCTAssertEqual(unknown.error?.code, .unknownCommand)
        let old = await router.handle(CLIRequest(command: "ping", v: 99))
        XCTAssertEqual(old.error?.code, .protocolMismatch)
        XCTAssertEqual(old.agent?.version, "1")
    }
}

private actor SleepLog {
    private(set) var values: [TimeInterval] = []
    func add(_ v: TimeInterval) { values.append(v) }
}
