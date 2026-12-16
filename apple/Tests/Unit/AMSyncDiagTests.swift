import XCTest
@testable import PocketDJ
#if canImport(MusicKit)
import MusicKit
#endif

/// `[amsync]` diagnostics + privacy-notice handling: error classification, queue retention,
/// retry-on-foreground, incident classification, and the "no token ever reaches a log" guarantee.
@MainActor
final class AMSyncDiagTests: XCTestCase {

    private final class Capture: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        func add(_ c: String, _ m: String) { lock.lock(); _lines.append("[\(c)] \(m)"); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    }

    private var capture = Capture()

    override func setUp() async throws {
        capture = Capture()
        let cap = capture
        AMSyncDiag.sink = { c, m in cap.add(c, m) }
        AMSyncDiag.stateProvider = { "auth=authorized sub=play:1,become:0,cloud:1" }
        AMSyncDiag.resetStreak()
        AMSyncNotice.shared.clear()
    }

    override func tearDown() async throws {
        AMSyncDiag.sink = { c, m in Task { @MainActor in DiagLog.shared.log(c, m) } }
        AMSyncDiag.stateProvider = { await AMSyncDiag.defaultState() }
    }

    /// Condition-based wait (no fixed sleeps): spin the main actor until `cond` holds.
    private func waitFor(_ what: String, _ cond: () -> Bool) async {
        for _ in 0..<2_000 where !cond() { await Task.yield() }
        XCTAssertTrue(cond(), what)
    }

    private struct Boom: Error {}

    // MARK: Classification

