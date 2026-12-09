#if os(macOS)
import XCTest
@testable import PocketDJ

/// The headless consent run (`--pocketdj-enable-cli` and friends) and the Settings record it must honour.
/// Everything runs against an isolated defaults suite and a temporary group directory.
@MainActor
final class CLIConsentRunnerTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private var dir: URL!
    private let appURL = URL(fileURLWithPath: "/Applications/PocketDJ.app")
    private let now: Double = 1_800_000_000

    override func setUpWithError() throws {
        suite = "cliconsentrunner-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cliconsentrunner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func run(_ argv: [String]) -> CLIConsentRunner.Outcome {
        CLIConsentRunner.perform(argv: argv, defaults: defaults, directory: dir, appURL: appURL, now: now)
    }
    private func store() -> SettingsStore {
        SettingsStore(defaults: defaults, credentialsFileURL: dir.appendingPathComponent("credentials.json"))
    }

    func testFreshTerminalEnableTurnsAccessOnAndLeavesANotice() {
        let r = run([CLIConsent.enableFlag])
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertTrue(r.accessChanged)
        XCTAssertEqual(r.json["source"]?.stringValue, "terminal")
        XCTAssertTrue(defaults.bool(forKey: SettingsStore.cliAccessKey))
        XCTAssertEqual(defaults.double(forKey: SettingsStore.cliTerminalEnableUnseenKey), now, "Settings shows the notice")
        XCTAssertTrue(CLIAgentBootstrap.enabledFileSaysOn(in: dir), "the tool's cache follows")
    }

    /// The refusal: a person's OFF in Settings cannot be reversed from the shell.
    func testASettingsOffBlocksATerminalEnable() {
        store().setCLIAccess(false, source: .settings)
        let r = run([CLIConsent.enableFlag])
        XCTAssertEqual(r.exitCode, 5)
        XCTAssertEqual(r.json["ok"]?.boolValue, false)
        XCTAssertFalse(r.accessChanged)
        XCTAssertFalse(defaults.bool(forKey: SettingsStore.cliAccessKey))
        XCTAssertFalse(CLIAgentBootstrap.enabledFileSaysOn(in: dir), "the refused run wrote nothing")
        XCTAssertNil(defaults.object(forKey: SettingsStore.cliTerminalEnableUnseenKey))
    }

    func testTerminalOffThenOnIsAllowed() {
        XCTAssertEqual(run([CLIConsent.disableFlag]).exitCode, 0)
        XCTAssertFalse(defaults.bool(forKey: SettingsStore.cliAccessKey))
        XCTAssertEqual(run([CLIConsent.enableFlag]).exitCode, 0, "a shell OFF is not a person's decision")
        XCTAssertTrue(defaults.bool(forKey: SettingsStore.cliAccessKey))
    }

    /// Settings ON after a person's OFF clears the record, so the shell may act again.
    func testSettingsOnClearsThePersonsRecord() {
        let s = store()
        s.setCLIAccess(false, source: .settings)
        XCTAssertNotNil(defaults.object(forKey: SettingsStore.cliUserDisabledKey))
        s.setCLIAccess(true, source: .settings)
        XCTAssertNil(defaults.object(forKey: SettingsStore.cliUserDisabledKey))
        XCTAssertEqual(run([CLIConsent.enableFlag]).exitCode, 0)
    }

    func testSettingsOffRecordsADecisionAndTerminalOffDoesNot() {
        store().setCLIAccess(false, source: .settings)
        XCTAssertNotNil(defaults.object(forKey: SettingsStore.cliUserDisabledKey), "a person's OFF is recorded")
        let s2 = SettingsStore(defaults: UserDefaults(suiteName: suite + "-b")!, credentialsFileURL: dir.appendingPathComponent("c2.json"))
        s2.setCLIAccess(false, source: .terminal)
        XCTAssertNil(UserDefaults(suiteName: suite + "-b")?.object(forKey: SettingsStore.cliUserDisabledKey),
                     "a Terminal OFF is not a person's decision")
        UserDefaults(suiteName: suite + "-b")?.removePersistentDomain(forName: suite + "-b")
    }

    func testStatusChangesNothing() {
        let r = run([CLIConsent.statusFlag])
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertFalse(r.accessChanged)
        XCTAssertEqual(r.json["enabled"]?.boolValue, false)
        XCTAssertNil(defaults.object(forKey: SettingsStore.cliAccessKey))
    }

    func testTwoConsentFlagsAreRefused() {
        XCTAssertEqual(run([CLIConsent.enableFlag, CLIConsent.statusFlag]).exitCode, 5)
    }

    /// The notice stays until a person acknowledges it in Settings.
    func testTheNoticeIsClearedOnlyByAcknowledgement() {
        XCTAssertEqual(run([CLIConsent.enableFlag]).exitCode, 0)
        let s = store()
        XCTAssertEqual(s.cliTerminalEnableUnseenAt, now)
        s.acknowledgeTerminalEnable()
        XCTAssertNil(s.cliTerminalEnableUnseenAt)
        XCTAssertNil(defaults.object(forKey: SettingsStore.cliTerminalEnableUnseenKey))
        XCTAssertTrue(defaults.bool(forKey: SettingsStore.cliAccessKey), "acknowledging does not switch access off")
    }
}
#endif
