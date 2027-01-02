import SwiftUI

/// The RESIZABLE Now Playing surface (req 7): a window-level overlay RootView
/// raises when the panel is dragged past its dock edge, sized continuously by
/// the drag (bottom sheet on iPhone portrait; left-anchored width everywhere
/// else). The PLATTER is the centerpiece and stays geometrically CENTERED at
/// every size — equal flanks on the deck cluster's either side (wide shapes) or
/// equal flexible bands above/below it (tall shapes); the queue and played
/// lists reflow into the flanks.
///
/// Deliberately NOT the docked panel re-parented: the panel's `.searchable`
/// placement is sidebar-load-bearing, and this surface needs its own platter-
/// first layout. All meaningful state lives in the shared stores, so the two
/// surfaces never disagree; adding songs here goes through the queue builder
/// (the ＋ top-left — RootView passes the same presentation the docked ＋ uses).
struct NowPlayingExpandedView: View {
    @Environment(AppModel.self) private var app
    @Environment(SetlistPlayer.self) private var sequencer

    /// Present the queue-builder sheet (RootView owns it).
    var openBuilder: () -> Void
    /// How many songs are waiting in the builder's draft. The draft outlives the
    /// sheet (RootView @State), so every entry point has to show it — otherwise a
    /// swipe-dismissed draft is invisible until you reopen by chance.
    var draftCount: Int = 0
    /// Animate back to the docked panel (RootView zeroes the persisted fraction).
    var collapse: () -> Void

    /// Song-detail sheet for the record's context menu (same door as the panel's).
    @State private var detailSong: IndexSong?
    @State private var detailPath = NavigationPath()
    /// Windowed queue flank (RowWindow) — a shuffled 26k-track set must not build
    /// a row per queued track just because the surface expanded.
    @State private var queueShown = RowWindow.page
    @State private var playedShown = RowWindow.page
    /// `.onMove` drag handles need edit mode on iOS (macOS drags directly) — same split
    /// as the docked panel's Up Next.
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        GeometryReader { geo in
            let deck = NowPlayingResize.platterSide(in: geo.size)
            if NowPlayingResize.isWideShape(geo.size) {
                wideLayout(size: geo.size, deck: deck)
            } else {
                tallLayout(size: geo.size, deck: deck)
            }
        }
        // An explicit opaque substrate, not a plain `.background(Color)`. This surface is an
        // `.overlay` over the split view, and on visionOS that composites against the window's
        // glass: a bare Color background let the section BEHIND the panel show through it (the
        // search field and empty-state text were legible through the platter) and taps fell past
        // the panel to the view underneath, so the transport never responded. Filling with a real
        // shape and claiming the hit area fixes both, and is a no-op on the other platforms.
        .background { Rectangle().fill(Theme.bg) }
        .contentShape(Rectangle())
        .overlay(alignment: .topLeading) { builderButton }
        .overlay(alignment: .topTrailing) { collapseButton }
        .sheet(item: $detailSong) { song in
            // Same stack-owning presentation as the docked panel's detail sheet, so
            // artist/album hotlinks push in place instead of landing blank.
            NavigationStack(path: $detailPath) {
                SongDetailView(song: song, path: $detailPath)
                    .pocketDJDestinations(path: $detailPath)
            }
            .overlay(alignment: .topLeading) {
                Button { detailSong = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Theme.fg, Theme.bgOverlay)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .padding(10)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("np-x-detail-close")
            }
            .addToPlaylistHost()
            .preferredColorScheme(.dark)
            .tint(Theme.accent)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("np-expanded-panel")
    }

    // MARK: - Layouts (equal flanks ⇒ the platter is dead-center)

    /// Wide: played list | deck | queue. The deck column takes a fixed width and
    /// each flank takes `flankLength` — 2·flank + deck == panel, so the platter
    /// sits on the horizontal center at any width.
    private func wideLayout(size: CGSize, deck: CGFloat) -> some View {
        let deckColumn = min(size.width, deck + 60)
        let flank = NowPlayingResize.flankLength(panel: size.width, deck: deckColumn)
        return HStack(spacing: 0) {
            playedFlank
                .frame(width: flank)
            deckCluster(recordSize: deck, available: size.height, underCorners: false)
                .frame(width: deckColumn)
                .frame(maxHeight: .infinity)
            queueFlank
                .frame(width: flank)
        }
        .frame(maxHeight: .infinity)
    }

