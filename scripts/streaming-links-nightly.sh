#!/usr/bin/env bash
# PocketDJ "streaming links" nightly backfill (F3 "Sharing") — derive each song/album's Apple
# Music deep-link from its appleMusicId, then browser-resolve a nightly BATCH of Spotify +
# YouTube canonical links, fold both into the catalog indexes, and ship.
#
# Sibling of scripts/digital-sync-nightly.sh — same robustness skeleton: a dedicated always-on-
# main clone, single-instance lock, GitHub-commit-BEFORE-S3 ordering, and a normalized-hash
# change gate. The "work" here is: (1) fold-apple-music-links (free, id-derived), (2) an
# INCREMENTAL, resumable headless-Chromium resolve of the next $BATCH un-resolved songs into a
# PERSISTENT ndjson cache that lives OUTSIDE the reset --hard'd clone, (3) fold-streaming-links.
#
# Runs at 06:00 — one hour after the 05:00 digital-sync-nightly (and two after the 04:00 Apple
# Music nightly) so they never contend for the git clone lock or the deploy pipeline.
#
# The full ~94k-song catalog resolves at ~14 songs/min, so a single night can only chip away a
# batch; the resumable cache means each night continues where the last stopped and the catalog
# fills in over ~1-2 weeks of nightly runs (or a one-shot manual full run — see the note in
# scripts/install-streaming-links-nightly.sh).
#
# Overridable for tests/dry-run:
#   POCKETDJ_LINK_INDEXES  — comma list of --index specs to resolve (default "apple-music").
#   POCKETDJ_LINK_BATCH    — songs to resolve per index per night (default 800; ~1h).
#   POCKETDJ_LINK_SERVICES — services to resolve (default "spotify,youtube").
#   POCKETDJ_LINK_CACHE    — persistent ndjson cache path (default ~/.pocketdj/streaming-links/links-cache.ndjson).
#   POCKETDJ_NIGHTLY_CLONE_DIR — sync-clone path; set EMPTY to run in-place.
#   POCKETDJ_NIGHTLY_REPO / _ORIGIN — repo + clone URL (default: this script's repo).
#   POCKETDJ_NODE_CMD / POCKETDJ_GIT_CMD — shim the tools.
#   --dry-run — print every mutating step WITHOUT cloning/resolving/committing/publishing.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/aws-env.sh"   # PDJ_* fallbacks for POCKETDJ_ENV (default blue)
# The Python builders (build_black_artist_credits.py, build-rec-features etc.) must not leave a
# __pycache__/ in the sync clone: an untracked dir made the "working tree dirty" guard skip every
# night from 12-14. Belt (this export) + braces (__pycache__/ in .gitignore).
export PYTHONDONTWRITEBYTECODE=1

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="${POCKETDJ_NIGHTLY_REPO:-$(cd "$SELF_DIR/.." && pwd)}"
NODE="${POCKETDJ_NODE_CMD:-node}"
GIT="${POCKETDJ_GIT_CMD:-git}"
LOG="${POCKETDJ_NIGHTLY_LOG:-$HOME/.pocketdj/streaming-links-nightly.log}"
STATE_DIR="$HOME/.pocketdj/streaming-links"
CACHE="${POCKETDJ_LINK_CACHE:-$STATE_DIR/links-cache.ndjson}"
LINK_INDEXES="${POCKETDJ_LINK_INDEXES:-apple-music}"
LINK_BATCH="${POCKETDJ_LINK_BATCH:-800}"
LINK_SERVICES="${POCKETDJ_LINK_SERVICES:-spotify,youtube}"
PROFILE="${AWS_PROFILE:-$PDJ_PROFILE}"
# Per-index CDN home (mirrors deploy.sh:77-78): vinyl + Apple Music → PROD, My Digital → DEV.
CF_DEV="$PDJ_CF_DEV"
CF_PROD="$PDJ_CF_PROD"
# The published documents this pipeline can touch: the three catalog indexes plus the
# recommendation-engine feature file DERIVED from them (stage 4) — the rec Lambda scores
# against the CDN copy, so every index change must carry the derived file with it or the
# engine drifts against a stale snapshot.
# black-artist-credits.json: the "Black artists only" switch's list of exact Black artist credits, built
# from the PocketDJ descent master after the folds (stage 1b). Published with current-index (PROD).
PUBLISH_INDEXES=("public/current-index.json" "public/apple-music-index.json" "public/digital-index.json" "public/rec-features.json" "public/black-artist-credits.json")
DESCENT_MASTER="${ARTIST_DESCENT_MASTER:-$HOME/.pocketdj/descent/pocketdj/data/artist-descent.json}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1
mkdir -p "$(dirname "$LOG")"
log() { echo "[streaming-links-nightly $(date -u +%FT%TZ)] $*" | tee -a "$LOG"; }
run() { if [ "$DRY_RUN" = 1 ]; then echo "DRYRUN: $*" | tee -a "$LOG"; else "$@"; fi; }

