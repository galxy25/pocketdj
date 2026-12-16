# The Musical Seed and the Garden

Status: DESIGN, 2026-12-15. No app code on this branch (`design/musical-seed-garden`).
Routing: Opus designed this; Haiku implements it phase by phase; Opus/Sonnet review each phase.

Levi, 2026-12-15: *"the seed of PocketDJ is being able to DJ with what is in your pocket."* The seed is
*"a cache of your songs based on what you play and have in your library"*. It is the core of your musical
identity, kept on the device and already playable. A friend can "plant" it in their own "musical garden",
and it grows their library: *"Instead of promoting some platform, you actually have a free gift to give."*

## 1. What we are building

One object, the **seed**, with four uses:

| # | Use | One-line definition |
|---|-----|---------------------|
| 1 | **Zero-dead-air fallback** | On any playback failure the set continues from a seed song that is already on the device. |
| 2 | **Gift** | Share the seed by link, QR, NFC tag or file. The friend plants it; it becomes a pocket that grows. |
| 3 | **Year seed** | "My musical seed for 2026": a year-in-review where every screen is a playable, savable pocket. |
| 4 | **Themed seed pockets** | A campaign (first: Kwanzaa 2026) builds a parent pocket with child pockets from your seed. |

Product stance: **single-player value first.** Uses 1, 3 and 4 are worth having with zero friends. Sharing
(use 2) needs no account, no follow graph, no feed and no server. This is the lesson of Apple's Ping: a
social layer with nothing to do alone dies. Here the social act is a gift that is useful the moment it lands.

### 1.1 The rights rule (non-negotiable)

**A shared seed never contains audio and never causes audio to move between users.** It carries song
*identities* (Apple Music catalog id, title, artist, album, length) and a small *fingerprint* (tempo range,
era range, genre weights, timbre centroid). The recipient's **own** sources supply every byte of audio:
their Apple Music subscription or library, their own rips, their own files. Concretely:

- No share format has a slot for audio. The file importer rejects any archive entry outside an allow-list (§7.4).
- A shared seed never contains rip-server URLs, presigned URLs, burn file names, or `amPlaylistId`-style
  handles into the sharer's library.
- Planting never calls the rip server on behalf of the sharer and never reads the sharer's manifest.
  The recipient's songs get ripped only by the recipient's own plays (the existing stream-through-rip).
- The seed web page links out to Apple Music; it never plays more than what Apple's public preview API allows,
  and v1 plays nothing.

Every phase review checks this rule first.

### 1.2 Vocabulary (locked for code, UI and docs)

| Term | Meaning |
|------|---------|
| **Seed** | A `MusicSeed` value: ordered song ids + filters + provenance (+ identities and fingerprint when portable). |
| **Session seed** | The safety buffer of one playback session (10 to 15 songs). Exists today on `fix/bg-am-handoff-cascade`. |
| **My seed** (identity seed) | The standing seed of the whole listener. Has a **core** (24 songs, what you share) and a **cache** (default 50 songs kept on the device). |
| **Year seed** | A seed computed from one calendar year of play history, with sections. |
| **Themed seed** | A seed built by a campaign manifest, with one section per theme part. |
| **Seed code** | The compact binary form of a seed, base64url, that fits a link, a QR code or an NFC tag. |
| **Plant** (verb) | Import a received seed. Creates a **plant**. |
| **Plant** (noun) | A planted seed: a normal Pocket plus a garden record that tracks growth. |
| **Garden** | The set of the user's plants. |
| **Sprout** | One suggested song offered to a plant. The user **keeps** or **prunes** it. |
| **Cross-pollinate** | Make a hybrid pocket from two plants (or a plant and My seed). |

## 2. What exists and what this design adopts

| System | Where | How the seed uses it |
|--------|-------|----------------------|
| `MusicSeed`, `MusicSeedSelector` | `apple/PocketDJ/Playback/SafetyBuffer.swift` on `fix/bg-am-handoff-cascade` (not pushed on 12-15; read from its worktree) | **Adopted as the one model.** Extended additively (§3). Never forked, never renamed. |
| Session safety buffer | `SetlistPlayer.refreshSafetyBuffer`, `nearestReadySafetyRow`, hop kind `safety-buffer` | Stays as is. My seed becomes the pool behind it when the session has no ready row (§6). |
| Play stats / history / favorites | `PlayStatsStore`, `PlayHistoryStore` (cap 20,000 events), `FavoritesStore` | Selection inputs. No new tracking. |
| Burn store, pins, holds | `BurnStore.burn(_:automatic:)`, `pin(songIds:reason:)`, `planEviction`, `TemporaryHold` | The seed cache is a set of burns pinned with reason `"seed"`. |
| Storage manager | `StorageManager`, Settings ▸ Storage | New "Musical seed" row; seed pins are in the protected set. |
| Pockets (DAG), notes | `Pocket` in `CollectionsSchema.swift` (`childPocketIds`, `notes`, `blackOnly`, `cleanOnly`, `recsEnabled`) | A plant, a year seed and a themed seed all **materialize as pockets**. Themed = parent pocket + child pockets. |
| `.pdjcollection` | `PocketZip`, `PlaylistZip`, `CollectionsStore.importAny/detectKind`, UTI `com.pocketdj.collection` | New manifest `kind: "seed"` in the same container (§7.4). |
| Derived pocket play | `PocketRunPlanner.derived` | Playing a plant is a derived run, like any pocket. |
| Recs | `ZoneEngine.suggestions(memberSongIds:…)`, `RecFeedbackStore`, `PocketProfile`, `TimbreCatalog`, `RecEngineClient.similarToCollections` | Growth = the existing per-pocket suggestions, paced as sprouts (§9). The fingerprint mirrors `PocketProfile` fields. |
| Black-only / clean-only | `BlackOnly`, `BlackArtistCredits`, `CleanOnly`, per collection and per session (there is no global switch) | Seeds carry `filters`. Gates are re-evaluated on the device that plays (§3.4). |
| Links | `JukeboxLink` (`pocketdj://`, `applinks:jukebox.pocket-dj.com`), `PocketDJApp.onOpenURL`, Android `DeepLinkParser` | Same pattern for `SeedLink` on a new host `seed.pocket-dj.com` (§7.2). |
| CloudKit LWW sync | `CloudSyncService` (whole-doc `pocketdj-*.json`) | Garden and saved seeds sync; the device cache state does not (§3.6). |
| Dead-air KPI | `DeadAirMeter`, `PlaybackSupervisor`, `scripts/deadair-report.py` | Seed saves and seed readiness are reported next to dead air (§12). |

## 3. Data model and versioning

### 3.1 `MusicSeed` v2 (extends the in-flight struct)

The in-flight v1 shape is `songIds`, `sourceSessionId`, `sourceCollectionId`, `filters{blackOnly, editionPolicy}`,
`createdAt`. v2 adds **only optional fields**. A v1 seed decodes as v2; a v2 seed decodes on v1 code with the
new keys ignored.

```swift
struct MusicSeed: Codable, Equatable {
    // ---- v1 (in-flight, unchanged; do not rename or retype) ----
    var songIds: [String]              // picks, in play-preference order
    var sourceSessionId: String?
    var sourceCollectionId: String?
    var filters: Filters
    var createdAt: Date

    // ---- v2 (all optional, additive) ----
    var schemaVersion: Int?            // nil ⇒ 1. Writers of v2 set 2.
    var id: String?                    // "seed_" + 16 lowercase hex. nil for session seeds.
    var kind: Kind?                    // nil ⇒ .session
    var title: String?                 // ≤ 48 UTF-8 bytes on the wire
    var note: String?                  // the giver's message, ≤ 140 characters
    var period: Period?                // year seeds
    var themeId: String?               // themed seeds, e.g. "kwanzaa-2026"
    var identities: [SongIdentity]?    // portable identities; identities[i].ref == songIds[i]
    var sections: [Section]?           // year and themed seeds
    var fingerprint: Fingerprint?
    var author: Author?
    var parentSeedIds: [String]?       // hybrids: the two seeds crossed

    struct Filters: Codable, Equatable {   // v1, unchanged
        var blackOnly: Bool
        var editionPolicy: String?     // nil | "clean-only". Opaque to the model.
    }
    enum Kind: String, Codable { case session, identity, year, themed, hybrid }
    struct Period: Codable, Equatable { var startDay: String; var endDay: String }  // "YYYY-MM-DD", local
    struct Section: Codable, Equatable {
        var key: String                // stable machine key, e.g. "umoja", "top", "q1"
        var title: String
        var note: String?              // shown as the child pocket's first PocketNote
        var day: String?               // "YYYY-MM-DD" when the section belongs to one day
        var songIds: [String]          // subset of the seed's songIds
    }
    struct SongIdentity: Codable, Equatable {
        var ref: String                // equals the matching songIds entry
        var am: String?                // Apple Music CATALOG id (digits)
        var pdj: String?               // published-catalog PocketDJ id (see 3.3)
        var title: String
        var artist: String
        var album: String?
        var year: Int?
        var lengthMs: Int?
        var explicit: Bool?
    }
    struct Fingerprint: Codable, Equatable {   // mirrors PocketProfile
        var genres: [String: Double]?  // top 8 genre families, weights sum to 1
        var bpmLo: Double?; var bpmHi: Double?
        var eraLo: Double?; var eraHi: Double?
        var timbreCentroid: [String: Double]?  // the 14 named axes
        var timbreVectors: Int?        // how many songs had vectors
    }
    struct Author: Codable, Equatable { var displayName: String }   // ≤ 24 UTF-8 bytes. Nothing else, ever.
}
```

