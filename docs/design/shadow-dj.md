# Shadow DJ: learn from the listener's own moves

Requested by Levi, 2026-12-30. In his words:
- Record what I do in Now Playing "like we do in the mix mode": training data for auto DJ, and a
  preset the next time I play the song, "focusing on the settings that were left on the longest,
  no averages".
- "we want to be able to create dynamic effects and transitions for different parts of the song"
- "but learn from me"
- "I want a shadow dj based off my changes"

## 1. What it is

A DJ that does what THIS listener would do. It watches every move made by hand, remembers where in
the song it was made, and plays those moves back. For a song the listener has never touched, it
borrows a real move they made in the most similar moment of another song.

**Rule: never average.** Every value it applies is a value the listener actually set. Between
candidates it picks one; it never blends them.

Everything stays on the device. Nothing is uploaded. Remote logs carry counts and song ids only.

### Habits Levi described (2026-12-30): the shadow must be able to learn these

1. **Pitch and tempo as a pair.** "I drop the pitch down for sexy songs (in bed rock, after
   midnight, siren) when the singer is female with a higher vocal pitch and pitch male vocals up,
   using tempo to counteract pitch."
2. **Drop and return.** "I will drop out the drums and bass and then when a change to a chorus or
   bridge bring them back in."

These are the acceptance cases for stages C and D. They are NOT rules to hard-code: the shadow has
to get there from recorded moves, with the sizes and directions Levi really used.

Levi on scope: "they can be separate", "the full matrix should be considered", "for me they are
paired, but for other users there are different gradients to learn". So no pairing is built in.
Which controls belong together, and what they respond to, is learned per listener (section 6.1).

## 2. Stages (each ships alone, in this order)

| Stage | What | Changes the sound? |
|---|---|---|
| A. Record | Log listener moves and transitions in Now Playing | No |
| B. Parts | Split each local song into parts (on device) | No |
| C. Replay | Same song again: the longest-held setting for each part | Yes |
| D. Shadow | New songs: borrow the closest real move; same for transitions | Yes |

Stage A goes first because training data only accumulates once it is running.

## 3. Stage A: recording

`Playback/PerformanceLog.swift` (the pure accumulator and models) and `State/PerformanceStore.swift`
(the store): monthly files `plays-YYYY-MM.jsonl` plus `open-play.json` and `tally.json`, in
`Application Support/PerformanceLog/`. Each file is excluded from backup after every write. NOT `MixSessionStore`: that has one "current
session" that belongs to the Mix tab, a rename/reset UI, a 100,000-event document rewritten whole
on every discrete event, and cloud sync. Reuse its `MixEventKind` and `MixSessionEvent` types so
both sources train the same model.

One **play** = one song start to its end in Now Playing:

    struct PerformancePlay: Codable {
      id, songId (the played edition), baseSongId, startedAt (epoch ms), sessionId
      bpm?, camelot?, genre?, lengthMs?          // context known at the start
      prevSongId?, endReason                     // ended / skipped / mixed / stopped
      events: [MixSessionEvent]                  // deck nil, posMs always set
      heard: [HeardSpan]                         // see 3.2
      transition: TransitionRecord?              // how the listener left this song
      preset: PresetRef?                         // what stage C/D applied, for scoring
    }

A play with no listener event AND no manual transition is not stored (most plays).
Limits: see 3.5 (total cap 50 MB; 2,000 events per play; 8,000 heard spans per play).
Writes are append-only and encoded off the main actor. Nothing rewrites the whole history.
Decoding is forward-tolerant: missing keys take defaults, unknown enum strings decode as
`.unrecognized`, and plays decode one at a time, so one bad line costs only that line.

### 3.1 The seam

`NowPlayingDSP` gets one callback, `onListenerMove: ((ListenerMove) -> Void)?`, fired from the
public setters only: setRate, setPitch, setVolume, setEffect, setEffectStrength, setStemMode,
toggleStemMute, setStemVolume. Every UI and Siri path already goes through them.

It must NOT fire for: `applyCarriedEffects`, `applyCarriedStemControls`, `resetControls`,
`applyStemMode` called by a lock, DJ glides / textures (`djRateMul`, `djPitchAdd`, `djTexture`),
leveling, the ripple of a new song's reset, or stage C/D applying a preset. A setter called with
the value already in force logs nothing.

`SetlistPlayer` owns the play: opens it on a track start (`applyLocksOnTrackStart` and the DJ fade
advance), closes it on advance / skip / stop. A handover of the same song (stream to local file,
Apple Music to local) keeps the same play. A crossfade closes the outgoing play and opens the
incoming one at the fade start.