# Normalized index hash — IGNORES manifest.generatedAt AND a root-level generatedAt
# (rec-features.json stamps the latter), so an unchanged document compares equal
# night-to-night. Prints "ERR" on a missing/corrupt file (never a false match).
norm_hash() {
  "$NODE" -e '
    const fs=require("fs"),crypto=require("crypto");
    try{const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
      if(j&&j.manifest)delete j.manifest.generatedAt;
      if(j)delete j.generatedAt;
      process.stdout.write(crypto.createHash("sha256").update(JSON.stringify(j)).digest("hex"));
    }catch(e){process.stdout.write("ERR")}' "$1"
}
# Which env's bucket/distribution serves a given index basename. rec-features.json is PROD:
# the rec-engine Lambda's FEATURES_URL points at the prod CloudFront (see
# scripts/lambda/rec-engine/deploy.sh).
index_env() {
  case "$(basename "$1")" in
    current-index.json|apple-music-index.json|rec-features.json|black-artist-credits.json) echo prod ;;
    digital-index.json) echo dev ;;
    *) echo "" ;;
  esac
}

# Single-instance lock (mkdir is atomic; macOS has no flock).
LOCK_DIR="$STATE_DIR/.sync.lock"
acquire_lock() {
  mkdir -p "$STATE_DIR"
  if mkdir "$LOCK_DIR" 2>/dev/null; then echo $$ > "$LOCK_DIR/pid"; return 0; fi
  local pid; pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ "$pid" = "$$" ]; then return 0; fi
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 1; fi
  rm -rf "$LOCK_DIR" && mkdir "$LOCK_DIR" 2>/dev/null && echo $$ > "$LOCK_DIR/pid"
}
# Exit status of the whole run. A failure anywhere (a stage, the black-artist build, a publish) makes it non-zero,
# but only AFTER the rest of the run has finished: the black-artist credits publish is always attempted (see
# ship_black_credits, which runs from the EXIT trap so every exit path reaches it).
NIGHTLY_RC=0
BLACK_SHIPPED=0
# Set only when the script reaches a deliberate end: the normal last line, or one of the skip exits below. Any
# other exit (a crash, an unbound variable on bash 3.2, a stray failure) leaves it 0, and cleanup then reports
# failure instead of letting the run look successful.
NIGHTLY_DONE=0

# Publish the black-artist credits list via the publish script (shared lock, fresh origin/main). Runs on EVERY
# run, whether or not any index changed and whether or not an earlier stage failed: the publish builds from the
# master itself, so it does not depend on what this run did. Once per run.
ship_black_credits() {
  if [ "$DRY_RUN" = 1 ]; then return 0; fi
  if [ "$BLACK_SHIPPED" = 1 ]; then return 0; fi
  BLACK_SHIPPED=1
  if [ ! -f "$DESCENT_MASTER" ]; then
    log "⚠ no descent master here — black-artist credits not published"
    return 0
  fi
  log "publishing black-artist credits via the publish script (shared lock)"
  if ! "$REPO/scripts/publish_black_artist_credits.sh" --master "$DESCENT_MASTER" 2>&1 | tee -a "$LOG"; then
    log "⚠ black-artist credits publish failed — the live list is unchanged; this run exits non-zero (fix the cause, then rerun scripts/publish_black_artist_credits.sh)"
    NIGHTLY_RC=1
  fi
}

