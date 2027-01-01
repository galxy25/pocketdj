import XCTest
@testable import PocketDJ

/// The rip server re-recorded a song this device already saved (`ManifestEntry.rippedAt` newer
/// than the saved copy's): the saved file is replaced on its own, in place, once the new bytes are
/// in hand and the song is free. Driven through real files in a temp folder; a manifest load
/// starts the pass and `refreshPass` is awaited, so nothing here sleeps.
@MainActor
final class ReplacedRipTests: XCTestCase {
    private let id = "sng_d"
    private let old = Data("old-audio".utf8), new = Data("new-recording".utf8)
    private let minute = 60_000.0

    override func setUp() {
        super.setUp()
        ReplacedRipStub.reset()
    }

    private func entry(_ id: String = "sng_d", rippedAt: Double?, source: String = "digital", startMs: Int? = nil,
                       key: String? = nil, derived: Bool = false) -> RipsStore.ManifestEntry {
        var e = RipsStore.ManifestEntry(key: key ?? "rips/\(id).mp3", source: source, startMs: startMs, rippedAt: rippedAt)
        if derived {
            let p = "rips/stems/\(id)"
            e.stems = .init(vocals: "\(p)/vocals.mp3", drums: "\(p)/drums.mp3", bass: "\(p)/bass.mp3", other: "\(p)/other.mp3")
            e.stemVersion = 1
            e.beatgrid = "rips/analysis/\(id).json"
            e.beatGridBpm = 120; e.firstDownbeatMs = 10
        }
        return e
    }

    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-rerip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeStores(_ dir: URL) -> (RipsStore, BurnStore) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReplacedRipStub.self]
        let rips = RipsStore(ripsBase: URL(string: "https://rips.test")!, session: URLSession(configuration: config))
        let burns = BurnStore(rips: rips, fileURL: dir.appendingPathComponent("ledger.json"))
        burns.appBurnsDirOverride = dir
        return (rips, burns)
    }

    /// `ids` saved with the old audio from recordings made at `rippedAt`; the server has the new one.
    private func saved(_ ids: [String] = ["sng_d"], rippedAt: Double? = 1000) async throws -> (RipsStore, BurnStore, URL) {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        ReplacedRipStub.body = old
        rips.setManifest(Dictionary(uniqueKeysWithValues: ids.map { ($0, entry($0, rippedAt: rippedAt)) }))
        _ = await burns.burn(ids.map { (id: $0, title: $0, artist: "X") })
        for i in ids { XCTAssertEqual(try audio(burns, i), old) }
        ReplacedRipStub.reset()
        ReplacedRipStub.body = new
        return (rips, burns, dir)
    }

    private func audio(_ burns: BurnStore, _ id: String = "sng_d") throws -> Data {
        try Data(contentsOf: try XCTUnwrap(burns.localURLForPlayback(forSong: id)).url)
    }

    /// A manifest load, and the whole pass it starts.
    private func load(_ m: [String: RipsStore.ManifestEntry], _ rips: RipsStore, _ burns: BurnStore) async {
        rips.setManifest(m)
        await burns.refreshPass?.value
    }

    // MARK: Replace

    func testANewerRecordingReplacesTheSavedFile() async throws {
        let (rips, burns, dir) = try await saved()
        let before = try XCTUnwrap(burns.items[id])
        var forgotten: [String] = []
        burns.onRecordingReplaced = { forgotten.append($0) }
        await load([id: entry(rippedAt: 2000)], rips, burns)

        XCTAssertEqual(try audio(burns), new)
        let after = try XCTUnwrap(burns.items[id])
        XCTAssertEqual(after.state, .ready)
        XCTAssertEqual(after.rippedAt, 2000)
        XCTAssertEqual(after.bytes, new.count)
        XCTAssertEqual(after.audioFileName, before.audioFileName, "in place")
        XCTAssertEqual(after.wasAppStorage, before.wasAppStorage)
        XCTAssertNil(burns.temporaryHolds[id], "a download stays a download")
        XCTAssertEqual(forgotten, [id], "what was measured on the old audio is dropped")
        XCTAssertEqual(makeStores(dir).1.items[id]?.rippedAt, 2000, "…and after a relaunch")

        // Settled: the same manifest again fetches nothing.
        let n = ReplacedRipStub.count
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, n)
    }

    func testAFailedDownloadKeepsTheOldFileAndIsNotRetriedAtOnce() async throws {
        let (rips, burns, _) = try await saved()
        let before = burns.items[id]
        ReplacedRipStub.status = 500
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 1, "it was tried")
        XCTAssertEqual(try audio(burns), old)
        XCTAssertEqual(burns.items[id], before, "still a ready row")

        ReplacedRipStub.status = 200
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 1, "no retry storm: it waits before trying again")
        XCTAssertEqual(try audio(burns), old)
    }

    /// Without a network the first failure ends the pass; the other songs aren't tried one by one.
    func testOfflineEndsThePass() async throws {
        let ids = ["sng_d", "sng_e", "sng_f"]
        let (rips, burns, _) = try await saved(ids)
        ReplacedRipStub.offline = true
        await load(Dictionary(uniqueKeysWithValues: ids.map { ($0, entry($0, rippedAt: 2000)) }), rips, burns)
        XCTAssertEqual(Set(ReplacedRipStub.paths).count, 1)
        for i in ids { XCTAssertEqual(try audio(burns, i), old) }
    }

    func testNothingIsFetchedWhenTheNetworkPolicySaysNo() async throws {
        let (rips, burns, _) = try await saved()
        burns.mayRefreshReplacedRips = { false }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 0)
        XCTAssertEqual(try audio(burns), old)
        burns.mayRefreshReplacedRips = { true }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
    }

    // MARK: In use

    func testASongInUseIsReplacedOnceItIsFree() async throws {
        let (rips, burns, _) = try await saved()
        burns.songsInUse = { ["sng_d"] }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 0)
        XCTAssertEqual(try audio(burns), old)
        XCTAssertFalse(rips.withheldIds.isEmpty, "an unchanged manifest still gives it another chance")

        burns.songsInUse = { [] }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
        XCTAssertTrue(rips.withheldIds.isEmpty)
    }

    /// It starts playing while the new bytes are on their way: nothing is swapped under it.
    func testASongThatComesIntoUseDuringTheDownloadIsNotSwapped() async throws {
        let (rips, burns, _) = try await saved()
        burns.songsInUse = { ReplacedRipStub.count > 0 ? ["sng_d"] : [] }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 1, "the download ran")
        XCTAssertEqual(try audio(burns), old)
        XCTAssertEqual(burns.items[id]?.rippedAt, 1000)

        burns.songsInUse = { [] }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
    }

    // MARK: Which is newer

    func testUnknownOrOlderDatesLeaveTheFileAlone() async throws {
        let (rips, burns, _) = try await saved()
        for date in [nil, 1000, 500] as [Double?] {
            await load([id: entry(rippedAt: date)], rips, burns)
            XCTAssertEqual(ReplacedRipStub.count, 0, "\(String(describing: date))")
        }
        XCTAssertEqual(try audio(burns), old)
    }

    /// A copy saved without a recording date compares against this device's download time, whose
    /// clock may be off: only a clear difference counts.
    func testWithoutASavedDateOnlyAClearlyLaterRecordingCounts() async throws {
        let (rips, burns, _) = try await saved(rippedAt: nil)
        let at = try XCTUnwrap(burns.items[id]?.downloadedAt)
        await load([id: entry(rippedAt: at + minute)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 0, "within what two clocks may differ")
        await load([id: entry(rippedAt: at + 60 * minute)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
    }

    /// One side serves many songs, with offsets that only fit that recording.
    func testAVinylSideIsLeftAlone() async throws {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        func side(_ at: Double) -> [String: RipsStore.ManifestEntry] {
            [id: entry(rippedAt: at, source: "analog", startMs: 5000, key: "rips/alb_9.mp3")]
        }
        ReplacedRipStub.body = old
        rips.setManifest(side(1000))
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        let n = ReplacedRipStub.count
        ReplacedRipStub.body = new
        await load(side(2000), rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, n)
        XCTAssertEqual(try audio(burns), old)
    }

    // MARK: Temporary stays temporary

    func testATemporaryHoldStaysTemporaryWithItsExpiry() async throws {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        ReplacedRipStub.body = old
        rips.setManifest([id: entry(rippedAt: 1000)])
        _ = await burns.bufferForSafety([(id: id, title: "D", artist: "X")])
        let hold = try XCTUnwrap(burns.temporaryHolds[id])
        ReplacedRipStub.body = new
        await load([id: entry(rippedAt: 2000)], rips, burns)

        XCTAssertEqual(try audio(burns), new)
        XCTAssertTrue(burns.isTemporary(id))
        XCTAssertEqual(burns.temporaryExpiry(id), hold.expiresAtMs)
        XCTAssertEqual(burns.temporaryHolds[id]?.audioBytes, new.count)
    }

    /// In a picked folder the hold also knows its file by modification time: after the swap the
    /// expiry sweep must still recognise it as ours.
    func testATemporaryFileInAPickedFolderIsStillRecognisedAsOurs() async throws {
        let dir = try makeDir(), picked = try makeDir()
        let (rips, burns) = makeStores(dir)
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "test.\(UUID().uuidString)")!)
        settings.burnFolderBookmark = try XCTUnwrap(BurnStore.makeBookmark(for: picked))
        burns.settings = settings
        ReplacedRipStub.body = old
        rips.setManifest([id: entry(rippedAt: 1000)])
        _ = await burns.bufferForSafety([(id: id, title: "D", artist: "X")])
        var hold = try XCTUnwrap(burns.temporaryHolds[id])
        let name = try XCTUnwrap(burns.items[id]?.audioFileName)
        XCTAssertNotNil(hold.userFolderFiles?[name])
        hold.userFolderFiles?[name] = 1   // written long ago
        burns.injectHoldForTesting(hold)

        ReplacedRipStub.body = new
        await load([id: entry(rippedAt: 2000)], rips, burns)
        let file = picked.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: file), new, "replaced where it lives")
        XCTAssertEqual(burns.items[id]?.wasAppStorage, false)
        XCTAssertEqual(try XCTUnwrap(burns.temporaryHolds[id]?.userFolderFiles?[name]),
                       try XCTUnwrap(BurnStore.modificationMs(file)), accuracy: 2000)
    }

    // MARK: Stems, beat grid, measurements

    private func plantDerived(_ dir: URL, at date: Date) throws {
        let grid = Data(#"{"beatsMs":[0,500],"downbeatsMs":[0]}"#.utf8)
        for name in ["vocals", "drums", "bass", "other"].map({ "stem-sng_d-\($0).mp3" }) + ["analysis-sng_d.json"] {
            let u = dir.appendingPathComponent(name)
            try (name.hasSuffix("json") ? grid : Data("stem".utf8)).write(to: u)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
        }
    }

    func testOldStemsAndBeatGridGoWithTheOldAudio() async throws {
        let (rips, burns, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        XCTAssertTrue(burns.beatgridBurned(forSong: id))

        // Waiting: old audio with its own old stems; the library's new ones are not offered.
        burns.songsInUse = { ["sng_d"] }
        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        XCTAssertTrue(burns.beatgridBurned(forSong: id))
        XCTAssertNil(rips.stemURLs(forSong: id))
        XCTAssertNil(rips.beatgridSidecarURL(forSong: id))
        XCTAssertNil(burns.beatGrid(forSong: id), "measured on the new recording")

        // Replaced: the other way round, in the same turn.
        burns.songsInUse = { [] }
        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
        XCTAssertFalse(burns.stemsBurned(forSong: id))
        XCTAssertTrue(burns.stemPartsBurned(forSong: id).isEmpty)
        XCTAssertFalse(burns.beatgridBurned(forSong: id))
        XCTAssertNotNil(rips.stemURLs(forSong: id))
        XCTAssertNotNil(rips.beatgridSidecarURL(forSong: id))
        XCTAssertEqual(burns.beatGrid(forSong: id)?.bpm, 120)
        XCTAssertFalse(makeStores(dir).1.stemsBurned(forSong: id), "…and after a relaunch")
    }

    /// An explicit Download replaces the file through its own path: same rule.
    func testAnExplicitDownloadOfANewerRecordingAlsoDropsTheOldStems() async throws {
        let (rips, burns, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        burns.mayRefreshReplacedRips = { false }
        let at = try XCTUnwrap(burns.items[id]?.downloadedAt)
        await load([id: entry(rippedAt: at + 60 * minute)], rips, burns)
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        var forgotten: [String] = []
        burns.onRecordingReplaced = { forgotten.append($0) }
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(try audio(burns), new)
        XCTAssertFalse(burns.stemsBurned(forSong: id))
        XCTAssertEqual(forgotten, [id])
    }

    /// Nothing saved: the song streams the new recording, so stems saved before it was made don't fit.
    func testStemsOlderThanAStreamedRecordingAreNotUsed() throws {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        let now = Date().timeIntervalSince1970 * 1000
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -7200))
        rips.setManifest([id: entry(rippedAt: now - 180 * minute)])
        XCTAssertTrue(burns.stemsBurned(forSong: id), "made after the recording")
        rips.setManifest([id: entry(rippedAt: now - 60 * minute)])
        XCTAssertFalse(burns.stemsBurned(forSong: id))
        XCTAssertFalse(burns.beatgridBurned(forSong: id))
        rips.setManifest([id: entry(rippedAt: nil)])
        XCTAssertTrue(burns.stemsBurned(forSong: id), "an unknown date proves nothing")
    }

    /// A re-recording can have the very same size, so the size in the key doesn't tell them apart.
    func testMeasurementsOfTheOldAudioAreForgotten() throws {
        let dir = try makeDir()
        let key = LoudnessCache.Key(songId: id, byteSize: 9), other = LoudnessCache.Key(songId: "sng_e", byteSize: 9)
        let loud = LoudnessCache(fileURL: dir.appendingPathComponent("loudness.json"))
        let analysis = AudioAnalysisCache(fileURL: dir.appendingPathComponent("analysis.json"))
        for k in [key, other] {
            loud.store(-9, for: k)
            analysis.store(AudioAnalysis.Result(kind: .full, bpm: 120, bpmConfidence: 0.9), for: k)
        }
        loud.forget(songId: id)
        analysis.forget(songId: id)
        analysis.flushForTesting()
        for l in [loud, LoudnessCache(fileURL: loud.fileURL)] {
            XCTAssertFalse(l.contains(key))
            XCTAssertTrue(l.contains(other))
        }
        for a in [analysis, AudioAnalysisCache(fileURL: analysis.fileURL)] {
            XCTAssertNil(a.results(songId: id).full)
            XCTAssertNil(a.full(for: key))
            XCTAssertNotNil(a.results(songId: "sng_e").full)
        }
    }
}

/// Serves one body / status to every request and records what was asked for.
private final class ReplacedRipStub: URLProtocol {
    private static let lock = NSLock()
    static var body = Data()
    static var status = 200
    static var offline = false
    private static var asked: [String] = []
    static var paths: [String] { lock.withLock { asked } }
    static var count: Int { paths.count }

    static func reset() {
        body = Data(); status = 200; offline = false
        lock.withLock { asked = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.lock.withLock { Self.asked.append(path) }
        if Self.offline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
