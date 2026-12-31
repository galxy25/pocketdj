import Foundation

/// What the CarPlay Up Next list is built from: the sounding song, the sounding index, and the rows in
/// order. Rows are compared by uid, not song id, so a removed row, a moved row and an adjacent duplicate
/// of the same song each change the snapshot.
struct CarPlayUpNextSnapshot: Equatable {
    var songId: String?
    var index: Int
    var rows: [UUID]
}

/// When the CarPlay Up Next list is refreshed in place. Pure and unit tested: a head unit's CPListTemplate
/// cannot be driven headless, so the controller asks this rule and does the template work itself.
enum CarPlayUpNextRefresh {
    /// Refresh when the list is on the stack and the snapshot it was built from differs from the current one.
    /// A tap that edits the queue rebuilds the list itself; the observer runs after that synchronous work and
    /// finds the snapshot already equal, so the tap needs no flag of its own.
    static func shouldRefresh(onStack: Bool, built: CarPlayUpNextSnapshot?, current: CarPlayUpNextSnapshot) -> Bool {
        guard onStack else { return false }
        return built != current
    }
}
