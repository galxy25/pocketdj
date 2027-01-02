import Foundation

// SHADOW DJ, STAGE A: recording what the listener does in Now Playing.
// Design: docs/design/shadow-dj.md sections 3.1 to 3.3. Nothing here touches audio. The accumulator
// is pure: it takes song positions and settings as inputs and reads wall time only through an
// injected clock, so every rule below is testable without AVFoundation. The file lives in
// State/PerformanceStore.swift.

/// Schema version of `pocketdj-performance.json`. Decoding is forward-tolerant, so a bump is only
/// needed for a change an older build could not read around.
let performanceSchemaVersion = 1

// MARK: - Settings (what the listener had set, never DJ overlays)

struct PerformanceEffectSetting: Codable, Hashable, Sendable {
    var on: Bool
    var strength: Double
    /// `EffectVariant.rawValue` when not the family's default (nil in older logs = the default).
    var variant: String? = nil
}

/// The listener's own settings over a stretch of song time. Values are what the listener set:
/// DJ glides and textures are NOT in here (they are `HeardSpan.automated`, and never learned).
/// Defaults are neutral, so an untouched stretch records the same shape as a touched one.
struct PerformanceSettings: Codable, Hashable, Sendable {
    var rate: Double = 1.0
    var pitch: Double = 0.0
    var volume: Double = 1.0
    /// Only effects that are on, or whose strength the listener set away from the default.
    var effects: [String: PerformanceEffectSetting] = [:]
    var stemMode: Bool = false
    /// Sorted, so equal sets compare equal.
    var mutedStems: [String] = []
    /// Only stems whose volume is not 1.
    var stemVolumes: [String: Double] = [:]
    /// EQ band (`low` / `mid` / `high`) → dB; only bands off 0.
    var eq: [String: Double] = [:]

    static let neutral = PerformanceSettings()

    init(rate: Double = 1.0, pitch: Double = 0.0, volume: Double = 1.0,
         effects: [String: PerformanceEffectSetting] = [:], stemMode: Bool = false,
         mutedStems: [String] = [], stemVolumes: [String: Double] = [:], eq: [String: Double] = [:]) {
        self.rate = rate
        self.pitch = pitch
        self.volume = volume
        self.effects = effects
        self.stemMode = stemMode
        self.mutedStems = mutedStems.sorted()
        self.stemVolumes = stemVolumes
        self.eq = eq
    }

    /// Forward-tolerant: a missing key takes its neutral default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        rate = try c.decodeIfPresent(Double.self, forKey: .rate) ?? 1.0
        pitch = try c.decodeIfPresent(Double.self, forKey: .pitch) ?? 0.0
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        effects = try c.decodeIfPresent([String: PerformanceEffectSetting].self, forKey: .effects) ?? [:]
        stemMode = try c.decodeIfPresent(Bool.self, forKey: .stemMode) ?? false
        mutedStems = (try c.decodeIfPresent([String].self, forKey: .mutedStems) ?? []).sorted()
        stemVolumes = try c.decodeIfPresent([String: Double].self, forKey: .stemVolumes) ?? [:]
        eq = try c.decodeIfPresent([String: Double].self, forKey: .eq) ?? [:]
    }
    private enum Keys: String, CodingKey { case rate, pitch, volume, effects, stemMode, mutedStems, stemVolumes, eq }
}

/// One stretch of SONG time (milliseconds from the song's 0:00) during which the settings did not
/// change. `automated` marks a stretch where DJ automation was altering the sound; those never count.
struct HeardSpan: Codable, Hashable, Sendable {
    var fromMs: Int
    var toMs: Int
    var settings: PerformanceSettings
    var automated: Bool = false
    /// True when these values were carried in from an earlier play or a stem/FX lock, not set in this play.
    var carried: Bool = false

    var durationMs: Int { max(0, toMs - fromMs) }

    init(fromMs: Int, toMs: Int, settings: PerformanceSettings, automated: Bool = false, carried: Bool = false) {
        self.fromMs = fromMs
        self.toMs = toMs
        self.settings = settings
        self.automated = automated
        self.carried = carried
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        fromMs = try c.decodeIfPresent(Int.self, forKey: .fromMs) ?? 0
        toMs = try c.decodeIfPresent(Int.self, forKey: .toMs) ?? 0
        settings = try c.decodeIfPresent(PerformanceSettings.self, forKey: .settings) ?? .neutral
        automated = try c.decodeIfPresent(Bool.self, forKey: .automated) ?? false
        carried = try c.decodeIfPresent(Bool.self, forKey: .carried) ?? false
    }
    private enum Keys: String, CodingKey { case fromMs, toMs, settings, automated, carried }
}

