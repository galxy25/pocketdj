import Foundation

// ============================================================================
// MARK: - `collections import` outcome as the wire JSON (app side)
// ============================================================================
//
// The shape the tool renders and `--json` prints. Keys are part of the CLI contract
// (docs/design/pocketdj-cli.md, "collections import"), so renaming one is a breaking change.

/// What `collections import` does with a conflict (docs/design/playlist-duplicates.md, CLI). `plain` is no flag.
enum CollectionImportResolve: Equatable, Sendable {
    case plain, merge, replace, keepBoth

    /// `resolve` on the wire: "merge" | "replace" | "keepBoth". With no `resolve`, `keepBoth: true` still means keep both.
    static func from(_ req: CLIRequest) -> CollectionImportResolve? {
        guard let raw = req.string("resolve") else { return req.bool("keepBoth") ? .keepBoth : .plain }
        switch raw {
        case "merge": return .merge
        case "replace": return .replace
        case "keepBoth": return .keepBoth
        default: return nil
        }
    }
}

enum CollectionImportJSON {

    static func value(_ outcome: CollectionImportOutcome) -> CLIJSONValue {
        switch outcome {
        case .imported(let done):
            return .object([
                "outcome": .string("imported"),
                "collection": .string(collectionId(done.ref)),
                "kind": .string(done.ref.kind.rawValue),
                "name": .string(done.ref.name),
                "songCount": .int(done.songCount),
                "keptBoth": .bool(done.keptBoth),
                "unresolved": songList(done.unresolved, count: done.unresolvedCount),
            ])
        case .alreadyImported(let ref):
            return .object([
                "outcome": .string("already_imported"),
                "collection": .string(collectionId(ref)),
                "kind": .string(ref.kind.rawValue),
                "name": .string(ref.name),
            ])
        case .conflict(let c):
            return .object([
                "outcome": .string("conflict"),
                "reason": .string(c.reason.rawValue),
                "collection": .string(collectionId(c.existing)),
                "kind": .string(c.existing.kind.rawValue),
                "name": .string(c.existing.name),
                "fileSongCount": .int(c.fileSongCount),
                "librarySongCount": .int(c.librarySongCount),
                "onlyInFile": songList(c.onlyInFile, count: c.onlyInFileCount),
                "onlyInLibrary": songList(c.onlyInLibrary, count: c.onlyInLibraryCount),
                "albumsOrPocketsOnlyInFile": .int(c.albumsOrPocketsOnlyInFile),
                "albumsOrPocketsOnlyInLibrary": .int(c.albumsOrPocketsOnlyInLibrary),
                "orderDiffers": .bool(c.orderDiffers),
                "detailsDiffer": .bool(c.detailsDiffer),
                "differences": .array(c.differences.map { .string($0) }),
            ])
        case .mergedCollectionsFile(let playlists, let pockets, let updated, let opened):
            var out: [String: CLIJSONValue] = [
                "outcome": .string("merged_collections"),
                "playlists": .int(playlists),
                "pockets": .int(pockets),
                "updated": .int(updated),
            ]
            if let ref = opened {
                out["collection"] = .string(collectionId(ref))
                out["name"] = .string(ref.name)
            }
            return .object(out)
        }
    }

    /// The outcome of a merge or a replace, as the wire JSON. `changed` and `not_readable` wrote nothing.
    static func resolved(_ outcome: DuplicateOutcome, resolve: CollectionImportResolve,
                         unresolved: [CollectionSongRef], unresolvedCount: Int,
                         title: (String) -> String?) -> CLIJSONValue {
        switch outcome {
        case .done(let ref, let added, let removed, let leftOut, let sameRecording, let settingsKept, let undo):
            var out: [String: CLIJSONValue] = [
                "outcome": .string(resolve == .replace ? "replaced" : "merged"),
                "collection": .string(collectionId(ref)),
                "kind": .string(ref.kind.rawValue),
                "name": .string(ref.name),
                "added": .int(added),
                "removed": .int(removed),
                "sameRecording": .array(sameRecording.map { (pair: SameRecording) -> CLIJSONValue in
                    .object(["kept": .string(bareId(pair.kept)), "other": .string(bareId(pair.other))])
                }),
                "leftOut": .object([
                    "count": .int(leftOut.count),
                    "songs": .array(leftOut.map { (key: String) -> CLIJSONValue in
                        let id = bareId(key)
                        return .object(["id": .string(id), "title": .string(title(id) ?? id)])
                    }),
                ]),
                "settingsKept": .array(settingsKept.map { .string($0) }),
                "unresolved": songList(unresolved, count: unresolvedCount),
            ]
            if let undo {
                // The stored version is kept for 180 days (playlist-duplicates.md §6). `undo` is the key `collections undo` takes.
                let until = Date().addingTimeInterval(180 * 86_400)
                out["undoUntil"] = .string(String(ISO8601DateFormatter().string(from: until).prefix(10)))
                out["undo"] = .string(CollectionsStore.undoHandle(for: undo))
            }
            return .object(out)
        case .changed:
            return .object(["outcome": .string("changed")])
        case .notReadable:
            return .object(["outcome": .string("not_readable")])
        case .disabled:
            return .object(["outcome": .string("not_in_this_build")])
        }
    }

    /// A member key (`song:ID`) without its kind prefix.
    private static func bareId(_ key: String) -> String {
        String(key.split(separator: ":", maxSplits: 1).last ?? "")
    }

    /// The `collections add` / `collections list` id form: `playlist:ID` or `pocket:ID`.
    static func collectionId(_ ref: CollectionRef) -> String {
        "\(ref.kind.rawValue):\(ref.id)"
    }

    private static func songList(_ songs: [CollectionSongRef], count: Int) -> CLIJSONValue {
        .object([
            "count": .int(count),
            "songs": .array(songs.map { .object(["id": .string($0.id), "title": .string($0.title)]) }),
        ])
    }
}
