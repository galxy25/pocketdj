#if os(macOS)
import SwiftUI
import AppKit

/// Settings ▸ Command-Line Tool (Mac only): install/uninstall the embedded `pocketdj` command,
/// show its state, and gate CLI access. See docs/design/pocketdj-cli.md.
///
/// The App Sandbox blocks silent writes to `~/.local/bin`, so "no sudo" means a folder the USER
/// grants through the open panel; a security-scoped bookmark remembers it for status/uninstall.
/// Automation that cannot click uses the copyable one-liner instead.
struct CommandLineToolSettingsSection: View {
    @Bindable var settings: SettingsStore

    @State private var status: Status = .unknown
    @State private var message: String?
    @State private var pathHint: String?

    struct Status: Equatable {
        var state: CLIInstaller.State?
        var directory: String?
        static let unknown = Status(state: nil, directory: nil)
    }

    private static let bookmarkKey = "pdj.cli.installDirBookmark"
    private var installer: CLIInstaller {
        CLIInstaller(cliTarget: CLIInstaller.embeddedTool(in: Bundle.main.bundleURL))
    }
    private var version: String {
        let i = Bundle.main.infoDictionary
        return "\(i?["CFBundleShortVersionString"] as? String ?? "?") (\(i?["CFBundleVersion"] as? String ?? "?"))"
    }

    var body: some View {
        Section {
            Toggle("Allow command-line control", isOn: Binding(
                get: { settings.cliAccessEnabled },
                set: { settings.setCLIAccess($0, source: .settings) }))   // a person's choice: records it
                .accessibilityIdentifier("settings-cli-enabled")
            if settings.cliAccessSource == SettingsStore.CLIAccessSource.terminal.rawValue, let at = settings.cliAccessSourceAt {
                // Turned on (or off) from Terminal: keep that visible so a change nobody made here is noticed.
                LabeledContent("Changed", value: "From Terminal on \(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened))")
                    .accessibilityIdentifier("settings-cli-source")
            }
            if let at = settings.cliTerminalEnableUnseenAt {
                // A Terminal run turned control on while nobody was looking. Stays until acknowledged.
                VStack(alignment: .leading, spacing: 6) {
                    Text("Command-line control was turned on from Terminal on \(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened)). If that was not you, switch it off above.")
                        .font(.caption)
                        .foregroundStyle(Theme.fgDim)
                    Button("Got it") { settings.acknowledgeTerminalEnable() }
                        .accessibilityIdentifier("settings-cli-ack-terminal")
                }
                .accessibilityIdentifier("settings-cli-terminal-notice")
            }
            LabeledContent("Status", value: statusText)
                .accessibilityIdentifier("settings-cli-status")
            if let dir = status.directory {
                LabeledContent("Installed in") { Text(dir).font(.caption.monospaced()).textSelection(.enabled) }
            }
            LabeledContent("Tool version", value: version)
            HStack {
                Button("Install…") { install() }
                    .accessibilityIdentifier("settings-cli-install")
                Button("Uninstall") { uninstall() }
                    .disabled(status.directory == nil || status.state == .notInstalled || status.state == nil)
                    .accessibilityIdentifier("settings-cli-uninstall")
                Button("Copy install command") { copyManual() }
                    .accessibilityIdentifier("settings-cli-copy")
            }
            if let message { Text(message).font(.caption).foregroundStyle(Theme.fgDim) }
            if let pathHint {
                LabeledContent("Add to PATH") { Text(pathHint).font(.caption.monospaced()).textSelection(.enabled) }
            }
        } header: {
            Text("Command-line tool")
        } footer: {
            Text("Installs a `pocketdj` command that links to the copy inside this app, so it updates with the app. "
                 + "It talks to PocketDJ over a private local socket, only for you, and never sees your Apple Music tokens. "
                 + "Install… asks you to pick the folder (default ~/.local/bin); no administrator password is needed.")
        }
        .onAppear { refresh() }
        .onChange(of: settings.cliAccessEnabled) { _, _ in refresh() }
        .onChange(of: settings.cliAccessSource) { _, _ in refresh() }
    }

    private var statusText: String {
        switch status.state {
        case nil: return "Not installed"
        case .notInstalled?: return "Not installed"
        case .installed?: return "Installed" + (settings.cliAccessEnabled ? "" : " (control is off)")
        case .outOfDate?: return "Out of date — points at another PocketDJ.app (reinstall)"
        case .dangling?: return "Broken link — reinstall"
        case .foreign?: return "A different `pocketdj` is in that folder"
        }
    }

    // MARK: Actions

    private func realHome() -> URL { CLIAgentBootstrap.realHome() }

    private func install() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Install"
        panel.message = "Choose a folder on your PATH for the pocketdj command (for example ~/.local/bin)."
        let local = realHome().appendingPathComponent(".local/bin")
        panel.directoryURL = FileManager.default.fileExists(atPath: local.path) ? local
            : (FileManager.default.fileExists(atPath: "/usr/local/bin") ? URL(fileURLWithPath: "/usr/local/bin") : realHome())
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let scoped = dir.startAccessingSecurityScopedResource()
        defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
        do {
            let link = try installer.install(into: dir)
            if let data = try? dir.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
            }
            settings.setCLIAccess(true, source: .settings)   // Install turns control on (a person's click)
            message = "Installed \(link.path)"
            pathHint = CLIInstaller.pathHint(shell: ProcessInfo.processInfo.environment["SHELL"] ?? loginShell(),
                                             dir: dir, pathEnv: nil, home: realHome())
        } catch {
            message = error.localizedDescription
        }
        refresh()
    }

    private func uninstall() {
        withInstallDir { dir in
            do { try installer.uninstall(from: dir); message = "Removed the pocketdj link." }
            catch { message = error.localizedDescription }
        }
        refresh()
    }

    private func copyManual() {
        let cmd = CLIInstaller.manualCommand(cli: CLIInstaller.embeddedTool(in: Bundle.main.bundleURL))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        message = "Copied. Paste it into a terminal (or give it to your automation) to install without the panel."
    }

    // MARK: Status

    private func refresh() {
        var next = Status.unknown
        withInstallDir { dir in
            next = Status(state: installer.state(in: dir), directory: dir.path)
        }
        status = next
    }

    private func withInstallDir(_ body: (URL) -> Void) {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let dir = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        let scoped = dir.startAccessingSecurityScopedResource()
        defer { if scoped { dir.stopAccessingSecurityScopedResource() } }
        body(dir)
    }

    private func loginShell() -> String? {
        guard let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell else { return nil }
        return String(cString: sh)
    }
}
#endif
