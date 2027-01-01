import Foundation

/// Rows for the side-by-side view of two versions (spec §3.2). Pure. Matching is the same as the merge's:
/// chapters pair by node id then name, members by occurrence. Recording matches are not shown here (the diff
/// has no song facts); the merge reports those.
enum VersionDiff {
    struct Row: Identifiable, Equatable, Sendable {
        enum Mark: String, Equatable, Sendable {
            case both, onlyLeft, onlyRight
        }

        /// Unique within one diff: side, chapter, key and position.
        var id: String
        /// The chapter name; empty for a pocket.
        var chapter: String
        /// The member key (`song:ID`, `album:ID`, `pocket:ID`, `text:TEXT`), or `node:ID` for a node with no member id.
        var key: String
        var mark: Mark
    }

    static func rows(_ a: VersionContent, _ b: VersionContent) -> [Row] {
        if let left = a.playlist, let right = b.playlist {
            return playlistRows(left, right)
        }
        if let left = a.pocket, let right = b.pocket {
            return pocketRows(left, right)
        }
        // Different kinds: nothing lines up, every member is one side's.
        return sideRows(a, .onlyLeft) + sideRows(b, .onlyRight)
    }

    private static func playlistRows(_ left: Playlist, _ right: Playlist) -> [Row] {
        var out: [Row] = []
        let pairs = VersionMerge.pairChapters(left.sequences, right.sequences)
        for (li, ri) in pairs.matched {
            let chapter = left.sequences[li].name ?? ""
            out += alignRows(chapter: chapter,
                             left: (left.sequences[li].children ?? []).map(entry),
                             right: (right.sequences[ri].children ?? []).map(entry))
        }
        for li in left.sequences.indices where !pairs.matched.contains(where: { $0.0 == li }) {
            out += alignRows(chapter: left.sequences[li].name ?? "",
                             left: (left.sequences[li].children ?? []).map(entry), right: [])
        }
        for ri in pairs.unmatched {
            out += alignRows(chapter: right.sequences[ri].name ?? "", left: [],
                             right: (right.sequences[ri].children ?? []).map(entry))
        }
        return out
    }

    private static func pocketRows(_ left: Pocket, _ right: Pocket) -> [Row] {
        alignRows(chapter: "", left: members(left), right: members(right))
    }

    private static func members(_ pocket: Pocket) -> [(display: String, match: String?)] {
        pocket.songIds.map { (display: "song:" + $0, match: "song:" + $0) }
            + pocket.albumIds.map { (display: "album:" + $0, match: "album:" + $0) }
            + pocket.childPocketIds.map { (display: "pocket:" + $0, match: "pocket:" + $0) }
    }

    private static func entry(_ node: PlaylistNode) -> (display: String, match: String?) {
        let key = VersionMerge.memberKey(node)
        return (display: key ?? "node:" + node.nodeId, match: key)
    }

    /// Lines up two lists of members. Left order is kept; each unmatched right member is placed after its nearest
    /// earlier matched neighbour, as the merge places it.
    private static func alignRows(chapter: String, left: [(display: String, match: String?)],
                                  right: [(display: String, match: String?)]) -> [Row] {
        let leftKeys = VersionMerge.occurrenceKeys(left.map(\.match))
        let rightKeys = VersionMerge.occurrenceKeys(right.map(\.match))
        var leftIndex: [String: Int] = [:]
        for (i, key) in leftKeys.enumerated() {
            if let key = key { leftIndex[key] = i }
        }
        var marks = [VersionDiff.Row.Mark](repeating: .onlyLeft, count: left.count)
        var anchor = -1
        var inserts: [Int: [Row]] = [:]
        for (j, item) in right.enumerated() {
            if let key = rightKeys[j], let i = leftIndex[key] {
                marks[i] = .both
                anchor = i
            } else {
                inserts[anchor, default: []].append(Row(id: "R|\(chapter)|\(item.display)|\(j)",
                                                        chapter: chapter, key: item.display, mark: .onlyRight))
            }
        }
        var out: [Row] = inserts[-1] ?? []
        for (i, item) in left.enumerated() {
            let prefix = marks[i] == .both ? "B" : "L"
            out.append(Row(id: "\(prefix)|\(chapter)|\(item.display)|\(i)",
                           chapter: chapter, key: item.display, mark: marks[i]))
            out += inserts[i] ?? []
        }
        return out
    }

    private static func sideRows(_ content: VersionContent, _ mark: Row.Mark) -> [Row] {
        let prefix = mark == .onlyLeft ? "L" : "R"
        if let playlist = content.playlist {
            var out: [Row] = []
            for chapter in playlist.sequences {
                let name = chapter.name ?? ""
                for node in chapter.children ?? [] {
                    let display = entry(node).display
                    out.append(Row(id: "\(prefix)|\(name)|\(display)|\(out.count)", chapter: name, key: display, mark: mark))
                }
            }
            return out
        }
        let items = content.pocket.map(members) ?? []
        return items.enumerated().map {
            Row(id: "\(prefix)||\($0.element.display)|\($0.offset)", chapter: "", key: $0.element.display, mark: mark)
        }
    }
}
