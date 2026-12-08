import Foundation

/// The Settings ▸ Playback ▸ Smart Shuffle knobs, as the plain value the planner reads.
struct SmartShuffleSettings: Sendable, Equatable {
    /// Sprinkle recommended songs not in the source list (default ON).
    var recs = true
    /// One recommendation after every N source rows (3…10).
    var recEvery = 5
    /// No artist inside N-1 slots of itself (1…6).
    var artistSpacing = 4
    /// No album inside N slots of itself (0…4).
    var albumSpacing = 2
}

extension SettingsStore {
    var smartShuffleSettings: SmartShuffleSettings {
        SmartShuffleSettings(recs: smartShuffleRecs, recEvery: smartShuffleRecEvery,
                             artistSpacing: smartShuffleArtistSpacing, albumSpacing: smartShuffleAlbumSpacing)
    }

    /// What the boolean shuffle surfaces (lock screen, widget, Siri) mean by "on".
    var stickyShuffleMode: ShuffleMode { lastShuffleMode == "smart" ? .smart : .shuffle }
}
