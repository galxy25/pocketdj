#if os(iOS)
import CarPlay
import UIKit

/// CarPlay scene entry point. Declared as the CarPlay scene's delegate in the Info.plist
/// UIApplicationSceneManifest (see project.yml). SwiftUI keeps owning the phone's window scene;
/// this owns the head-unit templates. It reaches the SAME app-scoped stores as the phone UI
/// through `IntentServices.shared` (a separate `UIScene` gets no SwiftUI environment) — never
/// its own stores, which would fork a second catalog/mix graph.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var controller: CarPlayController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        let appState: String
        switch UIApplication.shared.applicationState {
        case .active: appState = "fg"
        case .inactive: appState = "inactive"
        case .background: appState = "bg"
        @unknown default: appState = "?"
        }
        let services = IntentServices.shared
        DiagLog.shared.telemetry("car", "connect sceneState=\(appState) "
            + "held=\(services?.setlistPlayer.isHeldForResume == true ? 1 : 0) "
            + "setlistRunning=\(services?.setlistPlayer.isRunning == true ? 1 : 0) "
            + "mixParked=\(services?.mix.hasParkedRestore == true ? 1 : 0) "
            + "mixSounded=\(services?.mix.hasSoundedThisProcess == true ? 1 : 0)")
        let controller = CarPlayController(interfaceController: interfaceController)
        self.controller = controller
        controller.start()
        DisplayWatch.shared.setCarPlayConnected(true, appActive: Self.phoneInFront)
    }

    /// True when the phone itself is in front. `applicationState` can read `.active` while only the
    /// CarPlay scene is up, so the check asks for a foreground window scene instead (CarPlay's scene is not one).
    static var phoneInFront: Bool {
        UIApplication.shared.connectedScenes.contains {
            ($0 as? UIWindowScene)?.activationState == .foregroundActive
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        DiagLog.shared.telemetry("car", "disconnect")
        controller = nil
        DisplayWatch.shared.setCarPlayConnected(false, appActive: Self.phoneInFront)
    }
}

/// Builds + drives the CarPlay template hierarchy from `CarPlayModel`.
/// Root = a tab bar: **Playlists · Pockets · For You**. Collections drill into their songs
/// (with a "Play all" row); a song opens an action sheet (Play now / Add to…). Everything plays
/// through the shared sequencer, so the head unit's Now Playing matches the phone.
///
/// Albums and Artists used to be the third and fourth tabs; the owner replaced both with For You
/// (see `CarPlayModel`'s note where their browse lists were). For You's own rows are New first,
/// In Da Zone second, then a row per collection with suggestions — the phone's order, guaranteed by
/// both surfaces calling `ForYouGrid.tiles` rather than by two lists being kept in step.
@MainActor
final class CarPlayController {
    /// The live controller for the connected head unit (nil when no CarPlay scene is up). The
    /// app-scoped favorites observer (WidgetSync) fans a ♥ change out to this so the Now Playing
    /// heart rebuilds — CarPlay's own scene runs OUTSIDE the SwiftUI environment, so a single
    /// shared observer reaches it through this weak hook rather than a second observation.
    static weak var current: CarPlayController?

    private let interfaceController: CPInterfaceController
    private var model: CarPlayModel?
    /// Tiny artwork cache (albumId → image) so re-browsing doesn't refetch.
    private var artCache: [String: UIImage] = [:]
    /// The currently-pushed Up Next list, kept so an edit can refresh it in place.
    private var upNextTemplate: CPListTemplate?
    /// What the Up Next "Now Playing" row last showed (display telemetry compares it to the model).
    private var upNextRowSongId: String?
    private var upNextRowTitle: String?
    private var upNextRowAt = Date.distantPast
    /// Bumped on every Up Next build. Artwork that lands for an older build is dropped, not drawn.
    private var upNextGeneration = 0
    /// What the list was last built from (rows, index, song). The observer compares against it.
    private var upNextBuilt: CarPlayUpNextSnapshot?
    /// Bumped on each arm of the observation; an older loop exits instead of re-arming.
    private var upNextArmGeneration = 0
    /// The pushed Modes list (the Now Playing Modes button), kept so a switch changed elsewhere refreshes its rows.
    private var modesTemplate: CPListTemplate?
    /// Bumped each time the mode observation is armed; an older observation's callback does nothing.
    private var modesArmGeneration = 0
    /// The Playlists tab + its (expensive, catalog-walked) row section, kept so the one-row
    /// "Continue" section above them can be added/removed without rebuilding the rows.
    private var playlistsTemplate: CPListTemplate?
    private var playlistsRowSection: CPListSection?
    /// The Mix tab, kept so its sections rebuild in place (`updateSections`) on every mix-state
    /// change — CarPlay templates are not observed, so each action + the now-playing fan-out
    /// re-renders it, the same discipline as the Continue row.
    private var mixTemplate: CPListTemplate?
    /// The car's chosen crates. Session-local (a fresh connect starts blank): the durable mix
    /// SESSION is what survives — these two only parameterize the next Start.
    private var mixDeckA: MixSource?
    private var mixDeckB: MixSource?
    private lazy var nowPlayingObserver = CarPlayNowPlayingObserver(controller: self)

    init(interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        CarPlayController.current = self
        DisplayWatch.shared.carplayLayer = { [weak self] in self?.upNextDisplayLayer() }
    }

    func start() {
        // A brief loading root until the catalog is warm, then the real tab bar.
        let loading = CPListTemplate(title: "PocketDJ", sections: [
            CPListSection(items: [CPListItem(text: "Loading…", detailText: nil)])
        ])
        interfaceController.setRootTemplate(loading, animated: false, completion: nil)
        Task { await buildRoot() }
    }

    private func buildRoot() async {
        guard let services = IntentServices.shared else { return }
        let model = CarPlayModel(services: services)
        self.model = model
        await model.ensureReady()
        await model.refreshPocketForNow()

        let playlists = listTemplate(title: "Playlists", tabImageName: "music.note.list",
                                     rows: model.playlists()) { [weak self] row in
            self?.pushSongs(title: row.title, collectionId: row.id, rows: model.songs(inPlaylist: row.id),
                            playAll: { await model.playPlaylist(id: row.id) },
                            shuffleAll: { await model.playPlaylist(id: row.id, shuffle: true) },
                            smartAll: { await model.playPlaylist(id: row.id, shuffle: .smart) })
        }
        // Keep the tab + its CATALOG-WALKED row section so the one-row "Continue" header above them
        // can be added and removed in place. Walking the playlists is the expensive part and happens
        // exactly once; the resume row is cheap and must stay TRUE, so it is rebuilt on every track
        // change rather than advertising a finished track for the rest of the drive.
        playlistsTemplate = playlists
        playlistsRowSection = playlists.sections.first
        refreshResumeRow()
        let pockets = listTemplate(title: "Pockets", tabImageName: "square.stack.fill",
                                   rows: model.pockets()) { [weak self] row in
            self?.pushSongs(title: row.title, collectionId: row.id, rows: model.songs(inPocket: row.id),
                            playAll: { await model.playPocket(id: row.id) },
                            shuffleAll: { await model.playPocket(id: row.id, shuffle: true) },
                            smartAll: { await model.playPocket(id: row.id, shuffle: .smart) })
        }
        let forYou = forYouTemplate(model)
        let mixTab = mixTabTemplate(model)

        // NO Search tab: CarPlay's keyboard search left the app frozen in the vehicle until a
        // force-quit (the head-unit keyboard is blocked in motion and never returned control), so
        // it was removed — and nothing here reintroduces one. For You is a fixed, short list of
        // tiles, built off the FROZEN feed with no catalog sweep and no network on this path, so
        // opening the tab does no work that could block the head unit. Hands-free find is available
        // via Siri / the App Intents.
        //
        // Mix takes the FOURTH and last slot an audio app gets on a CPTabBarTemplate — the tab
        // budget is now spent, so the next tab idea costs one of these four.
        let tabBar = CPTabBarTemplate(templates: [playlists, pockets, forYou, mixTab])
        interfaceController.setRootTemplate(tabBar, animated: true, completion: nil)
        configureNowPlaying()
        // A durable mix session restored at launch stays PARKED through the connect: materializing
        // here built the graph + activated a non-mixable session under the set list's Apple Music
        // player (MusicKit `.interrupted` → "external PAUSE", 3/3 field instances). The Mix tab
        // renders the parked snapshot's summary; its first gesture materializes (CarPlayModel).
        refreshMixTab()
        armMixObservation()
    }

