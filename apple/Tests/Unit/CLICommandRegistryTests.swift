import XCTest
@testable import PocketDJ

final class CLICommandRegistryTests: XCTestCase {
    private let registry = CLICommandRegistry()

    func testResolvesEveryRegisteredCommand() {
        for c in CLICommandRegistry.all {
            let hit = registry.resolve(c.path + ["--x"])
            XCTAssertTrue(hit?.0 == c, "\(c.path)")
            XCTAssertEqual(hit?.rest, ["--x"])
        }
    }

    func testUnknownAndPartialPathsDoNotResolve() {
        XCTAssertNil(registry.resolve([]))
        XCTAssertNil(registry.resolve(["nope"]))
        XCTAssertNil(registry.resolve(["library"]))
        XCTAssertNil(registry.resolve(["--json", "status"]))   // globals are stripped before resolve
    }

    func testPathsAreUniqueAndWireNamesDotted() {
        XCTAssertTrue(registry.hasUniquePaths)
        XCTAssertEqual(LibraryAddCommand.wireCommand, "library.add")
        XCTAssertEqual(SearchCommand.wireCommand, "search")
    }

    func testDuplicatePathIsDetected() {
        let dup = CLICommandRegistry(commands: [StatusCommand.self, StatusCommand.self])
        XCTAssertFalse(dup.hasUniquePaths)
    }

    func testLongestPrefixWins() {
        enum Short: CLICommand {
            static let path = ["a"]; static let summary = "short"
            static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }
            static func render(_ r: CLIResponse) -> String { "" }
        }
        enum Long: CLICommand {
            static let path = ["a", "b"]; static let summary = "long"
            static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { nil }
            static func render(_ r: CLIResponse) -> String { "" }
        }
        let r = CLICommandRegistry(commands: [Short.self, Long.self])
        XCTAssertTrue(r.resolve(["a", "b", "c"])?.0 == Long.self)
        XCTAssertEqual(r.resolve(["a", "b", "c"])?.rest, ["c"])
        XCTAssertTrue(r.resolve(["a", "c"])?.0 == Short.self)
    }

    /// A NEW command needs nothing but its type: parsing, help and request building all work.
    func testAddingACommandNeedsOnlyItsType() throws {
        enum Ping: CLICommand {
            static let path = ["ping"]; static let summary = "reply pong"
            static let options = [CLIOptionSpec("times", .value, "how many")]
            static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
                CLIRequest(command: wireCommand, args: ["times": .string(inv.value("times") ?? "1")])
            }
            static func render(_ r: CLIResponse) -> String { "pong" }
        }
        let reg = CLICommandRegistry(commands: CLICommandRegistry.all + [Ping.self])
        let inv = try CLIArgumentParser.parse(["ping", "--times", "3"], registry: reg)
        XCTAssertEqual(inv.commandID, "ping")
        XCTAssertEqual(try Ping.request(inv, stdin: { [] })?.string("times"), "3")
        XCTAssertTrue(reg.helpText().contains("ping"))
        XCTAssertTrue(reg.helpText(topic: ["ping"]).contains("--times"))
    }

    func testHelpListsEveryCommandAndExitCodes() {
        let text = registry.helpText()
        for c in CLICommandRegistry.all {
            XCTAssertTrue(text.contains(c.path.joined(separator: " ")), "\(c.path)")
            XCTAssertTrue(text.contains(c.summary), "\(c.path)")
        }
        XCTAssertTrue(text.contains("exit codes"))
        XCTAssertTrue(text.contains("--json"))
    }

    func testCommandHelpAndGroupHelp() {
        let one = registry.helpText(topic: ["library", "add"])
        XCTAssertTrue(one.contains("--from-file"))
        XCTAssertTrue(one.contains("--force"))
        let group = registry.helpText(topic: ["library"])
        XCTAssertTrue(group.contains("library add"))
        XCTAssertTrue(group.contains("library has"))
        XCTAssertFalse(group.contains("pocketdj search"))
        // Unknown topic falls back to the overview.
        XCTAssertTrue(registry.helpText(topic: ["zzz"]).contains("commands:"))
    }

    func testVersionDoesNotLaunchTheAgent() {
        XCTAssertFalse(VersionCommand.launchesAgent)
        XCTAssertTrue(StatusCommand.launchesAgent)
        XCTAssertTrue(LibraryAddCommand.launchesAgent)
    }
}
