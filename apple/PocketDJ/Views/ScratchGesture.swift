#if !os(tvOS)
import SwiftUI

/// SCRATCH FX gesture (docs/design/scratch-fx.md): drag the Now Playing platter or a Mix deck's
/// waveform to scratch. Position-coupled vinyl — the finger's displacement is the audio's
/// displacement (`ScratchModel` maps it; the engine chases it).
///
///  • `.platter`: the angle swept about the disc centre (clockwise = forward). One revolution is
///    `secondsPerRev` — the same constant as the visual spin, so the grooves stay under the finger.
///  • `.waveform`: horizontal only, 120 pt = 1 s (right = forward).
///
/// With `enabled == false` the gesture is masked out (`including: .subviews`): the view behaves
/// exactly as without this modifier. `DragGesture(minimumDistance: 6)` leaves tap, long-press and
/// the context menu to their owners. `onBegin` returns false when the row/deck can't be scratched
/// (the gesture then stays inert for that touch).
struct ScratchGestureModifier: ViewModifier {
    enum Mapping {
        /// `centerFraction` is the disc centre as a fraction of the view's size.
        case platter(centerFraction: CGPoint, secondsPerRev: Double)
        case waveform
    }

    var enabled: Bool
    var mapping: Mapping
    var onBegin: () -> Bool
    var onDelta: (Double) -> Void
    var onEnd: () -> Void

    @State private var size: CGSize = .zero
    @State private var accepted = false
    @State private var began = false
    @State private var accumulated = 0.0
    @State private var lastPoint: CGPoint?
    @GestureState private var touching = false

    func body(content: Content) -> some View {
        attach(content.onGeometryChange(for: CGSize.self, of: { $0.size }, action: { size = $0 }))
            .onChange(of: touching) { _, now in if !now { finish() } }   // a cancelled drag never calls onEnded
    }

    /// The waveform sits in scrolling decks: its drag runs SIMULTANEOUSLY with the enclosing scroll view's pan, and only a
    /// horizontal-dominant drag begins a scratch (see `onChanged`) — a vertical scroll that starts on a waveform neither parks
    /// the deck nor is blocked. The platter owns its touch outright.
    @ViewBuilder private func attach(_ content: some View) -> some View {
        if case .waveform = mapping {
            content.simultaneousGesture(drag, including: enabled ? .all : .subviews)
        } else {
            content.gesture(drag, including: enabled ? .all : .subviews)
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .local)
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                if !began {
                    began = true
                    if case .waveform = mapping, abs(value.translation.width) <= abs(value.translation.height) {
                        accepted = false         // vertical-dominant: a scroll, not a scratch (the deck is left alone)
                        return
                    }
                    accepted = onBegin()
                    accumulated = 0
                    lastPoint = value.startLocation
                }
                guard accepted else { return }
                switch mapping {
                case .waveform:
                    accumulated = ScratchModel.waveformDelta(dx: Double(value.translation.width))
                case .platter(let frac, let secondsPerRev):
                    let center = CGPoint(x: size.width * frac.x, y: size.height * frac.y)
                    if let last = lastPoint {
                        accumulated += ScratchModel.platterDelta(from: last, to: value.location,
                                                                 center: center, secondsPerRev: secondsPerRev)
                    }
                    lastPoint = value.location
                }
                onDelta(accumulated)
            }
            .onEnded { _ in finish() }
    }

    private func finish() {
        guard began else { return }
        let was = accepted
        began = false; accepted = false; lastPoint = nil; accumulated = 0
        if was { onEnd() }
    }
}

extension View {
    /// Attach the scratch gesture (see `ScratchGestureModifier`).
    func scratchGesture(enabled: Bool, mapping: ScratchGestureModifier.Mapping,
                        onBegin: @escaping () -> Bool, onDelta: @escaping (Double) -> Void,
                        onEnd: @escaping () -> Void) -> some View {
        modifier(ScratchGestureModifier(enabled: enabled, mapping: mapping,
                                        onBegin: onBegin, onDelta: onDelta, onEnd: onEnd))
    }
}
#endif
