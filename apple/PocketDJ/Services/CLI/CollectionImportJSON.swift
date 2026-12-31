import Foundation

// ============================================================================
// MARK: - `collections import` outcome as the wire JSON (app side)
// ============================================================================
//
// The shape the tool renders and `--json` prints. Keys are part of the CLI contract
// (docs/design/pocketdj-cli.md, "collections import"), so renaming one is a breaking change.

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
