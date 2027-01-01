import XCTest
@testable import PocketDJ

/// The merge-synced document driven through CloudSyncService itself: two or three simulated devices,
/// each with its own state file and document, all sharing ONE in-memory cloud. The "store" is the
/// plain JSON file (applyMerged just writes it), so these tests exercise the engine's merge, base,
/// conditional-save and quiet-pass rules without a CollectionsStore.
@MainActor
final class CloudSyncMergeEngineTests: XCTestCase {

    /// The merge tests exercise the merge: the switch's default is ON for this class (the shipped default is OFF).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    /// In-memory cloud with change tags, a racing hook, and a save counter.
    actor SharedCloud: CloudDocDatabase {
        var docs: [String: CloudDoc] = [:]
        var saveCount = 0
        var tagCounter = 0
        /// Runs once, just before the next conditional save is evaluated (simulates another device
        /// writing between this device's fetch and its save).
        var beforeConditionalSave: (@Sendable () async -> Void)?
        /// Runs once, inside the next fetch of a document, before the copy is returned (a fetch held open).
        var beforeFetch: (@Sendable () async -> Void)?
        func setFetchRacer(_ hook: (@Sendable () async -> Void)?) { beforeFetch = hook }

        func accountAvailable() async -> Bool { true }
        var refusesMeta = false
        func setRefusesMeta(_ on: Bool) { refusesMeta = on }
        func fetchMeta(keys: [String]) async throws -> [String: Double] {
            if refusesMeta { throw URLError(.notConnectedToInternet) }
            if let hook = beforeFetchMeta { beforeFetchMeta = nil; await hook() }
            return Dictionary(uniqueKeysWithValues: keys.compactMap { k in docs[k].map { (k, $0.modifiedAtMs) } })
        }
        func fetch(_ key: String) async throws -> CloudDoc? {
            let copy = docs[key]
            if let hook = beforeFetch { beforeFetch = nil; await hook() }
            return copy
        }
        func save(_ doc: CloudDoc) async throws { docs[doc.key] = stamped(doc); saveCount += 1 }
        func saveIfUnchanged(_ doc: CloudDoc) async throws -> CloudSaveOutcome {
            if let hook = beforeConditionalSave {
                beforeConditionalSave = nil
                await hook()
            }
            if refusesSaves { throw URLError(.cannotWriteToFile) }
            guard docs[doc.key]?.changeTag == doc.changeTag else { return .conflict }
            let stored = stamped(doc)
            docs[doc.key] = stored
            saveCount += 1
            return .saved(changeTag: stored.changeTag)
        }
        func delete(_ key: String) async throws { docs[key] = nil }
        func deleteAll(_ keys: [String]) async throws { for k in keys { docs[k] = nil } }
        /// Another device's (or an OLD build's) whole-document write, as it would land in the cloud.
        func externalWrite(_ key: String, payload: Data, modifiedAtMs: Double, device: String) {
            docs[key] = stamped(CloudDoc(key: key, payload: payload, modifiedAtMs: modifiedAtMs,
                                         deviceName: device))
            saveCount += 1
        }
        private func stamped(_ doc: CloudDoc) -> CloudDoc {
            tagCounter += 1
            var out = doc
            out.changeTag = "tag-\(tagCounter)"
            return out
        }
        /// Conditional saves throw while this is set (an upload iCloud refuses, for example a full account).
        var refusesSaves = false
        func setRefusesSaves(_ on: Bool) { refusesSaves = on }
        func setRacer(_ hook: (@Sendable () async -> Void)?) { beforeConditionalSave = hook }
        /// Runs once, just before the next metadata fetch (the first await of a pass).
        var beforeFetchMeta: (@Sendable () async -> Void)?
        func setFetchMetaRacer(_ hook: (@Sendable () async -> Void)?) { beforeFetchMeta = hook }
        func count() -> Int { saveCount }
        func payload(_ key: String) -> SyncJSON? { docs[key].flatMap { try? SyncJSON.parse($0.payload) } }
    }

    /// One simulated device: its document file, its base snapshot, and its own sync service.
    @MainActor
    final class Device {
        let name: String
        let file: URL
        let svc: CloudSyncService
        init(name: String, file: URL, svc: CloudSyncService) {
            self.name = name; self.file = file; self.svc = svc
        }
    }

