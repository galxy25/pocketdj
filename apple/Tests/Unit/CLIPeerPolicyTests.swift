import XCTest
@testable import PocketDJ

final class CLIPeerPolicyTests: XCTestCase {

    private let team = "EC27UF79GL"
    private let bundle = "/Applications/PocketDJ.app"

    private func policy(team: String? = "EC27UF79GL", debug: Bool = false) -> CLIPeerPolicy {
        CLIPeerPolicy(ownUID: 501, ownTeamID: team, ownBundlePath: bundle, allowUnsignedSibling: debug)
    }
    private func peer(uid: UInt32 = 501, id: String? = "com.levi.pocketdj.cli", team: String? = "EC27UF79GL",
                      ok: Bool = true, path: String? = "/Applications/PocketDJ.app/Contents/Helpers/pocketdj") -> CLIPeerIdentity {
        CLIPeerIdentity(uid: uid, signingIdentifier: id, teamID: team, satisfiesRequirement: ok, executablePath: path)
    }

    func testSignedHappyPath() {
        XCTAssertEqual(policy().evaluate(peer()), .allow)
    }

    func testUIDMismatchDenied() {
        XCTAssertTrue(policy().evaluate(peer(uid: 0)) != .allow)
        XCTAssertTrue(policy().evaluate(peer(uid: 502)) != .allow)
    }

    func testWrongOrMissingIdentifierDenied() {
        XCTAssertTrue(policy().evaluate(peer(id: "com.levi.pocketdj")) != .allow)   // the app itself is not the CLI
        XCTAssertTrue(policy().evaluate(peer(id: "com.evil.cli")) != .allow)
        XCTAssertTrue(policy().evaluate(peer(id: nil)) != .allow)
        XCTAssertTrue(policy().evaluate(peer(id: "pocketdj")) != .allow)
    }

    func testWrongOrMissingTeamDenied() {
        XCTAssertTrue(policy().evaluate(peer(team: "ZZZZZZZZZZ")) != .allow)
        XCTAssertTrue(policy().evaluate(peer(team: nil)) != .allow)
        XCTAssertTrue(policy().evaluate(peer(team: "")) != .allow)
    }

    func testFailedRequirementDenied() {
        XCTAssertTrue(policy().evaluate(peer(ok: false)) != .allow)
    }

    func testSignedAppIgnoresTheDebugFallbackAndPath() {
        // Even in DEBUG, a team-signed app trusts only signatures — never a path.
        let p = policy(debug: true)
        XCTAssertTrue(p.evaluate(peer(id: nil, team: nil, ok: false)) != .allow)
    }

    func testReleaseFailsClosedWhenAppHasNoTeam() {
        for t in [nil, ""] as [String?] {
            let p = policy(team: t, debug: false)
            XCTAssertTrue(p.evaluate(peer()) != .allow, "no team + release must deny")
            XCTAssertTrue(p.evaluate(peer(id: nil, team: nil, ok: false)) != .allow)
        }
    }

    func testDebugSiblingPathAcceptedOnlyForOwnHelper() {
        let p = policy(team: nil, debug: true)
        XCTAssertEqual(p.evaluate(peer(id: nil, team: nil, ok: false)), .allow)
        XCTAssertTrue(p.evaluate(peer(id: nil, team: nil, ok: false, path: "/tmp/pocketdj")) != .allow)
        XCTAssertTrue(p.evaluate(peer(id: nil, team: nil, ok: false,
                                      path: "/Applications/Other.app/Contents/Helpers/pocketdj")) != .allow)
        XCTAssertTrue(p.evaluate(peer(id: nil, team: nil, ok: false, path: nil)) != .allow)
        XCTAssertTrue(p.evaluate(peer(uid: 0, id: nil, team: nil, ok: false)) != .allow, "uid still enforced")
        let noBundle = CLIPeerPolicy(ownUID: 501, ownTeamID: nil, ownBundlePath: nil, allowUnsignedSibling: true)
        XCTAssertTrue(noBundle.evaluate(peer(id: nil, team: nil, ok: false)) != .allow)
    }

    // MARK: requirement derivation

    func testDerivesCLIRequirementFromAppStoreStyleDR() {
        let dr = "identifier \"com.levi.pocketdj\" and anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] /* exists */ or anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = EC27UF79GL"
        let derived = CLIPeerRequirement.derive(ownDR: dr, ownID: "com.levi.pocketdj", cliID: "com.levi.pocketdj.cli")
        XCTAssertEqual(derived, dr.replacingOccurrences(of: "identifier \"com.levi.pocketdj\"",
                                                        with: "identifier \"com.levi.pocketdj.cli\""))
        XCTAssertFalse(derived!.contains("\"com.levi.pocketdj\" "))
    }

    func testDeriveHandlesUnquotedIdentifierAndDoesNotTouchPrefixMatches() {
        let a = CLIPeerRequirement.derive(ownDR: "identifier com.levi.pocketdj and anchor apple",
                                          ownID: "com.levi.pocketdj", cliID: "com.levi.pocketdj.cli")
        XCTAssertEqual(a, "identifier \"com.levi.pocketdj.cli\" and anchor apple")
    }

    func testDeriveRefusesAdHocAndForeignRequirements() {
        XCTAssertNil(CLIPeerRequirement.derive(ownDR: "cdhash H\"abcdef\"", ownID: "com.levi.pocketdj", cliID: "x"))
        XCTAssertNil(CLIPeerRequirement.derive(ownDR: "anchor apple generic and certificate leaf[subject.OU] = EC27UF79GL",
                                               ownID: "com.levi.pocketdj", cliID: "x"))
        XCTAssertNil(CLIPeerRequirement.derive(ownDR: "identifier \"com.other.app\" and anchor apple",
                                               ownID: "com.levi.pocketdj", cliID: "x"))
        XCTAssertNil(CLIPeerRequirement.derive(ownDR: "", ownID: "a", cliID: "b"))
    }
}
