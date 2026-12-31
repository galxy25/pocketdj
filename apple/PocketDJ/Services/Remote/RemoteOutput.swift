#if os(iOS) || os(macOS)
import Foundation
#if os(iOS)
import AVFoundation
#endif

/// What the device is playing through and how loud, for `remote status`. READ ONLY: iOS has no
/// call that sets the system volume. A phone wired to a mixer comes back at another volume when
/// its adapter loses power (2026-12-31: 100% → about 60%, mid-show), and only this shows it.
struct RemoteOutput: Equatable, Sendable {
    var volumePercent: Int
    /// The KIND of output ("Headphones", "AirPlay"): port names carry personal names.
    var output: String

    init(volume: Float, ports: [String]) {
        let v = volume.isFinite ? min(max(Double(volume), 0), 1) : 0
        volumePercent = Int((v * 100).rounded())
        output = ports.isEmpty ? "none" : ports.map(Self.name).joined(separator: " + ")
    }

    static func name(_ port: String) -> String {
        switch port {
        case "Speaker", "Headphones", "AirPlay", "HDMI": return port
        case "Receiver": return "Earpiece"
        case "LineOut": return "Line out"
        case "USBAudio": return "USB audio"
        case "BluetoothA2DPOutput", "BluetoothLE", "BluetoothHFP": return "Bluetooth"
        case "CarAudio": return "Car"
        default: return "Other"
        }
    }

    func add(to status: inout [String: CLIJSONValue]) {
        status["volume"] = .int(volumePercent)
        status["output"] = .string(output)
    }

    /// nil on a Mac: its volume belongs to whichever app and output the Mac is using.
    @MainActor static func current() -> RemoteOutput? {
        #if os(iOS)
        let s = AVAudioSession.sharedInstance()
        return RemoteOutput(volume: s.outputVolume, ports: s.currentRoute.outputs.map(\.portType.rawValue))
        #else
        return nil
        #endif
    }
}

#if os(iOS)
/// Writes each change of volume or output to the device log, a moment after it settles.
@MainActor
final class RemoteOutputLog {
    static let shared = RemoteOutputLog()
    private var observation: NSKeyValueObservation?
    private var routeObserver: NSObjectProtocol?
    private var pending: Task<Void, Never>?
    private var last: RemoteOutput?

    func start() {
        guard observation == nil else { return }
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume) { _, _ in
            Task { @MainActor in RemoteOutputLog.shared.changed() }
        }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in RemoteOutputLog.shared.changed() }
        }
        changed()
    }

    private func changed() {
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, let now = RemoteOutput.current(), now != self.last else { return }
            let from = self.last.map { "\($0.volumePercent)% \($0.output) → " } ?? ""
            DiagLog.shared.log("output", "volume \(from)\(now.volumePercent)% \(now.output)")
            self.last = now
        }
    }
}
#endif
#endif
