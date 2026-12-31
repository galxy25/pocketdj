import SwiftUI

// ============================================================================
// MARK: - Duplicates: what the Playlists tab holds
// ============================================================================
//
// The coordinator owns the list's sections, the sheets and the short messages. The finder runs off the main actor on
// copies of the store's arrays, once per change (`reload`), and a late result is dropped when a newer one started.
// Nothing here is called from a view body.

@MainActor
@Observable
final class DuplicatesCoordinator {
    private(set) var sections: [DuplicateListSection] = []
    /// Items that need a look (To review). Drives the "N to review" row; zero hides it.
    private(set) var reviewCount = 0

    var showList = false
    var compareGroup: DuplicateGroup?
    /// A one-line message, shown as an alert. Set whenever an action has nothing to do, so it is never silent.
    var note: String?

    /// A group chosen in the list. Compare opens once the list has gone, so the two sheets never stack.
    private var pendingCompare: DuplicateGroup?
    private var generation = 0

    /// Rebuilds the sections from copies of the store's arrays. The work runs off the main actor.
    func reload(playlists: [Playlist], pockets: [Pocket], conflicts: [SyncJSON]) {
        generation += 1
        let current = generation
        let nowMs = Date().timeIntervalSince1970 * 1000
        Task {
            let built = await Task.detached(priority: .utility) { () -> [DuplicateListSection] in
                let groups = DuplicateFinder.groups(playlists: playlists, pockets: pockets, conflicts: conflicts, nowMs: nowMs)
                let replaced = DuplicateFinder.replaced(conflicts: conflicts, nowMs: nowMs)
                return DuplicateList.sections(groups: groups, replaced: replaced)
            }.value
            guard current == self.generation else { return }
            self.sections = built
            self.reviewCount = built.first { $0.kind == .toReview }?.items.count ?? 0
        }
    }

    func openList() {
        showList = true
    }

    /// Called when the list sheet has gone: opens the Compare sheet for the chosen group, if any.
    func listDismissed() {
        guard let group = pendingCompare else { return }
        pendingCompare = nil
        compareGroup = group
    }

    /// A row in the list was tapped.
    func open(_ item: DuplicateListItem, store: DuplicateCompareStore) {
        if let group = item.group {
            choose(group)
            return
        }
        guard let version = item.version else { return }
        if let group = replacedGroup(version, store: store) {
            choose(group)
        } else {
            note = "This playlist is no longer in your library, so there is no other version to compare it with."
        }
    }

    /// "Compare versions…" on a playlist: the first group that holds it, else its stored versions.
    func compare(collectionId id: String, store: DuplicateCompareStore) {
        if let group = groupsFor(collectionId: id).first {
            compareGroup = group
            return
        }
        let stored = sections.first { $0.kind == .replaced }?.items.compactMap(\.version) ?? []
        if let version = stored.first(where: { $0.collectionId == id }), let group = replacedGroup(version, store: store) {
            compareGroup = group
            return
        }
        note = "This playlist has no other version to compare it with."
    }

    private func groupsFor(collectionId id: String) -> [DuplicateGroup] {
        sections.filter { $0.kind != .replaced }
            .flatMap { $0.items }
            .compactMap(\.group)
            .filter { group in group.versions.contains { $0.collectionId == id } && group.versions.count == 2 }
    }

    private func choose(_ group: DuplicateGroup) {
        pendingCompare = group
        showList = false
    }

    /// A stored version against the live copy it came from. Nil when that copy is gone.
    private func replacedGroup(_ version: CollectionVersion, store: DuplicateCompareStore) -> DuplicateGroup? {
        guard let id = version.collectionId else { return nil }
        let kind = version.content.kind ?? .playlist
        guard let live = store.libraryVersion(kind: kind, id: id) else { return nil }
        return DuplicateGroup(id: "replaced|" + version.id + "|" + id, kind: kind, reason: .syncClash,
                              survivorId: id, versions: [live, version], importedFile: nil)
    }
}

#if !os(tvOS)
/// Attaches the list sheet, the Compare sheet, the message alert and the reload triggers to a screen.
struct DuplicatesSupport: ViewModifier {
    @Bindable var coordinator: DuplicatesCoordinator
    let store: CollectionsStore

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $coordinator.showList, onDismiss: { coordinator.listDismissed() }) {
                NavigationStack {
                    DuplicateListView(sections: coordinator.sections) { item in
                        coordinator.open(item, store: store)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { coordinator.showList = false }
                                .accessibilityLabel("Close the duplicates list")
                        }
                    }
                }
            }
            .sheet(item: $coordinator.compareGroup) { group in
                DuplicateCompareView(group: group, store: store, actionsEnabled: CollectionsStore.versionActionsEnabled)
            }
            .alert("Duplicates", isPresented: Binding(get: { coordinator.note != nil },
                                                      set: { if !$0 { coordinator.note = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(coordinator.note ?? "")
            }
            .task { reload() }
            .onChange(of: store.playlists) { _, _ in reload() }
            .onChange(of: store.pockets) { _, _ in reload() }
            .onChange(of: store.syncConflicts) { _, _ in reload() }
    }

    private func reload() {
        coordinator.reload(playlists: store.playlists, pockets: store.pockets, conflicts: store.syncConflicts)
    }
}

/// The "N to review" row. Hidden with the gate off, and when nothing needs a look.
struct DuplicatesReviewRow: View {
    let coordinator: DuplicatesCoordinator

    var body: some View {
        if CollectionsStore.versionActionsEnabled, coordinator.reviewCount > 0 {
            Section {
                Button { coordinator.openList() } label: {
                    HStack {
                        Label(coordinator.reviewCount == 1 ? "1 to review" : "\(coordinator.reviewCount) to review",
                              systemImage: "square.on.square")
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                .accessibilityIdentifier("duplicates-to-review")
                .accessibilityLabel(coordinator.reviewCount == 1 ? "1 duplicate to review" : "\(coordinator.reviewCount) duplicates to review")
            }
        }
    }
}
#endif
