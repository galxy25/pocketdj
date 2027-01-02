# DJ Mode: tending the vibe

Status: **design, 2027-01-01. Nothing built.** Plan: `np-dj-vibe-plan.md`.
Builds on `np-dj-mode.md` (what exists), `mix-audio-graph.md` (the graph), `shadow-dj.md` (learning from
the listener), `np-filters.md` (Black artists / Clean). Code is named by function, not line: other work is
editing the same Swift files.

Levi, 2027-01-01:

> like a dj would do, not just playing a playlist one after the other ... but dj'ing, actually tending the vibe

> for dj mode it should do more of a skip blend where the gain output is consistent with a cross fade so you
> can bring in the drums and bass of the next track and/or other, and drop those out of the current track
> just keeping the vocal, but like we skip past silence it's important that the dj keeps the music both
> always playing but not changing volumes

> for dj mode its okay to end a song like up to 45 seconds early and jump into the second chorus of a song

> what i expect for effect lock is whatever effects i have are the base effects and dont get reset each
> song, same for stem lock: both having stems, and if i disable vocals because i just want an instrumental
> background audio it should stay locked

## 0. What exists, measured today

### 0.1 The code

| Piece | Today |
|---|---|
| `DJSetPlanner.plan` | Orders the next 40 rows. Tempo waves in 10 BPM bands (3 songs minimum), pockets of 3–4 on genre / year / collections, key closeness, artist spacing, rip-ahead readiness. **No energy, no mood, no listener feedback, no say in how long a song plays or how it is mixed.** |
| `AutoTransition` | Timing (`advancePlan`, `immediatePlan`), tempo and key meet (`glideParams`), one FX texture, beat-phase align, one curve (`equalPowerGains`). |
| `NowPlayingDSP` tail deck | `beginDJTransition` moves the outgoing song to a tail deck that is **one full-mix player**. `djStartFade` engages the incoming on the main chain on its **full mix**. `djTick` runs a 3 s equal-power fade on summed 25 ms ticks. |
| Declines | `beginDJTransition` returns `"stems-muted"` when a stem is muted or a part gain is under 1, and `"stems streaming"` for partial stems. The song then just ends. |
| Locks | `applyStemLockOnTrackStart` always starts on the full mix and crosses to stems later. At a DJ fade, `djAdvanceAtFadeStart` resets controls and re-applies the FX Lock; the Stem Lock is applied only after `djIncomingEngaged`, so the incoming fades in on its full mix. Both locks are skipped when `coordinator.activeBackend == .appleMusic`, even when `appleMusicHandOffReady` is true. Both are cleared by a new `play` and by `stop`. |
| Leveling | `LoudnessLeveling` −14 LUFS, clamp −12…+6 dB, on `levelTrim.globalGain` (main) and the tail's filter EQ. `masterLimiter` (PeakLimiter) is last. |
| Song edges | `SongAudibleSpan` gives the audible start and end. `NowPlayingDSP.djSoundEnd` shortens `djSecondsLeft`; `DJIncoming.startSeconds` moves the entry. **These two are the hooks for leaving early and entering late.** |
| Room signals | `SkipTracker` (under 50 % played = skip), `SmartShuffleSession` events (skip, listen, like, with decay) used only by Smart Shuffle, and `PerformanceLog` (Shadow DJ stage A: every hand move and how each song was left). DJ Mode reads none of them. |
| Song structure | Nothing on the device. `SongParts.swift` (Shadow DJ stage B) is designed, not built. Timed lyrics are fetched only by the Studio Demuxer. |
| Apple TV | `mixModeSupported` is false on tvOS: no Mix Mode, no DJ Mode. The locks and the DSP do exist there. |

### 0.2 The data (rips manifest and public indexes, read 2027-01-01)

DJ transitions only happen between local files, so the ripped songs are the population that matters: **13,862
rips** (7,367 vinyl, 6,495 digital).

| Data | Where | Coverage | Note |
|---|---|---|---|
| Stems (4 parts, mp3, htdemucs) | `ManifestEntry.stems` | 12,684 rips, 92 % | Median 28.9 MB a set. On the device only once fetched. |
| Timed lyrics (word times) | `ManifestEntry.lyrics` → `TimedLyricsSidecar` | 12,684 rips, 92 % | Whisper-small on the vocals stem. In a 150-song sample, 11 % had under 40 words (instrumental or sparse). |
| Beat grid with bar lines | `ManifestEntry.beatgrid` → `BeatGridSidecar.downbeatsMs` | 6,483 rips, 47 % | **Digital: 6,483 of 6,495. Vinyl: 0 of 7,367.** `beatsPerBar` is always 4 (assumed). `steady` true on 5,080 (37 % of all rips). Median `tempoConfidence` 0.52; a tenth are under 0.12. |
| BPM, key | vinyl index 85 %; on-device `AudioAnalysis` fills the rest | high on vinyl | Apple Music index 1 %, so on-device analysis carries digital. |
| Loudness, audible span | on device, `LoudnessCache` | every analysed local file | |
| Timbre (14 axes; `loud`, `punch`, `busy`, `dynamic` = energy) | `timbre.json` | 92 % of rips (`timbreVersion`); 18 % of the whole catalog | Already loaded for Smart Shuffle (`SmartShuffleController.timbre`). |
| Mood tags | `IndexSong.sentimentKeywords` | vinyl 99 %; nothing for Apple Music or digital files | 11 % of the whole catalog. |
| Song parts, vocal spans, chorus starts, per-stem loudness | nowhere | 0 % | Must be built (§5). |

Two measurements on a random 150-rip sample of the timed lyrics (text compared in memory, never stored):

- **After the last sung word**: median 18 s to the end of the file. 65 % of songs have 10 s or more, 44 % have
  20 s or more, 16 % have 45 s or more.
- **A repeated sung section** (a chorus candidate) was found at least twice in 83 of 150 songs (55 %). The
  second one starts a median **107 s** in (middle half: 74–127 s), about 45 % of the way through the song.

What follows from this:

