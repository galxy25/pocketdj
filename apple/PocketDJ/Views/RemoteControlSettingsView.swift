#if os(iOS) || os(macOS)
import SwiftUI

/// Settings ▸ Remote control: allow it, pair a remote (compare a number, tap Allow), remove one.
struct RemoteControlSettingsSection: View {
    @AppStorage(RemoteControlServer.enabledKey) private var allowed = false
    private var server: RemoteControlServer { .shared }

    var body: some View {
        Section {
            Toggle("Allow remote control", isOn: Binding(get: { allowed }, set: { on in
                allowed = on
                server.setEnabled(on)
                if on, server.clients.isEmpty { server.openPairing() }
            }))
            .accessibilityIdentifier("settings-remote-enabled")

            if allowed {
                if case .failed = server.state {
                    Text("Remotes can’t connect right now. Check that PocketDJ may use the local network in the system’s Privacy settings.")
                        .font(.caption).foregroundStyle(Theme.fgDim)
                }
                if server.isHidden {
                    Text("Remotes can’t find this device by itself. Check that PocketDJ may use the local network in the system’s Privacy settings.")
                        .font(.caption).foregroundStyle(Theme.fgDim)
                }
                if server.state == .ready, let port = server.port {
                    // Re-read now and then: joining a network or turning on the hotspot changes it.
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        let list = LocalAddresses.current().map { port == StreamRemoteWire.defaultPort ? $0 : "\($0):\(port)" }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(list.isEmpty ? "No local network. Join Wi-Fi or turn on the hotspot." : "Address: " + list.joined(separator: " or "))
                                .textSelection(.enabled)
                                .accessibilityIdentifier("settings-remote-address")
                            if !list.isEmpty {
                                Text("If the remote can’t find this device, add --host and this address to its command.")
                                    .foregroundStyle(Theme.fgDim)
                            }
                        }
                        .font(.caption)
                    }
                }
                if let p = server.pending {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("“\(p.clientName)” wants to control playback here.")
                        Text(p.code.prefix(3) + " " + p.code.suffix(3))
                            .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                            .accessibilityLabel(p.code.map(String.init).joined(separator: " "))
                            .accessibilityIdentifier("settings-remote-code")
                        Text("Allow it only if the remote shows the same number.")
                            .font(.caption).foregroundStyle(Theme.fgDim)
                        HStack {
                            Button("Don’t Allow", role: .cancel) { server.decide(p.id, allow: false) }
                                .buttonStyle(.bordered)
                                .accessibilityIdentifier("settings-remote-deny")
                            Button("Allow") { server.decide(p.id, allow: true) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("settings-remote-allow")
                        }
                    }
                } else if server.pairingOpenUntil != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Waiting for a remote. On the other Mac, run: pocketdj remote pair")
                        Spacer()
                        Button("Cancel") { server.closePairing() }.buttonStyle(.borderless)
                    }
                    .accessibilityIdentifier("settings-remote-waiting")
                } else {
                    Button("Pair a Remote…") { server.openPairing() }
                        .accessibilityIdentifier("settings-remote-pair")
                }
                ForEach(server.clients) { c in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(c.name)
                            Text("Paired \(Date(timeIntervalSince1970: c.pairedAt).formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(Theme.fgDim)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) { server.remove(c) }.buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text("Remote control")
        } footer: {
            Text("Lets a Mac you pair start your collections, skip, pause, and switch Mix and DJ mode here over the local network. "
                 + "It can’t change your library or see your account.")
        }
        .onDisappear { server.closePairing() }
    }
}
#endif
