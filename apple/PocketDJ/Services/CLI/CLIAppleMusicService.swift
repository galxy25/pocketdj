import Foundation

/// The Apple Music half of the CLI agent: `library.add`, `library.has`, `search`, `status`.
///
/// Built on the `AppleMusicWebSender` seam — in production `MusicDataRequestSender`, which attaches
/// the developer + user tokens INSIDE this process, so no token ever reaches the CLI, a log or a
/// response. Platform-neutral (no MusicKit import) so the unit tests run it on iOS too; the MusicKit
/// facts it needs (authorization, subscription) arrive through `Environment`.
@MainActor
final class CLIAppleMusicService {

    struct RipServerTarget: Equatable {
        var url: String
        var token: String
    }

    struct Environment {
        var appleMusicEnabled: () -> Bool
        /// `authorized` / `denied` / `restricted` / `notDetermined`.
        var authorization: () -> String
        var canPlayCatalog: () async -> Bool
        /// The configured rip server (url + token), if any. The token is only ever SENT, never reported.
        var ripServer: () -> RipServerTarget?
        /// `(reachable, ok)` for a health URL string + token.
        var ripHealth: (_ url: String, _ token: String) async -> (reachable: Bool, ok: Bool)
        var agentMode: () -> String
    }

    static let defaultRipURL = "http://localhost:8787"
    static let authHint = "open PocketDJ and connect Apple Music once (Settings > Apple Music)"

    private let sender: any AppleMusicWebSender
    private let env: Environment
    private let sleep: @Sendable (TimeInterval) async -> Void

    init(sender: any AppleMusicWebSender, environment: Environment,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = AppleMusicLibraryBatchAdd.defaultSleep) {
        self.sender = sender; self.env = environment; self.sleep = sleep
    }

    // MARK: Preconditions

    private func gate(_ request: CLIRequest) -> CLIResponse? {
        guard env.appleMusicEnabled() else {
            return .failure(id: request.id, CLIErrorBody(.notAuthorized, "Apple Music is not enabled in this build"))
        }
        guard env.authorization() == "authorized", sender.canSend else {
            return .failure(id: request.id, CLIErrorBody(
                .notAuthorized, "Apple Music is not authorized for PocketDJ", hint: Self.authHint))
        }
        return nil
    }

    static func notAuthorizedBody() -> CLIErrorBody {
        CLIErrorBody(.notAuthorized, "Apple Music rejected the request (not authorized)",
                     hint: "check your Apple Music subscription and that PocketDJ is connected to Apple Music")
    }

    private func map(_ error: Error, _ request: CLIRequest) -> CLIResponse {
        if let e = error as? PlaylistWriteBackError, case .notAuthorized = e {
            return .failure(id: request.id, Self.notAuthorizedBody())
        }
        return .failure(id: request.id, CLIErrorBody(.upstream, "Apple Music request failed: \(error.localizedDescription)"))
    }

