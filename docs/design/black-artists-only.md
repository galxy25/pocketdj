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
  - It lives under `catalogBase` next to the indexes (PROD bucket with current-index), and is published by the nightly
    streaming-links job after the indexes fold (`scripts/streaming-links-nightly.sh`), plus on demand.
  - Apps cache it offline like the catalog indexes. Missing or failed to load means the switch can't confirm anyone:
    with the switch ON nothing plays and the UI says "Black-artist list not loaded". It never fails open.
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
- `MixResolver.loadables` **and** `memberIds`; `realize` freezes the result via a sibling of `freezeCleanOnly`.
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
