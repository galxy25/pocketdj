import Foundation
import CryptoKit

// ============================================================================
// MARK: - Content fingerprint for imported collections (pure)
// ============================================================================
//
// A fingerprint says WHAT a playlist or pocket contains, so importing the same file twice is recognised
// and a changed file is recognised as a changed file. It is computed from content only, never from ids
// that a device mints, so the same content hashes the same on every device.
//
// Included: names, descriptions, chapter names and order, every node in order (kind, referenced songs and
// albums, text, note, repeat count), and pockets by CONTENT: a pocket's songs, albums, notes, repeats and
// its child pockets' content, recursively. Excluded: timestamps, node ids, pocket ids, JSON key order, Apple
// Music links, folder placement. Those do not describe the music.
//
// Determinism: trees are serialized with `JSONSerialization` `.sortedKeys`.

enum CollectionFingerprint {

    /// Fingerprint of a playlist. Pockets it references (and their child pockets) count by content.
    static func playlist(_ playlist: Playlist, pockets: [Pocket]) -> String {
        let index = PocketIndex(pockets)
        return digest([
            "kind": "playlist",
            "name": playlist.name,
            "description": playlist.description ?? "",
            "targetMs": playlist.targetMs ?? -1,
            "chapters": playlist.sequences.map { seq -> [String: Any] in
                ["name": seq.name ?? "", "nodes": nodeTree(seq.children ?? [], index)]
            },
        ])
    }

    /// Fingerprint of a pocket and the child pockets it references (by content).
    static func pocket(_ pocket: Pocket, children: [Pocket]) -> String {
        let index = PocketIndex([pocket] + children)
        return digest(["kind": "pocket", "pocket": index.hash(pocket.id)])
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

    // MARK: Member keys and songs (content, in playback order)

    /// The playlist's members in playback order: `song:ID`, `album:ID`, and `pocket:HASH` (a pocket by its
    /// content). Text and sequence nodes are not members.
    static func memberKeys(playlist: Playlist, pockets: [Pocket]) -> [String] {
        let index = PocketIndex(pockets)
        var out: [String] = []
        func walk(_ nodes: [PlaylistNode]) {
            for n in nodes {
                switch n.kind {
                case .song: if let s = n.songId { out.append("song:\(s)") }
                case .album: if let a = n.albumId { out.append("album:\(a)") }
                case .pocket: if let p = n.pocketId { out.append("pocket:\(index.hash(p))") }
                case .sequence: walk(n.children ?? [])
                case .text: break
                }
            }
        }
        for seq in playlist.sequences { walk(seq.children ?? []) }
        return out
    }

    /// The pocket's members: its songs, albums, then its child pockets (by content).
    static func memberKeys(pocket: Pocket, children: [Pocket]) -> [String] {
        let index = PocketIndex([pocket] + children)
        return pocket.songIds.map { "song:\($0)" } + pocket.albumIds.map { "album:\($0)" }
            + pocket.childPocketIds.map { "pocket:\(index.hash($0))" }
    }

    /// Every song the playlist plays: its own song nodes, and the songs of each pocket it references
    /// (and their child pockets), each pocket once, in playback order.
    static func songIds(playlist: Playlist, pockets: [Pocket]) -> [String] {
        let index = PocketIndex(pockets)
        var out: [String] = []
        var seen = Set<String>()
        func walk(_ nodes: [PlaylistNode]) {
            for n in nodes {
                switch n.kind {
                case .song: if let s = n.songId { out.append(s) }
                case .pocket: if let p = n.pocketId { addPocket(p) }
                case .sequence: walk(n.children ?? [])
                case .album, .text: break
                }
            }
        }
        func addPocket(_ id: String) {
            guard let p = index.pocket(id), seen.insert(id).inserted else { return }
            out += p.songIds
            p.childPocketIds.forEach(addPocket)
        }
        for seq in playlist.sequences { walk(seq.children ?? []) }
        return out
    }

    /// The songs of a pocket and its child pockets, in order.
    static func songIds(pocket: Pocket, children: [Pocket]) -> [String] {
        let index = PocketIndex([pocket] + children)
        var out: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            guard let p = index.pocket(id), seen.insert(id).inserted else { return }
            out += p.songIds
            p.childPocketIds.forEach(add)
        }
        add(pocket.id)
        return out
    }

