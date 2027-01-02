import XCTest
@testable import PocketDJ

/// The Remote (SharePlay) session state machine over a LoopbackTransport hub of fake devices —
/// every device a real `RemoteSessionController` driving an `InMemoryRemoteTarget` (no audio),
/// on a manual clock (per-device skew) so guard windows / drift / heartbeats are deterministic.
/// Ticks are driven by hand; every wait is on the asserted condition.
@MainActor
final class RemoteSessionTests: XCTestCase {

    // MARK: Fixtures

    private final class ManualClock { var t: Double = 5_000_000 }

    @MainActor private struct Device {
        let controller: RemoteSessionController
        let target: InMemoryRemoteTarget
        let link: LoopbackTransport
        var queueIds: [String] { target.queue.map(\.id) }
        var currentId: String? { target.currentItem?.id }
    }

    private let clock = ManualClock()
    private let hub = LoopbackHub()

    private static let songs: [String: (String, String)] = [
        "s1": ("One", "Aria"), "s2": ("Two", "Aria"), "s3": ("Three", "Cass"),
        "s4": ("Four", "Cass"), "s5": ("Five", "Luna"),
    ]

    private static func item(_ id: String) -> SetlistPlayer.Item {
        let (t, a) = songs[id] ?? (id, "?")
        return SetlistPlayer.Item(id: id, title: t, artist: a, lengthMs: 200_000)
    }

    private static func row(_ id: String, rid: String? = nil) -> RemoteRow {
        RemoteRow(item: item(id), rid: rid ?? "r-\(id)")
    }

    /// A catalog resolver over `known` song ids.
    private static func resolver(known: Set<String> = Set(songs.keys)) -> RemoteSongResolver {
        RemoteSongResolver(catalogItem: { known.contains($0) ? item($0) : nil })
    }

    private func device(_ id: String, skew: Double = 0, known: Set<String> = Set(songs.keys)) -> Device {
        let clock = self.clock
        let now: () -> Double = { clock.t + skew }
        let target = InMemoryRemoteTarget(now: now)
        let c = RemoteSessionController(target: target, resolver: Self.resolver(known: known),
                                        deviceName: "Device \(id)", platform: "test",
                                        clock: SharedClock(localNow: now))
        return Device(controller: c, target: target, link: hub.join(id: id))
    }

    private func seed(_ ids: [String], index: Int = 0, playing: Bool = true, positionMs: Int = 0) -> RemoteQueueModel {
        var m = RemoteQueueModel()
        m.rows = ids.map { Self.row($0) }
        m.index = index
        m.isPlaying = playing
        m.positionMs = positionMs
        m.anchor = clock.t
        m.revision = 1
        return m
    }

    private func advance(_ ms: Double) { clock.t += ms }

    /// FIFO barrier: everything `from` sent `to` before this point has been processed by `to`.
    private func barrier(_ from: Device, _ to: Device) async {
        let token = UUID().uuidString
        var seen = false
        to.controller.registerHandler(kind: "test.barrier") { env, _ in
            if String(data: env.payload, encoding: .utf8) == token { seen = true }
        }
        from.controller.sendRaw(RemoteEnvelope(v: 1, kind: "test.barrier", payload: Data(token.utf8)),
                                to: .participant(to.link.localParticipantId))
        await RemoteTestSupport.waitUntil { seen }
    }

    private func commandsSent(_ d: Device) -> Int {
        d.link.sent.filter { $0.0.kind == RemoteMessageKind.command.rawValue }.count
    }

    private func attachHost(_ d: Device, mode: RemoteSessionMode = .listenTogether, seed: RemoteQueueModel?) {
        d.controller.attach(d.link, mode: mode, asHost: true, seed: seed, autoTick: false)
    }

    private func attachGuest(_ d: Device, mode: RemoteSessionMode = .listenTogether) {
        d.controller.attach(d.link, mode: mode, asHost: false, autoTick: false)
    }

    // MARK: - Host broadcast → speaker reconcile