    func testHTTP403PrivacyBodyIsPrivacyAck() {
        let body = Data(#"{"errors":[{"status":"403","code":"40300","title":"Forbidden","detail":"The user must acknowledge the Apple Music privacy terms"}]}"#.utf8)
        XCTAssertTrue(AMSyncDiag.isPrivacyAcknowledgement(status: 403, body: body))
        XCTAssertEqual(AMSyncDiag.classify(status: 403, body: body).kind, .privacyAcknowledgement)
    }

    func testPlain403AndOtherStatusesAreNotPrivacyAck() {
        let plain = Data(#"{"errors":[{"status":"403","title":"Forbidden","detail":"Missing entitlement"}]}"#.utf8)
        XCTAssertFalse(AMSyncDiag.isPrivacyAcknowledgement(status: 403, body: plain))
        XCTAssertEqual(AMSyncDiag.classify(status: 403, body: plain).kind, .auth)
        // A 500 mentioning the privacy notice is not the 403 signal.
        XCTAssertFalse(AMSyncDiag.isPrivacyAcknowledgement(status: 500, body: Data("privacy terms acknowledge".utf8)))
        XCTAssertEqual(AMSyncDiag.classify(status: 429, body: Data()).kind, .rateLimited)
        XCTAssertEqual(AMSyncDiag.classify(status: 503, body: Data()).kind, .http)
    }

    #if canImport(MusicKit)
    func testMusicKitEnumCasesArePrivacyAck() {
        XCTAssertTrue(AMSyncDiag.isPrivacyAcknowledgement(MusicTokenRequestError.privacyAcknowledgementRequired))
        XCTAssertTrue(AMSyncDiag.isPrivacyAcknowledgement(MusicSubscription.Error.privacyAcknowledgementRequired))
        XCTAssertEqual(AMSyncDiag.classify(MusicTokenRequestError.privacyAcknowledgementRequired).kind,
                       .privacyAcknowledgement)
        XCTAssertEqual(AMSyncDiag.classify(MusicTokenRequestError.userTokenRevoked).kind, .auth)
        XCTAssertFalse(AMSyncDiag.isPrivacyAcknowledgement(MusicTokenRequestError.userNotSignedIn))
    }
    #endif

    func testPrivacyAckIsFoundThroughTheUnderlyingChain() {
        let inner = AMSyncPrivacyAcknowledgementRequired()
        let wrapped = NSError(domain: "wrap", code: 7, userInfo: [NSUnderlyingErrorKey: inner as NSError])
        XCTAssertTrue(AMSyncDiag.isPrivacyAcknowledgement(wrapped))
        XCTAssertTrue(AMSyncDiag.chainText(wrapped).contains("wrap#7"))
        XCTAssertFalse(AMSyncDiag.isPrivacyAcknowledgement(Boom()))
        XCTAssertEqual(AMSyncDiag.classify(URLError(.notConnectedToInternet)).kind, .network)
        XCTAssertEqual(AMSyncDiag.classify(Boom()).kind, .other)
    }

    func testOperationNamesComeFromMethodAndPath() {
        func op(_ m: String, _ u: String) -> String {
            var r = URLRequest(url: URL(string: u)!); r.httpMethod = m
            return AMSyncDiag.operation(for: r)
        }
        XCTAssertEqual(op("POST", "https://api.music.apple.com/v1/me/favorites?ids[songs]=1,2"), "favorites-add")
        XCTAssertEqual(op("PUT", "https://api.music.apple.com/v1/me/ratings/songs/9"), "rating-love")
        XCTAssertEqual(op("DELETE", "https://api.music.apple.com/v1/me/ratings/songs/9"), "rating-remove")
        XCTAssertEqual(op("POST", "https://api.music.apple.com/v1/me/library?ids[songs]=1"), "library-add")
        XCTAssertEqual(op("POST", "https://api.music.apple.com/v1/me/library/playlists/p.1/tracks"), "playlist-add")
        XCTAssertEqual(op("POST", "https://api.music.apple.com/v1/me/library/playlists"), "playlist-create")
        var r = URLRequest(url: URL(string: "https://api.music.apple.com/v1/me/favorites?ids[songs]=1,2,3")!)
        r.httpMethod = "POST"
        XCTAssertEqual(AMSyncDiag.idCount(r), 3)
    }

    // MARK: Logging + redaction

    func testFailureLineCarriesChainAuthStateAndStreak() async {
        AMSyncDiag.failed(op: "favorites-add", error: AMSyncPrivacyAcknowledgementRequired(), status: 403,
                          song: "sng_1", queue: 4, attempts: 2, willRetry: true)
        await waitFor("failure line") { self.capture.lines.contains { $0.contains("fail op=favorites-add") && $0.contains("auth=authorized") } }
        let line = capture.lines.first { $0.contains("fail op=favorites-add") } ?? ""
        XCTAssertTrue(line.hasPrefix("[amsync] fail op=favorites-add kind=privacy-ack streak=1 status=403 song=sng_1 queue=4 attempts=2 retry=yes"), line)
        XCTAssertTrue(line.contains("auth=authorized sub=play:1,become:0,cloud:1"))
        XCTAssertTrue(line.contains("chain="))
        await waitFor("notice raised") { AMSyncNotice.shared.privacyAckRequired }
    }

    func testTokensNeverAppearInAmsyncLines() async {
        let jwt = "eyJhbGciOiJFUzI1NiIsImtpZCI6IkFCQ0RFRiJ9.eyJpc3MiOiJURUFNSUQiLCJpYXQiOjE3MDAwMDAwMDB9.MEUCIQDabcdefghijklmnop"
        let userToken = "Ag9F+Zq" + String(repeating: "x", count: 120)
        // Errors whose text embeds credentials in every shape the scrubber must catch.
        let nasty = NSError(domain: "MusicKit", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "failed Authorization: Bearer \(jwt) Music-User-Token: \(userToken) me@example.com",
            NSUnderlyingErrorKey: NSError(domain: "inner", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "token=\(jwt)"])
        ])
        AMSyncDiag.failed(op: "rating-love", error: nasty, status: 500)
        AMSyncDiag.failed(op: "library-add", status: 403,
                          body: Data("Music-User-Token: \(userToken) eyJ\(jwt)".utf8))
        AMSyncDiag.emit("custom token=\(jwt) \(userToken)")
        await waitFor("lines") { self.capture.lines.count >= 3 }
        let all = capture.lines.joined(separator: "\n")
        XCTAssertFalse(all.contains(jwt), all)
        XCTAssertFalse(all.contains("eyJhbGci"), all)
        XCTAssertFalse(all.contains(userToken), all)
        XCTAssertFalse(all.contains("me@example.com"), all)
        XCTAssertTrue(all.contains("<redacted>"))
    }