1. Stems and word times are nearly everywhere. Bar lines are the scarce thing: none on vinyl.
2. Entering at the second chorus costs the listener about 1 min 45 s of that song. It must be rare.
3. Leaving at the end of the singing is cheap (about 18 s) and possible on most songs.

## 1. Tending the vibe over a set

### 1.1 One target, four dimensions

The planner stops steering tempo alone. It steers a **vibe target**, and each song is scored against it.

    // Playback/VibeArc.swift (new, pure)
    struct VibeFacts: Equatable, Sendable {
        var energy: Double?          // 0...1, see below
        var mood: Set<String>        // sentiment tags, lowercased
    }
    struct VibeTarget: Equatable, Sendable {
        var energy: Double           // where the set should be now
        var direction: DJSetPlanner.Direction
        var phase: Phase             // .build, .peak, .release, .rest
    }
    enum VibeArc {
        static func percentiles(_ table: [String: SimilarityFamilies.TimbreVector]) -> [String: Double]
        static func next(_ state: DJSetPlanner.State, room: RoomRead) -> VibeTarget
        static func moodContinuity(_ a: Set<String>, _ b: Set<String>) -> Double?   // Jaccard
    }

- **Energy** is the mean of the timbre axes `loud`, `punch`, `busy`, `dynamic` (the same four Smart Shuffle
  uses in `energyDistance`). Each song's mean is then its percentile rank in the library, because the raw means bunch
  around 0.35. With no timbre vector it is nil and drops out of the score, like every other missing part
  (tempo does not predict it); the song still moves the arc on.
- **The arc** is a wave in energy: build for 4–6 songs, hold the peak for 2–3, release for 2–3, rest for 1–2.
  Lengths are seeded per session (the existing `DJSetPlanner.hash`), so two sessions differ and one session
  replans the same way.
- **Tempo** keeps its 10 BPM bands and the 3-song minimum, but the band now follows the arc: it steps up only
  in `.build`, down only in `.release`. The wave no longer flips on a song count alone.
- **Key** is unchanged (`camelotRelatedness`), and now also decides the blend (§2.4).
- **Mood** is continuity with the last two songs, and a change of mood is preferred at a `.rest`, not at a peak.

`DJSetPlanner.Features` gains `energy` and `mood`. `DJSetPlanner.State` gains `arcPhase`, `arcCount`,
`arcLength`, `energyTarget` and `recentKinds` (the last blend kinds), all optional with defaults, so an old
snapshot decodes and no session is thrown away.

New weights in `DJSetPlanner.score` (still renormalised over the parts that are known):

| Part | Today | New |
|---|---|---|
| Target band | 0.35 | 0.22 |
| BPM closeness | 0.20 | 0.13 |
| Key | 0.20 | 0.15 |
| Pocket (genre, year, collections) | 0.25 | 0.18 |
| Energy fit to the target | none | 0.17 |
| Mood continuity | none | 0.05 |
| Room (likes pull, skips push) | none | 0.10 |

A library with no timbre and no tags scores exactly as today.

### 1.2 Reading the room

    // Playback/RoomRead.swift (new, pure)
    struct RoomRead: Equatable, Sendable {
        var energyBias: Double       // -1...1: wants calmer / wants more
        var exitHabitSeconds: Double?  // how early THIS listener usually leaves a song
    }
    enum RoomReader {
        static func read(events: [SmartShuffleSession.Event], volume: [VolumeMove],
                         habits: [PerformancePlay], nowMs: Double) -> RoomRead
    }

**Dropped in stage 8b**: `impatience` and `warmth`. Nothing read them (the second-chorus jump has no
impatience gate), so the "Raises `impatience` / `warmth`" wording below and in §1.3 is not built. Skips
still turn the arc, and likes and skips still move songs through the session's affinity.

| Signal | Source | Exists? | What it does |
|---|---|---|---|
| Skip, early skip | `SkipTracker` verdicts, already turned into `SmartShuffleSession.Event` | yes | Raises `impatience`. Songs like the skipped one sink (`SmartShuffleSignals.affinity`, reused so both modes learn alike). Two skips inside one build: the arc stops climbing and turns. |
| ♥, 👍, played to the end | same events | yes | Raises `warmth`. Songs like it rise. A liked song is ridden long (§1.3). |
| Volume | in-app Gain: `ListenerMove(.volume)` from `PerformanceLog`. System volume: **not observed today** | partly | Up during a song: `energyBias` up, hold the peak one song longer. Down twice: `energyBias` down, start the release. Needs a new `VolumeWatch` (iOS and iPadOS: `AVAudioSession.outputVolume`; not available on macOS, tvOS or CarPlay, where only the in-app Gain counts). |
| Mixing habits | `PerformanceStore` plays: `TransitionRecord.secondsLeft`, `fadeMs`, `texture` | recorded since Shadow stage A | `exitHabitSeconds` is the **most-held value, never an average**: bucket the listener's own exits in 5 s steps, take the bucket with the most plays, newest play breaks a tie. Needs 8 plays. |
| Hands on the mixer this song | `onListenerMove` | yes | The listener is engaged: ride this song to its end. |

Events decay with the existing 30-minute half-life, and the session resets on idle or a new place, as Smart
Shuffle does. Nothing leaves the device.

### 1.3 Ride it or cut it

    // Playback/RidePlanner.swift (new, pure)
    struct RidePlan: Equatable, Sendable {
        var entryMs: Int;  var entryKind: EntryKind   // .top, .pastSilence, .chorus
        var exitMs: Int;   var exitKind: ExitKind     // .end, .soundEnd, .vocalEnd, .phrase
        var why: String                               // one word for the [dj] log
    }
    enum RidePlanner {
        static func exit(map: SongMap?, audibleEndMs: Int, room: RoomRead, rules: RideRules) -> (ms: Int, kind: ExitKind)
        static func entry(map: SongMap?, audibleStartMs: Int, room: RoomRead, rules: RideRules,
                          recentChorusEntries: Int) -> (ms: Int, kind: EntryKind)
    }

