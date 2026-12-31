# Now Playing single

Status: design, no code. Awaiting APPROVED TO BUILD from review-display and team-lead. Supersedes the
detection-only approach on `fix/now-playing-single` (`692ed891`, `70386c3d`). Line numbers are from
`70386c3d` (`SP` = `apple/PocketDJ/Playback/SetlistPlayer.swift`); re-grep before implementing.

## Problem

A single is a song started outside the running set (Browse, Discover, YouTube search, collection rows,
Studio preview). Today `PlaybackCoordinator.play` starts it and `SP` finds out afterwards in
`observeNowPlaying` → `adoptNowPlayingIfJumped` (`SP:5369`), which sets `interruptingSingle`
(`SP:5430`, `:5437`). Detection has to be patched into every reader of `queue[index]`, and the three
backends report at different times. The result is the findings below.

## Design: one entry point, `playSingle`

Every single caller calls `SetlistPlayer.playSingle(_ item: Item, startMs: Int?)`. It runs in this order,
and every await inside it re-checks the token (see "Token and task").

1. **Capture the row first, before anything is cancelled.** Record the row's `uid`, its position, whether
   it was playing, paused, or held (`isHeldForResume`), and the listener's intent (`isStartPending` /
   `listenerIntent` and `startingAtMs`). A row that was still starting therefore comes back playing.
   Keep the first capture across successive singles, so a second single does not overwrite what the set
   should return to.
2. **Exit the hold.** Call `exitHoldIfNeeded()`. The captured row remembers it was held: when the single
   ends, the set comes back paused on its row and does not start by itself. A paused set is captured the same way.
3. **Cancel the row's pending work, the way `cancelStartAndSilence` does** (`SP:7071`): `startQueued = false`,
   the stall tasks, `playTask`, `playGeneration`, and `coordinator.supersedePendingPlay()`. The row's own late
   cloud resolve can then not land over the single.