// MARK: - Listener moves (the DSP seam)

/// One change the listener made by hand, as `NowPlayingDSP.onListenerMove` reports it. `kind` is
/// the shared `MixEventKind` so Mix-tab sessions and Now Playing train the same model.
struct ListenerMove: Equatable, Sendable {
    var kind: MixEventKind
    var param: String?
    var value: Double?
    var flag: Bool?
}

// MARK: - Transitions

/// How the listener (or the DJ) left a song. `browsing` is a skip that is recorded but never learned.
enum PerformanceTransitionKind: String, Codable, Hashable, Sendable {
    case natural, skip, djSkip, djMix, browsing
    /// A kind this build does not know. Never learned from.
    case unrecognized

    /// Unknown strings decode as `.unrecognized`, so one unknown value never drops a play.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PerformanceTransitionKind(rawValue: raw) ?? .unrecognized
    }

    /// A manual transition is one the listener or the DJ chose. Only these keep a play with no events.
    var isManual: Bool {
        switch self {
        case .skip, .djSkip, .djMix, .browsing: return true
        case .natural, .unrecognized: return false
        }
    }
}

enum PerformanceEndReason: String, Codable, Hashable, Sendable {
    case ended, skipped, mixed, stopped
    /// Written when a play was recovered from a checkpoint after the app was killed.
    case recovered
    case unrecognized

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PerformanceEndReason(rawValue: raw) ?? .unrecognized
    }
}

struct TransitionRecord: Codable, Hashable, Sendable {
    var kind: PerformanceTransitionKind
    /// Song milliseconds at the moment the song was left.
    var atMs: Int
    /// Seconds of song left when it was left, when the length is known.
    var secondsLeft: Double?
    var fadeMs: Int?
    var texture: String?
    var toSongId: String?
    var toBpm: Double?
    var toCamelot: String?
    var settingsAtExit: PerformanceSettings

    init(kind: PerformanceTransitionKind, atMs: Int, secondsLeft: Double? = nil, fadeMs: Int? = nil,
         texture: String? = nil, toSongId: String? = nil, toBpm: Double? = nil, toCamelot: String? = nil,
         settingsAtExit: PerformanceSettings) {
        self.kind = kind
        self.atMs = atMs
        self.secondsLeft = secondsLeft
        self.fadeMs = fadeMs
        self.texture = texture
        self.toSongId = toSongId
        self.toBpm = toBpm
        self.toCamelot = toCamelot
        self.settingsAtExit = settingsAtExit
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decodeIfPresent(PerformanceTransitionKind.self, forKey: .kind) ?? .unrecognized
        atMs = try c.decodeIfPresent(Int.self, forKey: .atMs) ?? 0
        secondsLeft = try c.decodeIfPresent(Double.self, forKey: .secondsLeft)
        fadeMs = try c.decodeIfPresent(Int.self, forKey: .fadeMs)
        texture = try c.decodeIfPresent(String.self, forKey: .texture)
        toSongId = try c.decodeIfPresent(String.self, forKey: .toSongId)
        toBpm = try c.decodeIfPresent(Double.self, forKey: .toBpm)
        toCamelot = try c.decodeIfPresent(String.self, forKey: .toCamelot)
        settingsAtExit = try c.decodeIfPresent(PerformanceSettings.self, forKey: .settingsAtExit) ?? .neutral
    }
    private enum Keys: String, CodingKey {
        case kind, atMs, secondsLeft, fadeMs, texture, toSongId, toBpm, toCamelot, settingsAtExit
    }
}

/// Placeholder for what Stage C/D applied to a play. Stage A never sets it (always nil).
struct PresetRef: Codable, Hashable, Sendable {
    var id: String
}

// MARK: - Play

