import XCTest
@testable import PocketDJ

final class CLIInstallerTests: XCTestCase {

    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("pdjinst-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    /// A fake `<name>.app/Contents/Helpers/pocketdj`.
    private func makeApp(_ name: String = "PocketDJ.app") throws -> URL {
        let tool = root.appendingPathComponent("\(name)/Contents/Helpers/pocketdj")
        try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: tool.path, contents: Data("#!/bin/sh\n".utf8))
        return tool
    }
    private func binDir() -> URL { root.appendingPathComponent("home/.local/bin", isDirectory: true) }

    func testNotInstalledThenInstallCreatesDirectoryAndLink() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        XCTAssertEqual(inst.state(in: binDir()), .notInstalled)
        let link = try inst.install(into: binDir())
        XCTAssertEqual(link.lastPathComponent, "pocketdj")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), tool.path)
        XCTAssertEqual(inst.state(in: binDir()), .installed)
    }

    func testReinstallIsIdempotentAndLeavesNoTempFiles() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try inst.install(into: binDir())
        try inst.install(into: binDir())
        XCTAssertEqual(inst.state(in: binDir()), .installed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: binDir().path), ["pocketdj"])
    }

    func testOutOfDateWhenLinkPointsAtAnotherApp() throws {
        let old = try makeApp("Old/PocketDJ.app")
        let new = try makeApp("New/PocketDJ.app")
        try CLIInstaller(cliTarget: old, fileManager: fm).install(into: binDir())
        let inst = CLIInstaller(cliTarget: new, fileManager: fm)
        XCTAssertEqual(inst.state(in: binDir()), .outOfDate(pointsTo: old.path))
        try inst.install(into: binDir())                      // re-point
        XCTAssertEqual(inst.state(in: binDir()), .installed)
    }

    func testDanglingWhenTargetDisappears() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try inst.install(into: binDir())
        try fm.removeItem(at: tool)
        XCTAssertEqual(inst.state(in: binDir()), .dangling(pointsTo: tool.path))
        // A dangling link of ours is still removable.
        try inst.uninstall(from: binDir())
        XCTAssertEqual(inst.state(in: binDir()), .notInstalled)
    }

    func testForeignRegularFileIsNeverOverwrittenOrRemoved() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try fm.createDirectory(at: binDir(), withIntermediateDirectories: true)
        let other = binDir().appendingPathComponent("pocketdj")
        try Data("mine".utf8).write(to: other)
        XCTAssertEqual(inst.state(in: binDir()), .foreign)
        XCTAssertThrowsError(try inst.install(into: binDir())) { XCTAssertEqual(($0 as? CLIInstaller.InstallError), .foreign(other.path)) }
        XCTAssertThrowsError(try inst.uninstall(from: binDir()))
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "mine")
    }

    func testForeignSymlinkIsNotOurs() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try fm.createDirectory(at: binDir(), withIntermediateDirectories: true)
        let elsewhere = root.appendingPathComponent("homebrew/bin/pocketdj")
        try fm.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: elsewhere.path, contents: Data())
        try fm.createSymbolicLink(atPath: binDir().appendingPathComponent("pocketdj").path, withDestinationPath: elsewhere.path)
        XCTAssertEqual(inst.state(in: binDir()), .foreign)
        XCTAssertThrowsError(try inst.install(into: binDir()))
        XCTAssertThrowsError(try inst.uninstall(from: binDir()))
        XCTAssertTrue(fm.fileExists(atPath: elsewhere.path))
    }

    func testUninstallRemovesOnlyTheLink() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try inst.install(into: binDir())
        let neighbour = binDir().appendingPathComponent("other-tool")
        fm.createFile(atPath: neighbour.path, contents: Data())
        try inst.uninstall(from: binDir())
        XCTAssertEqual(inst.state(in: binDir()), .notInstalled)
        XCTAssertTrue(fm.fileExists(atPath: neighbour.path))
        XCTAssertTrue(fm.fileExists(atPath: tool.path), "the tool inside the app is never touched")
        try inst.uninstall(from: binDir())                    // idempotent
    }

    func testInstallRefusesWhenToolMissing() {
        let inst = CLIInstaller(cliTarget: root.appendingPathComponent("Nope.app/Contents/Helpers/pocketdj"), fileManager: fm)
        XCTAssertThrowsError(try inst.install(into: binDir())) {
            guard case CLIInstaller.InstallError.missingTool = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(fm.fileExists(atPath: binDir().path), "nothing is created on a refused install")
    }

    func testRelativeLinkResolvesAgainstItsDirectory() throws {
        let tool = try makeApp()
        let inst = CLIInstaller(cliTarget: tool, fileManager: fm)
        try fm.createDirectory(at: binDir(), withIntermediateDirectories: true)
        // A relative link of ours that points somewhere that exists, but is not this app → outOfDate.
        let other = try makeApp("Other/PocketDJ.app")
        let rel = try XCTUnwrap(other.path.range(of: root.path)).upperBound
        try fm.createSymbolicLink(atPath: binDir().appendingPathComponent("pocketdj").path,
                                  withDestinationPath: "../../.." + String(other.path[rel...]))
        let expected = URL(fileURLWithPath: binDir().path + "/../../.." + String(other.path[rel...])).standardized.path
        XCTAssertEqual(inst.state(in: binDir()), .outOfDate(pointsTo: expected))
    }

    // MARK: hints

    func testManualCommandQuotesThePath() {
        let c = CLIInstaller.manualCommand(cli: URL(fileURLWithPath: "/Applications/PocketDJ.app/Contents/Helpers/pocketdj"))
        XCTAssertTrue(c.hasPrefix("sh -c '"))
        XCTAssertTrue(c.hasSuffix(" sh '/Applications/PocketDJ.app/Contents/Helpers/pocketdj'"))
        XCTAssertTrue(c.contains("ln -sfn"), "-n: never follow a link to a directory")
        XCTAssertFalse(c.contains("ln -sf '"), "no unconditional ln -sf")
        let q = CLIInstaller.manualCommand(cli: URL(fileURLWithPath: "/Users/o'brien/PocketDJ.app/Contents/Helpers/pocketdj"))
        XCTAssertTrue(q.contains("'\\''"))
    }

    #if os(macOS)
    /// Runs the real one-liner in a scratch HOME. Finding: `ln -sf` replaced a foreign `pocketdj`
    /// (or planted a link INSIDE a directory) that the Install button would have refused.
    private func runManual(home: URL, cli: String) throws -> (status: Int32, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", CLIInstaller.manualCommand(cli: URL(fileURLWithPath: cli))]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let e = Pipe(); p.standardError = e; p.standardOutput = Pipe()
        try p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testManualCommandNeverOverwritesAForeignPocketdj() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/tmp/pdjhome-\(UInt32.random(in: 0...999_999))")
        defer { try? fm.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        let link = bin.appendingPathComponent("pocketdj")
        let cli = "/Applications/PocketDJ.app/Contents/Helpers/pocketdj"

        // Fresh: installs.
        XCTAssertEqual(try runManual(home: home, cli: cli).status, 0)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), cli)
        // Our own (older) link: re-pointed.
        let newer = "/Applications/PocketDJ 2.app/Contents/Helpers/pocketdj"
        XCTAssertEqual(try runManual(home: home, cli: newer).status, 0)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), newer)

        // A regular file (someone's script): refused, untouched.
        try fm.removeItem(at: link)
        try Data("#!/bin/sh\necho mine\n".utf8).write(to: link)
        let r = try runManual(home: home, cli: cli)
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(r.err.contains("refusing"))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "#!/bin/sh\necho mine\n")

        // A foreign symlink: refused.
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
        XCTAssertNotEqual(try runManual(home: home, cli: cli).status, 0)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "/usr/bin/true")

        // A directory (or a link to one): refused and nothing planted inside it.
        try fm.removeItem(at: link)
        try fm.createDirectory(at: link, withIntermediateDirectories: true)
        XCTAssertNotEqual(try runManual(home: home, cli: cli).status, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: link.path), [])
        try fm.removeItem(at: link)
        let target = home.appendingPathComponent("somedir")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        XCTAssertNotEqual(try runManual(home: home, cli: cli).status, 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: target.path), [])
    }

    func testManualCommandHandlesAnApostropheInTheToolPath() throws {
        let home = URL(fileURLWithPath: "/tmp/pdjhome-\(UInt32.random(in: 0...999_999))")
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = "/Users/o'brien/PocketDJ.app/Contents/Helpers/pocketdj"
        XCTAssertEqual(try runManual(home: home, cli: cli).status, 0)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: home.appendingPathComponent(".local/bin/pocketdj").path), cli)
    }
    #endif

    func testPathHints() {
        let home = URL(fileURLWithPath: "/Users/x")
        let dir = URL(fileURLWithPath: "/Users/x/.local/bin")
        XCTAssertEqual(CLIInstaller.pathHint(shell: "/opt/homebrew/bin/fish", dir: dir, pathEnv: "/usr/bin", home: home),
                       "fish_add_path ~/.local/bin")
        XCTAssertEqual(CLIInstaller.pathHint(shell: "/bin/zsh", dir: dir, pathEnv: "/usr/bin", home: home),
                       "echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc")
        XCTAssertNil(CLIInstaller.pathHint(shell: "/bin/zsh", dir: dir, pathEnv: "/usr/bin:/Users/x/.local/bin", home: home))
        XCTAssertEqual(CLIInstaller.pathHint(shell: nil, dir: URL(fileURLWithPath: "/usr/local/bin"), pathEnv: "/usr/bin", home: home),
                       "echo 'export PATH=\"/usr/local/bin:$PATH\"' >> ~/.zshrc")
    }
}
