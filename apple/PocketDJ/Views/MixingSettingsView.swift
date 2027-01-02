import SwiftUI

/// Settings ▸ Mixing — every mixing control in one pane: the crossfade lengths the Mix tab's Auto
/// mode AND Now Playing DJ Mode share, which parts of a DJ Mode mix are on (all on by default —
/// np-dj-mode §6), and the Mix tab's own deck options.
struct MixingSettingsView: View {
    @Bindable var settings: SettingsStore

    var body: some View {
        Form {
            crossfadesSection
            #if !os(tvOS)
            djModeSection
            controlOrderSection
            #endif
            mixTabSection
            #if !os(tvOS)
            scratchSection
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Mixing")
        .scrollContentBackground(.hidden).background(Theme.bg)
        .onDisappear { settings.persist() }
    }

    // MARK: Crossfades (shared: the Mix tab's Auto mode + Now Playing DJ Mode)

    private func secondsStepper(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>,
                                id: String) -> some View {
        Stepper(value: value, in: range, step: 1) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) s")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier(id)
        .onChange(of: value.wrappedValue) { settings.persist() }
    }

    private var crossfadesSection: some View {
        Section {
            secondsStepper("Crossfade lead", $settings.autoMixLeadSeconds, in: 3...60, id: "settings-automix-lead")
            secondsStepper("Crossfade length", $settings.autoMixFadeSeconds, in: 1...12, id: "settings-automix-fade")
            secondsStepper("Skip fade", $settings.skipFadeSeconds, in: 1...60, id: "settings-automix-skip-fade")
            secondsStepper("Mix Glide length", $settings.mixGlideSeconds, in: 1...30, id: "settings-mix-glide-length")
        } header: {
            Text("Crossfades")
        } footer: {
            Text("These lengths drive both the Mix tab's Auto mode and Now Playing DJ Mode. Each crossfade may begin up to the lead before a song ends and sweeps from one song to the next over the crossfade length; Mix Glide is how long the tempo / key / effect glide eases in before the fade and back out after it.\n\nSkip fade is how long the crossfade lasts when you skip — the Mix tab's Skip button, or ⏭ in Now Playing with DJ Mode on. A double-tap (and ⏭ on the lock screen, CarPlay or a widget) is always a fast 5 s sweep.")
        }
    }

    // MARK: Now Playing DJ Mode (np-dj-mode §6) — which parts are on; all on by default

    #if !os(tvOS)
    private func djToggle(_ title: String, _ key: ReferenceWritableKeyPath<SettingsStore, Bool>, id: String) -> some View {
        Toggle(title, isOn: Binding(get: { settings[keyPath: key] },
                                    set: {
                                        settings[keyPath: key] = $0
                                        settings.persist()
                                        settings.onDJSettingsChanged?()
                                    }))
            .accessibilityIdentifier(id)
    }

    private var djModeSection: some View {
        Section {
            djToggle("Transitions (crossfade)", \.djTransitions, id: "settings-dj-transitions")
            djToggle("Effect sweeps", \.djEffectSweeps, id: "settings-dj-effects")
            djToggle("Tempo match", \.djTempoMatch, id: "settings-dj-tempo")
            djToggle("Key / pitch match", \.djKeyMatch, id: "settings-dj-key")
            djToggle("Volume leveling", \.djVolumeLeveling, id: "settings-dj-volume")
            djToggle("Tempo waves", \.djTempoWaves, id: "settings-dj-waves")
            djToggle("Pockets (genre, year, collections)", \.djPockets, id: "settings-dj-pockets")
            djToggle("Locks hold through a mix", \.djLocksThroughMix, id: "settings-dj-locks")
            djToggle("Stem blends", \.djStemBlends, id: "settings-dj-stem-blends")
            djToggle("Bass swap without stems", \.djBassSwap, id: "settings-dj-bass-swap")
            djToggle("Leave songs early", \.djLeaveEarly, id: "settings-dj-leave-early")
            djToggle("Jump into songs", \.djJumpIn, id: "settings-dj-jump-in")
            djToggle("Read the room", \.djReadRoom, id: "settings-dj-read-room")
            djToggle("Download stems for blends on cellular", \.djStemsOnCellular, id: "settings-dj-stems-cellular")
        } header: {
            Text("Now Playing DJ Mode")
        } footer: {
            Text("DJ Mode (the DJ chip beside Mix Mode in Now Playing) mixes each song into the next once both are on this device, using the crossfades above.\n\nTransitions crossfades songs (off: songs end and start as usual, the ordering below still applies). Effect sweeps rides a filter / echo / reverb sweep through each mix. Tempo match glides the tempos together; Key / pitch match nudges the pitch toward a compatible key. Volume leveling evens out loudness between songs (−14 LUFS). Tempo waves orders what's coming up into 10 BPM steps that build up and wind down; Pockets plays runs of 3–4 songs of a similar genre, era and collection. Locks hold through a mix keeps muted stems and locked effects as you set them while two songs blend (off: a muted stem ends the song without a mix). Turn on Stem Lock to keep them off in the next song. Stem blends: when both songs have stems on this device and their tempos are close, the next song's drums and bass take over while the last one's vocal finishes (off: no stem swaps). Bass swap without stems: when a mix can't use stems but both songs have a beat and their tempos are close, they cross on the beat and the bass changes over in the middle (off: a plain crossfade). Leave songs early: once the singing is over, a song may move on up to 45 seconds before its end. Songs you pick, like or touch, and songs you have not heard before, play to the end. Jump into songs: sometimes, at most one mix in four, a song you have heard starts at its second chorus. Needs stem blends. Read the room: use skips, likes and volume to steer the set; it changes what comes next and where songs are left, never the song that is playing. Download stems for blends: with DJ Mode on, the next song's stems and then the playing song's are fetched on Wi-Fi; turn this on to fetch them on cellular too (about 30 MB a song). Nothing extra is fetched in Low Data Mode.")
        }
    }
    #endif

