# "Hey DJ" voice play: plan

**Recommendation:** build one shared resolver, a Siri door and a hold-to-talk button. Don't build the in-app "Hey DJ" listener.

## Read in code or data
- **Shortcut slots:** all 10 are used (`PocketDJShortcuts.swift:11`).
- **Audio session:** playback uses exclusive `.playback` (`PlayerEngine.swift:1046`, `MixEngine.swift:7797`). Dictation switches to `.playAndRecord` with A2DP, then restores (`FeedbackDictation.swift:184, 244`). Playback won't re-arm its session while `micCaptureActive` is set (`PlayerEngine.swift:1038`).
- **On-device speech:** already enforced (`FeedbackDictation.swift:149, 194`).
- **DJ Mode:** the 12-30 code read was that any fresh `play()` turns it off (`SetlistPlayer.swift:1176`). Levi decided: DJ Mode and Mix Mode stay on if they were on before, for every kind of play. The voice path does nothing special.
- **Matching, tested on the local index's 6,006 album artists:**
  - "Kaylee", "Kelly", "Clay" and "Cali Maestro" share K, Le Maestro's consonant key, and no other artist has it.
  - "K the Maestro" misses that key but is 2 edits away.
  - "The Maestro" is also 2 edits away, so edit distance alone is unsafe.
  - Sound alone is unsafe too: Charlie Wilson and Keri Hilson collide.
- **Dates:** the newest K, Le Maestro add in the local snapshot is June 2023, and the snapshot ends 2026-07-28. **Check the live catalog for the album Levi means.**

## First version
1. `DJRequestResolver`, pure.
2. `AskDJIntent`: "Hey Siri, ask the DJ in PocketDJ", then "What should I play?" Free text can't sit inside a shortcut phrase. Give it Create Pocket's slot; that intent stays in Shortcuts.
3. Hold-to-talk in Browse, beside Shazam.
4. Album and artist support in the iOS 27 Siri path.

**To get closer to literal "Hey DJ":** iOS Vocal Shortcuts (Accessibility) may be able to run `AskDJIntent` from a custom phrase. This is from memory; test it on his phone.

**Later:** mic in Now Playing, "no, the other one", model fallback.

## Resolver
`resolve(text, albums, songs, collections, dates, now, calendar) -> .play(match) | .ask([≤5]) | .none`

**Parse, in order**
1. Fold with `IntentSongMatcher.wordKey`. Strip leading "hey/ok/yo dj", "play/put on/throw on", "that/the/my/some". "Shuffle" sets a flag.
2. Try the full remainder as a literal title first. This protects *Last Year Was Weird, Vol. 2* and *Yesterday Was Forever*.
3. Remove a time phrase only at the end, or after "I added/got/bought/saved".
4. Kind:
   - album/record/LP/EP → album
   - song/track → song
   - playlist/pocket → existing collection matcher
   - "something by/some X" → artist
   - otherwise any
5. Split on "called/named", the last "by", or "X's Y". Otherwise test the remainder as artist, title, then artist+title.

**Artist tiers**

| Tier | Rule |
|---|---|
| Exact | Compact names equal, ignoring a leading "the" |
| Strong | Within `FuzzyMatch.errorBudget`, and same first consonant sound |
| Weak | Same sound key (≥5 consonants) but over budget: always ask |

Artist matching includes the lead name of a collaboration ("K, Le Maestro & Riian Raquel"). One-word queries need exact or strong.

**Time windows (days ago)**

| Phrase | Window |
|---|---|
| today / yesterday | calendar day |
| the other day | 1–7 |
| last week | 5–16 |
| a couple of weeks | 9–24 |
| a few weeks | 12–56 |
| last month | 20–65 |
| a few months | 50–190 |
| recently / new / latest | newest first |

**Album date:** the median of its dated tracks, so one late track doesn't make an old album look new. Get dates by passing only candidate tracks to `AppModel.addedAtBySongId` (1161), which keeps overrides and owner scoping.

**Copies:** merge only identical artist+title across sources, and share the date. Don't strip "- EP": *Nostalgia - EP* and *NostalGia* are different records. For "album", rank "- Single" last.

