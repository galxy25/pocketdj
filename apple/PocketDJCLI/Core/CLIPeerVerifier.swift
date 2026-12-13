import Foundation

// ============================================================================
// MARK: - Caller verification (who may talk to the agent)
// ============================================================================
//
// The socket is the ONLY door, so every accepted connection is verified BEFORE a byte is read
// (the tool also vets the agent before it sends a byte, but only by PATH — see `CLIAgentTrust`):
//   1. getpeereid uid == our uid.
//   2. The peer's audit token (LOCAL_PEERTOKEN) → SecCode.
//   3. SecCodeCheckValidity against OUR OWN designated requirement with the identifier swapped to
//      `com.levi.pocketdj.cli` — covers development, TestFlight and App Store re-signed builds with
//      no hard-coded certificate.
//   4. Peer team identifier == our team identifier.
//   5. Release builds FAIL CLOSED. DEBUG only: when the app itself has no team (ad-hoc test
//      signing) accept just `<own bundle>/Contents/Helpers/pocketdj`.
// The decision logic below is pure and unit-tested; only the extraction is macOS-specific.
//
// What this does NOT guarantee: LOCAL_PEERTOKEN names whichever process currently holds the
// connecting pid, so a same-user process that connects, forks (the child keeps the fd) and then
// exec's the real tool can pass the check while the child writes the frame. The identity check is
// therefore defence in depth, NOT an authentication boundary: the agent re-validates every argument
// (see CLIAppleMusicService) and re-reads the peer token after the frame to narrow the window.
// A strong per-message identity would need XPC (docs/design/pocketdj-cli.md section 3).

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
    /// DEBUG fallback only: the one executable (relative to `ownBundlePath`) an unsigned build
    /// trusts. The agent trusts the embedded tool; the tool trusts the app's main executable.
    var unsignedSiblingPath: String = "/Contents/Helpers/pocketdj"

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
              path == bundle + unsignedSiblingPath else {
            return .deny("peer is not the expected sibling executable")
        }
        return .allow
    }
}

extension CLIPeerPolicy {
    /// The peer token read at accept and again after the frame must be byte-identical; a change
    /// means the pid was exec'd or reused in between. A token that cannot be read at all is a mismatch.
    static func sameProcess(_ before: Data?, _ after: Data?) -> Bool {
        guard let before, let after, !before.isEmpty else { return false }
        return before == after
    }
}

enum CLIPeerRequirement {
    /// Our own designated requirement with `identifier "<ownID>"` replaced by `identifier "<cliID>"`.
    /// nil when it cannot be derived honestly (ad-hoc DR is a bare `cdhash`, or no identifier clause).
    static func derive(ownDR: String, ownID: String, cliID: String) -> String? {
        guard !ownDR.contains("cdhash") else { return nil }
        let escaped = NSRegularExpression.escapedPattern(for: ownID)
        guard let re = try? NSRegularExpression(pattern: "identifier\\s+(?:\"\(escaped)\"|\(escaped)(?![\\w.\\-]))") else { return nil }
        let range = NSRange(ownDR.startIndex..., in: ownDR)
        guard re.firstMatch(in: ownDR, range: range) != nil else { return nil }
        return re.stringByReplacingMatches(in: ownDR, range: range,
                                           withTemplate: NSRegularExpression.escapedTemplate(for: "identifier \"\(cliID)\""))
    }
}

/// The tool's check on whatever is listening, BEFORE it sends a byte.
///
/// This cannot be a code-signature check. Verified on a signed, sandboxed spike (docs/design/pocketdj-cli.md
/// U3): inside the App Sandbox `LOCAL_PEERTOKEN`, `LOCAL_PEERPID` and `proc_pidpath` all work, but
/// `SecCodeCopyGuestWithAttributes` (by audit token or by pid) is refused with OSStatus 100001 — so a
/// signature check from the tool would reject the real app and brick every command. What the sandbox
/// does allow is the peer's identity by uid and executable PATH, so that is what is enforced:
///   * same uid as the tool;
///   * the listener's executable is THIS tool's enclosing `<app>/Contents/MacOS/PocketDJ`, or any
///     `…/Contents/MacOS/PocketDJ` that is NOT owned by the user (a root-owned install, e.g. /Applications),
///     because a same-user impostor cannot plant a binary at such a path.
/// It stops the realistic accident (some other program holding the socket) and raises the bar for an
/// impostor, but a determined same-user process can still bind-fork-exec the genuine binary: treat the
/// reply channel as exactly as trustworthy as the group container is protected.
struct CLIAgentTrust: Equatable {
    var ownUID: UInt32
    /// Canonical path of the app the tool is embedded in (nil when the tool lives elsewhere).
    var enclosingAppExecutable: String?
    static let executableSuffix = "/Contents/MacOS/PocketDJ"

