import Foundation

// `pocketdj playback …` — transport and now-playing. The agent runs these in the full app (they
// need the live player); `now-playing` also answers headless from the last published snapshot.

/// `playback now-playing` (read-only).
enum PlaybackNowPlayingCommand: CLICommand {
    static let path = ["playback", "now-playing"]
    static let summary = "what is playing, and what is next"
    static let readOnly = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand)
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        var lines: [String] = []
        let song = d["song"]
        if d["playing"]?.boolValue == true, let s = song, !s.isNull {
            lines.append("playing      \(ControlArgs.text(s["title"])) — \(ControlArgs.text(s["artist"]))")
        } else if d["running"]?.boolValue == true {
            lines.append("paused       \(ControlArgs.text(song?["title"]))")
        } else {
            lines.append("nothing playing")
        }
        lines.append("owner        \(ControlArgs.text(d["owner"]).isEmpty ? "none" : ControlArgs.text(d["owner"]))")
        lines.append("shuffle      \(ControlArgs.text(d["shuffle"]))   repeat \(ControlArgs.text(d["repeat"]))")
        let next = ControlArgs.rows(d, "upNext")
        if !next.isEmpty {
            lines.append("up next")
            for (i, n) in next.enumerated() {
                lines.append("  \(i + 1). \(ControlArgs.text(n["title"])) — \(ControlArgs.text(n["artist"]))")
            }
        }
        lines.append("source       \(ControlArgs.text(d["source"]))")
        return lines.joined(separator: "\n")
    }
}