    /// Tall: two EQUALLY-flexible bands sandwich the deck — the VStack hands the
    /// leftover height out evenly, which is what keeps the platter vertically
    /// centered. The deck is laid out FIRST: it takes its natural height, and once the open mix
    /// controls need more than the panel has, it takes all of it and scrolls.
    private func tallLayout(size: CGSize, deck: CGFloat) -> some View {
        VStack(spacing: 0) {
            playedFlank
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            deckCluster(recordSize: deck, available: size.height, underCorners: true)
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            queueFlank
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func deckCluster(recordSize: CGFloat, available: CGFloat, underCorners: Bool) -> some View {
        NowPlayingDeckScroll(available: available, underCorners: underCorners) {
            NowPlayingDeckCluster(recordSize: recordSize, reportAs: .expanded, openDetail: openSongDetail(for:))
                .padding(.vertical, 8)
        }
    }

    private func openSongDetail(for item: SetlistPlayer.Item) {
        detailSong = app.songsById[item.id]
            ?? IndexSong.minimal(id: item.id, name: item.title, artist: item.artist)
    }

    /// A fresh Item for re-queueing a played row — never reuse the row itself: `uid` is
    /// per-instance identity, and a duplicate would confuse every uid-keyed queue op.
    /// Same doctrine as the docked panel's `replay(_:)`.
    private func replay(_ item: SetlistPlayer.Item) -> SetlistPlayer.Item {
        PlayedRowActions.replayCopy(item)
    }

    /// Drop target for a "previously played" row dragged onto Up Next: `dropIndex` is the
    /// ForEach position the drop landed on — the same windowed offset `.onDelete` already
    /// bridges through `upcomingUid(atOffset:)`. A drop past the last row (or an anchor
    /// that shifted out from under a slow drag) lands at the end of the queue instead.
    private func insertFromPlayed(_ uidStrings: [String], atUpcomingOffset offset: Int) {
        let items = uidStrings.compactMap { uidString -> SetlistPlayer.Item? in
            guard let uid = UUID(uuidString: uidString),
                  let source = sequencer.played.first(where: { $0.uid == uid }) else { return nil }
            return replay(source)
        }
        guard !items.isEmpty else { return }
        if let targetUid = sequencer.upcomingUid(atOffset: offset) {
            sequencer.insertInQueue(items, before: targetUid)
        } else {
            sequencer.appendToQueue(items)
        }
    }

    // MARK: - Flanks

    /// "Previously played" (newest first). Each row carries the SAME menu and VoiceOver actions
    /// as the docked panel's ⟲ section (`PlayedRowActions`), and dragging a row across into Up
    /// Next still requeues a FRESH copy right where it lands. Empty state stays blank on purpose (a flank is padding first, content
    /// second).
    private var playedFlank: some View {
        let played = Array(sequencer.played.reversed())
        return List {
            if !played.isEmpty {
                Section {
                    ForEach(Array(played.prefix(playedShown).enumerated()),
                            id: \.element.uid) { offset, item in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.title).font(.caption).foregroundStyle(Theme.fgDim).lineLimit(1)
                            Text(item.artist).font(.caption2).foregroundStyle(Theme.fgDim.opacity(0.7)).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .draggable(item.uid.uuidString)
                        .playedRowActions(item, sequencer: sequencer,
                                          openDetail: { openSongDetail(for: $0) })
                        .listRowBackground(Theme.bg)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("np-x-played-\(offset)")
                    }
                    RowWindowSentinel(total: played.count, shown: $playedShown)
                        .listRowBackground(Theme.bg)
                } header: {
                    Text("Previously played (\(played.count))")
                        .font(.caption2.weight(.semibold)).foregroundStyle(Theme.fgDim)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 30)
    }

    private var isReordering: Bool {
        #if os(iOS)
        return editMode == .active
        #else
        return false
        #endif
    }

    /// The upcoming queue: tap or long-press = the row menu (`UpNextRowMenu`, same as the docked
    /// panel); drag = reorder (macOS drags directly, iOS needs the header's Reorder toggle for
    /// handles, same split as the docked panel's `upNextSection`); swipe = remove.
    /// Also a drop target: a "previously played" row dragged in from the other flank
    /// lands right where it's dropped (past the last row ⇒ the end of the queue).
    private var queueFlank: some View {
        let upcoming = sequencer.upcoming
        return List {
            Section {
                ForEach(Array(upcoming.prefix(queueShown).enumerated()),
                        id: \.element.uid) { offset, item in
                    UpNextRowButton(item: item, openDetail: openSongDetail(for:), editing: isReordering) {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(item.title).font(.caption).foregroundStyle(Theme.fg).lineLimit(1)
                                Text(item.artist).font(.caption2).foregroundStyle(Theme.fgDim).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if item.smartRec { RecommendedBadge() }
                            RetunedBadge(uid: item.uid)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .contextMenu { UpNextRowMenu(item: item, openDetail: openSongDetail(for:)) }
                    .listRowBackground(Theme.bg)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("np-x-queue-\(offset)")
                }
                .onMove { from, to in sequencer.moveUpcoming(fromOffsets: from, toOffset: to) }
                .onDelete { offsets in
                    // Offset→uid via the sequencer's bridge — `upcoming` is a
                    // parent-indexed slice (the docked panel's lesson).
                    sequencer.removeUpcoming(uids: Set(offsets.compactMap {
                        sequencer.upcomingUid(atOffset: $0)
                    }))
                }
                .dropDestination(for: String.self) { uidStrings, dropIndex in
                    insertFromPlayed(uidStrings, atUpcomingOffset: dropIndex)
                }
                RowWindowSentinel(total: upcoming.count, shown: $queueShown)
                    .listRowBackground(Theme.bg)
            } header: {
                HStack {
                    Text("Up next (\(upcoming.count))")
                        .font(.caption2.weight(.semibold)).foregroundStyle(Theme.fgDim)
                    Spacer()
                    #if os(iOS)
                    // .onMove drag handles need edit mode on iOS (macOS drags directly).
                    if !upcoming.isEmpty {
                        Button(editMode == .active ? "Done" : "Reorder") {
                            withAnimation { editMode = editMode == .active ? .inactive : .active }
                        }
                        .font(.caption2).foregroundStyle(Theme.accent).buttonStyle(.plain)
                        .accessibilityIdentifier("np-x-reorder")
                    }
                    #endif
                }
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 30)
    }

    // MARK: - Corner controls (the docked panel's dress, mirrored)

    private var builderButton: some View {
        Button(action: openBuilder) {
            Image(systemName: draftCount == 0 ? "plus" : "text.badge.plus")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(draftCount == 0 ? Theme.fgDim : Theme.accent)
                .padding(8)
                .background(Theme.bgRaised.opacity(0.85), in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6).padding(.leading, 10)
        .help("Build a queue")
        .accessibilityLabel("Build a queue")
        .accessibilityValue(draftCount == 0 ? "Empty" : "\(draftCount) queued")
        .accessibilityIdentifier("np-x-builder-open")
    }

    private var collapseButton: some View {
        Button(action: collapse) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.fgDim)
                .padding(8)
                .background(Theme.bgRaised.opacity(0.85), in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6).padding(.trailing, 10)
        .help("Back to the docked panel")
        .accessibilityLabel("Collapse Now Playing")
        .accessibilityIdentifier("np-x-collapse")
    }
}

// MARK: - Deck scroller

/// Hosts the expanded surface's deck. It is exactly as tall as the deck while that fits (so the
/// platter stays centered), and a scroll view once it doesn't: with the mix controls open on an
/// iPhone the last effects, the stems and everything under them used to hang off the screen.
struct NowPlayingDeckScroll<Content: View>: View {
    /// The panel's height.
    let available: CGFloat
    /// The ＋ / collapse buttons float over this column (the tall layout).
    var underCorners = true
    @ViewBuilder let content: Content

    /// The deck's own height, measured inside the scroll view (so never squeezed by it).
    @State private var natural: CGFloat?

    /// Clears the ＋ / collapse buttons floating over the panel's top corners.
    private static var cornerInset: CGFloat { 44 }

    /// Extra room above the deck when it would otherwise start under the corner buttons. Worked
    /// out from the deck's own height only, so it can't feed back into the measurement.
    private var topInset: CGFloat {
        guard underCorners, let natural else { return 0 }
        return (available - natural) / 2 < Self.cornerInset ? Self.cornerInset : 0
    }

    var body: some View {
        ScrollView(.vertical) {
            content
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { natural = $0 }
        }
        .contentMargins(.top, topInset, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: natural.map { $0 + topInset })
    }
}

// MARK: - Resize grabber

/// The req-7 drag affordance: a slim capsule reading as a handle. RootView
/// attaches the actual `DragGesture` (it owns the window geometry + persisted
/// fractions) and overlays this on the panel's leading drag edge.
///
/// The grab band is SHALLOW across the panel edge. The grabber is an overlay
/// painted above the panel's list, and a hit-testable overlay swallows every tap
/// beneath it: a 44pt-DEEP rect reached past the panel's ~22pt chrome margin and
/// covered the first list row, so the Albums/Songs section headers could not be
/// collapsed at all (their tap point fell inside the handle). `bandDepth` pulls
/// the rect back inside that margin; `bandLength` stays at the original 44 so the
/// grab area is a strict SUBSET of what it was — this can only stop swallowing
/// taps, never start.
struct ResizeGrabber: View {
    enum GrabAxis { case horizontal, vertical }
    let axis: GrabAxis

    /// Across the panel edge — must stay inside the panel's chrome margin.
    private let bandDepth: CGFloat = 20
    /// Along the panel edge.
    private let bandLength: CGFloat = 44

    var body: some View {
        Capsule()
            .fill(Theme.fgDim.opacity(0.55))
            .frame(width: axis == .vertical ? 5 : 44,
                   height: axis == .vertical ? 44 : 5)
            .frame(width: axis == .vertical ? bandDepth : bandLength,
                   height: axis == .vertical ? bandLength : bandDepth)
            .contentShape(Rectangle())
            .accessibilityLabel("Resize Now Playing")
            .accessibilityIdentifier("np-resize-handle")
    }
}
