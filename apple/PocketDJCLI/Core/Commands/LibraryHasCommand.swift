import Foundation

/// `pocketdj library has` — is each catalog id already in the user's library?
enum LibraryHasCommand: CLICommand {
    static let path = ["library", "has"]
    static let summary = "check whether catalog songs/albums are in your library"
    static let usage = "pocketdj library has [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF]"
    static let options: [CLIOptionSpec] = [
        .init("song", .values, "catalog song id(s)"),
        .init("album", .values, "catalog album id(s)"),
        .init("from-file", .value, "read ids (ID, song:ID, album:ID per line; # comments); - = stdin", mcp: false),
        .init("kind", .value, "kind for bare ids in a file/stdin: song (default) or album"),
        .init("storefront", .value, "storefront (default: your account's)"),
    ]

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let ids = try CLIIDInput.collect(inv, stdin: stdin)
        return CLIRequest(command: wireCommand,
                          args: LibraryArgs.encode(ids: ids, storefront: try LibraryArgs.storefront(inv)))
    }

    static func render(_ r: CLIResponse) -> String {
        guard r.ok, let d = r.data else { return renderError(r) }
        let rows = (d["results"]?.arrayValue ?? []).map { row -> [String] in
            [row["id"]?.stringValue ?? "", row["kind"]?.stringValue ?? "", state(row), LibraryArgs.label(row)]
        }
        return CLITable.render(headers: ["ID", "KIND", "IN LIBRARY", "TITLE"], rows: rows)
    }

    private static func state(_ row: CLIJSONValue) -> String {
        guard row["found"]?.boolValue == true else { return "not found" }
        switch row["inLibrary"] {
        case .some(.bool(true)): return "yes"
        case .some(.bool(false)): return "no"
        default: return "unknown"
        }
    }

    /// Anything that is not a confirmed "yes" is missing → partial (so `has && …` is safe).
    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let rows = r.data?["results"]?.arrayValue ?? []
        return rows.allSatisfy { $0["found"]?.boolValue == true && $0["inLibrary"]?.boolValue == true } ? .ok : .partial
    }
}