    /// Re-armed observation of the MIX state the tab renders from. The now-playing fan-out
    /// (`WidgetSync.arm`) deliberately observes ZERO MixEngine state, so relying on it left the
    /// Mix tab frozen on engine-driven changes — a lock-screen ⏸, a phone-started mix, or a
    /// plain track transition never re-rendered here, and the stale "⏸ Pause Mix" row's tap
    /// then no-opped on `remotePause`'s idempotency guard (a dead control at 70 mph). This is
    /// the standard re-arming `withObservationTracking` loop; the controller deallocating on
    /// disconnect ends it via the weak self.
    private func armMixObservation() {
        guard let model else { return }
        let mix = model.services.mix
        withObservationTracking {
            _ = mix.autoMixing
            _ = mix.autoPaused
            _ = mix.autoSourceLabel
            // Track changes arrive via `autoStatus` (inequality-guarded "n / count · deck"
            // readout). `onAirTrack` is tracked too — its getter registers the whole
            // DeckState, which glide transitions mutate ~10 Hz for the full pre+post-roll
            // (probed: `mutate` fires observation on every write, changed value or not), but
            // `refreshMixTab`'s signature guard makes each over-fire a string compare, never a
            // template push — and it's what keeps a track hand-loaded onto the live deck from
            // the phone (reachable during a hand-mixing pause) fresh on the car's state row.
            _ = mix.autoStatus
            _ = mix.onAirTrack?.songId
            _ = mix.fxGlideEnabled
            _ = mix.mixGlideEnabled
            _ = mix.onAirBuffering        // streaming: the live row's "Buffering…" detail
            // The Stems row's "Loading…": a handover landing leaves `stemModeOn` unchanged (the
            // intent never moved), so the pending state itself must re-render the tab.
            _ = mix.stemHandover(.a)
            _ = mix.stemHandover(.b)
            // The download run's progress renders on the setup card (and arms the zero-start),
            // so its facts re-render the tab too.
            if let d = model.services.mixDownloader {
                _ = d.isActive
                _ = d.downloadedCount
                _ = d.totalCount
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshMixTab()
                self.armMixObservation()
            }
        }
    }

    // MARK: - Mix tab (two-crate Auto DJ remote)

    /// The Mix tab: a REMOTE CONTROL for the shared `MixEngine`, not a DJ board. Setup = pick a
    /// crate per deck + two glide toggles + one Start (always shuffled auto-mix — no manual deck
    /// loading, no song picking in a car). Live = pause/resume the WHOLE mix, fast/slow skip,
    /// stop. Everything routes through `CarPlayModel` → `IntentServices`/lock-screen seams, so
    /// the phone's Mix tab, the lock screen, and the car all drive the same engine state.
    private func mixTabTemplate(_ model: CarPlayModel) -> CPListTemplate {
        let template = CPListTemplate(title: "Mix", sections: mixSections(model))
        template.tabImage = UIImage(systemName: "dial.medium.fill")
        template.tabTitle = "Mix"
        mixTemplate = template
        return template
    }

    /// The rendered facts of the last Mix-tab build — rebuilds are skipped when nothing the
    /// tab SHOWS changed, so an over-firing observation costs a string compare, never a
    /// template push over the head-unit link.
    private var lastMixSignature: String?

    /// Rebuild the Mix tab's sections in place. Called after every Mix action, from the
    /// now-playing fan-out, and from `armMixObservation`'s change loop, so state changed from
    /// the phone or the lock screen re-renders here too.
    ///
    /// MUST list every mutable fact a Mix-tab row displays: the FX/Tempo/Pitch/Stems rows added
    /// alongside `TVMixControlsRow` parity are included below for exactly that reason — a control
    /// whose live state isn't in this list renders correctly on first appearance (the section
    /// builder always reads live state) but goes stale after its own tap, because the unchanged
    /// signature skips the very `updateSections` call that would show the new value/state.
    func refreshMixTab() {
        guard let model, let mixTemplate else { return }
        let np = model.mixNowPlaying()
        // The rack's full identity — effect AND variety AND on/off per slot. On/off alone would
        // skip the redraw after a swap, leaving CarPlay showing an effect the rack no longer holds.
        let fx = model.mixSlots()
            .map { "\($0.effect.rawValue):\($0.variant.rawValue):\($0.enabled ? 1 : 0)" }
            .joined(separator: "|")
        let stemMutes = Self.mixStemLabels.map { model.isStemMuted($0.name) ? "1" : "0" }.joined()
        let sig = [model.autoMixRunning() ? "1" : "0", model.autoMixPaused() ? "1" : "0",
                   model.autoMixLabel() ?? "", np?.title ?? "", np?.artist ?? "",
                   model.fxGlideOn() ? "1" : "0", model.audioGlideOn() ? "1" : "0",
                   "\(Int(model.slowSkipSeconds()))",
                   model.mixDownloadState().map { "\($0.downloaded)/\($0.total)" } ?? "",
                   model.mixCatalogShortfall().map { "\($0.declared)/\($0.total)" } ?? "",
                   model.crateName(mixDeckA) ?? "", model.crateName(mixDeckB) ?? "",
                   fx, "\(model.mixRate())", "\(model.mixPitch())",
                   model.mixInTransition() ? "1" : "0",
                   model.stemModeOn() ? "1" : "0", model.stemsLoading() ? "1" : "0", stemMutes,
                   model.mixBuffering() ? "1" : "0"]
            .joined(separator: "|")
        guard sig != lastMixSignature else { return }
        lastMixSignature = sig
        mixTemplate.updateSections(mixSections(model))
    }

    /// Dispatches to the setup or live section builder, then appends the Jukebox/QR section to
    /// EITHER — owner, verbatim: "in carplay you should always have a button that shows the
    /// jukebox session qr code for passengers to scan". Before this, `jukeboxSection` was only
    /// appended inside `mixSetupSections`, so the QR-sharing row vanished the instant a mix
    /// started (the tab switches to `mixLiveSections`, which never called it). One shared append
    /// here means the row is in both screens by construction — no way for a future setup/live
    /// section change to silently drop it again.
    private func mixSections(_ model: CarPlayModel) -> [CPListSection] {
        var sections = model.autoMixRunning() ? mixLiveSections(model) : mixSetupSections(model)
        sections.append(jukeboxSection(model))
        return sections
    }

