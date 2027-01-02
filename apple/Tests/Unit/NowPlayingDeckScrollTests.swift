#if os(iOS)
import XCTest
import SwiftUI
import UIKit
@testable import PocketDJ

/// The expanded Now Playing deck must scroll once the open mix controls are taller than the panel
/// (on an iPhone the last two effects and the stems were cut off), and must stay exactly as tall as
/// the deck while it fits, so the platter stays centered between its two lists.
@MainActor
final class NowPlayingDeckScrollTests: XCTestCase {
    private let panel = CGSize(width: 390, height: 700)

    /// The tall layout in miniature: band · deck · band.
    private func scrollView(deckHeight: CGFloat) throws -> (UIWindow, UIScrollView) {
        let root = VStack(spacing: 0) {
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            NowPlayingDeckScroll(available: panel.height) { Color.red.frame(height: deckHeight) }
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: panel.width, height: panel.height)
        .ignoresSafeArea()
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(origin: .zero, size: panel))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds
        let deadline = Date().addingTimeInterval(5)
        var found: UIScrollView?
        while Date() < deadline {
            controller.view.layoutIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            found = Self.firstScrollView(in: controller.view)
            if let f = found, f.contentSize.height >= deckHeight,
               abs(f.bounds.height - min(deckHeight, panel.height)) < 1 { break }
        }
        return (window, try XCTUnwrap(found, "the deck must be in a scroll view"))
    }

    private static func firstScrollView(in view: UIView) -> UIScrollView? {
        if let s = view as? UIScrollView { return s }
        for v in view.subviews { if let s = firstScrollView(in: v) { return s } }
        return nil
    }

    func testADeckThatFitsKeepsItsOwnHeightAndStaysCentered() throws {
        let (window, scroll) = try scrollView(deckHeight: 400)
        XCTAssertEqual(scroll.bounds.height, 400, accuracy: 1)
        XCTAssertEqual(scroll.convert(scroll.bounds, to: window).midY, panel.height / 2, accuracy: 1)
        XCTAssertLessThanOrEqual(scroll.contentSize.height, 401, "nothing to scroll")
    }

    func testADeckTallerThanThePanelStaysInsideItAndScrollsToItsEnd() throws {
        let (window, scroll) = try scrollView(deckHeight: 950)
        let frame = scroll.convert(scroll.bounds, to: window)
        XCTAssertGreaterThanOrEqual(frame.minY, -1, "never hangs off the top")
        XCTAssertLessThanOrEqual(frame.maxY, panel.height + 1, "never hangs off the bottom")
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height, 949, "the whole deck is reachable")
        XCTAssertTrue(scroll.isScrollEnabled)
    }
}
#endif
