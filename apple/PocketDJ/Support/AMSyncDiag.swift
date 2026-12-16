import Foundation
import Observation
#if canImport(MusicKit)
import MusicKit
#endif

// Apple Music sync + write-back diagnostics (Levi, 2026-12-15): his iPhone showed an Apple Music
// "acknowledge the privacy terms" error while ♥ favorites synced, and the remote diag logs held
// NOTHING about favorites / write-back, so it could not be seen. Everything here rides ONE lane,
// `[amsync]`, through the normal DiagLog pipeline (TestFlight/DEBUG only, remote-requestable).
//
// WHAT IS LOGGED: operation, song id, catalog-id presence, owner-gate state, HTTP status, error
// domain/code/type + the full underlying-error chain, queue sizes/retries, MusicKit auth state and
// subscription capabilities at failure.
// WHAT IS NEVER LOGGED: the Music User Token, the developer token, request/response HEADERS, or a
// URL query (ids ride in the query; only a count is logged). Every message additionally goes
// through `DiagRedactor.scrub` (JWTs, key=value credentials, long opaque blobs, emails).

// MARK: - Error classification

enum AMSyncErrorKind: String, Equatable, Sendable {
    /// Apple Music wants the user to accept its privacy notice (MusicKit enum case OR HTTP 403 body).
    case privacyAcknowledgement = "privacy-ack"
    /// 401 / MusicKit not authorized / user token revoked / not signed in.
    case auth
    /// 429 / Retry-After.
    case rateLimited = "rate-limited"
    /// Offline / timeout / connection lost.
    case network
    /// Any other HTTP 4xx/5xx.
    case http
    case other
}

struct AMSyncClassification: Equatable {
    var kind: AMSyncErrorKind
    var status: Int?
    /// `domain#code` of the top-level error.
    var summary: String
    /// Every link of the underlying-error chain, `a#1 > b#2 > …` (NSUnderlyingErrorKey + MusicKit
    /// enum case names), scrubbed.
    var chain: String
}

/// Thrown (instead of a bare 403 status) by the web senders when Apple reports the privacy notice
/// is unacknowledged, so every caller — which already propagates throws — keeps the work QUEUED.
struct AMSyncPrivacyAcknowledgementRequired: Error, LocalizedError, CustomStringConvertible {
    static let message = "Apple Music needs you to accept its privacy notice. Open the Music app, accept it, then come back."
    var errorDescription: String? { Self.message }
    var description: String { Self.message }
}

enum AMSyncDiag {
    // MARK: Test seams

    /// Where finished lines go. Tests capture here; production writes to DiagLog on the main actor.
    nonisolated(unsafe) static var sink: @Sendable (_ category: String, _ message: String) -> Void = { c, m in
        Task { @MainActor in DiagLog.shared.log(c, m) }
    }
    /// `auth=… sub=…` fragment appended to failures. Async because `MusicSubscription.current` is.
    nonisolated(unsafe) static var stateProvider: @Sendable () async -> String = { await defaultState() }

    static let lane = "amsync"
    static let maxLine = 700

    // MARK: Classification (pure)

    /// Apple's 403 for an unacknowledged privacy notice. The exact body text is not documented, so
    /// match loosely and CASE-INSENSITIVELY on "privacy" together with an acknowledge/accept/terms
    /// word. 403 alone is NOT enough — a plain forbidden (missing entitlement, no subscription)
    /// must not be reported as a privacy notice.
    static func isPrivacyAcknowledgement(status: Int, body: Data) -> Bool {
        guard status == 403 else { return false }
        return isPrivacyText(String(decoding: body.prefix(4_096), as: UTF8.self))
    }

    static func isPrivacyText(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("privacy") && (t.contains("acknowledg") || t.contains("accept") || t.contains("terms"))
    }

