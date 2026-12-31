import XCTest
import ZIPFoundation
@testable import PocketDJ

/// Tests for the full backup `.pocketdj.zip` (the shared-subset native owns):
/// export→import round-trip (collections + edits survive, ids reminted), the PWA's
/// schemaVersion 1|2 tolerance, and that a backup omitting items/art still imports.
final class BackupZipTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    func testBackupExportNeverCarriesAmPlaylistId() throws {
        var pk = CollectionsFactory.makePocket("P", now: 1_000); pk.amPlaylistId = "p.AM1"
        var pl = CollectionsFactory.makePlaylist("L", now: 1_000); pl.amPlaylistId = "p.AM2"
        let zip = try BackupZip.export(sources: [], pockets: [pk], playlists: [pl], setlists: [], editsData: Data("{}".utf8))
        XCTAssertFalse(String(decoding: try XCTUnwrap(entry("pockets.json", in: zip)), as: UTF8.self).contains("amPlaylistId"))
        XCTAssertFalse(String(decoding: try XCTUnwrap(entry("playlists.json", in: zip)), as: UTF8.self).contains("amPlaylistId"))
    }

    // MARK: Export → import round-trip (collections + edits survive, ids reminted)

    @MainActor
    func testFullBackupRoundTrip() async throws {
        let app = AppModel(loader: TestData.StubLoader())
        await app.loadIfNeeded()
        let s = makeStore()
        s.app = app
        let pocket = s.createPocket("Warmups")
        s.addSong("sng_1", toPocket: pocket.id)
        let pl = s.createPlaylist("Night Set", songIds: ["sng_1", "sng_2"])
        s.addPocketRef(pocket.id, toPlaylist: pl.id)
        _ = s.realize(playlistId: pl.id, seed: "fixed")   // a frozen setlist

        var albumEdit = AlbumEdit(); albumEdit.year = 1999
        let edits = makeEdits()
        edits.setAlbum("alb_42", albumEdit)

        let sources = [SourceConfig(name: "My Vinyl", urlString: "https://example/index.json")]

        // EXPORT
        let zipData = try BackupZip.export(sources: sources, pockets: s.pockets,
                                           playlists: s.playlists, setlists: s.setlists,
                                           editsData: try edits.exportData())

        // Manifest is PWA-shaped + native-flagged.
        let man = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(entry("manifest.json", in: zipData))) as? [String: Any])
        XCTAssertEqual(man["app"] as? String, "pocketdj")
        XCTAssertEqual(man["kind"] as? String, "backup")
        XCTAssertEqual(man["schemaVersion"] as? Int, 2)
        XCTAssertEqual(man["portable"] as? Bool, false)
        let counts = try XCTUnwrap(man["counts"] as? [String: Any])
        XCTAssertEqual(counts["items"] as? Int, 0)        // client-only: catalog omitted
        XCTAssertEqual(counts["art"] as? Int, 0)
        XCTAssertEqual(counts["pockets"] as? Int, 1)
        XCTAssertEqual(counts["playlists"] as? Int, 1)
        // Native does NOT bundle the catalog.
        XCTAssertNil(entry("items.json", in: zipData))

        // IMPORT into a FRESH store + edits.
        let s2 = makeStore()
        let edits2 = makeEdits()
        let (payload, skipped) = try BackupZip.import(data: zipData)
        let added = s2.mergeBackupCollections(pockets: payload.pockets, playlists: payload.playlists,
                                              setlists: payload.setlists)
        try edits2.importData(try XCTUnwrap(payload.editsData))

        // Collections survived…
        XCTAssertEqual(added.pockets, 1)
        XCTAssertEqual(added.playlists, 1)
        XCTAssertEqual(added.setlists, 1)
        XCTAssertEqual(s2.pockets.first?.name, "Warmups")
        XCTAssertEqual(s2.playlists.first?.name, "Night Set")
        // …with ids PRESERVED (match-by-id merge — so a re-import merges, never duplicates).
        XCTAssertEqual(s2.pockets.first?.id, pocket.id)
        XCTAssertEqual(s2.playlists.first?.id, pl.id)
        // Setlist re-pointed at the reminted playlist.
        XCTAssertEqual(s2.setlists.first?.playlistId, s2.playlists.first?.id)
        // Playlist's pocket node remapped to the reminted pocket.
        let pocketNode = s2.playlists.first?.sequences.flatMap { $0.children ?? [] }.first { $0.kind == .pocket }
        XCTAssertEqual(pocketNode?.pocketId, s2.pockets.first?.id)
        // Edits survived.
        XCTAssertEqual(edits2.albumEdit("alb_42")?.year, 1999)
        // Sources travel.
        XCTAssertEqual(payload.sources.first?.name, "My Vinyl")
        // Nothing skipped (no catalog in a native backup).
        XCTAssertEqual(skipped.items, 0)
        XCTAssertEqual(skipped.art, 0)
    }

    // MARK: Favorites round-trip through the backup (♥ + un-favorite tombstones + appleMusicId)

    @MainActor
    func testFavoritesRoundTripThroughBackup() throws {
        let favA = makeFavorites()
        favA.set("sng_am", favorited: true, appleMusicId: "12345")   // Apple Music ♥ (keeps its id)
        favA.set("sng_vinyl", favorited: true, appleMusicId: nil)    // vinyl ♥ (no AM id)
        favA.set("sng_gone", favorited: false, appleMusicId: nil)    // deliberate un-favorite (tombstone)

        // EXPORT a full backup carrying favorites, then IMPORT into a FRESH favorites store.
        let zip = try BackupZip.export(sources: [], pockets: [], playlists: [], setlists: [],
                                       editsData: Data("{}".utf8), favoritesData: favA.exportData())
        XCTAssertNotNil(entry("favorites.json", in: zip), "favorites travel in the backup zip")
        let (payload, _) = try BackupZip.import(data: zip)
        let favB = makeFavorites()
        let adopted = favB.importMerging(data: try XCTUnwrap(payload.favoritesData))

        XCTAssertEqual(adopted, 3)
        XCTAssertTrue(favB.isFavorite("sng_am"))
        XCTAssertTrue(favB.isFavorite("sng_vinyl"))
        XCTAssertFalse(favB.isFavorite("sng_gone"))
        // The un-favorite TOMBSTONE survives (present but not favorited) — not merely absent.
        XCTAssertNotNil(favB.entry("sng_gone"))
        XCTAssertEqual(favB.entry("sng_gone")?.favorited, false)
        // The Apple Music link is preserved (so a later outbound push can resolve it).
        XCTAssertEqual(favB.entry("sng_am")?.appleMusicId, "12345")
    }

    /// Restore merges by song, NEWEST edit wins — an older backup ♥ never resurrects a song the
    /// user has since un-favorited locally.
    @MainActor
    func testFavoritesRestoreDoesNotClobberNewerLocalEdit() throws {
        // A backup that recorded sng_x as favorited at an OLD timestamp.
        let olderBackup = Data(#"{"schemaVersion":1,"entries":[{"songId":"sng_x","favorited":true,"atMs":1000}]}"#.utf8)
        let local = makeFavorites()
        local.set("sng_x", favorited: false, appleMusicId: nil)   // local un-favorite, stamped "now" (>> 1000)
        local.importMerging(data: olderBackup)
        XCTAssertFalse(local.isFavorite("sng_x"), "the newer local un-favorite wins over the older backup ♥")
    }

    // MARK: Idempotent import — re-import merges by id, never duplicates a collection or a song

    @MainActor
    func testReimportIsIdempotentAndDoesNotDuplicate() async throws {
        let app = AppModel(loader: TestData.StubLoader())
        await app.loadIfNeeded()
        let src = makeStore(); src.app = app
        let pocket = src.createPocket("Warmups")
        src.addSong("sng_1", toPocket: pocket.id)
        _ = src.createPlaylist("Set", songIds: ["sng_1", "sng_2"])
        let zip = try BackupZip.export(sources: [], pockets: src.pockets, playlists: src.playlists,
                                       setlists: src.setlists, editsData: Data("{}".utf8))
        let (payload, _) = try BackupZip.import(data: zip)

        let dest = makeStore(); dest.app = app
        dest.mergeBackupCollections(pockets: payload.pockets, playlists: payload.playlists,
                                    setlists: payload.setlists, folders: payload.folders)
        XCTAssertEqual(dest.pockets.count, 1)
        XCTAssertEqual(dest.playlists.count, 1)

        // Import the SAME backup AGAIN — must not duplicate the pocket, the playlist, or its songs.
        dest.mergeBackupCollections(pockets: payload.pockets, playlists: payload.playlists,
                                    setlists: payload.setlists, folders: payload.folders)
        XCTAssertEqual(dest.pockets.count, 1, "no duplicate pocket on re-import")
        XCTAssertEqual(dest.playlists.count, 1, "no duplicate playlist on re-import")
        XCTAssertEqual(dest.pockets[0].songIds, ["sng_1"], "no duplicate song in the pocket")
        // The playlist's default chapter still has exactly its two songs (no dupes).
        let songNodes = dest.playlists[0].sequences.flatMap { $0.children ?? [] }.filter { $0.kind == .song }
        XCTAssertEqual(songNodes.compactMap(\.songId), ["sng_1", "sng_2"])
    }

    /// A MODIFIED re-import (same id, an added song) merges the new member in — one collection, both
    /// songs, the pre-existing one not duplicated.
    @MainActor
    func testModifiedReimportMergesNewMembersById() async throws {
        let app = AppModel(loader: TestData.StubLoader())
        await app.loadIfNeeded()
        let dest = makeStore(); dest.app = app
        let src = makeStore(); src.app = app
        let pk = src.createPocket("Crate")
        src.addSong("sng_1", toPocket: pk.id)

        let zip1 = try BackupZip.export(sources: [], pockets: src.pockets, playlists: [], setlists: [], editsData: Data("{}".utf8))
        let (p1, _) = try BackupZip.import(data: zip1)
        dest.mergeBackupCollections(pockets: p1.pockets, playlists: [], setlists: [], folders: p1.folders)

        // Add a second song to the SAME pocket and re-import.
        src.addSong("sng_2", toPocket: pk.id)
        let zip2 = try BackupZip.export(sources: [], pockets: src.pockets, playlists: [], setlists: [], editsData: Data("{}".utf8))
        let (p2, _) = try BackupZip.import(data: zip2)
        dest.mergeBackupCollections(pockets: p2.pockets, playlists: [], setlists: [], folders: p2.folders)

        XCTAssertEqual(dest.pockets.count, 1, "merged by id, not duplicated")
        XCTAssertEqual(dest.pockets[0].songIds, ["sng_1", "sng_2"], "new song unioned in; existing not duplicated")
    }

    // MARK: A backup omitting items/art still imports (and reports skips when present)

    func testImportToleratesMissingItemsAndArt() throws {
        // Bare backup: only collections + a manifest, no items.json / art.
        let data = try makeZip([
            "manifest.json": Data(#"{"app":"pocketdj","kind":"backup","schemaVersion":2,"counts":{}}"#.utf8),
            "pockets.json": Data("[]".utf8),
            "playlists.json": Data("[]".utf8),
        ])
        let (payload, skipped) = try BackupZip.import(data: data)
        XCTAssertTrue(payload.pockets.isEmpty)
        XCTAssertEqual(skipped.items, 0)
        XCTAssertEqual(skipped.art, 0)
    }

    func testImportReportsSkippedCatalog() throws {
        // A PWA-style portable backup that bundles items + an art entry: native skips
        // them but counts them.
        let items = #"[{"id":"sng_1"},{"id":"sng_2"}]"#
        let data = try makeZip([
            "manifest.json": Data(#"{"app":"pocketdj","schemaVersion":2,"counts":{}}"#.utf8),
            "items.json": Data(items.utf8),
            "art/alb_1.webp": Data([0x00, 0x01, 0x02]),
            "pockets.json": Data("[]".utf8),
        ])
        let (_, skipped) = try BackupZip.import(data: data)
        XCTAssertEqual(skipped.items, 2)
        XCTAssertEqual(skipped.art, 1)
    }

    // MARK: PWA schemaVersion 1|2 tolerance + missing-kind backup

    func testImportToleratesV1NoCollections() throws {
        // A v1 PWA backup: sources + items only, no pockets/playlists, no `kind`.
        let data = try makeZip([
            "manifest.json": Data(#"{"app":"pocketdj","schemaVersion":1,"counts":{"sources":1,"items":3,"art":0}}"#.utf8),
            "sources.json": Data("[]".utf8),
            "items.json": Data(#"[{"id":"a"},{"id":"b"},{"id":"c"}]"#.utf8),
        ])
        let (payload, skipped) = try BackupZip.import(data: data)
        XCTAssertTrue(payload.pockets.isEmpty)
        XCTAssertTrue(payload.playlists.isEmpty)
        XCTAssertEqual(skipped.items, 3)
    }

    func testImportRejectsForeignApp() throws {
        let data = try makeZip(["manifest.json": Data(#"{"app":"someotherapp","schemaVersion":2}"#.utf8)])
        XCTAssertThrowsError(try BackupZip.import(data: data))
    }

    // MARK: Routing — a full backup is detected as .backup

    func testDetectKindBackup() throws {
        let zipData = try BackupZip.export(sources: [], pockets: [], playlists: [], setlists: [],
                                           editsData: Data("{}".utf8))
        XCTAssertEqual(CollectionsStore.detectKind(data: zipData), .backup)
    }

    func testDetectKindBackupFromPWAManifestNoKind() throws {
        // PWA backup omits `kind` but has sources/items + no playlist.json/pocket.json.
        let data = try makeZip([
            "manifest.json": Data(#"{"app":"pocketdj","schemaVersion":2,"counts":{}}"#.utf8),
            "sources.json": Data("[]".utf8),
            "items.json": Data("[]".utf8),
        ])
        XCTAssertEqual(CollectionsStore.detectKind(data: data), .backup)
    }

    // MARK: helpers

    @MainActor private func makeStore() -> CollectionsStore {
        CollectionsStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-bk-\(UUID().uuidString).json"))
    }

    @MainActor private func makeEdits() -> EditsStore {
        EditsStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-bk-edits-\(UUID().uuidString).json"))
    }

    @MainActor private func makeFavorites() -> FavoritesStore {
        FavoritesStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-bk-fav-\(UUID().uuidString).json"))
    }

    private func makeZip(_ files: [String: Data]) throws -> Data {
        let archive = try XCTUnwrap(try? Archive(accessMode: .create))
        for (name, data) in files {
            try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                let start = data.index(data.startIndex, offsetBy: Int(position))
                return data[start..<data.index(start, offsetBy: size)]
            }
        }
        return try XCTUnwrap(archive.data)
    }

    private func entry(_ name: String, in zipData: Data) -> Data? {
        guard let archive = try? Archive(data: zipData, accessMode: .read), let e = archive[name] else { return nil }
        var out = Data()
        _ = try? archive.extract(e, skipCRC32: true) { out.append($0) }
        return out
    }
}
