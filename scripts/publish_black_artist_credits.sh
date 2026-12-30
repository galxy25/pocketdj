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
#   2. Sanity-check the fetched indexes (scripts/black_credits_index_gate.py): each must parse and hold at
#      least 90% of its song count at the last successful publish (or the committed copy, when there is no
#      state yet). A failed check publishes nothing and exits 2. --allow-index-shrink overrides it, by flag only.
#   3. Download the LIVE object (absent = 404 = first publish) into a temp file.
#   4. Run the builder with --out = that temp file, so its refusal guard compares against what is live.
#   5. Compare the normalized content (generatedAt ignored). Only when it differs: upload (no-cache,
#      application/json, same bucket as the nightly) and invalidate /black-artist-credits.json on PROD.
#   6. Record the fetched index counts as the new reference (the state file next to the lock).
#
# Lock: a kernel flock (fcntl) on the lock file, taken by a small Python launcher that then execs THIS script
# with the lock's descriptor kept open as fd 9. So the publishing process itself holds the lock, and it is the
# only one: every child it starts (git, aws, the builder, the timed wrapper) runs with fd 9 closed, so no child
# can keep the lock after the publisher dies. The kernel drops the flock when the publisher exits or is killed,
# so a crash can never wedge later publishes. Callers wait on the lock for at most BLACK_CREDITS_LOCK_WAIT
# seconds (default 1800) and then exit 1. Each caller publishes the master as it stands when it gets the lock,
# so a decision written before a call is always covered by a publish that starts after it.
#
# Timeouts: every git, aws and builder call runs through `timed`, which starts the command in its own process
# group and kills the whole group on timeout (macOS has no `timeout`): git fetch 120s, S3 300s, CloudFront
# 120s, builder 600s, with aws CLI connect and read timeouts. A timed-out call is a failure.
#
# Usage:
#   publish_black_artist_credits.sh [--dry-run] [--master PATH] [--public-dir DIR] [--allow-index-shrink]
#
#   --dry-run             build + compare only; print what WOULD be uploaded/invalidated; write nothing to S3 and take no lock.
#                         (It still reads the live object to compare.)
#   --master              artist-descent master (default: $ARTIST_DESCENT_MASTER or
#                         ~/.pocketdj/descent/pocketdj/data/artist-descent.json).
#   --public-dir          catalog indexes directory. Default: the fresh origin/main copy described above.
#   --allow-index-shrink  publish even when an index fails the size check. Deliberate, by flag only: the nightly
#                         and the decision trigger never pass it.
#
# Exit: 0 published or unchanged (or dry-run ok); 2 builder refused, index check failed, or no master;
#       1 S3/CloudFront/fetch failure, a timeout, or a lock wait that timed out.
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
STATE_FILE="$(dirname "$LOCK_FILE")/black-credits-publish-counts.json"   # the index counts at the last publish
INDEXES=(current-index.json apple-music-index.json digital-index.json)
LOCK_FD=9

DRY_RUN=0
LOCKED=0
ALLOW_INDEX_SHRINK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --master) MASTER="$2"; shift 2 ;;
    --public-dir) PUBLIC_DIR="$2"; shift 2 ;;
    --allow-index-shrink) ALLOW_INDEX_SHRINK=1; shift ;;
    --locked) LOCKED=1; shift ;;   # internal: the launcher below has taken the lock and exec'd us
    *) echo "publish_black_artist_credits: unknown argument: $1" >&2; exit 2 ;;
  esac
done

mkdir -p "$(dirname "$LOG")"
log() { echo "[publish-black-credits $(date -u +%FT%TZ)] $*" | tee -a "$LOG" >&2; }
LOCK_WAIT="${BLACK_CREDITS_LOCK_WAIT:-1800}"

