import Foundation

/// `pocketdj library add` — add catalog songs/albums to the user's Apple Music library.
enum LibraryAddCommand: CLICommand {
    static let path = ["library", "add"]
    static let summary = "add catalog songs/albums to your Apple Music library"
    static let usage = "pocketdj library add [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF] [--force]"
    static let options: [CLIOptionSpec] = [
        .init("song", .values, "catalog song id(s)"),
        .init("album", .values, "catalog album id(s)"),
        .init("from-file", .value, "read ids (ID, song:ID, album:ID per line; # comments); - = stdin", mcp: false),
        .init("kind", .value, "kind for bare ids in a file/stdin: song (default) or album"),
        .init("storefront", .value, "storefront (default: your account's, e.g. us)"),
        .init("force", .flag, "POST even for ids already in the library"),
    ]

    static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
        let ids = try CLIIDInput.collect(inv, stdin: stdin)
        var args = LibraryArgs.encode(ids: ids, storefront: try LibraryArgs.storefront(inv))
        if inv.flag("force") { args["force"] = .bool(true) }
        return CLIRequest(command: wireCommand, args: args)
    }

    static func render(_ r: CLIResponse) -> String {
        guard let d = r.data else { return renderError(r) }
        let rows = (d["results"]?.arrayValue ?? []).map { row -> [String] in
            [row["id"]?.stringValue ?? "", row["kind"]?.stringValue ?? "",
             row["outcome"]?.stringValue ?? "", LibraryArgs.label(row)]
        }
        let s = d["summary"]
        let summary = "added \(s?["added"]?.intValue ?? 0), already in library \(s?["alreadyInLibrary"]?.intValue ?? 0), "
            + "not found \(s?["notFound"]?.intValue ?? 0), errors \(s?["errors"]?.intValue ?? 0)"
        let table = CLITable.render(headers: ["ID", "KIND", "OUTCOME", "TITLE"], rows: rows) + "\n\n" + summary
        // A run cut short (e.g. the token was revoked mid-batch) still reports what it did.
        return r.ok ? table : table + "\n" + renderError(r)
    }

    static func exitCode(_ r: CLIResponse) -> CLIExitCode {
        if let e = baseExitCode(r) { return e }
        let s = r.data?["summary"]
        let bad = (s?["notFound"]?.intValue ?? 0) + (s?["errors"]?.intValue ?? 0)
        return bad > 0 ? .partial : .ok
    }
}

/// Shared helpers for the library commands.
enum LibraryArgs {
    static func encode(ids: [CLICatalogID], storefront: String?) -> [String: CLIJSONValue] {
        var args: [String: CLIJSONValue] = [
            "songs": .array(ids.filter { $0.kind == .song }.map { .string($0.id) }),
            "albums": .array(ids.filter { $0.kind == .album }.map { .string($0.id) }),
        ]
        if let storefront { args["storefront"] = .string(storefront) }
        return args
    }

    static func storefront(_ inv: CLIInvocation) throws -> String? {
        guard let sf = inv.value("storefront") else { return nil }
        let norm = sf.lowercased()
        guard CLIStorefront.isValid(norm) else {
            throw CLIUsageError("--storefront '\(sf.prefix(20))' is not a storefront code (e.g. us, gb, jp)")
        }
        return norm
    }

    static func label(_ row: CLIJSONValue) -> String {
        let title = row["title"]?.stringValue, artist = row["artist"]?.stringValue
        var s = [artist, title].compactMap { $0 }.joined(separator: " — ")
        if let m = row["message"]?.stringValue, !m.isEmpty { s += (s.isEmpty ? "" : "  ") + "(\(m))" }
        else if let h = row["httpStatus"]?.intValue, row["outcome"]?.stringValue == "error" { s += (s.isEmpty ? "" : "  ") + "(HTTP \(h))" }
        return s
    }
}
