import SwiftUI

/// The Black artists only and Clean versions only chips (np-filters §4). Shown in the Now Playing shuffle / repeat
/// row. Inline when the row has room, otherwise on its own row beneath it. All state comes from
/// `SetlistPlayer.listeningFilterStatus`; the chips only ask the player to change it.
struct ListeningFilterChips: View {
    @Environment(SetlistPlayer.self) private var sequencer

    var body: some View {
        let status = sequencer.listeningFilterStatus
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("Only")
                    .font(.caption2)
                    .foregroundStyle(Theme.fgDim)
                    .accessibilityHidden(true)
                blackChip(status.black)
                cleanChip(status.clean)
            }
            if let problem = status.problem {
                problemLine(problem)
            }
        }
        .disabled(!status.hasSession)
        .opacity(status.hasSession ? 1 : 0.5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("np-filter-chips")
    }

    // MARK: Chips

    private func blackChip(_ one: ListeningFilterStatus.One) -> some View {
        let on = one.on
        return chip(
            title: "Black artists",
            icon: on ? "person.fill" : "person",
            on: on,
            fromPlaylist: one.fromPlaylist,
            help: "Plays only songs by artists on the Black artists list. Starts with the next song.",
            identifier: "np-filter-black"
        ) {
            Task { await sequencer.requestBlackOnly(!on) }
        }
    }

    private func cleanChip(_ one: ListeningFilterStatus.One) -> some View {
        let on = one.on
        return chip(
            title: "Clean",
            icon: on ? "c.square.fill" : "c.square",
            on: on,
            fromPlaylist: one.fromPlaylist,
            help: "Plays the clean version of explicit songs and leaves out the ones that have none. Starts with the next song.",
            identifier: "np-filter-clean"
        ) {
            sequencer.setCleanOnlySession(!on)
        }
    }

    private func chip(title: String, icon: String, on: Bool, fromPlaylist: Bool, help: String,
                      identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
                if fromPlaylist {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 9))
                        .accessibilityHidden(true)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(on ? Theme.accent : Theme.fgDim)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(Capsule().fill(on ? Theme.accent.opacity(0.18) : Theme.bgOverlay))
            .overlay(Capsule().stroke(on ? Theme.accent : Theme.border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title + " only")
        .accessibilityValue(fromPlaylist ? "\(on ? "On" : "Off"), set by playlist" : (on ? "On" : "Off"))
        .accessibilityHint(help)
        .accessibilityIdentifier(identifier)
    }

    // MARK: Problem line

    @ViewBuilder private func problemLine(_ problem: FilterProblem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Theme.accent2)
                .accessibilityHidden(true)
            Text(problemText(problem))
                .font(.caption)
                .foregroundStyle(Theme.fg)
                .multilineTextAlignment(.leading)
            if problem == .nothingLeft {
                Button("Undo") { sequencer.undoFilterProblem() }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("np-filter-undo")
            }
        }
        .accessibilityIdentifier("np-filter-problem")
    }

    private func problemText(_ problem: FilterProblem) -> String {
        switch problem {
        case .nothingLeft:
            return "Nothing else in this queue matches. Music stops after this song."
        case .listDidNotLoad:
            return "Couldn't load the Black artists list, so the filter stayed off. Try again when you're online."
        }
    }
}
