# Remote diag requests, incidents, and tail-safe logs

Added 2026-12-15 on `feat/remote-diag-requests`. Levi asked for a TestFlight build that lets the
agent "request any data you need from my app install in the future to gather debug info". The
night before, a diag log had ended mid-incident because the app was suspended before its
fire-and-forget flush landed.

This builds on the push-only diag channel (`apple/PocketDJ/Support/DiagLog.swift`; per-launch logs in
`s3://pocketdj-logs-623170744161/diag/<platform>-<device8>/`) and adds five things:

1. **A pull channel.** The app polls for signed requests and answers each one once.
2. **Silent-push wake.** The CLI can wake a suspended app to answer a request at once.
3. **Post-incident bundles.** When the app sees trouble it uploads a state snapshot and recent
   history without being asked.
4. **No lost tail.** Flushes run inside background-task windows, and each launch records whether the
   previous run ended cleanly.
5. **Dead air as a first-class field.** Every `state` response and incident carries the session's
   total dead-air seconds and its longest gap. A `deadair` request type and a CLI summary are added.

## Gate

The channel is live only when all three of these hold. `DiagRemoteDebug.live` checks them:

- **The build is TestFlight or DEBUG.** `DiagLog.channelEnabled` reads the sandbox receipt, and is
  false in test hosts and fixture runs. App Store builds never poll, register for push, or upload.
- **A diag key is present** in the Keychain. It is delivered by credsync or the `.pdjdiagkey` import.
- **The owner's Settings ▸ Debug ▸ Remote telemetry toggle is on.**

## Storage layout (same bucket, no new infrastructure)

| Object | Writer | Reader |
|---|---|---|
| `diag-req/<device>/inbox.json` | the owner's CLI (admin `llc` creds) | the app (diag-writer key, GetObject) |
| `diag/<device>/resp-<id>-<stamp>.json` | the app | the CLI |
| `diag/<device>/incident-<stamp>-<type>.json` | the app | the CLI |
| `diag/<device>/apns-token.json` | the app (every launch/foreground) | the CLI (`push`) |

Infrastructure changes, applied 2026-12-15 with profile `llc`:

- An IAM inline policy `diag-req-read` on `pocketdj-diag-writer` allows `s3:GetObject` on
  `arn:aws:s3:::pocketdj-logs-623170744161/diag-req/*`. The existing `diag-put-only` policy (PutObject on
  `diag/*`) is unchanged. The app key can therefore read requests but can never write one. This was
  verified: a PutObject to `diag-req/` with the writer key returns AccessDenied.
- A bucket lifecycle rule `expire-diag-req` expires `diag-req/` after 14 days, the same as `diag/`.

The diag-writer key has no `s3:ListBucket`, so S3 answers a missing inbox with **403**, not 404. The
app treats 403 and 404 alike as "no inbox". It logs fetch-status *transitions* (`[diagreq] inbox …`),
so a 60 s poll never spams the log.

To reproduce the IAM change:

```bash
aws iam put-user-policy --profile llc --user-name pocketdj-diag-writer --policy-name diag-req-read \
  --policy-document '{"Version":"2012-10-17","Statement":[{"Sid":"ReadRemoteDebugRequests","Effect":"Allow","Action":"s3:GetObject","Resource":"arn:aws:s3:::pocketdj-logs-623170744161/diag-req/*"}]}'
```

## Authentication (two locks)

1. **IAM.** Only an admin credential can write `diag-req/`.
2. **MAC.** Each inbox entry is `{"payload": "<request JSON as an exact string>", "sig": "<hex>"}`, where
   `sig = HMAC-SHA256(HMAC-SHA256(diagSecret, "pocketdj-diag-req-v1"), payload)`. `diagSecret` is the
   diag-writer secret, which the app already holds and the CLI reads from Secrets Manager. The app
   checks the signature **before parsing anything**, using a constant-time comparison.

After the signature check, the app validates the request:

- `device` must equal this install's folder.
- `expiresAt` must be in the future.
- `issuedAt` may be at most 10 minutes in the future.
- The lifetime may be at most 7 days.
- `id` must match `[A-Za-z0-9_-]{1,48}`.

A request that fails any check is logged once (`[diagreq] rejected reason=…`) and causes **no upload**.
An unknown `type` passes validation and is answered once with `ok:false`.

A silent push carries the signed request in `pdjReq`. An unsigned or invalid push only triggers an
inbox poll; it never triggers a direct upload.

