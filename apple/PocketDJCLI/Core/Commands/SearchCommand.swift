import Foundation

/// `pocketdj search "<term>"` — Apple Music catalog song search returning ids.
enum SearchCommand: CLICommand {
    static let path = ["search"]
    static let summary = "search the Apple Music catalog for songs (returns ids)"
    static let usage = "pocketdj search \"<artist> <title>\" [--limit 1..25] [--storefront SF]"
    static let options: [CLIOptionSpec] = [
        .init("limit", .value, "max results, 1...25 (default 10)"),
        .init("storefront", .value, "storefront (default: your account's)"),
    ]
    static let positionals: CLIPositionals = .one("term")
    static let defaultLimit = 10

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let term = inv.positionals[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw CLIUsageError("search term is empty") }
        var limit = defaultLimit
        if let l = inv.value("limit") {
            guard let n = Int(l), (1...25).contains(n) else {
                throw CLIUsageError("--limit must be between 1 and 25, got '\(l)'")
            }
            limit = n
        }
        var args: [String: CLIJSONValue] = ["term": .string(term), "limit": .int(limit)]
        if let sf = try LibraryArgs.storefront(inv) { args["storefront"] = .string(sf) }
        return CLIRequest(command: wireCommand, args: args)
    }

    static func render(_ r: CLIResponse) -> String {
        guard r.ok, let d = r.data else { return renderError(r) }
        let results = d["results"]?.arrayValue ?? []
        guard !results.isEmpty else { return "no results" }
        let rows = results.map { row -> [String] in
            let secs = row["durationSeconds"]?.intValue
            return [row["id"]?.stringValue ?? "", row["title"]?.stringValue ?? "", row["artist"]?.stringValue ?? "",
                    row["album"]?.stringValue ?? "", secs.map { String(format: "%d:%02d", $0 / 60, $0 % 60) } ?? ""]
        }
        return CLITable.render(headers: ["ID", "TITLE", "ARTIST", "ALBUM", "TIME"], rows: rows)
    }
}