**Ride long** (play to the audible end, enter at the top) when any of these is true: the row is the
listener's next-up pick (`Item.djUserNext`); the song was liked this session; the listener touched the mixer
or raised the volume during it; it is the listener's first play of this song on this profile; the arc is at
`.rest`; repeat is on; the next row is not yet a complete local file.

**Cut early** (leave at the end of the singing, §5) is the default otherwise, because the outro is what a DJ
talks over with the next record.

**Enter late** (second chorus, §5) is the exception, and needs `impatience` above 0.4 or the arc in `.build`.

### 1.4 Never the same move twice

`BlendPlanner.choose` (§2.5) picks the transition kind. It is seeded, and it reads
`State.recentKinds`: the same kind never runs three times in a row, a texture sweep rides at most one blend in
three, and the length follows the arc (short and sharp while building, long while releasing).

### 1.5 What is never touched

- The listener's **next-up pick** never moves, nothing goes ahead of it, it is never entered late and never
  cut early. Album runs, rows with a rip in flight and aged rows stay fixed (`djRowFixed`), as today.
- The planner only **re-orders rows that are in the queue**. It adds nothing. Rows the Black artists or Clean
  filter set aside are not in the queue, so it cannot bring one back, and `djMakeTransition` keeps its
  `mayStartRow` check before every blend. A Clean-locked row blends with its clean edition's stems
  (`DJIncoming.stemKey`), never the explicit ones.
- Rip-ahead readiness still outranks the vibe score: a song that cannot be local in time is not chosen.

### 1.6 Hook points

- `SetlistPlayer.djCandidate` fills `energy` (from the `timbre` table the app already loads) and `mood`.
- `SetlistPlayer.djReplan` builds the `RoomRead` once per replan and passes it to `DJSetPlanner.plan`.
- A skip or a like triggers `scheduleDJReplan(reason: .room)` (new reason, same 1 s debounce).
- `SetlistPlayer.applyDJOnTrackStart` computes the playing song's `RidePlan` and the blend (§2) into the next
  row, and again whenever the next row changes or lands. `applyDJSoundEnd` puts the exit into
  `NowPlayingDSP.djSoundEnd`; `armDJ(lead:)` gets the blend's own length as its lead.

## 2. The blend

### 2.1 Types

    // Playback/BlendSchedule.swift (new, pure, no AVFoundation)
    enum StemPart: String, CaseIterable { case vocals, drums, bass, other }
    enum BlendKind: String, Codable {
        case stemSwap        // drums + bass swap on the one; the old vocal rides the new rhythm
        case drumBridge      // new drums first, bass four bars later
        case vocalRide       // as stemSwap, the old vocal held to its last line
        case breakdownDrop   // old rhythm drops out, new song drops in whole on the one
        case bassSwapEQ      // no stems: low shelves swap, the rest crossfades
        case crossfade       // today's equal-power fade
    }
    enum FadeLaw { case equalPower, linear }     // §3.2
    struct BlendLane: Equatable, Sendable {      // one part of one song
        var points: [(beat: Double, gain: Double)]   // piecewise, gain 0...1
        var law: FadeLaw
        func gain(atBeat: Double) -> Double
    }
    struct BlendSchedule: Equatable, Sendable {
        var kind: BlendKind
        var lengthBeats: Double
        var beatSeconds: Double                  // at the meet tempo
        var barAligned: Bool                     // false: beats are only a time unit
        var out: [StemPart: BlendLane]           // the song leaving
        var inc: [StemPart: BlendLane]           // the song arriving
        var outShelfDb: BlendLane?               // bassSwapEQ only
        var incShelfDb: BlendLane?
        var vocalSwapBeat: Double                // the old vocal is gone, the new one may sing
        func gains(atBeat: Double) -> BlendGains
        func hurried(fromBeat: Double, overBeats: Double) -> BlendSchedule   // a skip during a blend
    }
    struct BlendGains: Equatable { var out: [StemPart: Double]; var inc: [StemPart: Double]
                                   var outShelfDb: Double; var incShelfDb: Double }

    struct BlendInputs: Equatable, Sendable {
        var tempo: TempoFit                      // .locked, .near, .far, .unknown
        var key: KeyFit                          // .compatible, .bendable, .clash, .unknown
        var outGrid: GridTrust; var incGrid: GridTrust   // .bars, .beats, .none
        var outStems: Set<StemPart>; var incStems: Set<StemPart>   // complete on disk
        var outVocalEndBeat: Double?             // beats before the exit the last sung word ends
        var incFirstVocalBeat: Double?           // beats after its entry the incoming first sings
        var outLock: [StemPart: Double]; var incLock: [StemPart: Double]   // §6: 0 = muted
        var lengthBars: Int                      // 2, 4, 8, 16 or 32
    }
    enum BlendPlanner {
        static func eligible(_ i: BlendInputs) -> [BlendKind]
        static func choose(_ i: BlendInputs, arc: VibeTarget, recent: [BlendKind], seed: UInt64) -> BlendKind
        static func schedule(_ kind: BlendKind, _ i: BlendInputs) -> BlendSchedule
    }

The schedule is a pure function of beats. The DSP only asks "what are the gains at beat b".

### 2.2 The default: `stemSwap`, 16 bars

| Bars | Song leaving | Song arriving |
|---|---|---|
| 0, on the downbeat, over one beat | drums and bass out | drums and bass in |
| 0–4 | vocal and other at full, over the new rhythm | |
| 4–12 | other fades out | other fades in (equal power against it) |
| `vocalSwapBeat` (default bar 12; else the bar line after its last sung word) | vocal out over two beats | vocal allowed from the next bar line |
| 16 | silent, tail retired | the whole song, at the lock's base (§6) |

`drumBridge` swaps the drums at bar 0 and the bass at bar 4. `vocalRide` holds the old vocal to the last bar
line before the end. `breakdownDrop` takes the old drums and bass out at bar 0, lets the old vocal and other
ride for 2 bars, then brings the whole new song in on its own downbeat. Shorter lengths scale the table.

### 2.3 Rules every schedule must satisfy (property-tested over all kinds and inputs)

