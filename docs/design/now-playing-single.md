# Now Playing single

Status: design, no code. Supersedes the detection-only approach on `fix/now-playing-single`
(`692ed891`, `70386c3d`). Line numbers are from `70386c3d`; re-grep before implementing.

## Problem

A "single" is a song started outside the running set (Browse, Discover, YouTube search, collection
rows, Studio cues). Today the play goes through `PlaybackCoordinator.play` and `SetlistPlayer` finds
out afterwards in `observeNowPlaying` → `adoptNowPlayingIfJumped` (`SetlistPlayer.swift:5369`), which
sets `interruptingSingle` (`:5430`, `:5437`). Detection has to be patched into every reader of
`queue[index]`, and each backend (rip, Apple Music, YouTube) reports the change at a different time.
Result: the bugs listed under "Findings" below.

## Design: one entry point, `playSingle`

Every single-play caller calls `SetlistPlayer.playSingle(_ item: Item, startMs:)`. It runs
synchronously, before any load:

1. `exitHoldIfNeeded()` (a restored held deck must not keep its hold over a new song).
2. Record `interruptingSingle = item` (the single wins `nowShowing`, `:154`).
3. Stop the other backend (set row on Apple Music, or the single's backend if different).
4. Hand the Now Playing card to the single (`WidgetSync` and the lock-screen card read `nowShowing`).
5. Only then call `coordinator.play(...)` / `playLocalFile(...)`.

The adopt path stays as a fallback for plays that bypass `playSingle` (CLI, intents, Siri), but it is
no longer the normal route, so tests can assert the entry point directly.

### Callers to move to `playSingle` (verified to exist)

| File:line | Surface |
|---|---|
| `Views/BrowseView.swift:391–392`, `:405`, `:411` | Browse ▶ / ⌘P (`playSingleSong`) |
| `Views/BrowseDiscover.swift:469` | Discover play |
| `Views/YouTubeSearchView.swift:124` | YouTube search play |
| `Views/RootView.swift:433` | auto-id play |
| `Views/CollectionSongRow.swift:812`, `:826` | collection row play |
| `Studio/Views/StudioCuesView.swift:397`, `:410`, `:414` | Studio cue play (open: a cue is a Studio single, confirm with Levi) |

Stay on the set path (they play a queue row, not a single):
`Playback/SetlistPlayer.swift:6299`, `Jukebox/JukeboxStore.swift:500`,
`Games/Friends/MusicWithFriendsStore.swift:513`, `Intents/IntentServices.swift:381`,
`Views/ForYouView.swift:485`, `Views/SetlistDetailView.swift:110`, `CarPlay/CarPlayForYou.swift:249`.

## Regression in `70386c3d` (must fix with this change)

`startPlayCurrent` (`SetlistPlayer.swift:6020`) never clears `interruptingSingle`. A later Up Next
tap, Play Now, or Rewind over a single loads the queue row, but `applyLocksOnTrackStart` (`:2674`,
which returns early while a single is set) and `applyDJOnTrackStart` (`:3572`) skip, so the row plays
without Stem Lock, FX Lock or DJ.

Fix:
- Clear `interruptingSingle` at the top of `startPlayCurrent`, and stop the single's backend if it is
  still sounding.
- When the interrupted row itself plays (the single ended or was dismissed), re-apply locks and DJ
  after the clear. The clear and re-apply happen in the same place that `adoptNowPlayingIfJumped`
  clears at `:5397`, so there is one owner of that transition.

## Findings

Closed by the design (each needs a test in the list below):

1. AM row plus local single: the single starts on the local backend while `activeBackend` stays
   `.appleMusic` (`:5430`). `playSingle` stops the AM backend and sets `activeBackend` before load.
2. Restored held deck plus single: `isHeldForResume` (`:246`, set at `:707`, `:1200`, `:6506`) survives
   a single. `playSingle` calls `exitHoldIfNeeded` first.
3. Jump on a cloud row: the jump path re-enters `adoptNowPlayingIfJumped`. With `playSingle` the single
   is recorded before the jump, so the adopt is a no-op. Needs a repro through the real app before
   claiming closed.
4. AM single's lock-screen card: an AM single does not take the lock-screen card on the current
   tree. `playSingle` hands the card off before loading. Needs a device or sim check.
5. Position saved against the row: `positionTick` (`:6817`, sample at `:6823`) saves
   `queue[index].id` while a single sounds. Fix: when `interruptingSingle != nil`, skip the set
   position sample, or save against the single's id.
6. `currentSongId` readers: `SetlistPlayer.currentSongId` (`:179`) returns the row, not `nowShowing`.
   Readers to move to `nowShowing`: `:700` (position save), `CarPlay/CarPlayModel.swift:198`
   (`currentSongId()`), `Playback/WidgetSync.swift:139` (`currentRecTarget`), `Playback/SkipTracker`
   (must NOT record the interrupted row, per the rules in the feature request), intents
   `IntentServices.swift:568` and `CLIControlBackendLive:117` (Siri, intents, CLI).
7. `handleFailed` (`:5556`) ignores the single. A failed single should end the single, not advance the set.
8. `WidgetSync.arm` (`WidgetSync.swift:202`, `_ = setlist.currentSongId`) does not observe
   `interruptingSingle`. Add it to the observation.
9. `handleMediaServicesReset` (`:5055`, reload at `:5080`) reloads the queue row over a single.
   Fix: if a single is set, reload the single, not the row.

Not closed yet (repro needed): the exact lock-screen path for an AM single (item 4), and whether the
cloud-row jump in item 3 is the same path as the adopt.

## Next on the last row

`RemoteCommandExecutor.swift:58` refuses next when `p.index + 1 >= p.queue.count` ("this is the last
song"). That refusal is the dead button this design removes. Wanted: when `interruptingSingle != nil`
and the interrupted row is last, Next ends the single and the set finishes normally (queue end,
repeat rules as today). Implementation changes the guard at `:58` and `advanceToNext`
(`SetlistPlayer.swift:5669` clears the single, then `:5669`'s queue-end path runs). Not changed in the
design phase.

## Relaunch

The single is dropped on relaunch. The set returns held on the interrupted row (`isHeldForResume`).
No single is restored from a snapshot.

## Tests

Each test must fail without the change and pass with it.

- Gates (`testDJAndMixDoNotEngageOverASingle`, `PlaybackSessionTests`): the current test passes without
  the gates because `dsp` is nil. Replace with a `gateRefusals` counter, incremented in
  `engageMix` (`:2331`), `applyLocksOnTrackStart` (`:2676`), `applyDJOnTrackStart` (`:3575`) and
  `handOffCurrentToLocal` (`:3137`). Assert the counter, not DSP state.
- Apple Music direction: add the AM row plus local single case (item 1). The current AM test only
  covers an AM single over a burned set row.
- Up Next / Play Now / Rewind over a single: row plays with locks re-applied (regression).
- Next on last row with a single: ends the single, set finishes, no refusal.
- Restored held deck plus single: hold cleared, single plays.
- Repeat to test item 5 (position sample) and item 9 (media services reset).

## Relation to Display telemetry and CarPlay Up Next

- `fix/carplay-upnext` (`099c73a5`) refreshes Up Next on the visible rows. It must also observe
  `interruptingSingle` when merged with this branch, because the sounding index changes when a
  single starts or ends. Without it, Up Next keeps highlighting the wrong row.
- `feat/display-telemetry` (`1b93f284`) logs `adopt-exit notInQueue` (`:5430`, trace) so the single
  path can be checked in the field.

## Open questions

- Studio cues (`StudioCuesView.swift:397–414`): single or set row? Confirm with Levi.
- Lock-screen card for AM singles (item 4): needs a device check.
- Next on last row: confirm "set finishes normally" versus "set stops at the end" with Levi.
