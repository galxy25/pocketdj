import XCTest
@testable import PocketDJ

final class CLIConsentTests: XCTestCase {
    private let off = CLIConsent.State(accessEnabled: false, userDisabledAt: nil)
    private let on = CLIConsent.State(accessEnabled: true, userDisabledAt: nil)
    private let disabledByPerson = CLIConsent.State(accessEnabled: false, userDisabledAt: 1_700_000_000)

    func testDecisionTable() {
        XCTAssertEqual(CLIConsent.decide(argv: [], state: off), .none)
        XCTAssertEqual(CLIConsent.decide(argv: ["--pocketdj-agent"], state: off), .none)
        XCTAssertEqual(CLIConsent.decide(argv: [CLIConsent.enableFlag], state: off), .enable)
        XCTAssertEqual(CLIConsent.decide(argv: [CLIConsent.enableFlag], state: on), .enable)
        XCTAssertEqual(CLIConsent.decide(argv: [CLIConsent.disableFlag], state: on), .disable)
        XCTAssertEqual(CLIConsent.decide(argv: [CLIConsent.statusFlag], state: off), .status)
    }

    func testAPersonsSettingsDecisionCannotBeOverriddenFromTheShell() {
        let d = CLIConsent.decide(argv: [CLIConsent.enableFlag], state: disabledByPerson)
        guard case .refused(let reason) = d else { return XCTFail("expected a refusal, got \(d)") }
        XCTAssertTrue(reason.contains("Settings"))
    }

    func testDisableIsAlwaysHonoured() {
        XCTAssertEqual(CLIConsent.decide(argv: [CLIConsent.disableFlag], state: disabledByPerson), .disable)
    }

    func testTwoConsentFlagsAreRefused() {
        let d = CLIConsent.decide(argv: [CLIConsent.enableFlag, CLIConsent.statusFlag], state: off)
        if case .refused = d {} else { XCTFail("two flags must be refused") }
    }

    func testURLsNeverChangeConsent() {
        // A web page or another app can only send a URL. A URL is not a flag, so it decides nothing.
        for url in ["pocketdj://enable", "pocketdj://cli-enable?source=web", "https://example.com/--pocketdj-enable-cli"] {
            XCTAssertEqual(CLIConsent.decide(argv: [url], state: off), .none, url)
        }
    }

    func testOtherArgumentsDoNotChangeTheDecision() {
        XCTAssertEqual(CLIConsent.decide(argv: ["-NSDocumentRevisionsDebugMode", "YES", CLIConsent.enableFlag], state: off), .enable)
    }

#if os(macOS)
    func testLaunchModeIsUnchangedForPlainLaunches() {
        // `launchMode` is how the app decides headless vs normal; a plain launch must still be normal.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("consent-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .normal)
    }
#endif
}
