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

## 3. Enablement and security model

### Enablement (consent)

CLI access is **off** until someone turns it on. Two routes turn it on: a person's click in Settings, or a same-user
process running the consent flag. The second route is a deliberate trade-off (see the threat model below), not a proof of consent:

- **Settings ▸ Command-line tool ▸ toggle** (source `settings`).
- **Headless consent flag** `PocketDJ.app/Contents/MacOS/PocketDJ --pocketdj-enable-cli` (source `terminal`), for
  scripted installs (`apple/scripts/install-mac-local.sh --enable-cli`). The flag is read from the process argument
  vector, before SwiftUI starts, by `CLIConsentRunner`. It prints one JSON object and exits 0 (or 5 when refused).
  `--pocketdj-disable-cli` and `--pocketdj-cli-status` are the matching flags.

Rules (`CLIConsent.decide`, pure and unit-tested):

- Only the process argument vector counts. A `pocketdj://` URL, a Shortcut, or a sandboxed child can never flip the
  switch. A URL that looks like a flag is inert.
- A person's **Settings** decision wins. Turning access off in Settings records `pdj.cli.userDisabledAt` (also written to
  `enabled.json`). While that stamp is set, `--pocketdj-enable-cli` is **refused** with exit 5 and a message to use
  Settings. The agent honours the same stamp: it does not start while `pdj.cli.userDisabledAt` is set, even if a
  forged `enabled.json` says `enabled: true` (`CLIAgentBootstrap.isEnabled` requires the app's own defaults to agree).
  Turning it off from Terminal (`--pocketdj-disable-cli`) is always honoured.
- **Threat model, stated plainly.** Any process running as this user can execute the app binary, and macOS cannot tell a
  person from a script running as that user. Same-user processes are already trusted on this Mac: they can already read
  and drive the user's files and Apple Music library through other tools. So a Terminal enable is NOT proof that a
  person consented, and nothing in the design claims it is. What the design guarantees: a URL, a Shortcut, an App Intent
  or a sandboxed child cannot send the flag (it arrives only in the argument vector of a process the user runs); a
  person's Settings OFF blocks it for good (`userDisabledAt`, below); and the run is visible. A successful Terminal enable
  logs a `cli-consent` notice (subsystem `com.levi.pocketdj`), sets `pdj.cli.terminalEnableUnseenAt`, and Settings shows
  "Command-line control was turned on from Terminal on …" until a person taps "Got it". Switching the toggle off is one
  click in Settings at any time. The status, setup and MCP instructions print the enable command on purpose, so that
  unattended setups can finish; that output is not an extra secret.
- Two consent flags in one launch are refused.
- A change from any route posts the Darwin notification `com.levi.pocketdj.cli.accessChanged`; a running app reloads
  its settings (`onAccessChangedElsewhere`), so the toggle never shows a stale state.
- `SettingsStore.setCLIAccess(_:source:)` records `pdj.cli.accessSource` (`settings` or `terminal`) and
  `pdj.cli.accessSourceAt`, and the Settings row says "From Terminal on …" when the last change came from a shell.

A Terminal OFF does not stamp `userDisabledAt`, on purpose: it is not a person's decision, so a later Terminal ON is
allowed (the test `testTerminalOffThenOnIsAllowed` pins this). Only Settings records a person's OFF.

The consent run itself is `CLIConsentRunner.perform(argv:defaults:directory:appURL:now:)`, with every input passed in,
so its refusals, writes and JSON are unit-tested against an isolated defaults suite (`CLIConsentRunnerTests`).

### Security model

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
  library ensure [--song ID...] [--album ID...] [--from-file PATH|-] [--kind song|album] [--storefront SF]
  search "<term>" [--limit 1..25 (default 10)] [--storefront SF]
  catalog find "<term>" [--limit 1..25 (default 10)]
  playback now-playing | pause | toggle | next | previous
  playback play [--song ID...] [--apple-music-id ID...] [--album ID] [--playlist ID] [--pocket ID] [--collection KIND:ID]
                [--shuffle]
  playback enqueue (--song ID... | --apple-music-id ID...) [--next]
  rip queue [--song ID...] [--apple-music-id ID] [--title T] [--artist A]
  rip status (--job ID... | --song ID...)
  collections list [--kind pocket|playlist]
  collections add --collection playlist:ID|pocket:ID (--song ID... | --apple-music-id ID...)
  collections import [FILE|-] [--merge | --replace | --keep-both] [--content BASE64]   (see "collections import" below)
  settings list | get [KEY...] | set --key KEY --value VALUE          (KEY is from the allowlist, see §12)
  app open [--tab browser|history|playlists|mix|producer|jukebox|games|settings] | quit [--force] | authorize-music
  setup [--json]                                                     (what is still pending, with exact commands)
  mcp                                                                (stdio MCP server, see §11)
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
| 1 | partial (any `not_found`/`error`/`busy`; for `has`, anything not a confirmed "in library"; `library ensure` with any not found or error; `playback enqueue` when an id is missing; `rip queue` with any failed row) |
| 2 | usage |
| 3 | agent unreachable, or the agent answered `app_required` (a full-app command was asked of the headless agent and the handover failed) |
| 4 | not authorized / no subscription, or `setup_incomplete` (also `status` when Apple Music is unauthorized) |
| 5 | CLI access disabled, or the caller was rejected |
| 6 | timeout |
| 7 | protocol mismatch |
| 8 | conflict: `collections import` found a different copy in the library and wrote nothing (`--merge`, `--replace` or `--keep-both` resolves it) |
| 70 | internal |

## collections import

`pocketdj collections import FILE [--merge | --replace | --keep-both] [--json]` imports a `.playlist.pocketdj.zip` or
`.pocket.pocketdj.zip` (the same files the app's Open-in and picker take). It is the same import path the app
uses (`CollectionsStore.importCollectionFile`), so the two cannot disagree.

**Input.** `FILE` is a path; `-` reads binary stdin, which is read only when stdin is a pipe or a redirected file.
The tool is sandboxed and may not open an arbitrary path. When it can't, the error names the exact form:
`pocketdj collections import - < FILE`. Over MCP the tool takes `file` (a path) or `content` (the bytes as
base64). The file goes over the socket as base64 inside the 4 MiB frame limit, which is not raised. A file over
the budget (about 3 MB) is refused with a hint to import it in the app. The frame encoder does not escape `/`, which base64 uses heavily, so the budget holds in the worst case; a test encodes a real frame at the limit. A full `.pocketdj.zip` backup is refused:
it carries settings and edits, which the command line does not import.

**Identity.** Playlists and pockets carry two additive, optional fields: `importSourceId` (the id the collection
had in the file it came from; a copy of a copy keeps the first id) and `importFingerprint` (a SHA-256 of the
file's content, computed before any id is minted). Both are nil on data written before they existed. The
fingerprint covers names, chapter names and order, every node in order, and pockets BY CONTENT: a pocket's songs,
albums, notes, repeats and child pockets, recursively. Pocket ids are minted per device, so they are not hashed.
It excludes timestamps, node ids, JSON key order and Apple Music links. Exports stamp both, and the PWA ignores
the extra keys.

**Decision (`CollectionImportPlanner`).**

| Situation | Outcome | Writes |
|---|---|---|
| Some copy with the same source id has the file's fingerprint, stored at import or CURRENT (its content now fingerprints the same) | `already_imported` | nothing (no `save()`, so the document's mtime does not move) |
| Same source id, no copy matches | `conflict` (`changed_since_import`) against the first copy | nothing |
| No source match; an un-stamped collection (older import or native) with the same id or the same name (trimmed, case-insensitive) whose current content fingerprints the same | `already_imported` | nothing |
| Same as above, content differs | `conflict` (`different_content`) | nothing |
| Anything else (including two different sources with the same name) | `imported` | one insert |

Every copy from the same source is checked, not only the first, so a copy kept by `--keep-both` is recognised when
its file comes back. A user's edits to an imported copy do not change its stored fingerprint, and the current
content is checked too, so re-importing the file is still `already_imported`. `--keep-both` imports a separate copy
on a conflict, with fresh ids.

**Resolving a conflict (`--merge`, `--replace`, `--keep-both`).** Without a flag a conflict writes nothing and exits 8,
as above. Pass one flag and the copy in the library is resolved in one save (`CollectionsStore.resolve`):

- `--merge` merges the file into your copy, which is the base. Same songs are one member; a song the file has under
  another id but the same recording stays as your copy's; a clean and an explicit version both stay; the larger
  repeat count wins; a song you removed earlier stays out and is listed under `leftOut`. A switch on in either
  version stays on, and `settingsKept` names it. Outcome `merged`, exit 0 (1 when songs in the file are missing from
  the library, as for `imported`).
- `--replace` makes your copy the file's contents, keeping your copy's id. Outcome `replaced`, exit 0. Replacing a
  collections `.json` is refused (exit 2): that file merges by id, so use `--merge` or no flag.
- `--keep-both` is the existing behaviour, with the copy marked as kept apart.
- Two of the three flags together exit 2. With no conflict the flag changes nothing: a new file is imported and a
  known one is `already_imported`.
- The version the merge or replace replaced is stored for 180 days; the outcome carries `undoUntil` with the date.
- If the copy changed while the file was read, or a newer PocketDJ wrote it, nothing is written and the outcome is
  `changed` or `not_readable` (exit 1). Run the command again.

Over the wire the choice is `resolve`: `"merge"`, `"replace"` or `"keepBoth"`. `keepBoth: true` is still accepted.
Merged and replaced outcomes carry `collection`, `name`, `added`, `removed`, `sameRecording` (kept and other ids),
`leftOut:{count,songs}`, `settingsKept`, `unresolved` and `undoUntil`.

**Conflict detail.** Song lists are the songs the collection plays, including the songs of its pockets. Albums
and pockets are compared by content and counted. When the songs match but the order, pockets or notes do not, the
message says so; it never says "different songs" unless songs differ.

`differences` lists what differs, in this order: `songs`, `albums or pockets`, `order`,
`names, notes, repeats, targets or duplicates`, and then `Clean only` and/or `Black artists only` when the file turns
that switch on and the copy has it off (such a file is a conflict, never already imported). Each is computed on its
own, so a rename with new songs names both.
The last one covers the non-membership content (names, descriptions, chapter names, node text, notes, repeat
counts, targets) and a song listed a different number of times. A repeated song is a duplicate, not a reordering:
`order` compares the distinct members. The "only in the file" and "only in yours" lines appear only when their
count is above zero. `detailsDiffer` is the flag behind the last entry. Known limit: a difference that only
shows in a pocket's internal songs counts as songs, not as details.

**What counts as a PocketDJ file.** A zip is a backup only if it has one of the backup's entries (`sources.json`,
`pockets.json`, ...) or a manifest with `app: "pocketdj"`; a PWA backup has no `kind`, but it has those entries.
Any other zip is `not a PocketDJ file`. A JSON object with no playlists, pockets or folders is refused the same way.

**Outcome JSON** (`data`): `outcome` is one of `imported` (`collection`, `kind`, `name`, `songCount`, `keptBoth`,
`unresolved:{count, songs:[{id,title}]}`), `already_imported` (`collection`, `name`), `conflict` (`reason`,
`collection`, `name`, `fileSongCount`, `librarySongCount`, `onlyInFile:{count,songs}`, `onlyInLibrary:{count,songs}`,
`albumsOrPocketsOnlyInFile`, `albumsOrPocketsOnlyInLibrary`, `orderDiffers`, `detailsDiffer`, `differences`), or
`merged_collections` (a collections `.json` or a full backup, merged by id as before; `playlists` and `pockets`
count what was added, `updated` counts items already here that gained content, and `collection` and `name` are
present when something new opened). A merge that only updates items reports `updated` and says nothing new was
added. The CLI text says "updated N collections" for it. `collection` is `playlist:ID` or
`pocket:ID`, the form `collections add` takes. Lists are capped at 20 songs; `count` is the full number.

**Unresolved songs.** A song the live catalog cannot supply and the file's own `items.json` snapshot does not
contain. The file is still imported, the exit code is `1` (partial), and up to 20 ids and titles are listed. The
report says these songs are "in the playlist but not available in your library yet", because they are in it.
Slim files (no snapshot) resolve only through the live catalog. The catalog is loaded before the import runs,
since a cold launch from the command line can arrive first.

**Errors** (exit `2`, plain message): unreadable, not a PocketDJ file, empty (no songs), full backup, too large,
and a sandbox permission error (with the `< FILE` form).

**Onboarding.** The command is vetoed during first-run setup, the same as `collections add`.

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

**Adversarial review round (2026-12-08), build and test record.** Every finding from the review was re-checked against
the code. The fixes are in the tree with regression tests: lazy backend resolution per request and strong handler
captures (`testHandlersRegisteredBeforeTheAppExistsAnswerOnceItDoes`, `testHandlersOutliveTheServiceThatMadeThem`); the
bash `GROUPS` clash (renamed `APP_GROUPS_OUT`); the install script's staged copy, backup and rollback, and no link for a
temporary `--dest` (`apple/scripts/tests/install-mac-local-dryrun.sh` runs the real verify and install paths against a
fixture app and a stub build runner); the consent cross-check against the app's own defaults; the binding table and
settings round trips against a real `SettingsStore`; `settings get` with no keys; the headless `rip status --song`
hand-over; and readable intent error text. Results: macOS Debug `build-for-testing` succeeded; macOS CLI unit classes
229 executed, 0 failures (plus the later regression test, 61 across four classes, all passed); the full iOS-simulator
unit bundle (`PocketDJTests`, iPhone 17 Pro `B2FA332A`) 4638 executed, 4 skipped, 0 failures; tvOS and visionOS simulator
builds succeeded; the install script shell tests 49 checks passed. Not exercised: the install rollback after a failed
swap (only the failed-staging path is tested), and any UI test.

## 10. Roadmap

- `export`/`import` (collections, `.pdjcollection`) and `collections play`. Each is a `CLICommand` + a router handler.
- MCP resources and prompts (only tools ship now). Streaming MCP progress for long rips.
- Event frames for long commands (rip progress): the protocol already reserves `kind:"event"`; the tool would print
  them as they arrive and `--json` would emit JSON lines.
- A signed-archive CI check (`codesign --verify --deep --strict` + entitlements dump on the embedded tool) next to
  `testflight-macos.sh`. `install-mac-local.sh` already runs these checks on its own export; CI does not yet.
- Homebrew-style completion scripts generated from the registry (`options` already carries every flag).

## 11. MCP server (`pocketdj mcp`)

`pocketdj mcp` speaks **MCP over stdio** (newline-delimited JSON-RPC 2.0, one message per line, no batches) so a
headless Claude session can drive PocketDJ the same way a person would at the shell. It is generated from the command
registry: every command with `exposedToMCP == true` is a tool, so the tool list cannot drift from the grammar.

```
claude mcp add pocketdj -- pocketdj mcp
```

(Add `--scope user` to make it available in every project.)

- **Protocol.** `initialize` negotiates `2025-06-18`, `2025-03-26` or `2024-11-05` (unknown → latest). `ping`,
  `tools/list`, `tools/call`. Notifications get no reply. Errors: `-32700` parse, `-32600` invalid request (includes
  batches and lines over 1 MiB), `-32601` unknown method, `-32602` unknown tool or bad params. `structuredContent` is
  only sent to clients that negotiated `2025-06-18`; every version gets the same JSON as text.
- **Tool names** are the command path joined with `_` (`library_ensure`, `playback_now_playing`, `app_authorize_music`).
- **Schemas.** `additionalProperties: false`. Options come from `CLIOptionSpec` (`schema:` gives integer ranges, enums,
  id patterns). A `many` positional is a required array (at least one item); an `optionalMany` positional (`settings
  get [KEY...]`) is an array that may be empty, and empty means "all" for that command. Every tool also accepts `timeoutSeconds` (1–3600), which is not a
  command option. Options marked `mcp: false` are left out (`--from-file` is never exposed: a model must not read
  arbitrary files through the tool).
- **Argv equivalence.** A tool call is converted to the same argv the shell would get and parsed by the same parser,
  so a schema violation is rejected before any request is built, and a usage error comes back as a tool result with
  `isError: true` (not a JSON-RPC error), with the usage hint.
- **Output.** The text content is the normal `--json` envelope (`{ok, command, data, error?, meta}`). Exit codes are
  mapped to `isError` when non-zero, and the exit code is in the envelope.
- **Read-only hints.** `readOnlyHint` / `idempotentHint` come from the command (`readOnly` defaults to false; pause is
  idempotent and not read-only, toggle is neither).
- **Stdin.** Tool calls never read stdin. `stdinIsTTY` is forced true so no command waits on a pipe.
- **Startup.** `pocketdj mcp` never starts the app by itself. Commands that need the app launch the headless agent as
  they do from the shell; `initialize`'s `instructions` text is the live setup plan (§13).

## 12. Control surface

Control commands go through the same agent and wire protocol as `library`/`search`. Where a command needs the full
app (playback that needs the queue, catalog search, collections, settings writes, opening a tab, authorizing Music),
the headless agent answers `app_required` (exit 3) and the tool hands over to the full app, then retries.
`CLICommandRegistry.fullAppWireCommands` is the single list; the headless agent registers stubs for those and the full
app registers the live handlers from `CLIControlService` (platform-neutral) through `CLIControlBackendLive` (macOS).

| Area | Commands | Notes |
|---|---|---|
| Playback | `now-playing` (read-only, answers from the snapshot when headless), `play`, `pause`, `toggle`, `next`, `previous`, `enqueue` | `play` with no target resumes. `pause` is headless-safe and idempotent. `enqueue` reports missing ids (exit 1). |
| Catalog | `catalog find` | Limit 1–25, default 10. Same validation as `search`. |
| Library | `library ensure` | Lookup, add the missing ids (`runPartial`), then look them up again to verify. Exit 1 if any id is not found or errored. There is no force. |
| Rip | `rip queue`, `rip status` | `status` never returns the rip URL or token. `queue` takes one Apple Music id per song when given. |
| Collections | `collections list`, `collections add` | Targets are `playlist:ID` or `pocket:ID`. |
| Settings | `settings list`, `get`, `set` | Allowlisted keys only (below). Values are range- or enum-checked and type-coerced. |
| App | `app open`, `app quit`, `app authorize-music` | `quit` without `--force` refuses while audio is playing. `authorize-music` raises the Apple Music prompt from a console session only. |

**Settings allowlist** (`CLISettingsAllowlist`, 16 keys). Anything not in the list is refused. Deny patterns cover
credentials, sync ownership, identity and the CLI's own switches (`token`, `key`, `secret`, `url`, `sync`, `bookmark`,
`auth`, `cli`, `telemetry`, `share`, `owner`, `source`, `jukebox`, `search`, `amAutoSync`, `amImport`, `pocketDJName`).
One pattern match is a **reviewed exception**: `djKeyMatch` contains "key" but is a boolean DJ behaviour toggle, so it is
listed in `reviewedExceptions`, and a unit test fails if any other key matches a pattern. The keys and their ranges:
booleans (`scratchEnabled`, `beatPulseEnabled`, `mixAutoHidePlayed`, `djTransitions`, `djEffectSweeps`, `djTempoMatch`,
`djKeyMatch`, `djVolumeLeveling`, `djTempoWaves`, `mixVolumeGlide`, `smartShuffleRecs`), `autoMixFadeSeconds` (1–12),
`skipFadeSeconds` (1–60), `collectionSort`, `shuffleMode` (off/shuffle/smart), `repeatMode` (off/all/one).

