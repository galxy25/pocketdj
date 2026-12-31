import CryptoKit
import Foundation

/// One version of a playlist or a pocket, as the duplicate screen, the merge and the import resolver see it.
/// Exactly one of `playlist` / `pocket` is set. Plain values: no store, no UI.
struct VersionContent: Equatable, Sendable {
    var playlist: Playlist?
    var pocket: Pocket?
    /// Pockets that came with it: a file's pockets, or a stored version's.
    var pockets: [Pocket] = []
    var items = PortableItems.Payload()

    var kind: CollectionImportKind? {
        if playlist != nil { return .playlist }
        if pocket != nil { return .pocket }
        return nil
    }

    var id: String? { playlist?.id ?? pocket?.id }

    /// Stable across launches: SHA-256 over canonical JSON for the collections, and a fixed field order for the
    /// portable items. The resolver refuses when this moved on while the screen was open.
    var contentKey: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var text = ""
        if let playlist, let data = try? encoder.encode(playlist) { text += String(decoding: data, as: UTF8.self) }
        if let pocket, let data = try? encoder.encode(pocket) { text += "\n" + String(decoding: data, as: UTF8.self) }
        for child in pockets {
            if let data = try? encoder.encode(child) { text += "\n" + String(decoding: data, as: UTF8.self) }
        }
        for s in items.songs {
            text += "\nS|\(s.id)|\(s.name)|\(s.artist)|\(s.albumId ?? "")|\(s.trackNumber.map(String.init) ?? "")"
                + "|\(s.year.map(String.init) ?? "")|\(s.lengthMs.map(String.init) ?? "")|\(s.bpm.map { "\($0)" } ?? "")"
                + "|\(s.key ?? "")|\(s.camelot ?? "")|\(s.appleMusicId ?? "")"
        }
        for a in items.albums {
            text += "\nA|\(a.id)|\(a.name)|\(a.artist)|\(a.trackIds.joined(separator: ","))|\(a.coverArtUrl ?? "")"
                + "|\(a.genre ?? "")|\(a.year.map(String.init) ?? "")"
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
