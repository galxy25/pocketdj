import SwiftUI

// Display telemetry: the reporting store, the `.reportsShown` modifier and the main-thread
// stall probe (docs/design/display-telemetry.md §1, §3, §6, §9).
//
// The store is a plain class, NOT @Observable. Nothing here can make a view redraw, and no view
// reads it. Views only write to it, from `onChange` and appear/disappear, and only after the
// change has been committed.

@MainActor
final class DisplayTelemetry {
    static let shared = DisplayTelemetry()

    private(set) var timeline = DisplayTimeline()
    private(set) var visible: Set<DisplaySurface> = []
    private(set) var shownBy: [DisplaySurface: DisplayShown] = [:]
    private var looks = DisplayLookTracker()

    /// Set by the caller when a surface appears or disappears. Also drops its last report on
    /// disappear so a closed sheet can never look stale.
    func surfaceAppeared(_ surface: DisplaySurface, at now: Date = Date()) {
        visible.insert(surface)
        timeline.append("surface \(surface.rawValue) appeared", at: now)
    }

    func surfaceDisappeared(_ surface: DisplaySurface, at now: Date = Date()) {
        visible.remove(surface)
        shownBy[surface] = nil
        timeline.append("surface \(surface.rawValue) gone", at: now)
    }

    /// Called from `.reportsShown` after a view has committed a new value.
    func committed(_ surface: DisplaySurface, songId: String?, title: String?, coverAlbumId: String?,
                   coverResult: DisplayCoverResult = .unknown,
                   at now: Date = Date()) {
        let report = DisplayShown(surface: surface, songId: songId, title: title,
                                  coverAlbumId: coverAlbumId, coverResult: coverResult, at: now)
        shownBy[surface] = report
        timeline.append("shown \(surface.rawValue) song=\(songId ?? "none")", at: now)
    }

    /// Runs one comparison and reports this look: new incidents, still-showing mismatches, resolved ones.
    func lookReport(model: DisplayLayer?, audio: DisplayLayer?, card: DisplayLayer?, widget: DisplayLayer?,
                    expect: DisplayExpectations = .none, at now: Date = Date()) -> DisplayLookReport {
        let raw = DisplayComparer.compare(model: model, audio: audio, card: card, widget: widget,
                                          shown: Array(shownBy.values), visible: visible, expect: expect)
        return looks.look(raw, at: now)
    }

    /// Only the new incidents of one look (each confirmed mismatch once).
    func compare(model: DisplayLayer?, audio: DisplayLayer?, card: DisplayLayer?, widget: DisplayLayer?,
                 expect: DisplayExpectations = .none, at now: Date = Date()) -> [DisplayFinding] {
        lookReport(model: model, audio: audio, card: card, widget: widget, expect: expect, at: now).incidents
    }

    /// Adds a line to the timeline. The timeline itself stays private to the store.
    func note(_ text: String, at now: Date) { timeline.append(text, at: now) }

    /// One trace line into the timeline AND the diag log (`[display]` category). Callers pass ids
    /// and state words only, never titles, lyrics, tokens or addresses.
    static func trace(_ text: String) {
        shared.note(text, at: Date())
        DiagLog.shared.log("display", text)
    }

    /// Forget pending looks when the song changes. Open mismatches resolve; their durations are returned for logging.
    @discardableResult
    func resetLooks(at now: Date = Date()) -> [DisplayResolvedLine] { looks.reset(at: now) }

    /// A difference is waiting for its second look (the watch must look again in `secondLookDelay`).
    var hasPendingLook: Bool { looks.hasPending }
}

/// Reports what a view shows. Put ONE call on the view that renders the value, after the values
/// it renders from. It fires on every committed change and on appear, and on disappear it tells
/// the store the surface is gone.
///
///     .reportsShown(surface: .deck, songId: song?.id, title: song?.title, coverAlbumId: song?.albumId)
extension View {
    func reportsShown(surface: DisplaySurface, songId: String?, title: String?, coverAlbumId: String?,
                     coverResult: DisplayCoverResult = .unknown) -> some View {
        modifier(ReportsShownModifier(surface: surface, songId: songId, title: title, coverAlbumId: coverAlbumId,
                                      coverResult: coverResult))
    }
}

