import Foundation
#if os(iOS)
import UIKit
import BackgroundTasks
#elseif os(macOS)
import AppKit
#endif

/// A tiny main-actor bridge (the `RipReconcileBridge` pattern) so the app/scene delegates — which
/// hold no store references — can finalize an in-flight mix recording on an ORDERLY exit (macOS
/// Cmd-Q, iOS willTerminate). The app sets `finalize` at launch to
/// `{ mixRecorder.stop(); mixSessions.flush() }`: stop files the take's metadata and the flush
/// writes it to disk SYNCHRONOUSLY (the store's normal save is an async actor write that loses
/// the race with `.terminateNow`/exit()), so even if the process dies before the async
/// `finishWriting` completes, the flushed fragments + persisted metadata make the take playable —
/// no orphan-recovery pass needed. (No exit hook runs on a CRASH; that path is covered by
/// fragments + launch-time orphan recovery.)
@MainActor
final class RecordingExitBridge {
    static let shared = RecordingExitBridge()
    var finalize: (() -> Void)?
}

#if os(iOS)
/// iOS app delegate — the home for the two things SwiftUI can't express:
///   • `application(_:handleEventsForBackgroundURLSession:completionHandler:)`, which the
///     system calls (relaunching the app if needed) when a background download finishes — we
///     stash the completion handler on the shared `TransferCoordinator`, which calls it once
///     from `urlSessionDidFinishEvents`;
///   • BGTaskScheduler registration/handling for the burn-drain + rip-reconcile tasks.
///
/// The delegate reaches the SAME coordinator the SwiftUI `@State` stores use via
/// `TransferCoordinator.shared` (the adaptor is instantiated by SwiftUI, so we can't thread an
/// instance in — the process-wide singleton keeps ownership consistent).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Force the background session into existence so its delegate is alive at launch —
        // a cold background relaunch can then finish in-flight files before the normal store
        // wiring runs.
        TransferCoordinator.shared.activate()
        registerBackgroundTasks()
        return true
    }

    /// The system relaunches the app (if needed) and calls this when a background URLSession
    /// finishes its events. Stash the handler; the coordinator invokes it from
    /// `urlSessionDidFinishEvents` (on the main thread, exactly once).
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == TransferCoordinator.sessionIdentifier else { completionHandler(); return }
        TransferCoordinator.shared.activate()
        TransferCoordinator.shared.backgroundCompletionHandler = completionHandler
    }

    /// Best-effort: an orderly termination (rare on iOS — most exits are suspend/jetsam, and no
    /// hook runs on a crash) files an in-flight take instead of leaving a crash orphan.
    func applicationWillTerminate(_ application: UIApplication) {
        MainActor.assumeIsolated {
            RecordingExitBridge.shared.finalize?()
            DiagRemoteDebug.shared.terminating()   // run marker: a clean end, not a kill
        }
    }

    // MARK: Silent push (remote debug — docs/design/remote-diag-requests.md)

    /// A content-available push carrying `pdjDiag` wakes the app for ~30 s: answer the signed
    /// request (or poll the inbox) and upload, then complete. Anything else: no data.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard userInfo["pdjDiag"] != nil else { completionHandler(.noData); return }
        nonisolated(unsafe) let info = userInfo
        // Finish well inside the system's ~30 s budget even if the network hangs: the work and a
        // 25 s deadline RACE, and whichever lands first calls the handler exactly once. (A task
        // group would wait for the loser — an in-flight PUT ignores cancellation — and overshoot.)
        let once = PushCompletionOnce(completionHandler)
        Task { @MainActor in
            let answered = await DiagRemoteDebug.shared.handlePush(info)
            once.finish(answered ? .newData : .noData)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            once.finish(.noData)
        }
    }

    // MARK: APNs device token (Music with Friends pushes)

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushRegistrationService.shared.handleToken(deviceToken) }
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Log only — the 4 s poll is the fallback everywhere.
        print("[push] register failed: \(error.localizedDescription)")
    }

    // MARK: BGTaskScheduler

    private func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: TransferCoordinator.burnDrainTaskId, using: nil) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Self.handleBurnDrain(task)
        }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: TransferCoordinator.ripReconcileTaskId, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            Self.handleRipReconcile(task)
        }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: StorageManager.bgTaskId, using: nil) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Self.handleStoragePrune(task)
        }
    }

    /// BGProcessingTask: re-arm itself, reconcile any stuck transfers (the background session
    /// keeps running tasks alive; this just repairs orphaned records), then complete.
    private static func handleBurnDrain(_ task: BGProcessingTask) {
        scheduleBurnDrain()
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        // `reconcileOnLaunch` finishes asynchronously (it calls `session.getAllTasks`), so
        // complete the BGTask from INSIDE that async callback (mirroring handleRipReconcile) —
        // not synchronously right after firing it, which would mark the task done before the
        // reconcile actually ran.
        TransferCoordinator.shared.reconcileOnLaunch {
            task.setTaskCompleted(success: true)
        }
    }

    /// BGAppRefreshTask: re-arm itself, refresh the public rips manifest so a collection RIP's
    /// progress reconciles, then complete. The rip itself is server-side; we only catch up the
    /// client view.
    private static func handleRipReconcile(_ task: BGAppRefreshTask) {
        scheduleRipReconcile()
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        Task {
            await RipReconcileBridge.shared.refresh?()
            task.setTaskCompleted(success: true)
        }
    }

    /// BGProcessingTask: re-arm itself, run the storage manager's once-a-day soft-cap
    /// prune (a no-op when the cap is unset or the last run is <20 h old — the gate lives
    /// in `StorageManager.pruneIfDue`), then complete.
    private static func handleStoragePrune(_ task: BGProcessingTask) {
        scheduleStoragePrune()
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        Task {
            await StoragePruneBridge.shared.prune?()
            task.setTaskCompleted(success: true)
        }
    }

    // MARK: Submit / re-arm (called from the .background scenePhase hook + each handler)

    static func scheduleBackgroundTasks() {
        scheduleBurnDrain()
        scheduleRipReconcile()
        scheduleStoragePrune()
    }

    private static func scheduleBurnDrain() {
        let request = BGProcessingTaskRequest(identifier: TransferCoordinator.burnDrainTaskId)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    private static func scheduleRipReconcile() {
        let request = BGAppRefreshTaskRequest(identifier: TransferCoordinator.ripReconcileTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Disk-only work (no network / power constraints). Asks for a ~6 h deferral; the
    /// once-a-day arbiter is `pruneIfDue`'s own gate, so an early or repeated fire is safe.
    private static func scheduleStoragePrune() {
        let request = BGProcessingTaskRequest(identifier: StorageManager.bgTaskId)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 6 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }
}

/// Calls a background-fetch completion handler at most once (the push work and its deadline race).
@MainActor
final class PushCompletionOnce {
    private var handler: ((UIBackgroundFetchResult) -> Void)?
    nonisolated init(_ handler: @escaping (UIBackgroundFetchResult) -> Void) { self.handler = handler }
    func finish(_ result: UIBackgroundFetchResult) {
        guard let h = handler else { return }
        handler = nil
        h(result)
    }
}

/// A tiny main-actor bridge so the storage-prune BGTask (which has no store references)
/// can run the daily soft-cap prune. The app sets `prune` at launch to
/// `{ storage.pruneIfDue() }`. Mirrors `RipReconcileBridge`.
@MainActor
final class StoragePruneBridge {
    static let shared = StoragePruneBridge()
    var prune: (() async -> Void)?
}

/// A tiny main-actor bridge so the BGAppRefreshTask (which has no store references) can refresh
/// the rips manifest. The app sets `refresh` at launch to `{ await rips.refreshManifest() }`.
@MainActor
final class RipReconcileBridge {
    static let shared = RipReconcileBridge()
    var refresh: (() async -> Void)?
}
#elseif os(macOS)
/// macOS scene delegate — macOS does NOT suspend the way iOS does and BGTaskScheduler is
/// unavailable, so this only forces the background session into existence (its completion is
/// delivered through the session delegate directly, with no `handleEventsForBackgroundURLSession`
/// handler dance).
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        TransferCoordinator.shared.activate()
    }

    /// Cmd-Q mid-recording: file the take's metadata + kick off finalize BEFORE the process goes
    /// down. Cheap and reliable on macOS (unlike iOS, quits here are orderly by default).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            RecordingExitBridge.shared.finalize?()
            DiagRemoteDebug.shared.terminating()   // run marker: a clean end, not a kill
        }
        return .terminateNow
    }

    /// Remote-debug push (macOS is not suspended, so no completion budget to honour).
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard userInfo["pdjDiag"] != nil else { return }
        nonisolated(unsafe) let info = Dictionary(uniqueKeysWithValues: userInfo.map { (AnyHashable($0.key), $0.value) })
        Task { @MainActor in _ = await DiagRemoteDebug.shared.handlePush(info) }
    }

    // MARK: APNs device token (Music with Friends pushes)

    func application(_ application: NSApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushRegistrationService.shared.handleToken(deviceToken) }
    }

    func application(_ application: NSApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Log only — the 4 s poll is the fallback everywhere.
        print("[push] register failed: \(error.localizedDescription)")
    }
}
#endif