1. **One bassline.** The two bass gains are never both above 0.25 (−12 dB) for longer than one beat.
2. **One lead vocal.** The arriving vocal's gain is 0 until the leaving vocal's gain has reached 0. There is
   no overlap at all, not even a short one.
3. **Never empty.** At every beat at least one of drums, bass or other is at 0.7 or more on one song.
4. **Ends clean.** At `lengthBeats` the leaving song is 0 on every part and the arriving song is at its lock
   base on every part.
5. **Locks multiply, they are never overridden.** A part the lock mutes has gain 0 on both songs at every beat.
6. **Changes land on beats.** Every point is on a beat, and drum, bass and vocal swaps are on bar lines
   when `barAligned`.

Rule 2 is about gains, not about who happens to be singing. It holds even when the word times are wrong.

### 2.4 What tempo and key distance change

**Tempo** (after the existing octave fold in `glideParams`):

| Fit | BPM gap | What plays |
|---|---|---|
| `.locked` | up to 3 % | Both songs at the meet tempo. Any kind, 16–32 bars. |
| `.near` | 3–8 % | Meet in the middle, at most 4 % a side. 8 bars. No `vocalRide` (a stretched solo vocal is the first thing an ear catches). |
| `.far` | over 8 % | The two rhythm sections never sound together: `breakdownDrop` or `crossfade` only. The leaving song is not stretched past 4 %; the arriving song starts at its own tempo. |
| `.unknown` | no BPM on a side | `crossfade`, as today. |

Today's glide can stretch a song by up to √2. Inside a stem blend the cap is 4 % a side, because single parts
are exposed. The old limits stay for `crossfade`.

**Key** (Camelot, `camelotRelatedness`):

| Fit | Meaning | What may overlap across the two songs |
|---|---|---|
| `.compatible` | same, ±1, or relative major/minor | Everything the rules allow: the old vocal over the new bass and other. |
| `.bendable` | one semitone of `glidePitch` on the arriving song makes it compatible | The same, with the bend; the bend eases out in the post-roll as today. |
| `.clash`, `.unknown` | anything else | **Only drums cross.** The new drums come in under the old song; the new bass, other and vocal wait for `vocalSwapBeat`, when every tonal part of the old song leaves together. |

### 2.5 Bar alignment and trust

    enum GridTrust { case bars, beats, none }

- `.bars`: a server grid with `steady == true` and `tempoConfidence ≥ 0.3`. Swaps land on `downbeatsMs`.
- `.beats`: a BPM and a beat phase, but no trusted bar line (every vinyl song today; an on-device
  `BeatDetect` grid). The blend is beat-aligned; "bars" are four beats counted from the blend start.
- `.none`: no BPM. Lengths are seconds; `crossfade` only.

The blend is `barAligned` only when both sides are `.bars`. Today that is at best 37 % of rips and no vinyl.
The plan includes a server job to give vinyl cuts beat grids; it needs no app release.

## 3. Constant loudness

The listener's rule: the music never stops and the volume never moves.

### 3.1 The reference

Each song is leveled to −14 LUFS on its full mix (`LoudnessLeveling`). During a blend the output should stay
on the straight line, in dB, from the leaving song's level to the arriving song's level. With no lock both are
−14 LUFS, so the line is flat. With a lock (say vocals off) each song sits a little under −14, and the line
runs from one to the other. That is what "not changing volumes" means when the base is not the full mix.

### 3.2 The gain law

    // Playback/BlendLoudness.swift (new, pure)
    struct StemPower: Codable, Equatable { var share: [StemPart: Double] }   // each part's share of the song's power, in a window
    enum BlendLoudness {
        static func power(_ g: BlendGains, out: StemPower, inc: StemPower,
                          outLock: [StemPart: Double], incLock: [StemPart: Double]) -> Double
        static func reference(progress: Double, outBase: Double, incBase: Double) -> Double
        static func makeupDb(power: Double, reference: Double, headroomDb: Double) -> Double
        static let makeupRange = -4.0...3.0          // dB
        static let makeupSlewDbPerSecond = 6.0
    }

- **Different songs are uncorrelated: powers add.** A part fading from one song to the other uses equal power
  (`sin` / `cos`), so gA² + gB² = 1.
- **The same audio is correlated: amplitudes add.** Moving a song from its full mix to its own stems, or from
  the main chain to the tail, uses a linear cross (gA + gB = 1), as `StemSync.crossfade` does today.
- **Two kick drums at a matched tempo are partly correlated** in the low band and can add up to 6 dB. That is
  why drums and bass swap in one beat on a bar line and are never layered.
