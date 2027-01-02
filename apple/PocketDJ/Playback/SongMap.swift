import Foundation

/// What DJ Mode knows about a song's shape (np-dj-vibe §5.1; Shadow DJ stage B builds on the same map).
/// Times only, in ms from the song's own 0:00. Never any lyric text.
struct SongMap: Codable, Equatable, Sendable {
    static let currentVersion = 7
    /// Older maps back to this one still serve blends and early exits (v5 has no chorus entry, so it
    /// never jumps; v6 has no phrases for a song known by its words alone) while they are built again.
    static let oldestReadableVersion = 5

    struct Span: Codable, Equatable, Sendable {
        var startMs: Int
        var endMs: Int
    }
    /// What each answer may be used for.
    struct Trust: Codable, Equatable, Sendable {
        var vocalEnd = false
        var chorus = false
        var bars = false
    }

    var version = SongMap.currentVersion
    var lengthMs: Int
    var vocalSpans: [Span] = []
    var vocalEndMs: Int?
    var chorusStartsMs: [Int] = []
    /// The second chorus, when DJ Mode may enter the song for it (`RidePlanner.chorusEntry`).
    var chorusEntryMs: Int?
    var barLinesMs: [Int]?
    var phraseLinesMs: [Int]?
    var trust = Trust()
    /// "in" / "out" / "early" / "jump": each part's share of the power around the entry, the ending,
    /// the early exit and the second chorus (§3.2, §5.2, §5.3).
    var stemPower: [String: StemPower] = [:]
    /// The same places' beats. Absent: no steady grid there.
    var beatFits: [String: BeatFit]?
}

// MARK: - Cache

/// Maps per file, keyed like `LoudnessCache`, at `Application Support/songmaps.json`. `inputs` says
/// what a map was built from, so a stem or lyrics landing later builds it again.
@MainActor
final class SongMapCache {
    static let shared = SongMapCache(fileURL: SongMapCache.defaultURL)
    /// A map was stored (object: its key).
    static let landedNotification = Notification.Name("pdj.songMapLanded")

    static var defaultURL: URL {
        LoudnessCache.defaultURL.deletingLastPathComponent().appendingPathComponent("songmaps.json")
    }

    private struct Entry: Codable, Sendable {
        var key: LoudnessCache.Key
        var inputs: String
        var map: SongMap
    }

    static var maxEntries = 2000

    let fileURL: URL
    private var entries: [Entry] = []          // oldest first
    private var writing: Task<Void, Never>?

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
        }
    }

    /// nil for a map too old to use. Any older one is built again (`inputs` names the version).
    func map(for key: LoudnessCache.Key) -> SongMap? {
        entries.last { $0.key == key }.map(\.map).flatMap { $0.version < SongMap.oldestReadableVersion ? nil : $0 }
    }
    func inputs(for key: LoudnessCache.Key) -> String? { entries.last { $0.key == key }?.inputs }

    func store(_ map: SongMap, inputs: String, for key: LoudnessCache.Key) {
        entries.removeAll { $0.key.songId == key.songId && $0.key.segment == key.segment }
        entries.append(Entry(key: key, inputs: inputs, map: map))
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
        save()
        NotificationCenter.default.post(name: Self.landedNotification, object: key)
    }

    /// The song's audio is another recording now.
    func forget(songId: String) {
        guard entries.contains(where: { $0.key.songId == songId }) else { return }
        entries.removeAll { $0.key.songId == songId }
        save()
    }

    /// Wait for the last write (tests).
    func flush() async { await writing?.value }

    private func save() {
        let body = entries, url = fileURL, before = writing
        writing = Task.detached(priority: .utility) {
            await before?.value
            guard let data = try? JSONEncoder().encode(body) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
