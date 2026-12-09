#if os(macOS)
import XCTest
@testable import PocketDJ

/// The launch handshake between the `pocketdj` tool and the app (request file + enablement).
final class CLIAgentBootstrapTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pdjboot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func writeRequest(ageSeconds: TimeInterval = 0) throws {
        let f = CLIChannelPaths.headlessRequest(in: dir)
        try Data("x".utf8).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ageSeconds)], ofItemAtPath: f.path)
    }
    private var requestExists: Bool { FileManager.default.fileExists(atPath: CLIChannelPaths.headlessRequest(in: dir).path) }

    func testEnabledFileRoundTrip() {
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir), "absent = off")
        CLIAgentBootstrap.writeEnabled(true, in: dir)
        XCTAssertTrue(CLIAgentBootstrap.isEnabled(in: dir))
        CLIAgentBootstrap.writeEnabled(false, in: dir)
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir))
        try? Data("garbage".utf8).write(to: CLIChannelPaths.enabledFile(in: dir))
        XCTAssertFalse(CLIAgentBootstrap.isEnabled(in: dir), "unreadable = off")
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

    /// The headless agent hands over with `--pocketdj-ui`. It must force the normal UI and must NOT
    /// consume (or be bounced by) a `headless-request` a concurrent CLI call left behind.
    func testUIFlagForcesNormalModeWithoutConsumingTheRequest() throws {
        CLIAgentBootstrap.writeEnabled(true, in: dir)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.uiFlag], in: dir), .normal)
        XCTAssertTrue(requestExists, "left for whoever the CLI actually launched")
        // …and it beats the agent flag, so a hand-over can never loop back to headless.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag, CLIAgentBootstrap.uiFlag], in: dir), .normal)
        // Without the flag the fresh request still means headless.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .headless)
    }

    func testLaunchModeMatrix() throws {
        // Nothing asked → normal app.
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .normal)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: ["--other"], in: dir), .normal)
        // Asked but access is off → exit quietly (never a surprise UI).
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag], in: dir), .exitQuietly)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .exitQuietly)
        XCTAssertFalse(requestExists, "consumed even when refused")
        // Access on → headless, via flag or via request file.
        CLIAgentBootstrap.writeEnabled(true, in: dir)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [CLIAgentBootstrap.agentFlag], in: dir), .headless)
        try writeRequest()
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .headless)
        // A stale request with access on is just a normal launch.
        try writeRequest(ageSeconds: 600)
        XCTAssertEqual(CLIAgentBootstrap.launchMode(argv: [], in: dir), .normal)
    }
}
#endif
