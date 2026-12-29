#!/usr/bin/env bash
# Publish black-artist-credits.json to the PROD web bucket + CloudFront invalidation, the moment
# the descent master decides something. The apps read this file (offline-first, FORCE_NETWORK on Android,
# conditional GET on Apple) and reload it on foreground and when a new list lands, so a decision reaches
# them in minutes instead of waiting for the nightly.
#
# The nightly (scripts/streaming-links-nightly.sh stage 1b) rebuilds the same file every night and calls
# THIS script at its end, so the nightly and a decision publish never write the object from two places.
# scripts/deploy.sh never uploads it (it is excluded from both syncs and from --delete).
#
# Flow (one publish, under the single publish lock):
#   1. Build the catalog source from a FRESH origin/main: the three public indexes are read from the git
#      object store (`git show origin/main:public/…` after `git fetch`), never from the working tree. A
#      stale or dirty checkout cannot drop artists. (--public-dir overrides this for tests and manual use.)
#   2. Download the LIVE object (absent = 404 = first publish) into a temp file.
#   3. Run the builder with --out = that temp file, so its refusal guard compares against what is live.
#      The builder refuses any credit the live file has that no master decision changed since it was
#      generated, unless --allow-removals.
#   4. Compare the normalized content (generatedAt ignored). Only when it differs: upload (no-cache,
#      application/json, same bucket as the nightly) and invalidate /black-artist-credits.json on PROD.
#
# Lock: a kernel flock (fcntl) on the lock file, held by a small Python launcher for its whole life. The
# launcher runs this script as a CHILD process that never receives the lock's file descriptor, so no git, aws
# or builder process can keep the lock alive after the launcher is gone. The kernel drops the flock when the
# launcher exits or is killed, so a crash can never wedge later publishes. Callers queue on the lock (waiting at
# most BLACK_CREDITS_LOCK_WAIT seconds, default 1800) and each one publishes the master as it stands when it
# gets the lock, so a decision written before a call is always covered by a publish that starts after it.
#
# Timeouts: every git, aws and builder call runs under a Python subprocess timeout (macOS has no `timeout`):
# git fetch 120s, aws reads 300s, CloudFront 120s, builder 600s. A timed-out call counts as a failure.
#
# Usage:
#   publish_black_artist_credits.sh [--dry-run] [--master PATH] [--public-dir DIR]
#
#   --dry-run     build + compare only; print what WOULD be uploaded/invalidated; write nothing to S3 and take no lock.
#                 (It still reads the live object to compare.)
#   --master      artist-descent master (default: $ARTIST_DESCENT_MASTER or
#                 ~/.pocketdj/descent/pocketdj/data/artist-descent.json).
#   --public-dir  catalog indexes directory. Default: the fresh origin/main copy described above.
#
# Exit: 0 published or unchanged (or dry-run ok); 2 builder refused or no master; 1 S3/CloudFront/fetch failure,
# a timeout, or a lock wait that timed out.
#
# Env: POCKETDJ_ENV (green|blue, default green) and AWS_PROFILE select the account, exactly as the nightly
# does via scripts/lib/aws-env.sh. Never prints credential values.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/aws-env.sh"   # PDJ_* fallbacks for POCKETDJ_ENV (default green)

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SELF_DIR="$(cd "$(dirname "$SELF")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
PY="${POCKETDJ_PYTHON:-python3}"
export PYTHONDONTWRITEBYTECODE=1   # the builder execs artist_descent.py; never leave a __pycache__ in the writer clone
GIT="${POCKETDJ_GIT:-git}"
PROFILE="${AWS_PROFILE:-$PDJ_PROFILE}"
BUCKET="$PDJ_PROD_WEB_BUCKET"
CF_PROD="$PDJ_CF_PROD"
KEY="black-artist-credits.json"
MASTER="${ARTIST_DESCENT_MASTER:-$HOME/.pocketdj/descent/pocketdj/data/artist-descent.json}"
PUBLIC_DIR=""
LOG="${BLACK_CREDITS_PUBLISH_LOG:-$HOME/.pocketdj/black-credits-publish.log}"
LOCK_FILE="${BLACK_CREDITS_PUBLISH_LOCK:-$HOME/.pocketdj/black-credits-publish.flock}"
INDEXES=(current-index.json apple-music-index.json digital-index.json)

DRY_RUN=0
LOCKED=0
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --master) MASTER="$2"; shift 2 ;;
    --public-dir) PUBLIC_DIR="$2"; shift 2 ;;
    --locked) LOCKED=1; shift ;;   # internal: the lock is already held by the launcher below
    *) echo "publish_black_artist_credits: unknown argument: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$(dirname "$LOG")"
log() { echo "[publish-black-credits $(date -u +%FT%TZ)] $*" | tee -a "$LOG" >&2; }
LOCK_WAIT="${BLACK_CREDITS_LOCK_WAIT:-1800}"

