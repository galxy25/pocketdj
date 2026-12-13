import Foundation

/// Maps a wire command (`library.add`) to the app-side handler. The SERVER half of the command
/// registry: `CLICommandRegistry` (Core) describes the tool's grammar, this routes what arrives.
/// Adding a command = one `register` call (see `CLIAgentBootstrap.registerHandlers`).
final class CLIAgentRouter {
    typealias Handler = @Sendable (CLIRequest) async -> CLIResponse

    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private let info: CLIAgentInfo

    init(info: CLIAgentInfo) { self.info = info }

    func register(_ command: String, _ handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        handlers[command] = handler
    }

    var registeredCommands: [String] {
        lock.lock(); defer { lock.unlock() }
        return handlers.keys.sorted()
    }

    /// Never throws: every failure is a typed response. Every response carries the agent identity.
    func handle(_ request: CLIRequest) async -> CLIResponse {
        var response: CLIResponse
        if request.v != CLIProtocol.version {
            response = .failure(id: request.id, CLIErrorBody(
                .protocolMismatch, "agent speaks protocol \(CLIProtocol.version), request was \(request.v)",
                hint: "update PocketDJ and reinstall the command-line tool"))
        } else if let h = handler(for: request.command) {
            response = await h(request)
            response.id = request.id
        } else {
            response = .failure(id: request.id, CLIErrorBody(
                .unknownCommand, "this PocketDJ does not know '\(request.command)'",
                hint: "the tool may be newer than the app; update PocketDJ"))
        }
        response.agent = info
        return response
    }

    private func handler(for command: String) -> Handler? {
        lock.lock(); defer { lock.unlock() }
        return handlers[command]
    }
}
