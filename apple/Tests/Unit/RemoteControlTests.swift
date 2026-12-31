import XCTest
@testable import PocketDJ

/// The stream remote (`pocketdj remote`): crypto, a real loopback pairing + command, the command
/// line's grammar, and what a paired remote can do to playback.
@MainActor
final class RemoteControlTests: XCTestCase {

    // MARK: Crypto

    func testSessionFramesOpenOnceInOrderAndRejectTampering() throws {
        let k = StreamRemoteCrypto.randomNonce(), dh = StreamRemoteCrypto.randomNonce(), t = Data("t".utf8)
        var c = StreamRemoteSessionKeys(pairingKey: k, shared: dh, transcript: t, isClient: true)
        var s = StreamRemoteSessionKeys(pairingKey: k, shared: dh, transcript: t, isClient: false)
        let a = try c.seal(Data("one".utf8)), b = try c.seal(Data("two".utf8))
        XCTAssertThrowsError(try s.open(b), "out of order")
        var bad = a; bad[0] ^= 1
        XCTAssertThrowsError(try s.open(bad))
        XCTAssertEqual(try s.open(a), Data("one".utf8))
        XCTAssertThrowsError(try s.open(a), "replay")
        XCTAssertEqual(try s.open(b), Data("two".utf8))
        // The directions use different keys: a reflected frame does not open.
        XCTAssertThrowsError(try c.open(a))
        var other = StreamRemoteSessionKeys(pairingKey: StreamRemoteCrypto.randomNonce(), shared: dh, transcript: t, isClient: false)
        XCTAssertThrowsError(try other.open(a), "wrong pairing key")
    }

    func testCodeIsSixDigitsAndDependsOnEveryKey() {
        func code(_ a: String, _ b: String) -> String {
            StreamRemoteCrypto.code(StreamRemoteCrypto.pairTranscript(clientPub: Data(a.utf8), serverPub: Data(b.utf8),
                                                          clientNonce: Data(), serverNonce: Data()))
        }
        XCTAssertEqual(code("a", "b").count, 6)
        XCTAssertNotEqual(code("a", "b"), code("a", "c"))
        XCTAssertNotEqual(code("ab", "c"), code("a", "bc"), "fields are length-prefixed")
    }

    // MARK: Loopback

    private func startServer(_ run: @escaping (CLIRequest) async -> CLIResponse = { .success(id: $0.id, data: .string($0.command)) })
        async throws -> RemoteControlServer {
        let s = RemoteControlServer(store: RemoteControlStore(memory: .init()), execute: run)
        s.advertise = false
        s.preferredPort = nil
        s.setEnabled(true)
        try await until("listening") { s.state == .ready && s.port != nil }
        addTeardownBlock { @MainActor in s.setEnabled(false) }
        return s
    }