/// One song start to its end in Now Playing (design 3).
struct PerformancePlay: Codable, Identifiable, Hashable, Sendable {
    var id: String
    /// The edition that was played (a variant id when the listener had one).
    var songId: String
    /// The base song id, shared by every edition. Same-song handovers compare this.
    var baseSongId: String
    /// Epoch milliseconds when the play opened.
    var startedAt: Int64
    var sessionId: String
    var bpm: Double?
    var camelot: String?
    var genre: String?
    var lengthMs: Int?
    var prevSongId: String?
    var endReason: PerformanceEndReason
    /// Deck is always nil; `posMs` is always set (the song's position when the event fired).
    var events: [MixSessionEvent]
    var heard: [HeardSpan]
    var transition: TransitionRecord?
    var preset: PresetRef?
    /// The active profile, and the DJ Mode and lock switches, at the start of the play.
    var profileId: String?
    var djMode: Bool?
    var fxLock: Bool?
    var stemLock: Bool?
    /// DJ Mode had planned to leave this song early at some point in the play. nil in a DJ Mode
    /// play = written before the field existed.
    var djExitPlanned: Bool?
    /// Where the song's sound ends, when DJ Mode had measured it.
    var audibleEndMs: Int?

    init(id: String, songId: String, baseSongId: String, startedAt: Int64, sessionId: String,
         bpm: Double? = nil, camelot: String? = nil, genre: String? = nil, lengthMs: Int? = nil,
         prevSongId: String? = nil, endReason: PerformanceEndReason, events: [MixSessionEvent],
         heard: [HeardSpan], transition: TransitionRecord? = nil, preset: PresetRef? = nil,
         profileId: String? = nil, djMode: Bool? = nil, fxLock: Bool? = nil, stemLock: Bool? = nil) {
        self.profileId = profileId
        self.djMode = djMode
        self.fxLock = fxLock
        self.stemLock = stemLock
        self.id = id
        self.songId = songId
        self.baseSongId = baseSongId
        self.startedAt = startedAt
        self.sessionId = sessionId
        self.bpm = bpm
        self.camelot = camelot
        self.genre = genre
        self.lengthMs = lengthMs
        self.prevSongId = prevSongId
        self.endReason = endReason
        self.events = events
        self.heard = heard
        self.transition = transition
        self.preset = preset
    }

    /// Forward-tolerant: a missing key takes its default. Unknown event kinds round-trip through
    /// `MixEventKind.unknown`, so a newer build's events survive this one re-saving the file.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        songId = try c.decodeIfPresent(String.self, forKey: .songId) ?? ""
        baseSongId = try c.decodeIfPresent(String.self, forKey: .baseSongId) ?? songId
        startedAt = try c.decodeIfPresent(Int64.self, forKey: .startedAt) ?? 0
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        bpm = try c.decodeIfPresent(Double.self, forKey: .bpm)
        camelot = try c.decodeIfPresent(String.self, forKey: .camelot)
        genre = try c.decodeIfPresent(String.self, forKey: .genre)
        lengthMs = try c.decodeIfPresent(Int.self, forKey: .lengthMs)
        prevSongId = try c.decodeIfPresent(String.self, forKey: .prevSongId)
        endReason = try c.decodeIfPresent(PerformanceEndReason.self, forKey: .endReason) ?? .unrecognized
        events = try c.decodeIfPresent([MixSessionEvent].self, forKey: .events) ?? []
        heard = try c.decodeIfPresent([HeardSpan].self, forKey: .heard) ?? []
        transition = try c.decodeIfPresent(TransitionRecord.self, forKey: .transition)
        preset = try c.decodeIfPresent(PresetRef.self, forKey: .preset)
        profileId = try c.decodeIfPresent(String.self, forKey: .profileId)
        djMode = try c.decodeIfPresent(Bool.self, forKey: .djMode)
        fxLock = try c.decodeIfPresent(Bool.self, forKey: .fxLock)
        stemLock = try c.decodeIfPresent(Bool.self, forKey: .stemLock)
        djExitPlanned = try c.decodeIfPresent(Bool.self, forKey: .djExitPlanned)
        audibleEndMs = try c.decodeIfPresent(Int.self, forKey: .audibleEndMs)
    }
    private enum Keys: String, CodingKey {
        case id, songId, baseSongId, startedAt, sessionId, bpm, camelot, genre, lengthMs
        case prevSongId, endReason, events, heard, transition, preset, profileId, djMode, fxLock, stemLock
        case djExitPlanned, audibleEndMs
    }

    /// Time the listener heard untouched: the settings were the defaults and no DJ automation ran.
    var untouchedMs: Int {
        heard.reduce(0) { $0 + ((!$1.automated && $1.settings == .neutral) ? $1.durationMs : 0) }
    }

    /// Only a play with a listener move, or a manual transition, is kept. Untouched plays feed the tally only.
    var isWorthKeeping: Bool {
        !events.isEmpty || (transition?.kind.isManual ?? false)
    }
}

