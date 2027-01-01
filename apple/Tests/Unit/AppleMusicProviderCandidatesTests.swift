import XCTest
@testable import PocketDJ

/// The pure edition-selection statics on AppleMusicProvider: `streamCandidates` ordering
/// under the tri-state preference (nil = unset = primary only), and the tight
/// `editionMatches` filter the variant resolve + VariantResolver share. No MusicKit.
@MainActor
final class AppleMusicProviderCandidatesTests: XCTestCase {

    private func song(_ json: String) -> IndexSong {
        try! JSONDecoder().decode(IndexSong.self, from: Data(json.utf8))
    }

    // Explicit primary with a resolved clean sibling.
    private var explicitWithClean: IndexSong {
        song(#"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":true,"appleMusicId":"P","appleMusicIdClean":"C"}"#)
    }
    // Clean primary with a resolved explicit sibling.
    private var cleanWithExplicit: IndexSong {
        song(#"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":false,"appleMusicId":"P","appleMusicIdExplicit":"E"}"#)
    }

    private func ids(_ song: IndexSong, _ preference: Bool?) -> [String] {
        AppleMusicProvider.streamCandidates(for: song, preference: preference).map(\.id)
    }

    func testUnsetPreferenceNeverSubstitutes() {
        // The CRITICAL tri-state gate: nil preference ⇒ ONLY the primary, even when a
        // variant is resolved — the re-index must never flip existing streams by itself.
        XCTAssertEqual(ids(explicitWithClean, nil), ["P"])
        XCTAssertEqual(ids(cleanWithExplicit, nil), ["P"])
    }

    func testPreferCleanOrdersCleanVariantFirst() {
        XCTAssertEqual(ids(explicitWithClean, false), ["C", "P"])
        // Clean primary + prefer clean: the primary IS the preferred edition → just it.
        XCTAssertEqual(ids(cleanWithExplicit, false), ["P"])
    }

    func testPreferExplicitOrdersExplicitVariantFirst() {
        XCTAssertEqual(ids(cleanWithExplicit, true), ["E", "P"])
        // Explicit primary + prefer explicit: fallback resolves to the primary itself → just it.
        XCTAssertEqual(ids(explicitWithClean, true), ["P"])
    }

    func testMissingVariantFallsBackToPrimaryAlone() {
        let bare = song(#"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":true,"appleMusicId":"P"}"#)
        XCTAssertEqual(ids(bare, false), ["P"])
        // No primary at all but a variant present + preference set → the variant alone.
        let variantOnly = song(#"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":true,"appleMusicIdClean":"C"}"#)
        XCTAssertEqual(ids(variantOnly, false), ["C"])
        // …and with the preference unset, nothing (no primary to verify).
        XCTAssertEqual(ids(variantOnly, nil), [])
    }

    func testCandidateEditionClaims() {
        // The preference-derived variant id CLAIMS its edition (resolve must verify the
        // fetched row's isExplicit agrees); the primary carries NO claim (existence-only,
        // the pre-variant trust model). A mis-resolved / tampered appleMusicIdClean must
        // not stream unverified just because the catalog id exists.
        XCTAssertEqual(AppleMusicProvider.streamCandidates(for: explicitWithClean, preference: false),
                       [.init(id: "C", wantExplicit: false), .init(id: "P", wantExplicit: nil)])
        XCTAssertEqual(AppleMusicProvider.streamCandidates(for: cleanWithExplicit, preference: true),
                       [.init(id: "E", wantExplicit: true), .init(id: "P", wantExplicit: nil)])
        // The primary reached via the preference accessor — the index says the primary IS
        // the preferred edition — must PROVE it. That "the flag vouches for the id"
        // assumption is unfounded: the flag describes the user's library file, the id was
        // minted by the iTunes Search API, and trusting it silently streamed the clean cut
        // to a prefer-explicit user for every song missing a resolved variant id.
        XCTAssertEqual(AppleMusicProvider.streamCandidates(for: cleanWithExplicit, preference: false),
                       [.init(id: "P", wantExplicit: false)])
    }

    // MARK: editionMatches — the tight edition filter

    private func row(title: String, artist: String, seconds: Double?, explicitFlag: Bool) -> AppleMusicSongRow {
        AppleMusicSongRow(storeID: "1", title: title, artist: artist, albumTitle: nil,
                          trackNumber: nil, year: nil, durationSeconds: seconds,
                          isExplicit: explicitFlag, artworkURL: nil)
    }

    func testEditionMatchesRequiresEditionTitleArtistAndDuration() {
        // Same recording, right edition, in-duration → match. Paren tails are cosmetic.
        XCTAssertTrue(AppleMusicProvider.editionMatches(
            row(title: "Late Night (feat. Jaden)", artist: "Childish Gambino", seconds: 289, explicitFlag: true),
            name: "Late Night", artist: "Childish Gambino", lengthMs: 289_000, wantExplicit: true))
        // Wrong edition → never.
        XCTAssertFalse(AppleMusicProvider.editionMatches(
            row(title: "Late Night", artist: "Childish Gambino", seconds: 289, explicitFlag: false),
            name: "Late Night", artist: "Childish Gambino", lengthMs: 289_000, wantExplicit: true))
        // Different title → never.
        XCTAssertFalse(AppleMusicProvider.editionMatches(
            row(title: "Late Night II", artist: "Childish Gambino", seconds: 289, explicitFlag: true),
            name: "Late Night", artist: "Childish Gambino", lengthMs: 289_000, wantExplicit: true))
        // Duration off by more than 7 s (both known) → never.
        XCTAssertFalse(AppleMusicProvider.editionMatches(
            row(title: "Late Night", artist: "Childish Gambino", seconds: 289 + 8, explicitFlag: true),
            name: "Late Night", artist: "Childish Gambino", lengthMs: 289_000, wantExplicit: true))
        // Unknown length on our side → duration gate waived (both-known rule).
        XCTAssertTrue(AppleMusicProvider.editionMatches(
            row(title: "Late Night", artist: "Childish Gambino", seconds: 289, explicitFlag: true),
            name: "Late Night", artist: "Childish Gambino", lengthMs: nil, wantExplicit: true))
        // Artist containment (feat. spillover) passes.
        XCTAssertTrue(AppleMusicProvider.editionMatches(
            row(title: "Late Night", artist: "Childish Gambino & Jaden", seconds: 289, explicitFlag: true),
            name: "Late Night", artist: "Childish Gambino", lengthMs: 289_000, wantExplicit: true))
    }
    // MARK: clean-only lock (a clean-only run's row with no variant, `IndexSong.editionLocked`)

    private func lockedSong(_ json: String) -> IndexSong {
        var s = song(json)
        s.editionLocked = true
        return s
    }

    /// A clean base whose explicit cut is resolved: a clean-only run locks it with no variant, so the
    /// explicit id must never be offered (Prefer explicit on). Outside the run it still streams explicit.
    func testCleanOnlyLockedCleanBaseStreamsCleanEvenWhenPreferExplicit() {
        let json = #"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":false,"appleMusicId":"P","appleMusicIdExplicit":"E"}"#
        let plan = AppleMusicProvider.lockedCleanOnlyCandidates(for: lockedSong(json))
        XCTAssertEqual(plan.map(\.id), ["P"], "the locked row offers its clean primary only")
        XCTAssertEqual(plan.first?.wantExplicit, false, "and the primary must prove it is clean")
        XCTAssertEqual(ids(song(json), true), ["E", "P"], "outside a clean-only run the explicit cut still streams first")
    }

    /// An explicit base under a clean-only lock with no clean variant: nothing is offered, so the explicit
    /// cut is never played (resolve then uses the clean search, or returns nil).
    func testCleanOnlyLockedExplicitBaseOffersNothing() {
        let json = #"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":true,"appleMusicId":"P"}"#
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: lockedSong(json)).map(\.id), [])
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: song(json)).map(\.id), [],
                       "an unlocked explicit base still goes through the normal candidates")
    }

