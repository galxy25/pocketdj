import XCTest
@testable import PocketDJ

/// The clean-only lock on the host and the follower: no-clean-cut rows never store the explicit base, a
/// follower's matched copy keeps the clean requirement, one Backseat command per play or playNow, and an
/// ordinary "prefer clean" row is not a lock at all.
@MainActor
final class CleanOnlyLockTests: XCTestCase {
    private func song(_ json: String) -> IndexSong {
        try! JSONDecoder().decode(IndexSong.self, from: Data(json.utf8))
    }

    private func plainItem(_ id: String) -> SetlistPlayer.Item {
        SetlistPlayer.Item(id: id, title: "T", artist: "A")
    }

    private func makeSequencer() -> SetlistPlayer {
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!,
                             session: URLSession(configuration: .ephemeral))
        let player = PlayerEngine()
        let burnsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-cleanlock-burns-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: burnsURL) }
        let burns = BurnStore(rips: rips, fileURL: burnsURL)
        let coordinator = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: rips, player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        return SetlistPlayer(player: player, rips: rips, burns: burns, coordinator: coordinator)
    }

    // MARK: Host: a clean-only row with no clean cut never stores the explicit base

    func testCleanOnlyExplicitWithoutCleanCutFreezesToCleanAndStoresNoBase() {
        let explicitOnly = song(#"{"id":"sng_x","artist":"A","name":"N","explicit":true,"appleMusicId":"E"}"#)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_x")], cleanOnly: true,
                                                  songsById: ["sng_x": explicitOnly], preferExplicitRaw: true)
        XCTAssertEqual(out[0].variant, .clean)
        XCTAssertNil(out[0].editionCatalogId)
        XCTAssertTrue(out[0].editionLocked)
        let decision = out[0].editionDecision
        XCTAssertFalse(decision.allowsStoredFallback)
        // Only the clean key is looked up: the explicit base id "sng_x" is never a candidate.
        XCTAssertEqual(EditionPolicy.storageIds(base: "sng_x", edition: decision.edition,
                                                allowFallback: decision.allowsStoredFallback), ["sng_x_clean"])
    }

    func testCleanOnlyCleanBaseKeepsItsOwnFile() {
        let cleanBase = song(#"{"id":"sng_y","artist":"A","name":"N","explicit":false,"appleMusicId":"C"}"#)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_y")], cleanOnly: true,
                                                  songsById: ["sng_y": cleanBase], preferExplicitRaw: true)
        XCTAssertNil(out[0].variant)
        XCTAssertTrue(out[0].editionLocked)
        XCTAssertEqual(EditionPolicy.storageIds(base: "sng_y", edition: out[0].editionDecision.edition,
                                                allowFallback: out[0].editionDecision.allowsStoredFallback),
                       ["sng_y"])
    }

    // MARK: Ordinary "prefer clean" is not a lock

    func testOrdinaryPreferCleanRowIsNotALockAndKeepsEveryLane() {
        let explicitWithClean = song(#"{"id":"sng_z","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_z")], cleanOnly: false,
                                                  songsById: ["sng_z": explicitWithClean], preferExplicitRaw: false)
        XCTAssertEqual(out[0].variant, .clean)
        XCTAssertNotEqual(out[0].editionLocked, true)
        XCTAssertFalse(SetlistPlayer.isCleanOnlyLock(out[0]))
        XCTAssertEqual(out[0].editionDecision.reason, .globalPreference)
        XCTAssertTrue(out[0].editionDecision.allowsStoredFallback)
        typealias L = PlaybackCoordinator.PlaybackLane
        XCTAssertEqual(PlaybackCoordinator.permittedLanes(locked: out[0].editionLocked == true,
                                                          explicitBase: false, hasVariant: true,
                                                          youTubeOnlyMode: false),
                       [L.appleMusic, L.rip, L.youTube])
    }

    // MARK: Follower: a matched copy keeps the leader's clean requirement

    func testFollowerMatchedCopyOfCleanFrozenRowKeepsCleanRequirement() {
        let copy = plainItem("sng_other")
        let kept = RemoteSongResolver.lockMatchedCopy(copy, leaderLocked: true, leaderVariant: "clean")
        XCTAssertEqual(kept.variant, .clean)
        XCTAssertTrue(kept.editionLocked)
        XCTAssertFalse(kept.editionDecision.allowsStoredFallback)
        XCTAssertEqual(EditionPolicy.storageIds(base: "sng_other", edition: kept.editionDecision.edition,
                                                allowFallback: kept.editionDecision.allowsStoredFallback),
                       ["sng_other_clean"])

        let plainLock = RemoteSongResolver.lockMatchedCopy(copy, leaderLocked: true, leaderVariant: nil)
        XCTAssertNil(plainLock.variant)
        XCTAssertTrue(plainLock.editionLocked)

        let ordinary = RemoteSongResolver.lockMatchedCopy(copy, leaderLocked: nil, leaderVariant: "clean")
        XCTAssertNil(ordinary.variant)
        XCTAssertNotEqual(ordinary.editionLocked, true)
    }

    // MARK: Backseat: one command per play and per playNow

    func testControllerSendsOneCommandForCleanOnlyPlay() {
        let seq = makeSequencer()
        var commands = 0
        var received: [SetlistPlayer.Item] = []
        seq.cleanOnlyOrigin = { _ in true }
        seq.remoteControllerGate = { request in
            commands += 1
            if case .play(let items, _) = request { received = items }
            return true
        }
        seq.play([plainItem("sng_a")], sourceSetlistId: "set_1")
        XCTAssertEqual(commands, 1)
        XCTAssertEqual(received.first?.editionLocked, true, "the lock must travel on the wire")
    }

    func testControllerSendsOneCommandForPlayNow() {
        let seq = makeSequencer()
        var playNowCommands = 0
        seq.cleanOnlyOrigin = { _ in true }
        seq.remoteControllerGate = { request in
            // The first play runs here (not a controller play), so the player is running for playNow.
            if case .play = request { return false }
            playNowCommands += 1
            return true
        }
        seq.play([plainItem("sng_a")], sourceSetlistId: "set_1")
        seq.playNow(plainItem("sng_b"))
        XCTAssertEqual(playNowCommands, 1)
    }
}
