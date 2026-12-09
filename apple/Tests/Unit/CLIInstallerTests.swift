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
        XCTAssertEqual(c, "mkdir -p ~/.local/bin && ln -sf '/Applications/PocketDJ.app/Contents/Helpers/pocketdj' ~/.local/bin/pocketdj")
        let q = CLIInstaller.manualCommand(cli: URL(fileURLWithPath: "/Users/o'brien/PocketDJ.app/Contents/Helpers/pocketdj"))
        XCTAssertTrue(q.contains("'\\''"))
    }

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
