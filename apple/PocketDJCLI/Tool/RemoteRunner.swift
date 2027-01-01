import Foundation
import Network

typealias StreamRemoteLinkTarget = NWEndpoint

/// The tool's side of `pocketdj remote`: the pairing file, discovery and the exchange.
enum RemoteRunner {
    // MARK: Pairing file (0600, inside the tool's own group container)

    static func file(home: URL) -> URL {
        CLIChannelPaths.directory(home: home).appendingPathComponent("remotes.json")
    }

    static func load(_ url: URL) throws -> [StreamRemotePairing] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([StreamRemotePairing].self, from: Data(contentsOf: url))
    }

    static func save(_ list: [StreamRemotePairing], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Created 0600 before any key is written, then moved into place.
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".remotes-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: try JSONEncoder().encode(list),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: Entry

    static func run(_ inv: CLIInvocation) -> CLIResponse {
        final class Box: @unchecked Sendable { var r: CLIResponse? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached { box.r = await answer(inv); done.signal() }
        done.wait()
        return box.r ?? .failure(id: "local", CLIErrorBody(.internalError, "no answer"))
    }

    private static func ok(_ message: String, _ more: [String: CLIJSONValue] = [:]) -> CLIResponse {
        .success(id: "local", data: .object(more.merging(["message": .string(message)]) { a, _ in a }))
    }

    private static func answer(_ inv: CLIInvocation) async -> CLIResponse {
        do {
            let url = file(home: CommandRunner.realHome())
            var saved = try load(url)
            switch StreamRemoteCommand.action(inv) {
            case "pair":
                let p = try await pair(inv)
                saved.removeAll { $0.serverId == p.serverId }
                saved.append(p)
                try save(saved, to: url)
                return ok("paired with \(p.serverName)")
            case "devices":
                return ok(saved.isEmpty ? "no paired devices" : "paired devices:",
                          ["devices": .array(saved.map { .object(["name": .string($0.serverName), "id": .string($0.serverId)]) })])
            case "unpair":
                let p = try pick(saved, inv)
                try save(saved.filter { $0.serverId != p.serverId }, to: url)
                return ok("removed \(p.serverName) here; remove this remote in PocketDJ > Settings > Remote control too")
            default:
                guard let request = try StreamRemoteCommand.remoteRequest(inv) else { throw StreamRemoteError.protocolError("no request") }
                let p = try pick(saved, inv)
                var r = try await exchange(request, p, inv)
                r.agent = nil
                return r
            }
        } catch let e as StreamRemoteError { return .failure(id: "local", e.body)
        } catch let e as CLIUsageError { return .failure(id: "local", CLIErrorBody(.badRequest, e.message, hint: e.hint))
        } catch { return .failure(id: "local", CLIErrorBody(.internalError, "could not read or save the pairing: \(error.localizedDescription)")) }
    }

    private static func pick(_ saved: [StreamRemotePairing], _ inv: CLIInvocation) throws -> StreamRemotePairing {
        let list = inv.value("device").map { want in saved.filter { $0.serverName.localizedCaseInsensitiveContains(want) } } ?? saved
        guard let first = list.first else {
            throw CLIUsageError(saved.isEmpty ? "this Mac is not paired with a PocketDJ yet" : "no paired device by that name",
                                hint: saved.isEmpty ? "run: pocketdj remote pair" : "see: pocketdj remote devices")
        }
        guard list.count == 1 else {
            throw CLIUsageError("several paired devices: \(list.map(\.serverName).joined(separator: ", "))", hint: "choose one with --device NAME")
        }
        return first
    }

    private static func parsedHost(_ raw: String) throws -> StreamRemoteLinkTarget {
        guard let e = StreamRemoteClient.endpoint(host: raw) else { throw CLIUsageError("--host is not an address") }
        return e
    }

    /// The advertised id is public, so another device can copy it. Try each match, but move on only
    /// while nothing has been sent: a command must never run twice.
    private static func exchange(_ request: CLIRequest, _ p: StreamRemotePairing, _ inv: CLIInvocation) async throws -> CLIResponse {
        var targets: [StreamRemoteLinkTarget] = []
        var failure: String?
        if let h = inv.value("host") { targets = [try parsedHost(h)] } else {
            let id = p.serverId
            let r = await StreamRemoteClient.browse(seconds: 6) { $0.contains { $0.serverId == id } }
            targets = r.found.filter { $0.serverId == id }.map(\.endpoint)
            failure = r.failure
            if let h = p.host { targets.append(try parsedHost(h)) }
        }
        var last: StreamRemoteError?
        for t in targets {
            for attempt in 1...2 {
                do {
                    let link = try await StreamRemoteClient.connect(t)
                    return try await StreamRemoteClient.send(request, link: link, pairing: p, timeout: inv.timeout ?? 30)
                } catch let e as StreamRemoteError {
                    switch e {
                    case .droppedBeforeCommand where attempt == 1: last = e; continue
                    case .unreachable, .wrongPeer, .notPaired, .droppedBeforeCommand: last = e
                    default: throw e
                    }
                }
                break
            }
        }
        throw last ?? .unreachable("\(p.serverName) was not found on this network\(failure.map { " (\($0))" } ?? "")")
    }

    private static func pair(_ inv: CLIInvocation) async throws -> StreamRemotePairing {
        let target: StreamRemoteLinkTarget
        if let h = inv.value("host") { target = try parsedHost(h) } else {
            err("looking for PocketDJ…")
            let want = inv.value("device")
            @Sendable func match(_ l: [StreamRemoteClient.Found]) -> [StreamRemoteClient.Found] {
                l.filter { f in want.map { f.name.localizedCaseInsensitiveContains($0) } ?? true }
            }
            // Listen the full time without a name: a second device must not be missed.
            let (found, failure) = await StreamRemoteClient.browse(seconds: want == nil ? 4 : 10) { want != nil && !match($0).isEmpty }
            let list = match(found)
            guard let first = list.first else {
                throw StreamRemoteError.unreachable("no PocketDJ was found on this network\(failure.map { " (\($0))" } ?? "")")
            }
            guard list.count == 1 else {
                throw CLIUsageError("found several: \(list.map(\.name).joined(separator: ", "))", hint: "choose one with --device NAME")
            }
            target = first.endpoint
        }
        let link = try await StreamRemoteClient.connect(target)
        var p = try await StreamRemoteClient.pair(link: link, clientName: Host.current().localizedName ?? "Mac") { code, name in
            err("""
            \(name) is showing a number. It must be:   \(code.prefix(3)) \(code.suffix(3))
            Same number: tap Allow there. Different number: tap Don't Allow.
            """)
        }
        p.host = inv.value("host")
        return p
    }
}
