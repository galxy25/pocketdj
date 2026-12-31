#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import MusicKit

// ============================================================================
// MARK: - The live control backends (wrap the app's own stores and services)
// ============================================================================
//
// No new store paths: every action goes through `IntentServices` (the same doors Siri, CarPlay and the
// lock screen use), `WidgetPlaybackController` (the lock-screen transport) or the stores directly for
// reads and collection edits. See docs/design/pocketdj-cli.md §12.

/// The settings the control surface may read and write, bound to the live `SettingsStore`.
@MainActor
enum CLISettingsBinding {
    static let bools: [String: ReferenceWritableKeyPath<SettingsStore, Bool>] = [
        "scratchEnabled": \.scratchEnabled, "beatPulseEnabled": \.beatPulseEnabled,
        "mixAutoHidePlayed": \.mixAutoHidePlayed, "djTransitions": \.djTransitions,
        "djEffectSweeps": \.djEffectSweeps, "djTempoMatch": \.djTempoMatch, "djKeyMatch": \.djKeyMatch,
        "djVolumeLeveling": \.djVolumeLeveling, "djTempoWaves": \.djTempoWaves,
        "mixVolumeGlide": \.mixVolumeGlide, "smartShuffleRecs": \.smartShuffleRecs,
    ]
    static let numbers: [String: ReferenceWritableKeyPath<SettingsStore, Double>] = [
        "autoMixFadeSeconds": \.autoMixFadeSeconds, "skipFadeSeconds": \.skipFadeSeconds,
    ]

    /// Keys in the binding table are exactly the allowlist (a test asserts it).
    static var keys: Set<String> {
        Set(bools.keys).union(numbers.keys).union(["collectionSort", "shuffleMode", "repeatMode"])
    }

    /// `player` is nil only where no playback engine exists (tests); shuffle and repeat then read as null.
    static func get(_ key: String, settings: SettingsStore, player: SetlistPlayer?) -> CLIJSONValue {
        if let kp = bools[key] { return .bool(settings[keyPath: kp]) }
        if let kp = numbers[key] { return .double(settings[keyPath: kp]) }
        switch key {
        case "collectionSort": return .string(settings.collectionSort.rawValue)
        case "shuffleMode":
            guard let player else { return .null }
            return CLIJSONValue.string(player.shuffleMode.rawValue)
        case "repeatMode":
            guard let player else { return .null }
            return CLIJSONValue.string(player.repeatMode.rawValue)
        default: return .null
        }
    }

    /// Writes an already-validated value (the service coerced it against the allowlist). Persists.
    static func set(_ key: String, value: CLIJSONValue, settings: SettingsStore, player: SetlistPlayer?) {
        if let kp = bools[key], let b = value.boolValue { settings[keyPath: kp] = b }
        if let kp = numbers[key], let d = value.numberValue { settings[keyPath: kp] = d }
        switch key {
        case "collectionSort":
            if let raw = value.stringValue, let order = CollectionSortOrder(rawValue: raw) { settings.collectionSort = order }
        case "shuffleMode":
            if let raw = value.stringValue, let mode = ShuffleMode(rawValue: raw) { player?.setShuffleMode(mode) }
        case "repeatMode":
            if let raw = value.stringValue, let mode = RepeatMode(rawValue: raw) { player?.setRepeatMode(mode) }
        default: break
        }
        settings.persist()
    }
}

@MainActor
final class CLIControlBackendLive: CLIControlBackend {
    private let services: IntentServices

    /// nil when the app has not built its intent bridge yet (the caller answers `app_required`).
    init?(_ services: IntentServices?) {
        guard let services else { return nil }
        self.services = services
    }

    private var player: SetlistPlayer { services.setlistPlayer }

    // MARK: session facts

