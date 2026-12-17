import XCTest
@testable import PocketDJ

/// Remote-debug request channel (docs/design/remote-diag-requests.md): request auth + parsing,
/// allowlist redaction (no secret field may leak), one-shot answering against a fake S3, incident
/// classification/rate limiting, the run-marker verdict, and the dead-air tally. No network, no
/// fixed sleeps — every async step is awaited directly.
@MainActor
final class DiagRemoteRequestsTests: XCTestCase {

    // MARK: Fakes

    /// In-memory S3: one inbox object + every PUT recorded. Ignores ETags (always 200) so the
    /// one-shot guarantee is proven by the ledger, not by caching.
    actor FakeStore: DiagObjectStore {
        var inbox: Data?
        var puts: [(key: String, body: Data)] = []
        var gets = 0
        var failPuts = 0
        func setInbox(_ d: Data?) { inbox = d }
        func setFailPuts(_ n: Int) { failPuts = n }
        func get(key: String, etag: String?) async -> DiagGetResult {
            gets += 1
            guard let inbox else { return .missing(403) }
            return .ok(inbox, etag: "\"e1\"")
        }
        func put(key: String, body: Data) async -> DiagLog.UploadOutcome {
            if failPuts > 0 { failPuts -= 1; return .http(503) }
            puts.append((key, body))
            return .ok
        }
    }

    static let secret = "unit-test-secret"
    static let device = "ios-ABCD1234"
    let now: Double = 1_765_000_000_000

    private var suites: [String] = []
    override func tearDown() async throws {
        for s in suites { UserDefaults(suiteName: s)?.removePersistentDomain(forName: s) }
    }
    private func defaults() -> UserDefaults {
        let name = "diag.req.\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func signed(id: String = "r1", type: String = "state", device: String = device,
                        issuedAt: Double? = nil, expiresAt: Double? = nil, args: [String: DiagValue]? = nil,
                        secret: String = secret) -> SignedDiagRequest {
        let req = DiagRequest(id: id, device: device, type: type, args: args,
                              issuedAt: issuedAt ?? now, expiresAt: expiresAt ?? now + 3_600_000)
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        let payload = String(decoding: try! enc.encode(req), as: UTF8.self)
        return SignedDiagRequest(payload: payload, sig: DiagRequestAuth.sign(payload: payload, secret: secret))
    }

    private func inboxData(_ reqs: [SignedDiagRequest]) -> Data {
        try! JSONEncoder().encode(DiagInbox(requests: reqs))
    }

    private func processor(_ store: FakeStore, defaults d: UserDefaults,
                           handled: @escaping (DiagRequest) -> Void = { _ in }) -> DiagRequestProcessor {
        let p = DiagRequestProcessor(store: store, device: Self.device, secret: { Self.secret },
                                     ledger: DiagDoneLedger(defaults: d)) { req in
            handled(req)
            return DiagResponse(ok: true, data: .object(["echo": .string(req.type)]), error: nil)
        }
        p.nowMs = { [now] in now }
        return p
    }

    // MARK: Auth + parsing

    func testSignatureMatchesTheNodeCLIVector() {
        // Same vector as tests/unit/pdj-diag-core.test.mjs — the Node CLI and the app MUST agree.
        let payload = #"{"v":1,"id":"rvec-1","device":"ios-ABCD1234","type":"state","issuedAt":1765000000000,"expiresAt":1765086400000}"#
        XCTAssertEqual(DiagRequestAuth.sign(payload: payload, secret: "test-secret"),
                       "9ba94aaebaa1925a4bf5da6d451229fc12380baa34c9effdc35eea1a8f64abb3")
        let s = SignedDiagRequest(payload: payload, sig: "9ba94aaebaa1925a4bf5da6d451229fc12380baa34c9effdc35eea1a8f64abb3")
        guard case .success(let r) = DiagRequestAuth.validate(s, secret: "test-secret", device: "ios-ABCD1234",
                                                              nowMs: 1_765_000_000_000) else { return XCTFail("vector must validate") }
        XCTAssertEqual(r.id, "rvec-1"); XCTAssertEqual(r.requestType, .state)
    }

