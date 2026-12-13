import XCTest
@testable import PocketDJ

final class CLISetupPlanTests: XCTestCase {
    private let app = URL(fileURLWithPath: "/Applications/PocketDJ.app")
    private let cli = URL(fileURLWithPath: "/Applications/PocketDJ.app/Contents/Helpers/pocketdj")

    private func facts(enabled: Bool = true, disabledAt: Double? = nil, link: CLILinkState = .installed,
                       auth: String? = "authorized", subscription: Bool? = true, onboarding: Bool? = true) -> CLISetupFacts {
        CLISetupFacts(accessEnabled: enabled, userDisabledAt: disabledAt, linkState: link,
                      appleMusicAuthorization: auth, canPlayCatalog: subscription, onboardingComplete: onboarding,
                      consoleSession: true, screenLocked: false, appURL: app, cliURL: cli)
    }

    private func step(_ id: String, _ f: CLISetupFacts) -> CLISetupStep? {
        CLISetupPlan.steps(f).first { $0.id == id }
    }

    func testEverythingDoneLeavesNothingPending() {
        XCTAssertEqual(CLISetupPlan.pending(facts()), [])
        XCTAssertEqual(CLISetupPlan.instructions(facts()), "PocketDJ is set up for command-line control.")
    }

    func testAccessOffGivesTheEnableCommandAndNoHumanStep() throws {
        let s = try XCTUnwrap(step("cli_access", facts(enabled: false, link: .installed)))
        XCTAssertFalse(s.done)
        XCTAssertFalse(s.human)
        XCTAssertEqual(s.command, CLIInstallCommands.enableCommand(app: app))
        XCTAssertTrue(s.command?.contains("--pocketdj-enable-cli") == true)
    }

    func testAPersonTurnedAccessOffNeedsAPerson() throws {
        let s = try XCTUnwrap(step("cli_access", facts(enabled: false, disabledAt: 1)))
        XCTAssertTrue(s.human)
        XCTAssertNil(s.command, "a Terminal turn-on would be refused, so no command is offered")
    }

    func testLinkIsOptionalAndNeverBlocks() throws {
        let s = try XCTUnwrap(step("cli_link", facts(link: .notInstalled)))
        XCTAssertTrue(s.optional)
        XCTAssertNotNil(s.command)
        XCTAssertEqual(CLISetupPlan.pending(facts(link: .notInstalled)), [])
    }

    func testNotDeterminedNeedsOneClickAndNamesTheCommand() throws {
        let s = try XCTUnwrap(step("apple_music_authorization", facts(auth: "notDetermined", subscription: nil)))
        XCTAssertTrue(s.human)
        XCTAssertEqual(s.command, "pocketdj app authorize-music")
        XCTAssertTrue(s.action.contains("one click"))
    }

    func testDeniedPointsAtSystemSettings() throws {
        let s = try XCTUnwrap(step("apple_music_denied", facts(auth: "denied")))
        XCTAssertTrue(s.human)
        XCTAssertTrue(s.action.contains("System Settings"))
    }

    func testUnknownAppAnswerSuggestsStatus() throws {
        let s = try XCTUnwrap(step("apple_music_authorization", facts(auth: nil, subscription: nil, onboarding: nil)))
        XCTAssertFalse(s.done)
        XCTAssertEqual(s.command, "pocketdj status")
    }

    func testSubscriptionAndOnboardingAreHumanFacts() throws {
        let sub = try XCTUnwrap(step("subscription", facts(subscription: false)))
        XCTAssertTrue(sub.human)
        XCTAssertFalse(sub.done)
        let onb = try XCTUnwrap(step("onboarding", facts(onboarding: false)))
        XCTAssertTrue(onb.human)
        XCTAssertTrue(CLISetupPlan.pending(facts(onboarding: false)).contains { $0.id == "onboarding" })
    }

    func testInstructionsListExactCommandsForAutomatableSteps() {
        let text = CLISetupPlan.instructions(facts(enabled: false))
        XCTAssertTrue(text.contains("run: '/Applications/PocketDJ.app/Contents/MacOS/PocketDJ' --pocketdj-enable-cli"))
    }

    func testJSONShape() {
        let steps = CLISetupPlan.json(facts(enabled: false))["steps"]?.arrayValue ?? []
        XCTAssertFalse(steps.isEmpty)
        for s in steps {
            XCTAssertNotNil(s["id"]?.stringValue)
            XCTAssertNotNil(s["done"]?.boolValue)
            XCTAssertNotNil(s["human"]?.boolValue)
            XCTAssertNotNil(s["action"]?.stringValue)
        }
    }

    func testLinkProbeReportsInstalledForeignAndMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkprobe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("PocketDJ.app/Contents/Helpers/pocketdj")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: target.path, contents: Data("x".utf8))
        let link = dir.appendingPathComponent("bin/pocketdj")
        XCTAssertEqual(CLILinkProbe.state(link: link, cliTarget: target), .notInstalled)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        XCTAssertEqual(CLILinkProbe.state(link: link, cliTarget: target), .installed)
        try FileManager.default.removeItem(at: link)
        try "#!/bin/sh\n".write(to: link, atomically: true, encoding: .utf8)
        XCTAssertEqual(CLILinkProbe.state(link: link, cliTarget: target), .foreign)
    }

    func testLinkCommandQuotesThePathAndRefusesForeignFiles() {
        let cmd = CLIInstallCommands.linkCommand(cli: URL(fileURLWithPath: "/Applications/Pocket's DJ.app/Contents/Helpers/pocketdj"))
        XCTAssertTrue(cmd.contains("refusing:"))
        XCTAssertTrue(cmd.hasSuffix("'/Applications/Pocket'\\''s DJ.app/Contents/Helpers/pocketdj'"))
    }
}
