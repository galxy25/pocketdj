import Foundation

// ============================================================================
// MARK: - Importing a playlist or pocket file (pure: parse, compare, decide)
// ============================================================================
//
// One import path for the app AND the `pocketdj collections import` command. It has three steps:
//
//   1. parse      bytes → `ParsedCollectionImport` (the file's own ids, fingerprint, and reminted copies).
//   2. plan       parsed + library snapshot → `CollectionImportPlan` (create, already imported, conflict).
//   3. commit     done by `CollectionsStore.importCollectionFile`, the only step that writes.
//
// Nothing here touches a store, so every decision is unit-tested with plain values.
//
// THE RULES (see docs/design/pocketdj-cli.md "Import"):
//   • Same source id, same fingerprint      → alreadyImported (nothing written, no save()).
//   • Same source id, different fingerprint → conflict (the file changed since it was imported).
//   • No source match, an un-stamped collection (an older import, or a native one) with the same id
//     or the same name (trimmed, case-insensitive) → identical ordered songs: alreadyImported;
//     otherwise conflict.
//   • Anything else → create. Two different playlists with the same name, from different sources,
//     are both kept: a stamped collection with another source id is a different collection.

/// A playlist or a pocket (the two kinds the import path handles).
enum CollectionImportKind: String, Equatable, Sendable {
    case playlist, pocket
}

/// A collection reference for messages and the CLI: id, kind and name.
struct CollectionRef: Equatable, Sendable {
    var id: String
    var kind: CollectionImportKind
    var name: String
}

/// A song in a message or a report: its id, and the best title available (the id when none).
struct CollectionSongRef: Equatable, Sendable {
    var id: String
    var title: String
}

/// Why a file is refused before anything is compared. Messages are plain and short (the app shows them).
enum CollectionImportError: Error, Equatable, LocalizedError {
    /// Not a zip we can read, or a file we cannot open at all.
    case unreadable
    /// A zip, but not a PocketDJ playlist or pocket export.
    case notPocketDJFile
    /// No songs, albums or pockets in it.
    case empty
    /// A full `.pocketdj.zip` backup (carries settings and edits; restored from Settings, not here).
    case fullBackup
    /// A file PocketDJ does not import here.
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Couldn't read this file."
        case .notPocketDJFile: return "This isn't a PocketDJ playlist or pocket file."
        case .empty: return "This file has no songs in it."
        case .fullBackup: return "This is a full backup. It carries settings and edits, so restore it in PocketDJ: Settings ▸ Import backup."
        case .unsupported(let what): return what
        }
    }
}

/// The file, read and prepared for the library. `playlist` / `pocket` are REMINTED copies (fresh ids),
/// already stamped with the source id and fingerprint, so a commit only inserts them.
struct ParsedCollectionImport: Equatable {
    var kind: CollectionImportKind
    var name: String
    /// The id inside the file (its lineage id if it was a copy: `importSourceId ?? id`).
    var sourceId: String
    /// Hash of the file's content, computed before any id was minted.
    var fingerprint: String
    /// Ordered song ids the file references (duplicates collapsed, first occurrence kept).
    var songIds: [String]
    /// Ordered member keys (`song:`, `album:`, `pocket:`) of the file, for the exact-match check.
    var memberKeys: [String]
    var playlist: Playlist?
    var pocket: Pocket?
    /// Reminted pockets to add with the playlist (referenced pockets) or the pocket (child pockets).
    var pockets: [Pocket]
    /// The portable catalog snapshot (`items.json`), empty for slim files.
    var items: PortableItems.Payload

    var ref: CollectionRef { CollectionRef(id: playlist?.id ?? pocket?.id ?? sourceId, kind: kind, name: name) }
}

/// Reads a `.playlist.pocketdj.zip` or `.pocket.pocketdj.zip` into `ParsedCollectionImport`.
enum CollectionImportParser {

    static func parse(data: Data) throws -> ParsedCollectionImport {
        switch CollectionsStore.detectKind(data: data) {
        case .playlist: return try parsePlaylist(data: data)
        case .pocket: return try parsePocket(data: data)
        case .backup: throw CollectionImportError.fullBackup
        case .collectionsJSON: throw CollectionImportError.unsupported("This is a collections file, not a playlist or pocket.")
        }
    }

