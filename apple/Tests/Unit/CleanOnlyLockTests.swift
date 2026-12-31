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

    // MARK: Equal-id explicit songs (clean id == primary id) keep their clean decision

    private let equalIdJSON = #"{"id":"sng_e","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"E"}"#

    func testEqualIdCleanOnlyDecisionKeepsCleanAndNeverStoresTheBase() {
        let s = song(equalIdJSON)
        let d = EditionPolicy.decide(song: s, collectionCleanOnly: true, preferExplicitRaw: nil)
        XCTAssertEqual(d.edition, .clean)
        XCTAssertEqual(d.catalogId, "E")
        XCTAssertEqual(EditionPolicy.storageIds(base: "sng_e", edition: d.edition,
                                                allowFallback: d.allowsStoredFallback), ["sng_e_clean"])
        // The stored explicit base is never a candidate, even when it is the only file on disk.
        XCTAssertNil(EditionPolicy.resolveStored(base: "sng_e", decision: d, isStored: { $0 == "sng_e" }))
    }

    func testEqualIdSongOutsideCleanOnlyPlaysItsBaseAsToday() {
        let s = song(equalIdJSON)
        XCTAssertEqual(EditionPolicy.decide(song: s, collectionCleanOnly: false, preferExplicitRaw: false),
                       .unchanged)
        XCTAssertEqual(EditionPolicy.decide(song: s, collectionCleanOnly: false, preferExplicitRaw: nil),
                       .unchanged)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_e")], cleanOnly: false,
                                                  songsById: ["sng_e": s], preferExplicitRaw: false)
        XCTAssertNil(out[0].variant)
        XCTAssertNotEqual(out[0].editionLocked, true)
        XCTAssertEqual(EditionPolicy.storageIds(base: "sng_e", edition: nil, allowFallback: true), ["sng_e"])
    }

    func testEqualIdSongInCleanOnlyListNeverPlaysTheBaseFileOnAnyPath() {
        let s = song(equalIdJSON)
        let songsById = ["sng_e": s]
        // The list keeps the song (not dropped) and ripIds names the clean key.
        let resolved = CleanOnly.resolve(ids: ["sng_e"], songsById: songsById)
        XCTAssertEqual(resolved.ids, ["sng_e"])
        XCTAssertEqual(resolved.variants["sng_e"], .clean)
        XCTAssertFalse(CleanOnly.isSkipped(s))
        XCTAssertEqual(CleanOnly.ripIds(ids: ["sng_e"], songsById: songsById), ["sng_e_clean"])

        // Row tap and play-all: the clean-only stamp.
        let played = SetlistPlayer.stampEditionsPure([plainItem("sng_e")], cleanOnly: true,
                                                     songsById: songsById, preferExplicitRaw: true)
        XCTAssertEqual(played[0].variant, .clean)
        XCTAssertEqual(played[0].editionCatalogId, "E")
        XCTAssertTrue(played[0].editionLocked == true)
        XCTAssertNil(EditionPolicy.resolveStored(base: "sng_e", decision: played[0].editionDecision,
                                                 isStored: { $0 == "sng_e" }))

        // Listener add: the same stamp through the listener path.
        let added = SetlistPlayer.lockListenerRows([plainItem("sng_e")], songsById: songsById,
                                                   preferExplicitRaw: nil)
        XCTAssertEqual(added[0].variant, .clean)
        XCTAssertNil(EditionPolicy.resolveStored(base: "sng_e", decision: added[0].editionDecision,
                                                 isStored: { $0 == "sng_e" }))
    }

    func testLockedExplicitEqualIdSongStreamsOnlyItsCleanId() {
        let s = song(equalIdJSON)
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: s).map(\.id), ["E"])
    }

    // MARK: A prefer-clean row is not a lock

    func testRestampedPreferCleanRowIsNotLockedAndKeepsYouTube() {
        let explicitWithClean = song(#"{"id":"sng_z","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        var preferRow = plainItem("sng_z")
        preferRow.variant = .clean
        preferRow.editionCatalogId = "C"
        let out = SetlistPlayer.stampEditionsPure([preferRow], cleanOnly: false,
                                                  songsById: ["sng_z": explicitWithClean], preferExplicitRaw: false)
        XCTAssertNotEqual(out[0].editionLocked, true)
        XCTAssertFalse(SetlistPlayer.isCleanOnlyLock(out[0]))
        XCTAssertEqual(out[0].editionDecision.reason, .globalPreference)
        typealias L = PlaybackCoordinator.PlaybackLane
        XCTAssertTrue(PlaybackCoordinator.permittedLanes(locked: out[0].editionLocked == true,
                                                         explicitBase: false, hasVariant: true,
                                                         youTubeOnlyMode: false).contains(L.youTube))
    }

    // MARK: Backseat: an ordinary set goes to the wire unchanged

    func testControllerOrdinarySetIsSentUnchanged() {
        let seq = makeSequencer()
        var received: [SetlistPlayer.Item] = []
        seq.cleanOnlyOrigin = { _ in false }
        seq.remoteControllerGate = { request in
            if case .play(let items, _) = request { received = items }
            return true
        }
        var row = plainItem("sng_c")
        row.variant = .clean
        row.editionCatalogId = "C"
        seq.play([row], sourceSetlistId: "set_plain")
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.first?.uid, row.uid)
        XCTAssertEqual(received.first?.variant, .clean)
        XCTAssertEqual(received.first?.editionCatalogId, "C")
        XCTAssertNotEqual(received.first?.editionLocked, true)
    }

    // MARK: Rows built from a stored take or CleanOnly.resolve are locked, so no source id is needed

    func testStoredCleanRowWithNoSourceNeverPlaysTheBase() {
        // What SetlistDetailView / IntentServices now build from a saved take's frozen variant.
        var built = plainItem("sng_t")
        built.variant = .clean
        built.editionLocked = true
        let explicitOnly = song(#"{"id":"sng_t","artist":"A","name":"N","explicit":true,"appleMusicId":"E"}"#)
        // No source id (cleanOnly false here): the lock alone keeps the restriction.
        let out = SetlistPlayer.stampEditionsPure([built], cleanOnly: false,
                                                  songsById: ["sng_t": explicitOnly], preferExplicitRaw: true)
        XCTAssertEqual(out[0].variant, .clean)
        XCTAssertTrue(out[0].editionLocked == true)
        XCTAssertFalse(out[0].editionDecision.allowsStoredFallback)
        XCTAssertNil(EditionPolicy.resolveStored(base: "sng_t", decision: out[0].editionDecision,
                                                 isStored: { $0 == "sng_t" }))
        // Even unstamped, the built row's own decision refuses the base.
        XCTAssertNil(EditionPolicy.resolveStored(base: "sng_t", decision: built.editionDecision,
                                                 isStored: { $0 == "sng_t" }))
    }

    func testPreferenceExplicitRowRestampedStaysUnlocked() {
        let both = song(#"{"id":"sng_p","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        var pref = plainItem("sng_p")
        pref.variant = .explicit
        pref.editionCatalogId = "E"
        let out = SetlistPlayer.stampEditionsPure([pref], cleanOnly: false,
                                                  songsById: ["sng_p": both], preferExplicitRaw: true)
        XCTAssertNotEqual(out[0].editionLocked, true)
        XCTAssertEqual(out[0].editionDecision.reason, .globalPreference)
        XCTAssertTrue(out[0].editionDecision.allowsStoredFallback)
    }

    func testLastResortMatchKeepsCleanLockAndFreeze() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.lastResort = { _ in SetlistPlayer.Item(id: "sng_last", title: "T", artist: "A") }
        let row = RemoteRow(rid: "r1", row: PlaybackSessionStore.Row(songId: "sng_wire", title: "T", artist: "A",
                                                                     lengthMs: nil, repeatCount: nil,
                                                                     variant: "clean", editionLocked: true,
                                                                     appleMusicId: nil))
        guard case .matched(let hit)? = resolver.resolve(row, allowFuzzy: false) else {
            return XCTFail("the last-resort copy must resolve as a match")
        }
        XCTAssertEqual(hit.variant, .clean)
        XCTAssertTrue(hit.editionLocked == true)
        XCTAssertFalse(hit.editionDecision.allowsStoredFallback)
    }

    // MARK: Follower: an Apple Music-only copy keeps a clean-only lock

    /// A follower with Apple Music available and no catalog hit. `variant` and `editionLocked` are the
    /// leader's row fields. The row's own songId is not in the local catalog.
    private func amOnlyResolution(variant: String?, editionLocked: Bool?) -> RemoteSongResolver.Resolution? {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        let row = RemoteRow(rid: "r-am", row: PlaybackSessionStore.Row(songId: "sng_wire", title: "T", artist: "A",
                                                                       lengthMs: nil, repeatCount: nil,
                                                                       variant: variant,
                                                                       editionLocked: editionLocked,
                                                                       appleMusicId: "AM1"))
        return resolver.resolve(row, allowFuzzy: false)
    }

    func testFollowerAppleMusicCopyOfLockedRowWithNoVariantKeepsTheLock() {
        guard case .appleMusic(let am)? = amOnlyResolution(variant: nil, editionLocked: true) else {
            return XCTFail("an Apple Music-only row must resolve to the Apple Music copy")
        }
        XCTAssertEqual(am.id, AppleMusicCatalog.namespacedSongID("AM1"))
        XCTAssertTrue(am.editionLocked, "a clean-only lock with no variant travels to the Apple Music copy")
        XCTAssertNil(am.variant)
    }

    /// A locked row the leader froze to `.clean`. The Apple Music copy keeps the lock; it carries no variant
    /// because its id is already the Apple Music store id, and the play-time stamp decides the edition.
    func testFollowerAppleMusicCopyOfLockedCleanRowKeepsTheLockWithoutAVariant() {
        guard case .appleMusic(let am)? = amOnlyResolution(variant: "clean", editionLocked: true) else {
            return XCTFail("an Apple Music-only row must resolve to the Apple Music copy")
        }
        XCTAssertTrue(am.editionLocked)
        XCTAssertNil(am.variant)
    }

    /// A row locked to `.explicit` is not a clean-only lock, so the Apple Music copy is not locked.
    func testFollowerAppleMusicCopyOfLockedExplicitRowIsNotLocked() {
        guard case .appleMusic(let am)? = amOnlyResolution(variant: "explicit", editionLocked: true) else {
            return XCTFail("an Apple Music-only row must resolve to the Apple Music copy")
        }
        XCTAssertNotEqual(am.editionLocked, true)
        XCTAssertNil(am.variant)
    }

    func testFollowerAppleMusicCopyOfUnlockedRowIsNotLocked() {
        guard case .appleMusic(let am)? = amOnlyResolution(variant: nil, editionLocked: false) else {
            return XCTFail("an Apple Music-only row must resolve to the Apple Music copy")
        }
        XCTAssertNotEqual(am.editionLocked, true)
        XCTAssertNil(am.variant)
    }

    // MARK: Leader: the store id a clean-only lock sends

    private func outbound(_ json: String?, variant: SongVariant? = nil, locked: Bool, id: String = "sng_x") -> String? {
        var item = plainItem(id)
        item.editionLocked = locked
        item.variant = variant
        return RemoteSongResolver.outboundStoreId(for: item, song: json.map { song($0) })
    }

    func testLeaderSendsTheCleanIdOfAnExplicitSongWithADifferentCleanId() {
        let json = #"{"id":"sng_x","artist":"A","name":"N","explicit":true,"appleMusicId":"E1","appleMusicIdClean":"C1"}"#
        XCTAssertEqual(outbound(json, locked: true), "C1", "the explicit store id must not travel with the lock")
        XCTAssertEqual(outbound(json, variant: .clean, locked: true), "C1")
    }

    func testLeaderSendsTheSharedIdWhenTheCleanIdEqualsThePrimary() {
        let json = #"{"id":"sng_x","artist":"A","name":"N","explicit":true,"appleMusicId":"E1","appleMusicIdClean":"E1"}"#
        XCTAssertEqual(outbound(json, locked: true), "E1", "an equal clean id is still the clean recording")
    }

    func testLeaderSendsNoIdWhenAnExplicitSongHasNoCleanId() {
        let json = #"{"id":"sng_x","artist":"A","name":"N","explicit":true,"appleMusicId":"E2"}"#
        XCTAssertNil(outbound(json, locked: true), "no clean id ⇒ no store id, never the explicit one")
    }

    func testLeaderSendsThePrimaryIdOfANonExplicitSong() {
        let json = #"{"id":"sng_x","artist":"A","name":"N","explicit":false,"appleMusicId":"C3"}"#
        XCTAssertEqual(outbound(json, locked: true), "C3")
    }

    func testLeaderSendsThePrimaryIdOfAnUnlockedExplicitSongAsBefore() {
        let json = #"{"id":"sng_x","artist":"A","name":"N","explicit":true,"appleMusicId":"E4","appleMusicIdClean":"C4"}"#
        XCTAssertEqual(outbound(json, locked: false), "E4", "an ordinary row is unchanged by this rule")
    }

    func testLeaderSendsNothingForALockedRowWhoseSongIsNotInTheCatalog() {
        XCTAssertNil(outbound(nil, locked: true, id: "am:12345"), "an am: row has no catalog song: as before")
    }

    // MARK: Follower: a clean-only lock with no store id never falls to an explicit store id

    func testLockedCleanRowWithNoStoreIdIsUnavailableNotExplicit() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        let row = RemoteRow(rid: "r-none", row: PlaybackSessionStore.Row(songId: "sng_wire", title: "T", artist: "A",
                                                                         lengthMs: nil, repeatCount: nil,
                                                                         variant: nil, editionLocked: true,
                                                                         appleMusicId: nil))
        XCTAssertEqual(resolver.resolve(row, allowFuzzy: false), RemoteSongResolver.Resolution.unavailable)
    }

    // MARK: Follower: a clean-only lock finds the follower's own clean cut

    private struct FollowerCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Follower", "counts": { "albums": 1, "songs": 1 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_e"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_e", "albumId": "alb_1", "artist": "Aria", "name": "Explicit Cut", "length": 201000,
                  "explicit": true, "appleMusicId": "E2", "appleMusicIdClean": "C2" }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private func cleanLockRow(store: String?, locked: Bool) -> RemoteRow {
        RemoteRow(rid: "r-clean", row: PlaybackSessionStore.Row(songId: "sng_leader", title: "T", artist: "A",
                                                                lengthMs: nil, repeatCount: nil, variant: nil,
                                                                editionLocked: locked ? true : nil,
                                                                appleMusicId: store))
    }

    /// (a) The leader sends its clean id C1; the follower owns the song under another id (primary E1, clean C1).
    func testLockedCleanRowResolvesToTheFollowersOwnCleanCut() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        let own = SetlistPlayer.Item(id: "sng_own", title: "T", artist: "A")
        resolver.catalogItemForCleanAppleMusicId = { $0 == "C1" ? own : nil }
        guard case .catalog(let hit)? = resolver.resolve(cleanLockRow(store: "C1", locked: true), allowFuzzy: false) else {
            return XCTFail("a locked row whose clean id the follower owns must resolve to its own song")
        }
        XCTAssertEqual(hit.id, "sng_own")
        XCTAssertEqual(hit.editionLocked, true, "the clean-only lock carries onto the follower's copy")
    }

    /// (b) An UNLOCKED row whose id is a song's clean id never uses the clean index (it would play that song's
    /// explicit base); it goes to the Apple Music step as before.
    func testUnlockedRowNeverUsesTheCleanIndex() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        var consulted = false
        resolver.catalogItemForCleanAppleMusicId = { _ in
            consulted = true
            return SetlistPlayer.Item(id: "sng_own", title: "T", artist: "A")
        }
        guard case .appleMusic? = resolver.resolve(cleanLockRow(store: "C1", locked: false), allowFuzzy: false) else {
            return XCTFail("an unlocked row with no primary hit goes to the Apple Music step")
        }
        XCTAssertFalse(consulted, "the clean index is consulted only for a clean-only lock")
    }

    /// (c) A primary match wins over a clean match on the same id.
    func testPrimaryMatchWinsOverCleanMatch() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        resolver.catalogItemForAppleMusicId = { $0 == "E1" ? SetlistPlayer.Item(id: "sng_primary", title: "T", artist: "A") : nil }
        resolver.catalogItemForCleanAppleMusicId = { $0 == "E1" ? SetlistPlayer.Item(id: "sng_clean", title: "T", artist: "A") : nil }
        guard case .catalog(let hit)? = resolver.resolve(cleanLockRow(store: "E1", locked: true), allowFuzzy: false) else {
            return XCTFail("the row must resolve to a catalog song")
        }
        XCTAssertEqual(hit.id, "sng_primary")
    }

    /// A song not marked explicit plays its PRIMARY id under a clean-only lock, so it is never found by its clean id.
    func testCleanIndexHoldsOnlyExplicitSongs() {
        let songs = [
            song(#"{"id":"sng_plain","artist":"A","name":"N","appleMusicId":"P1","appleMusicIdClean":"C1"}"#),
            song(#"{"id":"sng_not","artist":"A","name":"M","explicit":false,"appleMusicId":"P2","appleMusicIdClean":"C2"}"#),
            song(#"{"id":"sng_exp","artist":"A","name":"O","explicit":true,"appleMusicId":"P3","appleMusicIdClean":"C3"}"#),
        ]
        let tables = RemoteCatalogIndex.build(songs)
        XCTAssertEqual(tables.byAppleMusicCleanId, ["C3": "sng_exp"])
        XCTAssertEqual(tables.byAppleMusicId["P1"], "sng_plain", "the primary index is unchanged")
    }

    /// (d) The live wiring: a locked explicit song sends its CLEAN id, and the live resolver finds the song by it.
    /// `RemoteCatalogIndex` holds its app weakly, so the local `app` is kept alive to the end of the test.
    func testLiveResolverSendsAndFindsTheCleanIdOfALockedExplicitSong() async {
        let app = AppModel(loader: FollowerCatalog())
        await app.loadIfNeeded()
        let live = RemoteSongResolver.live(app: app)
        var locked = SetlistPlayer.Item(id: "sng_e", title: "Explicit Cut", artist: "Aria")
        locked.editionLocked = true
        XCTAssertEqual(live.appleMusicIdForItem(locked), "C2", "a clean-only lock sends the clean id, not E2")
        var unlocked = locked
        unlocked.editionLocked = false
        XCTAssertEqual(live.appleMusicIdForItem(unlocked), "E2", "an unlocked row sends its primary id as before")
        guard case .catalog(let hit)? = live.resolve(cleanLockRow(store: "C2", locked: true), allowFuzzy: false) else {
            return XCTFail("the live resolver must find the follower's song by its clean id")
        }
        XCTAssertEqual(hit.id, "sng_e")
        withExtendedLifetime(app) {}
    }
}
