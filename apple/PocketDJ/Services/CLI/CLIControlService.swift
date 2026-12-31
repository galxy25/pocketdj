import Foundation

// ============================================================================
// MARK: - Control commands: validation, dispatch and error mapping (platform-neutral)
// ============================================================================
//
// The CLI control surface (playback, catalog, rips, collections, settings, app). This file holds
// every decision: it RE-VALIDATES each raw request (a request can come from anywhere, not only from
// the tool), maps failures to typed codes, and shapes responses. It never touches a store itself:
// the full app plugs in `CLIControlBackend` (CLIControlBackendLive) and the headless agent plugs in
// nothing, so each handler either answers from the agent's own state or says `app_required`.

/// A request argument that is malformed (the message is shown to the caller).
struct CLIArgError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// What a playback request resolves to, after validation.
enum CLIPlayTarget: Equatable {
    case resume
    case songs([String])
    case appleMusicIds([String])
    case album(String)
    case playlist(String)
    case pocket(String)
    case collection(kind: String, id: String)
}

enum CLITransportOp: String { case toggle, next, previous }

/// A failure the backend reports. The service maps it to the wire error.
enum CLIControlFailure: Error, Equatable {
    case notFound(String, hint: String?)
    case busy(String)
    case setupIncomplete
    case nothingPlaying
    case invalid(String)
    case unavailable(String)

    /// Map the app's intent errors (the same sentences Siri speaks) to control failures.
    static func from(_ error: Error) -> CLIControlFailure {
        if let f = error as? CLIControlFailure { return f }
        // A file the import path refuses: the caller's input is wrong, so it is a usage error (exit 2).
        if let f = error as? CollectionImportError { return .invalid(f.errorDescription ?? "can't import this file") }
        switch error as? PocketDJIntentError {
        case .setupIncomplete?: return .setupIncomplete
        case .songNotFound?, .playlistNotFound?, .pocketNotFound?, .collectionNotFound?:
            return .notFound(text(error), hint: "run `pocketdj library ensure` for Apple Music songs, then reindex, or check the id")
        case .mixTogetherActive?: return .busy("a Mix Together session owns the audio")
        case .noPocketFits?: return .unavailable("nothing playable fits right now")
        case .emptyCollection?: return .invalid(text(error))
        case .some(let e): return .unavailable(text(e))
        case nil: return .unavailable(error.localizedDescription)
        }
    }

    /// The sentence the app shows for an intent error (never the enum case name).
    private static func text(_ error: Error) -> String {
        if let e = error as? PocketDJIntentError { return String(localized: e.localizedStringResource) }
        return error.localizedDescription
    }

    var body: CLIErrorBody {
        switch self {
        case .notFound(let m, let hint): return CLIErrorBody(.notFound, m, hint: hint)
        case .busy(let m): return CLIErrorBody(.busy, m, hint: "stop the other session, then try again")
        case .setupIncomplete:
            return CLIErrorBody(.setupIncomplete, "finish setting up PocketDJ in the app first",
                                hint: "open PocketDJ once and finish first-run setup (it is not bypassed)")
        case .nothingPlaying:
            return CLIErrorBody(.notFound, "nothing is playing", hint: "use `pocketdj playback play --song ID` first")
        case .invalid(let m): return CLIErrorBody(.badRequest, m)
        case .unavailable(let m): return CLIErrorBody(.internalError, m)
        }
    }
}

