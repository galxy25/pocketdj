import Foundation

/// `pocketdj library ensure` — has → add only what is missing. Same ids as `library add`, no `--force`.
enum LibraryEnsureCommand: CLICommand {
    static let path = ["library", "ensure"]
    static let summary = "make sure songs/albums are in your library: add only the missing ones"
    static let usage = "pocketdj library ensure [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF]"
    static let options: [CLIOptionSpec] = LibraryAddCommand.options.filter { $0.name != "force" }

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let ids = try CLIIDInput.collect(inv, stdin: stdin)
        return CLIRequest(command: wireCommand,
                          args: LibraryArgs.encode(ids: ids, storefront: try LibraryArgs.storefront(inv)))
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "results").map { row -> [String] in
            [ControlArgs.text(row["id"]), ControlArgs.text(row["kind"]), ControlArgs.text(row["outcome"]), LibraryArgs.label(row)]
        }
        let s = d["summary"]
        let summary = "present or added \(ControlArgs.text(s?["present"]).isEmpty ? "0" : ControlArgs.text(s?["present"])) "
            + "(added \(ControlArgs.text(s?["added"]).isEmpty ? "0" : ControlArgs.text(s?["added"]))), "
            + "not found \(ControlArgs.text(s?["notFound"]).isEmpty ? "0" : ControlArgs.text(s?["notFound"])), "
            + "errors \(ControlArgs.text(s?["errors"]).isEmpty ? "0" : ControlArgs.text(s?["errors"]))"
        let table = CLITable.render(headers: ["ID", "KIND", "OUTCOME", "TITLE"], rows: rows) + "\n\n" + summary
        return r.ok ? table : table + "\n" + renderError(r)
    }

    /// 1 when anything is neither present nor added (not found or an error), else 0.
    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let s = r.data?["summary"]
        let bad = (s?["notFound"]?.intValue ?? 0) + (s?["errors"]?.intValue ?? 0)
        return bad > 0 ? .partial : .ok
    }
}

/// `pocketdj catalog find "<query>"` — search the Apple Music catalog, marking what is ripped.
enum CatalogFindCommand: CLICommand {
    static let path = ["catalog", "find"]
    static let summary = "search the Apple Music catalog (and your PocketDJ sources) for songs"
    static let usage = "pocketdj catalog find \"<query>\" [--limit 1..25]"
    static let options: [CLIOptionSpec] = [
        .init("limit", .value, "how many results (default 10)", schema: .integer(1, 25)),
    ]
    static let positionals = CLIPositionals.one("query")
    static let readOnly = true
    static let needsFullApp = true

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let term = inv.positionals.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { throw CLIUsageError("the search query is empty") }
        guard term.count <= 200 else { throw CLIUsageError("the search query is longer than 200 characters") }
        let limit = try inv.value("limit").map { raw -> Int in
            guard let n = Int(raw), (1...25).contains(n) else { throw CLIUsageError("--limit must be 1..25, got '\(raw)'") }
            return n
        } ?? 10
        return CLIRequest(command: wireCommand, args: ["term": .string(term), "limit": .int(limit)])
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = ControlArgs.rows(d, "results").map { row -> [String] in
            [ControlArgs.text(row["id"]), ControlArgs.text(row["title"]), ControlArgs.text(row["artist"]),
             ControlArgs.text(row["album"]), row["ripped"]?.boolValue == true ? "ripped" : ""]
        }
        return CLITable.render(headers: ["ID", "TITLE", "ARTIST", "ALBUM", ""], rows: rows)
    }
}