Decoding is **lenient**, like `Pocket`: a custom `init(from:)` that uses `try?` for every v2 key, so one bad
optional field never fails the seed. Unknown `kind` raw values decode as `nil`.

### 3.2 Wire rules (all platforms)

- JSON keys are exactly the Swift property names above.
- `createdAt` on the wire is **epoch milliseconds** (a number). Apple code encodes and decodes seeds only
  through `MusicSeedCodec` (`JSONEncoder.dateEncodingStrategy = .millisecondsSince1970`, same on decode).
  The in-flight branch keeps its seed in memory only, so there is no legacy on-disk date format to migrate.
- Kotlin: `data class MusicSeed` in `android/.../data/seed/MusicSeed.kt` with `createdAt: Double`. TypeScript:
  `src/seed/musicSeed.ts`. Field names identical.
- Version policy: additive-optional only. `schemaVersion` changes only when a reader must refuse an older
  writer's meaning. A reader that sees `schemaVersion` greater than it knows still imports what it understands
  and shows "Made with a newer PocketDJ; some details may be missing".

### 3.3 Local ids vs portable ids

`songIds` on the author's device are local catalog ids (`sng_…`, `amlib_…`, `amrec_…`). Many are handles into
the author's own library. **Export rewrites them** (`MusicSeedExporter.portable(_:)`):

1. For each song build a `SongIdentity` from `IndexSong` / `AppleMusicLibraryStore.SongEntry`.
2. `am` = the Apple Music catalog id when known (`IndexSong.appleMusicId`, `SongEntry.appleMusicId`). Never a library id.
3. `pdj` = the local id **only** if it comes from a published catalog index (`CatalogService` sources).
   Never for `amlib_`, profile-source, studio (`smp_`, `lp_`, `ptn_`), imported or `amrec_` ids.
4. The exported `songIds[i]` and `identities[i].ref` become `"am:<catalogId>"` when `am` is known, else `"t:<i>"`.
   Section `songIds` are rewritten with the same map.
5. Strip `sourceSessionId` and `sourceCollectionId`. Round `createdAt` down to the UTC day.
6. Songs with neither `am` nor `pdj` still export (title + artist identity) in the file format; they are
   dropped from the seed code (§7.1), and the share sheet says how many were dropped.

### 3.4 Filters travel; gates never trust them

- A seed built while a Black-only or clean-only gate was in force records it in `filters`.
- Planting copies `filters.blackOnly` to `Pocket.blackOnly` (`true`/nil, never `false`) and
  `editionPolicy == "clean-only"` to `Pocket.cleanOnly`.
- **Playback always re-evaluates the gate on the playing device** with its own `BlackArtistCredits` and edition
  data. A seed's flag is a request to turn the gate on, never proof that a song passes. If the credits list is
  not loaded the gate fails closed, as today.
- Growth for a `blackOnly` plant offers only songs that pass `BlackOnly.isSkipped == false`.
- **No inverse.** No seed field, campaign field or selector parameter can exclude Black artists.

### 3.5 Stores

| Document | Platform file | Contents | Synced (CloudKit / Android cloud docs) |
|----------|---------------|----------|-----------------------------------------|
| `SeedStore` | `pocketdj-seeds.json` | `identity: MusicSeed?` (core ranking, latest), `saved: [MusicSeed]` (year + themed seeds the user saved), `exclusions: [String]` (song ids never in my seed), `settings` (cache size, share name) | Yes, whole-doc LWW |
| `SeedCacheState` | `pocketdj-seed-cache.json` | `pinned: [String]`, `wanted: [String]`, `lastPlanAtMs`, `lastFetchAtMs`, per-id fetch attempts | **No.** Device-local: readiness differs per device. |
| `GardenStore` | `pocketdj-garden.json` | `plants: [Plant]` (§8.3) | Yes, whole-doc LWW |
| `SeedRollupStore` | `pocketdj-seed-rollups.json` | monthly per-song aggregates for year seeds (§10.2) | Yes, whole-doc LWW |

All documents: `schemaVersion: Int` at the top, lenient decode, `reloadFromDisk()`, `syncFileURL`, a
`launchURL()` that redirects to a temp file under UI tests, and the `PDJ_USE_FIXTURE` guard before any
CloudKit touch (the `OwnerIdentity` landmine).

`Pocket` gains one additive-optional field, **no schema bump**: `seedId: String?` (the seed this pocket was
materialized from). It travels in exports.

## 4. Seed selection

Two outputs from one ranking:

- **Ranking**: every eligible song, scored and diversified. Pure, independent of what is downloaded.
- **Core** = first 24 of the ranking (what is shared; what the year and themed builders draw on first).
- **Cache plan** = which ranked songs to keep on the device (§5), ready songs first.

The session selector (`MusicSeedSelector.select`) is not changed. Add `MusicSeedSelector.rankIdentity(...)`
and `MusicSeedSelector.planCache(...)` beside it.

### 4.1 Candidates and eligibility

Candidate pool = every song id that has a `PlayStatsStore` stat, is a favorite, or is in the user's library
(Apple Music library store or any pocket/playlist).

A candidate is **eligible** when all hold:

- not a studio id, not a profile-source id (`StudioFactory.isStudioId`, `ProfileSourceStore.isProfileSongId`);
- not in `SeedStore.exclusions`;
- length unknown, or 45 s ≤ length ≤ 15 min (drops interludes and one-file album sides);
- `playCount ≥ 1` or favorite. Library-only, never-played songs are **fill**: used only when fewer than the
  target count are eligible, newest `addedAtMs` first.

### 4.2 Score

Reuse the in-flight affinity unchanged, then apply a skip penalty:

```
affinity  = MusicSeedSelector.affinity(playCount, lastPlayedAtMs, favorite, inLibrary, nowMs)
            // log2(plays+1) + 2·exp(−days/30) + 3·favorite + 1·inLibrary
skipRate  = skipCount / max(1, playCount + skipCount)
score     = affinity × (1 − 0.6 × skipRate)
```

`playCount` is `PlayStatsStore.playCount`, `skipCount` is `PlayStatsStore.skipCount`, `inLibrary` is library
or any-collection membership. Ties break by song id ascending (deterministic).

### 4.3 Diversity (greedy, in score order)

For a target of `n` songs with `maxPerArtist`:

1. Walk candidates by score descending.
2. Skip a candidate whose recording key (`lowercased artist + "|" + lowercased title with version markers kept`)
   is already picked.
3. Skip a candidate whose artist already has `maxPerArtist` picks.
4. Stop at `n`.
5. **Genre floor**: compute each genre family's share of total score over the top 300 candidates
   (`Genre` families). For every family with share ≥ 10 % and zero picks, replace the lowest-scored pick of the
   family with the most picks by that family's best unpicked candidate.

Constants: core `n = 24`, `maxPerArtist = 2`; ranking kept to `n = 300`, `maxPerArtist = 12` (the pool for
caches, themed and year builders).

### 4.4 Stability (no churn)

The ranking is recomputed at most once per 20 h (app foreground, or the existing BG processing task). To stop
the core from flapping, an incumbent core song is replaced only when the challenger's score exceeds the lowest
incumbent's score by ≥ 15 %. At most 5 cache swaps per day.

### 4.5 Filtered views

`rankIdentity` takes an optional `mayStart: (String) -> Bool`. Callers pass the gate they need:

- fallback in a Black-only session: `!BlackOnly.isSkipped(...)`;
- clean-only: the session's edition decision allows the song;
- themed campaign with `blackOnly: true`: same Black-only predicate.

The ranking is filtered **before** the diversity pass, so a filtered core is still 24 songs when enough qualify.

## 5. On-device cache policy

| Rule | Value |
|------|-------|
| Default cache size | 50 songs or 500 MB, whichever is reached first |
| Setting (Settings ▸ Storage ▸ Musical seed) | Off, 25, 50 (default), 100, 200 songs |
| What is cached | The first songs of the 300-song ranking that are **ripped** (server manifest) or already burned |
| Order of fetch | On-device first (free), then ripped, by score |
| Not ripped yet | Goes to `wanted`. The app calls the existing `RipsStore.requestRipIfNeeded` for at most 10 wanted songs per day. It is cached once the manifest shows it. |
| Network | Wi-Fi only. Exception: while fewer than 10 seed songs are ready, cellular is allowed for up to 10 songs. (This is the in-flight `safetyBufferFetchAllowed` rule, reused.) |
| Disk guard | No fetch when free space < 1 GB. |
| Pin | `BurnStore.pin(songIds:reason: "seed")`. A seed pin protects from soft-cap prune and from the temporary sweep. |
| Leaving the seed | The `"seed"` pin is removed. If no other pin holds the song, it becomes a temporary hold that expires in 7 days (not an instant delete: a song often re-enters). |
| Gate coverage | If any pocket/playlist has `blackOnly` (or `cleanOnly`) set, the cache must contain at least 10 songs / 30 minutes that pass that gate. If the top-N does not, extend the cache with the best passing songs (up to +10). |
| Launch reconcile | Stat each pinned file (≤ 210). Missing file ⇒ unpin and re-plan. Log `[seed] cache ready=…`. Runs off the main actor in one pass; never per-item saves (the 10-23 prune crash-loop rule). |
| User delete | Settings ▸ Storage ▸ Musical seed ▸ "Remove downloaded seed songs" deletes downloads only, never stats or membership, and sets the size to Off. |
| Fetch API | `BurnStore.burn(rows, automatic: true)` then `pin(reason: "seed")`. Single-flight; a failed id is not retried for 10 minutes (same as the in-flight buffer). |