    // MARK: Trees

    /// The non-membership part of a playlist: name, description, target, chapter names, and every node's
    /// kind, text, note, repeat count and target. Song, album and pocket references are left out, so this
    /// says what differs even when the songs differ too.
    static func playlistDetails(_ playlist: Playlist) -> String {
        digest([
            "name": playlist.name,
            "description": playlist.description ?? "",
            "targetMs": playlist.targetMs ?? -1,
            "chapters": playlist.sequences.map { seq -> [String: Any] in
                ["name": seq.name ?? "", "nodes": nodeTree(seq.children ?? [], PocketIndex([]), members: false)]
            },
        ])
    }

    /// The non-membership part of a pocket: name, kind, description, notes, and the multiset of repeat counts
    /// (song ids left out, so the same counts under other songs still compare equal).
    static func pocketDetails(_ pocket: Pocket) -> String {
        digest([
            "name": pocket.name,
            "kind": pocket.kind.rawValue,
            "description": pocket.description ?? "",
            "notes": pocket.notes.sorted { $0.position < $1.position }.map(\.text),
            "repeats": pocket.songRepeats.values.map { String($0) }.sorted(),
        ])
    }

    private static func nodeTree(_ nodes: [PlaylistNode], _ index: PocketIndex, members: Bool = true) -> [[String: Any]] {
        // Details mode drops a member node that carries nothing of its own (no note, repeat or target): it only
        // says the member is there, and membership is compared separately. Text and chapter nodes stay.
        let kept = members ? nodes : nodes.filter { n in
            let isMember = n.kind == .song || n.kind == .album || n.kind == .pocket
            let carriesDetail = !(n.note ?? "").isEmpty || (n.repeatCount ?? 1) != 1 || n.targetMs != nil
            return !isMember || carriesDetail
        }
        return kept.map { n in
            [
                "kind": n.kind.rawValue,
                "song": members ? (n.songId ?? "") : "",
                "album": members ? (n.albumId ?? "") : "",
                "pocket": members ? (n.pocketId.map { index.hash($0) } ?? "") : "",
                "text": n.text ?? "",
                "name": n.name ?? "",
                "note": n.note ?? "",
                "repeat": n.repeatCount ?? 1,
                "targetMs": n.targetMs ?? -1,
                "children": nodeTree(n.children ?? [], index, members: members),
            ]
        }
    }

    /// SHA-256 hex of the canonical JSON for `tree`.
    static func digest(_ tree: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A pocket's own content, without its id (ids are minted per device) and without its child links.
private func pocketFields(_ p: Pocket) -> [String: Any] {
    [
        "name": p.name,
        "kind": p.kind.rawValue,
        "description": p.description ?? "",
        "songs": p.songIds,
        "albums": p.albumIds,
        "notes": p.notes.sorted { $0.position < $1.position }.map(\.text),
        "repeats": p.songRepeats.mapValues { $0 },
    ]
}

/// Pockets by id, with content hashes. A pocket's hash covers its own content and its child pockets'
/// hashes. Cycle-guarded: a pocket that reaches itself hashes the back-edge as "cycle". A missing child
/// hashes as "missing". The first pocket with an id wins.
private struct PocketIndex {
    private let byId: [String: Pocket]

    init(_ pockets: [Pocket]) {
        byId = Dictionary(pockets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func pocket(_ id: String) -> Pocket? { byId[id] }

    func hash(_ id: String) -> String { hash(id, path: []) }

    private func hash(_ id: String, path: Set<String>) -> String {
        guard let p = byId[id] else { return "missing" }
        guard !path.contains(id) else { return "cycle" }
        var tree = pocketFields(p)
        let inner = path.union([id])
        tree["children"] = p.childPocketIds.map { hash($0, path: inner) }
        return CollectionFingerprint.digest(tree)
    }
}

// ============================================================================
// MARK: - Member keys (pure; used by the import comparison)
// ============================================================================

extension Playlist {
    /// Every song, album and pocket the playlist references, in playback order (chapter by chapter,
    /// depth first). Text and sequence nodes are not members. Pocket keys carry ids here: for comparison
    /// use `CollectionFingerprint.memberKeys`.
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

    /// Song ids the playlist's own song nodes reference, in playback order (pocket songs not included).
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
