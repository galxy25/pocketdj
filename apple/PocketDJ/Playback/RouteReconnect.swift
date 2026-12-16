import Foundation

/// One audio output port, as the route-change notification describes it (a value type so the
/// policy is testable without AVAudioSession).
struct AudioRoutePort: Equatable {
    var uid: String
    var name: String
    /// `AVAudioSession.Port.rawValue` ("BluetoothA2DPOutput", "CarPlay", "Speaker", …).
    var type: String

    /// A Bluetooth speaker / headset or CarPlay — the outputs whose loss is a walk out of range
    /// (or out of the car), and whose return should pick the set back up.
    var isReconnectable: Bool { Self.reconnectableTypes.contains(type) }
    static let reconnectableTypes: Set<String> = ["BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP", "CarPlay"]
}

/// "RESUME WHEN SPEAKER RECONNECTS" (Levi, 2026-12-15: "even better if I walk back into the
/// room"). A Bluetooth / CarPlay output that drops while the set is playing pauses it (never out
/// of the phone speaker — the platform convention, and `PlayerEngine.handleRouteLoss`). This
/// remembers that drop; when the SAME output comes back within `windowSeconds`, and the listener
/// did not pause / play / skip in between, the set resumes at the same song and position.
/// Pure — the sequencer feeds it route changes and listener transports.
struct RouteReconnectPolicy: Equatable {
    static var windowSeconds: Double = 30 * 60

    struct Drop: Equatable {
        var port: AudioRoutePort
        var at: Date
        var songId: String?
        var positionMs: Int
    }

    private(set) var pending: Drop?

    /// The output(s) went away. Recorded only when the set was playing (or starting) and a
    /// reconnectable output was among the lost ones. Returns the recorded drop.
    @discardableResult
    mutating func noteRouteLost(previousOutputs: [AudioRoutePort], wasPlaying: Bool,
                                songId: String?, positionMs: Int, at: Date) -> Drop? {
        guard wasPlaying, let port = previousOutputs.first(where: \.isReconnectable) else { return nil }
        let d = Drop(port: port, at: at, songId: songId, positionMs: positionMs)
        pending = d
        return d
    }

    /// The listener acted (⏸ / ▶ / skip / stop) after the drop: it is theirs now — never auto-resume.
    mutating func noteListenerAction() { pending = nil }

    enum Verdict: Equatable {
        case none
        /// The dropped output is back in time: resume this drop.
        case resume(Drop)
        /// It came back too late (or the setting is off): forget it.
        case expired(Drop)
    }

    /// A route change (or a periodic check): is the dropped output back? Consumes the drop on a
    /// verdict other than `.none`.
    mutating func evaluate(currentOutputs: [AudioRoutePort], now: Date, enabled: Bool) -> Verdict {
        guard let d = pending else { return .none }
        let age = now.timeIntervalSince(d.at)
        if !enabled || age > Self.windowSeconds {
            pending = nil
            return .expired(d)
        }
        guard currentOutputs.contains(where: { $0.uid == d.port.uid }) else { return .none }
        pending = nil
        return .resume(d)
    }

    /// Past the window with the output still gone: drop it (the keep-alive hold ends with it).
    mutating func expireIfStale(now: Date) -> Drop? {
        guard let d = pending, now.timeIntervalSince(d.at) > Self.windowSeconds else { return nil }
        pending = nil
        return d
    }
}
