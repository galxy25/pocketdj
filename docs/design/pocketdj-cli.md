# `pocketdj` — the PocketDJ command-line tool

A macOS command, shipped **inside the Mac app** and installed from **Settings ▸ Command-line tool**, so
automation (Claude sessions, scripts, Shortcuts) can drive PocketDJ tasks without operating the app's UI.

```
pocketdj library add --song 1440857781 --album 1440857780
pocketdj library has --from-file ids.txt --json
pocketdj search "daft punk one more time" --limit 5
pocketdj status
```

Source: `apple/PocketDJCLI/` (tool + shared Core), `apple/PocketDJ/Services/CLI/` (the app-side agent),
`apple/PocketDJ/Views/CommandLineToolSettingsView.swift` (install UI). Tests: `apple/Tests/Unit/CLI*Tests.swift`,
`AppleMusicLibraryBatchAddTests.swift`.

## 1. Goals and non-goals

**Goals**
- Run Apple Music tasks (add to library, membership, catalog search, status) from a shell, headlessly.
- Installable without `sudo`, updating with the app (no second thing to ship).
- Safe by construction: only the user's own `pocketdj` can drive the app; no tokens ever leave the app.
- Extensible: later commands (rip, export, collections, playback) slot in with a type and a handler.
- Machine-readable (`--json`), stable exit codes, batch input (`--from-file`, stdin).

**Non-goals (v1)**
- No network listener of any kind (no localhost HTTP port).
- No remote use (the CLI controls the app on the same Mac, same user).
- No streaming/event commands yet (`kind:"event"` frames are reserved in the wire format).
- Not a replacement for the rip server's own API (`scripts/` + `rip-server.mjs`); `status` only pings its `/health`.

## 2. Mechanism decision: thin sandboxed client + app-hosted agent over a Unix socket

Apple Music operations need MusicKit authorization **and** the automatic developer token, both of which belong
to the **app's bundle identity** (`com.levi.pocketdj`, team `EC27UF79GL`). So the CLI cannot do Apple Music work
itself; it asks the app to.

| Option | Verdict | Why |
|---|---|---|
| **(a) Thin client → app-hosted agent over a Unix socket** | **chosen** | The app process already holds the MusicKit grant; `MusicDataRequestSender` attaches the developer + user tokens *in-process*. The CLI never sees a token. Works under the Mac App Store/TestFlight sandbox. |
| CLI calls MusicKit itself | rejected | The grant is attributed (TCC) to the app bundle. A tool spawned from a terminal is attributed to the *terminal*, which has no MusicKit entitlement. It would never be authorized. |
| (b) CLI reads a shared Music User Token + calls the Web API with a developer token | rejected | Puts a long-lived Music User Token at rest where any user-approved process can read it. Shared keychain groups need a provisioning profile, which a bare tool can't embed. `MusicUserTokenService` already documents cached tokens being rejected with 403. |
| XPC mach service | deferred | A sandboxed app can only vend a mach service through an `SMAppService` launch agent: a user-visible background item and more review surface. The socket gives the same properties (peer identity, no extra process) with less. |

**Channel.** `AF_UNIX` stream socket at
`~/Library/Group Containers/EC27UF79GL.com.levi.pocketdj.cli/agent.sock` (directory `0700`, socket `0600`).
This is a **new macOS-style (team-prefixed) app group**, added to the app's macOS entitlements and the tool's.
Team-prefixed groups need **no provisioning profile**, which is why the existing iOS-style
`group.com.levi.pocketdj` (widgets) is not reused. The path must be ≤ 103 bytes (`sockaddr_un`); both ends fail
with a clear error otherwise.

### Process and identity

```
 terminal / Claude session (user's uid)
        │ exec
        ▼
 ┌──────────────────────────┐        ┌──────────────────────────────────────────────┐
 │ pocketdj  (com.levi.      │ unix   │ PocketDJ.app  (com.levi.pocketdj, team EC27…) │
 │ pocketdj.cli, sandboxed,  │ socket │  CLIAgentServer ── verify peer ──► allow/drop │
 │ app-group entitlement)    │◄──────►│  CLIAgentRouter ─► CLIAppleMusicService       │
 │ Contents/Helpers/pocketdj │ frames │        └─ MusicDataRequestSender (MusicKit,   │
 └──────────────────────────┘        │            attaches dev + user tokens)         │
        no network, no tokens         └──────────────────────────────────────────────┘
                                         modes:  app (full UI)  |  headless (no windows)
```

