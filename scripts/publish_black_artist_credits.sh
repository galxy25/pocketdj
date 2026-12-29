#!/usr/bin/env bash
# Publish public/black-artist-credits.json to the PROD web bucket + CloudFront invalidation, the moment
# the descent master decides something. The apps read this file (offline-first, conditional GET) and
# reload it on foreground, so a decision reaches them in minutes instead of waiting for the nightly.
#
# The nightly (scripts/streaming-links-nightly.sh stage 1b + publish loop) remains the BACKSTOP: it
# rebuilds the same file every night and ships it if this script failed or was skipped.
#
# Flow: download the LIVE object (if any) into a temp file → run the builder with --out = that temp
# file (so the builder's shrink guard and idempotence compare against what is actually live) → compare
# the normalized content (generatedAt ignored) → only when it differs: upload (no-cache,
# application/json, same bucket as the nightly) and invalidate /black-artist-credits.json on PROD.
#
# Usage:
#   publish_black_artist_credits.sh [--dry-run] [--master PATH] [--public-dir DIR]
#
#   --dry-run     build + compare only; print what WOULD be uploaded/invalidated; write nothing to S3.
#                 (It still reads the live object to compare.)
#   --master      artist-descent master (default: $ARTIST_DESCENT_MASTER or
#                 ~/.pocketdj/descent/pocketdj/data/artist-descent.json).
#   --public-dir  catalog indexes directory (default: <this repo>/public).
#
# Env: POCKETDJ_ENV (green|blue, default green) and AWS_PROFILE select the account, exactly as the nightly
# does via scripts/lib/aws-env.sh. Never prints credential values.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/aws-env.sh"   # PDJ_* fallbacks for POCKETDJ_ENV (default green)

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
PY="${POCKETDJ_PYTHON:-python3}"
export PYTHONDONTWRITEBYTECODE=1   # the builder execs artist_descent.py; never leave a __pycache__ in the writer clone
PROFILE="${AWS_PROFILE:-$PDJ_PROFILE}"
BUCKET="$PDJ_PROD_WEB_BUCKET"
CF_PROD="$PDJ_CF_PROD"
KEY="black-artist-credits.json"
MASTER="${ARTIST_DESCENT_MASTER:-$HOME/.pocketdj/descent/pocketdj/data/artist-descent.json}"
PUBLIC_DIR="$REPO/public"
LOG="${BLACK_CREDITS_PUBLISH_LOG:-$HOME/.pocketdj/black-credits-publish.log}"
LOCK_DIR="${BLACK_CREDITS_PUBLISH_LOCK:-$HOME/.pocketdj/black-credits-publish.lock}"
REQ_FILE="${BLACK_CREDITS_PUBLISH_REQ:-$HOME/.pocketdj/black-credits-publish.requested}"

DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --master) MASTER="$2"; shift 2 ;;
    --public-dir) PUBLIC_DIR="$2"; shift 2 ;;
    *) echo "publish_black_artist_credits: unknown argument: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$(dirname "$LOG")"
log() { echo "[publish-black-credits $(date -u +%FT%TZ)] $*" | tee -a "$LOG" >&2; }

# Normalized JSON for comparison: generatedAt is ignored, keys sorted.
norm() {
  "$PY" -I -c '
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
if isinstance(d,dict): d.pop("generatedAt",None)
print(json.dumps(d,sort_keys=True,ensure_ascii=False))' "$1"
}

