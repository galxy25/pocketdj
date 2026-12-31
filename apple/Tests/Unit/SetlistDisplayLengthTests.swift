import XCTest
@testable import PocketDJ

/// The total SHOWN for a set uses a vinyl song's known length (its side segment), while playback
/// keeps its own fields: `lengthMs` (nil for vinyl) and `perPlayMs` (210 s) are never changed.
@MainActor
final class SetlistDisplayLengthTests: XCTestCase {

    /// Digital `d1` (200 s); vinyl `v1` (segment 0–180 s) and `v2` (segment 180–480.5 s) on side `side`.
    private func fixture() throws -> (songs: [String: IndexSong], albums: [String: IndexAlbum]) {
        let d1 = try decodeSong(["id": "d1", "name": "d1", "artist": "A", "length": 200_000])
        let v1 = try decodeSong(["id": "v1", "name": "v1", "artist": "A", "albumId": "side"])
        let v2 = try decodeSong(["id": "v2", "name": "v2", "artist": "A", "albumId": "side"])
        let side = try decodeAlbum([
            "id": "side", "artist": "A", "name": "Side", "trackList": ["v1", "v2"],
            "audioTracks": [["startMs": 0, "endMs": 180_000], ["startMs": 180_000, "endMs": 480_500]],
        ])
        return (["d1": d1, "v1": v1, "v2": v2], ["side": side])
    }