    func testValidRequestParsesWithArgs() {
        let s = signed(type: "history", args: ["n": .int(40)])
        guard case .success(let r) = DiagRequestAuth.validate(s, secret: Self.secret, device: Self.device, nowMs: now)
        else { return XCTFail() }
        XCTAssertEqual(r.intArg("n"), 40)
        XCTAssertEqual(r.requestType, .history)
    }

    func testRejections() {
        func why(_ s: SignedDiagRequest, nowMs: Double? = nil) -> DiagRequestAuth.Rejection? {
            if case .failure(let w) = DiagRequestAuth.validate(s, secret: Self.secret, device: Self.device, nowMs: nowMs ?? now) { return w }
            return nil
        }
        // Forged with another secret (e.g. anything public) → never honoured.
        XCTAssertEqual(why(signed(secret: "attacker")), .badSignature)
        // Tampered payload with the original MAC.
        var t = signed(); t.payload = t.payload.replacingOccurrences(of: "state", with: "flush")
        XCTAssertEqual(why(t), .badSignature)
        XCTAssertEqual(why(SignedDiagRequest(payload: signed().payload, sig: "zz-not-hex")), .badSignature)
        XCTAssertEqual(why(signed(device: "ios-OTHER999")), .wrongDevice)
        XCTAssertEqual(why(signed(expiresAt: now - 1)), .expired)
        XCTAssertEqual(why(signed(issuedAt: now + 3_600_000, expiresAt: now + 7_200_000)), .notYetValid)
        XCTAssertEqual(why(signed(issuedAt: now, expiresAt: now + 8 * 86_400_000)), .lifetimeTooLong)
        XCTAssertEqual(why(signed(id: "../../etc")), .badId)
        let junk = "{\"hello\":1}"
        XCTAssertEqual(why(SignedDiagRequest(payload: junk, sig: DiagRequestAuth.sign(payload: junk, secret: Self.secret))), .malformed)
    }

    // MARK: One-shot processing

    func testEachRequestIsAnsweredExactlyOnce() async {
        let store = FakeStore()
        await store.setInbox(inboxData([signed(id: "a1", type: "state"), signed(id: "b2", type: "flush")]))
        let d = defaults()
        var handled: [String] = []
        let p = processor(store, defaults: d) { handled.append($0.id) }

        let first = await p.poll(reason: "t")
        XCTAssertEqual(first.sorted(), ["a1", "b2"])
        let second = await p.poll(reason: "t")
        XCTAssertEqual(second, [], "answered ids must never be re-run")
        // A fresh processor (= next launch) shares the persisted ledger.
        let third = await processor(store, defaults: d) { handled.append($0.id) }.poll(reason: "relaunch")
        XCTAssertEqual(third, [])
        XCTAssertEqual(handled.sorted(), ["a1", "b2"])

        let puts = await store.puts
        XCTAssertEqual(puts.count, 2)
        for put in puts {
            XCTAssertTrue(put.key.hasPrefix("diag/\(Self.device)/resp-"), put.key)
            XCTAssertTrue(put.key.hasSuffix(".json"))
            let obj = DiagValue.parse(put.body)?.objectValue
            XCTAssertEqual(obj?["ok"], .bool(true))
            XCTAssertEqual(obj?["device"], .string(Self.device))
        }
        XCTAssertTrue(puts.contains { $0.key.contains("resp-a1-") })
    }

    func testPushAndInboxCopiesOfOneRequestAnswerOnce() async {
        let store = FakeStore()
        let req = signed(id: "p1", type: "state")
        await store.setInbox(inboxData([req]))
        let p = processor(store, defaults: defaults())
        let viaPush = await p.handle(req, via: "push")
        XCTAssertEqual(viaPush, .answered("p1"))
        let viaInbox = await p.poll(reason: "push")
        XCTAssertEqual(viaInbox, [])
        let n = await store.puts.count
        XCTAssertEqual(n, 1)
    }

    func testUnauthenticatedRequestsTriggerNoUpload() async {
        let store = FakeStore()
        await store.setInbox(inboxData([signed(id: "evil", type: "flush", secret: "public-guess")]))
        var handled = 0
        let p = processor(store, defaults: defaults()) { _ in handled += 1 }
        let answered = await p.poll(reason: "t")
        XCTAssertEqual(answered, [])
        XCTAssertEqual(handled, 0)
        let n = await store.puts.count
        XCTAssertEqual(n, 0, "a forged request must not cause ANY upload")
    }