    private var root: URL!
    /// Monotonic clock for file modification times, so every local edit is strictly newer.
    private var clock: Double = 1_800_000_000_000

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-merge-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Each device's store-version counter (the test's stand-in for CollectionsStore.saveVersion).
    private var counters: [String: EditCounter] = [:]

    private func device(_ name: String, cloud: SharedCloud, withSongs: Bool = false,
                        mergeHook: MergeHook? = nil, checksLoss: Bool = false, eraseCounter: EditCounter? = nil,
                        flushFails: Bool = false, readableHook: HopGate? = nil, readCheckHook: HopGate? = nil,
                        withProfile: Bool = false, unguardedApply: Bool = false,
                        changeGate: (@Sendable (Data, Data?, Bool) async -> CollectionsBackups.Gate)? = nil) -> Device {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("collections.json")
        let base = dir.appendingPathComponent("collections.json.sync-base")
        let svc = CloudSyncService(database: cloud, enabled: { true },
                                   stateURL: dir.appendingPathComponent("state.json"))
        let counter = EditCounter()
        counters[name] = counter
        let eraseClosure: (() -> Int)? = eraseCounter.map { erases in { erases.value } }
        svc.register("collections", fileURL: file, merge: CloudSyncService.MergeSeam(
            baseURL: base,
            prepareLocal: flushFails ? { () -> Bool in false } : { () -> Bool in true },
            // The readable-part hop runs this closure off the main actor; a test holds it open through `readableHook`.
            readablePart: checksLoss ? { data in
                readableHook?.run()
                return CollectionsSyncMerge.readablePartBytes(data)
            } : nil,
            holdsNothing: checksLoss ? { CollectionsSyncMerge.holdsNoCollections($0) } : nil,
            applyPartial: checksLoss ? { data in
                // unguardedApply drops this store recheck, so only the pass's own checks stand between an edit and the write.
                if !unguardedApply {
                    let now = (try? Data(contentsOf: file)) ?? Data("{}".utf8)
                    guard CollectionsSyncMerge.holdsNoCollections(now) else { return false }
                }
                return (try? data.write(to: file, options: .atomic)) != nil
            } : nil,
            applyMerged: { data in (try? data.write(to: file, options: .atomic)) != nil },
            version: { counter.value },
            eraseCount: eraseClosure,
            merge: { b, l, c, ctx in
                // The hook runs where the real merge runs: inside the merge pass, off the main actor.
                mergeHook?.run()
                return CollectionsSyncMerge.mergeAppliedFromBase(base: b, local: l, cloud: c, context: ctx).document
            },
            // The app wires the typed-model check (PocketDJApp); tests opt in so other fixtures keep their behavior.
            // readCheckHook runs inside the first typed-model check, which the no-base readable check (off the main actor) makes.
            losesData: checksLoss ? { json in
                readCheckHook?.run()
                return CollectionsSyncMerge.typedRoundTripLoses(json)
            } : { _ in false }, changeGate: changeGate))
        if withProfile {
            // A plain document (no merge seam), as the profile is registered in the app.
            svc.register("profile", fileURL: dir.appendingPathComponent("profile.json"))
        }
        if withSongs {
            // The imported-songs document, merged with the same function the app registers.
            let songs = dir.appendingPathComponent("songs.json")
            svc.register("imported-songs", fileURL: songs, merge: CloudSyncService.MergeSeam(
                baseURL: songs.appendingPathExtension("sync-base"), prepareLocal: nil,
                applyMerged: { data in (try? data.write(to: songs, options: .atomic)) != nil },
                merge: { _, local, cloudDoc, context in
                    ImportedSongsSyncMerge.merge(local: local, cloud: cloudDoc, nowMs: context.nowMs)
                }))
        }
        return Device(name: name, file: file, svc: svc)
    }

    // MARK: - Imported songs travel with the playlists that use them

    private func songsFile(_ d: Device) -> URL { d.file.deletingLastPathComponent().appendingPathComponent("songs.json") }

    private func songEntry(_ id: String, addedAt: Double) -> SyncJSON {
        .object(["songId": .string(id), "title": .string("Song \(id)"), "artist": .string("Outside the catalog"),
                 "addedAtMs": .number(addedAt)])
    }

    /// Writes the imported-songs document the way the store does (songs plus any removal tombstones).
    private func writeSongs(_ d: Device, _ songs: [SyncJSON], tombstones: [String: Double] = [:]) {
        var o: [String: SyncJSON] = ["schemaVersion": .number(1), "songs": .array(songs), "albums": .array([])]
        if !tombstones.isEmpty { o["tombstones"] = .object(["songs": .object(tombstones.mapValues { .number($0) })]) }
        try? SyncJSON.object(o).canonicalData.write(to: songsFile(d), options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tick() / 1000)],
                                               ofItemAtPath: songsFile(d).path)
    }

    private func songIds(_ d: Device) -> [String] {
        let doc = (try? SyncJSON.parse(Data(contentsOf: songsFile(d))))
        return (doc?.objectValue?["songs"]?.arrayValue ?? []).compactMap { $0.objectValue?["songId"]?.stringValue }
    }

    /// A playlist whose only content is one song node: it needs that song's details to play.
    private func playlistUsing(_ id: String, songId: String) -> SyncJSON {
        .object([
            "id": .string(id), "name": .string("Imported \(id)"), "updatedAt": .number(clock),
            "createdAt": .number(10),
            "sequences": .array([.object(["children": .array([.object(["kind": .string("song"),
                                                                       "songId": .string(songId)])])])]),
        ])
    }

    func testImportedSongsTravelWithThePlaylistThatUsesThem() async {
        let cloud = SharedCloud()
        let a = device("A-songs", cloud: cloud, withSongs: true)
        let b = device("B-songs", cloud: cloud, withSongs: true)
        writeDoc(a, doc([playlist("X", name: "Old")])); writeSongs(a, []); await sync(a)
        await sync(b)

        // A imports playlist P, whose song S1 is outside the catalog. B only plays X, while offline from the import.
        writeDoc(a, doc([playlistUsing("P", songId: "S1"), playlist("X", name: "Old")]))
        writeSongs(a, [songEntry("S1", addedAt: tick())])
        await sync(a)
        play(b, "X"); await sync(b)
        await sync(b); await sync(a)

        XCTAssertEqual(names(a), ["P", "X"])
        XCTAssertEqual(names(b), ["P", "X"])
        XCTAssertEqual(songIds(a), ["S1"], "A keeps the song details")
        XCTAssertEqual(songIds(b), ["S1"], "B gets the song details with the playlist, not a stale empty file")

        // B removes S1 (a user Remove leaves a tombstone). Both devices drop the details.
        let removedAt = tick()
        writeSongs(b, [], tombstones: ["S1": removedAt]); await sync(b)
        await sync(a)
        XCTAssertEqual(songIds(a), [])
        XCTAssertEqual(songIds(b), [])

        // A re-imports S1 later than the tombstone. It must come back on both devices.
        let original = tick()
        let reAddedAt = ImportedSongsSyncMerge.stamp(addedAtMs: original, tombstoneMs: removedAt, nowMs: tick())
        writeSongs(a, [songEntry("S1", addedAt: reAddedAt)], tombstones: ["S1": removedAt]); await sync(a)
        await sync(b); await sync(a)
        XCTAssertEqual(songIds(a), ["S1"], "a re-import brings a removed song back despite its tombstone")
        XCTAssertEqual(songIds(b), ["S1"])
    }

    // MARK: - Local edits (what the store would have written)

    private func tick() -> Double { clock += 1_000; return clock }

    private func writeDoc(_ d: Device, _ doc: SyncJSON) {
        try? doc.canonicalData.write(to: d.file, options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tick() / 1000)],
                                               ofItemAtPath: d.file.path)
    }

    private func readDoc(_ d: Device) -> SyncJSON {
        (try? SyncJSON.parse(Data(contentsOf: d.file))) ?? .object(["playlists": .array([])])
    }

    private func playlist(_ id: String, name: String, updatedAt: Double = 100, lastPlayedAt: Double? = nil) -> SyncJSON {
        var o: [String: SyncJSON] = ["id": .string(id), "name": .string(name),
                                     "updatedAt": .number(updatedAt), "createdAt": .number(10),
                                     "sequences": .array([])]
        if let lastPlayedAt { o["lastPlayedAt"] = .number(lastPlayedAt) }
        return .object(o)
    }

    private func doc(_ playlists: [SyncJSON], tombstones: [String: Double] = [:]) -> SyncJSON {
        var o: [String: SyncJSON] = ["schemaVersion": .number(7), "pockets": .array([]),
                                     "playlists": .array(playlists), "setlists": .array([]),
                                     "folders": .array([])]
        if !tombstones.isEmpty {
            o["tombstones"] = .object(["playlists": .object(tombstones.mapValues { .number($0) })])
        }
        return .object(o)
    }

    private func names(_ d: Device) -> [String] {
        (readDoc(d).objectValue?["playlists"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue }.sorted()
    }

    private func playlistsOf(_ d: Device) -> [SyncJSON] {
        readDoc(d).objectValue?["playlists"]?.arrayValue ?? []
    }

    private func importPlaylist(_ d: Device, _ id: String) {
        var playlists = playlistsOf(d)
        playlists.append(playlist(id, name: "Imported \(id)", updatedAt: clock))
        writeDoc(d, doc(playlists))
    }

    private func play(_ d: Device, _ id: String) {
        let stamp = clock
        let updated = playlistsOf(d).map { p -> SyncJSON in
            guard p.objectValue?["id"]?.stringValue == id, case .object(var o) = p else { return p }
            o["lastPlayedAt"] = .number(stamp)
            return .object(o)
        }
        writeDoc(d, doc(updated))
    }

    private func delete(_ d: Device, _ id: String) {
        let kept = playlistsOf(d).filter { $0.objectValue?["id"]?.stringValue != id }
        writeDoc(d, doc(kept, tombstones: [id: clock]))
    }

    private func rename(_ d: Device, _ id: String, to name: String) {
        let stamp = clock
        let updated = playlistsOf(d).map { p -> SyncJSON in
            guard p.objectValue?["id"]?.stringValue == id, case .object(var o) = p else { return p }
            o["name"] = .string(name)
            o["updatedAt"] = .number(stamp)
            return .object(o)
        }
        writeDoc(d, doc(updated))
    }

    /// Two passes of a device, the way the app runs them (launch pass, then a tick).
    private func sync(_ d: Device) async { await d.svc.syncNow() }

    // MARK: - The "Merge playlists across devices" switch (OFF = last-writer-wins, as before the merge)

    /// The store writes the library exactly as the last-writer-wins build did when the switch is OFF: the merge keys (writer marker,
    /// tombstones, conflicts, member records, applied set) are left out of the bytes. ON keeps them. Breakage: remove the `else`
    /// branch in CollectionsCodec.encode (CollectionsSchema.swift) → the OFF bytes carry the keys and this fails.
    func testSwitchOffWritesNoMergeKeysAndOnKeepsThem() throws {
        var library = CollectionsDocument(playlists: [], tombstones: ["playlists": ["gone": 5]])
        library.conflicts = [.object(["kind": .string("playlists"), "id": .string("p1")])]
        let off = try SyncJSON.parse(CollectionsCodec.encode(library, mergeRecords: false)).objectValue ?? [:]
        for key in ["syncFormat", "tombstones", "conflicts", "memberRecords", "appliedMembers"] {
            XCTAssertNil(off[key], "OFF must not write \(key)")
        }
        let on = try SyncJSON.parse(CollectionsCodec.encode(library, mergeRecords: true)).objectValue ?? [:]
        XCTAssertNotNil(on["syncFormat"], "ON keeps the writer marker")
        XCTAssertNotNil(on["tombstones"], "ON keeps the tombstones")
    }

    /// With the switch OFF the document a device pushes is the bytes the last-writer-wins build wrote for the same library, even
    /// when the device's own copy held merge records before: the pushed copy is exactly the store's OFF bytes, and no merge key
    /// appears in it. Breakage: make the merge run when OFF (activeMerge returns entry.merge) → the pushed bytes are a merged copy
    /// with the writer marker, and the byte equality fails.
    func testSwitchOffPushesTheLastWriterWinsBytesEvenWhenMergeRecordsExist() async throws {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        a.svc.mergeAcrossDevices = { false }
        var library = CollectionsDocument(playlists: [], tombstones: ["playlists": ["gone": 5]])
        library.conflicts = [.object(["kind": .string("playlists"), "id": .string("p1")])]
        let offBytes = try CollectionsCodec.encode(library, mergeRecords: false)
        try offBytes.write(to: a.file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tick() / 1000)], ofItemAtPath: a.file.path)
        await sync(a)
        let pushed = await cloud.payload("collections")
        XCTAssertEqual(pushed?.canonicalData, try SyncJSON.parse(offBytes).canonicalData,
                       "OFF pushes the last-writer-wins bytes unchanged")
        for key in ["syncFormat", "tombstones", "conflicts", "memberRecords", "appliedMembers"] {
            XCTAssertNil(pushed?.objectValue?[key], "OFF pushes no \(key)")
        }
    }

    /// OFF is the last-writer-wins rule: a newer cloud copy replaces the local one, and a newer local copy is pushed whole.
    /// Breakage: merge while OFF → the pulled copy is a union and the pushed copy is a merged one, so the asserts fail.
    func testSwitchOffNewerCloudReplacesLocalAndNewerLocalIsPushedWhole() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        let b = device("B", cloud: cloud)
        a.svc.mergeAcrossDevices = { false }
        b.svc.mergeAcrossDevices = { false }
        writeDoc(a, doc([playlist("p1", name: "One")]))
        await sync(a)
        clock += 10_000     // past the 2 s of clock slack the last-writer-wins rule allows
        writeDoc(b, doc([playlist("p1", name: "Renamed")]))
        await sync(b)
        await sync(a)
        XCTAssertEqual(playlistsOf(a).first?.objectValue?["name"]?.stringValue, "Renamed",
                       "OFF: the newer cloud copy replaces the local one")
        clock += 10_000     // past the 2 s of clock slack the last-writer-wins rule allows
        writeDoc(a, doc([playlist("p1", name: "Renamed"), playlist("p9", name: "Nine")]))
        await sync(a)
        let pushed = await cloud.payload("collections")
        XCTAssertEqual(pushed?.canonicalData, readDoc(a).canonicalData, "OFF: the newer local copy is pushed whole")
    }

    /// OFF leaves no merge base behind, so the first ON pass starts clean and unions both devices' playlists, losing nothing.
    /// Breakage: keep a base while OFF (skip clearMergeState) → the base file exists after the OFF passes and the first assert fails.
    func testSwitchOffLeavesNoBaseSoTheFirstOnPassUnions() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        let b = device("B", cloud: cloud)
        a.svc.mergeAcrossDevices = { false }
        b.svc.mergeAcrossDevices = { false }
        writeDoc(a, doc([playlist("p1", name: "One")]))
        await sync(a)
        await sync(b)
        let baseA = a.file.deletingLastPathComponent().appendingPathComponent("collections.json.sync-base")
        XCTAssertFalse(FileManager.default.fileExists(atPath: baseA.path), "OFF keeps no merge base")
        a.svc.mergeAcrossDevices = { true }
        b.svc.mergeAcrossDevices = { true }
        writeDoc(a, doc([playlist("p1", name: "One"), playlist("p2", name: "Two")]))
        writeDoc(b, doc([playlist("p1", name: "One"), playlist("p3", name: "Three")]))
        await sync(a)
        await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["p1", "p2", "p3"], "ON from no base: nothing lost on A")
        XCTAssertEqual(names(b), ["p1", "p2", "p3"], "ON from no base: nothing lost on B")
    }

    /// Switch OFF then ON on two devices loses nothing: a playlist added while OFF reaches the other device, and turning ON
    /// afterwards keeps every playlist on both. Breakage: make ON skip the merge (so the first ON pass overwrites) → a playlist
    /// present on only one side disappears on that side and the assertion fails.
    func testSwitchOffThenOnLosesNothingOnEitherDevice() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        let b = device("B", cloud: cloud)
        a.svc.mergeAcrossDevices = { false }
        b.svc.mergeAcrossDevices = { false }
        writeDoc(a, doc([playlist("p1", name: "One")]))
        await sync(a)
        await sync(b)
        clock += 10_000     // past the 2 s of clock slack the last-writer-wins rule allows
        writeDoc(b, doc([playlist("p1", name: "One"), playlist("p2", name: "Two")]))
        await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["p1", "p2"], "OFF: the playlist added on B reaches A")
        a.svc.mergeAcrossDevices = { true }
        b.svc.mergeAcrossDevices = { true }
        await sync(a)
        await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["p1", "p2"], "ON: nothing lost on A")
        XCTAssertEqual(names(b), ["p1", "p2"], "ON: nothing lost on B")
    }

    // MARK: - Scenarios

    /// A imports while B only plays. Both orders.
    func testImportWhileOtherDevicePlaysKeepsBothPlaylists() async {
        for importFirst in [true, false] {
            let cloud = SharedCloud()
            let a = device("A-\(importFirst)", cloud: cloud)
            let b = device("B-\(importFirst)", cloud: cloud)
            writeDoc(a, doc([playlist("X", name: "Old")])); await sync(a)
            await sync(b)
            if importFirst {
                importPlaylist(a, "P"); await sync(a)
                play(b, "X"); await sync(b)
            } else {
                play(b, "X"); await sync(b)
                importPlaylist(a, "P"); await sync(a)
            }
            await sync(b); await sync(a)
            XCTAssertEqual(names(a), ["P", "X"])
            XCTAssertEqual(names(b), ["P", "X"])
        }
    }

    /// B is offline while A imports; B plays; B comes back.
    func testOfflineDeviceComesBackAfterImport() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "Old")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P"); await sync(a)
        play(b, "X")                       // B plays while offline: no pass runs for B
        await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["P", "X"])
        XCTAssertEqual(names(b), ["P", "X"])
    }

    /// The Apple TV: a third device that only plays.
    func testPlayOnlyThirdDeviceNeverLosesAnImport() async {
        let cloud = SharedCloud()
        let phone = device("phone", cloud: cloud), tv = device("tv", cloud: cloud)
        writeDoc(phone, doc([playlist("X", name: "Old")])); await sync(phone)
        await sync(tv)
        importPlaylist(phone, "P"); await sync(phone)
        play(tv, "X"); await sync(tv)
        await sync(phone)
        XCTAssertEqual(names(phone), ["P", "X"])
        XCTAssertEqual(names(tv), ["P", "X"])
    }

    func testDeleteOnOneDeviceWhileOtherPlays() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X"), playlist("Y", name: "Y")])); await sync(a)
        await sync(b)
        delete(a, "Y"); await sync(a)
        play(b, "Y"); await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["X"])
        XCTAssertEqual(names(b), ["X"])
    }

    func testDeleteOnOneDeviceWhileOtherEdits() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("Y", name: "Y")])); await sync(a)
        await sync(b)
        delete(a, "Y"); await sync(a)
        rename(b, "Y", to: "Renamed"); await sync(b)
        await sync(a)
        XCTAssertEqual(names(a), ["Y"], "the edit made after the base beats the deletion")
        XCTAssertEqual(names(b), ["Y"])
    }

    /// Both edit the same playlist: both versions survive, and both devices settle on the same bytes.
    func testBothEditConvergesWithBothVersions() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "Base")])); await sync(a)
        await sync(b)
        rename(a, "X", to: "From A"); await sync(a)
        rename(b, "X", to: "From B"); await sync(b)
        await sync(a); await sync(b)
        let conflicts = readDoc(a).objectValue?["conflicts"]?.arrayValue ?? []
        XCTAssertEqual(conflicts.count, 1)
        let kept = Set(playlistsOf(a).compactMap { $0.objectValue?["name"]?.stringValue }
                        + conflicts.compactMap { $0.objectValue?["payload"]?.objectValue?["name"]?.stringValue })
        XCTAssertEqual(kept, ["From A", "From B"])
        XCTAssertEqual(readDoc(a).canonicalData, readDoc(b).canonicalData)
    }

    func testBothAddDifferentPlaylistsKeepsBoth() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([])); await sync(a)
        await sync(b)
        importPlaylist(a, "P"); importPlaylist(b, "Q")
        await sync(a); await sync(b); await sync(a)
        XCTAssertEqual(names(a), ["P", "Q"])
        XCTAssertEqual(names(b), ["P", "Q"])
    }

    /// An OLD build overwrites the cloud document: no tombstones, no unknown fields, one playlist missing.
    func testOldBuildOverwriteLosesNothing() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X"), playlist("Y", name: "Y")])); await sync(a)
        importPlaylist(a, "Z"); await sync(a)
        let oldBuild = doc([playlist("X", name: "X"), playlist("Y", name: "Y")])
        await cloud.externalWrite("collections", payload: oldBuild.canonicalData,
                                  modifiedAtMs: clock + 5_000, device: "old-build")
        await sync(a)
        XCTAssertEqual(names(a), ["X", "Y", "Z"])
        let cloudDoc = await cloud.payload("collections")
        let cloudNames = (cloudDoc?.objectValue?["playlists"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["id"]?.stringValue }.sorted()
        XCTAssertEqual(cloudNames, ["X", "Y", "Z"])
    }

    /// First run after updating: no base file. Same-id identical content is not a conflict.
    func testFirstRunWithoutBaseUnions() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        await cloud.externalWrite("collections",
                                  payload: doc([playlist("X", name: "Same", lastPlayedAt: 5)]).canonicalData,
                                  modifiedAtMs: clock, device: "old")
        writeDoc(a, doc([playlist("X", name: "Same"), playlist("P", name: "Mine")]))
        await sync(a)
        XCTAssertEqual(names(a), ["P", "X"])
        XCTAssertNil(readDoc(a).objectValue?["conflicts"])
    }

    /// Another device writes between this device's fetch and its save: the save is refused, the
    /// pass refetches, merges and lands. Nothing is overwritten.
    func testSaveRaceIsRetriedWithoutLoss() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P")
        // While A is about to push, B imports Q and pushes first.
        await cloud.setRacer {
            await self.racePush(b, playlistId: "Q")
        }
        await sync(a)
        await sync(a); await sync(b)
        XCTAssertEqual(names(a), ["P", "Q", "X"])
        XCTAssertEqual(names(b), ["P", "Q", "X"])
    }

    /// An edit saved while A's upload is in flight must not be marked as pushed: the next pass sends it.
    func testEditDuringUploadIsPushedOnNextPass() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P")
        await cloud.setRacer {
            // The user saves an edit while A's upload is in flight. The short wait gives the edit a
            // file time strictly later than the upload's watermark.
            try? await Task.sleep(nanoseconds: 20_000_000)
            await self.importPlaylist(a, "LATE")
        }
        await sync(a)
        await sync(a); await sync(b)
        XCTAssertEqual(names(a), ["LATE", "P", "X"])
        XCTAssertEqual(names(b), ["LATE", "P", "X"], "the edit made during the upload reached the cloud")
    }

    /// A store edit lands WHILE the merge pass computes (the merge runs off the main actor). The edit must
    /// survive: the stale result is discarded, the pass reruns on the edited copy, and the edit reaches the cloud.
    func testEditDuringMergeIsNeverOverwritten() async {
        let cloud = SharedCloud()
        let hook = MergeHook()
        let a = device("A", cloud: cloud, mergeHook: hook), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P")
        let file = a.file, counter = counters["A"]!, base = tick()
        hook.set {
            // One edit: the file and the store version both change, after the merge read its copy.
            appendEdit(file: file, id: "LATE", mtimeMs: base + 1_000, counter: counter)
            hook.set(nil)
        }
        await sync(a)
        XCTAssertTrue(names(a).contains("LATE"), "the edit made during the merge survived on its own device")
        await sync(a); await sync(b)
        XCTAssertEqual(names(a), ["LATE", "P", "X"])
        XCTAssertEqual(names(b), ["LATE", "P", "X"], "the edit made during the merge reached the cloud")
    }

    /// Edits on EVERY merge run: the pass reruns once, a second change defers, and nothing is lost. Once the
    /// edits stop, the next passes converge with every edit on both devices.
    func testEditDuringEveryMergeDefersAndLosesNothing() async {
        let cloud = SharedCloud()
        let hook = MergeHook()
        let a = device("A", cloud: cloud, mergeHook: hook), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P")
        let file = a.file, counter = counters["A"]!, base = tick()
        hook.set {
            let n = counter.value + 1
            appendEdit(file: file, id: "EDIT\(n)", mtimeMs: base + 1_000 * Double(n), counter: counter)
        }
        await sync(a)
        let editsAfterPass = names(a).filter { $0.hasPrefix("EDIT") }
        XCTAssertEqual(editsAfterPass.count, counter.value, "every edit made during a merge is still on disk")
        XCTAssertEqual(counter.value, 2, "the pass reran once, then deferred on the second change")
        hook.set(nil)
        await sync(a); await sync(a); await sync(b)
        XCTAssertEqual(names(a), ["EDIT1", "EDIT2", "P", "X"])
        XCTAssertEqual(names(b), ["EDIT1", "EDIT2", "P", "X"])
    }

    /// Helper for the race hook: B's write, run inside the cloud actor's hook.
    private func racePush(_ b: Device, playlistId: String) async {
        importPlaylist(b, playlistId)
        await b.svc.syncNow()
    }

    /// While the app is open, a tick merges a document at most every `mergeTickGapMs`. An edit inside that gap waits, the summary
    /// does not claim it is synced, Sync Now and the background push send it at once, and a tick after the gap sends it.
    func testTicksInsideTheMergeGapWaitAndNothingElseDoes() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("P1", name: "One")]))
        await a.svc.tickPass()
        let first = await cloud.count()
        XCTAssertEqual(first, 1, "the first tick merges at once")
        let summary = a.svc.lastSummary, syncedAt = a.svc.lastSyncAt

        importPlaylist(a, "P2")
        await a.svc.tickPass()
        let held = await cloud.count()
        XCTAssertEqual(held, 1, "an edit inside the gap waits")
        XCTAssertEqual(a.svc.lastSummary, summary, "the summary is not rewritten while an edit waits")
        XCTAssertEqual(a.svc.lastSyncAt, syncedAt, "nor is the last-synced time")

        await a.svc.syncNow()
        let manual = await cloud.count()
        XCTAssertEqual(manual, 2, "Sync Now is not held back")

        importPlaylist(a, "P3")
        await a.svc.pushDirty()
        let background = await cloud.count()
        XCTAssertEqual(background, 3, "nor is the background push")

        importPlaylist(a, "P4")
        a.svc.mergeTickGapMs = 0
        await a.svc.tickPass()
        let after = await cloud.count()
        XCTAssertEqual(after, 4, "a tick after the gap sends the waiting edit")
        let inCloud = await cloud.payload("collections")?.objectValue?["playlists"]?.arrayValue?.count
        XCTAssertEqual(inCloud, 4, "every playlist arrived")
    }

    /// A refused upload stays on screen while its retry waits for the merge gap, and clears once the retry succeeds.
    func testAFailedUploadStaysShownWhileItsRetryWaits() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("P1", name: "One")]))
        await cloud.setRefusesSaves(true)
        await a.svc.tickPass()
        XCTAssertNotNil(a.svc.lastError, "the refused upload is reported")
        await a.svc.tickPass()
        XCTAssertNotNil(a.svc.lastError, "still reported while the retry waits")
        await cloud.setRefusesMeta(true)
        await a.svc.tickPass()
        await cloud.setRefusesMeta(false)
        await a.svc.tickPass()
        XCTAssertNotNil(a.svc.lastError, "still reported after a pass that failed before reaching the document")
        await cloud.setRefusesSaves(false)
        a.svc.mergeTickGapMs = 0
        await a.svc.tickPass()
        XCTAssertNil(a.svc.lastError, "cleared once the retry succeeds")
        let count = await cloud.count()
        XCTAssertEqual(count, 1, "and the edit arrived")
    }

    /// A document this build cannot merge keeps its notice while it waits, even when another document is sent meanwhile.
    func testAWaitingDocumentKeepsItsDeferredNotice() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud, withSongs: true, flushFails: true)   // every collections merge defers
        writeDoc(a, doc([playlist("P1", name: "One")]))
        await a.svc.tickPass()
        XCTAssertTrue(a.svc.lastSummary?.contains("not synced yet") == true, "the deferral is reported: \(a.svc.lastSummary ?? "nil")")
        writeSongs(a, [songEntry("s1", addedAt: 1)])
        await a.svc.tickPass()
        let songs = await cloud.payload("imported-songs")
        XCTAssertNotNil(songs, "the songs were sent")
        XCTAssertTrue(a.svc.lastSummary?.contains("not synced yet") == true, "still reported: \(a.svc.lastSummary ?? "nil")")
    }

    /// One document waiting does not hold back the report of another: the last-synced time moves when the other one is sent.
    func testAWaitingDocumentDoesNotFreezeTheSummaryOfAnother() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud, withSongs: true)
        writeDoc(a, doc([playlist("P1", name: "One")]))
        await a.svc.tickPass()
        let before = a.svc.lastSyncAt
        importPlaylist(a, "P2")                       // inside the gap: waits
        writeSongs(a, [songEntry("s1", addedAt: 1)])  // never merged yet: goes at once
        await a.svc.tickPass()
        let songs = await cloud.payload("imported-songs")
        XCTAssertNotNil(songs, "the songs were sent")
        XCTAssertNotEqual(a.svc.lastSyncAt, before, "and the pass is reported")
    }

    /// Once converged, further passes are quiet: no pushes, no pulls, no churn.
    func testRepeatedPassesSettleWithNoFurtherPushes() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(a, "P"); await sync(a)
        await sync(b); await sync(a); await sync(b)
        let settled = await cloud.count()
        for _ in 0..<3 { await sync(a); await sync(b) }
        let after = await cloud.count()
        XCTAssertEqual(settled, after, "a converged cloud is not pushed again")
        XCTAssertEqual(names(a), ["P", "X"])
    }

    /// The onboarding push gate: nothing is pushed while it is closed, and a forced restore still pulls.
    func testOnboardingGateBlocksMergePushesAndRestoreStillPulls() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud), b = device("B", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        await sync(b)
        importPlaylist(b, "P")
        await sync(b)                      // P reaches the cloud before the gate closes on A
        a.svc.pushAllowed = { false }
        let before = await cloud.count()
        await sync(a)
        importPlaylist(a, "JUNK")
        await sync(a)
        let after = await cloud.count()
        XCTAssertEqual(after, before, "the gate blocks every merge push")
        let restored = await a.svc.restoreForOnboarding()
        XCTAssertEqual(restored, ["collections"])
        // A restore unions: the local item the closed gate kept is still there, and the cloud's items arrive.
        XCTAssertEqual(names(a), ["JUNK", "P", "X"], "a forced restore unions with the local document")
    }

    /// Erase: clearing local sync state drops the base, so the next pass is a first run, never a deletion.
    func testClearLocalSyncStateRemovesBase() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        let base = a.file.deletingLastPathComponent().appendingPathComponent("collections.json.sync-base")
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.path))
        a.svc.clearLocalSyncState()
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
    }

    /// An erase while a merge pass runs cancels it: the pass applies nothing to the device's file, uploads nothing, and leaves
    /// the cloud copy as it was. The erased device's file stays gone.
    func testEraseDuringMergeCancelsThePassAndWritesNothing() async {
        let cloud = SharedCloud()
        let hook = MergeHook()
        let erase = EditCounter()
        let a = device("A", cloud: cloud, mergeHook: hook, eraseCounter: erase)
        writeDoc(a, doc([playlist("X", name: "X")]))
        await sync(a)                                              // the first pass pushes X
        importPlaylist(a, "P")                                     // a local change for the next pass to merge
        let savesBefore = await cloud.count()
        let cloudBefore = await cloud.payload("collections")
        let file = a.file
        let fileBefore = try? Data(contentsOf: file)
        hook.set {
            erase.bump()                                           // what clear() does: the counter moves; nothing else changes
            hook.set(nil)
        }
        await sync(a)
        let savesAfter = await cloud.count()
        let cloudAfter = await cloud.payload("collections")
        XCTAssertEqual(savesAfter, savesBefore, "an erased pass uploads nothing")
        XCTAssertEqual(cloudAfter, cloudBefore, "the cloud copy is untouched")
        XCTAssertEqual(try? Data(contentsOf: file), fileBefore, "the erased pass writes nothing to the file")
    }

    /// An erase while the upload is in flight: the upload cannot be recalled, but the pass must not write the base afterwards
    /// (clearLocalSyncState has removed it, and a base written now would bring the erased state back).
    func testEraseDuringUploadWritesNoBase() async {
        let cloud = SharedCloud()
        let erase = EditCounter()
        let a = device("A", cloud: cloud, eraseCounter: erase)
        writeDoc(a, doc([playlist("X", name: "X")]))
        await sync(a)                                              // the first pass pushes X and writes the base
        importPlaylist(a, "P")                                     // a local change for the next pass to push
        let base = a.file.deletingLastPathComponent().appendingPathComponent("collections.json.sync-base")
        let baseURL = base
        await cloud.setRacer {
            erase.bump()                                           // the erase lands while the save is in flight
            try? FileManager.default.removeItem(at: baseURL)       // clearLocalSyncState removes the base
        }
        await sync(a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path), "an erase during the upload leaves no base behind")
    }

    /// A pass held past the pause's wait (the cloud changes under it, so its save conflicts and it would retry): after the pause,
    /// the pass uploads nothing more and records no base.
    func testAPassHeldPastTheWaitUploadsNoMoreAfterTheErase() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        importPlaylist(a, "P")
        let base = a.file.deletingLastPathComponent().appendingPathComponent("collections.json.sync-base")
        let pauses = TaskBox()
        let at = clock                                                 // bound outside the escaping racer (no self)
        await cloud.setRacer {
            pauses.store(Task { await a.svc.pauseForErase(timeout: 0.2) })
            await untilErasing(a.svc)
            try? FileManager.default.removeItem(at: base)             // clearLocalSyncState removes the base
            try? await Task.sleep(for: .milliseconds(400))            // held past the 0.2 s wait
            await cloud.externalWrite("collections", payload: Data("{}".utf8), modifiedAtMs: at, device: "other")
        }
        let before = await cloud.count()
        await sync(a)
        let quiet = await pauses.task?.value
        XCTAssertEqual(quiet, false, "the wait ends while the pass is still running")
        let countAfter = await cloud.count()
        XCTAssertEqual(countAfter, before + 1, "after the pause, the pass uploads nothing: only the other device's write landed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path), "no base is written after the erase")
    }

    /// Account deletion pauses sync before its cloud delete. A save in flight when the erase starts is waited for, and a pass
    /// after the pause uploads nothing until the erase resumes it.
    func testErasePausesPassesAndWaitsForARunningOne() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        importPlaylist(a, "P")
        let pauses = TaskBox()
        await cloud.setRacer {
            // The erase starts while this pass's save is in flight: the pause must wait for the pass to finish.
            pauses.store(Task { await a.svc.pauseForErase(timeout: 5) })
            await untilErasing(a.svc)   // the save is held until the pause has started, so it really overlaps
        }
        await sync(a)
        let quiet = await pauses.task?.value
        XCTAssertEqual(quiet, true, "the pause waits for the save that was in flight")
        let savesPaused = await cloud.count()
        importPlaylist(a, "Q")
        await sync(a)
        let countDuringPause = await cloud.count()
        XCTAssertEqual(countDuringPause, savesPaused, "a pass during the erase pause uploads nothing")
        a.svc.resumeAfterErase()
        await sync(a)
        let countAfterResume = await cloud.count()
        XCTAssertEqual(countAfterResume, savesPaused + 1, "the pass after the erase resumes and uploads")
    }

    /// An erase that starts and finishes while a restore's readable-part hop runs off the main actor applies nothing. The hop is held
    /// open by the seam's readablePart closure (HopGate), and the erase counter moves while it is held, as clear() does. Removing
    /// the `stillValid` check after the hop in showReadablePart lets applyPartial write the readable part: the file then exists and
    /// the test fails. Covered call sites of showReadablePart's recheck: this test (restore, no local copy) and
    /// testEraseDuringAPassHopAppliesNothing (pass, no local copy). NOT covered: the partial path in syncMergeEntry for a local copy
    /// that holds nothing with no base (it needs a local file, and its stillValid is the same check).
    func testEraseDuringTheReadablePartHopAppliesNothing() async {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let gate = HopGate()
        let erase = EditCounter()
        let dev = device("hopErase", cloud: cloud, checksLoss: true, eraseCounter: erase, readableHook: gate)
        let restore = Task { await dev.svc.restoreForOnboarding() }
        // The hop is running off the main actor and is now inside readablePart, holding the restore open.
        let reached = await hopReached(gate)
        erase.bump()                                  // the erase starts and finishes: the counter moves, nothing else does
        gate.release.signal()                         // always released, so a hop that never got here cannot hang the test
        let pulled = await restore.value
        XCTAssertTrue(reached, "the readable-part hop reached readablePart (it did not, so the rest of the test proves nothing)")
        XCTAssertEqual(pulled, [], "the erased restore pulls nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.file.path), "nothing is applied to the local file")
        XCTAssertFalse(dev.svc.restoreShowedPartial, "the erased restore reports no partial copy")
        XCTAssertFalse(dev.svc.needsNewerVersion, "no partial key is recorded")
    }

    /// The partial path in syncMergeEntry: a local copy that holds nothing, no base, and a cloud copy this build reads only in part.
    /// Its readable-part hop runs off the main actor. An erase that starts and finishes during the hop applies nothing, so the local
    /// copy keeps the bytes it had before the pass. Removing the stillValid check in that path makes applyPartial write the readable
    /// part (the local copy still holds nothing), so the file changes and this test fails.
    func testEraseDuringTheSyncPassPartialPathHopAppliesNothing() async {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let gate = HopGate()
        let erase = EditCounter()
        let dev = device("partialPassHopErase", cloud: cloud, checksLoss: true, eraseCounter: erase, readableHook: gate)
        writeDoc(dev, doc([]))                        // the local copy holds nothing, and there is no base
        let before = try? Data(contentsOf: dev.file)
        let pass = Task { await dev.svc.syncNow() }
        let reached = await hopReached(gate)
        erase.bump()
        gate.release.signal()
        await pass.value
        XCTAssertTrue(reached, "the partial path's hop reached readablePart (it did not, so the rest of the test proves nothing)")
        XCTAssertEqual(try? Data(contentsOf: dev.file), before, "the local copy is unchanged after the erase")
        XCTAssertFalse(dev.svc.needsNewerVersion, "no partial key is recorded")
    }

    /// The holds-nothing check comes first, and the readable check runs off the main actor after it. A local edit that lands while
    /// that check is held is kept: the pass defers, and the cloud's readable part does not replace the edit. (The applyPartial
    /// recheck would also refuse the write, so the fixture drops it (unguardedApply): then only the pass's own localMovedSince check keeps
    /// the edit. Removing that check makes the partial apply write the cloud's readable part over the edit, and this test fails.)
    func testLocalEditDuringTheReadableCheckIsKept() async {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let gate = HopGate()
        let dev = device("readCheckEdit", cloud: cloud, checksLoss: true, readCheckHook: gate, unguardedApply: true)
        writeDoc(dev, doc([]))                        // the local copy holds nothing, and there is no base
        let pass = Task { await dev.svc.syncNow() }
        let reached = await hopReached(gate)
        writeDoc(dev, doc([playlist("L", name: "Local edit")]))   // the user edits while the check is held
        gate.release.signal()
        await pass.value
        XCTAssertTrue(reached, "the readable check was reached (it was not, so the rest of the test proves nothing)")
        let names = readDoc(dev).objectValue?["playlists"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertEqual(names, ["Local edit"], "the local edit survives; the cloud's readable part does not replace it")
    }

    /// The same erase during the hop, on the pass path: a device with no local copy pulls a partly readable copy through
    /// syncMergeEntry's no-local-copy branch, whose stillValid check is the second call site of showReadablePart's recheck.
    /// Removing that branch's captured count makes the file exist and this test fail.
    func testEraseDuringAPassHopAppliesNothing() async {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let gate = HopGate()
        let erase = EditCounter()
        let dev = device("passHopErase", cloud: cloud, checksLoss: true, eraseCounter: erase, readableHook: gate)
        let pass = Task { await dev.svc.syncNow() }
        let reached = await hopReached(gate)
        erase.bump()
        gate.release.signal()
        await pass.value
        XCTAssertTrue(reached, "the pass's hop reached readablePart")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.file.path), "the pass applies nothing after the erase")
        XCTAssertFalse(dev.svc.needsNewerVersion, "no partial key is recorded")
    }

    /// A changing merge is held when its backup cannot be written. The backup folder root is a plain file, so the folder cannot be
    /// created and the gate blocks. Nothing is applied to the local file and nothing is pushed, and the reason is kept for Settings.
    /// Removing the blocked branch in syncMergeEntry (treating `.blocked` as proceed) changes the local file and the cloud, and fails.
    func testBackupThatCannotBeWrittenBlocksTheMerge() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: doc([playlist("c", name: "Cloud", updatedAt: 1)]).canonicalData,
                                  modifiedAtMs: clock, device: "other")
        let notAFolder = root.appendingPathComponent("backups-that-is-a-file")
        FileManager.default.createFile(atPath: notAFolder.path, contents: Data("x".utf8))
        let backups = CollectionsBackups(root: notAFolder)
        let dev = device("backupBlocked", cloud: cloud, changeGate: { local, cloudBytes, playing in
            backups.gate(local: local, cloud: cloudBytes, account: "acct", playing: playing, now: Date())
        })
        writeDoc(dev, doc([playlist("L", name: "Local", updatedAt: clock)]))
        let localBefore = try Data(contentsOf: dev.file)
        let cloudBefore = await cloud.payload("collections")
        await sync(dev)
        XCTAssertEqual(try Data(contentsOf: dev.file), localBefore, "the local file is not merged when its backup failed")
        let cloudAfter = await cloud.payload("collections")
        XCTAssertEqual(cloudAfter, cloudBefore, "the cloud copy is not written when its backup failed")
        XCTAssertNotNil(dev.svc.mergeBlockedReason, "the reason is kept for Settings")
    }

    /// The first changing merge on a device waits while music or a set plays: it takes no backup and applies and pushes nothing.
    /// Removing the playing check in CollectionsBackups.gate lets the backup and the merge run, so the local file changes and this fails.
    func testFirstMergeWaitsWhileMusicIsPlaying() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: doc([playlist("c", name: "Cloud", updatedAt: 1)]).canonicalData,
                                  modifiedAtMs: clock, device: "other")
        let folder = root.appendingPathComponent("backupsWhilePlaying", isDirectory: true)
        let backups = CollectionsBackups(root: folder)
        let dev = device("playingFirst", cloud: cloud, changeGate: { local, cloudBytes, playing in
            backups.gate(local: local, cloud: cloudBytes, account: "acct", playing: playing, now: Date())
        })
        dev.svc.playbackActive = { true }     // music is playing when the merge asks
        writeDoc(dev, doc([playlist("L", name: "Local", updatedAt: clock)]))
        let localBefore = try Data(contentsOf: dev.file)
        let cloudBefore = await cloud.payload("collections")
        await sync(dev)
        XCTAssertEqual(try Data(contentsOf: dev.file), localBefore, "nothing is merged while music plays")
        let cloudAfter = await cloud.payload("collections")
        XCTAssertEqual(cloudAfter, cloudBefore, "nothing is pushed while music plays")
        XCTAssertNil(dev.svc.mergeBlockedReason, "waiting is not a failure")
        XCTAssertTrue(backups.entries(account: "acct").isEmpty, "no first backup is taken while music plays")
    }

    /// Waits, bounded, for a racer to signal that the fetch was reached. False after 10 s; the caller still releases the held fetch.
    private func fetchReached(_ entered: AsyncStream<Void>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = entered.makeAsyncIterator()
                return await iterator.next() != nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Waits, bounded, for a hop to reach readablePart. False when it never did (after 10 s); the caller still releases the gate.
    private func hopReached(_ gate: HopGate) async -> Bool {
        await Task.detached { gate.entered.wait(timeout: .now() + 10) == .success }.value
    }

    /// The erase count is taken before the fetch of a copy. A fetch held open while an erase starts and completes returns the copy
    /// from before the erase, and nothing is applied: not the whole copy, and not its readable part. The erase follows the real
    /// sequence: pauseForErase with a short wait (it gives up while the held fetch keeps the restore running), the counter bump,
    /// resumeAfterErase, then the release. Removing the capture before `database.fetch` in restoreForOnboarding, or the check after
    /// it, lets applyPull or the partial apply write the file, and the file-exists assertion fails.
    func testEraseDuringARestoreFetchAppliesTheWholeCopyNothing() async {
        await assertEraseDuringAFetchAppliesNothing(partly: false)
    }

    func testEraseDuringARestoreFetchAppliesTheReadablePartNothing() async {
        await assertEraseDuringAFetchAppliesNothing(partly: true)
    }

    private func assertEraseDuringAFetchAppliesNothing(partly: Bool) async {
        let cloud = SharedCloud()
        let payload = partly ? copyWithANewerItem().canonicalData : doc([playlist("c", name: "Cloud", updatedAt: 1)]).canonicalData
        await cloud.externalWrite("collections", payload: payload, modifiedAtMs: clock, device: "other")
        let erase = EditCounter()
        let dev = device(partly ? "fetchEraseParts" : "fetchEraseWhole", cloud: cloud, checksLoss: partly, eraseCounter: erase)
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        await cloud.setFetchRacer {
            enteredCont.yield(())                       // the fetch has started and is held here
            var held = releaseStream.makeAsyncIterator()
            _ = await held.next()
        }
        let restore = Task { await dev.svc.restoreForOnboarding() }
        let reached = await fetchReached(enteredStream)
        XCTAssertTrue(reached, "the fetch was never reached")
        let quiet = await dev.svc.pauseForErase(timeout: 0.01)
        XCTAssertFalse(quiet, "the pause gives up: the restore is still held in its fetch")
        erase.bump()                                    // the erase completes: the counter moves
        dev.svc.resumeAfterErase()
        releaseCont.yield(())                           // the fetch returns the copy from before the erase
        let pulled = await restore.value
        XCTAssertEqual(pulled, [], "the erased restore pulls nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.file.path), "nothing is applied to the local file")
        XCTAssertFalse(dev.svc.needsNewerVersion, "no partial key is recorded")
    }

    /// The same erase during a pass's fetch of a device with no local copy (syncMergeEntry's pull path, not the restore).
    /// The erase count is taken before that fetch too: nothing is applied when the erase lands during it. Removing the capture
    /// or the check after `database.fetch` in syncMergeEntry makes the file exist and this test fail.
    func testEraseDuringAPassFetchAppliesTheWholeCopyNothing() async {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: doc([playlist("c", name: "Cloud", updatedAt: 1)]).canonicalData,
                                  modifiedAtMs: clock, device: "other")
        let erase = EditCounter()
        let dev = device("fetchErasePass", cloud: cloud, eraseCounter: erase)
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        await cloud.setFetchRacer {
            enteredCont.yield(())
            var held = releaseStream.makeAsyncIterator()
            _ = await held.next()
        }
        let pass = Task { await dev.svc.syncNow() }
        let reached = await fetchReached(enteredStream)
        XCTAssertTrue(reached, "the fetch was never reached")
        _ = await dev.svc.pauseForErase(timeout: 0.01)
        erase.bump()
        dev.svc.resumeAfterErase()
        releaseCont.yield(())
        await pass.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.file.path), "the pass applies nothing from the copy fetched before the erase")
    }

    /// A document with no merge seam (the profile), fetched while an erase starts AND finishes: the copy is from before the erase, so
    /// nothing is applied. The erase also deletes the cloud copy and clears local sync state (the account-deletion flow: its
    /// steps 2 and 6). Removing the generation check after the fetch makes applyPull write the file, and the "stale copy is not
    /// applied" assertion fails. The next-pass assertions below do not catch that on their own: applyPull sets the watermark
    /// after the clear, so the next pass would not upload. They hold the state after an erase: nothing to apply, nothing to save.
    func testEraseDuringAPlainEntryFetchOnARestoreAppliesNothing() async {
        await assertPlainEntryEraseDuringFetch(restore: true)
    }

    func testEraseDuringAPlainEntryFetchOnAPassAppliesNothing() async {
        await assertPlainEntryEraseDuringFetch(restore: false)
    }

    private func assertPlainEntryEraseDuringFetch(restore: Bool) async {
        let cloud = SharedCloud()
        await cloud.externalWrite("profile", payload: Data(#"{"name":"Cloud"}"#.utf8), modifiedAtMs: clock, device: "other")
        let dir = root.appendingPathComponent(restore ? "plainRestore" : "plainPass", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("profile.json")
        let svc = CloudSyncService(database: cloud, enabled: { true }, stateURL: dir.appendingPathComponent("state.json"))
        svc.register("profile", fileURL: file)
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
        await cloud.setFetchRacer {
            enteredCont.yield(())                       // the fetch has started and is held here
            var held = releaseStream.makeAsyncIterator()
            _ = await held.next()
        }
        let work = Task { if restore { _ = await svc.restoreForOnboarding() } else { await svc.syncNow() } }
        let reached = await fetchReached(enteredStream)
        XCTAssertTrue(reached, "the fetch was never reached")
        _ = await svc.pauseForErase(timeout: 0.01)      // the erase starts while the fetch is held
        try? await cloud.delete("profile")              // account deletion removes the cloud copy
        svc.clearLocalSyncState()                       // and clears local sync state (its step 6)
        svc.resumeAfterErase()                          // the erase ends, before the fetch returns
        releaseCont.yield(())                           // the fetch returns the copy from before the erase
        await work.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the stale copy is not applied")
        let savesBefore = await cloud.count()
        await svc.syncNow()                             // the next pass
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the next pass applies nothing")
        let cloudHoldsProfile = await cloud.payload("profile") != nil
        XCTAssertFalse(cloudHoldsProfile, "the next pass uploads nothing")
        let savesAfter = await cloud.count()
        XCTAssertEqual(savesAfter, savesBefore, "the next pass saves nothing")
    }

    /// The same wait, for a pass that is at its first await (the metadata fetch) when the erase starts.
    func testErasePausesAPassAtItsMetadataFetch() async {
        let cloud = SharedCloud()
        let a = device("A", cloud: cloud)
        writeDoc(a, doc([playlist("X", name: "X")])); await sync(a)
        importPlaylist(a, "P")
        let pauses = TaskBox()
        await cloud.setFetchMetaRacer {
            pauses.store(Task { await a.svc.pauseForErase(timeout: 5) })
            await untilErasing(a.svc)   // the metadata fetch is held until the pause has started
        }
        await sync(a)
        let quiet = await pauses.task?.value
        XCTAssertEqual(quiet, true, "the pause waits for a pass that is still at its metadata fetch")
    }

    /// The deferral wording names what was deferred, and says "Update PocketDJ" only for a copy this build cannot read.
    func testDeferralWordingIsByReason() {
        XCTAssertEqual(CloudSyncService.deferredNotice([(key: "collections", reason: .unsupported)]),
                       "Playlists not synced yet. Update PocketDJ on all your devices.")
        XCTAssertEqual(CloudSyncService.deferredNotice([(key: "collections", reason: .busy)]),
                       "Playlists not synced yet. PocketDJ will try again soon.")
        XCTAssertEqual(CloudSyncService.deferredNotice([(key: "imported-songs", reason: .busy)]),
                       "Imported songs not synced yet. PocketDJ will try again soon.")
        XCTAssertEqual(CloudSyncService.deferredNotice([(key: "collections", reason: .busy),
                                                        (key: "imported-songs", reason: .unsupported)]),
                       "Imported songs not synced yet. Update PocketDJ on all your devices. Playlists not synced yet. PocketDJ will try again soon.")
        XCTAssertNil(CloudSyncService.deferredNotice([]))
    }

    // MARK: - A cloud copy this build cannot read whole

    /// A newer build's copy: a field inside a playlist that this build's typed model drops. A fresh device that pulls it
    /// must not make it the base (the next merge would read the dropped field as a change) and must push nothing.
    func testLossyCloudCopyOnFreshDeviceIsNotPulledCleanlyNorTheBase() async throws {
        let cloud = SharedCloud()
        var doc = CollectionsDocument()
        doc.playlists = [CollectionsFactory.makePlaylist("From the newer build", now: 1)]
        guard case .object(var root) = try SyncJSON.parse(try CollectionsCodec.encode(doc)),
              case .array(var lists)? = root["playlists"], case .object(var first)? = lists.first else {
            return XCTFail("fixture shape")
        }
        first["futureField"] = .string("kept by the newer build")
        lists[0] = .object(first)
        root["playlists"] = .array(lists)
        await cloud.externalWrite("collections", payload: SyncJSON.object(root).canonicalData,
                                  modifiedAtMs: clock, device: "newer")

        let dev = device("fresh", cloud: cloud, checksLoss: true)
        let before = await cloud.count()
        let pulled = await dev.svc.restoreForOnboarding() ?? []
        XCTAssertEqual(pulled, [], "a copy this build cannot read whole is not a clean restore")
        let base = dev.file.deletingLastPathComponent().appendingPathComponent("collections.json.sync-base")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path), "the lossy copy is not written as the base")
        let after = await cloud.count()
        XCTAssertEqual(after, before, "nothing is pushed for it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dev.file.path), "the unreadable copy is not written to the file")
        XCTAssertTrue(dev.svc.lastSummary?.contains("Update PocketDJ on all your devices") ?? false,
                      "the report tells the listener to update, and says nothing about what changed")
    }

    /// Onboarding restore on a device that already holds a copy: local items the cloud lacks are kept and pushed, and the
    /// cloud's items arrive. A restore never replaces the local collections.
    func testRestoreUnionsLocalItemsWithTheCloudCopy() async throws {
        let cloud = SharedCloud()
        var cloudDoc = CollectionsDocument()
        cloudDoc.playlists = [CollectionsFactory.makePlaylist("Cloud copy", now: 1)]
        await cloud.externalWrite("collections", payload: try CollectionsCodec.encode(cloudDoc),
                                  modifiedAtMs: clock, device: "other")
        let dev = device("restorer", cloud: cloud)
        var localDoc = CollectionsDocument()
        localDoc.playlists = [CollectionsFactory.makePlaylist("Only here", now: 2)]
        try CollectionsCodec.encode(localDoc).write(to: dev.file, options: .atomic)

        _ = await dev.svc.restoreForOnboarding()
        let names = (await cloud.payload("collections")?.objectValue?["playlists"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertTrue(names.contains("Cloud copy"), "the cloud's playlist arrives")
        XCTAssertTrue(names.contains("Only here"), "the local playlist the cloud lacked is pushed, not replaced")
    }

    // MARK: - A partial restore from a copy with items a newer build wrote

    /// One playlist this build reads whole and one a newer build wrote with a field this build drops.
    private func copyWithANewerItem() -> SyncJSON {
        guard case .object(var newer) = playlist("n", name: "Newer", updatedAt: 100) else { return .null }
        newer["futureField"] = .string("kept by the newer build")
        return doc([playlist("r", name: "Readable", updatedAt: 100), .object(newer)])
    }

    /// The same collection once this build reads all of it (the update).
    private func copyAfterTheUpdate() -> SyncJSON {
        doc([playlist("r", name: "Readable", updatedAt: 100), playlist("n", name: "Newer", updatedAt: 100)])
    }

    private func namesOf(_ d: Device) -> [String] {
        playlistsOf(d).compactMap { $0.objectValue?["name"]?.stringValue }
    }

    /// A fresh device restores the readable item only, says so, and an edit plus a pass never writes over the cloud copy.
    func testPartialRestoreThenEditLeavesTheCloudCopyUnchanged() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let dev = device("partial", cloud: cloud, checksLoss: true)
        let pulled = await dev.svc.restoreForOnboarding() ?? []
        XCTAssertEqual(pulled, ["collections"], "the readable part is a restore")
        XCTAssertEqual(namesOf(dev), ["Readable"], "the unread item is not written to the local copy")
        XCTAssertTrue(dev.svc.needsNewerVersion)
        XCTAssertTrue(dev.svc.lastSummary?.contains("Some items need a newer version of PocketDJ") ?? false)
        let before = await cloud.payload("collections")
        writeDoc(dev, doc(playlistsOf(dev) + [playlist("local", name: "Local edit", updatedAt: clock)]))
        await dev.svc.syncNow()
        let after = await cloud.payload("collections")
        XCTAssertEqual(after, before, "the cloud copy is not written over while it holds an item this build cannot read")
    }

    /// The partial restore, then a relaunch (a new service on the same folder and state), then a local edit and a pass:
    /// the cloud copy is not written over while it holds an item this build cannot read.
    func testPartialRestoreSurvivesARelaunchAndAnEditWithoutWritingTheCloudCopy() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let first = device("relaunch", cloud: cloud, checksLoss: true)
        _ = await first.svc.restoreForOnboarding()
        XCTAssertEqual(namesOf(first), ["Readable"], "the readable part is restored before the relaunch")

        // Relaunch: a new service over the same folder and saved state.
        let second = device("relaunch", cloud: cloud, checksLoss: true)
        let before = await cloud.payload("collections")
        writeDoc(second, doc(playlistsOf(second) + [playlist("local", name: "Local edit", updatedAt: clock)]))
        await second.svc.syncNow()
        let after = await cloud.payload("collections")
        XCTAssertEqual(after, before, "after the relaunch and an edit, the cloud copy is not written over")
        XCTAssertTrue(namesOf(second).contains("Local edit"), "the edit is kept locally")
    }

    /// The collections copy nothing of which this build reads, with a profile document next to it. The profile always comes down;
    /// the update card still shows, because the collections are not on this device. The flag looks only at collections, so the
    /// profile coming down does not hide it. Removing the `unreadableKeys.contains("collections")` term from the flag is caught
    /// by testPartialRestoreIsNotNothingReadable; removing `holdsNoCollections` by testReadablePartAlreadyAppliedIsNotNothingReadable.
    func testProfileRestoredWithUnreadableCollectionsShowsTheUpdateCard() async throws {
        let cloud = SharedCloud()
        guard case .object(var newer) = playlist("n", name: "Newer", updatedAt: 100) else { return XCTFail("shape") }
        newer["futureField"] = .string("kept by the newer build")
        await cloud.externalWrite("collections", payload: doc([.object(newer)]).canonicalData, modifiedAtMs: clock, device: "newer")
        await cloud.externalWrite("profile", payload: Data("{\"name\":\"DJ\"}".utf8), modifiedAtMs: clock, device: "other")
        let dev = device("profileNothingReadable", cloud: cloud, checksLoss: true, withProfile: true)
        let pulled = await dev.svc.restoreForOnboarding() ?? []
        XCTAssertEqual(pulled, ["profile"], "the profile is restored")
        XCTAssertTrue(dev.svc.restoreShowedPartial, "the collections copy is unreadable")
        XCTAssertTrue(dev.svc.restoreFoundNothingReadable, "no collections came in, so the card says update, not restored")
        XCTAssertFalse(namesOf(dev).contains("Newer"), "the unreadable collections are not written")
        XCTAssertFalse(dev.svc.lastSummary?.contains("Restored collections") ?? false, "the summary does not say the collections came back")
    }

    /// A readable part of the collections comes in with the profile: the copy is partly restored, so the card is the partly-restored one.
    func testProfileWithAPartlyReadableCollectionsIsPartlyRestoredNotUpdate() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        await cloud.externalWrite("profile", payload: Data("{\"name\":\"DJ\"}".utf8), modifiedAtMs: clock, device: "other")
        let dev = device("profilePartly", cloud: cloud, checksLoss: true, withProfile: true)
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertTrue(dev.svc.restoreShowedPartial, "the newer item is not read")
        XCTAssertFalse(dev.svc.restoreFoundNothingReadable, "the readable playlist came in, so the card is the partly-restored one")
        XCTAssertEqual(namesOf(dev), ["Readable"])
    }

    /// The readable part was applied locally by an earlier pass, then the restore runs: the collections are held, so the card is
    /// not the update card. Removing the `holdsNoCollections` term from the flag makes this test fail.
    func testReadablePartAlreadyAppliedIsNotNothingReadable() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("readableAlreadyHere", cloud: cloud, checksLoss: true)
        writeDoc(dev, doc([playlist("r", name: "Readable", updatedAt: 100)]))
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertTrue(dev.svc.restoreShowedPartial, "the newer item is still unread")
        XCTAssertFalse(dev.svc.restoreFoundNothingReadable, "this device holds the readable collections, so the card is not the update card")
    }

    /// A cloud copy this build cannot read at all (every item is newer) restores nothing, and still shows the update card, not
    /// the empty new-user state.
    func testNothingReadableInTheCloudCopyShowsTheUpdateCard() async throws {
        let cloud = SharedCloud()
        guard case .object(var newer) = playlist("n", name: "Newer", updatedAt: 100) else { return XCTFail("shape") }
        newer["futureField"] = .string("kept by the newer build")
        await cloud.externalWrite("collections", payload: doc([.object(newer)]).canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let dev = device("nothing-readable", cloud: cloud, checksLoss: true)
        let pulled = await dev.svc.restoreForOnboarding()
        XCTAssertNotNil(pulled, "the restore completes")
        XCTAssertTrue(namesOf(dev).isEmpty, "nothing readable is restored")
        XCTAssertTrue(dev.svc.restoreShowedPartial, "the update card, not the empty new-user state")
        XCTAssertTrue(dev.svc.restoreFoundNothingReadable, "nothing was brought in, so the card says update and never restored")
    }

    /// The partial case keeps the "restored" card: some items came in, so the service does not report nothing readable.
    func testPartialRestoreIsNotNothingReadable() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("partialState", cloud: cloud, checksLoss: true)
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertTrue(dev.svc.restoreShowedPartial)
        XCTAssertFalse(dev.svc.restoreFoundNothingReadable, "the readable playlist came in, so the card says restored, not update")
    }

    /// An erase clears the partly-readable state too: a partial restore sets needsNewerVersion, and clearLocalSyncState
    /// (the erase's local step) drops it, so the banner does not stay on until relaunch. Removing the `partialKeys.removeAll()`
    /// line from clearLocalSyncState leaves needsNewerVersion true here, and this assert fails.
    func testEraseClearsThePartlyReadableStateAndNeedsNewerVersion() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("partialErase", cloud: cloud, checksLoss: true)
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertTrue(dev.svc.needsNewerVersion, "the partial restore leaves items this build cannot read")
        dev.svc.clearLocalSyncState()
        XCTAssertFalse(dev.svc.needsNewerVersion, "the erase clears the partly-readable state")
    }

    /// After the update, the next pass brings in the items that were unread and keeps the edit made meanwhile.
    func testPostUpdatePassBringsInTheUnreadItemsAndKeepsEdits() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let dev = device("updated", cloud: cloud, checksLoss: true)
        _ = await dev.svc.restoreForOnboarding()
        writeDoc(dev, doc(playlistsOf(dev) + [playlist("local", name: "Local edit", updatedAt: clock)]))
        await cloud.externalWrite("collections", payload: copyAfterTheUpdate().canonicalData,
                                  modifiedAtMs: clock + 1, device: "newer")
        await dev.svc.syncNow()
        XCTAssertEqual(Set(namesOf(dev)), ["Readable", "Newer", "Local edit"], "the unread item arrives and the edit stays")
        let cloudNames = (await cloud.payload("collections")?.objectValue?["playlists"]?.arrayValue ?? [])
            .compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertTrue(cloudNames.contains("Local edit"), "the edit made meanwhile is pushed")
        XCTAssertFalse(dev.svc.needsNewerVersion, "once the copy reads whole, the device no longer needs an update")
    }

    /// A device that already has its own playlists defers on an unreadable cloud copy and writes nothing.
    func testDeviceWithItsOwnPlaylistsDefersAndWritesNothing() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData,
                                  modifiedAtMs: clock, device: "newer")
        let dev = device("own", cloud: cloud, checksLoss: true)
        writeDoc(dev, doc([playlist("m", name: "Mine", updatedAt: clock)]))
        let localBefore = try Data(contentsOf: dev.file)
        let before = await cloud.payload("collections")
        _ = await dev.svc.restoreForOnboarding()
        let afterRestore = await cloud.payload("collections")
        XCTAssertEqual(afterRestore, before)
        XCTAssertEqual(try Data(contentsOf: dev.file), localBefore, "the local copy is left as it was")
        XCTAssertFalse(dev.svc.needsNewerVersion)
    }

    /// A flush that fails defers the pass, so an edit not yet saved is never merged over or replaced.
    func testAFailedFlushDefersTheMergeSoAnUnsavedEditIsNotReplaced() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: doc([playlist("c", name: "Cloud", updatedAt: 1)]).canonicalData,
                                  modifiedAtMs: clock, device: "other")
        let dev = device("unflushed", cloud: cloud, flushFails: true)
        writeDoc(dev, doc([playlist("m", name: "Mine", updatedAt: clock)]))
        let localBefore = try Data(contentsOf: dev.file)
        let before = await cloud.payload("collections")
        _ = await dev.svc.restoreForOnboarding()
        let afterFlush = await cloud.payload("collections")
        XCTAssertEqual(afterFlush, before, "nothing is pushed after a failed flush")
        XCTAssertEqual(try Data(contentsOf: dev.file), localBefore, "the unsaved local copy is not replaced")
        XCTAssertTrue(dev.svc.lastSummary?.contains("PocketDJ will try again soon") ?? false)
    }

    // MARK: - A partial restore never replaces content the device holds

    /// The collection keys every local document carries, all empty, plus the extra content of the test.
    private func rawDoc(_ extra: [String: SyncJSON]) -> SyncJSON {
        var root: [String: SyncJSON] = ["schemaVersion": .number(7), "pockets": .array([]), "playlists": .array([]),
                                        "setlists": .array([]), "folders": .array([])]
        for (key, value) in extra { root[key] = value }
        return .object(root)
    }

    /// A restore from an unreadable copy keeps the local content and pushes nothing. The local content is held, so the card is not
    /// the update card (the flag is false): the device already has what it needs, and the card says the cloud copy needs an update.
    /// Removing the `holdsNoCollections` term from the flag makes the flag true here, which this assert catches. The kept flag
    /// (restoreKeptLocalCollections) is the one that picks the kept card, and it is true for every caller here.
    /// Removing `!holdsNoCollections` from it makes this assert fail; removing the `unreadableKeys` term fails it too.
    private func assertKeepsLocalAndPushesNothing(_ dev: Device, _ cloud: SharedCloud, local: Data) async throws {
        let before = await cloud.payload("collections")
        _ = await dev.svc.restoreForOnboarding()
        let after = await cloud.payload("collections")
        XCTAssertEqual(after, before, "nothing is pushed over the cloud copy")
        XCTAssertEqual(try Data(contentsOf: dev.file), local, "the local content is kept as it was")
        XCTAssertTrue(dev.svc.restoreShowedPartial, "the cloud copy is unreadable, so the update card shows")
        XCTAssertFalse(dev.svc.restoreFoundNothingReadable, "the local collections are held, so the card is not the update-only card")
        XCTAssertTrue(dev.svc.restoreKeptLocalCollections, "the device's own collections were kept, so the card says kept, not restored")
        XCTAssertFalse(dev.svc.lastSummary?.hasPrefix("Restored") ?? false, "the summary never says restored for the kept case")
    }

    /// A readable part holding only a setlist is applied once. A later restore sees a local copy that now holds the setlist,
    /// so the partial path (which needs an empty store) is closed and the setlist is not written again.
    /// The user edits the setlist between the two restores (renamed "Set" to "Edited" on this device). A second restore that applied
    /// the readable part again would write "Set" back over the edit; the edit must survive. The second restore takes the merge
    /// path (the local copy holds a setlist), and for an unreadable cloud copy that path writes nothing (read, not run).
    func testASetlistOnlyPartialRestoreIsNotAppliedAgain() async throws {
        let cloud = SharedCloud()
        guard case .object(var newer) = playlist("n", name: "Newer", updatedAt: 100) else { return XCTFail("shape") }
        newer["futureField"] = .string("kept by the newer build")
        var copy = rawDoc(["setlists": .array([.object(["id": .string("S1"), "playlistId": .string("P"), "name": .string("Set"),
                                                        "seed": .string("x"), "tracks": .array([])])])]).objectValue ?? [:]
        copy["playlists"] = .array([.object(newer)])
        await cloud.externalWrite("collections", payload: SyncJSON.object(copy).canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("setlistPartialTwice", cloud: cloud, checksLoss: true)
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertTrue(String(decoding: try Data(contentsOf: dev.file), as: UTF8.self).contains("\"S1\""), "the readable setlist is applied")
        let edited = String(decoding: try Data(contentsOf: dev.file), as: UTF8.self).replacingOccurrences(of: "\"Set\"", with: "\"Edited\"")
        XCTAssertTrue(edited.contains("\"Edited\""), "the setlist name is in the local copy to edit")
        try Data(edited.utf8).write(to: dev.file, options: .atomic)
        let afterFirst = try Data(contentsOf: dev.file)
        _ = await dev.svc.restoreForOnboarding()
        XCTAssertEqual(try Data(contentsOf: dev.file), afterFirst, "a later restore does not apply the setlist-only part again")
        XCTAssertTrue(String(decoding: try Data(contentsOf: dev.file), as: UTF8.self).contains("\"Edited\""), "the edit survives the second restore")
    }

    /// A local file holding only a Now Playing setlist, against an unreadable cloud copy. The merge path returns `.deferred(.unsupported)`;
    /// removing the `unreadableKeys.append` under that case in `restoreForOnboarding` makes this test fail (restoreShowedPartial stays false).
    func testDeviceHoldingOnlyASetlistKeepsItAndWritesNothing() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("setlistOnly", cloud: cloud, checksLoss: true)
        let local = rawDoc(["setlists": .array([.object(["id": .string("s1"), "name": .string("Set")])])]).canonicalData
        try local.write(to: dev.file, options: .atomic)
        try await assertKeepsLocalAndPushesNothing(dev, cloud, local: local)
    }

    func testDeviceHoldingOnlyAFolderKeepsItAndWritesNothing() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("folderOnly", cloud: cloud, checksLoss: true)
        let local = rawDoc(["folders": .array([.object(["id": .string("f1"), "name": .string("Folder")])])]).canonicalData
        try local.write(to: dev.file, options: .atomic)
        try await assertKeepsLocalAndPushesNothing(dev, cloud, local: local)
    }

    func testDeviceHoldingOnlyADeletionRecordKeepsItAndWritesNothing() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("tombstoneOnly", cloud: cloud, checksLoss: true)
        let local = rawDoc(["tombstones": .object(["playlists": .object(["gone": .number(5)])])]).canonicalData
        try local.write(to: dev.file, options: .atomic)
        try await assertKeepsLocalAndPushesNothing(dev, cloud, local: local)
    }

    /// The device is empty when the restore starts, and an edit lands while the restore is fetching. The edit is kept.
    func testAnEditMadeDuringTheFetchIsKeptAndNothingIsReplaced() async throws {
        let cloud = SharedCloud()
        await cloud.externalWrite("collections", payload: copyWithANewerItem().canonicalData, modifiedAtMs: clock, device: "newer")
        let dev = device("fetchEdit", cloud: cloud, checksLoss: true)
        try rawDoc([:]).canonicalData.write(to: dev.file, options: .atomic)
        let file = dev.file
        let at = clock
        let edited = doc([playlist("e", name: "Typed meanwhile", updatedAt: at)]).canonicalData
        await cloud.setFetchMetaRacer {
            try? edited.write(to: file, options: .atomic)
        }
        try await assertKeepsLocalAndPushesNothing(dev, cloud, local: edited)
    }
}