    private func decodeSong(_ obj: [String: Any]) throws -> IndexSong {
        try JSONDecoder().decode(IndexSong.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    private func decodeAlbum(_ obj: [String: Any]) throws -> IndexAlbum {
        try JSONDecoder().decode(IndexAlbum.self, from: JSONSerialization.data(withJSONObject: obj))
    }

    private func build(_ songIds: [String], repeats: [String: Int] = [:],
                       songs: [String: IndexSong], albums: [String: IndexAlbum]) -> (tracks: [SetlistTrack], totalMs: Int) {
        CollectionsStore.buildNowPlayingTracks(songIds: songIds, songsById: songs, repeats: repeats,
                                               variants: [:], studioInfo: [:], studioArtist: "Studio",
                                               shuffle: false, albumsById: albums)
    }

    private func makeStore() -> CollectionsStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-displaylen-\(UUID().uuidString).json")
        return CollectionsStore(fileURL: url)
    }

    // MARK: Before and after Play agree

    func testMixedSetTotalIsTheSameAfterPlayAsBeforeIt() throws {
        let f = try fixture()
        let ids = ["d1", "v1", "v2"]
        let before = CollectionCatalog(songsById: f.songs, albumsById: f.albums, pocketsById: [:])
            .stats(forChapter: PlaylistNode(nodeId: "c", kind: .sequence, name: "A",
                                            children: ids.map { PlaylistNode(nodeId: "n\($0)", kind: .song, songId: $0) }))
        let after = build(ids, songs: f.songs, albums: f.albums)
        XCTAssertEqual(before.runtimeMs, 680_500)
        XCTAssertEqual(after.totalMs, 680_500)
        XCTAssertEqual(after.totalMs, before.runtimeMs)
    }

    func testVinylTrackPlaybackFieldsAreUnchanged() throws {
        let f = try fixture()
        let v1 = build(["v1"], songs: f.songs, albums: f.albums).tracks[0]
        XCTAssertNil(v1.lengthMs, "playback's advance point stays nil for vinyl")
        XCTAssertEqual(v1.perPlayMs, RealizeEngine.defaultTrackMs, "the player still arms 210 s")
        XCTAssertEqual(v1.displayLengthMs, 180_000, "the shown length is the side segment")
        XCTAssertEqual(v1.displayPerPlayMs, 180_000)
        XCTAssertEqual(v1.shownMs, 180_000)
    }

    func testSongWithNoLengthAndNoSegmentStillCountsThe210SecondGuess() throws {
        let lone = try decodeSong(["id": "x", "name": "x", "artist": "A"])
        let t = build(["x"], songs: ["x": lone], albums: [:]).tracks[0]
        XCTAssertNil(t.displayLengthMs)
        XCTAssertEqual(t.shownMs, RealizeEngine.defaultTrackMs)
    }

    // MARK: Repeats still multiply

    func testRepeatsMultiplyTheKnownLength() throws {
        let f = try fixture()
        let built = build(["v1", "d1"], repeats: ["v1": 3], songs: f.songs, albums: f.albums)
        XCTAssertEqual(built.tracks[0].shownMs, 3 * 180_000)
        XCTAssertEqual(built.totalMs, 3 * 180_000 + 200_000)
        XCTAssertEqual(built.tracks[0].perPlayMs, RealizeEngine.defaultTrackMs)
    }

    // MARK: Editing keeps the total right

    func testEditingTheSetKeepsTheTotalRight() throws {
        let f = try fixture()
        let store = makeStore()
        let built = build(["d1", "v1", "v2"], songs: f.songs, albums: f.albums)
        let set = store.playNowPrepared(built.tracks, totalMs: built.totalMs, name: "Set")
        XCTAssertEqual(set.totalMs, 680_500)
        let edited = try XCTUnwrap(store.removeSetlistTrack(setlistId: set.id, at: 0))
        XCTAssertEqual(edited.totalMs, 180_000 + 300_500, "after removing d1, the vinyl songs keep their segments")
    }

    /// A set saved before `displayLengthMs` existed: its vinyl tracks carry no known length. Editing
    /// it fills the length in from the live catalog, so the total is right without a re-Play.
    func testEditingAnOlderSetBackfillsTheKnownLength() throws {
        let f = try fixture()
        let app = AppModel()
        app.songsById = f.songs
        app.albumsById = f.albums
        let store = makeStore()
        store.app = app
        let old = [
            SetlistTrack(songId: "d1", artist: "A", name: "d1", bpm: nil, camelot: nil, lengthMs: 200_000),
            SetlistTrack(songId: "v1", artist: "A", name: "v1", bpm: nil, camelot: nil),
            SetlistTrack(songId: "v2", artist: "A", name: "v2", bpm: nil, camelot: nil),
        ]
        let staleTotal = 200_000 + 2 * RealizeEngine.defaultTrackMs
        let set = store.playNowPrepared(old, totalMs: staleTotal, name: "Old")
        XCTAssertEqual(set.totalMs, staleTotal, "an old set shows the 210 s guess until it is edited")
        let edited = try XCTUnwrap(store.removeSetlistTrack(setlistId: set.id, at: 0))
        XCTAssertEqual(edited.totalMs, 180_000 + 300_500)
        XCTAssertNil(edited.tracks.first?.lengthMs, "the backfill never writes playback's lengthMs")
    }

    // MARK: Older saved sets still decode

    func testOlderSetTrackWithoutDisplayLengthDecodesAndCountsTheGuess() throws {
        let json = #"{"songId":"v1","artist":"A","name":"v1","lengthMs":null,"source":"explicit"}"#
        let t = try JSONDecoder().decode(SetlistTrack.self, from: Data(json.utf8))
        XCTAssertNil(t.displayLengthMs)
        XCTAssertEqual(t.shownMs, RealizeEngine.defaultTrackMs)
    }

    func testDisplayLengthRoundTrips() throws {
        let t = SetlistTrack(songId: "v1", artist: "A", name: "v1", bpm: nil, camelot: nil,
                             lengthMs: nil, displayLengthMs: 180_000)
        let back = try JSONDecoder().decode(SetlistTrack.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back.displayLengthMs, 180_000)
        XCTAssertNil(back.lengthMs)
    }

    /// Item 2 (review of 4ac0357b): the intent path's play items carry PLAYBACK length (`perPlayMs`),
    /// never the display total (`displayLengthMs` / `shownMs`). A vinyl song has no playback length,
    /// so its play item must carry the 210 s per-play default, not the 180 s display length.
    func testIntentPlayItemForVinylCarriesThePerPlayLength() {
        var track = SetlistTrack(songId: "v1", artist: "A", name: "V", bpm: nil, camelot: nil, lengthMs: nil)
        track.displayLengthMs = 180_000
        XCTAssertEqual(track.perPlayMs, RealizeEngine.defaultTrackMs)
        let items = IntentServices.items([track])
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.lengthMs, RealizeEngine.defaultTrackMs)
        XCTAssertNotEqual(items.first?.lengthMs, 180_000)
    }
}
