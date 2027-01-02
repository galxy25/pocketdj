import Foundation

// SHADOW DJ, STAGE A: persistence for the performance log (design section 3.5).
// Directory: Application Support/PerformanceLog/
//   plays-YYYY-MM.jsonl  one play per line, APPENDED. The month is the unit of eviction.
//   open-play.json       checkpoint of the play in flight, recovered at the next launch
//   tally.json           per song and profile: play count and untouched milliseconds
// Never registered with CloudSyncService: nothing here leaves the device. Every directory and file
// written is excluded from device backup. tvOS does not persist for now (no storage decision for
// that platform yet): plays are kept in memory for the session only.

/// Per song, per profile: how many plays, and how long was heard untouched.
struct PerformanceTally: Codable, Hashable, Sendable {
    var plays: Int
    var untouchedMs: Int
}

/// Pure file work. Nothing here touches main-actor state, so it runs on any thread.
enum PerformanceFiles {
    /// Total size of the play files. Past this the oldest months are trimmed.
    static let capBytes = 50 * 1024 * 1024
    static let checkpointName = "open-play.json"
    static let tallyName = "tally.json"

    static func monthName(_ startedAt: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(startedAt) / 1000)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        return String(format: "plays-%04d-%02d.jsonl", c.year ?? 1970, c.month ?? 1)
    }

    static func isPlayFile(_ name: String) -> Bool {
        name.hasPrefix("plays-") && name.hasSuffix(".jsonl")
    }

    static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    static func tallyKey(songId: String, profileId: String?) -> String {
        "\(profileId ?? "")|\(songId)"
    }

    /// Append each play to its month file. Lines are never rewritten here.
    static func append(_ plays: [PerformancePlay], in dir: URL) {
        guard !plays.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        excludeFromBackup(dir)
        var byFile: [String: Data] = [:]
        for p in plays {
            guard var line = try? JSONEncoder().encode(p) else { continue }
            line.append(0x0A)
            byFile[monthName(p.startedAt), default: Data()].append(line)
        }
        for (name, data) in byFile {
            let url = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: url) else { continue }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
            excludeFromBackup(url)
        }
        enforceCap(in: dir)
    }

    /// Past the cap: in the oldest month first, drop browsing-only plays, then the oldest plays, until the
    /// total fits. An emptied month is removed.
    static func enforceCap(in dir: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let files: [(url: URL, size: Int)] = names.filter(isPlayFile).sorted().compactMap { name in
            let url = dir.appendingPathComponent(name)
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return (url, size)
        }
        var total = files.reduce(0) { $0 + $1.size }
        guard total > capBytes else { return }
        for file in files where total > capBytes {
            guard let data = try? Data(contentsOf: file.url) else { continue }
            let lines = data.split(separator: 0x0A).map { Data($0) }
            let target = max(0, data.count - (total - capBytes))
            var drop = Set<Int>()
            var remaining = data.count
            for (i, line) in lines.enumerated() where remaining > target && isBrowsingOnly(line) {
                drop.insert(i)
                remaining -= line.count + 1
            }
            var i = 0
            while remaining > target && i < lines.count {
                if !drop.contains(i) {
                    drop.insert(i)
                    remaining -= lines[i].count + 1
                }
                i += 1
            }
            var out = Data()
            for (i, line) in lines.enumerated() where !drop.contains(i) {
                out.append(line)
                out.append(0x0A)
            }
            total -= data.count - out.count
            if out.isEmpty {
                try? fm.removeItem(at: file.url)
            } else {
                try? out.write(to: file.url, options: .atomic)
                excludeFromBackup(file.url)
            }
        }
    }

    private static func isBrowsingOnly(_ line: Data) -> Bool {
        guard let p = try? JSONDecoder().decode(PerformancePlay.self, from: line) else { return false }
        return p.transition?.kind == .browsing && p.events.isEmpty
    }

    static func writeCheckpoint(_ play: PerformancePlay?, in dir: URL) {
        let url = dir.appendingPathComponent(checkpointName)
        guard let play else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(play) else { return }
        try? data.write(to: url, options: .atomic)
        excludeFromBackup(url)
    }

    /// Remove the checkpoint when it is the play that was just committed. A checkpoint for any other play
    /// (a newer one that has begun since) is left alone.
    static func removeCheckpoint(ifPlayIn ids: Set<String>, in dir: URL) {
        guard !ids.isEmpty else { return }
        let url = dir.appendingPathComponent(checkpointName)
        guard let data = try? Data(contentsOf: url),
              let play = try? JSONDecoder().decode(PerformancePlay.self, from: data),
              ids.contains(play.id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func writeTally(_ tally: [String: PerformanceTally], in dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(tallyName)
        guard let data = try? JSONEncoder().encode(tally) else { return }
        try? data.write(to: url, options: .atomic)
        excludeFromBackup(url)
    }

    /// Move an unreadable file aside under a name that is not a play file, so it is never read again
    /// and never saved over.
    static func moveAside(_ url: URL, in dir: URL) {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let aside = dir.appendingPathComponent("corrupt-\(stamp)-\(url.lastPathComponent)")
        try? FileManager.default.moveItem(at: url, to: aside)
    }

    struct ReadResult {
        var plays: [PerformancePlay] = []
        var recoveredOpen: PerformancePlay?
        var tally: [String: PerformanceTally] = [:]
        /// A file could not be READ (protected data unavailable, permissions). Nothing may be saved over it.
        var readError = false
        var movedAside = 0
    }

    /// Read every month file, decoding one line at a time. A line that does not decode is skipped; a
    /// file whose every line fails is moved aside. A failed READ is never treated as corruption.
    static func read(in dir: URL) -> ReadResult {
        var result = ReadResult()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return result }
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
            result.readError = true
            return result
        }
        for name in names.filter(isPlayFile).sorted() {
            let url = dir.appendingPathComponent(name)
            let data: Data
            do { data = try Data(contentsOf: url) } catch {
                result.readError = true
                continue
            }
            let lines = data.split(separator: 0x0A)
            let decoded = lines.compactMap { try? JSONDecoder().decode(PerformancePlay.self, from: Data($0)) }
            if !lines.isEmpty && decoded.isEmpty {
                moveAside(url, in: dir)
                result.movedAside += 1
                continue
            }
            result.plays += decoded
        }

        let checkpoint = dir.appendingPathComponent(checkpointName)
        if fm.fileExists(atPath: checkpoint.path) {
            do {
                let data = try Data(contentsOf: checkpoint)
                if let play = try? JSONDecoder().decode(PerformancePlay.self, from: data) {
                    result.recoveredOpen = play
                } else {
                    moveAside(checkpoint, in: dir)
                    result.movedAside += 1
                }
            } catch {
                result.readError = true
            }
        }

        let tallyURL = dir.appendingPathComponent(tallyName)
        if fm.fileExists(atPath: tallyURL.path) {
            do {
                let data = try Data(contentsOf: tallyURL)
                if let t = try? JSONDecoder().decode([String: PerformanceTally].self, from: data) {
                    result.tally = t
                } else {
                    moveAside(tallyURL, in: dir)
                    result.movedAside += 1
                }
            } catch {
                result.readError = true
            }
        }
        return result
    }
}