    /// `fileOwnerUID(path)`: the owning uid of the executable, nil when unknown.
    func evaluate(peerUID: UInt32, peerExecutable: String?, fileOwnerUID: (String) -> UInt32?) -> CLIPeerDecision {
        guard peerUID == ownUID else { return .deny("listener runs as a different user") }
        guard let path = peerExecutable, !path.isEmpty else { return .deny("could not determine the listener's executable") }
        if let own = enclosingAppExecutable, path == own { return .allow }
        guard path.hasSuffix(Self.executableSuffix) else {
            return .deny("listener is not a PocketDJ app (\((path as NSString).lastPathComponent))")
        }
        guard let owner = fileOwnerUID(path) else { return .deny("could not inspect the listener's executable") }
        // Not user-owned (and not us) => the same-user attacker could not have put it there.
        return owner != ownUID ? .allow : .deny("listener is a user-writable PocketDJ copy that is not this tool's app")
    }
}

#if os(macOS)
import Security

/// The macOS half: turns a connected fd into a `CLIPeerIdentity` and applies the policy.
/// Used by the agent (to vet the CLI) and by the CLI (to vet the agent).
struct CLIPeerVerifier {
    let policy: CLIPeerPolicy
    /// Derived from our own DR at init; nil when there is no usable DR (ad-hoc builds).
    private let requirement: SecRequirement?

    // sys/un.h: SOL_LOCAL = 0, LOCAL_PEERTOKEN = 0x006 (macOS 11+).
    private static let solLocal: Int32 = 0
    private static let localPeerToken: Int32 = 0x006

    /// The agent's verifier: only `com.levi.pocketdj.cli` signed by our own team.
    static func forThisApp() -> CLIPeerVerifier {
        make(peerIdentifier: "com.levi.pocketdj.cli", ownFallbackIdentifier: "com.levi.pocketdj",
             ownBundlePath: Bundle.main.bundleURL.resolvingSymlinksInPath().path,
             unsignedSiblingPath: "/Contents/Helpers/pocketdj")
    }

    /// Builds a verifier from the running process's own signature: the peer must carry
    /// `peerIdentifier` and satisfy OUR designated requirement with the identifier swapped.
    static func make(peerIdentifier: String, ownFallbackIdentifier: String,
                     ownBundlePath: String?, unsignedSiblingPath: String) -> CLIPeerVerifier {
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
                                                       ownID: ident ?? ownFallbackIdentifier,
                                                       cliID: peerIdentifier) {
                SecRequirementCreateWithString(derived as CFString, [], &req)
            }
        }
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let policy = CLIPeerPolicy(ownUID: getuid(), ownTeamID: team, expectedIdentifier: peerIdentifier,
                                   ownBundlePath: ownBundlePath, allowUnsignedSibling: debug,
                                   unsignedSiblingPath: unsignedSiblingPath)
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

    /// The peer's current audit token (raw bytes), or nil when the socket cannot report one.
    /// Comparing two reads brackets a pid-reuse / exec swap (`CLIPeerPolicy.sameProcess`).
    static func peerToken(fd: Int32) -> Data? {
        var token = audit_token_t()
        var len = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, solLocal, localPeerToken, &token, &len) == 0 else { return nil }
        return Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
    }

    /// Which extraction step failed and its errno/OSStatus — diagnostics only (no secrets).
    struct ExtractionFailure: Error, Equatable { var step: String; var status: Int32 }

    static func identity(fd: Int32, requirement: SecRequirement?) -> Result<CLIPeerIdentity, ExtractionFailure> {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return .failure(.init(step: "getpeereid", status: errno)) }

        guard let tokenData = peerToken(fd: fd) else {
            return .failure(.init(step: "LOCAL_PEERTOKEN", status: errno))
        }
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
extension CLIAgentTrust {
    /// Reads the listener's identity from the connected fd and applies `evaluate`.
    func verify(fd: Int32) -> CLIPeerDecision {
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return .deny("could not identify the listener (getpeereid \(errno))") }
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, 0, 0x002 /* LOCAL_PEERPID */, &pid, &len) == 0, pid > 0 else {
            return .deny("could not identify the listener (LOCAL_PEERPID \(errno))")
        }
        return evaluate(peerUID: uid, peerExecutable: Self.executablePath(pid: pid), fileOwnerUID: Self.owner)
    }

    static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return canonical(String(cString: buf))
    }

    /// `realpath`, NOT `URL.resolvingSymlinksInPath` (which strips `/private` and so disagrees with `proc_pidpath`).
    static func canonical(_ path: String) -> String? {
        var out = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(path, &out) != nil ? String(cString: out) : nil
    }

    private static func owner(of path: String) -> UInt32? {
        var st = stat()
        return stat(path, &st) == 0 ? UInt32(st.st_uid) : nil
    }
}
#endif
