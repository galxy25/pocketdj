#if os(iOS) || os(macOS)
import Foundation

/// Runs a paired remote's commands. PLAYBACK ONLY: this switch is the whole list of what a remote
/// can do. No edits, no library, no settings, no account.
@MainActor
final class RemoteCommandExecutor {
    private let resolve: () -> IntentServices?
    private var followUp: (run: String, playlistId: String, section: String)?
    /// The run whose follow-up is already in the queue (it goes in once).
    private var queuedRun: String?
    private var tickTask: Task<Void, Never>?
    /// What a remote started, so a repeated command does not start it over in front of an audience.
    private var current: (run: String, playlistId: String, section: String?)?
    /// Sound can take a moment to register; a second resume in that time must not pause it again.
    private var resumedAt: Date?
    /// A pause waiting for a song that is still loading.
    private var loadingPause: Task<Void, Never>?
    /// Queue the `--then` section when this many songs are left after the current one.
    static let followUpAt = 2

    init(services: @escaping () -> IntentServices?) { resolve = services }

    func handle(_ r: CLIRequest) async -> CLIResponse {
        guard let s = resolve() else {
            return .failure(id: r.id, CLIErrorBody(.setupIncomplete, "PocketDJ is still starting; try again"))
        }
        do { return .success(id: r.id, data: try await run(r, s)) } catch {
            var body = CLIControlFailure.from(error).body
            if case .nothingPlaying? = error as? CLIControlFailure { body.hint = "start a set: pocketdj remote play NAME" }
            return .failure(id: r.id, body)
        }
    }

    private func run(_ r: CLIRequest, _ s: IntentServices) async throws -> CLIJSONValue {
        let p = s.setlistPlayer
        if s.isOnboardingIncomplete { throw CLIControlFailure.setupIncomplete }
        tick(s)
        if r.command != "remote.status", r.command != "remote.collections", s.mix.autoMixing {
            throw CLIControlFailure.busy("the Mix tab is playing on that device")
        }
        // A newer transport command replaces a pause that is still waiting for its song.
        if ["remote.next", "remote.previous", "remote.resume", "remote.play", "remote.go-live"].contains(r.command) { cancelLoadingPause() }
        switch r.command {
        case "remote.status": return answer(nil, s)
        case "remote.collections":
            await s.ensureReady()
            return .object(["collections": .array(Self.list(s.collections))])
        case "remote.next":
            guard p.isRunning else { throw CLIControlFailure.nothingPlaying }
            // Past the last song a skip ENDS the set, and a stopped phone soon stops answering.
            guard p.index + 1 < p.queue.count || p.repeatMode == .all else {
                throw CLIControlFailure.unavailable("this is the last song; start something else instead")
            }
            p.keepAlive.release(.remote, why: "next")
            p.skipNext(fast: true)
            return answer("next", s)
        case "remote.previous":
            guard p.isRunning else { throw CLIControlFailure.nothingPlaying }
            p.keepAlive.release(.remote, why: "previous")
            p.skipPrevious()
            return answer("previous", s)
        case "remote.pause":
            guard p.isRunning else { throw CLIControlFailure.nothingPlaying }
            resumedAt = nil
            if !p.isAudiblyPlaying, p.isStartInFlight {
                // A loading song would start by itself later: catch it the moment it does.
                pauseWhenLoaded(s)
                for _ in 0..<80 where loadingPause != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
                if loadingPause != nil { return answer("the song is still loading; it will pause as soon as it starts", s) }
                return answer(p.isAudiblyPlaying ? "playing" : "paused", s)
            }
            p.remoteSetPlaying(false)
            // iOS suspends a silent app: stay reachable for the resume (bounded, see PlaybackKeepAlive).
            p.keepAlive.hold(.remote)
            startTicking()
            var a = answer("paused", s)
            if PlaybackKeepAlive.appIsInBackground, !p.keepAlive.isRendering, case .object(var o) = a {
                o["warning"] = .string("the phone may stop answering while paused; resume soon, or on the phone itself")
                a = .object(o)
            }
            return a
        case "remote.resume":
            guard p.isRunning else { throw CLIControlFailure.nothingPlaying }
            if resumedAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true { p.remoteSetPlaying(true); resumedAt = Date() }
            startTicking()   // releases the hold once sound is back
            return answer("playing", s)
        case "remote.mix", "remote.dj":
            guard let on = r.args["on"]?.boolValue else { throw CLIControlFailure.invalid("on or off?") }
            guard p.isRunning else { throw CLIControlFailure.nothingPlaying }
            let dj = r.command == "remote.dj"
            if dj { p.setDJMode(on) } else { p.setMixMode(on) }
            guard (dj ? p.djMode.enabled : p.mixMode.enabled) == on else {
                throw CLIControlFailure.unavailable("the mode could not be changed")
            }
            return answer("\(dj ? "DJ" : "Mix") mode \(on ? "on" : "off")", s)
        case "remote.play", "remote.go-live":
            return try await play(r, s)
        default:
            throw CLIControlFailure.invalid("that PocketDJ does not know '\(r.command.prefix(40))'; update it")
        }
    }