- **The sum is then checked, not assumed.** `power` = Σ over both songs and all parts of
  (schedule gain × lock gain)² × that part's power share. `makeupDb` = 10·log10(reference ÷ power), clamped to
  −4…+3 dB, and slewed at 6 dB/s. It is applied equally to both songs (on `levelTrim.globalGain` and the tail
  EQ's `globalGain`), on top of each song's own leveling.
- **Where the shares come from.** `StemPowerMeter.measure(stems:window:)` decodes each stem over the two
  windows the blend uses (the leaving song's last stretch, the arriving song's entry) and returns each part's
  share. It runs off the main actor when the blend is planned and is cached with the song map. Not measured
  yet: the defaults vocals 0.30, drums 0.30, bass 0.20, other 0.20, and the makeup range is halved.

Because the default kinds always keep one drum part, one bass and one vocal on air, the raw sum is already
close to the reference; the makeup is a correction of a dB or so, not the mechanism.

### 3.3 Limiter headroom

- Leveling already allows up to +6 dB, and `masterLimiter` catches the peaks.
- New rule: **leveling plus makeup is at most +6 dB on a song.** Positive makeup yields first
  (`headroomDb` = 6 − that song's leveling gain).
- The limiter is a safety net, not the gain law. Tests assert it is idle on leveled material (below).

### 3.4 How tests measure it

All on rendered samples, with `LoudnessAnalyzer.Meter` (K-weighted), against the reference line of §3.1.

| Test | Audio | Pass |
|---|---|---|
| Pure render (`BlendRenderTests`): schedule gains applied to buffers in plain Swift, no engine | two sets of four independent shaped-noise stems with known, unequal power shares; every kind, every length, with and without a vocals-off lock | every 400 ms block within **±1.0 dB** of the reference; no 100 ms block more than **6 dB** under it |
| Engine render (`BlendEngineLoudnessTests`): the real `NowPlayingDSP`, a new tap `captureOutputForTesting()` on `mainMixerNode` (before the limiter) | the bundled noise stems (`stem-noise-12s`) as two songs | every 3 s window within **±1.5 dB**; every 400 ms block within **±2.5 dB**; no 100 ms block more than 6 dB under; no run of digital zeros over 10 ms |
| Worst case, correlated | the same stems on both songs, beat-aligned | never more than **+3 dB** over the reference; sample peak at the tap at most −1 dBFS |
| Limiter idle | leveled fixtures with a 12 dB crest | loudness after the limiter within 0.5 dB of before |
| Baseline | today's 3 s `crossfade` through the same meter | recorded, so the new numbers are compared with what ships now |

The wider engine tolerance covers the 25 ms gain steps and scheduling jitter. Real-music listening is a
device step in the plan, not a unit test.

## 4. Audio graph

### 4.1 Topology

No new node types. The tail deck gains four stem players, and two EQs gain a role.

```
 MAIN (built once)
 player + 4 stems → inputMixer → timePitch → scratchMix → comp → filter EQ → reverb → flanger
     → levelTrim (EQ: its one band, bypassed today, becomes the DJ LOW SHELF; globalGain = leveling + makeup) ─┐
                                                                                                             ├→ mainMixerNode → PeakLimiter → out
 TAIL (attached for one transition)                                                                          │
 tailPlayer + 4 TAIL STEM PLAYERS (new) → tailMixer → timePitch → comp
     → filter EQ (2 bands now: the listener's filter, the DJ low shelf; globalGain = boost + leveling + makeup)
     → reverb → flanger ─────────────────────────────────────────────────────────────────────────────────────┘
```

- Per-part gains are each stem player's `volume`, exactly how the main chain mutes and trims stems today.
- `TailDeck` gains `stemPlayers: [StemPart: AVAudioPlayerNode]`, `stemFiles` (its **own** `AVAudioFile`
  opens, never the main chain's), `stemPrime` and `partGain`. `TailDeck.nodes` includes them only when used.
- `DJIncoming` gains `stems: [StemPart: URL]?` and `stemsRelease`. `DJTransition` gains `blend: BlendSchedule?`.
- `NowPlayingDSP.engage` gains `startOnStems: Set<StemPart>?`: load those parts and start the stem voices
  from the first sample, with no full-mix start and no handover. Used by the blend and by the locks (§6).

### 4.2 Sample sync

- **Inside one song**: the four stem players start on one sample frame (`StemSync.startTogether`), each
  scheduled from `StemSync.frame(file, prime:, atSeconds:)` so the mp3 encoder delay is removed. Unchanged.
- **Main → tail, outgoing**: as today, on a shared future host time 120 ms out, with a 60 ms linear cross.
  When the outgoing is on stems, the tail's stem group starts from `stemPlayhead(at:)` and mirrors the main's
  part gains, so the cross is between identical audio. When the outgoing is on its full mix and the blend
  needs stems, the tail starts as stems and the cross is full mix → its own stems, again linear.
- **Between the two songs** there is no sample lock to keep: they are different audio. They are aligned in
  beat phase (`phaseAlignOffset`, a few milliseconds) and each group starts on a host time. The hazard in
  `DJStemLockSilentIncomingTests` (a sample time read off a node whose format just changed) is avoided the
  same way: a group is one-frame accurate inside itself and host-timed against everything else.
- **The conductor follows the audio, not the timer.** Today `djTick` adds up 25 ms ticks. For a 30-second
  blend that drifts whenever the main actor is late. The blend's beat is computed from the tail's render
  clock (`StemSync.voicePlayhead` on the tail, minus the blend's start position, divided by `beatSeconds`).
  A late tick then jumps to the right gains, and a stalled main actor can never leave two basslines on.

### 4.3 CPU and memory

Nothing here is measured yet; the plan's first audio stage measures it on devices before anything ships.

| | Today, in a transition | Stem blend |
|---|---|---|
| mp3 decoders | 2 | up to 8 (two idle full-mix players are not scheduled) |
| Time-pitch units | 2 | 2 (no change: each is after its deck's mixer) |
| Effect chains | 2 | 2 |
| Disk | 2 songs | 2 songs + 2 stem sets, about 58 MB more |
| Memory | streamed from disk | streamed from disk (`scheduleSegment`); expected under 20 MB more |

- **iPhone**: expected fine; the unknowns are eight file readers on a locked phone and the first blend after
  launch. Pass: 50 blends on Levi's phones, locked and on CarPlay, no dropout in the `[dj]` and `dsp` logs.
- **8 GB Mac**: no concern from the graph. The rule "one DSP surface at a time" already keeps the Mix tab and
  Now Playing from running together.
- **Apple TV**: DJ Mode does not exist there yet. When it arrives it starts on the crossfade rung, and stem
  blends are enabled per device class only after the probe passes there. tvOS storage is purgeable, so stems
  are expected to be missing more often and the ladder matters more.
- **Low Power Mode, or thermal state serious or worse**: no stem blends. The ladder starts at the EQ swap.

### 4.4 The ladder

Decided when the blend is planned, checked again in `beginDJTransition`. **Nothing ever waits for a stem.**

| Rung | Needs | What plays |
|---|---|---|
| 1. Stem blend | both songs' needed parts complete on disk, no stem stream in flight, a BPM on both sides, tempo fit not `.unknown`, device allows | §2 |
| 1b. One side has stems | only the leaving song: it drops its drums and bass as the whole new song enters, and its vocal leaves before `incFirstVocalBeat`. Only the arriving song: its drums and bass enter while the leaving song's low shelf comes down; its vocal waits. | a shorter blend (8 bars at most) |
| 2. EQ bass swap | no usable stems, a BPM on both sides | `bassSwapEQ`: on a downbeat the leaving low shelf (200 Hz) goes to −30 dB as the arriving one comes up from −30 dB, over one beat; everything above crossfades at equal power over 4–8 bars. Vocals can overlap here, so the overlap is placed where word times say one side is not singing, and is kept to 4 bars when they cannot say. |
| 3. Crossfade | no BPM, a `.far` pair with no stems, thermal, or any rung above refused at the start | today's transition, unchanged |
| 4. Normal advance | next row not a complete local file, and the other existing declines | today's advance |

The stems get there through the prefetcher, not the blend. With DJ Mode on, `NowPlayingPrefetcher.plan` adds
stem steps for the next row after its whole song: drums, bass, vocals, other (the order the blend needs them),
then the playing song's. Wi-Fi only unless the listener allows cellular; nothing in Low Data Mode. With a
vocals-off lock the existing lock order already applies and wins.

### 4.5 Never dead air

- A rung that cannot start falls to the next one in the same tick. The song never stops to decide.
- A stem player that fails to open, or reaches its end early, hands that song to its full-mix player at the
  same position (linear, 60 ms), and the schedule falls to `crossfade` gains from the current beat.
- If the tail runs out before the blend ends, the arriving song goes to its base gains over one beat.
- A watchdog in the conductor: the output of rule 3 is checked against the gains actually applied; if both
  songs are under −20 dB on every part for 250 ms, the arriving song is brought to base and `[dj] blend-floor`
  is logged. That line is a bug report, and a test asserts it never fires on the fixtures.

## 5. Leaving early and entering at the second chorus

### 5.1 The song map

    // Playback/SongMap.swift (new, pure; it IS Shadow DJ stage B's SongParts, built once for both)
    struct SongMap: Codable, Equatable, Sendable {
        var version: Int
        var lengthMs: Int
        var parts: [SongPart]                 // shadow-dj.md §4: startMs, endMs, label, energy, repeatOf
        var vocalSpans: [Span]                // where a voice is really sounding
        var vocalEndMs: Int?                  // the end of the last span
        var chorusStartsMs: [Int]             // starts of repeated sung sections, in order
        var barLinesMs: [Int]?                // from the grid, when trusted
        var phraseLinesMs: [Int]?             // every 4th and 8th bar line
        var trust: Trust                      // what each answer may be used for
        var stemPower: [String: StemPower]    // per blend window, §3.2
    }
    enum SongMapBuilder {
        static func build(words: [RipsStore.TimedLyricsSidecar.Word]?, grid: RipsStore.BeatGridSidecar?,
                          vocalEnvelope: [Float]?, loudness: [Float]?, audible: SongAudibleSpan?,
                          lengthMs: Int) -> SongMap
    }

Where each answer comes from:

| Question | Data | Coverage today |
|---|---|---|
| Where does the singing end? | `vocalEnvelope`: the vocals stem's level per 100 ms, measured on device when the stem is on disk. The word times are the second opinion. | stems 92 % of rips; words 92 % |
| Where are the choruses? | Repeated runs of words in the timed lyrics, compared in memory. Only times are stored, never text. Confirmed by a loudness rise in the full mix. | a second chorus found in about 55 % of songs |
| Where do phrases start? | `downbeatsMs` of a trusted grid, every 4th and 8th bar. | 37 % of rips; no vinyl until the server job |

The map is built by `AudioAnalysisScheduler` after a song's full pass, keyed and cached like `LoudnessCache`,
and only for rows in the DJ window. The sidecars are fetched with the song (two small JSON files).

### 5.2 Leaving early

The **exit** is the moment the leaving song is fully gone: the end of the blend.

- Default: the first phrase line after `vocalEndMs` plus 4 bars (no grid: `vocalEndMs` + 8 s).
- Never earlier than **45 s before the audible end** (`SongAudibleSpan`). If the outro is longer than that,
  the extra outro plays.
- **Confidence rule**: use `vocalEndMs` only when the stem envelope and the last word agree within 4 s, or
  when one exists and the song has at least 40 words or 20 s of measured voice. Otherwise the exit is the
  audible end, exactly as today.
- Never on a ride-long song (§1.3), an album run, with repeat on, or when the next row is not local.
- If `RoomRead.exitHabitSeconds` exists, it replaces the default, inside the same 45 s cap.

What the listener loses: the instrumental outro after the last sung line, a median of about 18 s, and part of
it is still heard under the new song during the blend. Expected on roughly two songs in three.

### 5.3 Entering at the second chorus

The incoming song's rhythm starts **before** its chorus, and its vocal is held at 0 until the old vocal has
left (rule 2). So the entry is placed to make the chorus land on the vocal swap:

    entry = chorusStartsMs[1] − (vocalSwapBeat × incoming beat length), snapped to a bar line

The listener hears the new drums and bass under the old vocal, then the new chorus arrives on the one.

**Confidence rule, all required** (any miss: enter at the top, as today):

1. At least two repeated sung sections, each 4 s or longer, at least 15 s apart.
2. The incoming grid is `.bars`, and the chorus start is within one beat of a bar line.
3. The vocal envelope rises within one beat of that start (the stem agrees with the words).
4. The second chorus starts between 25 % and 60 % of the song, and at least 60 s of song follow it.
5. The incoming's stems are on disk (its verse vocal must be muted during the lead-in). No stems: the top.

**What the listener loses**: everything before the second chorus: the intro, the first verse and the first
chorus, a median of 1 min 45 s. With an early exit as well, a 3:50 song can play for about 1:45.

**How often**: at most one transition in four, never twice in a row, and only when §1.3 allows it. Never on
the listener's next-up pick, a first listen, an album run, a repeat, or the first song of a session. With the
rules above and today's grids about one song in five qualifies; after the vinyl grids, about one in three.
It has its own switch in Settings ▸ Mixing ("Jump into songs").

### 5.4 Effects on the rest of the app

| Area | Today | With early exit and late entry |
|---|---|---|
| Play counts | `PlayCountLedger`: one play per start | Unchanged: a shortened play is a play. |
| Skips | `SkipTracker` only judges an advance **away**; a DJ advance is `.naturalEnd` | Unchanged: never a skip. |
| **Smart Shuffle signals** | `SmartShuffleSignals.strength` reads a played fraction under 0.5 as a skip | **Would misread every shortened song as skipped.** The fraction must be measured against the planned span (entry to exit), passed with the event. Must ship with §5.2. |
| History | one row per play | Adds a `djCut` flag (like Shadow's edit flag) so History can show it and recs can ignore the length. |
| Shadow DJ (`PerformancePlay`) | `transition.secondsLeft`, `heard` spans | The DJ's own early exit is recorded as `automated`, so the shadow never learns the machine's habit as Levi's. |
| Position and scrubber | real song time | Unchanged and honest: a late entry starts the bar at, say, 1:47. Two small ticks mark the DJ's entry and planned exit. |
| Lyrics | follow the song position | Unchanged; they start mid-song. During a blend the card is already the new song, whose vocal is still silent. |
| Scrubbing back before the entry | n/a | Allowed. It plays what was skipped, and the song is then ridden to its end (the listener touched it). |
| ⏮ | restart | Restarts at the **top**, not at the DJ's entry. |
| Repeat one / count | DJ transition declined | Unchanged: the repeat plays whole, from the top. |
| `DeadAirMeter` | `cause=dj`, first audio at once | Unchanged. The `[dj]` line adds `exit=vocalEnd-31s entry=chorus@107s kind=stemSwap rung=1`. |
| Rip ahead | plans on the time left in the song | Must plan on the time to the **exit**, and an early exit is not taken when the next row would not be ready. |
| Remote / SharePlay | DJ suspended | Unchanged. |

## 6. The locks are the base

The rule, in one line: **the lock is the floor of the mix; the DJ works on top of it and never under it.**
Order of authority (from `shadow-dj.md`, now binding here): the listener's hand > FX Lock and Stem Lock > a DJ
transition > a learned preset > neutral.

### 6.1 Stem Lock through a transition

- `beginDJTransition` no longer declines `"stems-muted"`. The tail carries the outgoing on stems, with the
  lock's mutes and part gains. (`"stems streaming"` stays a decline: partial stems cannot be mirrored.)
- The incoming starts **on its stems, at the lock's gains, from its first sample**
  (`engage(startOnStems:)`), when the lock's enabled parts are on disk.
- In the blend every lane is multiplied by the lock gain (rule 5), and the loudness reference is the locked
  level of each song (§3.1). With vocals off, `vocalRide` is not eligible and `vocalSwapBeat` is ignored.
- `djAdvanceAtFadeStart` applies the Stem Lock in the same turn it applies the FX Lock, before the incoming
  sounds, instead of after `djIncomingEngaged`.

### 6.2 No vocal leak at a song's start

Today a locked song always starts on the full mix and crosses to stems when they buffer. With vocals off that
is a burst of vocal at the top of every song.

- **Enabled parts already on disk** (`BurnStore.stemPartsBurned` covers `StemLockState.enabledParts`):
  `applyStemLockOnTrackStart` engages with `startOnStems`. The files are local, so there is no wait and no
  dead air, and no vocal is ever heard. This is the fix.
- **Not on disk**: the rule "never wait for stems" stands, so something must play. In order:
  1. The prefetcher already fetches the next row's enabled stems right after its song. With DJ Mode on, the
     selector also treats "enabled stems on disk" as readiness when a lock is carrying a mute, so it prefers
     songs that can start clean. The listener's next-up pick is exempt.
  2. Otherwise the full mix plays and crosses over as today. The indicator says so, and the log gets
     `stemlock leak song=… ms=…`. Leak seconds per session is a number to drive to zero, like dead air.

### 6.3 FX Lock through a transition

- The locked effects, their strengths and (with the effect-types work) their types are the incoming's effects
  from its first sample: `applyCarriedEffects` before `startAudio`, no ramp-in inside a blend (the blend is
  the ramp).
- A DJ texture sweep never changes a locked effect. `applyEffect` already gives a texture way to an effect
  the listener has on; this becomes a tested rule. If the rolled texture is a locked effect, the blend runs
  without a sweep.
- The tail keeps the outgoing's effects until it is gone, as today.

### 6.4 Apple Music rows

The earlier rule (Levi's Q1): an Apple Music row moves to its local copy only on a control touch. The locks
obey it literally, so a locked session goes dry, with vocals, on every Apple Music row, even when the copy is
ready.

**Proposal: a lock that is carrying something is a standing touch.** The listener touched the control once
and asked for it to hold.

- A lock is "carrying" when the Stem Lock has stems on, or the FX Lock has an effect on.
- **Copy ready at the row's start** (`appleMusicHandOffReady`): the row starts from the local copy. MusicKit
  is never started for it, so there is no switch to hear.
- **Copy lands mid-song**: hand off at the position (`handOffFromAppleMusic`) only when the lock is audibly
  unmet (a muted part, or an effect on). A lock with stems on and nothing muted waits for the next song.
- **No copy**: Apple Music plays it as it is, the indicator says "waiting", the lock carries on.
- **DJ Mode alone** (no lock): counts as the touch at a row's start only, never mid-song.
- Lock off and DJ off: the Q1 rule is unchanged.

### 6.5 How long a lock lasts

Today both locks are cleared by a new `play` and by `stop`. "Whatever effects I have are the base" reads as:
until I change them. Proposal: remember both locks and what they carry on this device, as `NPModeMemory`
already does for DJ and Mix Mode; only the lock buttons clear them. This is an owner decision (§9).

## 7. The listener, transport and other surfaces

| Event | During the lead-in (before the advance) | During the blend (after the advance) |
|---|---|---|
| Touch on tempo, pitch or an effect | The glide ends; the listener's value stands (today). | The same. The blend's gains carry on. |
| Touch on a stem pad or part gain | Today the song is handed back to the main chain. New: the tail has stems, so the touch is applied on the tail and the blend goes ahead with that part as the listener set it. | The touch is the incoming's. That part's lane on the incoming is dropped: the listener's value stands. The outgoing finishes its schedule. |
| Pause | Both songs pause; the blend's beat is read from the audio clock, so it freezes and resumes exactly (today's rule, now drift-free). | The same. |
| ⏭ tap | The lead-in is dropped and a blend starts now, over the Skip fade (default 15 s → 8 bars at the meet tempo). | Today it is ignored. With long blends that is wrong: the blend is **hurried** (`hurried(fromBeat:overBeats:)`, 2 bars), so the old song is gone within two bars. A second ⏭ after that mixes out of the new song. |
| ⏭ double tap, lock screen, CarPlay, widget, remote | The fast blend: 2 bars on rung 1, today's 5 s sweep on rungs 2–3. | Hurried over 1 bar. |
| ⏭ with no transition running | A blend starts at the next bar line (next beat without bars): the new drums and bass in, the old ones out, the old vocal kept to the end of its line or `vocalSwapBeat`. This is the "skip blend". It is the listener's skip for counts and signals, as today. | |
| ⏮ | Cuts the transition; restart or previous as today. | Restarts the new song at its top; the tail is cut over 40 ms. |
| Seek | Cuts the tail (today). | Cuts the tail over 40 ms; the new song goes to its lock base over one beat, at the makeup-corrected level, so the cut is not a volume jump. |
| Scratch | Touch-down cuts the transition, like a seek (today). With stems muted by a lock, scratch still refuses with its notice (today). | The same. |
| Stop, new play | Cuts everything (today). | The same. |
| Background, locked phone | The conductor is a main-actor task and keeps running with the audio session. If it is late, the audio-clock beat (§4.2) puts the gains where they belong on the next tick; at 250 ms late the rule-3 watchdog (§4.5) acts. | The same. |
| Interruption (call, Siri) | Pauses both; resumes what it paused (today). | The same. |
| Route or sample-rate change | Cuts the tail (today); the new song carries on at its base. | The same. |
| Mix tab goes live, Remote session attaches | DJ suspended; the transition is cut (today). | The same. |

**Lock screen and CarPlay**: no new controls are needed for the blend. Their ⏭ is the fast blend. The DJ and
Mix rows of the CarPlay Modes list (work already under way) turn it on and off. The card shows the new song
from the advance, as today; the chip text stays "DJ — mixing".

**Apple TV**: the locks exist there, so §6.1–6.3 and §6.2's clean start apply as soon as they ship (the TV
plays local files through the same DSP). DJ Mode itself arrives with the TV buttons work; it starts on rung 3
and climbs per §4.3. The Siri Remote's ⏭ is the fast blend.

**Android**: out of scope here. The pure types (`BlendSchedule`, `BlendLoudness`, `RidePlanner`, `VibeArc`)
are written to be ported as they are.

## 8. Settings and words

Settings ▸ Mixing ▸ Now Playing DJ Mode gains, all on by default unless §9 says otherwise:

- **Stem blends** ("Swap drums and bass, keep the vocal"). Off: rungs 2–4 only.
- **Leave songs early** ("Up to 45 seconds, after the singing ends").
- **Jump into songs** ("Sometimes start at the second chorus").
- **Read the room** ("Use skips, likes and volume to steer the set").
- **Download stems for blends on cellular** (off).

`DJModeSettings` gains `stemBlends`, `leaveEarly`, `jumpIn`, `readRoom`; nil = default, as the others.
`DJMode.Indicator` gains nothing: "DJ — mixing" covers a blend. The `[dj]` log gains `kind`, `rung`, `exit`,
`entry`, `makeup` and `leak` fields, song ids only.

## 9. Owner decisions

Only Levi can make these. Each has the default this design assumes.

1. **Does a lock count as the control touch on an Apple Music row?** Default: yes, while it is carrying
   something; from the row's start when the copy is ready; mid-song only when a mute or an effect is not being
   honoured. DJ Mode alone: at a row's start only. (§6.4)
2. **Do the locks survive a new play?** Default: yes, remembered on this device until the lock button is
   turned off. (§6.5)
3. **Entering at the second chorus costs about 1 min 45 s of that song. How often?** Default: at most one
   transition in four, never a first listen or a hand-picked song, with its own switch, on. (§5.3)
4. **Leaving after the singing ends: on by default?** Default: on, capped at 45 s. (§5.2)
5. **Vocals off, and the next song's stems are not downloaded.** Default: the DJ picks a ready song first
   when it can; otherwise the song starts with its vocal for a few seconds and the leak is logged. The
   alternative is to never play such a song, which shrinks the queue. (§6.2)
6. **Stems over cellular** (about 29 MB a song). Default: Wi-Fi only, with a switch. (§4.4)
7. **A DJ-shortened play still counts as a play?** Default: yes, and never as a skip. (§5.4)
8. **Stem blends on Apple TV?** Default: not until the device probe passes there; crossfades until then. (§4.3)
9. **What rides in public 1.0.6 on Monday?** Default: nothing from this program that changes sound. See the plan.

## 10. Sources checked

`docs/design/np-dj-mode.md`, `mix-audio-graph.md`, `np-filters.md`, `shadow-dj.md`;
`Playback/{NowPlayingDSP, AutoTransition, DJMode, DJSetPlanner, StemLock, FXLock, StemPlayer, StemSync,
NowPlayingPrefetch, PerformanceLog, SkipTracker, SongSilence, LoudnessAnalyzer, AudioAnalysis, SingleRules}.swift`,
`Playback/SmartShuffle/*`, the DJ, lock and Apple Music hand-off parts of `SetlistPlayer.swift`,
`State/RipsStore.swift` (`ManifestEntry`, `BeatGridSidecar`, `TimedLyricsSidecar`), `Support/BeatDetect.swift`,
`Tests/Unit/{DJModeTests, DJStemLockSilentIncomingTests}.swift`; the live rips manifest (13,862 entries), one
beat-grid sidecar, 190 timed-lyrics sidecars (counts and times only), `public/{current-index, apple-music-index,
digital-index, rec-features, timbre}.json`.
