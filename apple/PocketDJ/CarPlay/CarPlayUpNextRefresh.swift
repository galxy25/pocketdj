/// When the CarPlay Up Next list is refreshed in place. Pure and Foundation-free so the rule can be
/// unit tested: a head unit's CPListTemplate cannot be driven headless, so the controller only asks
/// this function and does the template work itself.
enum CarPlayUpNextRefresh {
    /// Refresh only when all of these hold:
    /// - the Up Next list is on the stack (a popped list is never updated);
    /// - no tap on one of its rows is being handled (the tap refreshes the list itself, once, when done);
    /// - the song the list was last built with is not the song sounding now.
    /// So a change of song refreshes once, and a second look at the same song does nothing.
    static func shouldRefresh(onStack: Bool, handlingTap: Bool,
                              builtSongId: String?, currentSongId: String?) -> Bool {
        guard onStack, !handlingTap else { return false }
        return builtSongId != currentSongId
    }
}
