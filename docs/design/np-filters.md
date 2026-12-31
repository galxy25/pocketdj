# Now Playing listening filters

Levi, 2026-12-30: *"i want to be able to turn on black artists or clean versions only off or on from the now playing
controls, have fable come up with an elegant design for that customized to iphone, ipad, mac, visionos etc ux patterns
and affordances"*

Mockups: [`np-filters.html`](np-filters.html) (every platform, off and on). Related: `black-artists-only.md` (the rule
and the data), `np-dj-mode.md` and `np-mix-mode.md` (the chips this design sits beside).

Levi, 2026-12-30, after the first draft: *"playback filters should reset every new playback sesssion, unlike dj or mix
mode"*. That settles the scope (§3.1): the chips last for the current playback session and start off in the next one.

Status: design only. Nothing here is built yet. Code facts below were read from the tree at `0921c9d4`; nothing was
compiled or run.

## 1. The recommendation

Put two small chips, **Black artists** and **Clean**, behind the word **Only**, in the Now Playing deck between
Shuffle and Repeat. One tap turns a filter on or off. Either, both or neither. A filter lasts for the playback
session it was turned on in. The next session starts with both off (§3.1).

```
        ⏮      ⏯      ⏭

  🔀   Only  [● Black artists] [○ Clean]   🔁          ← new, in the existing shuffle / repeat row

  ▸ Mix                         [DJ] [Mix Mode]
  ...
  Up next (28)  [Collection]  [12 left out]            ← new pill, only when something is left out
```

Why this and not something else:

- **It is where the question is asked.** Shuffle and Repeat already decide *what plays next*. The filters decide the
  same thing, so they live in the same row. DJ and Mix Mode decide *how it sounds* and stay in their own row.
- **One tap, and the state shows without opening anything.** A lit chip is the whole status. Apple's guidance for a
  two-state control outside a list is "a button that behaves like a toggle, not a switch" (HIG, Toggles).
- **It reuses the chip the app already has.** Same capsule as `DJ` and `Mix Mode` (`NowPlayingMixPanel.swift:166`).
  Nothing new to learn.
- **It costs no height on iPhone.** The shuffle / repeat row has an empty middle today.

Rejected, one line each:

- *A single filter button that opens a menu:* two taps, and the state hides behind an icon.
- *Leave it in the record's long-press menu (today, Black only):* nobody finds a long-press on the artwork.
- *Switches in a Now Playing settings sheet:* a sheet for two booleans, and it covers the deck.
- *Chips beside DJ and Mix Mode:* that row is about sound, is already full, and does not exist on tvOS.
- *Icon-only buttons styled like Shuffle and Repeat:* a bare person glyph says nothing, and a wrong guess here matters.
- *An "exclude" or "everything except" option:* never. There is no inverse, in any form, anywhere.

## 2. What already exists (read before designing)

| | Black artists only | Clean versions only |
|---|---|---|
| Saved per playlist / pocket | yes (`Playlist.blackOnly`, `Pocket.blackOnly`) | yes (`cleanOnly`) |
| Now Playing session switch | **yes**: `SetlistPlayer.blackOnlySession` (`SetlistPlayer.swift:1395`), kept in UserDefaults and the session snapshot, carries across queues | **no**. Only `cleanOnlyOrigin` (`:1269`), the playlist's flag |
| Where the session switch is in the UI | the record's long-press menu only (`NowPlayingPanel.swift:675`); Android: a ⋯ menu (`NowPlayingBlackOnly.kt:20`) | nowhere |
| Turning it on mid-queue | the current song finishes; later songs that fail are **removed** from the queue (`:1421`, `:1477`) | n/a |
| Turning it off | Apple: nothing comes back (`:1446` is a deliberate no-op). Android: rows were only marked, so they come back (`SetlistSequencer.kt:744`) | n/a |
| What "clean" does | n/a | explicit song with a clean edition: plays the clean edition. Explicit with none: dropped, never the explicit cut. Not marked explicit, or unknown id: plays as is (`CleanOnly.swift:32`) |

So the Black filter needs a real home and a way back; the Clean filter needs a session switch built first.

## 3. Decisions

### 3.1 Scope: this playback session only. It does not write the playlist.

Levi's decision: the filters reset with every new playback session. DJ Mode and Mix Mode are still remembered; these
two are not. A chip is a choice about *this queue*, made while listening to it.

Why the two behave differently, in one sentence: **DJ and Mix Mode change how music sounds, so forgetting to turn one
off costs nothing, but a filter changes which songs play, and one left on from yesterday would quietly drop songs
from a playlist he just pressed Play on.**

**What a playback session is: one queue, from the Play that started it until another Play replaces it or it ends.**

| Same session: the filters stay as set | New session: both start off |
|---|---|
| Pause and resume, ⏭, ⏮, scrubbing | Any Play that replaces the queue: a playlist's Play or Shuffle, a tapped song or album, Pocket Wheel or List Play, For You, a widget or CarPlay pick, "play ..." by voice |
| Adding to the queue: Play Next, Add to Queue, Jukebox requests, drag to reorder | Stop, then Play, even of the same playlist |
| Shuffle, Smart Shuffle, Repeat, DJ Mode or Mix Mode switched on or off | The queue ran out and something new is started |
| Repeat All wrapping round | Opening the app with no held session to restore |
| A phone call, a route change (AirPlay, Bluetooth, CarPlay connecting), the app in the background | |
| Quitting and reopening the app when it restores the held session: same queue, same place, same filters | |
| The same queue carried to another device (Remote speaker, Backseat, SharePlay): the filters travel with the queue | |

The test in plain words: *did the queue get replaced?* If yes, it is a new session. Adding to a queue is not
replacing it. Restoring a queue is not replacing it.

**The exact definition, in code.** A new playback session begins when `SetlistPlayer.play(_:sourceSetlistId:...)`
(`SetlistPlayer.swift:1097`) is called by the listener and gets past its empty-queue guard (`:1124`), or when
`stop()` (`:1661`) runs. Nothing else starts one. The tree's own comment says every "start playing this set" lands in
`play` (`:1129`), and the callers bear that out:

