import SwiftUI
import UniformTypeIdentifiers

/// Settings — mirrors the PWA's: data sources, online-search credentials, the
/// import-server config, an Edits export/import, plus a nuclear reset. No refresh /
/// data-migration controls: the App Store ships those with each new version.
struct SettingsView: View {
    @Bindable var settings: SettingsStore
    @Environment(AppModel.self) private var app
    @Environment(EditsStore.self) private var edits
    @Environment(CollectionsStore.self) private var collections
    @Environment(GoogleAuth.self) private var googleAuth
    @Environment(YouTubeSongsStore.self) private var youtubeSongs
    @State private var youtubeImportStatus: String?
    @State private var youtubeBusy = false
    @Environment(FavoritesStore.self) private var favorites
    // The nuclear reset ends the whole mix (ejects both decks), which also clears the durable
    // mix-deck session — a reset device must launch quiet, not rehydrate yesterday's decks.
    @Environment(MixEngine.self) private var mix
    // (The Streaming-accounts section moved into the Apple Music pane — AppleMusicSettingsView.)
    @Environment(ProfileStore.self) private var profile
    @Environment(CloudSyncService.self) private var cloudSync
    // Account-deletion orchestrator (5.1.1(v)) — wired in PocketDJApp with every store it wipes.
    @Environment(AccountDeletionService.self) private var accountDeletion
    /// Optional-degrade (the `writeBack` pattern): always injected by the app; a preview/test
    /// host that renders Settings standalone loses only the Recommendations status rows.
    @Environment(RecommendationService.self) private var recEngine: RecommendationService?
    @Environment(ListeningPocketsService.self) private var pockets: ListeningPocketsService?
    @State private var ripTesting = false
    @State private var ripServerStatus: RipServerVerdict?
    @State private var ripRepairing: String?
    @State private var ripStatus: RipStatus?
    @State private var jukeboxTesting = false
    @State private var jukeboxStatus: RipStatus?
    @State private var confirmingReset = false
    /// "Delete cloud data" (Recommendations) confirmation gate.
    @State private var showRecDeleteConfirm = false
    /// Account deletion (5.1.1(v)): the confirm dialog + the in-progress guard (disables the row
    /// and shows a spinner while the orchestrator runs).
    @State private var confirmingAccountDeletion = false
    @State private var deletingAccount = false
    /// Easter egg: the mushroom-cloud overlay playing after a confirmed reset.
    @State private var nuking = false
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var exportDoc = EditsFile(data: Data())

    // Full backup (.pocketdj.zip)
    @State private var showBackupExporter = false
    @State private var showBackupImporter = false
    @State private var backupDoc = PlaylistZipFile(data: Data())
    @State private var backupSummary: String?

    /// The host the app will actually search (user override → global search-config.json →
    /// baked default), shown live in the Online-search section.
    @State private var effectiveSearchHost = ""

    enum RipStatus { case ok(String), bad(String) }

