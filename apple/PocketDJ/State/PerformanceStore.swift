import Foundation

// SHADOW DJ, STAGE A: persistence for the performance log (design section 3).
// Its own file, `pocketdj-performance.json`, never `MixSessionStore`'s document. It is never
// registered with CloudSyncService, so nothing in it leaves the device.

/// Off-main, last-writer-wins, versioned JSON writer. The encode and the atomic write both run on
/// this actor, so the main thread only hands over a value copy of the plays.
private actor PerformanceWriter {
    private var written = 0
    func write(_ doc: PerformanceDocument, version: Int, to url: URL) {
        guard version > written else { return }
        written = version
        guard let data = try? JSONEncoder().encode(doc) else { return }
        try? data.write(to: url, options: .atomic)
    }
    /// Advance the watermark for a write already done inline, so an older in-flight write can't regress it.
    func markWritten(_ version: Int) { written = max(written, version) }
}

/// The app's record of Now Playing plays. A plain class on purpose: it is not `@Observable` and
/// no view reads it, so recording never invalidates SwiftUI.
///
/// Saves are debounced 2 s. `flush()` writes off-main, `flushSynchronously()` writes inline and is
/// for the scene-background hook only. Nothing is written until the initial load has finished, so
/// a save can never replace the file with an empty list before the real one has been read.
@MainActor
final class PerformanceStore {

    /// Newest plays kept. The oldest go first.
    static let maxPlays = 5_000
    private static let saveDebounceNs: UInt64 = 2_000_000_000

    private(set) var plays: [PerformancePlay] = []
    /// False until the file read has finished (or `loadNow` ran).
    private(set) var isLoaded = false

    private let fileURL: URL
    private let writer = PerformanceWriter()
    private var saveTask: Task<Void, Never>?
    private var saveVersion = 0

    init(fileURL: URL = PerformanceStore.defaultURL()) {
        self.fileURL = fileURL
    }

    nonisolated static func defaultURL() -> URL {
        let dir = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("pocketdj-performance.json")
    }

    /// Under UI tests use an isolated, freshly-cleared file (mirrors `MixSessionStore.launchURL`).
    nonisolated static func launchURL() -> URL {
        if ProcessInfo.processInfo.environment["PDJ_USE_FIXTURE"] != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pdj-uitest-performance.json")
            try? FileManager.default.removeItem(at: url)
            return url
        }
        return defaultURL()
    }

    // MARK: Loading

    /// Read and decode the file. A file that is present but does not decode is RENAMED aside, never
    /// overwritten, so the listener's data survives a bad write. Pure file work, no main-actor state.
    nonisolated static func readFile(_ url: URL) -> (plays: [PerformancePlay], movedAside: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return ([], false) }
        if let data = try? Data(contentsOf: url),
           let doc = try? JSONDecoder().decode(PerformanceDocument.self, from: data) {
            return (doc.plays, false)
        }
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let aside = url.deletingLastPathComponent()
            .appendingPathComponent("pocketdj-performance.corrupt-\(stamp).json")
        try? fm.moveItem(at: url, to: aside)
        return ([], true)
    }

    /// Read the file off the main actor, then merge (anything recorded while it loaded comes after).
    func loadInBackground() async {
        let url = fileURL
        let result = await Task.detached(priority: .utility) { PerformanceStore.readFile(url) }.value
        if result.movedAside { DiagLog.shared.log("performance", "file did not decode — moved aside") }
        adopt(result.plays)
    }

    /// Synchronous load for tests and for callers that have no run loop to wait on.
    func loadNow() {
        adopt(Self.readFile(fileURL).plays)
    }

    private func adopt(_ loaded: [PerformancePlay]) {
        plays = loaded + plays
        trim()
        isLoaded = true
        if !plays.isEmpty { scheduleSave() }
    }

    // MARK: Recording

    /// Store a finished play. Cheap on the main actor: an append, then a debounced save.
    func add(_ play: PerformancePlay) {
        plays.append(play)
        trim()
        scheduleSave()
    }

    private func trim() {
        if plays.count > Self.maxPlays { plays.removeFirst(plays.count - Self.maxPlays) }
    }

    // MARK: Saving

    private func scheduleSave() {
        guard isLoaded else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.saveDebounceNs)
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Immediate save, encoded and written off the main actor. Used on stop.
    func flush() {
        guard isLoaded else { return }
        saveNow()
    }

    private func saveNow() {
        guard isLoaded else { return }
        saveTask?.cancel(); saveTask = nil
        saveVersion += 1
        let v = saveVersion
        let doc = PerformanceDocument(plays: plays)
        let url = fileURL
        let w = writer
        Task { await w.write(doc, version: v, to: url) }
    }

    /// Synchronous save for the scene-background hook, so a suspension right after `.background`
    /// cannot lose the latest play.
    func flushSynchronously() {
        guard isLoaded else { return }
        saveTask?.cancel(); saveTask = nil
        saveVersion += 1
        let v = saveVersion
        if let data = try? JSONEncoder().encode(PerformanceDocument(plays: plays)) {
            try? data.write(to: fileURL, options: .atomic)
        }
        let w = writer
        Task { await w.markWritten(v) }
    }
}
