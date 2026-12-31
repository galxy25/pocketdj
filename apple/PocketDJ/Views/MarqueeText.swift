import SwiftUI

// MARK: - MarqueeText — one line of text that scrolls when it is too long for its space
//
// Text that fits stays still and looks exactly as a plain `Text(...).lineLimit(1)` does. Text
// that does not fit waits, scrolls left at a readable pace, shows a gap, shows the text again,
// pauses and repeats, with the clipped edges faded. Reduce Motion never scrolls: the text wraps
// to two lines and then truncates. VoiceOver reads the full text once.
//
// Cost: the scroll is one `withAnimation` on an offset (Core Animation moves the layer; nothing
// is redrawn per frame, unlike a TimelineView). The loop is a `.task`, so it stops when the row
// leaves the screen, and it is keyed on the scene's active state so it stops in the background.
//
// The decisions (does it scroll, how far, how long) live in `MarqueePlan` so they can be unit
// tested without a view.

/// The pure decisions behind `MarqueeText`. Lengths are points; durations are seconds.
enum MarqueePlan: Hashable {
    /// Fits (or nothing is measured yet): render as a plain single line.
    case still
    /// Does not fit and Reduce Motion is on: wrap to two lines, then truncate.
    case wrap
    /// Does not fit: move the text `travel` points in `duration` seconds, then start again.
    /// `rightToLeft` text starts at its trailing edge and moves the other way.
    case scroll(travel: Double, duration: Double, rightToLeft: Bool)

    /// Scroll speed, points per second: a comfortable reading pace.
    static let speed: Double = 30
    /// Empty space between the end of one copy of the text and the start of the next.
    static let gap: Double = 40
    /// How long the text rests at its start before each scroll.
    static let leadPause: Double = 2
    /// Sub-point measurement noise that must not count as an overflow.
    static let overflowTolerance: Double = 0.5

    /// Scrolls only when there is a real width to scroll within and the text is wider than it.
    static func make(textWidth: Double, containerWidth: Double, reduceMotion: Bool,
                     rightToLeft: Bool = false) -> MarqueePlan {
        guard containerWidth > 0, textWidth > containerWidth + overflowTolerance else { return .still }
        if reduceMotion { return .wrap }
        let travel = textWidth + gap
        return .scroll(travel: travel, duration: travel / speed, rightToLeft: rightToLeft)
    }

    /// The direction of the text's first strong character: Hebrew and Arabic-script text reads
    /// right to left. Digits, spaces and punctuation are skipped, as in the Unicode bidi rules.
    static func isRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF:
                return true
            default:
                if scalar.properties.isAlphabetic { return false }
            }
        }
        return false
    }
}

/// Everything that must restart the scroll loop. A new text, a new width, a new plan or the
/// scene leaving `.active` all change the key, and the loop starts again from the beginning.
struct MarqueeRun: Hashable {
    let text: String
    let plan: MarqueePlan
    let containerWidth: Double
    let active: Bool
}

/// What a test (or a caller that needs to know) can observe: the plan and the measured width.
struct MarqueeMeasure: Equatable {
    let plan: MarqueePlan
    let container: Double
}

struct MarqueeText: View {
    let text: String
    var font: Font = .body
    var color: Color = Theme.fg
    var alignment: TextAlignment = .center
    var identifier: String? = nil
    /// Reports the plan and the measured width whenever either changes. A test seam: nil in the app.
    var onMeasure: ((MarqueePlan, Double) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        MarqueeBody(text: text, font: font, color: color, alignment: alignment,
                    identifier: identifier, reduceMotion: reduceMotion,
                    active: scenePhase == .active, onMeasure: onMeasure)
            // A new text is a new view: the offset and the measurements of the old text cannot
            // carry over, so the previous song's words are never drawn again.
            .id(text)
    }
}

private struct MarqueeContainerKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct MarqueeNaturalKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct MarqueeBody: View {
    let text: String
    let font: Font
    let color: Color
    let alignment: TextAlignment
    let identifier: String?
    let reduceMotion: Bool
    let active: Bool
    let onMeasure: ((MarqueePlan, Double) -> Void)?

    /// The width the text was given (`container`) and the width it wants on one line (`natural`).
    @State private var container: Double = 0
    @State private var natural: Double = 0
    @State private var offset: CGFloat = 0

    private var rightToLeft: Bool { MarqueePlan.isRightToLeft(text) }

    private var plan: MarqueePlan {
        MarqueePlan.make(textWidth: natural, containerWidth: container,
                         reduceMotion: reduceMotion, rightToLeft: rightToLeft)
    }