    var body: some View {
        Form {
            identitySection
            sourcesSection
            collectionsSection
            playbackSection
            #if os(iOS) || os(macOS)
            RemoteControlSettingsSection()
            #endif
            smartShuffleSection
            appleMusicSection
            #if !os(tvOS)
            youtubeSection
            #endif
            searchSection
            ripSection
            jukeboxSection
            forYouSection
            recommendationsSection
            #if os(iOS)
            pocketWheelSection
            #endif
            mixSection
            storageSection
            editsSection
            backupSection
            resetSection
            #if os(macOS)
            cliSection
            #endif
            debugSection
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .scrollContentBackground(.hidden).background(Theme.bg)
        // Easter egg: confirming the nuclear reset detonates a mushroom cloud over
        // the screen (decoration only — it never intercepts touches; ~2.5 s).
        .overlay { if nuking { MushroomCloudView { nuking = false } } }
        .onDisappear { settings.persist() }
        .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .json,
                      defaultFilename: "pocketdj-edits") { _ in }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                try? edits.importData(data)
                app.applyEdits()
            }
        }
        .fileExporter(isPresented: $showBackupExporter, document: backupDoc, contentType: .zip,
                      defaultFilename: "PocketDJ Backup.pocketdj") { _ in }
        .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.zip]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) { importBackup(data) }
        }
        .alert("Backup imported", isPresented: Binding(get: { backupSummary != nil }, set: { if !$0 { backupSummary = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(backupSummary ?? "") }
    }

    // MARK: Storage (one entry — the manager screen)

    /// The single door into the storage manager: usage, the burnt-music + session-recording
    /// folder pickers (moved off this root screen), delete-by-artist/-collection/-all, the
    /// session-recordings delete, and the soft cap. See `StorageView`.
    // (The Sync panel is retired — Apple Music is the only sync provider, so all syncing,
    //  including converted-collections source sync, lives in the Apple Music pane below.)

    /// The single door into the consolidated Apple Music pane (Levi 2026-07-29): account link,
    /// the collections + favorites sync verbs, the opt-in Private-syncing toggle (your own
    /// server), and the write-back — everything Apple-Music-related in one place.
    /// See `AppleMusicSettingsView`.
    private var appleMusicSection: some View {
        Section {
            #if !os(tvOS)
            Toggle(isOn: Binding(get: { settings.useAppleMusic },
                                 set: { settings.useAppleMusic = $0; settings.persist() })) {
                Label("Apple Music", systemImage: "music.note")
            }
            .accessibilityIdentifier("settings-use-apple-music")
            #endif
            if settings.useAppleMusic {
                NavigationLink {
                    AppleMusicSettingsView(settings: settings)
                } label: {
                    Label("Apple Music settings", systemImage: "gearshape")
                }
                .accessibilityIdentifier("settings-apple-music")
            }
        } header: {
            Text("Apple Music")
        } footer: {
            if settings.useAppleMusic {
                Text("Account, collections + favorites syncing (straight from this device, or privately through your own server), and playlist write-back.")
            } else {
                Text("Off: PocketDJ never asks for Apple Music and hides Apple Music sync; songs play from your rips, files and YouTube.")
            }
        }
    }

    /// YouTube as a music source (docs/design/youtube-source.md): search and play YouTube songs, no Apple Music
    /// account needed. Off hides YouTube search and skips YouTube rows.
    #if !os(tvOS)
    /// Google sign-in + library import (phase 6): playlists (YouTube Music's too) and Liked Music become playlists here.
    @ViewBuilder private var youtubeAccountRows: some View {
        if googleAuth.isSignedIn {
            LabeledContent("YouTube account", value: googleAuth.accountLabel ?? "")
            Button {
                runYouTube { s in
                    let r = try await YouTubeLibrary.importAll(auth: googleAuth, songs: youtubeSongs, collections: collections) { name in
                        youtubeImportStatus = "Importing \(name)…"
                    }
                    var line = r.playlists == 0 ? "Nothing to import yet." : "Synced \(r.playlists) playlists (\(r.songs) songs from YouTube"
                    if r.playlists > 0 { line += r.pushed > 0 ? ", \(r.pushed) sent to YouTube)." : ")." }
                    if r.pushLeft > 0 { line += " \(r.pushLeft) more go up on the next sync." }
                    s = line
                }
            } label: { Label("Sync my playlists and Liked Music", systemImage: "arrow.triangle.2.circlepath") }
            .disabled(youtubeBusy)
            .accessibilityIdentifier("settings-youtube-import")
            Button("Sign out of YouTube", role: .destructive) {
                Task { await googleAuth.signOut(); youtubeImportStatus = nil }
            }
        } else {
            Button {
                runYouTube { s in try await googleAuth.signIn(); s = "Signed in. Import your playlists below." }
            } label: { Label("Sign in with Google", systemImage: "person.crop.circle.badge.plus") }
            .disabled(youtubeBusy)
            .accessibilityIdentifier("settings-youtube-signin")
        }
        if let youtubeImportStatus {
            Text(youtubeImportStatus).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func runYouTube(_ work: @escaping @MainActor (inout String) async throws -> Void) {
        youtubeBusy = true
        Task { @MainActor in
            var status = ""
            do { try await work(&status); youtubeImportStatus = status }
            catch GoogleAuth.AuthError.cancelled { youtubeImportStatus = nil }
            catch GoogleAuth.AuthError.signedOut { youtubeImportStatus = "Signed out of YouTube. Sign in again." }
            catch { youtubeImportStatus = "YouTube didn't answer. Try again in a bit." }
            youtubeBusy = false
        }
    }
    #endif

    private var youtubeSection: some View {
        Section {
            Toggle(isOn: Binding(get: { settings.youtubeEnabled },
                                 set: { settings.youtubeEnabled = $0; settings.persist() })) {
                Label("YouTube", systemImage: "play.rectangle")
            }
            .accessibilityIdentifier("settings-youtube")
            if settings.youtubeEnabled {
                Toggle(isOn: Binding(get: { settings.youtubeMusicSubscriber },
                                     set: { settings.youtubeMusicSubscriber = $0; settings.persist() })) {
                    Label("I subscribe to YouTube Music", systemImage: "music.note")
                }
                .accessibilityIdentifier("settings-youtube-music-subscriber")
                #if !os(tvOS)
                youtubeAccountRows
                #endif
            }
        } header: {
            Text("YouTube")
        } footer: {
            Text("Search YouTube and add videos to your collections. YouTube plays in its own player while PocketDJ is open: not in the background, in the car, in Mix or on Apple TV. With YouTube Music, search lists its own tracks first, and ↗ on the player keeps the song going in the YouTube Music app (background and car). Uses YouTube API Services; see YouTube's Terms of Service and Google's Privacy Policy.")
        }
    }

    private var storageSection: some View {
        Section {
            NavigationLink {
                StorageView(settings: settings)
            } label: {
                Label("Storage", systemImage: "internaldrive")
            }
            .accessibilityIdentifier("settings-storage")
        } header: {
            Text("Storage")
        } footer: {
            Text("Downloaded music + session recordings: where they live, what they cost, and the tools to clear them.")
        }
    }

    // MARK: Backup (full .pocketdj.zip — collections + sources + edits)

    private var backupSection: some View {
        Section {
            Button {
                if let data = try? makeBackup() { backupDoc = PlaylistZipFile(data: data); showBackupExporter = true }
            } label: { Label("Export backup…", systemImage: "square.and.arrow.up.on.square") }
                .accessibilityIdentifier("backup-export")
            Button { showBackupImporter = true } label: {
                Label("Import backup…", systemImage: "square.and.arrow.down.on.square")
            }
                .accessibilityIdentifier("backup-import")
        } header: {
            Text("Backup")
        } footer: {
            Text("A full `.pocketdj.zip` — your pockets, playlists, set lists, sources, metadata edits, and favorites (♥ and un-favorites). The remote catalog (songs/albums + cover art) is NOT bundled (it re-seeds from the same index), so this is portable across your devices and interchangeable with the web app’s export. Collections import under fresh ids; favorites merge by song (newest edit wins).")
        }
    }

    /// Build the full-backup bytes from all the stores (collections + sources + edits + favorites).
    private func makeBackup() throws -> Data {
        try BackupZip.export(sources: settings.sources,
                             pockets: collections.pockets,
                             playlists: collections.playlists,
                             setlists: collections.setlists,
                             folders: collections.folders,
                             editsData: try edits.exportData(),
                             favoritesData: favorites.exportData())
    }

    /// Import a full backup: merge collections (fresh ids) + edits, and adopt any new
    /// sources. Catalog (items/art) in the zip is ignored. Surfaces a summary alert.
    private func importBackup(_ data: Data) {
        guard let (payload, skipped) = try? BackupZip.import(data: data) else { return }
        let c = collections.mergeBackupCollections(pockets: payload.pockets,
                                                   playlists: payload.playlists,
                                                   setlists: payload.setlists,
                                                   folders: payload.folders)
        let addedSources = settings.addSources(payload.sources)
        if let ed = payload.editsData { try? edits.importData(ed); app.applyEdits() }
        let favs = payload.favoritesData.map { favorites.importMerging(data: $0) } ?? 0
        if addedSources > 0 { Task { await app.reload() } }

        var parts = ["\(c.pockets) pocket\(c.pockets == 1 ? "" : "s")",
                     "\(c.playlists) playlist\(c.playlists == 1 ? "" : "s")",
                     "\(c.setlists) set list\(c.setlists == 1 ? "" : "s")",
                     "\(addedSources) source\(addedSources == 1 ? "" : "s")",
                     "\(favs) favorite\(favs == 1 ? "" : "s")"]
        if skipped.items > 0 || skipped.art > 0 {
            parts.append("skipped \(skipped.items) catalog item\(skipped.items == 1 ? "" : "s") + \(skipped.art) cover\(skipped.art == 1 ? "" : "s") (resolved remotely)")
        }
        backupSummary = parts.joined(separator: ", ") + "."
    }

    // MARK: Collections (import a pocket / playlist export)

    // MARK: Profile (identity + iCloud session sync)

    private var identitySection: some View {
        Section {
            // Edits flow through the PROFILE (the synced identity); setName persists +
            // mirrors into settings.pocketDJName / collections.performerName, so every
            // existing consumer (studio artist, jukebox DJ line) sees it unchanged.
            TextField("Your PocketDJ name", text: Binding(
                get: { profile.name },
                set: { profile.setName($0) }))
                .pocketField()
                .accessibilityIdentifier("settings-pocketdj-name")
            Toggle("Sync with iCloud", isOn: Binding(
                get: { settings.cloudSyncEnabled },
                set: { on in
                    settings.cloudSyncEnabled = on
                    settings.persist()
                    if on { Task { await cloudSync.syncNow() } }
                }))
                .accessibilityIdentifier("profile-cloud-sync-toggle")
            if settings.cloudSyncEnabled {
                // OFF (the shipped default): playlists sync last-writer-wins, as before. ON: playlists from every device are merged.
                Toggle("Merge playlists across devices", isOn: Binding(
                    get: { settings.mergeAcrossDevices },
                    set: { on in
                        settings.mergeAcrossDevices = on
                        settings.persist()
                        if on { Task { await cloudSync.syncNow() } }
                    }))
                    .accessibilityIdentifier("profile-merge-across-devices-toggle")
                Text("New: merges playlists from every device. Turning it on makes a dated backup of your playlists first.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack {
                    Button {
                        Task { await cloudSync.syncNow() }
                    } label: {
                        if cloudSync.syncing {
                            Label("Syncing…", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(cloudSync.syncing)
                    .accessibilityIdentifier("profile-sync-now")
                    Spacer()
                    Text(syncStatusLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("profile-sync-status")
                }
            }
            // Account deletion (App Store Guideline 5.1.1(v)) lives HERE, in the Profile /
            // identity section — the account-management area a reviewer (and the user) looks in —
            // rather than beside the local-only "Reset all app state" nuke: this removes the
            // ACCOUNT (the synced identity AND its private-CloudKit copies), not just this
            // device's caches. It reuses the same mushroom-cloud send-off as the reset.
            #if !os(tvOS)
            PlaylistBackupRows()
            #endif
            deleteAccountRow
        } header: {
            Text("Profile")
        } footer: {
            Text("Your PocketDJ name shows as the artist on your samples, loops, sequences, and instrumentals (leave blank for “Studio”). iCloud sync keeps your profile, collections, history, and playback sessions in step across your devices — last writer wins per document.")
        }
    }

    /// The destructive "Delete Account" control (5.1.1(v)) — mirrors `resetSection`'s pattern
    /// (a `Button(role:.destructive)` gated by a `.confirmationDialog`), but wipes EVERYTHING
    /// including the iCloud copies + identity, and shows an in-progress spinner while it runs.
    @ViewBuilder private var deleteAccountRow: some View {
        Button(role: .destructive) { confirmingAccountDeletion = true } label: {
            if deletingAccount {
                Label { Text("Deleting…") } icon: { ProgressView() }
            } else {
                Label("Delete Account", systemImage: "person.crop.circle.badge.xmark")
            }
        }
        .tint(Theme.danger)
        .disabled(deletingAccount)
        .accessibilityIdentifier("settings-delete-account")
        .confirmationDialog("Delete your account and all data?",
                            isPresented: $confirmingAccountDeletion, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) {
                deletingAccount = true
                Task {
                    await accountDeletion.deleteAccountAndAllData()
                    // Re-seed the catalog with the reset sources, then send it off with the same
                    // nuclear overlay as Reset. Onboarding re-arms itself for the next launch
                    // (SettingsStore.resetEverything → OnboardingStore.markPendingAfterReset).
                    await app.reload()
                    deletingAccount = false
                    nuking = true
                }
            }
            .accessibilityIdentifier("settings-delete-account-confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently erases your profile, library, collections, favorites, listening history, downloads, and studio content from this device, and removes their iCloud copies from your private database on this Apple ID. It can’t be undone. Even if iCloud can’t be reached, everything on this device is still erased.")
        }
    }

    private var syncStatusLine: String {
        if cloudSync.accountAvailable == false { return "iCloud unavailable" }
        if let err = cloudSync.lastError { return err }
        guard let at = cloudSync.lastSyncAt else { return "Not synced yet" }
        let time = at.formatted(date: .omitted, time: .shortened)
        if let summary = cloudSync.lastSummary { return "\(summary) · \(time)" }
        return time
    }

    // MARK: Edits (export / import)

    private var editsSection: some View {
        Section {
            Button {
                if let data = try? edits.exportData() { exportDoc = EditsFile(data: data); showExporter = true }
            } label: { Label("Export edits…", systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("edits-export")
                .disabled(edits.count == 0)
            Button { showImporter = true } label: { Label("Import edits…", systemImage: "square.and.arrow.down") }
                .accessibilityIdentifier("edits-import")
        } header: {
            Text("Edits")
        } footer: {
            Text("\(edits.count) local metadata edit\(edits.count == 1 ? "" : "s"). Export to JSON (schema v\(editsSchemaVersion)) to merge into the PocketDJ catalog; Import merges another export in.")
        }
    }

    // MARK: Sources

    private var sourcesSection: some View {
        Section {
            ForEach($settings.sources) { $source in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("Name", text: $source.name)
                            .pocketField()
                        Toggle("", isOn: $source.enabled).labelsHidden()
                        Button(role: .destructive) {
                            settings.removeSource(source.id)
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("settings-source-remove")
                    }
                    TextField("Index URL", text: $source.urlString)
                        .pocketField()
                        .font(.caption.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }
                .padding(.vertical, 2)
            }
            Button { settings.addSource() } label: { Label("Add source", systemImage: "plus") }
                .accessibilityIdentifier("settings-add-source")
            if settings.useAppleMusic && !settings.hasAppleMusic {
                Button {
                    settings.loadAppleMusic()
                    Task { await app.reload() }
                } label: { Label("Load Apple Music (Local) library", systemImage: "music.note.house") }
                    .accessibilityIdentifier("settings-load-apple-music")
            }
            if !settings.hasMyDigital {
                Button {
                    settings.loadMyDigital()
                    // First fetch must be fresh — see the Reload-catalog note re: the URLCache gotcha.
                    URLCache.shared.removeCachedResponse(for: URLRequest(url: Config.digitalIndexURL))
                    Task { await app.reload() }
                } label: { Label("Load My Digital library", systemImage: "externaldrive.badge.icloud") }
                    .accessibilityIdentifier("settings-load-my-digital")
            }
            Button {
                settings.persist()
                // Evict cached responses for the enabled sources so the reload re-fetches them:
                // CatalogService uses `.returnCacheDataElseLoad` against URLCache.shared, which
                // would otherwise pin a pre-deploy copy (e.g. a freshly-added source whose index
                // briefly 404'd to the SPA HTML) — the load-bearing cache gotcha (see CatalogService
                // + the Apple Music sync path). An explicit "Reload catalog" must mean fresh.
                for url in settings.enabledSourceURLs {
                    URLCache.shared.removeCachedResponse(for: URLRequest(url: url))
                }
                Task { await app.reload() }
            } label: { Label("Reload catalog", systemImage: "arrow.clockwise") }
                .accessibilityIdentifier("settings-reload")
        } header: {
            Text("Data sources")
        } footer: {
            Text("Choose which sources to show across the app. Each is a PocketDJ index URL served from cloud storage.")
        }
    }

    // MARK: Streaming accounts (Apple Music) — moved into AppleMusicSettingsView (Credentials tab)

    // MARK: Online search

    private var searchSection: some View {
        Section {
            TextField("Access key ID", text: $settings.searchAccessKeyID)
                .pocketField()
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                .accessibilityIdentifier("settings-search-akid")
            SecureField("Secret access key", text: $settings.searchSecretKey)
                .pocketField()
                .accessibilityIdentifier("settings-search-secret")
            TextField("Search host (optional — blank = shared default)", text: $settings.searchEndpoint)
                .pocketField()
                .font(.caption.monospaced())
                .accessibilityIdentifier("settings-search-host")
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            if !effectiveSearchHost.isEmpty {
                Text("Currently searching: \(effectiveSearchHost)")
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            HStack {
                Button("Save") { settings.persist() }
                    .accessibilityIdentifier("settings-search-save")
                Spacer()
                Button("Clear", role: .destructive) {
                    settings.searchAccessKeyID = ""; settings.searchSecretKey = ""
                    settings.searchEndpoint = ""; settings.persist()
                }
                if settings.searchConfigured {
                    Label("Configured", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.caption)
                }
            }
        } header: {
            Text("Online search")
        } footer: {
            Text("Enables full-text search across the whole collection. Leave the host blank to follow the shared default (updates automatically); set it to point at your own search host. The key and secret are the AWS credentials for that host — leave them blank to stay fully offline.")
        }
        // Reflect the live effective host as the override field changes.
        .task(id: settings.searchEndpoint) {
            await SearchConfig.shared.setUserHost(settings.searchEndpoint)
            effectiveSearchHost = await SearchConfig.shared.resolved().host
        }
    }

    // MARK: Mix (auto-mix)

    /// Auto-Mix crossfade timing: when to start fading before a track ends, and how long the
    /// fade (volume sweep) lasts. Whole-second steppers — the engine reads these the moment an
    /// auto-mix starts. Persisted on change.
    private var collectionsSection: some View {
        Section {
            HStack {
                Text("Default recently added")
                Spacer()
                TextField("Count", value: $settings.defaultRecentlyAddedCount, format: .number)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .accessibilityIdentifier("settings-default-recently-added")
                    .onChange(of: settings.defaultRecentlyAddedCount) { settings.persist() }
            }
        } header: {
            Text("Collections")
        } footer: {
            Text("How many items the “Recently added” playlist shows — the last N songs you added to your library (Apple Music adds, ＋Add, imports, and custom audio).")
        }
    }

    /// Settings ▸ Playback — keep-playing behaviour.
    private var playbackSection: some View {
        Section {
            Toggle("Resume when speaker reconnects", isOn: $settings.resumeOnSpeakerReconnect)
                .accessibilityIdentifier("settings-resume-on-reconnect")
                .onChange(of: settings.resumeOnSpeakerReconnect) { settings.persist() }
        } header: {
            Text("Playback")
        } footer: {
            Text("If your Bluetooth speaker or CarPlay disconnects while music is playing, PocketDJ pauses (never out of the phone speaker) and picks up the same song where it left off when that speaker comes back within 30 minutes — unless you paused or skipped in the meantime.")
        }
    }

    /// Settings ▸ Playback ▸ Smart Shuffle — the recommendation sprinkle and the spacing it keeps.
    private var smartShuffleSection: some View {
        Section {
            Toggle("Recommend songs", isOn: $settings.smartShuffleRecs)
                .accessibilityIdentifier("settings-smartshuffle-recs")
                .onChange(of: settings.smartShuffleRecs) { settings.persist() }
            Stepper(value: $settings.smartShuffleRecEvery, in: 3...10) {
                Text("One recommendation every \(settings.smartShuffleRecEvery) songs")
            }
            .disabled(!settings.smartShuffleRecs)
            .accessibilityIdentifier("settings-smartshuffle-every")
            .onChange(of: settings.smartShuffleRecEvery) { settings.persist() }
            Stepper(value: $settings.smartShuffleArtistSpacing, in: 1...6) {
                Text("Artist spacing: \(settings.smartShuffleArtistSpacing) songs apart")
            }
            .accessibilityIdentifier("settings-smartshuffle-artist")
            .onChange(of: settings.smartShuffleArtistSpacing) { settings.persist() }
            Stepper(value: $settings.smartShuffleAlbumSpacing, in: 0...4) {
                Text("Album spacing: \(settings.smartShuffleAlbumSpacing) songs apart")
            }
            .accessibilityIdentifier("settings-smartshuffle-album")
            .onChange(of: settings.smartShuffleAlbumSpacing) { settings.persist() }
        } header: {
            Text("Smart Shuffle")
        } footer: {
            Text("Smart Shuffle keeps the same artist and album apart, orders songs so neighbours flow (tempo, key, energy), surfaces songs you haven't heard lately first, and learns from what you skip or finish during a listening session (it resets at a new place, or after 30 idle minutes). Recommendations are marked in Up Next and only use songs you can play.")
        }
    }

    /// Settings ▸ Mixing — the crossfade lengths (shared by the Mix tab's Auto mode and Now
    /// Playing DJ Mode), the DJ Mode toggles and the Mix tab's deck options, in their own pane.
    private var mixSection: some View {
        Section {
            NavigationLink {
                MixingSettingsView(settings: settings)
            } label: {
                Label("Mixing", systemImage: "slider.horizontal.3")
            }
            .accessibilityIdentifier("settings-mixing")
        } header: {
            Text("Mixing")
        } footer: {
            Text("Crossfade, skip and glide lengths for the Mix tab and Now Playing DJ Mode, which parts of a DJ Mode mix are on (tempo, key / pitch, volume, effects, pockets), and the Mix tab's deck options.")
        }
    }

    // MARK: Import server

    private var ripSection: some View {
        Section {
            TextField("Import server URL", text: $settings.ripServerURL)
                .pocketField()
                .font(.caption.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                .accessibilityIdentifier("settings-rip-url")
            MaskedTokenField(title: "Token (optional)", text: $settings.ripToken, identifier: "settings-rip-token")
            // #TOUPDATE: delete this toggle. The target state has no Apple Music capture, so there
            // is no "cloud source" to rip from and nothing for this switch to mean. It is left in
            // place ONLY because removing it today would strand the persisted flag — three things
            // must land first, in this order:
            //   1. rip-server.mjs must fail closed on media the requester doesn't own. Removing
            //      the toggle alone does NOT stop capture: :798 ("Digital songs always capture
            //      from Apple Music") routes every DIGITAL song to capture regardless of this
            //      flag, and :549 captures an analog song on an exact library match.
            //   2. SettingsStore.swift:192 must force `ripFromCloud` false on load, or an already-
            //      persisted `true` keeps asking for capture with no UI left to turn it off.
            //   3. SettingsTests.swift:23/32 asserts that `true` round-trips — update it with (2).
            // The footer below deliberately no longer describes this control.
            Toggle("Rip from cloud source", isOn: $settings.ripFromCloud)
                .accessibilityIdentifier("settings-rip-from-cloud")
                .onChange(of: settings.ripFromCloud) { settings.persist() }
            HStack {
                Button {
                    settings.persist()
                    Task { await testRip() }
                } label: {
                    if ripTesting { ProgressView() } else { Text("Test connection") }
                }
                .disabled(ripTesting)
                .accessibilityIdentifier("settings-rip-test")
                Spacer()
                ripStatusView
            }
            ripHealthDetail
        } header: {
            Text("Import server")
        } footer: {
            // #TOUPDATE: the footer below is written to the TARGET state. Three of its claims are
            // not true of today's code:
            //   (a) "music you already own in your cloud library" / "nothing comes back" —
            //       rip-server.mjs:798 ("Digital songs always capture from Apple Music") still
            //       routes every DIGITAL song to capture unconditionally, and :549 captures an
            //       analog song on an exact library match. The server must fail closed on any
            //       media the requester does not own, and return the miss envelope instead.
            //   (b) "your own copy" / "your storage" — rips/* is public-read under a FLAT
            //       rips/<songId>.mp3 key shared across every user. Needs per-user key prefixes
            //       and the public-read grant removed before any possessive is honest.
            //   (c) any per-requester claim at all — the server does not authenticate: authed()
            //       (rip-server.mjs:1904) returns true whenever no token is configured, and
            //       /health reports auth:false. Needs enforced per-user authorization.
            Text("The server that prepares your own copy of music you already own in your cloud library — nothing else. Ask for a song you don't own and nothing comes back; it is never fetched from anywhere else to fill the gap. Only needed the first time: once a song is prepared it plays from your storage anywhere, with the server off. One job at a time, so a whole collection takes a while.")
        }
    }

    /// The server's own health verdict (`GET /status`) under the connection test: a green/amber/red
    /// summary, every check that isn't fine, and one button per repair the server says would fix it.
    @ViewBuilder private var ripHealthDetail: some View {
        if let st = ripServerStatus {
            VStack(alignment: .leading, spacing: 6) {
                Label(st.summary, systemImage: st.level == "ok" ? "checkmark.seal.fill"
                      : st.level == "warn" ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver.fill")
                    .foregroundStyle(st.level == "ok" ? Color.green : st.level == "warn" ? Color.orange : Theme.danger)
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("settings-rip-health")
                ForEach(st.checks.filter { $0.status != "ok" }) { c in
                    Text("\(c.label)\(c.detail.map { " — \($0)" } ?? "")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(st.repairs, id: \.self) { r in
                    Button {
                        Task { await runRipRepair(r.action) }
                    } label: {
                        if ripRepairing == r.action { ProgressView() } else { Text(r.label) }
                    }
                    .disabled(ripRepairing != nil)
                    .accessibilityIdentifier("settings-rip-repair-\(r.action)")
                }
            }
        }
    }

    @ViewBuilder private var ripStatusView: some View {
        switch ripStatus {
        case .ok(let msg):
            Label(msg, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                .accessibilityIdentifier("settings-rip-status")
        case .bad(let msg):
            Label(msg, systemImage: "xmark.circle.fill").foregroundStyle(Theme.danger).font(.caption)
                .accessibilityIdentifier("settings-rip-status")
        case nil:
            EmptyView()
        }
    }

    // MARK: Jukebox Hero

    private var jukeboxSection: some View {
        Section {
            TextField("Jukebox server URL", text: $settings.jukeboxServerURL)
                .pocketField()
                .font(.caption.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                .accessibilityIdentifier("settings-jukebox-url")
            MaskedTokenField(title: "Token (optional)", text: $settings.jukeboxToken, identifier: "settings-jukebox-token")
            Toggle(isOn: Binding(
                get: { settings.jukeboxTokensRequiredByDefault },
                set: { settings.jukeboxTokensRequiredByDefault = $0; settings.persist() })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Require access token")
                    Text("New sessions require a per-session code by default. You can override this per session.")
                        .font(.caption2).foregroundStyle(Theme.fgDim)
                }
            }
            .accessibilityIdentifier("settings-jukebox-require-token")
            HStack {
                Button {
                    settings.persist()
                    Task { await testJukebox() }
                } label: {
                    if jukeboxTesting { ProgressView() } else { Text("Test connection") }
                }
                .disabled(jukeboxTesting)
                .accessibilityIdentifier("settings-jukebox-test")
                Spacer()
                jukeboxStatusView
            }
        } header: {
            Text("Jukebox Hero")
        } footer: {
            // #TOUPDATE: the footer below is written to the TARGET state. None of the three
            // session bounds it promises exist yet:
            //   (a) "the link carries a token" — the guest page is a public CloudFront object and
            //       jukebox-server.mjs:446 serves guest requests with no guest key at all
            //       ("Public guest request — no host key"). JUKEBOX_TOKEN (:35) gates only the
            //       host/create endpoints and defaults to empty. Needs a per-session guest token,
            //       default ON.
            //   (b) "the listener count is capped" — there is no cap; the server's own header (:9)
            //       advertises "any number of listeners". The only limit is a per-IP request
            //       window on the request form (ipWindowMax = 12, :62). Needs a server-enforced
            //       listener cap.
            //   (c) "the session expires" — ttlMs (24 h) and deleteMs (7 d) are real (:50-51), but
            //       `timeless` is a shipped opt-out that makes expiryOf() return null (:121), and
            //       each streamUrl is a public, non-expiring rips-bucket mp3 that outlives the
            //       session. Needs `timeless` removed and per-session signed, expiring audio URLs.
            Text("The jukebox session broker your guests' phones talk to. Start a jukebox from the Jukebox Hero tab (⌘J); guests scan its QR code to see what's playing and request songs. A session is bounded to your event: the link carries a token, the listener count is capped, and the session expires when the night is over.")
        }
    }

    // MARK: For You (how often the tab re-ranks itself)

    /// HOW OFTEN History ▸ For You REFRESHES. Owner, verbatim: *"have a setting in settings for how
    /// frequently For You Tab refreshes (default to Friday @ 4:20 and support hourly, daily, or
    /// monthly)."*
    ///
    /// It sits NEXT TO Recommendations rather than inside it, on purpose: For You is mostly LOCAL
    /// (In Da Zone and the per-collection suggestions are ranked on device by `ZoneEngine`), so
    /// this schedule applies whether or not the cloud engine is on — and the Recommendations
    /// footer is a PRIVACY statement about what leaves the device, which this must not dilute.
    private var forYouSection: some View {
        Section {
            Picker("Refresh", selection: $settings.forYouRefreshCadence) {
                ForEach(ForYouRefreshCadence.allCases) { c in
                    Text(c.label).tag(c)
                }
            }
            .accessibilityIdentifier("foryou-cadence")
            if settings.forYouRefreshCadence == .weekly {
                Picker("On", selection: $settings.forYouRefreshWeekday) {
                    ForEach(1...7, id: \.self) { day in
                        Text(ForYouRefreshSchedule.weekdayName(day)).tag(day)
                    }
                }
                .accessibilityIdentifier("foryou-weekday")
            }
            if settings.forYouRefreshCadence != .manual {
                DatePicker(settings.forYouRefreshCadence == .hourly ? "At minute" : "At",
                           selection: forYouTimeBinding, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("foryou-time")
                LabeledContent("Next refresh") {
                    Text(forYouNextRefreshLabel)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("foryou-next-refresh")
                }
            }
            recsOffRows
        } header: {
            Text("For You")
        } footer: {
            Text("History ▸ For You shows the last ranking it computed and holds it steady until it refreshes — so a suggestion you were half-deciding on doesn’t move while you look at it. \(forYouCadenceFooter)\n\nThe schedule is checked when you open the tab or come back to the app, so a refresh you were away for happens on your next visit rather than being skipped. “Refresh” in the tab’s ⋯ menu always recomputes immediately, whatever this is set to.\(recsOffFooter)")
        }
        .onChange(of: settings.forYouRefreshCadence) { settings.persist() }
        .onChange(of: settings.forYouRefreshWeekday) { settings.persist() }
        .onChange(of: settings.forYouRefreshMinutes) { settings.persist() }
    }

    /// **THE WAY BACK.** Every collection whose recommendations are switched off, each with the
    /// switch that turns it back on.
    ///
    /// ── WHY THIS SECTION HAS TO EXIST ────────────────────────────────────────────────────────
    /// The control the owner asked for lives in a For You TILE's ⋯ menu, and using it DELETES THAT
    /// TILE — so the off switch is the last thing that menu ever does. The collection's own ⋯ menu
    /// carries the same toggle and survives, but finding it means remembering which crate you
    /// closed, months later. This is the list that makes the action reversible without memory: it
    /// enumerates the whole opt-out set, including collections that are EMPTY (and so could never
    /// have had a tile in the first place — see `CollectionsStore.recommendationsOffCollections`).
    ///
    /// Renders NOTHING when nothing is switched off, which is the default and the common case: an
    /// always-present empty row would be furniture explaining a feature most installs never touch.
    @ViewBuilder private var recsOffRows: some View {
        let off = collections.recommendationsOffCollections()
        if !off.isEmpty {
            ForEach(off, id: \.id) { item in
                // Bound to the REAL flag, not to a constant `false` with an on-only action. A row
                // that lies about its own state is a row XCUITest (and VoiceOver) reads wrong, and
                // the honest binding costs nothing: every row here is off by construction, so the
                // only reachable transition is on — after which the row leaves the list, because
                // its entire reason for existing was being off.
                Toggle(isOn: Binding(
                    get: { collections.recommendationsEnabled(forCollection: item.id) },
                    set: { collections.setRecommendationsEnabled($0, forCollection: item.id) })) {
                    Label {
                        Text(item.name)
                    } icon: {
                        Image(systemName: item.kind == "pocket" ? "square.stack" : "music.note.list")
                    }
                }
                .accessibilityIdentifier("foryou-recs-off-\(item.id)")
            }
        }
    }

    /// The footer sentence that only makes sense when the rows above it are there.
    private var recsOffFooter: String {
        let n = collections.recommendationsOffCollections().count
        guard n > 0 else { return "" }
        return "\n\nRecommendations are off for \(n) collection\(n == 1 ? "" : "s") — "
            + "\(n == 1 ? "it gets" : "they get") no tile in For You and nothing is ranked for "
            + "\(n == 1 ? "it" : "them"). Switch one back on here, or from that collection’s ⋯ menu."
    }

    /// Minutes-past-midnight ⇄ Date bridge for the hour-and-minute picker (the same idiom the
    /// Apple Music auto-sync time picker uses).
    private var forYouTimeBinding: Binding<Date> {
        Binding<Date>(
            get: {
                let cal = Calendar.current
                var comps = cal.dateComponents([.year, .month, .day], from: Date())
                comps.hour = settings.forYouRefreshMinutes / 60
                comps.minute = settings.forYouRefreshMinutes % 60
                return cal.date(from: comps) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                settings.forYouRefreshMinutes =
                    (comps.hour ?? 16) * 60 + (comps.minute ?? 20)
            })
    }

    private var forYouCadenceFooter: String {
        switch settings.forYouRefreshCadence {
        case .manual:  return "Right now it only refreshes when you ask it to."
        case .hourly:  return "Right now it refreshes every hour, at the minute you choose below."
        case .daily:   return "Right now it refreshes once a day."
        case .weekly:  return "Right now it refreshes once a week."
        case .monthly: return "Right now it refreshes on the 1st of each month."
        }
    }

    private var forYouNextRefreshLabel: String {
        guard let next = ForYouRefreshSchedule.nextFire(after: Date(),
                                                        cadence: settings.forYouRefreshCadence,
                                                        minutesOfDay: settings.forYouRefreshMinutes,
                                                        weekday: settings.forYouRefreshWeekday)
        else { return "—" }
        return next.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: Recommendations (cloud PocketDJ recommendation engine — WS-E)

    /// The opt-in cloud recommendation engine: OFF (default) sends nothing anywhere; ON
    /// batch-uploads listening/collection deltas, lights up History ▸ For You, RANKS In Da Zone
    /// (falling back to the on-device ranker whenever it cannot answer — see
    /// `ForYouFeedStore.refresh`), and fills the Suggested-collections rows. "Delete cloud data"
    /// is a separate, explicit destructive action — toggling OFF retains the server state so a
    /// flip stays cheap/reversible.
    #if os(iOS)
    /// Pocket Wheel (History ▸ Pockets ▸ Wheel). iOS only: the only setting today is the motion
    /// opt-in, and only iPhone has the motion coprocessor.
    private var pocketWheelSection: some View {
        Section {
            ListeningMotionSettingsSection(pocketsEnabled: settings.listeningPocketsEnabled)
        } header: {
            Text("Pocket Wheel")
        }
    }
    #endif

    private var recommendationsSection: some View {
        Section {
            Toggle("Use PocketDJ Recommendation Engine", isOn: $settings.recEngineEnabled)
                .accessibilityIdentifier("rec-engine-toggle")
            if settings.recEngineEnabled {
                // Sub-toggle, not a duplicate: the Apple Music play-count baseline is a decade of
                // listening imported wholesale, much older and more complete than the 30-day event
                // stream above it. Settings ▸ Apple Music ▸ Play counts names this switch.
                Toggle("Include lifetime play counts", isOn: $settings.shareLifetimePlayCounts)
                    .accessibilityIdentifier("rec-share-playcounts-toggle")
                    .onChange(of: settings.shareLifetimePlayCounts) { settings.persist() }
                // Listening pockets ride this key but are their OWN opt-in (default OFF): the
                // engine's consent predates skip outcomes + time of day.
                Toggle("Find my listening pockets", isOn: $settings.listeningPocketsEnabled)
                    .accessibilityIdentifier("pockets-toggle")
                    .onChange(of: settings.listeningPocketsEnabled) {
                        settings.persist()
                        pockets?.enabledDidChange()
                    }
                if !settings.listeningPocketsEnabled {
                    Text(ListeningPocketsService.consentText)
                        .font(.caption).foregroundStyle(.secondary)
                }
                // Places & trips (iOS only; renders nothing elsewhere) — needs pockets on.
                ListeningLocationSettingsSection(pocketsEnabled: settings.listeningPocketsEnabled)
                if let err = pockets?.syncError, settings.listeningPocketsEnabled {
                    Text(err).font(.caption).foregroundStyle(Theme.danger)
                }
                LabeledContent("Last sent") {
                    Text(recLastSentLabel)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("rec-last-sent")
                }
                if let err = recEngine?.syncError {
                    Text(err).font(.caption).foregroundStyle(Theme.danger)
                }
                Button("Send now") { Task { await recEngine?.flushNow() } }
                    .accessibilityIdentifier("rec-send-now")
                Button("Delete cloud data", role: .destructive) { showRecDeleteConfirm = true }
                    .accessibilityIdentifier("rec-delete-cloud")
            }
        } header: {
            Text("Recommendations")
        } footer: {
            Text("When on, your listening history, favorites, collection updates, Gem Collector results, and — unless you turn it off above — your lifetime play counts (including the counts imported from Apple Music) are sent to PocketDJ to compute suggestions, and, with pockets on, whether each song was finished or skipped and the local time of day. With places & trips on, anonymous labels such as 'Location A' or 'A → B'. Never coordinates. When off, nothing leaves your device.")
        }
        .onChange(of: settings.recEngineEnabled) {
            settings.persist()
            recEngine?.enabledDidChange()
            pockets?.enabledDidChange()
        }
        .confirmationDialog("Delete your recommendation data from PocketDJ's servers?",
                            isPresented: $showRecDeleteConfirm, titleVisibility: .visible) {
            Button("Delete cloud data", role: .destructive) {
                Task { await recEngine?.deleteCloudData() }
            }
            .accessibilityIdentifier("rec-delete-cloud-confirm")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the uploaded listening history, favorites, collection data, and listening pockets from PocketDJ's servers. Your on-device history is untouched. If the engine stays on, fresh data is uploaded again from now on.")
        }
    }

    private var recLastSentLabel: String {
        guard let at = recEngine?.lastSyncedAtMs else { return "Never" }
        return Date(timeIntervalSince1970: at / 1000)
            .formatted(.relative(presentation: .named))
    }

    @ViewBuilder private var jukeboxStatusView: some View {
        switch jukeboxStatus {
        case .ok(let msg):
            Label(msg, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                .accessibilityIdentifier("settings-jukebox-status")
        case .bad(let msg):
            Label(msg, systemImage: "xmark.circle.fill").foregroundStyle(Theme.danger).font(.caption)
                .accessibilityIdentifier("settings-jukebox-status")
        case nil:
            EmptyView()
        }
    }

    private func testJukebox() async {
        jukeboxTesting = true; jukeboxStatus = nil
        let client = JukeboxClient(baseURL: settings.jukeboxServerURL, token: settings.jukeboxToken)
        do {
            let h = try await client.health()
            var parts = ["Online"]
            if let v = h.version { parts.append("v\(v)") }
            jukeboxStatus = .ok(parts.joined(separator: " · "))
        } catch {
            jukeboxStatus = .bad((error as? URLError)?.code == .timedOut ? "Timed out" : "Unreachable")
        }
        jukeboxTesting = false
    }

    // MARK: Apple Music (Local) sync

    /// "Sync Apple Music library" — kicks a library check on the import server (POST `/am-sync`,
    /// polls the job), then evicts the stale AM index from `URLCache.shared` and reloads the
    /// catalog so newly-deployed tracks appear. Only meaningful once the AM source is loaded,
    /// and it leans on the SAME import server as the import features — so it lives right after
    /// that section and is gated on both `hasAppleMusic` (the source is present) and a server.
    // (The Apple Music library re-index is the private-mode "Get" verb in AppleMusicSettingsView.)

    private func testRip() async {
        ripTesting = true; ripStatus = nil
        let result = await RipServerService.health(urlString: settings.ripServerURL,
                                                   token: settings.ripToken, profileId: profile.id)
        switch result {
        case .success(let h):
            var parts: [String] = []
            if let c = h.catalog { parts.append("\(c.songs ?? 0) songs") }
            if let v = h.version { parts.append("v\(v)") }
            if h.hls == true { parts.append("HLS") }
            if let v = h.version, v < RipServerService.expectedVersion { parts.append("⚠︎ outdated") }
            ripStatus = .ok(parts.isEmpty ? "Online" : parts.joined(separator: " · "))
            await refreshRipHealth()
        case .failure(let e):
            ripStatus = .bad((e as? URLError)?.code == .timedOut ? "Timed out" : "Unreachable")
            ripServerStatus = nil
        }
        ripTesting = false
    }

    /// Ask the server for its own health verdict. An older server (no `/status`) just hides the block.
    private func refreshRipHealth() async {
        let r = await RipServerService.status(urlString: settings.ripServerURL,
                                              token: settings.ripToken, profileId: profile.id)
        if case .success(let st) = r { ripServerStatus = st } else { ripServerStatus = nil }
    }

    private func runRipRepair(_ action: String) async {
        ripRepairing = action
        _ = await RipServerService.repair(action: action, urlString: settings.ripServerURL,
                                          token: settings.ripToken, profileId: profile.id)
        await refreshRipHealth()
        ripRepairing = nil
    }

    // MARK: Reset

    /// Device-local reset only. #TOUPDATE: this is the closest thing the app has to account
    /// deletion, and it deletes nothing server-side — there is no in-app way to remove your
    /// prepared audio or your synced profile from the cloud. Needs a real delete path (per-user
    /// keys to delete, an authenticated request to delete them, and the CloudKit profile/session
    /// records purged) before the copy here can offer it. Until then this message must keep
    /// saying plainly that server-side audio survives.
    private var resetSection: some View {
        Section {
            Button(role: .destructive) { confirmingReset = true } label: {
                Label("Reset all app state", systemImage: "trash")
            }
            .accessibilityIdentifier("settings-reset")
            .confirmationDialog("Reset everything on this device?",
                                isPresented: $confirmingReset, titleVisibility: .visible) {
                Button("Reset everything", role: .destructive) {
                    mix.ejectAll()   // stop any auto-DJ + eject both decks → durable session cleared
                    Task { await accountDeletion.eraseListeningLog() }   // shadow-DJ: the performance log goes too
                    settings.resetEverything()
                    Task { await app.reload() }
                    nuking = true   // the nuclear option gets a nuclear send-off
                }
                .accessibilityIdentifier("settings-reset-confirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                // #TOUPDATE: "your cloud library" is per-user framing that is not true today —
                // prepared audio lives at a FLAT, public-read rips/<songId>.mp3 key shared across
                // every user, so there is no "your" copy to leave behind. Honest once per-user key
                // prefixes and an authenticating server land.
                Text("Removes sources, search & import-server config, and cached covers. Your collections are cleared too. This can’t be undone. Music you’ve already prepared stays in your cloud library — this only resets this device.")
            }
        } footer: {
            Text("App updates (new views + data migrations) ship via the App Store.")
        }
    }

    #if os(macOS)
    /// The embedded `pocketdj` command-line tool: install/uninstall + CLI access (Mac only).
    private var cliSection: some View { CommandLineToolSettingsSection(settings: settings) }
    #endif

    // MARK: Debug (audio capture-session diagnostics — see DebugView)

    /// Last section on purpose: its footer is the app's build identity, so a TestFlight
    /// tester can say exactly which build they're running.
    private var debugSection: some View {
        Section {
            NavigationLink {
                DebugView(settings: settings)
            } label: {
                Label("Debug", systemImage: "stethoscope")
            }
            .accessibilityIdentifier("settings-debug")
        } footer: {
            Text("PocketDJ \(MixDiag.buildIdentity())")
                .accessibilityIdentifier("settings-build-version")
        }
    }
}

#if !os(tvOS)
/// Settings ▸ Profile: this device's dated playlist backups, "Back up now", and "Restore this copy" (see CollectionsBackups).
/// Restore asks to confirm first, then backs up the current playlists (the backup must succeed, or nothing is restored), then
/// brings the copy back through the store's import merge: ids are kept, nothing is removed, and each returning item gets a present
/// record above its removal records, so the next merge keeps it (switch ON) and the next push sends it (switch OFF).
/// File work runs off the main actor; the store is only touched on the main actor.
private struct PlaylistBackupRows: View {
    @Environment(CollectionsStore.self) private var collections
    @State private var account: String?
    @State private var entries: [CollectionsBackups.Entry] = []
    @State private var status: String?
    @State private var busy = false
    @State private var pendingRestore: CollectionsBackups.Entry?

    private var root: URL? { try? CollectionsBackups.defaultRoot() }

    var body: some View {
        Group {
            Button {
                Task { await backUpNow() }
            } label: {
                if busy {
                    Label("Backing up…", systemImage: "externaldrive.badge.plus")
                } else {
                    Label("Back up now", systemImage: "externaldrive.badge.plus")
                }
            }
            .disabled(busy || account == nil)
            .accessibilityIdentifier("profile-backup-now")
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Date(timeIntervalSince1970: entry.createdAt / 1000).formatted(date: .abbreviated, time: .shortened))
                    Text("\(entry.playlists) playlists, \(entry.pockets) pockets, \(entry.setlists ?? 0) setlists · \(entry.reason ?? "earlier version")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Restore this copy") { pendingRestore = entry }
                        .disabled(busy)
                        .accessibilityIdentifier("profile-backup-restore")
                }
            }
            if busy {
                ProgressView()
            }
            if let status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await reload() }
        .alert("Restore this copy?", isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })) {
            Button("Restore") { if let entry = pendingRestore { Task { await restore(entry) } } }
            Button("Cancel", role: .cancel) { pendingRestore = nil }
        } message: {
            Text("Brings back the playlists in this copy. Playlists you made since stay. A playlist still here gets back the songs of this copy that are missing from it. Nothing is removed. A backup of your current playlists is made first.")
        }
    }

    private func reload() async {
        account = await OwnerIdentity.currentHash()
        guard let account, let root else { entries = []; return }
        entries = await Task.detached(priority: .utility) {
            CollectionsBackups(root: root).entries(account: account)
        }.value
    }

    /// Makes a backup of the current local copy. Flushed on the main actor (so the file holds what the person sees), then read
    /// and written in a detached task. Throws when the backup cannot be taken.
    private func backUp(reason: String) async throws -> CollectionsBackups.Entry {
        guard let account else { throw CollectionsBackups.Failure(reason: "sign in to iCloud first") }
        guard let root else { throw CollectionsBackups.Failure(reason: "the backup folder is not available") }
        guard collections.flushDocumentNow() else { throw CollectionsBackups.Failure(reason: "the playlists could not be saved") }
        let url = collections.syncFileURL
        return try await Task.detached(priority: .utility) {
            let local = try Data(contentsOf: url)
            return try CollectionsBackups(root: root).backUpCurrent(local: local, account: account, now: Date(), reason: reason)
        }.value
    }

    private func backUpNow() async {
        busy = true
        defer { busy = false }
        do {
            _ = try await backUp(reason: "manual")
            status = "Backed up your playlists."
        } catch {
            status = "Backup failed: \(error.localizedDescription)"
        }
        await reload()
    }

    /// Confirmed. The backup of the current copy comes first; if it fails, nothing is restored.
    private func restore(_ entry: CollectionsBackups.Entry) async {
        pendingRestore = nil
        guard let root else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await backUp(reason: "before restore")
        } catch {
            status = "Nothing was restored: the current playlists could not be backed up (\(error.localizedDescription))."
            await reload()
            return
        }
        do {
            let contents = try await Task.detached(priority: .utility) {
                try CollectionsBackups(root: root).contents(of: entry)
            }.value
            let doc = try CollectionsCodec.decode(contents.local)
            let counts = collections.mergeBackupCollections(pockets: doc.pockets, playlists: doc.playlists,
                                                            setlists: doc.setlists, folders: doc.folders)
            status = "Restored \(counts.playlists) playlists and \(counts.pockets) pockets."
        } catch {
            status = "Restore failed: \(error.localizedDescription)"
        }
        await reload()
    }
}
#endif
