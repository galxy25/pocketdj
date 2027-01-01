import Foundation

// The Compare screen reaches the store through `DuplicateCompareStore`. Every method it needs already exists on
// `CollectionsStore` except the live song lookup, which is added here so the engine files stay untouched.

extension CollectionsStore: DuplicateCompareStore {
    func liveSong(_ id: String) -> DuplicateLiveSong? {
        guard let song = app?.songsById[id] else { return nil }
        return DuplicateLiveSong(name: song.name, artist: song.artist, appleMusicId: song.appleMusicId,
                                 explicit: song.explicit ?? false)
    }
}
