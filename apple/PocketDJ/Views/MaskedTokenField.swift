#if os(iOS) || os(macOS)
import SwiftUI

/// A server token: masked, so a screen share or a screenshot can't leak it. The eye shows it for editing
/// (iOS clears a secure field on the first edit).
struct MaskedTokenField: View {
    let title: String
    @Binding var text: String
    let identifier: String
    @State private var shown = false

    var body: some View {
        HStack {
            Group {
                if shown { TextField(title, text: $text) } else { SecureField(title, text: $text) }
            }
            .pocketField()
            #if os(iOS)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            #endif
            .accessibilityIdentifier(identifier)
            Button { shown.toggle() } label: { Image(systemName: shown ? "eye.slash" : "eye") }
                .buttonStyle(.borderless)
                .accessibilityLabel(shown ? "Hide token" : "Show token")
        }
        .onDisappear { shown = false }
    }
}
#endif