    static func parsePlaylist(data: Data) throws -> ParsedCollectionImport {
        let src: (playlist: Playlist, pockets: [Pocket], items: PortableItems.Payload)
        do { src = try PlaylistZip.readSource(data: data) }
        catch let e as PlaylistZip.PlaylistZipError {
            throw e == .archiveUnreadable ? CollectionImportError.unreadable : CollectionImportError.notPocketDJFile
        } catch { throw CollectionImportError.unreadable }

        let sourceId = src.playlist.importSourceId ?? src.playlist.id
        let fingerprint = CollectionFingerprint.playlist(src.playlist, pockets: src.pockets)
        let memberKeys = src.playlist.orderedMemberKeys
        guard !memberKeys.isEmpty else { throw CollectionImportError.empty }

        // Remint, then stamp the copy with what the file said about itself.
        let bundle = PlaylistZip.remintBundle(playlist: src.playlist, pockets: src.pockets)
        var pl = bundle.playlist
        pl.importSourceId = sourceId
        pl.importFingerprint = fingerprint

        return ParsedCollectionImport(
            kind: .playlist, name: src.playlist.name, sourceId: sourceId, fingerprint: fingerprint,
            songIds: uniqueSongIds(src.playlist.orderedSongIds), memberKeys: memberKeys,
            playlist: pl, pocket: nil, pockets: bundle.pockets, items: src.items)
    }

    static func parsePocket(data: Data) throws -> ParsedCollectionImport {
        let src: (pocket: Pocket, children: [Pocket], items: PortableItems.Payload)
        do { src = try PocketZip.readSource(data: data) }
        catch let e as PocketZip.PocketZipError {
            throw e == .archiveUnreadable ? CollectionImportError.unreadable : CollectionImportError.notPocketDJFile
        } catch { throw CollectionImportError.unreadable }

        let sourceId = src.pocket.importSourceId ?? src.pocket.id
        let fingerprint = CollectionFingerprint.pocket(src.pocket, children: src.children)
        let memberKeys = src.pocket.orderedMemberKeys
        guard !memberKeys.isEmpty else { throw CollectionImportError.empty }

        let bundle = PocketZip.remintBundle(root: src.pocket, children: src.children)
        var root = bundle.pocket
        root.importSourceId = sourceId
        root.importFingerprint = fingerprint

        return ParsedCollectionImport(
            kind: .pocket, name: src.pocket.name, sourceId: sourceId, fingerprint: fingerprint,
            songIds: uniqueSongIds(src.pocket.songIds), memberKeys: memberKeys,
            playlist: nil, pocket: root, pockets: bundle.children, items: src.items)
    }

    private static func uniqueSongIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - Library snapshot and plan

/// What the planner may read: the existing collections, and how to look up a song. The store builds it
/// from its own arrays and the live catalog; tests build it from plain values.
struct CollectionLibrarySnapshot {
    var playlists: [Playlist]
    var pockets: [Pocket]
    /// Whether the live catalog can supply this song id.
    var catalogContains: (String) -> Bool
    /// The live catalog's title for a song id, when it has one.
    var catalogTitle: (String) -> String?
}

/// The planner's verdict. Only `.create` leads to a write.
enum CollectionImportPlan: Equatable {
    case create
    case alreadyImported(CollectionRef)
    case conflict(CollectionImportConflict)
}

enum CollectionConflictReason: String, Equatable, Sendable {
    /// Same source id as an existing collection, but the file's content differs from what was imported.
    case changedSinceImport = "changed_since_import"
    /// No source match; an existing collection with the same name or id has different songs.
    case differentContent = "different_content"
}

/// Everything a person needs to choose: what differs, in song terms, and which collection is involved.
struct CollectionImportConflict: Equatable {
    var reason: CollectionConflictReason
    var existing: CollectionRef
    var fileSongCount: Int
    var librarySongCount: Int
    /// Songs the file has that the existing collection does not (up to the planner's cap of 20 shown).
    var onlyInFile: [CollectionSongRef]
    var onlyInFileCount: Int
    /// Songs the existing collection has that the file does not.
    var onlyInLibrary: [CollectionSongRef]
    var onlyInLibraryCount: Int
}

/// The result of an import, after the commit (or the decision not to write).
enum CollectionImportOutcome: Equatable {
    case imported(CollectionImported)
    case alreadyImported(CollectionRef)
    case conflict(CollectionImportConflict)
    /// A native collections `.json` merged (id-preserving; no new identity applies).
    case mergedCollectionsFile(playlists: Int, pockets: Int)
}

struct CollectionImported: Equatable {
    var ref: CollectionRef
    /// Songs in the file (distinct).
    var songCount: Int
    /// Songs in the file that neither the live catalog nor the file's own snapshot can supply.
    var unresolvedCount: Int
    /// Up to `CollectionImportPlanner.listLimit` of the unresolved songs, for the report.
    var unresolved: [CollectionSongRef]
    /// True when the import was a conflict resolved by "keep both".
    var keptBoth: Bool
}

enum CollectionImportPlanner {