| Entry point | Session | Read at |
|---|---|---|
| Playlist, album, pocket, setlist Play or Shuffle | new | `SetlistDetailView.swift:110` and the collection play paths, all into `play` |
| For You, a release, a station-like recommendation queue | new | `ForYouView.swift:485`, `ForYouDetailViews.swift:287`, `CarPlayForYou.swift:249` |
| "Play ..." from Siri, Shortcuts, widgets | new | `IntentServices.swift:381` |
| Pocket Wheel or List Play starting a run | new | `PocketRunStore.swift:239` |
| In the Pocket, Collector's Puzzle, Music with Friends starting audio | new | `PocketDJApp.swift:1989`, `CollectorsPuzzleEngine.swift:383`, `MusicWithFriendsStore.swift:513` |
| A Jukebox request arriving while nothing is playing | new | `JukeboxStore.swift:501` |
| A Jukebox request arriving while something is playing | same | `JukeboxStore.swift:499` (placed into the queue) |
| A pocket run extending itself (top-up rows) | same | `PocketRunStore.topUp` (`:426`) into `appendRunRows` (`SetlistPlayer.swift:2077`) |
| Add to Queue, Play Next, insert before, random insert, DJ swaps, Smart Shuffle re-plans | same | `appendToQueue` `:2086`, `insertNextInQueue` `:2100`, `insertInQueue` `:2112`, `insertRandomInQueue` `:2130`, `replaceUpcoming` `:2039`, `replaceUpcomingSegment` `:6994` |
| The safety buffer filling in behind a stalled song | same | `refreshSafetyBuffer` (`:788`, `:5851`) |
| Repeat All wrapping, Repeat One | same | the advance path restarts the row (`:5625`) |
| `play` calling itself after waiting for the Black artists list | same call, one reset | `:1108` |
| App relaunch restoring the held queue | same | `restore(from:)` (`:6315`), never through `play` |
| The queue reaching its end | ends the session | `stop()` at `:5635`. There is no autoplay after the last song in the tree today; if one is added it must go through an append, not `play`, to keep the filters. |
| ⏹ / Stop | ends the session | `stop()` `:1661` |

Other devices. The rule is that **the filters belong to the queue, and the queue has one owner**:

- **A Remote speaker** applies the host's queue with `sequencer.play` inside `applyingRemote`
  (`RemotePlaybackTarget.swift:112`, joined mid-set at `RemoteSessionController.swift:912`). That is the same session
  arriving on another device. Under `applyingRemote`, `play` does not reset; the speaker takes the filter choices that
  come with the session state.
- **A Backseat or Remote controller** that starts a new set is redirected before any audio (`redirectedToRemote`,
  `SetlistPlayer.swift:1128`; sends at `RemoteSessionController.swift:413`, `:416`). That is a new session for the
  shared queue: the reset happens once, on the session, and every device shows both chips off. Adding from a
  controller (`.playNow`, `.playNext`) is the same session.
- **SharePlay** follows the same rule through the same session state: one queue, one pair of filter choices, shown
  the same to everyone. A person joining gets the choices already in force.
- **Handing the queue to another device** (speaker takes over, or hands back) keeps the choices, because the queue was
  moved, not replaced.

The session state does not carry filter choices today, and controller taps are not forwarded (§8.6, suspected). Until
that is built, the chips are hidden on a controller and the filters are decided on the device that owns the queue.

Consequences, stated so nobody is surprised:

- **A new Play while a filter is on turns the filter off.** When that happens the one-line notice says so once:
  "New queue. Black artists only is off." Without it, a filter would vanish silently, which matters most for Clean.
- **Tapping one song while a filter is on plays that song.** It is a new session. Today the Black switch refuses the
  tap (`SetlistPlayer.swift:1284`); that refusal goes away for the session switch and stays for playlists that own the
  setting.
- **With nothing playing the chips are dimmed and do nothing.** There is no queue to filter and nothing to arm.
- **A filter that should always apply belongs on the playlist.** That setting exists already and is saved.

The chip does **not** change the playlist's saved setting. That setting also decides what gets ripped and burned,
travels in `.pdjcollection` exports and syncs to other devices.

**When the playing playlist has its own saved setting.** The filter really is in force, so the chip shows it:

- the chip starts lit, with a small `music.note.list` glyph after the label, and the notice says why:
  "Sunday Drive plays Black artists only.";
- one tap turns it off **for this session only**. The playlist keeps its setting and is filtered again the next time
  it is played. Notice: "Black artists only is off for this session. Sunday Drive keeps its setting.";
- tapping again turns it back on. No question, no dead control, no write to the playlist.

So each chip shows one thing, "is this filter in force right now", whichever layer turned it on. Whether a session
may switch off a playlist's own setting is Levi's call (§9, item 1). The alternative is a lit chip that only explains.

### 3.2 Timing: the current song is never touched

| At the moment of the tap | What happens | Why |
|---|---|---|
| **Current song** (even if it would not pass) | Plays to its end. The notice says "from the next song". ⏭ is right there if he wants it gone now. | Zero dead air. A filter is a rule about what comes next, not a stop button. |
| **Prepared next song** (buffered, not sounding) | Dropped from the queue if it fails; the prefetch re-plans onto the new next song. | Nothing audible changes. Already how `replanPrefetch()` behaves (`:1427`). |
| **DJ blend, pre-roll** (outgoing still alone on air) | If the incoming song fails, the blend is called off; the outgoing plays on and DJ Mode plans a blend into the new next song. If there is no runway left, a normal advance. | Already guarded: `djAdvanceAtFadeStart` refuses when the queue moved (`:3797`). |
| **DJ blend, fade in progress** (both audible) | Both finish. The incoming song already is the current song. | Cutting either is the surprise the rule forbids. |
| **Mix tab session** | The sounding deck is exempt; a preloaded standby deck that fails is unloaded and re-picked (`MixEngine.swift:4449`). | Same rule, existing code (Black). Clean is a gap, §8. |
| **Paused / restored, not yet playing** | The cursor moves to the next passing song (`:1459`). | Nothing was sounding. |
| **Songs already played** | Stay in "Previously played". ⏮ skips back over ones that fail, as today. | History is a record. |
| **Queue ends up empty** | The filter still turns on. The current song plays out. A line appears at once, while the music is still playing: "Nothing else in this queue matches. Music stops after this song." with **Undo**. | He asked for the filter; refusing would be a lock. But he is told now, not by silence, and one tap puts it back. |

Auto-filling an emptied queue with matching songs from the library is deliberately out of v1 (§9).

### 3.3 Off puts things back

Turning a filter off returns the songs it left out to their places among the upcoming songs, and switches clean
editions back. A filter that silently eats a queue would make the chip feel dangerous to try. This is new work on
Apple (§8.2); Android already does it.

Songs whose turn has already gone by do not jump back in ahead. They return the next time the collection is played.

### 3.4 The Black artists list: plain and honest

The app holds one positive list. It never receives a "not Black" label, so it cannot tell "looked up and not on the
list" from "nobody has looked yet". The words must say only what is true: *the list does not include this artist*.

- Say **"isn't on the Black artists list"**. Do not say "not a Black artist", "non-Black", "unverified", or "failed".
- Do not say **"yet"** on its own ("not on the list yet" claims the artist belongs there).
- Songs are **"left out"**, not "blocked", "rejected" or "removed".
- One sentence carries the caveat wherever counts are shown: *"Being off the list says nothing about an artist. It
  may only mean nobody has looked them up."*
- Offer the way forward next to the count: **Ask for a Lookup**, which is the existing research request
  (`RipsStore.requestDescentResearch`).