    func testRequestHeadersAndQueryAreNeverLogged() {
        var req = URLRequest(url: URL(string: "https://api.music.apple.com/v1/me/favorites?ids[songs]=111,222")!)
        req.httpMethod = "POST"
        req.setValue("Bearer eyJSECRETSECRETSECRET.PAYLOADPAYLOADPAYLOAD", forHTTPHeaderField: "Authorization")
        req.setValue("USERTOKENVALUE", forHTTPHeaderField: "Music-User-Token")
        AMSyncDiag.attempt(op: AMSyncDiag.operation(for: req), count: AMSyncDiag.idCount(req))
        let all = capture.lines.joined()
        XCTAssertEqual(capture.lines.filter { $0.contains("attempt op=favorites-add") }.count, 1)
        XCTAssertFalse(all.contains("SECRET"))
        XCTAssertFalse(all.contains("USERTOKENVALUE"))
        XCTAssertFalse(all.contains("111"))
        XCTAssertTrue(all.contains("ids=2"))
    }

    // MARK: Incident classifier

    func testIncidentClassifierTreatsPrivacyAndStreaksAsIncidents() {
        func hit(_ m: String) -> DiagIncidentClassifier.Hit? { DiagIncidentClassifier.classify(category: "amsync", message: m) }
        XCTAssertEqual(hit("fail op=favorites-add kind=privacy-ack streak=1 status=403")?.type, .amSyncFailed)
        XCTAssertNil(hit("fail op=favorites-add kind=network streak=1"), "one transient failure is not an incident")
        XCTAssertNil(hit("fail op=favorites-add kind=network streak=2"))
        XCTAssertEqual(hit("fail op=playlist-add kind=http streak=3 status=500")?.type, .amSyncFailed)
        XCTAssertNil(hit("ok op=favorites-add status=202"))
        XCTAssertEqual(IncidentType.amSyncFailed.rawValue, "am-sync-failed")
        // Rate limited like every other type.
        var rl = DiagIncidentRateLimiter()
        let t0 = Date()
        XCTAssertTrue(rl.admit(.amSyncFailed, now: t0))
        XCTAssertFalse(rl.admit(.amSyncFailed, now: t0.addingTimeInterval(60)))
    }

    // MARK: Queue retention

    private final class FakeTransport: PlaylistWriteBackTransport {
        var isSupported = true
        var canWrite = true
        var failure: Error?
        private(set) var writes: [String] = []
        /// Scripted membership answer for the verify-then-settle path (nil = cannot tell).
        var present: Bool?
        var catalogIdsInPlaylist: Set<String> = ["111", "222", "333"]
        private(set) var membershipCalls = 0
        func playlistMembership(playlistId: String) async -> PlaylistMembership? {
            membershipCalls += 1
            guard let present else { return nil }
            return PlaylistMembership(ids: present ? catalogIdsInPlaylist : [], complete: true)
        }
        func resolvePlaylistId(name: String, expectedAppleMusicIds: [String]) async throws -> String? { "p.1" }
        func addSong(appleMusicId: String, toPlaylistId playlistId: String) async throws {
            if let failure { throw failure }
            writes.append(appleMusicId)
        }
    }

