import Foundation

// Display telemetry: the recovery decision (docs/design/display-telemetry.md §5).
//
// Recovery is a safety net, not the fix. The stale state is always logged BEFORE any correction
// (`DisplayWatch` writes the MISMATCH line and the incident first), so a heal can never hide the
// bug. Recovery must never touch playback. This file only decides WHETHER a surface may be
// rebuilt; the rebuild itself is not wired yet (see the report).

/// Pure policy: at most one heal per song, never while a finger is down or a sheet is open.
struct DisplayHealPolicy: Sendable {
    private(set) var healedSongs: Set<String> = []

    /// May the surface be rebuilt now for this finding?
    mutating func mayHeal(songId: String, fingerDown: Bool, sheetOpen: Bool) -> Bool {
        guard !fingerDown, !sheetOpen else { return false }
        guard !healedSongs.contains(songId) else { return false }
        healedSongs.insert(songId)
        return true
    }
}

/// Outcome of the one look after a heal, written as `healed=true|false`.
enum DisplayHealResult {
    /// Recovered: the surface now matches the model.
    case healed
    /// Still wrong after the rebuild.
    case stillStale

    var logValue: String { self == .healed ? "true" : "false" }
}
