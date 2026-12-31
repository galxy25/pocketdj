#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import PocketDJ

/// Item 1 (review of 4ac0357b): the real `MarqueeText`, hosted in a window at a fixed narrow width.
/// The container must measure exactly that width, a long title must settle on `.scroll` and stay
/// there across layout passes, and a short title must stay `.still`. The old `.scroll` frame grew
/// to the text's width, so the container was wrong and the plan flipped; these fail on that code.
@MainActor
final class MarqueeHostingTests: XCTestCase {

    private final class Recorder {
        var measures: [MarqueeMeasure] = []
    }

    private let width: CGFloat = 160
    private let longTitle = "A very long song title that certainly does not fit in one hundred and sixty points"

    private func host(_ text: String, _ recorder: Recorder) -> (window: UIWindow, controller: UIHostingController<AnyView>) {
        let root = MarqueeText(text: text, onMeasure: { plan, container in
            recorder.measures.append(MarqueeMeasure(plan: plan, container: container))
        })
        .frame(width: width)
        let controller = UIHostingController(rootView: AnyView(root))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 120))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        return (window, controller)
    }

    /// Runs the main run loop until `condition` holds or the timeout passes. Waits on the condition,
    /// not on a fixed delay.
    private func pump(until condition: () -> Bool, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func isScroll(_ plan: MarqueePlan) -> Bool {
        if case .scroll = plan { return true }
        return false
    }

    func testLongTitleSettlesOnScrollAndKeepsTheGivenWidth() {
        let recorder = Recorder()
        let (window, controller) = host(longTitle, recorder)
        withExtendedLifetime(window) {
            XCTAssertTrue(pump(until: { recorder.measures.last.map { isScroll($0.plan) } ?? false }),
                          "a long title must reach .scroll")
            XCTAssertEqual(recorder.measures.last?.container, Double(width),
                           "the container must measure the width it was given, not the text's width")

            let settledCount = recorder.measures.count
            for _ in 0..<5 {
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                _ = pump(until: { false }, timeout: 0.05)
            }
            // Before the first layout the view reports .still at width 0; everything from the first .scroll on must hold.
            let settled = recorder.measures.drop { !isScroll($0.plan) }
            XCTAssertFalse(settled.isEmpty)
            XCTAssertTrue(settled.allSatisfy { isScroll($0.plan) && $0.container == Double(width) },
                          "every layout pass must keep .scroll at the given width: \(recorder.measures)")
            XCTAssertEqual(recorder.measures.count, settledCount, "no further plan or width transitions")
        }
    }

    func testShortTitleStaysStill() {
        let recorder = Recorder()
        let (window, controller) = host("Hi", recorder)
        withExtendedLifetime(window) {
            XCTAssertTrue(pump(until: { recorder.measures.last.map { $0.plan == .still } ?? false }),
                          "a short title must be .still")
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            XCTAssertTrue(pump(until: { (recorder.measures.last?.container ?? 0) > 0 && (recorder.measures.last?.container ?? 999) < 60 }),
                          "a short title takes only its own width, so a badge stays beside it: \(recorder.measures)")
            XCTAssertEqual(recorder.measures.last?.plan, .still)
        }
    }
}
#endif