/// The full app's side of the control commands. Main-actor: it wraps stores that are.
@MainActor
protocol CLIControlBackend: AnyObject {
    /// `app` block of `status`: onboarding, GUI session, screen lock.
    func appFacts() -> CLIJSONValue
    /// `playback now-playing` data (the full shape, live).
    func nowPlaying() -> CLIJSONValue
    /// Starts a target (`started`, `name`, `trackCount`). Throws `CLIControlFailure` mappable errors.
    func play(_ target: CLIPlayTarget, shuffle: Bool) async throws -> CLIJSONValue
    /// Resume a held / paused session. Returns whether anything changed.
    func resume() async throws -> Bool
    func pause() async throws -> Bool
    func transport(_ op: CLITransportOp) throws -> CLIJSONValue
    func enqueue(songIds: [String], appleMusic: Bool, next: Bool) throws -> (queued: [String], missing: [String])
    func catalogSearch(term: String, limit: Int) -> [CLIJSONValue]
    func collections(kind: String?) -> [CLIJSONValue]
    func addSongs(collectionId: String, songIds: [String], appleMusic: Bool) async throws -> [CLIJSONValue]
    /// Import a playlist or pocket file (the one import path). Returns the outcome as JSON.
    func importCollection(data: Data, keepBoth: Bool) async throws -> CLIJSONValue
    /// Import with a resolution (merge, replace, keep both, or plain). A backend that only knows `keepBoth` gets the
    /// default below: plain and merge/replace both mean "no keep both".
    func importCollection(data: Data, resolve: CollectionImportResolve) async throws -> CLIJSONValue
    /// Undo of a stored version or a merge (the `undo` key a resolved import reports). Nothing is written when it is not found.
    func undoCollection(key: String) throws -> CLIJSONValue
    func settingGet(key: String) -> CLIJSONValue
    func settingSet(key: String, value: CLIJSONValue) -> (old: CLIJSONValue, new: CLIJSONValue)
    func openTab(_ tab: String) -> CLIJSONValue
    func quit(force: Bool) throws -> CLIJSONValue
    func authorizeMusic() -> CLIJSONValue
}

extension CLIControlBackend {
    func importCollection(data: Data, resolve: CollectionImportResolve) async throws -> CLIJSONValue {
        try await importCollection(data: data, keepBoth: resolve == .keepBoth)
    }

    /// A backend without undo (a test double) answers that it is not in this build.
    func undoCollection(key: String) throws -> CLIJSONValue {
        .object(["outcome": .string("not_in_this_build")])
    }
}

/// Rips run on the rip server. The full app uses `RipsStore` (so its UI tracks the jobs); the
/// headless agent calls the server directly with the same decoding.
@MainActor
protocol CLIRipBackend: AnyObject {
    func queue(songIds: [String], appleMusicIds: [String], title: String?, artist: String?) async -> [CLIJSONValue]
    func status(jobIds: [String]) async -> [CLIJSONValue]
    /// nil when this process cannot know the jobs (headless): the request is handed to the full app.
    func songJobs(songIds: [String]) -> [CLIJSONValue]?
}

@MainActor
final class CLIControlService {
    /// Resolved on EVERY request (not once at registration): the full app's stores do not exist yet
    /// when the handlers are registered in `PocketDJApp.init`. nil = full-app commands answer
    /// `app_required` (the headless agent).
    private let resolveBackend: () -> CLIControlBackend?
    private let resolveRips: () -> CLIRipBackend?
    private var backend: CLIControlBackend? { resolveBackend() }
    private var rips: CLIRipBackend? { resolveRips() }
    /// Headless `playback now-playing` answers from the last published snapshot.
    private let snapshot: () -> CLIJSONValue

    init(resolveBackend: @escaping () -> CLIControlBackend?,
         resolveRips: @escaping () -> CLIRipBackend?,
         snapshot: @escaping () -> CLIJSONValue) {
        self.resolveBackend = resolveBackend
        self.resolveRips = resolveRips
        self.snapshot = snapshot
    }

    /// Fixed backends (tests and any caller that already has them).
    convenience init(backend: CLIControlBackend?, rips: CLIRipBackend?, snapshot: @escaping () -> CLIJSONValue) {
        self.init(resolveBackend: { backend }, resolveRips: { rips }, snapshot: snapshot)
    }

    typealias Handler = (CLIRequest) async -> CLIResponse

    /// Every control-surface wire command this service can answer, keyed by wire name. The
    /// bootstrap registers each of them (in headless mode `needsFullApp` ones become stubs instead).
    func handlers() -> [String: Handler] {
        [
            "playback.now-playing": { [self] in self.nowPlaying($0) },
            "playback.play": { [self] in await self.play($0) },
            "playback.pause": { [self] in await self.pause($0) },
            "playback.toggle": { [self] in self.transport(.toggle, $0) },
            "playback.next": { [self] in self.transport(.next, $0) },
            "playback.previous": { [self] in self.transport(.previous, $0) },
            "playback.enqueue": { [self] in self.enqueue($0) },
            "catalog.find": { [self] in self.catalogFind($0) },
            "rip.queue": { [self] in await self.ripQueue($0) },
            "rip.status": { [self] in await self.ripStatus($0) },
            "collections.list": { [self] in self.collectionsList($0) },
            "collections.add": { [self] in await self.collectionsAdd($0) },
            "collections.import": { [self] in await self.collectionsImport($0) },
            "collections.undo": { [self] in await self.collectionsUndo($0) },
            "settings.get": { [self] in self.settingsGet($0) },
            "settings.set": { [self] in self.settingsSet($0) },
            "app.open": { [self] in self.appOpen($0) },
            "app.quit": { [self] in self.appQuit($0) },
            "app.authorize-music": { [self] in self.authorizeMusic($0) },
        ]
    }