    var body: some View {
        content
            // The container is the width this view was PROPOSED (or its text's width, if that is less), measured on the
            // framed content in every branch. A plan that changed the measured width would flip back and forth.
            .background(GeometryReader { proxy in
                Color.clear.preference(key: MarqueeContainerKey.self, value: proxy.size.width)
            })
            .background(alignment: .leading) { measuringCopy }
            .onPreferenceChange(MarqueeContainerKey.self) { container = Double($0) }
            .onPreferenceChange(MarqueeNaturalKey.self) { natural = Double($0) }
            .onChange(of: MarqueeMeasure(plan: plan, container: container), initial: true) { _, m in
                onMeasure?(m.plan, m.container)
            }
            .task(id: MarqueeRun(text: text, plan: plan, containerWidth: container, active: active)) {
                await Self.runScrollLoop(plan: plan, active: active) { value, glide in
                    if let glide {
                        withAnimation(.linear(duration: glide)) { offset = value }
                    } else {
                        setOffset(value)
                    }
                }
            }
    }

    /// The widest this view asks for: its text on one line. A short title takes only its own width, so what follows it in a
    /// row (the explicit badge) stays beside it.
    private var widest: CGFloat { natural > 0 ? CGFloat(natural) : .infinity }

    /// Both branches use the same frame: the proposed width, but no wider than the text (`minWidth: 0` matters: without it a
    /// frame takes the width of a wider child, so the container would grow and the plan would flip).
    @ViewBuilder private var content: some View {
        switch plan {
        case .still, .wrap:
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .multilineTextAlignment(alignment)
                .lineLimit(plan == .wrap ? 2 : 1)
                .marqueeIdentifier(identifier)
                .frame(minWidth: 0, maxWidth: widest, alignment: frameAlignment)
        case .scroll:
            HStack(spacing: CGFloat(MarqueePlan.gap)) {
                scrollCopy(primary: true)
                scrollCopy(primary: false)
            }
            .offset(x: offset)
            .frame(minWidth: 0, maxWidth: widest, alignment: rightToLeft ? .trailing : .leading)
            .clipped()
            // Only the edge the text is hidden behind fades. At rest at the start, the start edge
            // stays solid: the text's first letters are never faded.
            .mask(edgeFade(leading: rightToLeft || offset != 0, trailing: !rightToLeft || offset != 0))
        }
    }

    private var frameAlignment: Alignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    /// One copy of the text at its natural width. Only the first copy is read by VoiceOver (it
    /// carries the full text as its label); the second is a duplicate and is hidden from it.
    private func scrollCopy(primary: Bool) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
            .marqueeIdentifier(primary ? identifier : nil)
            .accessibilityLabel(text)
            .accessibilityHidden(!primary)
    }

    /// Always laid out at its natural width, never shown, and never allowed to change the size
    /// of the row. It reports how wide the text wants to be, which is how an overflow is seen.
    private var measuringCopy: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .fixedSize()
            .background(GeometryReader { proxy in
                Color.clear.preference(key: MarqueeNaturalKey.self, value: proxy.size.width)
            })
            .hidden()
            .accessibilityHidden(true)
    }

    private func edgeFade(leading: Bool, trailing: Bool) -> some View {
        LinearGradient(stops: [
            .init(color: leading ? .clear : .black, location: 0),
            .init(color: .black, location: leading ? 0.06 : 0),
            .init(color: .black, location: trailing ? 0.94 : 1),
            .init(color: trailing ? .clear : .black, location: 1),
        ], startPoint: .leading, endPoint: .trailing)
    }

    /// The scroll loop: rest, glide one copy's worth (the second copy then sits exactly where the
    /// first started), snap back to the start, and repeat. It does nothing unless the scene is
    /// active and the plan scrolls, and it stops as soon as the task is cancelled (the row left the
    /// screen, or the key changed because the scene left `.active`). `apply` receives the offset and
    /// the glide duration (nil = snap without animation).
    @MainActor
    static func runScrollLoop(plan: MarqueePlan, active: Bool,
                              leadPause: Double = MarqueePlan.leadPause,
                              apply: (_ offset: CGFloat, _ glideSeconds: Double?) -> Void) async {
        guard active, case let .scroll(travel, duration, rtl) = plan else {
            apply(0, nil)
            return
        }
        let target = CGFloat(rtl ? travel : -travel)
        while !Task.isCancelled {
            apply(0, nil)
            try? await Task.sleep(for: .seconds(leadPause))
            guard !Task.isCancelled else { return }
            apply(target, duration)
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
        }
    }

    private func setOffset(_ value: CGFloat) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { offset = value }
    }
}

private extension View {
    @ViewBuilder func marqueeIdentifier(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}