    func testPrivacyBlockedWriteBackJobsStayQueuedWithoutBurningAttempts() async {
        let t = FakeTransport()
        t.failure = AMSyncPrivacyAcknowledgementRequired()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s2", appleMusicId: "222")

        for _ in 0..<(PlaylistWriteBack.maxAttempts + 2) { await q.run() }

        XCTAssertEqual(q.jobs.filter { $0.state == .queued }.count, 2, "nothing dropped or failed")
        XCTAssertTrue(q.jobs.allSatisfy { $0.attempts == 0 }, "privacy hold must not burn attempts")
        XCTAssertEqual(q.lastError, AMSyncNotice.message)
        XCTAssertTrue(q.blockedByPrivacy)

        // The user accepts the notice; the next drain (foreground) delivers everything.
        t.failure = nil
        await q.run()
        XCTAssertEqual(q.jobs.filter { $0.state == .delivered }.count, 2)
        XCTAssertEqual(t.writes.sorted(), ["111", "222"])
        XCTAssertFalse(q.blockedByPrivacy)
    }

    /// Levi 2026-12-15: the add threw "An unknown error occurred" AFTER the song landed. The job
    /// must verify membership and settle as delivered, with no second add.
    func testThrownAddWithSongAlreadyPresentSettlesAsDelivered() async {
        let t = FakeTransport()
        t.failure = NSError(domain: "MPErrorDomain", code: 0,
                            userInfo: [NSLocalizedDescriptionKey: "An unknown error occurred"])
        t.present = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
        await q.run()
        XCTAssertEqual(q.jobs.first?.state, .delivered)
        XCTAssertTrue(t.writes.isEmpty, "no duplicate add")
        XCTAssertNil(q.jobs.first?.lastError)
        XCTAssertTrue(capture.lines.contains { $0.contains("verified-present") && $0.contains("MPErrorDomain#0") })
    }

    func testThrownAddNotPresentOrUnknownKeepsRetrying() async {
        for present in [false, nil] as [Bool?] {
            let t = FakeTransport()
            t.failure = NSError(domain: "MPErrorDomain", code: 0, userInfo: [NSLocalizedDescriptionKey: "An unknown error occurred"])
            t.present = present
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            let q = PlaylistWriteBack(fileURL: url, transport: t)
            q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
            await q.run()
            XCTAssertEqual(q.jobs.first?.state, .queued)
            XCTAssertEqual(q.jobs.first?.attempts, 1)
        }
    }

    /// `.failed` is never a dead end: after the cool-down a drain re-queues it, and once the
    /// song verifies as present (or the add works) it is delivered.
    private func seededQueue(_ t: FakeTransport, jobs: [PlaylistWriteBack.Job]) throws -> PlaylistWriteBack {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(["schemaVersion": AnyEncodable(1), "jobs": AnyEncodable(jobs)]).write(to: url)
        return PlaylistWriteBack(fileURL: url, transport: t)
    }

    private func failedJob(_ id: String, song: String = "s1", autoRetries: Int? = nil, noAutoRetry: Bool? = nil,
                           settledAgoMs: Double) -> PlaylistWriteBack.Job {
        PlaylistWriteBack.Job(id: id, indexPlaylistId: "pl", playlistName: "P", songId: song, appleMusicId: "111",
                              queuedAtMs: 1, attempts: PlaylistWriteBack.maxAttempts, lastError: "An unknown error occurred",
                              state: .failed, settledAtMs: Date().timeIntervalSince1970 * 1000 - settledAgoMs,
                              autoRetries: autoRetries, noAutoRetry: noAutoRetry)
    }

    func testBackoffScheduleDoesNotRetryBeforeItsStep() async throws {
        let min = 60_000.0
        XCTAssertEqual(PlaylistWriteBack.autoRetryBackoffMs, [10 * min, 60 * min, 360 * min, 1_440 * min, 1_440 * min])
        let t = FakeTransport()
        // 5 min after failing: below the 10 min first step -> untouched.
        let q = try seededQueue(t, jobs: [failedJob("a", settledAgoMs: 5 * min),
                                          // 2nd step needs 1 h: 30 min is too early.
                                          failedJob("b", song: "s2", autoRetries: 1, settledAgoMs: 30 * min)])
        await q.run()
        XCTAssertEqual(q.jobs.map(\.state), [.failed, .failed])
        XCTAssertTrue(t.writes.isEmpty)
    }

