import SwiftUI

/// Shown while Apple Music reports its privacy notice is unacknowledged. The writes it blocks are
/// KEPT (favorites stay pending, write-back jobs stay queued) and retry automatically when the app
/// returns to the foreground, so the only action is accepting the notice in the Music app.
struct AMSyncPrivacyBanner: View {
    private let notice = AMSyncNotice.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        if notice.privacyAckRequired {
            VStack(alignment: .leading, spacing: 8) {
                Label(notice.message, systemImage: "exclamationmark.shield")
                    .font(.callout)
                    .foregroundStyle(Theme.danger)
                    .accessibilityIdentifier("am-privacy-notice")
                #if os(iOS)
                Button("Open Music") { openURL(AMSyncNotice.openMusicURL) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("am-privacy-open-music")
                #endif
                Text("Nothing is lost — your changes are queued and will sync once you come back.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}
