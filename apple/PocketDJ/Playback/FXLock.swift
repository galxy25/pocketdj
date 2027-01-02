import Foundation


/// FX LOCK — "keep my effects across tracks" for a Now Playing playback SESSION (the sibling of
/// `StemLock`; np-mix-mode §10).
///
/// Off (the default): the Now Playing mini-mix controls reset on every track change, exactly as
/// before (`NowPlayingDSP` controls are ephemeral; Levi's Q9). On: the EFFECTS state of the track
/// that is playing — every effect the panel's Effects group offers (comp / reverb / flanger /
/// filter), each one's on/off and its strength (the knob that drives its wet/dry and parameters),
/// plus the 3-band Low / Mid / High EQ — CARRIES to every following track. Tempo, pitch and gain do NOT carry: they still reset per
/// track. The carry is captured from USER effect actions only (`NowPlayingDSP.onUserEffectChange`).
///
/// Effects need the DSP to own the audio. With the lock carrying at least one effect that is ON,
/// a track that CAN be mixed (a local file, a Mix Mode growing file) engages the DSP at its start
/// — the same engage-at-start the Stem Lock does — and the carried effects RAMP IN
/// (`NowPlayingDSP.fxRampSeconds`) so a boundary never pops. A track that starts outside the DSP (an
/// Apple Music or cloud stream) plays dry under a "waiting" indicator while its local copy is fetched
/// first, then moves to that copy by itself at the playhead (`SetlistPlayer.beginLockWait`). A track
/// with no local copy to fetch stays dry, and the lock carries on to the next one. While a
/// Mix-tab session is live the lock is DORMANT (one DSP surface at a time), like the Stem Lock.
///
/// SESSION scope, exactly like the Stem Lock: persisted in the durable session snapshot
/// (`PlaybackSessionStore.Snapshot.fxLock`), restored with it, cleared by a new session (a fresh
/// `SetlistPlayer.play`) and by `stop()`.
enum FXLock {
    /// One `fxlock` line: the remote DiagLog stream (song ids only, never titles) + the Now
    /// Playing trace (os_log `nowplaying`, Settings ▸ Debug capture).
    @MainActor
    static func log(_ message: String) {
        DiagLog.shared.log("fxlock", message)
        NPLog.trace("fxlock \(message)")
    }

    /// What the Now Playing surfaces show for the lock on the CURRENT track.
    enum Indicator: Equatable {
        /// The lock is off.
        case off
        /// Locked, carrying no effect that is on (or nothing playing yet): nothing to apply.
        case idle
        /// Locked with effects, and the DSP owns this track: the carried effects are on air.
        case applied
        /// Locked with effects, but THIS track plays outside the DSP (Apple Music / a plain
        /// stream / a live capture): dry for now — applied once the DSP takes it over.
        case waiting
        /// Locked with effects while a Mix-tab session is live: dormant (one DSP surface).
        case dormant
    }
}

/// The persisted FX Lock state of a session (the carried effects ride with it).
struct FXLockState: Codable, Equatable {
    /// One carried effect.
    struct Setting: Codable, Equatable {
        var on: Bool
        /// 0…1 — the panel's strength knob (`NowPlayingDSP.setEffectStrength`).
        var strength: Double
        /// `EffectVariant.rawValue` of a type other than the family's default (HP, Glue, Plate…).
        /// A String, so a type a newer build added survives a round trip.
        var variant: String? = nil
    }

    var enabled = false
    /// `MixEngine.Effect.rawValue` → its carried setting. Only effects moved off neutral (on, or a
    /// strength the listener set) are listed; an absent effect is off at the default strength.
    /// Unknown keys (an effect a newer build added) are kept on disk and ignored on apply.
    var effects: [String: Setting] = [:]
    /// The carried EQ: band name (`low` / `mid` / `high`) → dB. Only bands off 0 are listed, and
    /// nil means flat (older saves). Unknown band names are ignored on apply.
    var eq: [String: Double]? = nil

    init(enabled: Bool = false, effects: [String: Setting] = [:], eq: [String: Double]? = nil) {
        self.enabled = enabled
        self.effects = effects
        self.eq = eq
    }

    /// Lock on AND at least one carried effect ON or EQ band off 0: the only state that changes playback (it
    /// engages the DSP at a mixable track's start) or downloads (the next tracks' songs).
    var wantsFX: Bool { enabled && (effects.values.contains { $0.on } || carriesEQ) }
    private var carriesEQ: Bool { eq?.values.contains { $0 != 0 } ?? false }

    /// One-line summary for DiagLog (`fx=reverb:0.70,filter:0.30 eq=low:+3.0` — on effects and
    /// EQ bands off 0 only, sorted).
    var logSummary: String {
        let on = effects.filter { $0.value.on }.keys.sorted()
        let fx = on.isEmpty ? "fx=none"
            : "fx=" + on.map { "\($0):\(String(format: "%.2f", effects[$0]?.strength ?? 0.5))" }.joined(separator: ",")
        guard carriesEQ, let eq else { return fx }
        let bands = eq.filter { $0.value != 0 }.keys.sorted()
        return fx + " eq=" + bands.map { "\($0):\(String(format: "%+.1f", eq[$0] ?? 0))" }.joined(separator: ",")
    }

    // Forward-tolerant decoding: a missing key decodes as its default (no schema bump ever).
    private enum CodingKeys: String, CodingKey { case enabled, effects, eq }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        effects = try c.decodeIfPresent([String: Setting].self, forKey: .effects) ?? [:]
        eq = try c.decodeIfPresent([String: Double].self, forKey: .eq)
    }
}
