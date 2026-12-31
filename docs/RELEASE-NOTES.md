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
   Haiku when a key exists (60-second timeout); or a plain template is used. Shipping never waits for this.
3. **APPLY**. Checks lengths (TestFlight 4000, Play 500, App Store 4000 characters, counted as NFC characters), trims
   whole bullets when needed, and runs the public-safety lint on every field people read (TestFlight, Play, App
   Store). A field that fails the lint after one re-ask is replaced by the fixed template text. The pending ship
   record is queued before any App Store Connect call, so a failed "What to Test" never loses it. Then sets TestFlight
   "What to Test" (only from `ship`, never from a dry run; it waits until the build is VALID and stops at FAILED or
   INVALID).
4. **FLUSH** (once per release, by hand). Merges the applied pending records into `docs/release-state.json` and
   `docs/CHANGELOG.md` on a new local branch `release-notes-<time>`. It never pushes and never merges. Records that
   cannot be applied (for example a commit that is not a descendant of the recorded base) stay pending and are listed.
   If an earlier `release-notes-*` branch is not merged yet, the new one starts from it, so the two do not conflict,
   and flush prints a WARNING naming that branch. A branch that was squash-merged or abandoned is never seen as merged
   (its commits are not ancestors of `origin/main`), so after a squash merge or an abandon, delete the branch
   (`git branch -D <name>`) and run flush again, or run `flush --fresh` to start from `origin/main`. Use `--fresh`
   only once that branch's records are already in `origin/main`, or the records in it would be lost.
   Push and merge the new branch yourself.

## Text sent to testers

The TestFlight and Play text is built only from fixed strings: "Updated areas: <area names>" (joined with "; "), the
how-to hints in `scripts/release_areas.json` filtered to the platform, and the build number. Testers never see
"Fixes" or "Other" as areas: a fix is placed by its title words and paths, and a build with no area left says
"Bug fixes and smaller changes". Commit titles, bodies, gaps and refs never reach testers from the
template. The full template is kept in `~/.pocketdj/release-notes/out/<platform>-<build>/testflight-full.txt`, and
the history is in `docs/CHANGELOG.md`. A model-written text is used only if it passes the lint; otherwise the fixed
text is used.

## Bases: one per platform and channel

- TestFlight builds diff from the newest TestFlight ship of that platform.
- App Store text diffs from the last App Store release of that platform (`appstore` channel).
- Android diffs from the last Play internal upload (`play-internal`), and Play production from `play-production`.
- A pending or flushed record counts as a base only when its commit is an ancestor of the build being noted.
- Records of the same build are ignored, so re-running notes for a shipped build diffs from the build before it.

Nothing is guessed. The seed in `docs/release-state.json` is one entry, iOS TestFlight build 1798658387 at
`702cd87e` (tip of `release/tf-black-only`). It is backed by the App Store Connect upload time (2026-12-30 11:25 PT),
and `702cd87e` (11:13 PT) is the only branch commit in that window. Every other platform and channel is empty. Its
first run needs `--since <sha>`. The App Store notes in `docs/release-notes/1.0.3.md` cover everything through
`ec94fcd6`, but 1.0.4 and 1.0.5 do not record an end commit, so no App Store base is seeded.

When nothing is recorded for a platform and channel, the upload hooks print a WARNING that names the `record` command
to run (with the last shipped build and its commit). `RELEASE_NOTES_SINCE` (a commit) can be used for the first run
only. A recorded base always wins over it, and an explicit `--since` wins over both. The upload hooks print a
`WARNING` line when a base is missing; `base` prints the same check on its own.

## Commands

```bash
python3 scripts/release_notes.py app-id                                     # read-only: PocketDJ's App Store Connect app id
python3 scripts/release_notes.py base --platform ios [--channel testflight] # which base is used; WARNING when none
python3 scripts/release_notes.py gather --platform ios --commit <sha> [--since <sha>] [--build <build>]
python3 scripts/release_notes.py write  --digest <out>/digest.json [--writer auto|api|template|file:notes.json]
python3 scripts/release_notes.py apply  --platform ios --build <build> [--notes <out>/notes.json] [--set-testflight] [--dry-run]
python3 scripts/release_notes.py ship   --platform ios --build <build> --commit <sha> [--since <sha>]   # gather+write+apply, always exits 0
python3 scripts/release_notes.py play   --commit <sha> [--since <sha>] [--build <versionCode>]        # prints Play text, uploads nothing
python3 scripts/release_notes.py public --platform ios --commit <sha> [--since <sha>]                 # App Store draft, prints only
python3 scripts/release_notes.py public --platform ios --levi-go --reviewed <file>                    # sets What's New from a reviewed file
python3 scripts/release_notes.py record --platform ios --build <build> --commit <sha> --channel testflight
python3 scripts/release_notes.py flush  [--base-ref origin/main] [--fresh]                          # local branch only
```

`apply --levi-go --reviewed <file>` does the same for the App Store. The tool never generates and sets App Store text
in one step: `--levi-go` only sets the text in the file you reviewed, and refuses it if it is empty, over 4000
characters, or contains an internal word or identifier.

Platforms: `ios`, `macos`, `tvos`, `visionos`, `android`. Channels: `testflight`, `appstore`, `play-internal`,
`play-production`. Run any command with `--help` for the rest.

## Hooks

- `apple/scripts/testflight.sh`, `testflight-macos.sh`, `testflight-tvos.sh`, `testflight-visionos.sh`: after a
  successful upload, a `base` check prints the base (or a WARNING), then `ship` runs in the background. Log:
  `~/.pocketdj/release-notes/logs/ship-<platform>-<build>.log`. Set `RELEASE_NOTES=0` to turn it off.
- `android/scripts/ship-play.sh`: the version code and name are chosen first (`VERSION_CODE`, default Unix time;
  `VERSION_NAME`, default 1.0.0; both as in `release-aab.sh`) and used for the notes and the printed record command.
  `OUT_DIR` is made absolute, so a relative path works. Without `--notes`, Play text is generated and printed with its file path,
  `OUT_DIR/play-notes.txt`, for a person to paste into Play Console. It is NOT sent to `latest.json` (the public
  website). Only an explicit `--notes` goes to the website. After Play confirms the upload, run the `record` command
  the script prints.

## Public text

App Store and Play production text must not contain TestFlight, "tester", "internal", "fixture", "debug", "token",
rip-server, S3, Tailscale, machine names, people's names, `#` numbers, commit ids, URLs, file names, `@` identifiers,
HTTP status codes, or emoji. The lint in `scripts/release_notes.py` enforces this and removes lines that break it.
App Store text is only a draft until someone runs `--levi-go --reviewed <file>`.

## Limits and rules

- `ship` always exits 0. A notes failure is logged and never fails or delays an upload.
- No emoji in TestFlight text (App Store Connect rejects it with 409 INVALID_TEXT). Variation selectors and zero-width
  joiners are removed too.
- Shared Apple code counts for every Apple platform unless its files are clearly one platform's (CarPlay: iOS;
  `TV*` files: tvOS; `-macOS` files and the CLI: macOS). `#if os(...)` fences inside shared files are not read.
- The Haiku writer needs `ANTHROPIC_API_KEY` or `~/.pocketdj/anthropic-api-key`. Keys are never printed.
- Local git history is the only source of changes. Work that was never committed to this repo is not in the notes.
