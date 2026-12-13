import Foundation

/// `pocketdj rip queue` — queue songs on the local rip server (through the app's own rip client, so
/// the app's UI tracks the job). Idempotent: a song that is already ripped or in flight is reported.
enum RipQueueCommand: CLICommand {
    static let path = ["rip", "queue"]
    static let summary = "queue songs to be ripped on the local rip server"
    static let usage = "pocketdj rip queue --song ID... [--apple-music-id ID...] [--title T] [--artist A]"
    static let options: [CLIOptionSpec] = [
        .init("song", .values, "PocketDJ song id(s) to rip", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("apple-music-id", .values, "the Apple Music id for each --song, in the same order", schema: .pattern(ControlArgs.appleIdPattern)),
        .init("title", .value, "title (with exactly one --song)"),
        .init("artist", .value, "artist (with exactly one --song)"),
    ]
    static let idempotent = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let songs = try ControlArgs.ids(inv, "song", apple: false)
        guard !songs.isEmpty else { throw CLIUsageError("no songs given", hint: "use --song ID") }
        let apple = try ControlArgs.ids(inv, "apple-music-id", apple: true)
        guard apple.isEmpty || apple.count == songs.count else {
            throw CLIUsageError("give --apple-music-id once per --song (\(songs.count) songs, \(apple.count) ids)")
        }
        var args: [String: CLIJSONValue] = ["songs": ControlArgs.jsonStrings(songs)]
        if !apple.isEmpty { args["appleMusicIds"] = ControlArgs.jsonStrings(apple) }
        if inv.value("title") != nil || inv.value("artist") != nil {
            guard songs.count == 1 else { throw CLIUsageError("--title and --artist need exactly one --song") }
        }
        if let t = inv.value("title") { args["title"] = .string(t) }
        if let a = inv.value("artist") { args["artist"] = .string(a) }
        return CLIRequest(command: wireCommand, args: args)
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "results").map { row -> [String] in
            [ControlArgs.text(row["songId"]), ControlArgs.text(row["outcome"]),
             ControlArgs.text(row["jobId"]), ControlArgs.text(row["phase"])]
        }
        return CLITable.render(headers: ["SONG", "OUTCOME", "JOB", "PHASE"], rows: rows)
    }

    /// Partial when a song could not be queued (unknown, no server, failed); ready/queued/inflight are fine.
    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let bad = ControlArgs.rows(r.data, "results").contains { ["unknown", "no_server", "failed"].contains(ControlArgs.text($0["outcome"])) }
        return bad ? .partial : .ok
    }
}

/// `pocketdj rip status` — job phases for rip jobs (by job id) or the songs' jobs (by song id).
/// Never prints presigned URLs: they are credentials.
enum RipStatusCommand: CLICommand {
    static let path = ["rip", "status"]
    static let summary = "phase and progress of rip jobs"
    static let usage = "pocketdj rip status (--job ID... | --song ID...)"
    static let options: [CLIOptionSpec] = [
        .init("job", .values, "rip job id(s)", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("song", .values, "PocketDJ song id(s): their newest jobs (needs the full app)", schema: .pattern(ControlArgs.pocketIdPattern)),
    ]
    static let readOnly = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let jobs = try ControlArgs.ids(inv, "job", apple: false)
        let songs = try ControlArgs.ids(inv, "song", apple: false)
        guard jobs.isEmpty != songs.isEmpty else { throw CLIUsageError("give either --job or --song") }
        return jobs.isEmpty
            ? CLIRequest(command: wireCommand, args: ["songs": ControlArgs.jsonStrings(songs)])
            : CLIRequest(command: wireCommand, args: ["jobs": ControlArgs.jsonStrings(jobs)])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "jobs").map { j -> [String] in
            [ControlArgs.text(j["jobId"]), ControlArgs.text(j["songId"]), ControlArgs.text(j["phase"]),
             j["pct"].map { ControlArgs.text($0) + "%" } ?? "", ControlArgs.text(j["error"])]
        }
        return CLITable.render(headers: ["JOB", "SONG", "PHASE", "PCT", "ERROR"], rows: rows)
    }
}
