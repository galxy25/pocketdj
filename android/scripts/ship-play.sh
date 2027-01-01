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
#
# Release notes: only an explicit --notes is sent to the website (latest.json is public). Generated notes are printed
# and saved to OUT_DIR/play-notes.txt for a person to paste into Play Console. Nothing generated is published.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR=""
NOTES=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes) NOTES="$2"; shift 2 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) OUT_DIR="$1"; shift ;;
  esac
done
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/../build/release-out}"
# Absolute, so a relative OUT_DIR works from any directory (the notes step changes into the repo root).
case "$OUT_DIR" in /*) ;; *) OUT_DIR="$PWD/$OUT_DIR" ;; esac
# The version code and name are chosen here (same defaults as release-aab.sh) so the notes and the record command use
# the same build.
VERSION_CODE="${VERSION_CODE:-$(date +%s)}"
VERSION_NAME="${VERSION_NAME:-1.0.0}"
export VERSION_CODE VERSION_NAME

"$SCRIPT_DIR/release-aab.sh" "$OUT_DIR"

GEN_NOTES="$OUT_DIR/play-notes.txt"
if [[ -z "$NOTES" && "${RELEASE_NOTES:-1}" != "0" ]]; then
  (cd "$REPO_DIR" && python3 scripts/release_notes.py base --platform android --channel play-internal) || true
  rm -f "$GEN_NOTES"
  if (cd "$REPO_DIR" && python3 scripts/release_notes.py play --commit HEAD --channel play-internal --build "$VERSION_CODE" --version "$VERSION_NAME" \
        > "$GEN_NOTES" 2>>"${TMPDIR:-/tmp}/pocketdj-play-notes.log"); then
    echo "==> Play release notes (generated, NOT published to the website; paste into Play Console if wanted): $GEN_NOTES"
    cat "$GEN_NOTES"
  else
    rm -f "$GEN_NOTES"
    echo "WARNING: Play release notes were not generated (see ${TMPDIR:-/tmp}/pocketdj-play-notes.log). Play text is written by hand this time."
  fi
  echo "----"
fi

if [[ -n "$NOTES" ]]; then
  POCKETDJ_ENV=green "$SCRIPT_DIR/publish-apk.sh" "$OUT_DIR" --notes "$NOTES"
else
  POCKETDJ_ENV=green "$SCRIPT_DIR/publish-apk.sh" "$OUT_DIR"
fi

AAB="$(ls -t "$OUT_DIR"/PocketDJ-*-*.aab | head -1)"
echo "==> Website updated: $(curl -s https://pocket-dj.com/android/latest.json | tr -d '\n' | head -c 160)"
echo "==> Upload to Play Console: $AAB"
echo "==> After Play confirms the upload: python3 scripts/release_notes.py record --platform android --build $VERSION_CODE --version $VERSION_NAME --commit $(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo HEAD) --channel play-internal"
echo "==> Shipped"
