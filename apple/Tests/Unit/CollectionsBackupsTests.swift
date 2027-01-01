import XCTest
@testable import PocketDJ

/// The dated collections backups (CollectionsBackups): the first backup, the daily rule and pruning. Each test names the
/// line whose removal makes it fail. Traced by reading only; nothing has been run.
final class CollectionsBackupsTests: XCTestCase {

    /// This class exercises the sync path, which is ON by default in tests (the shipped default is OFF; see CloudSyncService).
    override class func setUp() {
        super.setUp()
        CloudSyncService.mergeAcrossDevicesDefault = true
    }

    override class func tearDown() {
        CloudSyncService.mergeAcrossDevicesDefault = CloudSyncService.mergeAcrossDevicesShipped
        super.tearDown()
    }

    private var root: URL!
    private let account = "acct-test"
    /// A fixed reference instant (2027-01-15 12:00 UTC); days are added in whole multiples of 86,400 s.
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pdj-backups-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func document(_ names: [String]) -> Data {
        let playlists = names.map { SyncJSON.object(["id": .string("pl_\($0)"), "name": .string($0)]) }
        return SyncJSON.object(["schemaVersion": .number(7), "playlists": .array(playlists), "pockets": .array([])]).canonicalData
    }

    /// Restore takes its backup of the current copy first: backUpCurrent writes exactly the bytes it is given, with the reason
    /// and the counts, and the copy reads back the same. Breakage: make backUpCurrent skip the write (return an entry without
    /// calling take) → the entry count, the reason, or the read-back assertion fails.
    func testRestoreBacksUpTheCurrentCopyFirstWithItsReason() throws {
        let backups = CollectionsBackups(root: root)
        let current = document(["Keep", "Also"])
        let entry = try backups.backUpCurrent(local: current, account: account, now: t0, reason: "before restore")
        XCTAssertEqual(backups.entries(account: account).count, 1, "the current copy is backed up")
        XCTAssertEqual(entry.reason, "before restore")
        XCTAssertEqual(entry.playlists, 2)
        XCTAssertEqual(try backups.contents(of: entry).local, current, "the backup holds the copy as it was")
        XCTAssertFalse(entry.first, "a restore backup is not the first merge backup")
    }

    /// Manual backups are pruned on their own (10): twelve manual backups leave ten, and the merge backups are untouched (first
    /// plus 14 daily). Breakage: prune all kinds from one pool (dailyKeep for everything) → the merge count drops below 15 or
    /// the manual count is not 10, and the assert fails.
    func testManualBackupsDoNotPushOutMergeBackups() throws {
        let backups = CollectionsBackups(root: root)
        for day in 0..<16 {
            _ = backups.gate(local: document(["A"]), cloud: nil, account: account, playing: false,
                             now: t0.addingTimeInterval(Double(day) * 86_400))
        }
        for i in 0..<12 {
            _ = try backups.backUpCurrent(local: document(["M"]), account: account,
                                          now: t0.addingTimeInterval(Double(i)), reason: "manual")
        }
        let all = backups.entries(account: account)
        XCTAssertEqual(all.filter { CollectionsBackups.kind(of: $0) == "merge" }.count, 14, "14 daily merge backups")
        XCTAssertEqual(all.filter { CollectionsBackups.kind(of: $0) == "first" }.count, 1, "and the first one, counted on its own")
        XCTAssertEqual(all.filter { CollectionsBackups.kind(of: $0) == "manual" }.count, 10, "ten manual backups")
    }

    /// A restore's backup never satisfies the one-per-day merge backup: a merge the same day still takes its own.
    /// Breakage: count every entry in the daily check (drop the mergeReasons filter in gate) → no daily backup is taken and the count fails.
    func testARestoreBackupDoesNotStopTheDaysMergeBackup() throws {
        let backups = CollectionsBackups(root: root)
        _ = try backups.backUpCurrent(local: document(["A"]), account: account, now: t0, reason: "before restore")
        let gate = backups.gate(local: document(["A"]), cloud: nil, account: account, playing: false, now: t0)
        XCTAssertEqual(gate, .proceed)
        XCTAssertEqual(backups.entries(account: account).compactMap(\.reason).sorted(), ["before restore", "first merge"])
    }