## 3. Security model

Verification happens **per connection, before a single byte is read** (`CLIPeerVerifier.swift`):

1. `getpeereid` uid == the app's uid.
2. `getsockopt(SOL_LOCAL, LOCAL_PEERTOKEN)` gives the peer's **audit token** → `SecCodeCopyGuestWithAttributes`
   (`kSecGuestAttributeAudit`). The audit token (not a pid) is safe against **pid reuse**, but it is **not**
   race-free against an exec — see "What the peer check does not guarantee" below.
3. `SecCodeCheckValidity` against **the app's own designated requirement with the identifier swapped to
   `com.levi.pocketdj.cli`** (`CLIPeerRequirement.derive`). Development, TestFlight and App Store re-signs all
   keep working with no certificates hard-coded.
4. The peer's `kSecCodeInfoTeamIdentifier` equals the app's.
5. **Release builds fail closed.** DEBUG only: when the app itself has *no* team id (ad-hoc test signing),
   accept just a peer whose real path is `<own bundle>/Contents/Helpers/pocketdj`.

A rejected connection gets **one fixed `caller_rejected` frame** (no reason; the reason goes to the agent's log) and a
hang-up. The frame lets the real tool tell "refused" (exit 5) from "the agent went away" (retried, exit 3). A verified
peer that sends a bad frame gets one `bad_request` and a hang-up. Frames over 4 MiB are rejected before allocation.
A rejected connection is **not activity**: it never resets the headless idle timer, so an unverified peer cannot keep
the agent alive.

**What the peer check does not guarantee.** `LOCAL_PEERTOKEN` returns the audit token of whichever process *currently*
holds the connecting pid, not the one that connected. A same-user process can connect, `fork` (the child inherits the
fd), then `exec` the real `pocketdj` in the parent; if the agent verifies after the exec it allows the connection while
the child writes the frame (reproduced with a scratch C program: pidversion N before the exec, N+1 after, guest lookup
succeeding only after). So the check is **defence in depth, not an authentication boundary**. What we do about it:
(1) the agent re-reads the peer token after the frame and denies when it changed — this narrows the window (exec
between accept and frame) but cannot close it (exec before accept still passes); (2) **the agent re-validates every
argument itself** (storefront `^[a-z]{2}$`, id cap 2000 across both kinds, id shape, search-term length) and never relies
on the tool having done so; (3) every command added later must do the same. A strong per-message identity would need
XPC, where the audit token is bound to each message — out of scope for v1.

**The tool checks the agent too — by path, not by signature.** Before it sends a byte the tool reads the listener's
uid (`getpeereid`) and executable path (`LOCAL_PEERPID` + `proc_pidpath`, canonicalised with `realpath`) and refuses
(exit **5**, code `agent_untrusted`) unless the listener runs as the same user **and** is this tool's own enclosing
`<app>/Contents/MacOS/PocketDJ`, or any `…/Contents/MacOS/PocketDJ` that is *not owned by the user* (a root-owned
install; a same-user process cannot plant a binary there). This stops the realistic accident — some other program
holding `agent.sock` while PocketDJ is not running — and raises the bar for an impostor. It is **not** the
code-signature check the review asked for, because that check is impossible from the sandbox: on a signed, sandboxed
spike `SecCodeCopyGuestWithAttributes` (by audit token *and* by pid) is refused with OSStatus 100001 inside the tool
(`LOCAL_PEERTOKEN`, `LOCAL_PEERPID` and `proc_pidpath` all work), so a signature check there rejects the genuine app
and every command exits 5. A determined same-user process can still bind the socket, fork, and exec the genuine
binary, so **a reply is only as trustworthy as the group container's protection** (0700, owned by the user). A strong
guarantee would need XPC with an audit-token-bound mach service, not a Unix socket.

**Enablement.** The listener and the headless path are **off** until Settings turns on *Allow command-line
control* (Install does this). The app writes `<group>/enabled.json`; the CLI reads it first and exits **5** with a
hint when it is off — it never even tries to launch the app.

**No tokens cross the channel.** MusicKit attaches the developer + user tokens inside the app. Diagnostics (`os`
log category `cli-agent`) record command names, ids and HTTP statuses only. `status` reports the rip server URL and
health but never its token. Tests assert the token never appears in a response.

**Socket ownership.** `agent.lock` is held with `flock` for the server's lifetime; a leftover socket file is
unlinked **only while holding the lock**, so a live peer instance is never clobbered.

## 4. Bundle layout, signing, XcodeGen

```
PocketDJ.app/Contents/
  MacOS/PocketDJ
  Helpers/pocketdj        ← embedded tool (NOT Contents/MacOS: `pocketdj` vs `PocketDJ` collide on
                             case-insensitive APFS)
```

- `apple/project.yml`: target `pocketdj-cli` (`type: tool`, `platform: macOS`, `PRODUCT_NAME: pocketdj`,
  `PRODUCT_BUNDLE_IDENTIFIER: com.levi.pocketdj.cli`, hardened runtime, `CREATE_INFOPLIST_SECTION_IN_BINARY` so
  `Bundle.main` has the version, `OTHER_CODE_SIGN_FLAGS = -i $(PRODUCT_BUNDLE_IDENTIFIER)` so even ad-hoc signing
  carries the right identifier). `PocketDJ` depends on it with
  `{embed: true, codeSign: true, copy: {destination: wrapper, subpath: Contents/Helpers}, destinationFilters: [macOS]}`.
- The app also compiles `apple/PocketDJCLI/Core` (pure Foundation) so the agent speaks the same protocol and the
  unit tests run on iOS too.
- `PocketDJCLI/pocketdj.entitlements`: `com.apple.security.app-sandbox` and
  `com.apple.security.application-groups = [$(TeamIdentifierPrefix)com.levi.pocketdj.cli]`. **Nothing else**: no
  network, no files, no restricted keys → no provisioning profile. Every Mac App Store executable must be
  sandboxed (ITMS-90296). Export re-signs nested code and keeps its entitlements.
- `PocketDJ-macOS.entitlements` gains the same group.
- `scripts/test-macos.sh`'s `codesign --deep` already covers `Contents/Helpers`.
- **Validate after archiving** (do not upload): `codesign --verify --deep --strict PocketDJ.app`,
  `codesign -d --entitlements - PocketDJ.app/Contents/Helpers/pocketdj`, ideally `-exportArchive` with
  `destination: export`.

## 5. Install UX (Settings ▸ Command-line tool, Mac only)

The sandbox blocks silent writes to `~/.local/bin`, so "no sudo" means **a folder the user grants**.

- **Install…** opens an `NSOpenPanel` (directories, hidden files shown, can create folders), pre-pointed at the
  *real* home's `.local/bin` (via `getpwuid`, not the container home), else `/usr/local/bin`. It creates the symlink
  `pocketdj → <Bundle.main>/Contents/Helpers/pocketdj` by temp symlink + atomic `rename`, stores a
  **security-scoped bookmark** (the `BurnStore` pattern) for status/uninstall, and turns CLI access on.
- **Uninstall** removes the link only if it is a symlink whose destination ends in `/Contents/Helpers/pocketdj`.
- **Copy install command** puts `mkdir -p ~/.local/bin && ln -sf '<cli>' ~/.local/bin/pocketdj` on the clipboard.
  This is the route automation can use from an unsandboxed shell.
- **Status row** shows state, link path and version. States (`CLIInstaller.State`): `notInstalled`, `installed`,
  `outOfDate` (points into a different PocketDJ.app), `dangling`, `foreign` (not ours; **never overwritten**).
- The link tracks app updates automatically (it points *into* the bundle). A PATH hint for the login shell is shown
  (`fish_add_path ~/.local/bin`, or the zsh export using `$HOME`).
- **Sandbox limit (U6).** The sandboxed tool cannot open arbitrary paths: `--from-file PATH` may fail with EPERM →
  exit 2 with the hint `--from-file - < PATH` (stdin always works).

## 6. Grammar, JSON, exit codes

```
pocketdj [--json] [--timeout SEC] [--no-launch] <command>
  library add [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF] [--force]
  library has [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF]
  search "<term>" [--limit 1..25 (default 10)] [--storefront SF]
  status | version | help [command]
```

- Ids match `^[0-9]+$`. `--song 1 2 3` and repeated `--song` both work; commas also split.
- File/stdin lines are `ID`, `song:ID` or `album:ID`; `#` starts a comment. `--kind` sets the kind for bare ids.
- Stdin is read for `-`, or when **no ids were given and stdin is not a TTY**.
- `version` never starts the app (`launchesAgent == false`); `status` reports an unreachable agent as data + exit 3.

**Wire format.** 4-byte big-endian length + JSON. One request per connection.
Request `{v:1, id, command:"library.add", args}`; response `{v:1, id, ok, data|error:{code,message,hint}, agent}`.
`kind:"event"` frames are reserved.

**`--json` stdout** (every command): `{ok, command, data, error?, meta:{cli, agent, agentMode, protocol}}`.

| Command | `data` |
|---|---|
| `library.add` | `{storefront, results:[{id, kind, outcome:"added"\|"already_in_library"\|"not_found"\|"error", title?, artist?, httpStatus?, message?}], summary:{added, alreadyInLibrary, notFound, errors}}` |
| `library.has` | `{storefront, results:[{id, kind, found, inLibrary:true\|false\|null, title?, artist?}]}` |
| `search` | `{storefront, term, results:[{id, title, artist, album, durationSeconds}]}` |
| `status` | `{cli:{version,build}, agent:{reachable,mode,version,build}, appleMusic:{enabled,authorization,canPlayCatalog,storefront}, ripServer:{url,reachable,ok}\|null}` |
| `version` | `{cli:{version,build}, protocol, agent\|null}` |

`status` checks the configured rip server's `/health`, else `http://localhost:8787` (reported only if configured or
answering). It never prints the rip token.

