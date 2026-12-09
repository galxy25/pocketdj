import Foundation

/// Installs/uninstalls the `pocketdj` command by symlinking into a user-chosen directory.
///
/// The link points at the tool INSIDE the app bundle (`<App>/Contents/Helpers/pocketdj`), so an app
/// update updates the CLI with no reinstall. Pure file logic over an injected `FileManager` — the
/// sandbox/open-panel/bookmark plumbing lives in `CommandLineToolSettingsView`.
struct CLIInstaller {
    static let linkName = "pocketdj"
    /// A link target must END with this to count as ours.
    static let targetSuffix = "/Contents/Helpers/pocketdj"

    let fileManager: FileManager
    /// `<Bundle.main>/Contents/Helpers/pocketdj`.
    let cliTarget: URL

    init(cliTarget: URL, fileManager: FileManager = .default) {
        self.cliTarget = cliTarget; self.fileManager = fileManager
    }

    static func embeddedTool(in bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Helpers/pocketdj")
    }

    enum State: Equatable {
        case notInstalled
        /// Our link, pointing at this app's tool.
        case installed
        /// Our link, pointing into a DIFFERENT (still existing) PocketDJ.app.
        case outOfDate(pointsTo: String)
        /// Our link, but its target is gone.
        case dangling(pointsTo: String)
        /// Something else is at that name (a regular file, or a link that isn't ours). Never overwritten.
        case foreign
    }

    enum InstallError: Error, Equatable, LocalizedError {
        case foreign(String)
        case missingTool(String)
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .foreign(let p): return "\(p) already exists and is not a PocketDJ link — it was left alone."
            case .missingTool(let p): return "The command-line tool is missing from this app (\(p))."
            case .failed(let m): return m
            }
        }
    }

    func linkURL(in dir: URL) -> URL { dir.appendingPathComponent(Self.linkName) }

    func state(in dir: URL) -> State {
        let link = linkURL(in: dir)
        guard let attrs = try? fileManager.attributesOfItem(atPath: link.path) else {
            // attributesOfItem follows nothing for the final component, so a dangling link still
            // reports; absence here means nothing is at the path.
            return .notInstalled
        }
        guard attrs[.type] as? FileAttributeType == .typeSymbolicLink,
              let dest = try? fileManager.destinationOfSymbolicLink(atPath: link.path) else { return .foreign }
        let absolute = dest.hasPrefix("/") ? dest
            : URL(fileURLWithPath: dir.path + "/" + dest).standardized.path
        guard absolute.hasSuffix(Self.targetSuffix) else { return .foreign }
        let exists = fileManager.fileExists(atPath: absolute)
        if absolute == cliTarget.path { return exists ? .installed : .dangling(pointsTo: absolute) }
        return exists ? .outOfDate(pointsTo: absolute) : .dangling(pointsTo: absolute)
    }

    /// Create (or atomically re-point) the link. Idempotent. Refuses to replace anything foreign.
    @discardableResult
    func install(into dir: URL) throws -> URL {
        guard fileManager.fileExists(atPath: cliTarget.path) else { throw InstallError.missingTool(cliTarget.path) }
        let link = linkURL(in: dir)
        if case .foreign = state(in: dir) { throw InstallError.foreign(link.path) }
        do { try fileManager.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { throw InstallError.failed("cannot create \(dir.path): \(error.localizedDescription)") }

        // Temp link + rename(2): the swap is atomic, so there is never a window with no command.
        let tmp = dir.appendingPathComponent(".\(Self.linkName).tmp.\(getpid())")
        try? fileManager.removeItem(at: tmp)
        do { try fileManager.createSymbolicLink(atPath: tmp.path, withDestinationPath: cliTarget.path) }
        catch { throw InstallError.failed("cannot write to \(dir.path): \(error.localizedDescription)") }
        guard rename(tmp.path, link.path) == 0 else {
            let e = errno
            try? fileManager.removeItem(at: tmp)
            throw InstallError.failed("cannot install into \(dir.path): \(String(cString: strerror(e)))")
        }
        return link
    }

    /// Removes the link ONLY when it is a symlink whose destination ends in `/Contents/Helpers/pocketdj`.
    func uninstall(from dir: URL) throws {
        switch state(in: dir) {
        case .notInstalled: return
        case .foreign: throw InstallError.foreign(linkURL(in: dir).path)
        case .installed, .outOfDate, .dangling:
            do { try fileManager.removeItem(at: linkURL(in: dir)) }
            catch { throw InstallError.failed("cannot remove \(linkURL(in: dir).path): \(error.localizedDescription)") }
        }
    }

    // MARK: Hints

    /// The one-liner automation can run from an unsandboxed shell (the sandboxed app can't write
    /// `~/.local/bin` silently). It obeys the installer's rule: a `pocketdj` that is not one of our
    /// links (a script, another program, a directory) is NEVER replaced, and `ln -n` stops a link
    /// to a directory from being followed. Wrapped in `sh -c` so it pastes into zsh, bash and fish
    /// alike; the tool path travels as `$1` so it needs no escaping inside the script.
    static func manualCommand(cli: URL) -> String {
        let script = [
            #"d="$HOME/.local/bin"; l="$d/pocketdj"; mkdir -p "$d" || exit 1;"#,
            #"if [ -e "$l" ] || [ -L "$l" ]; then case "$(readlink "$l")" in"#,
            #"*/Contents/Helpers/pocketdj) ;;"#,
            #"*) echo "refusing: $l exists and is not a PocketDJ link" >&2; exit 1;;"#,
            #"esac; fi;"#,
            #"ln -sfn "$1" "$l""#,
        ].joined(separator: " ")
        let quotedCLI = "'" + cli.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "sh -c '\(script)' sh \(quotedCLI)"
    }

    /// A PATH hint for the login shell, nil when `dir` is already on PATH.
    static func pathHint(shell: String?, dir: URL, pathEnv: String?, home: URL) -> String? {
        let onPath = (pathEnv ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)).standardizedFileURL.path }
            .contains(dir.standardizedFileURL.path)
        if onPath { return nil }
        var shown = dir.path
        if shown.hasPrefix(home.path + "/") { shown = "~" + shown.dropFirst(home.path.count) }
        let name = (shell as NSString?)?.lastPathComponent ?? ""
        if name == "fish" { return "fish_add_path \(shown)" }
        // `~` does not expand inside double quotes, so the zsh line spells it $HOME.
        let zshShown = shown.hasPrefix("~") ? "$HOME" + shown.dropFirst() : shown
        return "echo 'export PATH=\"\(zshShown):$PATH\"' >> ~/.zshrc"
    }
}
