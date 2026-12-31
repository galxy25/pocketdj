import XCTest
@testable import PocketDJ

/// A real 1-pixel-high PNG `width` pixels wide, so two albums' pictures are told apart by size.
func coverTestPNG(width: Int) -> Data {
    #if canImport(UIKit)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1                         // size.width == pixel width, on any device
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: 1), format: format)
    return renderer.pngData { ctx in
        UIColor.red.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: 1))
    }
    #else
    let image = NSImage(size: NSSize(width: width, height: 1))
    image.lockFocus()
    NSColor.red.setFill()
    NSRect(x: 0, y: 0, width: width, height: 1).fill()
    image.unlockFocus()
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
    #endif
}

/// The album-cover loader behind `CoverImage`: a picture belongs to ONE album, a failed load
/// shows nothing (never the previous album's picture), a failed load retries on a short
/// backoff, and a late result for an album the user already left is dropped. The network is
/// a scripted fake, so these run offline and deterministically.
@MainActor
final class CoverLoaderTests: XCTestCase {

    /// Scripted replies per URL path, consumed in order (the last reply repeats).
    actor FakeCovers {
        enum Reply { case png(width: Int), status(Int) }
        private var plans: [String: [Reply]]
        private(set) var requests: [String] = []
        init(_ plans: [String: [Reply]]) { self.plans = plans }

        func reply(for url: URL) -> Reply {
            let key = url.lastPathComponent
            requests.append(key)
            var queue = plans[key] ?? [.status(404)]
            let next = queue.count > 1 ? queue.removeFirst() : queue[0]
            plans[key] = queue
            return next
        }
    }

    /// Holds a fetch until released, so a test can finish a LATER load first.
    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            for w in waiters { w.resume() }
            waiters = []
        }
    }

    /// Records the backoff sleeps the loader asks for, without actually sleeping.
    actor SleepLog {
        private(set) var seconds: [TimeInterval] = []
        func record(_ s: TimeInterval) { seconds.append(s) }
    }

    private func url(_ name: String) -> URL { URL(string: "https://covers.example/\(name)")! }

    private func makeLoader(_ covers: FakeCovers, backoff: [TimeInterval] = [],
                            sleeps: SleepLog? = nil) -> CoverLoader {
        CoverLoader(fetch: { url in
            let reply = await covers.reply(for: url)
            switch reply {
            case .png(let w):
                return (coverTestPNG(width: w), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            case .status(let code):
                return (Data(), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
            }
        }, backoff: backoff, sleep: { s in await sleeps?.record(s) })
    }

    /// A loads, then B fails: the screen must NOT keep showing A's picture under B.
    func testFailedLoadForNextAlbumShowsNoPictureNotThePreviousOne() async {
        let covers = FakeCovers(["a.png": [.png(width: 3)], "b.png": [.status(404)]])
        let loader = makeLoader(covers)
        await loader.run(albumId: "A", bundled: [url("a.png")], streaming: { nil })
        XCTAssertEqual(loader.image(for: "A")?.size.width, 3)

        await loader.run(albumId: "B", bundled: [url("b.png")], streaming: { nil })
        XCTAssertNil(loader.image(for: "B"), "B failed, so B must show the placeholder")
    }

    /// B fails once, then succeeds on the retry after a short backoff.
    func testFailedOnceThenLoadsOnRetry() async {
        let covers = FakeCovers(["b.png": [.status(500), .png(width: 5)]])
        let sleeps = SleepLog()
        let loader = makeLoader(covers, backoff: [5, 30, 120], sleeps: sleeps)
        await loader.run(albumId: "B", bundled: [url("b.png")], streaming: { nil })

        XCTAssertEqual(loader.image(for: "B")?.size.width, 5, "the retry after backoff loaded B")
        let waited = await sleeps.seconds
        XCTAssertEqual(waited, [5], "one backoff step before the retry, never a fast loop")
    }

    /// A's fetch finishes AFTER the user has moved on to B: A's late picture is ignored.
    func testLateResultForPreviousAlbumIsIgnoredAfterSwitching() async {
        let gate = Gate()
        let covers = FakeCovers(["a.png": [.png(width: 3)], "b.png": [.png(width: 5)]])
        let loader = CoverLoader(fetch: { url in
            let reply = await covers.reply(for: url)      // recorded at once, so the test can see A started
            if url.lastPathComponent == "a.png" { await gate.wait() }
            guard case .png(let w) = reply else { throw URLError(.badServerResponse) }
            return (coverTestPNG(width: w), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, backoff: [])

        let slowA = Task { await loader.run(albumId: "A", bundled: [self.url("a.png")], streaming: { nil }) }
        // Make the order explicit: A's load is in flight (blocked at the gate) before the user moves to B.
        var started = false
        for _ in 0..<100_000 where !started {
            started = await covers.requests.contains("a.png")
            if !started { await Task.yield() }
        }
        XCTAssertTrue(started, "A's fetch started")
        await loader.run(albumId: "B", bundled: [url("b.png")], streaming: { nil })
        await gate.release()
        await slowA.value

        XCTAssertEqual(loader.image(for: "B")?.size.width, 5, "B keeps its own picture")
        XCTAssertNil(loader.image(for: "A"), "A's late picture must not replace B's")
    }
}
