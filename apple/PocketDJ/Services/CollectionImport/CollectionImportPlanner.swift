import Foundation
import ZIPFoundation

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
// THE RULES (see docs/design/pocketdj-cli.md "collections import"):
//   • A copy with the same source id as the file (any of them, including copies made by --keep-both):
//       - the file's fingerprint equals the one stored at import, or equals the copy's CURRENT content
//         (edits to the copy, re-exports, re-imports on the same device), AND the file does not turn on
//         Clean only or Black artists only where the copy has it off → alreadyImported, nothing written;
//       - otherwise → conflict (the file changed since it was imported), reported against the closest copy.
//   • No same-source copy, an un-stamped collection (an older import, or a native one) with the same id or
//     the same name (trimmed, case-insensitive): its CURRENT content has the file's fingerprint (and the
//     same switch rule) → already imported; otherwise → conflict, reported against the closest copy.
//   • The closest copy: the fewest differing members, then the oldest createdAt, then the smallest id.
//   • The fingerprint does not include the two switches, so the switch rule is checked on every match,
//     including the stored-fingerprint shortcut.
//   • Anything else → create. Two different playlists with the same name, from different sources, are both
//     kept: a stamped collection with another source id is a different collection.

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

/// What a file is, for the import path. A zip with no PocketDJ marker is `.notPocketDJ`, never a backup.
enum CollectionFileKind: Equatable {
    case playlist, pocket, backup, collectionsJSON, notPocketDJ

    static func of(_ data: Data) -> CollectionFileKind {
        switch CollectionsStore.detectKind(data: data) {
        case .playlist: return .playlist
        case .pocket: return .pocket
        case .collectionsJSON: return .collectionsJSON
        case .backup: return isBackup(data) ? .backup : .notPocketDJ
        }
    }

    /// A backup carries one of the backup's own entries, or a manifest that says it is PocketDJ's. (A PWA
    /// backup has no `kind`, but it has these entries.)
    private static func isBackup(_ data: Data) -> Bool {
        guard let archive = try? Archive(data: data, accessMode: .read) else { return false }
        let known = ["sources.json", "pockets.json", "playlists.json", "setlists.json", "folders.json",
                     "edits.json", "favorites.json", "items.json"]
        if known.contains(where: { archive[$0] != nil }) { return true }
        guard let entry = archive["manifest.json"] else { return false }
        var raw = Data()
        _ = try? archive.extract(entry, skipCRC32: true) { raw.append($0) }
        let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        return (obj?["app"] as? String) == "pocketdj"
    }
}