# ONE publish against the master as it is now. Returns 0 published-or-unchanged, 2 builder refused, 1 S3/CF failure.
publish_once() {
  local TMP LIVE OUT HAVE_LIVE=0 err build_rc credits
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/black-credits-publish.XXXXXX")"
  LIVE="$TMP/live.json"; OUT="$TMP/out.json"

  if [ ! -f "$MASTER" ]; then log "no descent master at $MASTER — nothing to publish"; rm -rf "$TMP"; return 2; fi

  # 1. The live object (the base for the builder's shrink guard and idempotence). 404 = absent.
  if err="$(aws s3 cp "s3://$BUCKET/$KEY" "$LIVE" --profile "$PROFILE" --only-show-errors 2>&1)"; then
    HAVE_LIVE=1
  elif echo "$err" | grep -qE 'NoSuchKey|404|Not Found'; then
    HAVE_LIVE=0
  else
    log "✗ could not read the live object s3://$BUCKET/$KEY — not publishing: $err"
    rm -rf "$TMP"; return 1
  fi

  # 2. Build from the master into the temp copy of the live file.
  if [ "$HAVE_LIVE" = 1 ]; then cp "$LIVE" "$OUT"; fi
  set +e
  "$PY" -I "$SELF_DIR/build_black_artist_credits.py" --apply --master "$MASTER" \
    --public-dir "$PUBLIC_DIR" --out "$OUT" >>"$LOG" 2>&1
  build_rc=$?
  set -e
  if [ "$build_rc" -ne 0 ]; then
    log "✗ builder refused (exit $build_rc) — nothing published; see the builder message above in this log"
    rm -rf "$TMP"; return 2
  fi

  # 3. Compare the normalized content. Equal = the live object already says this.
  if [ "$HAVE_LIVE" = 1 ] && [ "$(norm "$LIVE")" = "$(norm "$OUT")" ]; then
    log "unchanged — live $KEY already matches the master"
    rm -rf "$TMP"; return 0
  fi

  credits="$("$PY" -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["credits"]))' "$OUT")"
  if [ "$DRY_RUN" = 1 ]; then
    log "DRY-RUN: would publish $KEY ($credits credits, live=$([ "$HAVE_LIVE" = 1 ] && echo present || echo absent)) → s3://$BUCKET/$KEY [prod] and invalidate /$KEY on $CF_PROD"
    rm -rf "$TMP"; return 0
  fi

  log "publishing $KEY ($credits credits) → s3://$BUCKET/$KEY"
  if ! aws s3 cp "$OUT" "s3://$BUCKET/$KEY" --profile "$PROFILE" \
        --content-type application/json --cache-control no-cache --only-show-errors >>"$LOG" 2>&1; then
    log "✗ upload failed"
    rm -rf "$TMP"; return 1
  fi
  if ! aws cloudfront create-invalidation --distribution-id "$CF_PROD" --paths "/$KEY" \
        --profile "$PROFILE" >/dev/null 2>>"$LOG"; then
    log "⚠ uploaded, but CloudFront invalidation failed (the object still expires within its no-cache window)"
    rm -rf "$TMP"; return 1
  fi
  log "shipped $KEY ($credits credits)."
  rm -rf "$TMP"
  return 0
}

if [ "$DRY_RUN" = 1 ]; then
  rc=0; publish_once || rc=$?; exit "$rc"
fi

# Only the lock holder deletes the lock. A stale pid (holder died) is taken over.
trap 'if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then rm -rf "$LOCK_DIR"; fi' EXIT

# Ask first, then try the lock: a holder that releases after our failed mkdir must see this request.
touch "$REQ_FILE"
while :; do
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ > "$LOCK_DIR/pid"
    rc=0
    while :; do
      rm -f "$REQ_FILE"          # cleared BEFORE the master is read: a request after this point re-runs
      rc=0; publish_once || rc=$?
      [ -e "$REQ_FILE" ] || break
      log "a newer decision landed while publishing: publishing again"
    done
    rm -rf "$LOCK_DIR"
    # A request that landed in the release window is not stranded: take the lock again and publish it.
    [ -e "$REQ_FILE" ] || exit "$rc"
    continue
  fi
  pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then rm -rf "$LOCK_DIR"; continue; fi
  log "a publish is already running (pid ${pid:-?}): queued; it republishes the latest master before it releases"
  exit 0
done