private struct ReportsShownModifier: ViewModifier {
    let surface: DisplaySurface
    let songId: String?
    let title: String?
    let coverAlbumId: String?
    let coverResult: DisplayCoverResult

    /// One value that changes whenever any reported field changes.
    private var stamp: String { "\(songId ?? "-")|\(title ?? "-")|\(coverAlbumId ?? "-")|\(coverResult.rawValue)" }

    func body(content: Content) -> some View {
        content
            .onAppear {
                DisplayTelemetry.shared.surfaceAppeared(surface)
                DisplayTelemetry.shared.committed(surface, songId: songId, title: title, coverAlbumId: coverAlbumId, coverResult: coverResult)
            }
            .onChange(of: stamp) { _, _ in
                DisplayTelemetry.shared.committed(surface, songId: songId, title: title, coverAlbumId: coverAlbumId, coverResult: coverResult)
            }
            .onDisappear { DisplayTelemetry.shared.surfaceDisappeared(surface) }
    }
}

/// Watches for a frozen main thread. A background timer pings the main queue; a reply later than
/// `threshold` is logged as `[hang] ms= phase= last=`. Runs only while the app is active and
/// playing, so it adds no work in the background.
final class DisplayStallProbe: @unchecked Sendable {
    static let shared = DisplayStallProbe()
    static let threshold: TimeInterval = 1.0
    static let period: TimeInterval = 1.0

    private let lock = NSLock()
    private var running = false
    private var thread: Thread?

    /// Read on the main queue when a stall is measured, so the caller can say what was happening.
    var phase: () -> String = { "unknown" }
    var lastEvent: () -> String = { "none" }
    /// Receives the finished line. Default writes to the diagnostic log.
    var sink: @MainActor (String) -> Void = { line in DiagLog.shared.log("display", line) }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        running = true
        let t = Thread { [weak self] in
            while let probe = self, probe.isRunning {
                let sent = Date()
                DispatchQueue.main.async { [weak probe] in
                    guard let probe else { return }
                    let delay = Date().timeIntervalSince(sent)
                    if delay > Self.threshold {
                        MainActor.assumeIsolated { probe.sink("[hang] ms=\(Int(delay * 1000)) phase=\(probe.phase()) last=\(probe.lastEvent())") }
                    }
                }
                Thread.sleep(forTimeInterval: Self.period)
            }
        }
        t.name = "pdj-display-stall-probe"
        thread = t
        t.start()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        running = false
        thread = nil
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }
}

/// Decides WHEN to compare (docs/design/display-telemetry.md §2) and turns findings into a log
/// line and an incident. Runs only while the app is active, on a half-second tick. Reads the
/// model through closures; reading it outside a view body registers no observation, so it cannot
/// make a view redraw.
@MainActor
final class DisplayWatch {
    struct Sources {
        var model: () -> DisplayLayer?
        var audio: () -> DisplayLayer?
        var card: () -> DisplayLayer?
        var expect: () -> DisplayExpectations
        var playing: () -> Bool
        /// Which backend owns the audio right now ("ripServer", "appleMusic", …; "none" when idle).
        var backend: () -> String = { "none" }
        /// Identity of the SetlistPlayer instance, so a second instance shows in the snapshot.
        var setlist: () -> String = { "none" }
    }

    static let shared = DisplayWatch()
    static let tick: UInt64 = 500_000_000
    static let songSettle: TimeInterval = 2
    static let foregroundSettle: TimeInterval = 1
    static let periodic: TimeInterval = 30

