# DJ Mode, tending the vibe: project plan

Status: **plan, 2027-01-01.** Design: `np-dj-vibe.md` (section numbers below refer to it).
Each stage ships to TestFlight alone. No stage depends on a later one. No time estimates, by request.

## Rules for every stage

- **Branch first**, one worktree per stage, off `main`. Push before any deploy.
- **One writer at a time in `NowPlayingDSP.swift` and in the DJ part of `SetlistPlayer.swift`.** Stages that
  touch them are in one lane (the audio lane) and run in order.
- **Tests must be proven**: break the code on purpose and see the new test fail, then restore. Async tests
  wait on the asserted condition, never a fixed sleep. Check the test count is not zero.
- **Verify at the committed tip**, then ship TestFlight (never two ships at once), then ears on a device.
- **Graph docs**: any stage that changes the graph updates `mix-audio-graph.md` (and the SVG if the Mix deck
  changes; it does not here) in the same branch.
- **Who**: larger stages are implemented by Sonnet and reviewed by Opus. Small fixes and performance fixes
  are implemented by Haiku and reviewed by Sonnet.
- **Off switch**: every sound-changing stage lands behind its `DJModeSettings` field, so a bad build is
  cured by a switch, not a revert.

## Work already under way, and how this fits around it

| | Work | Where | Touches | Rule for this plan |
|---|---|---|---|---|
| (a) | Apple TV launch fix | `fix/tv-launch-fx-types` (done, in test) | tvOS launch | No overlap. |
| (b) | Effect types (LP/HP/BP, compressor and reverb types) in the Now Playing mixer and the TV mixer | `feat/fx-types-locks`, this worktree, uncommitted | `NowPlayingDSP` (`applyEffect`, `setEffectVariant`, `ControlState`, the tail's `applyTail`), `FXLock.swift`, `NowPlayingMixPanel`, `PerformanceLog`, a few lines of `SetlistPlayer` | **The audio lane does not start until (b) is merged to `main`.** Stage 1 adds `effectVariant` to nothing; it reads the tail's `ControlState` as (b) leaves it. |
| (c) | Lock behaviour | same branch | `SetlistPlayer` lock functions, `StemLock.swift`, `FXLock.swift` | Proposed split, to confirm with whoever holds (c): **(c) owns the locks outside a transition** (clean start on stems at a plain track start §6.2, the Apple Music touch rule §6.4, remembering the locks §6.5). **This plan owns the locks inside a transition** (§6.1, §6.3). If (c) does not take one of its three, it becomes stage 1a here. Either way the audio lane starts after (c) merges. |
| (d) | DJ / Mix / Black artists / Clean buttons on Apple TV and CarPlay | `feat/tv-carplay-modes` | `CarPlayModel`, `CarPlayScene`, `TVRootView`, `ListeningFilters`, `ListeningFilterChips` | No file overlap with any stage here. Stage 9 depends on it. Turning DJ Mode on for tvOS (`mixModeSupported`) belongs to (d); what DJ does there belongs to stage 9. |
| | Shadow DJ stages B–D | designed (`shadow-dj.md`), A is built | `SongParts`, `PerformanceStore` | Stage 2 here **is** Shadow stage B (one song map for both). Whoever picks up Shadow C/D starts from it. |

## Public 1.0.6, Monday 2027-01-04

**Should be in it** (when reviewed, green at the committed tip, and checked on a device by the freeze):
(a) the Apple TV launch fix; (b) effect types; (d) the TV and CarPlay buttons; from (c), only the parts whose
tests are proven and that Levi has heard on a phone.

**Should not be in it**: anything from this plan that changes what a transition sounds like. That is stages
1, 3, 4, 5, 6, 7 and 8. Reasons: the stem tail is new code in the most delicate file three days before a
public release; constant loudness needs ears on real music; leaving early changes how every DJ session feels.
The log-only stage 2 also stays out: it adds background decoding with nothing for a public user to gain.

So **1.0.6 carries nothing from this plan.** Stage 1 goes to TestFlight as soon as (b) and (c) are on `main`,
and rides the next weekly public release once Levi has driven with it. If Levi wants stage 1 in 1.0.6, that
is decision 9 in the design; the condition would be a locked-phone and CarPlay drive on the exact build.

## Lanes

```
 audio lane (one at a time):   (b)+(c) merged → 1 → 4 → 5 → 6
 data lane:                    2 → 3 → 7          (2 can start now: new files only)
 server lane:                  2b                 (can start now: no app release)
 planner lane:                 8a → 8b → 8c       (8a can start now: DJSetPlanner + a new file)
 surfaces:                     (d) merged → 9
 later:                        10
 joins:  4 needs 2 (stem power).  7 needs 4 and 2b.  8c needs 4.  3 needs nothing from the audio lane.
```

## Stages

### Stage 1. The locks hold through a DJ transition

The first stage, and useful alone: with vocals off, a DJ transition now happens and stays instrumental.

- **Goal**: `beginDJTransition` stops declining `"stems-muted"`. The tail deck carries the outgoing on its
  stems at the lock's gains. The incoming starts on its stems, at the lock's gains, from its first sample
  when the enabled parts are on disk. The fade is still today's equal-power crossfade. FX Lock: the carried
  effects are on the incoming before it sounds; a texture never changes a locked effect. (§4.1, §4.2, §6.1, §6.3)
- **Files**: `NowPlayingDSP.swift` (`TailDeck` stem players, `beginDJTransition`, `djStartFade`, `applyTail`,
  `retireTail` / `disposeTail`, `engage(startOnStems:)`, the hand-back `beginDJReturn`), `SetlistPlayer.swift`
  (`djMakeTransition`, `djIncoming`, `djAdvanceAtFadeStart`, `djIncomingEngaged`), `mix-audio-graph.md`.
- **Tests that fail if it breaks** (`DJStemLockBlendTests`, on captured samples):
  - a muted-vocals outgoing begins a transition (returns nil, not `"stems-muted"`); `testMutedStemsDecline`
    is rewritten to expect that;
  - with a tone only in the vocals stem of both songs, that tone's level at the output stays under the
    noise floor from before the transition to after it (no leak on either song);
  - the main → stem-tail move is inaudible: no step over 0.5 dB and no gap across the 60 ms cross;
  - the four tail stems start on one sample frame;
  - every node the tail attached is detached after the fade (`attachedNodeCountForTesting` returns to base);
  - pause, seek, skip and a stem-pad touch mid-transition (the existing tail tests, run with stems);
  - a locked effect's strength is unchanged by a texture sweep on the same effect;
  - `"stems streaming"` still declines; an incoming with no stems on disk still starts on the full mix.
- **Platforms**: iOS, iPadOS, macOS, visionOS. tvOS compiles it but has no DJ Mode yet.
- **Depends on**: (b) and (c) merged.
- **Device and ears**: the device probe of §4.3 belongs to this stage, because it introduces the extra stem
  players: 50 transitions on each of Levi's phones (locked, and on CarPlay) with the stream phone and the
  main phone named in the findings, and a Mac. Ears: vocals off across ten transitions, no voice heard.
- **Who**: Sonnet implements, Opus reviews.

### Stage 1a. Locks outside a transition (only if (c) does not take them)

- **Goal**: a locked song starts on its stems when the enabled parts are on disk (§6.2); a carrying lock is a
  standing touch on Apple Music rows (§6.4, needs decision 1); the locks are remembered (§6.5, decision 2);
  the `stemlock leak` log line.
- **Files**: `SetlistPlayer.swift` (`applyStemLockOnTrackStart`, `applyFXLockOnTrackStart`, `engageMix`, the
  Apple Music start path, `resetStemLock` / `resetFXLock`), `StemLock.swift`, `FXLock.swift`, `NPModeMemory`.
- **Tests**: the vocal-tone test of stage 1 at a plain track start; first audio is reported at once (no
  dead-air regression in `DeadAirMeter`); parts not on disk still start on the full mix with no wait; an
  Apple Music row with a ready copy and a carrying lock starts local, and with no lock starts on Apple Music;
  a new `play` keeps the lock, the lock button clears it; the snapshot round-trips.
- **Platforms**: all five, tvOS included. **Depends on**: decisions 1 and 2.
- **Device**: Apple Music rows cannot be driven headlessly; Levi's phone, with a ripped Apple Music song.
- **Who**: Sonnet implements, Opus reviews.

### Stage 2. The song map, log only

- **Goal**: build `SongMap` for the rows in the DJ window: vocal spans and end, chorus starts, bar and phrase
  lines, stem power. Nothing uses it yet. One `[dj] map song=… vocalEnd=… chorus=n bars=y trust=…` line per
  song, so coverage on Levi's own library is known before any sound depends on it. (§5.1, §3.2)
- **Files** (all new, plus two hooks): `Playback/SongMap.swift`, `Playback/SongMapBuilder.swift`,
  `Playback/StemPowerMeter.swift`, a cache beside `AudioAnalysisCache`; `AudioAnalysisScheduler` (one more job
  kind); `BurnStore` (fetch the timed-lyrics sidecar next to the beat grid).
- **Tests** (`SongMapBuilderTests`, pure, on synthetic words and envelopes; no real song text in fixtures):
  - a word list with a repeated block gives chorus starts at the block starts, in order;
  - under 40 words and no envelope gives no vocal end;
  - envelope and words 6 s apart: the vocal end is not trusted;
  - chorus starts snap to a bar line only when the grid is steady and confident;
  - nothing in the encoded map contains a word of text (a test greps the JSON);
  - stem power shares of four known-level noises come back within 0.5 dB;
  - a corrupt sidecar costs that song's map only.
- **Platforms**: all; pure code. **Depends on**: nothing. Can start now.
- **Device**: one session on Levi's phone with remote telemetry on; read the `map` lines and compare ten
  songs by ear against the reported vocal end and second chorus.
- **Who**: Sonnet implements, Opus reviews.

### Stage 2b. Beat grids for vinyl cuts (server)

- **Goal**: the 7,367 vinyl rips have no beat grid; the 6,206 with a per-song cut can get one. Run the
  existing grid analysis over the cuts and write `beatgrid`, `firstDownbeatMs`, `steady`, `tempoConfidence`
  into the manifest the way digital rips have them. (§2.5)
- **Files**: `scripts/analyze-rip.mjs`, `scripts/reindex-cloud-analysis.mjs`, `scripts/fold-cloud-analysis.mjs`.
  No app code.
- **Tests**: the fold never writes a grid without `analysisVersion`; a song with `realignedAt` newer than its
  grid is re-analysed; the manifest is written fail-closed (the existing manifest-safety tests stay green);
  a dry run prints counts before any write.
- **Depends on**: nothing. **Ears**: spot-check ten vinyl songs' downbeats in the Mix tab's beat pulse.
- **Who**: Haiku implements, Sonnet reviews (a small change to existing scripts; the run itself is an
  operation, batched so the rip farm is not starved).

### Stage 3. Leave after the singing ends

- **Goal**: the exit moves to the end of the singing, at most 45 s before the audible end, with today's
  crossfade. Smart Shuffle stops reading a shortened play as a skip. (§1.3, §5.2, §5.4)
- **Files**: `Playback/RidePlanner.swift` (new), `SetlistPlayer.swift` (`applyDJSoundEnd`,
  `applyDJOnTrackStart`, the rip-ahead remaining time in `djReplan`), `SmartShuffleSession.swift` (planned
  span on the event), `PlayHistoryStore` (`djCut`), the scrubber's exit tick, `MixingSettingsView`
  ("Leave songs early"), `DJMode.swift` (`DJModeSettings.leaveEarly`).
- **Tests** (`RidePlannerTests` pure; `DJModeTests` additions):
  - the exit is never earlier than 45 s before the audible end, for any map (property test);
  - no trusted vocal end gives exactly today's exit;
  - next-up pick, liked song, touched song, first listen, repeat, album run, next row not local: each rides
    to the end (table-driven);
  - a song heard from entry to planned exit produces a `complete` signal, not `skip`;
  - the transition finishes before the exit on the real DSP (the existing "finishes before the silence"
    test, with a map);
  - scrubbing back past the entry, or touching a control, cancels the early exit;
  - rip ahead plans on the exit, and the early exit is dropped when the next row would not be ready.
- **Platforms**: iOS, iPadOS, macOS, visionOS. **Depends on**: stage 2. Not on the audio lane.
- **Ears**: one evening of DJ Mode; does any song feel cut off? The `[dj] exit=` lines name each one.
- **Who**: Sonnet implements, Opus reviews. The scrubber tick alone: Haiku implements, Sonnet reviews.

### Stage 4. The stem swap, at constant loudness

- **Goal**: the blend itself, for end-of-song transitions: `BlendSchedule`, `BlendPlanner`, `BlendLoudness`,
  and the DSP conducting per-part gains from the audio clock. Kinds `stemSwap` and `crossfade` only; rungs 1,
  3 and 4. (§2, §3, §4.2, §4.5)
- **Files**: `Playback/BlendSchedule.swift`, `Playback/BlendLoudness.swift` (new, pure);
  `NowPlayingDSP.swift` (`DJTransition.blend`, `djTick`'s fade case, the makeup on `levelTrim` and the tail
  EQ, `captureOutputForTesting`, the rule-3 watchdog); `SetlistPlayer.swift` (`djMakeTransition` builds
  `BlendInputs`, `armDJ` lead); `AutoTransition.swift` (a blend-length plan); `MixingSettingsView`
  ("Stem blends"); `mix-audio-graph.md`.
- **Tests**:
  - `BlendScheduleTests` (pure, property-based over kinds, lengths, fits and locks): the six rules of §2.3;
  - `BlendRenderTests` (pure render): every 400 ms block within ±1.0 dB of the reference; no 100 ms block
    more than 6 dB under it; with and without a vocals-off lock;
  - `BlendEngineLoudnessTests` (real engine, tap before the limiter): ±1.5 dB over 3 s windows, ±2.5 dB over
    400 ms blocks, no zero run over 10 ms; the correlated worst case stays within +3 dB and under −1 dBFS;
    the limiter is idle; today's crossfade measured as the baseline;
  - the two bass stems (a 60 Hz tone in each) are never both audible for more than one beat, measured at the
    output; the same for the two vocals with no overlap at all;
  - a main actor stalled for 400 ms mid-blend (a test seam) lands on the right gains on its next tick;
  - a tail stem that fails mid-blend falls to the crossfade gains with no gap;
  - leveling plus makeup never exceeds +6 dB;
  - `.far` tempo and `.clash` key pairs get the schedules of §2.4 (table-driven).
- **Platforms**: iOS, iPadOS, macOS, visionOS. **Depends on**: stage 1 (the stem tail), stage 2 (stem power).
- **Device and ears**: this is the stage that most needs ears. Twenty blends on real pairs Levi picks: same
  key and tempo, a tempo gap, a key clash, a rap into a ballad. Two questions each: did the volume move, did
  two basslines or two singers collide. Locked phone, AirPods, car.
- **Who**: Sonnet implements, Opus reviews. Opus also reviews the measured numbers, not only the code.

### Stage 5. The skip blend

- **Goal**: ⏭ starts a stem blend at the next bar line; ⏭ during a blend hurries it instead of being
  ignored; lock screen, CarPlay, widget and remote ⏭ are the fast blend. (§7)
- **Files**: `BlendSchedule.swift` (`hurried`), `SetlistPlayer.swift` (`djSkipMix`, `isSkipBlending`),
  `NowPlayingDSP.swift` (`djSkipDuringPreRoll`, a new `djHurryBlend`), `AutoTransition.immediatePlan`.
- **Tests**: a hurried schedule still satisfies all six rules from its current beat; ⏭ mid-blend leaves the
  old song silent within two bars and is still one skip for `SkipTracker` and the signals; a second ⏭ mixes
  out of the new song; the fast path is 2 bars on rung 1 and today's 5 s on rungs 2–3; the loudness tests of
  stage 4 on a skip blend; the existing skip tests (`repeat-one overridden`, `non-local next = immediate`).
- **Platforms**: iOS, iPadOS, macOS, visionOS. **Depends on**: stage 4.
- **Device**: CarPlay and the lock screen cannot be tested headlessly. A drive: skip five times in a row.
- **Who**: Sonnet implements, Opus reviews.

### Stage 6. No stems: the EQ bass swap, and stems fetched for blends

- **Goal**: rung 2 and rung 1b, so a song without stems on disk still gets a bass swap; and with DJ Mode on
  the prefetcher fetches the next row's stems, so rung 1 is reached more often. (§4.4)
- **Files**: `NowPlayingDSP.swift` (`levelTrim`'s band as the low shelf, the tail EQ's second band),
  `BlendSchedule.swift` (`bassSwapEQ`, the one-sided schedules), `NowPlayingPrefetch.swift` (DJ stem steps in
  `plan`), `SetlistPlayer.swift` (prefetch input), `MixingSettingsView` (cellular switch), `mix-audio-graph.md`.
- **Tests**: with a 60 Hz tone in both full mixes, the two are never both within 12 dB of full for more than
  one beat; the loudness tests at rung 2 (tolerance ±2.0 dB over 3 s, since full mixes are not modelled per
  part); the shelf is flat (0 dB) outside a blend, on both EQs; prefetch order is song, then drums, bass,
  vocals, other; nothing on cellular with the switch off, nothing in Low Data Mode; a vocals-off lock's order
  still wins; thermal-serious skips rung 1.
- **Platforms**: iOS, iPadOS, macOS, visionOS. **Depends on**: stage 4.
- **Ears**: ten blends with stems deleted (Storage ▸ delete stems), against ten with them.
- **Who**: Sonnet implements, Opus reviews. The prefetch order change alone: Haiku implements, Sonnet reviews.

### Stage 7. Enter at the second chorus

- **Goal**: the entry of §5.3, with its five-part confidence rule and its limits, and the entry tick on the
  scrubber.
- **Files**: `RidePlanner.swift` (`entry`), `SetlistPlayer.swift` (`djMakeTransition`: `DJIncoming.startSeconds`
  from the plan; ⏮ restarts at the top), `MixingSettingsView` ("Jump into songs"), `DJMode.swift`.
- **Tests**: each of the five confidence conditions missing gives the top (table-driven); the entry is on a
  bar line and the chorus lands on `vocalSwapBeat` within one beat; never twice in a row, at most one in
  four over any window of a seeded 200-song run; never on the next-up pick, a first listen, the first song,
  an album run or a repeat; ⏮ goes to 0:00; the incoming's verse vocal (a tone in the vocals stem before the
  chorus) is not heard during the lead-in; the play counts once; the signal fraction uses the planned span.