4. **Silence every lane, whatever `activeBackend` says.** Two helpers, so the engine is only stopped when a
   single needs it:
   - `stopNonEngineLanes()` (the overlap fix's `silenceStreamingLanesForLocalPlay`, renamed): stops Apple Music
     and YouTube when they are sounding, clearing `activeBackend` first. It never touches the engine, the rip
     backend, or Mix. Every local-row start calls it (burned, studio, profile, prefetched cut, growing file), so
     the hand-over between two local rows does not stop the engine.
   - `silenceAllLanes()`: calls `stopNonEngineLanes()`, then `player.stop()` and `endMixEngagement()` (because
     `player.stop()` does not touch the DSP engine). Only the single's load and the clears use it.
   Never call `coordinator.stop()` after the single's load:
   `RipServerPlaybackProvider.stop()` stops the engine and would kill a burned single. The helper marks its own
   stops so the ended callbacks they trigger do not reach `handleEnded` / `handleAppleMusicEnded` /
   `handleYouTubeEnded` and advance the set. Check per lane (reading, then the test) which stop fires which callback.
5. **Record the single** with `interruptingSingle = item` and a new `singleToken`. Set `singleTask` to the load.
6. **Hand the card to the single**: `handOffCardToAppleMusic` (`SP:5498`) for Apple Music singles, the
   engine card for local ones.
7. **Load** via `coordinator.play(...)` or `playLocalFile(...)`. Only now.

The token is stored with the engine load, so an end event for a burned single of the row's own song can
be told apart from the row's own end.

### Clearing a single

Every clear of a single does the same three things before the row loads: cancel `singleTask`, call
`coordinator.supersedePendingPlay()`, and call `silenceAllLanes()`. This covers the single's own end,
a user start, and the failure rules below.

### Automatic start entry points

Three entry points start the current row on their own: `player.onIdlePlay` (`SP:476–488`),
`reclaimFromStrayMusicKit` (`SP:577`) and `NowPlayingPanel:266`. While a single is set, all three act on the
single: they resume it, or restart its load. None of them calls `startCurrent`.

### Token and task

- `singleToken` covers callbacks: an end, failure or backend callback whose token is not current is ignored.
- `playSingle` owns `singleTask`. Next, previous, row taps, a new single, `play()`, `stop()` and pause cancel
  it and call `coordinator.supersedePendingPlay()`.
- Re-check the token after every `await` and before any load. Local rows (`BrowseView:411`,
  `BrowseDiscover:469`: `rips.play` then `player.load`) are included.
- Pausing a loading single keeps it paused. Play resumes the single, never the row.
- `play()` while a single is set resumes the single (see "Automatic start entry points").
- Two singles in quick succession: the second wins; the first's task is cancelled and its late callbacks
  are ignored by token.

### Empty and held queues

- **No queue at all** (empty, not running): `playSingle` plays the song as a one-song set through the normal
  set path, so every surface shows it.
- **A held or paused queue** is not "no queue". It gets a single over it, and the captured row is what resumes.

## Callers

Single callers (move to `playSingle`):

| File:line | Surface | Note |
|---|---|---|
| `Views/BrowseView.swift:391–392`, `:405`, `:411` | Browse ▶ / ⌘P (`playSingleSong`) | local rows call `rips.play` + `player.load` |
| `Views/BrowseDiscover.swift:469` | Discover play | `rips.play` + `player.load` |
| `Views/RootView.swift:433` | auto-id play | |
| `Views/CollectionSongRow.swift:812`, `:826` | collection row play | |
| `Views/YouTubeSearchView.swift:122`, `:124` | YouTube search | `:122` is `sequencer.playNow` when a set runs (set path, not a single); `:124` is `coordinator.play` without a set, which becomes `playSingle`, with no queue meaning a one-song set |

Set path (replace the set; unchanged, leave as is):
`IntentServices.playSong` (`Intents/IntentServices.swift:263`) and its callers `CarPlay/CarPlayScene.swift:906`
(through `CarPlayModel.playSong`), `Intents/AudioSchema27.swift:481`, `Services/CLI/CLIControlBackendLive.swift:164`.
Also on the set path: `SP:6299`, `Jukebox/JukeboxStore.swift:500`, `Games/Friends/MusicWithFriendsStore.swift:513`,
`Views/ForYouView.swift:485`, `Views/SetlistDetailView.swift:110`, `CarPlay/CarPlayForYou.swift:249`.

### Studio preview

Not a single. It uses a **preview flag** (`StudioCuesView.swift:397`, `:410`, `:414`): the set pauses and keeps
its row and position. Adopt and the three ended handlers (`SP:5518`, `:5574`, `:5613`) honour the flag and
do nothing. When the preview ends, nothing starts by itself; play resumes the captured row, reloading it.
No auto-advance.

## Rules that automatic callers obey

Only user starts clear a single: jumps (`jumpToUpcoming` `SP:2200`, `playNow` `SP:2231`, `jumpToPlayed` `SP:2265`),
previous, `startCurrent`, `resumeFromHold`, and the single's own end. Everything else returns while a single
is set:

- `watchdogHeal` (`SP:1042`)
- `supervisorRetryInPlace` (`SP:1025`)
- `handleMediaServicesReset` (`SP:5055`, the row reload at `SP:5080`)
- `growingFallBack` (`SP:4717`)
- filter re-apply (`SP:1451` / `:1470`, from review; re-grep)
- stall hops

This replaces the earlier idea of clearing `interruptingSingle` at the top of `startPlayCurrent` (`SP:6020`).
That clear let watchdog and retry restarts kill singles.

A single that never starts still needs its own timeout, since the watchdog now stays out of it. On timeout it
counts as "failed before sound".

## Failed before sound

Three signals, each resumes the captured row (at its saved position; playing stays playing, paused stays paused):

1. **Rip failure.** Today only `coordinator.lastErrorMessage` reports it. It needs a real result from `rips.play`.
2. **Apple Music `.neverStarted`** (`AppleMusicPlaybackProvider.EndReason`, handled at `SP:5574`).
3. **YouTube `.failed(code)`** (`YouTubePlaybackProvider.EndReason`, handled at `SP:5613`).

A single that fails midway ends like its natural end (next row, per the rules below). The single's own
never-starts timeout counts as signal 1, 2 or 3 in the table above, whichever lane it was on.

## Findings

Each is closed by the design; each has a test in the list below.

1. **Adopt erases a loading single** (`SP:5387–5397`, `:5415–5447`). Adopt now ignores the row's stale stamp
   and the single's own id while a single is set. Only a user start clears it. This also covers the AM row
   plus local single case: the old code left `activeBackend == .appleMusic` (`SP:5430`); the silence helper
   now sets it to nil before load.
2. **Single lands over a newer choice.** Fixed by the task cancel and the supersede call (Token and task).
3. **Row keeps playing during a cloud single; stalls when it ends** (`SP:5520`). Step 3 silences the row first,
   on every lane.
4. **Automatic callers take over a single** (the list above). Fixed by the rule that only user starts clear it.
5. **Position saved against the row** (`positionTick`, `SP:6817`, sample at `SP:6823`). Fix: skip position
   sampling while a single is set, and have `persistSession` write the captured row position. Not the single's id.
6. **Readers of `currentSongId` / `currentRecTarget`.** Moved to what sounds (`nowShowing`) or to the interrupted row
   for the queue:
   - `SetlistPlayer.currentSongId` (`SP:179`) returns the row.
   - `CarPlay/CarPlayModel.swift:198` (`currentSongId()`).
   - `Playback/WidgetSync.swift:139` (`currentRecTarget`); `WidgetSync.swift:202` (`_ = setlist.currentSongId`) does not observe
     `interruptingSingle` and must.
   - `Playback/SkipTracker` must not record the interrupted row.
   - `Intents/IntentServices.swift:568`.
   - `Services/CLI/CLIControlBackendLive.swift:117`.
7. **`handleFailed`** (`SP:5556`) ignores the single. Fixed by "Failed before sound".
8. **WidgetSync** does not observe the single (see 6).
9. **`handleMediaServicesReset`** reloads the row over a single (`SP:5055`, `:5080`). Fixed: while a single is set,
   it does not reload the row.
10. **Relaunch** (below).

## Next during a single

Decided: remote Next during a single is enabled for any row, including the last. It ends the single and moves on
exactly as the single's natural end would. After the last row the set finishes normally, or wraps on repeat-all.

The refusal is `Services/Remote/RemoteCommandExecutor.swift:58`
(`guard p.index + 1 < p.queue.count || p.repeatMode == .all else { throw … "this is the last song" }`).
Change it so the guard passes when `p.interruptingSingle != nil`.

**Over a paused or held set, the three exits differ.** A single's natural end returns the set paused on its
row (the captured state). Next is the listener asking for music, so it starts the row after the interrupted
one, playing. Previous ends the single and plays the interrupted row from its saved position, playing.
Tests: one for each over a paused set (natural end stays paused; Next plays the next row; Previous plays
the interrupted row at its saved position).

**Superseded Apple Music play.** When `activeBackend` is nil but Apple Music is still sounding (a superseded
Apple Music play that the coordinator no longer tracks), `silenceAllLanes()` stops Apple Music anyway, because
it checks the provider's playback state, not `activeBackend`. `stopNonEngineLanes()` keeps the `activeBackend`
rule, so ordinary Apple Music to saved-song changes are unchanged.

## Relaunch

The single is dropped on relaunch. The set returns held on the interrupted row at the saved position
(`isHeldForResume`). No single is restored from a snapshot.

## Relation to other branches

- `fix/carplay-upnext` (`d8c4916a`) refreshes Up Next on the visible rows. When merged with this branch it must
  also observe `interruptingSingle`, because the sounding index changes when a single starts or ends.
- `feat/display-telemetry` (`ffdf016d`) logs `adopt-exit notInQueue` (`SP:5430`), has the single-aware playing
  rule, and reports each confirmed mismatch once (`still-mismatched` and `resolved` lines in between), so the
  single path can be checked in the field.

## A separate issue in today's shipped app (not a single): done as its own fix

Branch `fix/youtube-overlap` (from `origin/release/tf-black-only`): test `a930d15b` (`YouTubeOverlapTests`),
fix `717a80a8`, then the late-load and growing-file fix (`759b1cf5`). The fix adds
`PlaybackCoordinator.silenceStreamingLanesForLocalPlay`, which the local-row starts call (`SetlistPlayer.swift:6043`,
`:6063`, `:6093`, `:6127`, `:6142`, and the growing-file start at `:4578`). It clears `activeBackend` first, then
stops the active streaming lane. The single design renames it to `stopNonEngineLanes()` (see step 4), so there is
one helper, and `silenceAllLanes()` adds the engine stop on top. Other-direction checks (read, not run):
- Burned row, then YouTube row: `SP:6173` stops the engine before the YouTube resolve; the YouTube start returns at `SP:6257–6262`.
- Stream rip after YouTube: `SP:6173` stops the engine; `coordinator.play` stops YouTube because `activeBackend`
  (.youtube) is not the rip backend (`PlaybackCoordinator.swift:292–293`). YouTube's stop fires no end callback
  (`YouTubePlaybackProvider` `receive`: guarded by `isActive`).

The watch-side edge (a stale `.youtube` backend read as YouTube for a burned song) is fixed on `feat/display-telemetry`
by `DisplayPlayback.owner` (`0a5001ae`).

## Tests

Each test must fail without the change and pass with it.

- **Matrix:** every pairing of {burned, rip, Apple Music, YouTube} single over the same four kinds of row (16 cases).
  Assert that only the single's lane sounds; after the single's end, only the next row's lane sounds.
- **Cloud jump:** single over a row, then `jumpToUpcoming` to a cloud row. The single is cancelled; its late load and
  end are ignored.
- **Apple Music card:** an AM single over an AM row, and over a burned row. The card's title and songId are the
  single's, through `handOffCardToAppleMusic` (`SP:5498`).
- **Widget:** the widget observes the single (`WidgetSync.swift:202`).
- **Readers:** `currentSongId` and `currentRecTarget` return what sounds, and the interrupted row for the queue.
- **One test per finding 1–9 above,** and per "Failed before sound" signal (rip, AM `.neverStarted`, YouTube `.failed`),
  and the single's own timeout.
- **Two singles in quick succession:** the second wins; the first's late callbacks are ignored.
- **Single fails midway:** ends like its natural end.
- **Next during a single,** including the last row: the single ends, the set finishes (no refusal); with repeat-all it wraps.
- **Paused set exits:** natural end of a single over a paused set returns paused; Next plays the row after the
  interrupted one; Previous plays the interrupted row from its saved position (one test each).
- **Superseded Apple Music:** `activeBackend` nil with Apple Music sounding: `silenceAllLanes()` stops it.
- **Engine not stopped by a local hand-over:** a burned row followed by a burned row never calls `player.stop()` in `stopNonEngineLanes()`.
- **Relaunch:** the single is dropped; the set returns held on the interrupted row.
- **Gates:** `testDJAndMixDoNotEngageOverASingle` passes without the gates because `dsp` is nil. Replace it with a
  `gateRefusals` counter in `engageMix` (`SP:2331`), `applyLocksOnTrackStart` (`SP:2676`), `applyDJOnTrackStart` (`SP:3575`)
  and `handOffCurrentToLocal` (`SP:3137`). Assert the counter, not DSP state.
- **Regression (`70386c3d`):** Up Next tap, Play Now, or Rewind over a single: the row plays with Stem Lock, FX Lock and DJ
  applied to it (the interrupted row or the next row, whichever starts).
- **Studio preview:** pause keeps row and position; ending the preview resumes the captured row, reloaded, with no auto-advance.
- **Held queue:** `play()` on a held queue with a single: the single plays; when it ends, the set is paused on its row and does not start by itself.
- **Engine play during a loading cloud single:** `onIdlePlay` / `NowPlayingPanel` act on the single, never `startCurrent`.
- **Next from a YouTube single to a burned row:** the YouTube lane is silenced, the burned row starts, the set advances once.
- **Single over a Mix-engaged row:** `endMixEngagement()` runs before the single loads; the Mix gate refuses to engage over the single.
- **Media services reset during a single:** no row reload.
- **Position:** `persistSession` writes the captured row position while a single sounds.

## How a song loads today

Read from `feat/play-single` (based on `integ-yt-b2`). Line numbers are from `apple/PocketDJ/Playback/SetlistPlayer.swift`
(`SP`) and `PlaybackCoordinator.swift` (`PC`); re-grep before relying on them.

### Entry and the generation

1. A set start calls `startPlayCurrent(fresh:resumeAtMs:)` (`SP:~5970`). It cancels `playTask`, sets `startQueued`,
   and starts `playCurrent` in `playTask`.
2. `playCurrent` (`SP:~5995`) runs the black-only gate, then `endMixEngagement()` (fresh only), sets the repeat count,
   and returns if cancelled. It claims `playGeneration` (`playGen`), calls `coordinator.supersedePendingPlay()` (which
   bumps `PC.playToken`), and clears the stall tasks and start window. Then it reads `let it = queue[index]`.
   Every branch below uses `it` and `index`.

### Which lane loads, in branch order

| Order | Lane | Who loads | State set before the load | Ends it | Failure goes to |
|---|---|---|---|---|---|
| 1 | Studio row | `studioResolve` then `playLocalFile` (SP ~6068) | `loadedAnyDeviceTrack`, `stopNonEngineLanes()`, `beginStartWindow` | `player.onTrackEnded` → `handleEnded` (SP:1629) | `advanceToNext(.unplayableHere)` if unresolvable |
| 2 | Profile row | `profileResolve` then `playLocalFile` (SP ~6087) | same as studio | `handleEnded` | `advanceToNext(.unplayableHere)` |
| 3 | Device mode, burned file | `burns.localURLForPlayback` then `playLocalFile` (SP ~6125) | `stopNonEngineLanes()`, `lazyRipWantedEdition` if not wanted, `beginStartWindow`, `startMs` | `handleEnded` | `advanceToNext(.unplayableHere)` |
| 4 | Cloud, burned file | same as 3 (SP ~6160) | same as 3 | `handleEnded` | (n/a, it loaded) |
| 5 | Cloud, stem-lock cut | `prefetchedCutFile` then `playLocalFile` (SP ~6175) | `stopNonEngineLanes()`, `beginStartWindow` | `handleEnded` | (n/a) |
| 6 | Mix mode growing file | `startOnGrowingFile` (SP:4550), DSP engage, `stopNonEngineLanes()` (SP:4609) | `armGrowingCallbacks`, `mixEngaged = true` | DSP `onReachedEnd` | refused → `false`, falls to 7 |
| 7 | Cloud, anything else | `coordinator.play` (PC:263) (below) | `player.stop()` if the backend is not AM, `announceUpcoming`, `beginStartWindow`, `armResolveStall`, `ripProvider.leadInSongId` | by backend (below) | `lastErrorMessage` → `advanceToNext()` (or the tap hop) |

Row 7 in order: `coordinator.play` builds the chain with `providers(for:…)`, then for each provider checks the token and
cancellation, stops the previously active backend if it differs (PC:~291), and calls `provider.tryPlay`. A win sets
`activeBackend` and calls `onPlay`. A superseded play returns without touching shared state (PC:~294–300).

### Per backend, after a win

- **Apple Music** (`SP:~6218`): `handOffCardToAppleMusic(for:)` (SP:5433) puts the card and remote transport on the
  engine (iOS) or idles the engine (macOS). Ends through `coordinator.appleMusic.onTrackEnded` →
  `handleAppleMusicEnded` (SP:~5522), which checks `activeBackend == .appleMusic` and the AM now-playing id.
  `.neverStarted` → `advanceToNext()`; `.systemSkip` → `advanceToNext(.user)`.
- **Rip server** (`PC` chain, `RipServerPlaybackProvider.tryPlay`): loads the engine with a presigned or HLS URL.
  Ends through `player.onTrackEnded` → `handleEnded`; a live HLS capture has no natural end (`waitingForLive`,
  `armLiveBackstop`). `player.onFailed` → `handleFailed` (SP:5504).
- **YouTube** (`SP:~6236`): no engine audio. `YouTubePlaybackProvider.tryPlay` (YTP:78) matches, checks cancellation (new),
  then loads the web controller. Ends through `youtube.onTrackEnded` → `handleYouTubeEnded` (SP:5558), which checks
  `activeBackend == .youtube` and the YouTube song id; `.failed(code)` → `advanceToNext()`.

### Local starts and the silence helper

Every local start (rows 1–6, 3 and 4 share) calls `coordinator.stopNonEngineLanes()` before its load, so a streaming lane
sounding under the previous row is stopped and its end callback cannot advance the set (`activeBackend` is cleared first).
The engine is not stopped (no `player.stop()`), so a local hand-over keeps the engine. Row 7 stops the engine only
when the backend is not Apple Music.

### Where `playSingle` calls in

`playSingle(_:startMs:)` is a new function next to `playNow` (SP:2231), which stays as the set's own path. Order:
1. Capture the row (step 1 of "Design"), then `exitHoldIfNeeded()` (SP:~6516).
2. Cancel `playTask`, `startQueued`, the stall tasks, bump `playGeneration`, and call `coordinator.supersedePendingPlay()`.
3. Call `silenceAllLanes()` (step 4): `stopNonEngineLanes()`, then a superseded Apple Music stop (`isPlaying || nowPlaying != nil`),
   then `player.stop()` and `endMixEngagement()`.
4. Set `interruptingSingle`, bump `singleToken`, and set `singleTask`. Never touch `queue` or `index`.
5. Load, by kind:
   - **Cloud (Apple Music, rip, YouTube):** `coordinator.play(...)` (row 7's chain). The Apple Music card is handed over
     AFTER the play wins, because `handOffCardToAppleMusic` needs `activeBackend == .appleMusic`. So for Apple Music the
     order is: `coordinator.play` wins → `handOffCardToAppleMusic(for:)` → the single's first audio. Design steps 6 and 7
     therefore swap for Apple Music; the card hand-off is not before the load.
   - **Burned file:** resolve with `burns.localURLForPlayback(forSong:decision:)` using `it.editionDecision`. Then
     `playLocalFile(res.url, songId:, title:, artist:, startMs: burns.startMs(forSong: res.id), rips:, player:,
     endBoundaryMs: sharedFileEndBoundaryMs(it, startMs: start), atMs: <the listener's offset, if any>, release: res.release,
     leadIn: albumLeadIn(it, startMs: start))`. The listener's offset goes to `atMs:`, not `startMs:` (`startMs` is the
     shared-file song offset). Without the end boundary, a vinyl side plays past the song.
   - **Studio and profile:** refused with a log line (see Decisions). No `studioResolve` / `profileResolve` call from the
     loader until a caller that reaches them is shown.
   - Each local load calls `stopNonEngineLanes()` before it, as the set's local starts do.

**Start window for a single.** A single's own window is its load timeout (12 s; `loadSingle`, SetlistPlayer.swift:~5660).
While the single is set and not sounding, the set's watchdog is suspended: `watchdogSuspendedForSingle`, checked in
`escalateStalledStart` and `watchdogHousekeeping`. NOT BUILT: the runway (background keep-alive) for a locked phone during
the resolve. It must NOT arm `armResolveStall` or `armStartStall` as they are: they hop to the next row or advance the set.
The single's own timeout replaces them (a single that never starts counts as failed before sound).

**Failure and advance paths.** `playCurrent` is not the only way to move the set. These act on `queue[index]` or
`activeBackend` and can also match a single of the row's own song:
- `handleEnded` (`SP:~5453`, from `player.onTrackEnded`)
- `handleFailed` (`SP:~5504`, from `player.onFailed`)
- `handleAppleMusicEnded` (`SP:~5522`)
- `handleYouTubeEnded` (`SP:~5558`)
- the AM restarted hook and the watchdog (`watchdogHeal`, `supervisorRetryInPlace`)
- `advanceToNext` itself

Each of these gets the single check as its FIRST line: if `interruptingSingle != nil` (and the callback's token is current),
route to the single's rules; otherwise the callback is ignored. A single of another song must not be silently rejected by
the queue guard. As a net, `startPlayCurrent` and `advanceToNext` also return early while a single is set, unless the call
comes from a user start, which clears the single first.

## Does a single need playCurrent? (the loader question)

Today's outside-the-queue starts, read from code:
- **Browse ▶ / ⌘P** (`Views/BrowseView.swift:391–411`, `playSingleSong`): a burned file via
  `burns.localURLForPlayback(forSong:)` (default decision, no edition) then `playLocalFile` with `burns.startMs`; otherwise
  `rips.play` then `player.load`. It does not use the coordinator, so no Apple Music or YouTube lane. It applies no stem,
  FX or DJ lock, no end boundary, and no start window or stall watchdog.
- **Discover** (`Views/BrowseDiscover.swift:469`): `rips.play` then `player.load` (rip only).
- **YouTube search, no set** (`Views/YouTubeSearchView.swift:124`): `coordinator.play(id:…)` (all cloud lanes, no locks).
- **Collection rows** (`CollectionSongRow.swift:812/826`): same as Browse per the callers table (not re-read in this pass).

What `playCurrent` does per start, and what a single loader would miss if it did not use playCurrent:

| Piece | Where (SP, approximate) | Today's outside-queue starts | Single loader |
|---|---|---|---|
| Edition choice (explicit/clean) | `it.editionDecision` (SP ~6107), `playedResolveId` | Collection rows pass an `EditionPolicy` decision (`CollectionSongRow`); Browse and Discover use the default | The item already carries `variant`, `editionLocked`, `editionCatalogId`, so clean-only is kept. The loader uses `it.editionDecision` for the burn lookup. It does NOT call `vocalsMutedEditionSubstitute` or `noteEditionSubstitution` (they write the row's substitution state) |
| Burned-file choice | `burns.localURLForPlayback(forSong:decision:)` (~6125, ~6160) | Browse: default decision | Same call with the decision |
| Studio row | `studioResolve`, `StudioFactory.isStudioId` (~6050–6070) | none | Refused for a single until a caller reaches it (see Decisions); no extraction needed in phase 1 |
| Profile row | `profileResolve`, `ProfileSourceStore.isProfileSongId` (~6080–6095) | none (Browse cannot reach a `pdj_` row) | Refused for a single until a caller reaches it (see Decisions) |
| Vinyl segment start | `burns.startMs`, `albumLeadIn` (SP:5119) | Browse passes `startMs` for burned files only; rip path passes `now.startMs` | Same |
| Vinyl segment end | `sharedFileEndBoundaryMs` (SP:5084) | none on any outside path: an analog side runs to its end | REQUIRED in phase 1. Burned file: `endBoundaryMs:`. Cloud rip: `player.setEndBoundary(...)` after the load wins. No lead-in |
| Stem and FX locks | `applyStemLockOnTrackStart` (SP:2602), `applyFXLockOnTrackStart` (SP:2778) | none | BLOCKED, see Decisions: both call `engageMix` (the DSP) and need the DSP |
| Gain and leveling | `applyDJLeveling` (SP:3942) sets the DSP gain (`dsp.setLevel`), only under DJ Mode with volume leveling and the DSP engaged | none | BLOCKED, see Decisions |
| Start window, stall watchdog, dead-air meter | `beginStartWindow`, `armStartStall`, `logTrackStart` (SP:883) | none | Start window and the single's own timeout (phase 1); stall re-kick is not needed for a single |
| Mix engagement teardown | `endMixEngagement` (SP:~6013 in playCurrent) | none | `silenceAllLanes()` already does this |
| Skip tracker, history, stats | `rips.setNowPlaying` (RipsStore:962) calls `onPlay` when the song id changes; `coordinator.onPlay` (PC:308) on a cloud win | A burned Browse single IS counted (via `playLocalFile` → `setNowPlaying`) | Counts once, under the base id. Resuming the interrupted row is not a new play: `setNowPlaying(announce: false)` and a no-count flag for `coordinator.play` (see Decisions) |
| Repeat count | `currentPlaysRemaining` (~6029) | none | Not needed for a single |
| Cloud lanes (AM, rip, YouTube) | `coordinator.play` (PC:263) and the per-backend ends (`How a song loads today`) | YouTube search (`coordinator.play`); Browse and Discover are rip-only (`rips.play` + `player.load`) | The single loader picks the burned file first, then the cloud chain (`coordinator.play`, Apple Music first for an Apple Music song). Browse, Discover, collection rows and YouTube search all start through `startFromCaller`. Decided by the lead, not the original design: Browse and Discover now get the Apple Music chain too (a burned file still wins: test `testACallerStartOfABurnedSongStillPlaysTheBurnedFile`) |
| Black-only gate | `mayStartRow` / `singleSongMayPlay` | Browse and Discover gate before calling; YouTube search has none | Gate at the caller AND once inside `playSingle` (refuse with the existing notice), so no new caller can skip it |

## Decisions and corrections (after review; these win over the text above)

- **Stem Lock, FX Lock, Leveling and DJ Mode are NOT applied to a single in phases 1–4.** Stem and FX locks call `engageMix`,
  and so does the leveling gain, so a single cannot get them without engaging Mix. The loader does not call
  `applyLocksOnTrackStart`. With DJ Mode on, an unleveled single next to leveled rows is a loudness difference until
  phase 5 (accepted by the lead). Phase 5 must call `dsp.disengage()` and `resetControls()` on every clear of a single,
  because `endMixEngagement` returns early when `mixEngaged` is false.
- **Repeat-one (decided by the lead):** a natural end over a playing set with repeat-one on returns to the interrupted
  row at its saved position (`interruptedRow(positionMs:)`). Next still advances to the following row. In every other
  mode a natural end over a playing set moves on to the next row. Repeat-all wraps only when there is no row to continue
  from.
- **A remaining repeat count is not spent by a single.** The single does not consume a repeat count, and it does not
  change the set's repeat mode.
- **The row the set continues from (decided by the lead, replaces the earlier "noRow" rule):** the capture holds the
  interrupted row's uid and `followingUids`, the uids of the rows after it in queue order, captured when the single
  starts. At exit, `SingleRules.locate(_:in:)` returns `continueFrom`: the row after the interrupted row if it is still
  there; if the interrupted row is gone, the first of `followingUids` still in the queue. `nil` means there is no row
  to continue from: the set finishes, or wraps to the first row on repeat-all. The set never stops because a row is
  gone. A gone row is never resumed: previous, failed-before-sound and natural end over a paused set all move on to
  `continueFrom` (state: playing, or the captured state for a paused or held set that just ends). Nothing is `noRow`.
- **Captures use the row uid** (`SingleCapture.rowUid: UUID`) and `followingUids`, resolved at exit time. Two rows of the
  same song have different uids, so they are told apart.
- **History (one count per play):** `PlayCountLedger` (SingleRules.swift, end of file) holds the play the set is on: its row
  uid, base song id, and whether it has counted and logged. A fresh row start is a new play (`beginRowPlay`). A start that
  continues the same play (a single's return, a held row's ▶) brings the row's play back with its state (`resumeRowPlay`,
  from `startPlayCurrent(sameRow:)`). A single is its own play; the row's play is set aside (`beginSinglePlay`). Ending the set
  (`stop`) clears it. Every count site asks `shouldCount(songId:)`: the coordinator's `onPlay` and the rips `onPlay`
  closures in PocketDJApp.swift (these cover cloud, Apple Music, YouTube, rip, burned, studio, profile and stem-cut starts).
  The track-start dead-air and log site (`logTrackStart`) asks `shouldLog`. A play the ledger does not know counts as before.
  Rows that move in place (`retargetInPlace`: glide, vinyl advance, scrub; `djIncomingEngaged`: DJ arrival; the ADOPT jump to
  a member row) call `moveRowPlay`: a different row or song is a new play, the same row on the same song keeps its counted
  state. The ADOPT jump passes `alreadyCounted: true`: the manual member play was counted on the surface that started it,
  before the set observed it (rips/coordinator onPlay). Retarget and DJ arrival count after the move, so they pass nothing. The growing-file start runs only inside `playCurrent`, so `startPlayCurrent` covers it.
  Other surfaces: `PlayCountLedger.foreignPlay()` (clears the set's play) is called at the top of each non-set play entry,
  before any burned or rip branch: `StudioCuesView.startPlayback` (audition), `CollectionSongRow.doPlay` (collection row, after its now-playing toggle and black-only gate, so a pause or refused tap leaves the ledger alone),
  `BrowseView.playSingleSong` (after the same-song toggle; Browse plays burned files and rips directly, not through
  `playSingle`), `BrowseDiscover.play` (Discover, after its black-only gate), and `YouTubeSearchView.play` (its no-set
  branch, `:124`; its set branch is `playNow`). The hook sits at the callers rather than in
  `PlaybackCoordinator.play`, because the coordinator is also the set's own funnel. RootView's launch autoplay seam
  (`PDJ_AUTOPLAY_SONG_ID`, DEBUG) runs with no set and is left alone. Set-based surfaces go through `collections.playNow` (row starts); `playSingle` starts a single.
  Lanes and their count: `YouTubePlaybackProvider.tryPlay` returns on task cancel before `c.load` (`YouTubePlaybackProvider.swift:86`,
  no generation ticket; it relies on task cancellation). DeadAirMeter direct calls at the dsp-lock, handoff and dsp-kind starts
  (SetlistPlayer ~:2720, ~:3212, ~:4869, ~:5042) are not gated; they measure gaps, so a return counting as a start is accepted.
  Not built (the counts here are headless only): the studio and profile set-side test (device checklist); the rip return
  through the real rip lane (device checklist). There is no scrobble code in the app.
- **Superseded wins:** a superseded play that already won its lane is settled by `SingleRules.staleWinAction` (leave, stop,
  or stop and restart the newest play once). Restart uses the requested cue position, not the live playhead.
  Known edge, left as is: when the newest play is a superseded one with no newer `play()` (`supersedePendingPlay` only bumps
  the token), `.leave` can keep stale audio, and `.stopAndRestart` can restart an older win, which then counts nothing.
  The fix would stop the restart task on a set stop. Not in this branch.
- **Studio and profile ids:** no listed caller is known to pass them. The loader refuses such a play with a log line until
  a caller is shown to reach it.
- **Callers keep their chain:** Browse and Discover now also reach Apple Music through the single loader (burned still first). Collection rows and YouTube search
  keep `coordinator.play`. Browse's Apple Music-first chain is the lead's decision (phase 2), not the original design.
- **Caller choice in one place:** `CallerPolicy.callersKeepTheQueue` (SingleRules.swift) and `SetlistPlayer.startFromCaller`.
  Keeps the queue by default; with no set running, both policies play the song as a one-song set (`playNow` needs a set).
- **Caller feedback:** a failed single records `singleFailure` (song id and reason) once, and the next start clears it. The
  collection row shows its spinner while `singleLoadingSongId` is its song, and its alert from `singleFailure` (`feedback: .row`).
  Browse, Discover and YouTube search get the deck notice (`feedback: .notice`). A superseded or cancelled single records nothing.
  Not covered: a failed one-song set (no set running) reports nothing, because it goes through `play([it])`, not the single.
- **Black-only:** checked at the caller and once inside `playSingle`.

Conclusion: a small single loader is possible without playCurrent. It calls the same primitives (`coordinator.play`,
`playLocalFile`, `burns.localURLForPlayback`, `handOffCardToAppleMusic`, `beginStartWindow`) and returns `loaded`,
`failed` or `cancelled`. The pieces to extract from playCurrent
are the edition decision for the burn lookup and the segment end boundary; both go into shared functions that playCurrent
and the loader call. playCurrent itself is not changed in phase 1. History is settled (see Decisions): a single counts once.

## Build phases

Each phase is its own commit (or commits) with its tests. Review (review-display READY) before the next phase.
Phases run on branch `feat/play-single` (from `integ-yt-b2`). `fix/now-playing-single` is kept as it was.

1. **Core, no caller moved.** `playSingle(_:startMs:)` with capture, exit hold, cancel, `silenceAllLanes()`
   (folds `stopNonEngineLanes()` in), `singleTask` and `singleToken`, the start timeout, the end and the three
   failure signals, clearing a single, Next / previous / pause / play while one is set, `onIdlePlay` /
   `reclaimFromStrayMusicKit` / `NowPlayingPanel:266`, automatic callers returning early, and adopt ignoring a
   single that `playSingle` set. Tests for all of it, including the 16 pairings, and the gain test: a leveled DJ row, then a
   single, then the next row, with DJ Mode on and off; the trim gain (`levelTrimGainDb`, to be checked in `NowPlayingDSP`
   before writing) is 0 during the single and correct for the row after it. Adopt's own detection stays as
   it is, so the app behaves as before until phase 2.
2. **Move the callers** in the Callers table to `playSingle`. Adopt's detection becomes the logged safety net
   and no longer creates a single for those callers. Studio preview flag.
3. **Remaining readers:** Siri like, `currentSongId` / `currentRecTarget`, the command line, the widget, CarPlay
   Up Next's observer and snapshot (including `interruptingSingle`), and the Apple Music card.
4. **Position capture** in `persistSession`, and relaunch.

`playNow` (`SP:2231`) is the set's own path and stays as it is. If it creates a single in some case, that is a
finding to show the lead before any change.

## Phase 5 (separate, last): DSP engage for singles

Status: **not started, shelved.** Read at commit `0af3ca79`. Why: the audit found that engaging the DSP for a single
touches about seven coordinated areas (engage/disengage, `mixEngaged` guards, `onReachedEnd` routing, `levelingWanted`,
`applyDJLeveling`, `djAnalysisLanded`, and the clear paths), so the lead stopped it and ships phases 1–4 alone. Phase 5
is not on the branch.

Cheaper idea to look at later: lower the single only through the player's own volume, with no DSP. Note: `stemKey`
exists on `fix/clean-only-stream` but not on this branch. It is required there on engage, so it matters at merge time.

Conditions (lead and review-display), for when it is picked up:

- A single may engage the DSP for stem lock, FX lock or leveling only when the single's row is a local file (streamed
  singles cannot be leveled or locked, as today).
- The single does not set `mixEngaged`.
- `onReachedEnd` goes to the single's exit, not to the set's next row.
- Every clear calls `dsp.disengage()` and `resetControls()`, whether or not `mixEngaged` is set.
- `djAnalysisLanded` must know about the single, so a late analysis result does not apply to the wrong row.
- Test: a single at −6 dB, then a row with DJ off and FX Lock on; `levelTrimGainDb == 0` after the row starts.

## Phase 1c-i: what is in place (state, guards, transport; no load, no callers)

Line numbers are at the commit that adds this section, in `apple/PocketDJ/Playback/SetlistPlayer.swift`.

- **State and clear path:** `interruptingSingle` (:151), `singleCapture`, `singleToken`, `singleTask`; `isSingleActive`,
  `captureForSingle` (keeps the first capture), `endSingle` (token advance, cancel task, supersede, `silenceAllLanes()`,
  then clears state: silence runs while the guards still see a single), `clearSingleIfActive` (:5563). DEBUG seams sit in
  the same block.
- **Guards (one line each, `if isSingleActive { return }`, or `return false` for the Bool functions):**
  - `reclaimFromStrayMusicKit` :564 (the stray-MusicKit reclaim, `onStrayPlay`)
  - `adoptNowPlayingIfJumped` :5356
  - `handleEnded` :5606, `handleFailed` :5648, `handleAppleMusicEnded` :5668, `handleYouTubeEnded` :5706,
    `handleAppleMusicRestarted` :5736
  - `advanceToNext` :5756 (after the glide and natural-end flags are consumed, so no stale flags)
  - `startPlayCurrent` :6114 and `playCurrent` :6143 (the in-flight load also clears `startQueued`)
  - `resumeFromHold` :6639, `startCurrent` :6671 (▶, idle play, the panel and the CLI)
  - The live backstop calls `advanceToNext`, and the stall closures reach `advanceToNext` or `startPlayCurrent`,
    so they are covered at those points.
  - `hopToOnDeviceRow` :6061 (the stall hop; it reorders the queue, so it returns `false` first),
    `djAdvanceAtFadeStart` :3801 (after `djSkipPending` is consumed; `index += 1`), `seekAlbumFile` :5277 (in its first
    guard), `reapplySessionGatesToUpcoming` :1457 (the held-row move is skipped while a single is set).
- **Clears, each placed AFTER every refusal and before the first state change (a refused or no-op tap leaves the single
  playing):**
  - `play(_:)` :1141, after the empty-list guard, the black-only wait and the Backseat redirect
  - `stop()` :1675, first line. `stop()` has no refusal and no redirect, so it always clears
  - `jumpToUpcoming` :2197, after the stale-uid guard, `navRefuses` and the redirect
  - `playNow` :2227, after `isRunning` and the redirect
  - `jumpToPlayed` :2264, after the stale-uid guard, `navRefuses` and the redirect
- **Transport:** `skipNext` :1749 and `skipPrevious` :1762 call `singleTransport`, which ends the single and applies
  `SingleRules` (`applySingleOutcome`): `playing` starts the row, `paused`/`held` lands the row held, `finish` stops, and an
  empty queue on wrap is finish. Pause and play are unchanged in 1c-i: they act on the active lane.
  `singleTransport` calls `noteUserTransport()` first, so Next and Previous count as listener actions
  (`listenerActionSeq`, cascade reset, stall episode end) as they do without a single.
- **Shared wrap:** `wrapRepeatAllToTop()` :5788 is the repeat-all wrap (index 0, `dropUnplayedSmartRecs(all: true)`,
  shuffle reshuffle with the smart replan). `advanceToNext` and a single's `.wrapToFirstRow` both call it; behaviour
  of `advanceToNext` is unchanged.
- **Outcome landing:** `applySingleOutcome` sets `waitingForLive = false` when it moves the set onto a row.
- **Queue and index writers, checked (1c-i):**
  - Guarded: `hopToOnDeviceRow`, `djAdvanceAtFadeStart`, `seekAlbumFile`, the held-row move in `reapplySessionGatesToUpcoming`.
  - Launch-only: `restore(from:)` :6542 (sets queue and index at launch, before any single can exist).
  - Upcoming rows only, index untouched: `replaceUpcoming` :2055, `setUserNext` :3354, `applyUpcomingOrder` :4246 (the
    smart window after `index`), `replaceUpcomingSegment` :7223, and the insert and append helpers after `index`.
    A single keeps its captured row, so these stay correct; they need no guard.
  - `dropUnplayedSmartRecs` :4280: the tail-only branch (called on a mode change, :1880/:1883) never moves `index`;
    the `all: true` branch moves `index` and runs only from the wrap, after `endSingle`.
  - Replan (`scheduleSmartReplan`, debounced): changes only rows after `index`. No guard.
  - Watchdog and safety buffer: they reach `advanceToNext`, `startPlayCurrent` or `hopToOnDeviceRow`, all covered above.
    Prefetch loads no row and moves no index.
  - Clears (`play`, `stop`, the jumps, `playNow`) run before any of their writes, as listed above.
- **1c-ii items (not started):** the natural-end cascade halt is cleared at a single's start (not at its clear, so a
  single does not hide a halt that is still true); the set's stall tasks are cancelled when a single starts; `endSingle`
  stops the adopt task from reading the cleared single's now-playing (stamp or token); `engageMix` and
  `handOffCurrentToLocal` get guards; AM car/lock ⏭ on an AM single is handled in `handleAppleMusicEnded`.

- **Latches checked (a guard must not skip a re-arm, a flag reset or a latch release):**
  - `adoptNowPlayingIfJumped`: `observeNowPlaying()` re-arms BEFORE the guard (fixed in `f8985776`).
  - `startPlayCurrent`: `djSkipPending = nil` and the one-shot `pendingStartCue` are consumed before the guard.
  - `resumeFromHold`: `blindPlayRequested = true` is set before the guard.
  - `advanceToNext`: `glideOnNextAdvance` and `naturalEndAdvance` are consumed before the guard (`djSkipPending` too).
  - `playCurrent`: the guard clears `startQueued`, as its own first statement does when not cancelled.
  - `handleEnded`, `handleFailed`, `handleAppleMusicEnded`, `handleYouTubeEnded`, `handleAppleMusicRestarted`,
    `reclaimFromStrayMusicKit`, `startCurrent`: no re-arm or latch before the guard.
- **Returning from a single:** the capture stores the row's plays-remaining (`SingleCapture.playsRemaining`). The
  interrupted row gets it back; a following row arms its own count; a playing outcome clears the hold first.

Tests: `SingleStateTests` covers the clear order, the first capture kept, the guards refusing with a single set, Next
finishing the set, a held outcome landing without starting, the empty-queue wrap, a stale uid on both jumps, an empty
play, a refused row (each leaves the single and its lane alone), and one accepted jump that clears it; plus the
repeat-all wrap through an outcome, the waiting-for-live flag cleared by an outcome, Next counting as a listener action,
and a stall hop refused with a single set (queue and index unchanged).

Not in 1c-i: `playSingle`, its load, the start window and timeout, the failure signals, the 16 pairings, the gain test.

## Phase 1c-ii: what is in place (playSingle, loader, lanes, resume)

Line numbers are approximate; re-grep `apple/PocketDJ/Playback/SetlistPlayer.swift`. Parse-checked only, nothing compiled.

- **`playSingle(_:startMs:)`** (after `clearSingleIfActive`, "Now Playing single — playSingle and its loader (1c-ii)"):
  refuses studio ids (`smp_`, `lp_`, `ptn_`, `tk_`) and profile ids with a log line; runs `singleSongMayPlay` with
  `proceed:`; with no set running plays the song as a one-song set; then captures (`captureForSingle`), clears the cascade
  halt (`cascade.reset()`, `pausedByCascade = false`), `exitHoldIfNeeded()`, cancels the row's pending work (play task,
  start queue, generation, stall and live-backstop tasks, start window), sets `interruptingSingle` and the token BEFORE
  `silenceAllLanes()` (so callbacks from the silence find a single and are ignored), then starts `singleTask`.