The cross-language vector is pinned in `tests/unit/pdj-diag-core.test.mjs` and
`DiagRemoteRequestsTests.testSignatureMatchesTheNodeCLIVector`.

**Key gotcha (2026-12-15).** `~/.config/pocketdj/diag-writer-key.txt` holds the **retired blue** key
(InvalidAccessKeyId in green). The CLI therefore reads `pocketdj/green/pocketdj-diag-writer` from
Secrets Manager. That is the same key `scripts/green/export-diag-key.sh` ships to devices. Set
`PDJ_DIAG_KEY_FILE` only to force a file.

## Answered once

`DiagRequestProcessor`:

- polls `inbox.json` with `If-None-Match`, and coalesces concurrent polls;
- answers every valid entry whose id is not in the persisted `DiagDoneLedger` (UserDefaults, 30-day
  retention, which is longer than the 7-day maximum lifetime, so a pruned id can only belong to an
  expired request);
- PUTs `resp-<id>-<stamp>.json`, then marks the id done.

A failed response PUT is retried on later polls. After 3 attempts the id is settled, so a heavy
snapshot cannot loop. The CLI prunes answered and expired entries from the inbox whenever it writes
the inbox and after `--wait` sees a response.

### When the app polls

- At launch (on `attach`).
- On every foreground.
- When Remote telemetry is switched on.
- Every 60 s while the app is active **or** playing. A backgrounded app that is playing audio keeps
  running, so the loop keeps polling.
- After an `[error]` line or a classified incident (at most once per 15 s).
- When a silent push arrives.

## Request types

Every response passes through `DiagRedactor` with an **allowlist** (`DiagAllowlist`). Any field whose
dotted path is not listed is dropped and counted under `_redacted` with key shapes only. Allowlisted
strings are also scrubbed for JWT, AWS-key, `token=`, long-blob and email shapes, and truncated to
300 characters.

| Type | Args | Returns |
|---|---|---|
| `flush` | (none) | Uploads buffered log lines now. Returns `flushedLines`, `logKey`, `uploadStatus`. |
| `state` | (none) | A snapshot (field list below). |
| `settings` | (none) | Stored `pdj.settings.v1`, allowlisted keys only, plus `derived` (`sourceCount`, `enabledSourceCount`, `ripAuthConfigured`, `searchAuthConfigured`). |
| `history` | `n` (1–500, default 50) | The last N play events (`songId`, `playedAt`, `source`, `skipped`, `fraction`, `carPlay`, `title`, `artist`) and the last N playback-lane log lines. |
| `storage` | (none) | Burned and buffered inventory: `songId`, `bytes`, `state`, `source`, `durationMs`, `downloadedAt`; temporary holds; totals; free bytes. |
| `verbose` | `lane` (default `*`), `minutes` (1–180, default 15) | Raises the lane for the given number of minutes. `DiagLog.telemetry(lane, …)` passes even with telemetry off, `DiagLog.verbose(lane, …)` lines are emitted, and the flush debounce drops to 3 s. |
| `deadair` | `days` (1–60, default 7) | `session` (this process) and DeadAirMeter `days`, plus recent `[deadair]` lines. |

A `state` snapshot contains:

- the app block: build, phase, uptime, telemetry flag, verbose lanes, diag status, log key, and the
  previous run;
- setlist state: running, current song (id, title, artist), index, queue count, the next 15 ids, the
  last 5 ids, held / paused by cascade / start pending / Mix engaged, stall hops, DJ mode, and Stem
  Lock;
- the backend;
- PlayerEngine: playing, duration, position, time control, paused by listener, intent, interruption,
  system pause, item loaded;
- the Apple Music provider;
- NowPlayingDSP: engaged, playing, loaded song, stems available / on air / loading, buffering,
  streaming, rate, pitch, muted stems;
- the AVAudioSession: category, mode, output **port types only** (port names carry personal names),
  other audio, sample rate, volume;
- MusicKit authorization and `ApplicationMusicPlayer` state (not on macOS);
- network reachability: NWPathMonitor status, interfaces, expensive, constrained;
- a summary of the durable playback session snapshot;
- `deadAir`.

Never sent: tokens of any kind (Music user token, rip token, jukebox token, search keys), the diag
key, bookmarks (they embed paths and user names), server URLs (hosts can carry credentials), source
URLs, `pocketDJName`, emails, and audio route port names.

