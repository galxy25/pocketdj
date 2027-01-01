#if os(iOS)
import XCTest

/// The phone's half of a real `pocketdj remote pair`, run by hand next to the built tool:
///   TEST_RUNNER_PDJ_REMOTE_E2E=/path/to/dir xcodebuild test … -only-testing:PocketDJUITests/RemotePairingE2EUITests
/// It turns the switch on, writes the number it sees to `code`, taps Allow once `allow` exists, then
/// keeps the app open until `done` exists.
final class RemotePairingE2EUITests: XCTestCase {
    func testAllowARemoteAndStayOpen() throws {
        guard let path = ProcessInfo.processInfo.environment["PDJ_REMOTE_E2E"] else { throw XCTSkip("manual end-to-end run") }
        let dir = URL(fileURLWithPath: path)
        func has(_ f: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path) }
        func wait(_ s: TimeInterval, _ ok: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if ok() { return true }; usleep(300_000) }
            return ok()
        }
        let app = XCUIApplication()
        app.launchEnvironment["PDJ_USE_FIXTURE"] = "1"
        app.launchEnvironment["PDJ_REMOTE"] = "1"
        app.launchEnvironment["PDJ_SEED_COLLECTIONS"] = "stream"
        app.launchEnvironment["PDJ_START_SECTION"] = "Settings"
        app.launch()
        let toggle = app.switches["settings-remote-enabled"].firstMatch
        for _ in 0..<14 where !(toggle.exists && toggle.isHittable) { app.swipeUp() }
        XCTAssertTrue(toggle.exists)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        try app.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("waiting.png"))
        try Data().write(to: dir.appendingPathComponent("ready"))

        let code = app.descendants(matching: .any)["settings-remote-code"].firstMatch
        XCTAssertTrue(code.waitForExistence(timeout: 120))
        try Data(code.label.filter(\.isNumber).utf8).write(to: dir.appendingPathComponent("code"))
        try app.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("code.png"))
        XCTAssertTrue(wait(50) { has("allow") })
        app.buttons["settings-remote-allow"].firstMatch.tap()
        _ = wait(300) { has("done") }
        try app.screenshot().pngRepresentation.write(to: dir.appendingPathComponent("end.png"))
    }
}
#endif