    /// True when ANY link of the error chain is the MusicKit privacy case (token request or
    /// subscription flavour), our own thrown marker, or a MusicDataRequest 403 carrying the notice.
    static func isPrivacyAcknowledgement(_ error: Error) -> Bool {
        for link in chainLinks(error) {
            if link is AMSyncPrivacyAcknowledgementRequired { return true }
            #if canImport(MusicKit)
            if let e = link as? MusicTokenRequestError, e == .privacyAcknowledgementRequired { return true }
            if let e = link as? MusicSubscription.Error, e == .privacyAcknowledgementRequired { return true }
            if let e = link as? MusicDataRequest.Error, e.status == 403,
               isPrivacyText([e.title, e.detailText].joined(separator: " ")) { return true }
            #endif
            // Raw enum-case text survives bridging into NSError (`MusicKit.MusicTokenRequestError`
            // code N) on some paths — fall back to the descriptions.
            let ns = link as NSError
            if ns.domain.contains("MusicKit"), ns.localizedDescription.lowercased().contains("privacy") { return true }
            if ns.localizedDescription.lowercased().contains("privacyacknowledgement") { return true }
        }
        return false
    }

    static func classify(_ error: Error, status: Int? = nil) -> AMSyncClassification {
        let links = chainLinks(error)
        var st = status
        #if canImport(MusicKit)
        if st == nil, let e = links.compactMap({ $0 as? MusicDataRequest.Error }).first { st = e.status }
        #endif
        let top = error as NSError
        let kind: AMSyncErrorKind
        if isPrivacyAcknowledgement(error) {
            kind = .privacyAcknowledgement
        } else if st == 429 {
            kind = .rateLimited
        } else if st == 401 || st == 403 || links.contains(where: isAuthLink) {
            kind = .auth
        } else if links.contains(where: isNetworkLink) {
            kind = .network
        } else if let s = st, s >= 400 {
            kind = .http
        } else {
            kind = .other
        }
        return AMSyncClassification(kind: kind, status: st,
                                    summary: "\(top.domain)#\(top.code)", chain: chainText(error))
    }

    static func classify(status: Int, body: Data) -> AMSyncClassification {
        let kind: AMSyncErrorKind
        if isPrivacyAcknowledgement(status: status, body: body) { kind = .privacyAcknowledgement }
        else if status == 429 { kind = .rateLimited }
        else if status == 401 || status == 403 { kind = .auth }
        else if status >= 400 { kind = .http }
        else { kind = .other }
        return AMSyncClassification(kind: kind, status: status, summary: "http#\(status)", chain: "")
    }

    private static func isAuthLink(_ e: Error) -> Bool {
        #if canImport(MusicKit)
        if let t = e as? MusicTokenRequestError {
            switch t {
            case .permissionDenied, .userTokenRevoked, .userNotSignedIn, .userTokenRequestFailed,
                 .developerTokenRequestFailed: return true
            default: return false
            }
        }
        if let w = e as? PlaylistWriteBackError, case .notAuthorized = w { return true }
        #endif
        return false
    }

    private static func isNetworkLink(_ e: Error) -> Bool {
        let ns = e as NSError
        return ns.domain == NSURLErrorDomain
    }

    /// The error, then each NSUnderlyingErrorKey / MusicKit-source link, bounded.
    static func chainLinks(_ error: Error) -> [Error] {
        var out: [Error] = [error]
        var cur = error as NSError
        while out.count < 8, let u = cur.userInfo[NSUnderlyingErrorKey] as? NSError {
            out.append(u); cur = u
        }
        return out
    }

    /// `domain#code(type): description > …` — type is the Swift type name for Swift enums so the
    /// MusicKit case (`MusicTokenRequestError.privacyAcknowledgementRequired`) is readable.
    static func chainText(_ error: Error) -> String {
        chainLinks(error).map { link -> String in
            let ns = link as NSError
            var s = "\(ns.domain)#\(ns.code)"
            let typeName = String(describing: type(of: link))
            if !typeName.hasPrefix("NS") { s += "(\(typeName).\(String(describing: link).prefix(80)))" }
            // userInfo keys + short string values (NSLocalizedDescription etc.): "An unknown error
            // occurred" must never be the only record. Underlying links are logged separately.
            let info = ns.userInfo.filter { $0.key != NSUnderlyingErrorKey }
                .map { "\($0.key)=\(String(describing: $0.value).prefix(120))" }.sorted().prefix(8)
            if !info.isEmpty { s += "{\(info.joined(separator: ";"))}" }
            #if canImport(MusicKit)
            if let e = link as? MusicDataRequest.Error {
                s += "[status=\(e.status) code=\(e.code) title=\(e.title.prefix(60)) detail=\(e.detailText.prefix(120))]"
            }
            #endif
            return s
        }.joined(separator: " > ")
    }

    // MARK: Operation naming (pure)

