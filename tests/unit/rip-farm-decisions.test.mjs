// Unit tests for the rip farm's pure queue decisions (scripts/lib/rip-farm.mjs). Each rule of the
// farm review is pinned here: queue order, the library-miss actions, the iMac quiet window, the
// miss wait bound (counts only time with no usable open host), and clearing misses after a sync.
import { describe, it, expect } from 'vitest';
import { compareQueued, pickQueueIndex, missAction, aheadQuietOver, advanceMissClock, clearMissOn } from '../../scripts/lib/rip-farm.mjs';

const MIN = 60_000;

describe('queue order: lane, then createdAt, then seq (never array position)', () => {
  it('a retried (older) job beats a newer job that sits ahead of it in the array', () => {
    const newer = { id: 'Y', lane: 'now', createdAt: 2000, seq: 5 };
    const retried = { id: 'X', lane: 'now', createdAt: 1000, seq: 1 };
    const queue = [newer, retried];           // the retry was pushed to the back
    expect(queue[pickQueueIndex(queue, () => true)].id).toBe('X');
  });

  it('a now job still beats any ahead job, however old', () => {
    const ahead = { id: 'A', lane: 'ahead', createdAt: 1, seq: 1 };
    const now = { id: 'N', lane: 'now', createdAt: 9, seq: 9 };
    expect(compareQueued(now, ahead)).toBeLessThan(0);
    expect([ahead, now][pickQueueIndex([ahead, now], () => true)].id).toBe('N');
  });

  it('ties on createdAt keep the requested playlist order (seq)', () => {
    const q = [{ id: 'B', lane: 'ahead', createdAt: 5, seq: 2 }, { id: 'A', lane: 'ahead', createdAt: 5, seq: 1 }];
    expect(q[pickQueueIndex(q, () => true)].id).toBe('A');
  });

  it('skips jobs that do not accept the slot', () => {
    const q = [{ id: 'old', lane: 'now', createdAt: 1, seq: 1 }, { id: 'new', lane: 'now', createdAt: 2, seq: 2 }];
    expect(q[pickQueueIndex(q, (j) => j.id !== 'old')].id).toBe('new');
    expect(pickQueueIndex(q, () => false)).toBe(-1);
  });
});

describe('library-miss action', () => {
  it('waits while another host has not missed', () => {
    expect(missAction({ reason: 'no-match', openCount: 1, analogCloud: false })).toBe('wait');
  });
  it('every host missed a cloud rip of an analog song: vinyl fallback, for any miss reason', () => {
    for (const reason of ['no-match', 'no-matching-edition', 'unplayable-row']) {
      expect(missAction({ reason, openCount: 0, analogCloud: true })).toBe('vinyl');
    }
  });
  it('every host missed with no-match: the normal retry ladder (not final)', () => {
    expect(missAction({ reason: 'no-match', openCount: 0, analogCloud: false })).toBe('retry');
  });
  it('unplayable-row and no-matching-edition stay terminal when every host missed', () => {
    expect(missAction({ reason: 'unplayable-row', openCount: 0, analogCloud: false })).toBe('terminal');
    expect(missAction({ reason: 'no-matching-edition', openCount: 0, analogCloud: false })).toBe('terminal');
  });
});

describe('iMac quiet window for ahead captures', () => {
  const quietMs = 2 * MIN;
  const base = { now: 10 * MIN, lastNowAt: 10 * MIN - 90_000, quietMs };
  it('a usable remote host and a now job queued or running: the iMac holds ahead work', () => {
    expect(aheadQuietOver({ ...base, nowPending: true, remoteUsable: true })).toBe(false);
  });
  it('a usable remote host, nothing now, but the last now request is under 2 minutes old: holds', () => {
    expect(aheadQuietOver({ ...base, nowPending: false, remoteUsable: true })).toBe(false);
  });
  it('nothing now for 2 minutes: the iMac takes ahead work', () => {
    expect(aheadQuietOver({ ...base, lastNowAt: 10 * MIN - 2 * MIN, nowPending: false, remoteUsable: true })).toBe(true);
  });
  it('no remote host usable (paused or not ready): the iMac takes ahead work at once', () => {
    expect(aheadQuietOver({ ...base, nowPending: true, remoteUsable: false })).toBe(true);
  });
});