    // MARK: Helpers

    static func ok(_ id: String, _ data: CLIJSONValue) -> CLIResponse { .success(id: id, data: data) }
    static func fail(_ id: String, _ f: CLIControlFailure) -> CLIResponse { .failure(id: id, f.body) }
    static func bad(_ id: String, _ message: String) -> CLIResponse {
        .failure(id: id, CLIErrorBody(.badRequest, message))
    }
    static func needsApp(_ id: String) -> CLIResponse {
        .failure(id: id, CLIErrorBody(.appRequired, "starting PocketDJ; retrying",
                                      hint: "PocketDJ's full app is needed for this command"),
                 data: .object(["handOver": .string("pending")]))
    }

    /// The validated id list of `key`, or a message.
    static func idList(_ req: CLIRequest, _ key: String, apple: Bool) -> Result<[String], CLIArgError> {
        let ids = req.strings(key)
        guard (req.args[key]?.arrayValue ?? []).count == ids.count else { return .failure(CLIArgError("\(key) must be a list of strings")) }
        guard ids.count <= ControlArgs.maxIDs else { return .failure(CLIArgError("at most \(ControlArgs.maxIDs) ids per call")) }
        for id in ids where !(apple ? CLIIDInput.isValidID(id) : ControlArgs.isPocketId(id)) {
            return .failure(CLIArgError("'\(id.prefix(40))' is not a valid \(apple ? "Apple Music" : "PocketDJ") id"))
        }
        return .success(ids)
    }

    // MARK: playback

    private func nowPlaying(_ req: CLIRequest) -> CLIResponse {
        if let backend { return Self.ok(req.id, backend.nowPlaying()) }
        return Self.ok(req.id, snapshot())
    }

