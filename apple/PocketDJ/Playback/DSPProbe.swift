import Foundation

/// REMOTE OBSERVABILITY for the audio chain (Now Playing DSP + the Mix tab decks).
///
/// Why: a track sometimes sounds muffled / muted in Mix (or Mix Mode) yet plays clean solo, and the
/// UI shows nothing wrong. The UI shows the *intended* state; this reads back what the audio units are
/// actually *doing* (filter cutoff, reverb wet, leveling trim, volumes, stem gains, EQ) and records it
/// to the remote DiagLog (`dsp` / `dsp-anomaly` lines), so a bad state can be read off a log after the
/// fact. It only LOGS — it never changes audio state.
///
/// The pure part (this file) is unit-tested: `summary` formats a readback compactly, `anomalies` compares
/// it with what the controller *expects* and names every disagreement.
struct DSPReadback: Equatable {
    /// One effect as its audio unit reports it. `audible` = not bypassed AND doing something.
    struct Effect: Equatable {
        var audible: Bool
        /// filter: cutoff Hz · reverb/flanger: wet % · compressor: 0.
        var param: Double
    }
    var label: String                      // "np" | "mixA" | "mixB"
    var songId: String?
    var effects: [String: Effect] = [:]    // "filter" "reverb" "flanger" "compressor"
    /// Leveling / boost trim node, dB.
    var trimDb: Double?
    /// The pre-effects volume node (0…1+), and the post-chain main gain if the engine has one.
    var inputVolume: Double?
    var mainGain: Double?
    var rate: Double?
    var pitchCents: Double?
    /// 3-band EQ gains in dB (Mix tab decks): low, mid, high.
    var eqDb: [Double]?
    /// Per-stem node volumes (vocals, drums, bass, other) when stems exist.
    var stemVolumes: [String: Double] = [:]
}

/// What the controller believes the chain should be doing right now.
struct DSPExpectation: Equatable {
    var effectOn: [String: Bool] = [:]
    var trimDb: Double?
    var inputVolume: Double?
    var rate: Double?
    var pitchCents: Double?
    var eqDb: [Double]?
    var stemVolumes: [String: Double] = [:]
    /// A DJ transition / FX ramp / leveling ramp is in flight: values legitimately differ.
    var transitionActive = false
}

enum DSPProbe {
    private static func f(_ v: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", v) }

    /// `fx=filter@842Hz,reverb@60 trim=-2.3 vol=1.00 rate=1.000 pitch=0 eq=0/0/0 stems=1/1/1/1` — only what's
    /// non-neutral is spelled out, so a healthy chain reads as a short line.
    static func summary(_ r: DSPReadback) -> String {
        var parts: [String] = []
        let on = r.effects.filter { $0.value.audible }.keys.sorted().map { k -> String in
            let p = r.effects[k]!.param
            return k == "compressor" ? k : (k == "filter" ? "\(k)@\(Int(p))Hz" : "\(k)@\(Int(p))")
        }
        parts.append("fx=" + (on.isEmpty ? "none" : on.joined(separator: ",")))
        if let t = r.trimDb { parts.append("trim=\(f(t, 1))") }
        if let v = r.inputVolume { parts.append("vol=\(f(v))") }
        if let g = r.mainGain { parts.append("main=\(f(g))") }
        if let x = r.rate { parts.append("rate=\(f(x, 3))") }
        if let p = r.pitchCents, abs(p) > 0.5 { parts.append("pitch=\(Int(p))") }
        if let e = r.eqDb { parts.append("eq=" + e.map { f($0, 1) }.joined(separator: "/")) }
        if !r.stemVolumes.isEmpty {
            parts.append("stems=" + ["vocals", "drums", "bass", "other"].map { f(r.stemVolumes[$0] ?? 1, 1) }.joined(separator: "/"))
        }
        return parts.joined(separator: " ")
    }

    /// Every way the readback disagrees with the expectation. Empty = healthy. Ignored while a
    /// transition / ramp is in flight (`transitionActive`) because values legitimately move then.
    static func anomalies(_ r: DSPReadback, expected e: DSPExpectation) -> [String] {
        var out: [String] = []
        if !e.transitionActive {
            for (name, fx) in r.effects.sorted(by: { $0.key < $1.key }) {
                let wanted = e.effectOn[name] ?? false
                if fx.audible && !wanted { out.append("fx-leak:\(name)@\(Int(fx.param))") }
                if !fx.audible && wanted { out.append("fx-missing:\(name)") }
            }
            if let a = r.trimDb, let w = e.trimDb, abs(a - w) > 0.5 { out.append("trim-drift:act=\(f(a, 1)) want=\(f(w, 1))") }
            if let a = r.inputVolume, let w = e.inputVolume, abs(a - w) > 0.02 { out.append("volume-drift:act=\(f(a)) want=\(f(w))") }
            if let a = r.rate, let w = e.rate, abs(a - w) > 0.002 { out.append("rate-drift:act=\(f(a, 3)) want=\(f(w, 3))") }
            if let a = r.pitchCents, let w = e.pitchCents, abs(a - w) > 2 { out.append("pitch-drift:act=\(Int(a)) want=\(Int(w))") }
            if let a = r.eqDb, let w = e.eqDb, a.count == w.count {
                for (i, (x, y)) in zip(a, w).enumerated() where abs(x - y) > 0.2 { out.append("eq-drift:band\(i) act=\(f(x, 1)) want=\(f(y, 1))") }
            }
            for (name, w) in e.stemVolumes.sorted(by: { $0.key < $1.key }) {
                if let a = r.stemVolumes[name], abs(a - w) > 0.02 { out.append("stem-drift:\(name) act=\(f(a)) want=\(f(w))") }
            }
        }
        return out
    }
}

/// Throttle for the periodic probe: log a state line on change or every `heartbeat` seconds, and an
/// anomaly line when the SET of anomalies changes (on appearance, and once when it clears).
struct DSPProbeThrottle {
    var lastSummary = ""
    var lastAnomalies: Set<String> = []
    var lastLogAt: Date = .distantPast
    var heartbeat: TimeInterval = 60

    enum Verdict: Equatable { case state, anomaly(cleared: Bool) }

    /// `event` = an explicit moment (engage, transition boundary, disengage…): always log the state.
    mutating func decide(summary: String, anomalies: [String], event: Bool, now: Date = Date()) -> [Verdict] {
        var v: [Verdict] = []
        let set = Set(anomalies)
        if set != lastAnomalies { v.append(.anomaly(cleared: set.isEmpty)) }
        if event || summary != lastSummary || now.timeIntervalSince(lastLogAt) >= heartbeat { v.append(.state) }
        lastAnomalies = set
        if v.contains(.state) { lastSummary = summary; lastLogAt = now }
        return v
    }
}