**Add flow (agent).** Resolve the storefront (argument, else `/v1/me/storefront`) → catalog + membership lookup in
chunks of 100 (`GET /v1/catalog/{sf}/songs?ids=…&include=library`) → one `POST /v1/me/library?ids[songs]=ID` per id
that still needs adding (sequential; one 429 `Retry-After` honoured, capped at 30 s). A 2xx is `added`; 404 is
`not_found`; anything else is a per-id `error` with the HTTP status. A 401/403 aborts the run (a token problem is never
per-id). The POST is idempotent, so unknown membership still POSTs; `--force` POSTs even when already present.

**Exit codes.**

| Code | Meaning |
|---|---|
| 0 | ok |
| 1 | partial (any `not_found`/`error`; for `has`, anything not a confirmed "in library") |
| 2 | usage |
| 3 | agent unreachable |
| 4 | not authorized / no subscription (also `status` when Apple Music is unauthorized) |
| 5 | CLI access disabled, or the caller was rejected |
| 6 | timeout |
| 7 | protocol mismatch |
| 70 | internal |

## 7. Adding a command

The pieces are deliberately small. Example: a hypothetical `pocketdj playback pause`.

1. **Core command type** — `apple/PocketDJCLI/Core/Commands/PlaybackPauseCommand.swift` (pure Foundation, compiled
   into both the tool and the app):

   ```swift
   enum PlaybackPauseCommand: CLICommand {
       static let path = ["playback", "pause"]
       static let summary = "pause playback"
       static let options = [CLIOptionSpec("fade", .value, "fade-out seconds")]   // optional
       static func request(_ inv: CLIInvocation, stdin: () -> [String]) throws -> CLIRequest? {
           CLIRequest(command: wireCommand, args: ["fade": .string(inv.value("fade") ?? "0")])
       }
       static func render(_ r: CLIResponse) -> String { r.ok ? "paused" : renderError(r) }
       // exitCode(_:) defaults to the error-code mapping; override for partial-success policies.
   }
   ```
   Optional hooks: `positionals`, `launchesAgent` (false = never start the app), `finalize` (merge CLI-side facts),
   `whenUnreachable` (answer even without an agent), `runLocal` (return a nil request for a local-only command).
