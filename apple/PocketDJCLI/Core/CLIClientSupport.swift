import Foundation

// ============================================================================
// MARK: - Client-side policy that must be unit-testable
// ============================================================================
//
// The tool target (main.swift, AgentClient.swift) is not linked into the test bundle, so every
// DECISION it makes lives here as a pure function: how a transport failure maps to an error code,
// how long a request may take, what a valid storefront is.

/// Why an exchange with the agent did not produce a response.
enum CLIClientFailure: Error, Equatable {
    /// Nothing is listening (yet).
    case unreachable(String)
    /// The agent accepted the connection and then went away without answering (quit, crash, idle
    /// exit, hand-over). NOT a rejection — a rejected caller gets a fixed `caller_rejected` frame.
    /// Safe to retry: every v1 command is idempotent.
    case closedWithoutReply
    case timeout
    /// The reply was not a frame this tool understands (malformed / oversize).
    case malformedReply(String)
    /// Whatever is listening failed the tool's identity check.
    case untrustedAgent(String)
    case other(String)

    var isUnreachable: Bool { if case .unreachable = self { return true }; return false }

    var isRetryable: Bool {
        switch self { case .unreachable, .closedWithoutReply: return true; default: return false }
    }

    /// Classify a low-level error thrown by connect/read/write.
    static func classify(_ error: Error) -> CLIClientFailure {
        if let f = error as? CLIClientFailure { return f }
        if let e = error as? CLIFrameError {
            switch e {
            case .truncated: return .closedWithoutReply
            case .malformed: return .malformedReply("the agent sent a reply this tool cannot parse")
            case .oversize(let n): return .malformedReply("the agent sent an oversize reply (\(n) bytes)")
            }
        }
        if let e = error as? POSIXError {
            switch e.code {
            case .EAGAIN, .ETIMEDOUT: return .timeout
            case .ECONNRESET, .EPIPE, .ECONNABORTED, .ENOTCONN: return .closedWithoutReply
            case .ENOENT, .ECONNREFUSED: return .unreachable("\(e.code)")
            default: return .other("\(error)")
            }
        }
        return .other("\(error)")
    }

    /// The error the tool reports for a final (non-retried) failure.
    func errorBody(timeout: TimeInterval) -> CLIErrorBody {
        switch self {
        case .unreachable:
            return CLIErrorBody(.agentUnreachable, "PocketDJ did not start answering in time",
                                hint: "open PocketDJ once, or run: open -gj -a PocketDJ --args --pocketdj-agent")
        case .closedWithoutReply:
            return CLIErrorBody(.agentUnreachable, "the PocketDJ agent closed the connection without answering",
                                hint: "PocketDJ may have quit or restarted; run the command again")
        case .timeout:
            return CLIErrorBody(.timeout, "timed out after \(Int(timeout)) s")
        case .malformedReply(let why):
            return CLIErrorBody(.protocolMismatch, why, hint: "update PocketDJ and reinstall the command-line tool")
        case .untrustedAgent(let why):
            return CLIErrorBody(.agentUntrusted, "refusing to talk to an unverified agent (\(why))",
                                hint: "quit anything that is not PocketDJ and run the command again")
        case .other(let why):
            return CLIErrorBody(.internalError, why)
        }
    }
}

enum CLIClientTimeouts {
    static let base: TimeInterval = 30
    static let perID: TimeInterval = 1
    static let fallback: TimeInterval = 120

    /// The whole-exchange budget when the user gave no `--timeout`: a batch add is sequential on the
    /// agent (lookups + one POST per id + a possible 30 s Retry-After), so it scales with the ids.
    static func `default`(for request: CLIRequest) -> TimeInterval {
        let n = request.strings("songs").count + request.strings("albums").count
        return n == 0 ? fallback : max(fallback, base + perID * Double(n))
    }
}

enum CLIStorefront {
    /// Apple Music storefront codes are two lowercase letters (`us`, `gb`, `jp`).
    static func isValid(_ s: String) -> Bool {
        s.utf8.count == 2 && s.utf8.allSatisfy { $0 >= 0x61 && $0 <= 0x7a }
    }
}

enum CLILaunchPolicy {
    /// Ask LaunchServices to open PocketDJ only when NO instance is alive. Opening a running app
    /// sends it a reopen event: a headless agent would hand over (killing in-flight requests) and a
    /// full app would hide its windows. A live instance is waited for, never re-opened.
    static func shouldOpenApp(runningInstances: Int) -> Bool { runningInstances == 0 }
}
