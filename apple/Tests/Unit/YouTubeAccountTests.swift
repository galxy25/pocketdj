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

    func testWriteBackPushesOnlySongsAddedHere() {
        let a = "dQw4w9WgXcQ", b = "9bZkp7q19f0", c = "kJQP7kiw5Fk", d = "JGwWNGJdvx8"
        let local = [a, b, c, d, b].map(YouTubeSongsStore.songId) + ["am_123"]
        // a is on YouTube, b was synced before and removed on YouTube (stays removed), c and d are new here.
        XCTAssertEqual(YouTubeLibrary.toPush(local: local, remote: [a], synced: [a, b]), [c, d])
        XCTAssertEqual(YouTubeLibrary.toPush(local: [], remote: [], synced: []), [])
    }

    func testPushRequestShapes() async throws {
        var seen: [URLRequest] = []
        let ok: (URLRequest) async throws -> (Data, URLResponse) = { r in
            seen.append(r)
            return (Data("{}".utf8), HTTPURLResponse(url: r.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        try await YouTubeLibrary.push(videoId: "dQw4w9WgXcQ", to: "PL1", token: "t", fetch: ok)
        try await YouTubeLibrary.push(videoId: "dQw4w9WgXcQ", to: "LM", token: "t", fetch: ok)
        XCTAssertEqual(seen[0].url?.path, "/youtube/v3/playlistItems")
        XCTAssertEqual(seen[0].httpMethod, "POST")
        let body = try XCTUnwrap(seen[0].httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        let snip = try XCTUnwrap(body["snippet"] as? [String: Any])
        XCTAssertEqual(snip["playlistId"] as? String, "PL1")
        XCTAssertEqual((snip["resourceId"] as? [String: String])?["videoId"], "dQw4w9WgXcQ")
        XCTAssertEqual(seen[1].url?.path, "/youtube/v3/videos/rate")
        XCTAssertTrue(seen[1].url?.query?.contains("rating=like") ?? false)
        XCTAssertEqual(seen[1].value(forHTTPHeaderField: "Authorization"), "Bearer t")
    }

    func testRefresherUpdatesStaleAndBlanksGoneVideos() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yt-refresh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = YouTubeSongsStore(fileURL: url)
        let old: Double = 0, now = YouTubeSongsStore.refreshAfterMs + 10
        func e(_ v: String, _ at: Double) -> YouTubeSongsStore.SongEntry {
            .init(videoId: v, title: "Old", artist: "Old", channel: nil, thumb: "t", durationMs: nil, addedAtMs: 0, refreshedAtMs: at)
        }
        store.add([e("dQw4w9WgXcQ", old), e("9bZkp7q19f0", old), e("kJQP7kiw5Fk", now)])
        let n = await YouTubeRefresher.run(store: store, nowMs: now) { r in
            let gone = r.url!.absoluteString.contains("9bZkp7q19f0")
            let body = Data(#"{"title":"New Title","author_name":"Artist - Topic","thumbnail_url":"https://i.ytimg.com/x.jpg"}"#.utf8)
            return (gone ? Data() : body, HTTPURLResponse(url: r.url!, statusCode: gone ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual(n, 2)
        let by = Dictionary(uniqueKeysWithValues: store.songs.map { ($0.videoId, $0) })
        XCTAssertEqual(by["dQw4w9WgXcQ"]?.title, "New Title")
        XCTAssertEqual(by["dQw4w9WgXcQ"]?.artist, "Artist")
        XCTAssertEqual(by["9bZkp7q19f0"]?.title, YouTubeRefresher.unavailableTitle)
        XCTAssertNil(by["9bZkp7q19f0"]?.thumb)
        XCTAssertEqual(by["kJQP7kiw5Fk"]?.title, "Old")   // not stale, not fetched
        XCTAssertEqual(YouTubeRefresher.outcome(status: 500, data: Data()), .unknown)
    }
}