describe('library-miss wait bound counts only time with no usable open host', () => {
  it('a busy but usable open host does not run the clock', () => {
    const st = {};
    expect(advanceMissClock(st, 0, true)).toBe(0);
    expect(advanceMissClock(st, 50 * MIN, true)).toBe(0);
    expect(st.blockedSince ?? null).toBeNull();
  });
  it('time with no usable open host counts; it stops when a host returns', () => {
    const st = {};
    advanceMissClock(st, 0, false);
    expect(advanceMissClock(st, 30 * MIN, false)).toBe(30 * MIN);
    expect(advanceMissClock(st, 40 * MIN, true)).toBe(40 * MIN);   // host back at 40 min
    expect(advanceMissClock(st, 60 * MIN, true)).toBe(40 * MIN);   // healthy and busy: no more
  });
});

describe('clearing a library miss after a host sync', () => {
  it('removes that host from missingOn and reports the change', () => {
    const job = { missingOn: ['air', 'local'] };
    expect(clearMissOn(job, 'air')).toBe(true);
    expect(job.missingOn).toEqual(['local']);
    expect(clearMissOn(job, 'air')).toBe(false);
  });
});

// A2: a host that flaps (usable for a moment, then gone, again and again) must not stretch the library-miss wait.
// The clock is fake: every call is given an explicit `now`, one tick per second, nothing sleeps.
describe('advanceMissClock under a flapping host (fake clock)', () => {
  const BOUND = 45 * MIN;
  // Run the clock forward from 0 with `usableAt(t)` telling whether the open host is usable at second t.
  // Returns when the accumulated blocked time reaches the bound, and the total seen at each step.
  function runFlap(usableAt, maxSeconds) {
    const st = {};
    let total = 0, monotonic = true, reachedAt = null;
    for (let s = 0; s <= maxSeconds; s++) {
      const t = s * 1000;
      const next = advanceMissClock(st, t, usableAt(s));
      if (next < total) monotonic = false;
      total = next;
      if (total >= BOUND) { reachedAt = t; break; }
    }
    return { total, monotonic, reachedAt };
  }
  it('a host usable 1 s in every 60 s: advanceMissClock still reaches the 45-min bound (about 45 min of blocked time)', () => {
    const r = runFlap((s) => s % 60 === 0, 4 * 60 * 60);
    expect(r.monotonic).toBe(true);
    expect(r.reachedAt).not.toBeNull();
    // blocked for ~59 of every 60 s, so the bound is reached about 46 min of wall clock in, never later than that
    expect(r.reachedAt).toBeLessThanOrEqual(47 * MIN);
    expect(r.total).toBeGreaterThanOrEqual(BOUND);
  });
  it('a host usable half the time: advanceMissClock reaches the bound in about twice the wall clock, and no sooner', () => {
    const r = runFlap((s) => Math.floor(s / 30) % 2 === 0, 6 * 60 * 60);   // 30 s up, 30 s down
    expect(r.monotonic).toBe(true);
    expect(r.reachedAt).not.toBeNull();
    expect(r.reachedAt).toBeGreaterThanOrEqual(85 * MIN);   // 45 min blocked at half duty
    expect(r.reachedAt).toBeLessThanOrEqual(92 * MIN);
  });
  it('a host never out of service: advanceMissClock never runs the clock, however long it is watched', () => {
    const r = runFlap(() => true, 4 * 60 * 60);
    expect(r.reachedAt).toBeNull();
    expect(r.total).toBe(0);
  });
});