    // MARK: play / go-live

    private func play(_ r: CLIRequest, _ s: IntentServices) async throws -> CLIJSONValue {
        let p = s.setlistPlayer
        await s.ensureReady()
        // Everything is checked before the music that is playing is touched.
        let want = r.args["name"]?.stringValue ?? ""
        let target = try Self.find(want, in: s.collections)
        let section = try r.args["section"]?.stringValue.map { try Self.section($0, target, s.collections) }
        let then = try r.args["then"]?.stringValue.map { try Self.section($0, target, s.collections) }
        if let then, s.collections.sectionTracks(playlistId: target.id, section: then).isEmpty {
            throw CLIControlFailure.invalid("section \(then) has no playable songs")
        }
        if let c = current, p.isRunning, c.run == p.runIdentity, c.playlistId == target.id, c.section == section,
           r.args["restart"]?.boolValue != true {
            if let on = r.args["mix"]?.boolValue { p.setMixMode(on) }
            if let on = r.args["dj"]?.boolValue { p.setDJMode(on) }
            if let then, queuedRun != c.run { followUp = (c.run, target.id, then); startTicking() }
            return answer("already on \(target.name)\(section.map { ", \($0)" } ?? ""); add --restart to start it over", s)
        }
        var dj = r.args["dj"]?.boolValue ?? (p.isRunning && p.djMode.enabled)
        let mix = dj || (r.args["mix"]?.boolValue ?? (p.isRunning && p.mixMode.enabled))
        if r.args["mix"]?.boolValue == false { dj = false }
        let wantMix = r.args["mix"]?.boolValue == false ? false : mix

        let before = p.runIdentity
        if let section {
            try await s.playPlaylistSection(id: target.id, section: section)
        } else if target.isPocket {
            _ = try await s.playPocket(id: target.id, shuffle: false)
        } else {
            _ = try await s.playPlaylist(id: target.id, shuffle: false)
        }
        // "Black artists only" may wait for its list before the new set replaces the old one.
        for _ in 0..<150 where p.runIdentity == before { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard p.isRunning, p.runIdentity != before else {
            throw CLIControlFailure.unavailable("\(target.name) did not start; look at the phone")
        }
        p.keepAlive.release(.remote, why: "play")
        current = (p.runIdentity, target.id, section)
        resumedAt = nil
        // A new set starts with DJ off and Mix at its default.
        p.setMixMode(wantMix)
        if dj { p.setDJMode(true) }
        followUp = then.map { (p.runIdentity, target.id, $0) }
        if followUp != nil { startTicking() }
        let label = section.map { "\(target.name), \($0)" } ?? target.name
        return answer("playing \(label)", s)
    }

    // MARK: Housekeeping

    /// Queue the follow-up section late: DJ mode re-orders everything upcoming, so a section queued
    /// at the start would be mixed into the live set.
    func tick(_ s: IntentServices) {
        let p = s.setlistPlayer
        if p.isAudiblyPlaying { p.keepAlive.release(.remote, why: "playing") }
        guard let f = followUp else { return }
        guard p.isRunning, p.runIdentity == f.run else { followUp = nil; return }
        guard p.queue.count - p.index - 1 <= Self.followUpAt else { return }
        followUp = nil
        queuedRun = f.run
        let n = s.appendPlaylistSection(id: f.playlistId, section: f.section)
        DiagLog.shared.log("remote", "follow-up queued songs=\(n)")
    }

    private func cancelLoadingPause() { loadingPause?.cancel(); loadingPause = nil }

    private func pauseWhenLoaded(_ s: IntentServices) {
        cancelLoadingPause()
        let p = s.setlistPlayer, run = p.runIdentity
        loadingPause = Task { [weak self] in
            for _ in 0..<1200 {                                    // 2 minutes
                if Task.isCancelled { return }
                guard p.isRunning, p.runIdentity == run, p.isAudiblyPlaying || p.isStartInFlight else { break }
                if p.isAudiblyPlaying {
                    p.remoteSetPlaying(false)
                    p.keepAlive.hold(.remote)
                    self?.startTicking()
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if !Task.isCancelled { self?.loadingPause = nil }
        }
    }

    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, let s = self.resolve() else { return }
                self.tick(s)
                if self.followUp == nil, !s.setlistPlayer.keepAlive.isHeld(.remote) { self.tickTask = nil; return }
            }
        }
    }

