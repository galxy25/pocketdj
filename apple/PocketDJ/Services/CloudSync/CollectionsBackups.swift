import Foundation

/// Dated copies of the collections, kept on this device only, taken before a merge changes this device's collections or the
/// cloud copy. Each backup is one folder under Application Support/PlaylistBackups holding the local document and the cloud
/// document as fetched, unmerged. Nothing here is synced (the folder is excluded from backup and lives outside the iCloud
/// container), and only collections are written, never credentials.
///
/// Rules, per iCloud account and merge format:
/// - The FIRST backup is taken before this device's first merge that changes something. It is never pruned.
/// - After that, one backup is taken per local calendar day, before that day's first merge that changes something.
/// - The newest `dailyKeep` daily backups are kept; older ones are removed.
/// - A backup that cannot be written and read back blocks the merge (see `gate`): nothing is merged or pushed.
struct CollectionsBackups: Sendable {
    /// The merge format these backups belong to. A later format takes its own first backup.
    static let mergeFormat = 2
    /// How many daily backups are kept per account and format, not counting the first.
    static let dailyKeep = 14

    static let localName = "pocketdj-collections.json"
    static let cloudName = "cloud-collections.json"
    static let indexName = "index.json"

    /// One backup, as listed in the index. `playlists` and `pockets` are the counts in the local copy when it was taken.
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var id: String { folder }
        let folder: String
        let account: String
        let format: Int
        let first: Bool
        /// The local calendar day, yyyy-MM-dd, the backup was taken on.
        let day: String
        /// Epoch milliseconds.
        let createdAt: Double
        let playlists: Int
        let pockets: Int
        /// Why it was taken: "first merge", "daily merge", "before restore" or "manual". Nil for backups taken before this field.
        var reason: String? = nil
        /// Setlists in the local copy. Nil for backups taken before this field.
        var setlists: Int? = nil
    }

    /// The reasons a merge gives. Only these count toward the one-per-day merge backup (a manual or restore backup does not).
    static let mergeReasons: Set<String> = ["first merge", "daily merge"]
    /// How many backups of each kind are kept per account and format, newest first. Each kind is pruned on its own, so manual
    /// and restore backups never push out the merge backups. The first backup is never pruned (see `prune`).
    static let keepByKind: [String: Int] = ["merge": dailyKeep, "manual": 10, "restore": 10]

    /// The kind of a backup: "first", "manual", "restore" or "merge" (a merge reason, or a backup from before reasons were kept).
    static func kind(of entry: Entry) -> String {
        if entry.first { return "first" }
        switch entry.reason ?? "" {
        case "manual": return "manual"
        case "before restore": return "restore"
        default: return "merge"
        }
    }

    struct Index: Codable, Equatable, Sendable {
        var entries: [Entry] = []
    }

    /// Why a backup or a gate step failed. The text is shown in Settings.
    struct Failure: Error, Equatable, Sendable {
        let reason: String
    }

    /// What a merge does before a changing merge: go ahead, wait for an idle moment, or stop with a reason.
    enum Gate: Equatable, Sendable {
        case proceed
        case wait
        case blocked(String)
    }

    let root: URL

    init(root: URL) { self.root = root }

    /// Application Support/PlaylistBackups (the folder is created on first use).
    static func defaultRoot() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return support.appendingPathComponent("PlaylistBackups", isDirectory: true)
    }

    // MARK: - Gate

    /// Decides the merge's step before a changing merge. `account` is nil when no iCloud account is known: nothing is merged.
    /// `playing` is true while music or a set is running; it only holds back the FIRST backup (the first merge on a device),
    /// and a daily backup is not held back. Does file work: call it off the main actor.
    func gate(local: Data, cloud: Data?, account: String?, playing: Bool, now: Date) -> Gate {
        guard let account else {
            return .blocked("Sign in to iCloud to sync your playlists. Nothing was merged.")
        }
        do {
            let index = try readIndex()
            let mine = index.entries.filter { $0.account == account && $0.format == Self.mergeFormat }
            let hasFirst = mine.contains { $0.first }
            if !hasFirst && playing { return .wait }
            if mine.contains(where: { $0.day == Self.day(now) && Self.mergeReasons.contains($0.reason ?? "") }) { return .proceed }
            try take(local: local, cloud: cloud, account: account, now: now, first: !hasFirst,
                     reason: hasFirst ? "daily merge" : "first merge")
            try? prune(account: account)
            return .proceed
        } catch let failure as Failure {
            return .blocked("Could not back up your playlists before merging (\(failure.reason)). Sync is paused and nothing was changed.")
        } catch {
            return .blocked("Could not back up your playlists before merging (\(error.localizedDescription)). Sync is paused and nothing was changed.")
        }
    }

    // MARK: - Taking and pruning

    /// Writes a new dated folder with both copies, reads both back, and records it in the index. On any failure the folder is
    /// removed again and the error is thrown: the caller must not merge.
    @discardableResult
    func take(local: Data, cloud: Data?, account: String, now: Date, first: Bool, reason: String = "manual") throws -> Entry {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackup()
        // Two backups in the same millisecond (a restore's backup, then a merge's) get a numbered folder, not a refusal.
        var folder = root.appendingPathComponent(Self.stamp(now), isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(Self.stamp(now))-\(suffix)", isDirectory: true)
            suffix += 1
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try Self.writeChecked(local, to: folder.appendingPathComponent(Self.localName))
            if let cloud {
                try Self.writeChecked(cloud, to: folder.appendingPathComponent(Self.cloudName))
            }
            let entry = Entry(folder: folder.lastPathComponent, account: account, format: Self.mergeFormat, first: first,
                              day: Self.day(now), createdAt: now.timeIntervalSince1970 * 1000,
                              playlists: Self.count("playlists", in: local), pockets: Self.count("pockets", in: local),
                              reason: reason, setlists: Self.count("setlists", in: local))
            var index = try readIndex()
            index.entries.append(entry)
            try writeIndex(index)
            return entry
        } catch {
            try? fm.removeItem(at: folder)
            if let failure = error as? Failure { throw failure }
            throw Failure(reason: error.localizedDescription)
        }
    }

    /// Backs up the current local copy now: Settings ▸ "Back up now", and the first step of a restore (reason "before restore").
    @discardableResult
    func backUpCurrent(local: Data, account: String, now: Date, reason: String) throws -> Entry {
        let entry = try take(local: local, cloud: nil, account: account, now: now, first: false, reason: reason)
        try? prune(account: account)
        return entry
    }

    /// Removes the oldest backups past each kind's keep count (`keepByKind`), for one account and format. Kinds are counted
    /// separately, and the first backup is never removed.
    func prune(account: String) throws {
        var index = try readIndex()
        let mine = index.entries.filter { $0.account == account && $0.format == Self.mergeFormat && !$0.first }
        var drop = Set<String>()
        for (kind, keep) in Self.keepByKind {
            let ofKind = mine.filter { Self.kind(of: $0) == kind }.sorted { $0.createdAt > $1.createdAt }
            drop.formUnion(ofKind.dropFirst(keep).map(\.folder))
        }
        guard !drop.isEmpty else { return }
        for folder in drop {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(folder, isDirectory: true))
        }
        index.entries.removeAll { drop.contains($0.folder) }
        try writeIndex(index)
    }

    // MARK: - Listing and reading

    /// The backups of one account and merge format, newest first.
    func entries(account: String) -> [Entry] {
        let all = (try? readIndex())?.entries ?? []
        return all.filter { $0.account == account && $0.format == Self.mergeFormat }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Both copies of one backup. The cloud copy is nil when the cloud had no document at that time.
    func contents(of entry: Entry) throws -> (local: Data, cloud: Data?) {
        let folder = root.appendingPathComponent(entry.folder, isDirectory: true)
        do {
            let local = try Data(contentsOf: folder.appendingPathComponent(Self.localName))
            let cloudURL = folder.appendingPathComponent(Self.cloudName)
            let cloud = try (FileManager.default.fileExists(atPath: cloudURL.path) ? Data(contentsOf: cloudURL) : nil)
            return (local, cloud)
        } catch {
            throw Failure(reason: "the backup could not be read: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func readIndex() throws -> Index {
        let url = root.appendingPathComponent(Self.indexName)
        guard FileManager.default.fileExists(atPath: url.path) else { return Index() }
        do {
            return try JSONDecoder().decode(Index.self, from: Data(contentsOf: url))
        } catch {
            throw Failure(reason: "the backup index could not be read")
        }
    }

    private func writeIndex(_ index: Index) throws {
        let data = try JSONEncoder().encode(index)
        try Self.writeChecked(data, to: root.appendingPathComponent(Self.indexName))
    }

    /// Writes atomically and reads the bytes back. A copy that does not read back the same is a failed write.
    private static func writeChecked(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        guard (try? Data(contentsOf: url)) == data else {
            throw Failure(reason: "\(url.lastPathComponent) did not read back the same")
        }
    }

    private func excludeFromBackup() {
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private static func count(_ key: String, in data: Data) -> Int {
        (try? SyncJSON.parse(data))?.objectValue?[key]?.arrayValue?.count ?? 0
    }

    /// Folder name from a time: ISO 8601 with the colons turned into dashes, so it is a valid file name.
    static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    /// The local calendar day, yyyy-MM-dd.
    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