    /// Stores one backup, then a daily one for each of `days` following days, then prunes. The first backup is at t0.
    private func storeFirstThenDaily(_ days: Int) throws -> CollectionsBackups {
        let backups = CollectionsBackups(root: root)
        try backups.take(local: document(["A"]), cloud: nil, account: account, now: t0, first: true, reason: "first merge")
        for day in 1...max(days, 0) {
            try backups.take(local: document(["A"]), cloud: nil, account: account,
                             now: t0.addingTimeInterval(Double(day) * 86_400), first: false, reason: "daily merge")
        }
        try backups.prune(account: account)
        return backups
    }

    /// The first backup is never pruned, and the daily backups keep the newest 14. Removing `!$0.first` from prune's filter drops the
    /// oldest entry, which is the first backup, so this fails (the first backup is gone and only 14 entries are left).
    func testFirstBackupSurvivesPruning() throws {
        let backups = try storeFirstThenDaily(20)
        let entries = backups.entries(account: account)
        XCTAssertEqual(entries.count, 15, "the first backup plus the newest \(CollectionsBackups.dailyKeep) daily ones")
        XCTAssertEqual(entries.filter(\.first).count, 1, "exactly one first backup remains")
        XCTAssertEqual(entries.last?.first, true, "the first backup is the oldest entry and it is still there")
        XCTAssertEqual(entries.first?.day, CollectionsBackups.day(t0.addingTimeInterval(20 * 86_400)), "the newest daily backup is kept")
    }

    /// One backup per local day: a second merge on the same day takes no backup, and the next day takes one.
    /// Removing the `day` check in CollectionsBackups.gate takes a backup on every changing merge, so the count below fails.
    func testOneDailyBackupPerDay() throws {
        let backups = CollectionsBackups(root: root)
        let first = backups.gate(local: document(["A"]), cloud: nil, account: account, playing: false, now: t0)
        XCTAssertEqual(first, .proceed)
        let sameDay = backups.gate(local: document(["A", "B"]), cloud: nil, account: account, playing: false,
                                   now: t0.addingTimeInterval(60))
        XCTAssertEqual(sameDay, .proceed)
        XCTAssertEqual(backups.entries(account: account).count, 1, "a second merge the same day takes no second backup")
        let nextDay = backups.gate(local: document(["A"]), cloud: nil, account: account, playing: false,
                                   now: t0.addingTimeInterval(86_400 + 60))
        XCTAssertEqual(nextDay, .proceed)
        XCTAssertEqual(backups.entries(account: account).count, 2, "the next day takes its own backup")
        XCTAssertEqual(backups.entries(account: account).filter(\.first).count, 1, "and only the first is marked first")
    }

    /// A backup holds both copies as they were given, and its counts come from the local copy.
    /// Removing the read-back check in writeChecked would not change these bytes; this test pins the contents and counts.
    func testABackupKeepsBothCopiesAndTheirCounts() throws {
        let backups = CollectionsBackups(root: root)
        let local = document(["A", "B"])
        let cloud = document(["C"])
        try backups.take(local: local, cloud: cloud, account: account, now: t0, first: true)
        let entry = try XCTUnwrap(backups.entries(account: account).first)
        XCTAssertEqual(entry.playlists, 2)
        XCTAssertEqual(entry.pockets, 0)
        let read = try backups.contents(of: entry)
        XCTAssertEqual(read.local, local)
        XCTAssertEqual(read.cloud, cloud)
    }

    /// A backup that cannot be written is not recorded, and the gate blocks the merge rather than proceeding without a backup. The
    /// root is a plain file, so the folder cannot be created. Removing the catch in CollectionsBackups.gate that returns `.blocked`
    /// (or turning it into `.proceed`) makes the last assert fail. The engine-level test testBackupThatCannotBeWrittenBlocksTheMerge
    /// covers the same rule through CloudSyncService.
    func testAFailedBackupIsNotRecordedAndBlocksTheGate() throws {
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.path, contents: Data("x".utf8))
        let backups = CollectionsBackups(root: root)
        XCTAssertThrowsError(try backups.take(local: document(["A"]), cloud: nil, account: account, now: t0, first: true))
        XCTAssertTrue(backups.entries(account: account).isEmpty, "nothing is recorded for a backup that was not written")
        let gate = backups.gate(local: document(["A"]), cloud: nil, account: account, playing: false, now: t0)
        if case .blocked = gate {} else { XCTFail("a backup that cannot be written must block the merge, got \(gate)") }
    }
}