    func testUnknownTypeIsAnsweredOnceWithAnError() async {
        let store = FakeStore()
        await store.setInbox(inboxData([signed(id: "u1", type: "selfdestruct")]))
        var handled = 0
        let p = processor(store, defaults: defaults()) { _ in handled += 1 }
        let answered = await p.poll(reason: "t")
        XCTAssertEqual(answered, ["u1"])
        XCTAssertEqual(handled, 0, "the handler never sees an unknown type")
        let body = await store.puts.first?.body ?? Data()
        let obj = DiagValue.parse(body)?.objectValue
        XCTAssertEqual(obj?["ok"], .bool(false))
        XCTAssertNotNil(obj?["error"]?.stringValue)
    }

    func testFailedResponseUploadRetriesThenGivesUp() async {
        let store = FakeStore()
        await store.setInbox(inboxData([signed(id: "f1")]))
        await store.setFailPuts(1)
        let p = processor(store, defaults: defaults())
        let a = await p.poll(reason: "t")
        XCTAssertEqual(a, [], "first PUT failed")
        let b = await p.poll(reason: "t")
        XCTAssertEqual(b, ["f1"], "retried on the next poll")

        let store2 = FakeStore()
        await store2.setInbox(inboxData([signed(id: "f2")]))
        await store2.setFailPuts(99)
        let p2 = processor(store2, defaults: defaults())
        for _ in 0..<DiagRequestProcessor.maxAttempts { _ = await p2.poll(reason: "t") }
        let gets = await store2.gets
        _ = await p2.poll(reason: "t")
        let gets2 = await store2.gets; let puts2 = await store2.puts.count
        XCTAssertEqual(gets2, gets + 1)
        XCTAssertEqual(puts2, 0)
        // After maxAttempts the id is settled — no more handler runs even if PUTs recover.
        await store2.setFailPuts(0)
        let after = await p2.poll(reason: "t")
        XCTAssertEqual(after, [])
    }

    func testMissingInboxAndMalformedInboxAreQuiet() async {
        let store = FakeStore()
        let p = processor(store, defaults: defaults())
        let none = await p.poll(reason: "t")
        XCTAssertEqual(none, [])
        await store.setInbox(Data("not json".utf8))
        let bad = await p.poll(reason: "t")
        XCTAssertEqual(bad, [])
        let putCount = await store.puts.count
        XCTAssertEqual(putCount, 0)
    }

    func testLedgerPrunesOnlyEntriesOlderThanRetention() {
        let d = defaults()
        let ledger = DiagDoneLedger(defaults: d)
        ledger.markDone("old", nowMs: 0)
        ledger.markDone("new", nowMs: DiagDoneLedger.retentionMs + 1)
        XCTAssertFalse(ledger.contains("old"))
        XCTAssertTrue(ledger.contains("new"))
        XCTAssertGreaterThan(DiagDoneLedger.retentionMs, DiagRequestAuth.maxLifetimeMs,
                             "a pruned id must already be expired, or it could be replayed")
    }

    // MARK: Redaction

    /// Secret-shaped values planted everywhere a careless collector might put them.
    private let secrets = ["eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJURUFNIn0.c2lnbmF0dXJl", "AKIAABCDEFGHIJKLMNOP",
                           "musicUserTokenValue123", "levi@example.com", "rip-token-xyz", "s3cretSearchKey",
                           "Levi's AirPods Pro"]