    private func mixSetupSections(_ model: CarPlayModel) -> [CPListSection] {
        let deckA = CPListItem(text: "Deck A", detailText: model.crateName(mixDeckA) ?? "Choose a crate…")
        deckA.accessoryType = .disclosureIndicator
        deckA.handler = { [weak self] _, completion in
            self?.pushCratePicker(deck: .a, model: model); completion()
        }
        let deckB = CPListItem(text: "Deck B",
                               detailText: model.crateName(mixDeckB) ?? "Same as Deck A")
        deckB.accessoryType = .disclosureIndicator
        deckB.handler = { [weak self] _, completion in
            self?.pushCratePicker(deck: .b, model: model); completion()
        }
        let start = CPListItem(text: "▶ Start Mix",
                               detailText: mixDeckA == nil ? "Pick Deck A first"
                                                          : "Shuffled auto-mix")
        start.handler = { [weak self] _, completion in
            guard let self, let a = self.mixDeckA else { completion(); return }
            Task { @MainActor in
                switch await model.startMix(deckA: a, deckB: self.mixDeckB) {
                case .playing:              self.showNowPlaying()
                case .downloading:          self.toast("Downloading — the mix starts when the first track lands")
                case .failed(let error):    self.toast(error)
                }
                self.refreshMixTab()
                completion()
            }
        }
        var sections = [CPListSection(items: [deckA, deckB], header: "Decks", sectionIndexTitle: nil),
                        CPListSection(items: [fxGlideItem(model), audioGlideItem(model)],
                                      header: "Transitions", sectionIndexTitle: nil),
                        CPListSection(items: [start])]
        // ZERO-START state: the run is pulling and the mix starts itself on the first landing.
        if let d = model.mixDownloadState() {
            let row = CPListItem(text: "Downloading \(d.downloaded) of \(d.total)",
                                 detailText: "The mix starts when the first track lands")
            sections.append(CPListSection(items: [row]))
        }
        // Same exposure as the TV (Levi, "ship everything"): a crate can declare more members
        // than the car's on-device catalog currently resolves (mid-load / a still-syncing
        // source) — say so instead of quietly starting a smaller mix. Independent of the
        // download row above so the "nothing left to download, catalog just never had them"
        // case still surfaces.
        if let shortfall = model.mixCatalogShortfall() {
            sections.append(catalogShortfallSection(shortfall))
        }
        return sections
    }

    /// The partial-catalog row shared by the setup and live Mix sections — non-interactive
    /// (informational, mirrors the TV's non-alarming banner).
    private func catalogShortfallSection(_ shortfall: (declared: Int, total: Int)) -> CPListSection {
        let row = CPListItem(text: "Only \(shortfall.total) of \(shortfall.declared) songs available",
                             detailText: "Rest not in this device’s catalog yet — re-checks as it loads")
        return CPListSection(items: [row])
    }

    /// The car's share-to-join surface (owner: "similar to Apple's SharePlay in CarPlay"):
    /// a Jukebox row → the account's live sessions → a template showing the picked session's
    /// QR at CarPlay's largest image-row size + the guest URL as text (a passenger scans the
    /// head unit, or types the short link). The car never hosts or decides — display only.
    private func jukeboxSection(_ model: CarPlayModel) -> CPListSection {
        let row = CPListItem(text: "Jukebox", detailText: "Show a session's join code")
        row.accessoryType = .disclosureIndicator
        row.handler = { [weak self] _, completion in
            self?.pushJukeboxSessions(model); completion()
        }
        return CPListSection(items: [row], header: "Party", sectionIndexTitle: nil)
    }