**Decide** (artist tier first, then date)
- One exact/strong candidate, or only one inside the window: play.
- Several inside the window: ask.
- None inside: ask, nearest first, with dates.
- Undated: never removed, ranked below in-window. Play if it's the only candidate.
- No time words and several albums: ask.

**On-device model:** not needed. If added later, it may only rewrite text into parsed fields, never choose the music.

## Files
- **New `Intents/DJRequestResolver.swift`**.
- **New `Intents/IntentServices+DJ.swift`**: cached album/artist rows (pattern: `IntentServices+Siri.swift:52`), then `playAlbum` (`IntentServices.swift:277`), `playSong` or `playSongIds`.
- **New `Intents/AskDJIntent.swift`**: `AudioPlaybackIntent` with a String parameter and a "which one?" prompt.
- **`PocketDJShortcuts.swift:104`**: swap the slot.
- **`AudioSchema27.swift`**: album/artist cases (410), `perform` (483) and `AddToPlaylist` guard; value query (549) and album query (226) call the resolver. Whether the schema macro accepts those cases needs a compile.
- **New `Views/DJTalkButton.swift` and controller**: reuse `FeedbackSpeechEngine`. On release, wait briefly for late text; the existing controller drops it (`FeedbackDictation.swift:102, 116`).
- **`FeedbackDictation.swift:192`**: optional `contextualStrings` (recently added artists).
- **`BrowseView.swift:287`**: place the button.
- **`project.yml:212, 219`**: update permission text.

## Behavior
- **Hold-to-talk:** pause, listen, restore the session, then play. Resume if nothing matched. Disable during mix recording, as Shazam does (`ShazamButton.swift:29`), or other mic capture.
- **DJ Mode:** the album plays in order. DJ Mode and Mix Mode stay on if they were on before (Levi, 12-30); voice play does not change them.
- **Live stream:** a listener's stream is replaced. While an Auto-DJ mix is running for others, confirm first. I didn't trace Mix-to-Now-Playing handoff.
- **Remote controller:** plays on the session's speaker (`SetlistPlayer.swift:1128`).
- **Locked/CarPlay:** Siri only. The intent type runs without opening the app. CarPlay's four tabs are full (`CarPlayScene.swift:129`).
- **Privacy:** in-app audio stays on the phone; don't log transcripts. Apple handles Siri audio, so don't promise on-device there.

## Why not an in-app listener
It would hold `.playAndRecord` all session. I'd expect speaker music in the mic, false triggers, battery drain, a constant mic indicator, and conflicts with Studio, Shazam and recording. A2DP-only should avoid call-quality Bluetooth, but uses the phone's own mic. It also stops when the app leaves the screen.

## Tests
Fixture: K, Le Maestro with *Whip Music* (2021), *Hue.* (2019), "New" (24 days ago).

| Say | Expect |
|---|---|
| hey dj play that k le maestro album i added a few weeks ago | plays New |
| same, "Kaylee" / "K the" Maestro | plays New |
| play the k le maestro album | asks |
| play whip music by k le maestro | plays it |
| two albums in window | asks |
| none in window | asks, with dates |
| only an undated vinyl match | plays it |
| same album in two sources | one result |
| play last year was weird vol 2 | title, not a date |
| play kaylee minogue | Kylie Minogue only |
| play the maestro / play mozart (absent) | never K, Le Maestro |
| charlie wilson | never Keri Hilson |
| "hey dj", or silence | nothing plays |

Also test month/DST boundaries, non-owner dates, the onboarding veto, late transcripts, and resume after no match.

## Only a real phone can prove
- What dictation hears for this artist, especially over music.
- Whether Siri passes "a few weeks ago" through.
- Bluetooth and CarPlay route changes.
- Whether opening the mic interrupts Apple Music, and whether it resumes.
- Locked-phone follow-up questions and Vocal Shortcuts.

**Main risk:** a confident wrong album. When unsure, ask.

### Critical Files for Implementation
All under `apple/PocketDJ/`:
- `apple/PocketDJ/Intents/IntentSongMatcher.swift`
- `apple/PocketDJ/Intents/IntentServices.swift`
- `apple/PocketDJ/Intents/AudioSchema27.swift`
- `apple/PocketDJ/Intents/PocketDJShortcuts.swift`
- `apple/PocketDJ/Games/InThePocket/FeedbackDictation.swift`