    /// How many songs a report lists (the rest are counted).
    static let listLimit = 20

    static func plan(_ parsed: ParsedCollectionImport, in lib: CollectionLibrarySnapshot) -> CollectionImportPlan {
        let existing = candidates(of: parsed.kind, in: lib)

        // 1. A stamped collection from the same source.
        if let m = existing.first(where: { $0.importSourceId == parsed.sourceId }) {
            if m.importFingerprint == parsed.fingerprint { return .alreadyImported(m.ref) }
            return .conflict(conflict(.changedSinceImport, existing: m, parsed: parsed, lib: lib))
        }

        // 2. Un-stamped collections (older imports, or native ones): same id, or same name.
        let wantedName = normalizedName(parsed.name)
        let legacy = existing.filter { $0.importSourceId == nil && ($0.id == parsed.sourceId || normalizedName($0.name) == wantedName) }
        if let same = legacy.first(where: { $0.memberKeys == parsed.memberKeys }) {
            return .alreadyImported(same.ref)
        }
        if let other = legacy.first {
            return .conflict(conflict(.differentContent, existing: other, parsed: parsed, lib: lib))
        }

        return .create
    }

    /// Unresolved songs of a parsed file: referenced but not in the live catalog nor the file's own items.
    static func unresolved(_ parsed: ParsedCollectionImport, in lib: CollectionLibrarySnapshot) -> [CollectionSongRef] {
        let snapshotIds = Set(parsed.items.songs.map(\.id))
        return parsed.songIds
            .filter { !lib.catalogContains($0) && !snapshotIds.contains($0) }
            .map { CollectionSongRef(id: $0, title: $0) }
    }

    /// Title for a song id: the live catalog first, then the file's snapshot, then the id.
    static func title(_ id: String, parsed: ParsedCollectionImport, lib: CollectionLibrarySnapshot) -> String {
        lib.catalogTitle(id) ?? parsed.items.songs.first(where: { $0.id == id })?.name ?? id
    }

    // MARK: Helpers

    /// One comparable view of an existing collection.
    private struct Existing {
        var id: String
        var name: String
        var importSourceId: String?
        var importFingerprint: String?
        var memberKeys: [String]
        var songIds: [String]
        var ref: CollectionRef
    }

    private static func candidates(of kind: CollectionImportKind, in lib: CollectionLibrarySnapshot) -> [Existing] {
        switch kind {
        case .playlist:
            return lib.playlists.map {
                Existing(id: $0.id, name: $0.name, importSourceId: $0.importSourceId, importFingerprint: $0.importFingerprint,
                         memberKeys: $0.orderedMemberKeys, songIds: $0.orderedSongIds,
                         ref: CollectionRef(id: $0.id, kind: .playlist, name: $0.name))
            }
        case .pocket:
            return lib.pockets.map {
                Existing(id: $0.id, name: $0.name, importSourceId: $0.importSourceId, importFingerprint: $0.importFingerprint,
                         memberKeys: $0.orderedMemberKeys, songIds: $0.orderedSongIds,
                         ref: CollectionRef(id: $0.id, kind: .pocket, name: $0.name))
            }
        }
    }

    private static func conflict(_ reason: CollectionConflictReason, existing m: Existing,
                                 parsed: ParsedCollectionImport, lib: CollectionLibrarySnapshot) -> CollectionImportConflict {
        let fileSet = Set(parsed.songIds)
        let libSet = Set(m.songIds)
        let onlyFile = parsed.songIds.filter { !libSet.contains($0) }
        let onlyLib = uniqueSongIds(m.songIds).filter { !fileSet.contains($0) }
        return CollectionImportConflict(
            reason: reason,
            existing: m.ref,
            fileSongCount: parsed.songIds.count,
            librarySongCount: uniqueSongIds(m.songIds).count,
            onlyInFile: onlyFile.prefix(listLimit).map { CollectionSongRef(id: $0, title: title($0, parsed: parsed, lib: lib)) },
            onlyInFileCount: onlyFile.count,
            onlyInLibrary: onlyLib.prefix(listLimit).map { CollectionSongRef(id: $0, title: lib.catalogTitle($0) ?? $0) },
            onlyInLibraryCount: onlyLib.count)
    }

    private static func uniqueSongIds(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// The name rule for matching older imports: trimmed, case-insensitive.
    static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
