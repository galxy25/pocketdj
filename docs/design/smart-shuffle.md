# Smart Shuffle

Status: implemented on branch `feat/smart-shuffle` (iOS + Android). Not merged, not pushed.

## 1. Goal and non-goals

Goal: a third shuffle state that orders the not-yet-played tail so a queue feels like a DJ-curated listen instead of a random draw: artists and albums are spaced out, neighbours flow (tempo, key, energy, sentiment, genre), songs not heard lately come first, the order adapts to what the listener skips or finishes in this sitting, and, for playlists and Pockets, an occasional recommendation is sprinkled in.

Non-goals: no change to what is in a collection; no server component; no new persisted schema version (additive optionals only); not wired into the Mix auto-mix path; Pocket Wheel runs (`pwr_` plans) never offer it.

## 2. Modes

`ShuffleMode` = off | shuffle | smart, persisted token `off|shuffle|smart`. The Now Playing button cycles off -> shuffle -> smart -> off; where smart is unavailable (Pocket Wheel run, remote mirror) it cycles off <-> shuffle. The legacy boolean `shuffleEnabled` is still written (true for shuffle and smart) and a snapshot with only the boolean restores as plain shuffle. Boolean surfaces (lock screen, widget, voice, CarPlay/Auto buttons) turn shuffle ON as the sticky last-chosen mode (`lastShuffleMode`) and OFF as off.

## 3. Pure core: `SmartShuffle.order`

Input: context (already played / current rows, used only at the seam), upcoming rows, rec pool, session signals, config, `nowMs`, `seed`. Output: new order of uids, inserted rec uids, dropped rec uids. Deterministic for a given input.

Jitter: `unit(SplitMix64(seed ^ fnv1a(songId)))` in [0,1). FNV-1a 64 over the UTF-8 song id (vectors for "" and "a" are unit-tested on both platforms).

Score of a candidate row:

    base = wJitter*jitter + wFresh*(1 - recency) - wSkipHistory*skips/(plays+skips+2)
         + wSession*affinity - wOrder*rank/n

`recency` is 1 for a song played just now decaying to 0 over the freshness window; `rank/n` keeps a mild bias toward the original order. `flow(prev, cand)` in [0,1] = tempo .35 + key .25 + energy .20 + sentiment .10 + genre .10, each term neutral (0.5) when either side is unknown (so an all-null queue still shuffles). Tempo folds half/double time into [80,160). Key uses Camelot adjacency.

Placement is greedy with lookahead 32: at each slot the best-scoring candidate among the next 32 eligible rows wins, using `base + wFlow*flow(prev, cand)`.

Spacing: artist spacing (default 4) and album spacing (default 3) are hard constraints inside the lookahead. A relaxation ladder drops them in order (album, then artist distance down to 1) only when no candidate is eligible. Urgency rule: an artist at exactly `artistSpacing` distance (album at `albumSpacing+1`) is pulled forward so the window is not wasted. Feasibility rule: an artist holding at least ceil(remaining/2) of the remaining rows is placed now, so a majority artist is interleaved rather than stranded at the tail with adjacent plays.

Fixed rows (a rip in flight, DJ-pinned, etc.) keep their slot; the plan fills the free slots around them.

Repair pass: the greedy pass can still end a tail with two of one artist / album inside the spacing window. After placement a bounded swap pass moves any movable row that is inside another's window to the nearest slot where the weighted violation count strictly drops (fixed slot rows, the left context and the right context never move). A set the spacing can satisfy therefore ends clean; an infeasible set only improves. Left context is `max(artistSpacing-1, albumSpacing)` rows (current included); the right context is the first rows past the planned window (a 500-row skip window ends mid-queue), so the window end is spaced against what follows.

## 4. Recs sprinkle

Only on full plans (mode change, new play, repeat-all wrap) and only for playlist and pocket origins. Defaults: one rec every 5 source rows (`recEvery`, 3..10 in settings), lead-in 3 (never before slot 3), at most 30, never adjacent, never a song whose base id (edition variant stripped) is already in the queue, never twice. Candidates come from the For You crate for the origin, minus recs the user rejected. A rec whose session affinity is at or below -0.4 is dropped (also from an already-seated rec row). Rec rows are flagged `smartRec` (excluded from row equality), shown with a "Recommended" badge, and can be accepted (adds to the origin, flag cleared, counts as a like) or rejected (removed, counts as a dislike). Skip re-plans cover only the next 500 rows and never add recs. A sprinkled rec checks artist AND album spacing against the rows before it and the source rows right after it. Candidates also exclude every row of the run (history included), not just the planned window. A rec that is already in the queue keeps its place on a re-plan (same count of source rows before it; it slides at most 3 rows later only to dodge a same-artist / same-album neighbour) and is never dropped for want of a seat; only a negative affinity drops it.

## 5. Session signals

A listening session (`SmartShuffleSession`: id, startedAtMs, lastActiveAtMs, placeId, seed, capped event list of 200) is owned by the controller. Events: strength from the play outcome: skipped under 15 percent = -1, skipped under 50 percent = -0.6, 50 to 90 percent = 0 (ignored), 90 percent or more (or natural end) = +0.5; like = +1, dislike = -1. Pause, backgrounding and restart emit nothing (SkipTracker < 50 percent rule, one verdict per play).

