#!/usr/bin/env bash
# The ONE command for a Google Play release: build + verify, then publish the identical build as
# the sideload APK on pocket-dj.com, so the website never lags Play.
#
#   android/scripts/ship-play.sh [--notes "release notes"] [OUT_DIR]
#
# 1. release-aab.sh       -> signed AAB (upload to Play Console) + universal APK + SHA256SUMS
# 2. publish-apk.sh       -> pocket-dj.com/android/{PocketDJ-<ver>-<code>.apk,PocketDJ.apk,latest.json}
# Then upload the printed .aab in Play Console. Publishing first is deliberate: the APK is the same
# signed build Play will serve, so sideloaders get it immediately and Play users after review.
# GREEN only (publish-apk.sh enforces it). Set PLAY_URL once the Play listing is live.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR=""
NOTES=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes) NOTES="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) OUT_DIR="$1"; shift ;;
  esac
done
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../build/release-out}"

"$SCRIPT_DIR/release-aab.sh" "$OUT_DIR"

# Play release notes: without --notes, the text is generated from git (scripts/release_notes.py play). It never fails the
# build: if it cannot be made (no base yet, RELEASE_NOTES=0, any error), the publish runs without notes, as before.
if [[ -z "$NOTES" && "${RELEASE_NOTES:-1}" != "0" ]]; then
  NOTES="$(cd "$SCRIPT_DIR/../.." && python3 scripts/release_notes.py play --commit HEAD --channel play-internal 2>>"${TMPDIR:-/tmp}/pocketdj-play-notes.log" || true)"
  [[ -n "$NOTES" ]] && echo "==> Play release notes generated (${#NOTES} chars); pass --notes to override" || echo "==> Play release notes not generated (see ${TMPDIR:-/tmp}/pocketdj-play-notes.log)"
fi
if [[ -n "$NOTES" ]]; then
  POCKETDJ_ENV=green "$SCRIPT_DIR/publish-apk.sh" "$OUT_DIR" --notes "$NOTES"
else
  POCKETDJ_ENV=green "$SCRIPT_DIR/publish-apk.sh" "$OUT_DIR"
fi

AAB="$(ls -t "$OUT_DIR"/PocketDJ-*-*.aab | head -1)"
echo "==> Website updated: $(curl -s https://pocket-dj.com/android/latest.json | tr -d '\n' | head -c 160)"
echo "==> Upload to Play Console: $AAB"
echo "==> After Play confirms the upload: python3 scripts/release_notes.py record --platform android --build <versionCode> --commit $(git -C "$SCRIPT_DIR/../.." rev-parse HEAD 2>/dev/null || echo HEAD) --channel play-internal"
echo "==> Shipped"
