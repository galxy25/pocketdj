import Foundation

/// ALLOWLIST redaction for every remote-debug response and incident bundle. A field leaves the
/// device only if its dotted path is listed here; anything a collector adds without updating
/// the list is DROPPED (and counted under `_redacted` so the omission is visible, never silent).
///
/// Path syntax: `a.b.c` for object keys; arrays are transparent (`queue.upNext` covers every
/// element of an array at that path; `storage.items.songId` covers a field of each element).
/// A listed path whose value is an object admits ONLY the listed children — listing `player`
/// does not admit `player.anything`; each leaf is spelled out.
///
/// Belt and braces: even an allowlisted STRING is scrubbed if it looks like a credential (JWT,
/// AWS key id, bearer/token assignment, long opaque base64) or an email address, and truncated to
/// `maxString`. That is a second net, not the policy — the policy is the allowlist.
struct DiagRedactor {
    let allow: Set<String>
    var maxString = 300
    var maxArray = 2_000

    /// Every ancestor of an allowed path is traversable.
    private var traversable: Set<String> {
        var s = Set<String>()
        for p in allow {
            var parts = p.split(separator: ".").map(String.init)
            while parts.count > 1 { parts.removeLast(); s.insert(parts.joined(separator: ".")) }
        }
        return s
    }

    func redact(_ root: [String: DiagValue]) -> [String: DiagValue] {
        var dropped: [String] = []
        let trav = traversable
        func walk(_ v: DiagValue, path: String) -> DiagValue? {
            switch v {
            case .object(let o):
                guard trav.contains(path) || path.isEmpty else {
                    // A bare object at an allowed LEAF path is not admitted wholesale.
                    dropped.append(path); return nil
                }
                var out: [String: DiagValue] = [:]
                for (k, child) in o {
                    let p = path.isEmpty ? k : "\(path).\(k)"
                    if allow.contains(p) || trav.contains(p) {
                        if let w = walk(child, path: p) { out[k] = w }
                    } else {
                        dropped.append(p)
                    }
                }
                return .object(out)
            case .array(let a):
                return .array(a.prefix(maxArray).compactMap { walk($0, path: path) })
            case .string(let s):
                guard allow.contains(path) else { dropped.append(path); return nil }
                return .string(Self.scrub(s, max: maxString))
            default:
                guard allow.contains(path) else { dropped.append(path); return nil }
                return v
            }
        }
        guard case .object(var out)? = walk(.object(root), path: "") else { return [:] }
        let unique = Array(Set(dropped)).sorted()
        if !unique.isEmpty {
            out["_redacted"] = .object(["count": .int(unique.count),
                                        "paths": .array(unique.prefix(50).map { .string(Self.pathShape($0)) })])
        }
        return out
    }

    /// Report a dropped path by its SHAPE only — the key names are ours, but a dictionary keyed
    /// by user data (e.g. a volume map keyed by a name) must not leak its keys through here.
    static func pathShape(_ p: String) -> String {
        p.split(separator: ".").map { seg in
            seg.count <= 40 && seg.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) ? String(seg) : "*"
        }.joined(separator: ".")
    }

    private static let secretPatterns: [NSRegularExpression] = [
        "eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}",          // JWT (Music user / developer tokens)
        "\\b(AKIA|ASIA)[A-Z0-9]{12,}\\b",                     // AWS access key id
        "(?i)(token|secret|password|passwd|authorization|bearer|api[_-]?key|sig(nature)?)\\s*[=:]\\s*\\S+",
        "[A-Za-z0-9+/_-]{64,}={0,2}",                          // long opaque blob
        "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}",    // email
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func scrub(_ s: String, max: Int) -> String {
        var out = s
        for re in secretPatterns {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "<redacted>")
        }
        return out.count > max ? String(out.prefix(max)) + "…" : out
    }
}

/// The allowlists, one per response kind. Adding a field = adding its path here (reviewed).
enum DiagAllowlist {
    static let state: Set<String> = deadAirBlock.union([
        "app.build", "app.platform", "app.phase", "app.uptimeS", "app.telemetry", "app.verboseLanes",
        "app.diagStatus", "app.logKey", "app.previousRun",
        "setlist.running", "setlist.currentSongId", "setlist.soundingSongId", "setlist.currentTitle", "setlist.currentArtist",
        "setlist.index", "setlist.queueCount", "setlist.upNext", "setlist.recent", "setlist.held",
        "setlist.pausedByCascade", "setlist.startPending", "setlist.mixEngaged", "setlist.stallHops",
        "setlist.djMode", "setlist.stemLock.enabled", "setlist.stemLock.stemsOn",
        "setlist.stemLock.muted", "setlist.stemLockUnavailableSongId",
        "backend.active", "backend.coordinatorPlaying",
        "player.isPlaying", "player.duration", "player.positionS", "player.timeControl",
        "player.pausedByListener", "player.intentPlaying", "player.interruptionOpen",
        "player.systemPauseHeld", "player.hasItem",
        "appleMusic.isPlaying", "appleMusic.audioConfirmed", "appleMusic.pauseIntentional",
        "appleMusic.nowPlayingSongId",
        "dsp.engaged", "dsp.isPlaying", "dsp.loadedSongId", "dsp.stemsAvailable", "dsp.stemsOnAir",
        "dsp.stemsLoading", "dsp.buffering", "dsp.streamingMain", "dsp.rate", "dsp.pitch",
        "dsp.mutedStems", "dsp.awaitingFirstAudio",
        "audioSession.category", "audioSession.mode", "audioSession.outputs",
        "audioSession.otherAudioPlaying", "audioSession.sampleRate", "audioSession.outputVolume",
        "audioSession.secondaryAudioHint",
        "musicKit.authorization", "musicKit.playbackStatus", "musicKit.playbackRate",
        "musicKit.playbackTimeS", "musicKit.queueEntryCount",
        "network.status", "network.expensive", "network.constrained", "network.interfaces",
        "session.present", "session.sessionId", "session.sourceKind", "session.queueCount",
        "session.index", "session.positionMs", "session.isPlaying", "session.updatedAt",
        "session.djMode", "session.stemLock", "session.shuffle", "session.repeatMode",
    ])

