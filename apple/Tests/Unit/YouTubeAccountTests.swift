import XCTest
@testable import PocketDJ

/// Phase 6: Google sign-in pieces and the YouTube library decoders (docs/design/youtube-source.md).
@MainActor
final class YouTubeAccountTests: XCTestCase {
    func testPKCEChallengeMatchesRFC7636Example() {
        // RFC 7636 appendix B.
        XCTAssertEqual(GoogleAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testAuthorizeURLAndCallback() throws {
        let u = GoogleAuth.authorizeURL(challenge: "abc", state: "s1")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["client_id"], GoogleAuth.clientId)
        XCTAssertEqual(q["code_challenge_method"], "S256")
        XCTAssertEqual(q["scope"], "https://www.googleapis.com/auth/youtube")
        XCTAssertEqual(q["redirect_uri"], "com.googleusercontent.apps.452398796003-euvr4s1r5u4hrie12vm0hco365gbb5du:/oauth2redirect")
        let cb = try XCTUnwrap(URL(string: GoogleAuth.redirectURI + "?state=s1&code=4/xyz"))
        XCTAssertEqual(GoogleAuth.code(fromCallback: cb, state: "s1"), "4/xyz")
        XCTAssertNil(GoogleAuth.code(fromCallback: cb, state: "other"), "a forged state must not sign in")
    }

    func testFormEscapesPlus() {
        XCTAssertEqual(String(decoding: GoogleAuth.form(["a": "1+2", "b": "x y"]), as: UTF8.self), "a=1%2B2&b=x%20y")
    }

    func testDecodePlaylistsAndItemsSkipsDeletedVideos() throws {
        let pl = Data(#"{"nextPageToken":"N","items":[{"id":"PL1","snippet":{"title":"Road trip"}}]}"#.utf8)
        let p = try XCTUnwrap(YouTubeLibrary.decodePlaylists(pl))
        XCTAssertEqual(p.items, [.init(id: "PL1", title: "Road trip")]); XCTAssertEqual(p.next, "N")

        let it = Data(#"""
        {"items":[
          {"snippet":{"title":"Ivy","videoOwnerChannelTitle":"Frank Ocean - Topic","thumbnails":{"medium":{"url":"https://i.ytimg.com/vi/AE005nZeF-A/mqdefault.jpg"}}},"contentDetails":{"videoId":"AE005nZeF-A"}},
          {"snippet":{"title":"Deleted video"},"contentDetails":{"videoId":"zzzzzzzzzzz"}}
        ]}
        """#.utf8)
        let i = try XCTUnwrap(YouTubeLibrary.decodeItems(it))
        XCTAssertEqual(i.items.map(\.videoId), ["AE005nZeF-A"]); XCTAssertNil(i.next)
        XCTAssertEqual(i.items[0].entry(nowMs: 1).artist, "Frank Ocean")
    }
}
