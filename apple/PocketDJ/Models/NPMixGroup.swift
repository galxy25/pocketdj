import Foundation

/// One group of controls in Now Playing's mix panel. The listener orders them in
/// Settings ▸ Mixing; the raw values are what is saved.
enum NPMixGroup: String, CaseIterable, Identifiable {
    case levels, effects, stems, eq

    var id: String { rawValue }

    static let standard: [NPMixGroup] = [.levels, .effects, .stems, .eq]

    var label: String {
        switch self {
        case .levels: return "Tempo, pitch & gain"
        case .effects: return "Effects"
        case .stems: return "Stems"
        case .eq: return "EQ (low, mid, high)"
        }
    }

    var systemImage: String {
        switch self {
        case .levels: return "slider.horizontal.3"
        case .effects: return "wand.and.stars"
        case .stems: return "square.stack.3d.up"
        case .eq: return "dial.medium"
        }
    }

    /// A saved order, made whole: unknown names (a newer build's group) and repeats drop out, and
    /// a group the save doesn't know yet goes to the end, so none can ever be missing.
    static func order(from saved: [String]?) -> [NPMixGroup] {
        guard let saved else { return standard }
        var out: [NPMixGroup] = []
        for g in saved.compactMap(NPMixGroup.init(rawValue:)) + standard where !out.contains(g) { out.append(g) }
        return out
    }

    /// `group` one place up (-1) or down (+1); unchanged at either end.
    static func moving(_ group: NPMixGroup, by step: Int, in order: [NPMixGroup]) -> [NPMixGroup] {
        guard let i = order.firstIndex(of: group), order.indices.contains(i + step) else { return order }
        var out = order
        out.swapAt(i, i + step)
        return out
    }
}
