#if os(macOS)
import XCTest
@testable import PocketDJ

/// The launch handshake between the `pocketdj` tool and the app (request file + enablement).
/// Every test uses an isolated defaults suite: the host app's `.standard` domain is never read.
final class CLIAgentBootstrapTests: XCTestCase {

    private var dir: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdjboot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suiteName = "pdjboot-defaults-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(true, forKey: SettingsStore.cliAccessKey)   // access on in the app's own defaults
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func writeRequest(ageSeconds: TimeInterval = 0) throws {
        let f = CLIChannelPaths.headlessRequest(in: dir)
        try Data("x".utf8).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: f.path)
    }
    private var requestExists: Bool { FileManager.default.fileExists(atPath: CLIChannelPaths.headlessRequest(in: dir).path) }

    func testEnabledFileRoundTrip() {
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults), "absent = off")
        CLIAgentBootstrap.writeEnabled(true, in: dir, defaults: defaults)
        XCTAssertTrue(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults))
        CLIAgentBootstrap.writeEnabled(false, in: dir, defaults: defaults)
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults))
        try? Data("garbage".utf8).write(to: CLIChannelPaths.enabledFile(in: dir))
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults), "unreadable = off")
    }

    /// enabled.json is writable by any same-user process. Without the app's own defaults agreeing, a
    /// forged `enabled: true` must not start the agent.
    func testForgedEnabledFileDoesNotEnableWithoutTheAppsOwnDefaults() {
        CLIAgentBootstrap.writeEnabled(true, in: dir, defaults: defaults)
        defaults.set(false, forKey: SettingsStore.cliAccessKey)
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults), "defaults say off")
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag], in: dir, defaults: defaults), .exitQuietly)
    }

    /// A person's Settings decision (userDisabledAt) wins over any enabled.json on the agent path too.
    func testPersonsSettingsDecisionWinsOverAForgedFile() throws {
        CLIAgentBootstrap.writeEnabled(true, in: dir, defaults: defaults)
        defaults.set(1_700_000_000.0, forKey: SettingsStore.cliUserDisabledKey)
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir, defaults: defaults))
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .exitQuietly)
    }

    func testFreshRequestIsConsumedExactlyOnce() throws {
        try writeRequest()
        XCTAssertTrue(CLIAgentBootstrap.consumeHeadlessRequest(in: dir, now: Date()))
        XCTAssertFalse(requestExists)
        XCTAssertFalse(CLIAgentBootstrap.consumeHeadlessRequest(in: dir, now: Date()), "second claimant loses")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "claim files are cleaned up")
    }

    func testStaleRequestIsIgnoredButStillRemoved() throws {
        try writeRequest(ageSeconds: CLIChannelPaths.headlessRequestFreshness + 5)
        XCTAssertFalse(CLIAgentBootstrap.consumeHeadlessRequest(in: dir, now: Date()))
        XCTAssertFalse(requestExists)
    }

    /// A request from the future (clock skew or a forged mtime) is not fresh.
    func testFutureRequestIsNotFresh() throws {
        try writeRequest(ageSeconds: -600)
        XCTAssertFalse(CLIAgentBootstrap.consumeHeadlessRequest(in: dir, now: Date()))
    }

    /// The headless agent hands over with `--pocketdj-ui`. It must force the normal UI and must NOT
    /// consume (or be bounced by) a `headless-request` a concurrent CLI call left behind.
    func testUIFlagForcesNormalModeWithoutConsumingTheRequest() throws {
        CLIAgentBootstrap.writeEnabled(true, in: dir, defaults: defaults)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.uiFlag], in: dir, defaults: defaults), .normal)
        XCTAssertTrue(requestExists, "left for whoever the CLI actually launched")
        // …and it beats the agent flag, so a hand-over can never loop back to headless.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag, CLIAgentBootstrap.uiFlag], in: dir, defaults: defaults), .normal)
        // Without the flag the fresh request still means headless.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .headless)
    }

    func testLaunchModeMatrix() throws {
        // Nothing asked → normal app.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .normal)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: ["--other"], in: dir, defaults: defaults), .normal)
        // Asked but access is off → exit quietly (never a surprise UI).
        defaults.set(false, forKey: SettingsStore.cliAccessKey)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag], in: dir, defaults: defaults), .exitQuietly)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .exitQuietly)
        XCTAssertFalse(requestExists, "consumed even when refused")
        // Access on (in both the file and the app's defaults) → headless, via flag or via request file.
        defaults.set(true, forKey: SettingsStore.cliAccessKey)
        CLIAgentBootstrap.writeEnabled(true, in: dir, defaults: defaults)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag], in: dir, defaults: defaults), .headless)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .headless)
        // A stale request with access on is just a normal launch.
        try writeRequest(ageSeconds: 600)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir, defaults: defaults), .normal)
    }
    /// Regression (blocker): the full app registers its handlers in `PocketDJApp.init`, before IntentServices
    /// exists. A handler registered then must answer once the backend appears: it is resolved per request,
    /// and this goes through the same router the wire uses.
    @MainActor
    func testHandlersRegisteredBeforeTheAppExistsAnswerOnceItDoes() async {
        let router = CLIAgentRouter(info: CLIAgentInfo(version: "test", build: "1", mode: "app"))
        CLIAgentBootstrap.controlBackend = nil
        CLIAgentBootstrap.registerHandlers(on: router, headless: false)
        let request = CLIRequest(command: "settings.get", args: ["keys": .array([.string("scratchEnabled")])])
        let before = await router.handle(request)
        XCTAssertEqual(before.error?.code, .appRequired, "no backend yet: the full app is still starting")

        let backend = FakeControlBackend()
        CLIAgentBootstrap.controlBackend = { backend }
        defer { CLIAgentBootstrap.controlBackend = nil }
        let after = await router.handle(request)
        XCTAssertTrue(after.ok, "the same registered handler answers once the app's backend exists")
    }
}
#endif
