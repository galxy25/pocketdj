import SwiftUI

// ============================================================================
// MARK: - What the person sees when a playlist or pocket file is opened or picked
// ============================================================================
//
// Every import entry point (Open-in, the Playlists picker) runs the same `CollectionsStore.importCollectionFile`
// and shows its result here. Nothing fails silently: an unreadable or wrong file gets an alert, a file that is
// already in the library opens that item, and a conflict says what differs and offers Keep both.

struct CollectionImportNotice: Identifiable {
    enum Kind {
        /// The file could not be imported; the message is plain and short.
        case failed(String)
        /// Imported, but some songs are not available in the library yet (they are in the playlist).
        case importedWithMissing(CollectionRef, count: Int)
        /// The same file is already in the library; nothing was written.
        case alreadyIn(CollectionRef)
        /// A collections file whose items were already here: nothing new was added.
        case nothingNew
        /// A collections file that added songs or pockets to `count` items already here. Nothing new was added.
        case updated(count: Int)
        /// The file and the library disagree. `data` is kept so "Keep both" can import it.
        case conflict(CollectionImportConflict, data: Data)
        /// Compare was chosen, but the file and the copy match now, so there is no difference to show.
        case nothingToCompare
    }
    let id = UUID()
    let kind: Kind
}

@MainActor
enum CollectionImportNotices {

    /// What to do after an import: open an item (new, or already there), and/or show a notice.
    struct Result {
        var open: CollectionRef?
        var notice: CollectionImportNotice?
    }

    /// Run the import for `data` and say what happened. A clean import opens the new item and shows nothing.
    /// A full backup gets the collections-only merge the picker always did (settings are restored elsewhere).
    static func run(data: Data, store: CollectionsStore, keepBoth: Bool = false) -> Result {
        if CollectionFileKind.of(data) == .backup {
            do {
                let (payload, _) = try BackupZip.import(data: data)
                let outcome = store.mergeBackupCollectionsOutcome(pockets: payload.pockets, playlists: payload.playlists,
                                                                  setlists: payload.setlists, folders: payload.folders)
                return mergedResult(outcome)
            } catch {
                return failed("This backup couldn't be read.")
            }
        }
        do {
            let outcome = try store.importCollectionFile(data: data, keepBoth: keepBoth)
            switch outcome {
            case .imported(let done):
                if done.unresolvedCount > 0 {
                    return Result(open: done.ref,
                                  notice: CollectionImportNotice(kind: .importedWithMissing(done.ref, count: done.unresolvedCount)))
                }
                return Result(open: done.ref, notice: nil)
            case .alreadyImported(let ref):
                return Result(open: nil, notice: CollectionImportNotice(kind: .alreadyIn(ref)))
            case .conflict(let c):
                return Result(open: nil, notice: CollectionImportNotice(kind: .conflict(c, data: data)))
            case .mergedCollectionsFile:
                return mergedResult(outcome)
            }
        } catch let e as CollectionImportError {
            return failed(e.errorDescription ?? "Couldn't import this file.")
        } catch {
            return failed("Couldn't import this file.")
        }
    }

    /// A collections-file merge: open what it added, or say what it did (never go silent).
    private static func mergedResult(_ outcome: CollectionImportOutcome) -> Result {
        guard case .mergedCollectionsFile(let playlists, let pockets, let updated, let opened) = outcome else {
            return Result(open: nil, notice: nil)
        }
        if let ref = opened { return Result(open: ref, notice: nil) }
        // Added items open on their own; a merge that only updated items here says what it did.
        if playlists + pockets > 0 { return Result(open: nil, notice: nil) }
        if updated > 0 { return Result(open: nil, notice: CollectionImportNotice(kind: .updated(count: updated))) }
        return Result(open: nil, notice: CollectionImportNotice(kind: .nothingNew))
    }

    /// Where "open" goes for an imported or already-present item.
    static func route(to ref: CollectionRef) -> IntentRoute {
        ref.kind == .playlist ? .playlist(ref.id) : .pocket(ref.id)
    }

    static func failed(_ message: String) -> Result {
        Result(open: nil, notice: CollectionImportNotice(kind: .failed(message)))
    }

    // MARK: Copy

    static func title(for notice: CollectionImportNotice) -> String {
        switch notice.kind {
        case .failed: return "Can't import this file"
        case .importedWithMissing: return "Imported with songs missing"
        case .alreadyIn: return "Already in your library"
        case .nothingNew: return "Nothing new"
        case .updated: return "Collections updated"
        case .conflict: return "Different from your copy"
        case .nothingToCompare: return "Nothing to compare"
        }
    }

