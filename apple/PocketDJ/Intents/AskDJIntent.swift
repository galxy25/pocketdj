import Foundation
import AppIntents

/// "Ask the DJ in PocketDJ" → Siri asks "What should I play?" → the answer goes to `DJRequestResolver`
/// (through `IntentServices.askDJ`). Plays one album, song, artist or playlist, or asks which one.
///
/// Free text cannot sit inside a Siri phrase, so the request is a String parameter that Siri asks for.
/// It is an `AudioPlaybackIntent`, so it runs in the app process without foregrounding the UI.
/// Create Pocket keeps its own intent type (`CreatePocketIntent`) and stays in Shortcuts.
struct AskDJIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Ask the DJ"
    static let description = IntentDescription("""
        Plays what you ask for: an album, song, artist or playlist, with an optional time such as \
        “I added a few weeks ago”. When it isn't sure which one you mean, it asks instead of playing.
        """)

    @Parameter(title: "Request",
               description: "What to play, e.g. “that K le Maestro album I added a few weeks ago”.",
               requestValueDialog: "What should I play?")
    var request: String

    static var parameterSummary: some ParameterSummary {
        Summary("Ask the DJ to play \(\.$request)")
    }

    @Dependency private var services: IntentServices

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw $request.needsValueError("What should I play?")
        }
        switch try await services.askDJ(trimmed) {
        case .played(let name):
            return .result(dialog: "Playing \(name).")
        case .asked(let line):
            return .result(dialog: "\(line)")
        }
    }
}