/// Off-main writer. Commits and checkpoints run here, in order. `clear` moves to a new epoch, so a
/// write that was started before a clear can never land after it.
private actor PerformanceWriter {
    private var epoch = 0

    func commit(_ plays: [PerformancePlay], tally: [String: PerformanceTally]?, closed: Set<String>,
                epoch e: Int, dir: URL) {
        guard e == epoch else { return }
        PerformanceFiles.append(plays, in: dir)
        if let tally { PerformanceFiles.writeTally(tally, in: dir) }
        // Only now, with the play and its tally on disk, is its checkpoint spent.
        PerformanceFiles.removeCheckpoint(ifPlayIn: closed, in: dir)
    }

    func checkpoint(_ play: PerformancePlay?, epoch e: Int, dir: URL) {
        guard e == epoch else { return }
        PerformanceFiles.writeCheckpoint(play, in: dir)
    }

    func clear(epoch e: Int, dir: URL) {
        epoch = e
        try? FileManager.default.removeItem(at: dir)
    }
}

/// The app's record of Now Playing plays. A plain class on purpose: it is not `@Observable` and no view
/// reads it, so recording never invalidates SwiftUI.
///
/// Nothing is written until the initial read has finished, and nothing is written at all after a failed
/// read (`loadFailed`), so a save can never replace data the read could not see.
@MainActor
final class PerformanceStore {