/// The versioned file envelope. `plays` is oldest first.
struct PerformanceDocument: Codable, Sendable {
    var schemaVersion: Int = performanceSchemaVersion
    var plays: [PerformancePlay] = []

    init(schemaVersion: Int = performanceSchemaVersion, plays: [PerformancePlay] = []) {
        self.schemaVersion = schemaVersion
        self.plays = plays
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? performanceSchemaVersion
        plays = try c.decodeIfPresent([PerformancePlay].self, forKey: .plays) ?? []
    }
    private enum Keys: String, CodingKey { case schemaVersion, plays }
}

// MARK: - Context known at the start of a play

struct PerformanceContext: Equatable, Sendable {
    var sessionId: String = ""
    var bpm: Double? = nil
    var camelot: String? = nil
    var genre: String? = nil
    var lengthMs: Int? = nil
    var prevSongId: String? = nil
    var profileId: String? = nil
    var djMode: Bool? = nil
    var fxLock: Bool? = nil
    var stemLock: Bool? = nil
    var djExitPlanned: Bool? = nil
    var audibleEndMs: Int? = nil
}

// MARK: - Pure accumulator

/// Turns timed inputs into plays. It owns no timers and no audio: the caller supplies the song
/// position and the settings in force at each point it knows about, and the clock supplies wall time.
///
/// Heard time is song time. A stretch is heard from one settle point to the next, and only the song
/// milliseconds that moved are counted. Paused time adds nothing, because the playhead stops.
/// Buffering adds nothing for the same reason. A seek is an explicit `seek(from:to:)` from the caller;
/// the wall-clock guard (at most 2x playback speed plus a second of slack) is the backstop for a jump
/// nobody reported, and that jump is dropped.
struct PerformanceAccumulator {
    /// Limits from design section 3.
    static let maxEventsPerPlay = 2_000
    /// Per-play cap on heard spans. At the cap the shortest span is merged into a neighbour.
    static let maxSpansPerPlay = 8_000
    /// Continuous moves coalesce into one event per bucket.
    static let coalesceWindowMs = 120
    /// A stretch shorter than this is merged into the next stretch (design 3.2).
    static let shortSpanMs = 400
    /// A skip inside the first 20 s of a song is browsing.
    static let browsingLeadMs = 20_000
    /// A skip within 5 s of the previous skip is browsing.
    static let browsingRepeatMs = 5_000
    /// Slack on the seek guard: 2x playback speed plus one second.
    static let seekSlackMs = 1_000
    /// A playhead reading at or under this, behind the open stretch, is a reset to the start, not a scrub.
    static let resetFloorMs = 1_000

    /// The play in flight.
    struct OpenPlay {
        var id: String
        var songId: String
        var baseSongId: String
        var startedAt: Int64
        var context: PerformanceContext
        var events: [MixSessionEvent] = []
        var droppedMoves = 0
        var heard: [HeardSpan] = []
        /// Start of the stretch now being heard, in song ms, and the wall clock at the last settle.
        var spanFromMs: Int
        var spanWall: Int64
        /// Start of a short stretch waiting to be merged into the next one.
        var pendingFromMs: Int? = nil
        /// The settings and automation state in force since `spanFromMs`.
        var settings: PerformanceSettings
        var automated: Bool
        var carried: Bool
    }

    private let clock: () -> Int64
    private let makeId: () -> String
    private(set) var open: OpenPlay?
    /// Wall time of the most recent skip (any play). Drives the "two within 5 s" browsing rule.
    private(set) var lastSkipWall: Int64?

    init(clock: @escaping () -> Int64, makeId: @escaping () -> String = { UUID().uuidString }) {
        self.clock = clock
        self.makeId = makeId
    }

