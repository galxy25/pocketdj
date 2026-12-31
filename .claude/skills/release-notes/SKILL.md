---
name: release-notes
description: Write honest release notes for PocketDJ TestFlight, Play and App Store builds from git. Use when shipping a build, when notes need redoing, when asked about the changelog or the last shipped commit, or when a base for a platform is missing. Covers scripts/release_notes.py (gather, write, apply, ship, play, record, flush) and docs/CHANGELOG.md.
---

# Release notes (PocketDJ)

Full description: `docs/RELEASE-NOTES.md`. Notes cover everything since the previous build of that platform and channel:
what changed, what is not finished, how to test. The base for each platform and channel is in `docs/release-state.json`.

## Steps

1. GATHER (git only): first-parent changes since the base, classified by platform and area -> `digest.json`.
2. WRITE (the only model step, Haiku `claude-haiku-5-5`): a Haiku agent, the SDK when a key exists, or the template.
   Prompt: `scripts/release_notes_prompt.md`. Areas: `scripts/release_areas.json`.
3. APPLY: checks lengths and public-safety lint, trims whole bullets, sets TestFlight What to Test (ship only).
4. FLUSH (once per release): pending records -> `docs/release-state.json` and `docs/CHANGELOG.md` on a new local branch.
   It never pushes or merges; push and merge that branch yourself.

## Commands

```bash
python3 scripts/release_notes.py app-id
python3 scripts/release_notes.py gather --platform ios --commit <sha> [--since <sha>] [--build <build>]
python3 scripts/release_notes.py write  --digest <out>/digest.json --writer template
python3 scripts/release_notes.py apply  --platform ios --build <build> --notes <out>/notes.json --dry-run
python3 scripts/release_notes.py play   --commit <sha> [--since <sha>]        # Play text only
python3 scripts/release_notes.py record --platform ios --build <build> --commit <sha> --channel testflight
python3 scripts/release_notes.py flush                                       # once per release, local branch only
uv run -q --no-project --with pytest python -m pytest -q scripts/tests
```

The four `apple/scripts/testflight*.sh` scripts run `ship` in the background after an upload. `RELEASE_NOTES=0` turns it off.
`android/scripts/ship-play.sh` generates Play text when `--notes` is not given.

## Rules

- No base recorded for a platform and channel: pass `--since <sha>` on the first run. Never guess the base.
- `record` only after the upload is confirmed (for Play, after Play confirms it).
- App Store text is a draft. Only `--set-appstore --levi-go` (or `public --levi-go`) writes it, and only with Levi's go.
- Public text (App Store, Play production) passes the lint: no internal words, commit ids, `#` numbers or names.
- No emoji in TestFlight text.
- Never call App Store Connect or Google Play to test this. Dry runs use `gather`, `write --writer template` and `apply --dry-run`.
