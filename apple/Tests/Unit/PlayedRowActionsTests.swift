import XCTest
@testable import PocketDJ

/// The Previously Played row menu (`PlayedRowActions`) shared by the docked panel and the
/// full-screen flank. The SwiftUI menu itself is not unit-testable here; these tests pin the
/// two pieces of logic it relies on: a re-queued row is a FRESH copy, and "Add to Playlist"
/// for a played row files exactly that song through the same `AddToActions` the sheet uses.
@MainActor
final class PlayedRowActionsTests: XCTestCase {

    private func makeStore(_ name: String = #function) -> CollectionsStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-played-\(name)-\(UUID().uuidString).json")
        return CollectionsStore(fileURL: url)
    }

    func testReplayCopyKeepsSongButGetsFreshIdentity() {
        let played = SetlistPlayer.Item(id: "sng_9", title: "Song", artist: "Artist",
                                        lengthMs: 123_000, repeatCount: 2)
        let copy = PlayedRowActions.replayCopy(played)
        XCTAssertEqual(copy.id, played.id)
        XCTAssertEqual(copy.title, played.title)
        XCTAssertEqual(copy.artist, played.artist)
        XCTAssertEqual(copy.lengthMs, played.lengthMs)
        XCTAssertEqual(copy.repeatCount, played.repeatCount)
        XCTAssertNotEqual(copy.uid, played.uid, "a duplicate uid would confuse every uid-keyed queue op")
    }

    func testAddToPlaylistFromPlayedRowFilesThatSong() {
        let store = makeStore()
        let pl = store.createPlaylist("Set")
        let target = AddTarget(kind: .playlist, id: pl.id, sequenceId: pl.sequences.first?.nodeId)
        let played = SetlistPlayer.Item(id: "sng_played", title: "Song", artist: "Artist",
                                        lengthMs: nil, repeatCount: nil)
        // The row's Add to Playlist (menu or VoiceOver action) builds `.song(item.id)`.
        let actions = AddToActions(item: .song(played.id), collections: store)
        XCTAssertFalse(actions.isMember(target))
        actions.toggle(target)
        XCTAssertTrue(store.playlist(pl.id, contains: "sng_played"))
        XCTAssertFalse(store.playlist(pl.id, contains: "sng_other"))
    }

    /// Item 3 (review of 4ac0357b): VoiceOver "Add to Playlist" must follow the SAME condition the
    /// menu uses (`AddToPlaylistMenu.offers`): the id must be in the catalog. A missing id has none.
    func testPlayedRowHasNoAddToPlaylistForAnIdMissingFromTheCatalog() throws {
        let names = PlayedRowActions.accessibilityActionNames(songId: "missing", songsById: [:])
        XCTAssertFalse(names.contains(PlayedRowActions.addToPlaylistName))
        XCTAssertFalse(AddToPlaylistMenu.offers(songId: "missing", songsById: [:]))
    }

    func testPlayedRowOffersAddToPlaylistWhenTheIdIsInTheCatalog() throws {
        let data = try JSONSerialization.data(withJSONObject:
            ["id": "present", "name": "S", "artist": "A", "length": 200_000])
        let song = try JSONDecoder().decode(IndexSong.self, from: data)
        let names = PlayedRowActions.accessibilityActionNames(songId: "present", songsById: ["present": song])
        XCTAssertTrue(names.contains(PlayedRowActions.addToPlaylistName))
    }
}
