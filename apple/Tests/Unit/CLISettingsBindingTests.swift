#if os(macOS)
import XCTest
@testable import PocketDJ

/// The live write path behind `settings set`/`get`: the binding table, the app's own enums, and a real
/// SettingsStore (an isolated defaults suite). A fake backend cannot catch a wrong key path or a
/// renamed raw value, which would make `settings set` report success while changing nothing.
@MainActor
final class CLISettingsBindingTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private var dir: URL!

    override func setUpWithError() throws {
        suite = "clisettingsbinding-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("clisettingsbinding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: dir)
    }

    private func store() -> SettingsStore {
        SettingsStore(defaults: defaults, credentialsFileURL: dir.appendingPathComponent("credentials.json"))
    }

    /// A key on the allowlist without a binding would be accepted by the tool and silently dropped.
    func testBindingTableIsExactlyTheAllowlist() {
        XCTAssertEqual(CLISettingsBinding.keys, Set(CLISettingsAllowlist.keys))
    }

    /// Every enumeration value the tool offers must be one the app's enum accepts.
    func testEnumerationValuesRoundTripThroughTheAppsEnums() {
        for spec in CLISettingsAllowlist.specs {
            guard case .enumeration(let values) = spec.kind else { continue }
            for v in values {
                switch spec.key {
                case "collectionSort": XCTAssertNotNil(CollectionSortOrder(rawValue: v), "\(spec.key)=\(v)")
                case "shuffleMode": XCTAssertNotNil(ShuffleMode(rawValue: v), "\(spec.key)=\(v)")
                case "repeatMode": XCTAssertNotNil(RepeatMode(rawValue: v), "\(spec.key)=\(v)")
                default: XCTFail("enumeration \(spec.key) has no app enum")
                }
            }
        }
    }

    /// Writes go through the table into the real store, are read back, and survive a relaunch.
    func testSetAndGetOnARealStoreAndPersistence() {
        let s = store()
        CLISettingsBinding.set("scratchEnabled", value: .bool(true), settings: s, player: nil)
        XCTAssertTrue(s.scratchEnabled, "the bool key path writes the store")
        XCTAssertEqual(CLISettingsBinding.get("scratchEnabled", settings: s, player: nil), .bool(true))

        CLISettingsBinding.set("autoMixFadeSeconds", value: .double(5), settings: s, player: nil)
        XCTAssertEqual(s.autoMixFadeSeconds, 5)
        XCTAssertEqual(CLISettingsBinding.get("autoMixFadeSeconds", settings: s, player: nil), .double(5))

        CLISettingsBinding.set("collectionSort", value: .string("name"), settings: s, player: nil)
        XCTAssertEqual(s.collectionSort, .name)
        XCTAssertEqual(CLISettingsBinding.get("collectionSort", settings: s, player: nil), .string("name"))

        let reopened = store()
        XCTAssertTrue(reopened.scratchEnabled, "persisted")
        XCTAssertEqual(reopened.autoMixFadeSeconds, 5, "persisted")
        XCTAssertEqual(reopened.collectionSort, .name, "persisted")
    }
}
#endif