cleanup() {
  local rc=$?
  ship_black_credits
  if [ "$NIGHTLY_DONE" != 1 ] && [ "$rc" = 0 ]; then
    log "⚠ the run ended before its normal end — exiting non-zero"
    rc=1
  fi
  if [ "$NIGHTLY_RC" != 0 ] && [ "$rc" = 0 ]; then rc="$NIGHTLY_RC"; fi
  if [ -n "${TMP:-}" ]; then rm -rf "$TMP"; fi
  if [ "$(cat "$LOCK_DIR/pid" 2>/dev/null || true)" = "$$" ]; then rm -rf "$LOCK_DIR"; fi
  exit "$rc"
}
if [ "$DRY_RUN" != 1 ]; then
  acquire_lock || { log "another streaming-links run holds the lock (pid $(cat "$LOCK_DIR/pid" 2>/dev/null || echo '?')) — skipping"; exit 0; }
fi
trap cleanup EXIT

# ---- clone-mode bootstrap ---------------------------------------------------------
# Sync a dedicated clone to origin/main and re-exec the CLONE's copy, so the running code is
# always fresh main regardless of the dev checkout's branch. The PERSISTENT link cache lives
# under $STATE_DIR (outside the clone), so a reset --hard never discards resolved links.
CLONE_DIR="${POCKETDJ_NIGHTLY_CLONE_DIR-$HOME/.pocketdj/streaming-links-clone}"
if [ -n "$CLONE_DIR" ] && [ "${POCKETDJ_NIGHTLY_IN_CLONE:-0}" != "1" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    log "(dry-run) would sync clone $CLONE_DIR and re-exec from it — continuing in-place"
  else
    ORIGIN="${POCKETDJ_NIGHTLY_ORIGIN:-$("$GIT" -C "$REPO" remote get-url origin)}"
    if [ -d "$CLONE_DIR/.git" ] && ! { "$GIT" -C "$CLONE_DIR" rev-parse --git-dir >/dev/null 2>&1 && [ -f "$CLONE_DIR/scripts/streaming-links-nightly.sh" ]; }; then
      log "⚠ sync clone unhealthy — re-cloning"; rm -rf "$CLONE_DIR"
    fi
    if [ ! -d "$CLONE_DIR/.git" ]; then
      log "creating sync clone at $CLONE_DIR (from $ORIGIN)"
      "$GIT" clone --branch main "$ORIGIN" "$CLONE_DIR" >>"$LOG" 2>&1
    fi
    rm -f "$CLONE_DIR/.git/index.lock"
    "$GIT" -C "$CLONE_DIR" fetch origin main >>"$LOG" 2>&1 || log "⚠ clone fetch failed — proceeding with last-synced clone"
    "$GIT" -C "$CLONE_DIR" checkout -f main >>"$LOG" 2>&1
    "$GIT" -C "$CLONE_DIR" reset --hard origin/main >>"$LOG" 2>&1
    # The resolver needs Playwright + Chromium; the clone has no node_modules. `npm ci` here keeps
    # the clone self-contained (Chromium is cached under ~/Library/Caches/ms-playwright).
    # Re-install when the lockfile changed (a playwright bump needs its matching browser build).
    LOCK_SUM="$(shasum "$CLONE_DIR/package-lock.json" 2>/dev/null | cut -d' ' -f1)"
    if [ ! -d "$CLONE_DIR/node_modules/playwright" ] || [ "$LOCK_SUM" != "$(cat "$CLONE_DIR/node_modules/.pdj-lock-sum" 2>/dev/null)" ]; then
      log "installing node deps in clone (playwright)…"
      ( cd "$CLONE_DIR" && npm ci >>"$LOG" 2>&1 && echo "$LOCK_SUM" > node_modules/.pdj-lock-sum ) || log "⚠ npm ci failed — resolve stage may fail"
    fi
    # Idempotent (no download when present): 2026-12 the nightly died with "Executable doesn't exist"
    # after playwright moved to a new chromium-headless-shell build that was never downloaded.
    ( cd "$CLONE_DIR" && npx playwright install chromium-headless-shell >>"$LOG" 2>&1 ) || log "⚠ playwright browser install failed — resolve stage may fail"
    export POCKETDJ_NIGHTLY_IN_CLONE=1 POCKETDJ_NIGHTLY_REPO="$CLONE_DIR"
    log "re-exec from sync clone $CLONE_DIR"
    exec /bin/bash "$CLONE_DIR/scripts/streaming-links-nightly.sh" "$@"
  fi
fi

cd "$REPO"

# SAFE-BY-GUARD: never touch git unless pristine on main (trivially true in clone mode).
BRANCH="$("$GIT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
if [ "$BRANCH" != "main" ]; then log "repo on '$BRANCH' (not main) — skipping this run"; NIGHTLY_DONE=1; exit 0; fi
if [ -n "$("$GIT" status --porcelain)" ]; then log "working tree dirty — skipping this run"; NIGHTLY_DONE=1; exit 0; fi
run "$GIT" pull --ff-only origin main || { log "git pull failed — skipping this run"; NIGHTLY_DONE=1; exit 0; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/streaming-links-nightly.XXXXXX")"   # removed by cleanup EXIT trap
mkdir -p "$(dirname "$CACHE")"

# ---- stage 0: Apple Music ids for songs added since the last run --------------------
# A song without an appleMusicId has no cover in the app (its album ships none, and the app looks the
# cover up by id) and streams by a loose title search. Nothing ran this resolver after 2026-08-09, so
# every song added from then to 2026-12-30 showed a blank cover. Newest first, bounded, resumable: the cache lives
# outside the clone. Soft-fail: covers must not block the links.
AMID_CACHE="${POCKETDJ_AMID_CACHE:-$HOME/.pocketdj/apple-music/catalog-cache.ndjson}"
AMID_BATCH="${POCKETDJ_AMID_BATCH:-600}"
log "stage 0: resolve Apple Music ids for up to $AMID_BATCH new songs → $AMID_CACHE"
run "$NODE" "$REPO/scripts/resolve-apple-music-catalog.mjs" --index "$REPO/public/apple-music-index.json" \
  --cache "$AMID_CACHE" --only-missing-id --newest-first --min-score 85 --limit "$AMID_BATCH" 2>&1 | tee -a "$LOG" \
  || log "⚠ Apple Music id resolve failed — new songs stay without covers tonight"

# ---- stage 1: Apple Music links (free, id-derived) --------------------------------
log "stage 1: fold Apple Music links (appleMusicId → appleMusicUrl)"
run "$NODE" "$REPO/scripts/fold-apple-music-links.mjs" --apply 2>&1 | tee -a "$LOG"

# ---- stage 1b: Black-artist credits (the "Black artists only" switch's data) --------
# Rebuilt from the descent master (PocketDJ is the source of truth). Soft-fail and skip when this
# clone has no master: the nightly must never fail over it, and an absent master must never publish an
# empty list (the builder refuses that too).
if [ -f "$DESCENT_MASTER" ]; then
  log "stage 1b: build public/black-artist-credits.json from $DESCENT_MASTER"
  if ! run python3 "$REPO/scripts/build_black_artist_credits.py" --apply --master "$DESCENT_MASTER" 2>&1 | tee -a "$LOG"; then
    log "⚠ black-artist credits build failed — keeping the committed copy; the publish still runs; this run exits non-zero"
    NIGHTLY_RC=1
  fi
else
  log "stage 1b: skipped black-artist credits (no descent master at $DESCENT_MASTER)"
fi

# ---- stage 2: browser-resolve a batch of Spotify + YouTube links ------------------
# Resumable: the persistent cache means each night continues the crawl. One --index per call.
IFS=',' read -ra IDXS <<< "$LINK_INDEXES"
for spec in "${IDXS[@]}"; do
  spec="$(echo "$spec" | xargs)"; [ -z "$spec" ] && continue
  log "stage 2: resolve up to $LINK_BATCH songs on '$spec' (services=$LINK_SERVICES) → $CACHE"
  run "$NODE" "$REPO/scripts/resolve-streaming-links.mjs" \
    --index "$spec" --limit "$LINK_BATCH" --services "$LINK_SERVICES" --cache "$CACHE" 2>&1 | tee -a "$LOG"
done

# ---- stage 3: fold the resolved links into the catalog indexes --------------------
log "stage 3: fold resolved Spotify/YouTube links into the indexes"
run "$NODE" "$REPO/scripts/fold-streaming-links.mjs" --apply --cache "$CACHE" 2>&1 | tee -a "$LOG"

# ---- stage 4: regenerate the rec-engine feature file from the (possibly updated) indexes
# Derived, deterministic, cheap (~seconds); the change gate below ships it only when its
# normalized content actually moved. Soft-fail: a regen bug must not block the link fold.
log "stage 4: regenerate public/rec-features.json (rec-engine feature file)"
run "$NODE" "$REPO/scripts/build-rec-features.mjs" 2>&1 | tee -a "$LOG" \
  || log "⚠ rec-features regeneration failed — keeping the committed copy"

if [ "$DRY_RUN" = 1 ]; then log "(dry-run) stop before change detection / commit / publish"; NIGHTLY_DONE=1; exit 0; fi

# ---- change detection → commit (GitHub) → publish (S3) ----------------------------
# Collect the indexes that actually changed (generatedAt-independent), commit them, push the
# audit trail FIRST, THEN publish each changed index to its home bucket + invalidate.
# Returns 1 on a failure (push, rebase, upload); the caller still runs the credits publish.
ship_indexes() {
  local rel head_json="$TMP/head.json" acct env bucket name pushed attempt
  CHANGED=()
  for rel in "${PUBLISH_INDEXES[@]}"; do
    [ -f "$REPO/$rel" ] || continue
    "$GIT" show "HEAD:$rel" > "$head_json" 2>/dev/null || echo '{}' > "$head_json"
    if [ "$(norm_hash "$REPO/$rel")" != "$(norm_hash "$head_json")" ]; then
      CHANGED+=("$rel")
    else
      "$GIT" checkout -- "$rel" 2>/dev/null || true   # drop a generatedAt-only diff
    fi
  done

  if [ "${#CHANGED[@]}" -eq 0 ]; then log "no link changes — nothing to ship"; return 0; fi

  log "links changed in: ${CHANGED[*]} — committing (GitHub → S3)"
  for rel in "${CHANGED[@]}"; do "$GIT" add "$rel" || return 1; done
  "$GIT" commit -m "Streaming links: nightly backfill $(date -u +%FT%TZ)" || { log "✗ commit failed — not publishing"; return 1; }
  # GitHub BEFORE S3 (audit trail is load-bearing).
  if [ -n "$("$GIT" rev-list origin/main..HEAD 2>/dev/null)" ]; then
    log "pushing audit trail before publish"
    # The run takes hours; main often moves meanwhile (a merge, another nightly). Rebase our one
    # commit onto it and retry instead of dying with a non-fast-forward after all the lookups.
    pushed=0
    for attempt in 1 2 3; do
      if "$GIT" push origin main; then pushed=1; break; fi
      log "push rejected (attempt $attempt) — rebasing onto origin/main"
      if ! "$GIT" pull --rebase origin main; then
        "$GIT" rebase --abort 2>/dev/null || true
        log "✗ rebase conflict — not publishing the indexes"; return 1
      fi
    done
    [ "$pushed" = 1 ] || { log "✗ push failed after retries — not publishing the indexes"; return 1; }
  fi

  acct="$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)" || return 1
  declare -a INV_PROD=() INV_DEV=()
  for rel in "${CHANGED[@]}"; do
    # The black-artist credits list is NOT uploaded here: ship_black_credits publishes it under the same lock
    # as a decision publish, so an upload from hours ago can never land over a newer decision. The commit
    # above still records it.
    if [ "$(basename "$rel")" = "black-artist-credits.json" ]; then continue; fi
    env="$(index_env "$rel")"; [ -z "$env" ] && continue
    bucket="pocketdj-${env}-web-${acct}"
    name="$(basename "$rel")"
    log "publishing $name -> s3://$bucket/$name [$env]"
    if ! aws s3 cp "$REPO/$rel" "s3://${bucket}/${name}" --profile "$PROFILE" \
          --content-type application/json --cache-control no-cache --only-show-errors; then
      log "✗ upload of $name failed"; return 1
    fi
    if [ "$env" = prod ]; then INV_PROD+=("/$name"); else INV_DEV+=("/$name"); fi
  done
  [ "${#INV_PROD[@]}" -gt 0 ] && { aws cloudfront create-invalidation --distribution-id "$CF_PROD" --paths "${INV_PROD[@]}" --profile "$PROFILE" >/dev/null 2>&1 || true; }
  [ "${#INV_DEV[@]}"  -gt 0 ] && { aws cloudfront create-invalidation --distribution-id "$CF_DEV"  --paths "${INV_DEV[@]}"  --profile "$PROFILE" >/dev/null 2>&1 || true; }
  return 0
}
if ! ship_indexes; then
  log "⚠ index publish failed — this run exits non-zero"
  NIGHTLY_RC=1
fi
log "shipped."
NIGHTLY_DONE=1
