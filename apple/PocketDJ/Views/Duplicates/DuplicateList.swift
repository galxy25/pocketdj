import Foundation

// ============================================================================
// MARK: - Duplicates: the list of what needs a look
// ============================================================================
//
// Spec: docs/design/playlist-duplicates.md §4 and §6. Three sections: To review, Same name (listed, never counted)
// and Replaced versions. The sections are built here from plain values; the view only draws them.

/// Where the list's groups come from. Nothing conforms yet: the finder that builds groups from the library
/// (`DuplicateFinder`, spec §8) is not on this branch.
@MainActor
protocol DuplicateListSource: AnyObject {
    func duplicateGroups() -> [DuplicateGroup]
    func replacedVersions() -> [CollectionVersion]
}

struct DuplicateListItem: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    /// Set for To review and Same name: what Compare versions opens.
    let group: DuplicateGroup?
    /// Set for Replaced versions: the stored copy that was not kept.
    let version: CollectionVersion?
}

struct DuplicateListSection: Identifiable, Equatable {
    enum Kind: Equatable, Hashable {
        case toReview, sameName, replaced
    }

    let kind: Kind
    let title: String
    let items: [DuplicateListItem]

    var id: Kind { kind }
}

enum DuplicateList {
    /// Replaced versions are kept this long from the decision (spec §6, the window removals use).
    static let keptDays: Double = 180

    static func sections(groups: [DuplicateGroup], replaced: [CollectionVersion]) -> [DuplicateListSection] {
        let review = groups.filter(\.needsReview).map(groupItem).sorted(by: byTitle)
        let sameName = groups.filter { !$0.needsReview }.map(groupItem).sorted(by: byTitle)
        let replacedItems = replaced.map(replacedItem).sorted(by: byTitle)
        return [
            DuplicateListSection(kind: .toReview, title: "To review", items: review),
            DuplicateListSection(kind: .sameName, title: "Same name", items: sameName),
            DuplicateListSection(kind: .replaced, title: "Replaced versions", items: replacedItems),
        ].filter { !$0.items.isEmpty }
    }

    static func groupItem(_ group: DuplicateGroup) -> DuplicateListItem {
        DuplicateListItem(id: group.id, title: title(of: group.versions), detail: reasonText(group.reason),
                          group: group, version: nil)
    }

    static func replacedItem(_ version: CollectionVersion) -> DuplicateListItem {
        var parts = [songs(version.content)]
        if let changed = version.changedAt, changed > 0 {
            let decided = Date(timeIntervalSince1970: changed / 1000)
            let until = decided.addingTimeInterval(keptDays * 86_400)
            parts.append("Replaced " + decided.formatted(.dateTime.month(.abbreviated).day()))
            parts.append("Kept until " + until.formatted(.dateTime.month(.wide).day()))
        }
        return DuplicateListItem(id: "replaced|" + version.id + "|" + version.contentKey,
                                 title: title(of: [version]), detail: parts.joined(separator: " · "),
                                 group: nil, version: version)
    }

    /// Plain words for the reason, as the screen says it. Same name says what it is and nothing more.
    static func reasonText(_ reason: DuplicateReason) -> String {
        switch reason {
        case .importConflict: return "Differs from a file you imported"
        case .syncClash: return "Changed on two devices"
        case .removed: return "Songs were removed after a restore"
        case .deleted: return "A copy was deleted"
        case .sameSource: return "Imported from the same source, changed"
        case .identical: return "These two are identical"
        case .sameName: return "Same name, nothing else in common"
        }
    }

    static func title(of versions: [CollectionVersion]) -> String {
        versions.lazy.compactMap { $0.content.playlist?.name ?? $0.content.pocket?.name }.first ?? "Untitled"
    }

    private static func songs(_ content: VersionContent) -> String {
        let count = DuplicateCompareRows.songCount(content)
        return count == 1 ? "1 song" : "\(count) songs"
    }

    private static func byTitle(_ a: DuplicateListItem, _ b: DuplicateListItem) -> Bool {
        let order = a.title.localizedStandardCompare(b.title)
        if order != .orderedSame { return order == .orderedAscending }
        return a.id < b.id
    }
}

#if !os(tvOS)
/// The list. The host supplies the sections and opens what is tapped; nothing here writes.
struct DuplicateListView: View {
    let sections: [DuplicateListSection]
    let onOpen: (DuplicateListItem) -> Void

    var body: some View {
        List {
            if sections.isEmpty {
                ContentUnavailableView("Nothing to review",
                                       systemImage: "checkmark.circle",
                                       description: Text("Playlists that look like copies of each other will be listed here."))
            }
            ForEach(sections) { section in
                Section {
                    ForEach(section.items) { item in
                        Button { onOpen(item) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(item.title), \(item.detail)")
                    }
                } header: {
                    Text(section.title)
                }
            }
        }
        .navigationTitle("Duplicates")
    }
}
#endif
