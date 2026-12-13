import SwiftUI

/// "Black artists only" in the menus (docs/design/black-artists-only.md). Collection ⋯ menus get
/// the switch, the not-loaded notice, and, only while the switch is on and the list has loaded,
/// the unresearched count with a "Research these" action. The Now Playing session toggle sits in
/// the Now Playing menu beside DJ Mode and Mix Mode.
struct BlackOnlyCollectionItems: View {
    enum Scope { case pocket(String), playlist(String) }
    let scope: Scope
    var idPrefix: String {
        switch scope {
        case .pocket: return "pocket"
        case .playlist: return "playlist"
        }
    }

    @Environment(CollectionsStore.self) private var collections
    @Environment(BlackArtistCredits.self) private var credits
    @Environment(RipsStore.self) private var rips
    @State private var researchNote: String?

    private var isOn: Bool {
        switch scope {
        case .pocket(let id): return collections.pocket(id)?.blackOnly == true
        case .playlist(let id): return collections.playlist(id)?.blackOnly == true
        }
    }

    private var songIds: [String] {
        switch scope {
        case .pocket(let id): return collections.songIds(forPocket: id)
        case .playlist(let id): return collections.songIds(forPlaylist: id)
        }
    }

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { on in
            switch scope {
            case .pocket(let id): collections.setBlackOnly(on, forPocket: id)
            case .playlist(let id): collections.setBlackOnly(on, forPlaylist: id)
            }
        })) { Label("Black artists only", systemImage: "person.fill") }
            .accessibilityIdentifier("\(idPrefix)-black-only")
        if isOn, !credits.loaded {
            Text("Black-artist list not loaded")
        }
        if isOn, credits.loaded {
            // Computed only while the switch is on: an off collection pays nothing here.
            let unresearched = BlackOnly.unresearched(ids: songIds,
                                                      songsById: collections.app?.songsById ?? [:],
                                                      credits: credits.snapshot)
            if unresearched.songs > 0 {
                Text("\(unresearched.songs) songs' artists not yet researched")
                Button {
                    research()
                } label: {
                    Label("Research these", systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("\(idPrefix)-black-research")
            }
        }
        if let researchNote {
            Text(researchNote)
        }
    }

    /// POST the unresearched artists (capped at 200 by the store) to the rip server.
    private func research() {
        let unresearched = BlackOnly.unresearched(ids: songIds,
                                                  songsById: collections.app?.songsById ?? [:],
                                                  credits: credits.snapshot)
        Task {
            if let queued = await rips.requestDescentResearch(artists: unresearched.artists) {
                researchNote = "Queued \(queued) artists for research"
            } else {
                researchNote = "Research request failed"
            }
        }
    }
}

/// "Black artists only" session toggle for Now Playing. Applies to every run until switched off (a
/// fresh run keeps it). Turning it on also trims the upcoming, non-black songs in the live queue.
/// Refusal feedback where the listener acted (Browse, Collections, Stem panel): the black-only notices shown as
/// a top banner, with a haptic on iOS. Bound to `playbackNotice`, so it clears with it.
struct BlackOnlyNoticeBanner: View {
    let sequencer: SetlistPlayer
    private static let texts = [SetlistPlayer.blackOnlyNotListedNotice, SetlistPlayer.blackOnlyRefusedNotice]

    var body: some View {
        if let text = sequencer.playbackNotice, Self.texts.contains(text) {
            Text(text)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.thinMaterial, in: Capsule())
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityIdentifier("blackOnlyBanner")
                .onAppear {
                    #if os(iOS)
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                    #endif
                }
        }
    }
}

struct BlackOnlyMenuToggle: View {
    @Environment(SetlistPlayer.self) private var sequencer
    @Environment(BlackArtistCredits.self) private var credits

    var body: some View {
        Toggle(isOn: Binding(get: { sequencer.blackOnlySession },
                             set: { sequencer.setBlackOnlySession($0) })) {
            Label("Black artists only", systemImage: "person.fill")
        }
        .accessibilityIdentifier("np-menu-black-only")
        if sequencer.blackOnlySession, !credits.loaded {
            Text("Black-artist list not loaded")
        }
    }
}
