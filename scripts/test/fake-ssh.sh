#!/bin/sh
# Test stub for ssh (POCKETDJ_SSH_BIN). Logs each remote command to FAKE_SSH_LOG, then runs it
# locally. The remote's rip-one.mjs and dump script are swapped for the test fixtures in
# FAKE_REMOTE_DIR. Non-shell invocations (rsync --server) run as-is.
while [ "$1" = "-o" ]; do shift 2; done
shift
if [ $# -eq 1 ]; then
  cmd="$1"
  [ -n "$FAKE_SSH_LOG" ] && printf '%s\n' "$cmd" >> "$FAKE_SSH_LOG"
  # The remote command runs HERE in tests: pkill / shortcuts / osascript must never reach the real
  # Mac (Audio Hijack, Music, other tests' processes). FAKE_SHIM_DIR holds logging no-op shims.
  [ -n "$FAKE_SHIM_DIR" ] && PATH="$FAKE_SHIM_DIR:$PATH" && export PATH
  fake=$(printf '%s' "$cmd" | sed -e "s#scripts/rip-one.mjs#$FAKE_REMOTE_DIR/fake-remote-rip-one.mjs#g" -e "s#scripts/dump-apple-music-library.mjs#$FAKE_REMOTE_DIR/fake-remote-dump.mjs#g")
  exec sh -c "$fake"
fi
exec "$@"