Affinity of a candidate = clamp(sum over events of strength * similarity * 0.5^(age/halfLife), -1, 1), halfLife 30 minutes. Similarity is 1 for a shared artist, else a blend of tempo, key, genre (and sentiment) closeness, counted only at or above `minSim` 0.5.

Expiry: idle for 30 minutes resets; a new place resets only when both place ids are non-nil and differ (a nil place, e.g. travelling, never resets; a nil session place adopts the first known one). Clock and place are injected seams. The seed is fixed for a session so re-plans are stable; a new play, mode change or wrap takes a fresh salt.

## 6. Integration (queue, re-plan, persistence)

The sequencer owns the queue; the controller owns the session; a driver/hook bridges them. A plan is computed off the main thread from a snapshot of rows, then applied through a uid-verified window re-order (`applyUpcomingOrder`; DJ mode's `applyDJOrder` is a wrapper over it): the apply is refused if the queue is not exactly what was planned from, a uid is duplicated or missing, a fixed slot moves, or the range touches the playing row. A refused plan is retried at most twice. Played and current rows never move; every source row appears exactly once.

Triggers: mode set to smart (immediate, debounce 0), new smart play, repeat-all wrap (drops unplayed recs, fresh seed), and debounced (about 1 s) after skip/listen/like/dislike outcomes. Turning off restores the pre-shuffle order and drops unplayed recs; plain shuffle also drops them. A repeat-all wrap drops every rec whatever the mode is by then (a played rec never replays as a source row).

A FULL plan (mode / play / wrap) is never downgraded: while it debounces or RUNS, a skip/listen outcome that cancels it re-schedules with the full reason. A plan records the cursor it was planned at; if the cursor moved while it ran (a jump with no outcome to cancel it) the plan is dropped and re-planned, and the sequencer additionally refuses any window that starts at or before the playing row. Going back (previous) holds the song you left as the next-up pick so the per-track re-plan cannot file it away; other mid-queue drags remain planner material by design (only the next slot is the listener's). The listening session's idle clock advances only while audio is actually playing (not on paused ticks).

Durable snapshot: additive optionals `shuffleMode`, `smartShuffle` (session; the UInt64 seed is a bare JSON number so values at or above 2^63 round-trip across platforms) and per-row `smartRec`; no schema bump. Restore is held (no audio, no plan armed); the session is adopted only if the mode is smart and it has not idled out.

## 7. Entry points and settings

Smart Shuffle appears in the Now Playing cycle, playlist/pocket/album/artist/For You play menus, source playlists, Siri/App Intents, CarPlay / Android Auto collection nodes, tvOS set card. Settings (Playback): recommendations on/off, rec cadence, artist spacing, album spacing.

## 8. Platform parity

| Aspect | iOS (apple/) | Android (android/) |
| --- | --- | --- |
| Core | `Playback/SmartShuffle/SmartShuffle.swift` | `playback/shuffle/SmartShuffle.kt` |
| Mode | `ShuffleMode.swift` | `ShuffleMode.kt` |
| Session + signals | `SmartShuffleSession.swift` | `SmartShuffleSignals.kt` |
| Controller | `SmartShuffleController.swift` (@MainActor) | `SmartShuffleController.kt` (+ `SmartShuffleDriver.kt`, `SmartShuffleWiring.kt`) |
| Settings | `SmartShuffleSettings.swift`, SettingsStore | `SmartShuffleSettings.kt`, AppSettingsStore |
| Queue | `SetlistPlayer` | `SetlistSequencer` |
| Outcome tap | `SkipTracker.onOutcome` | `PlayOutcomeListener` / `SkipTracker.onVerdict` |
| Like tap | `FavoritesStore.onUserFavorite` | `favorites.onChanged` |
| Rec verdict tap | `RecFeedbackStore.onVerdict` | `RecFeedbackStore.onVerdict` |
| Durable | `PlaybackSessionStore` | `SessionSnapshot` / `SnapshotExtras` |
| Tests | `SmartShuffleTests`, `...SignalsTests`, `...SequencerTests` | `SmartShuffleTest`, `...SignalsTest`, `...DriverTest` |

## 9. Deviations and known gaps

- A plain one-shot Shuffle play leaves the live mode off; only a smart play sets it.
- Recs are sprinkled for playlist and pocket origins only; the cached `similarSongs` rec source is not used.
- Recs only on full plans; skip re-plans never add them.
- tvOS: the cycle button is on the set card only.
- Not wired into Mix auto-mix.
- Android persists the session in the snapshot regardless of mode (iOS only when smart); restore adopts it only when smart.
- Android Auto / media buttons reuse the shuffle-on icon with a "Smart shuffle" label (no sparkle icon).
- Android fixed-row check assumes `transitioning=false` (the DSP graph is not built just for it).
- Android recs need the For You stores to be built; otherwise no recs.
- Android Up Next "Remove" on a rec row records a dislike; swipe-remove is a plain remove.

## 10. Verification

iOS and Android unit tests cover: permutation, spacing (artist, album, majority artist), determinism, null-feature queues, freshness, flow, half/double tempo, recs cadence/uniqueness/lead-in/dedupe/negative-affinity drop, fixed slots, 26k-row performance, strengths, half-life, expiry, session JSON round trip, tail re-shaping, mode cycle, uid-verified re-plan, snapshot round trip, legacy restore, outcome tap, controller reset rules. Not verified: on-device behaviour, UI, CarPlay/Auto, widgets, macOS/tvOS/visionOS builds, Android instrumented tests.
