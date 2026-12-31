import Foundation
import CryptoKit

// ============================================================================
// MARK: - Content fingerprint for imported collections (pure)
// ============================================================================
//
// A fingerprint says WHAT a file's playlist or pocket contains, so importing the same file twice is
// recognised and a changed file is recognised as a changed file. It is computed from the file's own
// source content BEFORE ids are reminted, so it does not depend on the importing device.
//
// Included: names, descriptions, chapter names and order, every node in order (kind, referenced ids,
// text, note, repeat count), pocket contents (ordered songs, albums, child pockets, notes, repeats).
// Excluded: timestamps, node ids, JSON key order, Apple Music links, folder placement. Those do not
// describe the music, so changing them must not look like a changed file.
//
// Determinism: the tree is serialized with `JSONSerialization` `.sortedKeys`, so the same content
// always hashes the same on every device and OS version.

enum CollectionFingerprint {

    /// Fingerprint of a playlist plus the pockets it references (the same set the zip carries).
    static func playlist(_ playlist: Playlist, pockets: [Pocket]) -> String {
        digest([
            "kind": "playlist",
            "name": playlist.name,
            "description": playlist.description ?? "",
            "targetMs": playlist.targetMs ?? -1,
            "chapters": playlist.sequences.map { seq -> [String: Any] in
                ["name": seq.name ?? "", "nodes": nodeTree(seq.children ?? [])]
            },
            "pockets": pockets.sorted { $0.id < $1.id }.map(pocketTree),
        ])
    }

    /// Fingerprint of a pocket plus the child pockets it references.
    static func pocket(_ pocket: Pocket, children: [Pocket]) -> String {
        digest([
            "kind": "pocket",
            "pocket": pocketTree(pocket),
            "children": children.sorted { $0.id < $1.id }.map(pocketTree),
        ])
    }

    /// Copy for EXPORT: the lineage id (the first id this collection ever had) and the fingerprint of
    /// its current content. Existing stamps are kept for the id, so a copy re-exported keeps its origin.
    static func stampedPlaylist(_ playlist: Playlist, pockets: [Pocket]) -> Playlist {
        var c = playlist
        c.importSourceId = playlist.importSourceId ?? playlist.id
        c.importFingerprint = self.playlist(playlist, pockets: pockets)
        return c
    }

    /// Copy for EXPORT: the pocket twin of `stampedPlaylist`.
    static func stampedPocket(_ pocket: Pocket, children: [Pocket]) -> Pocket {
        var c = pocket
        c.importSourceId = pocket.importSourceId ?? pocket.id
        c.importFingerprint = self.pocket(pocket, children: children)
        return c
    }

    // MARK: Trees

    private static func nodeTree(_ nodes: [PlaylistNode]) -> [[String: Any]] {
        nodes.map { n in
            [
                "kind": n.kind.rawValue,
                "song": n.songId ?? "",
                "album": n.albumId ?? "",
                "pocket": n.pocketId ?? "",
                "text": n.text ?? "",
                "name": n.name ?? "",
                "note": n.note ?? "",
                "repeat": n.repeatCount ?? 1,
                "targetMs": n.targetMs ?? -1,
                "children": nodeTree(n.children ?? []),
            ]
        }
    }

    private static func pocketTree(_ p: Pocket) -> [String: Any] {
        [
            "id": p.id,
            "name": p.name,
            "kind": p.kind.rawValue,
            "description": p.description ?? "",
            "songs": p.songIds,
            "albums": p.albumIds,
            "children": p.childPocketIds,
            "notes": p.notes.sorted { $0.position < $1.position }.map(\.text),
            "repeats": p.songRepeats.mapValues { $0 },
        ]
    }

    // MARK: Hashing

    /// SHA-256 hex of the canonical JSON for `tree`.
    static func digest(_ tree: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// ============================================================================
// MARK: - Member keys (pure; used by the import comparison)
// ============================================================================

extension Playlist {
    /// Every song, album and pocket the playlist references, in playback order (chapter by chapter,
    /// depth first). Text and sequence nodes are not members.
    var orderedMemberKeys: [String] {
        var out: [String] = []
        func walk(_ nodes: [PlaylistNode]) {
            for n in nodes {
                switch n.kind {
                case .song: if let s = n.songId { out.append("song:\(s)") }
                case .album: if let a = n.albumId { out.append("album:\(a)") }
                case .pocket: if let p = n.pocketId { out.append("pocket:\(p)") }
                case .sequence: walk(n.children ?? [])
                case .text: break
                }
            }
        }
        for seq in sequences { walk(seq.children ?? []) }
        return out
    }

    /// Song ids only, in playback order (a song may appear twice; both occurrences are kept).
    var orderedSongIds: [String] {
        orderedMemberKeys.compactMap { $0.hasPrefix("song:") ? String($0.dropFirst(5)) : nil }
    }
}

extension Pocket {
    /// Song and album keys in pocket order, the same shape as `Playlist.orderedMemberKeys`.
    var orderedMemberKeys: [String] {
        songIds.map { "song:\($0)" } + albumIds.map { "album:\($0)" } + childPocketIds.map { "pocket:\($0)" }
    }

    var orderedSongIds: [String] { songIds }
}
