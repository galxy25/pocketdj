import Foundation

/// The set's energy and mood arc (docs/design/np-dj-vibe.md §1.1). Pure: the planner steers by it.
enum VibeArc {
    /// build → peak → release → rest, then around again.
    enum Phase: Int, Codable, Sendable {
        case build, peak, release, rest

        var next: Phase { Phase(rawValue: rawValue + 1) ?? .build }
        /// How many songs this phase may last.
        var lengths: ClosedRange<Int> {
            switch self {
            case .build: return 4...6
            case .peak, .release: return 2...3
            case .rest: return 1...2
            }
        }
        /// The way the tempo band may step. nil = hold.
        var bandDirection: DJSetPlanner.Direction? {
            switch self {
            case .build: return .up
            case .release: return .down
            case .peak, .rest: return nil
            }
        }
    }

    static let low = 0.35
    static let high = 0.75

    /// The energy wanted from song number `count` (0-based) of a phase `length` songs long.
    static func target(_ phase: Phase, count: Int, length: Int) -> Double {
        let step = (high - low) * Double(min(count + 1, length)) / Double(max(length, 1))
        switch phase {
        case .build: return low + step
        case .peak: return high
        case .release: return high - step
        case .rest: return low
        }
    }

    private static let axes = ["loud", "punch", "busy", "dynamic"]

    /// 0...1. The mean of the timbre energy axes (two or more), else the folded BPM mapped
    /// 80…160 → 0.2…0.9, else nil.
    static func energy(timbre: SimilarityFamilies.TimbreVector?, bpm: Double?) -> Double? {
        let v = axes.compactMap { timbre?[$0] }.filter(\.isFinite)
        if v.count >= 2 { return min(1, max(0, v.reduce(0, +) / Double(v.count))) }
        return InThePocketScorer.foldBpm(bpm).map { 0.2 + 0.7 * min(1, max(0, ($0 - 80) / 80)) }
    }

    /// Jaccard of two songs' mood tags; nil when either has none.
    static func moodContinuity(_ a: Set<String>, _ b: Set<String>) -> Double? {
        guard !a.isEmpty, !b.isEmpty else { return nil }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }
}
