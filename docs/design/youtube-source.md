# YouTube as a music source (Apple + Android)

Status: design, branch `feat/youtube-source` (2026-11-28). Basis: the AfricanIntellect.Club YouTube
integration (`africanintellect/apps/SPEC-HEART.md` §4.2–4.3, `apps/ios/AICClub/Heart/Media/*`,
`apps/android/app/src/heart/java/club/africanintellect/heart/media/*`).

## Goal

PocketDJ plays music without an Apple Music account. A person can turn on **Apple Music**, **YouTube**,
or both. They can search YouTube, play results, and build collections (playlists, pockets, set lists)
from YouTube songs the same way they do from Apple Music songs. Features turn on or off depending on
which services are on and what the playing song's source allows.

## Levi's decisions (2026-11-28)

1. **Follow YouTube's terms.** Official embedded player, visible on screen, foreground only. No
   background audio, no audio-only mode, no download, rip or stems.
2. **Search through our server**, with a shared cache, plus a Google quota-extension request. When the
   quota is spent, fall back to YouTube's own search page inside the app.
3. **Two-way sync with the person's YouTube account**: Google sign-in, import their YouTube playlists,
   and write PocketDJ playlists back to YouTube (like Apple Music write-back).

## YouTube rules we follow (from SPEC-HEART §4.2, which is verified against the YouTube API terms)

- Playback is the **IFrame Player API** in a local HTML page. Apple: `WKWebView.loadHTMLString(_, baseURL:
  https://pocket-dj.com)`. Android: `WebView.loadDataWithBaseURL("https://pocket-dj.com", …)`. Player
  vars `playsinline=1`, `enablejsapi=1`, `origin=https://pocket-dj.com`. A missing origin causes error 153.
- The player is at least 200 × 200, nothing is drawn over it, YouTube branding is untouched, there is one
  player at a time, and it autoplays only while visible.
- **Playback pauses when the app leaves the foreground.** No background audio session is used for a
  YouTube row, and there is no audio-only mode, no ad blocking and no downloading.
- Errors 101/150 (the owner disabled embedding) show "This video can't play here" with "Open in YouTube".
- Data API data we keep (titles, thumbnails) is refreshed or deleted after 30 days. Video ids may be kept.
- The app and privacy policy say PocketDJ uses YouTube API Services, and link to the YouTube Terms of
  Service, Google's privacy policy and Google's security settings page (to revoke access).

## What a YouTube song can and can't do

| Feature | YouTube row | Why |
|---|---|---|
| Search, browse, add to any collection, reorder, ♥, history | Yes | |
| Play in Now Playing (player visible), skip, previous, shuffle, repeat, auto-advance | Yes, foreground | Player must be visible |
| Lock screen, Control Center, background play, AirPlay audio | No | Foreground only |
| CarPlay, Android Auto | No: the row is hidden, with "YouTube plays on your phone screen" | No visible player in the car |
| Apple TV (tvOS) | No: rows hidden, collections show "N YouTube songs not on Apple TV" | tvOS has no web view |
| Mac, iPad, Vision Pro, Android tablets | Yes | WKWebView / WebView |
| Mix, DJ Mode crossfades, FX Lock, stems, loudness leveling, beat grid | No (controls disabled, with a note) | No access to the audio |
| Rip, burn, offline download, Demux, Producer import | No | Not allowed |
| Jukebox Hero requests | Yes, plays on the host's visible player | |
| Listen Together, Backseat (Remote) | Control only: each device plays its own embedded player, like AIC's watch-along | |
| Recommendations, pockets, In the Pocket game | Yes, once the row is matched to the catalog by artist and title (§Matching) | |
| Siri, Shortcuts, Gemini actions | Yes when the app is in the foreground; otherwise it opens the app first | |

A collection that mixes sources plays every row it can. In a context that can't play YouTube (CarPlay,
background, tvOS, Mix), YouTube rows are skipped without dead air, the same as an unplayable row today.

## Service modes (Settings ▸ Music services)

| Mode | What changes |
|---|---|
| Apple Music only | Today's app. YouTube search and YouTube rows are hidden. |
| YouTube only | No Apple Music sign-in prompt anywhere (onboarding, Browse, For You). Hidden: Apple Music library sync, write-back, playlist import, favorites sync, Apple Music radio/stations. Catalog rows without a rip or a YouTube match show "Find on YouTube". CarPlay shows rips only, plus the note. |
| Both | Each row plays from its preferred source, in this order: rip (when allowed), then Apple Music, then YouTube. A per-row "Play from…" menu overrides it. |

