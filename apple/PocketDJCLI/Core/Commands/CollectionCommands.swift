import Foundation

/// `pocketdj collections list` — playlists and pockets (the Now Playing set is not listed).
enum CollectionsListCommand: CLICommand {
    static let path = ["collections", "list"]
    static let summary = "playlists and pockets, A to Z"
    static let usage = "pocketdj collections list [--kind playlist|pocket]"
    static let options: [CLIOptionSpec] = [
        .init("kind", .value, "only playlists or only pockets", schema: .enumeration(["playlist", "pocket"])),
    ]
    static let readOnly = true
    static let needsFullApp = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        var args: [String: CLIJSONValue] = [:]
        if let k = inv.value("kind") {
            guard ["playlist", "pocket"].contains(k) else { throw CLIUsageError("--kind must be playlist or pocket") }
            args["kind"] = .string(k)
        }
        return CLIRequest(command: wireCommand, args: args)
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "collections").map { c in
            [ControlArgs.text(c["id"]), ControlArgs.text(c["kind"]), ControlArgs.text(c["name"]), ControlArgs.text(c["songCount"])]
        }
        return CLITable.render(headers: ["ID", "KIND", "NAME", "SONGS"], rows: rows)
    }
}

/// `pocketdj collections add` — add songs to a playlist or pocket (the onboarding veto still applies).
enum CollectionsAddCommand: CLICommand {
    static let path = ["collections", "add"]
    static let summary = "add songs to a playlist or pocket"
    static let usage = "pocketdj collections add --collection KIND:ID (--song ID... | --apple-music-id ID...)"
    static let needsFullApp = true
    static let idempotent = true
    static let options: [CLIOptionSpec] = [
        .init("collection", .value, "playlist:ID or pocket:ID", schema: .pattern("^(playlist|pocket):[A-Za-z0-9_:.\\-]{1,120}$")),
        .init("song", .values, "PocketDJ song id(s)", schema: .pattern(ControlArgs.pocketIdPattern)),
        .init("apple-music-id", .values, "Apple Music catalog song id(s)", schema: .pattern(ControlArgs.appleIdPattern)),
    ]

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        guard let raw = inv.value("collection") else { throw CLIUsageError("--collection is required", hint: "--collection playlist:ID") }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["playlist", "pocket"].contains(parts[0]), ControlArgs.isPocketId(parts[1]) else {
            throw CLIUsageError("--collection must be playlist:ID or pocket:ID")
        }
        let songs = try ControlArgs.ids(inv, "song", apple: false)
        let apple = try ControlArgs.ids(inv, "apple-music-id", apple: true)
        guard songs.isEmpty != apple.isEmpty else { throw CLIUsageError("give either --song or --apple-music-id") }
        return CLIRequest(command: wireCommand, args: [
            "collection": .string(raw),
            "kind": .string(songs.isEmpty ? "appleMusic" : "song"),
            "ids": ControlArgs.jsonStrings(songs.isEmpty ? apple : songs),
        ])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "results").map { [ControlArgs.text($0["songId"]), ControlArgs.text($0["outcome"])] }
        return CLITable.render(headers: ["SONG", "OUTCOME"], rows: rows)
    }

    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let bad = ControlArgs.rows(r.data, "results").contains { ControlArgs.text($0["outcome"]) == "not_found" }
        return bad ? .partial : .ok
    }
}
