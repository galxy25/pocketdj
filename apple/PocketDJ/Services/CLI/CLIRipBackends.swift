#if os(macOS)
import Foundation

// Rip control for the CLI. The full app queues through `RipsStore` (its UI tracks the same jobs);
// the headless agent talks to the rip server directly with the same job decoding. Neither path
// ever reports a job's `url` or `streamUrl`: those are presigned or tokenised, i.e. credentials.

enum CLIRipWire {
    static func outcome(_ o: RipsStore.RipRequestOutcome) -> String {
        switch o {
        case .ready: return "ready"
        case .queued: return "queued"
        case .inflight: return "inflight"
        case .unknown: return "unknown"
        case .noServer: return "no_server"
        case .failed: return "failed"
        }
    }

    /// `{jobId, songId, phase, pct?, error?}` for a job view. Deliberately has no url fields.
    static func jobJSON(_ job: RipsStore.Job, fallbackSongId: String? = nil) -> CLIJSONValue {
        var o: [String: CLIJSONValue] = [
            "jobId": job.jobId.map { .string($0) } ?? .null,
            "songId": (job.songId ?? fallbackSongId).map { .string($0) } ?? .null,
            "phase": .string(job.phase.rawValue),
        ]
        if let pct = job.progress?.pct { o["pct"] = .int(pct) }
        if let e = job.error, !e.isEmpty { o["error"] = .string(e) }
        return .object(o)
    }

    static func row(_ songId: String, _ outcome: String, jobId: String? = nil, phase: String? = nil) -> CLIJSONValue {
        var o: [String: CLIJSONValue] = ["songId": .string(songId), "outcome": .string(outcome)]
        if let jobId { o["jobId"] = .string(jobId) }
        if let phase { o["phase"] = .string(phase) }
        return .object(o)
    }

    /// Ready / queued are answers; anything in flight is "inflight" (the job is running).
    static func outcome(for job: RipsStore.Job) -> String {
        switch job.phase {
        case .ready: return "ready"
        case .queued: return "queued"
        default: return "inflight"
        }
    }
}

/// The full app's rip control: `RipsStore` (the same door the Rip buttons use).
@MainActor
final class CLIRipBackendLive: CLIRipBackend {
    private let rips: RipsStore

    init(_ rips: RipsStore) { self.rips = rips }

    func queue(songIds: [String], appleMusicIds: [String], title: String?, artist: String?) async -> [CLIJSONValue] {
        var out: [CLIJSONValue] = []
        for (i, id) in songIds.enumerated() {
            let apple = i < appleMusicIds.count ? appleMusicIds[i] : nil
            let outcome = await rips.requestRip(songId: id, title: title ?? "", artist: artist ?? "", appleMusicId: apple)
            let job = rips.jobs[id]
            out.append(CLIRipWire.row(id, CLIRipWire.outcome(outcome), jobId: job?.jobId, phase: job?.phase.rawValue))
        }
        return out
    }

    func status(jobIds: [String]) async -> [CLIJSONValue] {
        let wanted = Set(jobIds)
        var seen = Set<String>()
        var out: [CLIJSONValue] = []
        for job in rips.jobs.values {
            guard let jid = job.jobId, wanted.contains(jid) else { continue }
            seen.insert(jid)
            out.append(CLIRipWire.jobJSON(job))
        }
        for jid in jobIds where !seen.contains(jid) {
            out.append(.object(["jobId": .string(jid), "phase": .string("unknown")]))
        }
        return out
    }

    func songJobs(songIds: [String]) -> [CLIJSONValue]? {
        songIds.compactMap { id in rips.jobs[id].map { CLIRipWire.jobJSON($0, fallbackSongId: id) } }
    }
}

/// The headless agent's rip control: the rip server's own `/rip` and `/jobs/<id>` (no app state).
@MainActor
final class HeadlessRipBackend: CLIRipBackend {
    func queue(songIds: [String], appleMusicIds: [String], title: String?, artist: String?) async -> [CLIJSONValue] {
        guard let target = CLIAgentBootstrap.ripConfig() else {
            return songIds.map { CLIRipWire.row($0, "no_server") }
        }
        var out: [CLIJSONValue] = []
        for (i, id) in songIds.enumerated() {
            let apple = i < appleMusicIds.count ? appleMusicIds[i] : nil
            switch await RipServerService.queueRip(songId: id, title: title ?? "", artist: artist ?? "",
                                                   appleMusicId: apple, urlString: target.url, token: target.token) {
            case .success(let job):
                out.append(CLIRipWire.row(id, CLIRipWire.outcome(for: job), jobId: job.jobId, phase: job.phase.rawValue))
            case .failure:
                out.append(CLIRipWire.row(id, "failed"))
            }
        }
        return out
    }

    func status(jobIds: [String]) async -> [CLIJSONValue] {
        guard let target = CLIAgentBootstrap.ripConfig() else {
            return jobIds.map { .object(["jobId": .string($0), "phase": .string("unknown"), "error": .string("no rip server configured")]) }
        }
        var out: [CLIJSONValue] = []
        for id in jobIds {
            switch await RipServerService.job(id: id, urlString: target.url, token: target.token) {
            case .success(let job): out.append(CLIRipWire.jobJSON(job, fallbackSongId: nil))
            case .failure: out.append(.object(["jobId": .string(id), "phase": .string("unknown")]))
            }
        }
        return out
    }

    /// The app's rips store is the only place a song's job is known: hand over (nil), never "no job".
    func songJobs(songIds: [String]) -> [CLIJSONValue]? { nil }
}
#endif