    /// Non-secret settings, by stored key (SettingsData). NOT listed (and so never sent):
    /// ripToken, jukeboxToken, searchAccessKeyID, searchSecretKey, every *Bookmark (sandbox
    /// bookmarks embed paths + user names), ripServerURL / jukeboxServerURL / searchEndpoint
    /// (hosts can carry credentials), sources (URLs), pocketDJName (a person's name).
    static let settings: Set<String> = Set([
        "ripFromCloud", "playbackMode", "autoMixLeadSeconds", "autoMixFadeSeconds", "skipFadeSeconds",
        "mixGlideSeconds", "mixAutoHidePlayed", "cueOutputChannel", "beatPulseEnabled", "scratchEnabled",
        "mixDeckLayout", "collectionSort", "newReleaseKindFilter", "lastSection", "storageSoftCapGB",
        "lastStoragePruneAt", "storageSoftCapSongs", "storageAutoManage", "debugLoggingEnabled",
        "remoteTelemetryEnabled", "studioTab", "syncConvertedPockets", "cloudSyncEnabled",
        "writeBackBackfillDays", "defaultRecentlyAddedCount", "appleMusicSyncMode", "appleMusicPrivateSync",
        "preferExplicitVersions", "favoritesTwoWaySync", "applyOwnerFavoritesSeed", "amAutoSyncEnabled",
        "amImportNewPlaylists", "amAutoSyncMinutes", "lastAMAutoSyncAtMs", "recEngineEnabled",
        "shareLifetimePlayCounts", "forYouRefreshCadence", "forYouRefreshMinutes", "listeningPocketsEnabled",
        "npMixBufferTTLHours", "npMixBufferCapGB", "lastTemporarySweepAt", "npMixBufferAhead",
        "npMixCellular", "npMixModeDefaultOn", "npMixKeepPickedFolderBuffers", "djTransitions",
        "djEffectSweeps", "djTempoMatch", "djKeyMatch", "djVolumeLeveling", "djTempoWaves", "djPockets",
        "djLocksThroughMix", "djStemBlends", "djBassSwap", "djLeaveEarly", "djJumpIn", "djReadRoom", "djStemsOnCellular",
        "mixVolumeGlide", "smartShuffleRecs", "smartShuffleRecEvery", "smartShuffleArtistSpacing",
        "smartShuffleAlbumSpacing", "lastShuffleMode",
    ].map { "settings.\($0)" } + ["sourceCount", "enabledSourceCount", "ripAuthConfigured", "searchAuthConfigured"].map { "derived.\($0)" })

    static let history: Set<String> = [
        "events.songId", "events.playedAt", "events.source", "events.wasSkipped", "events.djCut",
        "events.listenedFraction", "events.carPlay", "events.title", "events.artist",
        "events.fromAnotherDevice", "count", "log",
    ]

    static let storage: Set<String> = [
        "totals.readyCount", "totals.readyBytes", "totals.temporaryCount", "totals.temporaryBytes",
        "totals.freeBytes", "totals.itemCount",
        "items.songId", "items.bytes", "items.state", "items.source", "items.durationMs",
        "items.downloadedAt", "items.hasCut", "items.appStorage",
        "temporary.songId", "temporary.audio", "temporary.stemParts", "temporary.audioBytes",
        "temporary.expiresAtMs",
    ]

    static let flush: Set<String> = ["flushedLines", "logKey", "uploadStatus"]
    static let verbose: Set<String> = ["lane", "minutes", "until", "activeLanes"]

    /// Dead-air KPI (Levi: zero seconds of silence after play). Session = this process (the
    /// supervisor's running total + gaps seen in `[deadair] gap=` lines); day = DeadAirMeter.
    static let deadAirSessionFields = ["totalS", "activeS", "longestGapS", "lastGapS", "gaps",
                                       "gapsOver3s", "gapsOver10s", "abandoned", "since"]
    static let deadAirDayFields = ["day", "activeS", "deadS", "transitionDeadS", "midSongDeadS",
                                   "deadRatio", "transitions", "gapsOver1s", "gapsOver3s", "gapsOver10s",
                                   "longestGapS"]
    /// The `deadAir` block carried by `state` and every incident bundle.
    static let deadAirBlock: Set<String> = Set(
        deadAirSessionFields.map { "deadAir.session.\($0)" } + deadAirDayFields.map { "deadAir.today.\($0)" })
    /// The `deadair` request.
    static let deadair: Set<String> = Set(
        deadAirSessionFields.map { "session.\($0)" } + deadAirDayFields.map { "days.\($0)" } + ["log"])

    /// Incident bundles: the incident header + the state/history allowlists nested under their keys.
    static var incident: Set<String> {
        var s: Set<String> = deadAirBlock
        s.formUnion(["type", "at", "device", "build", "trigger", "context.reason",
                              "context.songId", "context.backend", "context.detail", "context.hops",
                              "context.seconds", "context.previousRun", "context.source", "context.lane",
                              "context.status", "context.error", "context.stage", "context.comparison", "context.timeline",
                              "recentLog"])
        s.formUnion(state.map { "state.\($0)" })
        s.formUnion(history.map { "history.\($0)" })
        return s
    }
}
