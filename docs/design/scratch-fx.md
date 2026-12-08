# Scratch FX

Drag the Now Playing platter (the gold record), or a Mix deck's waveform, to scratch the audio like
vinyl. Opt-in: Settings > Mixing > "Scratch FX" (Mix tab section), OFF by default. With it off no gesture
is attached and every surface behaves exactly as before. iOS/iPadOS/macOS/visionOS and Android; tvOS has
no touch scratching.

## What the listener gets

Position-coupled vinyl, not velocity-to-rate. The finger's displacement is the audio's displacement and
the render thread chases that target:

- Right / clockwise: audio runs forward at finger speed, pitched up like a record.
- Left / counter-clockwise: audio runs in reverse.
- Finger down and still: the record is HELD. The rate decays to 0, the output is silent and the position
  is frozen until the finger lifts.
- Lift: a 120 ms spin-up to the deck's own speed (1x unless it is tempo-synced), then normal playback resumes from
  the scratch head. A deck that was paused stays paused at the new position. A release that lands at the very end
  of the song is backed off the end like a seek (a >= 50 ms tail plays and reports the natural end, so the set advances).
- Re-touch: a new scratch anchors at the current playhead, so gestures accumulate. A touch that lands while the
  previous release is still running (spin-up, land, cross) TAKES THE RECORD BACK: the release is cancelled, any normal
  voice it already started is re-parked, and the still-armed scratch voice chases the finger from its current head (no
  re-decode). Only when the head is within 2 s of a window edge that is not a song edge is the old release ended hard and a
  fresh window decoded.

Mapping: the platter uses the angle swept about the disc centre (one revolution = 1 / revs-per-second of
audio, the same constant as the visual spin, so the grooves stay under the finger). The waveform is horizontal
only, 120 pt (dp) = 1 s, right = forward. Speed is clamped to +-4x; the head is clamped to the decoded
window and the song bounds.

The waveform gesture only begins on a horizontal-dominant drag (iOS: a simultaneous gesture that rejects vertical-dominant
drags at slop; Android: `detectHorizontalDragGestures`), so a vertical scroll that starts on a Mix waveform stays a scroll.

A 6 pt drag threshold (`DragGesture(minimumDistance: 6)` / the Compose touch slop) leaves tap-to-load,
long-press and the context menu intact.

### Declines