    var isOpen: Bool { open != nil }
    var openSongId: String? { open?.songId }
    var openBaseSongId: String? { open?.baseSongId }

    // MARK: Lifecycle

    /// Open a play, or keep the open one when it is the same song (a handover: stream to local,
    /// Apple Music to local, a retarget in place). A DIFFERENT song still open is closed first, at
    /// the last position it was sampled at; that closed play is returned so the caller can store it.
    @discardableResult
    mutating func begin(songId: String, baseSongId: String, songMs: Int, settings: PerformanceSettings,
                        automated: Bool, carried: Bool = false,
                        context: PerformanceContext = PerformanceContext()) -> PerformancePlay? {
        if let o = open {
            if o.baseSongId == baseSongId {
                settle(songMs: songMs, settings: settings, automated: automated, carried: carried)
                return nil
            }
            let closed = end(reason: .stopped, songMs: o.spanFromMs, settings: o.settings,
                             automated: o.automated, carried: o.carried)
            open = makeOpen(songId: songId, baseSongId: baseSongId, songMs: songMs, settings: settings,
                            automated: automated, carried: carried, context: context)
            return closed
        }
        open = makeOpen(songId: songId, baseSongId: baseSongId, songMs: songMs, settings: settings,
                        automated: automated, carried: carried, context: context)
        return nil
    }

    /// What DJ Mode knows about the open play: where its sound ends, and an early exit planned.
    mutating func noteDJ(audibleEndMs: Int?, exitPlanned: Bool) {
        guard var o = open else { return }
        if let audibleEndMs { o.context.audibleEndMs = audibleEndMs }
        if exitPlanned { o.context.djExitPlanned = true }
        open = o
    }

    /// The play just opened really started at `songMs` (nothing heard yet).
    mutating func rebase(songMs: Int) {
        guard var o = open, o.heard.isEmpty, o.pendingFromMs == nil else { return }
        o.spanFromMs = songMs
        open = o
    }

    /// Close the play in flight and return it. The caller keeps it when `isWorthKeeping`. A skip is
    /// classified as `browsing` here, and so is a DJ-mode skip that is as quick.
    @discardableResult
    mutating func end(reason: PerformanceEndReason, songMs: Int, settings: PerformanceSettings,
                       automated: Bool, carried: Bool = false, transition: PerformanceTransitionKind? = nil,
                       toSongId: String? = nil, toBpm: Double? = nil, toCamelot: String? = nil,
                       fadeMs: Int? = nil, texture: String? = nil) -> PerformancePlay? {
        guard var o = open else { return nil }
        closeSpan(&o, at: songMs)
        o.settings = settings
        o.automated = automated
        o.carried = carried
        Self.finalize(&o, songMs: songMs)
        open = nil

        let wall = clock()
        var kind = transition
        if transition == .skip || transition == .djSkip {
            let rapid = lastSkipWall.map { wall - $0 <= Int64(Self.browsingRepeatMs) } ?? false
            if songMs < Self.browsingLeadMs || rapid { kind = .browsing }
            lastSkipWall = wall
        }
        return makePlay(o, reason: reason, songMs: songMs, kind: kind, settings: settings, toSongId: toSongId,
                        toBpm: toBpm, toCamelot: toCamelot, fadeMs: fadeMs, texture: texture)
    }

    /// The play as it stands, without ending it: for a checkpoint. Nil when nothing is open.
    func snapshot(songMs: Int, settings: PerformanceSettings, automated: Bool, carried: Bool = false) -> PerformancePlay? {
        var copy = self
        copy.settle(songMs: songMs, settings: settings, automated: automated, carried: carried)
        guard var o = copy.open else { return nil }
        Self.finalize(&o, songMs: songMs)
        return makePlay(o, reason: .stopped, songMs: songMs, kind: nil, settings: settings, toSongId: nil,
                        toBpm: nil, toCamelot: nil, fadeMs: nil, texture: nil)
    }

    // MARK: Inputs during a play

