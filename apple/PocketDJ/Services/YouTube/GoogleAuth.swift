import Foundation
import CryptoKit
#if canImport(AuthenticationServices) && !os(tvOS)
import AuthenticationServices
#endif
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Google sign-in for the YouTube account (docs/design/youtube-source.md, phase 6): OAuth 2.0 for installed apps,
/// authorization code + PKCE in the system browser sheet (no SDK, no client secret: iOS clients have none). Scope
/// `youtube` (read the person's playlists and Liked Music, and later write linked playlists back). The refresh token
/// lives in the Keychain only.
@MainActor
@Observable
final class GoogleAuth {
    /// The "PocketDJ Apple" OAuth client (Google Cloud project "PocketDJ YouTube"). Not a secret.
    nonisolated static let clientId = "452398796003-euvr4s1r5u4hrie12vm0hco365gbb5du.apps.googleusercontent.com"
    nonisolated static var redirectScheme: String {
        "com.googleusercontent.apps." + clientId.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }
    nonisolated static var redirectURI: String { redirectScheme + ":/oauth2redirect" }
    nonisolated static let scope = "https://www.googleapis.com/auth/youtube"

    enum AuthError: Error, Equatable { case cancelled, failed(String), signedOut }

    private let tokens = StreamingTokenStore(service: "com.levi.pocketdj.google")
    @ObservationIgnored private var accessExpiry: Date = .distantPast
    @ObservationIgnored private let fetch: (URLRequest) async throws -> (Data, URLResponse)

    /// "Signed in as <YouTube channel name>", or nil.
    private(set) var accountLabel: String?
    var isSignedIn: Bool { accountLabel != nil }

    init(fetch: @escaping (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }) {
        self.fetch = fetch
        accountLabel = tokens.refreshToken == nil ? nil : (tokens.accountLabel ?? "Google account")
    }

    // MARK: - Pure pieces (tested)

    nonisolated static func codeChallenge(for verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    nonisolated static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func authorizeURL(challenge: String, state: String) -> URL {
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        return c.url!
    }

    /// The redirect back from Google → the authorization code (nil when the state doesn't match or Google refused).
    nonisolated static func code(fromCallback url: URL, state: String) -> String? {
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard q.first(where: { $0.name == "state" })?.value == state else { return nil }
        return q.first(where: { $0.name == "code" })?.value
    }

    nonisolated static func form(_ items: [String: String]) -> Data {
        var c = URLComponents()
        c.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // A form body must escape '+' (URLComponents leaves it, and the server would read a space).
        return Data((c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
    }

    // MARK: - Sign in / out

    #if canImport(AuthenticationServices) && !os(tvOS)
    @ObservationIgnored private var session: ASWebAuthenticationSession?
    @ObservationIgnored private let anchor = PresentationAnchor()

    func signIn() async throws {
        let verifier = Self.base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
        let state = UUID().uuidString
        let url = Self.authorizeURL(challenge: Self.codeChallenge(for: verifier), state: state)
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.redirectScheme) { url, error in
                if let url { cont.resume(returning: url) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { cont.resume(throwing: AuthError.cancelled) }
                else { cont.resume(throwing: AuthError.failed(error?.localizedDescription ?? "sign-in failed")) }
            }
            s.presentationContextProvider = anchor
            s.prefersEphemeralWebBrowserSession = false
            session = s
            if !s.start() { cont.resume(throwing: AuthError.failed("couldn't open the sign-in page")) }
        }
        session = nil
        guard let code = Self.code(fromCallback: callback, state: state) else { throw AuthError.failed("Google didn't return a code") }
        try await exchange(["code": code, "code_verifier": verifier, "grant_type": "authorization_code",
                            "redirect_uri": Self.redirectURI, "client_id": Self.clientId])
        let label = (try? await channelTitle()) ?? "Google account"
        tokens.save(refresh: nil, access: nil, label: label)
        accountLabel = label
    }

    private final class PresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            MainActor.assumeIsolated {
                #if os(macOS)
                return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
                #else
                let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first.map { UIWindow(windowScene: $0) } ?? ASPresentationAnchor()
                #endif
            }
        }
    }
    #else
    func signIn() async throws { throw AuthError.failed("Google sign-in isn't available here") }
    #endif

    func signOut() async {
        if let t = tokens.refreshToken {
            var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            r.httpMethod = "POST"
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            r.httpBody = Self.form(["token": t])
            _ = try? await fetch(r)
        }
        tokens.clear()
        accessExpiry = .distantPast
        accountLabel = nil
    }

    /// A valid access token, refreshed when it's within a minute of expiring.
    func accessToken() async throws -> String {
        if let a = tokens.accessToken, Date() < accessExpiry.addingTimeInterval(-60) { return a }
        guard let refresh = tokens.refreshToken else { throw AuthError.signedOut }
        try await exchange(["refresh_token": refresh, "grant_type": "refresh_token", "client_id": Self.clientId])
        guard let a = tokens.accessToken else { throw AuthError.signedOut }
        return a
    }

    private func exchange(_ params: [String: String]) async throws {
        struct Reply: Decodable { var access_token: String; var expires_in: Double?; var refresh_token: String? }
        var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = Self.form(params)
        let (data, resp) = try await fetch(r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 400 || status == 401, params["grant_type"] == "refresh_token" {
            // Revoked or expired (Testing-mode refresh tokens last 7 days): signed out, ask again.
            tokens.clear(); accountLabel = nil
            throw AuthError.signedOut
        }
        guard status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw AuthError.failed("Google sign-in failed (\(status))")
        }
        tokens.save(refresh: reply.refresh_token, access: reply.access_token, label: nil)
        accessExpiry = Date().addingTimeInterval(reply.expires_in ?? 3600)
    }

    private func channelTitle() async throws -> String? {
        struct R: Decodable { struct I: Decodable { struct S: Decodable { var title: String }; var snippet: S }; var items: [I]? }
        var r = URLRequest(url: URL(string: "https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true")!)
        r.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        let (data, _) = try await fetch(r)
        return try JSONDecoder().decode(R.self, from: data).items?.first?.snippet.title
    }
}