- **Platforms**: iOS, iPadOS, macOS, visionOS. **Depends on**: stages 4 and 2; 2b makes it reach vinyl.
- **Ears**: Levi lists ten songs where he knows the second chorus; the build must land on it for those it
  claims, and stay at the top for the rest. Then one evening with the switch on.
- **Who**: Sonnet implements, Opus reviews.

### Stage 8. Tending the vibe

Three parts, each shippable.

**8a. The energy and mood arc.** `VibeArc.swift` (new), `DJSetPlanner.swift` (`Features`, `State`, `score`,
the band step following the arc), `SetlistPlayer.djCandidate`. Tests (`DJSetPlannerTests` additions, pure):
energy rises through a build and falls through a release on a seeded pool; a pool with no timbre and no tags
orders exactly as today (the old tests stay green untouched); the next-up pick, album runs and fixed rows do
not move; artist spacing holds; an old `State` snapshot decodes; rip-ahead readiness still outranks the
score. Depends on nothing; can start now. Sonnet implements, Opus reviews.

**8b. Reading the room.** `RoomRead.swift` (new), `VolumeWatch` (new, iOS and iPadOS), `SetlistPlayer`
(`djReplan`, the `.room` replan reason), `PerformanceStore` (a read of recent transitions),
`MixingSettingsView` ("Read the room"). Tests: two skips in a build turn the arc; a like lifts similar songs
and never drops a row; volume up holds the peak one more song; `exitHabitSeconds` is the most-held bucket and
never a mean (values 10, 10, 40 give 10, not 20); under 8 plays gives nil; signals decay and reset with the
Smart Shuffle session; switch off = 8a exactly. Depends on 8a. Device: system volume cannot be driven in the
simulator. Sonnet implements, Opus reviews.