    /// Plays kept in memory this session. The disk cap is in bytes (`PerformanceFiles.capBytes`).
    static let maxPlays = 5_000
    private static let saveDebounceNs: UInt64 = 2_000_000_000
    /// Plays closed (stored or only tallied) since the last commit. Their checkpoint is removed by the commit.
    private var closedSinceCommit = Set<String>()

    /// False on tvOS: nothing is persisted there yet.
    static var persists: Bool {
        #if os(tvOS)
        return false
        #else
        return true
        #endif
    }

    private(set) var plays: [PerformancePlay] = []
    private(set) var tally: [String: PerformanceTally] = [:]
    /// False until the initial read has finished (or `loadNow` ran).
    private(set) var isLoaded = false
    /// The initial read failed. Recording continues in memory, but nothing is saved over the directory.
    private(set) var loadFailed = false

    private let directory: URL
    private var unwritten: [PerformancePlay] = []
    private var tallyDirty = false
    private var saveTask: Task<Void, Never>?
    private var epoch = 0
    private let writer = PerformanceWriter()

    init(directory: URL = PerformanceStore.defaultDirectory()) {
        self.directory = directory
    }

    nonisolated static func defaultDirectory() -> URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PerformanceLog", isDirectory: true)
    }

    /// Under UI tests use an isolated, freshly-cleared directory (mirrors `MixSessionStore.launchURL`).
    nonisolated static func launchDirectory() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-performance", isDirectory: true)
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultDirectory()
    }

    private var canWrite: Bool { Self.persists && isLoaded && !loadFailed }

    // MARK: Loading

    /// Read the directory off the main actor, then merge. Anything recorded while it read comes after.
    /// A checkpoint left by a killed app is recovered here as a play that ended `.recovered`.
    func loadInBackground() async {
        guard Self.persists else { isLoaded = true; return }
        let dir = directory
        let result = await Task.detached(priority: .utility) { PerformanceFiles.read(in: dir) }.value
        adopt(result)
    }

    /// Synchronous load for tests and for callers that have no run loop to wait on.
    func loadNow() {
        guard Self.persists else { isLoaded = true; return }
        adopt(PerformanceFiles.read(in: directory))
    }

    private func adopt(_ r: PerformanceFiles.ReadResult) {
        if r.movedAside > 0 { DiagLog.shared.log("performance", "unreadable performance data moved aside count=\(r.movedAside)") }
        if r.readError {
            loadFailed = true
            DiagLog.shared.log("performance", "read failed; nothing will be saved over the performance log")
        }
        plays = r.plays + plays
        if !r.readError {
            tally = r.tally.merging(tally) { $0.merged(with: $1) }
            // A checkpoint whose play is already in the log (or was already tallied) is spent: it is not counted again.
            if let open = r.recoveredOpen, !plays.contains(where: { $0.id == open.id }) {
                var recovered = open
                recovered.endReason = .recovered
                if recovered.isWorthKeeping {
                    plays.append(recovered)
                    if !loadFailed { unwritten.append(recovered) }
                }
                tallyAdd(recovered)
                closedSinceCommit.insert(recovered.id)   // its checkpoint goes once the commit has written it
                DiagLog.shared.log("performance", "recovered a play from checkpoint song=\(open.baseSongId)")
            }
            isLoaded = true
            trimMemory()
            scheduleSave()
        } else {
            isLoaded = true
        }
    }

    /// One profile's plays that ended in a transition, oldest first (DJ Mode reads the exits).
    func transitions(profileId: String?) -> [PerformancePlay] {
        plays.filter { $0.profileId == profileId && $0.transition != nil }
    }

    // MARK: Recording

    /// Store a finished play. Cheap on the main actor: the tally always, the play only when it is worth
    /// keeping (a listener move or a manual transition). Untouched plays feed the tally only.
    func add(_ play: PerformancePlay) {
        tallyAdd(play)
        closedSinceCommit.insert(play.id)
        guard play.isWorthKeeping else { scheduleSave(); return }
        plays.append(play)
        trimMemory()
        if !loadFailed { unwritten.append(play) }
        scheduleSave()
    }

    /// Checkpoint the play in flight (`nil` clears it). Called about every 30 s and on background.
    func checkpoint(_ play: PerformancePlay?) {
        guard canWrite else { return }
        let e = epoch
        let dir = directory
        let w = writer
        Task { await w.checkpoint(play, epoch: e, dir: dir) }
    }

    private func tallyAdd(_ play: PerformancePlay) {
        let key = PerformanceFiles.tallyKey(songId: play.baseSongId, profileId: play.profileId)
        var t = tally[key] ?? PerformanceTally(plays: 0, untouchedMs: 0)
        t.plays += 1
        t.untouchedMs += play.untouchedMs
        tally[key] = t
        tallyDirty = true
    }

    private func trimMemory() {
        if plays.count > Self.maxPlays { plays.removeFirst(plays.count - Self.maxPlays) }
    }

    // MARK: Saving

    private func scheduleSave() {
        guard canWrite, !unwritten.isEmpty || tallyDirty else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.saveDebounceNs)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Hand the unwritten plays to the off-main writer (appended, never rewritten).
    func flush() {
        guard canWrite else { return }
        saveTask?.cancel(); saveTask = nil
        let batch = unwritten
        unwritten = []
        let tallyData = tallyDirty ? tally : nil
        tallyDirty = false
        let closed = closedSinceCommit
        closedSinceCommit = []
        let e = epoch
        let dir = directory
        let w = writer
        Task { await w.commit(batch, tally: tallyData, closed: closed, epoch: e, dir: dir) }
    }

    /// Inline checkpoint for the scene-background hook.
    func checkpointSynchronously(_ play: PerformancePlay?) {
        guard canWrite else { return }
        PerformanceFiles.writeCheckpoint(play, in: directory)
    }

    /// Inline write for the scene-background hook: the unwritten plays and tally go to disk now.
    func flushSynchronously() {
        guard canWrite else { return }
        saveTask?.cancel(); saveTask = nil
        let batch = unwritten
        unwritten = []
        PerformanceFiles.append(batch, in: directory)
        if tallyDirty {
            PerformanceFiles.writeTally(tally, in: directory)
            tallyDirty = false
        }
        PerformanceFiles.removeCheckpoint(ifPlayIn: closedSinceCommit, in: directory)
        closedSinceCommit = []
    }

    /// Erase everything this log holds: memory, pending writes, the checkpoint, the tally, the monthly
    /// files and every moved-aside copy. Called by account deletion and "Erase everything".
    func clear() async {
        saveTask?.cancel(); saveTask = nil
        epoch += 1
        plays = []
        unwritten = []
        closedSinceCommit = []
        tally = [:]
        tallyDirty = false
        let e = epoch
        let dir = directory
        await writer.clear(epoch: e, dir: dir)
    }
}

private extension PerformanceTally {
    func merged(with other: PerformanceTally) -> PerformanceTally {
        PerformanceTally(plays: plays + other.plays, untouchedMs: untouchedMs + other.untouchedMs)
    }
}
