import XCTest
@testable import PocketDJ

/// "YouTube only" mode (docs/design/youtube-source.md ▸ Service modes): the
/// `SettingsStore.useAppleMusic` switch, onboarding skipping the Apple Music stage, and the
/// playback coordinator / write-back / favorites gates standing down when it is off.
@MainActor
final class YouTubeOnlyModeTests: XCTestCase {

    private func freshDefaults() -> UserDefaults {
        let suite = "pdj.test.ytonly.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    // MARK: Settings

    func testUseAppleMusicDefaultsOnAndRoundTrips() {
        let defaults = freshDefaults()
        let s = SettingsStore(defaults: defaults)
        XCTAssertTrue(s.useAppleMusic, "Apple Music stays on by default")
        s.useAppleMusic = false
        s.persist()
        XCTAssertFalse(SettingsStore(defaults: defaults).useAppleMusic)
        s.useAppleMusic = true
        s.persist()
        XCTAssertTrue(SettingsStore(defaults: defaults).useAppleMusic)
    }

    func testOldBlobWithoutTheKeyDecodesToOn() {
        let defaults = freshDefaults()
        var blob = try! JSONSerialization.jsonObject(
            with: JSONEncoder().encode(SettingsData.default)) as! [String: Any]
        blob.removeValue(forKey: "useAppleMusic")
        blob["ripServerURL"] = "https://legacy.test"
        defaults.set(try! JSONSerialization.data(withJSONObject: blob), forKey: "pdj.settings.v1")
        let s = SettingsStore(defaults: defaults)
        XCTAssertEqual(s.ripServerURL, "https://legacy.test", "the old blob still decodes")
        XCTAssertTrue(s.useAppleMusic)
    }

    func testResetEverythingTurnsAppleMusicBackOn() {
        let s = SettingsStore(defaults: freshDefaults())
        s.useAppleMusic = false
        s.resetEverything()
        XCTAssertTrue(s.useAppleMusic)
    }

    // MARK: Onboarding

    func testOnboardingSkipsTheAppleMusicStageWhenOff() {
        let defaults = freshDefaults()
        var amOff = true
        let s = OnboardingStore(defaults: defaults, hadPersistedSettings: false, environment: [:],
                                skipsAppleMusic: { amOff })
        XCTAssertEqual(s.stage, .profile)
        XCTAssertEqual(s.visibleStages, [.profile, .sources])
        s.advance()
        XCTAssertEqual(s.stage, .sources, "profile → sources, no Apple Music card")
        XCTAssertEqual(OnboardingStore.readMarker(defaults), .started(.sources))
        s.back()
        XCTAssertEqual(s.stage, .profile, "back skips it too")

        amOff = false
        XCTAssertEqual(s.visibleStages, OnboardingStore.Stage.allCases)
        s.advance()
        XCTAssertEqual(s.stage, .appleMusic, "on: the stage shows as before")
    }

    func testResumeOnTheAppleMusicStageMovesOnWhenOff() {
        let defaults = freshDefaults()
        let first = OnboardingStore(defaults: defaults, hadPersistedSettings: false, environment: [:])
        first.advance()   // → appleMusic, then "force-quit"
        XCTAssertEqual(first.stage, .appleMusic)
        let resumed = OnboardingStore(defaults: defaults, hadPersistedSettings: true, environment: [:],
                                      skipsAppleMusic: { true })
        XCTAssertFalse(resumed.isComplete)
        XCTAssertEqual(resumed.stage, .sources)
    }

    // MARK: Playback coordinator

    private func makeCoordinator() -> PlaybackCoordinator {
        let player = PlayerEngine()
        let c = PlaybackCoordinator(
            ripProvider: RipServerPlaybackProvider(rips: RipsStore(), player: player),
            appleMusic: AppleMusicPlaybackProvider(provider: AppleMusicProvider()))
        c.appleMusicReadyOverrideForTests = true
        c.sourceOfSong = { _ in Config.appleMusicSourceName }
        return c
    }

    func testCoordinatorSkipsAppleMusicProviderWhenOff() {
        let c = makeCoordinator()
        let song = IndexSong.minimal(id: "sng_am", name: "T", artist: "A", appleMusicId: "123")
        XCTAssertEqual(c.providers(for: song).first?.backend, .appleMusic, "on: Apple Music first")

        var on = false
        c.appleMusicEnabled = { on }
        let backends = c.providers(for: song).map(\.backend)
        XCTAssertFalse(backends.contains(.appleMusic), "off: never in the chain")
        XCTAssertFalse(c.canStreamAppleMusic)
        XCTAssertFalse(c.streamsAppleMusicFirst(id: "sng_am", title: "T", artist: "A", variant: nil))

        // A catalog-id row from another source loses its Apple Music fallback too.
        c.sourceOfSong = { _ in "My Vinyl" }
        XCTAssertFalse(c.providers(for: song).map(\.backend).contains(.appleMusic))

        on = true
        XCTAssertTrue(c.providers(for: song).map(\.backend).contains(.appleMusic))
    }
}