    /// Operation label from a Web-API request. Path ONLY — never headers, never the query.
    static func operation(for request: URLRequest) -> String {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        switch (method, true) {
        case ("POST", path.hasSuffix("/me/favorites")): return "favorites-add"
        case ("PUT", path.contains("/me/ratings/")): return "rating-love"
        case ("DELETE", path.contains("/me/ratings/")): return "rating-remove"
        case ("GET", path.contains("/me/ratings")): return "ratings-pull"
        case ("POST", path.hasSuffix("/me/library")): return "library-add"
        case ("POST", path.hasSuffix("/tracks") && path.contains("/library/playlists/")): return "playlist-add"
        case ("PUT", path.contains("/library/playlists/")): return "playlist-edit"
        case ("POST", path.hasSuffix("/library/playlists")): return "playlist-create"
        case ("GET", path.contains("/library/playlists")): return "playlist-read"
        case ("GET", path.contains("/storefront")): return "storefront"
        case ("GET", path.contains("/search")): return "catalog-search"
        default: return "\(method.lowercased())-other"
        }
    }

    /// Number of ids a request carries (query or body) — a count, never the values.
    static func idCount(_ request: URLRequest) -> Int {
        guard let url = request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return 0 }
        return items.first(where: { $0.name.hasPrefix("ids") })?.value?.split(separator: ",").count ?? 0
    }

    static func isWrite(_ request: URLRequest) -> Bool { (request.httpMethod ?? "GET") != "GET" }

    // MARK: Streak (drives the incident classifier: repeated failures)

    nonisolated(unsafe) private static var streak = 0
    private static let streakLock = NSLock()
    static func noteSuccess() { streakLock.lock(); streak = 0; streakLock.unlock() }
    @discardableResult static func noteFailure() -> Int {
        streakLock.lock(); defer { streakLock.unlock() }
        streak += 1; return streak
    }
    static func resetStreak() { noteSuccess() }

    // MARK: Emit

    /// `field=value` pairs, scrubbed + capped. Values containing spaces are fine (last wins in
    /// the classifier's `field` reader only for simple tokens, so keep error text LAST).
    static func emit(_ message: String) {
        sink(lane, DiagRedactor.scrub(message, max: maxLine))
    }

    /// An attempt to talk to Apple Music (writes always; reads only when `force`).
    static func attempt(op: String, song: String? = nil, catalogIdPresent: Bool? = nil,
                        ownerGate: String? = nil, count: Int? = nil, queue: Int? = nil, attempts: Int? = nil) {
        var parts = ["attempt op=\(op)"]
        if let song { parts.append("song=\(song)") }
        if let p = catalogIdPresent { parts.append("catalogId=\(p ? "yes" : "no")") }
        if let g = ownerGate { parts.append("owner=\(g)") }
        if let c = count { parts.append("ids=\(c)") }
        if let q = queue { parts.append("queue=\(q)") }
        if let a = attempts { parts.append("attempts=\(a)") }
        emit(parts.joined(separator: " "))
    }

    static func ok(op: String, status: Int? = nil, detail: String? = nil) {
        noteSuccess()
        var s = "ok op=\(op)"
        if let status { s += " status=\(status)" }
        if let detail { s += " \(detail)" }
        emit(s)
    }

    /// A failure with the full chain + auth/subscription state. Returns the classification so the
    /// caller can react (raise the privacy notice, hold the queue).
    @discardableResult
    static func failed(op: String, error: Error, status: Int? = nil, song: String? = nil,
                       queue: Int? = nil, attempts: Int? = nil, willRetry: Bool? = nil,
                       incident: Bool = true) -> AMSyncClassification {
        let c = classify(error, status: status)
        report(op: op, c: c, song: song, queue: queue, attempts: attempts, willRetry: willRetry, incident: incident)
        return c
    }

    @discardableResult
    static func failed(op: String, status: Int, body: Data, song: String? = nil, queue: Int? = nil,
                       attempts: Int? = nil, willRetry: Bool? = nil) -> AMSyncClassification {
        let c = classify(status: status, body: body)
        report(op: op, c: c, song: song, queue: queue, attempts: attempts, willRetry: willRetry,
               bodyHint: String(decoding: body.prefix(200), as: UTF8.self))
        return c
    }

    private static func report(op: String, c: AMSyncClassification, song: String?, queue: Int?,
                               attempts: Int?, willRetry: Bool?, bodyHint: String? = nil, incident: Bool = true) {
        let n = incident ? noteFailure() : 0
        if c.kind == .privacyAcknowledgement {
            Task { @MainActor in AMSyncNotice.shared.raise() }
        }
        var parts = ["\(incident ? "fail" : "failq") op=\(op)", "kind=\(c.kind.rawValue)", "streak=\(n)"]
        if let s = c.status { parts.append("status=\(s)") }
        if let song { parts.append("song=\(song)") }
        if let q = queue { parts.append("queue=\(q)") }
        if let a = attempts { parts.append("attempts=\(a)") }
        if let r = willRetry { parts.append("retry=\(r ? "yes" : "no")") }
        parts.append("err=\(c.summary)")
        if !c.chain.isEmpty { parts.append("chain=\(c.chain)") }
        if let h = bodyHint, !h.isEmpty { parts.append("body=\(h.replacingOccurrences(of: "\n", with: " "))") }
        let head = parts.joined(separator: " ")
        Task {
            let state = await stateProvider()
            emit("\(head) \(state)")
        }
    }

    // MARK: Auth / subscription snapshot

    static func authorizationText() -> String {
        #if canImport(MusicKit)
        return MusicAuthorization.currentStatus.rawValue
        #else
        return "n/a"
        #endif
    }

    static func defaultState() async -> String {
        #if canImport(MusicKit)
        let auth = MusicAuthorization.currentStatus.rawValue
        var s = "auth=\(auth)"
        if let sub = try? await MusicSubscription.current {
            s += " sub=play:\(sub.canPlayCatalogContent ? 1 : 0),become:\(sub.canBecomeSubscriber ? 1 : 0),cloud:\(sub.hasCloudLibraryEnabled ? 1 : 0)"
        } else {
            s += " sub=unavailable"
        }
        return s
        #else
        return "auth=n/a"
        #endif
    }
}