Continuous moves coalesce to one event per 120 ms, and the LAST value of a drag is always kept.

### 3.2 What was heard, and for how long

"Left on the longest" is measured in **song time actually heard**, not wall time:

    struct HeardSpan { fromMs, toMs, settings: Settings }   // song milliseconds

`Settings` = rate, pitch, volume, effects [name: on + strength], stemMode, muted stems, stem
volumes. A span closes when a setting changes, on seek, pause, or the end. Paused time, seeks and
buffering add nothing. Moving through a value during a drag adds only the milliseconds it was
heard. Spans where DJ automation was altering the sound are marked `automated` and never count.

Untouched stretches are recorded too (neutral settings), because "the listener left it alone" is
also a choice: if neutral was held longest, the answer is neutral.

### 3.3 Transitions

    struct TransitionRecord { kind (natural / skip / djSkip / djMix), atMs, secondsLeft, fadeMs?,
                              texture?, toSongId, toBpm?, toCamelot?, settingsAtExit }

A ⏭ within the first 20 s, or two within 5 s, is browsing: recorded as `browsing`, never learned.

### 3.4 Gestures (computed later from the events, not stored)

A **gesture** is a temporary move and its undo: stems muted then restored, a filter swept in then
out, volume of a stem dipped then raised. It has a start, a set of parts changed together (moves
within 1.5 s are one move: drums + bass), a hold, and a RETURN. The event positions carry all of
this, so stage A only has to keep every discrete event with its exact `posMs`.

"Longest held" must not be used on a gesture. A 16-bar drums-and-bass drop is always shorter than
the full mix around it, so it would always lose. Rule: a change undone within 64 bars (or 2
minutes without a BPM) is a gesture; anything held longer is a setting.

### 3.5 Implementation notes (stage A fix round)

