// Pure decisions for the rip farm queue (scripts/rip-server.mjs wires them in). No I/O, no globals:
// each rule is testable on its own (tests/unit/rip-farm-decisions.test.mjs).

// Queue order: NOW jobs before AHEAD jobs; within a lane the oldest createdAt first, then the lowest seq.
// Position in the array is NOT the order: a retry or a host failover re-enters the queue at the back or front.
export function compareQueued(a, b) {
  const la = a.lane === 'ahead' ? 1 : 0, lb = b.lane === 'ahead' ? 1 : 0;
  return la - lb || (a.createdAt || 0) - (b.createdAt || 0) || (a.seq || 0) - (b.seq || 0);
}

// Index (in the array) of the first job in queue order that accepts(job), or -1.
export function pickQueueIndex(queue, accepts) {
  const order = queue.map((job, index) => ({ job, index })).sort((x, y) => compareQueued(x.job, y.job));
  for (const { job, index } of order) if (accepts(job)) return index;
  return -1;
}

// A library miss on a host. openCount: enabled hosts that have not missed this song.
//   'wait'     another host has not missed yet: keep the job queued (no attempt spent)
//   'vinyl'    every host missed a cloud rip of an analog song: the vinyl copy is the song (fallback)
//   'retry'    every host missed with no-match: a just-added song may not have synced yet, so the
//              normal retry ladder applies (clear missingOn for the retry)
//   'terminal' every host missed and retrying cannot help (unplayable-row, no-matching-edition)
export function missAction({ reason, openCount, analogCloud }) {
  if (openCount > 0) return 'wait';
  if (analogCloud) return 'vinyl';
  if (reason === 'no-match') return 'retry';
  return 'terminal';
}

// May the iMac (the playback Mac) take an AHEAD Apple Music capture now?
// Only when no remote host is usable (then it is the only capture slot), or when no NOW job is queued or
// running AND the last now request is older than quietMs.
export function aheadQuietOver({ now, lastNowAt, quietMs, nowPending, remoteUsable }) {
  if (!remoteUsable) return true;
  if (nowPending) return false;
  return now - lastNowAt >= quietMs;
}

// The library-miss wait bound counts only time when NO open (non-missing) host is usable: a healthy
// but busy host is waiting, not missing. state = { waitedMs, blockedSince } lives on the job, in memory.
// Returns the total time spent blocked so far.
export function advanceMissClock(state, now, openUsable) {
  if (!openUsable) {
    if (state.blockedSince == null) state.blockedSince = now;
  } else if (state.blockedSince != null) {
    state.waitedMs = (state.waitedMs || 0) + (now - state.blockedSince);
    state.blockedSince = null;
  }
  return (state.waitedMs || 0) + (state.blockedSince != null ? now - state.blockedSince : 0);
}

// A host has a good library sync: it has now seen the library, so its earlier misses no longer hold.
// Returns true when the job's missingOn changed.
export function clearMissOn(job, hostId) {
  if (!job.missingOn || !job.missingOn.includes(hostId)) return false;
  job.missingOn = job.missingOn.filter((h) => h !== hostId);
  return true;
}
