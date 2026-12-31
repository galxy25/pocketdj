import XCTest
@testable import PocketDJ

/// The pure decisions behind `MarqueeText`: whether a line scrolls, how far, how long, and when the
/// scroll loop must restart. No view is built here.
@MainActor
final class MarqueeTextTests: XCTestCase {

    // MARK: Fits

    func testTextThatFitsStaysStill() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 120, containerWidth: 200, reduceMotion: false), .still)
    }

    func testTextExactlyAsWideAsContainerStaysStill() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 200, containerWidth: 200, reduceMotion: false), .still)
    }

    func testSubPointMeasurementNoiseIsNotAnOverflow() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 200.3, containerWidth: 200, reduceMotion: false), .still)
    }

    // MARK: Too long

    func testTextTooLongScrollsByItsWidthPlusGap() {
        let plan = MarqueePlan.make(textWidth: 500, containerWidth: 200, reduceMotion: false)
        guard case let .scroll(travel, duration, rtl) = plan else {
            return XCTFail("expected a scroll, got \(plan)")
        }
        XCTAssertEqual(travel, 500 + MarqueePlan.gap, accuracy: 0.0001)
        XCTAssertEqual(duration, travel / MarqueePlan.speed, accuracy: 0.0001)
        XCTAssertFalse(rtl)
    }

    func testScrollSpeedIsAboutThirtyPointsPerSecond() {
        XCTAssertEqual(MarqueePlan.speed, 30)
        guard case let .scroll(travel, duration, _) =
            MarqueePlan.make(textWidth: 330 - MarqueePlan.gap, containerWidth: 100, reduceMotion: false) else {
            return XCTFail("expected a scroll")
        }
        XCTAssertEqual(travel, 330, accuracy: 0.0001)
        XCTAssertEqual(duration, 11, accuracy: 0.0001)      // 330 pt at 30 pt/s
    }

    func testLeadPauseIsTwoSeconds() {
        XCTAssertEqual(MarqueePlan.leadPause, 2)
    }

    // MARK: Reduce Motion

    func testReduceMotionNeverScrollsItWrapsInstead() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 500, containerWidth: 200, reduceMotion: true), .wrap)
    }

    func testReduceMotionStillStaysStillWhenItFits() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 100, containerWidth: 200, reduceMotion: true), .still)
    }

    // MARK: Zero or unknown width

    func testZeroContainerWidthIsStill() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 500, containerWidth: 0, reduceMotion: false), .still)
    }

    func testNegativeContainerWidthIsStill() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 500, containerWidth: -10, reduceMotion: false), .still)
    }

    func testZeroTextWidthIsStill() {
        XCTAssertEqual(MarqueePlan.make(textWidth: 0, containerWidth: 200, reduceMotion: false), .still)
    }

    // MARK: Right-to-left

    func testRightToLeftTextSetsDirection() {
        let plan = MarqueePlan.make(textWidth: 500, containerWidth: 200, reduceMotion: false, rightToLeft: true)
        guard case let .scroll(_, _, rtl) = plan else { return XCTFail("expected a scroll") }
        XCTAssertTrue(rtl)
    }

    func testDetectsRightToLeftScripts() {
        XCTAssertTrue(MarqueePlan.isRightToLeft("שלום עולם"))          // Hebrew
        XCTAssertTrue(MarqueePlan.isRightToLeft("مرحبا بالعالم"))      // Arabic
        XCTAssertTrue(MarqueePlan.isRightToLeft("  2 مرحبا"))          // digits and spaces skipped
        XCTAssertFalse(MarqueePlan.isRightToLeft("Hello"))
        XCTAssertFalse(MarqueePlan.isRightToLeft("1999 — Prince"))
        XCTAssertFalse(MarqueePlan.isRightToLeft(""))
    }

    // MARK: Restart key

    func testSameTextAndWidthKeepTheSameRun() {
        let a = MarqueeRun(text: "Song", plan: .still, containerWidth: 200, active: true)
        let b = MarqueeRun(text: "Song", plan: .still, containerWidth: 200, active: true)
        XCTAssertEqual(a, b)
    }

    func testChangedTextRestartsTheRun() {
        let a = MarqueeRun(text: "Song A", plan: .still, containerWidth: 200, active: true)
        let b = MarqueeRun(text: "Song B", plan: .still, containerWidth: 200, active: true)
        XCTAssertNotEqual(a, b)
    }

    func testChangedWidthRestartsTheRun() {
        let plan = MarqueePlan.make(textWidth: 500, containerWidth: 200, reduceMotion: false)
        let narrow = MarqueeRun(text: "Song", plan: plan, containerWidth: 200, active: true)
        let wide = MarqueeRun(text: "Song", plan: plan, containerWidth: 260, active: true)
        XCTAssertNotEqual(narrow, wide)
    }

    func testLeavingActiveSceneRestartsTheRun() {
        let a = MarqueeRun(text: "Song", plan: .still, containerWidth: 200, active: true)
        let b = MarqueeRun(text: "Song", plan: .still, containerWidth: 200, active: false)
        XCTAssertNotEqual(a, b)
    }
}