- **Automation is recorded as automated.** DJ fade, texture and glide changes fire
  `onAutomationChanged` (a didSet on the DSP's automation state). Spans heard under automation are
  `automated` and never counted. A DJ texture effect is not the listener's: a listener drag of its
  strength is recorded as a texture change. Carried-in versus chosen-in is set per span from the
  lock state at the time (`carried`); the DJ texture drag path is only partly covered by tests.
- **Seeks.** One seam, `onWillSeek(from, to)`, fires from `PlayerEngine.seek(to:)` and from the DSP's
  seek. Both report the same jump, and the accumulator is idempotent for a repeat report.
- **Settle points.** A settle samples the playhead and the settings in force. Settles happen when a
  setting changes, on a seek, on automation changing, when the stems voice really changes
  (`stemsOnAir`), on pause (including YouTube pauses and the cascade halt), before the handover reload,
  and at the end of the old song. A 2 s tick runs only while a play is open and a store is wired, and
  stops on pause and stop. A checkpoint is written about every 30 s, and the open play is checkpointed
  and flushed synchronously on background. The next load recovers it as `recovered`.
- **Close before the change.** The OLD song closes with its own last sampled position and settings
  before `nowPlaying` changes, in the DSP end handler, on a row-play jump, in the Apple Music path, and
  on a non-member play. `play()` closes only after its guards pass, so a refused play closes nothing.
- **Listener moves are recorded only while sounding.** A setter that runs with nothing engaged is not
  a move. CarPlay, TV and Siri reach the same setters, so they are covered by the same rule.
- **Events.** Discrete moves (stem mode, mutes, effect toggles) are never dropped. At the 2,000-event
  cap, continuous moves are thinned, each drag keeping its last value before the pause.
- **Each play carries** `profileId`, `djMode`, `fxLock` and `stemLock` (on or off), and each span
  holds complete settings (pitch and tempo as a pair). Each stem mute or unmute is its own event with
  its exact `posMs`.
- **Untouched listening.** Each play also feeds a per-song, per-profile tally (untouched ms and play
  count) in `tally.json`, which is kept even when the play itself is not stored.
- **Storage.** Total cap 50 MB across the monthly files. Over the cap, browsing-only plays go first,
  then the oldest. Spans under 400 ms merge into the next span. At the span cap, the SHORTEST span is
  merged, never the latest. Known gap: launch still loads every month, not only the ones needed (deviation
  from the design; to fix in a later round).
- **Corruption.** A file that cannot be read is moved aside as `corrupt-<ms>-<name>`, and nothing is
  written over an unreadable file. A read error (for example a permission failure) moves nothing and
  saves nothing.
- **Erase.** `PerformanceStore.clear()` runs in Erase everything (Settings "Reset everything") and in
  account deletion.
- **tvOS does not persist.** On tvOS the store keeps plays in memory only, so nothing is written.
- **Recording never changes playback.** Every hook only reads the position and settings, and never
  awaits or touches the player.

## 4. Stage B: parts of a song

`Playback/SongParts.swift`, pure, over decoded audio, run by `AudioAnalysisScheduler` after the full
pass of a COMPLETE local file (a song on a shared album side uses its own slice only).

Per half-second: loudness, low-band energy, and a 12-bin chroma vector. Novelty over an 8 s
checkerboard; peaks snap to the beat grid's 4-bar lines when the BPM is confident. Parts are at
least 12 s, at most 12 of them. Each part gets a label from what is measurable, never a guess at
"verse" or "chorus": `opening`, `low`, `mid`, `high`, `drop` (a high part right after a low one),
`closing`, plus `repeatOf` when its chroma matches an earlier part.

Two more signals, because habit 2 depends on finding the change into a chorus or bridge:
- **Timed lyrics**, when the song has them: a block of lines that repeats is `chorusLike`; a
  one-off block late in the song between two repeats is `bridgeLike`. Text is compared on the
  device and never stored in the part data. Without lyrics, a repeated high part is `chorusLike`.
- **The listener's own returns.** Where they brought the drums back is itself strong evidence of a
  boundary. A return within 2 bars of a detected boundary confirms it; two returns at the same
  spot with no boundary there add one.

**Voice.** From the vocals stem when the song has one (otherwise unknown, never guessed from the
full mix): the median sung pitch in Hz and its spread, by `MelodyTracker`'s method. This is the
measured height of the voice. The shadow uses that number, not a guess about the singer's gender.

Stored as `[SongPart { startMs, endMs, label, energy 0...1, repeatOf? }]`, versioned by algorithm
number, keyed like the loudness cache. No confident boundaries: one part for the whole song.

## 5. Stage C: replay on the same song

**Linked controls are judged together, unlinked ones separately.** The links come from this
listener's own control matrix (6.1). For a linked group the longest-held COMBINATION wins as a
whole, so a preset never joins the pitch from one attempt with the tempo from another. For Levi
that should put tempo and pitch in one group; another listener may link pitch with reverb, or
nothing. An effect's on/off and its strength are always one control.

For each part, for each such setting: total the heard
milliseconds per distinct value over the song's plays, and take the value with the most. Values
closer than one control step (rate 0.01, pitch 0.5 st, strength 0.05) are one group; the value
used is the one in the group held longest, not the group's middle. Ties go to the newest play.
Tempo and pitch are judged over the whole song first, and per part only if the listener really used
different values in different parts for 8 s or more each.

**Gestures replay as gestures**, on top of the settings. Each one is anchored to its RETURN: the
part boundary it landed on, plus the listener's own offset in beats. The drop then starts the same
number of bars before it. If the same spot has several gestures across plays, use the newest one
that was not corrected. A gesture whose anchor boundary is gone is skipped. The return must be
certain: it is scheduled before the drop begins, and if anything interrupts (seek, pause past the
boundary, stem loss, app in background) the full mix comes back.

- Less than 8 s heard in a part: that part has no opinion and keeps the previous part's setting.
- Neutral longest: neutral.
- Volume is recorded but NEVER replayed (it fights leveling and the headphones; see the 12-30
  loudness jump).
- A part change ramps over one bar (2 s without a BPM). Tempo and pitch change only at a part
  boundary, at most 2 % / 1 st per bar.
- Needs a local file. Songs still streaming play as they are and the preset starts at the next
  part once the file lands (rip-ahead makes this rare).

**Who wins**, highest first: the listener's hand (that setting stays theirs until the song ends) >
FX Lock / Stem Lock > a DJ transition in progress > the preset > neutral. The hand's change is
recorded as a **correction** against the preset.

Vinyl album runs are left alone (they never leave the record).

## 6. Stage D: the shadow

Nearest real moment, no training run. A **moment** = one part of one play with its context: label,
energy, step in energy from the last part, position in the song, BPM, Camelot, genre, mood tags,
voice height (median Hz), part before and after, time of day.
For a new song's part, rank past moments by weighted distance and copy the settings of the closest
one. No close moment (distance over the threshold): do nothing. At most one new effect per part.

Each linked group is copied whole from one real moment; separate controls may come from different
moments. What counts as "similar" is weighted per control (6.1): for Levi's tempo + pitch that
should come out as mostly voice height, mood and BPM (habit 1). Gestures are matched on the BOUNDARY: what comes before, what comes
after, and how the energy steps (habit 2), and copied whole: which stems, how many bars, and the
offset of the return.

Voice height needs the vocals stem. Without it the voice is unknown, and songs then match on the
rest at a lower confidence.

Transitions work the same way: from the listener's own skips and mixes, copy the closest one's exit
point (snapped to a part boundary), fade length and texture. `AutoTransition` still does the beat
and key math, and its choices stay the fallback.

**Earn it first.** Before it touches a sound, the shadow predicts silently: at each part it writes
down what it would do, then compares with what the listener did. The panel shows the running score
("Agrees with you 7 of 10"). It takes the controls only when the listener turns Shadow on. After
that every correction counts as the newest evidence, and a move corrected twice in the same kind of
moment is dropped.

### 6.1 The matrix: learned per listener

Two tables, both built only from this listener's moves and rebuilt on the device as plays arrive:

1. **Control x control: what moves together.** Every control against every other: tempo, pitch, each
   effect, each stem's mute and level, volume. For each pair: of the plays where one was moved off
   neutral, how often was the other moved too, and did the directions agree (both up, or opposite)?
   A pair is linked at 60 % or more over at least 8 plays. Linked pairs join into groups. A link that
   falls under 45 % is dropped, so habits can change.
2. **Context x control: what each control responds to.** Voice height, mood, BPM, key, genre,
   energy, energy step, part before / after, position, time of day, against each control or group.
   Each cell is how much that feature helps predict that control, found by hiding one of the
   listener's own moments at a time and checking whether the nearest others name the right move.
   These cells are the distance weights for that control.

The tables choose WHICH real moment to copy. They never compute a value, so the no-average rule holds.

Too little evidence: controls start unlinked and all features weigh the same. A cell needs 20
moments before it moves off that start. No listener's habits, Levi's included, are shipped as
defaults for others. Each profile on a shared device has its own tables.

Backfill: Mix tab sessions (`MixSessionStore`) seed it. Use a session only between
`autoPause` / `autoResume`, or when it has no `.glide` events, so the machine never learns from
itself. A deck event counts only while that deck could be heard.

## 7. Controls

In the Mix panel, one row, "Shadow DJ": Off / My presets / Shadow. Default **My presets** once
stage C ships, because Levi asked for replay by default. Under it: what is applied now ("Your
reverb, this part"), and "Forget this song". Settings ▸ Mixing: "Forget everything it learned".
A row in the on-screen effects shows a small mark while the value came from the shadow.

## 8. Tests

Stage A: every setter logs once and every machine path logs nothing (table-driven); a drag keeps its
last value; pause and seek add no heard time; heard spans sum to the song time played; handover
keeps one play; crossfade splits plays; untouched play not stored; corrupt file kept aside; limits.
Stage C: two values held 60 s and 30 s pick the 60 s one and never 40-something; neutral longest gives
neutral; hand beats preset for the rest of the song; locks beat preset; volume never replayed.
Links: a listener who always moves tempo with pitch gets them as one group, and the applied pair
always occurred together in one recorded span; a listener who moves them independently gets them
separately; a third who links pitch with reverb gets that group. Same code, three different tables. Gestures: a 16-bar
drums + bass drop inside a long full-mix part is kept and replayed; its return lands on the recorded
offset from the boundary; any interruption restores the full mix.
Stage D, habit 1: with moves recorded on high-voiced slow songs (pitch down) and low-voiced ones
(pitch up), a new song gets a real pair from the matching side. Habit 2: drops recorded before
chorus-like parts are proposed before a chorus-like part in a new song and nowhere else.
Stage D: the applied settings always equal some recorded settings exactly (property test).

## Naming an edit (Levi, 12-30)

While a song plays with the listener's own edit applied (stage C replay or stage D shadow), its shown
title ends with the DJ's name in brackets: `After Midnight [DJ Sky High Edit]`.

- **When:** only while an edit is really changing the sound. It goes away if the listener turns the
  edit off, or if nothing could be applied (for example, effects need a local file). Volume leveling,
  Smart Shuffle and a plain DJ blend are not edits.
- **Name:** a "DJ name" setting on the device. Levi's is "DJ Sky High". With no name set, show `[My Edit]`.
- **Where:** every place that shows the playing song: Now Playing, lock screen, CarPlay, widgets,
  the remote and Present. All of them read one `displayTitle`, so they cannot disagree.
- **Display only:** the suffix is never saved into the song's title or used for matching, cover and
  lyrics lookup, rips, Apple Music, collections or exports. History keeps the real title plus an
  "edit" flag, and shows the suffix from that flag.
- **Tests:** suffix appears with an edit, disappears when it is switched off, is absent when nothing
  was applied, and never reaches a lookup or a saved title.
