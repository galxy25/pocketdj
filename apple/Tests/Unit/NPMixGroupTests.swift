import XCTest
@testable import PocketDJ

/// The listener's order of the Now Playing mix groups.
@MainActor
final class NPMixGroupTests: XCTestCase {
    func testASavedOrderNeverLosesAGroup() {
        XCTAssertEqual(NPMixGroup.order(from: nil), NPMixGroup.standard)
        XCTAssertEqual(Set(NPMixGroup.standard), Set(NPMixGroup.allCases), "every group is in the standard order")
        let out = NPMixGroup.order(from: ["stems", "fromANewerBuild", "stems"])
        XCTAssertEqual(out.first, .stems)
        XCTAssertEqual(out.count, NPMixGroup.allCases.count, "no repeats, none missing")
    }

    func testMovingStopsAtTheEnds() {
        let o = NPMixGroup.standard
        XCTAssertEqual(NPMixGroup.moving(o[0], by: -1, in: o), o)
        XCTAssertEqual(NPMixGroup.moving(o[o.count - 1], by: 1, in: o), o)
        let moved = NPMixGroup.moving(o[1], by: -1, in: o)
        XCTAssertEqual(Array(moved.prefix(2)), [o[1], o[0]])
    }

    func testTheOrderPersistsAndResets() throws {
        let suite = "np-mix-order-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let s = SettingsStore(defaults: defaults)
        XCTAssertEqual(s.npMixOrder, NPMixGroup.standard)
        let reversed = Array(NPMixGroup.standard.reversed())
        s.npMixOrder = reversed
        s.persist()
        XCTAssertEqual(SettingsStore(defaults: defaults).npMixOrder, reversed)
        s.resetEverything()
        XCTAssertEqual(s.npMixOrder, NPMixGroup.standard)
    }
}
