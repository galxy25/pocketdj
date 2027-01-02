import Foundation
#if os(iOS)
import AVFAudio
#endif

/// Tells the listener turning the system volume from everything else that moves it: a new output
/// (AirPods, car, speaker), the car's own knob, and mute. Pure.
struct VolumeGate: Sendable {
    /// After a route change the reported level is the new output's own, not a turn.
    static let settleMs = 2_000.0
    private var level: Double?
    private var route: String?
    private(set) var routeChangedAtMs = -Double.infinity

    mutating func routeChanged(nowMs: Double, volume: Double, route: String) {
        routeChangedAtMs = nowMs
        seed(volume: volume, route: route)
    }

    /// The level starts here (nothing is reported).
    mutating func seed(volume: Double, route: String) {
        self.route = route
        level = volume > 0 ? volume : nil
    }

    /// The turn this reading is, or nil.
    mutating func observe(volume: Double, route: String, isCar: Bool, nowMs: Double) -> Double? {
        if route != self.route {
            if self.route != nil { routeChangedAtMs = nowMs }
            seed(volume: volume, route: route)
            return nil
        }
        // Mute is not a turn, and neither is coming back from it: keep the level from before.
        guard volume > 0 else { return nil }
        let last = level
        level = volume
        guard !isCar, nowMs - routeChangedAtMs >= Self.settleMs, let last, abs(volume - last) > 0.001 else { return nil }
        return volume - last
    }
}

#if os(iOS)
/// Watches the system volume on iPhone and iPad (§1.2). It reads levels only and changes nothing.
@MainActor
final class VolumeWatch {
    private var gate = VolumeGate()
    private var observation: NSKeyValueObservation?
    private var routeObserver: NSObjectProtocol?
    private let onTurn: (Double) -> Void

    init(onTurn: @escaping (Double) -> Void) {
        self.onTurn = onTurn
        let session = AVAudioSession.sharedInstance()
        gate.seed(volume: Double(session.outputVolume), route: Self.route(session).key)
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeChanged() }
        }
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.read() }
        }
    }

    private static func nowMs() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    private static func route(_ session: AVAudioSession) -> (key: String, isCar: Bool) {
        let outputs = session.currentRoute.outputs
        return (outputs.map(\.uid).joined(separator: "+"), outputs.contains { $0.portType == .carAudio })
    }

    private func routeChanged() {
        let session = AVAudioSession.sharedInstance()
        gate.routeChanged(nowMs: Self.nowMs(), volume: Double(session.outputVolume), route: Self.route(session).key)
    }

    private func read() {
        let session = AVAudioSession.sharedInstance()
        let r = Self.route(session)
        let at = Self.nowMs()
        guard let delta = gate.observe(volume: Double(session.outputVolume), route: r.key, isCar: r.isCar, nowMs: at)
        else { return }
        // The level can arrive just before the route notification: wait, and drop it if one lands.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.gate.routeChangedAtMs < at else { return }
            self.onTurn(delta)
        }
    }
}
#endif
