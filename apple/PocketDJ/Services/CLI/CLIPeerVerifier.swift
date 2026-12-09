import Foundation

// ============================================================================
// MARK: - Caller verification (who may talk to the agent)
// ============================================================================
//
// The socket is the ONLY door, so every accepted connection is verified BEFORE a byte is read:
//   1. getpeereid uid == our uid.
//   2. The peer's audit token (LOCAL_PEERTOKEN) → SecCode.
//   3. SecCodeCheckValidity against OUR OWN designated requirement with the identifier swapped to
//      `com.levi.pocketdj.cli` — covers development, TestFlight and App Store re-signed builds with
//      no hard-coded certificate.
//   4. Peer team identifier == our team identifier.
//   5. Release builds FAIL CLOSED. DEBUG only: when the app itself has no team (ad-hoc test
//      signing) accept just `<own bundle>/Contents/Helpers/pocketdj`.
// The decision logic below is pure and unit-tested; only the extraction is macOS-specific.

/// Facts about the connecting process, extracted by the OS-specific half.
struct CLIPeerIdentity: Equatable {
    var uid: UInt32
    var signingIdentifier: String?
    var teamID: String?
    /// The peer satisfies the requirement derived from OUR designated requirement.
    var satisfiesRequirement: Bool
    /// Real (symlink-resolved) path of the peer executable.
    var executablePath: String?
}

enum CLIPeerDecision: Equatable {
    case allow
    case deny(String)

    var isAllowed: Bool { self == .allow }
}

struct CLIPeerPolicy: Equatable {
    var ownUID: UInt32
    /// nil/empty = the app has no team identity (ad-hoc / unsigned).
    var ownTeamID: String?
    var expectedIdentifier: String = "com.levi.pocketdj.cli"
    var ownBundlePath: String?
    /// Wired from `#if DEBUG` at the call site; tests pass both values. Release builds pass false.
    var allowUnsignedSibling: Bool

    func evaluate(_ peer: CLIPeerIdentity) -> CLIPeerDecision {
        guard peer.uid == ownUID else { return .deny("peer uid does not match") }
        if let team = ownTeamID, !team.isEmpty {
            guard peer.signingIdentifier == expectedIdentifier else {
                return .deny("peer signing identifier is not \(expectedIdentifier)")
            }
            guard let peerTeam = peer.teamID, !peerTeam.isEmpty else { return .deny("peer has no team identifier") }
            guard peerTeam == team else { return .deny("peer team identifier does not match") }
            guard peer.satisfiesRequirement else { return .deny("peer does not satisfy the signing requirement") }
            return .allow
        }
        // The app itself carries no team: nothing to anchor trust to.
        guard allowUnsignedSibling else { return .deny("app has no team identity (release builds fail closed)") }
        guard let bundle = ownBundlePath, let path = peer.executablePath,
              path == bundle + "/Contents/Helpers/pocketdj" else {
            return .deny("peer is not this app's embedded pocketdj")
        }
        return .allow
    }
}

enum CLIPeerRequirement {
    /// Our own designated requirement with `identifier "<ownID>"` replaced by `identifier "<cliID>"`.
    /// nil when it cannot be derived honestly (ad-hoc DR is a bare `cdhash`, or no identifier clause).
    static func derive(ownDR: String, ownID: String, cliID: String) -> String? {
        guard !ownDR.contains("cdhash") else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: ownID)
        guard let re = try? NSRegularExpression(pattern: "identifier\\s+\"?\(escaped)\"?") else { return nil }
        let range = NSRange(ownDR.startIndex..., in: ownDR)
        guard re.firstMatch(in: ownDR, range: range) != nil else { return nil }
        return re.stringByReplacingMatches(in: ownDR, range: range,
                                           withTemplate: NSRegularExpression.escapedTemplate(for: "identifier \"\(cliID)\""))
    }
}

#if os(macOS)
import Security

/// The macOS half: turns a connected fd into a `CLIPeerIdentity` and applies the policy.
struct CLIPeerVerifier {
    let policy: CLIPeerPolicy
    /// Derived from our own DR at init; nil when there is no usable DR (ad-hoc builds).
    private let requirement: SecRequirement?