## Post-incident bundles

`DiagIncidentClassifier` watches the existing diag lines, so detection needed **no edits in playback
code**. The patterns it matches:

| Incident | Trigger lines |
|---|---|
| `deadair` | `[supervisor] … silent=Ns` with N ≥ 10 (silence while the listener wants sound), or `[deadair] gap=N s` with N ≥ 10 |
| `deadair-abandoned` | `[deadair] abandoned …` |
| `stall-cascade` | `[playback] … → hop to … abandoned=N` with N ≥ 2, or `[playback] cascade-stop …` |
| `musickit-error` | `[np] AM tryPlay FAILED …` (NPLog mirror; the title is not carried) or `[playback] am never-started …` |
| `stemlock-no-stems` | `[stemlock] carry … UNAVAILABLE (no stems)` |
| `suspected-kill` | the first launch after a run whose marker says it ended foregrounded, or backgrounded while playing |

Explicit hook for code that sees trouble the log patterns can't (for example, the playback watchdog
on `fix/bg-am-handoff-cascade`):

```swift
IncidentReporter.report(type: .deadAir, context: ["songId": id, "seconds": "14"])
IncidentReporter.report(type: IncidentType(rawValue: "bg-handoff-stall"), context: ["detail": "…"])
```

The context keys that survive the allowlist are `reason`, `songId`, `backend`, `detail`, `hops`,
`seconds`, `source`, `lane`, `status`, `error`, `stage`, and `previousRun`. Any other key is dropped.

Rate limits (`DiagIncidentRateLimiter`): at most one bundle per 5 minutes overall, and at most one per
incident type per 30 minutes.

Each bundle, at `diag/<device>/incident-<stamp>-<type>.json`, contains:

- the header: type, time, device, build, and the trigger line;
- the context;
- the full redacted `state`;
- the last 25 history events;
- `deadAir`;
- the last 120 log lines.

The upload and a log flush run inside a background-task window.

## Tail safety and the run marker

- `DiagLog.flushOnBackground()` now runs `flushInBackgroundWindow`, so `beginBackgroundTask` is held
  until the PUTs land. The expiration handler releases it, so the app is never killed for overrunning.
- The playing state is observed through `withObservationTracking` on PlayerEngine, the Apple Music
  provider, and NowPlayingDSP `isPlaying`. When playback stops, a background window is held for 3 s
  to confirm the stop, because track boundaries flap. If it is still stopped, the app marks the run
  marker `playing=false`, logs `[diag] playback stopped`, and flushes before the suspension that
  follows.
- `[error]` lines already flushed immediately. Incidents now flush too.
- **The run marker** (`DiagRunMarkerStore`, UserDefaults `pdj.diag.runMarker.v1`) records the log key,
  build, phase (active, background, or terminated), whether playback is on, and the last event line
  and its time. Event writes are throttled to 1 per second; phase and playing changes are written
  immediately.
- At the next launch, DiagLog reads the marker *before* starting the new one and writes it as the
  second line of the new log:
  `[lastrun] SUSPECTED-KILL(ended in background while playing) prev=diag/… build=… phase=background playing=1 … last=[np] …`.
- A clean end is either a user quit (iOS `applicationWillTerminate` or macOS ⌘Q, giving
  `clean(user-quit)`) or a background with playback stopped (`clean(background-idle)`). Anything else
  is a suspected kill, and triggers a `suspected-kill` incident once the channel is live.

## Silent push

- `UIBackgroundModes` gains `remote-notification` (project.yml, regenerated into Info.plist).
- The app calls `registerForRemoteNotifications()` only when the channel is live. No user prompt is
  needed for content-available pushes.
- The token is fanned out by `PushRegistrationService.handleToken` and uploaded to
  `diag/<device>/apns-token.json` as `{token, env, topic, device, build, updatedAt}`. `env` is
  `sandbox` for DEBUG builds and `production` for TestFlight. The token is uploaded every launch,
  because `diag/` expires after 14 days.
- On iOS, `AppDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` runs
  `DiagRemoteDebug.handlePush`. That answers the signed `pdjReq`, polls the inbox, flushes, and calls
  the completion handler within 25 s. macOS has the equivalent handler. visionOS and tvOS rely on
  polling.