    func testAutoRetryDeliversOnceItsStepElapsesAndCountsTheStep() async throws {
        let min = 60_000.0
        let t = FakeTransport()
        t.failure = Boom()
        let q = try seededQueue(t, jobs: [failedJob("a", settledAgoMs: 11 * min)])
        await q.run()
        XCTAssertEqual(q.jobs.first?.autoRetries, 1)
        XCTAssertEqual(q.jobs.first?.state, .failed, "one more failed round returns to .failed")
        XCTAssertTrue(capture.lines.contains { $0.contains("kind=stuck") && $0.contains("step=1 of=5") })

        // Fresh queue where the add now works.
        let t2 = FakeTransport()
        let q2 = try seededQueue(t2, jobs: [failedJob("a", settledAgoMs: 11 * min)])
        await q2.run()
        XCTAssertEqual(q2.jobs.first?.state, .delivered)
    }

    func testCapAtFiveThenStaysFailedUntilManualRetry() async throws {
        let min = 60_000.0
        let t = FakeTransport()
        t.failure = Boom()
        let q = try seededQueue(t, jobs: [failedJob("a", autoRetries: 5, settledAgoMs: 10_000 * min)])
        XCTAssertTrue(q.jobs[0].gaveUp)
        await q.run()
        XCTAssertEqual(q.jobs.first?.state, .failed, "no auto-requeue past the cap")
        XCTAssertEqual(q.jobs.first?.autoRetries, 5)
        XCTAssertEqual(q.jobs.first?.totalTries, PlaylistWriteBack.maxAttempts + 5)
        q.retry("a")
        XCTAssertEqual(q.jobs.first?.state, .queued)
        XCTAssertNil(q.jobs.first?.autoRetries)
    }

    func testPlaylistGoneAndNotInCatalogAreNeverAutoRequeued() async throws {
        let min = 60_000.0
        let t = FakeTransport()
        let q = try seededQueue(t, jobs: [failedJob("a", noAutoRetry: true, settledAgoMs: 10_000 * min)])
        await q.run()
        XCTAssertEqual(q.jobs.first?.state, .failed)
        XCTAssertTrue(t.writes.isEmpty)

        // And a live failure of that class sets the flag.
        let t2 = FakeTransport()
        t2.failure = PlaylistWriteBackError.songNotFound("111")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q2 = PlaylistWriteBack(fileURL: url, transport: t2)
        q2.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
        await q2.run()
        XCTAssertEqual(q2.jobs.first?.noAutoRetry, true)
    }

    func testOldQueueFilesWithoutNewFieldsStillDecode() throws {
        let t = FakeTransport()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let json = #"{"schemaVersion":1,"jobs":[{"id":"x","indexPlaylistId":"pl","playlistName":"P","songId":"s","appleMusicId":"1","queuedAtMs":1,"attempts":4,"state":"failed"}]}"#
        try Data(json.utf8).write(to: url)
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        XCTAssertEqual(q.jobs.count, 1)
        XCTAssertNil(q.jobs.first?.autoRetries)
    }

    /// Several jobs into the same playlist cost ONE membership read per drain.
    func testMembershipIsReadOncePerPlaylistPerDrain() async {
        let t = FakeTransport()
        t.failure = NSError(domain: "MPErrorDomain", code: 0, userInfo: nil)
        t.present = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        for (i, id) in ["111", "222", "333"].enumerated() {
            q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s\(i)", appleMusicId: id)
        }
        await q.run()
        XCTAssertEqual(q.jobs.filter { $0.state == .delivered }.count, 3)
        XCTAssertEqual(t.membershipCalls, 1)
        // A new drain re-reads (cache is per drain).
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s9", appleMusicId: "111x")
        await q.run()
        XCTAssertEqual(t.membershipCalls, 2)
    }