    func testStateRedactionDropsUnlistedAndSecretFields() {
        let state: [String: DiagValue] = [
            "setlist": .object(["currentSongId": .string("song-1"), "upNext": .from(["a", "b"]),
                                "musicUserToken": .string(secrets[2]), "authToken": .string(secrets[4])]),
            "musicKit": .object(["authorization": .string("authorized"), "developerToken": .string(secrets[0]),
                                 "userToken": .string(secrets[2])]),
            "account": .object(["email": .string(secrets[3]), "appleId": .string(secrets[3])]),
            "audioSession": .object(["category": .string("AVAudioSessionCategoryPlayback"),
                                     "outputs": .from(["BluetoothA2DPOutput"]), "portNames": .from([secrets[6]])]),
            // A listed STRING field carrying a token-shaped value is scrubbed anyway.
            "backend": .object(["active": .string("token=\(secrets[4]) \(secrets[0]) \(secrets[1])")]),
            // An allowlisted path holding an OBJECT is not admitted wholesale.
            "app": .object(["build": .string("42"), "diagStatus": .object(["key": .string(secrets[1])])]),
            "credentials": .object(["accessKeyID": .string(secrets[1]), "secret": .string(secrets[5])]),
        ]
        let out = DiagRedactor(allow: DiagAllowlist.state).redact(state)
        let json = String(decoding: DiagValue.object(out).jsonData(), as: UTF8.self)
        for s in secrets { XCTAssertFalse(json.contains(s), "leaked \(s): \(json)") }
        XCTAssertEqual(out["setlist"]?.objectValue?["currentSongId"], .string("song-1"))
        XCTAssertEqual(out["setlist"]?.objectValue?["upNext"], .from(["a", "b"]))
        XCTAssertEqual(out["audioSession"]?.objectValue?["outputs"], .from(["BluetoothA2DPOutput"]))
        XCTAssertNil(out["account"]); XCTAssertNil(out["credentials"])
        XCTAssertNil(out["setlist"]?.objectValue?["musicUserToken"])
        XCTAssertEqual(out["app"]?.objectValue?["build"], .string("42"))
        XCTAssertNil(out["app"]?.objectValue?["diagStatus"])
        // The omission is visible, not silent.
        XCTAssertGreaterThan(out["_redacted"]?.objectValue?["count"]?.intValue ?? 0, 5)
    }

    func testSettingsRedactionNeverShipsSecretSettings() throws {
        // The real stored document shape, secrets included.
        let doc: [String: Any] = [
            "sources": [["name": "Vinyl", "urlString": "https://user:pw@host/x", "enabled": true]],
            "ripServerURL": "https://rip.example.ts.net", "ripToken": secrets[4],
            "jukeboxServerURL": "https://jb", "jukeboxToken": "jb-tok",
            "searchAccessKeyID": secrets[1], "searchSecretKey": secrets[5], "searchEndpoint": "https://aoss",
            "burnFolderBookmark": "Ym9va21hcms=", "pocketDJName": "Levi Schoen",
            "playbackMode": "auto", "remoteTelemetryEnabled": true, "djTransitions": true, "skipFadeSeconds": 2.5,
        ]
        let data = try JSONSerialization.data(withJSONObject: doc)
        let d = defaults()
        d.set(data, forKey: "pdj.settings.v1")
        // Run the production settings reader against this suite.
        let sources = DiagSources.liveSettingsReader(defaults: d)()
        let out = DiagRedactor(allow: DiagAllowlist.settings).redact(sources)
        let json = String(decoding: DiagValue.object(out).jsonData(), as: UTF8.self)
        for s in secrets + ["jb-tok", "Levi Schoen", "user:pw", "Ym9va21hcms", "rip.example", "aoss"] {
            XCTAssertFalse(json.contains(s), "leaked \(s): \(json)")
        }
        let settings = out["settings"]?.objectValue
        XCTAssertEqual(settings?["playbackMode"], .string("auto"))
        XCTAssertEqual(settings?["djTransitions"], .bool(true))
        XCTAssertEqual(out["derived"]?.objectValue?["ripAuthConfigured"], .bool(true))
        XCTAssertEqual(out["derived"]?.objectValue?["sourceCount"], .int(1))
    }

    func testIncidentAllowlistCarriesDeadAirAndDropsUnknownContext() {
        let bundle: [String: DiagValue] = [
            "type": .string("deadair"),
            "context": .object(["seconds": .string("14"), "musicUserToken": .string(secrets[2])]),
            "deadAir": .object(["session": .object(["totalS": .double(14), "longestGapS": .double(12.3)]),
                                "today": .object(["day": .string("2026-12-15"), "deadS": .double(30)])]),
            "state": .object(["player": .object(["isPlaying": .bool(false)])]),
            "recentLog": .from(["2026-12-15T00:00:00Z [np] Authorization: Bearer \(secrets[0])"]),
        ]
        let out = DiagRedactor(allow: DiagAllowlist.incident).redact(bundle)
        let json = String(decoding: DiagValue.object(out).jsonData(), as: UTF8.self)
        for s in secrets { XCTAssertFalse(json.contains(s), "leaked \(s)") }
        XCTAssertEqual(out["deadAir"]?.objectValue?["session"]?.objectValue?["longestGapS"], .double(12.3))
        XCTAssertEqual(out["context"]?.objectValue?["seconds"], .string("14"))
        XCTAssertEqual(out["state"]?.objectValue?["player"]?.objectValue?["isPlaying"], .bool(false))
    }

