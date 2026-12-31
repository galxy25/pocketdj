# Now Playing single

Status: design, no code. Supersedes the detection-only approach on `fix/now-playing-single`
(`692ed891`, `70386c3d`).

## Problem

A "single" is a song played outside the running set: Browse ▶ / ⌘P, collection rows, Discover,
YouTube search, and the Apple Music/rip paths that start a song directly. Today these start behind
`SetlistPlayer`'s back. The caller calls `coordinator.play(...)` (or the provider), and the sequencer
detects the change afterwards in `observeNowPlaying` → `adoptNowPlayingIfJumped`. Every reader keeps
using `queue[index]` as "what sounds", so detection has to patch each reader, and each backend has
its own end and failure hook keyed to the row.

Confirmed holes (review-display, reproduced by reading the code):
- An Apple Music row plus a burned or rip single: `activeBackend` stays `.appleMusic`, the single
  shows the old row, and the set ends in silence.
- A held deck plus a single starts the row over it.
- `startPlayCurrent` never clears the single.
- An Apple Music single never takes over the lock-screen card.
- `positionTick` saves the single's position against the queue row.
- `handleFailed` ignores a failing single.
- `WidgetSync` does not observe the single.
- Apple TV, Siri like/favorite, Jukebox, CLI status and `RemoteCommandExecutor` read `queue[index]`
  (Apple TV, Jukebox, CLI status and the remote state are done on the single branch; Siri is not).

They share one cause: a single starts without the sequencer's knowledge and is found afterwards.

## Design

One entry point on `SetlistPlayer`:

    func playSingle(_ song: IndexSong, atMs: Int?, variant: SongVariant?, ripFirst: Bool) async -> Bool

Every caller that starts a song outside the set uses it. It owns the whole transition, in this order:

1. **Supersede.** Take a single token (`singleToken &+= 1`). Cancel any pending row start
   (`playCurrent` tasks, the stall hop) so a row cannot start over the single.
2. **Leave hold.** `exitHoldIfNeeded()`. A held (restored) deck becomes live only as the single.
3. **Stop the other backends.** `coordinator.stopAll(except:)`, decided by the provider the chain
   will use, not the previous `activeBackend`. Fixes the Apple Music-row-plus-single case.
