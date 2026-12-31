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

    static let neutral = PerformanceSettings()

    init(rate: Double = 1.0, pitch: Double = 0.0, volume: Double = 1.0,
         effects: [String: PerformanceEffectSetting] = [:], stemMode: Bool = false,
         mutedStems: [String] = [], stemVolumes: [String: Double] = [:]) {
        self.rate = rate
        self.pitch = pitch
        self.volume = volume
        self.effects = effects
        self.stemMode = stemMode
        self.mutedStems = mutedStems.sorted()
        self.stemVolumes = stemVolumes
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
    }
    private enum Keys: String, CodingKey { case rate, pitch, volume, effects, stemMode, mutedStems, stemVolumes }
}

/// One stretch of SONG time (milliseconds from the song's 0:00) during which the settings did not
/// change. `automated` marks a stretch where DJ automation was altering the sound; those never count.
struct HeardSpan: Codable, Hashable, Sendable {
    var fromMs: Int
    var toMs: Int
    var settings: PerformanceSettings
    var automated: Bool = false

    var durationMs: Int { max(0, toMs - fromMs) }

    init(fromMs: Int, toMs: Int, settings: PerformanceSettings, automated: Bool = false) {
        self.fromMs = fromMs
        self.toMs = toMs
        self.settings = settings
        self.automated = automated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        fromMs = try c.decodeIfPresent(Int.self, forKey: .fromMs) ?? 0
        toMs = try c.decodeIfPresent(Int.self, forKey: .toMs) ?? 0
        settings = try c.decodeIfPresent(PerformanceSettings.self, forKey: .settings) ?? .neutral
        automated = try c.decodeIfPresent(Bool.self, forKey: .automated) ?? false
    }
    private enum Keys: String, CodingKey { case fromMs, toMs, settings, automated }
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
    case unrecognized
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

    init(id: String, songId: String, baseSongId: String, startedAt: Int64, sessionId: String,
         bpm: Double? = nil, camelot: String? = nil, genre: String? = nil, lengthMs: Int? = nil,
         prevSongId: String? = nil, endReason: PerformanceEndReason, events: [MixSessionEvent],
         heard: [HeardSpan], transition: TransitionRecord? = nil, preset: PresetRef? = nil) {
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
    }
    private enum Keys: String, CodingKey {
        case id, songId, baseSongId, startedAt, sessionId, bpm, camelot, genre, lengthMs
        case prevSongId, endReason, events, heard, transition, preset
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
}

// MARK: - Pure accumulator

/// Turns timed inputs into plays. It owns no timers and no audio: the caller supplies the song
/// position and the settings in force at each point it knows about, and the clock supplies wall time.
///
/// Heard time is song time. A stretch is heard from one settle point to the next, and only the
/// song milliseconds that moved are counted. Paused time adds nothing, because the playhead stops.
/// Buffering adds nothing for the same reason. A seek is recognised when the song moved more than
/// wall time allows (at most 2x playback speed, plus a second of slack), and that jump is dropped.
struct PerformanceAccumulator {
    /// Limits from design section 3.
    static let maxEventsPerPlay = 2_000
    /// Per-play cap on heard spans. A long drag makes many spans; past this the rest are counted, not stored.
    static let maxSpansPerPlay = 8_000
    /// Continuous moves coalesce into one event per bucket.
    static let coalesceWindowMs = 120
    /// A skip inside the first 20 s of a song is browsing.
    static let browsingLeadMs = 20_000
    /// A skip within 5 s of the previous skip is browsing.
    static let browsingRepeatMs = 5_000
    /// Slack on the seek guard: 2x playback speed plus one second.
    static let seekSlackMs = 1_000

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
        var droppedSpans = 0
        /// Start of the stretch now being heard, in song ms, and the wall clock at that point.
        var spanFromMs: Int
        var spanWall: Int64
        /// The settings and automation state in force since `spanFromMs`.
        var settings: PerformanceSettings
        var automated: Bool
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
    /// the spot it was last heard; that closed play is returned so the caller can store it.
    @discardableResult
    mutating func begin(songId: String, baseSongId: String, songMs: Int, settings: PerformanceSettings,
                        automated: Bool, context: PerformanceContext = PerformanceContext()) -> PerformancePlay? {
        if let o = open {
            if o.baseSongId == baseSongId {
                settle(songMs: songMs, settings: settings, automated: automated)
                return nil
            }
            let closed = end(reason: .stopped, songMs: o.spanFromMs, settings: o.settings, automated: o.automated)
            open = makeOpen(songId: songId, baseSongId: baseSongId, songMs: songMs, settings: settings,
                            automated: automated, context: context)
            return closed
        }
        open = makeOpen(songId: songId, baseSongId: baseSongId, songMs: songMs, settings: settings,
                        automated: automated, context: context)
        return nil
    }

