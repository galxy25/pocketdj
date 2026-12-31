# Display telemetry: know when a screen shows the wrong song

## Why
Levi (12-30): the in-app Now Playing screen sometimes keeps an old **title and cover** while the lock
screen keeps updating, around CarPlay trips and runs. Two weeks of phone logs show the player always
moved to the new song, and the widget (which reads the same `SetlistPlayer.queue[index]` as the deck)
showed the new title within about 2 s. So the likely failure is the screen not redrawing, and nothing
logs what a screen shows. This must be caught the next time, with enough detail to find the cause.
**The cause is not known. Do not write the code as if it were.**

## 1. Five layers, compared
| Layer | Source |
|---|---|
| audio | the engine that owns the sound: its current song id |
| model | `SetlistPlayer.queue[index]` |
| card | last lock-screen publication (`NowPlayingCardPublisher`) |
| widget | last `WidgetSync` publication |
| shown | what each visible in-app surface last COMMITTED: deck, mini bar, expanded view, details sheet, Apple TV |

`shown` comes from a small modifier, `.reportsShown(surface:songId:title:coverAlbumId:)`, using
`onChange(of:initial:)` plus appear/disappear. If SwiftUI stops updating the view, the report goes
stale too, and that is the signal. It must never read the model itself. The cover reports the album
whose picture is actually drawn, not the one requested.

Expected differences are not faults: the details sheet belongs to the song it was opened for; Mix owns
the card during a Mix session; a single song played over a held set; a clean or other edition of the
same song; an Apple Music start still resolving; Reduce Motion or a paused deck.

## 2. When to compare
2 s after a song change, 1 s after returning to the foreground, on CarPlay connect and disconnect, and
every 30 s while the app is active and playing. A difference counts only if a second look 3 s later
still sees it. Off-screen surfaces and a backgrounded app are not compared.

## 3. What a mismatch records
One `[display] MISMATCH` line and one incident bundle (`display-stale`, existing rate limits), with:
all five layers and how old each is; every connected scene and its activation state; SwiftUI
`scenePhase` next to `UIApplication.applicationState`; CarPlay connected or not; output route type;
time since the deck last redrew and since the last touch; open sheets; seconds since foreground;
main-thread delay; low power, thermal state, Reduce Motion; memory; build. The bundle includes the
state timeline (4).

## 4. State timeline
A ring buffer in memory (last ~300 entries, a few KB): song changes, layer changes, scene and CarPlay
changes, route changes, sheets, surfaces appearing, cover results, commands and where they came from,
main-thread stalls. Written to the log only with an incident or a report. One `[display] ok` summary
per song goes to the normal log, so a healthy trip is visible as well.

## 5. Recovery
On a confirmed deck, mini bar or expanded-view mismatch, rebuild that surface once (change its `.id`),
look again after 1 s, and log `healed=true/false`. At most once per song and never while a finger is
down or a sheet is open. Recovery must not touch playback. It is a safety net, not the fix: every
heal is reported, so the cause can still be found.

## 6. Main-thread stalls
A background timer pings the main thread; a delay over 1 s logs `[hang] ms= phase= last=`. MetricKit
hang, crash and exit reports are logged as summaries if not collected already.

## 7. Report a problem
Settings and the Now Playing menu get "Report a problem": pick what looked wrong (wrong title, wrong
cover, sound, stopped, other), add an optional note, send. It saves the state in section 3, the timeline
and the last 10 minutes of log lines at that moment. A picture of PocketDJ's own screen is attached
only if the person turns that on in the form, which shows it first. If there is no connection it waits
and sends later. The person sees whether it was sent or saved.

## 8. Privacy
Everything goes through the existing channel and its switch: TestFlight builds, a key, and "Remote
telemetry" on. With it off nothing is sent, and "Report a problem" says so. No locations, contacts,
lyrics, tokens or full web addresses. PRIVACY.md is updated if anything new is collected.

## 9. Cost
No per-frame work, no polling in the background, no extra network calls except incidents. The
comparison is a few string checks. The checks must not make a view redraw: reports go to an
unobserved store.

## 10. Tests
Pure comparer: each expected difference is quiet; each real one is reported; one late update is not.
A surface that stops reporting is caught. Heal runs once and reports its result. Timeline is capped.
Nothing is sent with the switch off. A report survives relaunch and is sent later. No urls or tokens
in any line.
**Reproduction attempt:** a simulator UI test that plays the fixture set, sends the app to the
background across several song changes, comes back, and checks that the deck title matches; repeated
with the expanded view open, with a details sheet open, and after a long stay in the background.