# timed SECS CMD...: run CMD in its own process group with a wall-clock limit. On timeout the whole group is
# killed (so an ssh helper or any other grandchild goes too) and the exit status is 124. The lock descriptor is
# closed for the wrapper (9>&-) and, through close_fds, for CMD: no child of the publisher holds the lock.
# The wrapper also watches the publisher ($$, which stays the script's own pid inside $(...)): when the publisher
# is gone, or the wrapper itself is told to stop, the group is killed too. Otherwise an upload left behind by a
# killed publisher could land after a newer publish and put the older list back.
timed() {
  local secs="$1"; shift
  "$PY" -I -c '
import os, signal, subprocess, sys, time
secs = float(sys.argv[1]); publisher = int(sys.argv[2]); cmd = sys.argv[3:]
def stop(signum, frame):
    raise SystemExit(128 + signum)
for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
    signal.signal(s, stop)
def publisher_alive():
    try:
        os.kill(publisher, 0)
        return True
    except ProcessLookupError:
        return False
parent = os.getppid()
if not publisher_alive():
    sys.exit(125)
deadline = time.monotonic() + secs
p = subprocess.Popen(cmd, start_new_session=True)
done = False
try:
    while True:
        try:
            rc = p.wait(timeout=max(0.0, min(0.5, deadline - time.monotonic())))
            done = True
            break
        except subprocess.TimeoutExpired:
            pass
        if time.monotonic() >= deadline:
            sys.stderr.write("publish_black_artist_credits: timed out after %ss: %s\n" % (sys.argv[1], cmd[0]))
            sys.exit(124)
        if os.getppid() != parent or not publisher_alive():
            sys.exit(125)
finally:
    if not done:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        p.wait()
sys.exit(rc)' "$secs" "$$" "$@" 9>&-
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

# Size check (see black_credits_index_gate.py). $1 = fetched indexes. Nothing is published on failure.
gate_indexes() {
  local src="$1"
  # The gate falls back to the committed copy in this clone when the state file is missing or damaged. It is
  # always handed over, so only the gate decides whether the state file is usable.
  mkdir -p "$TMP/committed"
  for f in "${INDEXES[@]}"; do
    timed 60 "$GIT" -C "$REPO" show "HEAD:public/$f" > "$TMP/committed/$f" 2>/dev/null || rm -f "$TMP/committed/$f"
  done
  local shrink_args=()
  [ "$ALLOW_INDEX_SHRINK" = 1 ] && shrink_args=(--allow-shrink)
  timed 60 "$PY" -I "$SELF_DIR/black_credits_index_gate.py" check --src "$src" --state "$STATE_FILE" \
    --reference "$TMP/committed" ${shrink_args[@]+"${shrink_args[@]}"} >>"$LOG" 2>&1
}

# ONE publish against the master as it is now. Returns 0 published-or-unchanged, 2 refused, 1 failure.
publish_once() {
  local TMP LIVE OUT SRC HAVE_LIVE=0 err build_rc credits f
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/black-credits-publish.XXXXXX")"
  LIVE="$TMP/live.json"; OUT="$TMP/out.json"

  if [ ! -f "$MASTER" ]; then log "no descent master at $MASTER — nothing to publish"; rm -rf "$TMP"; return 2; fi

  if [ -n "$PUBLIC_DIR" ]; then
    SRC="$PUBLIC_DIR"
  else
    SRC="$TMP/public"
    if ! fetch_indexes "$SRC"; then rm -rf "$TMP"; return 1; fi
  fi

  # 1. The index sanity check. A truncated or emptied index publishes nothing.
  if ! gate_indexes "$SRC"; then
    log "✗ index check failed — nothing published (see the lines above); exit 2"
    rm -rf "$TMP"; return 2
  fi

  # 2. The live object (the base for the builder's removal guard and idempotence). 404 = absent.
  if err="$(timed 300 aws s3 cp "s3://$BUCKET/$KEY" "$LIVE" --profile "$PROFILE" --only-show-errors \
              --cli-connect-timeout 30 --cli-read-timeout 120 2>&1)"; then
    HAVE_LIVE=1
  elif echo "$err" | grep -qE 'NoSuchKey|404|Not Found'; then
    HAVE_LIVE=0
  else
    log "✗ could not read the live object s3://$BUCKET/$KEY — not publishing: $err"
    rm -rf "$TMP"; return 1
  fi

  # 3. Build from the master into the temp copy of the live file.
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

  # 4. Compare the normalized content. Equal = the live object already says this.
  if [ "$HAVE_LIVE" = 1 ] && [ "$(norm "$LIVE")" = "$(norm "$OUT")" ]; then
    log "unchanged — live $KEY already matches the master"
    if [ "$DRY_RUN" != 1 ]; then record_state "$SRC"; fi   # a dry run never moves the size-check reference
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
  record_state "$SRC"
  rm -rf "$TMP"
  return 0
}

# Remember the index counts that were just published, as the reference for the next size check. Written
# atomically; a failure here is logged but does not undo a publish that already went out.
record_state() {
  if ! timed 60 "$PY" -I "$SELF_DIR/black_credits_index_gate.py" record --src "$1" --state "$STATE_FILE" >>"$LOG" 2>&1; then
    log "⚠ could not record the index counts in $STATE_FILE (the next size check uses the older reference)"
  fi
}

if [ "$DRY_RUN" = 1 ]; then
  rc=0; publish_once || rc=$?; exit "$rc"
fi

SHRINK_FLAG=""
[ "$ALLOW_INDEX_SHRINK" = 1 ] && SHRINK_FLAG="--allow-index-shrink"
if [ "$LOCKED" != 1 ]; then
  # Launcher: this Python process takes the kernel lock (waiting at most LOCK_WAIT seconds), keeps the lock's
  # descriptor open as fd 9 and execs this script in the same process. The publisher is then the lock holder.
  mkdir -p "$(dirname "$LOCK_FILE")"
  log "waiting for the publish lock (a publish already running holds it)"
  exec "$PY" -I -c '
import fcntl, os, sys, time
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
if fd != 9:
    os.dup2(fd, 9, inheritable=True)   # the lock descriptor survives the exec, for this process only
    os.close(fd)
os.execv(child[0], child)' "$LOCK_FILE" "$LOCK_WAIT" /bin/bash "$SELF" --locked --master "$MASTER" \
    ${PUBLIC_DIR:+--public-dir "$PUBLIC_DIR"} ${SHRINK_FLAG:+$SHRINK_FLAG}
fi

log "publish lock held: publishing the master as it stands now"
rc=0; publish_once || rc=$?
exit "$rc"
