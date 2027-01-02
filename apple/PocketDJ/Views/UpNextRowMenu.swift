import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The one menu for a row of the RUNNING queue's Up Next. The docked panel, the full-screen
/// flank and the Apple TV card all show it, on a click/tap and on a long press / right click.
struct UpNextRowMenu: View {
    @Environment(SetlistPlayer.self) private var sequencer

    let item: SetlistPlayer.Item
    /// nil where there is no Song Detail sheet (Apple TV).
    var openDetail: ((SetlistPlayer.Item) -> Void)?

    var body: some View {
        Button { sequencer.playUpcomingNow(uid: item.uid) } label: {
            Label("Play Now", systemImage: "play.fill")
        }
        .accessibilityIdentifier("np-row-play-now")
        Button { sequencer.moveUpcomingNext(uid: item.uid) } label: {
            Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        .accessibilityIdentifier("np-row-play-next")
        Button { sequencer.jumpToUpcoming(uid: item.uid) } label: {
            Label("Jump to Here", systemImage: "forward.end.fill")
        }
        .accessibilityIdentifier("np-row-jump")
        Divider()
        RecommendedActions(sequencer: sequencer, item: item)
        Button { sequencer.moveUpcomingToEnd(uid: item.uid) } label: {
            Label("Move to bottom", systemImage: "arrow.down.to.line")
        }
        if let openDetail {
            Button { openDetail(item) } label: {
                Label("Song details", systemImage: "info.circle")
            }
        }
        AddToPlaylistMenu(item: .song(item.id))
        Divider()
        Button(role: .destructive) {
            if item.smartRec { sequencer.rejectSmartRec(uid: item.uid) }
            else { sequencer.removeUpcoming(uids: [item.uid]) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .accessibilityIdentifier("np-row-delete")
    }
}

/// The clickable part of an Up Next row: a click or tap opens `UpNextRowMenu`.
struct UpNextRowButton<Content: View>: View {
    let item: SetlistPlayer.Item
    var openDetail: ((SetlistPlayer.Item) -> Void)?
    /// Reorder edit mode: the row is only dragged, a tap opens nothing.
    var editing = false
    @ViewBuilder var content: () -> Content

    #if os(macOS)
    // A SwiftUI `Menu` opens on mouse DOWN, which would swallow drag-to-reorder and drags between
    // the lists. A plain Button fires on mouse up and pops the same menu body as an NSMenu, which
    // does not inherit the environment, so what the body reads is passed in.
    @Environment(SetlistPlayer.self) private var sequencer
    @Environment(AppModel.self) private var app
    @Environment(CollectionsStore.self) private var collections
    @Environment(RecommendationService.self) private var recEngine: RecommendationService?
    @Environment(AddToPlaylistPresenter.self) private var presenter: AddToPlaylistPresenter?
    #endif

    var body: some View {
        if editing {
            content()
        } else {
            #if os(macOS)
            Button(action: popUpMenu) { content() }
                .buttonStyle(.plain)
            #else
            Menu {
                UpNextRowMenu(item: item, openDetail: openDetail)
            } label: {
                content()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .menuOrder(.fixed)
            #endif
        }
    }

    #if os(macOS)
    private func popUpMenu() {
        let menu = NSHostingMenu(rootView: UpNextRowMenu(item: item, openDetail: openDetail)
            .environment(sequencer)
            .environment(app)
            .environment(collections)
            .environment(recEngine)
            .environment(presenter))
        // With no view, the location is in screen coordinates.
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
    #endif
}