**8c. Variety.** `BlendPlanner.choose` with `drumBridge`, `vocalRide`, `breakdownDrop`; `State.recentKinds`.
Tests: no kind three times in a row over a seeded 500-transition run; a texture on at most one blend in
three; each new kind passes the six rules and the loudness tests of stage 4; length follows the arc phase;
the same seed gives the same choices. Depends on stage 4. Ears: an hour of DJ Mode; does it sound like a
formula? Sonnet implements, Opus reviews.

- **Platforms**: iOS, iPadOS, macOS, visionOS (and tvOS once stage 9 lands; the planner is pure).

### Stage 9. Apple TV and CarPlay

- **Goal**: DJ Mode on Apple TV at rung 3 (crossfade, leveling, the planner, the locks of stage 1), then
  rungs 1–2 after the device probe passes on the TV models in use. CarPlay: the Modes rows drive the same
  `SetlistPlayer` calls; ⏭ is the fast blend. (§4.3, §7)
- **Files**: `SetlistPlayer.mixModeSupported` and what hangs on it (with (d)), a per-device-class rung cap
  beside `DJModeSettings`, `TVRootView` (status line), `CarPlayModel`.
- **Tests**: on tvOS the rung cap holds whatever the settings say; a synced session restores DJ on a TV
  without stems being assumed; `CarPlayModel` toggles reach `setDJMode`; the command layer's skip is the fast
  blend. CarPlay UI itself is not headless-testable.