    private func play(_ req: CLIRequest) async -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        let target: CLIPlayTarget
        do { target = try Self.playTarget(req) } catch let m as CLIArgError { return Self.bad(req.id, m.message) } catch { return Self.bad(req.id, "\(error)") }
        do {
            let data = try await backend.play(target, shuffle: req.bool("shuffle"))
            return Self.ok(req.id, data)
        } catch { return Self.fail(req.id, .from(error)) }
    }

    /// Validates a `playback.play` request into a target. Exposed for tests.
    static func playTarget(_ req: CLIRequest) throws -> CLIPlayTarget {
        switch req.string("mode") ?? "" {
        case "resume": return .resume
        case "songs":
            switch idList(req, "ids", apple: false) {
            case .success(let ids) where !ids.isEmpty: return .songs(ids)
            case .success: throw CLIArgError("no song ids")
            case .failure(let m): throw m
            }
        case "appleMusicIds":
            switch idList(req, "ids", apple: true) {
            case .success(let ids) where !ids.isEmpty: return .appleMusicIds(ids)
            case .success: throw CLIArgError("no Apple Music ids")
            case .failure(let m): throw m
            }
        case "album", "playlist", "pocket":
            guard let id = req.string("id"), ControlArgs.isPocketId(id) else { throw CLIArgError("the id is not valid") }
            switch req.string("mode") {
            case "album"?: return .album(id)
            case "playlist"?: return .playlist(id)
            default: return .pocket(id)
            }
        case "collection":
            guard let kind = req.string("kind"), ["playlist", "pocket"].contains(kind),
                  let id = req.string("id"), ControlArgs.isPocketId(id) else { throw CLIArgError("the collection is not valid") }
            return .collection(kind: kind, id: id)
        default:
            throw CLIArgError("unknown play mode")
        }
    }

    private func pause(_ req: CLIRequest) async -> CLIResponse {
        guard let backend else { return Self.ok(req.id, .object(["changed": .bool(false)])) }
        do { return Self.ok(req.id, .object(["changed": .bool(try await backend.pause())])) }
        catch { return Self.fail(req.id, .from(error)) }
    }

    private func transport(_ op: CLITransportOp, _ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        do { return Self.ok(req.id, try backend.transport(op)) } catch { return Self.fail(req.id, .from(error)) }
    }

    private func enqueue(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        let apple: Bool
        switch req.string("kind") {
        case "song"?: apple = false
        case "appleMusic"?: apple = true
        default: return Self.bad(req.id, "kind must be song or appleMusic")
        }
        switch Self.idList(req, "ids", apple: apple) {
        case .failure(let m): return Self.bad(req.id, m.message)
        case .success(let ids):
            guard !ids.isEmpty else { return Self.bad(req.id, "no ids") }
            do {
                let r = try backend.enqueue(songIds: ids, appleMusic: apple, next: req.bool("next"))
                return Self.ok(req.id, .object(["queued": ControlArgs.jsonStrings(r.queued), "missing": ControlArgs.jsonStrings(r.missing)]))
            } catch { return Self.fail(req.id, .from(error)) }
        }
    }

    // MARK: catalog

    private func catalogFind(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        guard let term = req.string("term"), !term.isEmpty, term.count <= 200 else { return Self.bad(req.id, "the search term must be 1 to 200 characters") }
        guard let limit = req.int("limit"), (1...25).contains(limit) else { return Self.bad(req.id, "limit must be 1..25") }
        return Self.ok(req.id, .object(["results": .array(backend.catalogSearch(term: term, limit: limit))]))
    }

    // MARK: rips

    private func ripQueue(_ req: CLIRequest) async -> CLIResponse {
        guard let rips else { return Self.bad(req.id, "rips are not available") }
        switch Self.idList(req, "songs", apple: false) {
        case .failure(let m): return Self.bad(req.id, m.message)
        case .success(let songs):
            guard !songs.isEmpty else { return Self.bad(req.id, "no songs") }
            var apple: [String] = []
            if req.args["appleMusicIds"] != nil {
                switch Self.idList(req, "appleMusicIds", apple: true) {
                case .failure(let m): return Self.bad(req.id, m.message)
                case .success(let a):
                    guard a.count == songs.count else { return Self.bad(req.id, "appleMusicIds must match songs one for one") }
                    apple = a
                }
            }
            let title = req.string("title"), artist = req.string("artist")
            if (title?.count ?? 0) > 300 || (artist?.count ?? 0) > 300 { return Self.bad(req.id, "title and artist are limited to 300 characters") }
            let results = await rips.queue(songIds: songs, appleMusicIds: apple, title: title, artist: artist)
            return Self.ok(req.id, .object(["results": .array(results)]))
        }
    }

    private func ripStatus(_ req: CLIRequest) async -> CLIResponse {
        if let jobs = req.args["jobs"] {
            guard case .array = jobs else { return Self.bad(req.id, "jobs must be a list") }
            switch Self.idList(req, "jobs", apple: false) {
            case .failure(let m): return Self.bad(req.id, m.message)
            case .success(let ids):
                guard let rips else { return Self.bad(req.id, "rips are not available") }
                return Self.ok(req.id, .object(["jobs": .array(await rips.status(jobIds: ids))]))
            }
        }
        switch Self.idList(req, "songs", apple: false) {
        case .failure(let m): return Self.bad(req.id, m.message)
        case .success(let songs):
            // A song's job lives in the app's rips store; the headless agent cannot see it and answers
            // nil, which hands the request over to the full app (never an empty "no job").
            guard let rips, let jobs = rips.songJobs(songIds: songs) else { return Self.needsApp(req.id) }
            return Self.ok(req.id, .object(["jobs": .array(jobs)]))
        }
    }

    // MARK: collections

    private func collectionsList(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        let kind = req.string("kind")
        if let kind, !["playlist", "pocket"].contains(kind) { return Self.bad(req.id, "kind must be playlist or pocket") }
        return Self.ok(req.id, .object(["collections": .array(backend.collections(kind: kind))]))
    }

    private func collectionsAdd(_ req: CLIRequest) async -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        guard let collection = req.string("collection"),
              collection.hasPrefix("playlist:") || collection.hasPrefix("pocket:") else {
            return Self.bad(req.id, "collection must be playlist:ID or pocket:ID")
        }
        let apple = req.string("kind") == "appleMusic"
        switch Self.idList(req, "ids", apple: apple) {
        case .failure(let m): return Self.bad(req.id, m.message)
        case .success(let ids):
            guard !ids.isEmpty else { return Self.bad(req.id, "no songs") }
            do { return Self.ok(req.id, .object(["results": .array(try await backend.addSongs(collectionId: collection, songIds: ids, appleMusic: apple))])) }
            catch { return Self.fail(req.id, .from(error)) }
        }
    }

    private func collectionsImport(_ req: CLIRequest) async -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        guard let b64 = req.string("bytes"), let data = Data(base64Encoded: b64) else {
            return Self.bad(req.id, "bytes must be the file's content, base64")
        }
        guard data.count <= CollectionImportLimits.maxBytes else {
            return Self.bad(req.id, CollectionImportLimits.tooLargeMessage)
        }
        guard let resolve = CollectionImportResolve.from(req) else {
            return Self.bad(req.id, "resolve must be merge, replace or keepBoth")
        }
        if resolve == .merge || resolve == .replace, !CollectionsStore.versionActionsEnabled {
            // Refused before anything is read from the store: nothing is written.
            return Self.bad(req.id, "--merge and --replace are not in this build yet; nothing was written. Use --keep-both or a plain import.")
        }
        if resolve == .replace, CollectionFileKind.of(data) == .collectionsJSON {
            return Self.bad(req.id, "--replace does not apply to a collections file: it merges by id, so use --merge or no flag")
        }
        do { return Self.ok(req.id, try await backend.importCollection(data: data, resolve: resolve)) }
        catch { return Self.fail(req.id, .from(error)) }
    }

    private func collectionsUndo(_ req: CLIRequest) async -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        guard let key = req.string("undo"), !key.isEmpty else { return Self.bad(req.id, "undo must be the undo key a resolved import reported") }
        guard CollectionsStore.versionActionsEnabled else {
            return Self.bad(req.id, "undo is not in this build yet; nothing was written.")
        }
        do { return Self.ok(req.id, try backend.undoCollection(key: key)) }
        catch { return Self.fail(req.id, .from(error)) }
    }

    // MARK: settings

    /// Every key must be on the allowlist, checked here AND in the tool (the agent never trusts it).
    private func settingsGet(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        let keys = req.strings("keys")
        for k in keys { if let why = CLISettingsAllowlist.refusal(for: k) { return Self.bad(req.id, why) } }
        let wanted = keys.isEmpty ? CLISettingsAllowlist.keys : keys
        var out: [String: CLIJSONValue] = [:]
        for k in wanted { out[k] = backend.settingGet(key: k) }
        return Self.ok(req.id, .object(["settings": .object(out)]))
    }

    private func settingsSet(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        guard let key = req.string("key") else { return Self.bad(req.id, "key is required") }
        guard let spec = CLISettingsAllowlist.spec(for: key), CLISettingsAllowlist.refusal(for: key) == nil else {
            return Self.bad(req.id, CLISettingsAllowlist.refusal(for: key) ?? "unknown setting")
        }
        guard let raw = req.args["value"] else { return Self.bad(req.id, "value is required") }
        switch CLISettingsAllowlist.coerce(raw, for: spec) {
        case .failure(let e): return Self.bad(req.id, e.message)
        case .success(let value):
            let r = backend.settingSet(key: key, value: value)
            return Self.ok(req.id, .object(["key": .string(key), "old": r.old, "new": r.new]))
        }
    }

    // MARK: app

    private func appOpen(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        let tab = req.string("tab") ?? AppTab.browser.rawValue
        guard AppTab(rawValue: tab) != nil else { return Self.bad(req.id, "unknown tab '\(tab)'") }
        return Self.ok(req.id, backend.openTab(tab))
    }

    private func appQuit(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.ok(req.id, .object(["quitting": .bool(true), "wasPlaying": .bool(false)])) }
        do { return Self.ok(req.id, try backend.quit(force: req.bool("force"))) } catch { return Self.fail(req.id, .from(error)) }
    }

    private func authorizeMusic(_ req: CLIRequest) -> CLIResponse {
        guard let backend else { return Self.needsApp(req.id) }
        return Self.ok(req.id, backend.authorizeMusic())
    }
}