    /// The preference is unchanged: an unlocked clean base streams its primary under unset and false,
    /// and the locked plan ignores the preference entirely.
    func testPreferenceUnsetAndFalseUnchangedForCleanBase() {
        let json = #"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":false,"appleMusicId":"P","appleMusicIdExplicit":"E"}"#
        XCTAssertEqual(ids(song(json), nil), ["P"])
        XCTAssertEqual(ids(song(json), false), ["P"])
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: lockedSong(json)).map(\.id), ["P"])
    }

    /// A locked row and an unlocked row of the same song must not share a prefetched result.
    func testPrefetchKeyDiffersWhenLocked() {
        let json = #"{"id":"sng_1a7f6bc854af","artist":"A","name":"N","explicit":false,"appleMusicId":"P","appleMusicIdExplicit":"E"}"#
        XCTAssertNotEqual(AppleMusicPlaybackProvider.prefetchKey(lockedSong(json)),
                          AppleMusicPlaybackProvider.prefetchKey(song(json)))
    }

    // MARK: The clean-only lock reaches every play path (pure seams; no coordinator)

    private func plainItem(_ id: String) -> SetlistPlayer.Item {
        SetlistPlayer.Item(id: id, title: "T", artist: "A")
    }

    func testCleanOnlyStampLocksCleanBaseWithNoVariant() {
        let base = song(#"{"id":"sng_c","artist":"A","name":"N","explicit":false,"appleMusicId":"P"}"#)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_c")], cleanOnly: true,
                                                  songsById: ["sng_c": base], preferExplicitRaw: true)
        XCTAssertNil(out[0].variant)
        XCTAssertTrue(out[0].editionLocked)
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(out[0]))
    }

    func testFrozenVariantLockIsCleanOnlyOnlyForTheCleanCut() {
        // A locked CLEAN variant is a clean-only restriction; a locked EXPLICIT variant is a preference row.
        var clean = plainItem("sng_c"); clean.variant = .clean; clean.editionLocked = true
        var explicit = plainItem("sng_c"); explicit.variant = .explicit; explicit.editionLocked = true
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(clean))
        XCTAssertFalse(SetlistPlayer.isCleanOnlyLock(explicit))
    }

    func testCleanOnlyStampFreezesExplicitSongWithCleanCutToThatCut() {
        let base = song(#"{"id":"sng_c","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        let out = SetlistPlayer.stampEditionsPure([plainItem("sng_c")], cleanOnly: true,
                                                  songsById: ["sng_c": base], preferExplicitRaw: true)
        XCTAssertEqual(out[0].variant, .clean)
        XCTAssertTrue(out[0].editionLocked)
        XCTAssertEqual(out[0].editionCatalogId, "C")
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(out[0]))
    }

    func testCarriedLockSurvivesRestampOutsideCleanOnlyRun() {
        // A remote follower's play() passes no source id, so the run is not clean-only. The carried lock stays,
        // and the global preference must not re-decide the row to the explicit cut.
        let base = song(#"{"id":"sng_c","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        var carried = plainItem("sng_c"); carried.editionLocked = true
        let out = SetlistPlayer.stampEditionsPure([carried], cleanOnly: false,
                                                  songsById: ["sng_c": base], preferExplicitRaw: true)
        // A locked explicit base with a clean cut is frozen to that cut, so no lane can pick the explicit one.
        XCTAssertEqual(out[0].variant, .clean)
        XCTAssertEqual(out[0].editionCatalogId, "C")
        XCTAssertTrue(out[0].editionLocked)
    }

    func testVersionMarkersMatchWholeWordsIncludingParenthesised() {
        // "(Mix)" in the row title is a version the song does not name: rejected.
        XCTAssertFalse(AppleMusicProvider.sameVersionMarkers(rowTitle: "Neon (Mix)", songName: "Neon"))
        // The song names the same marker, so it is accepted.
        XCTAssertTrue(AppleMusicProvider.sameVersionMarkers(rowTitle: "Neon (Mix)", songName: "Neon (Mix)"))
        // A marker inside a longer word is not a version marker ("Liverpool" is not "live").
        XCTAssertTrue(AppleMusicProvider.sameVersionMarkers(rowTitle: "Liverpool", songName: "Liverpool"))
        XCTAssertTrue(AppleMusicProvider.sameVersionMarkers(rowTitle: "Neon", songName: "Neon"))
    }

    func testPermittedLanesTable() {
        typealias L = PlaybackCoordinator.PlaybackLane
        // Unlocked rows keep every lane (today's behaviour).
        XCTAssertEqual(PlaybackCoordinator.permittedLanes(locked: false, explicitBase: true, hasVariant: false,
                                                          youTubeOnlyMode: false), [.appleMusic, .rip, .youTube])
        // A locked clean base: no YouTube.
        XCTAssertEqual(PlaybackCoordinator.permittedLanes(locked: true, explicitBase: false, hasVariant: false,
                                                          youTubeOnlyMode: false), [.appleMusic, .rip])
        // A locked explicit base with no variant: Apple Music only (clean-claim search).
        XCTAssertEqual(PlaybackCoordinator.permittedLanes(locked: true, explicitBase: true, hasVariant: false,
                                                          youTubeOnlyMode: false), [.appleMusic])
        // A locked clean variant: rip (its own clean file, no base fallback) and Apple Music, never YouTube.
        XCTAssertEqual(PlaybackCoordinator.permittedLanes(locked: true, explicitBase: true, hasVariant: true,
                                                          youTubeOnlyMode: false), [.appleMusic, .rip])
        // YouTube-only mode keeps the YouTube lane for locked rows, as it was.
        XCTAssertTrue(PlaybackCoordinator.permittedLanes(locked: true, explicitBase: false, hasVariant: false,
                                                         youTubeOnlyMode: true).contains(L.youTube))
    }

    func testOrdinaryStampIsNotLockedWhenPreferenceUnsetOrFalse() {
        let base = song(#"{"id":"sng_c","artist":"A","name":"N","explicit":false,"appleMusicId":"P","appleMusicIdExplicit":"E"}"#)
        for raw in [nil, false] as [Bool?] {
            let out = SetlistPlayer.stampEditionsPure([plainItem("sng_c")], cleanOnly: false,
                                                      songsById: ["sng_c": base], preferExplicitRaw: raw)
            XCTAssertNil(out[0].variant)
            XCTAssertFalse(out[0].editionLocked)
            XCTAssertFalse(SetlistPlayer.isCleanOnlyLock(out[0]))
        }
    }

    private func lockedRow(songId: String, appleMusicId: String? = nil) -> RemoteRow {
        RemoteRow(rid: "r1", row: PlaybackSessionStore.Row(songId: songId, title: "T", artist: "A",
                                                           lengthMs: nil, repeatCount: nil, variant: nil,
                                                           editionLocked: true, appleMusicId: appleMusicId))
    }

    func testFollowerKeepsLockOnMatchedRowWithDifferentId() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.matchTitleArtist = { _, _ in SetlistPlayer.Item(id: "sng_local", title: "T", artist: "A") }
        guard case .matched(let item) = resolver.resolve(lockedRow(songId: "sng_leader")) else {
            return XCTFail("expected a matched resolution")
        }
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(item))
    }

    func testFollowerKeepsLockOnAppleMusicOnlyRow() {
        var resolver = RemoteSongResolver(catalogItem: { _ in nil })
        resolver.appleMusicAvailable = { true }
        guard case .appleMusic(let item) = resolver.resolve(lockedRow(songId: "sng_leader", appleMusicId: "123")) else {
            return XCTFail("expected an Apple Music resolution")
        }
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(item))
    }

    // MARK: Lock reach: am: rows, version titles, listener-added rows

    func testLockedAmRowWithoutStoredIdFetchesItsOwnStoreId() {
        let row = song(#"{"id":"am:123","artist":"A","name":"N"}"#)
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: row).map(\.id), ["123"])
        XCTAssertEqual(AppleMusicProvider.lockedCleanOnlyCandidates(for: row).map(\.wantExplicit), [false])
    }

    func testLockedExplicitAmRowGetsNoCandidate() {
        let row = song(#"{"id":"am:123","artist":"A","name":"N","explicit":true}"#)
        XCTAssertTrue(AppleMusicProvider.lockedCleanOnlyCandidates(for: row).isEmpty)
    }

    func testSearchRecoveryRejectsVersionTitlesTheSongDoesNotName() {
        XCTAssertFalse(AppleMusicProvider.sameVersionMarkers(rowTitle: "Song (Live)", songName: "Song"))
        XCTAssertFalse(AppleMusicProvider.sameVersionMarkers(rowTitle: "Song (Remix)", songName: "Song"))
        XCTAssertFalse(AppleMusicProvider.sameVersionMarkers(rowTitle: "Song (Acoustic)", songName: "Song"))
        XCTAssertTrue(AppleMusicProvider.sameVersionMarkers(rowTitle: "Song (Clean)", songName: "Song"))
        XCTAssertTrue(AppleMusicProvider.sameVersionMarkers(rowTitle: "Song (Live)", songName: "Song Live"))
    }

    func testListenerAddedRowsLockExceptExplicitOnlySongs() {
        let clean = song(#"{"id":"sng_c","artist":"A","name":"N","explicit":false,"appleMusicId":"P"}"#)
        let both = song(#"{"id":"sng_b","artist":"A","name":"N","explicit":true,"appleMusicId":"E","appleMusicIdClean":"C"}"#)
        let only = song(#"{"id":"sng_e","artist":"A","name":"N","explicit":true,"appleMusicId":"E"}"#)
        let out = SetlistPlayer.lockListenerRows(
            [SetlistPlayer.Item(id: "sng_c", title: "T", artist: "A"),
             SetlistPlayer.Item(id: "sng_b", title: "T", artist: "A"),
             SetlistPlayer.Item(id: "sng_e", title: "T", artist: "A")],
            songsById: ["sng_c": clean, "sng_b": both, "sng_e": only], preferExplicitRaw: true)
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(out[0]))
        XCTAssertTrue(SetlistPlayer.isCleanOnlyLock(out[1]))
        // Explicit-only: left exactly as it was (today's behaviour), not locked.
        XCTAssertFalse(out[2].editionLocked)
        XCTAssertNil(out[2].variant)
    }
}