`settings set` takes `--key` and `--value` as options (not a positional) so the MCP schema can list the keys as an enum.
A protected key never reaches the transport: the schema enum refuses it, and the agent re-checks it (tested through
`tools/call` in `CLIMCPServerTests`). `settings get` with no keys reads the whole allowlist.

**Routing.** The full app's backends are resolved per request (`CLIControlService(resolveBackend:resolveRips:snapshot:)`),
not once at registration: the handlers are registered in `PocketDJApp.init` before `IntentServices` exists, and a
registration-time value would pin nil for the app's whole life. The headless agent answers a command itself unless one
request needs the app: its `app_required` answer becomes the hand-over (for example `rip status --song`, whose job lives
in the app's rips store). Intent errors are shown as the sentence the app speaks, and an empty collection is a
`bad_request`, not an internal error.

## 13. Setup and consent for an unattended Mac

`pocketdj setup` (and `status`'s `setup` block, and the MCP instructions) lists what is still pending, with the exact
command for each step (`CLISetupPlan`, built from `CLISetupFacts`):

1. **cli_access**: off → run `PocketDJ.app/Contents/MacOS/PocketDJ --pocketdj-enable-cli`. If a person turned it off
   in Settings, the step is `human` and no command is offered (the flag would be refused).
2. **cli_link** (optional, never blocks): `ln -sfn` into `~/.local/bin`, refusing a foreign file.
3. **apple_music_authorization**: `notDetermined` → `pocketdj app authorize-music` (one click at the Mac). `denied` →
   System Settings (human).
4. **subscription** and **onboarding**: human facts; never automated.

`status` and `setup` report `setup_incomplete` (exit 4) only where a command cannot proceed. Otherwise a pending step is
data, not an error. Unknown app state (agent not reachable) gives `pocketdj status` as the next command.

### 13.1 Bootstrap without the Settings UI: options and verdicts

Automation on a headless Mac needs consent without a click. Each option was weighed against the threat model above
(a web page, a URL, another app, or a sandboxed process must not be able to enable control):

| Option | Verdict |
|---|---|
| **Consent flag in the app's argv** (`--pocketdj-enable-cli`) | **Chosen.** Only a process that can execute the binary as this user can pass argv. A URL arrives as an Apple Event, a Shortcut or Siri request has no argv, and the sandboxed tool cannot pass one. Residual: any same-user process can run it (see §3). |
| App Intent run through `shortcuts run` | **Rejected.** `shortcuts://` and Siri let a web page run a named shortcut, so an intent would be a URL-reachable consent path. |
| `pocketdj setup` installs the symlink itself | **Not consent.** The link (`~/.local/bin/pocketdj`) is a convenience step and is already a `setup` step. It grants nothing, so it stays separate. |
| A launch argument honoured only on first run | **Rejected.** "First run" is a defaults state that can be reset. It adds no protection over the flag and is harder to audit. |
| `pocketdj://` URL that enables control | **Rejected outright.** A web page can open a custom URL. |

**Pending steps and the minimum human action.** `pocketdj status` and `pocketdj setup` (and the MCP `instructions`) list
what is still pending. Automation can finish everything except these, and each one names its human step:

- **Apple Music authorization needs one human click, by macOS design.** The TCC prompt belongs to the user session and
  cannot be raised or approved from SSH or launchd. `pocketdj app authorize-music` raises the prompt from a console
  session. Until someone clicks Allow, the Apple Music commands answer `not_authorized` and `setup` lists the step as `human`
(`apple_music_authorization`, with `pocketdj app authorize-music` as its command).
- **Turning CLI access back on after a person turned it off** is a Settings click (the record is deliberate).
- **Acknowledging the "turned on from Terminal" notice** is a Settings click (it is for the person, not a gate).
- **Subscription and first-run onboarding** are human facts and are never automated.

## 14. Self-deploy on this Mac (`apple/scripts/install-mac-local.sh`)

For a Mac that does not ship through TestFlight. It builds a Release archive, exports it with method `debugging`
(Development signing, which embeds a profile with MusicKit and the app groups), forces `iCloudContainerEnvironment` to
**Production** so the installed app shares the real CloudKit data, verifies the result, then installs.

```
apple/scripts/install-mac-local.sh --print-plan                              # the steps; builds nothing
apple/scripts/install-mac-local.sh --dry-run                                 # build, export, verify; installs nothing
apple/scripts/install-mac-local.sh --dest "$(mktemp -d)"                     # a temp install (no CLI link unless --link)
apple/scripts/install-mac-local.sh --yes [--enable-cli]                      # /Applications (needs --yes)
apple/scripts/tests/install-mac-local-plan.sh                                # plan checks, no build
apple/scripts/tests/install-mac-local-dryrun.sh                              # verify + install against a fixture app
```

- Verification: `codesign --verify --deep --strict`; the app is sandboxed with both app groups and CloudKit Production;
  the embedded profile is for team `EC27UF79GL` and includes this Mac's Provisioning UDID (or provisions all devices);
  the embedded `Helpers/pocketdj` has identifier `com.levi.pocketdj.cli` with exactly the sandbox and CLI group; and
  `pocketdj version --json` runs.
- Every `xcodebuild` goes through the shared one-at-a-time runner (`PDJ_BUILD_RUNNER`), retrying on exit 75. A heartbeat
  file (`~/.africanintellect/build-waiting`) is touched while the job waits.
- Install order: the new copy is **staged** inside the destination and verified first. Only then is the existing app
  moved to `~/Applications/PocketDJ-backup-<timestamp>.app` and the staged copy renamed into place. A failed copy leaves
  the installed app untouched. A failure after the swap begins moves the backup back (rollback). The script refuses to
  replace a running app. It registers with LaunchServices only when the destination is `/Applications`.
- The CLI link follows the app only for `/Applications`. A temporary destination skips the link unless `--link` is
  passed, so a test install never repoints the user's `~/.local/bin/pocketdj`. The link check runs before anything is
  installed, so a refused foreign file changes nothing. `--enable-cli` is refused for a temporary destination, since
  enabling a copy would enable the real app's container (same bundle id).
- **Apple Music will probably ask once more.** Apple Development signing changes the code requirement macOS keys the
  Music permission to. The script prints this warning.
- Not done by the script: TestFlight or App Store upload (that is `testflight-macos.sh`), and replacing
  `/Applications/PocketDJ.app` in a test run.

