import Foundation

/// The two Now Playing listening filters ("Black artists only", "Clean versions only"), docs/design/np-filters.md.
/// Pure: no player, no UI. `SetlistPlayer` decides WHICH rows a filter refuses; this file decides where the refused
/// rows wait (the set-aside list) and where they return to when the filter goes off.
enum FilterChoice: String, Codable, Equatable {
    /// The listener turned the filter on for this session.
    case on
    /// The listener turned a playlist's own saved setting off for this session only.
    case off
}

/// A row a filter has taken out of the upcoming queue. It is kept, not deleted, so turning the filter off can put it
/// back. `anchor` is the uid of the row just before it in the full original order (which may itself be set aside);
/// the row returns after that anchor.
struct FilterSetAside: Equatable {
    var item: SetlistPlayer.Item
    var anchor: UUID
    /// Refused by the Black artists rule.
    var black: Bool
    /// Refused by the Clean versions rule (an explicit song with no clean cut).
    var clean: Bool
}

enum ListeningFilters {

    /// The fixed anchor for rows refused BEFORE the first row of a new queue (np-filters order fix). Every such row
    /// shares it, so a chip turned off puts them back at the front, in their original order, not at the end.
    static let queueStart = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Splits the upcoming `tail` (the rows after the current one) into rows that play and rows that wait.
    /// `previous` is the uid of the row just before `tail[0]` in the full order (the current row at first).
    /// `refuses` reports which rules refuse a row; a row refused by neither is kept. Order is preserved.
    static func partition(previous: UUID, tail: [SetlistPlayer.Item],
                          refuses: (SetlistPlayer.Item) -> (black: Bool, clean: Bool))
        -> (kept: [SetlistPlayer.Item], aside: [FilterSetAside]) {
        var kept: [SetlistPlayer.Item] = []
        var aside: [FilterSetAside] = []
        var anchor = previous
        for row in tail {
            let r = refuses(row)
            if r.black || r.clean {
                aside.append(FilterSetAside(item: row, anchor: anchor, black: r.black, clean: r.clean))
            } else {
                kept.append(row)
            }
            anchor = row.uid   // the next row's anchor is this one, kept or set aside
        }
        return (kept, aside)
    }

    /// Puts set-aside rows back into `queue` where they belong. `index` is the current row; rows before it have
    /// played. A set-aside row returns directly after its anchor, and a chain of set-aside rows keeps its order.
    /// Rows anchored on `queueStart` return before `queue[0]` while `index` is 0 and are discarded otherwise.
    /// Rows still refused by a filter that is on (`stillRefused`) stay set aside. A row whose anchor has already
    /// played is discarded for this run. A row whose anchor is gone for any other reason is appended at the end.
    /// `index` is the position of the same current row in the returned queue (rows put before it shift it).
    static func restore(queue: [SetlistPlayer.Item], index: Int, aside: [FilterSetAside],
                        stillRefused: (FilterSetAside) -> Bool)
        -> (queue: [SetlistPlayer.Item], aside: [FilterSetAside], index: Int) {
        var waiting: [FilterSetAside] = []
        var restorable: [FilterSetAside] = []
        for row in aside {
            if stillRefused(row) { waiting.append(row) } else { restorable.append(row) }
        }
        let waitingIds = Set(waiting.map(\.item.uid))
        // Children of each anchor, in set-aside order.
        var childrenByAnchor: [UUID: [FilterSetAside]] = [:]
        for row in restorable { childrenByAnchor[row.anchor, default: []].append(row) }
        var placed = Set<UUID>()   // rows whose fate is decided: emitted, or discarded because their turn passed

        var out: [SetlistPlayer.Item] = []
        // Places the set-aside rows that wait on `anchor`, and (depth first, iteratively: a long run of set-aside
        // rows must not exhaust the stack) the rows that wait on those, in order.
        func place(after anchor: UUID, live: Bool) {
            // Depth-first, in order: each kid is emitted, then its own waiting rows, then the next kid.
            var stack: [FilterSetAside] = (childrenByAnchor[anchor] ?? []).reversed()
            while let kid = stack.popLast() {
                guard !placed.contains(kid.item.uid) else { continue }
                placed.insert(kid.item.uid)
                if live { out.append(kid.item) }
                stack.append(contentsOf: (childrenByAnchor[kid.item.uid] ?? []).reversed())
            }
        }
        // Rows refused before the first row: live only while the first row has not played yet.
        let leading = out.count
        place(after: queueStart, live: index == 0)
        let leadingLive = out.count - leading
        var currentAt = index + leadingLive
        for (position, row) in queue.enumerated() {
            out.append(row)
            if position == index { currentAt = out.count - 1 }
            // Rows before the current one have played: their waiting rows are discarded for this run.
            place(after: row.uid, live: position >= index)
        }
        // Anchors that are not in the queue. A waiting anchor keeps its rows waiting; any other gone anchor
        // appends them at the end.
        for row in restorable where !placed.contains(row.item.uid) {
            if waitingIds.contains(row.anchor) {
                waiting.append(row)
                continue
            }
            placed.insert(row.item.uid)
            out.append(row.item)
            place(after: row.item.uid, live: true)
        }
        return (out, waiting, currentAt)
    }
}

/// What a filter's problem line says until it is resolved (np-filters §4.5).
enum FilterProblem: Equatable {
    /// Nothing upcoming is left; rows are set aside by a filter that is on. Undo puts them back.
    case nothingLeft
    /// The Black artists list did not load in time, so the filter stayed off.
    case listDidNotLoad
}

extension FilterProblem {
    /// The one line every surface shows for this problem (iPhone chips, tvOS row). Same copy everywhere.
    var text: String {
        switch self {
        case .nothingLeft:
            return "Nothing else in this queue matches. Music stops after this song."
        case .listDidNotLoad:
            return "Couldn't load the Black artists list, so the filter stayed off. Try again when you're online."
        }
    }
}

/// Everything the Now Playing surfaces need to draw the two listening-filter chips (np-filters §8.5). Built by
/// `SetlistPlayer.listeningFilterStatus`; surfaces read this and never read the underlying flags.
struct ListeningFilterStatus: Equatable {
    struct One: Equatable {
        /// In force for this session, whichever layer turned it on.
        var on: Bool
        /// On because the playing playlist saves the setting, and this session has made no choice of its own.
        var fromPlaylist: Bool
    }
    var black: One
    var clean: One
    /// False when nothing is playing: the chips are disabled.
    var hasSession: Bool
    var problem: FilterProblem?
    /// Rows set aside by each filter.
    var leftOutBlack: Int
    var leftOutClean: Int
}