A new user starts with an empty cache. It fills as their plays get ripped (stream-through-rip). The seed
screen shows "12 of 50 ready" so the state is never hidden.

## 6. Use 1: the zero-dead-air fallback

KPI (Levi, 12-15): **zero seconds of silence after the user has pressed play.** Test bar: replay the field
sequence, assert dead air ≤ 2 s.

This layer sits on top of the in-flight hop in `SetlistPlayer` and is built **after**
`fix/bg-am-handoff-cascade` merges. It adds one pool and three rules.

**Pool.** `SeedFallbackPool`: seed-cache songs that are on the device, pass the session's gates
(`mayStartSong`), are not in `SeedStore.exclusions`, were not played in the last 3 hours, and are not the
current song. Pick order: `rankScore01 + 0.5 × tempoFit`, where `rankScore01` is the song's ranking position
mapped to 1…0 and `tempoFit = 1 − min(1, |bpm − currentBpm| / (0.12 × currentBpm))` when both BPMs are known,
else 0. Ties by id.

**R1, ready-first start.** When ▶ Play / Shuffle on a collection builds a run and the planned first row is not
instant (not on device, no Apple Music prefetch hit, or Apple Music is failing recently), move the nearest
on-device row of the run to the front. If the run has none, start with one pool song and continue into the run.

**R2, predictive swap.** At `onNearEnd` (8 s before the current track ends), if the next row is not instant,
insert the session safety row or, failing that, a pool song as the next row. The original next row follows it.
The transition is then burned→burned (about 0 s in the baseline). This rule is what makes the KPI reachable:
never enter a transition without a ready next row.

**R3, reactive bridge.** In an automatic transition (advance or skip inside a running set), if no audio has
started 3.0 s after the transition began, start a pool song now and keep resolving the stalled row so it plays
next. Extends the hop order to: session safety row → on-device upcoming row → **seed pool** → instant row.

**Explicit single-song taps are different.** When the listener taps one specific song, the app does not
substitute another song at 3 s. The existing 8 s start-stall path applies; at 8 s the seed pool is the hop
target. The user asked for that song; we only bridge when it is clearly not coming.

A seed-supplied row is a normal queue row with `origin = .seedFallback`. Now Playing shows the caption
"From your seed". It is recorded in history with `source` unchanged and a `seedFallback: true` tag so it does
not inflate its own affinity (a seed play caused by a failure counts as 0.25 of a play in §4.2).

Mix lane and tvOS: not covered in this program (the DeadAirMeter covers the setlist lane only).

## 7. Share formats

One payload, four carriers. The **seed code** rides link, QR and NFC. The **seed file** rides AirDrop, Files
and Messages.

### 7.1 Seed code v1 (binary, then base64url without padding)

```
byte 0      version = 0x01
byte 1      flags   bit0 blackOnly · bit1 cleanOnly · bit2 hasTitle · bit3 hasAuthor
                    bit4 hasYear · bit5 hasTheme · bit6 hasSections · bit7 reserved (0)
byte 2      kind    0 identity · 1 year · 2 themed · 3 hybrid
byte 3      n       number of songs, 1…128
n × ULEB128 Apple Music catalog id (unsigned, > 0), in seed order
[hasSections] 1 byte S (1…16), then S bytes: the song count of each section.
              Sections partition the songs in order; the counts must sum to n.
[hasYear]     1 byte = year − 2000
[hasTitle]    1 byte length L (1…48) + L bytes UTF-8
[hasAuthor]   1 byte length L (1…24) + L bytes UTF-8
[hasTheme]    1 byte length L (1…24) + L bytes ASCII [a-z0-9-]
last 2 bytes  CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF), big-endian, over all preceding bytes
```

Rules:

- Only songs with an Apple Music catalog id are encoded. Order is preserved.
- Section keys and titles are **not** in the code. For `themed`, section *i* maps to part *i* of the campaign
  manifest named by the theme id. For `year`, section order is the fixed list in §10.1.
- No fingerprint in the code. The recipient recomputes it from the resolved songs with its own catalog and
  timbre corpus. This keeps codes small and discloses less.
- A decoder rejects: unknown version (UI: "This seed needs a newer PocketDJ"), bad CRC, n = 0, id = 0,
  section counts that do not sum to n, invalid UTF-8, trailing bytes.
- `seed id` of a decoded code = `"seed_" + first 16 hex chars of SHA-256(code bytes)`. Planting the same code
  twice finds the same plant.
- Size: a 24-song core with a 20-byte title and a 10-byte author is about 160 bytes, about 214 base64url
  characters.

The TypeScript implementation (`src/seed/seedCode.ts`) is the **reference**. `scripts/gen-seed-fixtures.mjs`
writes test vectors to `apple/Tests/Fixtures/seed-code-vectors.json` and
`android/app/src/test/resources/seed-code-vectors.json`. Swift and Kotlin must round-trip every vector
byte-for-byte.

### 7.2 Link

- Universal link: `https://seed.pocket-dj.com/#<code>`
- Custom scheme fallback: `pocketdj://seed/<code>`

The code is in the URL **fragment**, so it is never sent to our servers or written to CloudFront logs. There
is no seed database, no short-link service and nothing to moderate or delete. Maximum URL length 2,000
characters (a 7-section, 84-song themed seed is about 600).

`seed.pocket-dj.com` is a new CloudFront distribution over the web bucket with origin path `/seed`, set up
like `jukebox.pocket-dj.com` (`scripts/publish-jukebox-wellknown.sh` is the template). It serves:

- `/.well-known/apple-app-site-association` and `/.well-known/assetlinks.json` (components `/*`);
- `/index.html`: a static page. Its script reads `location.hash`, decodes the code, shows title, author and
  the song list (titles fetched in the visitor's browser from the public iTunes Lookup API by id), and offers
  "Open in PocketDJ" (`pocketdj://seed/<code>`), App Store, Google Play and "Open in the web app". All text
  goes in with `textContent`. No analytics, no cookies.

Apps add `applinks:seed.pocket-dj.com` to the four Apple entitlement files and an https intent filter on
Android. `SeedLink(url:)` is parsed **before** `JukeboxLink` in `onOpenURL` and the user-activity handler.
Older app versions do not claim the host, so the link opens the web page: a correct fallback.

No deferred deep link. After installing, the friend taps the link (or scans) again. The page says so.

### 7.3 QR

The QR encodes the link URL, error correction M. Reuse the Jukebox QR renderer. The system camera opens the
universal link; no in-app scanner in v1. The share card (title, author, leaf art, QR) is also exported as an
image for posting.

### 7.4 Seed file (`.pdjcollection`, manifest `kind: "seed"`)

Same container and UTI as pockets and playlists. File name `<title>.seed.pdjcollection` (extension written
explicitly, never left to `.fileExporter`).

| Entry | Content |
|-------|---------|
| `manifest.json` | `{ "app":"pocketdj", "kind":"seed", "schemaVersion":1, "exportedAt":"…", "seedTitle":"…", "counts":{"songs":N,"sections":S} }` |
| `seed.json` | One portable `MusicSeed` v2 (§3.3), with `identities`, `fingerprint`, `sections`. |

Import rules (`SeedZip.import`), all enforced before any state changes:

- Allow-list: only `manifest.json` and `seed.json` are read. **Any other entry makes the import fail** with
  "This seed file contains extra content and was not opened." This is the rights rule in code.
- Limits: archive ≤ 1 MB, uncompressed `seed.json` ≤ 4 MB, songs ≤ 500, sections ≤ 32, every string
  truncated to 200 characters, `am` must be all digits.
- `CollectionsStore.detectKind` gains `.seed`; `importAny` routes it to the plant preview (§8), never straight
  into collections.
- An app version from before this program reports an unknown kind and imports nothing. Acceptance test: the
  old `detectKind` path returns its unknown case for a seed file without throwing.

The file format carries what the code cannot: songs without an Apple Music id, the fingerprint computed from
the whole ranking, section titles and notes.

### 7.5 NFC

NDEF message with **one URI record**: the link URL from §7.2. No Android Application Record (it would force
the Play Store on Android and do nothing useful on iPhone).

| Tag | Usable bytes | What fits |
|-----|--------------|-----------|
| NTAG213 | 144 | a mini seed: up to 12 songs, no title |
| NTAG215 | 504 | the 24-song core with title and author |
| NTAG216 | 888 | a year seed's "top" section, or a core with long names |

`SeedCode.fitting(seed, maxURLBytes:)` drops, in order: sections, author, title, then songs from the end,
until the URL fits. The writer reads the tag capacity first and calls it.

What NFC means per platform, stated plainly:

- **Reading (both):** the phone's background tag reading opens the universal link. No app code.
- **iPhone writing:** Core NFC `NFCNDEFReaderSession` writes a seed to a tag ("Make a seed tag"). iOS only;
  fenced out of macOS, tvOS, visionOS and CarPlay builds, with per-SDK entitlements.
- **iPhone to iPhone, no tag:** bringing two iPhones together starts an AirDrop of what is on screen
  (iOS 17+). The seed screen exposes the link through `ShareLink` / `activityItemsConfiguration` so this works.
  iOS does not let a third-party app emulate an NFC tag, so there is no iPhone "tap to beam" beyond this.
- **Android writing:** `NfcAdapter` + `Ndef` writes the same record.
- **Android as a tag:** a `HostApduService` that emulates an NFC Forum Type 4 tag holding the same NDEF
  message, active while the seed share screen is open. An iPhone or Android phone that taps it opens the link.
  Device verification required before it ships (§15, P10).

Product note for Levi: a printed NTAG215 "seed card" is the most reliable physical gift, and it works with
both phone families with zero setup on the receiving side.

## 8. Planting

### 8.1 Flow

1. A seed arrives by link, QR, NFC or file. If onboarding is incomplete, stash it and drain it after
   (the `pendingOpenURL` precedent).
2. **Decode only.** Nothing is written. Any decode failure shows a one-line error and stops.
3. **Preview sheet**: title, "Says it's from <displayName>" (the name is unverified), song count, filter
   badges ("Black artists only", "Clean versions"), the song list with a mark per song: *In your library*,
   *On Apple Music*, *Not in your sources yet*. Buttons: **Plant**, **Not now**.
4. **Plant** runs the resolver (§8.2), creates the pocket and the garden record (§8.3), and routes to the plant.
5. If a plant with the same `seed.id` exists, the sheet says "Already in your garden" and opens it.

Planting writes nothing to the Apple Music library, requests no rips, and uploads nothing new.

### 8.2 Identity resolver (`SeedResolver.resolve`)

For each `SongIdentity`, first hit wins:

1. **Own catalog by Apple Music id**: a local song whose `appleMusicId` (or clean/explicit variant id) equals `am`.
2. **Published catalog id**: `pdj` exists in the recipient's loaded catalog.
3. **Tight text match in own catalog**: exact normalized artist + title, version markers must agree, and
   length within 3 s when both are known (the "prefer tight matching" rule). Exact tier only, no fuzzy.
4. **Apple Music catalog**: Apple Music is authorized ⇒ member id `"am:<catalogId>"` (already playable by
   `PlaybackCoordinator`). Storefront availability is checked in one batched catalog request; unavailable ⇒ step 5.
5. **Dormant**: kept in the plant record, shown greyed as "Not in your sources yet". Re-resolved when sources
   change (library sync, new source, Apple Music authorized), at most once per day.

Output per song: `.local(id)`, `.appleMusic(id)`, or `.dormant`. The resolver is pure given a catalog snapshot
and an availability set, so it is unit-testable without MusicKit.

### 8.3 `Plant` record

```swift
struct Plant: Codable, Identifiable, Equatable {
    var id: String               // "plant_" + uuid
    var seed: MusicSeed          // the received seed, kept whole for lineage and re-resolution
    var pocketId: String         // root pocket (parent pocket when the seed has sections)
    var plantedAtMs: Double
    var via: String              // "link" | "qr" | "nfc" | "file" | "campaign" | "self"
    var resolution: [String: String]   // seed ref → local id or "am:<id>"; absent = dormant
    var sprouts: [Sprout]
    var lastDripAtMs: Double?
    var ignoredDrips: Int        // consecutive drips with no keep/prune
    var autoGrow: Bool?          // nil ⇒ false
    var paused: Bool?
}
struct Sprout: Codable, Equatable {
    var songId: String
    var reason: String?          // the why-string from the recs engine, if any
    var offeredAtMs: Double
    var state: String            // "offered" | "kept" | "pruned" | "expired" | "auto"
    var decidedAtMs: Double?
}
```

Materialized pocket: `name` = seed title, or "<displayName>'s seed", or "Planted seed"; `description` = the
giver's note; `seedId` = seed id; `blackOnly` / `cleanOnly` from filters; `songIds` = resolved ids in seed
order. A seed with sections becomes a parent pocket whose `childPocketIds` are one child per section (child
`notes[0]` = the section note). The pocket is a normal pocket: renamable, editable, exportable, playable as a
derived run. Deleting the pocket deletes the plant; deleting the plant asks whether to keep the pocket.

## 9. Garden growth

A plant grows because **it is a pocket and pockets already get suggestions.** The garden adds pacing, a
tending gesture and lineage. No new ranking model.

### 9.1 Where sprouts come from

1. `ZoneEngine.suggestions(memberSongIds: pocket members, tracks: the recipient's catalog, …)`: on-device,
   offline, the recipient's own library and catalog. Always available.
2. Cloud `RecEngineClient.similarToCollections` when the profile is enrolled (the plant is a collection id).
3. Later phase (not in v1): songs new to the recipient from the Apple Music catalog through the For You "New"
   lane, added as `am:` members.

Candidates already in the plant, pruned for this plant, or failing the plant's gates are dropped.

### 9.2 Drip pacing

| Rule | Value |
|------|-------|
| Drip size | 3 sprouts per plant |
| Interval | a plant drips when ≥ 2 days have passed since `lastDripAtMs` and it has < 6 sprouts in state `offered` |
| When evaluated | app foreground and For You refresh (no background wakeups, no push) |
| Garden-wide cap | 12 new sprouts per day |
| Expiry | an `offered` sprout expires after 21 days, with no rec penalty |
| Dormancy | 3 consecutive ignored drips ⇒ the plant stops dripping until the user opens it |
| Water | "Water" on a plant asks for one extra drip now; once per plant per day |

### 9.3 Tending (default) and autonomous growth (opt-in)

- **Keep** adds the song to the plant's pocket and records positive feedback in `RecFeedbackStore`.
- **Prune** records negative feedback (the existing negative centroid) and never offers that song to that plant again.
- **Default is tended.** Nothing joins a pocket without a keep.
- **Auto-grow** (per plant, off by default): at each drip the top sprout is kept automatically (state `auto`,
  shown as "grew on its own"), at most 3 per week. Still prunable. Auto-grow never writes to the Apple Music
  library and never requests rips.
- **Add kept songs to my Apple Music library** (per plant, off by default, owner-gated paths as today): keeps
  also go through the existing like-adds path.

A plant's songs reach the recipient's own seed only by being **played** by the recipient. Planting alone never
changes My seed.

### 9.4 Growth stages (presentation only)

Seed (0 keeps) → Sprout (1–4) → Sapling (5–14) → Tree (15–39) → Canopy (40+). Stage = a pure function of the
count of `kept` + `auto` sprouts. Shown as the plant's icon. No gameplay, no streaks.

### 9.5 Cross-pollination

"Cross-pollinate" on two plants (or a plant and My seed) makes a hybrid:

1. `A`, `B` = the two member sets.
2. `sugA = ZoneEngine.suggestions(memberSongIds: A, limit: 200)`, `sugB` likewise.
3. `fitX(song)` = 1.0 if the song is a member of X; else `1 − position/200` if it is in `sugX`; else 0.
4. `hybridScore(song) = min(fitA, fitB)`. Candidates = `A ∪ B ∪ sugA ∪ sugB`. Drop score 0.
5. Take the top 24 by score (ties by id), max 2 per artist.
6. Create a pocket "A × B" and a plant with `seed.kind = .hybrid`, `parentSeedIds = [A.seed.id, B.seed.id]`,
   `via = "self"`. If either parent has `blackOnly`, the hybrid has it.

Fewer than 8 songs score above 0 ⇒ show "These two don't cross yet. Grow them a little first." and create nothing.

### 9.6 The social loop (all of it)

After planting, the plant screen offers **Send yours back**: it opens the share sheet for My seed. That is the
whole network: gift, plant, gift back. No accounts, no followers, no feed, no server state.

## 10. Use 3: the year seed

"My musical seed for 2026." Unlike a slideshow, every part is a pocket you can play, save, burn and give.

### 10.1 Build (`YearSeedBuilder.build(year:)`)

Input: `PlayHistoryStore.events` (plus `SeedRollupStore`, §10.2) whose local date is inside the year.
Per song: `completed` = events with `listenedFraction ≥ 0.5` or not skipped; `skips`; `days` = distinct local days;
`seedFallback` plays count 0.25.

`yearScore = completed − 0.5 × skips + log2(1 + days)`

Sections, in this fixed order (the order the seed code relies on):

| Key | Title | Rule | Size |
|-----|-------|------|------|
| `top` | Top of 2026 | highest `yearScore`, max 2 per artist | 24 |
| `new` | First heard in 2026 | first-ever event is in the year and the song has no earlier stat; by `yearScore` | 24 |
| `repeat` | On repeat | highest play count inside any 7-day window | 12 |
| `lost` | Lost and found | ≥ 5 completed plays in the year, none in the last 90 days | 12 |
| `q1` … `q4` | Winter, Spring, Summer, Fall | top `yearScore` using only that quarter's events | 12 each |

`songIds` = the union, `top` first. Filters: none by default. `period` = Jan 1 to Dec 31. Empty sections are omitted.

### 10.2 History coverage

`PlayHistoryStore` keeps at most 20,000 events, so a heavy listener's January can roll off before December.
`SeedRollupStore` fixes this going forward: on each history save it folds new events into
`months["YYYY-MM"][songId] = {completed, skips, days: [dd], firstAtMs, lastAtMs}` (idempotent by event id
high-water mark). The year builder reads rollups for months that history no longer covers.

For 2026 the first rollup runs over whatever history exists. The year seed states its real coverage
("Based on your plays since March 4") and never implies a full year it does not have.

### 10.3 Lifecycle and actions

- Available from December 1. Recomputed on open until January 7, then frozen into `SeedStore.saved`.
- Actions on the year seed and on every section: **Play** (derived run), **Save as pocket** (parent + child
  pockets), **Keep on this device** (collection Rip/Burn), **Share** (code = `top` only by default; file = all),
  **Make this my seed** (pins `top` into the cache).
- The share card shows the title, the top 5 songs as text and a QR. No play counts, no minutes.

## 11. Use 4: themed seed pockets (worked example: Kwanzaa 2026)

### 11.1 Campaign manifest

Campaigns are data, not code. `public/campaigns/index.json` lists active campaigns; each has its own file,
loaded offline-first with the same cache discipline as `black-artist-credits.json`.

```json
{
  "schema": 1,
  "id": "kwanzaa-2026",
  "title": "Kwanzaa 2026",
  "subtitle": "Seven days, seven principles, from your own seed",
  "startDay": "2026-12-26",
  "endDay": "2027-01-01",
  "filters": { "blackOnly": true },
  "perPartTarget": 12,
  "perPartMin": 6,
  "parts": [
    { "key": "umoja", "day": "2026-12-26", "title": "Umoja", "meaning": "Unity",
      "note": "To strive for and maintain unity in the family, community, nation and race.",
      "keywords": ["unity","together","family","community","people","one","us","home"],
      "genres": ["soul","funk","gospel"],
      "anchors": [ { "am": "000000000", "pdj": "sng_…", "title": "…", "artist": "…" } ] }
  ]
}
```

The seven parts, in order:

| Day | Key | Principle | Meaning |
|-----|-----|-----------|---------|
| Dec 26 | `umoja` | Umoja | Unity |
| Dec 27 | `kujichagulia` | Kujichagulia | Self-Determination |
| Dec 28 | `ujima` | Ujima | Collective Work and Responsibility |
| Dec 29 | `ujamaa` | Ujamaa | Cooperative Economics |
| Dec 30 | `nia` | Nia | Purpose |
| Dec 31 | `kuumba` | Kuumba | Creativity |
| Jan 1 | `imani` | Imani | Faith |

The `note`, `keywords`, `genres` and `anchors` of each part are **editorial content owned by Levi and the CAO.**
The implementer ships the mechanism and a manifest with the structure above; Levi signs off the words and the
anchors before the campaign goes live. The pockets the `kwanzaa-pockets` session is hand-building for Levi are
the natural source of the `anchors`.

### 11.2 Build (`ThemedSeedBuilder.build(campaign:pool:)`)

Pool = the 300-song ranking (§4), filtered by the campaign's `filters` (Kwanzaa: Black-only, fail closed).

1. For each pool song and each part compute
   `partScore = 3 × isAnchor + 2 × keywordHit + 1 × genreHit`, where `isAnchor` matches by `am`, `pdj`, or
   exact normalized artist + title; `keywordHit` = (number of part keywords found in the song's
   `sentimentKeywords` or title tokens) ÷ (number of part keywords), capped at 1; `genreHit` = 1 if the song's
   genre family is in the part's `genres`.
2. **Balanced assignment.** Repeat until no part can take a song: go through the parts in order; each part
   below `perPartTarget` takes its best unassigned song with `partScore > 0` (ties: higher seed score, then id).
   A song belongs to at most one part. Max 2 songs per artist per part.
3. **Fill.** A part below `perPartMin` takes the highest-ranked unassigned pool songs regardless of
   `partScore`, so no day is empty. A filled song is marked so the UI can say "From your seed".
4. A part still below `perPartMin` (tiny library) is kept with what it has; the campaign card says
   "Play more music and this grows".

Output: a `MusicSeed` with `kind = .themed`, `themeId`, `filters` from the campaign, and one `Section` per part
(`key`, `title` = "Umoja · Unity", `note`, `day`, `songIds`). Deterministic for a given pool and manifest.

### 11.3 Surfacing, saving, browsing

- From `startDay − 3` to `endDay`, For You shows a campaign card. During the campaign it reads
  "Day 3 · Ujima · Collective Work and Responsibility" and ▶ plays that day's section as a derived run.
- **Save to my pockets** materializes a parent pocket "Kwanzaa 2026" with seven child pockets, each starting
  with a `PocketNote` holding the principle and its meaning. Parent and children get `blackOnly` from the
  campaign filters and `seedId`. It is then a normal pocket tree: browsable, editable, exportable.
- Until saved, the themed seed is rebuilt on open (it follows your seed). Once saved it is frozen; "Rebuild
  from my seed" regenerates it on request.
- Shareable like any seed. A friend who plants it gets the giver's seven pockets, and "Rebuild from my seed"
  to make their own version.
- After `endDay` the card disappears; saved pockets stay.

### 11.4 Kwanzaa timing

Kwanzaa starts December 26, eleven days after this design. The fast track is P1 → P2 (ranking only) → P4
(materialize) → P5 on Apple, shipped to TestFlight from the tester release line by December 22. Sharing,
planting and the garden are not on the Kwanzaa path. If the fast track slips, the hand-built pocket tree for
Levi still ships as an ordinary `.pocket.pdjcollection` file, which works today.

## 12. Telemetry and the dead-air KPI

All local, through `DiagLog` (testers' logs reach S3 through the existing remote-diag path). No new analytics
service and no server-side share tracking.

| Line | When |
|------|------|
| `[seed] rank n= core= swaps= ms=` | each ranking pass |
| `[seed] cache size= ready= readyMin= wanted= bytes= fetch=` | each cache plan and launch reconcile |
| `[seed] used song= for= rule=R1\|R2\|R3\|hop gapMs=` | a seed song covered a start or transition |
| `[seed] miss rule= reason=empty\|gated\|recent` | a rule fired and the pool had nothing |
| `[seed] share kind= via=link\|qr\|nfc\|file songs= dropped=` | a share completed |
| `[seed] plant via= total= local= am= dormant=` | a plant was created |
| `[garden] drip plant= n=` · `[garden] tend plant= keep\|prune\|auto` | growth |

`DeadAirMeter.Day` gains additive-optional counters: `seedSaves` (count of `[seed] used`), `seedMisses`,
`seedReadyActiveS` (active seconds during which ≥ 30 minutes of gate-passing seed audio was on the device).
`transitionBegan(cause:)` gets causes `seed-swap` (R2) and `seed-bridge` (R3). The daily summary line adds
`seed=saves/misses ready=NN%`. `scripts/deadair-report.py` prints the three columns.

Targets:

- Replay tests of the field sequences: dead air ≤ 2 s per transition, with the seed pool stocked.
- Field: `seedReadyActiveS / active s` ≥ 99 % for a listener with ≥ 50 ripped songs.
- `seedMisses` trending to zero. Every miss names its reason, so triage is a grep.

## 13. Privacy: what a seed reveals

A seed is a portrait. The design treats it that way.

**What a shared seed contains:** up to 128 song identities (code) or 500 (file); optional title, display name
and note typed by the user; the Black-only and clean-only flags; a year or theme id; in the file only, the
fingerprint and section titles. `createdAt` is rounded to the day.

**What it can reveal by inference:** taste, language, likely age band (era), mood, and through the songs
themselves possibly faith, politics, identity or relationships. The Black-only flag reveals a listening
preference. A year seed reveals what the year sounded like, though not when or how often.

**What it never contains:** play counts, timestamps of plays, skip data, location, motion or listening-context
tags, device or install ids, profile ids, Apple Music library handles (`amlib_`, `amPlaylistId`), collection
names other than the seed's own title, the exclusions list, rip or burn state, anything about other people.

**Controls:**

- Sharing always goes through a **preview** that lists every song. The user can remove any song from this
  share (one tap) or add it to "Never in my seed" (permanent, `SeedStore.exclusions`).
- Display name is off by default; the share sheet asks once and remembers.
- Links keep the seed in the URL fragment: PocketDJ's servers never receive it. The web page's song-title
  lookup goes from the visitor's browser to Apple and sends the song ids to Apple; the page says so in one line.
- A seed link is a bearer object: anyone who gets the link can read it, and it cannot be revoked. The share
  sheet says "Anyone with this link can see these songs."
- The received display name is unverified and is always shown as "Says it's from …".
- Plants are pockets, so their membership ids already reach the rec engine under the existing pockets
  upload (ids only, never names). `PRIVACY.md` gets a seed section in P6.
- Received seeds are untrusted input: size limits, allow-listed archive entries, digits-only ids, plain-text
  rendering, no URLs followed from inside a seed.

## 14. UI surfaces per platform

No new tab. The seed is where playing already happens; the garden is where pockets already live.

| Surface | iPhone / iPad | Mac / visionOS | tvOS | CarPlay | Android | PWA |
|---------|---------------|----------------|------|---------|---------|-----|
| **My Seed card** (top of For You): leaf art, "24 songs · 41 of 50 ready", ▶ Play, Share | Yes | Yes | Play only | "My Seed" row in the root list: plays the cache offline | Yes | No |
| **My Seed screen**: core list, remove / never, cache status, Share, Save as pocket | Yes | Yes | Read-only | No | Yes | No |
| **Share sheet**: preview, name toggle, Link, QR card, File, Seed tag (NFC) | Yes (NFC iPhone only) | Link, QR, File | No | No | Yes (NFC write; phone-as-tag in P10) | No |
| **Plant preview** | Yes | Yes | No (plants arrive by sync) | No | Yes | Import a seed as a pocket (P11) |
| **Garden**: a "Pockets \| Garden" switch at the top of the Pockets screen; plant rows with stage icon, giver, sprout count | Yes | Yes | Browse and play | Plants appear as pockets | Yes | Planted pockets appear as pockets |
| **Plant screen**: the pocket, sprouts with Keep / Prune, Water, Auto-grow, Cross-pollinate, Send yours back | Yes | Yes | Play only | No | Yes | No |
| **Year seed** (December card on For You, then in Garden) | Yes | Yes | Play sections | No | Yes | No |
| **Campaign card** (For You, during a campaign) | Yes | Yes | Play today's part | Today's part as a row | Yes | Card links to the saved pocket only |
| **Now Playing caption** "From your seed" | Yes | Yes | Yes | No | Yes | No |
| **Settings ▸ Storage ▸ Musical seed** | Yes | Yes | No | No | Yes | No |

SwiftUI rules that apply (from past incidents): no derivations in view bodies (stores publish ready-made row
models); controls beside, not inside, `NavigationLink` labels on macOS; shared code never lands inside a
platform `#if`; NFC code and entitlements are per-SDK.

## 15. Phased implementation plan

Rules for every task:

- Branch first (`feat/seed-p<N>-<slug>` off `main`); never edit on `main`. Testers ship from the release line
  (`release/tf-black-only` + `main`), never plain `main`.
- One task = one commit with its tests. Tests wait on conditions, never fixed sleeps.
- After adding test files run XcodeGen and confirm the new test count is non-zero (the zero-tests trap).
- Additive-optional fields only; no schema bumps on existing documents.
- Paths below are relative to the repo root. "Unit" = `apple/Tests/Unit/`, "ATest" =
  `android/app/src/test/java/com/levi/pocketdj/`, "Vitest" = next to the source file.
- Reviewer checks §1.1 (rights rule) and §3.4 (no inverse, gates fail closed) on every phase.

### P0. Prerequisite (not this program's work)

`fix/bg-am-handoff-cascade` merges to `main` with `MusicSeed` and `MusicSeedSelector`. **No P1+ task edits
`SafetyBuffer.swift` or `SetlistPlayer.swift` before that merge.** P1 tasks that only add new files may start earlier.

### P1. Model, codec, fixtures

| ID | Task | Acceptance tests |
|----|------|------------------|
| P1.1 | Move `MusicSeed` to `apple/PocketDJ/Models/MusicSeed.swift` (selector stays in `SafetyBuffer.swift`). Add the v2 optional fields and a lenient `init(from:)`. Add `MusicSeedCodec` (ms-since-1970 dates). | `MusicSeedModelTests`: (a) a v1 JSON (only the five v1 keys) decodes, v2 fields nil; (b) v2 round-trips equal; (c) an unknown `kind` string decodes with `kind == nil`; (d) a bad `fingerprint` object leaves `fingerprint == nil` and the rest intact; (e) `createdAt` encodes as a number of ms. All existing safety-buffer tests still pass. |
| P1.2 | `src/seed/musicSeed.ts` (types) and `src/seed/seedCode.ts` (encode, decode, `fitting`, CRC, ULEB128, base64url) per §7.1. | Vitest: round-trip for 1, 24 and 128 songs; flags; sections; rejects bad CRC, unknown version, n = 0, id 0, section sum mismatch, trailing bytes, invalid UTF-8; a 24-song seed with 20-byte title and 10-byte author is ≤ 220 base64url chars; `fitting(seed, 132)` returns ≤ 12 songs and no title. |
| P1.3 | `scripts/gen-seed-fixtures.mjs` writes ≥ 12 vectors (`{name, seed, codeBase64url, seedId}`) to the Apple and Android fixture paths. | Running it twice produces identical files. Vectors include every flag, max lengths, a 5-byte id, a sectioned seed. |
| P1.4 | `apple/PocketDJ/Models/SeedCode.swift`: Swift port. | `SeedCodeTests`: every fixture vector encodes to the exact string and decodes to the exact seed; the rejection cases of P1.2; `seedId` matches. |
| P1.5 | `android/.../data/seed/MusicSeed.kt`, `SeedCode.kt`: Kotlin port. | `ATest data/seed/SeedCodeTest`: same vectors, same rejections. `MusicSeedJsonTest`: v1 and v2 JSON decode with `PdjJson`. |
| P1.6 | `MusicSeedExporter.portable(_:songsById:librarySongs:)` per §3.3. | `MusicSeedExporterTests`: `amlib_` ids never appear in output; `pdj` only for published-catalog ids; refs are `am:<id>` or `t:<i>`; section ids rewritten consistently; session/collection ids stripped; `createdAt` rounded to the UTC day. |

### P2. My seed: ranking, store, cache

| ID | Task | Acceptance tests |
|----|------|------------------|
| P2.1 | `MusicSeedSelector.rankIdentity(candidates:n:maxPerArtist:mayStart:)` per §4.1–4.3. Pure. | `SeedRankingTests`: eligibility (studio, profile, excluded, 30 s and 20 min songs dropped; unknown length kept); score formula on 3 hand-computed rows; skip penalty; tie by id; artist cap; recording-key dedupe; genre floor swaps exactly one pick; never-played library songs appear only as fill; `mayStart` filter applied before diversity. |
| P2.2 | `SeedStore` (`pocketdj-seeds.json`) with `identity`, `saved`, `exclusions`, `settings`; `refreshIdentity(now:)` with the 20 h gate and the 15 % stability rule (§4.4). | `SeedStoreTests`: persists and reloads; second refresh inside 20 h is a no-op; a challenger 10 % better does not replace an incumbent, 20 % better does; excluding a song removes it on the next refresh; UI-test launch URL is a temp file. |
| P2.3 | `MusicSeedSelector.planCache(ranking:onDevice:ripped:sizeSongs:capBytes:gateQuotas:)` per §5. Pure. Returns `keep`, `fetch`, `wanted`, `unpin`. | `SeedCachePlanTests`: on-device first; unripped go to `wanted`; song cap and byte cap both enforced; gate quota adds up to 10 passing songs; size Off returns everything in `unpin`. |
| P2.4 | `SeedCacheController`: runs the plan, calls `BurnStore.burn(automatic: true)` + `pin(reason: "seed")`, unpins leavers into 7-day holds, Wi-Fi / cellular rule, disk guard, launch reconcile, single-flight, 10-minute retry gate. State in `pocketdj-seed-cache.json`. | `SeedCacheControllerTests` with a fake burn seam: fetches only `fetch`; no fetch on cellular when ≥ 10 ready; fetch of ≤ 10 on cellular when < 10 ready; no fetch under 1 GB free; a missing file is unpinned by reconcile; at most 5 swaps per day; a failed id is not retried within 10 minutes. |
| P2.5 | Storage integration: seed pins join `StorageManager`'s protected set; Settings ▸ Storage ▸ "Musical seed" row (size picker, bytes used, "Remove downloaded seed songs"). | `StorageSeedTests`: soft-cap prune never evicts a seed-pinned burn; "Remove" deletes files, sets size Off, keeps stats and collections. UI test: the row exists and the picker persists. |
| P2.6 | Wire-up in `PocketDJApp`: refresh on foreground and in the existing BG processing task; `[seed] rank` and `[seed] cache` log lines. | Unit test of the log-line formatter. Manual check on a simulator with the fixture catalog: the two lines appear once per launch. |

### P3. Fallback (after P0 and P2)

| ID | Task | Acceptance tests |
|----|------|------------------|
| P3.1 | `SeedFallbackPool.pick(current:gates:now:)` per §6. Pure. | `SeedFallbackPoolTests`: excludes songs played < 3 h ago, the current song, gate failures, exclusions; tempo fit ordering with known BPMs; empty pool returns nil with a reason. |
| P3.2 | Hop order: add the seed pool after on-device upcoming rows in `SetlistPlayer`'s hop; inserted row has `origin = .seedFallback`; stalled row plays next. | Extend the in-flight hop tests: with no ready upcoming row and a stocked pool the hop kind is `seed-pool` and the stalled row is at `index + 1`; Black-only session + pool with no passing song ⇒ no seed hop. |
| P3.3 | R2 predictive swap at `onNearEnd`. | Replay test: Apple Music marked failing, next row Apple-Music-only, pool stocked ⇒ the next started row is a seed row and `DeadAirMeter` records a transition gap ≤ 2 s. |
| P3.4 | R3 reactive bridge at 3.0 s for automatic transitions; explicit single-song taps keep the 8 s path. | Replay tests: (a) auto-advance into a row that never resolves ⇒ seed audio by 3.5 s; (b) an explicit tap on one song ⇒ no substitution before 8 s. |
| P3.5 | R1 ready-first start for collection ▶ Play / Shuffle. | Test: a run whose first row is not instant and whose fifth row is on device starts with the fifth row; a run with no on-device row starts with a pool song. |
| P3.6 | History tag `seedFallback` on `PlayEvent` (additive-optional); such plays count 0.25 in the ranking; Now Playing caption. | `SeedRankingTests` addition; `PlayHistoryStore` decodes old events unchanged. |
| P3.7 | `DeadAirMeter` counters and causes (§12); `deadair-report.py` columns. | `DeadAirMeterTests`: counters persist; an old day document decodes with nil counters; summary line format. The report script runs on a fixture log. |
| P3.8 | Field replay: encode the 12-15 field sequence (Apple Music refusing every play for 20 minutes, background) as a test. | Dead air ≤ 2 s per transition across the whole sequence with a stocked pool; with an empty pool the test asserts the `[seed] miss reason=empty` line. |

### P4. Seed screen and "save as pocket"

| ID | Task | Acceptance tests |
|----|------|------------------|
| P4.1 | `SeedMaterializer.pockets(from:resolution:)`: seed → one pocket, or parent + child pockets for sections; sets `seedId`, `blackOnly`, `cleanOnly`, section notes. Add `Pocket.seedId` (additive-optional). | `SeedMaterializerTests`: flat and sectioned seeds; child order = section order; first note = section note; `blackOnly` stored as `true`/nil; an old collections document decodes unchanged; a pocket with `seedId` round-trips through `PocketZip`. |
| P4.2 | My Seed card on For You + My Seed screen (core list, ready count, remove from seed, "Never in my seed", Save as pocket, Play). Row models computed in the store, not in view bodies. | UI test with the fixture catalog: the card shows, the screen lists 24 rows, "Never in my seed" removes the row after refresh, Save creates a pocket named "My seed". |
| P4.3 | CarPlay "My Seed" root row; tvOS card (play only). | Unit test of the CarPlay template builder; tvOS build green. |

### P5. Themed seeds and Kwanzaa (needs P1, P2.1, P2.2, P4.1)

| ID | Task | Acceptance tests |
|----|------|------------------|
| P5.1 | `Campaign` model + `CampaignStore` (loads `public/campaigns/index.json` and campaign files offline-first; fixture override for tests). | `CampaignStoreTests`: decodes the Kwanzaa manifest; malformed JSON keeps the cached copy; an HTML-200 body is rejected; active-window logic for Dec 23, Dec 26, Jan 1, Jan 2. |
| P5.2 | `ThemedSeedBuilder.build` per §11.2. Pure. | `ThemedSeedBuilderTests`: anchors land in their part; a song is in at most one part; balanced sizes on a 100-song pool; fill marks; max 2 per artist per part; deterministic output; with `blackOnly` and credits not loaded the result is empty (fail closed). |
| P5.3 | `public/campaigns/index.json` + `public/campaigns/kwanzaa-2026.json` with the seven parts (§11.1). Keywords, notes and anchors are placeholders marked `"draft": true` until Levi signs off. | A script check validates the manifest against the schema: seven parts, the seven days in order, unique keys. |
| P5.4 | Campaign card on For You: day title, ▶ today's part (derived run), "Save to my pockets" (materializes the tree), "Rebuild from my seed". | UI test with a fixture clock on Dec 28: the card reads "Day 3 · Ujima"; Save creates a parent with seven children; each child's first note holds the principle. |
| P5.5 | Android port of P5.1, P5.2, P5.4 (needs the Android P2.1 port from P11.1). | ATest mirrors of the builder tests using the same fixture pool JSON; emulator screenshot of the card. |

### P6. Share out

| ID | Task | Acceptance tests |
|----|------|------------------|
| P6.1 | `SeedLink` (parse and build `https://seed.pocket-dj.com/#…` and `pocketdj://seed/…`), parsed before `JukeboxLink`; entitlements `applinks:seed.pocket-dj.com` on the four entitlement files. | `SeedLinkTests`: both forms round-trip; a jukebox URL is not a seed link and vice versa; a 2,001-character URL is refused. |
| P6.2 | `SeedZip` export and import per §7.4; `detectKind` gains `.seed`. | `SeedZipTests`: round-trip; an extra entry (`audio.mp3`) fails the import; oversize archive fails; string truncation; non-digit `am` rejected; legacy pocket and playlist files still detect as before. |
| P6.3 | Share sheet: preview with per-song remove, name toggle, Link (ShareLink), QR card image, File. | UI test: removing a song changes the link; the name toggle changes the code; the file exports with the explicit `.seed.pdjcollection` name. |
| P6.4 | Static landing page under `scripts/seed-site/` (uses the built `seedCode.ts`), `.well-known` files, `scripts/publish-seed-site.sh` modelled on the jukebox script. Infra (distribution, certificate, DNS) is set up by the lead, not by the implementer. | Playwright: opening the page with a fixture code shows the title and N rows; a corrupt code shows the error state; no network call to pocket-dj.com carries the code. |
| P6.5 | `PRIVACY.md` seed section; share-sheet copy from §13. | Reviewer reads it against §13. |

### P7. Plant

| ID | Task | Acceptance tests |
|----|------|------------------|
| P7.1 | `SeedResolver.resolve` per §8.2. Pure given a catalog snapshot and an Apple Music availability set. | `SeedResolverTests`: each of the five steps in isolation; order of precedence; a live version does not match a studio version; length mismatch > 3 s blocks the text match; unauthorized Apple Music ⇒ dormant. |
| P7.2 | `GardenStore` (`pocketdj-garden.json`), `Plant`, `Sprout`; plant creation from a seed + resolution; duplicate detection by seed id; pocket/plant delete coupling. | `GardenStoreTests`: persist and reload; planting the same code twice returns the first plant; deleting the pocket deletes the plant; lenient decode of a document with an unknown sprout state. |
| P7.3 | Plant preview sheet; routing from `onOpenURL` (link) and `importAny` (file); onboarding stash. | UI tests: a seed link opens the preview and writes nothing until Plant; Plant creates the pocket and routes to it; a file with extra entries shows the error and creates nothing. |
| P7.4 | Garden list ("Pockets \| Garden" switch) and plant screen (pocket content, dormant rows greyed, "Send yours back"). | UI test: the planted seed appears under Garden with the giver line; dormant count shown. |
| P7.5 | Dormant re-resolution (once per day, on source change). | `GardenStoreTests`: a dormant identity becomes a member after the catalog gains a matching song; no second attempt inside 24 h. |
| P7.6 | Add `pocketdj-garden.json`, `pocketdj-seeds.json`, `pocketdj-seed-rollups.json` to `CloudSyncService`'s document list with `reloadFromDisk` hooks and the fixture guard. | `CloudSyncServiceTests`: the three documents are registered; a pulled garden replaces the local one and the store reloads; no CloudKit call under `PDJ_USE_FIXTURE`. |

### P8. Growth

| ID | Task | Acceptance tests |
|----|------|------------------|
| P8.1 | `GardenDrip.plan(plants:now:suggest:)` per §9.2. Pure; `suggest` is an injected closure over `ZoneEngine.suggestions`. | `GardenDripTests`: interval, the < 6 offered rule, the 12-per-day cap, expiry at 21 days, dormancy after 3 ignored drips, Water once per day, gate filtering for a `blackOnly` plant, pruned songs never re-offered. |
| P8.2 | Keep / Prune / Water on the plant screen; feedback to `RecFeedbackStore`; growth stage icon. | `GardenStoreTests`: keep adds to the pocket and marks the sprout; prune records feedback; stage thresholds. UI test for the two buttons. |
| P8.3 | Auto-grow per plant (≤ 3 per week) and "Add kept songs to my Apple Music library" (off by default, existing owner-gated path). | `GardenDripTests`: auto keeps exactly the top sprout, stops at 3 in 7 days; with the library toggle off no library write seam is called. |
| P8.4 | Cross-pollination per §9.5. | `CrossPollinateTests`: hand-built A, B and suggestion lists give the expected top songs; fewer than 8 ⇒ nil; `blackOnly` inherited; `parentSeedIds` set. |

### P9. Year seed

| ID | Task | Acceptance tests |
|----|------|------------------|
| P9.1 | `SeedRollupStore` with incremental, idempotent folding of history events into monthly aggregates. | `SeedRollupStoreTests`: folding the same events twice changes nothing; events across a month boundary land by local date (`tzOffsetMin`); survives history trimming. |
| P9.2 | `YearSeedBuilder.build(year:)` per §10.1, reading history + rollups; coverage start date. | `YearSeedBuilderTests`: each section rule on a synthetic year; section order fixed; empty sections omitted; `seedFallback` plays weigh 0.25; coverage date = first event. |
| P9.3 | Year seed card (from Dec 1), screen with per-section Play / Save / Keep on device / Share, freeze after Jan 7. | UI test with a fixture clock and history: the card appears on Dec 1, not on Nov 30; Save creates a parent pocket with one child per section. |

### P10. NFC

| ID | Task | Acceptance tests |
|----|------|------------------|
| P10.1 | iOS "Make a seed tag": Core NFC write of one URI record, capacity-aware via `SeedCode.fitting`. iPhone target only; entitlement and usage string per SDK; mac, tvOS, visionOS archives unaffected. | Unit test of the NDEF payload builder (bytes for a known URL) and of `fitting` for 144 / 504 / 888 bytes. All four platform builds green. Device check by Levi with an NTAG215: write, then a second iPhone opens the preview. |
| P10.2 | Android tag write (`NfcAdapter`, `Ndef`). | ATest of the NDEF message builder. Device check: an iPhone reads a tag written by Android. |
| P10.3 | Android phone-as-tag: `HostApduService` Type 4 emulation while the share screen is open. | ATest of the APDU state machine (select app, select CC, read CC, select NDEF, read NDEF). Device check: iPhone and Android readers both open the link. Do not ship without both checks. |

### P11. Android and PWA parity

| ID | Task | Acceptance tests |
|----|------|------------------|
| P11.1 | Kotlin ports of ranking, cache plan, cache controller (over the Android `BurnStore` / `TemporaryHolds`), `SeedStore`. | ATest mirrors of P2.1–P2.4 using shared fixture JSON (same inputs, same expected ids as the Swift tests). |
| P11.2 | Android fallback pool in `SetlistSequencer` / `PlaybackController` with the Android `DeadAirMeter` counters. The Black-only gate runs before the seed path (the 12-13 source-order lesson). | ATest: seed hop when no ready row; a source-order guard test that the Black-only gate precedes the seed pick. |
| P11.3 | Android share (link, QR, file), `DeepLinkParser` verb `seed`, https filter for `seed.pocket-dj.com`, plant preview, resolver, garden, growth. | ATest mirrors of P6.1, P6.2, P7.1, P7.2, P8.1, P8.4; emulator screenshots of the preview and the garden. |
| P11.4 | Android year seed and seed screen. | ATest mirror of P9.2. |
| P11.5 | PWA: accept a seed link or seed file and import it as a pocket (resolution steps 1–2 only, against the loaded indexes); unresolved songs listed as text. | Vitest for the resolver; Playwright: importing a fixture seed creates a pocket with the expected members. |

### Order and parallelism

```
P0 ──► P1 ──► P2 ──► P3 (dead-air KPI)
        │      └──► P4 ──► P5 (Kwanzaa, by Dec 22)
        └──► P6 ──► P7 ──► P8
                     └──► P9      P10 after P6      P11 follows each Apple phase
```

Kwanzaa fast track: P1.1, P2.1, P2.2, P4.1, P5.1–P5.4. Then P3 (the KPI) before any sharing work.
Parallel agents use separate worktrees.

## 16. Open product questions for Levi

Each has a recommended default; the plan proceeds on the default unless Levi says otherwise.

1. **Cache size default.** 50 songs / 500 MB, on by default. *Recommended: yes*, because the fallback is the
   KPI. Alternative: off until the user opts in, as with the storage soft cap.
2. **Tended or autonomous growth.** *Recommended: tended by default*, auto-grow as a per-plant opt-in.
3. **Does planting ever add to the Apple Music library?** *Recommended: never by itself*; a per-plant opt-in
   for kept songs only.
4. **Kwanzaa campaign runs Black-only by default.** *Recommended: yes* (`filters.blackOnly: true` in the
   manifest), so the seven pockets hold verified Black artists only. Confirm, and confirm that a user with few
   verified artists sees smaller pockets rather than unfiltered fill.
5. **Kwanzaa words and anchors.** Who writes the seven notes, keyword lists and anchor songs: Levi, or the CAO
   from the hand-built pockets with Levi's sign-off? *Recommended: the latter.*
6. **Display name on shared seeds.** *Recommended: off by default, asked once.*
7. **Where the Garden lives.** *Recommended: a "Pockets | Garden" switch in Pockets and a My Seed card on
   For You; no new tab.* Alternative: its own tab.
8. **Seed size.** Core 24 (fits an NTAG215 and a clean QR). Alternative: 12 for a tighter "essence".
9. **Hosted short links** (`seed.pocket-dj.com/s/abc123`) would give link previews with artwork and fit the
   smallest tags, but put seeds on our server (storage, takedown, privacy). *Recommended: not in v1.*
10. **Explicit taps.** Keep the 8 s wait before substituting when the listener tapped one specific song
    (the 3 s bridge applies to automatic transitions only). *Recommended: yes.*
11. **Notifications.** One optional weekly local notification "Your garden has new sprouts". *Recommended: not in v1.*
12. **Free or paid.** Seeds, planting and the fallback free; the garden's growth features are a candidate for
    a later paid tier. Needs the CRO. *Recommended: all free through the first campaign.*
13. **YouTube-line listeners** have no rips of their own, so no on-device seed audio. Accept an empty fallback
    for them in v1, or prioritize a path? *Recommended: accept, and show the reason on the seed card.*
14. **Physical seed cards.** Print NTAG215 cards for Levi to hand out? Outside engineering; the app side is P10.1.

## 17. Risks

| Risk | Why it matters | Mitigation |
|------|----------------|------------|
| Model drift from the in-flight branch | `MusicSeed` may change before it merges | P0 gate; P1.1 re-reads the merged struct first; v2 touches only new optional keys; the designer or reviewer diffs the merged struct against §3.1 before P1 starts. |
| Kwanzaa date (Dec 26) | Eleven days; App Store review is out of reach | TestFlight fast track (§11.4); the hand-built pocket file as fallback; campaign content is CDN data, so words can be fixed without a build. |
| Empty seed for new or Apple-Music-only users | Nothing ripped ⇒ nothing to fall back to | Cache fills from stream-through-rip; readiness is visible; `seedMisses` with reasons; ready-first start (R1) uses any on-device row, not only seed rows. |
| Black-only or clean-only session with a thin gated pool | Fallback silently empty | Gate coverage quota in the cache (§5); `[seed] miss reason=gated`; never fail open. |
| The 3 s bridge fires on healthy Apple Music starts | Baseline median Apple-Music-to-Apple-Music gap is 2.5 s, half ≥ 3 s | R2 (predictive) removes most cases before they happen; R3 applies to automatic transitions only; tune the constant from `[seed] used rule=R3` counts; the stalled row plays next, so nothing is lost. |
| Fallback inflates its own songs | Seed plays raise affinity and entrench the seed | `seedFallback` plays weigh 0.25; 3-hour recency exclusion; stability rule limits swaps, not freshness. |
| Storage pressure and prune regressions | The 10-23 launch crash loop came from per-item work on the main actor | One-pass plans, chunked async, stamp-first, protected set; cache capped by songs and bytes; disk guard. |
| Year seed coverage | 20,000-event cap; 2026 history may be partial | Rollup store going forward; honest coverage line for 2026. |
| Links mangled by messengers | Fragment or long URL truncated | CRC detects it and the page shows a clear error; QR and file as alternatives; URLs stay under 2,000 characters. |
| Universal-link setup | A wrong AASA silently falls back to the web page | Custom-scheme button on the page; the publish script verifies both `.well-known` files; device check before announcing. |
| Entitlement changes | New associated domain and NFC capability can invalidate the manual tvOS profile and break mac / vision archives | NFC is iPhone-only with per-SDK entitlements; regenerate the tvOS profile if signing fails; all four archives built in P6.1 and P10.1. |
| NFC expectations | "Tap phones" does not exist for third-party apps on iPhone | Say so in the UI and to Levi: tags, AirDrop proximity, Android phone-as-tag. Device verification gates P10. |
| Untrusted input | Seeds come from strangers | Strict decoder, allow-listed archive entries, limits, plain-text rendering, no side effects before the Plant tap. |
| Rights | Any path that moves audio between users is a legal problem | §1.1 enforced in the importer and checked in every review; no audio field exists in any format. |
| Privacy surprise | A seed is a portrait; links cannot be revoked | Preview before every share, per-song removal, permanent exclusions, name off by default, fragment-only links, clear copy. |
| Storefront gaps | A catalog id valid in one country is missing in another | Batched availability check; dormant state; text identity lets a later source resolve it. |
| Cultural content | Kwanzaa wording and song choices must be right | Editorial content is data owned by Levi and the CAO; `draft` flag blocks go-live until sign-off. |
| Scope | Eleven phases | Each phase ships alone and is useful alone; the order puts the KPI and Kwanzaa first and the network last. |
| Android and PWA drift | Three codecs for one format | TypeScript reference + generated vectors that Swift and Kotlin must match byte-for-byte; shared fixture pools for ranking and builders. |