    func testEveryResponseKindHasAnAllowlistWithNoSecretShapedPaths() {
        let all = DiagAllowlist.state.union(DiagAllowlist.settings).union(DiagAllowlist.history)
            .union(DiagAllowlist.storage).union(DiagAllowlist.incident).union(DiagAllowlist.deadair)
        for p in all {
            let l = p.lowercased()
            for bad in ["token", "secret", "password", "email", "bookmark", "credential", "portname"] {
                XCTAssertFalse(l.contains(bad), "allowlist path '\(p)' looks secret-bearing")
            }
        }
    }

    // MARK: Incidents

    func testClassifierMapsExistingLogLines() {
        typealias C = DiagIncidentClassifier
        XCTAssertEqual(C.classify(category: "supervisor", message: "step=L2 action=retryInPlace song=s1 silent=12s retry=1")?.type, .deadAir)
        XCTAssertNil(C.classify(category: "supervisor", message: "step=L1 action=rekick song=s1 silent=4s"))
        XCTAssertEqual(C.classify(category: "deadair", message: "gap=11.20s from=appleMusic to=burned cause=advance")?.type, .deadAir)
        XCTAssertNil(C.classify(category: "deadair", message: "gap=2.00s from=burned to=burned cause=advance"))
        XCTAssertEqual(C.classify(category: "deadair", message: "abandoned cause=skip from=burned reason=paused")?.type, .deadAirAbandoned)
        let hop = C.classify(category: "playback", message: "resolve stalled 8s song=s9 → hop to burned s3 (deferred stalled row) abandoned=2")
        XCTAssertEqual(hop?.type, .stallCascade); XCTAssertEqual(hop?.context["hops"], "2")
        XCTAssertNil(C.classify(category: "playback", message: "resolve stalled 8s song=s9 → hop to burned s3 (deferred stalled row) abandoned=1"))
        XCTAssertEqual(C.classify(category: "playback", message: "am never-started song=s1 status=paused")?.type, .musicKitError)
        let mk = C.classify(category: "np", message: "AM tryPlay FAILED title=Secret Song: MPMusicPlayerControllerErrorDomain error 6")
        XCTAssertEqual(mk?.type, .musicKitError)
        XCTAssertFalse(mk?.context.values.joined().contains("Secret Song") ?? true, "titles stay out of the context")
        XCTAssertEqual(C.classify(category: "stemlock", message: "carry song=s4 lock(v-) → UNAVAILABLE (no stems) — full mix, lock kept")?.type, .stemLockNoStems)
        XCTAssertNil(C.classify(category: "stemlock", message: "carry song=s4 lock(v-) → UNAVAILABLE (not a local file) — full mix, lock kept"))
        XCTAssertNil(C.classify(category: "incident", message: "type=deadair silent=99s"))
    }

    func testRateLimiterIsGlobalAndPerType() {
        var l = DiagIncidentRateLimiter(globalInterval: 300, perTypeInterval: 1800)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(l.admit(.deadAir, now: t0))
        XCTAssertFalse(l.admit(.stallCascade, now: t0.addingTimeInterval(60)), "1 per 5 min overall")
        XCTAssertTrue(l.admit(.stallCascade, now: t0.addingTimeInterval(301)))
        XCTAssertFalse(l.admit(.deadAir, now: t0.addingTimeInterval(700)), "1 per type per 30 min")
        XCTAssertTrue(l.admit(.deadAir, now: t0.addingTimeInterval(1801)))
        XCTAssertEqual(IncidentType(rawValue: "my watchdog/odd").slug, "my-watchdog-odd")
    }

    // MARK: Run marker