// MARK: - User-facing notice

/// Raised when Apple Music reports the unacknowledged privacy notice. Cleared by the next
/// successful Apple Music write (or by `clear()` on foreground before the retry runs).
@MainActor
@Observable
final class AMSyncNotice {
    static let shared = AMSyncNotice()
    nonisolated static let message = AMSyncPrivacyAcknowledgementRequired.message

    private(set) var privacyAckRequired = false
    var message: String { Self.message }

    func raise() { privacyAckRequired = true }
    func clear() { privacyAckRequired = false }

    /// iOS `music://` opens the Music app; elsewhere there is no equivalent deep link we rely on.
    static let openMusicURL = URL(string: "music://")!
}

// MARK: - Retry trigger

/// Re-arms every Apple Music write queue when the app returns to the foreground or the MusicKit
/// authorization changes. Failed writes are never dropped (favorites stay `pendingPushes`, the
/// write-back queue keeps privacy-blocked jobs `.queued` without burning attempts), so retrying is
/// just draining again.
@MainActor
final class AMSyncRetryTrigger {
    enum Reason: String { case foreground, authorizationChanged = "auth-changed" }

    var runFavorites: () -> Void = {}
    var runWriteBack: () -> Void = {}
    var pendingFavorites: () -> Int = { 0 }
    var queuedWriteBack: () -> Int = { 0 }
    var authorizationStatus: () -> String = { "n/a" }
    /// Called before the drains so a stale "needs privacy notice" banner doesn't outlive acceptance.
    var onRetry: () -> Void = { AMSyncNotice.shared.clear() }

    private(set) var lastAuthorization: String?
    private(set) var fireCount = 0

    func foregrounded() {
        let now = authorizationStatus()
        let changed = lastAuthorization != nil && lastAuthorization != now
        lastAuthorization = now
        fire(changed ? .authorizationChanged : .foreground)
    }

    func fire(_ reason: Reason) {
        fireCount += 1
        let f = pendingFavorites(), w = queuedWriteBack()
        if f > 0 || w > 0 || AMSyncNotice.shared.privacyAckRequired {
            AMSyncDiag.emit("retry reason=\(reason.rawValue) pendingFavorites=\(f) queuedWriteBack=\(w) auth=\(authorizationStatus())")
        }
        onRetry()
        runFavorites()
        runWriteBack()
    }
}
