import Foundation

/// The live shuffle state of a run: off, a plain random shuffle of the upcoming tail, or SMART
/// shuffle (`SmartShuffle` — spacing + flow + freshness + skip-adaptive + optional recs).
///
/// `ExpressibleByBooleanLiteral` keeps every legacy `shuffle: true/false` call site compiling:
/// `true` is the plain shuffle, never smart (smart is always an explicit choice).
enum ShuffleMode: String, Codable, CaseIterable, Sendable, ExpressibleByBooleanLiteral {
    case off, shuffle, smart

    init(booleanLiteral value: Bool) { self = value ? .shuffle : .off }

    /// The raw-string decode used by persisted snapshots / settings (unknown → nil).
    init?(persisted raw: String?) {
        guard let raw, let m = ShuffleMode(rawValue: raw) else { return nil }
        self = m
    }

    /// off → shuffle → smart → off (the Now Playing / CarPlay / tvOS button).
    var next: ShuffleMode {
        switch self {
        case .off: return .shuffle
        case .shuffle: return .smart
        case .smart: return .off
        }
    }

    /// The cycle step when smart may be unavailable (a Pocket Wheel run, nothing running):
    /// smart is skipped, so the cycle is just off ⇄ shuffle.
    func next(smartAvailable: Bool) -> ShuffleMode {
        let n = next
        if n == .smart, !smartAvailable { return .off }
        return n
    }

    /// Any shuffle at all.
    var isOn: Bool { self != .off }
}