2. **Register it** — add the type to `CLICommandRegistry.all`. Parsing, `--help`, the command list and
   `help <command>` come for free (the parser reads `options`/`positionals` from the type).
3. **Agent handler** — in `CLIAgentBootstrap.registerHandlers(on:)`:
   `router.register("playback.pause") { await playbackService.pause($0) }`. Handlers are `async`, never throw (return a
   typed `CLIResponse.failure`), and run off the socket thread; hop to `@MainActor` inside your service.
   Put the logic in a platform-neutral service behind a small seam (like `CLIAppleMusicService` over
   `AppleMusicWebSender`) so it is unit-testable on iOS.
4. **Tests** — parsing in `CLIArgumentParserTests`, a registry assertion (`CLICommandRegistryTests` already checks
   path uniqueness and help text for every registered command), render/exit-code goldens in `CLIOutputTests`, and
   the service with a fake seam.

Keep these invariants: no tokens in `data`; ids and statuses only in logs; every failure is a typed
`CLIErrorCode` (adding a code means updating `CLIExitCode.from`).

## 8. Headless agent lifecycle

If the CLI finds nothing listening (and access is enabled, and `--no-launch` is absent) it asks macOS to start the
app **hidden and non-activating**. A sandboxed caller cannot pass launch arguments, so the request is a fresh
`headless-request` file in the group container.

