import XCTest
@testable import PocketDJ

/// Tests for the app-side BURN serial download queue (Feature 2 BURN). They drive
/// `BurnStore.burn(...)` end-to-end against a REAL burns directory + a `URLProtocol`
/// stub serving the durable mp3 bytes, covering: the serial one-by-one queue, the
/// idempotency skip (already-ready + fresh), partial success (some not-ripped / some
/// failed), the out-of-space abort, the analog shared-album-file scheme, and the
/// `buildSidecar` field order/format. The rippedAt-staleness paths live in
/// BurnStaleTests; this file covers the rest.
@MainActor
final class BurnStoreTests: XCTestCase {
    private let ripsBase = URL(string: "https://rips.test")!

    // MARK: Fixtures

    private func makeRips() -> RipsStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BurnStubURLProtocol.self]
        return RipsStore(ripsBase: ripsBase, session: URLSession(configuration: config))
    }

    private func makeBurns(_ rips: RipsStore) -> BurnStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-burnstore-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return BurnStore(rips: rips, fileURL: url)
    }

    /// Remove any burned files this run left in the shared burns directory so repeated
    /// test runs (and the analog-shared assertions) start clean.
    private func cleanBurnedFiles(_ names: [String]) {
        guard let dir = try? RipsStore.burnsDirectory() else { return }
        for n in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(n)) }
    }

    override func setUp() {
        super.setUp()
        BurnStubURLProtocol.body = Data("MP3-DATA".utf8)   // 8 bytes
    }

    // MARK: Empty / happy-path serial queue

    func testBurnEmptyIsNoOp() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        let r = await burns.burn([])
        XCTAssertEqual(r, BurnStore.BurnResult())
        XCTAssertTrue(burns.items.isEmpty)
    }

    func testBurnDownloadsRippedSongsSerially() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_2.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest([
            "sng_1": .init(key: "rips/sng_1.mp3", source: "digital", durationMs: 200000),
            "sng_2": .init(key: "rips/sng_2.mp3", source: "digital"),
        ])
        let r = await burns.burn([
            (id: "sng_1", title: "One", artist: "A"),
            (id: "sng_2", title: "Two", artist: "A"),
        ])
        XCTAssertEqual(r.burned, 2)
        XCTAssertEqual(r.total, 2)
        XCTAssertEqual(r.notRipped, 0)
        XCTAssertEqual(r.failed, 0)
        XCTAssertEqual(burns.items["sng_1"]?.state, .ready)
        XCTAssertEqual(burns.items["sng_1"]?.audioFileName, "sng_1.mp3")   // keyed by songId
        XCTAssertEqual(burns.items["sng_1"]?.bytes, 8)
        XCTAssertEqual(burns.items["sng_1"]?.durationMs, 200000)
        XCTAssertNil(burns.progress, "progress is cleared when the run finishes")
        cleanBurnedFiles(["sng_1.mp3", "sng_2.mp3"])
    }

    func testBurnDedupesRepeatedSong() async {
        cleanBurnedFiles(["sng_1.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_1": .init(key: "rips/sng_1.mp3", source: "digital")])
        let r = await burns.burn([
            (id: "sng_1", title: "One", artist: "A"),
            (id: "sng_1", title: "One", artist: "A"),
        ])
        XCTAssertEqual(r.total, 1, "repeated song is downloaded once")
        XCTAssertEqual(r.burned, 1)
        cleanBurnedFiles(["sng_1.mp3"])
    }

    // MARK: Idempotency — already-ready + fresh skips re-download

    func testBurnIsIdempotentForFreshItem() async {
        cleanBurnedFiles(["sng_1.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_1": .init(key: "rips/sng_1.mp3", source: "digital")])
        let song = (id: "sng_1", title: "One", artist: "A")
        _ = await burns.burn([song])
        XCTAssertEqual(burns.items["sng_1"]?.bytes, 8)

        // A second burn with DIFFERENT bytes available must NOT re-download (fresh skip).
        BurnStubURLProtocol.body = Data("LONGER-MP3-DATA".utf8)
        let r = await burns.burn([song])
        XCTAssertEqual(r.burned, 1)
        XCTAssertEqual(burns.items["sng_1"]?.bytes, 8, "fresh item is not re-downloaded")
        cleanBurnedFiles(["sng_1.mp3"])
    }

    // MARK: Stems — a collection burn pulls every stemmed song's stems for offline mixing

    func testBurnFetchesStemsForStemmedSongs() async {
        let names = ["sng_1.mp3", "stem-sng_1-vocals.mp3", "stem-sng_1-drums.mp3",
                     "stem-sng_1-bass.mp3", "stem-sng_1-other.mp3"]
        cleanBurnedFiles(names)
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest([
            "sng_1": .init(key: "rips/sng_1.mp3", source: "digital",
                           stems: RipsStore.Stems(vocals: "rips/stems/sng_1/vocals.mp3",
                                                  drums: "rips/stems/sng_1/drums.mp3",
                                                  bass: "rips/stems/sng_1/bass.mp3",
                                                  other: "rips/stems/sng_1/other.mp3"),
                           stemVersion: 1),
        ])
        let r = await burns.burn([(id: "sng_1", title: "One", artist: "A")])
        XCTAssertEqual(r.burned, 1)
        XCTAssertEqual(r.stemmedSongs, 1, "the stemmed song's 4 stems are pulled into the burn folder")
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_1"))
        XCTAssertNotNil(burns.localStemURLs(forSong: "sng_1"))
        cleanBurnedFiles(names)
    }

    /// A re-burn of an already-audio-burned collection picks up stems that became available since.
    func testReburnPicksUpNewlyAvailableStems() async {
        let names = ["sng_2.mp3", "stem-sng_2-vocals.mp3", "stem-sng_2-drums.mp3",
                     "stem-sng_2-bass.mp3", "stem-sng_2-other.mp3"]
        cleanBurnedFiles(names)
        let rips = makeRips(); let burns = makeBurns(rips)
        let song = (id: "sng_2", title: "Two", artist: "A")
        // First burn: audio only, no stems yet.
        rips.setManifest(["sng_2": .init(key: "rips/sng_2.mp3", source: "digital")])
        _ = await burns.burn([song])
        XCTAssertFalse(burns.stemsBurned(forSong: "sng_2"))
        // Stems become available server-side; a re-burn (audio fresh-skip) pulls them.
        rips.setManifest([
            "sng_2": .init(key: "rips/sng_2.mp3", source: "digital",
                           stems: RipsStore.Stems(vocals: "rips/stems/sng_2/vocals.mp3",
                                                  drums: "rips/stems/sng_2/drums.mp3",
                                                  bass: "rips/stems/sng_2/bass.mp3",
                                                  other: "rips/stems/sng_2/other.mp3"),
                           stemVersion: 1),
        ])
        let r = await burns.burn([song])
        XCTAssertEqual(r.stemmedSongs, 1)
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_2"))
        cleanBurnedFiles(names)
    }

    func testBurnSkipsStemsForUnstemmedSongs() async {
        cleanBurnedFiles(["sng_9.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_9": .init(key: "rips/sng_9.mp3", source: "digital")])   // not stemmed
        let r = await burns.burn([(id: "sng_9", title: "Nine", artist: "A")])
        XCTAssertEqual(r.stemmedSongs, 0)
        XCTAssertFalse(burns.stemsBurned(forSong: "sng_9"))
        cleanBurnedFiles(["sng_9.mp3"])
    }

    // MARK: Beat grid — a collection burn pulls every analyzed song's per-beat sidecar offline

    private static let beatgridJSON =
        #"{"version":1,"beatGridBpm":120.0,"firstDownbeatMs":250,"steady":true,"beatsMs":[250,750,1250,1750],"downbeatsMs":[250,1750]}"#

    func testBurnFetchesBeatgridsForAnalyzedSongs() async {
        let names = ["sng_bg1.mp3", "analysis-sng_bg1.json"]
        cleanBurnedFiles(names)
        BurnStubURLProtocol.body = Data(Self.beatgridJSON.utf8)
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest([
            "sng_bg1": .init(key: "rips/sng_bg1.mp3", source: "digital",
                             beatgrid: "rips/analysis/sng_bg1.json", analysisVersion: 1),
        ])
        let r = await burns.burn([(id: "sng_bg1", title: "One", artist: "A")])
        XCTAssertEqual(r.burned, 1)
        XCTAssertEqual(r.beatGridded, 1, "the analyzed song's per-beat sidecar is pulled into the burn folder")
        XCTAssertTrue(burns.beatgridBurned(forSong: "sng_bg1"))
        XCTAssertEqual(burns.localBeatGrid(forSong: "sng_bg1")?.beatsMs, [250, 750, 1250, 1750])
        cleanBurnedFiles(names)
    }

    /// A re-burn of an already-audio-burned collection picks up beat grids that became available since.
    func testReburnPicksUpNewlyAvailableBeatgrids() async {
        let names = ["sng_bg2.mp3", "analysis-sng_bg2.json"]
        cleanBurnedFiles(names)
        BurnStubURLProtocol.body = Data(Self.beatgridJSON.utf8)
        let rips = makeRips(); let burns = makeBurns(rips)
        let song = (id: "sng_bg2", title: "Two", artist: "A")
        rips.setManifest(["sng_bg2": .init(key: "rips/sng_bg2.mp3", source: "digital")])   // no grid yet
        _ = await burns.burn([song])
        XCTAssertFalse(burns.beatgridBurned(forSong: "sng_bg2"))
        rips.setManifest([
            "sng_bg2": .init(key: "rips/sng_bg2.mp3", source: "digital",
                             beatgrid: "rips/analysis/sng_bg2.json", analysisVersion: 1),
        ])
        let r = await burns.burn([song])                       // audio fresh-skips; the grid is pulled
        XCTAssertEqual(r.beatGridded, 1)
        XCTAssertTrue(burns.beatgridBurned(forSong: "sng_bg2"))
        cleanBurnedFiles(names)
    }

    func testBurnSkipsBeatgridForUnanalyzedSongs() async {
        cleanBurnedFiles(["sng_bg3.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_bg3": .init(key: "rips/sng_bg3.mp3", source: "digital")])   // no beatgrid key
        let r = await burns.burn([(id: "sng_bg3", title: "Three", artist: "A")])
        XCTAssertEqual(r.beatGridded, 0)
        XCTAssertFalse(burns.beatgridBurned(forSong: "sng_bg3"))
        cleanBurnedFiles(["sng_bg3.mp3"])
    }

    /// Dynamic (on-load) fetch parses the sidecar, caches it offline, and is idempotent.
    func testBurnBeatGridDynamicallyParsesAndCaches() async {
        let names = ["analysis-sng_bg4.json"]
        cleanBurnedFiles(names)
        BurnStubURLProtocol.body = Data(Self.beatgridJSON.utf8)
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_bg4": .init(key: "rips/sng_bg4.mp3", source: "digital",
                                           beatgrid: "rips/analysis/sng_bg4.json", analysisVersion: 1)])
        let sc = await burns.burnBeatGrid(forSong: "sng_bg4")
        XCTAssertEqual(sc?.beatsMs, [250, 750, 1250, 1750])
        XCTAssertEqual(sc?.downbeatsMs, [250, 1750])
        XCTAssertTrue(burns.beatgridBurned(forSong: "sng_bg4"), "cached on disk for offline")
        let again = await burns.burnBeatGrid(forSong: "sng_bg4")   // idempotent — local parse, no re-download
        XCTAssertEqual(again?.beatsMs, [250, 750, 1250, 1750])
        cleanBurnedFiles(names)
    }

    func testBurnBeatGridReturnsNilForUnanalyzedSong() async {
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_bg5": .init(key: "rips/sng_bg5.mp3", source: "digital")])   // no sidecar
        let sc = await burns.burnBeatGrid(forSong: "sng_bg5")
        XCTAssertNil(sc, "no sidecar server-side ⇒ nothing to fetch (no network attempt)")
    }

    // MARK: Partial success — not-ripped songs are skipped, not failed

    func testBurnSkipsNotRippedSongs() async {
        cleanBurnedFiles(["sng_1.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_1": .init(key: "rips/sng_1.mp3", source: "digital")])  // sng_2 not ripped
        let r = await burns.burn([
            (id: "sng_1", title: "One", artist: "A"),
            (id: "sng_2", title: "Two", artist: "A"),
        ])
        XCTAssertEqual(r.burned, 1)
        XCTAssertEqual(r.notRipped, 1)
        XCTAssertEqual(r.failed, 0)
        XCTAssertEqual(r.total, 2)
        XCTAssertEqual(burns.items["sng_2"]?.state, .error)
        XCTAssertNotNil(burns.items["sng_2"]?.error)
        cleanBurnedFiles(["sng_1.mp3"])
    }

    // MARK: Out-of-space — the BurnResult default is false on a clean run
    //
    // The real OOS abort fires on an `NSFileWriteOutOfSpaceError` from `data.write(to:)`,
    // which cannot be forced through the (non-injectable) Application Support filesystem
    // seam without an actually-full disk, so the abort branch itself is verified by
    // inspection. What IS testable here: a successful run leaves `outOfSpace` false and
    // does not abort the remainder (both songs burn).

    func testBurnSuccessfulRunDoesNotFlagOutOfSpace() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_2.mp3"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest([
            "sng_1": .init(key: "rips/sng_1.mp3", source: "digital"),
            "sng_2": .init(key: "rips/sng_2.mp3", source: "digital"),
        ])
        let r = await burns.burn([
            (id: "sng_1", title: "One", artist: "A"),
            (id: "sng_2", title: "Two", artist: "A"),
        ])
        XCTAssertFalse(r.outOfSpace)
        XCTAssertEqual(r.burned, 2, "no abort — the whole queue drains")
        cleanBurnedFiles(["sng_1.mp3", "sng_2.mp3"])
    }

    // MARK: Analog — one shared <albumId>.mp3 across the album's songs

    func testBurnAnalogSharesAlbumFile() async {
        cleanBurnedFiles(["alb_1.mp3", "sng_a.txt", "sng_b.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        // Two songs of the same analog album share the manifest key (the album mp3).
        rips.setManifest([
            "sng_a": .init(key: "rips/alb_1.mp3", source: "analog", startMs: 0),
            "sng_b": .init(key: "rips/alb_1.mp3", source: "analog", startMs: 222000),
        ])
        let r = await burns.burn([
            (id: "sng_a", title: "A", artist: "X"),
            (id: "sng_b", title: "B", artist: "X"),
        ])
        XCTAssertEqual(r.burned, 2)
        // Both items point at the ONE shared album mp3...
        XCTAssertEqual(burns.items["sng_a"]?.audioFileName, "alb_1.mp3")
        XCTAssertEqual(burns.items["sng_b"]?.audioFileName, "alb_1.mp3")
        // ...but carry their own analog seek offset + sidecar.
        XCTAssertEqual(burns.items["sng_a"]?.startMs, 0)
        XCTAssertEqual(burns.items["sng_b"]?.startMs, 222000)
        XCTAssertEqual(burns.items["sng_a"]?.sidecarFileName, "sng_a.txt")
        XCTAssertEqual(burns.items["sng_b"]?.sidecarFileName, "sng_b.txt")
        cleanBurnedFiles(["alb_1.mp3", "sng_a.txt", "sng_b.txt"])
    }

    private func side(_ start: Int?, _ rippedAt: Double?, marker: Double? = nil, key: String = "rips/alb_9.mp3",
                      source: String = "analog", stems: String? = nil) -> RipsStore.ManifestEntry {
        var e = RipsStore.ManifestEntry(key: key, source: source, startMs: start, rippedAt: rippedAt)
        e.realignedAt = marker
        if let v = stems {
            e.stems = .init(vocals: "rips/\(v)/v.mp3", drums: "rips/\(v)/d.mp3", bass: "rips/\(v)/b.mp3", other: "rips/\(v)/o.mp3")
            e.stemVersion = 1
        }
        return e
    }

    /// A burned side ("sng_c" at 791 847 ms) in its own folder and ledger, then the stores.
    private func savedSide(rippedAt: Double? = 1000) async throws -> (RipsStore, BurnStore, URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-realign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let ledger = dir.appendingPathComponent("ledger.json")
        let rips = makeRips(); let burns = BurnStore(rips: rips, fileURL: ledger)
        burns.appBurnsDirOverride = dir
        rips.setManifest(["sng_c": side(791_847, rippedAt, stems: "old")])
        _ = await burns.burn([(id: "sng_c", title: "C", artist: "X")])
        XCTAssertEqual(burns.startMs(forSong: "sng_c"), 791_847)
        return (rips, burns, dir, ledger)
    }

    /// A corrected boundary in the library reaches a saved album side without a new download, but
    /// only when the library marks it and it describes the very file that was saved.
    func testSavedSideFollowsAMarkedCorrection() async throws {
        let (rips, burns, _, ledger) = try await savedSide()
        func start() -> Int? { burns.startMs(forSong: "sng_c") }
        rips.setManifest(["sng_c": side(298_900, 1000)])
        XCTAssertEqual(start(), 791_847, "no marker: the cut and stems may still be the old ones")
        rips.setManifest(["sng_c": side(298_900, 2000, marker: 5)])
        XCTAssertEqual(start(), 791_847, "a newer recording's offsets don't fit this file")
        rips.setManifest(["sng_c": side(298_900, nil, marker: 5)])
        XCTAssertEqual(start(), 791_847, "an unknown recording")
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5, key: "rips/alb_8.mp3")])
        XCTAssertEqual(start(), 791_847, "another side")
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5, source: "digital")])
        XCTAssertEqual(start(), 791_847)
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5)])
        XCTAssertEqual(start(), 298_900, "same recording, marked: the correction applies")
        rips.setManifest([:])
        XCTAssertEqual(start(), 298_900, "offline it stays")
        XCTAssertEqual(BurnStore(rips: makeRips(), fileURL: ledger).items["sng_c"]?.startMs, 298_900, "…and after a relaunch")
        // The listener's own boundary edit wins.
        let before = SegmentOverrides.shared.snapshot
        defer { SegmentOverrides.shared.update(before) }
        SegmentOverrides.shared.update(.init(startMs: ["sng_c": 300_000]))
        XCTAssertEqual(start(), 300_000)
    }

    /// Two unknown rip dates are not the same recording.
    func testUnknownRipDatesNeverFollowACorrection() async throws {
        let (rips, burns, _, _) = try await savedSide(rippedAt: nil)
        rips.setManifest(["sng_c": side(298_900, nil, marker: 5, stems: "new")])
        XCTAssertEqual(burns.startMs(forSong: "sng_c"), 791_847)
        XCTAssertFalse(burns.stemsRemote(forSong: "sng_c"), "the new stems don't fit the old start")
    }

    /// The start and the files made from it change over together: a saved cut and stems from the
    /// old boundaries are never used with the new start, and stay on disk until replaced.
    func testACorrectionNeverMixesOldCutOrStemsWithTheNewStart() async throws {
        let (rips, burns, dir, ledger) = try await savedSide()
        let cut = dir.appendingPathComponent("X-C-sng_c.mp3")
        let names = ["vocals", "drums", "bass", "other"]
        let stems = names.map { dir.appendingPathComponent("stem-sng_c-\($0).mp3") }
        for u in [cut] + stems {
            try Data("old".utf8).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: u.path)
        }
        XCTAssertEqual(burns.localURLForPlaybackPreferringCut(forSong: "sng_c")?.isCut, true)
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_c"))

        // While the song is in use nothing changes over, and the new stems aren't offered.
        burns.songsInUse = { ["sng_c"] }
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5, stems: "new")])
        XCTAssertEqual(burns.startMs(forSong: "sng_c"), 791_847)
        XCTAssertEqual(burns.localURLForPlaybackPreferringCut(forSong: "sng_c")?.isCut, true)
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_c"))
        XCTAssertNil(rips.stemURLs(forSong: "sng_c"))

        // Free again: start, cut and stems change over in one step.
        burns.songsInUse = { [] }
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5, stems: "new")])
        XCTAssertEqual(burns.startMs(forSong: "sng_c"), 298_900)
        XCTAssertEqual(burns.localURLForPlaybackPreferringCut(forSong: "sng_c")?.isCut, false, "the side at the new start")
        XCTAssertFalse(burns.stemsBurned(forSong: "sng_c"))
        XCTAssertTrue(burns.stemPartsBurned(forSong: "sng_c").isEmpty)
        XCTAssertNotNil(rips.stemURLs(forSong: "sng_c"), "the new ones can stream")
        for u in [cut] + stems { XCTAssertEqual(try Data(contentsOf: u), Data("old".utf8), "nothing deleted") }
        let relaunched = BurnStore(rips: makeRips(), fileURL: ledger)
        relaunched.appBurnsDirOverride = dir
        XCTAssertFalse(relaunched.stemsBurned(forSong: "sng_c"), "still the old ones after a relaunch, offline")

        // The new stems arrive: they replace the old files and are used.
        var fresh: [String: URL] = [:]
        for n in names {
            let u = dir.appendingPathComponent("new-\(n).tmp"); try Data("new".utf8).write(to: u); fresh[n] = u
        }
        XCTAssertNotNil(burns.adoptStreamedStems(songId: "sng_c", files: fresh))
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_c"))
        for u in stems { XCTAssertEqual(try Data(contentsOf: u), Data("new".utf8)) }
        // A later load of the same marker changes nothing again.
        rips.setManifest(["sng_c": side(298_900, 1000, marker: 5, stems: "new")])
        XCTAssertTrue(burns.stemsBurned(forSong: "sng_c"))
    }

    // MARK: localURL / totalBytes / remove / reconcile seams

    func testLocalURLAndTotalBytesAndRemove() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt"])
        let rips = makeRips(); let burns = makeBurns(rips)
        rips.setManifest(["sng_1": .init(key: "rips/sng_1.mp3", source: "digital")])
        _ = await burns.burn([(id: "sng_1", title: "One", artist: "A")])
        XCTAssertNotNil(burns.localURL(forSong: "sng_1"))
        XCTAssertEqual(burns.totalBytes, 8)
        burns.remove("sng_1")
        XCTAssertNil(burns.items["sng_1"])
        XCTAssertNil(burns.localURL(forSong: "sng_1"))
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt"])
    }

    // MARK: buildSidecar — header order + analyzed-value preference + raw JSON

    func testBuildSidecarHeaderOrderAndAnalyzedValues() throws {
        let song = IndexSong(id: "sng_1", albumId: "alb_1", artist: "Aria", name: "Neon",
                             trackNumber: 1, year: 2020, sentimentKeywords: ["night", "drive"],
                             explicit: false, bpm: 120, key: "C major", camelot: "8B",
                             length: 222000, fileType: "mp3", lyricsStatus: nil, appleMusicId: nil)
        let album = IndexAlbum(id: "alb_1", artist: "Aria", name: "Night Drive", coverArt: nil,
                               coverArtSources: nil, genre: "Electronic", year: 2020, country: "US",
                               trackList: ["sng_1"], fileType: "mp3", audioTracks: nil,
                               audioDurationSec: nil, appleMusicId: nil)
        // The manifest entry's analyzed bpm/key/camelot must WIN over the catalog values.
        let entry = RipsStore.ManifestEntry(key: "rips/sng_1.mp3", source: "digital",
                                            bpm: 128, musicalKey: "A minor", camelot: "8A")

        let sidecar = BurnStore.buildSidecar(
            songId: "sng_1", fallback: (id: "sng_1", title: "Fallback", artist: "Fallback"),
            song: song, album: album, entry: entry)
        let lines = sidecar.components(separatedBy: "\n")

        XCTAssertEqual(lines[0], "Aria — Neon")                 // catalog name beats fallback
        XCTAssertTrue(lines[1].allSatisfy { $0 == "=" })        // 60-char rule
        // Header block order: BPM · Key+Camelot · Sentiment · Album.
        XCTAssertTrue(sidecar.contains("BPM:        128.0"))    // analyzed bpm wins
        XCTAssertTrue(sidecar.contains("Key:        A minor  (Camelot 8A)"))  // analyzed key/camelot win
        XCTAssertTrue(sidecar.contains("Sentiment:  night, drive"))
        XCTAssertTrue(sidecar.contains("Album:      Night Drive"))
        // Section blocks + a parseable Raw JSON object embedding the entry.
        XCTAssertTrue(sidecar.contains("-- Song metadata --"))
        XCTAssertTrue(sidecar.contains("-- Album metadata --"))
        XCTAssertTrue(sidecar.contains("-- Raw JSON --"))
        let jsonStart = sidecar.range(of: "-- Raw JSON --")!.upperBound
        let jsonText = String(sidecar[jsonStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let obj = try XCTUnwrap((try? JSONSerialization.jsonObject(with: Data(jsonText.utf8))) as? [String: Any])
        XCTAssertNotNil(obj["song"]); XCTAssertNotNil(obj["album"]); XCTAssertNotNil(obj["manifestEntry"])
        let me = try XCTUnwrap(obj["manifestEntry"] as? [String: Any])
        XCTAssertEqual(me["musicalKey"] as? String, "A minor")  // JSON agrees with prose header
    }

    func testBuildSidecarFallsBackWhenSongMissing() {
        let entry = RipsStore.ManifestEntry(key: "rips/sng_x.mp3", source: "digital")
        let sidecar = BurnStore.buildSidecar(
            songId: "sng_x", fallback: (id: "sng_x", title: "Mystery", artist: "Nobody"),
            song: nil, album: nil, entry: entry)
        XCTAssertTrue(sidecar.contains("Nobody — Mystery"))     // fallback used
        XCTAssertTrue(sidecar.contains("(song not found in index)"))
        XCTAssertTrue(sidecar.contains("(album not found in index)"))
        XCTAssertTrue(sidecar.contains("BPM:        —"))        // missing → em dash
    }

    // MARK: Persistence — items reload from the index file

    func testBurnIndexPersistsAcrossInstances() async {
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt"])
        let rips = makeRips()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-burn-persist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        rips.setManifest(["sng_1": .init(key: "rips/sng_1.mp3", source: "digital")])
        let burns1 = BurnStore(rips: rips, fileURL: url)
        _ = await burns1.burn([(id: "sng_1", title: "One", artist: "A")])

        let burns2 = BurnStore(rips: rips, fileURL: url)
        XCTAssertEqual(burns2.items["sng_1"]?.state, .ready)
        XCTAssertEqual(burns2.items["sng_1"]?.bytes, 8)
        cleanBurnedFiles(["sng_1.mp3", "sng_1.txt"])
    }
}

/// Minimal `URLProtocol` serving HTTP 200 + a fixed body for the burn download path.
private final class BurnStubURLProtocol: URLProtocol {
    static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