    private func pushJukeboxSessions(_ model: CarPlayModel) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let sessions = await model.jukeboxSessions()
            let items: [CPListItem]
            if let sessions, !sessions.isEmpty {
                items = sessions.map { s in
                    let item = CPListItem(text: s.name, detailText: s.timeless == true ? "Timeless" : "Live")
                    item.accessoryType = .disclosureIndicator
                    item.handler = { [weak self] _, completion in
                        self?.pushJukeboxQR(s); completion()
                    }
                    return item
                }
            } else {
                items = [CPListItem(text: sessions == nil ? "Couldn't reach the jukebox server"
                                                          : "No live sessions",
                                    detailText: "Host one from iPhone or the TV")]
            }
            let template = CPListTemplate(title: "Jukebox", sections: [CPListSection(items: items)])
            self.interfaceController.pushTemplate(template, animated: true, completion: nil)
            DiagLog.shared.telemetry("car", "present jukebox sessions rows=\(items.count)")
        }
    }

    private func pushJukeboxQR(_ session: JukeboxClient.SessionRow) {
        var rowItems: [CPListTemplateItem] = []
        if let cg = CarPlayModel.jukeboxQR(for: session.url) {
            let image = UIImage(cgImage: cg)
            let qrRow = CPListImageRowItem(text: session.name, images: [image])
            rowItems.append(qrRow)
        }
        let urlRow = CPListItem(text: session.url.absoluteString, detailText: "Scan or type to join")
        rowItems.append(urlRow)
        let template = CPListTemplate(title: session.name, sections: [CPListSection(items: rowItems)])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
        DiagLog.shared.telemetry("car", "present jukebox QR \(session.jukeboxId)")
    }

    private func mixLiveSections(_ model: CarPlayModel) -> [CPListSection] {
        var rows: [CPListItem] = []
        let np = model.mixNowPlaying()
        let paused = model.autoMixPaused()
        let state = CPListItem(text: np.map { "\($0.title) — \($0.artist)" } ?? "Auto DJ",
                               detailText: paused ? "Paused" : (model.mixBuffering() ? "Buffering…" : "Playing"))
        state.handler = { [weak self] _, completion in self?.showNowPlaying(); completion() }
        rows.append(state)
        // A restored/parked session claims this tab the instant it materializes (autoMixing
        // flips true before anything is loaded — MixEngine.restoreAutoSuspended), which had NO
        // labeled way back to the Deck A/B picker: "Stop Mix" does it mechanically (stopping
        // flips autoMixRunning() false and the setup card re-renders), but nobody reads a stop
        // button as "pick a different collection" (Levi, 2026-09-03: "wouldn't let me select
        // any collection for deck A" — he was looking at THIS card, not a broken picker).
        let newMix = CPListItem(text: "🔀 New Mix", detailText: "Pick a different collection")
        newMix.handler = { [weak self] _, completion in
            DiagLog.shared.telemetry("car", "mix new-mix tapped (was \(paused ? "paused" : "playing"))")
            model.stopMix(); self?.refreshMixTab(); completion()
        }
        rows.append(newMix)
        let pause = CPListItem(text: paused ? "▶ Resume Mix" : "⏸ Pause Mix", detailText: nil)
        pause.handler = { [weak self] _, completion in
            // Decide at TAP time, not render time: even a momentarily-stale row must act on the
            // engine's real state (the render-time branch made a stale row a dead control).
            model.autoMixPaused() ? model.resumeMix() : model.pauseMix()
            self?.refreshMixTab(); completion()
        }
        rows.append(pause)
        let fast = CPListItem(text: "⏭ Skip — quick", detailText: "5 second sweep")
        fast.handler = { [weak self] _, completion in
            model.skipMixFast(); self?.refreshMixTab(); completion()
        }
        rows.append(fast)
        let slow = CPListItem(text: "⏭ Skip — long blend",
                              detailText: "\(Int(model.slowSkipSeconds())) second crossfade")
        slow.handler = { [weak self] _, completion in
            model.skipMixSlow(); self?.refreshMixTab(); completion()
        }
        rows.append(slow)
        let stop = CPListItem(text: "⏹ Stop Mix", detailText: nil)
        stop.handler = { [weak self] _, completion in
            model.stopMix(); self?.refreshMixTab(); completion()
        }
        var sections = [CPListSection(items: rows,
                                      header: model.autoMixLabel().map { "Auto DJ — \($0)" } ?? "Auto DJ",
                                      sectionIndexTitle: nil)]
        // Persists for the life of this run (start-time snapshot, not hot-updated) — the same
        // notice the setup screen showed before Start, still visible while the smaller mix runs.
        if let shortfall = model.mixCatalogShortfall() {
            sections.append(catalogShortfallSection(shortfall))
        }
        sections.append(CPListSection(items: [fxGlideItem(model), audioGlideItem(model), stop],
                                      header: "Transitions", sectionIndexTitle: nil))
        // Owner, verbatim: "add buttons to the now playing to turn on or off stems, enable
        // disable effects, speed up or down tempo, increase or decrease pitch... these extra
        // controls should be at the bottom of the mix screen when the mix is active" — CarPlay
        // parity with tvOS's `TVMixControlsRow` (see that struct for the reference behavior:
        // every control scopes to the LEAD deck, tempo/pitch disable mid-transition). APPENDED
        // LAST, after Auto DJ + Transitions, per "at the bottom".
        sections.append(mixFXSection(model))
        sections.append(mixTempoSection(model))
        sections.append(mixPitchSection(model))
        sections.append(mixStemsSection(model))
        return sections
    }

    /// The 4 stem names + their CarPlay row labels — same set as TV's
    /// `TVMixControlsRow.stemLabels`.
    private static let mixStemLabels: [(name: String, label: String)] = [
        ("vocals", "Vocals"), ("drums", "Drums"), ("bass", "Bass"), ("other", "Other"),
    ]

    /// One toggle row per FX-RACK SLOT of the lead deck — base on/off only, no strength preset and
    /// no effect/variety swapping (CarPlay has no context-menu idiom, and building a rack isn't a
    /// car-safe task; that lives on the Mix deck). Rows follow whatever the rack holds, so a rack
    /// with two filters lists both and each toggles independently.
    private func mixFXSection(_ model: CarPlayModel) -> CPListSection {
        let items = model.mixSlots().enumerated().map { i, slot -> CPListItem in
            let on = slot.enabled
            let item = CPListItem(text: "\(slot.effect.label) · \(slot.variant.label)",
                                  detailText: on ? "On" : "Off")
            item.handler = { [weak self] _, completion in
                model.setMixSlot(i, enabled: !on); self?.refreshMixTab(); completion()
            }
            return item
        }
        return CPListSection(items: items, header: "FX", sectionIndexTitle: nil)
    }

    /// Tempo −/+ rows (0.01 step, same as TV's trio), showing the lead deck's current rate in
    /// both rows' detail text. Disabled mid-transition — same guard TV's row uses — so a manual
    /// nudge can't fight the Auto DJ's own crossfade ramp.
    private func mixTempoSection(_ model: CarPlayModel) -> CPListSection {
        let pct = "\(Int((model.mixRate() * 100).rounded()))%"
        let enabled = !model.mixInTransition()
        let down = CPListItem(text: "Tempo −", detailText: pct)
        down.isEnabled = enabled
        down.handler = { [weak self] _, completion in
            model.setMixRate(model.mixRate() - 0.01); self?.refreshMixTab(); completion()
        }
        let up = CPListItem(text: "Tempo ＋", detailText: pct)
        up.isEnabled = enabled
        up.handler = { [weak self] _, completion in
            model.setMixRate(model.mixRate() + 0.01); self?.refreshMixTab(); completion()
        }
        return CPListSection(items: [down, up], header: "Tempo", sectionIndexTitle: nil)
    }

    /// Pitch −/+ rows (1-semitone step, same as TV's trio). Disabled mid-transition, same guard
    /// as tempo.
    private func mixPitchSection(_ model: CarPlayModel) -> CPListSection {
        let semis = "\(Int(model.mixPitch().rounded()))"
        let enabled = !model.mixInTransition()
        let down = CPListItem(text: "Pitch −", detailText: semis)
        down.isEnabled = enabled
        down.handler = { [weak self] _, completion in
            model.setMixPitch(model.mixPitch() - 1); self?.refreshMixTab(); completion()
        }
        let up = CPListItem(text: "Pitch ＋", detailText: semis)
        up.isEnabled = enabled
        up.handler = { [weak self] _, completion in
            model.setMixPitch(model.mixPitch() + 1); self?.refreshMixTab(); completion()
        }
        return CPListSection(items: [down, up], header: "Pitch", sectionIndexTitle: nil)
    }

    /// A stems-MODE toggle + 4 per-stem mute toggles — CarPlay parity with TV's stems row.
    /// Tapping a mute while stems mode is off turns stems mode on first (model-level behavior,
    /// matching TV's exact one-tap semantics — see `CarPlayModel.toggleStemMute`).
    private func mixStemsSection(_ model: CarPlayModel) -> CPListSection {
        let stemsOn = model.stemModeOn()
        let mode = CPListItem(text: "Stems", detailText: model.stemsLoading() ? "Loading…" : (stemsOn ? "On" : "Off"))
        mode.handler = { [weak self] _, completion in
            model.setStemMode(!stemsOn); self?.refreshMixTab(); completion()
        }
        let mutes = Self.mixStemLabels.map { name, label -> CPListItem in
            let muted = model.isStemMuted(name)
            let item = CPListItem(text: label, detailText: muted ? "Muted" : "Unmuted")
            item.handler = { [weak self] _, completion in
                model.toggleStemMute(name); self?.refreshMixTab(); completion()
            }
            return item
        }
        return CPListSection(items: [mode] + mutes, header: "Stems", sectionIndexTitle: nil)
    }

    /// FX Glide row — tap toggles; takes effect on the NEXT transition (engine contract).
    private func fxGlideItem(_ model: CarPlayModel) -> CPListItem {
        let on = model.fxGlideOn()
        let item = CPListItem(text: "FX Glide", detailText: on ? "On" : "Off")
        item.handler = { [weak self] _, completion in
            model.setFXGlide(!on); self?.refreshMixTab(); completion()
        }
        return item
    }

    /// Audio Glide row (bpm + pitch harmonic glide; off = plain equal-power crossfade).
    private func audioGlideItem(_ model: CarPlayModel) -> CPListItem {
        let on = model.audioGlideOn()
        let item = CPListItem(text: "Audio Glide", detailText: on ? "On" : "Off")
        item.handler = { [weak self] _, completion in
            model.setAudioGlide(!on); self?.refreshMixTab(); completion()
        }
        return item
    }

    private enum MixDeck { case a, b }

    /// The crate picker for one deck: pockets + playlists + set lists (the three mixable
    /// kinds — task #61 added playlists, which previously needed converting to a pocket
    /// first). Deck B also offers "Same as Deck A" (clears the override).
    private func pushCratePicker(deck: MixDeck, model: CarPlayModel) {
        let crates = model.mixCrates()
        // Field diagnosability (Levi, 2026-09-03: "wouldn't let me select any collection for
        // deck A" — the picker itself logged NOTHING, so a genuinely empty list was
        // indistinguishable from a tap that didn't land). Streaming the counts here means the
        // next report proves which case it was in one line.
        DiagLog.shared.telemetry(
            "car", "present deck \(deck == .a ? "A" : "B") picker pockets=\(crates.pockets.count) playlists=\(crates.playlists.count) setlists=\(crates.setlists.count)")
        // `[weak self]`: these closures escape into CPListItem handlers on a template this
        // controller retains — a strong self here is a controller↔template cycle that would
        // leak the whole CarPlay graph past disconnect.
        let pick: (MixSource?) -> Void = { [weak self] source in
            guard let self else { return }
            DiagLog.shared.telemetry(
                "car", "mix deck \(deck == .a ? "A" : "B") = \(source.flatMap { model.crateName($0) } ?? "same as A")")
            switch deck {
            case .a: self.mixDeckA = source
            case .b: self.mixDeckB = source
            }
            self.refreshMixTab()
            self.interfaceController.popTemplate(animated: true, completion: nil)
        }
        var sections: [CPListSection] = []
        if deck == .b {
            let same = CPListItem(text: "Same as Deck A", detailText: nil)
            same.handler = { _, completion in pick(nil); completion() }
            sections.append(CPListSection(items: [same]))
        }
        if !crates.pockets.isEmpty {
            sections.append(CPListSection(items: crates.pockets.map { crate in
                let item = CPListItem(text: crate.title, detailText: nil)
                item.handler = { _, completion in pick(crate.source); completion() }
                return item
            }, header: "Pockets", sectionIndexTitle: nil))
        }
        if !crates.playlists.isEmpty {
            sections.append(CPListSection(items: crates.playlists.map { crate in
                let item = CPListItem(text: crate.title, detailText: nil)
                item.handler = { _, completion in pick(crate.source); completion() }
                return item
            }, header: "Playlists", sectionIndexTitle: nil))
        }
        if !crates.setlists.isEmpty {
            sections.append(CPListSection(items: crates.setlists.map { crate in
                let item = CPListItem(text: crate.title, detailText: nil)
                item.handler = { _, completion in pick(crate.source); completion() }
                return item
            }, header: "Set lists", sectionIndexTitle: nil))
        }
        if sections.isEmpty {
            sections = [CPListSection(items: [
                CPListItem(text: "No pockets, playlists, or set lists yet",
                           detailText: "Build one on iPhone, iPad, or Mac")])]
        }
        let template = CPListTemplate(title: deck == .a ? "Deck A" : "Deck B", sections: sections)
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    /// The one-row "Continue" section, or nil when there is nothing held to resume.
    private func resumeSection(_ model: CarPlayModel)
        -> (header: String, row: CarPlayModel.Row, action: () -> Void)? {
        model.resumableSession().map { row in
            (header: "Continue", row: row, action: { [weak self] in
                model.resumeHeldSession()
                self?.refreshResumeRow()          // it just stopped being resumable
                self?.showNowPlaying()
            })
        }
    }

    /// Add or drop the "Continue" row in place. Called after the row is tapped and from the
    /// track-change fan-out, so a set that was resumed from the phone (or skipped past) stops
    /// advertising a track that already finished. Only the one-row section is rebuilt — the
    /// catalog-walked playlist rows are reused, so this is cheap enough for a track-change hook.
    func refreshResumeRow() {
        guard let template = playlistsTemplate, let rows = playlistsRowSection,
              let model else { return }
        var sections: [CPListSection] = []
        if let lead = resumeSection(model) {
            sections.append(CPListSection(items: [listItem(lead.row, showsDisclosure: false) { lead.action() }],
                                          header: lead.header, sectionIndexTitle: nil))
        }
        sections.append(rows)
        template.updateSections(sections)
    }

    /// The shared Now Playing template is reachable via the system Now Playing button once audio is
    /// playing (that's why we set MPNowPlayingInfoCenter.playbackState in the engines). Enable its
    /// "Up Next" button and observe taps so the driver can see + edit the upcoming queue.
    private func configureNowPlaying() {
        let np = CPNowPlayingTemplate.shared
        np.isUpNextButtonEnabled = true
        np.add(nowPlayingObserver)
        refreshNowPlayingButtons()
        armModesObservation()
    }

    /// Build the ♥ button for the shared Now Playing template, filled/outline by the current
    /// track's favorite state. CarPlay buttons are IMMUTABLE — a state change means REPLACING the
    /// whole `nowPlayingButtons` array (see `refreshNowPlayingButtons`), not mutating a button.
    private func heartButton() -> CPNowPlayingImageButton {
        let on = model?.isCurrentFavorite() ?? false
        let image = UIImage(systemName: on ? "heart.fill" : "heart") ?? UIImage()
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.model?.toggleCurrentFavorite()
            self?.refreshNowPlayingButtons()   // rebuild — the tapped button can't mutate in place
        }
    }

    /// Shuffle button for the shared Now Playing template. Toggles live shuffle of the running
    /// queue's upcoming tail (the SAME `SetlistPlayer.toggleShuffle` the deck + widget call), then
    /// rebuilds (CarPlay buttons are immutable). Shown only while a set is running.
    private func shuffleButton() -> CPNowPlayingImageButton {
        // Reflect on/off state at a glance (like the heart + repeat.1): SF Symbols has no
        // `shuffle.fill`, so use the circled/filled variant for ON. Rebuilt on every toggle.
        // Three states: off `shuffle`, on `shuffle.circle.fill`, smart `sparkles`.
        let symbol: String
        switch model?.shuffleMode() ?? .off {
        case .off: symbol = "shuffle"
        case .shuffle: symbol = "shuffle.circle.fill"
        case .smart: symbol = "sparkles"
        }
        let image = UIImage(systemName: symbol) ?? UIImage()
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.model?.cycleShuffle()
            self?.refreshNowPlayingButtons()
        }
    }

    /// Repeat button — cycles off → session → song (`SetlistPlayer.cycleRepeatMode`). The glyph
    /// shows `repeat.1` in repeat-song mode so the driver can tell that state apart at a glance.
    private func repeatButton() -> CPNowPlayingImageButton {
        let one = (model?.repeatMode() ?? .off) == .one
        let image = UIImage(systemName: one ? "repeat.1" : "repeat") ?? UIImage()
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.model?.cycleRepeat()
            self?.refreshNowPlayingButtons()
        }
    }

    /// 👍 / 👎 — the SAME matched SF Symbol pair the app and the widgets use, so the control means
    /// one thing on every surface. They record a verdict into the shared `RecFeedbackStore` and
    /// DO NOT touch the transport: no skip, no pause. A driver mis-tapping a thumbs-down at speed
    /// must not lose the song, and CarPlay already has a ⏭ for the other intent.
    ///
    /// VERIFICATION NOTE: the CarPlay UI itself is not headless-testable in this repo (see the
    /// CarPlay + History work) — the command layer under these two closures is what the unit
    /// tests cover (`CarPlayModelTests`), and the template rendering is unverified.
    private func feedbackButton(_ verdict: RecFeedbackStore.Verdict) -> CPNowPlayingImageButton {
        let on = model?.currentFeedback() == verdict
        let accept = verdict == .accepted
        let name = accept ? (on ? "hand.thumbsup.fill" : "hand.thumbsup")
                          : (on ? "hand.thumbsdown.fill" : "hand.thumbsdown")
        let image = UIImage(systemName: name) ?? UIImage()
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.model?.recordCurrentFeedback(verdict)
            self?.refreshNowPlayingButtons()   // immutable buttons — rebuild to re-glyph
        }
    }

    /// The Modes button (CarPlay has no free slot for four separate switches, so they sit one tap down). Pushes the
    /// "Modes" list. Shown only while a set runs; the glyph is the filled variant when any of the four is on.
    /// Off: `slider.horizontal.3`. On: `line.3.horizontal.decrease.circle.fill`. No `slider.horizontal.3` filled or
    /// circled variant exists in the SF Symbols set, so the on glyph is a different symbol; not yet seen on a head unit.
    private func modesButton() -> CPNowPlayingImageButton {
        let on = model?.anyModeOn() ?? false
        let image = UIImage(systemName: on ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3") ?? UIImage()
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            self?.showModes()
        }
    }

    /// Rebuild the Now Playing template's buttons — called on a track change, a favorite change, AND
    /// a repeat/shuffle/mode change (all fan out through the shared observer → `CarPlayController.current`),
    /// because the glyphs depend on that state and the button objects are immutable. CarPlay allows five
    /// (`CarPlayModel.nowPlayingButtonLimit`); which five, and in what order, is `CarPlayModel.nowPlayingControls`.
    func refreshNowPlayingButtons() {
        // The order (and which controls exist) is decided by the pure `CarPlayModel.nowPlayingControls`: shuffle,
        // repeat, ♥, Modes while a set runs; a recommendation queue swaps repeat for the 👍 👎 pair, all-or-nothing.
        let controls = CarPlayModel.nowPlayingControls(setRunning: model?.isSetRunning() == true,
                                                       recQueue: model?.isRecQueue() == true)
        var buttons: [CPNowPlayingButton] = controls.map { control -> CPNowPlayingButton in
            switch control {
            case .shuffle: return shuffleButton()
            case .repeatMode: return repeatButton()
            case .heart: return heartButton()
            case .modes: return modesButton()
            case .thumbsUp: return feedbackButton(.accepted)
            case .thumbsDown: return feedbackButton(.rejected)
            }
        }
        buttons = Array(buttons.prefix(CarPlayModel.nowPlayingButtonLimit))
        CPNowPlayingTemplate.shared.updateNowPlayingButtons(buttons)
        // Same fan-out point covers the resume row: a set resumed/skipped from the phone stops
        // being "held", so the Continue row must stop offering it.
        refreshResumeRow()
        // …and the Mix tab: a mix started/paused/stopped from the phone or the lock screen
        // re-renders the car's remote too (templates aren't observed — this IS the observer).
        refreshMixTab()
    }

    // MARK: - List templates

    /// Build a browsable list template from rows; `onSelect` handles a row tap (drill-in).
    /// Tabs always use an SF Symbol `tabImage` (+ `tabTitle`) — NOT `tabSystemItem`, whose fixed
    /// system icon/label would override them (e.g. a `.more` item renders a misleading "•••").
    private func listTemplate(title: String, tabImageName: String, rows: [CarPlayModel.Row],
                              onSelect: @escaping (CarPlayModel.Row) -> Void) -> CPListTemplate {
        let items = rows.map { row -> CPListItem in listItem(row, showsDisclosure: true) { onSelect(row) } }
        let template = CPListTemplate(title: title, sections: [CPListSection(items: items)])
        template.tabImage = UIImage(systemName: tabImageName)
        template.tabTitle = title
        return template
    }

    // MARK: - For You

    /// The **For You** tab: one row per tile, in the phone's order — New, In Da Zone, then the
    /// collections with something worth adding. Built once on connect, off the FROZEN feed, so this
    /// costs a pass over a few thousand cached ids and never a catalog sweep.
    ///
    /// A cold cache (a device that has never opened History) gets a sentence saying where the
    /// recommendations come from, not a blank list — the car must never be the surface that
    /// computes a ranking, so it has to be able to say why there isn't one yet.
    private func forYouTemplate(_ model: CarPlayModel) -> CPListTemplate {
        let rows = model.forYouTiles()
        let items = rows.map { row -> CPListItem in
            listItem(row, showsDisclosure: true) { [weak self] in self?.pushForYou(row, model) }
        }
        let section = CPListSection(items: items.isEmpty
            ? [CPListItem(text: "Nothing yet", detailText: CarPlayModel.coldFeedNote)] : items)
        // Pocket Wheel (§2.6): "▶ Pocket for now" on top, then "Pockets right now".
        var sections = [section]
        if let now = model.pocketForNowRow() {
            let play = listItem(now, showsDisclosure: false) { [weak self] in
                Task { [weak self] in
                    if await model.playPocketForNow() { self?.showNowPlaying() } else { self?.toast(CarPlayController.couldNotPlay) }
                }
            }
            var pocketItems = [play]
            let moments = model.pocketsRightNow()
            if !moments.isEmpty {
                let more = CPListItem(text: "Pockets right now", detailText: "\(moments.count) around this hour")
                more.accessoryType = .disclosureIndicator
                more.handler = { [weak self] _, completion in
                    self?.pushPocketsRightNow(model); completion()
                }
                pocketItems.append(more)
            }
            sections.insert(CPListSection(items: pocketItems, header: "Pocket", sectionIndexTitle: nil), at: 0)
        }
        let template = CPListTemplate(title: "For You", sections: sections)
        template.tabImage = UIImage(systemName: "sparkles")
        template.tabTitle = "For You"
        return template
    }

    /// "Pockets right now": the top moments around this hour, each playable.
    private func pushPocketsRightNow(_ model: CarPlayModel) {
        let items = model.pocketsRightNow().map { row in
            listItem(row, showsDisclosure: false) { [weak self] in
                Task { [weak self] in
                    if await model.playPocketMoment(rowId: row.id) { self?.showNowPlaying() }
                    else { self?.toast(CarPlayController.couldNotPlay) }
                }
            }
        }
        let template = CPListTemplate(title: "Pockets right now", sections: [CPListSection(items: items)])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    /// Drill into one tile (depth 2 = tab root → this list, within CarPlay's audio-app template
    /// stack limit). Its rows are songs for In Da Zone / a collection, and RELEASES for New — both
    /// playable, which is the requirement; the action sheet is what differs.
    private func pushForYou(_ tile: CarPlayModel.Row, _ model: CarPlayModel) {
        let releases = model.isReleaseTile(tile.id)
        pushRows(title: tile.title, rows: model.forYouRows(tileId: tile.id),
                 header: releases ? "Releases" : "Songs",
                 emptyText: releases ? (model.newReleaseFilterNote() ?? "No new releases to play")
                                    : "Nothing to suggest right now",
                 playAll: { await model.playForYouTile(tile.id) },
                 shuffleAll: { await model.playForYouTile(tile.id, shuffle: true) },
                 smartAll: releases ? nil : { await model.playForYouTile(tile.id, shuffle: .smart) },
                 onSelect: { [weak self] row in self?.presentForYouActions(row, inTile: tile, model) })
    }

    /// A For You row tap → Play now (from here), Add to… (catalog songs only), Cancel.
    ///
    /// A RELEASE row carries no song id — it is a record the owner does not own — so "Add to pocket
    /// / playlist" is genuinely impossible for it and is omitted rather than offered and failed.
    private func presentForYouActions(_ row: CarPlayModel.Row, inTile tile: CarPlayModel.Row,
                                      _ model: CarPlayModel) {
        var actions: [CPAlertAction] = [
            CPAlertAction(title: "Play now", style: .default) { [weak self] _ in
                self?.interfaceController.dismissTemplate(animated: true, completion: nil)
                Task { [weak self] in
                    if await model.playForYouRow(row.id, inTile: tile.id) { self?.showNowPlaying() }
                    else { self?.toast(CarPlayController.couldNotPlay) }
                }
            }
        ]
        if row.isSong {
            actions.append(CPAlertAction(title: "Add to pocket / playlist", style: .default) { [weak self] _ in
                self?.interfaceController.dismissTemplate(animated: true) { _, _ in
                    self?.pushAddTargets(for: row)
                }
            })
        }
        actions.append(CPAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
        })
        let sheet = CPActionSheetTemplate(title: row.title, message: row.subtitle, actions: actions)
        interfaceController.presentTemplate(sheet, animated: true, completion: nil)
    }

    /// What a tap that produced no audio says. A New expansion needs the network and can legitimately
    /// come back with nothing; saying so is the difference between "Apple Music didn't answer" and a
    /// button the driver thinks is broken.
    static let couldNotPlay = "Couldn’t start that. Try again in a moment."

    // MARK: - Drill-in list

    /// Drill into a collection's songs, with "Play all" + "Shuffle all" rows on top; a song opens
    /// the action sheet.
    private func pushSongs(title: String, collectionId: String, rows: [CarPlayModel.Row],
                           playAll: @escaping () async -> Bool, shuffleAll: @escaping () async -> Bool,
                           smartAll: (() async -> Bool)? = nil) {
        // Telemetry: what the head unit is presenting (list + size); taps ride `listItem`.
        DiagLog.shared.telemetry("car", "present songs '\(title)' rows=\(rows.count)")
        pushRows(title: title, rows: rows, header: "Songs", emptyText: "No songs",
                 playAll: playAll, shuffleAll: shuffleAll, smartAll: smartAll,
                 onSelect: { [weak self] row in self?.presentSongActions(row, collectionId: collectionId) })
    }

    /// The one drill-in list: "▶ Play all" / "🔀 Shuffle all" on top, then the rows. Shared by
    /// collections and For You tiles so the two cannot drift apart in layout, wording or the
    /// push-then-show-Now-Playing sequence; only the header, the empty line and the row action
    /// differ.
    private func pushRows(title: String, rows: [CarPlayModel.Row], header: String, emptyText: String,
                          playAll: @escaping () async -> Bool, shuffleAll: @escaping () async -> Bool,
                          smartAll: (() async -> Bool)? = nil,
                          onSelect: @escaping (CarPlayModel.Row) -> Void) {
        var sections: [CPListSection] = []
        if !rows.isEmpty {
            let playAllItem = CPListItem(text: "▶ Play all", detailText: nil)
            playAllItem.handler = { [weak self] _, completion in
                Task { await self?.runListPlay(playAll); completion() }
            }
            let shuffleItem = CPListItem(text: "🔀 Shuffle all", detailText: nil)
            shuffleItem.handler = { [weak self] _, completion in
                Task { await self?.runListPlay(shuffleAll); completion() }
            }
            var top = [playAllItem, shuffleItem]
            if let smartAll {
                let smartItem = CPListItem(text: "✨ Smart shuffle all", detailText: nil)
                smartItem.handler = { [weak self] _, completion in
                    Task { await self?.runListPlay(smartAll); completion() }
                }
                top.append(smartItem)
            }
            sections.append(CPListSection(items: top))
        }
        let rowItems = rows.map { row -> CPListItem in
            listItem(row, showsDisclosure: false) { onSelect(row) }
        }
        sections.append(CPListSection(items: rowItems.isEmpty
            ? [CPListItem(text: emptyText, detailText: nil)] : rowItems,
            header: header, sectionIndexTitle: nil))
        let template = CPListTemplate(title: title, sections: sections)
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    /// A song tap → an action sheet: Play now, Add to…, Cancel (CarPlay has no row context menu).
    private func presentSongActions(_ row: CarPlayModel.Row, collectionId: String) {
        guard let model else { return }
        let play = CPAlertAction(title: "Play now", style: .default) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
            Task { await self?.runListPlay { await model.playSong(id: row.id, inCollection: collectionId) } }
        }
        let add = CPAlertAction(title: "Add to pocket / playlist", style: .default) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true) { _, _ in
                self?.pushAddTargets(for: row)
            }
        }
        let cancel = CPAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
        }
        let sheet = CPActionSheetTemplate(title: row.title, message: row.subtitle, actions: [play, add, cancel])
        interfaceController.presentTemplate(sheet, animated: true, completion: nil)
    }

    /// Push the list of add-to destinations; selecting one adds the song and pops back.
    private func pushAddTargets(for song: CarPlayModel.Row) {
        guard let model else { return }
        let targets = model.addTargets()
        let items = targets.map { target -> CPListItem in
            let item = CPListItem(text: target.title, detailText: target.subtitle)
            item.handler = { [weak self] _, completion in
                let name = model.addSong(song.id, toTargetId: target.id)
                self?.interfaceController.popTemplate(animated: true, completion: nil)
                if let name { self?.toast("Added to \(name)") }
                completion()
            }
            return item
        }
        let section = CPListSection(items: items.isEmpty
            ? [CPListItem(text: "No pockets or playlists yet", detailText: nil)] : items)
        let template = CPListTemplate(title: "Add “\(song.title)”", sections: [section])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    // MARK: - Helpers

    /// Build a CPListItem for a row, wiring its tap handler and kicking off async artwork.
    private func listItem(_ row: CarPlayModel.Row, showsDisclosure: Bool,
                          onTap: @escaping () -> Void) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.subtitle)
        if showsDisclosure { item.accessoryType = .disclosureIndicator }
        item.handler = { _, completion in
            // Telemetry: every head-unit row tap, by title — the driver's actions half of
            // "stream my CarPlay session"; template pushes below are the presented half.
            DiagLog.shared.telemetry("car", "tap \(row.title)")
            onTap(); completion()
        }
        loadArtwork(albumId: row.artworkAlbumId, into: item)
        return item
    }

    /// Resolve the first working cover-art URL → UIImage and set it on the item. The URL list
    /// resolves asynchronously (the streaming fallback goes through MusicKit for albums with no
    /// bundled cover — most of the library); `CPListItem.setImage` after the template is already
    /// on screen is the supported live-update path, so rows fill in as covers land.
    private func loadArtwork(albumId: String?, into item: CPListItem) {
        guard let albumId else { return }
        if let cached = artCache[albumId] { item.setImage(cached); return }
        guard let model else { return }
        Task { [weak self] in
            let urls = await model.artURLs(albumId: albumId)
            for url in urls {
                if let (data, resp) = try? await URLSession.shared.data(from: url),
                   (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                   let image = UIImage(data: data) {
                    self?.artCache[albumId] = image
                    item.setImage(image)
                    return
                }
            }
        }
    }

    /// Artwork for an Up Next row. It lands only while the list it was built for is still current:
    /// a late load for a row that a later build replaced must not draw into the new list. The picture
    /// still goes into `artCache`, so the new row finds it there.
    private func loadUpNextArtwork(albumId: String?, into item: CPListItem, generation: Int) {
        guard let albumId else { return }
        if let cached = artCache[albumId] { item.setImage(cached); return }
        guard let model else { return }
        Task { [weak self] in
            let urls = await model.artURLs(albumId: albumId)
            for url in urls {
                if let (data, resp) = try? await URLSession.shared.data(from: url),
                   (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                   let image = UIImage(data: data) {
                    guard let self else { return }
                    self.artCache[albumId] = image
                    guard self.upNextGeneration == generation else { return }
                    item.setImage(image)
                    return
                }
            }
        }
    }

    private func showNowPlaying() {
        // Avoid stacking duplicate Now Playing templates.
        if interfaceController.topTemplate is CPNowPlayingTemplate { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }

    // MARK: - Modes (DJ Mode, Mix Mode, Black artists only, Clean versions only)

    /// Push the Modes list (the Now Playing Modes button → here), the same way Up Next is pushed.
    func showModes() {
        guard !modesIsOnStack else { return }      // a double tap pushes one list
        let template = CPListTemplate(title: "Modes", sections: modesSections())
        modesTemplate = template
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    /// One section, four rows. Each row's detail text is On or Off; a tap flips that switch.
    private func modesSections() -> [CPListSection] {
        guard let model else { return [CPListSection(items: [])] }
        let items = model.modeRows().map { row -> CPListItem in
            let li = CPListItem(text: row.title, detailText: row.detail)
            let mode = row.mode
            li.handler = { [weak self] _, completion in
                // The tap is answered at once; the switch changes (Black may wait up to 3 s for its list) and the
                // rows and the Now Playing glyph are then rebuilt from the player's state.
                completion()
                self?.toggleModeFromList(mode)
            }
            return li
        }
        return [CPListSection(items: items)]
    }

    private func toggleModeFromList(_ mode: CarPlayModel.Mode) {
        guard let model else { return }
        Task { @MainActor [weak self] in
            await model.toggleMode(mode)
            self?.refreshModes()
            self?.refreshNowPlayingButtons()
        }
    }

    /// Rebuild the Modes rows in place. Nothing happens unless the Modes list is still on CarPlay's stack.
    private func refreshModes() {
        guard let t = modesTemplate, modesIsOnStack else { return }
        t.updateSections(modesSections())
    }

    private var modesIsOnStack: Bool {
        guard let t = modesTemplate else { return false }
        return interfaceController.templates.contains(where: { $0 === t })
    }

    /// Watches the four switches (and whether a set runs). A change made anywhere (a tap here, the phone, Siri, the
    /// lock screen) rebuilds the Modes rows if they are on screen, and the Now Playing glyph either way. Re-arms
    /// itself after each change; a newer arm makes older callbacks stop.
    private func armModesObservation() {
        guard let model else { return }
        modesArmGeneration += 1
        let arm = modesArmGeneration
        let p = model.services.setlistPlayer
        withObservationTracking {
            _ = p.isRunning
            _ = p.djMode.enabled
            _ = p.mixMode.enabled
            _ = p.blackOnlyChoice
            _ = p.cleanOnlyChoice
            _ = p.listeningFilterStatus
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.modesArmGeneration == arm else { return }
                self.refreshModes()
                self.refreshNowPlayingButtons()
                self.armModesObservation()
            }
        }
    }

    // MARK: - Up Next (queue view + edit)

    /// Push the upcoming-queue list (Now Playing "Up Next" button → here).
    func showUpNext() {
        let template = CPListTemplate(title: "Up Next", sections: upNextSections(why: "open"))
        upNextTemplate = template
        interfaceController.pushTemplate(template, animated: true, completion: nil)
        armUpNextObservation()
    }

    /// A "Now Playing" section (the current track, pinned on top) above the "Up Next" queue —
    /// so PocketDJ's own CarPlay UI shows what's playing NOW, not just what's next (the system
    /// Now Playing card is separate). Omitted when idle. Tapping the current row opens the full
    /// Now Playing template.
    private func upNextSections(why: String) -> [CPListSection] {
        var sections: [CPListSection] = []
        let snapshot = model?.upNextSnapshot()
        upNextGeneration += 1
        let generation = upNextGeneration
        let current = model?.nowPlaying()
        if let current {
            let li = CPListItem(text: current.title, detailText: current.artist)
            li.handler = { [weak self] _, completion in self?.showNowPlaying(); completion() }
            loadUpNextArtwork(albumId: current.albumId, into: li, generation: generation)
            sections.append(CPListSection(items: [li], header: "Now Playing", sectionIndexTitle: nil))
        }
        sections.append(upNextSection(generation: generation))
        noteUpNextRow(why: why, songId: current == nil ? nil : model?.nowPlayingSongId(), title: current?.title)
        upNextBuilt = snapshot
        return sections
    }

    /// Record what the Now Playing row was built with, and trace it (display telemetry, docs/design/display-telemetry.md).
    private func noteUpNextRow(why: String, songId: String?, title: String?) {
        upNextRowSongId = songId
        upNextRowTitle = title
        upNextRowAt = Date()
        DisplayTelemetry.trace("carplay upnext \(why) row=\(songId ?? "none") title=\(DisplayRedact.clean(title ?? "-", limit: 60))")
    }

    /// The Up Next row as the watch compares it. Nil when the Up Next list is not on the stack.
    func upNextDisplayLayer() -> DisplayLayer? {
        guard let t = upNextTemplate, interfaceController.templates.contains(where: { $0 === t }) else { return nil }
        return DisplayLayer(songId: upNextRowSongId, title: upNextRowTitle, coverAlbumId: nil, at: upNextRowAt)
    }

    private func upNextSection(generation: Int) -> CPListSection {
        guard let model else { return CPListSection(items: []) }
        let items = model.upNext().map { item -> CPListItem in
            let li = CPListItem(text: item.title, detailText: item.artist)
            li.handler = { [weak self] _, completion in self?.presentUpNextActions(item); completion() }
            loadUpNextArtwork(albumId: item.albumId, into: li, generation: generation)
            return li
        }
        // Header only when there's a Now Playing section above it to distinguish the two;
        // the single-section (idle-queue-view) case reads fine without one.
        let header = model.nowPlaying() != nil ? "Up Next" : nil
        return CPListSection(items: items.isEmpty
            ? [CPListItem(text: "Nothing up next", detailText: nil)] : items,
            header: header, sectionIndexTitle: nil)
    }

    /// A tap on an Up Next row → Play now / Play next / Jump to here / Remove (CarPlay has no
    /// swipe-to-delete or row context menu).
    private func presentUpNextActions(_ item: CarPlayModel.UpNextItem) {
        guard let model else { return }
        let playNow = upNextStartAction("Play now") { model.playNow(uid: item.uid) }
        let playNext = CPAlertAction(title: "Play next", style: .default) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
            model.playNext(uid: item.uid)
            self?.refreshUpNext()
        }
        let jumpHere = upNextStartAction("Jump to here") { model.jump(uid: item.uid) }
        let remove = CPAlertAction(title: "Remove from queue", style: .destructive) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
            model.removeFromQueue(uid: item.uid)
            self?.refreshUpNext()
        }
        let cancel = CPAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
        }
        let sheet = CPActionSheetTemplate(title: item.title, message: item.artist,
                                          actions: [playNow, playNext, jumpHere, remove, cancel])
        interfaceController.presentTemplate(sheet, animated: true, completion: nil)
    }

    /// "Play now" / "Jump to here": run `start`, then land on the Now Playing card.
    private func upNextStartAction(_ title: String, _ start: @escaping () -> Void) -> CPAlertAction {
        CPAlertAction(title: title, style: .default) { [weak self] _ in
            start()
            self?.refreshUpNext()
            self?.interfaceController.dismissTemplate(animated: true) { _, _ in
                // Same outcome as presentSongActions's Play now. Up Next is only ever pushed FROM
                // the shared CPNowPlayingTemplate (its Up Next button), so that template sits
                // directly beneath us — POP back to it. Pushing `CPNowPlayingTemplate.shared`
                // again would put the one-instance-only template in the hierarchy twice (CarPlay
                // rejects that).
                self?.interfaceController.popTemplate(animated: true, completion: nil)
            }
        }
    }

    /// Rebuild the Up Next list in place after an edit (a tap, or the observed song change).
    /// `updateSections` keeps the same template, so CarPlay never gets a second one pushed.
    private func refreshUpNext(why: String = "refresh") {
        upNextTemplate?.updateSections(upNextSections(why: why))
    }

    /// Whether the Up Next template is still on CarPlay's stack.
    private var upNextIsOnStack: Bool {
        guard let t = upNextTemplate else { return false }
        return interfaceController.templates.contains(where: { $0 === t })
    }

    /// Observe the setlist's position so the list follows the sounding song (the list was otherwise
    /// built once, on open, and kept the old track's row). Re-armed like the Mix observation; a
    /// newer arm makes older loops exit, and no loop re-arms once the list is off the stack.
    private func armUpNextObservation() {
        guard let model else { return }
        upNextArmGeneration += 1
        let arm = upNextArmGeneration
        let p = model.services.setlistPlayer
        withObservationTracking {
            _ = p.isRunning
            _ = p.index
            _ = p.queue          // any queue edit (remove, move, insert) rebuilds the rows, not only a count change
            _ = p.interruptingSingle  // a single starting or ending changes what sounds
            _ = p.nowShowingSongId   // the derived sounding song (the single, else the row)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.upNextArmGeneration == arm else { return }
                self.refreshUpNextIfStale()
                if self.upNextIsOnStack { self.armUpNextObservation() }
            }
        }
    }

    /// Applies the pure rule in `CarPlayUpNextRefresh`: refresh once when the built song differs from the sounding one.
    private func refreshUpNextIfStale() {
        guard let model else { return }
        let stale = CarPlayUpNextRefresh.shouldRefresh(
            onStack: upNextIsOnStack, built: upNextBuilt, current: model.upNextSnapshot())
        if stale { refreshUpNext(why: "observed") }
    }

    /// A drill-in list's play: Now Playing when the list started, else the couldNotPlay notice.
    private func runListPlay(_ play: () async -> Bool) async {
        if await play() { showNowPlaying() } else { toast(CarPlayController.couldNotPlay) }
    }

    private func toast(_ message: String) {
        let ok = CPAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPActionSheetTemplate(title: message, message: nil, actions: [ok])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }
}

/// Observes the shared Now Playing template — routes the "Up Next" button tap to the controller so
/// the driver can see + edit the upcoming queue.
final class CarPlayNowPlayingObserver: NSObject, CPNowPlayingTemplateObserver {
    private weak var controller: CarPlayController?
    init(controller: CarPlayController) { self.controller = controller }
    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        MainActor.assumeIsolated { controller?.showUpNext() }
    }
}

#endif
