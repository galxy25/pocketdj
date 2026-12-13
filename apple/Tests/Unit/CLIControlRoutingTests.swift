import XCTest
@testable import PocketDJ

/// A backend holder the resolver reads at CALL time, like the app's stores that appear after startup.
@MainActor
private final class LateBackends {
    var backend: CLIControlBackend?
    var rips: CLIRipBackend?
}

/// Rips in the headless shape: the agent cannot see a song's job, so it answers nil.
@MainActor
private final class HeadlessShapedRips: CLIRipBackend {
    func queue(songIds: [String], appleMusicIds: [String], title: String?, artist: String?) async -> [CLIJSONValue] { [] }
    func status(jobIds: [String]) async -> [CLIJSONValue] { [] }
    func songJobs(songIds: [String]) -> [CLIJSONValue]? { nil }
}

/// Routing and error shaping of the control surface: late backends, handler lifetime, readable errors.
@MainActor
final class CLIControlRoutingTests: XCTestCase {

    private func request(_ command: String, _ args: [String: CLIJSONValue] = [:]) -> CLIRequest {
        CLIRequest(command: command, args: args)
    }

    /// Regression: the backends used to be resolved once when the handlers were registered (in
    /// `PocketDJApp.init`, before IntentServices existed), so the service stayed nil for the app's life.
    func testBackendIsResolvedPerRequestNotAtRegistration() async {
        let late = LateBackends()
        let service = CLIControlService(resolveBackend: { late.backend }, resolveRips: { late.rips },
                                        snapshot: { .object([:]) })
        let handlers = service.handlers()
        let settingsGet = request("settings.get", ["keys": .array([.string("scratchEnabled")])])

        let before = await handlers["settings.get"]!(settingsGet)
        XCTAssertEqual(before.error?.code, .appRequired, "no backend yet: the request needs the full app")

        late.backend = FakeControlBackend()
        let after = await handlers["settings.get"]!(settingsGet)
        XCTAssertTrue(after.ok, "once the app's backend exists the same handler answers")
    }

    /// Regression: the handlers captured `[unowned self]` in a service that the registering scope let
    /// go of, so the first request trapped. The handlers must keep their service alive.
    func testHandlersOutliveTheServiceThatMadeThem() async {
        func makeHandlers() -> [String: CLIControlService.Handler] {
            let service = CLIControlService(backend: FakeControlBackend(), rips: nil, snapshot: { .object([:]) })
            return service.handlers()
        }
        let handlers = makeHandlers()
        let r = await handlers["settings.get"]!(request("settings.get", ["keys": .array([.string("scratchEnabled")])]))
        XCTAssertTrue(r.ok)
    }

    /// Headless rip status for a song cannot be answered (the job lives in the app), so it must hand
    /// over. An empty list would read as "no job".
    func testHeadlessRipStatusForASongHandsOver() async {
        let service = CLIControlService(resolveBackend: { nil }, resolveRips: { HeadlessShapedRips() },
                                        snapshot: { .object([:]) })
        let r = await service.handlers()["rip.status"]!(request("rip.status", ["songs": .array([.string("s1")])]))
        XCTAssertEqual(r.error?.code, .appRequired)
    }

    /// Intent errors must read as the sentence the app shows, never as an enum case name, and an
    /// empty collection is a user-level error rather than an internal one.
    func testIntentErrorsReadAsSentences() {
        let notFound = CLIControlFailure.from(PocketDJIntentError.songNotFound).body
        XCTAssertEqual(notFound.code, .notFound)
        XCTAssertFalse(notFound.message.contains("songNotFound"), notFound.message)
        XCTAssertFalse(notFound.message.isEmpty)

        let empty = CLIControlFailure.from(PocketDJIntentError.emptyCollection("Road Trip")).body
        XCTAssertEqual(empty.code, .badRequest, "an empty collection is the caller's problem, not an internal error")
        XCTAssertFalse(empty.message.contains("emptyCollection("), empty.message)
    }
}