    // MARK: Answers

    private func answer(_ message: String?, _ s: IntentServices) -> CLIJSONValue {
        let p = s.setlistPlayer
        var st: [String: CLIJSONValue] = ["dj": .bool(p.djMode.enabled), "mix": .bool(p.mixMode.enabled)]
        let state: String
        if s.mix.autoMixing { state = "mix tab playing" } else if !p.isRunning { state = "stopped" }
        else if p.isAudiblyPlaying { state = "playing" } else if p.isStartInFlight { state = "loading" } else { state = "paused" }
        st["state"] = .string(state)
        if p.isRunning, p.queue.indices.contains(p.index) {
            let i = p.queue[p.index]
            st["title"] = .string(i.title); st["artist"] = .string(i.artist)
            st["positionMs"] = .int(p.songPositionMs)
            st["remaining"] = .int(p.queue.count - p.index - 1)
            if let set = s.collections.setlist(nowPlayingSetlistId)?.name { st["set"] = .string(set) }
            if p.index + 1 < p.queue.count {
                let n = p.queue[p.index + 1]
                st["next"] = .string("\(n.title) — \(n.artist)")
            }
        }
        if let f = followUp, f.run == p.runIdentity { st["then"] = .string(f.section) }
        var o: [String: CLIJSONValue] = ["status": .object(st)]
        if let message { o["message"] = .string(message) }
        return .object(o)
    }

    // MARK: Names

    struct Target: Equatable { var id: String; var name: String; var isPocket: Bool }

    static func list(_ c: CollectionsStore) -> [CLIJSONValue] {
        c.playlistsAZ.filter { $0.id != nowPlayingPlaylistId }.map { pl in
            .object(["name": .string(pl.name), "kind": .string("playlist"),
                     "sections": .array(pl.sequences.compactMap { $0.name }.map { .string($0) })])
        } + c.pocketsAZ.map { .object(["name": .string($0.name), "kind": .string("pocket"), "sections": .array([])]) }
    }

    /// Lower-case words without accents or punctuation: "Kwanzaa 2026 · Dec 30 · Nia" is easy to type.
    static func words(_ s: String) -> [String] {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Exact name first, else the ONE name containing every word. Never guesses between several.
    static func match(_ want: String, _ names: [String]) -> [Int] {
        let w = words(want)
        guard !w.isEmpty else { return [] }
        let all = names.map(words)
        let exact = all.indices.filter { all[$0] == w }
        if !exact.isEmpty { return Array(exact) }
        let set = Set(w)
        return all.indices.filter { set.isSubset(of: all[$0]) }
    }

    static func find(_ want: String, in c: CollectionsStore) throws -> Target {
        let all = c.playlistsAZ.filter { $0.id != nowPlayingPlaylistId }.map { Target(id: $0.id, name: $0.name, isPocket: false) }
            + c.pocketsAZ.map { Target(id: $0.id, name: $0.name, isPocket: true) }
        let hits = match(want, all.map(\.name)).map { all[$0] }
        guard let first = hits.first else {
            throw CLIControlFailure.notFound("no collection called \(want.prefix(80)) on that device", hint: "see: pocketdj remote collections")
        }
        guard hits.count == 1 else {
            throw CLIControlFailure.notFound("several collections match: \(hits.prefix(6).map(\.name).joined(separator: "; "))", hint: "use more of the name")
        }
        return first
    }

    static func section(_ want: String, _ t: Target, _ c: CollectionsStore) throws -> String {
        let names = t.isPocket ? [] : (c.playlist(t.id)?.sequences.compactMap(\.name) ?? [])
        let hits = match(want, names)
        guard hits.count == 1 else {
            throw CLIControlFailure.notFound("\(t.name) has \(hits.isEmpty ? "no" : "more than one") section called \(want.prefix(60))",
                                             hint: names.isEmpty ? nil : "sections: \(names.joined(separator: ", "))")
        }
        return names[hits[0]]
    }
}
#endif
