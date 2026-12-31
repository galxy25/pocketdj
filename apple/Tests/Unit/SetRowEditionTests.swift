import XCTest
@testable import PocketDJ

/// A set view's single-row ▶ (and ⤓) decides the edition from the row's clean-only flag. A locked clean-primary
/// row plays its clean cut with "Prefer explicit" on; a row locked to `.explicit` keeps its explicit cut; an
/// ordinary row is unchanged. The flag comes from the set-view rule (`SetlistDetailView.rowCleanOnly`) and the
/// decision from the same `EditionPolicy.decide` the row uses.
@MainActor
final class SetRowEditionTests: XCTestCase {
    /// sng_c: clean primary with an explicit id (E1). sng_e: explicit with a clean id (C2).
    private struct RowCatalog: CatalogLoading {
        func loadIndex() async throws -> IndexJSON {
            let json = """
            { "manifest": { "sourceName": "Rows", "counts": { "albums": 1, "songs": 2 } },
              "albums": [ { "id": "alb_1", "artist": "Aria", "name": "Night Drive", "genre": "Electronic",
                            "year": 2020, "country": "US", "trackList": ["sng_c","sng_e"], "fileType": "mp3" } ],
              "songs": [
                { "id": "sng_c", "albumId": "alb_1", "artist": "Aria", "name": "Clean Primary", "length": 200000,
                  "explicit": false, "appleMusicId": "C1", "appleMusicIdExplicit": "E1" },
                { "id": "sng_e", "albumId": "alb_1", "artist": "Aria", "name": "Explicit Cut", "length": 201000,
                  "explicit": true, "appleMusicId": "E2", "appleMusicIdClean": "C2" }
              ] }
            """
            return try JSONDecoder().decode(IndexJSON.self, from: Data(json.utf8))
        }
    }

    private func track(_ id: String, name: String, variant: SongVariant?, locked: Bool) -> SetlistTrack {
        var t = SetlistTrack(songId: id, artist: "Aria", name: name, bpm: nil, camelot: nil, lengthMs: 200_000,
                             variant: variant?.rawValue)
        if locked { t.editionLocked = true }
        return t
    }

    private func decide(_ app: AppModel, _ id: String, _ t: SetlistTrack, setClean: Bool = false) -> EditionPolicy.Decision {
        let flag = SetlistDetailView.rowCleanOnly(t, setIsCleanOnly: setClean)
        return EditionPolicy.decide(song: app.songsById[id], collectionCleanOnly: flag, preferExplicitRaw: true)
    }

    func testLockedCleanPrimaryRowPlaysItsCleanCutWithPreferExplicitOn() async {
        let app = AppModel(loader: RowCatalog())
        await app.loadIfNeeded()
        let row = track("sng_c", name: "Clean Primary", variant: nil, locked: true)
        XCTAssertTrue(SetlistDetailView.rowCleanOnly(row, setIsCleanOnly: false))
        let d = decide(app, "sng_c", row)
        XCTAssertEqual(d, EditionPolicy.Decision.unchanged, "the song's own (clean) cut, never the explicit E1")
        XCTAssertNotEqual(d.catalogId, "E1")
    }

    func testRowLockedToExplicitKeepsItsExplicitCut() async {
        let app = AppModel(loader: RowCatalog())
        await app.loadIfNeeded()
        let row = track("sng_c", name: "Clean Primary", variant: .explicit, locked: true)
        XCTAssertFalse(SetlistDetailView.rowCleanOnly(row, setIsCleanOnly: false),
                       "a row locked to .explicit is not clean-only")
        let d = decide(app, "sng_c", row)
        XCTAssertEqual(d.edition, .explicit)
        XCTAssertEqual(d.catalogId, "E1")
    }

    func testOrdinaryRowIsUnchanged() async {
        let app = AppModel(loader: RowCatalog())
        await app.loadIfNeeded()
        let row = track("sng_c", name: "Clean Primary", variant: nil, locked: false)
        XCTAssertFalse(SetlistDetailView.rowCleanOnly(row, setIsCleanOnly: false))
        let d = decide(app, "sng_c", row)
        XCTAssertEqual(d.edition, .explicit, "an ordinary row still follows Prefer explicit")
        XCTAssertEqual(d.catalogId, "E1")
    }

    func testSetCleanOnlyFlagCoversEveryRowOfTheSet() async {
        let app = AppModel(loader: RowCatalog())
        await app.loadIfNeeded()
        let row = track("sng_c", name: "Clean Primary", variant: nil, locked: false)
        XCTAssertTrue(SetlistDetailView.rowCleanOnly(row, setIsCleanOnly: true))
        XCTAssertNil(decide(app, "sng_c", row, setClean: true).edition)
    }
}