- **Loader:** `loadSingle` races `attemptSingleLoad` against a start timeout (12 s; DEBUG override
  `singleStartTimeoutOverrideForTests`) in a task group. The first to finish wins. A load that does not win in time is
  "failed before sound". `attemptSingleLoad` plays a burned file with `playLocalFile` (the edition decision, the
  shared-file end boundary, the lead-in, the listener's offset as `atMs:`, and no lock or leveling). Anything else goes
  through `coordinator.play(id:…variant:)`; a chain that wins with no active backend is a failure, and an Apple Music win
  hands the card over (`handOffCardToAppleMusic`).
- **Failure before sound:** `singleFailedBeforeSound` runs `singleTransport(.failedBeforeSound)`: the captured row comes
  back at its saved position, paused stays paused. `singleTransport` now calls `noteUserTransport()` only for Next and
  Previous, so a failure does not reset the cascade.
- **Lane ends while a single is set** (`singleLaneEnded`): `handleEnded`, `handleFailed`, `handleAppleMusicEnded`,
  `handleYouTubeEnded` act only when the lane's song is the single's own (`Item.matches`). Before sound (`singleSounded`
  is set by `handleFirstAudio`), `.neverStarted` / `.failed` resume the row; after sound, a failure or natural end is a
  natural end; an Apple Music `.systemSkip` (car or lock-screen ⏭) is Next.
- **Resume:** `resumeSingle` is used by idle play (`onIdlePlay`), `startCurrent` (▶, which still returns false) and
  `reclaimFromStrayMusicKit`. It leaves a load in flight alone (`singleLoading`), resumes Apple Music, YouTube or the
  engine when one is loaded, and otherwise restarts the single's load from its start.
- **Adopt queued by a change** (`adoptQueuedAfterChange`): `observeNowPlaying` stamps the token and whether a single was
  set when the change is queued. The adopt Task adopts only when neither changed, so a single's own song is never a jump.
  Otherwise it re-arms the observer and returns.
- **Mix and local hand-off:** `engageMix` and `handOffCurrentToLocal` return when a single is set.
- **Remote Next:** `Services/Remote/RemoteCommandExecutor.swift` allows Next while a single is set, even from the last row.
- **Tests (`SingleStateTests`):** the capture and single set by `playSingle`; a studio refusal; a second single replacing
  the first with the first capture kept; a single that never starts (50 ms window) resumes the held row; the 16-pairing
  structure (headless: single set, captured row, queue untouched, for each pair); the gain test is an `XCTSkip` (no DSP in
  the rig). `PlaybackSessionTests.testNonMemberSinglePlaysOverTheSetAndLeavesTheRowAlone` replaces the REPRO: the single
  sounds and the row stays put; the deck check waits for phase 3.

Status of 1c-ii after the review rounds (not compiled yet):
- Built: the rip-failure signal (3 s wait, `singleRipFailed`); resume from the saved position; the timeout counts until
  sound (`waitForSingleArrival`); the token check before any lane starts; hold of a load that arrives while paused or
  route-lost (`singleHoldSilent`); the stray-MusicKit guard (`singleUserPaused`); the toggle during a load; ▶ routed to
  `resumeSingle` from a held set; the Backseat redirect (`redirectedToRemote(.playNow)`); the pure rules in `SingleRules`
  (`isOwnSong`, `loadSucceeded`, `soundedInTime`, `silencesLateLane`).
- Built since: the keep-alive runway during the load (`keepAlive.hold(.start)` in `loadSingle`, released on settle or end);
  every position writer goes through the captured position while a single is set (`persistSession`, `persistSnapshot`);
  one count per play through `PlayCountLedger` on every lane (the return is the same play); the stale win settled by
  `SingleRules.staleWinAction`; a failed or timed-out load after a pause or hold returns the row HELD.
- Not built: no headless test drives a rip return through the real rip lane (the ledger test covers its count). The studio
  and profile set-side test (stub resolvers) is not written: device checklist. Scrobble: no scrobble code exists in the app.
- Device only: which lane sounds; a late loser is audible for a moment on AM, rip and YouTube (no pre-sound hold exists).
- The gain test is headless (`levelingWanted`), not an XCTSkip. The 16 pairings check stop-before-start ordering only.

## Checks still needed (after the code)

- Real-app repro: jump onto a cloud row while a single plays (the cloud-jump test is the unit version).
- Device check: an AM single over a set row, lock screen shows the single's title, artwork and elapsed time; the row's card is gone.
- Repro for the YouTube → burned overlap before its separate fix.

## Phase 3 reader table: what reads the row, and what reads what sounds

Rule: anything that tells the listener what is playing, or acts on "this song" (title, artist, cover, album, song
details, Add to Playlist, favourite, 👍/👎, share, length and progress, play/pause state, BPM and spin, reports shown)
follows what sounds: `SetlistPlayer.nowShowingItem` / `nowShowingSongId`. The Up Next list, the row highlight,
reorder, removal, session save, eviction of the row's own files, the watchdog and the supervisor keep the row.
`SetlistPlayer.currentSongId` stays the interrupted row. Every line below was checked against the 6ca3cd5d diff.

| Where | Reads | Decision | Why |
|---|---|---|---|
| `Playback/SetlistPlayer.swift:235-239` | `nowShowingItem`, `nowShowingSongId` | new | the single while one is set, else the row |
| `Views/NowPlayingPanel.swift:714` | deck `currentItem` (used at 649–837: record, art, spin, progress, title, Add to Playlist, detail, reports shown) | moved | what sounds |
| `Views/NowPlayingPanel.swift:980` | mini bar `current` | moved | title and artist of what sounds |
| `Views/NowPlayingPanel.swift:1166` | seek access `item` and `songKey` (`index\|id`) | moved | length and progress; the key changes when the single starts |
| `Views/NowPlayingPanel.swift:263` | "▶ ignored: start in flight" log | kept | the row being started |
| `Views/NowPlayingMixPanel.swift:62` | Stems obtainable (`currentSongId`) | moved | stems on the song that sounds |
| `Views/RecFeedbackControls.swift:119` | 👍/👎 target | moved | the verdict is on what sounds |
| `Views/TVRootView.swift:450` | TV `current` | moved | what sounds |
| `Views/JukeboxView.swift:340` | jukebox strip | moved | what sounds |
| `Jukebox/JukeboxStore.swift:419` | jukebox state (on air, position) | moved | what sounds |
| `Services/CLI/CLIControlBackendLive.swift:117` | CLI `nowPlaying()` song | moved | what sounds; `upNext` (`dropFirst(index+1)`) kept on the row |
| `Services/Remote/RemoteCommandExecutor.swift:200-203` | state title, artist | moved | what sounds; `remaining` and `next` (the row after the interrupted one, Up Next's meaning) kept on the row |
| `Intents/IntentServices.swift:567` | `currentRecTarget` (widget and CarPlay 👍/👎, Siri like) | moved | what sounds |
| `Intents/IntentServices+Siri.swift:23` | Siri "this song" | moved | what sounds |
| `Intents/IntentServices+Siri.swift:28-35` | `songEntity(id:)` | added nowShowingItem lookup | a non-catalog single must resolve for Siri add "this song" |
| `CarPlay/CarPlayScene.swift:1150-1156` | Up Next observation | added `nowShowingSongId` to the tracked reads | a single starting or ending refreshes the list |
| `Intents/IntentServices+Siri.swift:42, 91`, `Intents/NowPlayingSiriContext.swift:15`, `Intents/SiriEntities.swift:203` | inherit `currentSongId()` | inherit | they read the Siri "this song" above |
| `CarPlay/CarPlayModel.swift:191` | `nowPlaying()` (the pinned current track) | moved | what sounds |
| `CarPlay/CarPlayModel.swift:200` | `currentSongId()` (favorite, verdict, Up Next mark, snapshot songId) | moved | what sounds |
| `CarPlay/CarPlayModel.swift:55` | `resumableSession()` "Continue" row | kept | a held session resumes the row |
| `CarPlay/CarPlayModel.swift:208-226` | snapshot `index`, `rows`, Up Next | kept (index, rows); songId inherits 200 | the list is the row's |
| `PocketDJApp.swift:184` | play-history context | moved | the play is what sounded |
| `PocketDJApp.swift:1232-1233` | eviction protection: the row's ids | kept | the row's own files stay protected |
| `PocketDJApp.swift:1235` | eviction protection: the sounding ids | added | the single's file is open |
| `PocketDJApp.swift:1529` | DisplayWatch model | moved | the deck shows what sounds |
| `Playback/WidgetSync.swift:202-203` | observation | added 203 | a single starting or ending republishes |
| `Playback/WidgetSync.swift:260` | widget `currentBase` title and song | moved | `interruptingSingle ?? row` |
| `Support/DiagSnapshots.swift:62-63` | `currentSongId` (row) and `soundingSongId` | both logged | the row and what sounds |
| `Support/DiagRedactor.swift:100` | redaction list | added `setlist.soundingSongId` | same handling as the row's id |
| `Playback/PlaybackWatchdog.swift:165` | `p.songId = setlist.currentSongId` | kept, no change | per instruction; no fault found on reading, not traced in full |
| `Playback/PlaybackSupervisor.swift:186` | `p.songId = setlist.currentSongId` | kept, no change | per instruction; same note |
| `Browse/QueueBuilderState.swift:260` | queue builder current row | kept | the builder edits the set's rows |
| `Remote/RemoteWire.swift:140`, `Remote/RemotePlaybackTarget.swift:61, 91, 199`, `Remote/RemoteSessionController.swift:659, 902, 1018` | the SharePlay and remote snapshot of the row | kept; the session is not changed by a single | A single is this device's own (`RemoteSessionController.reconcileLocal`, `isSingleActive` gate). While it sounds: no command is sent from `observeLocalChanges`, the reconcile applies nothing to the target, and incoming session state is stored. The host's heartbeat and `.advanced` come from the session model, never from the single. On the host, `seedModelFromLocalPlayer` seeds from the SET's state (`setPlayback`). When the single ends, the speaker re-baselines once and then reconciles once; a listener end (a jump, a new set, Stop) keeps the pre-single baseline so the change is reported. The wire is unchanged: the snapshot still carries the queue row, and remote listeners still hear that row's title, so a remote listener's title is the row's while a single sounds on the host. Scope: a single on a device that plays audio never changes the session. A controller has no singles: its tap is a session playNow (`SetlistPlayer.playSingle` redirect, kept; test `testAControllersSingleIsOneSessionPlayNowAndNoLocalSingle`). A single that starts and ends between two ticks is caught by `SetlistPlayer.singleEdgeSeq` (bumped at every start and end). |
| `Playback/SetlistPlayer.swift` (internal) | `queue[index]` / `currentSongId` in the set's own logic | kept | the row, by design |

SetlistPlayer internal reads, by function (line numbers at 6ca3cd5d; all kept, the set's own logic):

- Start, stall, watchdog, route: `singleLoadingSongId` 166, `currentSongId` 231, `nowShowingItem` 237, `reclaimFromStrayMusicKit` 635, `handleRouteLost` 763, `readyRowAvailable` 890, `armStartStall` 979, `sleep` 1004, 1018, `escalateStalledStart` 1086, 1090, `supervisorRetryInPlace` 1101, `watchdogHeal` 1122, `play` 1274, 1280, `rowPlayable` 1477.
- Skip, seek, queue: `skipNext` 1830, `skipPrevious` 1859, `upcomingUid` 2042, `isReplaceablePosition` 2099, `replaceableUpcomingRows` 2116–2118, `albumRun` 5211, `glideInSameFile` 5287, 5295, `jumpInSameFile` 5311, 5315, `seekAlbumFile` 5371, 5376, `best` 5411, `adoptNowPlayingIfJumped` 5480, 5484, 5485, 5507.
- Mix, stem lock, FX lock, DJ: `currentTrackMixable` 2370–2383, `engageMix` 2408, `stemLockIndicator` 2614, 2634, 2678, 2681, `applyStemLockOnTrackStart` 2705, `applyLocksOnTrackStart` 2753, `fxLockIndicator` 2791, 2811, `effectControlsChangedByUser` 2848, `fxLockDidEngage` 2866, `applyFXLockOnTrackStart` 2878, `prefetchStepFinished` 2909, 2913, `replanPrefetch` 2958, `setMixMode` 3103, `mixModeIndicator` 3132, `handOffCurrentToLocal` 3208, `revertFailedHandOff` 3316, 3319, `retryOwedHandOff` 3342, `setDJMode` 3472, `djCurrentInAlbumRun` 3610, 3612, `djAlbumLinked` 3621, `applyDJOnTrackStart` 3643, `wireDJHooks` 3686, `djMakeTransition` 3769, `djSkipMix` 3834, 3839, 3861, `refuse` 3905, 3912, `djIncomingEngaged` 3949, 3950, `djIncomingFailed` 3976, `applyDJLeveling` 4059, `djAnalyze` 4107, `djScheduleAnalysis` 4147, 4148, 4160, `djAnalysisLanded` 4181, 4187, `djRowFixed` 4250, `djReplan` 4300, `smartRowFixed` 4440, `row` 4473, `acceptSmartRec` 4543–4546, `growingStreamFinished` 4756, 4757, `growingFallBack` 4796, 4797, `noteBufferStreamProgress` 4825, 4826, 4834, 4838, 4839, 4843, `engageGrowingFromStream` 4877. Open: the three lock and mode indicators (`stemLockIndicator`, `fxLockIndicator`, `mixModeIndicator`) still describe the row while a single sounds. Stems, FX and Mix are not engaged for a single until phase 5 decides it.
- Hand-offs, Apple Music, playback start and end: `amHandOffCopyKindForTests` 4987, `appleMusicHandOffReady` 5013, `handOffFromAppleMusic` 5025, `handleMediaServicesReset` 5142, `captureForSingle` 5600, `backToCaptured` 5972, `handleEnded` 6081, 6085, `handleFailed` 6123, 6125, `handleAppleMusicEnded` 6150, 6154, 6156, `failed` 6196, 6198, `handleAppleMusicRestarted` 6226, `advanceToNext` 6288, `userWait` 6418, `waited` 6442–6457, `hopToOnDeviceRow` 6523, 6526, `played` 6598, `resumeAtMs` 6611, 6617, 6626, `playCurrent` 6671, 6695, `startedLocal` 6919, `cursor` 7103, `startCurrent` 7182, `currentDurationMs` 7372, `isRestartOfCurrent` 7390, `noteAdvanceAway` 7403, `positionTick` 7431 (phase 4 owns skipping position sampling while a single is set), `endRipWindowSession` 7494, `addAudibleSeconds` 7553, `haltCascade` 7744, `handleAppleMusicInterrupted` 7770, 7771.

Known gaps found on review of 6ca3cd5d (review-display; line numbers from that commit, not re-traced here):

- `NowPlayingMixPanel.swift:410` shows `editionSubstituteNote` (the "Clean/Explicit edition" chip) under the single's title while the row's note is set. It must follow the sounding item.
- `currentTrackMixable` and `mixAvailable` also gate the deck panel and platter. With an Apple Music single over a hand-off-ready Apple Music row, a scratch says it needs a downloaded copy. Stays open until phase 5.
- `State/PocketRunStore.swift:400` pairs the row's run plan with `currentEventId()`, which is the single's event. A single past 90% counts the row as done and can trim one tail row early.
- `NowPlayingPanel` played / Up Next and `Views/TVRootView.swift:522` (`queueSection`): while a single sounds, the interrupted row appears in neither list and not in the header.
- A queue edit made on this device during a single is NOT a gap: adds, removes and moves are queue edits, not playback. They
  are sent while the single plays (`observeQueueEdits`, `RemoteSessionController`), comparing the queue only (generation and
  upcoming rows, never position, play state or current row), and they survive the return.
- The remote wire row is misclassified: position and playing state are the single's, not only the title. See `RemoteSessionController` 928, 1071, 763, 909 (remote review, open for team-lead).

## Next during a single, and the return to the set (Remote session)

- A single on a device in a shared session is this device's own. Next and Previous end it and REJOIN the session: nothing
  is sent. `singleTransport` ends the single without bumping `listenerEndedSingleSeq`, so Next never reaches the session as a
  skip. Outside a session, Next behaves as designed.
- A queue-row jump and a new set during a single are session actions: they end the single through `clearSingleIfActive`
  (which bumps `listenerEndedSingleSeq`) and send once.
- The return is a HELD landing. While this device is a speaker in an active session, `SetlistPlayer.singleReturnsHeld` is
  true (set by `RemoteSessionController.syncSingleReturnMode`, cleared on leave). Every single exit (natural end, failure,
  Next, Previous) then goes through `SingleRules.outcome(returnsHeld:sessionPaused:)`: target is the interrupted row at its
  position, state `.held` (or `.paused` when the session is paused). If the interrupted row is gone, the set holds on the
  continue-from row. Nothing loads or sounds, so Next never starts a row other than the session's. An empty queue still
  calls `stop()`; `stop()` does not send to the session from this path. `applySingleOutcome` `.held`/`.paused` sets
  `pendingResumeMs` and the row is held.
- The controller then takes its baseline from that settled held state, and one reconcile sets row, position and play state.
  Its own play and seek are recorded as its own (`pendingSeekMs`, `lastPlayApply`), so a slow landing of that load is not
  read as a listener seek. No wait, no timeout (`singleReturnSettleMs` removed).
- A press (pause, Next, row tap) made between the single's end and the finished rejoin is sent once and not reverted: the
  baseline is taken at the moment the single ends, so a later press shows as a change against it.
- Stop is LOCAL. There is no stop command on the wire (`Remote/RemoteWire.swift`), so a listener's Stop, including Stop
  during a single, sends nothing. After a Stop the device stays stopped while the session plays on: the reconcile restarts
  it only when the session's current row differs from the row it holds (`play`, `RemoteSessionController.swift` reconcile
  row branch), and a play-state change never restarts it (the ▶/⏸ branch requires `isRunning`). Nothing here depends on a
  single; it is today's behaviour.
- The return baseline is taken at the landing: `SetlistPlayer.remoteSingleWillEnd` runs first in `endSingle` (queue edits
  made during the single are sent then), and `remoteSingleDidLand` runs last in `applySingleOutcome`, after the landing's own
  user transition. The controller's baseline is the state at that point, so a press before it belongs to the single and a
  press after it reaches the session once.
- Becoming a controller ends a single silently (`RemoteSessionController.silenceLocalAudio`, `endSingleSilently`): no
  command, no row start. The row is then held by the controller's silence. Taking the speaker role back reconciles normally.
- A pause on a single is the single's own: a listener end (a jump, a new set) takes the play intent, repeat and shuffle as they
  are now, so no `.setPlaying` is sent with it. A tap on the row that was next is sent as `.jumpTo` of that row, never
  `.advanced` from the pre-single row (`baselineFromBeforeSingle`).
- Accepted: a PAUSED single keeps this device silent for the session until the listener acts (presses ▶ on the single, or
  ends it). The session plays on without it.
- Held exits: a natural end, failure, Next or Previous in a shared session lands held (see "Next during a single, and the return to the set"). A controller's silent end holds the row at the captured position.

- Tests (`RemoteSessionTests`): Next sends nothing and rejoins; a jump during a single is sent once; a natural end with a slow
  load sends no seek; a load that never lands still rejoins; the session advancing during a single rejoins on the new row. The
  double (`InMemoryRemoteTarget.singleEnds(loading:moveTo:userMove:byListener:)` and `finishLoad()`) keeps the load until the test
  lands it. Not compiled or run.

## Device checklist (Levi's phone, not headless)

Headless tests cover ordering, state and token rules. These need a real device:

- Remote session, speaker: a single that ends naturally (and one ended by Next) returns to the session's row held, with no sound and no seek on the other devices; a slow cellular load on the return makes no seek.
- Remote session, speaker: a queue add during a single shows on the session on the other devices, once, and survives the return.
- Remote: a paused single on a speaker stays silent for the session until you press ▶ on it or end it (accepted).
- Remote: a speaker that becomes a controller ends its single silently; taking the speaker role back plays the session.
- Remote: pause the single, then jump in the queue: the session gets the jump only, no pause.

- Apple Music single over a set row: the single actually sounds, the set row stays silent, and the AM card appears.
- YouTube single over a set row: the web view loads and plays; the set row is stopped.
- Rip-streamed single: the stream is audible, and a failed rip ends the single within about 3 s with the row back.
- Burned single over a burned row: audible, and the row's audio stops first.
- Audible output: no overlap between the row and the single during the switch.
- Pause during a slow load: the single arrives silent; ▶ starts it.
- Route loss (speaker off) during a load: the single arrives silent on the phone.
- Lock screen / CarPlay ▶ after a stray MusicKit play: a paused single is not resumed.
- A late loser: whether it is silenced before sound or only after it starts (AM, rip and YouTube cannot be held before sound).
- Studio and profile rows as the set's row under a single: device only (the set side needs studioResolve/profileResolve).
- An engaged DJ mix under a single: the audible trim and its ramp are device only (see the gain test, which is headless).
- A return on a rip or burned row: the play count and history entry on the device (the ledger tests cover the count itself).
- A late load after Next (not only after the timeout), with the set sounding again: device only; headless covers the timeout case.
- Caller one-song set with no set running: a failed row tap shows the row's alert, and a failed Browse or Discover tap shows the deck notice. The spinner clears once the row is audible. Headless tests cover the spinner, not the failure branch.
- Clean-only collection row, no set running, Prefer explicit on, song with an explicit variant: it plays the clean cut. The burned copy path is device only.
- Legacy base burn (no edition-suffixed file) under Prefer explicit, offline, no set running: the burned file plays (device only; the ladder tests cover the lookup).
- Browse or Discover single, Prefer explicit on: the explicit cut plays with no set running (headless covers the stamp, not the audio).
- Same-song second tap from Browse or Discover on Apple Music and on YouTube: pauses or resumes. The YouTube toggle has no headless test.
- Every mounted row showing the song id alerts on a failure, including a row that Browse started (known gap, accepted).
- Tap-unreachable hop (a tapped row that cannot be reached, with a ready buffer): the failure notice replaces "playing from your seed" on the deck. Check the notice text is the one shown.
- No-set YouTube caller start: the row's spinner ends once the YouTube lane accepts the start; no headless test drives this lane (it needs the web player).
- Phase 3, device: Up Next refreshes when a single starts and ends over the same row (CarPlayScene observation, no headless seam); Siri "this song" names a non-catalog single (songEntity); the DisplayWatch model shows no mismatch while a single sounds on the deck.
- No-set YouTube video that refuses after the lane accepted it: no failure is reported to the caller (the mark was cleared at accept). Device only.
- Phase 3 readers on the device: the lock screen, widget and CarPlay Now Playing show the single's title while it sounds, and the set's row returns on the single's end. The Siri "this song" and the widget 👍/👎 act on the single's song.
- Caller one-song set on Apple Music that MusicKit accepts but never sounds: the row spinner stays until the never-started verdict, then the failure is shown once and the set ends. Pausing before sound keeps the spinner (as a single's does); pausing after sound shows ▶. Device only: the AM verdict path (handleAppleMusicEnded) is not headless.

## Late audio: what stops a superseded load, per lane

A single's load can finish after the window ended it, or after Next replaced it. The rule: a late load never starts audio
(the token check comes before every lane start), and a late load that already started a lane is stopped by its own
play, and only while that lane still plays its song. `supersedePendingPlay` only bumps a token; it stops nothing.

| Lane | Before it starts | After it starts (late win) | Protects the newer lane by |
|---|---|---|---|
| Local burned (`playLocalFile`) | token check, `SetlistPlayer.attemptSingleLoad` (~:5714); the start is synchronous | not async, so no late start | — |
| Cloud chain (AM, rip, YouTube) via `coordinator.play` | token check before `coordinator.play` (~:5734) and the provider's own `Task.isCancelled` checks (`RipServerPlaybackProvider.swift:82`, `AppleMusicPlaybackProvider.swift:769`) | `PlaybackCoordinator.play` returns at the superseded guard (`PlaybackCoordinator.swift:300`); `stopStaleWin` (:373) stops AM, YouTube or the rip engine | song check: AM `nowPlaying?.songId`, YouTube `songId`, rip `RipServerPlaybackProvider.stopIfPlayingSong` (:26) |
| Rip stream on the engine | as above | as above; `player.stop()` only while `rips.nowPlaying` is still the song | a newer item on the engine changes `rips.nowPlaying`, so no stop |
| Engaged DJ mix | the mix is ended by `silenceAllLanes` (SetlistPlayer, endMixEngagement) when the single starts | a late rip stream under an engaged mix is stopped by the same engine stop; DEVICE ONLY (the DSP has its own engine) | as the rip engine |

Headless: none of the cloud-lane stops can be driven in the test rig (the providers are real). Device checklist: a single
replaced by Next while its AM or rip load is in flight, then the set's row plays; exactly one song must sound.
