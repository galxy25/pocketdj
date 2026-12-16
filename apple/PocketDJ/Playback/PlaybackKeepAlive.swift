import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

/// SILENT KEEP-ALIVE — never let a set that should be playing fall into the silent-suspended state.
///
/// Field 2026-12-16 01:48 (ios-3712BFDE, build 1797152535, phone locked, Bluetooth speaker, at the
/// edge of Wi-Fi): a stem-locked song ended in the Now Playing DSP, its AVAudioEngine stopped, and
/// the next rows could not start (MusicKit refused every play; each rip fallback needed a live
/// capture). Nothing rendered audio, so the app ran only on its UIKit background-task runway — and
/// iOS ends that ~30 s after audio stops (`runway EXPIRED` at 01:49:12, exactly 30 s after the
/// song's end). The app was suspended mid-resolve, then killed: silence, and a cold relaunch.
///
/// A backgrounded audio app stays alive while it RENDERS. So while a hold is open (a track start
/// in flight, a Bluetooth/CarPlay drop being held for reconnect, the watchdog seeing a silent set
/// that should play) and the app is in the background, this renders digital silence through the
/// app's session (activated MIXABLE: legal from the background, interrupts no one, and nothing is
/// audible from the phone speaker). Every hold has a cap, so a stuck state can't hold the session
/// forever.
@MainActor
final class PlaybackKeepAlive {
    enum Reason: String, CaseIterable { case start, routeHold, watchdog }

    /// The thing that renders silence (seam: tests count starts/stops).
    @MainActor
    protocol Renderer: AnyObject {
        /// Start rendering silence. False when it could not start.
        func start() -> Bool
        func stop()
        var isRendering: Bool { get }
    }

    /// Longest a hold keeps the app alive (seconds).
    static var maxHoldSeconds: [Reason: Double] = [.start: 10 * 60, .routeHold: 30 * 60, .watchdog: 10 * 60]

    private let renderer: Renderer
    /// Is the app in the background (the only time silence is needed)?
    var isBackground: () -> Bool
    /// Bring the session up so the renderer may play from the background (production:
    /// `PlayerEngine.prearmHandoffSession` — mixable).
    var prepareSession: (String) -> Void
    var log: (String) -> Void = { DiagLog.shared.log("keepalive", $0) }
    var now: () -> Date = Date.init

    private(set) var holds: [Reason: Date] = [:]
    private var renderingSince: Date?

    init(renderer: Renderer, isBackground: @escaping () -> Bool, prepareSession: @escaping (String) -> Void = { _ in }) {
        self.renderer = renderer
        self.isBackground = isBackground
        self.prepareSession = prepareSession
    }

    var isHeld: Bool { !holds.isEmpty }
    var isRendering: Bool { renderer.isRendering }

    func hold(_ reason: Reason) {
        if holds[reason] == nil { holds[reason] = now() }
        reevaluate()
    }

    func release(_ reason: Reason, why: String = "done") {
        guard holds.removeValue(forKey: reason) != nil else { return }
        reevaluate(why: "\(reason.rawValue):\(why)")
    }

    func releaseAll(why: String) {
        guard !holds.isEmpty else { return }
        holds.removeAll()
        reevaluate(why: why)
    }

    /// Expire capped holds, then start/stop the renderer to match (holds open AND background).
    func reevaluate(why: String = "") {
        let t = now()
        for (r, since) in holds where t.timeIntervalSince(since) >= (Self.maxHoldSeconds[r] ?? 600) {
            holds.removeValue(forKey: r)
            log("cap reason=\(r.rawValue) held=\(Int(t.timeIntervalSince(since)))s")
        }
        let want = !holds.isEmpty && isBackground()
        if want, !renderer.isRendering {
            let reasons = holds.keys.map(\.rawValue).sorted().joined(separator: ",")
            prepareSession("keepalive \(reasons)")
            let ok = renderer.start()
            if ok { renderingSince = t }
            log("begin reasons=\(reasons) result=\(ok ? "ok" : "err")")
        } else if !want, renderer.isRendering {
            renderer.stop()
            let held = renderingSince.map { Int(t.timeIntervalSince($0)) } ?? 0
            renderingSince = nil
            log("end held=\(held)s why=\(why.isEmpty ? (holds.isEmpty ? "released" : "foreground") : why)")
        }
    }
}

/// Production renderer: an `AVAudioPlayer` looping one second of digital silence.
@MainActor
final class SilentAudioRenderer: PlaybackKeepAlive.Renderer {
    private var player: AVAudioPlayer?

    var isRendering: Bool { player?.isPlaying ?? false }

    func start() -> Bool {
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silentWAV(), fileTypeHint: AVFileType.wav.rawValue)
            player?.numberOfLoops = -1
        }
        guard let player else { return false }
        return player.play()
    }

    func stop() { player?.stop() }

    /// One second of 16-bit mono 8 kHz PCM silence, as a WAV file.
    nonisolated static func silentWAV(sampleRate: Int = 8000, seconds: Int = 1) -> Data {
        let dataBytes = sampleRate * seconds * 2
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.append(Data(count: dataBytes))
        return d
    }
}

extension PlaybackKeepAlive {
    /// The app's real background state (false on macOS: it is never suspended for silence).
    static var appIsInBackground: Bool {
        #if canImport(UIKit) && !os(macOS)
        return UIApplication.shared.applicationState == .background
        #else
        return false
        #endif
    }
}

/// Incident hook — the remote-diag branch (feat/remote-diag-requests) builds the real reporter.
/// Until it lands this logs `[incident]` and forwards to `sink` (which that branch can wire).
@MainActor
enum IncidentReporter {
    static var sink: ((String, [String: String]) -> Void)?
    static func report(type: String, context: [String: String]) {
        let ctx = context.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        DiagLog.shared.log("incident", "type=\(type) \(ctx)")
        sink?(type, context)
    }
}
