import XCTest
@testable import PocketDJ

final class CLISettingsAllowlistTests: XCTestCase {
    /// Keys that must never be writable from the command line (credentials, sync ownership, identity).
    private let protectedKeys = ["ripToken", "ripServerURL", "cloudSyncEnabled", "appleMusicPrivateSync",
                                 "favoritesTwoWaySync", "cliAccessEnabled", "amAutoSync", "amImport",
                                 "pocketDJName", "jukeboxHostSecret", "sourceBookmark", "telemetryOptIn"]

    func testDeniedKeysAreRefused() {
        for key in protectedKeys {
            XCTAssertNotNil(CLISettingsAllowlist.refusal(for: key), key)
        }
    }

    func testUnlistedKeysAreRefusedEvenWhenHarmless() {
        XCTAssertNotNil(CLISettingsAllowlist.refusal(for: "somethingNew"))
        XCTAssertNil(CLISettingsAllowlist.refusal(for: "scratchEnabled"))
    }

    func testNoAllowlistedKeyMatchesADenyPatternExceptTheReviewedOnes() {
        for spec in CLISettingsAllowlist.specs {
            let lower = spec.key.lowercased()
            let hit = CLISettingsAllowlist.denyPatterns.first { lower.contains($0) }
            if CLISettingsAllowlist.reviewedExceptions.contains(spec.key) {
                XCTAssertNotNil(hit, "\(spec.key) is a reviewed exception only because it matches")
                XCTAssertNil(CLISettingsAllowlist.refusal(for: spec.key), spec.key)
            } else {
                XCTAssertNil(hit, "\(spec.key) matches \(hit ?? "")")
            }
        }
    }

    func testAllowlistIsTheExpectedSet() {
        XCTAssertEqual(Set(CLISettingsAllowlist.keys), [
            "scratchEnabled", "beatPulseEnabled", "mixAutoHidePlayed", "djTransitions", "djEffectSweeps",
            "djTempoMatch", "djKeyMatch", "djVolumeLeveling", "djTempoWaves", "mixVolumeGlide",
            "smartShuffleRecs", "autoMixFadeSeconds", "skipFadeSeconds", "collectionSort", "shuffleMode", "repeatMode",
        ])
    }

    func testBooleansAcceptTheDocumentedSpellings() {
        let spec = CLISettingsAllowlist.spec(for: "scratchEnabled")!
        for on in ["true", "on", "1", "yes", "TRUE"] {
            XCTAssertEqual(try? CLISettingsAllowlist.parse(on, for: spec).get(), .bool(true), on)
        }
        for off in ["false", "off", "0", "no"] {
            XCTAssertEqual(try? CLISettingsAllowlist.parse(off, for: spec).get(), .bool(false), off)
        }
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("maybe", for: spec).get())
    }

    func testNumbersAreRangeChecked() {
        let fade = CLISettingsAllowlist.spec(for: "autoMixFadeSeconds")!     // 1...12
        XCTAssertEqual(try? CLISettingsAllowlist.parse("12", for: fade).get(), .double(12))
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("13", for: fade).get())
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("0.5", for: fade).get())
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("nan", for: fade).get())
        let skip = CLISettingsAllowlist.spec(for: "skipFadeSeconds")!       // 1...60
        XCTAssertEqual(try? CLISettingsAllowlist.parse("60", for: skip).get(), .double(60))
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("61", for: skip).get())
    }

    func testEnumerationsMatchExactly() {
        let sort = CLISettingsAllowlist.spec(for: "collectionSort")!
        XCTAssertEqual(try? CLISettingsAllowlist.parse("name", for: sort).get(), .string("name"))
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("Name", for: sort).get())
        let shuffle = CLISettingsAllowlist.spec(for: "shuffleMode")!
        XCTAssertThrowsError(try CLISettingsAllowlist.parse("random", for: shuffle).get())
    }

    func testCoerceRejectsTheWrongJSONType() {
        let spec = CLISettingsAllowlist.spec(for: "scratchEnabled")!
        XCTAssertEqual(try? CLISettingsAllowlist.coerce(.bool(true), for: spec).get(), .bool(true))
        XCTAssertThrowsError(try CLISettingsAllowlist.coerce(.object([:]), for: spec).get())
        let fade = CLISettingsAllowlist.spec(for: "autoMixFadeSeconds")!
        XCTAssertThrowsError(try CLISettingsAllowlist.coerce(.bool(true), for: fade).get())
        XCTAssertEqual(try? CLISettingsAllowlist.coerce(.int(5), for: fade).get(), .double(5))
    }

    func testListJSONCarriesRangesAndValues() {
        let rows = CLISettingsAllowlist.listJSON()["keys"]?.arrayValue ?? []
        XCTAssertEqual(rows.count, CLISettingsAllowlist.specs.count)
        let fade = rows.first { $0["key"]?.stringValue == "autoMixFadeSeconds" }
        XCTAssertEqual(fade?["min"]?.numberValue, 1)
        XCTAssertEqual(fade?["max"]?.numberValue, 12)
        let repeatRow = rows.first { $0["key"]?.stringValue == "repeatMode" }
        XCTAssertEqual(repeatRow?["values"]?.arrayValue?.compactMap(\.stringValue), ["off", "all", "one"])
    }

    /// The deny patterns must refuse a listed key that matches them. Nothing protected is listed, so
    /// this is the only test that would notice the patterns being deleted.
    func testDenyPatternsRefuseAListedKeyThatMatches() {
        for key in ["ripToken", "cloudSyncEnabled", "jukeboxHostSecret", "sourceBookmark", "cliAccessEnabled"] {
            let listed = [CLISettingSpec(key: key, kind: .bool, summary: "test")]
            let why = CLISettingsAllowlist.refusal(for: key, specs: listed)
            XCTAssertNotNil(why, key)
            XCTAssertTrue(why?.contains("protected") ?? false, "\(key): \(why ?? "nil")")
        }
        XCTAssertNil(CLISettingsAllowlist.refusal(for: "scratchEnabled",
                                                  specs: [CLISettingSpec(key: "scratchEnabled", kind: .bool, summary: "x")]))
        XCTAssertNil(CLISettingsAllowlist.refusal(for: "djKeyMatch",
                                                  specs: [CLISettingSpec(key: "djKeyMatch", kind: .bool, summary: "x")]),
                     "a reviewed exception passes its pattern")
    }
}