    var sources: Sources?
    /// Set from the active scene (the widget sync object lives on the App, not in the init scope).
    var widgetLayer: () -> DisplayLayer? = { nil }
    /// What the CarPlay Up Next "Now Playing" row last showed; nil when no Up Next list is on the stack.
    var carplayLayer: () -> DisplayLayer? = { nil }
    private var lastCarplayStale: String?
    private var loop: Task<Void, Never>?
    private(set) var carPlayConnected = false
    private var lastSong: String?
    private var lastAudio: String?
    private var songSince = Date.distantPast
    private var nextLook: Date?
    private var lastPeriodic = Date.distantPast
    /// Comparisons actually run (for tests: the follow-up look and the Mix skip).
    private(set) var lookCount = 0

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: DisplayWatch.tick)
                guard let self else { return }
                self.tick(Date())
            }
        }
    }

    /// True while the watch loop runs (tests and the CarPlay keep-alive rule read it).
    var isWatching: Bool { loop != nil }

    /// Stops on background, except while CarPlay is connected. A head unit is mostly used with the
    /// phone locked, and the stale Up Next row is only found by the watch, so it must keep looking.
    func stop() {
        guard !carPlayConnected else { return }
        loop?.cancel()
        loop = nil
    }

    /// CarPlay connect or disconnect. Connect starts the watch even in the background; disconnect stops
    /// it only when the app is not active (a foreground watch keeps running and stops at the next background).
    func setCarPlayConnected(_ on: Bool, appActive: Bool) {
        carPlayConnected = on
        if on {
            start()
        } else if !appActive {
            loop?.cancel()
            loop = nil
        }
    }

    /// Foreground, CarPlay connect or disconnect: compare after a short settle.
    func noteEvent(_ what: String, settle: TimeInterval = DisplayWatch.foregroundSettle) {
        DisplayTelemetry.shared.note("event \(what)", at: Date())
        nextLook = Date().addingTimeInterval(settle)
    }

    func tick(_ now: Date) {
        guard let s = sources, let model = s.model() else { return }
        let audioId = s.audio()?.songId
        if audioId != lastAudio {
            let from = lastAudio ?? "none"
            lastAudio = audioId
            // The engine's song changed. An adopt normally follows in the same turn; if the model
            // still disagrees, the look below (one settle later) is the proof.
            DisplayTelemetry.trace("audio-change from=\(from) to=\(audioId ?? "none") "
                + "model=\(model.songId ?? "none") backend=\(s.backend())")
            nextLook = now.addingTimeInterval(DisplayWatch.foregroundSettle)
        }
        if model.songId != lastSong {
            lastSong = model.songId
            songSince = now
            DisplayTelemetry.shared.note("song now \(model.songId ?? "none") \(model.title ?? "")", at: now)
            logResolved(DisplayTelemetry.shared.resetLooks(at: now))
            nextLook = now.addingTimeInterval(DisplayWatch.songSettle)
        }
        if let due = nextLook, now >= due {
            nextLook = nil
            look(now)
        }
        if s.playing(), now.timeIntervalSince(lastPeriodic) >= DisplayWatch.periodic {
            lastPeriodic = now
            look(now)
        }
    }

    /// One "resolved" line per mismatch that cleared (or was open when the song changed).
    private func logResolved(_ lines: [DisplayResolvedLine]) {
        for r in lines {
            DiagLog.shared.log("display", "resolved key=\(DisplayRedact.clean(r.key, limit: 120)) lastedS=\(r.lastedS)")
        }
    }

    private func look(_ now: Date) {
        guard let s = sources, let model = s.model() else { return }
        // Mix owns the card and the audio while it plays: the setlist model is not what sounds, so no comparison.
        guard !s.expect().mixOwnsCard else { return }
        lookCount += 1
        checkCarPlayRow(model: model, now: now)
        var m = model
        m.at = songSince
        let report = DisplayTelemetry.shared.lookReport(
            model: m, audio: s.audio(), card: s.card(), widget: widgetLayer(), expect: s.expect(), at: now)
        // A difference seen for the first time waits for its second look, whether or not anything plays
        // (a paused deck, an Apple Music row). The follow-up is `secondLookDelay` later, not the periodic look.
        if DisplayTelemetry.shared.hasPendingLook {
            nextLook = now.addingTimeInterval(DisplayComparer.secondLookDelay)
        }
        logResolved(report.resolved)
        for still in report.stillShowing {
            DiagLog.shared.log("display", "still-mismatched key=\(DisplayRedact.clean(still.key, limit: 120)) forS=\(still.forS)")
        }
        // "ok" only when nothing is open: a mismatch still on screen is never reported as ok.
        if report.incidents.isEmpty && report.stillShowing.isEmpty && report.resolved.isEmpty {
            DiagLog.shared.log("display", "ok song=\(model.songId ?? "none")")
            return
        }
        guard !report.incidents.isEmpty else { return }
        // One incident per confirmed mismatch: this line, the report and the timeline are written once.
        for f in report.incidents {
            let line = "MISMATCH place=\(f.place) kind=\(f.kind.rawValue) field=\(f.field?.rawValue ?? "-") "
                + "expected=\(DisplayRedact.clean(f.expected ?? "-", limit: 80)) "
                + "actual=\(DisplayRedact.clean(f.actual ?? "-", limit: 80)) "
                + "modelAgeS=\(Int(now.timeIntervalSince(songSince)))"
            DiagLog.shared.log("display", line)
            IncidentReporter.report(type: .displayStale,
                                    context: ["songId": model.songId ?? "none",
                                              "detail": "place=\(f.place) field=\(f.field?.rawValue ?? "-")"])
        }
        DiagLog.shared.log("display", "timeline " + DisplayTelemetry.shared.timeline.lines(last: 40).joined(separator: " | "))
    }
}

