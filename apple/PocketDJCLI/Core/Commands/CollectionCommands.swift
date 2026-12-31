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

/// `pocketdj collections undo KEY` — bring back the version a merge or replace replaced. KEY is the undo key a resolved
/// import printed (12 hex characters). Nothing is written when no stored version has it.
enum CollectionsUndoCommand: CLICommand {
    static let path = ["collections", "undo"]
    static let summary = "bring back the version a merge or replace replaced (the undo key a resolved import printed)"
    static let usage = "pocketdj collections undo KEY"
    static let needsFullApp = true
    static let positionals: CLIPositionals = .one("key")

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let key = inv.positionals[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard key.count == 12, key.allSatisfy({ $0.isHexDigit }) else {
            throw CLIUsageError("the undo key is 12 hex characters, as a resolved import printed it", hint: "pocketdj collections undo KEY")
        }
        return CLIRequest(command: wireCommand, args: ["undo": .string(key)])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        if d["outcome"]?.stringValue == "undone" {
            let kept = (d["kept"]?.arrayValue ?? []).compactMap { $0.stringValue }
            return kept.isEmpty ? "brought back" : "brought back; kept as they are now: \(kept.joined(separator: ", "))"
        }
        return "nothing to undo: no stored version has that key"
    }

    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        return r.data?["outcome"]?.stringValue == "undone" ? .ok : .partial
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

/// The largest file `collections import` sends. The bytes travel base64 inside one 4 MiB frame, and the
/// frame limit is NOT raised for this: the file must fit, or the command says so and stops.
enum CollectionImportLimits {
    /// Frame budget less a 64 KiB allowance for the JSON envelope, times 3/4 (base64 expansion), rounded down.
    static let maxBytes = (CLIProtocol.maxFrameBytes - 64 * 1024) / 4 * 3
    static let tooLargeMessage = "this file is too large for the command line (over 3 MB)"
    static let tooLargeHint = "open it in PocketDJ instead (Files, AirDrop or Open In) to import it"
}

/// `pocketdj collections import FILE` — import a playlist or pocket file. The same file twice adds nothing;
/// a file that differs from your copy is a conflict and nothing is written unless you pass --merge, --replace or --keep-both.
enum CollectionsImportCommand: CLICommand {
    static let path = ["collections", "import"]
    static let summary = "import a playlist or pocket file (the same file twice adds nothing)"
    static let usage = "pocketdj collections import [FILE|-] [--merge | --replace | --keep-both] [--content BASE64]"
    static let needsFullApp = true
    static let positionals: CLIPositionals = .optionalOne("file")
    static let options: [CLIOptionSpec] = [
        .init("merge", .flag, "when the file differs from your copy, merge it into your copy (songs you removed stay out)"),
        .init("replace", .flag, "when the file differs from your copy, make your copy the file's contents (the old version is kept 180 days)"),
        .init("keep-both", .flag, "when the file differs from your copy, add it as a separate copy"),
        .init("content", .value, "the file's bytes, base64 (for MCP; from a shell, pass FILE or - instead)"),
    ]

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let chosen = ["merge", "replace", "keep-both"].filter { inv.flag($0) }
        if chosen.count > 1 {
            throw CLIUsageError("choose one of --merge, --replace or --keep-both")
        }
        let bytes = try fileBytes(inv)
        guard bytes.count <= CollectionImportLimits.maxBytes else {
            throw CLIUsageError(CollectionImportLimits.tooLargeMessage, hint: CollectionImportLimits.tooLargeHint)
        }
        var args: [String: CLIJSONValue] = [
            "bytes": .string(bytes.base64EncodedString()),
            "keepBoth": .bool(inv.flag("keep-both")),
        ]
        switch chosen.first {
        case "merge"?: args["resolve"] = .string("merge")
        case "replace"?: args["resolve"] = .string("replace")
        case "keep-both"?: args["resolve"] = .string("keepBoth")
        default: break
        }
        return CLIRequest(command: wireCommand, args: args)
    }

