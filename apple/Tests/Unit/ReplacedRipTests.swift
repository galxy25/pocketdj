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
        burns.audioLengthMs = { _, _ in 180_000 }   // the bodies here are short strings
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

        burns.clockMs = { Date().timeIntervalSince1970 * 1000 + 11 * 60_000 }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), new, "the wait is over")
    }

    /// A server answer about one song says nothing about the next.
    func testOneSongsServerErrorDoesNotStopTheNext() async throws {
        let (rips, burns, _) = try await saved(["sng_d", "sng_e"])
        ReplacedRipStub.failing = "sng_d"
        await load(["sng_d": entry(rippedAt: 2000), "sng_e": entry("sng_e", rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns, "sng_d"), old)
        XCTAssertEqual(try audio(burns, "sng_e"), new)
    }

    // MARK: The right bytes

    func testAnIncompleteBodyIsRefused() async throws {
        let (rips, burns, _) = try await saved()
        ReplacedRipStub.contentLength = new.count + 5
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 1)
        XCTAssertEqual(try audio(burns), old)
    }

    func testBytesThatAreNotTheSongAreRefusedAndNotRetriedAtOnce() async throws {
        var wrongSize = entry(rippedAt: 2000), wrongLength = wrongSize, good = wrongSize
        wrongSize.bytes = new.count + 1
        wrongLength.durationMs = 240_000
        good.bytes = new.count; good.durationMs = 185_000
        for (e, length) in [(wrongSize, 180_000), (wrongLength, 180_000), (good, nil)] as [(RipsStore.ManifestEntry, Double?)] {
            let (rips, burns, _) = try await saved()
            burns.audioLengthMs = { _, _ in length }
            await load([id: e], rips, burns)
            await load([id: e], rips, burns)
            XCTAssertEqual(ReplacedRipStub.count, 1, "tried once, then it waits")
            XCTAssertEqual(try audio(burns), old)
            XCTAssertEqual(burns.items[id]?.rippedAt, 1000)
        }
        let (rips, burns, _) = try await saved()
        await load([id: good], rips, burns)
        XCTAssertEqual(try audio(burns), new)
    }

    func testTheLengthIsReadFromRealAudio() async throws {
        let mp3 = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "stream-tone-12s", withExtension: "mp3"))
        let ms = await BurnStore.decodedLengthMs(try Data(contentsOf: mp3), ext: "mp3")
        XCTAssertEqual(try XCTUnwrap(ms), 12_000, accuracy: 500)
        let none = await BurnStore.decodedLengthMs(Data("<html>not audio</html>".utf8), ext: "mp3")
        XCTAssertNil(none)
    }

    // MARK: Changed meanwhile

    func testAFileThatVanishedIsNotDownloadedForNothing() async throws {
        let (rips, burns, dir) = try await saved()
        let file = dir.appendingPathComponent(try XCTUnwrap(burns.items[id]?.audioFileName))
        XCTAssertNotNil(burns.localURL(forSong: id))   // remembered
        try FileManager.default.removeItem(at: file)
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 0)

        // It vanishes while the bytes arrive: refused, and not fetched again at once.
        let (rips2, burns2, dir2) = try await saved()
        let file2 = dir2.appendingPathComponent(try XCTUnwrap(burns2.items[id]?.audioFileName))
        burns2.audioLengthMs = { _, _ in try? FileManager.default.removeItem(at: file2); return 180_000 }
        await load([id: entry(rippedAt: 2000)], rips2, burns2)
        XCTAssertEqual(ReplacedRipStub.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file2.path))
        try old.write(to: file2)
        await load([id: entry(rippedAt: 2000)], rips2, burns2)
        XCTAssertEqual(ReplacedRipStub.count, 1)
    }

    /// `audioLengthMs` runs between the download and the swap: what happens there happened meanwhile.
    func testARowThatChangedDuringTheDownloadIsNotOverwritten() async throws {
        let (rips, burns, _) = try await saved()
        var forgotten = 0
        burns.onRecordingReplaced = { _ in forgotten += 1 }
        var landed: BurnStore.BurnItem?
        burns.audioLengthMs = { [unowned burns] _, _ in
            _ = await burns.burn([(id: "sng_d", title: "D", artist: "X")])
            landed = burns.items["sng_d"]
            return 180_000
        }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(landed?.rippedAt, 2000)
        XCTAssertEqual(burns.items[id], landed)
        XCTAssertEqual(forgotten, 1, "only the explicit download replaced it")
    }

    func testARecordingReplacedAgainDuringTheDownloadIsNotSavedUnderTheOldDate() async throws {
        let (rips, burns, _) = try await saved()
        let newest = entry(rippedAt: 3000)
        burns.audioLengthMs = { _, _ in rips.setManifest(["sng_d": newest]); return 180_000 }
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), old)
        XCTAssertEqual(burns.items[id]?.rippedAt, 1000)
        await load([id: newest], rips, burns)
        XCTAssertEqual(burns.items[id]?.rippedAt, 3000)
    }

    /// A stream that began before the re-recording carries the OLD audio.
    func testAStreamOfTheOldRecordingIsSavedUnderItsOwnDate() async throws {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        rips.setManifest([id: entry(rippedAt: 2000)])
        let temp = dir.appendingPathComponent("stream.tmp")
        try old.write(to: temp)
        XCTAssertNotNil(burns.adoptStreamedFile(songId: id, title: "D", artist: "X", from: temp, streamedRippedAt: 1000))
        XCTAssertEqual(burns.items[id]?.rippedAt, 1000)
        ReplacedRipStub.body = new
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
    }

    /// The library was once copied to another store: every file got a new date, no new audio.
    func testANewDateOnTheSameRecordingIsNotDownloadedAgain() async throws {
        let (rips, burns, dir) = try await saved()
        ReplacedRipStub.body = old
        var forgotten = 0
        burns.onRecordingReplaced = { _ in forgotten += 1 }
        burns.songsInUse = { ["sng_d"] }          // nothing on disk changes, so in use is fine
        var copied = entry(rippedAt: 2000); copied.bytes = old.count
        await load([id: copied], rips, burns)
        XCTAssertEqual(ReplacedRipStub.rangedCount, 1)
        XCTAssertEqual(ReplacedRipStub.count, 1, "one small request, no download")
        XCTAssertEqual(forgotten, 0)
        XCTAssertEqual(burns.items[id]?.rippedAt, 1000, "stems made for this audio stay current")
        XCTAssertTrue(rips.withheldIds.isEmpty)

        // Settled, also after a relaunch and for an explicit download.
        XCTAssertEqual(makeStores(dir).1.items[id]?.sameAsRippedAt, 2000)
        await load([id: copied], rips, burns)
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(ReplacedRipStub.count, 1)

        // A real re-recording after that still comes in.
        burns.songsInUse = { [] }
        ReplacedRipStub.body = new
        var redone = entry(rippedAt: 3000); redone.bytes = new.count
        await load([id: redone], rips, burns)
        XCTAssertEqual(try audio(burns), new)
        XCTAssertEqual(forgotten, 1)
    }

    /// Thousands can wait for their check at once: DJ Mode keeps their stems and grid meanwhile.
    func testASongWaitingForItsCheckKeepsTheLibrarysStems() async throws {
        let (rips, burns, _) = try await saved()
        burns.mayRefreshReplacedRips = { false }
        var e = entry(rippedAt: 2000, derived: true); e.bytes = old.count
        await load([id: e], rips, burns)
        XCTAssertTrue(rips.withheldIds.isEmpty)
        XCTAssertNotNil(burns.beatGrid(forSong: id))

        // Once the bytes are known to differ they are withheld until the song can be replaced.
        burns.mayRefreshReplacedRips = { true }
        burns.songsInUse = { ["sng_d"] }
        ReplacedRipStub.body = Data("OLD-AUDIO".utf8)
        await load([id: e], rips, burns)
        XCTAssertEqual(rips.withheldIds, [id])
        await load([id: e], rips, burns)
        XCTAssertEqual(rips.withheldIds, [id], "still known after the next library load")
    }

    func testAnotherRecordingOfTheSameSizeIsStillReplaced() async throws {
        let (rips, burns, _) = try await saved()
        let other = Data("OLD-AUDIO".utf8)
        ReplacedRipStub.body = other
        var e = entry(rippedAt: 2000); e.bytes = other.count
        await load([id: e], rips, burns)
        XCTAssertEqual(try audio(burns), other)
    }

    func testAnExplicitDownloadChecksBeforeFetchingTheSameRecordingAgain() async throws {
        let (rips, burns, _) = try await saved()
        burns.mayRefreshReplacedRips = { false }
        ReplacedRipStub.body = old
        var e = entry(rippedAt: 2000); e.bytes = old.count
        await load([id: e], rips, burns)
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(ReplacedRipStub.count, 1)
        XCTAssertEqual(ReplacedRipStub.rangedCount, 1)
    }

    func testAnExplicitDownloadThatCannotCheckKeepsThePlayableFile() async throws {
        let (rips, burns, _) = try await saved()
        burns.mayRefreshReplacedRips = { false }
        var e = entry(rippedAt: 2000); e.bytes = old.count
        await load([id: e], rips, burns)
        ReplacedRipStub.offline = true
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(burns.items[id]?.state, .ready)
        XCTAssertEqual(try audio(burns), old)
        XCTAssertNil(burns.items[id]?.sameAsRippedAt, "still to be checked")
    }

    func testTheLatestRecordingComesFirst() async throws {
        let ids = ["sng_d", "sng_e", "sng_f"]
        let (rips, burns, _) = try await saved(ids)
        await load(["sng_d": entry("sng_d", rippedAt: 2000), "sng_e": entry("sng_e", rippedAt: 4000),
                    "sng_f": entry("sng_f", rippedAt: 3000)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.paths.map { ($0 as NSString).lastPathComponent }, ["sng_e.mp3", "sng_f.mp3", "sng_d.mp3"])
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

    /// The app's rule: a loaded row counts, playing or paused.
    func testAPausedSongIsInUse() {
        let player = PlayerEngine()
        player.retitleInPlace(title: "D", artist: "X", songId: id)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(BurnStore.songsInUse(setlist: nil, player: player, mix: nil, streamer: nil), [id])
        XCTAssertEqual(BurnStore.songsInUse(setlist: nil, player: nil, mix: nil, streamer: nil), [])
    }

    func testASongOpenInAnEditorWaitsUntilTheEditorLetsGo() async throws {
        let (rips, burns, _) = try await saved(["sng_d", "sng_e"])
        let m = ["sng_d": entry(rippedAt: 2000), "sng_e": entry("sng_e", rippedAt: 2000)]
        var editor: BurnStore.EditorHold? = BurnStore.EditorHold()
        burns.hold("sng_d", for: try XCTUnwrap(editor))
        await load(m, rips, burns)
        XCTAssertEqual(try audio(burns, "sng_d"), old)
        XCTAssertEqual(try audio(burns, "sng_e"), new)

        editor = nil   // closed
        await load(m, rips, burns)
        XCTAssertEqual(try audio(burns, "sng_d"), new)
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
        let (before, after, file) = try await replaceInPickedFolder(rewrittenElsewhere: false)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after, try XCTUnwrap(BurnStore.modificationMs(file)), accuracy: 2000)
    }

    /// Another device rewrote the file in the shared folder: the swap doesn't make it ours to delete.
    func testAFileAnotherDeviceRewroteIsNotClaimedByTheSwap() async throws {
        let (before, after, _) = try await replaceInPickedFolder(rewrittenElsewhere: true)
        XCTAssertEqual(before, after)
    }

    /// The modification time the hold recorded before and after the swap, and the file.
    private func replaceInPickedFolder(rewrittenElsewhere: Bool) async throws -> (Double, Double, URL) {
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
        let file = picked.appendingPathComponent(name)
        let longAgo = Date(timeIntervalSince1970: 1_700_000_000)
        hold.userFolderFiles?[name] = longAgo.timeIntervalSince1970 * 1000
        burns.injectHoldForTesting(hold)
        if !rewrittenElsewhere {
            try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: file.path)
        }

        ReplacedRipStub.body = new
        await load([id: entry(rippedAt: 2000)], rips, burns)
        XCTAssertEqual(try Data(contentsOf: file), new, "replaced where it lives")
        XCTAssertEqual(burns.items[id]?.wasAppStorage, false)
        return (longAgo.timeIntervalSince1970 * 1000,
                try XCTUnwrap(burns.temporaryHolds[id]?.userFolderFiles?[name]), file)
    }

    // MARK: Stems, beat grid, measurements

    private let grid = Data(#"{"beatsMs":[0,500],"downbeatsMs":[0]}"#.utf8)

    private func plantDerived(_ dir: URL, at date: Date) throws {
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

        // Replaced: the other way round, in the same turn. (The new ones can't be fetched yet.)
        burns.songsInUse = { [] }
        ReplacedRipStub.failing = "/stems/"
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

    /// Saved stems and grid come back on their own once the library has the new ones, as downloads.
    func testSavedStemsAndBeatGridAreFetchedAgain() async throws {
        let (rips, burns, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        ReplacedRipStub.grid = grid
        await load([id: entry(rippedAt: 2000)], rips, burns)   // re-recorded, not separated yet
        XCTAssertEqual(ReplacedRipStub.count, 1)
        XCTAssertFalse(burns.stemsBurned(forSong: id))

        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 6, "four stems and the grid")
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        XCTAssertTrue(burns.beatgridBurned(forSong: id))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("stem-sng_d-bass.mp3")), new)
        XCTAssertNil(burns.temporaryHolds[id], "downloads stay downloads")

        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        XCTAssertEqual(ReplacedRipStub.count, 6, "settled")
    }

    /// Only the part that was held comes back, still temporary, with the same expiry.
    func testATemporaryStemStaysTemporary() async throws {
        let dir = try makeDir()
        let (rips, burns) = makeStores(dir)
        ReplacedRipStub.body = old
        rips.setManifest([id: entry(rippedAt: 1000)])
        _ = await burns.bufferForSafety([(id: id, title: "D", artist: "X")])
        rips.setManifest([id: entry(rippedAt: 1000, derived: true)])
        _ = await burns.burnStemPart(forSong: id, part: "vocals", origin: .buffer)
        let hold = try XCTUnwrap(burns.temporaryHolds[id])
        XCTAssertEqual(hold.stemParts, ["vocals"])
        let stem = dir.appendingPathComponent("stem-sng_d-vocals.mp3")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: stem.path)

        ReplacedRipStub.body = new
        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        XCTAssertEqual(try Data(contentsOf: stem), new)
        let after = try XCTUnwrap(burns.temporaryHolds[id])
        XCTAssertEqual(after.stemParts, ["vocals"])
        XCTAssertEqual(after.stemBytes?["vocals"], new.count)
        XCTAssertEqual(after.expiresAtMs, hold.expiresAtMs)
        XCTAssertEqual(burns.stemPartsBurned(forSong: id).count, 1)
    }

    /// Playback gets to a leftover of a download first: what it writes there is a download too.
    func testTheBufferLaneDoesNotMakeADownloadedStemTemporary() async throws {
        let (rips, burns, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        await load([id: entry(rippedAt: 2000)], rips, burns)
        burns.mayRefreshReplacedRips = { false }
        await load([id: entry(rippedAt: 2000, derived: true)], rips, burns)
        _ = await burns.burnStemPart(forSong: id, part: "vocals", origin: .buffer)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("stem-sng_d-vocals.mp3")), new)
        XCTAssertNil(burns.temporaryHolds[id])
        _ = await burns.burnStems(forSong: id, origin: .buffer)
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        XCTAssertNil(burns.temporaryHolds[id])
    }

    /// The new recording was made about when the old stems were saved: their date alone can't tell.
    func testOldStemsGoEvenWhenTheDatesAreClose() async throws {
        let (rips, burns, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        await load([id: entry(rippedAt: Date().timeIntervalSince1970 * 1000 - minute)], rips, burns)
        XCTAssertEqual(try audio(burns), new)
        XCTAssertFalse(burns.stemsBurned(forSong: id))
        XCTAssertFalse(burns.beatgridBurned(forSong: id))
    }

    /// An explicit Download drops what belongs to the old audio when the new file LANDS.
    func testAFailedExplicitDownloadForgetsNothing() async throws {
        let (rips, burns, _) = try await saved()
        burns.mayRefreshReplacedRips = { false }
        await load([id: entry(rippedAt: burns.items[id]!.downloadedAt + 60 * minute)], rips, burns)
        var forgotten: [String] = []
        burns.onRecordingReplaced = { forgotten.append($0) }
        ReplacedRipStub.status = 500
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(burns.items[id]?.state, .error)
        XCTAssertEqual(forgotten, [])
        ReplacedRipStub.status = 200
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(try audio(burns), new)
        XCTAssertEqual(forgotten, [id], "the retry still replaces the old recording")
        XCTAssertNil(burns.items[id]?.replacingSince)
    }

    /// iOS: the same, when the background download finishes. Stems fetched meanwhile are kept.
    func testABackgroundDownloadReplacesTheRecordingWhenItLands() async throws {
        let (rips, _, dir) = try await saved()
        try plantDerived(dir, at: Date(timeIntervalSinceNow: -60))
        let transfers = TransferCoordinator(fileURL: dir.appendingPathComponent("transfers.json"), realSession: false)
        let burns = BurnStore(rips: rips, transfers: transfers, fileURL: dir.appendingPathComponent("ledger.json"))
        burns.appBurnsDirOverride = dir
        burns.mayRefreshReplacedRips = { false }
        ReplacedRipStub.grid = grid
        var forgotten: [String] = []
        burns.onRecordingReplaced = { forgotten.append($0) }
        await load([id: entry(rippedAt: burns.items[id]!.downloadedAt + minute, derived: true)], rips, burns)
        _ = await burns.burn([(id: id, title: "D", artist: "X")])
        XCTAssertEqual(burns.items[id]?.state, .downloading)
        XCTAssertEqual(forgotten, [])

        let record = try XCTUnwrap(transfers.records.first { $0.songId == id })
        try new.write(to: dir.appendingPathComponent(record.audioFileName))   // what the delegate does
        burns.finalizeBurn(record: record, bytes: new.count)
        XCTAssertEqual(forgotten, [id])
        XCTAssertNil(burns.items[id]?.replacingSince)
        XCTAssertTrue(burns.stemsBurned(forSong: id))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("stem-sng_d-vocals.mp3")), new)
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

/// Serves one body / status to every request (the beat grid may have its own) and records what was
/// asked for. Paths containing `failing` get a 500.
private final class ReplacedRipStub: URLProtocol {
    private static let lock = NSLock()
    static var body = Data()
    static var status = 200
    static var offline = false
    static var grid: Data?
    static var failing: String?
    static var contentLength: Int?
    private static var ranged = 0
    static var rangedCount: Int { lock.withLock { ranged } }
    private static var asked: [String] = []
    static var paths: [String] { lock.withLock { asked } }
    static var count: Int { paths.count }

    static func reset() {
        body = Data(); status = 200; offline = false
        grid = nil; failing = nil; contentLength = nil
        lock.withLock { asked = []; ranged = 0 }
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
        if let part = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }),
           part.count == 2, Self.failing == nil, Self.status == 200 {
            Self.lock.withLock { Self.ranged += 1 }
            let r = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body.subdata(in: part[0]..<min(part[1] + 1, Self.body.count)))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let status = Self.failing.map(path.contains) == true ? 500 : Self.status
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: Self.contentLength.map { ["Content-Length": "\($0)"] })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: path.hasSuffix(".json") ? Self.grid ?? Self.body : Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
