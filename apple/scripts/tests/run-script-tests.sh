#!/usr/bin/env bash
#
# Runs the shell tests for the self-deploy and CLI scripts. No build, no network, no install.
# Each test points HOME (or an explicit --dest) at a temp directory. Exit non-zero on any failure.
#
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rc=0
for t in install-mac-local-plan.sh install-mac-local-dryrun.sh; do
  echo "▶ $t"
  bash "$DIR/$t" || rc=1
done
exit "$rc"