The gesture stays inert, one `[scratch] declined <reason>` line goes to the diagnostic log and a transient
caption appears ("Scratch needs a downloaded copy - turn on Mix Mode"; for stems "Scratch plays the full
mix - un-mute the stems first"). Reasons:

- Apple Music, or a stream that is not hand-off ready (not mixable); a Mix-tab session is active
  (`mixSessionActive`).
- A remote-controlled (Backseat) session; a held or buffering deck; a live/growing stream.
- Stem mode with any stem muted or trimmed (the scratch buffer is the full-mix file).
- A streaming Mix deck (no complete local file).
- The decode of the window failed (`decode-failed`).

There is deliberately no scrub-seek fallback for Apple Music: MusicKit seeking is ~1 s imprecise.

## Architecture

### Pure pieces (no audio imports; unit-tested on both platforms)

- `ScratchModel` (`Playback/ScratchModel.swift`, `mix/model/ScratchModel.kt`): `begin(atSongSeconds:window:)`,
  `rebase`, `armed`, `drag(deltaSeconds:)` (returns the clamped target), `end`, `finish`, `phase`
  (`idle / arming / scratching / held / releasing`; `held` = under 0.05x for 80 ms, UI only) and the two
  mapping helpers `platterDelta` (unwraps the +-180 degree seam) and `waveformDelta`.
- `ScratchKernel` (same files / `audio/core/ScratchVoice.kt`): the render-thread maths over a caller-owned
  buffer. Per block `wantRate = clamp((target - head) / tau, +-4)` with tau = 40 ms, slew-limited at 60x/s and
  interpolated per sample across the block; 4-point Hermite fractional read (step = rate x srcRate/outRate);
  output gain `smoothstep(|rate| / 0.05)` so a held record is silent with no DC; a 1 ms deadband; `release`
  ignores the target and slews the rate to 1.0 over 120 ms. No allocation, locks or Objective-C calls.

### Apple audio

- `ScratchVoice` (`Playback/ScratchVoice.swift`): owns a preallocated 24 s window (1,152,000 frames x 2
  channels, the same capacity for every deck), an `AVAudioSourceNode` in canonical 44.1 kHz stereo and a
  `Synchronization.Atomic` handshake (`active` / `gen` / `seenGen`) between main/background and the render
  thread. `quiesce()` flips `active` off and waits for the render thread to acknowledge before any refill,
  so a buffer is never written while rendered.
- Graph (see `mix-audio-graph.md`): `... timePitch -> scratchMix -> (rack | comp ...)`, with `scratchSource`
  summing into `scratchMix`. It sits AFTER the time-stretch so a scratch is never time-stretched, and
  BEFORE the FX / EQ / fader so the deck's own chain, fader, cue and recording tap still apply. Built once,
  never rewired: the node is simply silent when inactive.
- Flow: touch-down decodes +-12 s around the playhead OFF the main thread while the normal voices keep
  sounding (no gap). When the window lands the voices are silenced (`setVoiceGains(0)` + `stopVoices`, the
  generation bump prevents a fake natural end) and the scratch voice is armed at the playhead. On lift: 120
  ms spin-up, `startAudio` / `seek` at head + lead + stretcher latency on the normal voices (gain 0), a 30 ms
  cross, then the scratch voice is disarmed. A paused deck fades out and stays parked at the head. The release tail
  spins to the deck's effective rate (`ScratchVoice.releaseRate`) and the landing is predicted at that rate
  (`head + lead x rate`). Mix: the `seek` plays at once, so the landing lead is the stretcher latency alone; Now Playing:
  `startLead` + latency (the voices start on a host time). Both cross only after the normal voice's first sample is
  due. Starting a scratch also starts a stopped engine (a paused deck on a disengaged / arbiter-paused / inert-restored
  engine would otherwise render nothing); it declines (`engine`) when that fails.
- Hooks: any pause, resume/play, restart, seek, eject, load, engine stop, stems toggle or route restart cancels a scratch hard
  (`cancelScratch`), repositioning the normal voices at the head. `MixEngine.tick`, the heal pass and the
  silent-check skip a scratching deck (it is parked on purpose); the playhead the UI shows is the head.
- Surfaces: `NowPlayingDSP` (`beginScratch` ... `finishScratch`, wired through `SetlistPlayer.beginScratch`
  which first performs `engageMix()` - the first scratch IS a mix touch), `MixEngine` (per deck:
  `beginScratch` / `scratchMove` / `endScratch`), gestures in `Views/ScratchGesture.swift`
  (`.scratchGesture(...)`, `#if !os(tvOS)`), `RecordPlayerView` and `DeckView.header`.

### Android audio

- `ScratchVoice` + `ScratchKernel` (`audio/core/ScratchVoice.kt`): the same kernel and handshake on the
  render thread. `DeckChain` owns one `ScratchVoice` and calls `scratch.mixInto(sum, frames)` right after
  the time-stretch pull, before the slot processing. `DeckChain.render` serves both the Mix tab and the Now
  Playing engine's private graph, so one implementation covers both.
- `ScratchController` (`mix/engine/ScratchController.kt`) is the shared state machine behind a `ScratchHost`
  interface, implemented by `MixEngine` (per deck) and `NowPlayingDspEngine`. Window decode runs on
  `Dispatchers.IO` through `AudioDecoder.decode(path, rate, maxSeconds, startSeconds)`; timers are
  injected so tests drive a fake clock. The release lands the normal voices with
  `DeckController.playAfter(lead)` on the deck's input clock (`inputFrameAfter`), like the Apple lead. A voice turns
  PLAYING upstream of the always-on stretcher, so the 30 ms cross waits for the voices to be PLAYING and then a further
  `scratchLagSeconds()` (the stretcher's delay) before it starts. `MixTick.advance` skips a deck whose scratch is live:
  its position is the head and the Auto-DJ wall clock is held (`onDeckHeld`), so a held record neither runs the deck off
  its end nor starts a crossfade. `pauseBoth`, `restart` and `play` cancel a live scratch like the per-deck hooks. A
  paused release parks via `scratchSettle` (the engine's `seek`: one recorded `.seek`, loop re-anchor, Auto-DJ re-time).
- Gesture: `ui/ScratchGesture.kt` (`Modifier.scratchGesture`, a `pointerInput` attached only when
  enabled). The Now Playing record goes through `NowPlayingDspHost.scratchTouchDown` which engages the DSP
  asynchronously and replays the drag/lift that arrive meanwhile.

## Settings

`scratchEnabled` (iOS `SettingsStore`, default false; Android `MixSettingsKeys.SCRATCH`,
`"scratchEnabled"`, `MixSettings.scratchEnabled`, `setMixScratch`). A missing key reads false. Footer text in
Settings > Mixing explains the gesture and that a downloaded copy is needed.

## Tests

Apple: `ScratchModelTests`, `ScratchKernelTests`, `ScratchEngineTests` (voice fill/arm/render, quiesce, the
Mix deck signal staying continuous after release, declines, cancel hooks), `SettingsTests`.
Android: `ScratchModelTest`, `ScratchVoiceTest` (kernel + voice), `ScratchControllerTest` (fake host),
`MixEngineScratchTest`, `MixGraphRenderTest` (scratch through the deck chain), `MixSettingsTest`.

Not covered by automated tests (no device): the FEEL of the scratch (the 40 ms tau, 60x/s slew and 120 ms
release are the starting values to tune by ear), the real decode latency on a long album file, and the
platter/waveform visuals under a real finger.
