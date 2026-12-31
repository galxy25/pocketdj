import SwiftUI

/// The one menu and VoiceOver action set for a Previously Played row. The docked panel's ⟲
/// section and the full-screen flank both apply this modifier, so the two cannot drift.
///
/// Menu: Play now, Rewind to here, Play again next, Play again last, Song details, Add to
/// Playlist. VoiceOver: the same actions as named accessibility actions, because the flank's
/// row is a `.combine`d element whose children (and so its menu) VoiceOver can't reach.
struct PlayedRowActions: ViewModifier {
    @Environment(AppModel.self) private var app
    @Environment(AddToPlaylistPresenter.self) private var presenter: AddToPlaylistPresenter?

    let item: SetlistPlayer.Item
    let sequencer: SetlistPlayer
    let openDetail: (SetlistPlayer.Item) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        let base = content
            .contextMenu {
                // "Play now" and "Rewind to here" are DIFFERENT. Play now interrupts: that track
                // starts immediately and the queue carries on where it was. Rewind moves the
                // needle back so that row and everything after it replays in order.
                Button { sequencer.playNow(Self.replayCopy(item)) } label: {
                    Label("Play now", systemImage: "play.fill")
                }
                Button { sequencer.jumpToPlayed(uid: item.uid) } label: {
                    Label("Rewind to here", systemImage: "backward.end.fill")
                }
                Divider()
                Button { sequencer.insertNextInQueue([Self.replayCopy(item)]) } label: {
                    Label("Play again next", systemImage: "arrow.up.to.line")
                }
                Button { sequencer.appendToQueue([Self.replayCopy(item)]) } label: {
                    Label("Play again last", systemImage: "arrow.down.to.line")
                }
                Divider()
                Button { openDetail(item) } label: {
                    Label("Song details", systemImage: "info.circle")
                }
                AddToPlaylistMenu(item: .song(item.id))
            }
            .accessibilityAction(named: "Play now") { sequencer.playNow(Self.replayCopy(item)) }
            .accessibilityAction(named: "Rewind to here") { sequencer.jumpToPlayed(uid: item.uid) }
            .accessibilityAction(named: "Play again next") {
                sequencer.insertNextInQueue([Self.replayCopy(item)])
            }
            .accessibilityAction(named: "Play again last") {
                sequencer.appendToQueue([Self.replayCopy(item)])
            }
            .accessibilityAction(named: "Song details") { openDetail(item) }
        // Same rule as the context menu's Add to Playlist (`AddToPlaylistMenu`): offered only when
        // the song resolves in the catalog, so VoiceOver never offers what the menu would not.
        if Self.accessibilityActionNames(songId: item.id, songsById: app.songsById)
            .contains(Self.addToPlaylistName) {
            base.accessibilityAction(named: Self.addToPlaylistName) {
                presenter?.present(.song(item.id), searchFirst: false)
            }
        } else {
            base
        }
    }

    static let addToPlaylistName = "Add to Playlist"

    /// The VoiceOver action names this row offers, in order. Pure, so a test can check the rule.
    static func accessibilityActionNames(songId: String, songsById: [String: IndexSong]) -> [String] {
        var names = ["Play now", "Rewind to here", "Play again next", "Play again last", "Song details"]
        if AddToPlaylistMenu.offers(songId: songId, songsById: songsById) { names.append(addToPlaylistName) }
        return names
    }

    /// A fresh Item for re-queueing a played row. Never reuse the row itself: `uid` is
    /// per-instance identity, and a duplicate would confuse every uid-keyed queue op.
    static func replayCopy(_ item: SetlistPlayer.Item) -> SetlistPlayer.Item {
        var copy = SetlistPlayer.Item(id: item.id, title: item.title, artist: item.artist,
                                      lengthMs: item.lengthMs, repeatCount: item.repeatCount)
        // A clean-only lock (and the frozen clean edition it carries) survives the replay.
        if item.editionLocked {
            copy.variant = item.variant
            copy.editionCatalogId = item.editionCatalogId
            copy.editionLocked = true
        }
        return copy
    }
}

extension View {
    /// Attach the shared Previously Played menu and VoiceOver actions to a played row.
    func playedRowActions(_ item: SetlistPlayer.Item, sequencer: SetlistPlayer,
                          openDetail: @escaping (SetlistPlayer.Item) -> Void) -> some View {
        modifier(PlayedRowActions(item: item, sequencer: sequencer, openDetail: openDetail))
    }
}
