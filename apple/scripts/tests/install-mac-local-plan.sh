#!/usr/bin/env bash
#
# Plan test for scripts/install-mac-local.sh. Runs ONLY --print-plan and refusal paths: nothing is
# built, signed, installed, linked or registered. Exit 0 when every check passes.
#
set -uo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/install-mac-local.sh"
fails=0
check() {   # check "description" "command output" "expected substring"
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "ok   $1"
  else
    echo "FAIL $1 (expected: $3)"; fails=$((fails + 1))
  fi
}
absent() {  # absent "description" "output" "unexpected substring"
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "FAIL $1 (found: $3)"; fails=$((fails + 1))
  else
    echo "ok   $1"
  fi
}

# 1. Refuses /Applications without --yes (exit 2, nothing printed as a plan).
out="$("$SCRIPT" --print-plan 2>&1)"; rc=$?
check "refuses /Applications without --yes" "$out" "refused: installing into /Applications needs --yes"
if [ "$rc" -eq 2 ]; then echo "ok   refusal exits 2"; else echo "FAIL refusal exit code is $rc, expected 2"; fails=$((fails + 1)); fi

# 2. The full plan for a temporary destination.
TMP_DEST="$(mktemp -d -t pdj-plan)"
out="$("$SCRIPT" --print-plan --dest "$TMP_DEST" --no-link 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "ok   --print-plan exits 0 for a temp destination" || { echo "FAIL --print-plan exit $rc"; fails=$((fails + 1)); }
check "debugging export method" "$out" "method=debugging"
check "CloudKit Production environment" "$out" "iCloudContainerEnvironment=Production"
check "team id" "$out" "teamID=EC27UF79GL"
check "backup name under ~/Applications" "$out" "PocketDJ-backup-"
check "backup path is ~/Applications/PocketDJ-backup-<ts>.app" "$out" "/Applications/PocketDJ-backup-" 
check "build through the one-at-a-time runner" "$out" "one-at-a-time.sh"
check "heartbeat file named" "$out" "build-waiting"
check "Apple Music click warning" "$out" "Apple Music may ask once more"
check "CLI identity checked" "$out" "com.levi.pocketdj.cli"
check "no-link honoured" "$out" "skipped: --no-link"
absent "no lsregister for a temporary destination" "$(printf '%s' "$out" | grep -i 'lsregister -f' || true)" "lsregister -f"
check "lsregister explicitly skipped for temp destination" "$out" "lsregister: skipped (temporary destination"

# 3. /Applications with --yes plans the registration step.
out="$("$SCRIPT" --print-plan --yes --no-link 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "ok   --yes allows the /Applications plan" || { echo "FAIL /Applications plan with --yes exit $rc"; fails=$((fails + 1)); }
check "/Applications plan registers with LaunchServices" "$out" "lsregister -f <dest>/PocketDJ.app"

# 4. Nothing was written to the temp destination.
if [ -e "$TMP_DEST/PocketDJ.app" ]; then echo "FAIL --print-plan wrote into the destination"; fails=$((fails + 1)); else echo "ok   --print-plan writes nothing"; fi
rmdir "$TMP_DEST" 2>/dev/null || true

echo
if [ "$fails" -eq 0 ]; then echo "install-mac-local plan: all checks passed"; else echo "install-mac-local plan: $fails failed"; fi
exit "$fails"
