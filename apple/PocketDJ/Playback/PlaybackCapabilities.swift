import Foundation

/// What a song can do, decided by its source (docs/design/youtube-source.md). UI and the sequencer ask
/// this instead of checking a source directly. YouTube songs only play in YouTube's visible embedded
/// player while the app is open, so they can't play in the background, in the car, on Apple TV, in Mix
/// or stems, and can't be ripped or kept offline. Shared fixture with Android:
/// docs/design/fixtures/youtube-capabilities.json.
enum PlaybackCapability: String, CaseIterable, Sendable {
    case play, background, carPlay, mix, stems, rip, offline, tv
}

enum PlaybackCapabilities {
    static func allowed(songId: String) -> Set<PlaybackCapability> {
        YouTubeSongsStore.videoId(fromSongId: songId) != nil ? [.play] : Set(PlaybackCapability.allCases)
    }

    static func can(_ c: PlaybackCapability, songId: String) -> Bool { allowed(songId: songId).contains(c) }

    /// The plain-language reason a control is disabled for this song, or nil when it's allowed.
    static func reason(_ c: PlaybackCapability, songId: String) -> String? {
        guard !can(c, songId: songId) else { return nil }
        switch c {
        case .background: return "YouTube plays while PocketDJ is open"
        case .carPlay:    return "YouTube plays on your phone screen, not in the car"
        case .tv:         return "YouTube songs don't play on Apple TV"
        case .mix, .stems: return "Mix and stems need the song's audio, which YouTube doesn't allow"
        case .rip, .offline: return "YouTube doesn't allow saving songs"
        case .play:       return nil
        }
    }
}
