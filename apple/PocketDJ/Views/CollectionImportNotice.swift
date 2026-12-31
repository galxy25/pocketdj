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
        /// Imported, but some songs could not be found (the rest are in).
        case importedWithMissing(CollectionRef, count: Int)
        /// The same file is already in the library; nothing was written.
        case alreadyIn(CollectionRef)
        /// The file and the library disagree. `data` is kept so "Keep both" can import it.
        case conflict(CollectionImportConflict, data: Data)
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
    static func run(data: Data, store: CollectionsStore, keepBoth: Bool = false) -> Result {
        do {
            switch try store.importCollectionFile(data: data, keepBoth: keepBoth) {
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
                return Result(open: nil, notice: nil)
            }
        } catch let e as CollectionImportError {
            return failed(e.errorDescription ?? "Couldn't import this file.")
        } catch {
            return failed("Couldn't import this file.")
        }
    }

    /// Import a file the person picked or opened. Reads it (the caller holds any security scope), then
    /// runs the same path. A full backup gets the collections-only merge the picker always did.
    static func run(url: URL, store: CollectionsStore) -> Result {
        guard let data = try? Data(contentsOf: url) else {
            return failed("Couldn't read this file. PocketDJ may not have permission to open it.")
        }
        if CollectionsStore.detectKind(data: data) == .backup {
            do {
                let (payload, _) = try BackupZip.import(data: data)
                store.mergeBackupCollections(pockets: payload.pockets, playlists: payload.playlists,
                                             setlists: payload.setlists, folders: payload.folders)
                return Result(open: nil, notice: nil)
            } catch {
                return failed("This backup couldn't be read.")
            }
        }
        return run(data: data, store: store)
    }

    /// Where "open" goes for an imported or already-present item.
    static func route(to ref: CollectionRef) -> IntentRoute {
        ref.kind == .playlist ? .playlist(ref.id) : .pocket(ref.id)
    }

    private static func failed(_ message: String) -> Result {
        Result(open: nil, notice: CollectionImportNotice(kind: .failed(message)))
    }

    // MARK: Copy

    static func title(for notice: CollectionImportNotice) -> String {
        switch notice.kind {
        case .failed: return "Can't import this file"
        case .importedWithMissing: return "Imported with missing songs"
        case .alreadyIn: return "Already in your library"
        case .conflict: return "Different from your copy"
        }
    }

    static func message(for notice: CollectionImportNotice) -> String {
        switch notice.kind {
        case .failed(let text):
            return text
        case .importedWithMissing(let ref, let count):
            return "\"\(ref.name)\" is in your library. \(count) \(count == 1 ? "song" : "songs") couldn't be found and were left out."
        case .alreadyIn(let ref):
            return "\"\(ref.name)\" is already in your library. Nothing was changed."
        case .conflict(let c, _):
            var lines = [reasonLine(c)]
            lines.append("The file has \(c.fileSongCount) \(c.fileSongCount == 1 ? "song" : "songs"); yours has \(c.librarySongCount).")
            if c.onlyInFileCount > 0 { lines.append("Only in the file: \(names(c.onlyInFile, more: c.onlyInFileCount)).") }
            if c.onlyInLibraryCount > 0 { lines.append("Only in yours: \(names(c.onlyInLibrary, more: c.onlyInLibraryCount)).") }
            lines.append("Keep both adds the file as a separate copy. Nothing else changes.")
            return lines.joined(separator: "\n")
        }
    }

    private static func reasonLine(_ c: CollectionImportConflict) -> String {
        switch c.reason {
        case .changedSinceImport: return "\"\(c.existing.name)\" came from this file before, and the file has changed since."
        case .differentContent: return "\"\(c.existing.name)\" is already in your library with different songs."
        }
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

    func body(content: Content) -> some View {
        content.alert(
            notice.map(CollectionImportNotices.title(for:)) ?? "",
            isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }),
            presenting: notice
        ) { n in
            switch n.kind {
            case .failed:
                Button("OK", role: .cancel) {}
            case .importedWithMissing(let ref, _), .alreadyIn(let ref):
                Button("Open") { onOpen(ref) }
                Button("OK", role: .cancel) {}
            case .conflict(_, let data):
                Button("Keep both") {
                    let result = CollectionImportNotices.run(data: data, store: store, keepBoth: true)
                    notice = result.notice
                    if let ref = result.open { onOpen(ref) }
                }
                Button("Cancel", role: .cancel) {}
            }
        } message: { n in
            Text(CollectionImportNotices.message(for: n))
        }
    }
}