    func testSpeakerMirrorsQueueIndexPlayStateAndPositionWithoutEcho() async {
        let a = device("A"), b = device("B", skew: 4_000)
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"], index: 1, positionMs: 10_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        XCTAssertEqual(b.queueIds, ["s1", "s2", "s3", "s4"])
        XCTAssertEqual(b.target.currentIndex, 1)
        XCTAssertTrue(b.target.isPlaying)
        XCTAssertEqual(b.target.positionMs, 10_000, "unsynced clock ⇒ the state's own position")
        XCTAssertEqual(b.target.log, ["play"])

        // ⏸ on the host — past the post-load guard — pauses the speaker.
        advance(2_500)
        a.controller.send(.playPause)
        await RemoteTestSupport.waitUntil { !b.target.isPlaying }

        // ⏭ moves the speaker with a JUMP (no reload of the set).
        advance(2_500)
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { b.target.currentIndex == 2 }
        XCTAssertEqual(b.currentId, "s3")
        XCTAssertEqual(b.target.log.filter { $0 == "play" }.count, 1)

        // The speaker's own ticks never echo what it applied back as commands.
        let rev = a.controller.model.revision
        for _ in 0..<6 { advance(500); b.controller.tick() }
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "applying remote state must not re-broadcast it")
        XCTAssertEqual(a.controller.model.revision, rev)
        XCTAssertEqual(b.controller.state?.revision, rev)
    }

    /// np-filters order/duplicates fix: a row a listening filter holds back on the speaker is part of the session,
    /// so a re-sync of the same state must not send it again. Without the `held` skip in `syncTail`, the replace
    /// branch puts the held row back in the queue (here `InMemoryRemoteTarget` keeps no set-aside list, so the
    /// row would reappear as a plain upcoming row, and with a real player it would be set aside a second time).
    func testAHeldRowIsNotSentAgainOnAResync() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"], index: 0))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.queueIds.count == 4 }
        let held = b.target.item(at: 2)                        // s3: the speaker's Black chip holds it back
        b.target.replaceUpcoming(first: 2, with: [b.target.item(at: 1)])   // queue: s1, s2, s4
        b.target.hidden = [held]
        XCTAssertEqual(b.queueIds, ["s1", "s2", "s4"])

        // The host's state changes; the speaker re-syncs the same session rows.
        advance(2_500)
        a.controller.send(.playPause)
        await RemoteTestSupport.waitUntil { !b.target.isPlaying }
        await barrier(a, b)
        XCTAssertEqual(b.queueIds, ["s1", "s2", "s4"], "the held row must not come back as a plain row")
        XCTAssertEqual(b.target.hidden.map(\.id), ["s3"], "and it is not held a second time")
    }

    func testDriftIsCorrectedOnlyPastTheThreshold() async {
        let a = device("A"), b = device("B", skew: -2_000)
        attachHost(a, seed: seed(["s1", "s2"], positionMs: 30_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        b.controller.tick()                                       // first ping
        await RemoteTestSupport.waitUntil { b.controller.clock.isSynced }
        XCTAssertEqual(b.controller.clock.offsetMs ?? 0, 2_000, accuracy: 0.001)
        advance(2_500)                                            // past the load guard
        b.controller.tick()
        let seeks = { b.target.log.filter { $0 == "seek" }.count }
        XCTAssertEqual(seeks(), 0, "in sync ⇒ no correction")

        // 600 ms off: under the 750 ms threshold → left alone.
        b.target.userSeek(b.target.positionMs + 600)
        b.controller.tick()
        XCTAssertEqual(seeks(), 0)

        // 2 s off: a single tick's reading is not enough (it must PERSIST — a one-tick blip of a
        // coarse clock is not drift)…
        b.target.userSeek(b.target.positionMs + 1_400)
        b.controller.tick()
        XCTAssertEqual(seeks(), 0)
        // …the second consecutive reading corrects it with ONE seek onto the shared position.
        b.controller.tick()
        XCTAssertEqual(seeks(), 1)
        let expected = a.controller.model.position(at: a.controller.clock.localNow())
        XCTAssertEqual(b.target.positionMs, expected)
        // …and the correction itself is not read back as a user scrub.
        for _ in 0..<4 { advance(500); b.controller.tick() }
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
    }

    // MARK: - Participant command → host → everyone converges

    func testParticipantCommandsConvergeAllDevicesOnTheSameRevision() async {
        let a = device("A"), b = device("B", skew: 900), c = device("C", skew: -1_700)
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        attachGuest(c)
        let all = [a, b, c]
        await RemoteTestSupport.waitUntil { all.allSatisfy { $0.target.isRunning } }

        b.controller.send(.skipNext)
        b.controller.send(.append(rows: [Self.row("s5", rid: "r-new")]))
        await RemoteTestSupport.waitUntil {
            all.allSatisfy { $0.controller.state?.revision == a.controller.model.revision }
                && all.allSatisfy { $0.currentId == "s2" && $0.queueIds.last == "s5" }
        }
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s2")

        // A LOCAL Now Playing ⏭ on C (its user, not a command) is turned into a session command.
        advance(2_500)
        c.controller.tick()                     // settle: past the guard, observation baseline
        c.target.userSkipNext()
        c.controller.tick()
        await RemoteTestSupport.waitUntil {
            all.allSatisfy { $0.currentId == "s3" && $0.controller.state?.revision == a.controller.model.revision }
        }
        // A local queue removal on B is forwarded too.
        advance(2_500)
        b.controller.tick()
        b.target.userRemoveUpcoming(at: 0)     // removes s5 (the only upcoming row)
        b.controller.tick()
        await RemoteTestSupport.waitUntil {
            a.controller.model.rows.map(\.songId) == ["s1", "s2", "s3"]
                && all.allSatisfy { $0.queueIds.last == "s3" }
        }
    }

    /// A local "Play now" moves the row up, then plays it: the session keeps the rows it passed.
    func testPlayNowOnAnUpcomingRowKeepsThePassedRowsInTheSession() async throws {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { a.target.isRunning && b.target.isRunning }
        advance(2_500)
        b.controller.tick()
        let tapped = try XCTUnwrap(b.target.queue.first { $0.id == "s4" })
        b.target.userPlayUpcomingNow(uid: tapped.uid)
        b.controller.tick()
        await RemoteTestSupport.waitUntil {
            a.controller.model.rows.map(\.songId) == ["s1", "s4", "s2", "s3"]
                && a.controller.model.currentRow?.songId == "s4"
                && a.currentId == "s4" && b.currentId == "s4"
        }
    }

    /// The same from a phone that only controls the session: its tap is forwarded, and no song is lost.
    func testPlayNowFromAControllerKeepsThePassedRows() async throws {
        let a = device("A"), b = device("B")
        a.target.userPlay(["s1", "s2", "s3"].map(Self.item))
        attachHost(a, mode: .backseat, seed: nil)
        attachGuest(b, mode: .backseat)
        await RemoteTestSupport.waitUntil { b.target.isRunning && b.currentId == "s1" }
        XCTAssertEqual(a.controller.localRole, .controller)
        let tapped = try XCTUnwrap(a.target.queue.first { $0.id == "s3" })
        XCTAssertTrue(a.controller.interceptLocalTransport(.playUpcomingNow(tapped.uid)))
        await RemoteTestSupport.waitUntil { b.currentId == "s3" && b.queueIds == ["s1", "s3", "s2"] }
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s3")
        XCTAssertEqual(a.controller.model.rows.map(\.songId), ["s1", "s3", "s2"])
    }

    func testHostLocalFreshPlayBecomesTheSessionSet() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning && a.target.isRunning }
        advance(2_500)
        a.controller.tick()
        // The host's user starts a brand-new set from Browse.
        a.target.userPlay([Self.item("s4"), Self.item("s5")])
        a.controller.tick()
        XCTAssertEqual(a.controller.model.rows.map(\.songId), ["s4", "s5"])
        await RemoteTestSupport.waitUntil { b.queueIds == ["s4", "s5"] && b.currentId == "s4" }
        XCTAssertEqual(a.target.log.filter { $0 == "play" }.count, 1, "the host's own player isn't reloaded")
    }

    // MARK: - Backseat

    func testBackseatHostIsAControllerThatNeverPlaysLocally() async {
        let a = device("A"), b = device("B")
        // The controller phone was already playing a set — Backseat hands it to the car.
        a.target.userPlay([Self.item("s1"), Self.item("s2"), Self.item("s3")])
        attachHost(a, mode: .backseat, seed: nil)
        XCTAssertEqual(a.controller.localRole, .controller)
        XCTAssertFalse(a.target.isPlaying, "the controller's own audio stops")
        XCTAssertEqual(a.controller.model.rows.map(\.songId), ["s1", "s2", "s3"])

        attachGuest(b, mode: .backseat)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        XCTAssertEqual(b.controller.localRole, .speaker)
        XCTAssertEqual(b.currentId, "s1")
        XCTAssertTrue(b.target.isPlaying)

        advance(2_500)
        a.controller.send(.skipNext)
        a.controller.send(.enqueueNext(rows: [Self.row("s5", rid: "r-s5")]))
        await RemoteTestSupport.waitUntil { b.currentId == "s2" && b.queueIds.contains("s5") }
        for _ in 0..<4 { advance(500); a.controller.tick() }
        XCTAssertFalse(a.target.isPlaying)
        XCTAssertEqual(a.target.currentIndex, 0, "the controller's local player is never driven")
        XCTAssertFalse(a.target.log.contains("resume"))
        XCTAssertEqual(a.controller.peers.first(where: { !$0.isLocal })?.role, .speaker)

        // Flip the passenger phone to controller: it goes quiet.
        b.controller.setLocalRole(.controller)
        XCTAssertFalse(b.target.isPlaying)
        await RemoteTestSupport.waitUntil { a.controller.peers.first(where: { !$0.isLocal })?.role == .controller }
    }

    // MARK: - Host leaves → hand-over

    func testHostLeaveHandsOverToTheLowestRemainingId() async {
        let a = device("A"), b = device("B"), c = device("C")
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"], index: 1))
        attachGuest(b)
        attachGuest(c)
        await RemoteTestSupport.waitUntil { b.target.isRunning && c.target.isRunning }
        a.controller.leave()
        XCTAssertFalse(a.controller.isActive)
        XCTAssertTrue(a.target.isPlaying, "leaving keeps this device's music playing")

        await RemoteTestSupport.waitUntil { b.controller.isHost && c.controller.hostId == "B" }
        XCTAssertEqual(b.controller.model.rows.map(\.songId), ["s1", "s2", "s3", "s4"])
        XCTAssertEqual(b.controller.model.currentRow?.songId, "s2")

        advance(2_500)
        c.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { b.currentId == "s3" && c.currentId == "s3" }
        XCTAssertEqual(c.controller.state?.hostId, "B")
    }

    func testSessionEndKeepsSpeakersPlaying() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        hub.end()
        await RemoteTestSupport.waitUntil { !b.controller.isActive && !a.controller.isActive }
        XCTAssertTrue(b.target.isPlaying)
        XCTAssertEqual(b.currentId, "s1")
    }

    // MARK: - Song identity / rights

    func testResolutionCatalogThenAppleMusicThenTitleArtistElseUnavailable() {
        var amUsable = true
        let r = RemoteSongResolver(
            catalogItem: { $0 == "s1" ? Self.item("s1") : nil },
            catalogItemForAppleMusicId: { $0 == "999" ? Self.item("s1") : nil },
            matchTitleArtist: { t, a in t == "Three" && a == "Cass" ? Self.item("s3") : nil },
            appleMusicAvailable: { amUsable })
        func row(_ songId: String, title: String = "T", artist: String = "A", am: String? = nil) -> RemoteRow {
            RemoteRow(rid: "r", row: .init(songId: songId, title: title, artist: artist, lengthMs: 1,
                                           repeatCount: nil, appleMusicId: am))
        }
        XCTAssertEqual(r.resolve(row("s1")).item?.id, "s1")
        // Someone else's songId, but the Apple Music id is in OUR catalog.
        guard case .catalog(let mapped) = r.resolve(row("theirs", am: "999")) else { return XCTFail() }
        XCTAssertEqual(mapped.id, "s1")
        // Unknown here, Apple Music id → plays through this user's own Apple Music.
        guard case .appleMusic(let am) = r.resolve(row("theirs", am: "123")) else { return XCTFail() }
        XCTAssertEqual(am.id, "am:123")
        guard case .appleMusic(let ns) = r.resolve(row("am:555")) else { return XCTFail() }
        XCTAssertEqual(ns.id, "am:555")
        // Title + artist match.
        guard case .matched(let m) = r.resolve(row("theirs", title: "Three", artist: "Cass")) else { return XCTFail() }
        XCTAssertEqual(m.id, "s3")
        XCTAssertEqual(r.resolve(row("nope")), .unavailable)
        amUsable = false
        XCTAssertEqual(r.resolve(row("theirs", am: "123")), .unavailable, "no Apple Music here ⇒ unavailable")
        XCTAssertNil(RemoteSongResolver.storeId(fromNamespaced: "am:album:1"))
    }

    func testUnavailableRowsAreSkippedLocallyAndReportedToTheHost() async {
        let a = device("A"), b = device("B", known: ["s1", "s3"])
        attachHost(a, mode: .backseat, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b, mode: .backseat)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        XCTAssertEqual(b.queueIds, ["s1", "s3"])
        await RemoteTestSupport.waitUntil { a.controller.unavailableByPeer["B"] == ["r-s2"] }
        XCTAssertEqual(a.controller.unavailableDevices(for: "r-s2"), ["Device B"])
        XCTAssertEqual(a.controller.peers.first(where: { $0.id == "B" })?.unavailableCount, 1)

        // The session lands ON the unavailable row: this speaker plays the next one it can.
        advance(2_500)
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { a.controller.state?.currentRow?.songId == "s2" && b.currentId == "s3" }
    }

    func testOutboundRowsCarryTheAppleMusicIdButNoRipUrls() throws {
        var r = Self.resolver()
        r.appleMusicIdForItem = { $0.id == "s1" ? "1440" : nil }
        let c = RemoteSessionController(target: nil, resolver: r, deviceName: "X", platform: "t")
        let rows = c.rows(for: [Self.item("s1")])
        XCTAssertEqual(rows.first?.row.appleMusicId, "1440")
        let json = String(data: try JSONEncoder().encode(rows), encoding: .utf8) ?? ""
        XCTAssertFalse(json.contains("http"), "rows are ids + names only")
    }

    // MARK: - Wire format forward-compat

    func testUnknownKindsNewerEnvelopesAndUnknownCommandsAreIgnored() async throws {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        let rev = a.controller.model.revision

        // An unknown kind with no handler: ignored. A registered handler (Phase 2's hook) sees it.
        a.link.inject(RemoteEnvelope(v: 1, kind: "mix.deckEvent", payload: Data("{}".utf8)), from: "B")
        await barrier(b, a)
        var extSeen = 0
        a.controller.registerHandler(kind: "mix.deckEvent") { _, from in if from == "B" { extSeen += 1 } }
        a.link.inject(RemoteEnvelope(v: 1, kind: "mix.deckEvent", payload: Data("{}".utf8)), from: "B")
        // A NEWER envelope version of a known kind: ignored.
        let newer = RemoteEnvelope(v: 99, kind: "command",
                                   payload: try JSONEncoder().encode(RemoteCommandMessage(command: .skipNext)))
        a.link.inject(newer, from: "B")
        // A command case this build doesn't know: dropped (no crash, no change).
        a.link.inject(RemoteEnvelope(v: 1, kind: "command",
                                     payload: Data(#"{"id":"x","command":{"teleport":{}}}"#.utf8)), from: "B")
        // Garbage payload for a known kind.
        a.link.inject(RemoteEnvelope(v: 1, kind: "state", payload: Data("nope".utf8)), from: "B")
        await barrier(b, a)
        XCTAssertEqual(extSeen, 1)
        XCTAssertTrue(a.controller.isActive)
        XCTAssertEqual(a.controller.model.revision, rev)

        // The envelope round-trips as the documented {v, kind, payload} shape.
        let env = try RemoteEnvelope.make(.command, RemoteCommandMessage(command: .seek(ms: 42)))
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(env)) as? [String: Any]
        XCTAssertEqual(obj?["v"] as? Int, 1)
        XCTAssertEqual(obj?["kind"] as? String, "command")
        XCTAssertNotNil(obj?["payload"] as? String)
        XCTAssertEqual(env.decode(RemoteCommandMessage.self)?.command, .seek(ms: 42))
    }

    // MARK: - The authoritative model (pure)

    func testModelCommands() {
        var m = RemoteQueueModel()
        let ids = ["s1", "s2", "s3", "s4", "s5"]
        XCTAssertTrue(m.apply(.play(rows: ids.map { Self.row($0) }, startIndex: 1), now: 0))
        XCTAssertEqual(m.currentRow?.songId, "s2")
        let r0 = m.revision
        // Natural advance reported by TWO speakers moves the set once.
        XCTAssertTrue(m.apply(.advanced(fromRid: "r-s2"), now: 1_000))
        XCTAssertFalse(m.apply(.advanced(fromRid: "r-s2"), now: 1_001))
        XCTAssertEqual(m.currentRow?.songId, "s3")
        XCTAssertEqual(m.revision, r0 + 1)
        // Position runs while playing, freezes on pause.
        XCTAssertEqual(m.position(at: 6_000), 5_000)
        m.apply(.setPlaying(false), now: 6_000)
        XCTAssertEqual(m.position(at: 60_000), 5_000)
        // ⏮ past 3 s restarts; within 3 s goes back.
        m.apply(.skipPrevious, now: 60_000)
        XCTAssertEqual(m.currentRow?.songId, "s3")
        XCTAssertEqual(m.positionMs, 0)
        m.apply(.skipPrevious, now: 60_100)
        XCTAssertEqual(m.currentRow?.songId, "s2")
        // Remove / move / reorder only touch the upcoming tail.
        XCTAssertFalse(m.apply(.remove(rid: "r-s2"), now: 0), "the current row is never removed")
        m.apply(.move(rid: "r-s5", toUpcomingOffset: 0), now: 0)
        XCTAssertEqual(m.upcoming.map(\.songId), ["s5", "s3", "s4"])
        m.apply(.reorder(rids: ["r-s4", "r-s5"]), now: 0)
        XCTAssertEqual(m.upcoming.map(\.songId), ["s4", "s3", "s5"], "unlisted rows keep their slot")
        // Shuffle is reversible to the canonical order, keeping rows added while shuffled.
        m.apply(.setShuffle(true), now: 0, shuffler: { $0.reversed() })
        XCTAssertEqual(m.upcoming.map(\.songId), ["s5", "s3", "s4"])
        m.apply(.append(rows: [Self.row("s1", rid: "r-again")]), now: 0)
        m.apply(.setShuffle(false), now: 0)
        XCTAssertEqual(m.upcoming.map(\.songId), ["s4", "s3", "s5", "s1"])
        // End of set: stops on the last row; repeat-all wraps.
        m.apply(.jumpTo(rid: "r-again"), now: 0)
        m.apply(.skipNext, now: 0)
        XCTAssertFalse(m.isPlaying)
        m.apply(.setRepeat(.all), now: 0)
        m.apply(.playPause, now: 0)
        m.apply(.skipNext, now: 0)
        XCTAssertEqual(m.index, 0)
        // The broadcast window is bounded and index-relative.
        var big = RemoteQueueModel()
        big.apply(.play(rows: (0..<1_000).map { Self.row("s1", rid: "r\($0)") }, startIndex: 500), now: 0)
        let s = big.state(hostId: "H", mode: .listenTogether, sessionId: "x", now: 0)
        XCTAssertEqual(s.windowStart, 500 - RemoteQueueModel.windowBehind)
        XCTAssertEqual(s.snapshot.queue.count, RemoteQueueModel.windowBehind + 1 + RemoteQueueModel.windowAhead)
        XCTAssertEqual(s.currentRow?.rid, "r500")
        XCTAssertEqual(s.totalCount, 1_000)
    }

    // MARK: - Review fixes (phase 1 + the session layer of phase 2)

    // MARK: - A Now Playing single on a speaker or the host is this device's own

    /// A paused session + a single on a speaker: the session's pause is not applied to the single.
    func testPausedSessionDoesNotToggleASingleOnASpeaker() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], playing: false))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        b.target.singleStarts(atMs: 0, playing: true)
        let before = b.target.log.count
        for _ in 0..<4 { advance(500); b.controller.tick() }
        XCTAssertEqual(Array(b.target.log.dropFirst(before)), [], "the session's pause is not applied to the single")
        XCTAssertTrue(b.target.isPlaying, "the single still sounds")
        XCTAssertEqual(commandsSent(b), 0)
    }

    /// A playing session + a single at another position: the single's position is never sent or applied as a seek.
    func testPlayingSessionSendsNoSeekWhileASingleSounds() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()
        let before = b.target.log.count
        b.target.singleStarts(atMs: 90_000, playing: true)
        for _ in 0..<4 { advance(500); b.controller.tick() }
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "the single's position is not the session's")
        XCTAssertFalse(Array(b.target.log.dropFirst(before)).contains("seek"), "no seek to the session under the single")
    }

    /// A session advance (the host skips) does not cut the single or move the set's row under it.
    func testASessionAdvanceDoesNotCutASingle() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        b.target.singleStarts(atMs: 0, playing: true)
        let before = b.target.log.count
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s2" }
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertTrue(b.target.isSingleActive)
        XCTAssertTrue(b.target.isPlaying)
        XCTAssertEqual(b.currentId, "s1", "the set's row is not moved under the single")
        XCTAssertEqual(Array(b.target.log.dropFirst(before)), [], "no jump, play or pause while the single sounds")
    }

    /// The single ends by itself: the speaker re-baselines, then reconciles ONCE to the session's position, and
    /// sends no command.
    func testASingleEndingReconcilesOnceAndSendsNothing() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.target.singleStarts(atMs: 5_000, playing: true)
        b.controller.tick()
        a.controller.send(.seek(ms: 60_000))            // the session moves on while the single sounds
        await barrier(a, b)
        b.target.singleEnds(byListener: false)
        let before = b.target.log.count
        b.controller.tick()
        let after = Array(b.target.log.dropFirst(before))
        // The single lands HELD (not playing), so the one reconcile sets the position and then starts the row.
        XCTAssertEqual(after, ["seek", "resume"], "one reconcile: the session's position, then play")
        XCTAssertEqual(commandsSent(b), 0, "the return is never sent as a listener action")
        b.controller.tick()
        XCTAssertEqual(b.target.log.count, before + 2, "no second move once in sync")
    }

    /// The host's heartbeat position is the session model's, never the single's position on the host's own player.
    func testHostHeartbeatPositionIgnoresASingleOnTheHost() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        a.controller.tick()
        a.target.singleStarts(atMs: 90_000, playing: true)
        advance(2_500)
        a.controller.tick()
        await barrier(a, b)
        let beats = a.link.sent.filter { $0.0.kind == RemoteMessageKind.heartbeat.rawValue }
        guard let last = beats.last, let hb = last.0.decode(RemoteHeartbeat.self) else {
            return XCTFail("no heartbeat sent")
        }
        XCTAssertEqual(hb.positionMs, a.controller.model.position(at: clock.t))
        XCTAssertLessThan(hb.positionMs, 60_000, "the single's 90 s is not the session's position")
    }

    /// A single starts and ends naturally with NO tick between: the first look after it re-baselines, so the
    /// restored set position is not read as a seek, and nothing is sent.
    func testASingleStartAndNaturalEndWithNoTickBetweenSendsNothing() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()                             // the baseline
        let before = b.target.log.count
        b.target.singleStarts(atMs: 0, playing: true)
        advance(20_000)                                 // the single plays 20 s; no tick in between
        b.target.singleEnds(byListener: false)          // natural end: the set is back at 0
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "a natural end is never sent as a listener action")
        let after = Array(b.target.log.dropFirst(before))
        XCTAssertFalse(after.contains { $0 == "pause" || $0.hasPrefix("jump") }, "\(after)")
        XCTAssertEqual(after.filter { $0 == "resume" }.count, 1, "the held landing is started once, by the reconcile")
        XCTAssertLessThanOrEqual(after.filter { $0 == "seek" }.count, 1, "at most one reconcile seek")
    }

    /// The single ends and a NEW single starts between two ticks: nothing is sent while the new one sounds, and
    /// the final end re-baselines as a natural end.
    func testASingleEndingAndANewSingleBetweenTwoTicksSendNothing() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        advance(10_000)
        b.target.singleEnds(byListener: false)
        b.target.singleStarts(atMs: 40_000, playing: true)
        advance(10_000)
        b.controller.tick()
        XCTAssertTrue(b.target.isSingleActive)
        XCTAssertEqual(commandsSent(b), 0, "nothing is sent while the new single sounds")
        b.target.singleEnds(byListener: false)
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
    }

    /// Next during a single, in a session: nothing is sent, and the device lands back on the session's row.
    func testNextDuringASingleInASessionSendsNothingAndRejoins() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        b.target.singleEnds(loading: true, moveTo: 1, userMove: true)   // Next: the set's following row, still loading
        for _ in 0..<2 { advance(500); b.controller.tick() }
        b.target.finishLoad()
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "Next is the device's own: nothing is sent")
        XCTAssertEqual(b.currentId, "s1", "back on the session's row")
    }

    /// A queue-row jump during a single is a session action: it is sent once.
    func testAJumpDuringASingleIsSentOnce() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        b.target.singleEnds(byListener: true, moveTo: 2, userMove: true)   // the listener jumped to s3
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 1, "the jump is the listener's and is sent once")
        if case .jumpTo? = sentCommands(b).first {} else { XCTFail("expected a jumpTo") }
    }

    /// A natural end whose returning row loads slowly: no seek while it loads, and none on its landing either.
    func testANaturalEndWithASlowLoadSendsNoSeek() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()
        b.target.slowLoads = true
        let before = b.target.log.count
        b.target.singleStarts(atMs: 0, playing: true)
        advance(20_000)
        b.target.singleEnds(loading: true)                  // the held landing: back on the set's row, not loading
        b.controller.tick()                                 // the one reconcile: this device's own slow resume
        XCTAssertTrue(b.target.isTransitioning, "this device's own load is in flight")
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertTrue(b.target.isTransitioning, "the load has not landed yet")
        b.target.finishLoad()
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        XCTAssertLessThanOrEqual(Array(b.target.log.dropFirst(before)).filter { $0 == "seek" }.count, 1)
    }

    /// The return is HELD and this device's own reconcile load is SLOW: the resume seeks to the session position and
    /// starts a load that lands ten seconds later. The landing is this device's own: nothing is sent.
    func testALoadThatLandsAfterTenSecondsSendsNothing() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], positionMs: 60_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying && b.currentId == "s1" }
        b.controller.tick()
        b.target.slowLoads = true
        b.target.singleStarts(atMs: 0, playing: true)
        b.controller.tick()
        b.target.singleEnds(loading: true)   // the held landing: nothing is loaded
        b.controller.tick()                  // the one reconcile: a slow seek and resume to the session position
        XCTAssertTrue(b.target.isTransitioning, "this device's own load is in flight")
        advance(10_000)
        b.target.finishLoad()                // the slow landing, ten seconds later
        b.controller.tick()
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertEqual(commandsSent(b), 0, "a slow landing of this device's own load is not a listener seek")
        XCTAssertEqual(b.currentId, "s1", "the device is still in the session")
    }

    /// The session moves on mid-song while this device's load is still in flight: the late landing sends nothing.
    func testTheSessionMovingMidSongDuringASlowLoadSendsNothing() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], positionMs: 60_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying && b.currentId == "s1" }
        b.controller.tick()
        b.target.slowLoads = true
        b.target.singleStarts(atMs: 0, playing: true)
        b.controller.tick()
        b.target.singleEnds(loading: true)
        b.controller.tick()
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s2" }
        await barrier(a, b)
        b.controller.tick()                  // the device follows the session onto s2, also slowly
        advance(10_000)
        b.target.finishLoad()
        b.controller.tick()
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertEqual(commandsSent(b), 0, "a late landing after the session moved on is not sent")
        XCTAssertEqual(b.currentId, "s2")
    }

    /// A joiner's own start cue lands slowly at the session position: the landing is not a listener seek. A real
    /// listener seek after the landing is still sent, once.
    func testAJoinersSlowStartAtTheSessionPositionSendsNoSeek() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], index: 1, playing: true, positionMs: 60_000))
        b.target.slowLoads = true
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s2" }
        b.controller.tick()                  // the start cue (slow): this device's own load
        b.controller.tick()
        XCTAssertTrue(b.target.isTransitioning)
        advance(3_000)
        b.target.finishLoad()                // lands at the session position
        b.controller.tick()
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertEqual(commandsSent(b), 0, "the joiner's own landing is not a seek")
        b.target.userSeek(120_000)           // a real seek by the listener, after the landing
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the listener's seek is sent, once")
    }

    /// A load that never lands: this device's own reconcile load stays in flight, and the device still follows the
    /// session's next row.
    func testALoadThatNeverLandsStillFollowsTheSession() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()
        b.target.slowLoads = true
        b.target.singleStarts(atMs: 0, playing: true)
        b.controller.tick()
        b.target.singleEnds(loading: true)   // the held landing; the reconcile load is in flight
        b.controller.tick()
        advance(10_000)
        b.controller.tick()
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s2" }
        await barrier(a, b)                  // B has the session's new row before it looks
        for _ in 0..<3 { advance(500); b.controller.tick() }
        XCTAssertEqual(b.currentId, "s2", "a load that never lands does not strand the device")
    }

    /// The session advances during a single; the device returns on the session's NEW row.
    func testTheSessionAdvancingDuringASingleRejoinsOnTheNewRow() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s2" }
        await barrier(a, b)
        b.target.singleEnds(loading: true)
        for _ in 0..<2 { advance(500); b.controller.tick() }
        b.target.finishLoad()
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(b.currentId, "s2", "rejoined on the session's new row")
        XCTAssertEqual(commandsSent(b), 0)
    }

    /// A single on a speaker that becomes a controller ends silently (no command); taking the speaker role back plays
    /// the session again instead of staying silent.
    func testBecomingAControllerEndsASingleSilentlyAndTheSpeakerRoleResumesTheSession() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        b.controller.setLocalRole(.controller)
        XCTAssertFalse(b.target.isSingleActive, "a controller has no single of its own")
        XCTAssertEqual(commandsSent(b), 0, "the single ends silently")
        b.controller.setLocalRole(.speaker)
        b.controller.tick()
        XCTAssertTrue(b.target.isPlaying, "the speaker role plays the session again")
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
    }

    /// A pause made during a single is the single's own: a jump that ends it sends the jump only, never a pause.
    func testAPauseDuringASingleIsNotSentWithALaterJump() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" && b.target.isPlaying }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        b.target.userSetPlaying(false)                          // the listener pauses the single
        b.target.singleEnds(byListener: true, moveTo: 1, userMove: true)   // then jumps to s2
        b.controller.tick()
        await barrier(b, a)
        let cmds = sentCommands(b)
        XCTAssertFalse(cmds.contains { if case .setPlaying = $0 { return true }; return false },
                       "the single's pause is never sent")
        XCTAssertEqual(cmds.count, 1, "only the jump is sent")
        if case .jumpTo? = cmds.first {} else { XCTFail("expected a jumpTo") }
    }

    /// The session moved on during a single; the listener taps the row that WAS next. It is sent as a jump to that row,
    /// never as an advance from the stale row.
    func testTheOldNextRowTappedAfterTheSessionMovedSendsAJump() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" && b.target.isPlaying }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        a.controller.send(.skipNext)                            // the session moves to s2 during the single
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s2" }
        await barrier(a, b)
        b.target.singleEnds(byListener: true, moveTo: 1, userMove: true)   // the listener taps the old next row (s2)
        b.controller.tick()
        await barrier(b, a)
        let cmds = sentCommands(b)
        XCTAssertEqual(cmds.count, 1)
        XCTAssertFalse(cmds.contains { if case .advanced = $0 { return true }; return false },
                       "never an advance from the stale row")
        if case .jumpTo(let rid)? = cmds.first { XCTAssertEqual(rid, "r-s2") } else { XCTFail("expected a jumpTo") }
    }

    private func sentKinds(_ d: Device) -> [String] { d.link.sent.map(\.0.kind) }

    private func sentCommands(_ d: Device) -> [RemoteCommand] {
        d.link.sent.filter { $0.0.kind == RemoteMessageKind.command.rawValue }
            .compactMap { $0.0.decode(RemoteCommandMessage.self)?.command }
    }

    /// #2 — the controller attached while its own player had a start IN FLIGHT: a plain pause
    /// was a no-op (nothing sounded yet) and the start then landed audibly. Silence must cancel
    /// the pending start and be re-asserted on every tick.
    func testBackseatControllerStaysSilentWhenAPendingStartSettles() async {
        let a = device("A"), b = device("B")
        a.target.userPlay([Self.item("s1"), Self.item("s2")])
        a.target.beginPendingStart()                  // ⏭ / a fresh set still resolving
        attachHost(a, mode: .backseat, seed: nil)
        attachGuest(b, mode: .backseat)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        a.target.settlePendingStart()                 // the start lands
        XCTAssertFalse(a.target.isPlaying, "a cancelled start never sounds")
        // Something else starts audio on the controller later (a stray start): the tick silences it.
        a.target.userSetPlaying(true)
        a.controller.tick()
        XCTAssertFalse(a.target.isPlaying)
        XCTAssertTrue(b.target.isPlaying, "the car keeps playing")
    }

    /// #2 — every local transport on a controller is forwarded to the session (and refused
    /// locally); a speaker's are not intercepted.
    func testControllerGateForwardsLocalTransportToTheSession() async {
        let a = device("A"), b = device("B")
        attachHost(a, mode: .backseat, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b, mode: .backseat)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        XCTAssertTrue(a.controller.interceptLocalTransport(.skipNext))
        await RemoteTestSupport.waitUntil { b.currentId == "s2" }
        XCTAssertTrue(a.controller.interceptLocalTransport(.setPlaying(false)))
        await RemoteTestSupport.waitUntil { !b.target.isPlaying }
        // Browse ▶ on the controller → the session's new set (the car plays it).
        XCTAssertTrue(a.controller.interceptLocalTransport(.play([Self.item("s4"), Self.item("s5")], startIndex: 1)))
        await RemoteTestSupport.waitUntil { b.currentId == "s5" }
        XCTAssertTrue(a.controller.interceptLocalTransport(.localStart), "internal restarts are refused")
        XCTAssertFalse(b.controller.interceptLocalTransport(.skipNext), "a speaker plays locally as usual")
        XCTAssertFalse(a.target.isPlaying)
    }

    /// #2 / #6 / #9 — the SetlistPlayer seams: the controller gate refuses every local start,
    /// `applyingRemote` bypasses it and tags the transition `.remote`, listener ▶/⏸ intent is
    /// recorded (never during an apply), and `startPaused` parks the run HELD at the position.
    func testSetlistPlayerGateCauseTaggingAndStartPaused() {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-rsgate-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let burns = BurnStore(rips: rips, fileURL: url)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let items = ["s1", "s2", "s3"].map(Self.item)

        seq.play(items)
        XCTAssertEqual(seq.lastTransitionCause, .user)
        let userSeq = seq.lastUserTransitionSeq
        seq.applyingRemote { seq.skipNext() }
        XCTAssertEqual(seq.lastTransitionCause, .remote, "a session apply is never the listener")
        XCTAssertEqual(seq.lastUserTransitionSeq, userSeq)
        XCTAssertEqual(seq.index, 1)

        var forwarded: [SetlistPlayer.RemoteRedirect] = []
        seq.remoteControllerGate = { forwarded.append($0); return true }
        seq.skipNext()
        seq.skipPrevious()
        seq.play(["s4"].map(Self.item))
        seq.jumpToUpcoming(uid: seq.queue[2].uid)
        XCTAssertTrue(seq.startCurrent(by: "test"), "a refused start reports handled (nothing else may start it)")
        XCTAssertTrue(player.onListenerTransport?(.toggle) ?? false, "lock-screen ⏯ is forwarded too")
        XCTAssertTrue(seq.routeListenerPlayPause())
        XCTAssertEqual(seq.index, 1, "nothing moved locally")
        XCTAssertEqual(seq.queue.map(\.id), ["s1", "s2", "s3"])
        XCTAssertEqual(forwarded.count, 7)
        XCTAssertEqual(forwarded.first, .skipNext)
        XCTAssertEqual(forwarded[2], .play(["s4"].map(Self.item), startIndex: 0))
        XCTAssertEqual(forwarded[3], .jump(seq.queue[2].uid))
        XCTAssertEqual(forwarded[4], .localStart)
        // …but a session apply passes the gate.
        seq.applyingRemote { seq.skipNext() }
        XCTAssertEqual(seq.index, 2)
        seq.remoteControllerGate = nil

        // Listener intent: recorded from the panel's ▶/⏸, never from an apply.
        let intent = seq.userPlayIntentSeq
        XCTAssertFalse(seq.routeListenerPlayPause(.setPlaying(false)))
        XCTAssertEqual(seq.userPlayIntentSeq, intent + 1)
        XCTAssertFalse(seq.lastUserPlayIntent)
        seq.applyingRemote { seq.noteListenerPlayIntent(true) }
        XCTAssertEqual(seq.userPlayIntentSeq, intent + 1)

        // Start paused: loaded HELD at the position, nothing audible.
        seq.applyingRemote { seq.play(items, startIndex: 1, startPaused: true, startAtMs: 42_000) }
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertFalse(seq.isAudiblyPlaying)
        XCTAssertEqual(seq.index, 1)
        XCTAssertEqual(seq.songPositionMs, 42_000)
        seq.setHeldResumePosition(ms: 50_000)
        XCTAssertEqual(seq.songPositionMs, 50_000)
        // A controller's silence parks the deck held too (idempotent).
        seq.applyingRemote { seq.play(items) }
        seq.holdSilentForRemote()
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertFalse(seq.isStartInFlight, "the pending start is cancelled")
        seq.holdSilentForRemote()
        seq.stop()
    }

    /// #3 — no full-window re-send every 2 s: the host beats a small heartbeat; a receiver that
    /// sees a NEWER revision on a beat asks for the full state.
    func testHeartbeatIsSmallAndAMissedRevisionIsRequested() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        let states = { a.link.sent.filter { $0.0.kind == RemoteMessageKind.state.rawValue }.count }
        let before = states()
        for _ in 0..<5 { advance(2_000); a.controller.tick() }
        XCTAssertEqual(states(), before, "an unchanged session re-sends no full state")
        let beats = a.link.sent.filter { $0.0.kind == RemoteMessageKind.heartbeat.rawValue }
        XCTAssertEqual(beats.count, 5)
        guard let beat = beats.first else { return XCTFail("no heartbeat sent") }
        XCTAssertLessThan(RemoteSessionController.encodedSize(beat.0), 600)
        await barrier(a, b)
        XCTAssertFalse(sentKinds(b).contains(RemoteMessageKind.stateRequest.rawValue))

        // A beat announcing a revision B never saw → B requests, A answers with the full state.
        var m = a.controller.model
        m.revision += 5
        let hb = RemoteHeartbeat(revision: m.revision, hostId: "A", currentRid: "r-s1", positionMs: 0,
                                 isPlaying: true, anchorSharedTime: clock.t, sessionActive: true)
        b.link.inject(try! RemoteEnvelope.make(.heartbeat, hb), from: "A")
        await RemoteTestSupport.waitUntil { sentKinds(b).contains(RemoteMessageKind.stateRequest.rawValue) }
        await RemoteTestSupport.waitUntil { states() == before + 1 }
    }

    /// #3 — the encoded state never exceeds the messenger budget: the window shrinks to fit.
    func testEncodedStateIsCappedByTrimmingTheWindow() async {
        let a = device("A"), b = device("B")
        let long = String(repeating: "x", count: 600)
        var m = RemoteQueueModel()
        m.rows = (0..<300).map { i in
            RemoteRow(rid: "r\(i)", row: .init(songId: "s1", title: long, artist: long, lengthMs: 200_000, repeatCount: nil))
        }
        m.index = 5
        m.isPlaying = true
        m.anchor = clock.t
        m.revision = 1
        attachHost(a, seed: m)
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.controller.state != nil }
        let sentStates = a.link.sent.filter { $0.0.kind == RemoteMessageKind.state.rawValue }
        XCTAssertFalse(sentStates.isEmpty)
        for (env, _) in sentStates {
            XCTAssertLessThanOrEqual(RemoteSessionController.encodedSize(env), RemoteSessionController.maxStateBytes)
        }
        let got = b.controller.state!
        XCTAssertEqual(got.currentRow?.rid, "r5", "the current row always rides")
        XCTAssertLessThan(got.rows.count, 221)
        XCTAssertEqual(a.controller.state?.rows.count, 206, "the host's own view keeps the full window")
    }

    /// #4 / phase-2 #13 — a joiner that self-elected (an EMPTY host with the lower id) must not
    /// wipe the real host: the active session wins the yield, the empty one follows it.
    func testEmptySelfElectedHostNeverWipesTheRealHost() async {
        let real = device("H"), empty = device("E")
        attachHost(real, seed: seed(["s1", "s2", "s3"]))
        empty.controller.attach(empty.link, mode: .listenTogether, asHost: true, seed: RemoteQueueModel(), autoTick: false)
        await RemoteTestSupport.waitUntil { empty.controller.hostId == "H" && empty.currentId == "s1" }
        XCTAssertTrue(real.controller.isHost, "the real host never yields to an empty one")
        XCTAssertEqual(real.controller.model.rows.map(\.songId), ["s1", "s2", "s3"])
        XCTAssertFalse(empty.controller.isHost)
        // The yield rule is symmetric: exactly one side yields.
        let x = (active: true, revision: 3, id: "H"), y = (active: false, revision: 9, id: "E")
        XCTAssertNotEqual(RemoteSessionController.shouldYield(theirs: x, mine: y),
                          RemoteSessionController.shouldYield(theirs: y, mine: x))
        XCTAssertTrue(RemoteSessionController.shouldYield(theirs: (true, 4, "Z"), mine: (true, 3, "A")))
        XCTAssertTrue(RemoteSessionController.shouldYield(theirs: (true, 3, "A"), mine: (true, 3, "Z")))
    }

    /// #4 — no state after the election timeout while OTHER peers are present: re-hello, never
    /// self-elect (the host may just be slow). Alone, the device hosts.
    func testNoSelfElectionWhileOthersArePresent() async {
        let b = device("B")
        _ = hub.join(id: "A")                         // a peer that hasn't spoken yet
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.controller.roster.count == 2 }
        let hellos = { b.link.sent.filter { $0.0.kind == RemoteMessageKind.hello.rawValue }.count }
        let h0 = hellos()
        advance(RemoteSessionController.electionTimeoutMs + 100)
        b.controller.tick()
        XCTAssertFalse(b.controller.isHost)
        XCTAssertGreaterThan(hellos(), h0, "re-hello so a live host answers with its state")

        let soloHub = LoopbackHub()
        let solo = RemoteSessionController(target: InMemoryRemoteTarget(now: { [clock] in clock.t }),
                                           resolver: Self.resolver(), deviceName: "C", platform: "t",
                                           clock: SharedClock(localNow: { [clock] in clock.t }))
        solo.attach(soloHub.join(id: "C"), mode: .listenTogether, asHost: false, autoTick: false)
        await RemoteTestSupport.waitUntil { solo.roster == ["C"] }
        advance(RemoteSessionController.electionTimeoutMs + 100)
        solo.tick()
        XCTAssertTrue(solo.isHost, "alone: nobody to wait for")
        solo.leave()
        withExtendedLifetime(soloHub) {}
    }

    /// #5 — the expensive fuzzy matcher runs only for the current row + the next few, never for
    /// the whole 200-row window on the main actor.
    func testFuzzyResolutionIsBoundedToTheRowsAboutToPlay() async {
        var fuzzyCalls = 0
        let clock = self.clock
        let now: () -> Double = { clock.t }
        let target = InMemoryRemoteTarget(now: now)
        var r = RemoteSongResolver(catalogItem: { _ in nil })
        r.fuzzyTitleArtist = { t, a in fuzzyCalls += 1; return SetlistPlayer.Item(id: "local-\(t)", title: t, artist: a, lengthMs: 200_000) }
        let b = RemoteSessionController(target: target, resolver: r, deviceName: "B", platform: "t",
                                        clock: SharedClock(localNow: now))
        let a = device("A")
        var m = RemoteQueueModel()
        m.rows = (0..<50).map { RemoteRow(rid: "r\($0)", row: .init(songId: "theirs\($0)", title: "T\($0)", artist: "A",
                                                                    lengthMs: 200_000, repeatCount: nil)) }
        m.isPlaying = true; m.anchor = clock.t; m.revision = 1
        attachHost(a, seed: m)
        b.attach(hub.join(id: "B"), mode: .listenTogether, asHost: false, autoTick: false)
        await RemoteTestSupport.waitUntil { target.isRunning }
        XCTAssertEqual(fuzzyCalls, RemoteSessionController.fuzzyLookahead + 1)
        XCTAssertEqual(target.queue.count, RemoteSessionController.fuzzyLookahead + 1)
        XCTAssertTrue(b.localUnavailable.isEmpty, "undecided rows are not reported unavailable")
        for _ in 0..<3 { b.tick() }
        XCTAssertEqual(fuzzyCalls, RemoteSessionController.fuzzyLookahead + 1, "decided rows are cached")
        advance(2_500)
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { target.currentItem?.id == "local-T1" }
        XCTAssertEqual(fuzzyCalls, RemoteSessionController.fuzzyLookahead + 2, "one new row came into range")
        b.leave()
    }

    /// #6 — the speaker's own automatic events never drive the session: a stall hop / dead-source
    /// skip marks the row unplayable HERE (no command), and a local stop never pauses everyone.
    func testAutomaticLocalEventsAreNotSessionCommands() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        b.controller.tick()
        b.target.simulateAutoAdvance(.stallHop)
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s1", "the set didn't move for everyone")
        XCTAssertTrue(b.controller.localUnavailable.contains("r-s1"), "s1 is unplayable here now")
        XCTAssertEqual(b.currentId, "s2", "mirrors the session around the row it can't play")
        // The end of the locally-available rows stops the local set: nothing is sent.
        b.target.simulateAutoAdvance(.autoSkip)    // s2 dead too
        b.target.simulateAutoAdvance(.autoSkip)
        b.target.simulateAutoAdvance(.autoSkip)    // past the end → stopped
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        XCTAssertTrue(a.controller.model.isPlaying, "a local stop never pauses everyone")
    }

    /// #6 / #7 — a natural end: near the session's end of that row it IS the session's advance;
    /// a shorter local copy ending early (or the stand-in for an unavailable row) holds SILENT —
    /// never re-mirrored in a loop — until the session moves.
    func testNaturalEndAdvancesOnlyNearTheSessionEndElseHoldsSilent() async {
        let a = device("A"), b = device("B", known: ["s1", "s3", "s4"])
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        // s1's local copy ends at 2:00 of its 3:20 session row: hold, don't advance everyone.
        advance(120_000)
        b.controller.tick()
        b.target.simulateAutoAdvance(.naturalEnd)
        b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s1")
        XCTAssertFalse(b.target.isPlaying, "waits silently")
        let plays = b.target.log.filter { $0.hasPrefix("play") }.count
        for _ in 0..<4 { advance(500); b.controller.tick() }
        XCTAssertEqual(b.target.log.filter { $0.hasPrefix("play") }.count, plays, "no re-mirror loop")
        // The session moves on (to s2, unavailable here) → B plays s3 in its place.
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { b.currentId == "s3" && b.target.isPlaying }
        // s3 (the stand-in) ends while the session is still on s2: hold, no loop back onto s3.
        advance(200_000)
        b.controller.tick()
        b.target.simulateAutoAdvance(.naturalEnd)
        for _ in 0..<4 { advance(500); b.controller.tick() }
        XCTAssertFalse(b.target.isPlaying)
        XCTAssertEqual(b.currentId, "s4")
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        // At the session row's real end, a natural end IS the advance.
        a.controller.send(.jumpTo(rid: "r-s4"))
        await RemoteTestSupport.waitUntil { b.currentId == "s4" && b.target.isPlaying }
        b.controller.tick()
        advance(199_000)
        b.controller.tick()
        b.target.simulateAutoAdvance(.naturalEnd)
        b.controller.tick()
        await RemoteTestSupport.waitUntil { !a.controller.model.isPlaying }   // s4 was the last row
        XCTAssertEqual(sentCommands(b), [.advanced(fromRid: "r-s4")])
    }

    /// #8 — moving onto an upcoming row mid-song CUES the start at the session position (a
    /// seek after the jump landed on the OLD track's backend while the new one resolved).
    func testJumpOntoAnUpcomingRowIsCuedAtTheSessionPosition() async throws {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        var m = a.controller.model
        m.apply(.jumpTo(rid: "r-s2"), now: clock.t)
        m.apply(.seek(ms: 30_000), now: clock.t)
        let s = m.state(hostId: "A", mode: .listenTogether, sessionId: "x", now: clock.t)
        b.link.inject(try RemoteEnvelope.make(.state, s), from: "A")
        await RemoteTestSupport.waitUntil { b.currentId == "s2" }
        XCTAssertEqual(b.target.log, ["play", "jump@30000"])
        XCTAssertEqual(b.target.positionMs, 30_000)
    }

    /// #9 — joining a PAUSED session loads paused: nothing sounds, not even a blip.
    func testJoiningAPausedSessionLoadsPaused() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], playing: false, positionMs: 30_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        XCTAssertEqual(b.target.log, ["play(paused)"])
        XCTAssertFalse(b.target.isPlaying)
        XCTAssertEqual(b.target.positionMs, 30_000)
        // ▶ on the host resumes it at the session position.
        advance(1_000)
        a.controller.send(.playPause)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
    }

    /// #10 — a real user action right after a reconcile move is forwarded (no guard window
    /// swallows it), and the reconciler never reverts it.
    func testUserActionRightAfterAMoveIsForwardedNotReverted() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.currentId == "s1" }
        a.controller.send(.skipNext)                  // a reconcile move on B…
        await RemoteTestSupport.waitUntil { b.currentId == "s2" }
        b.target.userSkipNext()                       // …and B's user ⏭ in the same instant
        b.controller.tick()
        await RemoteTestSupport.waitUntil { a.controller.model.currentRow?.songId == "s3" }
        XCTAssertEqual(b.currentId, "s3")
        // A listener ⏸ (recorded intent) pauses the session; a stall / blip never would.
        b.target.userSetPlaying(false)
        b.controller.tick()
        await RemoteTestSupport.waitUntil { !a.controller.model.isPlaying }
    }

    /// #11 — no drift correction while buffering, and Apple Music's coarse clock gets the wider
    /// threshold.
    func testDriftIgnoresBufferingAndWidensForCoarseClocks() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"], positionMs: 30_000))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        b.controller.tick()
        await RemoteTestSupport.waitUntil { b.controller.clock.isSynced }
        let seeks = { b.target.log.filter { $0 == "seek" }.count }
        b.target.hasCoarsePosition = true
        b.target.userSeek(b.target.positionMs + 1_500)
        for _ in 0..<4 { b.controller.tick() }
        XCTAssertEqual(seeks(), 0, "1.5 s on Apple Music's coarse clock is jitter")
        b.target.userSeek(b.target.positionMs + 1_000)
        b.controller.tick()
        b.controller.tick()
        XCTAssertEqual(seeks(), 1, "2.5 s, persisting: corrected")
        b.target.isTransitioning = true
        b.target.userSeek(b.target.positionMs + 2_500)
        for _ in 0..<4 { b.controller.tick() }
        XCTAssertEqual(seeks(), 1, "buffering: never chase the position")
    }

    /// #12 — starting a session never truncates the host's own long queue, and the model refills
    /// from it as the set advances.
    func testHostSessionKeepsAndRefillsFromTheLocalQueue() async {
        let ids = (0..<300).map { i in "x\(i)" }
        let a = device("A", known: Set(ids)), b = device("B", known: Set(ids))
        a.target.userPlay(ids.map { Self.item($0) })
        attachHost(a, seed: nil)
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        XCTAssertEqual(a.controller.model.rows.count, 201)
        for _ in 0..<3 { advance(500); a.controller.tick() }
        XCTAssertEqual(a.target.queueCount, 300, "the host's local set is never truncated")
        XCTAssertFalse(a.target.log.contains("replaceUpcoming"))
        // Jump deep into the window: the tail runs low → refilled from the local set.
        a.controller.send(.jumpTo(rid: a.controller.model.rows[150].rid))
        a.controller.tick()
        XCTAssertEqual(a.controller.model.rows.count, 300)
        XCTAssertEqual(a.controller.model.rows.last?.songId, "x299")
        XCTAssertEqual(a.target.queueCount, 300)
        await RemoteTestSupport.waitUntil { b.currentId == "x150" && b.queueIds.last == "x299" }
    }

    /// #15 — a joiner's unrelated local set (playing before it joined) never takes over an empty
    /// session; a set its user starts AFTER joining does.
    func testJoinersPreexistingSetNeverTakesOverAnEmptySession() async {
        let a = device("A"), b = device("B")
        b.target.userPlay([Self.item("s4"), Self.item("s5")])
        attachHost(a, seed: RemoteQueueModel())
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.controller.state != nil }
        for _ in 0..<4 { advance(500); b.controller.tick() }
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0)
        XCTAssertTrue(a.controller.model.rows.isEmpty)
        b.target.userPlay([Self.item("s1"), Self.item("s2")])
        b.controller.tick()
        await RemoteTestSupport.waitUntil { a.controller.model.rows.map(\.songId) == ["s1", "s2"] }
    }

    /// #17 — the host's shuffle is mirrored to speakers (flag + order).
    func testShuffleIsMirroredToSpeakers() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3", "s4"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        a.controller.send(.setShuffle(true))
        await RemoteTestSupport.waitUntil { b.target.shuffleEnabled }
        await RemoteTestSupport.waitUntil {
            Array(b.queueIds.dropFirst()) == a.controller.model.upcoming.map(\.songId)
        }
        advance(500); b.controller.tick()
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "mirroring the flag is not a local shuffle command")
    }

    /// #16 — the serial send queue: strict order even when a send suspends, per-participant
    /// sends buffered until the participant is resolvable, reliable failures retried.
    func testSendQueueIsSerialBuffersJoinersAndRetries() async {
        var known: Set<String> = ["P"]
        var delivered: [String] = []
        var failNext = 1
        var gate = true
        var slowStarted = false
        let q = RemoteSendQueue<String>(resolve: { to in
            switch to {
            case .all: return "*"
            case .participant(let id): return known.contains(id) ? id : nil
            }
        }, retryDelays: [0], send: { env, to, _ in
            if String(data: env.payload, encoding: .utf8) == "slow" {
                slowStarted = true
                while gate { await Task.yield() }
            }
            if String(data: env.payload, encoding: .utf8) == "flaky", failNext > 0 {
                failNext -= 1
                throw URLError(.timedOut)
            }
            delivered.append("\(to):" + (String(data: env.payload, encoding: .utf8) ?? ""))
        })
        func env(_ s: String) -> RemoteEnvelope { RemoteEnvelope(v: 1, kind: "t", payload: Data(s.utf8)) }
        q.enqueue(env("slow"), to: .all, reliable: true)
        q.enqueue(env("second"), to: .all, reliable: true)
        q.enqueue(env("toJoiner"), to: .participant("J"), reliable: true)
        q.enqueue(env("flaky"), to: .participant("P"), reliable: true)
        await RemoteTestSupport.waitUntil { slowStarted }
        XCTAssertTrue(delivered.isEmpty, "nothing overtakes the suspended first send")
        gate = false
        await RemoteTestSupport.waitUntil { delivered.count == 3 }
        XCTAssertEqual(delivered, ["*:slow", "*:second", "P:flaky"], "order kept; the flaky send retried")
        XCTAssertEqual(q.failureCount, 1)
        XCTAssertEqual(q.buffered["J"]?.count, 1)
        known.insert("J")
        q.participantsChanged()
        await RemoteTestSupport.waitUntil { delivered.count == 4 }
        XCTAssertEqual(delivered.last, "J:toJoiner")
        q.finish()
    }

    // MARK: - Re-review fixes

    /// #1 (HIG) — a speaker whose own SYSTEM paused it (a call / Siri that didn't resume,
    /// headphones unplugged) is never resumed by the session out of the phone speaker: it
    /// follows the session silently (moves load paused), says so, and comes back only on the
    /// listener's ▶ / Rejoin. Nothing is sent — the session never stopped.
    func testSystemPausedSpeakerHoldsSilentUntilTheListenerRejoins() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying }
        advance(2_500)
        b.target.simulateSystemPause()
        for _ in 0..<6 { advance(500); b.controller.tick() }
        XCTAssertFalse(b.target.isPlaying, "the session never resumes a system pause")
        XCTAssertTrue(b.controller.pausedHere)
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "a system pause is local — nobody else stops")
        XCTAssertTrue(a.controller.model.isPlaying)

        // The session moves on: the held speaker follows SILENTLY.
        a.controller.send(.skipNext)
        await RemoteTestSupport.waitUntil { b.currentId == "s2" }
        for _ in 0..<4 { advance(500); b.controller.tick() }
        XCTAssertFalse(b.target.isPlaying, "a move while held loads paused")
        XCTAssertTrue(b.controller.pausedHere)

        // Rejoin: back in at the session's position.
        b.controller.rejoinHere()
        XCTAssertTrue(b.target.isPlaying)
        XCTAssertFalse(b.controller.pausedHere)
        XCTAssertLessThanOrEqual(abs(b.target.positionMs - a.controller.model.position(at: clock.t)),
                                 RemoteSessionController.driftThresholdMs)

        // The listener's own ▶ (Now Playing / lock screen) after another system pause works too.
        b.target.simulateSystemPause()
        advance(500); b.controller.tick()
        XCTAssertTrue(b.controller.pausedHere)
        b.target.userSetPlaying(true)
        advance(500); b.controller.tick()
        XCTAssertTrue(b.target.isPlaying)
        XCTAssertFalse(b.controller.pausedHere)
        await barrier(b, a)
        XCTAssertEqual(commandsSent(b), 0, "resuming into a playing session sends nothing")
    }

    /// #9 — a share sheet swiped away withdraws the pending start (else the next PEER session
    /// would be hosted by us); a sent invite keeps it for its session.
    func testShareInviteDismissWithdrawsThePendingStart() {
        let c = RemoteSessionController(target: nil, resolver: Self.resolver(), deviceName: "Me", platform: "t")
        c.pendingStartMode = .backseat
        c.shareInviteEnded(succeeded: true)
        XCTAssertEqual(c.pendingStartMode, .backseat, "the invite went out — its session is on the way")
        c.shareInviteEnded(succeeded: false)
        XCTAssertNil(c.pendingStartMode, "swiped away / cancelled → no pending start")
    }

    /// #10 — a state request that gets no answer is re-sent with backoff (2, 4, 8… s), never
    /// just once per revision.
    func testUnansweredStateRequestIsRetriedWithBackoff() async {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isRunning }
        hub.drop = { env, from, _ in from == "B" && env.kind == RemoteMessageKind.stateRequest.rawValue }
        let rev = a.controller.model.revision + 3
        func beat() {
            let hb = RemoteHeartbeat(revision: rev, hostId: "A", currentRid: "r-s1", positionMs: 0,
                                     isPlaying: true, anchorSharedTime: clock.t, sessionActive: true)
            b.link.inject(try! RemoteEnvelope.make(.heartbeat, hb), from: "A")
        }
        let requests = { b.link.sent.filter { $0.0.kind == RemoteMessageKind.stateRequest.rawValue }.count }
        var times: [Double] = []
        let t0 = clock.t
        for _ in 0..<16 {
            let n = requests()
            beat()
            await barrier(a, b)
            if requests() > n { times.append(clock.t - t0) }
            advance(1_000)
        }
        XCTAssertEqual(times, [0, 2_000, 6_000, 14_000], "re-asked after 2, 4, 8 s")
    }

    /// #4 — the send queue: an unreliable send is never stuck behind a reliable retry; queued
    /// states coalesce (latest wins); the reliable lane is bounded.
    func testSendQueueLanesCoalesceAndBound() async {
        var delivered: [String] = []
        var gate = true
        var slowStarted = false
        let q = RemoteSendQueue<String>(resolve: { _ in "*" }, retryDelays: [0], send: { env, _, _ in
            let body = String(data: env.payload, encoding: .utf8) ?? ""
            if body == "slow" {
                slowStarted = true
                while gate { await Task.yield() }
            }
            delivered.append("\(env.kind):\(body)")
        })
        func env(_ kind: String, _ s: String) -> RemoteEnvelope { RemoteEnvelope(v: 1, kind: kind, payload: Data(s.utf8)) }
        q.enqueue(env("command", "slow"), to: .all, reliable: true)
        await RemoteTestSupport.waitUntil { slowStarted }
        q.enqueue(env("ping", "p1"), to: .all, reliable: false)
        await RemoteTestSupport.waitUntil { delivered == ["ping:p1"] }        // not behind the stuck send
        for i in 1...5 { q.enqueue(env("state", "s\(i)"), to: .all, reliable: true) }
        q.enqueue(env("command", "c1"), to: .all, reliable: true)
        XCTAssertEqual(q.pendingReliable, 2, "five queued states coalesced into the latest")
        for i in 0..<(RemoteSendQueue<String>.reliableCap + 10) { q.enqueue(env("command", "x\(i)"), to: .all, reliable: true) }
        XCTAssertEqual(q.pendingReliable, RemoteSendQueue<String>.reliableCap, "bounded")
        XCTAssertGreaterThan(q.droppedCount, 0)
        gate = false
        await RemoteTestSupport.waitUntil { q.pendingReliable == 0 && delivered.count >= 2 + RemoteSendQueue<String>.reliableCap }
        XCTAssertEqual(delivered[1], "command:slow")
        XCTAssertEqual(delivered.filter { $0.hasPrefix("state:") }.count, 0, "the coalesced state was shed at the cap first")
        q.finish()
    }

    /// #13 — a buffered participant that LEAVES before it became addressable takes its buffer
    /// with it.
    func testSendQueueDropsADepartedParticipantsBuffer() async {
        var known: Set<String> = []
        var delivered: [String] = []
        let q = RemoteSendQueue<String>(resolve: { to in
            if case .participant(let id) = to { return known.contains(id) ? id : nil }
            return "*"
        }, retryDelays: [], send: { env, to, _ in delivered.append("\(to):\(String(data: env.payload, encoding: .utf8) ?? "")") })
        q.enqueue(RemoteEnvelope(v: 1, kind: "t", payload: Data("hi".utf8)), to: .participant("J"), reliable: true)
        q.enqueue(RemoteEnvelope(v: 1, kind: "t", payload: Data("yo".utf8)), to: .participant("K"), reliable: true)
        await RemoteTestSupport.waitUntil { q.buffered["J"]?.count == 1 && q.buffered["K"]?.count == 1 }
        q.participantsChanged(departed: ["J"])
        XCTAssertNil(q.buffered["J"], "departed → dropped")
        known.insert("K")
        q.participantsChanged()
        await RemoteTestSupport.waitUntil { delivered == ["K:yo"] }
        XCTAssertTrue(q.buffered.isEmpty)
        q.finish()
    }

    /// #11 — the catalog index is built OFF the main actor and swapped in: a revision bump
    /// keeps the previous tables answering (no synchronous re-scan), the new ones land after.
    func testCatalogIndexBuildsOffMainAndServesTheOldTablesMeanwhile() async {
        func song(_ id: String, _ name: String) -> IndexSong {
            IndexSong(id: id, albumId: nil, artist: "Aria", name: name, trackNumber: nil, year: nil,
                      sentimentKeywords: nil, explicit: nil, bpm: nil, key: nil, camelot: nil,
                      length: 200_000, fileType: nil, lyricsStatus: nil, appleMusicId: "am-\(id)")
        }
        var songs = [song("s1", "One")]
        var rev = 1
        let index = RemoteCatalogIndex(songs: { songs }, revision: { rev },
                                       songById: { id in songs.first { $0.id == id } })
        index.prepare()
        await index.awaitBuild()
        XCTAssertEqual(index.byTitleArtist()[RemoteCatalogIndex.key("One", "Aria")], "s1")
        XCTAssertEqual(index.byAppleMusicId()["am-s1"], "s1")
        XCTAssertEqual(index.syncBuilds, 0, "prepared in the background")

        songs.append(song("s2", "Two"))
        rev = 2
        XCTAssertNil(index.byTitleArtist()[RemoteCatalogIndex.key("Two", "Aria")], "old tables answer meanwhile")
        XCTAssertEqual(index.byTitleArtist()[RemoteCatalogIndex.key("One", "Aria")], "s1")
        await index.awaitBuild()
        XCTAssertEqual(index.byTitleArtist()[RemoteCatalogIndex.key("Two", "Aria")], "s2")
        XCTAssertEqual(index.syncBuilds, 0, "never a synchronous re-scan for a revision bump")

        // A first lookup that beat any background build still answers (built once, here).
        let cold = RemoteCatalogIndex(songs: { songs }, revision: { rev }, songById: { _ in nil })
        XCTAssertEqual(cold.byAppleMusicId()["am-s2"], "s2")
        XCTAssertEqual(cold.syncBuilds, 1)
    }

    /// #7 / #8 — the SetlistPlayer seams: a Remote hold over a still-loaded item reports itself
    /// (the lock-screen ▶ then resumes the HELD row, not that stale item); a cascade halt never
    /// leaves a cancelled start "in flight"; an in-app row toggle on a controller is forwarded.
    func testSetlistPlayerRemoteHoldFlagAndHaltClearsTheQueuedStart() {
        setenv("PDJ_HOLD_PLAYBACK", "1", 1)
        defer { unsetenv("PDJ_HOLD_PLAYBACK") }
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: .ephemeral))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-rsrr-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let burns = BurnStore(rips: rips, fileURL: url)
        let player = PlayerEngine()
        let coord = PlaybackCoordinator(ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
                                        appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        let seq = SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coord)
        let items = ["s1", "s2", "s3"].map(Self.item)

        seq.play(items)
        XCTAssertTrue(seq.isStartInFlight)
        seq.haltCascade()
        XCTAssertFalse(seq.isStartInFlight, "the halted (cancelled) start is not in flight")

        XCTAssertEqual(player.ownerHoldsOverLoadedItem?(), false)
        seq.applyingRemote { seq.play(items, startIndex: 1, startPaused: true) }
        XCTAssertEqual(player.ownerHoldsOverLoadedItem?(), true, "a Remote hold over whatever the engine holds")
        seq.stop()
        seq.restore(from: PlaybackSessionStore.Snapshot(
            sessionId: "pses_rr", source: .init(kind: "setlist", id: "set_rr", name: "RR"),
            queue: ["s1"].map { .init(songId: $0, title: $0, artist: "A", lengthMs: 200_000, repeatCount: nil) },
            index: 0, positionMs: 0, isPlaying: true, updatedAt: 0))
        XCTAssertTrue(seq.isHeldForResume)
        XCTAssertEqual(player.ownerHoldsOverLoadedItem?(), false, "a launch restore's hold is not a Remote hold")

        var forwarded: [SetlistPlayer.RemoteRedirect] = []
        seq.remoteControllerGate = { forwarded.append($0); return true }
        XCTAssertTrue(player.routeInAppToggle(), "a row's ▶/⏸ on a controller goes to the session")
        XCTAssertEqual(forwarded, [.playPause])
        seq.remoteControllerGate = nil
        XCTAssertFalse(player.routeInAppToggle(), "…and is the caller's to handle otherwise")
        seq.stop()
    }

    // MARK: - Showcase seed

    func testShowcaseSeedIsABackseatControllerWithAFakeCar() async {
        setenv("PDJ_SEED_REMOTE", "showcase", 1)
        defer { unsetenv("PDJ_SEED_REMOTE") }
        let c = RemoteSessionController(target: nil, resolver: Self.resolver(), deviceName: "Me", platform: "t")
        c.seedShowcaseIfRequested()
        XCTAssertTrue(c.isHost)
        XCTAssertEqual(c.mode, .backseat)
        XCTAssertEqual(c.localRole, .controller)
        XCTAssertEqual(c.state?.currentRow?.title, "Golden Hour")
        await RemoteTestSupport.waitUntil { c.peers.contains { $0.name == "Car" && $0.role == .speaker } }
        c.leave()
    }

    // MARK: - Held return: presses, queue edits, flags

    /// Starts on this device: `play`, `jump` and a resume of the set (`setPlaying(true)`).
    private func starts(_ d: Device) -> Int {
        d.target.log.filter { $0.hasPrefix("play") || $0.hasPrefix("jump") || $0 == "resume" }.count
    }

    /// B is on the session's first row, playing, with one single started over it (and one look during it).
    private func deviceInASingle() async -> (a: Device, b: Device) {
        let a = device("A"), b = device("B")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        attachGuest(b)
        await RemoteTestSupport.waitUntil { b.target.isPlaying && b.currentId == "s1" }
        b.controller.tick()
        b.target.singleStarts(atMs: 0, playing: true)
        b.controller.tick()
        return (a, b)
    }

    /// Next during a single: nothing starts until the one reconcile, that reconcile starts exactly one row, and nothing is sent.
    func testNextDuringASingleStartsNothingUntilTheReconcileAndSendsNothing() async {
        let (a, b) = await deviceInASingle()
        let before = starts(b)
        b.target.singleEnds()                       // Next's exit: the held landing loads nothing
        XCTAssertEqual(starts(b), before, "nothing starts before the reconcile")
        b.controller.tick()                         // the one reconcile
        XCTAssertEqual(starts(b), before + 1, "exactly one start after the reconcile")
        b.controller.tick()
        b.controller.tick()
        XCTAssertEqual(starts(b), before + 1, "later ticks start nothing more")
        XCTAssertEqual(commandsSent(b), 0, "a Next during a single sends nothing")
        await barrier(b, a)
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s1")
    }

    /// A queue add during a single is sent once and is still there after the return.
    func testAnAddDuringASingleIsSentOnceAndSurvivesTheReturn() async {
        let (a, b) = await deviceInASingle()
        b.target.userAppend([Self.item("s4")])
        b.controller.tick()                         // queue-only look during the single
        b.target.singleEnds()
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the add is sent once")
        XCTAssertTrue(b.target.queue.contains { $0.id == "s4" }, "the add survives the return")
        await barrier(b, a)
        XCTAssertTrue(a.controller.model.rows.contains { $0.songId == "s4" }, "the session has the add")
    }

    /// A queue remove during a single is sent once and stays removed after the return.
    func testARemoveDuringASingleIsSentOnceAndSurvivesTheReturn() async {
        let (a, b) = await deviceInASingle()
        b.target.userRemoveUpcoming(at: 0)          // drops s2
        b.controller.tick()
        b.target.singleEnds()
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the remove is sent once")
        XCTAssertFalse(b.target.queue.contains { $0.id == "s2" }, "the remove survives the return")
        await barrier(b, a)
        XCTAssertFalse(a.controller.model.rows.contains { $0.songId == "s2" }, "the session has the remove")
    }

    /// A reorder during a single is sent once and holds after the return.
    func testAReorderDuringASingleIsSentOnceAndSurvivesTheReturn() async {
        let (a, b) = await deviceInASingle()
        b.target.userMoveUpcoming(from: 0, to: 1)   // s2 moves after s3
        b.controller.tick()
        b.target.singleEnds()
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the reorder is sent once")
        XCTAssertEqual(b.target.queue.map(\.id), ["s1", "s3", "s2"], "the reorder survives the return")
        await barrier(b, a)
        XCTAssertEqual(a.controller.model.rows.map(\.songId), ["s1", "s3", "s2"])
    }

    /// A pause made after the single's end and before the rejoin reaches the session once and is not reverted.
    func testAPauseInTheReturnWindowReachesTheSessionOnce() async {
        let (a, b) = await deviceInASingle()
        b.target.singleEnds()                       // the held landing, before any look
        b.target.userSetPlaying(false)              // the listener's pause in the window
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the pause is sent once")
        await barrier(b, a)
        XCTAssertFalse(a.controller.model.isPlaying, "the session is paused by the listener's pause")
    }

    /// A Next in the return window (the row after) reaches the session once.
    func testANextInTheReturnWindowReachesTheSessionOnce() async {
        let (a, b) = await deviceInASingle()
        b.target.singleEnds()
        b.target.userSkipNext()                     // the listener's Next in the window
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the Next is sent once")
        await barrier(b, a)
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s2")
    }

    /// A row tap in the return window reaches the session once.
    func testARowTapInTheReturnWindowReachesTheSessionOnce() async {
        let (a, b) = await deviceInASingle()
        b.target.singleEnds()
        b.target.userJumpToUpcoming(uid: b.target.queue[2].uid)   // tap on s3
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the row tap is sent once")
        await barrier(b, a)
        XCTAssertEqual(a.controller.model.currentRow?.songId, "s3")
    }

    /// A Stop sends nothing: the wire has no stop command. An internal stop sends nothing either.
    func testAStopSendsNothingToTheSession() async {
        let (_, b) = await deviceInASingle()
        b.target.userStop()
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 0, "a listener Stop is not sent (no stop command on the wire)")
    }

    /// Only a speaker in a session holds its single: a host that is a speaker holds, a Backseat host (controller) does not.
    func testOnlyASpeakerHoldsItsSingleOnReturn() async {
        let a = device("A")
        attachHost(a, seed: seed(["s1", "s2"]))
        a.controller.tick()
        XCTAssertTrue(a.target.singleReturnsHeld, "a speaker host plays the session's audio")
        let backseat = device("H")
        backseat.controller.attach(backseat.link, mode: .backseat, asHost: true, seed: seed(["s1"]), autoTick: false)
        backseat.controller.tick()
        XCTAssertFalse(backseat.target.singleReturnsHeld, "a Backseat host is a controller and makes no sound")
    }

    /// Leaving clears the flag; a single after it returns as it does outside a session.
    func testLeavingClearsTheReturnFlag() async {
        let (_, b) = await deviceInASingle()
        b.controller.leave()
        XCTAssertFalse(b.target.singleReturnsHeld)
        assertSingleReturnsAsToday(b)
    }

    /// The host ending the session (the same path as a lost connection or a removed participant) clears the flag.
    func testTheSessionEndingClearsTheReturnFlag() async {
        let (_, b) = await deviceInASingle()
        hub.end()
        await RemoteTestSupport.waitUntil { !b.controller.isActive }
        XCTAssertFalse(b.target.singleReturnsHeld)
        assertSingleReturnsAsToday(b)
    }

    /// Becoming a controller clears the flag at the role change, before any tick.
    func testBecomingAControllerClearsTheReturnFlag() async {
        let (_, b) = await deviceInASingle()
        b.controller.setLocalRole(.controller)
        XCTAssertFalse(b.target.singleReturnsHeld)
    }

    /// A single outside a session: it ends non-held, and the set goes back to the state it had before the single.
    private func assertSingleReturnsAsToday(_ d: Device) {
        let was = d.target.isPlaying
        d.target.singleStarts(atMs: 0, playing: true)
        d.target.singleEnds()
        XCTAssertFalse(d.target.singleReturnsHeld)
        XCTAssertEqual(d.target.isPlaying, was, "a single outside a session returns the set's state as it was")
    }

    // MARK: - The landing is the baseline (no tick between the single's changes and the press)

    /// A pause made during the single, then Next, with no look between: the pause belongs to the single. Nothing is sent.
    func testPauseThenNextWithNoTickSendsNothing() async {
        let (_, b) = await deviceInASingle()
        b.target.userSetPlaying(false)      // the private song is paused
        b.target.singleEnds()               // Next ends the single: the held landing
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 0, "a pause made during the single is not sent, and the landing takes it as the baseline")
    }

    /// Next (the held landing), then a pause, with no look between: exactly one pause is sent.
    func testNextThenPauseWithNoTickSendsExactlyOnePause() async {
        let (a, b) = await deviceInASingle()
        b.target.singleEnds()               // Next ends the single: the held landing is the baseline
        b.target.userSetPlaying(false)      // the listener's pause after the landing
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the pause after the landing is sent once")
        await barrier(b, a)
        XCTAssertFalse(a.controller.model.isPlaying, "the session pauses")
    }

    /// Next in the return window: one command, and the shared queue keeps every row (none is removed).
    func testNextInTheReturnWindowSendsOneCommandAndKeepsTheSharedQueue() async {
        let (a, b) = await deviceInASingle()
        b.target.singleEnds()
        b.target.userSkipNext()             // the listener's Next after the landing
        b.controller.tick(); b.controller.tick()
        XCTAssertEqual(commandsSent(b), 1, "the Next is sent once")
        XCTAssertEqual(b.target.queue.map(\.id), ["s1", "s2", "s3"], "this device keeps its queue")
        await barrier(b, a)
        XCTAssertEqual(a.controller.model.rows.map(\.songId), ["s1", "s2", "s3"], "the shared queue keeps its rows")
    }

    /// A natural end, a failed single and a Next each send nothing: the held landing is silent and absorbed.
    /// (The double has one held exit for all three; SingleRules covers the outcome of each exit.)
    func testNaturalEndFailedSingleAndNextEachSendNothing() async {
        let a = device("A")
        attachHost(a, seed: seed(["s1", "s2", "s3"]))
        for id in ["B", "C", "D"] {
            let g = device(id)
            attachGuest(g)
            await RemoteTestSupport.waitUntil { g.target.isPlaying && g.currentId == "s1" }
            g.controller.tick()
            g.target.singleStarts(atMs: 0, playing: true)
            g.controller.tick()
            g.target.singleEnds()           // natural end, failure and Next all land the same way
            g.controller.tick(); g.controller.tick()
            XCTAssertEqual(commandsSent(g), 0, "\(id): a single's landing sends nothing")
        }
    }

    /// A participant's add is not stripped while the host's answer is pending: the in-flight hold covers it.
    func testAParticipantsAddDuringASingleSurvivesWhileTheHostAnswerIsPending() async {
        let (_, b) = await deviceInASingle()
        b.target.userAppend([Self.item("s4")])
        b.controller.tick()                 // queue-only look during the single: sent
        b.target.singleEnds()
        b.controller.tick(); b.controller.tick()   // the host's answer has not arrived yet (no await)
        XCTAssertTrue(b.target.queue.contains { $0.id == "s4" }, "the add is not stripped while the answer is pending")
        XCTAssertEqual(commandsSent(b), 1, "sent once")
    }
}