# timed SECS CMD...: run CMD with a wall-clock limit (Python's subprocess timeout; no `timeout` on macOS).
# Exit 124 when the limit is hit. stdout and stderr pass through unchanged.
timed() {
  local secs="$1"; shift
  "$PY" -I -c '
import subprocess, sys
secs = float(sys.argv[1]); cmd = sys.argv[2:]
try:
    p = subprocess.run(cmd, timeout=secs)
except subprocess.TimeoutExpired:
    sys.stderr.write("publish_black_artist_credits: timed out after %ss: %s\n" % (sys.argv[1], cmd[0]))
    sys.exit(124)
sys.exit(p.returncode)' "$secs" "$@"
}

# Normalized JSON for comparison: generatedAt is ignored, keys sorted.
norm() {
  "$PY" -I -c '
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
if isinstance(d,dict): d.pop("generatedAt",None)
print(json.dumps(d,sort_keys=True,ensure_ascii=False))' "$1"
}

# Fill $1 with the three catalog indexes from origin/main (fresh fetch). Returns 1 when any is missing.
fetch_indexes() {
  local dest="$1" f
  if ! GIT_TERMINAL_PROMPT=0 timed 120 "$GIT" -C "$REPO" fetch --quiet origin main >>"$LOG" 2>&1; then
    log "✗ could not fetch origin/main — not publishing from a stale checkout"; return 1
  fi
  mkdir -p "$dest"
  for f in "${INDEXES[@]}"; do
    if ! timed 60 "$GIT" -C "$REPO" show "origin/main:public/$f" > "$dest/$f" 2>>"$LOG" || [ ! -s "$dest/$f" ]; then
      log "✗ origin/main has no public/$f — not publishing"; return 1
    fi
  done
}

# ONE publish against the master as it is now. Returns 0 published-or-unchanged, 2 builder refused, 1 failure.
publish_once() {
  local TMP LIVE OUT SRC HAVE_LIVE=0 err build_rc credits
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/black-credits-publish.XXXXXX")"
  LIVE="$TMP/live.json"; OUT="$TMP/out.json"

  if [ ! -f "$MASTER" ]; then log "no descent master at $MASTER — nothing to publish"; rm -rf "$TMP"; return 2; fi

  if [ -n "$PUBLIC_DIR" ]; then
    SRC="$PUBLIC_DIR"
  else
    SRC="$TMP/public"
    if ! fetch_indexes "$SRC"; then rm -rf "$TMP"; return 1; fi
  fi

  # 1. The live object (the base for the builder's removal guard and idempotence). 404 = absent.
  if err="$(timed 300 aws s3 cp "s3://$BUCKET/$KEY" "$LIVE" --profile "$PROFILE" --only-show-errors \
              --cli-connect-timeout 30 --cli-read-timeout 120 2>&1)"; then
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
  timed 600 "$PY" -I "$SELF_DIR/build_black_artist_credits.py" --apply --master "$MASTER" \
    --public-dir "$SRC" --out "$OUT" >>"$LOG" 2>&1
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
  if ! timed 300 aws s3 cp "$OUT" "s3://$BUCKET/$KEY" --profile "$PROFILE" \
        --content-type application/json --cache-control no-cache --only-show-errors \
        --cli-connect-timeout 30 --cli-read-timeout 120 >>"$LOG" 2>&1; then
    log "✗ upload failed"
    rm -rf "$TMP"; return 1
  fi
  if ! timed 120 aws cloudfront create-invalidation --distribution-id "$CF_PROD" --paths "/$KEY" \
        --profile "$PROFILE" --cli-connect-timeout 30 --cli-read-timeout 60 >/dev/null 2>>"$LOG"; then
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

if [ "$LOCKED" != 1 ]; then
  # Launcher: this Python process takes the kernel lock (waiting at most LOCK_WAIT seconds), then runs this
  # script as a child WITHOUT the lock's descriptor (close_fds). The child cannot hold the lock open, and the
  # lock is released the moment this launcher exits or is killed.
  mkdir -p "$(dirname "$LOCK_FILE")"
  log "waiting for the publish lock (a publish already running holds it)"
  set +e
  "$PY" -I -c '
import fcntl, os, subprocess, sys, time
lock, wait, child = sys.argv[1], float(sys.argv[2]), sys.argv[3:]
fd = os.open(lock, os.O_CREAT | os.O_RDWR, 0o644)   # non-inheritable (PEP 446)
deadline = time.monotonic() + wait
while True:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            sys.stderr.write("publish_black_artist_credits: gave up waiting %ss for the publish lock\n" % wait)
            sys.exit(1)
        time.sleep(0.2)
rc = subprocess.call(child, close_fds=True)
sys.exit(rc)' "$LOCK_FILE" "$LOCK_WAIT" /bin/bash "$SELF" --locked --master "$MASTER" \
    ${PUBLIC_DIR:+--public-dir "$PUBLIC_DIR"}
  rc=$?
  set -e
  exit "$rc"
fi

log "publish lock held: publishing the master as it stands now"
rc=0; publish_once || rc=$?
exit "$rc"