    /// A settle point: the playhead and settings at `songMs`. Closes the stretch in progress and starts
    /// a new one. Call it when a setting changes, the play state changes, or the playhead is sampled.
    mutating func settle(songMs: Int, settings: PerformanceSettings, automated: Bool, carried: Bool = false) {
        guard var o = open else { return }
        // A playhead behind the open stretch is not a move: MusicKit resets it at the end of a track. Only a
        // seek moves the stretch back (`seek`), so a reset never records a false exit.
        if Self.isMove(songMs, from: o.spanFromMs) { closeSpan(&o, at: songMs) }
        o.settings = settings
        o.automated = automated
        o.carried = carried
        open = o
    }

    /// A playhead reading that moves the stretch. Forward always does. Backward does too, unless it looks like
    /// a reset to the start (MusicKit clears its position at the end of a track). A scrub back that a seek did
    /// not report (Apple Music, YouTube) lands past the reset floor and is taken.
    static func isMove(_ songMs: Int, from spanFromMs: Int) -> Bool {
        songMs >= spanFromMs || songMs > resetFloorMs
    }

    /// The settle at a track change: closes the stretch in progress at `songMs` and keeps the settings the
    /// last settle recorded. The playhead may already belong to the next row or be reset, so it reads no settings.
    mutating func settlePosition(songMs: Int) {
        guard var o = open, Self.isMove(songMs, from: o.spanFromMs) else { return }
        closeSpan(&o, at: songMs)
        open = o
    }

    /// The listener (or the DJ) moved the playhead: `songMs` is where it landed, `from` is where it was.
    /// Everything up to `from` is heard with the old settings; nothing between the two is heard.
    mutating func seek(from: Int, to: Int, settings: PerformanceSettings, automated: Bool, carried: Bool = false) {
        settle(songMs: from, settings: settings, automated: automated, carried: carried)
        guard var o = open else { return }
        o.spanFromMs = to
        o.spanWall = clock()
        o.pendingFromMs = nil
        open = o
    }

    /// A listener move. Settles first, so the old value is heard up to this point and the new one from
    /// here. Then records the event: continuous moves coalesce (keeping the last value), discrete moves
    /// never do, so every stem mute and unmute is its own event at the position it was pressed.
    mutating func move(_ m: ListenerMove, songMs: Int, settings: PerformanceSettings, automated: Bool,
                       carried: Bool = false) {
        settle(songMs: songMs, settings: settings, automated: automated, carried: carried)
        guard var o = open else { return }
        defer { open = o }
        let tMs = Int(clock() - o.startedAt)

        if m.kind.isContinuous, let i = o.events.indices.last,
           o.events[i].kind == m.kind, o.events[i].param == m.param,
           tMs - o.events[i].tMs < Self.coalesceWindowMs {
            o.events[i].value = m.value
            o.events[i].flag = m.flag
            o.events[i].posMs = songMs
            return
        }
        if o.events.count >= Self.maxEventsPerPlay {
            // Over the memory bound: thin a continuous move that a later move in its drag replaces, so the
            // last value before each pause survives. Discrete moves (stem mode, mutes, effect toggles) are
            // never dropped; if nothing can be thinned they are kept anyway.
            if let i = Self.thinnableIndex(in: o.events) {
                o.events.remove(at: i)
                o.droppedMoves += 1
            }
            if o.events.count >= Self.maxEventsPerPlay, m.kind.isContinuous {
                o.droppedMoves += 1
                return
            }
        }
        o.events.append(MixSessionEvent(id: "e\(o.events.count + 1)", tMs: max(0, tMs), kind: m.kind,
                                        deck: nil, songId: o.songId, title: nil, artist: nil, bpm: nil,
                                        camelot: nil, param: m.param, value: m.value, flag: m.flag,
                                        posMs: songMs))
    }

    // MARK: Internals

    private func makeOpen(songId: String, baseSongId: String, songMs: Int, settings: PerformanceSettings,
                          automated: Bool, carried: Bool, context: PerformanceContext) -> OpenPlay {
        let now = clock()
        return OpenPlay(id: makeId(), songId: songId, baseSongId: baseSongId, startedAt: now,
                        context: context, spanFromMs: songMs, spanWall: now,
                        settings: settings, automated: automated, carried: carried)
    }

