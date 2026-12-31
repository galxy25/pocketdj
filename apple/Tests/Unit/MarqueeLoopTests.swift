import XCTest
@testable import PocketDJ

/// Item 4 (review of 4ac0357b): the scroll loop must do nothing once `active` is false, and return.
@MainActor
final class MarqueeLoopTests: XCTestCase {

    func testScrollLoopStopsWhenInactive() async {
        var calls = 0
        var glides = 0
        await MarqueeBody.runScrollLoop(plan: .scroll(travel: 100, duration: 0.01, rightToLeft: false),
                                        active: false, leadPause: 0.01) { _, glide in
            calls += 1
            if glide != nil { glides += 1 }
        }
        XCTAssertEqual(glides, 0, "an inactive scene must never start a glide")
        XCTAssertEqual(calls, 1, "one snap to the start, then the loop returns")
    }

    func testScrollLoopReturnsWhenCancelled() async {
        var glides = 0
        let task = Task { @MainActor in
            await MarqueeBody.runScrollLoop(plan: .scroll(travel: 100, duration: 0.01, rightToLeft: false),
                                            active: true, leadPause: 0.01) { _, glide in
                if glide != nil { glides += 1 }
            }
        }
        task.cancel()
        await task.value
        XCTAssertEqual(glides, 0)
    }
}