- **Depends on**: (d) merged, stage 1. Stem blends on TV also need stages 4 and 6 and decision 8.
- **Device**: an Apple TV (the probe, and purged-storage behaviour) and a car.
- **Who**: Sonnet implements, Opus reviews.

### Stage 10. The Shadow takes the blend (later)

- **Goal**: Shadow DJ stages C and D use `SongMap` for their parts, and a learned exit, length and kind
  become a preference passed to `RidePlanner` and `BlendPlanner.choose`. Always a value the listener really
  used, never an average. Levi's two habits (pitch down with tempo up for high voices; drums and bass out,
  back at a chorus or bridge) are that program's acceptance cases and are not hard-coded here.
- **Depends on**: stages 2, 4 and 8b, and Shadow stage C. Planned in `shadow-dj.md`; listed so nobody builds
  a second song map or a second transition chooser.

## What needs Levi

| When | What |
|---|---|
| Before stage 1a (or before (c) finishes) | Decisions 1 and 2: the lock as the Apple Music touch; locks remembered. |
| Before stage 3 ships | Decisions 4 and 7: leave early on by default; a shortened play is a play. |
| Before stage 6 ships | Decision 6: stems on cellular. |
| Before stage 7 ships | Decision 3: how often the second-chorus entry may happen. |
| Before stage 9's stem blends | Decision 8: stem blends on Apple TV. |
| Now | Decision 9: nothing from this plan in 1.0.6 (recommended). Decision 5: what to do when vocals are off and stems are not downloaded. |
| Every sound-changing stage | Ears on the exact TestFlight build, with remote telemetry on, naming the device. |

With no answer, each stage proceeds on the design's default and says so in its TestFlight note.

## Risks, and what catches them

| Risk | Caught by |
|---|---|
| Eight stem players glitch on a locked phone | The stage 1 device probe, before any blend exists. Fallback: rung 2. |
| Bar lines are wrong (`beatsPerBar` is assumed 4; downbeats come from one analyser) | `GridTrust`; swaps that land on a wrong bar are still on a beat. Stage 2's log shows how often bars are trusted. |
| Whisper word times are off or invented | Rule 2 is enforced on gains, not on word times; the vocal end needs the stem to agree. |
| The volume moves on real music though the noise tests pass | Stage 4's ears step; `makeup` is in the `[dj]` log for every blend. |
| Shortened plays poison Smart Shuffle and recs | Fixed in the same stage that shortens them (3). |
| The machine's early exits teach the Shadow | Recorded as `automated` (stage 3 test). |
| Vinyl never gets bar lines | Stage 2b; until then vinyl blends are beat-aligned, and never enter at a chorus. |
| Collision in `NowPlayingDSP.swift` | One audio lane, started only after (b) and (c) merge. |