    /// Close the play in flight. Returns it when it is worth keeping (a listener move, or a manual
    /// transition); nil for an untouched play. A skip is classified as `browsing` here.
    @discardableResult
    mutating func end(reason: PerformanceEndReason, songMs: Int, settings: PerformanceSettings,
                       automated: Bool, transition: PerformanceTransitionKind? = nil,
                       toSongId: String? = nil, toBpm: Double? = nil, toCamelot: String? = nil,
                       fadeMs: Int? = nil, texture: String? = nil) -> PerformancePlay? {
        guard var o = open else { return nil }
        closeSpan(&o, at: songMs)
        o.settings = settings
        o.automated = automated
        open = nil

        let wall = clock()
        var kind = transition
        if transition == .skip {
            let rapid = lastSkipWall.map { wall - $0 <= Int64(Self.browsingRepeatMs) } ?? false
            if songMs < Self.browsingLeadMs || rapid { kind = .browsing }
            lastSkipWall = wall
        }
        let manual = kind?.isManual ?? false
        guard !o.events.isEmpty || o.droppedMoves > 0 || manual else { return nil }

        var record: TransitionRecord?
        if let kind {
            let secondsLeft = o.context.lengthMs.map { Double(max(0, $0 - songMs)) / 1000 }
            record = TransitionRecord(kind: kind, atMs: songMs, secondsLeft: secondsLeft, fadeMs: fadeMs,
                                      texture: texture, toSongId: toSongId, toBpm: toBpm,
                                      toCamelot: toCamelot, settingsAtExit: settings)
        }
        return PerformancePlay(id: o.id, songId: o.songId, baseSongId: o.baseSongId, startedAt: o.startedAt,
                               sessionId: o.context.sessionId, bpm: o.context.bpm, camelot: o.context.camelot,
                               genre: o.context.genre, lengthMs: o.context.lengthMs,
                               prevSongId: o.context.prevSongId, endReason: reason, events: o.events,
                               heard: o.heard, transition: record, preset: nil)
    }

    // MARK: Inputs during a play

    /// A settle point: the playhead and settings at `songMs`. Closes the stretch in progress and
    /// starts a new one. Call it when a setting changes, the play state changes, or a seek happens.
    mutating func settle(songMs: Int, settings: PerformanceSettings, automated: Bool) {
        guard var o = open else { return }
        closeSpan(&o, at: songMs)
        o.settings = settings
        o.automated = automated
        open = o
    }

    /// A listener move. Settles first, so the old value is heard up to this point and the new one
    /// from here. Then records the event (continuous moves coalesce, keeping the last value).
    mutating func move(_ m: ListenerMove, songMs: Int, settings: PerformanceSettings, automated: Bool) {
        settle(songMs: songMs, settings: settings, automated: automated)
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
        guard o.events.count < Self.maxEventsPerPlay else {
            o.droppedMoves += 1
            return
        }
        o.events.append(MixSessionEvent(id: "e\(o.events.count + 1)", tMs: max(0, tMs), kind: m.kind,
                                        deck: nil, songId: o.songId, title: nil, artist: nil, bpm: nil,
                                        camelot: nil, param: m.param, value: m.value, flag: m.flag,
                                        posMs: songMs))
    }

    // MARK: Internals

    private func makeOpen(songId: String, baseSongId: String, songMs: Int, settings: PerformanceSettings,
                          automated: Bool, context: PerformanceContext) -> OpenPlay {
        let now = clock()
        return OpenPlay(id: makeId(), songId: songId, baseSongId: baseSongId, startedAt: now,
                        context: context, spanFromMs: songMs, spanWall: now,
                        settings: settings, automated: automated)
    }

    /// Record the stretch from the open span to `songMs`, if the song really moved forward by an
    /// amount the wall clock allows. Then the span starts at `songMs`.
    private mutating func closeSpan(_ o: inout OpenPlay, at songMs: Int) {
        let wall = clock()
        let dSong = songMs - o.spanFromMs
        let dWall = Int(wall - o.spanWall)
        let plausible = dSong > 0 && dSong <= 2 * max(0, dWall) + Self.seekSlackMs
        if plausible {
            let span = HeardSpan(fromMs: o.spanFromMs, toMs: songMs, settings: o.settings, automated: o.automated)
            if let last = o.heard.last, last.toMs == span.fromMs, last.settings == span.settings,
               last.automated == span.automated {
                o.heard[o.heard.count - 1].toMs = span.toMs
            } else if o.heard.count < Self.maxSpansPerPlay {
                o.heard.append(span)
            } else {
                o.droppedSpans += 1
            }
        }
        o.spanFromMs = songMs
        o.spanWall = wall
    }
}
