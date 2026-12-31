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

    private var isOn: Bool { scope.isOn(collections) }

    private var songIds: [String] {
        switch scope {
        case .pocket(let id): return collections.songIds(forPocket: id)
        case .playlist(let id): return collections.songIds(forPlaylist: id)
        }
    }

    var body: some View {
        Toggle(isOn: scope.binding(collections)) { Label("Black artists only", systemImage: "person.fill") }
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

@MainActor
extension BlackOnlyCollectionItems.Scope {
    /// Reads the collection's Black-only flag. The one read both the ⋯ menu switch and the
    /// toolbar toggle use, so the two can never disagree about what "on" means.
    func isOn(_ collections: CollectionsStore) -> Bool {
        switch self {
        case .pocket(let id): return collections.pocket(id)?.blackOnly == true
        case .playlist(let id): return collections.playlist(id)?.blackOnly == true
        }
    }

    /// Writes the flag through the store's setters. Nothing else runs on toggle (no credit load,
    /// no research), so the menu switch and the toolbar toggle share this exact path.
    func setOn(_ on: Bool, _ collections: CollectionsStore) {
        switch self {
        case .pocket(let id): collections.setBlackOnly(on, forPocket: id)
        case .playlist(let id): collections.setBlackOnly(on, forPlaylist: id)
        }
    }

    /// A two-way binding over `isOn` / `setOn`, for any control that flips the flag.
    func binding(_ collections: CollectionsStore) -> Binding<Bool> {
        Binding(get: { isOn(collections) }, set: { setOn($0, collections) })
    }
}

/// "Black artists only" session toggle for Now Playing. Applies to every run until switched off (a
/// fresh run keeps it). Turning it on also trims the upcoming, non-black songs in the live queue.
/// Refusal feedback where the listener acted (Browse, Collections, Stem panel): the black-only notices as a
/// top banner, with a haptic on iOS. Bound to `playbackNotice`, so it clears with it. It never takes touches
/// (`allowsHitTesting(false)`), and the transition is animated by the value it watches. The notice also shows
/// on the Now Playing panel; the banner is kept on every surface because the panel's visibility isn't
/// reliably knowable from the app root, so suppressing it would be fragile.
struct BlackOnlyNoticeBanner: View {
    let sequencer: SetlistPlayer
    private static let texts = [SetlistPlayer.blackOnlyNotListedNotice, SetlistPlayer.blackOnlyRefusedNotice]

    var body: some View {
        let text = sequencer.playbackNotice.flatMap { Self.texts.contains($0) ? $0 : nil }
        ZStack(alignment: .top) {
            if let text {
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
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(.easeInOut(duration: 0.2), value: text)
        .allowsHitTesting(false)
    }
}

struct BlackOnlyMenuToggle: View {
    @Environment(SetlistPlayer.self) private var sequencer
    @Environment(BlackArtistCredits.self) private var credits

    var body: some View {
        Toggle(isOn: Binding(get: { sequencer.blackOnlyActive(sourceSetlistId: sequencer.sourceSetlistId) },
                             set: { on in Task { await sequencer.requestBlackOnly(on) } })) {
            Label("Black artists only", systemImage: "person.fill")
        }
        .accessibilityIdentifier("np-menu-black-only")
        if sequencer.blackOnlyActive(sourceSetlistId: sequencer.sourceSetlistId), !credits.loaded {
            Text("Black-artist list not loaded")
        }
    }
}