    // sys/un.h: SOL_LOCAL = 0, LOCAL_PEERTOKEN = 0x006 (macOS 11+).
    private static let solLocal: Int32 = 0
    private static let localPeerToken: Int32 = 0x006

    /// Builds the production verifier from the running app's own signature.
    static func forThisApp() -> CLIPeerVerifier {
        var own: SecCode?
        var ownStatic: SecStaticCode?
        var info: CFDictionary?
        var team: String?
        var ident: String?
        var req: SecRequirement?
        if SecCodeCopySelf([], &own) == errSecSuccess, let own,
           SecCodeCopyStaticCode(own, [], &ownStatic) == errSecSuccess, let ownStatic {
            if SecCodeCopySigningInformation(ownStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
               let d = info as? [String: Any] {
                team = d[kSecCodeInfoTeamIdentifier as String] as? String
                ident = d[kSecCodeInfoIdentifier as String] as? String
            }
            var dr: SecRequirement?
            var drString: CFString?
            if SecCodeCopyDesignatedRequirement(ownStatic, [], &dr) == errSecSuccess, let dr,
               SecRequirementCopyString(dr, [], &drString) == errSecSuccess, let drString,
               let derived = CLIPeerRequirement.derive(ownDR: drString as String,
                                                       ownID: ident ?? "com.levi.pocketdj",
                                                       cliID: "com.levi.pocketdj.cli") {
                SecRequirementCreateWithString(derived as CFString, [], &req)
            }
        }
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let policy = CLIPeerPolicy(ownUID: getuid(), ownTeamID: team,
                                   ownBundlePath: Bundle.main.bundleURL.resolvingSymlinksInPath().path,
                                   allowUnsignedSibling: debug)
        return CLIPeerVerifier(policy: policy, requirement: req)
    }

    init(policy: CLIPeerPolicy, requirement: SecRequirement?) {
        self.policy = policy; self.requirement = requirement
    }

    func verify(fd: Int32) -> CLIPeerDecision {
        switch Self.identity(fd: fd, requirement: requirement) {
        case .success(let identity): return policy.evaluate(identity)
        case .failure(let why): return .deny("could not identify the peer (\(why.step) \(why.status))")
        }
    }

    /// Which extraction step failed and its errno/OSStatus — diagnostics only (no secrets).
    struct ExtractionFailure: Error, Equatable { var step: String; var status: Int32 }

    static func identity(fd: Int32, requirement: SecRequirement?) -> Result<CLIPeerIdentity, ExtractionFailure> {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return .failure(.init(step: "getpeereid", status: errno)) }

        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, solLocal, localPeerToken, &token, &len) == 0 else {
            return .failure(.init(step: "LOCAL_PEERTOKEN", status: errno))
        }
        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        let attrs = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
        var guest: SecCode?
        let gs = SecCodeCopyGuestWithAttributes(nil, attrs, [], &guest)
        guard gs == errSecSuccess, let guest else { return .failure(.init(step: "guest", status: gs)) }

        var satisfies = false
        if let requirement { satisfies = SecCodeCheckValidity(guest, [], requirement) == errSecSuccess }

        var staticCode: SecStaticCode?
        let ss = SecCodeCopyStaticCode(guest, [], &staticCode)
        guard ss == errSecSuccess, let staticCode else { return .failure(.init(step: "static", status: ss)) }
        var info: CFDictionary?
        var ident: String?, team: String?
        if SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let d = info as? [String: Any] {
            ident = d[kSecCodeInfoIdentifier as String] as? String
            team = d[kSecCodeInfoTeamIdentifier as String] as? String
        }
        var pathURL: CFURL?
        var path: String?
        if SecCodeCopyPath(staticCode, [], &pathURL) == errSecSuccess, let pathURL {
            path = (pathURL as URL).resolvingSymlinksInPath().path
        }
        return .success(CLIPeerIdentity(uid: uid, signingIdentifier: ident, teamID: team,
                                        satisfiesRequirement: satisfies, executablePath: path))
    }
}
#endif
