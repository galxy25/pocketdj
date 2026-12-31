import XCTest
import AVFoundation
@testable import PocketDJ

/// Stems for a clean-only LOCKED row come only from `<base>_clean`: the base's stems carry the explicit
/// vocals. Unlocked rows and locked rows with no clean variant keep their base id.
@MainActor
final class CleanOnlyStemKeyTests: XCTestCase {

    private func item(_ id: String, variant: SongVariant?, locked: Bool) -> SetlistPlayer.Item {
        var it = SetlistPlayer.Item(id: id, title: "T", artist: "A")
        it.variant = variant
        it.editionLocked = locked
        return it
    }

    // MARK: The rule

    func testLockedCleanRowKeysItsStemsOnTheCleanVariant() {
        XCTAssertEqual(item("sng_2", variant: .clean, locked: true).stemKey, "sng_2_clean")
    }

    func testUnlockedCleanRowKeepsItsBaseStems() {
        XCTAssertEqual(item("sng_2", variant: .clean, locked: false).stemKey, "sng_2",
                       "a prefer-clean row is not a clean-only lock: its stems are unchanged")
    }

    func testLockedRowWithNoVariantKeepsItsBaseStems() {
        XCTAssertEqual(item("sng_1", variant: nil, locked: true).stemKey, "sng_1",
                       "a locked non-explicit row plays its base file, so its base stems")
    }

    func testUnlockedExplicitRowKeepsItsBaseStems() {
        XCTAssertEqual(item("sng_2", variant: .explicit, locked: false).stemKey, "sng_2")
    }

    // MARK: DJ incoming (the mix hand-over)

    /// A DJ incoming carries the row's stem key: a locked clean row's incoming engages under its clean
    /// key, so Stem Lock can never load the base song's stems on the way in.
    func testDJIncomingForLockedCleanRowCarriesTheCleanStemKey() {
        let next = item("sng_2", variant: .clean, locked: true)
        let src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?) =
            (URL(fileURLWithPath: "sng_2_clean.m4a"), nil, nil, 200_000)
        let inc = SetlistPlayer.djIncoming(next, source: src,
                                           beat: AutoTransition.BeatRef(bpm: 120, firstDownbeatMs: 0), levelDb: 0)
        XCTAssertEqual(inc.songId, "sng_2")
        XCTAssertEqual(inc.stemKey, "sng_2_clean")
    }

    func testDJIncomingForUnlockedRowKeepsTheBaseStemKey() {
        let next = item("sng_2", variant: .clean, locked: false)
        let src: (url: URL, release: (() -> Void)?, startMs: Int?, lengthMs: Int?) =
            (URL(fileURLWithPath: "sng_2.m4a"), nil, nil, 200_000)
        let inc = SetlistPlayer.djIncoming(next, source: src,
                                           beat: AutoTransition.BeatRef(bpm: 120, firstDownbeatMs: 0), levelDb: 0)
        XCTAssertEqual(inc.stemKey, "sng_2")
    }

    // MARK: Prefetch (the stem planner)

    private func track(songId: String, mayRequestSeparation: Bool, stemsRemote: Bool) -> NowPlayingPrefetcher.Track {
        NowPlayingPrefetcher.Track(songId: songId, audioId: songId, title: "T", artist: "A",
                                   songLocal: true, songFetchable: true, stemsLocal: [], stemsRemote: stemsRemote,
                                   mayRequestSeparation: mayRequestSeparation)
    }

    private func planStemify(_ t: NowPlayingPrefetcher.Track) -> [String] {
        var carry = StemLockState()
        carry.enabled = true
        carry.stemsOn = true
        return NowPlayingPrefetcher.plan(current: nil, upcoming: [t], carry: carry,
                                         network: .unmetered, window: 2).stemify
    }

    func testCleanLockedRowIsNeverSentForCloudSeparation() {
        // No clean stems yet: the planner must not ask the cloud to separate `<base>_clean`.
        XCTAssertEqual(planStemify(track(songId: "sng_2_clean", mayRequestSeparation: false, stemsRemote: false)), [])
    }

    func testOrdinaryRowWithNoStemsIsStillSentForSeparation() {
        // The existing behaviour for every other row is unchanged.
        XCTAssertEqual(planStemify(track(songId: "sng_1", mayRequestSeparation: true, stemsRemote: false)), ["sng_1"])
    }

    // MARK: The DSP keeps stem identity apart from the played song

    private func makeDSP() throws -> NowPlayingDSP {
        NowPlayingDSP(burns: try MixBurnFixture.burnStore(ids: []))
    }

    private func writeCAF(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stemkey-\(UUID().uuidString).caf")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        try file.write(from: buf)
        return url
    }

    func testEngageWithAStemKeyLoadsStemsUnderThatKeyOnly() throws {
        let d = try makeDSP()
        let url = try writeCAF(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "sng_2",
                 play: false, stemKey: "sng_2_clean")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertEqual(d.loadedSongId, "sng_2", "identity stays the played song")
        XCTAssertEqual(d.stemSongId, "sng_2_clean", "stems are looked up under the clean key")
        d.disengage()
    }

    func testEngageWithoutAStemKeyUsesTheSongIdForStems() throws {
        let d = try makeDSP()
        let url = try writeCAF(seconds: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        d.engage(url: url, startMs: nil, lengthMs: nil, atSeconds: 0, songId: "sng_1", play: false, stemKey: "sng_1")
        try XCTSkipUnless(d.isReady, "no audio device on this test host")
        XCTAssertEqual(d.stemSongId, "sng_1")
        d.disengage()
    }
}