    static func message(for notice: CollectionImportNotice) -> String {
        switch notice.kind {
        case .failed(let text):
            return text
        case .importedWithMissing(let ref, let count):
            return "\"\(ref.name)\" is in your library. \(count) \(count == 1 ? "song is" : "songs are") in the playlist but not available in your library yet."
        case .alreadyIn(let ref):
            return "\"\(ref.name)\" is already in your library. Nothing was changed."
        case .nothingNew:
            return "Nothing new was added from this collections file."
        case .nothingToCompare:
            return "This file and your copy match now, so there is nothing to compare."
        case .updated(let count):
            return "Updated \(count) \(count == 1 ? "collection" : "collections") from this file. Nothing new was added."
        case .conflict(let c, _):
            var lines = [reasonLine(c)]
            if c.fileSongCount > 0 || c.librarySongCount > 0 {
                lines.append("The file has \(c.fileSongCount) \(c.fileSongCount == 1 ? "song" : "songs"); yours has \(c.librarySongCount).")
            }
            if c.onlyInFileCount > 0 { lines.append("Only in the file: \(names(c.onlyInFile, more: c.onlyInFileCount)).") }
            if c.onlyInLibraryCount > 0 { lines.append("Only in yours: \(names(c.onlyInLibrary, more: c.onlyInLibraryCount)).") }
            if c.albumsOrPocketsOnlyInFile > 0 || c.albumsOrPocketsOnlyInLibrary > 0 {
                lines.append("Albums or pockets: \(c.albumsOrPocketsOnlyInFile) only in the file, \(c.albumsOrPocketsOnlyInLibrary) only in yours.")
            }
            if c.orderDiffers { lines.append("The songs are in a different order.") }
            if c.detailsDiffer { lines.append("Names, notes, repeats, targets or duplicate entries differ.") }
            lines.append("Keep both adds the file as a separate copy. Nothing else changes.")
            return lines.joined(separator: "\n")
        }
    }

    private static func reasonLine(_ c: CollectionImportConflict) -> String {
        switch c.reason {
        case .changedSinceImport:
            return "\"\(c.existing.name)\" came from this file before, and the file has changed since."
        case .differentContent:
            let parts = c.differences
            guard !parts.isEmpty else {
                return "\"\(c.existing.name)\" is already in your library, and its contents differ."
            }
            return "\"\(c.existing.name)\" is already in your library with different \(joinedWithAnd(parts))."
        }
    }

    private static func joinedWithAnd(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.joined() }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }

    private static func names(_ songs: [CollectionSongRef], more: Int) -> String {
        let shown = songs.prefix(3).map(\.title).joined(separator: ", ")
        let rest = more - min(more, 3)
        return rest > 0 ? "\(shown) and \(rest) more" : shown
    }
}

extension View {
    /// Shows the import notice as an alert. `onOpen` routes to an item; "Keep both" re-runs the import
    /// with `keepBoth` and routes to the copy it adds.
    func collectionImportNotice(_ notice: Binding<CollectionImportNotice?>,
                                store: CollectionsStore,
                                onOpen: @escaping (CollectionRef) -> Void) -> some View {
        modifier(CollectionImportNoticeModifier(notice: notice, store: store, onOpen: onOpen))
    }
}

private struct CollectionImportNoticeModifier: ViewModifier {
    @Binding var notice: CollectionImportNotice?
    let store: CollectionsStore
    let onOpen: (CollectionRef) -> Void
    /// What "Keep both" produced. The alert clears `notice` when it is dismissed, which happens AFTER the
    /// button's action, so the follow-up waits for that dismissal (see `onChange`) instead of being cleared.
    @State private var followUp: CollectionImportNotices.Result?
    /// The file chosen for "Compare". The sheet opens once the alert has gone, as `followUp` does.
    @State private var compareData: Data?
    @State private var compareGroup: DuplicateGroup?

    func body(content: Content) -> some View {
        content
            .alert(
                notice.map { CollectionImportNotices.title(for: $0) } ?? "",
                isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }),
                presenting: notice
            ) { n in
                switch n.kind {
                case .failed, .nothingNew, .updated, .nothingToCompare:
                    Button("OK", role: .cancel) {}
                case .importedWithMissing(let ref, _), .alreadyIn(let ref):
                    Button("Open") { onOpen(ref) }
                    Button("OK", role: .cancel) {}
                case .conflict(_, let data):
                    // Hidden in this build: the duplicate actions ship off (CollectionsStore.versionActionsEnabled).
                    if CollectionsStore.versionActionsEnabled {
                        Button("Compare") { compareData = data }
                    }
                    Button("Keep both") {
                        followUp = CollectionImportNotices.run(data: data, store: store, keepBoth: true)
                    }
                    Button("Cancel", role: .cancel) {}
                }
            } message: { n in
                Text(CollectionImportNotices.message(for: n))
            }
            .onChange(of: notice?.id) { _, newValue in
                guard newValue == nil else { return }
                // The alert has been dismissed: open Compare for the chosen file, if any.
                if let data = compareData {
                    compareData = nil
                    do {
                        if let group = try store.importGroup(data: data) {
                            compareGroup = group
                        } else {
                            notice = CollectionImportNotice(kind: .nothingToCompare)
                        }
                    } catch {
                        notice = CollectionImportNotice(kind: .failed("Couldn't compare this file."))
                    }
                }
                // Show or open what "Keep both" produced.
                guard let next = followUp else { return }
                followUp = nil
                notice = next.notice
                if let ref = next.open { onOpen(ref) }
            }
            #if !os(tvOS)
            .sheet(item: $compareGroup) { group in
                DuplicateCompareView(group: group, store: store, actionsEnabled: CollectionsStore.versionActionsEnabled)
            }
            #endif
    }
}