    static func consoleSession() -> Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionOnConsoleKey"] as? Bool) ?? false
    }

    static func screenLocked() -> Bool {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    func appFacts() -> CLIJSONValue {
        .object([
            "onboardingComplete": .bool(!services.isOnboardingIncomplete),
            "consoleSession": .bool(Self.consoleSession()),
            "screenLocked": .bool(Self.screenLocked()),
        ])
    }

    // MARK: now playing

    /// What the headless agent reports: the last snapshot the full app published (no live state).
    static func headlessNowPlaying() -> CLIJSONValue {
        let s = NowPlayingShared.read()
        let song: CLIJSONValue = s.hasContent
            ? .object(["id": s.songId.map { .string($0) } ?? .null, "title": .string(s.title), "artist": .string(s.artist),
                       "appleMusicId": s.appleMusicId.map { .string($0) } ?? .null])
            : .null
        return .object([
            "running": .bool(s.hasContent), "playing": .bool(s.isPlaying), "owner": .null,
            "song": song, "positionMs": .int(0), "upNext": .array([]),
            "shuffle": .bool(s.shuffleEnabled), "repeat": .string(s.repeatMode), "source": .string("snapshot"),
        ])
    }

    func nowPlaying() -> CLIJSONValue {
        let p = player
        let ownerMix = services.mix.autoMixing
        let owner: CLIJSONValue = ownerMix ? .string("mix") : (p.isRunning ? .string("nowPlaying") : .null)
        let currentId = p.currentSongId
        let item = currentId.flatMap { id in p.queue.first { $0.id == id } }
        let song: CLIJSONValue = item.map { Self.songJSON($0.id, title: $0.title, artist: $0.artist) } ?? .null
        let upNext = p.queue.dropFirst(p.index + 1).prefix(10).map { Self.songJSON($0.id, title: $0.title, artist: $0.artist) }
        return .object([
            "running": .bool(p.isRunning || ownerMix),
            "playing": .bool(p.isAudiblyPlaying || ownerMix),
            "owner": owner,
            "song": song,
            "positionMs": .int(p.songPositionMs),
            "upNext": .array(Array(upNext)),
            "shuffle": .bool(p.shuffleMode != .off),
            "repeat": .string(p.repeatMode.rawValue),
            "source": .string("live"),
        ])
    }

    private static func songJSON(_ id: String, title: String, artist: String) -> CLIJSONValue {
        .object(["id": .string(id), "title": .string(title), "artist": .string(artist), "appleMusicId": .null])
    }

    // MARK: playback

    /// The Apple Music ids → the PocketDJ songs that carry any of them (any edition). One scan.
    private func songs(forAppleIds ids: [String]) -> (found: [IndexSong], missing: [String]) {
        let wanted = Set(ids)
        var hit: [String: IndexSong] = [:]
        for song in services.app.songs {
            for v in SongVariant.allCases {
                if let a = song.appleMusicId(for: v), wanted.contains(a), hit[a] == nil { hit[a] = song }
            }
        }
        var found: [IndexSong] = [], missing: [String] = []
        for id in ids { if let s = hit[id] { found.append(s) } else { missing.append(id) } }
        return (found, missing)
    }

    func play(_ target: CLIPlayTarget, shuffle: Bool) async throws -> CLIJSONValue {
        func started(_ name: String, _ count: Int?) -> CLIJSONValue {
            .object(["started": .bool(true), "name": .string(name), "trackCount": count.map { .int($0) } ?? .null])
        }
        switch target {
        case .resume:
            _ = try await resume()
            return .object(["started": .bool(false)])
        case .songs(let ids):
            if ids.count == 1, let id = ids.first {
                let name = try await services.playSong(id: id)
                return started(name, 1)
            }
            let name = "Command line"
            _ = try await services.playSongIds(ids, name: name, shuffle: shuffle, source: .browser)
            return started(name, ids.count)
        case .appleMusicIds(let ids):
            let (found, missing) = songs(forAppleIds: ids)
            guard !found.isEmpty else {
                throw CLIControlFailure.notFound("none of those Apple Music songs are in PocketDJ's sources",
                                                 hint: "run `pocketdj library ensure --song ID`, then reindex")
            }
            let name = "Command line"
            _ = try await services.playSongIds(found.map(\.id), name: name, shuffle: shuffle, source: .browser)
            return .object(["started": .bool(true), "name": .string(name), "trackCount": .int(found.count),
                            "missing": .array(missing.map { .string($0) })])
        case .album(let id):
            let name = try await services.playAlbum(id: id, shuffle: shuffle)
            return started(name, nil)
        case .playlist(let id):
            let name = try await services.playPlaylist(id: id, shuffle: shuffle)
            return started(name, nil)
        case .pocket(let id):
            let name = try await services.playPocket(id: id, shuffle: shuffle)
            return started(name, nil)
        case .collection(let kind, let id):
            let name = kind == "pocket"
                ? try await services.playPocket(id: id, shuffle: shuffle)
                : try await services.playPlaylist(id: id, shuffle: shuffle)
            return started(name, nil)
        }
    }

    func resume() async throws -> Bool {
        if services.mix.autoMixing { try services.resumeAutoMix(); return true }
        if player.isHeldForResume { player.resumeFromHold(); return true }
        if !player.isAudiblyPlaying { WidgetPlaybackController.shared.toggle?(); return true }
        return false
    }

    func pause() async throws -> Bool {
        if services.mix.autoMixing { try services.pauseAutoMix(); return true }
        guard player.isAudiblyPlaying else { return false }
        WidgetPlaybackController.shared.toggle?()
        return true
    }

    func transport(_ op: CLITransportOp) throws -> CLIJSONValue {
        guard player.isRunning || services.mix.autoMixing else { throw CLIControlFailure.nothingPlaying }
        switch op {
        case .toggle: WidgetPlaybackController.shared.toggle?()
        case .next: WidgetPlaybackController.shared.next?()
        case .previous: WidgetPlaybackController.shared.previous?()
        }
        return nowPlaying()
    }

    func enqueue(songIds: [String], appleMusic: Bool, next: Bool) throws -> (queued: [String], missing: [String]) {
        guard player.isRunning else { throw CLIControlFailure.nothingPlaying }
        var found: [IndexSong] = [], missing: [String] = []
        if appleMusic {
            let r = songs(forAppleIds: songIds); found = r.found; missing = r.missing
        } else {
            for id in songIds {
                if let s = services.app.songsById[id] { found.append(s) } else { missing.append(id) }
            }
        }
        let items = QueueMenu.items(found)
        if next { player.insertNextInQueue(items) } else { player.appendToQueue(items) }
        return (found.map(\.id), missing)
    }

    // MARK: catalog

    func catalogSearch(term: String, limit: Int) -> [CLIJSONValue] {
        services.matchSongs(term, limit: limit).map { song in
            var o: [String: CLIJSONValue] = [
                "id": .string(song.id), "title": .string(song.name), "artist": .string(song.artist),
                "album": .string(song.albumId.flatMap { services.app.albumsById[$0]?.name } ?? ""),
                "appleMusicId": (song.appleMusicId(for: .clean) ?? song.appleMusicId(for: .explicit)).map { .string($0) } ?? .null,
                "ripped": .bool(services.rips.cachedURL(song.id) != nil),
            ]
            return .object(o)
        }
    }

    // MARK: collections

    func collections(kind: String?) -> [CLIJSONValue] {
        var out: [CLIJSONValue] = []
        if kind == nil || kind == "playlist" {
            for p in services.collections.playlistsAZ where p.id != nowPlayingPlaylistId {
                out.append(.object(["id": .string("playlist:\(p.id)"), "kind": .string("playlist"), "name": .string(p.name),
                                    "songCount": .int(services.collections.songIds(forPlaylist: p.id).count)]))
            }
        }
        if kind == nil || kind == "pocket" {
            for p in services.collections.pocketsAZ {
                out.append(.object(["id": .string("pocket:\(p.id)"), "kind": .string("pocket"), "name": .string(p.name),
                                    "songCount": .int(p.songIds.count)]))
            }
        }
        return out
    }

    func importCollection(data: Data, keepBoth: Bool) async throws -> CLIJSONValue {
        // The same onboarding veto as the intents: a pre-setup device must not write synced documents.
        try services.vetoDuringOnboarding()
        // The planner counts and names songs against the live catalog, so it must be loaded first (a cold
        // launch from the command line can get here before the catalog has loaded).
        await services.ensureReady()
        let outcome = try services.collections.importCollectionFile(data: data, keepBoth: keepBoth)
        return CollectionImportJSON.value(outcome)
    }

    func undoCollection(key: String) throws -> CLIJSONValue {
        try services.vetoDuringOnboarding()
        // The key is the short handle a resolved import reported (CollectionsStore.undoHandle), looked up among the stored versions.
        let fullKey: String
        do { fullKey = try services.collections.undoKey(forHandle: key) }
        catch UndoHandleError.ambiguous {
            throw CLIControlFailure.invalid("more than one stored version has that undo key; nothing was written")
        } catch {
            throw CLIControlFailure.notFound("no stored version has that undo key", hint: "use the undo key a resolved import reported, within 180 days")
        }
        guard let restored = services.collections.undoVersion(fullKey) else {
            return .object(["outcome": .string("nothing_to_undo")])
        }
        return .object(["outcome": .string("undone"), "kept": .array(restored.map { CLIJSONValue.string($0) })])
    }

    func importCollection(data: Data, resolve: CollectionImportResolve) async throws -> CLIJSONValue {
        try services.vetoDuringOnboarding()
        await services.ensureReady()
        let store = services.collections
        guard resolve == .merge || resolve == .replace else {
            return CollectionImportJSON.value(try store.importCollectionFile(data: data, keepBoth: resolve == .keepBoth))
        }
        // No conflict: the flag changes nothing. A new file is imported; a known one is already_imported.
        guard let group = try store.importGroup(data: data) else {
            return CollectionImportJSON.value(try store.importCollectionFile(data: data))
        }
        let lib = store.importSnapshot()
        let unresolved = group.importedFile.map { CollectionImportPlanner.unresolved($0, in: lib) } ?? []
        let action: DuplicateAction = resolve == .merge
            ? .merge(baseVersion: CollectionsStore.libraryVersionId, putBackRemoved: false)
            : .keep(version: CollectionsStore.fileVersionId)
        let outcome = await store.resolve(group, action)
        return CollectionImportJSON.resolved(outcome, resolve: resolve,
                                             unresolved: Array(unresolved.prefix(CollectionImportPlanner.listLimit)),
                                             unresolvedCount: unresolved.count, title: lib.catalogTitle)
    }

    func addSongs(collectionId: String, songIds: [String], appleMusic: Bool) async throws -> [CLIJSONValue] {
        var ids = songIds
        var unresolved: [String] = []
        if appleMusic {
            let r = songs(forAppleIds: songIds)
            ids = r.found.map(\.id)
            unresolved = r.missing
        }
        var results: [CLIJSONValue] = unresolved.map { .object(["songId": .string($0), "outcome": .string("not_found")]) }
        for id in ids {
            do {
                let r = try await services.addSongToCollection(songId: id, collectionId: collectionId)
                results.append(.object(["songId": .string(id),
                                        "outcome": .string(r.alreadyMember ? "already_member" : "added")]))
            } catch {
                // A song the app does not know is a per-id answer, not a failed run.
                if case .songNotFound? = error as? PocketDJIntentError {
                    results.append(.object(["songId": .string(id), "outcome": .string("not_found")]))
                    continue
                }
                throw CLIControlFailure.from(error)
            }
        }
        return results
    }

    // MARK: settings / app

    func settingGet(key: String) -> CLIJSONValue {
        CLISettingsBinding.get(key, settings: services.settings, player: player)
    }

    func settingSet(key: String, value: CLIJSONValue) -> (old: CLIJSONValue, new: CLIJSONValue) {
        let old = settingGet(key: key)
        CLISettingsBinding.set(key, value: value, settings: services.settings, player: player)
        return (old, settingGet(key: key))
    }

    func openTab(_ tab: String) -> CLIJSONValue {
        services.pendingRoute = .section(tab)
        let console = Self.consoleSession()
        NSApp.activate(ignoringOtherApps: true)
        return .object(["activated": .bool(console), "tab": .string(tab), "consoleSession": .bool(console)])
    }

    func quit(force: Bool) throws -> CLIJSONValue {
        let playing = player.isAudiblyPlaying || services.mix.autoMixing
        if playing && !force {
            throw CLIControlFailure.busy("audio is playing; quit anyway with --force")
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            NSApp.terminate(nil)
        }
        return .object(["quitting": .bool(true), "wasPlaying": .bool(playing)])
    }

    func authorizeMusic() -> CLIJSONValue {
        NSApp.activate(ignoringOtherApps: true)
        let before = Self.authorizationToken()
        guard let provider = services.streaming?.appleMusicProvider else {
            return .object(["authorization": .string(before), "prompted": .bool(false)])
        }
        // The same entry point the Settings button uses, so the UI state stays one state.
        provider.login()
        return .object(["authorization": .string(before), "prompted": .bool(true)])
    }

    /// The wire token for MusicKit's status (`authorized`, `denied`, `restricted`, `notDetermined`).
    static func authorizationToken() -> String {
        switch MusicAuthorization.currentStatus {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }
}

#endif
