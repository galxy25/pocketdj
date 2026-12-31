# Release notes for PocketDJ builds

Every TestFlight build (macOS, iOS, tvOS, visionOS) and every Play upload gets release notes: what changed since the
previous build of that platform, what is not finished, and how to test. The notes come from git, not from GitHub PRs,
because most PocketDJ work is merged locally.

- Tool: `scripts/release_notes.py` (Python stdlib, git, and the repo's `apple/scripts/asc-api.mjs` for App Store Connect).
- Areas (how changes are grouped, with how-to hints): `scripts/release_areas.json`.
- Writing prompt for Haiku: `scripts/release_notes_prompt.md`.
- Tests: `uv run -q --no-project --with pytest python -m pytest -q scripts/tests`.
- Base for the next build: `docs/release-state.json` (last shipped commit per platform and channel).
- History: `docs/CHANGELOG.md`.
- Everything the tool writes at runtime lives outside the repo, under `~/.pocketdj/release-notes/`
  (`out/` per build, `pending/` ship records, `logs/`).

## The steps

1. **GATHER** (git only). Walks first-parent commits from the base to the build. A merge commit is one change: its
   subject and body, the files it brings in, and the commits it brings in. A sync merge (main brought into a branch)
   is expanded into the commits it brings. A direct commit is its own change. Changes are classified by platform from
   their paths; docs, web, data indexes and tests are left out (counted in the notes' "Not listed above" line).
   Output: `digest.json`.
2. **WRITE** (the only step that uses a model). A Haiku agent writes `notes.json` from the digest; or the SDK calls
   Haiku when a key exists; or a plain template is used. Shipping never waits for this.
3. **APPLY**. Checks lengths (TestFlight 4000, Play 500, App Store 4000 characters, counted as NFC characters), trims
   whole bullets when needed, and checks public text (App Store, Play production) for internal words and commit ids.
   Then sets TestFlight "What to Test" (only from `ship`, never from a dry run) and queues a pending ship record.
4. **FLUSH** (once per release, by hand). Merges the pending records into `docs/release-state.json` and
   `docs/CHANGELOG.md` on a new local branch `release-notes-<time>`. It never pushes and never merges. Push and merge
   that branch yourself.

## Bases: one per platform and channel

- TestFlight builds diff from the newest TestFlight ship of that platform.
- App Store text diffs from the last App Store release of that platform (`appstore` channel).
- Android diffs from the last Play internal upload (`play-internal`), and Play production from `play-production`.

Nothing is guessed. `docs/release-state.json` starts empty: TestFlight and Play builds are not recorded in git, and
the App Store notes in `docs/release-notes/1.0.3.md` say they cover everything through `ec94fcd6`, while 1.0.4 and
1.0.5 do not record an end commit. So the first run for a platform needs `--since <sha>` (or the environment variable
`RELEASE_NOTES_SINCE` for the upload hooks). After a ship is confirmed, `record` makes the new base.

## Commands

```bash
python3 scripts/release_notes.py app-id                                     # read-only: PocketDJ's App Store Connect app id
python3 scripts/release_notes.py gather --platform ios --commit <sha> [--since <sha>] [--build <build>]
python3 scripts/release_notes.py write  --digest <out>/digest.json [--writer auto|api|template|file:notes.json]
python3 scripts/release_notes.py apply  --platform ios --build <build> [--notes <out>/notes.json] [--set-testflight] [--dry-run]
python3 scripts/release_notes.py ship   --platform ios --build <build> --commit <sha> [--since <sha>]   # gather+write+apply, always exits 0
python3 scripts/release_notes.py play   --commit <sha> [--since <sha>] [--build <versionCode>]        # prints Play text, uploads nothing
python3 scripts/release_notes.py public --platform ios --commit <sha> [--since <sha>] [--levi-go]    # App Store draft; --levi-go sets it
python3 scripts/release_notes.py record --platform ios --build <build> --commit <sha> --channel testflight
python3 scripts/release_notes.py flush  [--base-ref origin/main]                                    # local branch only
```

Platforms: `ios`, `macos`, `tvos`, `visionos`, `android`. Channels: `testflight`, `appstore`, `play-internal`,
`play-production`. Run any command with `--help` for the rest.

## Hooks

- `apple/scripts/testflight.sh`, `testflight-macos.sh`, `testflight-tvos.sh`, `testflight-visionos.sh`: after a
  successful upload, `ship` runs in the background. Log: `~/.pocketdj/release-notes/logs/ship-<platform>-<build>.log`.
  Set `RELEASE_NOTES=0` to turn it off.
- `android/scripts/ship-play.sh`: without `--notes`, the Play text is generated from git. Passing `--notes` still works.
  After Play confirms the upload, run `record` as the script prints.

## Public text

App Store and Play production text must not contain TestFlight, "tester", "internal", "fixture", rip-server, S3,
Tailscale, machine names, people's names, `#` numbers or commit ids. The lint in `scripts/release_notes.py` enforces
this and removes lines that break it. App Store text is only a draft until someone runs with `--levi-go`.

## Limits and rules

- `ship` always exits 0. A notes failure is logged and never fails or delays an upload.
- No emoji in TestFlight text (App Store Connect rejects it with 409 INVALID_TEXT).
- Shared Apple code counts for every Apple platform unless its files are clearly one platform's (CarPlay: iOS;
  `TV*` files: tvOS; `-macOS` files and the CLI: macOS). `#if os(...)` fences inside shared files are not read.
- The Haiku writer needs `ANTHROPIC_API_KEY` or `~/.pocketdj/anthropic-api-key`. Keys are never printed.
- Local git history is the only source of changes. Work that was never committed to this repo is not in the notes.
