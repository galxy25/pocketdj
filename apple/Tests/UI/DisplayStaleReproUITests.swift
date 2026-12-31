import XCTest

/// Reproduction attempt for "the in-app Now Playing title stays on an old song while the
/// lock screen moves on" (docs/design/display-telemetry.md §10).
///
/// Restores the seeded session (current "Pulse", up next "Drift"), then goes through several
/// skip + background + foreground cycles. After each foreground it reads the deck's visible
/// title and checks it against the title the deck showed before the app was sent away
/// after the skip. A mismatch is a reproduction. The test logs the full sequence either way,
/// so a run that does not reproduce still leaves evidence of what was tried.
///
/// Limits: XCUITest cannot read the lock screen or CarPlay, and the fixture has no audio,
/// so this does not reproduce the real trip conditions. It only tests the in-app surface.
final class DisplayStaleReproUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["PDJ_USE_FIXTURE"] = "1"
        app.launchEnvironment["PDJ_SEED_PLAYBACK_SESSION"] = "1"
        app.launchEnvironment["PDJ_TEST_PROBE"] = "1"
    }

    override func tearDown() {
        app?.terminate()
        app = nil
    }

    /// The deck header title (accessibility id `np-title`), read from the screen. nil when the deck is not shown.
    private func deckTitle() -> String? {
        let title = app.any("np-title")
        guard title.exists else { return nil }
        let label = title.label
        return label.isEmpty || label == "—" ? nil : label
    }

    func testDeckTitleStaysInStepWithSkipsAcrossBackground() throws {
        #if os(macOS)
        throw XCTSkip("iOS only: needs XCUIDevice home press")
        #else
        app.launch()
        let panel = app.revealNowPlayingHome()
        XCTAssertTrue(panel.waitForExistence(timeout: 15), "deck should be up after restore")
        XCTAssertTrue(app.staticTexts["Pulse"].waitForExistence(timeout: 8), "starts on Pulse")

        var log: [String] = []
        var mismatches: [String] = []
        for round in 1...4 {
            let before = deckTitle() ?? "nil"
            log.append("round \(round): before-skip deck=\(before)")

            _ = app.revealNowPlayingHome()
                        let next = app.el("np-next")
            if next.waitForExistence(timeout: 5) && next.isHittable {
                next.tap()
            }
            sleep(2)
            let afterSkip = deckTitle() ?? "nil"
            log.append("round \(round): after-skip deck=\(afterSkip)")

            XCUIDevice.shared.press(.home)
            sleep(4)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "app should return to foreground")
            _ = app.revealNowPlayingHome()
            sleep(1)
            let afterReturn = deckTitle() ?? "nil"
            log.append("round \(round): after-return deck=\(afterReturn)")
            if afterReturn != afterSkip {
                mismatches.append("round \(round): skip showed \(afterSkip), return shows \(afterReturn)")
            }
        }

        let summary = log.joined(separator: "\n")
        let attachment = XCTAttachment(string: summary)
        attachment.name = "display-stale-repro-log"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[display-repro]\n" + summary)

        XCTAssertTrue(mismatches.isEmpty, "stale deck title reproduced:\n" + mismatches.joined(separator: "\n"))
        #endif
    }
}
