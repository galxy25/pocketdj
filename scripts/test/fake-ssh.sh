#!/bin/sh
# Test stub for ssh (POCKETDJ_SSH_BIN). Logs each remote command to FAKE_SSH_LOG, then runs it
# locally. The remote's rip-one.mjs and dump script are swapped for the test fixtures in
# FAKE_REMOTE_DIR. Non-shell invocations (rsync --server) run as-is.
while [ "$1" = "-o" ]; do shift 2; done
shift
# Fault hook: <FAKE_FLAGS>/ssh-down makes every connection fail like an unreachable host (ssh exit 255).
if [ -n "$FAKE_FLAGS" ] && [ -f "$FAKE_FLAGS/ssh-down" ]; then
  echo "ssh: connect to host failed: Operation timed out" >&2
  exit 255
fi
if [ $# -eq 1 ]; then
  cmd="$1"
  # FAIL CLOSED: a remote command must never run on this machine without the shims in place.
  if [ -z "$FAKE_SHIM_DIR" ] || [ ! -d "$FAKE_SHIM_DIR" ]; then
    echo "fake-ssh: FAKE_SHIM_DIR is not set; refusing to run a remote command locally" >&2
    exit 97
  fi
  [ -n "$FAKE_SSH_LOG" ] && printf '%s\n' "$cmd" >> "$FAKE_SSH_LOG"
  # Route the stop tools to the logging shims by rewriting the command itself: a later `export PATH=...`
  # inside the command cannot bring the real binaries back in front of them.
  fake=$(printf '%s' "$cmd" | sed -E \
    -e "s#scripts/rip-one.mjs#$FAKE_REMOTE_DIR/fake-remote-rip-one.mjs#g" \
    -e "s#scripts/dump-apple-music-library.mjs#$FAKE_REMOTE_DIR/fake-remote-dump.mjs#g" \
    -e "s#(^|[;&|( ])pkill #\\1$FAKE_SHIM_DIR/pkill #g" \
    -e "s#(^|[;&|( ])shortcuts #\\1$FAKE_SHIM_DIR/shortcuts #g" \
    -e "s#(^|[;&|( ])osascript #\\1$FAKE_SHIM_DIR/osascript #g")
  exec sh -c "$fake"
fi
# Fault hook: <FAKE_FLAGS>/rsync-fail makes a code sync fail (rsync exit 23) without touching the host.
if [ -n "$FAKE_FLAGS" ] && [ -f "$FAKE_FLAGS/rsync-fail" ]; then
  echo "rsync: connection unexpectedly closed (test fault)" >&2
  exit 23
fi
exec "$@"