    private func until(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<300 { if ok() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("timed out: \(what)")
        throw CancellationError()
    }

    private func link(_ s: RemoteControlServer) async throws -> StreamRemoteLink {
        try await StreamRemoteClient.connect(XCTUnwrap(StreamRemoteClient.endpoint(host: "127.0.0.1:\(XCTUnwrap(s.port))")))
    }

    /// Pairs, answering the prompt with `allow`; returns the pairing and both codes.
    private func pair(_ s: RemoteControlServer, allow: Bool = true) async throws -> (StreamRemotePairing, client: String, server: String) {
        final class Seen: @unchecked Sendable { var code = "" }
        let seen = Seen(), l = try await link(s)
        let task = Task.detached { try await StreamRemoteClient.pair(link: l, clientName: "Neo <b>\n") { c, _ in seen.code = c } }
        try await until("prompt") { s.pending != nil }
        let p = try XCTUnwrap(s.pending)
        XCTAssertEqual(p.clientName, "Neo b")
        s.decide(UUID(), allow: true)                     // a tap for another request does nothing
        XCTAssertNotNil(s.pending)
        s.decide(p.id, allow: allow)
        return (try await task.value, seen.code, p.code)
    }

    private func command(_ s: RemoteControlServer, _ p: StreamRemotePairing, _ name: String = "remote.status") async throws -> CLIResponse {
        let l = try await link(s)
        return try await StreamRemoteClient.send(CLIRequest(command: name), link: l, pairing: p, timeout: 10)
    }

    private func assertFails(_ want: StreamRemoteError?, _ body: () async throws -> Void, line: UInt = #line) async {
        do { try await body(); XCTFail("expected a refusal", line: line) } catch {
            if let want { XCTAssertEqual(error as? StreamRemoteError, want, line: line) }
        }
    }

    func testPairThenCommandThenRemove() async throws {
        let s = try await startServer()
        await assertFails(StreamRemoteLink.error("pairing_closed")) { _ = try await StreamRemoteClient.pair(link: self.link(s), clientName: "x") { _, _ in } }
        s.openPairing()
        let (p, client, server) = try await pair(s)
        XCTAssertEqual(client, server)
        XCTAssertEqual(client.count, 6)
        XCTAssertNil(s.pairingOpenUntil, "one pairing per window")

        for _ in 0..<3 {
            let r = try await command(s, p)
            XCTAssertEqual(r.data?.stringValue, "remote.status")
        }
        var forged = p; forged.key = StreamRemoteCrypto.randomNonce()
        await assertFails(nil) { _ = try await self.command(s, forged) }

        s.remove(try XCTUnwrap(s.clients.first))
        await assertFails(.notPaired) { _ = try await self.command(s, p) }
    }

    func testPairingSurvivesARestartOfTheListener() async throws {
        let s = try await startServer()
        s.openPairing()
        let (p, _, _) = try await pair(s)
        s.setEnabled(false)
        s.setEnabled(true)
        try await until("listening again") { s.state == .ready && s.port != nil }
        let r = try await command(s, p)
        XCTAssertTrue(r.ok)
    }

    func testDeclinedPairingStoresNothing() async throws {
        let s = try await startServer()
        s.openPairing()
        await assertFails(StreamRemoteLink.error("pairing_declined")) { _ = try await self.pair(s, allow: false) }
        XCTAssertEqual(s.clients, [])
    }

    /// A client that knows the client id but not the key gets no command run.
    func testAWrongKeyNeverReachesTheExecutor() async throws {
        final class Count: @unchecked Sendable { var n = 0 }
        let count = Count()
        let s = try await startServer { r in count.n += 1; return .success(id: r.id, data: .null) }
        s.openPairing()
        let (p, _, _) = try await pair(s)
        let l = try await link(s)
        var hello = StreamRemoteMessage(.hello)
        hello.clientId = p.clientId; hello.pub = Data(repeating: 9, count: 32); hello.nonce = StreamRemoteCrypto.randomNonce()
        try await l.send(hello)
        _ = try await l.expect(.helloServer)
        var box = StreamRemoteMessage(.box); box.box = Data(repeating: 1, count: 64)
        try await l.send(box)
        await assertFails(nil) { _ = try await l.receive() }
        XCTAssertEqual(count.n, 0)
    }

    /// A noisy device is turned away, and the listener still answers the owner afterwards.
    func testAFloodOfConnectionsDoesNotJamTheListener() async throws {
        let s = try await startServer()
        s.openPairing()
        let (p, _, _) = try await pair(s)
        var flood: [StreamRemoteLink] = []
        for _ in 0..<80 { if let l = try? await link(s) { flood.append(l) } }
        XCTAssertGreaterThan(flood.count, 64)
        flood.forEach { $0.close() }
        var answer: CLIResponse?
        for _ in 0..<50 where answer == nil {
            answer = try? await command(s, p)
            if answer == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertEqual(answer?.ok, true)
    }

    func testAStorageFailureIsReportedNotIgnored() async throws {
        let s = try await startServer()
        s.openPairing()
        s.store.memory?.failWrites = true
        await assertFails(StreamRemoteLink.error("pairing_storage")) { _ = try await self.pair(s) }
        XCTAssertEqual(s.clients, [])
    }

    // MARK: Grammar

    private func request(_ line: [String]) throws -> CLIRequest? {
        try StreamRemoteCommand.remoteRequest(CLIArgumentParser.parse(["remote"] + line))
    }

    func testCommandLine() throws {
        XCTAssertNil(try request(["pair"]))
        XCTAssertEqual(try request(["next"])?.command, "remote.next")
        XCTAssertEqual(try request(["dj", "on"])?.args["on"], .bool(true))
        let live = try request(["go-live", "kwanzaa", "dec 30", "--section", "Set", "--then", "Alternates", "--dj", "on"])
        XCTAssertEqual(live?.command, "remote.go-live")
        XCTAssertEqual(live?.args["name"], .string("kwanzaa dec 30"))
        XCTAssertEqual(live?.args["dj"], .bool(true))
        for bad in [["fly"], ["dj"], ["dj", "maybe"], ["next", "x"], ["play"], ["play", "x", "--then", "B"],
                    ["next", "--dj", "on"], ["next", "--restart"], ["play", "x", "--dj", "sometimes"], ["play", "x", "--dj", "on", "--mix", "off"]] {
            XCTAssertThrowsError(try request(bad), "\(bad)")
        }
        XCTAssertNil(StreamRemoteClient.endpoint(host: "phone:99999"))
        XCTAssertNotNil(StreamRemoteClient.endpoint(host: "fd7a::1"))
    }

    // MARK: Volume and output in the status

    func testOutputReadsAsAPercentAndAKindOfOutput() {
        let o = RemoteOutput(volume: 0.6041, ports: ["Headphones"])
        XCTAssertEqual(o.volumePercent, 60)
        XCTAssertEqual(o.output, "Headphones")
        XCTAssertEqual(RemoteOutput(volume: 1.2, ports: []).volumePercent, 100)
        XCTAssertEqual(RemoteOutput(volume: -1, ports: []).volumePercent, 0)
        XCTAssertEqual(RemoteOutput(volume: .nan, ports: []), RemoteOutput(volume: 0, ports: []))
        XCTAssertEqual(RemoteOutput(volume: 1, ports: []).output, "none")
        XCTAssertEqual(RemoteOutput(volume: 1, ports: ["BluetoothA2DPOutput", "AirPlay"]).output, "Bluetooth + AirPlay")
        XCTAssertEqual(RemoteOutput(volume: 1, ports: ["Levi's Speaker"]).output, "Other", "no names leave the phone")
    }

    func testStatusCarriesAndPrintsTheVolume() {
        var st: [String: CLIJSONValue] = ["state": .string("playing")]
        func printed() -> String {
            StreamRemoteCommand.render(.success(id: "1", data: .object(["status": .object(st)])))
        }
        XCTAssertFalse(printed().contains("volume"), "an older phone sends none")
        RemoteOutput(volume: 0.6, ports: ["Headphones"]).add(to: &st)
        XCTAssertEqual(st["volume"], .int(60))
        XCTAssertEqual(st["output"], .string("Headphones"))
        XCTAssertTrue(printed().contains("volume    60%, Headphones"))
    }

    #if os(iOS)
    func testTheExecutorsStatusHasTheVolume() async throws {
        let (services, _, app) = await makeServices()
        let x = RemoteCommandExecutor(services: { services })
        let r = try await run(x, ["status"])
        XCTAssertNotNil(r.data?["status"]?["volume"]?.intValue)
        XCTAssertNotNil(r.data?["status"]?["output"]?.stringValue)
        withExtendedLifetime(app) {}
    }
    #endif

    // MARK: Executor

    private func makeServices() async -> (IntentServices, CollectionsStore, AppModel) {
        let app = AppModel(loader: TestData.StubLoader())
        await app.loadIfNeeded()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-intents-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let collections = CollectionsStore(fileURL: url)
        collections.app = app
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID())")!)
        // Hermetic rips store (ensureReady fire-and-forgets a manifest refresh — it must
        // never reach the production S3 bucket from a unit test).
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-remote-burns-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnsURL) }
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let sequencer = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
        let mix = MixEngine(burns: burns)
        let studioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-intents-studio-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: studioURL) }
        let studio = StudioStore(fileURL: studioURL)
        let favURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-intents-fav-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: favURL) }
        let favorites = FavoritesStore(fileURL: favURL)
        let services = IntentServices(app: app, settings: settings, collections: collections,
                                      setlistPlayer: sequencer, mix: mix, burns: burns,
                                      studio: studio, rips: rips, favorites: favorites)
        return (services, collections, app)
    }

    private func nia(_ c: CollectionsStore, set: [String], alternates: [String]) throws -> String {
        let id = c.createPlaylist("Kwanzaa 2026 · Dec 30 · Nia").id
        c.renameSequence(try XCTUnwrap(c.playlist(id)?.sequences.first?.nodeId), "Set", inPlaylist: id)
        c.addSequence("Alternates", toPlaylist: id)
        let sections = try XCTUnwrap(c.playlist(id)?.sequences)
        XCTAssertEqual(sections.map(\.name), ["Set", "Alternates"])
        for song in set { c.addSong(song, toPlaylist: id, sequenceId: sections[0].nodeId) }
        for song in alternates { c.addSong(song, toPlaylist: id, sequenceId: sections[1].nodeId) }
        return id
    }

    private func run(_ x: RemoteCommandExecutor, _ line: [String]) async throws -> CLIResponse {
        await x.handle(try XCTUnwrap(request(line)))
    }

    func testWarmupThenGoLiveKeepsModesAndQueuesAlternatesLate() async throws {
        let (services, collections, app) = await makeServices()
        _ = try nia(collections, set: ["sng_1", "sng_2"], alternates: ["sng_3"])
        let x = RemoteCommandExecutor(services: { services })
        let p = services.setlistPlayer

        let warm = try await run(x, ["play", "dec 30 nia", "--section", "alternates", "--dj", "on"])
        XCTAssertTrue(warm.ok, "\(String(describing: warm.error))")
        XCTAssertEqual(p.queue.map(\.id), ["sng_3"])
        XCTAssertTrue(p.djMode.enabled)
        XCTAssertTrue(p.mixMode.enabled)

        let first = p.runIdentity
        let live = try await run(x, ["go-live", "dec 30 nia", "--section", "set", "--then", "alternates"])
        XCTAssertTrue(live.ok, "\(String(describing: live.error))")
        XCTAssertNotEqual(p.runIdentity, first)
        XCTAssertEqual(p.queue.map(\.id), ["sng_1", "sng_2"], "the alternates are not queued into the live set up front")
        XCTAssertTrue(p.djMode.enabled, "go-live keeps DJ mode")
        XCTAssertEqual(live.data?["status"]?["then"]?.stringValue, "Alternates")

        x.tick(services)                                  // 1 song left after the current one
        XCTAssertEqual(p.queue.map(\.id), ["sng_1", "sng_2", "sng_3"])
        x.tick(services)
        XCTAssertEqual(p.queue.count, 3, "queued once")

        // Sent twice in front of an audience: the set carries on, and nothing is queued again.
        let set = p.runIdentity
        let again = try await run(x, ["go-live", "dec 30 nia", "--section", "set", "--then", "alternates"])
        XCTAssertTrue(again.ok)
        XCTAssertEqual(p.runIdentity, set)
        x.tick(services)
        XCTAssertEqual(p.queue.count, 3)
        _ = try await run(x, ["go-live", "dec 30 nia", "--section", "set", "--restart"])
        XCTAssertNotEqual(p.runIdentity, set)
        XCTAssertTrue(p.djMode.enabled)

        let off = try await run(x, ["mix", "off"])
        XCTAssertTrue(off.ok)
        XCTAssertFalse(p.djMode.enabled, "Mix off takes DJ with it")
        withExtendedLifetime(app) {}
    }

    func testAMistypedNameLeavesTheMusicAlone() async throws {
        let (services, collections, app) = await makeServices()
        _ = try nia(collections, set: ["sng_1"], alternates: ["sng_2"])
        _ = collections.createPlaylist("Kwanzaa 2026 · Dec 31 · Kuumba")
        let x = RemoteCommandExecutor(services: { services })
        _ = try await run(x, ["play", "nia", "--section", "Set"])
        let id = services.setlistPlayer.runIdentity
        for bad in [["play", "kwanzaa"], ["play", "zzz"], ["play", "nia", "--section", "Encore"], ["play", "kuumba"],
                    ["play", "nia", "--section", "Set", "--then", "Encore"]] {
            let r = try await run(x, bad)
            XCTAssertFalse(r.ok, "\(bad)")
            XCTAssertEqual(services.setlistPlayer.runIdentity, id, "\(bad)")
        }
        withExtendedLifetime(app) {}
    }

    /// The switch in the executor is the whole list of what a remote can do.
    func testOnlyPlaybackCommandsAreServed() async throws {
        let (services, _, app) = await makeServices()
        let x = RemoteCommandExecutor(services: { services })
        for c in ["settings.set", "library.add", "collections.add", "app.quit", "remote.delete", "rip.queue"] {
            let r = await x.handle(CLIRequest(command: c))
            XCTAssertFalse(r.ok, c)
        }
        let next = try await run(x, ["next"])
        XCTAssertEqual(next.error?.message, "nothing is playing")
        withExtendedLifetime(app) {}
    }

    /// A song that is still loading must not start by itself after a pause.
    func testPauseWhileLoadingIsAccepted() async throws {
        let (services, collections, app) = await makeServices()
        _ = try nia(collections, set: ["sng_1", "sng_2", "sng_3"], alternates: ["sng_4"])
        let x = RemoteCommandExecutor(services: { services })
        _ = try await run(x, ["play", "nia", "--section", "Set"])
        let p = services.setlistPlayer
        p.skipNext(fast: true)                                   // Neo 2026-12-29: next, then pause at once
        XCTAssertTrue(p.isStartInFlight)
        let row = p.index
        let paused = try await run(x, ["pause"])
        XCTAssertTrue(paused.ok, "\(String(describing: paused.error))")
        XCTAssertFalse(p.isAudiblyPlaying)
        XCTAssertFalse(p.isStartInFlight, "the start is cancelled, not left loading")
        XCTAssertTrue(p.isHeldForResume)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(p.isStartInFlight, "nothing restarts it by itself")
        XCTAssertEqual(p.index, row)
        // ▶ must really start the row again, not just claim to.
        p.remoteSetPlaying(true)
        XCTAssertFalse(p.isHeldForResume)
        XCTAssertTrue(p.isStartInFlight)
        withExtendedLifetime(app) {}
    }

    /// `play` for the set that is loaded but paused starts it again, where it was.
    func testPlayingThePausedSetResumesIt() async throws {
        let (services, collections, app) = await makeServices()
        _ = try nia(collections, set: ["sng_1", "sng_2", "sng_3"], alternates: ["sng_4"])
        let x = RemoteCommandExecutor(services: { services })
        let p = services.setlistPlayer
        _ = try await run(x, ["play", "nia", "--section", "Set"])
        p.skipNext(fast: true)
        _ = try await run(x, ["pause"])
        XCTAssertTrue(p.isHeldForResume)
        let identity = p.runIdentity, row = p.index
        let again = try await run(x, ["go-live", "nia", "--section", "Set"])
        XCTAssertTrue(again.ok, "\(String(describing: again.error))")
        XCTAssertFalse(p.isHeldForResume, "paused must not stay silent")
        XCTAssertEqual(p.runIdentity, identity, "it resumes; it does not start over")
        XCTAssertEqual(p.index, row)
        withExtendedLifetime(app) {}
    }

    func testAddressesShownAreReachableOnes() {
        XCTAssertEqual(LocalAddresses.usable([("lo0", "127.0.0.1"), ("pdp_ip0", "10.1.2.3"), ("utun4", "100.101.1.2"),
                                              ("utun5", "10.8.0.2"), ("en1", "169.254.3.4"), ("bridge100", "172.20.10.1"),
                                              ("bridge101", "192.168.64.1"), ("en0", "192.168.1.20")]),
                       ["192.168.1.20", "172.20.10.1", "100.101.1.2"])
    }

    func testNextNeverEndsTheSet() async throws {
        let (services, collections, app) = await makeServices()
        _ = try nia(collections, set: ["sng_1"], alternates: ["sng_2"])
        let x = RemoteCommandExecutor(services: { services })
        _ = try await run(x, ["play", "nia", "--section", "Set"])
        let r = try await run(x, ["next"])
        XCTAssertFalse(r.ok)
        XCTAssertTrue(services.setlistPlayer.isRunning)
        withExtendedLifetime(app) {}
    }
}