    /// The agent trusts nothing the tool "already validated": the channel is reachable by anything
    /// that gets past the peer check (which is defence in depth, not a boundary — see
    /// CLIPeerVerifier). Every argument is re-checked here.
    private func validate(_ request: CLIRequest) -> CLIResponse? {
        if let sf = request.string("storefront"), !sf.isEmpty, !CLIStorefront.isValid(sf.lowercased()) {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "storefront must be a two-letter code (e.g. us)"))
        }
        let (songs, albums) = ids(request)
        let raw = request.strings("songs").count + request.strings("albums").count
        guard raw <= CLIIDInput.maxIDs, songs.count + albums.count <= CLIIDInput.maxIDs else {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "too many ids; the limit is \(CLIIDInput.maxIDs) per request"))
        }
        return nil
    }

    private func storefront(_ request: CLIRequest) async throws -> String {
        if let sf = request.string("storefront"), !sf.isEmpty { return sf.lowercased() }
        let (data, status) = try await sender.send(AppleMusicWebAPI.storefrontRequest())
        switch status {
        case 200...299: break
        case 401, 403: throw PlaylistWriteBackError.notAuthorized
        default: throw StreamingError.http(status)
        }
        guard let sf = AppleMusicWebAPI.parseStorefront(data) else { throw StreamingError.decoding }
        return sf
    }

    private func ids(_ request: CLIRequest) -> (songs: [String], albums: [String]) {
        (request.strings("songs").filter(CLIIDInput.isValidID), request.strings("albums").filter(CLIIDInput.isValidID))
    }

    // MARK: library.add

    func add(_ request: CLIRequest) async -> CLIResponse {
        if let g = gate(request) { return g }
        if let v = validate(request) { return v }
        let (songs, albums) = ids(request)
        guard !songs.isEmpty || !albums.isEmpty else {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "no valid ids"))
        }
        guard await env.canPlayCatalog() else {
            return .failure(id: request.id, CLIErrorBody(
                .noSubscription, "no active Apple Music subscription", hint: "adding to the library needs a subscription"))
        }
        do {
            let sf = try await storefront(request)
            let force = request.bool("force")
            var items: [AppleMusicLibraryBatchAdd.Item] = []
            var authFailure: Int?
            for (kind, list) in [(AppleMusicWebAPI.LibraryAddKind.songs, songs), (.albums, albums)] where !list.isEmpty {
                if let st = authFailure {
                    // A token problem is never per-id: do not keep sending, but account for every id.
                    items += list.map { AppleMusicLibraryBatchAdd.Item(
                        id: $0, kind: kind,
                        outcome: .error(status: st, message: "not attempted (HTTP \(st), not authorized)"),
                        title: nil, artist: nil) }
                    continue
                }
                let r = try await AppleMusicLibraryBatchAdd.runPartial(
                    kind: kind, ids: list, storefront: sf, force: force, sender: sender, sleep: sleep)
                items += r.items
                authFailure = r.authFailure
            }
            let data = Self.addData(storefront: sf, items: items)
            if authFailure != nil {
                // Keep the per-id report: some ids may already have been added before the token failed.
                return .failure(id: request.id, Self.notAuthorizedBody(), data: data)
            }
            return .success(id: request.id, data: data)
        } catch {
            return map(error, request)
        }
    }

    static func addData(storefront: String, items: [AppleMusicLibraryBatchAdd.Item]) -> CLIJSONValue {
        var summary = (added: 0, already: 0, notFound: 0, errors: 0)
        let rows: [CLIJSONValue] = items.map { it in
            var o: [String: CLIJSONValue] = [
                "id": .string(it.id),
                "kind": .string(it.kind == .songs ? "song" : "album"),
                "outcome": .string(it.outcome.token),
            ]
            if let t = it.title { o["title"] = .string(t) }
            if let a = it.artist { o["artist"] = .string(a) }
            switch it.outcome {
            case .added: summary.added += 1
            case .alreadyInLibrary: summary.already += 1
            case .notFound: summary.notFound += 1
            case .error(let status, let message):
                summary.errors += 1
                o["httpStatus"] = .int(status)
                o["message"] = .string(message)
            }
            return .object(o)
        }
        return .object([
            "storefront": .string(storefront),
            "results": .array(rows),
            "summary": .object(["added": .int(summary.added), "alreadyInLibrary": .int(summary.already),
                                "notFound": .int(summary.notFound), "errors": .int(summary.errors)]),
        ])
    }

    // MARK: library.ensure

    /// One answer row of `library ensure`.
    struct EnsureRow: Equatable {
        var id: String
        var kind: String
        /// `present` · `added` · `not_found` · `error`
        var outcome: String
        var verified: Bool?
        var title: String?
        var artist: String?
        var httpStatus: Int?
        var message: String?

        var json: CLIJSONValue {
            var o: [String: CLIJSONValue] = ["id": .string(id), "kind": .string(kind), "outcome": .string(outcome)]
            if let verified { o["verified"] = .bool(verified) }
            if let title { o["title"] = .string(title) }
            if let artist { o["artist"] = .string(artist) }
            if let httpStatus { o["httpStatus"] = .int(httpStatus) }
            if let message { o["message"] = .string(message) }
            return .object(o)
        }
    }

    /// `library ensure`: `has` first, then add ONLY the ids not already in the library, then look the
    /// added ids up again so the answer is verified rather than assumed. Re-running is harmless.
    func ensure(_ request: CLIRequest) async -> CLIResponse {
        if let g = gate(request) { return g }
        if let v = validate(request) { return v }
        let (songs, albums) = ids(request)
        guard !songs.isEmpty || !albums.isEmpty else {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "no valid ids"))
        }
        guard await env.canPlayCatalog() else {
            return .failure(id: request.id, CLIErrorBody(
                .noSubscription, "no active Apple Music subscription", hint: "adding to the library needs a subscription"))
        }
        do {
            let sf = try await storefront(request)
            var rows: [EnsureRow] = []
            var authFailure: Int?
            for (kind, list, label) in [(AppleMusicWebAPI.LibraryAddKind.songs, songs, "song"),
                                        (.albums, albums, "album")] where !list.isEmpty {
                let lk = try await AppleMusicLibraryBatchAdd.lookup(kind: kind, ids: list, storefront: sf,
                                                                    sender: sender, sleep: sleep)
                var missing: [String] = []
                for id in list {
                    if let p = lk.presence[id] {
                        if p.inLibrary == true {
                            rows.append(EnsureRow(id: id, kind: label, outcome: "present", verified: nil,
                                                  title: p.title, artist: p.artist, httpStatus: nil, message: nil))
                        } else {
                            missing.append(id)   // not in the library (or unknown: adding is idempotent)
                        }
                    } else if let st = lk.failures[id] {
                        rows.append(EnsureRow(id: id, kind: label, outcome: "error", verified: nil, title: nil, artist: nil,
                                              httpStatus: st, message: "catalog lookup failed (HTTP \(st))"))
                    } else {
                        rows.append(EnsureRow(id: id, kind: label, outcome: "not_found", verified: nil, title: nil,
                                              artist: nil, httpStatus: nil, message: nil))
                    }
                }
                guard !missing.isEmpty else { continue }
                let r = try await AppleMusicLibraryBatchAdd.runPartial(
                    kind: kind, ids: missing, storefront: sf, force: false, sender: sender, sleep: sleep)
                // Re-check what was added: a 2xx is not proof that the library now holds it.
                let addedIds = r.items.filter { $0.outcome == .added }.map(\.id)
                var confirmed: Set<String> = []
                if !addedIds.isEmpty {
                    let check = try await AppleMusicLibraryBatchAdd.lookup(kind: kind, ids: addedIds, storefront: sf,
                                                                           sender: sender, sleep: sleep)
                    confirmed = Set(addedIds.filter { check.presence[$0]?.inLibrary == true })
                }
                for it in r.items {
                    switch it.outcome {
                    case .added where confirmed.contains(it.id):
                        rows.append(EnsureRow(id: it.id, kind: label, outcome: "added", verified: true,
                                              title: it.title, artist: it.artist, httpStatus: nil, message: nil))
                    case .added:
                        rows.append(EnsureRow(id: it.id, kind: label, outcome: "error", verified: false,
                                              title: it.title, artist: it.artist, httpStatus: nil,
                                              message: "sent to the library but not confirmed"))
                    case .alreadyInLibrary:
                        rows.append(EnsureRow(id: it.id, kind: label, outcome: "present", verified: nil,
                                              title: it.title, artist: it.artist, httpStatus: nil, message: nil))
                    case .notFound:
                        rows.append(EnsureRow(id: it.id, kind: label, outcome: "not_found", verified: nil,
                                              title: it.title, artist: it.artist, httpStatus: nil, message: nil))
                    case .error(let status, let message):
                        rows.append(EnsureRow(id: it.id, kind: label, outcome: "error", verified: nil,
                                              title: it.title, artist: it.artist, httpStatus: status, message: message))
                    }
                }
                authFailure = r.authFailure
                if authFailure != nil { break }
            }
            let data = Self.ensureData(storefront: sf, rows: rows)
            if authFailure != nil {
                return .failure(id: request.id, Self.notAuthorizedBody(), data: data)
            }
            return .success(id: request.id, data: data)
        } catch {
            return map(error, request)
        }
    }

    static func ensureData(storefront: String, rows: [EnsureRow]) -> CLIJSONValue {
        func count(_ outcome: String) -> Int { rows.filter { $0.outcome == outcome }.count }
        return .object([
            "storefront": .string(storefront),
            "results": .array(rows.map(\.json)),
            "summary": .object([
                "present": .int(count("present")), "added": .int(count("added")),
                "notFound": .int(count("not_found")), "errors": .int(count("error")),
            ]),
        ])
    }

    // MARK: library.has

    func has(_ request: CLIRequest) async -> CLIResponse {
        if let g = gate(request) { return g }
        if let v = validate(request) { return v }
        let (songs, albums) = ids(request)
        guard !songs.isEmpty || !albums.isEmpty else {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "no valid ids"))
        }
        do {
            let sf = try await storefront(request)
            var rows: [CLIJSONValue] = []
            for (kind, list, label) in [(AppleMusicWebAPI.LibraryAddKind.songs, songs, "song"),
                                        (.albums, albums, "album")] where !list.isEmpty {
                let lk = try await AppleMusicLibraryBatchAdd.lookup(kind: kind, ids: list, storefront: sf,
                                                                    sender: sender, sleep: sleep)
                for id in list {
                    var o: [String: CLIJSONValue] = ["id": .string(id), "kind": .string(label)]
                    if let p = lk.presence[id] {
                        o["found"] = .bool(true)
                        o["inLibrary"] = p.inLibrary.map { .bool($0) } ?? .null
                        if let t = p.title { o["title"] = .string(t) }
                        if let a = p.artist { o["artist"] = .string(a) }
                    } else if let st = lk.failures[id] {
                        o["found"] = .bool(false); o["inLibrary"] = .null
                        o["httpStatus"] = .int(st)
                        o["message"] = .string("catalog lookup failed (HTTP \(st))")
                    } else {
                        o["found"] = .bool(false); o["inLibrary"] = .bool(false)
                    }
                    rows.append(.object(o))
                }
            }
            return .success(id: request.id, data: .object(["storefront": .string(sf), "results": .array(rows)]))
        } catch {
            return map(error, request)
        }
    }

    // MARK: search

    static let maxSearchTermLength = 200

    func search(_ request: CLIRequest) async -> CLIResponse {
        if let g = gate(request) { return g }
        if let v = validate(request) { return v }
        guard let term = request.string("term"), !term.trimmingCharacters(in: .whitespaces).isEmpty,
              term.count <= Self.maxSearchTermLength else {
            return .failure(id: request.id, CLIErrorBody(.badRequest, "empty or over-long search term"))
        }
        let limit = min(max(request.int("limit") ?? 10, 1), 25)
        do {
            let sf = try await storefront(request)
            let (data, status) = try await sender.send(
                AppleMusicWebAPI.catalogSearchRequest(storefront: sf, term: term, limit: limit))
            switch status {
            case 200...299: break
            case 401, 403: throw PlaylistWriteBackError.notAuthorized
            default: throw StreamingError.http(status)
            }
            let rows = AppleMusicWebAPI.parseCatalogSongs(data).prefix(limit).map { c -> CLIJSONValue in
                .object(["id": .string(c.id), "title": .string(c.title), "artist": .string(c.artist),
                         "album": c.album.map { .string($0) } ?? .null,
                         "durationSeconds": c.durationSec.map { .int(Int($0.rounded())) } ?? .null])
            }
            return .success(id: request.id, data: .object([
                "storefront": .string(sf), "term": .string(term), "results": .array(Array(rows))]))
        } catch {
            return map(error, request)
        }
    }

    // MARK: status

    func status(_ request: CLIRequest) async -> CLIResponse {
        let auth = env.authorization()
        let canPlay = auth == "authorized" ? await env.canPlayCatalog() : false
        var sf: CLIJSONValue = .null
        if auth == "authorized", sender.canSend, let s = try? await storefront(CLIRequest(command: "status")) {
            sf = .string(s)
        }
        var rip: CLIJSONValue = .null
        let target = env.ripServer()
        let url = target?.url.isEmpty == false ? target!.url : Self.defaultRipURL
        let health = await env.ripHealth(url, target?.token ?? "")
        if target != nil || health.reachable {
            // The token is deliberately absent from this object.
            rip = .object(["url": .string(url), "reachable": .bool(health.reachable), "ok": .bool(health.ok)])
        }
        return .success(id: request.id, data: .object([
            "agent": .object(["reachable": .bool(true), "mode": .string(env.agentMode()),
                              "version": .string(Self.agentBuild.version), "build": .string(Self.agentBuild.build)]),
            "appleMusic": .object(["enabled": .bool(env.appleMusicEnabled()), "authorization": .string(auth),
                                   "canPlayCatalog": .bool(canPlay), "storefront": sf]),
            "ripServer": rip,
        ]))
    }

    static var agentBuild: CLIBuildInfo { CLIBuildInfo.from(Bundle.main.infoDictionary) }
}