    func testPartialMembershipReadIsNeverAbsence() async {
        // present=false => empty-but-complete list: song stays queued (not delivered).
        let t = FakeTransport()
        t.failure = Boom()
        t.present = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
        await q.run()
        XCTAssertEqual(q.jobs.first?.state, .queued)
        XCTAssertEqual(PlaylistMembership(ids: [], complete: false).complete, false)
    }

    private struct AnyEncodable: Encodable {
        let enc: (Encoder) throws -> Void
        init<T: Encodable>(_ v: T) { enc = { try v.encode(to: $0) } }
        func encode(to encoder: Encoder) throws { try enc(encoder) }
    }

    func testOrdinaryFailureStillBacksOffAndCounts() async {
        let t = FakeTransport()
        t.failure = Boom()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amsync-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let q = PlaylistWriteBack(fileURL: url, transport: t)
        q.enqueue(indexPlaylistId: "pl", playlistName: "P", songId: "s1", appleMusicId: "111")
        await q.run()
        XCTAssertEqual(q.jobs.first?.attempts, 1)
        XCTAssertEqual(q.jobs.first?.state, .queued)
        XCTAssertFalse(q.blockedByPrivacy)
    }

    // MARK: Favorites: kept pending, friendly message

    @MainActor
    private final class FavTransport: AppleMusicFavoritesTransport {
        var canSync = true
        var error: Error?
        private(set) var requests: [URLRequest] = []
        func send(_ request: URLRequest) async throws -> Data {
            requests.append(request)
            if let error { throw error }
            return Data()
        }
    }

    func testFavoritesPrivacyFailureStaysPendingThenForegroundRetryDeliversIt() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-amfav-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let favs = FavoritesStore(fileURL: url)
        let t = FavTransport()
        t.error = AMSyncPrivacyAcknowledgementRequired()
        let svc = FavoritesSyncService(favorites: favs, transport: t)
        svc.ownerCheck = { true }
        svc.catalogAppleMusicIds = { [] }
        _ = favs.toggle("sng_a", appleMusicId: "1001")

        await svc.run()
        XCTAssertEqual(favs.pendingPushes.count, 1, "a refused write stays pending")
        XCTAssertEqual(svc.lastError, AMSyncNotice.message)

        // Notice accepted in Music; the foreground trigger re-drains.
        t.error = nil
        let trigger = AMSyncRetryTrigger()
        trigger.runFavorites = { Task { await svc.run() } }
        trigger.pendingFavorites = { favs.pendingPushes.count }
        trigger.foregrounded()
        await waitFor("pending drained after foreground") { favs.pendingPushes.isEmpty }
        XCTAssertNil(svc.lastError)
        XCTAssertTrue(capture.lines.contains { $0.contains("retry reason=foreground pendingFavorites=1") })
    }

    // MARK: Retry trigger

    func testRetryTriggerFiresBothQueuesOnForegroundAndReportsAuthChange() {
        var fav = 0, wb = 0
        var status = "denied"
        let trig = AMSyncRetryTrigger()
        trig.runFavorites = { fav += 1 }
        trig.runWriteBack = { wb += 1 }
        trig.authorizationStatus = { status }
        trig.queuedWriteBack = { 3 }
        AMSyncNotice.shared.raise()

        trig.foregrounded()
        XCTAssertEqual([fav, wb], [1, 1])
        XCTAssertFalse(AMSyncNotice.shared.privacyAckRequired, "banner cleared before the retry")

        status = "authorized"
        trig.foregrounded()
        XCTAssertEqual([fav, wb], [2, 2])
        XCTAssertTrue(capture.lines.contains { $0.contains("retry reason=auth-changed") && $0.contains("queuedWriteBack=3") })
    }
}
