import Foundation
import AVFoundation
import Network
#if canImport(MusicKit)
import MusicKit
#endif

/// Network reachability for the `state` snapshot (one monitor, started on first use).
final class DiagNetwork: @unchecked Sendable {
    static let shared = DiagNetwork()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var path: NWPath?
    private var started = false

    func start() {
        lock.withLock {
            guard !started else { return }
            started = true
            monitor.pathUpdateHandler = { [weak self] p in self?.lock.withLock { self?.path = p } }
            monitor.start(queue: DispatchQueue(label: "pdj.diag.network", qos: .utility))
        }
    }

    func snapshot() -> [String: DiagValue] {
        start()
        guard let p = lock.withLock({ path }) else { return ["status": .string("unknown")] }
        let status: String
        switch p.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requiresConnection"
        @unknown default: status = "unknown"
        }
        let kinds: [(NWInterface.InterfaceType, String)] = [(.wifi, "wifi"), (.cellular, "cellular"),
                                                            (.wiredEthernet, "wired"), (.loopback, "loopback"),
                                                            (.other, "other")]
        return ["status": .string(status), "expensive": .bool(p.isExpensive),
                "constrained": .bool(p.isConstrained),
                "interfaces": .from(kinds.filter { p.usesInterfaceType($0.0) }.map(\.1))]
    }
}