- `PocketDJMain` (the real `@main`; `PocketDJApp` is no longer `@main`) checks, on macOS and before any SwiftUI,
  whether argv contains `--pocketdj-agent` or a fresh (< 15 s) `headless-request` exists (consumed atomically by
  `rename`). Both are honoured only while access is enabled; otherwise the process exits quietly rather than opening
  a surprise UI. A `--pocketdj-ui` argument (passed only by the headless agent's own hand-over) forces the normal UI
  without consuming a request file.
- The tool **never opens an app that is already running** (`NSRunningApplication` check): LaunchServices would send a
  reopen event, which would make a headless agent hand over (killing in-flight requests) and would hide a running
  full app's windows. A live instance is only waited for. If a reopen still arrives (two CLIs racing the launch) and a
  fresh `headless-request` exists, the headless agent consumes it and stays; only a reopen with no fresh request (a
  real user open) hands over.
- Headless mode (`CLIAgentHeadless`): `NSApplication` with `.accessory` policy, **no SwiftUI scene, no stores** — only
  the agent server and MusicKit. It exits after 90 s idle.
- If the user opens the app while headless (`applicationShouldHandleReopen` or `application(_:open:)`), it
  releases the channel, launches a normal instance with `createsNewApplicationInstance`, forwards the URLs and exits.
  The normal instance's server retries the agent lock until it frees (1 s, then 5 s steps) — it never gives up while
  access is enabled. The headless process stops accepting first and **waits (up to 20 s) for in-flight requests**
  before it exits, on idle exit, access-off and hand-over alike.
- Connections are counted **at accept** (`pending`), verified connections as `inflight`; the idle timer skips a tick
  while one is pending, so a request arriving as the 90 s timer fires is not dropped. If the agent still disappears
  mid-request the tool maps EOF/`ECONNRESET`/`EPIPE` to a retryable `agent_unreachable` (re-launching if needed, up
  to 3 times; every v1 command is idempotent) — never to a caller rejection.
- **Timeouts.** The default whole-exchange budget is `max(120, 30 + 1 s × ids)` seconds (a 600-id batch gets 630 s), or
  `--timeout`. The agent works sequentially (lookups, one POST per id, a possible 30 s Retry-After); the handler is not
  cancelled when the client gives up, so after a timeout re-check with `library has`.
- **Partial results survive an auth failure.** A 401/403 mid-run stops sending but returns every outcome so far;
  ids never reached are `error` with the HTTP status, the response is `ok:false`/`not_authorized` **with data**, and the
  tool prints the table and exits 4.
- The full app starts the same server at launch when access is enabled, so the CLI works in either mode.
- Headless mode **never calls `MusicAuthorization.request()`**: if unauthorized it answers `not_authorized` with the
  hint "open PocketDJ and connect Apple Music once".
- `CLIAgentBootstrap.headlessSupported` is the U4 switch: `false` makes a CLI-requested launch start the full app
  hidden (`hides = true`, `activates = false`) instead.
- `pocketdj://agent` is a wake-up poke only; `onOpenURL` ignores it.

## 9. Verification log (U1–U7)

The agent's shell is a `Background` launchd session, mac-gui-runner refused connections, and local `xcodebuild`
output is unsigned/ad-hoc (therefore NOT sandboxed). A **signed spike** was built instead of a full archive: the
CI keychain's *Apple Development* identity (team `EC27UF79GL`) signed a copy of the Debug app with
`app-sandbox + network.client + application-groups = [EC27UF79GL.com.levi.pocketdj.cli]` and the embedded tool with
`app-sandbox + that group` (exactly the entitlements in `pocketdj.entitlements`), neither with a provisioning
profile. `codesign --verify --deep --strict` passed on the bundle. This is **not** a TestFlight/App Store archive
(no profile, development cert, no CloudKit/MusicKit/etc.), so archive-only effects remain unproven.

| # | Question | Result |
|---|---|---|
| U1 | Bare sandboxed tool reaching the team-prefixed group container; bind/connect without `network.server` | **Verified on the spike.** The sandboxed tool ran with no profile, read `enabled.json`, wrote `headless-request`, and connected to the socket; the sandboxed app bound `agent.sock` in the container with only `network.client` + the group. The group container is created by `containermanagerd` on first use. Fallback (main-binary personality) not needed. |
| U2 | Sandboxed tool launching the app via `NSWorkspace.openApplication` | **Verified on the spike** (`pocketdj status` cold-started the sandboxed app headless and answered in ~1.7 s). A real bug was found and fixed here: the completion handler is delivered on the main queue, so the tool must spin its run loop (a semaphore wait starved it); a missing callback is now non-fatal because the caller polls the socket. |
| U3 | `SecCodeCopyGuestWithAttributes` on a peer from inside the sandbox | **Re-verified in the other direction (fixer pass): the sandboxed TOOL cannot look up the app's code at all** — guest lookup by audit token and by pid both fail with 100001, while `LOCAL_PEERTOKEN`/`LOCAL_PEERPID`/`proc_pidpath` work (so the tool vets the agent by uid + path only; see section 3). **Partly verified (agent → tool).** The sandboxed app identified and accepted the bundled, team-signed, sandboxed tool through the full path (audit token → guest → derived DR → team). For *other* peers the sandboxed app's guest lookup fails with `EPERM` (OSStatus 100001): an ad-hoc unsandboxed copy, a copy signed with another identifier, and even a validly signed copy of the tool **moved outside the bundle** were all refused (`could not identify the peer (guest 100001)`). That is fail-closed and stricter than the policy alone; the supported path (the bundled tool, or the symlink to it, whose process path is inside the bundle) works. The `LOCAL_PEERPID` fallback was not built because it would hit the same sandbox rule. Consequence: **do not copy the binary out of the app** — install the symlink. |
| U4 | `MusicDataRequest` in a scene-less accessory process | **Partly verified.** `MusicAuthorization.currentStatus` and the rip-server health call work in the headless accessory process (`status` returned `notDetermined`, rip server healthy). A real `MusicDataRequest` needs an authorized account in a GUI session and was **not** exercised. Switch: `CLIAgentBootstrap.headlessSupported = false`. |
| U5 | Batch membership via `GET /v1/catalog/{sf}/songs?ids=…&include=library` | **Unverified against a real account.** Both documented fallbacks are implemented and unit-tested: `include=library` rejected (400) → plain lookup + per-id `GET …/songs/{id}/library` (a 404 there means "not in library" — the id is known to exist; 5xx/429 stay unknown); membership indeterminate → `inLibrary: null` and POST anyway. |
| U6 | `--from-file PATH` from a sandboxed tool | Handled: EPERM/EACCES → exit 2 with the stdin hint. (Not exercised under the sandbox.) |
| U7 | XcodeGen 2.45.4 mixing `platform: macOS` with `supportedDestinations` targets and a `copy:` dependency | **Verified.** Generates cleanly; the macOS app embeds `Contents/Helpers/pocketdj`; iOS/tvOS/visionOS builds are unaffected (`destinationFilters: [macOS]`). XcodeGen drops the project-level `SDKROOT = auto`; every target keeps its own. A real collision was found and fixed: the tool's Swift module defaulted to `pocketdj`, and `pocketdj.swiftmodule` overwrote the app's `PocketDJ.swiftmodule` on case-insensitive APFS (the macOS test bundle could not `import PocketDJ`) — `PRODUCT_MODULE_NAME: PocketDJCLITool` fixes it. |

Verified locally: the unit suites on iOS and macOS, including a **real-socket loopback** (`CLIAgentLoopbackTests`:
permissions, rejected callers, garbage/oversize frames, lock arbitration, stale socket, parallel requests); an
unsigned-Debug end-to-end (real `pocketdj` binary ↔ real headless app: `version`, `status`, rejected foreign copy,
idle exit after 90 s, cold start from the request file, `access_disabled` exit 5); and the signed sandboxed spike
above.

**U7b result (release gate, run 2026-12-08, no upload).** The exact `testflight-macos.sh` archive (Release,
`generic/platform=macOS`, `-allowProvisioningUpdates` with the ASC key, automatic signing — no project change was
needed) **succeeded**, then `-exportArchive` with `method: app-store-connect, destination: export` produced
`PocketDJ.pkg`. On the expanded pkg: `codesign --verify --deep --strict` on `PocketDJ.app` → *valid on disk, satisfies
its Designated Requirement*; the embedded `Contents/Helpers/pocketdj` is signed `Identifier=com.levi.pocketdj.cli`,
`TeamIdentifier=EC27UF79GL`, hardened runtime, and **kept `app-sandbox` + `application-groups =
[EC27UF79GL.com.levi.pocketdj.cli]`**; both designated requirements are `anchor apple generic … certificate leaf[subject.CN]
= "Apple Distribution: Levi Schoen (EC27UF79GL)"`, so the agent's derived tool requirement matches a distribution
re-sign. `xcrun altool --validate-app` (validation only, nothing uploaded) → **VERIFY SUCCEEDED with no errors** — no
ITMS rejection of the nested sandboxed tool. Still not exercised: an actual upload, and running the distribution-signed
tool against the distribution-signed app (the spike used development signing).

Fixer-pass spike (development-signed, sandboxed tool + app, as above): cold start from the tool (`status` →
headless agent answers, tool verifies it by path, agent verifies the tool by signature); the tool's SecCode lookup of
the app is refused (100001, see U3) which is why the tool-side check is path-based; a Python process squatting on
`agent.sock` received **0 bytes** and the tool exited **5** `agent_untrusted`.

**Still unverified:** an actual TestFlight upload and the distribution-signed tool ↔ app round trip (archive, export and
App Store Connect validation are done — U7b); real Apple Music requests (`library add|has`, `search`) — they need an authorized,
subscribed account in a GUI session; headless MusicKit with a real grant (U4); the full-app (non-headless) agent under
the sandbox; the open-panel install flow and security-scoped bookmark (UI); the headless → full-app hand-over when the
user opens the app (not exercised, to avoid launching the full app on a live Mac); `--from-file` EPERM under the sandbox.

## 10. Roadmap

- `pocketdj rip` (queue/inspect rips), `export`/`import` (collections, `.pdjcollection`), `collections` (list/play),
  `playback` (transport, now playing). Each is a `CLICommand` + a router handler.
- Event frames for long commands (rip progress): the protocol already reserves `kind:"event"`; the tool would print
  them as they arrive and `--json` would emit JSON lines.
- A signed-archive CI check (`codesign --verify --deep --strict` + entitlements dump on the embedded tool) next to
  `testflight-macos.sh`.
- Homebrew-style completion scripts generated from the registry (`options` already carries every flag).