/// `playback play` — start a song / album / playlist / pocket / collection, or resume.
enum PlaybackPlayCommand: CLICommand {
    static let path = ["playback", "play"]
    static let summary = "play a song, album, playlist, pocket or collection (no target resumes)"
    static let usage = "pocketdj playback play [--song ID... | --apple-music-id ID... | --album ID | --playlist ID | --pocket ID | --collection KIND:ID] [--shuffle]"
    static let options: [CLIOptionSpec] = [
        .init("song", .values, "PocketDJ song id(s)", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("apple-music-id", .values, "Apple Music catalog song id(s); must be in your library", schema: .pattern(ControlArgs.appleIdPattern)),
        .init("album", .value, "PocketDJ album id", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("playlist", .value, "playlist id", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("pocket", .value, "pocket id", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("collection", .value, "collection id, playlist:ID or pocket:ID", schema: .pattern("^(playlist|pocket):[A-Za-z0-9_:.\\-]{1,120}$")),
        .init("shuffle", .flag, "shuffle the queue"),
    ]
    static let targets = ["song", "apple-music-id", "album", "playlist", "pocket", "collection"]
    static let needsFullApp = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let given = ControlArgs.given(inv, targets)
        guard given.count <= 1 else {
            throw CLIUsageError("pass one target, got \(given.joined(separator: ", "))", hint: "choose one of --\(targets.joined(separator: ", --"))")
        }
        var args: [String: CLIJSONValue] = ["shuffle": .bool(inv.flag("shuffle"))]
        guard let target = given.first else {
            args["mode"] = .string("resume")
            return CLIRequest(command: wireCommand, args: args)
        }
        switch target {
        case "song":
            args["mode"] = .string("songs"); args["ids"] = ControlArgs.jsonStrings(try ControlArgs.ids(inv, "song", apple: false))
        case "apple-music-id":
            args["mode"] = .string("appleMusicIds"); args["ids"] = ControlArgs.jsonStrings(try ControlArgs.ids(inv, "apple-music-id", apple: true))
        case "collection":
            let raw = inv.value("collection") ?? ""
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, ["playlist", "pocket"].contains(parts[0]), ControlArgs.isPocketId(parts[1]) else {
                throw CLIUsageError("--collection must be playlist:ID or pocket:ID, got '\(raw.prefix(40))'")
            }
            args["mode"] = .string("collection"); args["kind"] = .string(parts[0]); args["id"] = .string(parts[1])
        default:
            args["mode"] = .string(target)
            args["id"] = .string(try ControlArgs.oneId(inv, target) ?? "")
        }
        return CLIRequest(command: wireCommand, args: args)
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        if d["started"]?.boolValue != true { return "resumed" }
        let n = d["trackCount"]?.intValue.map { " (\($0) songs)" } ?? ""
        return "playing \(ControlArgs.text(d["name"]))\(n)"
    }
}

/// `playback pause` — pause whatever is playing (idempotent: nothing playing is not an error).
enum PlaybackPauseCommand: CLICommand {
    static let path = ["playback", "pause"]
    static let summary = "pause playback (no-op when nothing is playing)"
    static let idempotent = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        CLIRequest(command: wireCommand)
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        return d["changed"]?.boolValue == true ? "paused" : "nothing was playing"
    }
}

/// `playback toggle` / `next` / `previous` — the lock-screen transport, from the shell.
enum PlaybackTransportCommand {
    /// Shared request/render for the three transport verbs.
    static func request(_ wire: String) -> CLIRequest { CLIRequest(command: wire) }
    static func render(_ r: CLIResponse, verb: String) -> String {
        guard let d = r.data else { return cliRenderError(r) }
        let song = d["song"].flatMap { $0.isNull ? nil : ControlArgs.text($0["title"]) } ?? "nothing"
        return "\(verb): \(song) (\(d["playing"]?.boolValue == true ? "playing" : "paused"))"
    }
}

enum PlaybackToggleCommand: CLICommand {
    static let path = ["playback", "toggle"]
    static let summary = "play/pause toggle (as the lock screen does)"
    static let needsFullApp = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { PlaybackTransportCommand.request("playback.toggle") }
    static func render(_ r: CLIResponse) -> String { PlaybackTransportCommand.render(r, verb: "toggled") }
}

enum PlaybackNextCommand: CLICommand {
    static let path = ["playback", "next"]
    static let summary = "skip to the next song (fast sweep, as the lock screen does)"
    static let needsFullApp = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { PlaybackTransportCommand.request("playback.next") }
    static func render(_ r: CLIResponse) -> String { PlaybackTransportCommand.render(r, verb: "next") }
}

enum PlaybackPreviousCommand: CLICommand {
    static let path = ["playback", "previous"]
    static let summary = "go back to the previous song"
    static let needsFullApp = true
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? { PlaybackTransportCommand.request("playback.previous") }
    static func render(_ r: CLIResponse) -> String { PlaybackTransportCommand.render(r, verb: "previous") }
}

/// `playback enqueue` — add songs to the queue (end, or next with `--next`).
enum PlaybackEnqueueCommand: CLICommand {
    static let path = ["playback", "enqueue"]
    static let summary = "queue songs (after the current one with --next); needs something playing"
    static let usage = "pocketdj playback enqueue [--song ID... | --apple-music-id ID...] [--next]"
    static let needsFullApp = true
    static let options: [CLIOptionSpec] = [
        .init("song", .values, "PocketDJ song id(s)", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("apple-music-id", .values, "Apple Music catalog song id(s)", schema: .pattern(ControlArgs.appleIdPattern)),
        .init("next", .flag, "queue right after the current song"),
    ]
    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let songs = try ControlArgs.ids(inv, "song", apple: false)
        let apple = try ControlArgs.ids(inv, "apple-music-id", apple: true)
        guard songs.isEmpty != apple.isEmpty else {
            throw CLIUsageError("give either --song or --apple-music-id", hint: "pocketdj playback enqueue --song ID [--next]")
        }
        return CLIRequest(command: wireCommand, args: [
            "kind": .string(songs.isEmpty ? "appleMusic" : "song"),
            "ids": ControlArgs.jsonStrings(songs.isEmpty ? apple : songs),
            "next": .bool(inv.flag("next")),
        ])
    }
    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let missing = (d["missing"]?.arrayValue ?? []).count
        return "queued \((d["queued"]?.arrayValue ?? []).count)" + (missing > 0 ? ", \(missing) not found" : "")
    }
    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        return (r.data?["missing"]?.arrayValue ?? []).isEmpty ? .ok : .partial
    }
}
