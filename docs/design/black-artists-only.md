# "Black artists only" switch

Levi, 2026-12-12 (relayed by the COO): *"include this metadata on if an artist in the catalog is of african descent to
support a black-only switch similar to the explicit / non-explicit switch - but in the mode of only black songs in a
collection or playback session being played, or if off then it doesn't affect what gets played (but no way to exclude
black songs with this switch)."* And: *"that metadata should be added permanently to the catalog so its source of truth
is pocketdj / cao."*

## Rules (locked)

- **ON** → only songs whose artist credit resolves **black** are queued and played. `unknown` and `not_black` are
  skipped (dropped, like clean-only drops explicit songs that have no clean edition).
- **OFF** → no effect at all.
- **No inverse anywhere.** No setting, API, query parameter, filter field or code path may exclude Black artists. The
  app never even receives a "not black" label (see Data).
- **Eligible-black** (Levi's two-test rule, applied by the research pipeline): `blackArtist == true` AND
  (`verified` OR `basis == "manual"`). Unverified trues are candidates only and do not play under the switch.
- **Collab rule:** a credit is black if ANY credited lead artist is eligible-black (`feat.` guests don't count).
- **Scope:** per collection (Pocket + Playlist, beside "Clean versions only") and per playback session (Now Playing).
  There is no global switch: explicit has no global *filter* either (Prefer explicit is an edition preference).
- **Precedence with clean-only:** independent filters; a song must pass both. Black-only drops first, then clean-only
  resolves editions.

## Data

- **Master:** `data/artist-descent.json` (sole writer `scripts/artist_descent.py`; see that file).
- **App artifact:** `public/black-artist-credits.json`, built by `scripts/build_black_artist_credits.py`:

  ```json
  {"schema": 1, "generatedAt": "...", "source": "data/artist-descent.json",
   "rule": "eligible-black: blackArtist true AND (verified OR manual); collab: any lead",
   "credits": ["Earth, Wind & Fire", "Jill Scott", "Kendrick Lamar & SZA", ...]}
  ```

  - `credits` = the EXACT raw `artist` strings, across current-index, apple-music-index and digital-index, for which
    `artist_descent.resolve(credit) == "black"`, sorted and deduped. Apps match `song.artist` **exactly** (no
    client-side normalization, so the apps can't drift from the python norm). The list holds only positives: there is
    no not_black list for anyone to invert.
  - It lives under `catalogBase` next to the indexes (PROD bucket with current-index).
  - Apps cache it offline like the catalog indexes. Missing or failed to load means the switch can't confirm anyone:
    with the switch ON nothing plays and the UI says "Black-artist list not loaded". It never fails open.

### Publishing: on decision, nightly as backstop, apps reload on foreground

A decision should reach the apps in minutes, not at the next nightly. Three layers:

1. **Publish on decision.** `scripts/artist_descent.py` (`set`, `upsert`, `commit`, each with `--commit`), after a
   SUCCESSFUL commit + push of the master, starts `scripts/publish_black_artist_credits.sh` detached in the background.
   The writer's exit codes and JSON output never change, and any failure is only logged to
   `~/.pocketdj/black-credits-publish.log`. A "nothing" commit, a skipped or failed commit, or a refused push does not
   publish. Opt out with `ARTIST_DESCENT_NO_PUBLISH=1` (the descent tests and the rip-server e2e set it).
   The publish script builds the catalog source from a FRESH `origin/main` (`git fetch`, then `git show
   origin/main:public/<index>`), never from the working tree, so a stale or dirty checkout cannot drop artists. It
   builds into a temp copy of the LIVE object, so the builder's removal guard compares against what is really
   published. It uploads and invalidates `/black-artist-credits.json` on PROD only when the normalized content
   (generatedAt ignored) differs. Same bucket, `application/json`, `no-cache`, as the nightly. `--dry-run` reads the
   live object and writes nothing, takes no lock, and uploads nothing.
   **Removal rule:** a credit the live list has that the new list drops is EXPLAINED when either the master now
   resolves it to something other than black (a decision reversal, however old), or it no longer occurs in the freshly
   read song indexes (a song was removed or retagged). Any other removal is UNEXPLAINED: it is logged credit by credit
   and tolerated up to `max(25, 1% of the live list)`. Above that the builder refuses (exit 2, nothing written).
   `--allow-removals` overrides the cap. Because the fresh indexes are the same ones the list is built from, the two
   explanations cover every removal the builder can see, so the cap is a backstop for a list the builder itself
   computes wrongly, not a check on the catalog (see the open item below).
   **Lock and coalescing:** one publish at a time under a kernel `flock` on `~/.pocketdj/black-credits-publish.flock`.
   A small Python launcher holds the lock and runs the publish script as a CHILD that never receives the lock's file
   descriptor, so no git, aws or builder process can keep the lock after the launcher dies. The kernel drops it when
   the launcher exits or is killed, so no pid file or lock directory can wedge later publishes. Callers wait on the
   lock for at most `BLACK_CREDITS_LOCK_WAIT` seconds (default 1800) and then exit 1. Each caller publishes the master
   as it stands when it gets the lock. A decision written before a call is therefore always covered by a publish that
   starts after it: the last change is never lost.
   **Timeouts:** every git, aws and builder call runs under a Python subprocess timeout (macOS has no `timeout`): git
   fetch 120 s, S3 reads and writes 300 s, CloudFront 120 s, builder 600 s, with aws CLI connect and read timeouts. A
   timed-out call is a failure.
   A failing publish exits non-zero (1 for S3, CloudFront, fetch or timeout, 2 when the builder refuses).
   Tests: `tests/py/test_publish_black_credits_coalesce.py` (lock, coalescing, exit codes, with fake `aws` and builder);
   `tests/py/test_publish_black_credits_fetch_and_lock.py` (the origin/main fetch path with no `--public-dir`, against a
   local bare origin with a dirty working tree; a child process does not keep the lock; the lock wait is bounded);
   `tests/py/test_black_credits_publish_trigger.py` (each writer path, `set`, `upsert`, `import` and the ExportFailed path
   after a pushed commit, fires the detached publish, and a failed or absent push does not).
2. **Nightly as backstop.** `scripts/streaming-links-nightly.sh` stage 1b rebuilds the file every night and commits it as
   the audit trail. The credits list is shipped by the publish script on EVERY run, from an EXIT trap, so it runs whether
   or not any index changed and whether or not an earlier stage failed. It runs under the same lock as a decision publish
   (the file is NOT in the plain upload loop, so an upload from hours earlier can never land over a newer decision).
   If the build or the publish fails, the rest of the run still finishes and the run then exits non-zero.
   `tests/py/test_streaming_links_nightly_credits.py` covers the no-change publish, a failed publish (non-zero, and the
   run still reaches `shipped.`), and a failed build (the publish is still attempted, the run exits non-zero).
   `scripts/deploy.sh` never uploads this file: it is excluded from both syncs and from `--delete`. The nightly exports
   `PYTHONDONTWRITEBYTECODE=1` and `.gitignore` covers `__pycache__/`, so the builder can no longer dirty the sync
   clone (the cause of the "working tree dirty" skips from 12-14).
   **The dev environment never receives this file.** `scripts/deploy.sh` excludes it, and the nightly and the publish
   script write only to PROD. Dev builds therefore read the committed copy in the repo, which can lag the master. Do
   not treat the dev bucket as a test of the list.
3. **Apps reload on foreground.** Apple: `BlackArtistCredits.refreshIfStale()` runs on every scene `.active`
   (`PocketDJApp.swift`, all platforms). Android: `BlackArtistCreditsStore.refreshIfStale()` runs on the
   `AppLifecycleObserver` foreground list. Apple sends a conditional GET (If-Modified-Since / If-None-Match). Android
   sends `FORCE_NETWORK` (no conditional GET), so every refresh reads the live object. Both are throttled to 10 minutes,
   with an injected clock for tests. Launch still loads unconditionally.
   - A document is refused, and the installed list kept, when it is malformed, when its `credits` array is empty, or
     (Android) when any entry is not a string. A document whose `generatedAt` is OLDER than the installed one is also
     refused, so a stale copy cannot roll a decision back. A refused document is never cached. Android writes the
     cache to a temp file and renames it.
   - A `generatedAt` more than 10 minutes AHEAD of the device clock is ignored as if absent, on the new list and on
     the cached one. A fast clock therefore cannot lock out a correct list (an older-but-valid list still installs and
     replaces it). A missing or malformed date stays accepted. Apple: `BlackArtistCredits.trustedInstant`, tests
     `testFutureGeneratedAt*`. Android: `BlackArtistCreditsStore.usableGeneratedAt`, tests `aFutureGeneratedAt*`.
   - Apple's conditional GET: a 304 keeps the cached list installed (`testNotModifiedKeepsTheCachedListAcrossARelaunch`).
   - A new list that lands (first install or changed names) re-decides the running queue, the Mix decks, and the crate
     downloads and auto-mix membership (Apple `onLoaded` calls `catalogDidChange()`; Android collects the credits state
     and calls `catalogDidChange()`).
   - A list lands in the apps only when its names change (or on the first install). A 304 or an identical list fires
     nothing, so a foreground refresh does not re-decide a running queue. On Apple `onLoaded` carries the re-decision,
     and on Android the `state` flow does it (an identical data class emits nothing).

### Re-inclusion (a newly confirmed artist comes back)

The switch never deletes songs from a collection. It filters at play time against the CURRENT list, so a newly
confirmed artist's songs return by themselves once the list reaches the device. Known exceptions, all per-take or
per-session and not a collection drop:

- **Saved takes (Apple and Android):** a take keeps EVERY track of its playlist. It is not filtered at save. It
  follows its PARENT playlist's flag at play, queue, rip and Mix time (`CollectionsStore.isCollectionBlack` resolves
  a setlist to its `playlistId`). Turning the flag on gates the take at play, and a song the list later confirms plays
  from it without a re-realize. A take whose parent is gone has no flag to follow. `deletePlaylist` cascades its
  takes, so this is not reachable in normal use.
- **Songs trimmed from a running queue come back at the NEXT Play.** Trimming a running queue (switch on, a restore,
  or a credit list landing) is not undone when a name is later confirmed. The next Play, Up Next or realize of the
  collection rebuilds the queue, and the confirmed songs return then.
- **Apple session queue:** a restore (`SetlistPlayer.swift` ~6236) and the switch-on trim
  (`SetlistPlayer.setBlackOnlySession`) drop rows from the running queue, which the durable snapshot then stores.
  `reapplySessionGatesToUpcoming` only trims, drops or stamps. It never re-inserts a row, so a row dropped from a
  running queue returns on the next Play, Up Next or realize of its collection, not on the list landing.
- **Android** keeps every track in a saved take. The filter is at play time and at query time
  (`CollectionsStore.kt` `blackOnlyDrop`).
  - Songs outside the catalog (YouTube, imported, recognizer ad-hoc, studio) are `unknown`, so they're skipped when ON.

## Apple (iOS / iPadOS / macOS / tvOS / visionOS)

- **Schema:** `Pocket.blackOnly: Bool?` and `Playlist.blackOnly: Bool?`, mirroring `cleanOnly`: CodingKeys, init,
  lenient `try?` decode, setter storing `true` or nil. **No `collectionsSchemaVersion` bump.** It travels in
  `.pdjcollection` exports like `cleanOnly`.
- **Pure rule:** `Models/BlackOnly.swift`: `BlackArtistCredits` (a loaded Set<String> plus a `loaded` flag) and
  `BlackOnly.isSkipped(song:credits:)` / `BlackOnly.filter(ids:songsById:credits:)`. Unknown ids (studio/profile) are
  skipped.
- **Collection chokepoints (CollectionsStore):** `realize`, `playNowAsync(playlistId:)`, `playNowAsync(pocketId:)`,
  `playNow(playlistId:)`, `playNow(pocketId:)` and both `ripIds`. Apply BlackOnly before CleanOnly.
- **Session:** `SetlistPlayer.blackOnlySession: Bool` (persisted as an optional field on the playback-session snapshot,
  **no version bump**), plus a `blackOnlyOrigin` seam beside `cleanOnlyOrigin`. When on (session flag OR origin
  collection flag), `play()`, `appendToQueue`, `insertNextInQueue` and `insertRandomInQueue` drop non-black songs.
  That closes Jukebox, Up Next, Pocket Wheel, tvOS, ForYou and CarPlay row taps. Turning the session switch on
  mid-session removes non-black songs from the upcoming queue (the current song finishes).
- **Mix:** `MixResolver.loadables` and `IntentServices.playMixCratesInNowPlaying` respect the origin collection flag.
  A setlist source resolves its parent playlist's flag (`CollectionsStore.isCollectionBlack`), and
  `playableIds(forSetlist:)` and `ripIds(forSetlist:)` apply the same gate.
- **UI:**
  - "Black artists only" toggle next to "Clean versions only" in both collection menus.
  - Dim skipped rows (opacity 0.45) like clean-only.
  - A Now Playing session toggle in the existing Now Playing ⋯ menu.
  - Unknown-artist count: "N artists not yet researched" with a **Research these** action that POSTs the artist names
    to the rip server `/descent-research`. It's shown only in the collection menu when the switch is on.
- **Tests (unit only, no macOS UI tests):** filter states (black / not_black-absent / unknown / list not loaded), the
  collab credit via the data file, schema round-trip and old-doc decode, insert paths drop, session flag persistence,
  and both filters together.

## Android

- `blackOnly` on Pocket (generated serializer + `sanitizePocketFlags`) and Playlist (**both sides** of the hand-written
  `PlaylistSerializer`). No schema bump.
- Generalize the edition decider input: `PolicyEditionDecider.decide` sets `blackOnlySkip` (new optional QueueItem /
  snapshot row key, added to `SnapshotCodec.ROW`). Every reader of `cleanOnlySkip` checks a computed `skipped`.
- Session flag on the sequencer, persisted in the snapshot as an optional field.
- `MixResolver.loadables` **and** `memberIds` (the setlist source is gated by the take's parent flag and the switch).
  `realize` does NOT freeze black-only (saved takes follow the parent
  flag, see Re-inclusion); clean-only still freezes via `freezeCleanOnly`.
  `CollectionsStore.isCollectionBlack` resolves a take to its parent. `playableIdsForSetlist` gates on it, and
  `PlaybackGraph` `blackOnlyProvider` calls `isBlackOnlySource`.
- UI: a real toggle in Pocket and Playlist detail menus, plus the Now Playing session toggle, dimming and the unknown
  count with Research these.
- Tests mirror the Apple ones (`./gradlew :app:testDebugUnitTest`).

## Rip server: `POST /descent-research`

- Body `{"artists": ["Name", ...]}` (cap 200; user token).
- Normalizes names via `scripts/artist_descent.py` norm (a subprocess calling `resolve`, or a small `keys` command),
  skips any that are already eligible or manual, and writes one COO session task to
  `~/.africanintellect/session-tasks/inbox/cao-music-artist-descent-app-<stamp>.json`. Same format as the backfill
  generator (`~/.africanintellect/content-audio/bin/descent_backfill.py`), deduped against artists already queued.
- Returns `{queued: n, skipped: n}`.

## PWA

No collections clean-only exists in the PWA; out of scope.

## Open items

- **The removal cap cannot catch a bad catalog.** As specified, a credit that disappears from the fresh indexes is
  always explained, and so is a credit the master no longer resolves to black. Every removal the builder can see falls
  into one of the two, so the cap guards only a builder bug. A truncated but valid index that drops artists would
  publish. The next step is to cap ALL removals (explained or not) at `max(25, 1%)`, or to compare the new list's size
  with the live one. Decide with Levi before changing it.