Three existing strings break these rules and should change with this work (§8.7).

## 4. The control

### 4.1 Anatomy

- **Caption:** `Only`, caption2, `Theme.fgDim`. It turns the chips into a sentence ("Only Black artists", "Only
  Clean") so a lit chip under a song title cannot be read as a label on that song or artist.
- **Chips:** the `DJ` / `Mix Mode` capsule, one size up for the thumb: caption semibold, 10 pt side padding, 28 pt
  tall on iOS, the hit area widened to 44 pt.
- **Icons (SF Symbols, the ones the collection menus already use):** `person` / `person.fill` for Black artists,
  `c.square` / `c.square.fill` for Clean. A generic person outline: no skin tone, no imagery. Off uses the outline,
  on uses the fill, so state never rests on colour alone.
- **Order:** Black artists, then Clean. Fixed. (It is also the order the rules run in.)

| State | Looks like | VoiceOver value |
|---|---|---|
| Off | outline icon, `fgDim` text, `bgOverlay` fill, `border` stroke | "Off" |
| On | filled icon, `accent` text, `accent` 18% fill, `accent` stroke | "On" |
| Both on | both chips lit; nothing else changes | each "On" |
| On because of the playlist | as On, plus a small `music.note.list` after the label | "On, set by playlist Sunday Drive" |
| Applying (only if it takes over 0.3 s: the list is still loading) | the icon is replaced by a small spinner; chip not yet lit | "Turning on" |
| On, list unavailable | lit, icon becomes `exclamationmark.triangle` | "On, waiting for the Black artists list" |

Full names are used wherever there is no "Only" caption: menus, tvOS, CarPlay, VoiceOver, tooltips, Android.

### 4.2 Fitting the width (one `ViewThatFits`, widest first)

| Tier | When | Layout |
|---|---|---|
| A | the middle of the shuffle / repeat row has room (iPhone portrait and landscape, expanded view) | inline: `🔀  Only [Black artists] [Clean]  🔁` |
| B | not A, but a full row has room (sidebar 238 pt and up) | its own centred row under shuffle / repeat |
| C | narrower (Mac / iPad sidebar at 200 to 237 pt) | own row, icon-only chips, `Only [person] [c]`, with tooltips |
| D | accessibility text sizes | two stacked full-width chips with the full names; tried before C |

### 4.3 Seeing it without opening anything

- **Deck:** the lit chips.
- **Up Next header:** `Up next (28)` gains a pill, `12 left out`, in the style of the existing `Collection` pill. It
  is absent when nothing is left out. Tapping it opens the details (§4.4).
- **Collapsed mini bar (iPhone):** small `person.fill` / `c.square.fill` glyphs in `accent` after the title. Not
  buttons. The bar's long-press menu gets both toggles beside DJ Mode and Mix Mode.
- **Widgets:** the same two small glyphs beside the title (§6.7).
- **CarPlay:** the Up Next list's first section (§6.6).

### 4.4 Details ("What's left out")

Opened from the `12 left out` pill, from a chip's long-press or right-click, or from the problem line. A popover on
iPad, Mac and visionOS; a half-height sheet on iPhone; a bottom sheet on Android.

```
Play only
─────────────────────────────────────────────
[person.fill]  Black artists only        [on]
  9 upcoming songs left out. Their 5 artists
  aren't on the Black artists list.
  Being off the list says nothing about an
  artist. It may only mean nobody has looked
  them up.
  [ Ask for a Lookup ]

[c.square.fill]  Clean versions only     [on]
  4 songs play their clean version.
  3 left out: no clean version.
  Goes by the catalog's explicit tags. A song
  with no tag plays as is.

Left out (12)                              ▸
─────────────────────────────────────────────
For this queue only. Your next Play starts
with both off. Playlists keep their own
saved settings.
```

Inside a list, the two rows are ordinary switches (the HIG's rule runs the other way inside a list). "Left out (12)"
opens a plain read-only list of the songs, each with its reason. No per-song override in v1.

### 4.5 Exact copy

Names

| Where | Black | Clean |
|---|---|---|
| Chip (after "Only") | Black artists | Clean |
| Menus, tvOS, CarPlay, Android, VoiceOver label | Black artists only | Clean versions only |
| Mac menu bar (title case) | Black Artists Only | Clean Versions Only |
| Tooltip / VoiceOver hint | Plays only songs by artists on the Black artists list. Starts with the next song. | Plays the clean version of explicit songs and leaves out the ones that have none. Starts with the next song. |

Notices (the existing one-line `playbackNotice` under the transport, about 4 s; spoken by VoiceOver)

| Event | Text |
|---|---|
| Black on, nothing left out | Black artists only is on, from the next song. |
| Black on, some left out | Black artists only is on. 9 upcoming songs left out. |
| Clean on | Clean versions only is on. 4 songs switch to clean versions, 3 left out. |
| Clean on, nothing to change | Clean versions only is on, from the next song. |
| Off, songs return | Black artists only is off. 9 songs are back in the queue. |
| Off, nothing to return | Clean versions only is off. |
| A new Play replaced the queue while a filter was on | New queue. Black artists only is off. (both were on: New queue. Black artists only and Clean versions only are off.) |
| A playlist with its own setting starts | Sunday Drive plays Black artists only. |
| Its chip tapped off | Black artists only is off for this session. Sunday Drive keeps its setting. |
| A tapped song is left out (Black) | Left out: this artist isn't on the Black artists list. |
| A tapped song is left out (Clean) | Left out: this song has no clean version. |

Problem line (stays under the chips until it is resolved; `Theme.accent2` icon, `fg` text)

| State | Text | Button |
|---|---|---|
| Nothing left | Nothing else in this queue matches. Music stops after this song. | Undo |
| List did not load when turning on | Couldn't load the Black artists list, so the filter stayed off. Try again when you're online. | none (clears after 6 s) |
| Was already on, list unavailable | Waiting for the Black artists list. The next song starts when it loads. | Turn Off |
| Count not known (catalog still loading) | the pill reads `Checking…`; no number is shown until it is real | none |

## 5. Behaviour, start to finish

```mermaid
flowchart TD
  T[Tap a chip that is off] --> L{Black filter and the list is not loaded?}
  L -- no --> A[Switch on for this session]
  L -- yes --> W[Chip shows spinner, wait up to 3 s]
  W -- list arrives --> A
  W -- still missing --> F[Stay off. Say why. No hold, no silence.]
  A --> Q[Re-decide upcoming songs only]
  Q --> S[Failing songs move to the set-aside list; explicit songs with a clean edition switch to it]
  S --> P[Re-plan prefetch, DJ Mode and Mix decks]
  P --> E{Any upcoming songs left?}
  E -- yes --> N[Notice with counts. Pill on Up next.]
  E -- no --> U[Problem line with Undo, while the current song plays on]
  O[Tap a chip that is on] --> R[Switch off for this session]
  R --> B[Set-aside songs return after their anchors; clean swaps revert]
  B --> P
  X[A Play replaces the queue] --> Z[Both session choices cleared. Notice if one was on. The new queue follows only its playlist's saved settings.]
```

Order of the two rules, unchanged: Black artists first, then Clean. A song must pass both.

While a filter is on, anything added to the queue is checked the same way (search adds, Play Next, Jukebox requests,
Smart Shuffle picks, DJ swaps). A refused add shows the "Left out" notice instead of vanishing quietly.

A single song tapped in Browse or a collection is a new Play, so it starts a new session with both filters off
(§3.1). Inside a playlist that owns a setting, the playlist's rule still applies as it does today.

When the Black artists list updates while playing (it refreshes on foreground), set-aside songs whose artist is now on
it return, and upcoming songs are re-checked. Nothing audible changes.

## 6. Platform by platform

The app is dark-only on every platform (`preferredColorScheme(.dark)`, `PocketDJApp.swift:2496`; Android's palette is
the same navy), so there is no light variant to design.

On every platform the same three things hold after Levi's decision: a new Play shows both chips (or rows, or menu
checkmarks) off; with nothing playing they are dimmed or disabled; and a held queue restored at launch shows them as
they were. tvOS, CarPlay and Android reset on the same rule as the phone. On Android the reset goes in the
sequencer's new-queue entry, the counterpart of `play`; that entry was not traced for this document.

### 6.1 iPhone

- **Placement:** tier A, inline in the shuffle / repeat row, in the lower half of the screen under the transport, in
  one-handed reach. Nothing is added to the navigation bar.
- **Compact height (landscape):** the deck already hides the record; the row is unchanged and adds no height.
- **Collapsed mini bar:** status glyphs after the title; both toggles in the bar's long-press menu.
- **Haptics:** a selection tick on every toggle; the warning haptic (the one `BlackOnlyNoticeBanner` uses) with the
  "Nothing left" and "Left out" messages. No haptic for the automatic re-checks.
- **Details:** sheet with medium and large detents, drag to dismiss.
- **Long-press on a chip:** context menu with `What's Left Out…`.

### 6.2 iPad

- **Placement:** the deck lives in the sidebar column (200 to 280 pt, `RootView.swift:231`), so tiers B or C; the
  expanded Now Playing view gets tier A. In Slide Over and narrow Split View the app uses the iPhone layout.
- **Pointer:** `.hoverEffect(.highlight)` on each chip, clipped to the capsule; `.help()` text as on Mac.
- **Keyboard:** the same shortcuts as Mac (§6.3), so they appear in the ⌘-hold overlay and the iPadOS menu bar. With
  Full Keyboard Access the chips take focus between Shuffle and Repeat and toggle with Space.
- **Details:** a popover anchored to the `left out` pill; it becomes a sheet in compact width.

### 6.3 Mac

- **Menu bar:** `Controls` gains a divider and two checkmarked items under Mix Mode and DJ Mode:
  `Black Artists Only  ⌥⌘B` and `Clean Versions Only  ⌥⌘E`. Like DJ and Mix Mode they are disabled with
  nothing playing: a filter belongs to a queue.
- **Shortcuts, checked against the tree:** the Option-Command family is the app's existing pattern for Now Playing
  modes (⌥⌘M Mix Mode, ⌥⌘J DJ Mode, `PocketDJApp.swift:2831`, `:2836`). In use already: ⌥⌘S sidebar, ⌥⌘F filter,
  ⌥⌘P play focused, ⌥⌘M, ⌥⌘J. ⌥⌘B and ⌥⌘E are free in the app. ⌘B (Browser) and ⌘E are different chords. ⌥⌘C was
  avoided on purpose: it is the standard "Copy Style" in Apple's shortcut table. Neither chosen chord is in that
  table. If ⌥⌘E reads badly, ⌥⌘K is also free.
- **Pointer:** hover help on each chip (the tooltip text in §4.5). Right-click a chip: `What's Left Out…`.
- **Narrow windows:** the sidebar's 200 pt minimum gives tier C (icon chips plus the "Only" caption); the tooltip and
  the menu bar carry the names. The details popover has a fixed 320 pt width and anchors to the pill.
- **Sizes:** chips are 22 pt tall on Mac (the platform's control size), 28 pt minimum hit height.

### 6.4 visionOS

- **In the panel:** the same row, sized for eyes. Each chip is a real `Button` with a capsule border shape so the
  system highlight follows gaze; 44 pt tall visually inside a 60 pt hit region, chip centres at least 60 pt apart with
  16 pt between them (HIG, Eyes and Spatial Layout). Callout text, not caption. No custom hover effect.
- **Ornament:** a bottom ornament on the main window, `⏮ ⏯ ⏭ | Black artists · Clean`, narrower than the window.
  The sidebar (and with it the deck) can be collapsed on visionOS; an ornament keeps "frequently needed controls ...
  in a consistent location" (HIG, Ornaments) and its borderless buttons get the hover effect from the system. The app
  has no ornament today, so this is the last build step and can be cut without touching the rest.
- **Details:** popover from the pill, as on iPad.

### 6.5 tvOS

- **Placement:** a second row of buttons under the transport on `TVSetlistNowPlayingCard`
  (`TVRootView.swift:496`): `Black artists only` and `Clean versions only`, full names, same shape as the
  transport buttons. Default focus stays on Play / Pause; one swipe down, one click.
- **State:** the focus platter turns a focused button white, so colour cannot carry state. On shows the filled icon
  and the label gains ` · On` ("Black artists only · On"). This follows the existing tvOS collection toolbar button
  (`CollectionPlayMenu.swift:113`).
- **Remote:** click toggles. Nothing is hidden behind a long-press. The notice appears under the title.
- **No details sheet:** the count sits in the queue heading, "Up next (28) · 12 left out", and the problem line is a
  focusable row with its button.

### 6.6 CarPlay

What the templates allow: the Now Playing template takes at most five custom buttons ("Specify a maximum of five
buttons", `updateNowPlayingButtons`), and the app already uses all five when a recommendation queue is playing
(shuffle, repeat, ♥, 👍, 👎; `CarPlayScene.swift:702`). Only an Up Next list may be pushed over Now Playing.

- **No Now Playing button.** There is no free slot, and an unlabeled glyph is the wrong control at speed.
- **Up Next list:** a first section, header `Play only`, with two rows: `Black artists only` and
  `Clean versions only`, detail text `On` or `Off`, a checkmark accessory when on. Tapping a row toggles it and
  updates the section in place. No further screen, no confirmation, no counts to read.
- **At a glance:** when a filter is on, the queue section's header reads `Up Next · Black artists only`.
- **Safety:** the change takes effect at the next song, so a tap never makes the car go quiet. If nothing is left,
  the queue section shows one row, `Nothing else matches`, and tapping it undoes the change.
- **Voice:** "Turn on clean versions only in PocketDJ" through the App Intent (§8.9), so the driver need not touch
  the screen at all. Said with nothing playing, it answers "Nothing is playing." and changes nothing.
- The CarPlay UI cannot be tested headlessly in this repo; the command layer in `CarPlayModel` is what gets unit tests.

### 6.7 Widgets, Lock Screen, Apple Watch

- **Home Screen widgets** (small, medium, large; `PocketDJWidgets`): status only. Medium and large show the two
  glyphs after the title when on. No toggle button: the widget row is already six glyphs wide and a stray tap would
  change what plays.
- **Lock Screen:** the system Now Playing card cannot host custom controls, and the widget has no Lock Screen
  families. A Control Center / Lock Screen control for each filter (`ControlWidgetToggle`) is a clean later addition
  that rides the same App Intent. Not in v1.
- **Apple Watch:** there is no watch target. Nothing to do.

### 6.8 Android

- **Placement:** two Material 3 `FilterChip`s under the transport row in `NowPlayingScreen`, replacing the ⋯ menu
  (`NowPlayingBlackOnly.kt`). Labels `Black artists only` and `Clean versions only`, full
  names with no "Only" caption, because Material chips stand alone. They wrap to two lines of chips on narrow phones.
- **State:** selected chips show the leading check icon (the Material pattern: the checkmark appears "only when the
  user has selected the chip") on `PdjAccentContainer` with `PdjAccent` text; unselected use the `PdjOutline` stroke.
  The 48 dp minimum touch target comes from Compose's minimum interactive size; do not override it.
- **Details:** a `ModalBottomSheet` with the same content as §4.4, opened from a `12 left out` assist chip in the Up
  Next header or a long-press.
- **Widget (Glance):** the status glyphs, as on iOS.
- **Behaviour:** Android already marks rows instead of removing them, so off restores today. It needs the Clean
  session switch (`cleanOnlyProvider` is playlist-only, `SetlistSequencer.kt:72`) and the new copy.

## 7. Accessibility

- **VoiceOver / TalkBack:** each chip is a toggle (`.isToggle`), label = full name, value as in §4.1, hint as in
  §4.5. The "Only" caption is hidden; the pair is a group labelled "Play only". Order: Shuffle, Black artists only,
  Clean versions only, Repeat. After a toggle the notice text is posted as an announcement, so the counts are heard.
  The pill reads "12 songs left out. Shows what's left out."
- **Dynamic Type:** chips scale with the caption style. At accessibility sizes tier D stacks two full-width chips
  with full names; nothing truncates and no label drops to an icon. The details sheet is a plain scrolling list.
- **Reduce Motion:** the chip changes by cross-fade only (no scale or bounce); queue rows leave and return by fade
  instead of sliding; the icon swap is instant.
- **Contrast** (on `Theme.bg` #0b0f1a): `accent` text 7.9:1; `accent` on the lit chip fill 5.9:1; `fgDim` text
  7.5:1. All pass AA for small text. The off chip's `border` stroke is only about 1.5:1, so the label carries the
  shape; with Increase Contrast on, the stroke switches to `fgDim`. State is never colour alone: outline icon versus
  filled icon, and the spoken value.
- **Hit areas:** 44 pt iOS and iPadOS, 28 pt Mac, 60 pt visionOS, the system button on tvOS, 48 dp Android.
- **Differentiate Without Color:** already satisfied by the icon change; additionally the lit chip's label is
  semibold and the off chip's regular.

## 8. Engineering notes

### 8.1 Model: a per-session choice for each filter

`SetlistPlayer`. The existing `blackOnlySession` (`:1395`) is a sticky Bool kept in UserDefaults
(`pdj.blackOnlySession`, written at `:1424` and again by `restore` at `:6320`). Levi's decision retires that: the
choice now lives only in the session and its snapshot.

```swift
enum FilterChoice: String, Codable { case on, off }          // nil = not touched: follow the playlist
private(set) var blackOnlyChoice: FilterChoice?              // replaces blackOnlySession; no UserDefaults
private(set) var cleanOnlyChoice: FilterChoice?
func blackOnlyActive(sourceSetlistId: String?) -> Bool       // choice == .on, or choice == nil && origin flag
func cleanOnlyActive(sourceSetlistId: String?) -> Bool       // same shape
func setCleanOnly(_ on: Bool)                                // session only
func requestBlackOnly(_ on: Bool) async                      // the chip's entry: awaits the list (3 s) before on
func resetFilterChoicesForNewSession()                       // both to nil; returns which were on, for the notice
var filterStatus: ListeningFilterStatus { get }              // what every surface renders
```

`.off` exists so a session can switch off a playlist's own setting (§3.1). If Levi declines that (§9, item 1), the
type collapses to a Bool and the playlist flag is OR-ed in as today.

**Where a session starts.** `play(_:sourceSetlistId:...)` (`SetlistPlayer.swift:1097`) is the funnel that replaces
the queue. It calls `resetFilterChoicesForNewSession()` first, before its own Black gate, with three exceptions that
are the *same* session and must not reset:

- its own re-entry after waiting for the list (`:1105`);
- a Remote speaker mirroring a host queue (`startIndex` / `startPaused` callers): it takes the host's choices;
- `restore(from:)` (`:6315`), which does not go through `play` and reads the choices from the snapshot.

`stop()` (`:1661`) clears the choices too. The callers of `play` were traced for this revision and are listed in
§3.1; the only same-session callers are the three above. The reset goes after the empty-queue guard (`:1124`), so a
refused Play leaves the old session untouched, and before the controller redirect (`:1128`), so a controller's new
set resets the shared session.

Delete the UserDefaults key on first launch of the new build and ignore `Snapshot.blackOnlySession == true` only if
the snapshot is older than the build; simplest is to map an old `true` to `.on` for that one restored session.

```swift
struct ListeningFilterStatus: Equatable {
    struct One: Equatable {
        var on: Bool                    // in force for this session
        var choice: FilterChoice?       // this session's own choice, nil when untouched
        var collectionName: String?     // non-nil when the playing collection's flag is on (drives the glyph)
        var applying: Bool
        var leftOut: Int                // set-aside rows owed to this filter
    }
    var black: One
    var clean: One
    var cleanSwapped: Int               // upcoming rows playing a clean edition because of the filter
    var artistsNotListed: [String]      // distinct, sorted; feeds requestDescentResearch
    var problem: Problem?               // .nothingLeft, .listUnavailable, .listDidNotLoad
    var countsKnown: Bool               // false while the catalog is empty
    var hasSession: Bool                // false when idle: chips and menu items are disabled
}
```

Every surface (deck chips, mini bar, menus, Controls menu, tvOS, CarPlay model, widget snapshot) reads
`filterStatus` and calls the two setters. No surface reasons about flags itself.

Persist in the snapshot only: `Snapshot.blackOnlyChoice: FilterChoice?` and `Snapshot.cleanOnlyChoice: FilterChoice?`
beside the old `blackOnlySession` (`PlaybackSessionStore.swift:143`), optional, no schema bump. `persistSession`
(`SetlistPlayer.swift:6601`) writes them; `restore` (`:6318`) reads them and no longer touches UserDefaults.

Switching off a playlist's own setting needs the rows that playlist left out. Black is applied inside `play`
(`:1117`), so those rows can go to the set-aside list (§8.2) instead of being dropped. Clean is resolved upstream in
`CollectionsStore.playNow`, before the player sees the rows; it has to hand the dropped rows and the pre-swap ids to
the player the same way. This is the costly part of §3.1's playlist rule.

### 8.2 Set aside instead of delete (the "off puts things back" work)

Today `reapplySessionGatesToUpcoming` deletes failing rows (`:1477`) and restore drops them (`:6327`). Replace the
delete with a move into a side list. `queue` keeps its meaning (only rows that can play), so the 7,000 lines that read
`queue` stay correct. This is why a side list is preferred over porting Android's per-row skip flag.

```swift
struct SetAside: Equatable { var item: Item; var anchor: UUID?; var black: Bool; var clean: Bool }
private(set) var setAside: [SetAside]      // cleared in play() (:1162 neighbourhood) and stop()
```

Two pure functions in a new `Models/ListeningFilters.swift`, unit-tested without a player:

- `partition(tail:refuses:) -> (kept: [Item], aside: [SetAside])`: `anchor` is the uid of the row just before it in
  the full original order (which may itself be set aside).
- `restore(queue:index:aside:stillRefused:) -> (queue: [Item], aside: [SetAside])`: walk `aside` in order; a row
  still refused by a filter that is on stays; otherwise insert it after its anchor when the anchor is the current row,
  an upcoming row or a row just restored; if the anchor has already played, the row's turn has passed and it is
  discarded for this run; if the anchor is gone for any other reason, append at the end. The same `Item` (same `uid`)
  is re-inserted, so `canonicalOrder` (`:338`) still knows it and shuffle-off ordering holds.

Call `restore` from: both setters when turning off, `onBlackOnlyChanged`, and `blackCredits.onLoaded`
(`PocketDJApp.swift:1022`), which gives mid-run re-inclusion for free. Snapshot: `Snapshot.setAside: [AsideRow]?`
(a `Row` plus the anchor's index), optional.

### 8.3 The Clean session path

`stampEditions` (`:1490`) and `stampEditionsPure` (`:1240`) only **lock** rows when the run is clean-only; they never
substitute or drop, because `CollectionsStore.playNow` did that upstream (`CollectionsStore.swift:2566`). A session
switch has no upstream. Add one function and use it at every funnel that calls `applyBlackOnly`:

```swift
func applyCleanOnly(_ items: [Item], sourceSetlistId: String?) -> (kept: [Item], refused: [Item])
// off -> unchanged. on -> for each row: cleanOnlyDrop(id) -> refused;
// else let d = editionDecider?(id, true): if d.edition != nil && d.catalogId != nil,
// stamp variant / editionLocked = true / editionCatalogId and set sessionClean = true; else unchanged.
```

Funnels (each has the Black call today): `play` `:1121`, `replaceUpcoming` `:2041`, `appendToQueue` `:2089`,
`insertNextInQueue` `:2101`, `insertInQueue` `:2113`, `insertRandomInQueue` `:2132`, `replaceUpcomingSegment`
`:6996`, `restore` `:6327`, plus `prepareStamped` `:1221`. `cleanOnlyRefuses` (`:1289`) switches from
`cleanOnlyOrigin` to `cleanOnlyActive` so `rowPlayable`, `mayStartRow` and ⏮ honour the session switch.

New `Item.sessionClean` (excluded from equality, rides the snapshot row): marks a clean stamp made by the session
switch, so off can clear exactly those (`variant`, `editionLocked`, `editionCatalogId`) and re-run `stampEditions`
for the global preference. A stamp frozen by a clean-only playlist or take is never cleared.

`EditionPolicy` rule 1 (`CleanOnly.swift:71`) widens in words only: "the collection **or the session** carries
clean-only, so clean wins over Prefer explicit". `decide(collectionCleanOnly:)` is called with
`cleanOnlyActive(...)`; no new branch.

Single taps: unchanged. A tapped song starts a new session (§3.1), so `CollectionSongRow.swift:802` keeps passing only
`cleanOnlyCollection`, and the session half of `refusesSingleSongPlay` (`SetlistPlayer.swift:1284`) is removed.

### 8.4 Turning Black on without a list

`setBlackOnlySession(true)` turns on at once; with no list every later row fails `mayStartRow` (`:1351`) and the run
holds silently at the end of the current song. For a tap in Now Playing that is dead air. `requestBlackOnly`
awaits `awaitBlackCredits(3)` first and only then calls the setter; on a miss it leaves the switch off and sets
`problem = .listDidNotLoad`. The existing blind hold stays as the fail-closed backstop for a switch that was already
on at launch.

### 8.5 Views

- `ListeningFilterChips` (new, `Views/ListeningFilterChips.swift`): the `ViewThatFits` tiers of §4.2. Placed in
  `NowPlayingDeckCluster.shuffleRepeatRow` (`NowPlayingPanel.swift:858`): tier A is the row's middle (replace the
  `Spacer()`), tiers B to D render as a second row. Shown whenever the row is (`sequencer.isRunning`).
  Ids: `np-filter-black`, `np-filter-clean`, `np-filter-problem`, `np-filter-leftout`.
- `ListeningFilterDetails` (new): §4.4. Reuses the research call from `BlackOnlyCollectionItems.research()`
  (`BlackOnlyMenuItems.swift:58`).
- Up Next header pill: `NowPlayingPanel.swift:465`, after the `Collection` pill.
- `ListeningFilterMenuItems` (new): both toggles for menus. Replaces `BlackOnlyMenuToggle` at
  `NowPlayingPanel.swift:675` and joins the mini bar menu at `:1049`.
- Mac / iPad: `NowPlayingControlCommands` (`PocketDJApp.swift:2823`): two `Toggle`s, not disabled when idle. Widen
  its `#if os(macOS)` fence to iPadOS for these two items.
- tvOS: `TVSetlistNowPlayingCard` (`TVRootView.swift:400`), a second `HStack` under `transport`.
- CarPlay: `CarPlayModel` gains `filterStatus()` / `toggleFilter(_:)`; `upNextSections()`
  (`CarPlayScene.swift:997`) prepends the section; refresh through the existing observer fan-out.
- Widgets: `NowPlayingSnapshot` gains `blackOnly: Bool?`, `cleanOnly: Bool?` (optional, decoded leniently like the
  rest); `TitleBlock` draws the glyphs.
- visionOS ornament: `.ornament(attachmentAnchor: .scene(.bottom))` on the root view under `#if os(visionOS)`.

### 8.6 Gaps found

Confirmed by reading the code:

1. **No Clean session switch on either platform.** Apple: only `cleanOnlyOrigin` (`SetlistPlayer.swift:1269`), no
   field in the snapshot (`PlaybackSessionStore.swift:141`). Android: `cleanOnlyProvider` is the playlist's flag only
   (`SetlistSequencer.kt:72`).
2. **Apple: off never restores.** `setBlackOnlySession(false)` reaches `reapplySessionGatesToUpcoming`, whose off
   branch is a no-op (`SetlistPlayer.swift:1446`); on deletes rows (`:1477`). Android restores
   (`SetlistSequencer.kt:744`). The two platforms disagree today.
3. **The Apple toggle is close to invisible.** Only in the record's long-press menu (`NowPlayingPanel.swift:675`).
   Missing from the mini bar menu (`:1049`), fenced out of tvOS (`:672`), absent from the Mac Controls menu
   (`PocketDJApp.swift:2828`), CarPlay and the widget snapshot.
4. **`stampEditions` cannot apply clean by itself** (`SetlistPlayer.swift:1253`, `:1509`): it locks, it does not
   substitute or drop.
5. **Flipping a playlist's Clean flag while it plays changes nothing in the running queue.** `setCleanOnly`
   (`CollectionsStore.swift:1070`) fires no hook; only Black has one (`noteBlackFlags`, `:2737`, wired at
   `PocketDJApp.swift:1029`). A separate bug; §3.1 no longer depends on it.
6. **Mix tab crates ignore clean-only.** `MixResolver.swift:42` applies only the Black gate.
7. **Turning Black on with no list holds the queue silently** at the next song (`:1351`, `:1421`). See §8.4.
8. **A queue emptied by the filter ends in plain `stop()`** with no message (`:5635`).
9. **The safety seed never hears about clean.** `MusicSeed.Filters(blackOnly: ..., editionPolicy: nil)`
   (`SetlistPlayer.swift:784`).
10. **Mac Controls menu is fenced to macOS** (`PocketDJApp.swift:2827`), so iPad keyboards get no mode shortcuts.
11. **The Black session switch is sticky today, against Levi's decision.** It is read from and written to UserDefaults
    (`SetlistPlayer.swift:1395`, `:1424`, `:6320`), and its doc comment says "Applies to every run until switched
    off" (`BlackOnlyMenuItems.swift:98`). Nothing resets it in `play` (`:1097`). Android keeps it in a field on the
    sequencer (`SetlistSequencer.kt:81`) and in its snapshot; whether Android clears it on a new queue was not traced.
12. **A playlist's Clean rule drops rows before the player sees them** (`CollectionsStore.playNow`), so a session
    cannot bring them back without new plumbing (§8.1).

Suspected, not verified:

- `am:<storeID>` rows (unowned releases, Jukebox Apple Music inserts) and YouTube rows are unknown ids, so
  `CleanOnly.resolve` passes them untouched (`CleanOnly.swift:36`). If such a track is explicit, Clean would play it.
  Needs a check of whether those rows carry an explicit flag anywhere.
- On a Backseat / Remote **controller**, mode setters are not forwarded (`redirectedToRemote` covers transport only,
  `SetlistPlayer.swift:1128`), so a chip tapped there would change only the controller's own switch. Likely right
  answer: hide the chips on a controller and show the host's state. Not traced through `Remote/`.
- The session Black switch also narrows rip, burn and Mix crate lists through `CollectionsStore.blackOnlyFiltered`
  (`CollectionsStore.swift:2720`). That looks intended for Black; the Clean session switch should **not** copy it
  (listening only). Worth a sentence in the details footer if Levi agrees.
- Whether a DJ blend called off in its pre-roll is truly inaudible was read from the guard, not heard on a device.

### 8.7 Copy to change with this work

| Now | File | Becomes |
|---|---|---|
| "Skipped: not a researched Black artist (Black artists only)" | `SetlistPlayer.swift:1295` | "Left out: this artist isn't on the Black artists list." |
| "Not a Black artist / not yet researched — skipped (Black artists only)" | `SetlistSequencer.kt:3091` | the same sentence |
| "N songs' artists not yet researched" | `BlackOnlyMenuItems.swift:43` | "N songs' artists aren't on the Black artists list" |
| "Research these" | `BlackOnlyMenuItems.swift:47` | "Ask for a Lookup" |
| "Black-artist list not loaded" | `SetlistPlayer.swift:1294` | "Waiting for the Black artists list." |
| tooltip "Only play songs by researched Black artists" | `CollectionPlayMenu.swift:120` | "Plays only songs by artists on the Black artists list." |

### 8.8 Edge cases

- Both filters on, then one off: only rows set aside by that filter alone return; a row refused by both stays.
- Shuffle or Smart Shuffle re-plans while rows are set aside: anchors move with their rows; a missing anchor appends.
- Repeat All wrap: the set-aside list is re-evaluated at the wrap; rows whose turn had passed are back for the pass.
- Repeat One on a song that fails: it is the current song, so it keeps repeating. The notice says so: "This song
  keeps repeating. Black artists only starts when you move on."
- Pocket Wheel run (100 derived songs): left-out rows are not re-drawn in v1; the run is shorter.
- A playlist with its own setting, chip tapped off, then the same playlist played again: a new session, so the
  playlist's setting is back in force and the chip is lit with the glyph.
- Adding a whole playlist to the current queue (Add to Queue, Play Next) is the same session: the session's filters
  apply to the added songs; that playlist's own saved setting does not come with it.
- Device mode: a clean edition that is not burned is skipped and lazily requested, as in a clean-only playlist today
  (`SetlistPlayer.swift:6110`).
- Jukebox guest requests while filtered: refused requests need the "Left out" wording sent back to the guest.
- Relaunch: the held session restores with its filter choices and the set-aside list; nothing sounds until ▶. A
  relaunch with nothing to restore shows both chips dimmed.
- A Play refused before it starts (nothing playable, list not loaded for a Black playlist): the old session and its
  filters stay as they were. The reset happens only when the queue is actually replaced.
- A Remote speaker or Backseat join mirrors the host's choices; it does not start with them off.
- The list shrinks (a correction): upcoming rows that now fail are set aside at the next refresh; the current song
  finishes.

### 8.9 App Intent

`SetListeningFilterIntent(filter: .blackArtists | .cleanVersions, state: on | off | toggle)` beside
`SetMixModeIntent` (`Intents/SiriIntents.swift:118`), registered in `PocketDJShortcuts`. It serves Siri, Shortcuts,
CarPlay voice, the Action button and the later Control Center controls. It calls the same two entry points.

### 8.10 Tests

Pure (`ListeningFiltersTests`):

1. `partition` keeps order, records anchors, chains anchors through consecutive set-aside rows.
2. `restore` returns rows after their anchors; passed anchors discard; missing anchors append; same uids come back.
3. on, then off, with no playback movement, yields the identical queue (order and uids).
4. Both filters: per-filter attribution, and turning one off returns only its rows.

`SetlistPlayerTests` additions:

5. Clean on mid-run: current row untouched; explicit-with-clean rows carry `.clean`, locked, `sessionClean`;
   explicit-without-clean rows are set aside; untagged and unknown ids untouched.
6. Clean off: `sessionClean` stamps cleared; a clean-only playlist's frozen stamps are not.
7. Clean beats Prefer explicit while the session choice is on.
8. Every insert funnel (append, next, before, random, replace, segment) applies both filters.
9. Black on with the list missing: `requestBlackOnly` leaves the switch off and sets the problem; no blind hold.
10. Empty tail: `problem == .nothingLeft` while the current row keeps playing; Undo restores the tail.
11. DJ pre-roll with the incoming row set aside: fade start refuses, index unchanged, a new plan targets the new next.
12. Snapshot round trip: both choices, `setAside`, `sessionClean`; an old snapshot decodes with all absent; restore
    keeps the choices and writes nothing to UserDefaults.
13. Credits landing mid-run returns newly listed set-aside rows.
14. `filterStatus` counts: left out, swapped, artists not listed, `countsKnown` false with an empty catalog.
15. Playlist-owned setting: the chip starts lit; `.off` returns the playlist's left-out rows; the playlist's saved flag
    is unchanged; playing it again filters again.
15a. New session resets: `play` with a new queue clears both choices and reports which were on; add-to-queue, Play
    Next, shuffle re-plan, Repeat All wrap, pause / resume and `restore` do not; `stop()` then `play` does; a refused
    `play` does not; a Remote mirror takes the host's values.
15c. Same-session funnels keep the choices: `appendRunRows` (pocket top-up), `appendToQueue`, `insertNextInQueue`,
    `insertInQueue`, `insertRandomInQueue`, `replaceUpcoming`, `replaceUpcomingSegment`, the safety buffer, and
    `play` under `applyingRemote`. The re-entry after waiting for the list resets once, not twice.
15d. The "New queue." notice is posted only when a choice was `.on` at the reset, and names the right filter or both.
15e. Idle: `filterStatus.hasSession` is false, both setters are no-ops, and the Siri intent answers "Nothing is
    playing." without changing anything.
15b. DJ Mode and Mix Mode are still remembered across the same new `play` (guards the two rules against each other).

UI (`NowPlayingFilterUITests`, iPhone and iPad; Mac per the repo's exclusive-display rule):

16. Chips exist with ids, toggle, and report value On / Off; the pill appears with a seeded mixed queue.
17. Tier C at a 200 pt sidebar: both chips still present and hittable.
18. Mac Controls menu items exist, are disabled when idle, and carry ⌥⌘B / ⌥⌘E.

`CarPlayModelTests`: `toggleFilter` flips the switch and `filterStatus()` reflects it.
Android: mirror 5 to 8, 12 and 14 (`CleanOnlySessionTest`, extending `BlackOnlyToggleTest`), plus a Compose test for
the chips' selected state and content descriptions.

### 8.11 Build order

1. `ListeningFilters.swift` (pure partition / restore) and its tests.
2. Set-aside in `SetlistPlayer` for the existing Black switch: off restores. Snapshot field. (Fixes gap 2 alone.)
3. Session choices: audit `play`'s callers, add the reset, retire the UserDefaults key (gap 11). Then the Clean
   choice: `applyCleanOnly`, funnels, `sessionClean`, snapshot. (Gaps 1, 4.)
4. `requestBlackOnly`, the nothing-left problem, `filterStatus`. (Gaps 7, 8.)
5. `ListeningFilterChips` in the deck, the Up Next pill, the details sheet, new copy. iPhone and iPad first.
6. Menus: record and mini bar menus, Mac / iPad Controls items and shortcuts.
7. Playlist-owned setting: lit chip with glyph, session `.off`, the upstream Clean plumbing. (Gap 12; gap 5 alongside.)
8. tvOS row; CarPlay section; widget glyphs; App Intent.
9. Android: session choices with the same reset rule, FilterChips, bottom sheet, copy.
10. Mix tab clean gate (gap 6) and the safety seed (gap 9).
11. visionOS ornament. Optional.

Steps 1 to 5 are the feature. Each later step ships on its own.

## 9. Defaults, unless Levi objects

Settled by Levi: the filters reset every new playback session; DJ and Mix Mode are still remembered (§3.1).

Each item below has a default. It is what gets built if nothing is said.

1. **A playlist's own saved setting, seen from Now Playing. Default: lit chip with the playlist glyph; one tap turns
   it off for this session only; the playlist is never written** (§3.1). Otherwise: a lit chip that only explains
   and points to the playlist's menu, which is less work (it avoids gap 12).
2. **An emptied queue. Default: say so at once with Undo, and let the music end after the current song.** Otherwise:
   keep playing matching songs from the library, a bigger feature for later.
3. **The line when a new Play clears a filter. Default: yes, one line, once: "New queue. Black artists only is
   off."** It shows only if a filter was on. Otherwise: the chips just show off.
4. **Mac shortcuts. Default: ⌥⌘B and ⌥⌘E.** Both are unused in the app (every Option-Command chord in the tree is M,
   J, F, S or P) and neither is a macOS system shortcut or in Apple's standard table. Otherwise: ⌥⌘K for Clean.
5. **The visionOS ornament. Default: not in the first build.** The chips in the panel are the feature; the ornament
   is step 11 and ships later if wanted.
6. **Icon for Black artists. Default: keep `person.fill`,** already shipped in the collection toolbar.

## 10. Sources checked

Apple Human Interface Guidelines, read 2026-12-30: Toggles ("Outside of a list, use a button that behaves like a
toggle, not a switch"; "Avoid relying solely on different colors to communicate state"), Eyes and Spatial Layout
(centres "at least 60 points apart", "16 points or more of space between them"), Ornaments ("frequently needed
controls or information in a consistent location"), Buttons and Accessibility (control sizes: iOS 44 pt, macOS 28 pt,
visionOS 60 pt, tvOS 66 pt defaults), Keyboards (the standard shortcut table; "Prefer the Command key as the main
modifier"), CarPlay ("minimal interaction"). CarPlay framework: `CPNowPlayingTemplate.updateNowPlayingButtons(_:)`
("Specify a maximum of five buttons") and the template's note that only an Up Next list is pushed over it. Android:
the Compose chip guide (filter chips; the check icon shown only when selected). The Material 3 chips page did not
load, so the 48 dp figure rests on Compose's default minimum interactive size, not on a quoted line.