    /// The file's bytes: `--content` (base64), `-` (binary stdin), or a path. A sandboxed tool that cannot
    /// open a path says so and gives the exact stdin form to use instead.
    static func fileBytes(_ inv: CLIInvocation) throws -> Data {
        if let b64 = inv.value("content") {
            guard let data = Data(base64Encoded: b64) else {
                throw CLIUsageError("--content must be base64 file content")
            }
            return data
        }
        guard let arg = inv.positionals.first else {
            throw CLIUsageError("give a FILE, or - to read it from stdin",
                                hint: "pocketdj collections import - < my-playlist.playlist.pocketdj.zip")
        }
        if arg == "-" {
            guard !inv.stdinIsTTY, let data = inv.stdinData() else {
                throw CLIUsageError("nothing on stdin", hint: "pocketdj collections import - < FILE")
            }
            return data
        }
        do {
            return try Data(contentsOf: URL(fileURLWithPath: arg))
        } catch {
            if isPermissionError(error) {
                throw CLIUsageError("the command-line tool can't open \(arg) (macOS sandbox)",
                                    hint: "pipe the file instead: pocketdj collections import - < \(arg)")
            }
            throw CLIUsageError("can't read \(arg)", hint: "check the path, or pipe the file: pocketdj collections import - < FILE")
        }
    }

    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoPermission.rawValue { return true }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) { return true }
        return false
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        switch d["outcome"]?.stringValue {
        case "imported"?:
            var lines = ["imported \"\(ControlArgs.text(d["name"]))\" (\(ControlArgs.text(d["songCount"])) songs) as \(ControlArgs.text(d["collection"]))"]
            if let u = d["unresolved"], (u["count"]?.intValue ?? 0) > 0 {
                let n = u["count"]?.intValue ?? 0
                lines.append("\(n) \(n == 1 ? "song is" : "songs are") in the playlist but not available in your library yet:")
                lines += ControlArgs.rows(u, "songs").map { "  \(ControlArgs.text($0["id"]))  \(ControlArgs.text($0["title"]))" }
            }
            return lines.joined(separator: "\n")
        case "already_imported"?:
            return "already in your library: \"\(ControlArgs.text(d["name"]))\" (\(ControlArgs.text(d["collection"]))); nothing changed"
        case "conflict"?:
            let diffs = (d["differences"]?.arrayValue ?? []).compactMap(\.stringValue)
            let what = diffs.isEmpty ? "different contents" : "different " + joinedWithAnd(diffs)
            var lines = ["conflict: \"\(ControlArgs.text(d["name"]))\" is in your library with \(what); nothing was written"]
            let fileSongs = d["fileSongCount"]?.intValue ?? 0, librarySongs = d["librarySongCount"]?.intValue ?? 0
            if fileSongs > 0 || librarySongs > 0 {
                lines.append("  file \(fileSongs) songs, yours \(librarySongs)")
            }
            if let only = d["onlyInFile"], (only["count"]?.intValue ?? 0) > 0 {
                lines.append("  only in the file: \(songList(only))")
            }
            if let only = d["onlyInLibrary"], (only["count"]?.intValue ?? 0) > 0 {
                lines.append("  only in yours: \(songList(only))")
            }
            let other = (d["albumsOrPocketsOnlyInFile"]?.intValue ?? 0) + (d["albumsOrPocketsOnlyInLibrary"]?.intValue ?? 0)
            if other > 0 {
                lines.append("  albums or pockets: \(d["albumsOrPocketsOnlyInFile"]?.intValue ?? 0) only in the file, \(d["albumsOrPocketsOnlyInLibrary"]?.intValue ?? 0) only in yours")
            }
            lines.append("  --merge puts the file's songs into your copy; --replace makes your copy the file's; --keep-both adds it as a separate copy")
            return lines.joined(separator: "\n")
        case "merged"?:
            return renderResolved(d, verb: "merged into")
        case "replaced"?:
            return renderResolved(d, verb: "replaced")
        case "changed"?:
            return "nothing was written: the copy changed while the file was being merged; run the command again"
        case "not_readable"?:
            return "nothing was written: your copy was saved by a newer PocketDJ; update PocketDJ to use it"
        case "merged_collections"?:
            let added = (d["playlists"]?.intValue ?? 0) + (d["pockets"]?.intValue ?? 0)
            let updated = d["updated"]?.intValue ?? 0
            if let ref = d["collection"] { return "merged the collections file; new: \(ControlArgs.text(ref))" }
            if added > 0 { return "merged the collections file (\(added) new)" }
            if updated > 0 {
                return "updated \(updated) \(updated == 1 ? "collection" : "collections") from the collections file; nothing new was added"
            }
            return "nothing new in the collections file"
        default:
            return renderError(r)
        }
    }

    private static func renderResolved(_ d: CLIJSONValue, verb: String) -> String {
        let name = ControlArgs.text(d["name"]), ref = ControlArgs.text(d["collection"])
        let added = d["added"]?.intValue ?? 0, removed = d["removed"]?.intValue ?? 0
        var lines: [String]
        if verb == "replaced" {
            lines = ["replaced \"\(name)\" (\(ref)) with the file: \(removed) \(removed == 1 ? "song" : "songs") removed"]
        } else {
            lines = ["\(verb) \"\(name)\" (\(ref)): \(added) \(added == 1 ? "song" : "songs") added"]
        }
        for kept in (d["settingsKept"]?.arrayValue ?? []).compactMap(\.stringValue) {
            lines.append("  \(kept == "cleanOnly" ? "Clean only" : "Black artists only") stays on: it is on in the file")
        }
        let same = d["sameRecording"]?.arrayValue?.count ?? 0
        if same > 0 { lines.append("  \(same) \(same == 1 ? "song is" : "songs are") the same recording as one of yours; yours is kept") }
        if let left = d["leftOut"], (left["count"]?.intValue ?? 0) > 0 {
            lines.append("  left out because you removed them: \(songList(left))")
        }
        if let u = d["unresolved"], (u["count"]?.intValue ?? 0) > 0 {
            let n = u["count"]?.intValue ?? 0
            lines.append("\(n) \(n == 1 ? "song is" : "songs are") in the playlist but not available in your library yet:")
            lines += ControlArgs.rows(u, "songs").map { "  \(ControlArgs.text($0["id"]))  \(ControlArgs.text($0["title"]))" }
        }
        if let until = d["undoUntil"]?.stringValue {
            let handle = d["undo"]?.stringValue ?? "<undo key>"
            lines.append("the version it replaced can be brought back until \(until) with `pocketdj collections undo \(handle)`")
        }
        return lines.joined(separator: "\n")
    }

    private static func joinedWithAnd(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.joined() }
        return parts.dropLast().joined(separator: ", ") + " and " + parts.last!
    }

    private static func songList(_ v: CLIJSONValue) -> String {
        let shown = ControlArgs.rows(v, "songs").map { ControlArgs.text($0["title"]) }.joined(separator: ", ")
        let more = (v["count"]?.intValue ?? 0) - ControlArgs.rows(v, "songs").count
        return more > 0 ? "\(shown) and \(more) more" : shown
    }

    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        switch r.data?["outcome"]?.stringValue {
        case "conflict"?: return .conflict
        case "merged"?, "replaced"?:
            return (r.data?["unresolved"]?["count"]?.intValue ?? 0) > 0 ? .partial : .ok
        case "changed"?, "not_readable"?: return .partial
        case "imported"? where (r.data?["unresolved"]?["count"]?.intValue ?? 0) > 0: return .partial
        default: return .ok
        }
    }
}