    func testRunMarkerVerdicts() {
        func m(_ phase: DiagRunMarker.Phase, _ playing: Bool) -> DiagRunMarker {
            DiagRunMarker(logKey: "k", build: "1", startedAt: 0, phase: phase, playing: playing,
                          lastEvent: "[np] x", lastEventAt: 5, updatedAt: 6)
        }
        XCTAssertEqual(DiagRunMarker.assess(nil), .firstRun)
        XCTAssertEqual(DiagRunMarker.assess(m(.terminated, true)), .clean("user-quit"))
        XCTAssertEqual(DiagRunMarker.assess(m(.background, false)), .clean("background-idle"))
        XCTAssertTrue(DiagRunMarker.assess(m(.background, true)).isSuspectedKill)
        XCTAssertTrue(DiagRunMarker.assess(m(.active, false)).isSuspectedKill)
        XCTAssertTrue(m(.active, true).summaryLine(verdict: .suspectedKill("x")).contains("SUSPECTED-KILL"))
    }

    /// A kill while idle is logged (`[lastrun]`) but files no incident; a kill while playing, or with a
    /// track start still pending (the explicit run-marker flag), files one.
    func testSuspectedKillFilesIncidentOnlyWhenPlayingOrStarting() {
        func marker(playing: Bool, startPending: Bool? = nil, last: String) -> DiagRunMarker {
            DiagRunMarker(logKey: "k", build: "1", startedAt: 0, phase: .active, playing: playing,
                          lastEvent: last, lastEventAt: 5, updatedAt: 6, startPending: startPending)
        }
        let idleKill = marker(playing: false, last: "[amsync] fail op=ratings-pull kind=network status=-1001")
        XCTAssertTrue(DiagRunMarker.assess(idleKill).isSuspectedKill, "still logged as a suspected kill")
        XCTAssertFalse(DiagRunMarker.suspectedKillIsIncident(idleKill), "playing=0 files no incident")
        XCTAssertFalse(DiagRunMarker.suspectedKillIsIncident(nil))
        XCTAssertTrue(DiagRunMarker.suspectedKillIsIncident(marker(playing: true, last: "[np] x")),
                      "playing=1 files one")
        XCTAssertTrue(DiagRunMarker.suspectedKillIsIncident(
            marker(playing: false, startPending: true, last: "[playback] track start song=s1 backend=burned")),
            "killed with a start pending files one")
    }

    /// The start-pending flag is explicit: later log lines (`[am]`, `[deadair]`, `start-stall`) do not
    /// hide it, and a stale `track start` line with no pending flag does not count.
    func testStartPendingFlagSurvivesLaterLogLinesAndStaleTrackStartLineDoesNot() {
        func marker(_ pending: Bool?, last: String) -> DiagRunMarker {
            DiagRunMarker(logKey: "k", build: "1", startedAt: 0, phase: .active, playing: false,
                          lastEvent: last, lastEventAt: 5, updatedAt: 6, startPending: pending)
        }
        XCTAssertTrue(DiagRunMarker.suspectedKillIsIncident(marker(true, last: "[am] tick state=x")))
        XCTAssertTrue(DiagRunMarker.suspectedKillIsIncident(marker(true, last: "[deadair] gap=2.00s")))
        XCTAssertTrue(DiagRunMarker.suspectedKillIsIncident(marker(true, last: "[playback] start-stall song=s1")))
        XCTAssertFalse(DiagRunMarker.suspectedKillIsIncident(
            marker(nil, last: "[playback] track start song=s1 backend=burned")), "no flag: an old start line is not pending")
        XCTAssertFalse(DiagRunMarker.suspectedKillIsIncident(marker(false, last: "[playback] track start song=s1")))
    }

    func testDiagLogWritesLastRunVerdictInTheFirstLines() async {
        let d = defaults()
        let store = DiagCredentialStore(service: "diag.req.tests", memory: DiagCredentialStore.MemoryBox())
        store.save(accessKeyID: "AKIDTEST", secret: "s")
        let first = DiagLog(enabled: true, store: store, defaults: d, uploader: { _, _, _ in .ok })
        first.runMarker.set(phase: .background, playing: true)   // killed while playing in the background
        first.log("np", "last thing before the kill")
        first.runMarker.flushPending()

        let second = DiagLog(enabled: true, store: store, defaults: d, uploader: { _, _, _ in .ok })
        XCTAssertTrue(second.previousRunVerdict.isSuspectedKill)
        let head = second.recentLines(limit: 4)
        XCTAssertTrue(head.contains { $0.contains("[lastrun] SUSPECTED-KILL") }, "\(head)")
        XCTAssertTrue(head.contains { $0.contains("last thing before the kill") })
    }