Rips and the digital/vinyl sources keep working in every mode, as they do now.

## Architecture

### Shared model

- New `StreamingProviderKind.youtube` (Apple `Services/Streaming/StreamingProvider.swift`; Android
  equivalent). New `PlaybackBackend.youtube` (`viaLabel` "via YouTube").
- A YouTube item in a collection is a normal collection row with `source: "youtube"`, `ytVideoId`,
  `title`, `artist` (from the channel name, with "- Topic" stripped), `thumb`, `durationS`, `refreshedAt`.
  Collections schema stays backwards-compatible: older builds show a YouTube row as unplayable rather
  than dropping it (lenient decode, like other unknown fields). This is the same row model AIC uses
  (`MediaItem`) inside PocketDJ's collection shape.
- **Capabilities**: one function `capabilities(row, context) -> Set<Capability>` (play, background,
  mix, stems, rip, carPlay, offline…) on each platform, driven by the table above. UI and the
  sequencer ask it; nothing checks `source == .youtube` directly. Shared fixture
  `docs/design/fixtures/youtube-capabilities.json` keeps Apple and Android identical.

### Playback

- `YouTubePlayerController` (Apple, from AIC's `PlayerController` + `PlayerPage`) and
  `YouTubePlayer` (Android, from AIC's `PlayerWebView` + `PlayerPage`). They are a
  `TrackPlaybackProvider` the `SetlistPlayer` / `PlaybackController` can hand a row to. The player
  reports state, position and end back over the script message handler; end → the sequencer advances.
- Now Playing shows the video in place of the record or artwork while a YouTube row plays (16:9, full
  width). Our transport sits below it, never over it.
- Leaving the foreground pauses the player and the now-playing card says "Paused: YouTube plays while
  PocketDJ is open". Coming back does not auto-resume (a tap resumes).
- One audio owner: starting a YouTube row stops the Apple Music, rip and Mix engines, and the reverse.

### Search (server)

- New Lambda `pocketdj-youtube-search` (green, `scripts/lambda/youtube-search/`) behind API Gateway.
  New endpoint key `youtubeSearchBase` in `config/endpoints.green.json` (remote endpoint config, so it
  can move without an app release).
- `GET /search?q=` → `search.list` (part=snippet, type=video, videoEmbeddable=true, videoCategoryId=10
  "Music" first, then without the category if there are few results) + one `videos.list` call for
  durations (1 unit). Results are cached in a private S3 bucket (`pocketdj-youtube-cache-<acct>`) by
  normalised query for 30 days (lifecycle-expired at 31), shared by all users. The key lives only in
  the Lambda's environment, so it can't be pulled out of an app.
- Budgets: `DEVICE_DAILY_SEARCHES` uncached searches per device per day (default 40, keyed on the
  `X-PocketDJ-Device` install id) and `DAILY_UNIT_BUDGET` in total (default 9,000 of Google's 10,000), so
  the function falls back before Google refuses. Cache hits are free.
- **Shipped (phase 1, 2026-11-28):** `scripts/lambda/youtube-search/` (index.mjs, deploy.sh, 12 node
  tests), deployed to green at `youtubeSearchBase`. With no key it answers `503 {fallback:"web"}`.
- Quota spent (403) or server down → the app shows "Search on YouTube" (in-app web view of
  `m.youtube.com/results`) with a native "Add this video" button, exactly as AIC's no-key path does.
- Pasting or sharing a YouTube link always works (oEmbed, no quota).

### Matching catalog songs to YouTube

- "Find on YouTube" on a catalog row (artist + title) goes through the same server (`GET /match`), which
  keeps a shared `songId → videoId` table (S3 `match/`, misses remembered too) (video ids may be kept indefinitely). The first person to match a
  song pays 100 units; everyone after pays nothing.
- Picks prefer the official "Artist - Topic" upload, then the artist's channel, then the duration
  closest to the catalog length.
- A YouTube row added from search is matched back to the catalog by normalised artist + title, so it
  joins recs, pockets and history like any other song.

### Google sign-in and two-way playlist sync

- Apple: Google Sign-In for iOS (ASWebAuthenticationSession on macOS / visionOS). Android: Credential
  Manager + AuthorizationClient. Scope `https://www.googleapis.com/auth/youtube` (a **sensitive** scope:
  Google OAuth verification is needed before the public can sign in; until then, test users only).
- **Import**: `playlists.list(mine=true)` + `playlistItems.list` (1 unit per page) → a PocketDJ
  playlist per YouTube playlist, marked as linked.
- **Write-back**: a linked playlist's adds, removes and reorders are sent with `playlistItems.insert /
  delete / update` (**50 units each**). Edits are batched and debounced on the device, and sent with the
  person's token directly to YouTube. This uses our project's quota, so the quota request (below) has
  to cover it. A playlist made in PocketDJ can be "Save to YouTube" (`playlists.insert`, 50 units).
- Conflicts: like Apple Music sync, YouTube wins for rows edited on both sides since the last sync,
  and an empty fetch never counts as deletion (the AM-sync rule).
- Tokens are stored in the Keychain / Android Keystore, never uploaded or synced between devices.

### Quota plan

The default is 10,000 units a day. Search is 100 units, a playlist write is 50, and a read is 1.
Without an extension, a few dozen users would use it up. Before a public release:

1. File the **YouTube API Services audit and quota extension** form (the app must pass the compliance
   audit: the player rules above, the privacy-policy text, the data-refresh rule).
2. Until it's granted: shared search cache, per-device limits, a write-back queue that waits for the
   next day when the quota runs out, and the web search fallback.

## Store, privacy and policy

- `docs/legal/PRIVACY.md`: YouTube API Services; what we receive (search queries to our server, the
  video ids and playlist data you sync); Google sign-in tokens stay on the device; links to the YouTube
  ToS, Google privacy policy and https://security.google.com/settings/security/permissions. Data
  safety (Play) and the App Store privacy label: "Search history" (queries sent to our server, not
  linked to identity) and, with sign-in, the person's YouTube playlist data.
- Age rating: the in-app YouTube web search page is unfiltered YouTube, which changes the App Store age
  rating answers (AIC "Needs from Levi 12").
- App Review: YouTube rows are a user-chosen source played through YouTube's own player.

## Phases (each: branch → tests → merge → TestFlight / Play internal → Levi verifies)

1. **Backend**: `youtube-search` Lambda + DynamoDB cache + endpoint key; node tests; deploy to green.
2. **Model and capabilities**: row source, lenient decode, the capability function and shared fixture,
   Music services setting, mode gating of Apple Music-only UI. Apple + Android.
3. **Play and search, Apple**: player controller, Now Playing video area, foreground-only rule,
   sequencer hand-off and skip rules, search UI and "Add to…", link paste, web fallback.
4. **Play and search, Android**: same as 3.
5. **Matching**: "Find on YouTube", the shared match table, catalog back-match.
   Built 2026-11-29: any catalog row nothing else can play (no Apple Music, no rip) plays its YouTube match, as the
   LAST provider (iOS `PlaybackCoordinator.providers`) / rung (Android `Rung.YOUTUBE_MATCH`, after rip-on-demand).
   `YouTubeMatcher` (both platforms) tries the row's `youtubeUrl`, then a per-device answer file
   (`youtube-matches.json`, ids only; misses retried after 7 days, a busy server never cached), then `/match`.
   Account deletion removes the file.
6. **Google sign-in + playlist import/write-back**, both platforms.
   Built 2026-11-29 (sign-in, import, write-back). OAuth consent screen "PocketDJ" in project
   academic-ratio-516205-m1, Testing mode (test users only; refresh tokens last 7 days until verification).
   Clients: Apple `452398796003-euvr4s1r5u4hrie12vm0hco365gbb5du` (PKCE via ASWebAuthenticationSession, refresh
   token in the Keychain); Android `452398796003-t56aojrpiu01k5lsbiuaojh3v2j55lvt` (package + Play app-signing SHA-1
   8B:59:…:61:83; Play services AuthorizationClient, no stored token). `YouTubeLibrary.importAll`: LM (else LL)
   as "Liked Music (YouTube)", then every owned playlist; `youtube-playlist-links.json` maps each to its PocketDJ
   playlist so re-imports append in place.
   Write-back (same "Sync my playlists and Liked Music" button, add-only): `youtube-playlist-synced.json` keeps
   each linked playlist's video ids after the last sync; YouTube songs in the PocketDJ playlist that are neither
   on YouTube now nor in that snapshot go up (`playlistItems.insert`, or `videos.rate like` for Liked Music), so
   a song removed on YouTube stays removed. Capped at 40 writes (2,000 units) per sync; a 403 (quota) stops the
   run and the rest go next time. Removes and reorders are not sent (deferred; deleting on someone's YouTube
   account from a stale device is the riskier direction). Non-YouTube songs aren't pushed.
7. **Release**: privacy policy, store labels, OAuth verification, quota extension request, release
   notes, App Store 1.0.6 / Play 1.2.0.
   Done 2026-11-29: privacy policy §6.1 (YouTube API Services disclosures) live at legal.pocket-dj.com/privacy/;
   OAuth Branding has home page, privacy and terms links and authorized domain pocket-dj.com; Data Access lists
   the sensitive `youtube` scope. Left: demo video of sign-in → consent → import → sync on a device, then
   "Publish app" + submit verification; quota extension form (needs the same video and the compliance answers
   below); Search Console ownership of pocket-dj.com if Google asks.
   Scope justification (for the verification form): "PocketDJ reads the signed-in person's own playlists and
   Liked Music (playlists.list mine=true, playlistItems.list) to show them as playlists in the app, and adds
   songs the person adds to those playlists in PocketDJ back to the same YouTube playlists (playlistItems.insert)
   or likes them (videos.rate). youtube.readonly cannot write, and no narrower scope allows playlistItems.insert
   and videos.rate. PocketDJ never deletes, uploads, comments or subscribes."

## YouTube Music subscribers (Levi, 2026-11-29: "YouTube Music subscription users are a target")

YouTube Music has no public playback or library API. Everything below uses the YouTube Data API (a YouTube
Music library is YouTube data: its playlists are YouTube playlists, and its likes are the "LM" liked-music list)
or YouTube's own apps.

1. **Their library comes in.** With Google sign-in (phase 6): import every playlist (`playlists.list mine=true`,
   which includes playlists made in the YouTube Music app) and Liked Music (`playlistItems.list playlistId=LM`;
   fall back to `LL` liked videos). Imports are linked playlists, so later changes sync both ways.
2. **Their PocketDJ playlists show up in YouTube Music.** "Save to YouTube" and write-back create normal YouTube
   playlists, which YouTube Music lists under Library.
3. **Prefer YouTube Music tracks.** Search ranks "Artist - Topic" uploads (the audio tracks YouTube Music plays)
   above music videos, lyric videos and re-uploads, and "Find on YouTube" matches to the Topic track first (done
   in the server's `matchScore`). A "Songs / Videos" toggle in search filters to Topic tracks only.
4. **Premium in the player.** The embedded player honours the viewer's YouTube session: a subscriber signed in to
   YouTube in the player's web view gets Premium playback (no ads). Settings > YouTube > "Sign in to YouTube"
   opens youtube.com sign-in in the same web view data store the player uses. (Google blocks OAuth in embedded
   web views, but a plain youtube.com session is allowed; if Google refuses it, we show the ads-included player.)
5. **Background and car listening hand off to YouTube Music.** Our player can't play in the background or in the
   car (YouTube's terms). For a subscriber, the YouTube Music app can. "Open in YouTube Music" (song, playlist or
   "continue in YouTube Music" from Now Playing) opens `music.youtube.com/watch?v=<id>&list=<playlist>`, which
   the YouTube Music app takes over on iPhone and Android. With a linked playlist, the whole collection continues
   there. Offered automatically when the app goes to the background during a YouTube row: "Keep listening in
   YouTube Music".
6. **Settings > Music services** gets a "YouTube Music subscriber" switch (default off) that turns on 3's Songs
   filter by default, 5's hand-off prompt, and shows 4's sign-in.

Phase 6 (sign-in + sync) builds 1 and 2; a new phase 6b builds 3-6, before the public release.

## Open (defaults in use until Levi says otherwise)

- Preferred-source order when both are on: rip, then Apple Music, then YouTube.
- YouTube-only CarPlay: rips only, plus the note (no attempt at a car-screen video).
- The Google Cloud project and key: a new PocketDJ project under Levi's account (not AIC's key).
