# Now Playing single

Status: design, no code. Supersedes the detection-only approach on `fix/now-playing-single`
(`692ed891`, `70386c3d`). Line numbers are from `70386c3d`; re-grep before implementing.

## Problem

A "single" is a song started outside the running set (Browse, Discover, YouTube search, collection
rows). Today the play goes through `PlaybackCoordinator.play` and `SetlistPlayer` finds out
afterwards in `observeNowPlaying` → `adoptNowPlayingIfJumped` (`SetlistPlayer.swift:5369`), which
sets `interruptingSingle` (`:5430`, `:5437`). Detection has to be patched into every reader of
`queue[index]`, and each backend reports the change at a different time.

## Design: one entry point, `playSingle`

Every single-play caller calls `SetlistPlayer.playSingle(_ item: Item, startMs:)`. It runs
synchronously, before any load:

1. `exitHoldIfNeeded()`. A restored held deck must not keep its hold over a new song.
2. Bump a `singleToken` and record `interruptingSingle = item`. The single wins `nowShowing` (`:154`).
3. Stop the other backend (the set row on Apple Music, or the single's backend if different).
4. Hand the Now Playing card to the single. `WidgetSync` and the lock-screen card read `nowShowing`.
5. Only then call `coordinator.play(...)` / `playLocalFile(...)`.

The adopt path stays as a fallback for plays that bypass `playSingle` (CLI, intents, Siri), but it is
no longer the normal route.

### Two singles in quick succession

The second `playSingle` wins. Each single's end, failure and backend callbacks carry the
`singleToken` they were started with. A callback whose token is not the current one is ignored, so a
late end or failure from the first single cannot end or fail the second.
Test: start single A, start single B before A's end fires, deliver A's end and A's failure; B keeps
sounding and `interruptingSingle` is B.

### Callers

| File:line | Surface | Path |
|---|---|---|
| `Views/BrowseView.swift:391–392`, `:405`, `:411` | Browse ▶ / ⌘P (`playSingleSong`) | `playSingle` |
| `Views/BrowseDiscover.swift:469` | Discover play | `playSingle` |
| `Views/YouTubeSearchView.swift:124` | YouTube search play | `playSingle` |
| `Views/RootView.swift:433` | auto-id play | `playSingle` |
| `Views/CollectionSongRow.swift:812`, `:826` | collection row play | `playSingle` |
| `Studio/Views/StudioCuesView.swift:397`, `:410`, `:414` | Studio cue preview | **not a single**: pauses the set (see below) |

Stay on the set path (they play a queue row):
`Playback/SetlistPlayer.swift:6299`, `Jukebox/JukeboxStore.swift:500`,
`Games/Friends/MusicWithFriendsStore.swift:513`, `Intents/IntentServices.swift:381`,
`Views/ForYouView.swift:485`, `Views/SetlistDetailView.swift:110`, `CarPlay/CarPlayForYou.swift:249`.

### Studio cue preview

Decided: a cue preview is not a single. It pauses the set and keeps its row and position. When the
preview ends, nothing starts by itself; play resumes the set. No auto-advance.

## Regression in `70386c3d`

`startPlayCurrent` (`SetlistPlayer.swift:6020`) never clears `interruptingSingle`. An Up Next tap,
Play Now or Rewind over a single loads the queue row while the single is still set, so
`applyLocksOnTrackStart` (`:2674`) and `applyDJOnTrackStart` (`:3572`) return early and the row plays
without Stem Lock, FX Lock or DJ.

Fix:
- Clear `interruptingSingle` at the top of `startPlayCurrent` and stop the single's backend if it is
  still sounding. Bump `singleToken` so its late callbacks are ignored.
- Stem Lock, FX Lock and DJ then apply to whichever row starts next, including the interrupted row.
  The clear and re-apply happen where `adoptNowPlayingIfJumped` clears at `:5397`, so there is one
  owner of that transition.
Test: single over row 3; Up Next tap to row 4 → Stem Lock, FX Lock and DJ apply to row 4. Also
Rewind over a single → row 3 gets the locks back. Each fails on `70386c3d`.

## Single fails

- Fails before any sound: resume the interrupted row at its saved position. If it was playing, play;
  if it was paused, stay paused. Do not skip to the row after it.
- Fails midway: ends like its natural end (next row, per the rules above).
Test: single fails at 0 ms → row N resumes at its saved position; paused stays paused; single fails at
40 s → row N+1 starts.

## Findings

Closed by the design (each needs the test named in the list below):

1. AM row plus local single: the single starts on the local backend while `activeBackend` stays
   `.appleMusic` (`:5430`). `playSingle` stops the AM backend and sets `activeBackend` before load.
2. Restored held deck plus single: `isHeldForResume` (`:246`, set at `:707`, `:1200`, `:6506`) survives
   a single. `playSingle` calls `exitHoldIfNeeded` first.
3. Jump on a cloud row. Jump paths: `jumpToUpcoming` (`SetlistPlayer.swift:2200`), `playNow` (`:2231`),
   `jumpToPlayed` (`:2265`). Each sets `index` and then plays through `playCurrent` (`:6047`) →
   `startPlayCurrent` (`:6020`). What the code will do after this change:
   - `startPlayCurrent` clears `interruptingSingle` and stops the single's backend first, so the single
     is silenced before the cloud row resolves.
   - The outgoing track is silenced before the async resolve (the existing comment at `:6258`).
   - A cloud resolve that runs long hops to an on-device row (`:5750`). The claim ticket for `playCurrent`
     (`:312`) makes a newer jump supersede an older resolve, so a late resolve cannot start its audio over
     the newer row.
   - Any `singleToken` callback from the cleared single is ignored.
   Verified by reading only. A real-app repro (jump onto a cloud row while a single plays, check audio,
   card and the single's end) still has to confirm this.
4. AM single's lock-screen card. Card writers on the current tree (`NowPlayingCardPublisher.publish(writer:)`):
   `engine` / `engine-ext` / `engine-announce` (`PlayerEngine.swift:1452`, `:1541`, `:1563` clears `engine`) and
   `mix` (`MixEngine.swift:6768`). There is no Apple Music writer, so an AM track's card comes from the system
   player and not from this publisher. What the code will do:
   - `playSingle` calls `NowPlayingCardPublisher.clear(writer:)` for the interrupted row's writer before load,
     so the row's card does not stay up over the single.
   - The single then publishes its card with its own writer. For an AM single this means the AM path must
     publish through the publisher, or the single's card is the system player's. Which one the AM backend
     uses is not confirmed by reading; that is the first thing the device check decides.
   Verified by reading only. A device check (AM single over a set row, lock screen shows the single's title,
   artwork and elapsed time; the set row's card is gone) is still required.
5. Position saved against the row: `positionTick` (`:6817`, sample at `:6823`) saves `queue[index].id`
   while a single sounds. Fix: when `interruptingSingle != nil`, save against the single's id or skip.
6. `currentSongId` and `currentRecTarget` readers, all moved to `nowShowing` (or to "the interrupted row
   for the queue, the single for what sounds"):
   - `SetlistPlayer.currentSongId` (`:179`, returns the row) and its position-save reader (`:700`).
   - `CarPlay/CarPlayModel.swift:198` (`currentSongId()`).
   - `Playback/WidgetSync.swift:139` (`currentRecTarget`).
   - `Playback/SkipTracker` must NOT record the interrupted row.
   - `Intents/IntentServices.swift:568` (Siri and intents).
   - `CLIControlBackendLive` at `:117` (CLI).
7. `handleFailed` (`:5556`) ignores the single. Fix per "Single fails" above.
8. `WidgetSync.arm` (`WidgetSync.swift:202`, `_ = setlist.currentSongId`) does not observe
   `interruptingSingle`. Add it to the observation.
9. `handleMediaServicesReset` (`:5055`; the row reload at `:5080`) reloads the queue row over a single.
   Fix: while a single is set, do not reload the row. Reload or re-attach the single instead.
   Test: media services reset during a single → the row is not loaded and the single's sound continues
   or is re-attached.

Not closed yet: item 3 (what the code will do is written above; the real-app repro confirms it) and item 4
(what the code will do is written above; the device check confirms it).

## Next during a single

Decided: remote Next during a single is enabled for any row, including the last. It ends the single and
moves on exactly as the single's natural end would. After the last row the set finishes normally, or
wraps on repeat-all.

The refusal is the guard at `Services/Remote/RemoteCommandExecutor.swift:58`
(`guard p.index + 1 < p.queue.count || p.repeatMode == .all else { throw … "this is the last song" }`).
Change it so the guard passes when `p.interruptingSingle != nil`. Not changed in this design phase.
Test: single over the last row, Next → the single ends, the set finishes (no refusal); with repeat-all → wraps.

## Relaunch

The single is dropped on relaunch. The set returns held on the interrupted row at the saved position
(`isHeldForResume`). No single is restored from a snapshot.

## Tests

Each test must fail without the change and pass with it.

- Gates (`testDJAndMixDoNotEngageOverASingle`, `PlaybackSessionTests`): the current test passes without
  the gates because `dsp` is nil. Replace with a `gateRefusals` counter incremented in `engageMix`
  (`:2331`), `applyLocksOnTrackStart` (`:2676`), `applyDJOnTrackStart` (`:3575`) and
  `handOffCurrentToLocal` (`:3137`). Assert the counter, not DSP state.
- Apple Music direction: the AM row plus local single case (item 1). The current AM test only covers
  an AM single over a burned set row.
- Regression: Up Next / Play Now / Rewind over a single re-applies the locks (see above).
- Two singles in quick succession, token guard (see above).
- Single fails before sound, and single fails midway (see "Single fails").
- Next during a single, including the last row (see "Next during a single").
- Restored held deck plus single: hold cleared, single plays.
- Media services reset during a single: no row reload (item 9).
- Item 5: the position sample while a single sounds.

## Relation to Display telemetry and CarPlay Up Next

- `fix/carplay-upnext` (`099c73a5`) refreshes Up Next on the visible rows. When merged with this branch it
  must also observe `interruptingSingle`: the sounding index changes when a single starts or ends, and
  without it Up Next keeps highlighting the wrong row.
- `feat/display-telemetry` (`1b93f284`) logs `adopt-exit notInQueue` (`:5430`) so the single path can be
  checked in the field.

## Decided, not open

- Studio cue preview: not a single; it pauses the set and keeps its row and position (see "Studio cue preview").
- Remote Next during a single: works on any row (see "Next during a single").
- Relaunch: the single is dropped (see "Relaunch").
- Single fails before sound: resume the interrupted row (see "Single fails").

## Checks still needed (after the code)

- Item 3: real-app repro, jump onto a cloud row while a single plays.
- Item 4: device check on the lock screen for an AM single.