4. **Retire the row's engine state.** `endMixEngagement()`, row position sampler and end boundary
   cleared (the single's own boundary is set by its provider).
5. **Set the single before playing.** `interruptingSingle = item` and `pendingSingleId = song.id`,
   so the observer sees a play it already knows and does not treat it as a foreign jump.
6. **Play through the chain.** `coordinator.play(song, …)` with the token. On success the single is
   the sounding song, `index` does not move, and the card is taken by the single's provider
   (`handOffCardToAppleMusic` for Apple Music, the rip publisher otherwise). On a failed chain the
   single is cleared and the set continues at the row after the interrupted one, with a log line.
7. **Own its end, failure and position.** Each provider's end and failure callback routes to
   `singleEnded(id:)` / `singleFailed(id:)` when a single is sounding; the row-keyed handlers
   (`handleEnded`, `handleAppleMusicEnded`, `handleYouTubeEnded`, `handleFailed`) return early for
   it. `positionTick` and `onPositionSample` skip the single, so the row's position is not overwritten.

The observer (`observeNowPlaying`) stays as a logged safety net only. A play that reaches it with
no pending single and no `pendingSingleId` logs `single-unregistered backend= id=` once, then runs
the existing adopt path. Nothing else depends on it.

`nowShowing` is the one "what sounds" value. Every surface reads it. `queue[index]` stays for the
row: advance, boundaries, DJ and Mix planning, repeat, the set's own play.

## Callers to change

Start a single through `playSingle`:
- `Views/BrowseView.swift` ▶ / ⌘P (about lines 391–416)
- `Views/CollectionSongRow.swift:826`: `coordinator.play(id:…)`
- `Views/BrowseDiscover.swift` (about line 469)
- `Views/YouTubeSearchView.swift:124`: `coordinator.play(id:…)`
- `Views/RootView.swift:433`: `coordinator.play(id:…)` (auto-play)
- `Studio/Views/StudioCuesView.swift:410,414`: cue preview. Open question for the lead: a preview
  over a running set should either be a single or be refused. This design assumes single.

Stay on the set's own path (not singles):
- `Playback/SetlistPlayer.swift:6299` (the row's own start)
- `Jukebox/JukeboxStore.swift:500` (a request replaces or inserts into the set)
- `Games/Friends/MusicWithFriendsStore.swift:513`, `Intents/IntentServices.swift:381`,
  `Views/ForYouView.swift:485`, `Views/SetlistDetailView.swift:110`, `CarPlay/CarPlayForYou.swift:249`:
  these build a run, not a single.

## Readers of `queue[index]` that move to `nowShowing`

Already moved on `fix/now-playing-single`: DisplayWatch model, `NowPlayingPanel`, `WidgetSync`,
`CarPlayModel.nowPlaying()` and `currentSongId()`, `RecFeedbackControls`, `JukeboxStore` guest state,
`JukeboxView` card, `TVRootView` current, `RemoteCommandExecutor` state.

Still to move:
- `PocketDJApp.swift:184`: the songId match used for the current row (use `nowShowing`).
- `PocketDJApp.swift:1230–1231`: the sounding song's ids inserted into a marker set (use `nowShowing`).
- `CarPlay/CarPlayModel.swift:55`: the item read (use `nowShowing`).
- `Intents/IntentServices.swift:568`: Siri like/favorite on "the current song" (use `nowShowing`).
- `SetlistPlayer.swift`, about 109 `queue[index]` reads: audit each. "Which row" reads keep the
  index. "What sounds" reads (`positionTick`, `handleFailed`, `handleEnded` guard, `adopt`,
  `startPlayCurrent`) route to the single when one is set.

Keep on `queue[index]` (the row, not the sounding song): `QueueBuilderState.swift:260`,
`PocketRunStore.swift:400`, `PlaybackSessionStore.swift:109`, `RemotePlaybackTarget.swift:91,199`
(index-based API), `NowPlayingPanel.swift:263` (log only).

## Relaunch in the middle of a single

A single is not a row, so it is not restored as one. The session snapshot (`PlaybackSessionStore`)
keeps the row's index and its last row position from before the single started. It also records
`singleId` and `singleBackend`, for diagnostics only. On restore:
- the set returns on the interrupted row, held, at the row's saved position;
- the single is dropped, with a log line `single dropped on relaunch id=…`;
- nothing plays until the listener presses play, as for every held restore.

Reason: the single's source (a stream, an Apple Music session, a YouTube web view) does not resume
reliably across a relaunch, and a silent auto-resume would start audio the listener did not ask for
in this session.

## Tests

Unit tests in `PlaybackSessionTests` with the existing seams (`setActiveBackendForTests`,
`setNowPlayingForTests`, `YouTubePlaybackProvider.setSongForTests`, burned files):
- Burned single over a running set: shows the single, the queue is unchanged, the end continues at
  the row after the interrupted one, next and previous behave, pause and seek act on the single.
- Apple Music single over a burned row, and a stream-rip single: the same set of checks.
- Burned single over an Apple Music row: Apple Music is stopped, the single plays, the card is the
  single's, and the end continues the Apple Music row (`activeBackend` checked at each step).
- Apple Music single's title on the lock-screen card (`NowPlayingCardPublisher` sink, as in
  `CarPlayCursorTests`).
- Held deck plus single: the row does not start over the single (no `startPlayCurrent` call).
- `positionTick` during a single: the row's position is not overwritten.
- `handleFailed` for a single: the single is cleared and the set advances, with a log.
- Relaunch mid-single: restore lands on the row, held, single dropped.
- Failed chain for a single: the set continues, no silent state.
- `single-unregistered` safety net: a foreign play logs once and adopts.
- Existing suites (set, collections, Mix and DJ) unchanged; a queue song plays exactly as now.

## Open questions

- Studio cue preview over a running set: single, or refused?
- Remote next when the interrupted row is last: today refused (`RemoteCommandExecutor` guard).
  The single's own end should still reach the set's end.
- Relaunch: drop the single (proposed) or resume it.

## Phasing

1. `playSingle` and the token; route the Browse, collection, Discover, YouTube and RootView callers;
   keep detection as a logged safety net.
2. Move the readers in the list above.
3. Session snapshot fields and the relaunch rule.
4. Tests, then the device check on Levi's phone.