/// Why a file is refused before anything is compared. Messages are plain and short (the app shows them).
enum CollectionImportError: Error, Equatable, LocalizedError {
    /// Not a zip we can read, or a file we cannot open at all.
    case unreadable
    /// A zip or JSON, but not a PocketDJ playlist, pocket or collections export.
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
    /// Distinct song ids the collection plays, in order: its own songs, then the songs of its pockets.
    var songIds: [String]
    /// Members in playback order as content keys (`song:`, `album:`, `pocket:HASH`), for comparison.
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
        switch CollectionFileKind.of(data) {
        case .playlist: return try parsePlaylist(data: data)
        case .pocket: return try parsePocket(data: data)
        case .backup: throw CollectionImportError.fullBackup
        case .notPocketDJ: throw CollectionImportError.notPocketDJFile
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
        let memberKeys = CollectionFingerprint.memberKeys(playlist: src.playlist, pockets: src.pockets)
        guard !memberKeys.isEmpty else { throw CollectionImportError.empty }

        // Remint, then stamp the copy with what the file said about itself.
        let bundle = PlaylistZip.remintBundle(playlist: src.playlist, pockets: src.pockets)
        var pl = bundle.playlist
        pl.importSourceId = sourceId
        pl.importFingerprint = fingerprint

        return ParsedCollectionImport(
            kind: .playlist, name: src.playlist.name, sourceId: sourceId, fingerprint: fingerprint,
            songIds: uniqueSongIds(CollectionFingerprint.songIds(playlist: src.playlist, pockets: src.pockets)),
            memberKeys: memberKeys,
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
        let memberKeys = CollectionFingerprint.memberKeys(pocket: src.pocket, children: src.children)
        guard !memberKeys.isEmpty else { throw CollectionImportError.empty }

        let bundle = PocketZip.remintBundle(root: src.pocket, children: src.children)
        var root = bundle.pocket
        root.importSourceId = sourceId
        root.importFingerprint = fingerprint

        return ParsedCollectionImport(
            kind: .pocket, name: src.pocket.name, sourceId: sourceId, fingerprint: fingerprint,
            songIds: uniqueSongIds(CollectionFingerprint.songIds(pocket: src.pocket, children: src.children)),
            memberKeys: memberKeys,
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
    /// Same source as an existing copy, but the file's content differs from what that copy has.
    case changedSinceImport = "changed_since_import"
    /// No source match; an existing collection with the same name or id has different content.
    case differentContent = "different_content"
}

/// Everything a person needs to choose: what differs, in song terms, and which collection is involved.
struct CollectionImportConflict: Equatable {
    var reason: CollectionConflictReason
    var existing: CollectionRef
    var fileSongCount: Int
    var librarySongCount: Int
    /// Songs the file has that the existing collection does not (up to the planner's cap shown).
    var onlyInFile: [CollectionSongRef]
    var onlyInFileCount: Int
    /// Songs the existing collection has that the file does not.
    var onlyInLibrary: [CollectionSongRef]
    var onlyInLibraryCount: Int
    /// Albums and pockets the file has that the existing collection does not, and the reverse.
    var albumsOrPocketsOnlyInFile: Int
    var albumsOrPocketsOnlyInLibrary: Int
    /// Same songs and same albums and pockets, but in a different order.
    var orderDiffers: Bool
    /// The non-membership content differs (names, notes, repeats, targets), or the same entries appear a
    /// different number of times. Computed on its own, so it is named even when the songs differ too.
    var detailsDiffer: Bool
    /// The switches the file turns on and the existing copy has off: "Clean only", "Black artists only". Each one is
    /// a reason the file is a conflict and not already imported, so `differences` names it.
    var switchesOnlyInFile: [String] = []

    /// What differs, in a fixed order, for the person to read. Empty only when nothing the planner can see
    /// differs (the fingerprints still disagree, which is reported as "contents").
    var differences: [String] {
        var out: [String] = []
        if onlyInFileCount + onlyInLibraryCount > 0 { out.append("songs") }
        if albumsOrPocketsOnlyInFile + albumsOrPocketsOnlyInLibrary > 0 { out.append("albums or pockets") }
        if orderDiffers { out.append("order") }
        if detailsDiffer { out.append("names, notes, repeats, targets or duplicates") }
        out += switchesOnlyInFile
        return out
    }
}

/// The result of an import, after the commit (or the decision not to write).
enum CollectionImportOutcome: Equatable {
    case imported(CollectionImported)
    case alreadyImported(CollectionRef)
    case conflict(CollectionImportConflict)
    /// A native collections `.json`, merged by id. `opened` is the first new playlist or pocket, if any.
    /// A collections file merged by id. `playlists`/`pockets` are NEW items; `updated` counts items that
    /// were already here and gained content (songs, albums, pockets) from the file.
    case mergedCollectionsFile(playlists: Int, pockets: Int, updated: Int, opened: CollectionRef?)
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

        // 1. Every copy from the same source. Any of them that has this content settles it.
        let sameSource = existing.filter { $0.importSourceId == parsed.sourceId }
        if !sameSource.isEmpty {
            if let m = sameSource.first(where: { matches($0, parsed, in: lib) }) { return .alreadyImported(m.ref) }
            return .conflict(conflict(.changedSinceImport, existing: closest(sameSource, parsed: parsed),
                                      parsed: parsed, snapshot: lib))
        }

        // 2. Un-stamped collections (older imports, or native ones): same id, or same name.
        let wantedName = normalizedName(parsed.name)
        let legacy = existing.filter {
            $0.importSourceId == nil && ($0.ref.id == parsed.sourceId || normalizedName($0.ref.name) == wantedName)
        }
        if let same = legacy.first(where: { matches($0, parsed, in: lib) }) { return .alreadyImported(same.ref) }
        if !legacy.isEmpty {
            return .conflict(conflict(.differentContent, existing: closest(legacy, parsed: parsed), parsed: parsed, snapshot: lib))
        }

        return .create
    }

    /// A copy matches when the file's fingerprint is the one stored at import, or the copy's content
    /// fingerprints the same NOW (so edits, exports and re-imports on this device still match). A file that turns on
    /// a switch the copy lacks never matches: the fingerprint does not see switches, so this is checked first, for
    /// both the stored shortcut and the content comparison.
    private static func matches(_ c: Candidate, _ parsed: ParsedCollectionImport, in lib: CollectionLibrarySnapshot) -> Bool {
        if !switchesOnlyInFile(c, parsed, in: lib).isEmpty { return false }
        if c.importFingerprint == parsed.fingerprint { return true }
        return c.contents().fingerprint == parsed.fingerprint
    }

    /// The switches the file turns on that this copy has off. Only the file being stricter counts; a file with a switch off
    /// where the copy has it on is still the same import. The file's root collection is compared with `c`; each pocket
    /// the file embeds is compared with the library pocket that has the same content key (its `pocket:` fingerprint).
    /// An embedded pocket with no library twin is new, so there is nothing to be stricter than.
    private static func switchesOnlyInFile(_ c: Candidate, _ parsed: ParsedCollectionImport,
                                           in lib: CollectionLibrarySnapshot) -> [String] {
        let file: (clean: Bool, black: Bool)
        switch parsed.kind {
        case .playlist: file = (parsed.playlist?.cleanOnly == true, parsed.playlist?.blackOnly == true)
        case .pocket: file = (parsed.pocket?.cleanOnly == true, parsed.pocket?.blackOnly == true)
        }
        var out: [String] = []
        func add(_ name: String) { if !out.contains(name) { out.append(name) } }
        if file.clean && c.cleanOnly != true { add("Clean only") }
        if file.black && c.blackOnly != true { add("Black artists only") }

        for embedded in parsed.pockets where embedded.cleanOnly == true || embedded.blackOnly == true {
            let key = pocketContentKey(embedded, among: parsed.pockets)
            let twins = lib.pockets.filter { pocketContentKey($0, among: lib.pockets) == key }
            guard !twins.isEmpty else { continue }
            if embedded.cleanOnly == true && !twins.contains(where: { $0.cleanOnly == true }) { add("Clean only") }
            if embedded.blackOnly == true && !twins.contains(where: { $0.blackOnly == true }) { add("Black artists only") }
        }
        return out
    }

    /// The content key of a pocket among a set of pockets (its child pockets are the others it references).
    private static func pocketContentKey(_ pocket: Pocket, among pockets: [Pocket]) -> String {
        CollectionFingerprint.pocket(pocket, children: pockets.filter { $0.id != pocket.id })
    }

    /// The copy a conflict is reported against: the fewest differing members, then the oldest createdAt, then the smallest id.
    private static func closest(_ copies: [Candidate], parsed: ParsedCollectionImport) -> Candidate {
        let fileKeys = Set(parsed.memberKeys)
        var best = copies[0]
        var bestDiff = fileKeys.symmetricDifference(Set(best.contents().keys)).count
        for c in copies.dropFirst() {
            let diff = fileKeys.symmetricDifference(Set(c.contents().keys)).count
            if (diff, c.createdAt, c.ref.id) < (bestDiff, best.createdAt, best.ref.id) {
                best = c
                bestDiff = diff
            }
        }
        return best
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

    /// One existing collection. Its current content is computed only when it is a candidate for a match.
    private struct Candidate {
        var ref: CollectionRef
        var importSourceId: String?
        var importFingerprint: String?
        var createdAt: Double
        var cleanOnly: Bool?
        var blackOnly: Bool?
        var contents: () -> Contents
    }

    /// The current content of a collection, as the comparison needs it.
    private struct Contents {
        var fingerprint: String
        var keys: [String]
        var songIds: [String]
        /// The non-membership content (see `CollectionFingerprint.playlistDetails`).
        var details: String
    }

    private static func candidates(of kind: CollectionImportKind, in lib: CollectionLibrarySnapshot) -> [Candidate] {
        switch kind {
        case .playlist:
            return lib.playlists.map { pl in
                Candidate(ref: CollectionRef(id: pl.id, kind: .playlist, name: pl.name),
                          importSourceId: pl.importSourceId, importFingerprint: pl.importFingerprint,
                          createdAt: pl.createdAt, cleanOnly: pl.cleanOnly, blackOnly: pl.blackOnly,
                          contents: {
                              Contents(fingerprint: CollectionFingerprint.playlist(pl, pockets: lib.pockets),
                                       keys: CollectionFingerprint.memberKeys(playlist: pl, pockets: lib.pockets),
                                       songIds: CollectionFingerprint.songIds(playlist: pl, pockets: lib.pockets),
                                       details: CollectionFingerprint.playlistDetails(pl))
                          })
            }
        case .pocket:
            return lib.pockets.map { p in
                let children = lib.pockets.filter { $0.id != p.id }
                return Candidate(ref: CollectionRef(id: p.id, kind: .pocket, name: p.name),
                                 importSourceId: p.importSourceId, importFingerprint: p.importFingerprint,
                                 createdAt: p.createdAt, cleanOnly: p.cleanOnly, blackOnly: p.blackOnly,
                                 contents: {
                                     Contents(fingerprint: CollectionFingerprint.pocket(p, children: children),
                                              keys: CollectionFingerprint.memberKeys(pocket: p, children: children),
                                              songIds: CollectionFingerprint.songIds(pocket: p, children: children),
                                              details: CollectionFingerprint.pocketDetails(p))
                                 })
            }
        }
    }

    private static func conflict(_ reason: CollectionConflictReason, existing m: Candidate,
                                 parsed: ParsedCollectionImport, snapshot: CollectionLibrarySnapshot) -> CollectionImportConflict {
        let current = m.contents()
        let fileSongs = parsed.songIds
        let libSongs = uniqueSongIds(current.songIds)
        let fileSet = Set(fileSongs), libSet = Set(libSongs)
        let onlyFile = fileSongs.filter { !libSet.contains($0) }
        let onlyLib = libSongs.filter { !fileSet.contains($0) }

        let fileOther = Set(parsed.memberKeys.filter { !$0.hasPrefix("song:") })
        let libOther = Set(current.keys.filter { !$0.hasPrefix("song:") })
        // Order is judged on the distinct members: a song listed twice is a duplicate, not a reordering.
        let fileUnique = uniqueKeys(parsed.memberKeys), libUnique = uniqueKeys(current.keys)
        let sameSets = Set(fileUnique) == Set(libUnique)
        let fileDetails = parsedDetails(parsed)
        let duplicatesDiffer = fileUnique == libUnique && parsed.memberKeys != current.keys

        return CollectionImportConflict(
            reason: reason,
            existing: m.ref,
            fileSongCount: fileSongs.count,
            librarySongCount: libSongs.count,
            onlyInFile: onlyFile.prefix(listLimit).map { CollectionSongRef(id: $0, title: title($0, parsed: parsed, lib: snapshot)) },
            onlyInFileCount: onlyFile.count,
            onlyInLibrary: onlyLib.prefix(listLimit).map { CollectionSongRef(id: $0, title: snapshot.catalogTitle($0) ?? $0) },
            onlyInLibraryCount: onlyLib.count,
            albumsOrPocketsOnlyInFile: fileOther.subtracting(libOther).count,
            albumsOrPocketsOnlyInLibrary: libOther.subtracting(fileOther).count,
            orderDiffers: sameSets && fileUnique != libUnique,
            detailsDiffer: fileDetails != current.details || duplicatesDiffer,
            switchesOnlyInFile: switchesOnlyInFile(m, parsed, in: snapshot))
    }

    private static func uniqueKeys(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    /// The non-membership content of the file, as `Contents.details` computes it for a copy in the library.
    private static func parsedDetails(_ parsed: ParsedCollectionImport) -> String {
        switch parsed.kind {
        case .playlist: return parsed.playlist.map(CollectionFingerprint.playlistDetails) ?? ""
        case .pocket: return parsed.pocket.map(CollectionFingerprint.pocketDetails) ?? ""
        }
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