extension DiagSources {
    /// The production readers. Everything here is a READ of existing store state; field names
    /// must match `DiagAllowlist` or the redactor drops them (by design).
    static func live(setlist: SetlistPlayer, player: PlayerEngine, coordinator: PlaybackCoordinator,
                     dsp: NowPlayingDSP, session: PlaybackSessionStore, history: PlayHistoryStore,
                     burns: BurnStore, supervisor: PlaybackSupervisor,
                     defaults: UserDefaults = .standard) -> DiagSources {
        DiagNetwork.shared.start()
        return DiagSources(
            isPlaying: { [weak player, weak coordinator, weak dsp] in
                (player?.isPlaying ?? false) || (coordinator?.appleMusic.isPlaying ?? false) || (dsp?.isPlaying ?? false)
            },
            state: { [weak setlist, weak player, weak coordinator, weak dsp, weak session] in
                var s: [String: DiagValue] = [:]
                if let setlist {
                    let q = setlist.queue, i = setlist.index
                    let cur = setlist.isRunning && i < q.count ? q[i] : nil
                    s["setlist"] = .object([
                        "running": .bool(setlist.isRunning), "currentSongId": .from(cur?.id),
                        "soundingSongId": .from(setlist.nowShowingSongId),
                        "currentTitle": .from(cur?.title), "currentArtist": .from(cur?.artist),
                        "index": .int(i), "queueCount": .int(q.count),
                        "upNext": .from(i + 1 < q.count ? q[(i + 1)...].prefix(15).map(\.id) : []),
                        "recent": .from(q[..<min(i, q.count)].suffix(5).map(\.id)),
                        "held": .bool(setlist.isHeldForResume), "pausedByCascade": .bool(setlist.pausedByCascade),
                        "startPending": .bool(setlist.isStartPending), "mixEngaged": .bool(setlist.mixEngaged),
                        "stallHops": .int(setlist.stallHopCount), "djMode": .bool(setlist.djMode.enabled),
                        "stemLock": .object(["enabled": .bool(setlist.stemLock.enabled),
                                             "stemsOn": .bool(setlist.stemLock.stemsOn),
                                             "muted": .from(setlist.stemLock.muted)]),
                        "stemLockUnavailableSongId": .from(setlist.stemLockUnavailableSongId),
                    ])
                }
                if let coordinator {
                    s["backend"] = .object(["active": .from(coordinator.activeBackend?.rawValue),
                                            "coordinatorPlaying": .bool(coordinator.isPlaying)])
                    let am = coordinator.appleMusic
                    s["appleMusic"] = .object(["isPlaying": .bool(am.isPlaying), "audioConfirmed": .bool(am.audioConfirmed),
                                               "pauseIntentional": .bool(am.pauseIsIntentional),
                                               "nowPlayingSongId": .from(am.nowPlaying?.songId)])
                }
                if let player {
                    let tcs: String
                    switch player.timeControlStatus {
                    case .playing: tcs = "playing"
                    case .paused: tcs = "paused"
                    case .waitingToPlayAtSpecifiedRate: tcs = "waiting"
                    @unknown default: tcs = "unknown"
                    }
                    s["player"] = .object([
                        "isPlaying": .bool(player.isPlaying), "duration": .double(player.duration),
                        "positionS": .double(player.currentTime), "timeControl": .string(tcs),
                        "pausedByListener": .bool(player.pausedByListener),
                        "intentPlaying": .bool(player.listenerIntentPlaying),
                        "interruptionOpen": .bool(player.interruptionOpen),
                        "systemPauseHeld": .bool(player.systemPauseHeld), "hasItem": .bool(player.hasLoadedItem),
                    ])
                }
                if let dsp {
                    s["dsp"] = .object([
                        "engaged": .bool(dsp.isEngaged), "isPlaying": .bool(dsp.isPlaying),
                        "loadedSongId": .from(dsp.loadedSongId), "stemsAvailable": .bool(dsp.stemsAvailable),
                        "stemsOnAir": .bool(dsp.stemsOnAir), "stemsLoading": .bool(dsp.stemsLoading),
                        "buffering": .bool(dsp.isBuffering), "streamingMain": .bool(dsp.isStreamingMain),
                        "rate": .double(dsp.rate), "pitch": .double(dsp.pitch),
                        "mutedStems": .from(dsp.mutedStems.sorted()), "awaitingFirstAudio": .bool(dsp.awaitingFirstAudio),
                    ])
                }
                s["audioSession"] = .object(audioSessionSnapshot())
                s["musicKit"] = .object(musicKitSnapshot())
                s["network"] = .object(DiagNetwork.shared.snapshot())
                if let snap = session?.load() {
                    s["session"] = .object([
                        "present": .bool(true), "sessionId": .string(snap.sessionId),
                        "sourceKind": .string(snap.source.kind), "queueCount": .int(snap.queue.count),
                        "index": .int(snap.index), "positionMs": .int(snap.positionMs),
                        "isPlaying": .bool(snap.isPlaying), "updatedAt": .double(snap.updatedAt),
                        "djMode": .bool(snap.djMode?.enabled ?? false), "stemLock": .bool(snap.stemLock?.enabled ?? false),
                        "shuffle": .bool(snap.shuffleEnabled ?? false), "repeatMode": .from(snap.repeatMode),
                    ])
                } else {
                    s["session"] = .object(["present": .bool(false)])
                }
                return s
            },
            settings: liveSettingsReader(defaults: defaults),
            history: { [weak history] n in
                guard let history else { return [] }
                return history.events.suffix(n).reversed().map { e in
                    .object([
                        "songId": .string(e.songId), "playedAt": .double(e.playedAt), "source": .string(e.source.rawValue),
                        "wasSkipped": .from(e.wasSkipped), "djCut": .from(e.djCut), "listenedFraction": .from(e.listenedFraction),
                        "carPlay": .from(e.carPlay), "title": .from(e.title), "artist": .from(e.artist),
                        "fromAnotherDevice": .bool(history.isFromAnotherDevice(e)),
                    ])
                }
            },
            storage: { [weak burns] in
                guard let burns else { return [:] }
                let items = burns.items.values.sorted { $0.downloadedAt > $1.downloadedAt }
                let holds = burns.temporaryHolds.values.sorted { $0.createdAtMs > $1.createdAtMs }
                #if os(tvOS)
                // tvOS has no "important usage" capacity key.
                let free = (try? URL(fileURLWithPath: NSHomeDirectory())
                    .resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                    .volumeAvailableCapacity.map { Int64($0) }
                #else
                let free = (try? URL(fileURLWithPath: NSHomeDirectory())
                    .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage
                #endif
                return [
                    "totals": .object([
                        "itemCount": .int(items.count),
                        "readyCount": .int(items.filter { $0.state == .ready }.count),
                        "readyBytes": .int(burns.totalBytes), "temporaryCount": .int(holds.count),
                        "temporaryBytes": .int(burns.temporaryFootprintBytes),
                        "freeBytes": .from(free.map { Int($0) }),
                    ]),
                    "items": .array(items.prefix(2_000).map { b in
                        .object(["songId": .string(b.songId), "bytes": .int(b.bytes), "state": .string(b.state.rawValue),
                                 "source": .string(b.source), "durationMs": .from(b.durationMs),
                                 "downloadedAt": .double(b.downloadedAt), "hasCut": .bool(b.cutFileName != nil),
                                 "appStorage": .from(b.wasAppStorage)])
                    }),
                    "temporary": .array(holds.prefix(500).map { h in
                        .object(["songId": .string(h.songId), "audio": .bool(h.audio), "stemParts": .from(h.stemParts),
                                 "audioBytes": .from(h.audioBytes), "expiresAtMs": .double(h.expiresAtMs)])
                    }),
                ]
            },
            deadAirLive: { [weak supervisor] in
                supervisor.map { ($0.core.deadAirTotal, $0.core.activeTotal) }
            },
            deadAirDays: { n in
                let meter = DeadAirMeter.shared
                return meter.document.days.keys.sorted(by: >).prefix(n).compactMap { key in
                    guard let d = meter.document.days[key] else { return nil }
                    let r = { (x: Double) in (x * 10).rounded() / 10 }
                    return .object([
                        "day": .string(key), "activeS": .double(r(d.activeSeconds)), "deadS": .double(r(d.deadSeconds)),
                        "transitionDeadS": .double(r(d.transitionDeadSeconds)), "midSongDeadS": .double(r(d.midSongDeadSeconds)),
                        "deadRatio": .double((d.deadRatio * 10_000).rounded() / 10_000), "transitions": .int(d.transitions),
                        "gapsOver1s": .int(d.gapsOver1s), "gapsOver3s": .int(d.gapsOver3s), "gapsOver10s": .int(d.gapsOver10s),
                        "longestGapS": .double(r(d.byPair.values.map(\.max).max() ?? 0)),
                    ])
                }
            })
    }

    /// The STORED settings document (SettingsStore's `pdj.settings.v1`), raw — the settings
    /// allowlist then keeps only listed keys (secrets are simply not listed). Presence of the
    /// secret settings is reported as booleans under `derived`.
    static func liveSettingsReader(defaults: UserDefaults) -> () -> [String: DiagValue] {
        {
            var out: [String: DiagValue] = [:]
            if let data = defaults.data(forKey: "pdj.settings.v1"), let v = DiagValue.parse(data),
               case .object(var o) = v {
                let sources: [DiagValue]
                if case .array(let a)? = o["sources"] { sources = a } else { sources = [] }
                out["derived"] = .object([
                    "sourceCount": .int(sources.count),
                    "enabledSourceCount": .int(sources.filter { $0.objectValue?["enabled"] == .bool(true) }.count),
                    "ripAuthConfigured": .bool(!(o["ripToken"]?.stringValue ?? "").isEmpty),
                    "searchAuthConfigured": .bool(!(o["searchSecretKey"]?.stringValue ?? "").isEmpty),
                ])
                o["sources"] = nil
                out["settings"] = .object(o)
            }
            return out
        }
    }

    /// Route outputs by PORT TYPE only — port names carry personal names ("Levi's AirPods").
    @MainActor
    static func audioSessionSnapshot() -> [String: DiagValue] {
        #if os(macOS)
        return ["category": .string("n/a (macOS)")]
        #else
        let s = AVAudioSession.sharedInstance()
        return ["category": .string(s.category.rawValue), "mode": .string(s.mode.rawValue),
                "outputs": .from(s.currentRoute.outputs.map { $0.portType.rawValue }),
                "otherAudioPlaying": .bool(s.isOtherAudioPlaying),
                "secondaryAudioHint": .bool(s.secondaryAudioShouldBeSilencedHint),
                "sampleRate": .double(s.sampleRate), "outputVolume": .double(Double(s.outputVolume))]
        #endif
    }

    @MainActor
    static func musicKitSnapshot() -> [String: DiagValue] {
        #if canImport(MusicKit)
        let auth: String
        switch MusicAuthorization.currentStatus {
        case .authorized: auth = "authorized"
        case .denied: auth = "denied"
        case .restricted: auth = "restricted"
        case .notDetermined: auth = "notDetermined"
        @unknown default: auth = "unknown"
        }
        var o: [String: DiagValue] = ["authorization": .string(auth)]
        #if !os(macOS)
        let st = ApplicationMusicPlayer.shared.state
        o["playbackStatus"] = .string(String(describing: st.playbackStatus))
        o["playbackRate"] = .double(Double(st.playbackRate))
        o["playbackTimeS"] = .double(ApplicationMusicPlayer.shared.playbackTime)
        o["queueEntryCount"] = .int(ApplicationMusicPlayer.shared.queue.entries.count)
        #endif
        return o
        #else
        return ["authorization": .string("unavailable")]
        #endif
    }
}