    // MARK: Now Playing's mix controls — their order

    #if !os(tvOS)
    private var controlOrderSection: some View {
        Section {
            ForEach(settings.npMixOrder) { group in
                HStack(spacing: 14) {
                    Label(group.label, systemImage: group.systemImage)
                    Spacer(minLength: 8)
                    moveButton(group, by: -1)
                    moveButton(group, by: 1)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings-np-order-\(group.rawValue)")
            }
            .onMove { from, to in
                settings.npMixOrder.move(fromOffsets: from, toOffset: to)
                settings.persist()
            }
            if settings.npMixOrder != NPMixGroup.standard {
                Button("Use the standard order") {
                    withAnimation { settings.npMixOrder = NPMixGroup.standard }
                    settings.persist()
                }
                .accessibilityIdentifier("settings-np-order-reset")
            }
        } header: {
            Text("Now Playing controls")
        } footer: {
            Text("The order of the controls under Mix in Now Playing, top to bottom. Use the arrows, or drag a row.")
        }
    }

    private func moveButton(_ group: NPMixGroup, by step: Int) -> some View {
        let moved = NPMixGroup.moving(group, by: step, in: settings.npMixOrder)
        return Button {
            withAnimation { settings.npMixOrder = moved }
            settings.persist()
        } label: {
            Image(systemName: step < 0 ? "chevron.up" : "chevron.down")
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(moved == settings.npMixOrder)
        .accessibilityLabel("Move \(group.label) \(step < 0 ? "up" : "down")")
        .accessibilityIdentifier("settings-np-order-\(group.rawValue)-\(step < 0 ? "up" : "down")")
    }
    #endif

    // MARK: The Mix tab's own options

    private var mixTabSection: some View {
        Section {
            Toggle("Volume glide (Auto-DJ)", isOn: $settings.mixVolumeGlide)
                .accessibilityIdentifier("settings-mix-volume-glide")
                .onChange(of: settings.mixVolumeGlide) { settings.persist() }

            Toggle("Auto-hide played tracks", isOn: $settings.mixAutoHidePlayed)
                .accessibilityIdentifier("settings-mix-autohide")
                .onChange(of: settings.mixAutoHidePlayed) { settings.persist() }

            Picker(selection: $settings.cueOutputChannel) {
                ForEach(CueChannel.allCases) { ch in Text(ch.label).tag(ch) }
            } label: {
                Text("Cue output channel")
            }
            .accessibilityIdentifier("settings-mix-cue-channel")
            .onChange(of: settings.cueOutputChannel) { settings.persist() }

            Toggle("Beat pulse", isOn: $settings.beatPulseEnabled)
                .accessibilityIdentifier("settings-mix-beat-pulse")
                .onChange(of: settings.beatPulseEnabled) { settings.persist() }

            // iOS-only "view mode": how the two decks are arranged in the Mix tab. macOS is always
            // side-by-side (there's room), so the picker is hidden there.
            #if os(iOS)
            Picker(selection: $settings.mixDeckLayout) {
                ForEach(MixDeckLayout.allCases) { layout in
                    Label(layout.label, systemImage: layout.systemImage).tag(layout)
                }
            } label: {
                Text("Deck layout")
            }
            .accessibilityIdentifier("settings-mix-deck-layout")
            .onChange(of: settings.mixDeckLayout) { settings.persist() }
            #endif
        } header: {
            Text("Mix tab")
        } footer: {
            Text(mixTabFooter)
        }
    }

    /// The deck-layout paragraph is iOS-only (the picker is too).
    private var mixTabFooter: String {
        var s = "Volume glide (off by default) levels every song the Auto-DJ plays to one loudness (−14 LUFS, at most −12…+6 dB, ramped over 2 s) on each deck's own trim — your Vol faders are never moved — and shows the trim under each deck's Vol. Hand-mixing is never leveled.\n\nA mix session records what you play until you hit Reset. When Auto-hide played tracks is on, the deck loader hides tracks you've already played this session; off, they still show with a ✓.\n\nCue output channel routes a deck's pre-fade-listen (the headphones button on each deck) to one side of the stereo output, leaving the house mix on the other — for a booth where you monitor on a separate feed.\n\nBeat pulse flashes a ring around each deck on every beat (downbeats brighter) so you can feel the groove and eyeball-align the two decks while beat-matching."
        #if os(iOS)
        s += "\n\nDeck layout arranges the two Mix decks in portrait: Side by side (the classic two-up board), Stacked (full-width decks, one above the other), or Single (one deck at a time with ‹ › buttons on either side to flip to the other). Portrait defaults to Stacked so each deck's sliders stay finger-friendly; landscape always shows them side by side."
        #endif
        return s
    }

    #if !os(tvOS)
    // MARK: Scratch FX (docs/design/scratch-fx.md)

    private var scratchSection: some View {
        Section {
            Toggle("Scratch on platter & waveform", isOn: $settings.scratchEnabled)
                .accessibilityIdentifier("settings-scratch-enabled")
                .onChange(of: settings.scratchEnabled) { settings.persist() }
        } header: {
            Text("Scratch")
        } footer: {
            Text("Drag the Now Playing record or a Mix deck's waveform to scratch: right / clockwise plays forward, left / counter-clockwise plays in reverse. Keep your finger down to hold the record; lift to drop back in. Needs a downloaded copy of the song (Mix Mode); Apple Music streams can't be scratched. Off by default.")
        }
    }
    #endif
}