extension DisplayWatch {
    /// The CarPlay Up Next "Now Playing" row is built only when CarPlay builds or refreshes the
    /// list. While the list is on the stack, a row that names another song than the model is stale.
    /// Logged once per (row, model) pair so a long stale stretch does not repeat every look.
    func checkCarPlayRow(model: DisplayLayer, now: Date) {
        guard let row = carplayLayer(), let rowId = row.songId, let modelId = model.songId else {
            lastCarplayStale = nil
            return
        }
        if rowId == modelId {
            lastCarplayStale = nil
            return
        }
        let key = "\(rowId)>\(modelId)"
        guard key != lastCarplayStale else { return }
        lastCarplayStale = key
        DiagLog.shared.log("display", "carplay upnext stale row=\(rowId) model=\(modelId) "
            + "rowAgeS=\(Int(now.timeIntervalSince(row.at)))")
    }

    /// One line of all the layers at a scene change (`.background` / `.active`). The watch
    /// stops in the background, so this is the only record of what each layer held when the
    /// app went away and came back. Ages are seconds since each layer's last write.
    func logSnapshot(_ tag: String, widgetPublishedAt: Date?, now: Date = Date()) {
        func age(_ d: Date?) -> String { d.map { String(format: "%.1f", now.timeIntervalSince($0)) } ?? "-" }
        guard let s = sources else { DisplayTelemetry.trace("snapshot \(tag) no-sources"); return }
        let model = s.model()
        let audio = s.audio()
        let card = NowPlayingCardPublisher.shared.last
        let text = "snapshot \(tag) model=\(model?.songId ?? "none") audio=\(audio?.songId ?? "none") "
            + "backend=\(s.backend()) card=\(card?.writer ?? "none") cardTitle=\(DisplayRedact.clean(card?.title ?? "-", limit: 60)) "
            + "cardAgeS=\(age(card?.at)) widget=\(widgetLayer()?.songId ?? "none") widgetAgeS=\(age(widgetPublishedAt)) "
            + "setlist=\(s.setlist()) carplay=\(carplayLayer()?.songId ?? "none") carplayAgeS=\(age(carplayLayer()?.at)) "
            + "playing=\(s.playing() ? 1 : 0)"
        DisplayTelemetry.trace(text)
    }

    /// The current comparison as one short line, for "Report a problem". Uses the raw findings
    /// (no second look) so the report shows what is wrong right now.
    func reportSnapshot(now: Date = Date()) -> (songId: String, comparison: String) {
        guard let s = sources, let model = s.model() else { return ("none", "nothing queued") }
        var m = model
        m.at = songSince
        let tel = DisplayTelemetry.shared
        let raw = DisplayComparer.compare(model: m, audio: s.audio(), card: s.card(), widget: widgetLayer(),
                                          shown: Array(tel.shownBy.values), visible: tel.visible,
                                          expect: s.expect())
        let findings = raw.map { "\($0.kind.rawValue):\($0.place).\($0.field?.rawValue ?? "-")" }
        let shown = tel.shownBy.values.map { "\($0.surface.rawValue)=\($0.songId ?? "none")" }.sorted()
        let text = "model=\(model.songId ?? "none") shown=[\(shown.joined(separator: ","))] "
            + "findings=[\(findings.joined(separator: ","))] modelAgeS=\(Int(now.timeIntervalSince(songSince)))"
        return (model.songId ?? "none", DisplayRedact.clean(text, limit: 600))
    }
}