- The CLI sends `apns-push-type: background` with `apns-priority: 5` (APNs rejects 10 for
  background pushes), using the existing token-auth key `AuthKey_6XU68NMCHJ.p8` (team `EC27UF79GL`,
  the jukebox broker's key; registered for Sandbox and Production). The key was verified on
  2026-12-15: APNs answered BadDeviceToken to a dummy token, not InvalidProviderToken.
  `scripts/apns.mjs` gained a `priority` option.
- iOS throttles background pushes, so treat them as best effort. The inbox poll is the reliable path.

## CLI: `scripts/pdj-diag.mjs`

The CLI uses AWS profile `llc`. The device argument can be the full folder (`ios-3712BFDE`), its
suffix (`3712BFDE`), or a unique prefix (`tvos`).

```bash
node scripts/pdj-diag.mjs list                                   # devices, last log, push token?, recent resp/incident objects
node scripts/pdj-diag.mjs request 3712BFDE state --wait          # queue + poll for the response (default timeout 300 s)
node scripts/pdj-diag.mjs request 3712BFDE history --n 100 --wait
node scripts/pdj-diag.mjs request 3712BFDE verbose --lane mix --minutes 30
node scripts/pdj-diag.mjs request 3712BFDE deadair --days 14 --wait
node scripts/pdj-diag.mjs push 3712BFDE flush                    # queue + silent push + wait
node scripts/pdj-diag.mjs incidents 3712BFDE                     # list
node scripts/pdj-diag.mjs incidents 3712BFDE --latest            # print the newest bundle
node scripts/pdj-diag.mjs incidents --key diag/ios-3712BFDE/incident-….json
node scripts/pdj-diag.mjs deadair 3712BFDE --days 7 [--json]     # per-day sums from uploaded [deadair]/[supervisor] lines
node scripts/pdj-diag.mjs inbox 3712BFDE                         # pending vs answered
node scripts/pdj-diag.mjs get diag/ios-3712BFDE/resp-….json
```

Common options:

- `--ttl <hours>` sets the request lifetime (default 24, maximum 168).
- `--timeout <s>` sets how long `--wait` waits.
- `push` waits by default; `--no-wait` turns that off.

Exit codes:

- 2: no response within the timeout. The request stays queued until it expires.
- 3: push not possible (no APNs key, or no token yet). The request is still queued.

The `deadair` columns are:

- per UTC day: transitions, summed gap seconds, longest gap, the count of gaps of at least 3 s and at
  least 10 s, and abandons;
- `supervisorDeadS`: the per-log maximum of `dead-air total=`, summed;
- `meter`: the DeadAirMeter's own day summary line (that line is keyed by local day).

## Files

- `apple/PocketDJ/Support/DiagRequests.swift`: `DiagValue`, the request and inbox models,
  `DiagRequestAuth` (MAC and validation), `DiagDoneLedger`, `DiagRequestProcessor`.
- `apple/PocketDJ/Support/DiagRedactor.swift`: the allowlist redactor and `DiagAllowlist`.
- `apple/PocketDJ/Support/DiagIncidents.swift`: `IncidentType`, `IncidentReporter`, the classifier, the
  rate limiter, the run marker, and the dead-air tally.
- `apple/PocketDJ/Support/DiagRemoteDebug.swift`: the coordinator (polling, scene phase, playing
  observation, incidents, push), `DiagSources`, and `DiagBackgroundWindow`.
- `apple/PocketDJ/Support/DiagSnapshots.swift`: the read-only collectors (`DiagSources.live`) and
  `DiagNetwork`.
- `apple/PocketDJ/Support/DiagS3.swift`: SigV4 GET and PUT (`DiagS3Client`, the `DiagObjectStore`
  protocol).
- `apple/PocketDJ/Support/DiagLog.swift`:
  - the line tap and the 600-line recent ring;
  - verbose lanes;
  - the run marker and the `[lastrun]` line;
  - background-window flushes, `flushAndWait`, and `putObject`.
- Wiring: `PocketDJApp.swift` (`install`, `attach`, scene phase), `AppDelegate.swift` (push and
  terminate), `PushRegistrationService.swift` (token fan-out), `project.yml` (`remote-notification`).
- CLI: `scripts/pdj-diag.mjs`, `scripts/lib/pdj-diag-core.mjs`, and `scripts/apns.mjs` (the priority
  option).
- Tests: `apple/Tests/Unit/DiagRemoteRequestsTests.swift` and `tests/unit/pdj-diag-core.test.mjs`.