/// Returns once the service reports the erase pause, so a racing hook holds its await until the pause has really started.
private func untilErasing(_ svc: CloudSyncService) async {
    var spins = 0
    while !(await svc.erasing) && spins < 100_000 { spins += 1; await Task.yield() }
}

/// Holds the task a racing hook starts, so the test can await its result after the pass.
final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<Bool, Never>?
    func store(_ task: Task<Bool, Never>) { lock.lock(); stored = task; lock.unlock() }
    var task: Task<Bool, Never>? { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Counts store changes for a device's merge seam: bumped by every write the test makes, like CollectionsStore.saveVersion.
final class EditCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Holds the readable-part hop open, deterministically: the first call signals `entered` and blocks until `release` is signalled.
/// Later calls return at once. No sleeps: the test waits on `entered`, does its work, then signals `release`.
final class HopGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var armed = true
    func run() {
        lock.lock()
        let first = armed
        armed = false
        lock.unlock()
        guard first else { return }
        entered.signal()
        // Bounded: a hop that never gets its release (for example, one moved back onto the main actor that the test is blocking)
        // fails with a message instead of hanging the run. Every caller still gets its release signal on the normal path.
        if release.wait(timeout: .now() + 15) == .timedOut {
            XCTFail("the hop was held for 15 s without its release: the test thread may be the one blocking the hop")
        }
    }
}

/// An action that runs inside a device's merge pass. Set by a test after the device exists.
final class MergeHook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    func set(_ next: (() -> Void)?) { lock.lock(); action = next; lock.unlock() }
    func run() { lock.lock(); let current = action; lock.unlock(); current?() }
}

/// A user edit that lands in a device's file while a merge runs: a new playlist, a newer mtime, and a store-version bump.
/// Free function so the merge thread can call it without touching the main actor.
private func appendEdit(file: URL, id: String, mtimeMs: Double, counter: EditCounter) {
    let current = (try? SyncJSON.parse(Data(contentsOf: file))) ?? .object([:])
    var o = current.objectValue ?? [:]
    var lists = o["playlists"]?.arrayValue ?? []
    lists.append(.object(["id": .string(id), "name": .string("Edit \(id)"), "updatedAt": .number(mtimeMs),
                          "createdAt": .number(10), "sequences": .array([])]))
    o["playlists"] = .array(lists)
    try? SyncJSON.object(o).canonicalData.write(to: file, options: .atomic)
    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: mtimeMs / 1000)],
                                           ofItemAtPath: file.path)
    counter.bump()
}