    func testVerboseLaneWidensTelemetryForItsDuration() {
        let store = DiagCredentialStore(service: "diag.req.tests2", memory: DiagCredentialStore.MemoryBox())
        store.save(accessKeyID: "AKIDTEST", secret: "s")
        let log = DiagLog(enabled: true, store: store, defaults: defaults(), uploader: { _, _, _ in .ok })
        log.telemetry("mix", "dropped — telemetry off")
        log.verbose("mix", "dropped — lane not raised")
        let t0 = Date()
        log.setVerbose(lane: "mix", minutes: 5, now: t0)
        log.telemetry("mix", "kept — lane raised")
        log.verbose("mix", "kept verbose")
        log.telemetry("np", "dropped — other lane")
        let lines = log.recentLines(limit: 50, categories: ["mix", "np"])
        XCTAssertEqual(lines.filter { $0.contains("kept") }.count, 2)
        XCTAssertFalse(lines.contains { $0.contains("dropped") })
        XCTAssertFalse(log.isVerbose("mix", now: t0.addingTimeInterval(301)), "expires")
        XCTAssertEqual(log.setVerbose(lane: "*", minutes: 9999, now: t0), t0.addingTimeInterval(180 * 60), "clamped")
    }

    // MARK: Review fixes (S1/S2/S4)

    func testHugeNumericArgsYieldNilInsteadOfTrapping() {
        XCTAssertNil(DiagValue.double(1e300).intValue)
        XCTAssertNil(DiagValue.double(-1e300).intValue)
        XCTAssertNil(DiagValue.double(.infinity).intValue)
        XCTAssertNil(DiagValue.double(.nan).intValue)
        XCTAssertEqual(DiagValue.double(40.4).intValue, 40)
        // End to end: a signed request with an absurd `n` parses and its arg reads as nil.
        let s = signed(type: "history", args: ["n": .double(1e300)])
        guard case .success(let r) = DiagRequestAuth.validate(s, secret: Self.secret, device: Self.device, nowMs: now)
        else { return XCTFail() }
        XCTAssertNil(r.intArg("n"))
    }

    func testBackgroundLaunchThatEndsIdleIsClean() {
        let d = defaults()
        let store = DiagRunMarkerStore(defaults: d)
        store.begin(logKey: "k", build: "1", phase: .background)   // silent-push / BGTask launch
        store.noteEvent("[diagreq] silent push received")
        store.flushPending()
        XCTAssertEqual(DiagRunMarker.assess(DiagRunMarkerStore(defaults: d).loadPrevious()), .clean("background-idle"))
    }

    func testSuspectedKillDoesNotConsumeTheGlobalWindow() {
        var l = DiagIncidentRateLimiter(globalInterval: 300, perTypeInterval: 1800)
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        XCTAssertTrue(l.admit(.suspectedKill, now: t0))
        XCTAssertTrue(l.admit(.deadAir, now: t0.addingTimeInterval(5)), "a real incident right after relaunch still ships")
        XCTAssertFalse(l.admit(.suspectedKill, now: t0.addingTimeInterval(10)), "still once per type")
    }

    // MARK: Dead-air tally

    func testDeadAirTallyFoldsGapsAbandonsAndSupervisorTotal() {
        var t = DiagDeadAirTally()
        t.ingest(category: "deadair", message: "gap=0.40s from=burned to=burned cause=advance")
        t.ingest(category: "deadair", message: "gap=12.50s from=appleMusic to=burned cause=advance")
        t.ingest(category: "deadair", message: "gap=3.10s from=burned to=appleMusic cause=skip")
        t.ingest(category: "deadair", message: "abandoned cause=skip from=burned reason=paused")
        t.ingest(category: "supervisor", message: "dead-air total=17s last60=4s")
        XCTAssertEqual(t.gaps, 3); XCTAssertEqual(t.gapsOver3s, 2); XCTAssertEqual(t.gapsOver10s, 1)
        XCTAssertEqual(t.longestGapS, 12.5); XCTAssertEqual(t.abandoned, 1)
        let v = t.sessionValue(liveTotalS: nil, liveActiveS: nil).objectValue
        XCTAssertEqual(v?["totalS"], .double(17))
        XCTAssertEqual(t.sessionValue(liveTotalS: 21.04, liveActiveS: 600).objectValue?["totalS"], .double(21))
    }
}