    private func makePlay(_ o: OpenPlay, reason: PerformanceEndReason, songMs: Int, kind: PerformanceTransitionKind?,
                          settings: PerformanceSettings, toSongId: String?, toBpm: Double?, toCamelot: String?,
                          fadeMs: Int?, texture: String?) -> PerformancePlay {
        var record: TransitionRecord?
        if let kind {
            let secondsLeft = o.context.lengthMs.map { Double(max(0, $0 - songMs)) / 1000 }
            record = TransitionRecord(kind: kind, atMs: songMs, secondsLeft: secondsLeft, fadeMs: fadeMs,
                                      texture: texture, toSongId: toSongId, toBpm: toBpm,
                                      toCamelot: toCamelot, settingsAtExit: settings)
        }
        var play = PerformancePlay(id: o.id, songId: o.songId, baseSongId: o.baseSongId, startedAt: o.startedAt,
                               sessionId: o.context.sessionId, bpm: o.context.bpm, camelot: o.context.camelot,
                               genre: o.context.genre, lengthMs: o.context.lengthMs,
                               prevSongId: o.context.prevSongId, endReason: reason, events: o.events,
                               heard: o.heard, transition: record, preset: nil,
                               profileId: o.context.profileId, djMode: o.context.djMode,
                               fxLock: o.context.fxLock, stemLock: o.context.stemLock)
        play.djExitPlanned = o.context.djExitPlanned
        play.audibleEndMs = o.context.audibleEndMs
        return play
    }

    /// Record the stretch from the open span to `songMs` when the song really moved forward by an amount
    /// the wall clock allows. A short stretch is held back and merged into the next one. Either way the
    /// span starts at `songMs` from now on.
    private mutating func closeSpan(_ o: inout OpenPlay, at songMs: Int) {
        let wall = clock()
        let dSong = songMs - o.spanFromMs
        let dWall = Int(wall - o.spanWall)
        if dSong != 0 {
            let plausible = dSong > 0 && dSong <= 2 * max(0, dWall) + Self.seekSlackMs
            if plausible {
                let from = o.pendingFromMs ?? o.spanFromMs
                o.pendingFromMs = nil
                if songMs - from < Self.shortSpanMs {
                    o.pendingFromMs = from
                } else {
                    Self.commit(HeardSpan(fromMs: from, toMs: songMs, settings: o.settings,
                                          automated: o.automated, carried: o.carried), into: &o)
                }
            } else {
                o.pendingFromMs = nil
            }
            o.spanFromMs = songMs
        }
        o.spanWall = wall
    }

    /// The last held-back stretch, at the end of a play: it joins the stretch before it, or stands alone.
    private static func finalize(_ o: inout OpenPlay, songMs: Int) {
        guard let from = o.pendingFromMs else { return }
        o.pendingFromMs = nil
        guard songMs > from else { return }
        if let last = o.heard.last, last.toMs == from {
            o.heard[o.heard.count - 1].toMs = songMs
        } else {
            commit(HeardSpan(fromMs: from, toMs: songMs, settings: o.settings,
                             automated: o.automated, carried: o.carried), into: &o)
        }
    }

    /// An index of a continuous event that the next event of the same drag replaces. Nil when every
    /// continuous event is the last of its drag.
    private static func thinnableIndex(in events: [MixSessionEvent]) -> Int? {
        guard events.count > 1 else { return nil }
        for i in 0..<(events.count - 1) {
            let e = events[i], n = events[i + 1]
            if e.kind.isContinuous, n.kind == e.kind, n.param == e.param { return i }
        }
        return nil
    }

    /// Append a span, or extend the last one when it is the same stretch. At the cap, the SHORTEST span
    /// is merged into a neighbour, so the latest stretch is never the one lost.
    private static func commit(_ span: HeardSpan, into o: inout OpenPlay) {
        if let last = o.heard.last, last.toMs == span.fromMs, last.settings == span.settings,
           last.automated == span.automated, last.carried == span.carried {
            o.heard[o.heard.count - 1].toMs = span.toMs
            return
        }
        if o.heard.count >= maxSpansPerPlay, o.heard.count >= 2,
           let i = o.heard.indices.min(by: { o.heard[$0].durationMs < o.heard[$1].durationMs }) {
            if i > 0 {
                o.heard[i - 1].toMs = o.heard[i].toMs
            } else {
                o.heard[1].fromMs = o.heard[0].fromMs
            }
            o.heard.remove(at: i)
        }
        o.heard.append(span)
    }
}
