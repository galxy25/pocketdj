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

    // Energy is a PERCENTILE (0...1): the raw timbre means bunch around 0.35 and never reach
    // 0.7, so the targets above would be out of reach.

    private static let axes = ["loud", "punch", "busy", "dynamic"]

    /// The mean of the timbre energy axes (two or more), else nil.
    private static func mean(_ timbre: SimilarityFamilies.TimbreVector) -> Double? {
        let v = axes.compactMap { timbre[$0] }.filter(\.isFinite)
        return v.count >= 2 ? v.reduce(0, +) / Double(v.count) : nil
    }

    /// Song id → where its energy ranks in the whole table.
    static func percentiles(_ table: [String: SimilarityFamilies.TimbreVector]) -> [String: Double] {
        let raw = table.compactMapValues(mean)
        let sorted = raw.values.sorted()
        let top = Double(max(1, sorted.count - 1))
        return raw.mapValues { v in
            var lo = 0, hi = sorted.count          // the number of songs quieter than this one
            while lo < hi {
                let mid = (lo + hi) / 2
                if sorted[mid] < v { lo = mid + 1 } else { hi = mid }
            }
            return Double(lo) / top
        }
    }

    /// The library's folded tempos at every tenth percentile (public indexes, 2027-01-01).
    private static let tempoDeciles = [80, 86.1, 92.3, 99, 103.4, 112, 117.5, 123, 129.2, 143.6, 160]

    /// A song with no timbre: its tempo's percentile, on the same scale. nil without a tempo.
    static func tempoEnergy(_ bpm: Double?) -> Double? {
        guard let b = InThePocketScorer.foldBpm(bpm) else { return nil }
        let i = (tempoDeciles.lastIndex { $0 <= b } ?? 0)
        let lo = tempoDeciles[i], hi = tempoDeciles[i + 1]
        return (Double(i) + (b - lo) / (hi - lo)) / 10
    }

    /// Jaccard of two songs' mood tags; nil when either has none.
    static func moodContinuity(_ a: Set<String>, _ b: Set<String>) -> Double? {
        guard !a.isEmpty, !b.isEmpty else { return nil }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }
}
