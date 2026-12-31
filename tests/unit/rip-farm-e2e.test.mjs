// END-TO-END: the rip farm queue on the REAL scripts/rip-server.mjs, with one remote capture host (the Air)
// and the iMac. Same fakes as rip-capture-hosts-e2e: scripts/test/fake-capture-worker.mjs (iMac and host
// captures), fake-remote-rip-one.mjs and fake-ssh.sh (the host side). Fault flags live in <work>/flags.
//
//   · two lanes: a now request overtakes a queued playlist (ahead) rip
//   · a playlist is worked by both hosts in parallel
//   · a demoted (aheadWanted) job is not deleted by a plain cancel; {ahead:true} really cancels; a now
//     request promotes a queued ahead job
//   · the iMac holds an ahead Apple Music capture back during the quiet window after a now request
//   · a library miss on one host waits for the other host (even while it is paused) and makes exactly
//     one attempt on the missing host; a miss on every host fails once, at once, with no retry
//   · a library miss no other host can take in time fails by name at the bound
//   · a restart keeps the job id, lane, order and missingOn of queued work
import { describe, it, expect, beforeAll, afterAll, afterEach } from 'vitest';
import { spawn } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, chmodSync, unlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { freePort } from './helpers/free-port.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const USER_TOKEN = 'test-user-token';
const AUTH = { authorization: `Bearer ${USER_TOKEN}`, 'content-type': 'application/json' };
const QUIET_MS = 3000;            // RIP_TEST_AHEAD_LOCAL_QUIET_MS for this server
const MISSING_WAIT_MS = 15000;    // RIP_TEST_MISSING_WAIT_MS for this server
const until = async (fn, ms = 30_000) => {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v || Date.now() > end) return v;
    await sleep(50);
  }
};

const S = Array.from({ length: 40 }, (_, i) => `sng_farm${String(i + 1).padStart(8, '0')}`);
const FLAG_NAMES = ['local-hold', 'remote-hold', 'local-wedge', 'remote-reason', 'local-reason', 'local-probe-fail'];

let work, home, flags, fakeLog, sshLog, srv, base, serverLog = '', lastNowPost = 0;
const post = (p, body) => fetch(base + p, { method: 'POST', headers: AUTH, body: JSON.stringify(body) }).then((r) => r.json());
const getJson = (p) => fetch(base + p, { headers: AUTH }).then((r) => r.json());
const getStatus = (p) => fetch(base + p, { headers: AUTH }).then((r) => r.status);
const postNow = (songId) => { lastNowPost = Date.now(); return post('/rip', { songId }); };
const setFlag = (name, on, content = '') => {
  const f = join(flags, name);
  if (on) writeFileSync(f, content || '1');
  else { try { unlinkSync(f); } catch { /* absent */ } }
};
const resetFlags = () => { for (const f of FLAG_NAMES) setFlag(f, false); };
// a failed test must not leave a host held for the next one
afterEach(() => resetFlags());
const events = () => (existsSync(fakeLog) ? readFileSync(fakeLog, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : []);
const starts = (song) => events().filter((e) => e.song === song && e.event === 'start');
const hostRow = async (name) => (await getJson('/status')).captureHosts.find((h) => h.host === name);
const waitLocalOpen = () => until(async () => { const l = await hostRow('local'); return l && !l.pausedUntil ? true : null; }, 30_000);
const isTerm = (j) => j.phase === 'ready' || j.phase === 'error';
const waitTerminal = async (jobId, ms = 60_000) => {
  const end = Date.now() + ms;
  let since = null, last = null;
  while (Date.now() < end) {
    last = await getJson(`/jobs/${encodeURIComponent(jobId)}`);
    if (isTerm(last)) { since ??= Date.now(); if (Date.now() - since >= 400) return last; }
    else since = null;
    await sleep(50);
  }
  return last;
};
const waitAll = (ids) => Promise.all(ids.map((id) => waitTerminal(id)));
// the final outcome of a job id: ready, or error with willRetry false (an error in a retry backoff is not final)
const waitFinal = async (jobId, ms = 60_000) => {
  const end = Date.now() + ms;
  let j = null;
  while (Date.now() < end) {
    j = await getJson(`/jobs/${encodeURIComponent(jobId)}`);
    if (j.phase === 'ready' || (j.phase === 'error' && j.willRetry === false)) return j;
    await sleep(50);
  }
  return j;
};
const logMatch = (re, ms = 10_000) => until(() => (re.test(serverLog) ? true : null), ms).then((v) => v === true);
const count = (re) => (serverLog.match(re) || []).length;
// a now AM request accepted less than QUIET_MS ago holds the iMac back from ahead captures: wait it out
const quietOver = () => sleep(Math.max(0, lastNowPost + QUIET_MS + 150 - Date.now()));
const queueFile = (songId) => join(home, '.pocketdj', 'rips', 'queue', `${songId}.json`);
const readQueue = (songId) => JSON.parse(readFileSync(queueFile(songId), 'utf8'));

// Boots the REAL rip server on a private port, against the same HOME (so queue files survive a restart).
async function boot() {
  for (let attempt = 1; ; attempt++) {
    const port = await freePort();
    base = `http://127.0.0.1:${port}`;
    serverLog = '';
    srv = spawn(process.execPath, [join(REPO, 'scripts/rip-server.mjs')], { env: { ...env(), RIP_PORT: String(port) }, stdio: ['ignore', 'pipe', 'pipe'] });
    let dead = false;
    srv.on('exit', () => { dead = true; });
    srv.stdout.on('data', (d) => { serverLog += d; });
    srv.stderr.on('data', (d) => { serverLog += d; });
    let up = false;
    for (let i = 0; i < 200 && !dead && !up; i++) {
      try { up = (await fetch(`${base}/health`, { headers: AUTH })).ok; } catch { /* not up yet */ }
      if (!up) await sleep(100);
    }
    if (up) return;
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    if (dead && /EADDRINUSE/.test(serverLog) && attempt < 5) continue;
    throw new Error(`rip-server never came up on ${base}\n--- server log ---\n${serverLog}`);
  }
}
let envCache = null;
function env() { return envCache; }

beforeAll(async () => {
  work = mkdtempSync(join(tmpdir(), 'pdj-rip-farm-e2e-'));
  home = join(work, 'home');
  const shimDir = join(work, 'bin');
  const remote = join(work, 'remote');
  flags = join(work, 'flags');
  fakeLog = join(work, 'fake.ndjson');
  sshLog = join(work, 'ssh.log');
  const stubShims = join(work, 'stub-shims');
  for (const d of [home, shimDir, remote, flags, join(work, 'analog'), stubShims]) mkdirSync(d, { recursive: true });
  // remote stop runs through the ssh stub on THIS machine: no real Music or Audio Hijack is ever touched
  for (const tool of ['pkill', 'shortcuts', 'osascript']) {
    writeFileSync(join(stubShims, tool), `#!/bin/sh\necho "shim ${tool} $*" >> "$FAKE_SSH_LOG"\nexit 0\n`);
    chmodSync(join(stubShims, tool), 0o755);
  }
  const digital = join(work, 'digital.json');
  writeFileSync(digital, JSON.stringify({ manifest: { sourceType: 'digital', sourceName: 'Apple Music' },
    albums: [{ id: 'alb_farm', artist: 'Farm Tester', name: 'Farm Album', trackList: S }],
    songs: S.map((id, i) => ({ id, albumId: 'alb_farm', artist: 'Farm Tester', name: `Farm ${i + 1}`, length: 60000 })) }));
  const analog = join(work, 'analog.json');
  writeFileSync(analog, JSON.stringify({ manifest: { sourceType: 'analog', sourceName: 'Vinyl' }, albums: [], songs: [] }));
  writeFileSync(join(shimDir, 'aws'), `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`);
  chmodSync(join(shimDir, 'aws'), 0o755);
  chmodSync(join(REPO, 'scripts/test/fake-ssh.sh'), 0o755);
  const hosts = [{ name: 'air', ssh: 'air.test', repo: remote, awsProfile: 'test-writer',
    libraryXml: '~/.pocketdj/capture/apple-music-library.xml', enabled: true }];
  envCache = {
    ...process.env,
    PATH: `${shimDir}:${dirname(process.execPath)}:/usr/bin:/bin`,
    HOME: home,
    RIP_TOKEN: USER_TOKEN,
    RIP_BUCKET: 'pocketdj-test-bucket',
    RIP_SOURCES: `${digital},${analog}`,
    RIP_PUBLIC_FOLD: '0',
    POCKETDJ_LIBRARY_XML: join(work, 'none.xml'),
    POCKETDJ_ANALOG_BASE: join(work, 'analog'),
    POCKETDJ_CAPTURE_HOSTS: JSON.stringify(hosts),
    POCKETDJ_SSH_BIN: join(REPO, 'scripts/test/fake-ssh.sh'),
    FAKE_REMOTE_DIR: join(REPO, 'scripts/test'),
    FAKE_FLAGS: flags,
    FAKE_LOG: fakeLog,
    FAKE_SSH_LOG: sshLog,
    FAKE_SHIM_DIR: stubShims,
    FAKE_CAPTURE_MS: '900',
    RIP_WORKER: join(REPO, 'scripts/test/fake-capture-worker.mjs'),
    RIP_MUSIC_HEAL: '0',
    RIP_TEST_HOST_BACKOFF_MS: '4000,4000,4000',
    RIP_TEST_AHEAD_LOCAL_QUIET_MS: String(QUIET_MS),
    RIP_TEST_MISSING_WAIT_MS: String(MISSING_WAIT_MS),
    RIP_TEST_MAX_ATTEMPTS: '2',
    RIP_TEST_BACKOFF_MS: '4000',
    RIP_TEST_LOCAL_PROBE_CMD: `test ! -f ${join(flags, 'local-probe-fail')}`,
    RIP_ORPHAN_SWEEP: '0',
  };
  await boot();
  await until(async () => { const r = await hostRow('air'); return r && r.ready ? r : null; });
}, 90_000);

afterAll(() => {
  resetFlags();
  try { srv?.kill('SIGKILL'); } catch { /* gone */ }
  try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ }
});

describe('rip farm: lanes, parallel hosts, promotion and demotion', () => {
  it('two hosts work through a playlist in parallel', async () => {
    const r = await post('/rip-collection', { songIds: S.slice(0, 4), ahead: true });
    expect(r.counts.queued).toBe(4);
    const done = await waitAll(r.results.map((x) => x.jobId));
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready', 'ready']);
    const who = new Set(S.slice(0, 4).map((s) => starts(s)[0]?.who));
    expect([...who].sort()).toEqual(['air', 'local']);
  }, 60_000);

  it('a now request overtakes the queued rest of a playlist; /status counts the lanes', async () => {
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const pl = await post('/rip-collection', { songIds: S.slice(4, 8), ahead: true });
    await until(() => starts(S[4]).length && starts(S[5]).length);
    const now = await postNow(S[8]);
    expect(now.phase).toBe('queued');
    const lanes = (await getJson('/status')).queueLanes;
    expect(lanes).toEqual({ now: 1, ahead: 2 });
    setFlag('local-hold', false); setFlag('remote-hold', false);
    await waitAll([...pl.results.map((x) => x.jobId), now.jobId]);
    expect(starts(S[8])[0].t).toBeLessThan(starts(S[7])[0].t);
  }, 60_000);

  it('a plain cancel demotes a queued or running ahead job; {ahead:true} really cancels; a now request promotes', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const pl = await post('/rip-collection', { songIds: S.slice(9, 13), ahead: true });
    const [j9, j10, j11, j12] = pl.results.map((x) => x.jobId);
    await until(() => starts(S[9]).length && starts(S[10]).length);
    // queued ahead job: demoted, not deleted (still waiting in the ahead lane)
    expect((await post('/rip-cancel', { songIds: [S[12]] })).results[0].status).toBe('demoted');
    expect((await getJson(`/jobs/${j12}`)).phase).toBe('queued');
    // a now request promotes it to the now lane, with the same job id
    const promoted = await postNow(S[12]);
    expect(promoted.jobId).toBe(j12);
    expect((await getJson('/status')).queueLanes).toEqual({ now: 1, ahead: 1 }); // S[11] still waits
    expect((await post('/rip-cancel', { songIds: [S[12]] })).results[0].status).toBe('demoted');
    // the playlist's own cancel really cancels
    expect((await post('/rip-cancel', { songIds: [S[11]], ahead: true })).results[0].status).toBe('canceled');
    expect((await getJson(`/jobs/${j11}`)).error).toBe('canceled');
    // a running ahead job is never killed by a plain cancel
    expect((await post('/rip-cancel', { songIds: [S[10]] })).results[0].status).toBe('demoted');
    await sleep(300);
    expect((await getJson(`/jobs/${j10}`)).phase).not.toBe('error');
    setFlag('local-hold', false); setFlag('remote-hold', false);
    const done = await waitAll([j9, j10, j12]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready']);
  }, 60_000);
});

describe('rip farm: the iMac quiet window and library misses', () => {
  it('the iMac takes no ahead capture while a now job is still pending, even after the quiet window', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const a = await postNow(S[13]);   // local
    const b = await postNow(S[14]);   // air
    await until(() => starts(S[13]).length && starts(S[14]).length);
    const pl = await post('/rip-collection', { songIds: [S[15]], ahead: true });
    setFlag('local-hold', false);     // local finishes its now job; air's now job is still pending
    await waitTerminal(a.jobId);
    await sleep(QUIET_MS + 300);      // the window has passed, but a now job is still running on the Air
    expect(starts(S[15]).length).toBe(0);
    setFlag('remote-hold', false);
    const done = await waitAll([b.jobId, pl.results[0].jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready']);
  }, 60_000);

  it('a miss on one host waits for the other (paused) host: exactly one attempt on the missing host', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('remote-reason', true, 'no-match');   // the Air's library lacks it
    setFlag('local-wedge', true);                  // the iMac wedges first, so it is paused
    const song = S[16];
    const r = await postNow(song);
    expect(await logMatch(/host local PAUSED/), serverLog).toBe(true);
    setFlag('local-wedge', false);                 // the pause is in force; the iMac recovers after it
    expect(await logMatch(new RegExp(`library miss ${song} on air`)), serverLog).toBe(true);
    const j = await waitTerminal(r.jobId);
    setFlag('remote-reason', false);
    expect(j.phase, serverLog).toBe('ready');
    expect(starts(song).filter((e) => e.who === 'air').length, JSON.stringify(starts(song))).toBe(1);
    expect(starts(song).some((e) => e.who === 'local')).toBe(true);
    await waitLocalOpen();
  }, 60_000);

  it('a no-match on every host is not final: the retry ladder runs (a just-added song may not have synced)', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[17];
    const t0 = Date.now();
    const r = await postNow(song);
    // an error between attempts is not final: wait for the second attempt on each host to start
    await until(() => starts(song).length >= 4, 30_000);
    const j = await waitTerminal(r.jobId);
    setFlag('local-reason', false); setFlag('remote-reason', false);
    expect(j.phase).toBe('error');
    expect(Date.now() - t0).toBeLessThan(MISSING_WAIT_MS);
    expect(j.willRetry).toBe(false);                                       // final: no try left
    expect(count(new RegExp(`retry-scheduled ${song}`, 'g'))).toBe(1);   // the ladder ran once
    expect(starts(song).filter((e) => e.who === 'air').length, serverLog).toBe(2);     // once per attempt, per host
    expect(starts(song).filter((e) => e.who === 'local').length).toBe(2);
  }, 60_000);

  it('a busy but healthy host is waited for: the bound does not run while it is usable', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true);                   // the iMac stays busy past the bound
    setFlag('remote-reason', true, 'no-match');
    const busy = await postNow(S[18]);             // holds the iMac
    await until(() => starts(S[18]).length);
    const song = S[19];
    const r = await postNow(song);
    await sleep(MISSING_WAIT_MS + 1500);             // well past the bound, the iMac still busy and usable
    expect((await getJson('/jobs/' + r.jobId)).phase).toBe('queued');
    setFlag('local-hold', false); setFlag('remote-reason', false);
    const j = await waitTerminal(r.jobId);
    await waitTerminal(busy.jobId);
    expect(j.phase).toBe('ready');
    expect(starts(song).filter((e) => e.who === 'local').length).toBe(1);
  }, 60_000);
});

describe('rip farm: retry contract and restart seeds', () => {
  it('during the retry backoff the job reads error with willRetry and retryAt; a good retry reads ready with no error', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[34];
    const r = await postNow(song);
    const during = await until(async () => { const j = await getJson(`/jobs/${r.jobId}`); return j.phase === 'error' && j.willRetry ? j : null; }, 20_000);
    expect(during.error).toBeTruthy();
    expect(during.retryAt).toBeGreaterThan(Date.now() - 500);
    setFlag('local-reason', false); setFlag('remote-reason', false);   // the next try finds it
    const j = await waitFinal(r.jobId);
    expect(j.phase).toBe('ready');
    expect(j.error).toBeNull();
    expect(j.willRetry).toBeUndefined();
    expect(j.retryAt).toBeUndefined();
  }, 60_000);

  it('a restart during the backoff keeps the job id, retryAt and try count; a song missing on every host still stops at the cap', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[35];
    const r = await postNow(song);
    const before = await until(async () => { const j = await getJson(`/jobs/${r.jobId}`); return j.willRetry ? j : null; }, 20_000);
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    await boot();                          // the Air's library sync on boot clears its miss (finding 8), flags stay on
    const after = await getJson(`/jobs/${r.jobId}`);
    expect(after.jobId).toBe(r.jobId);
    expect(after.willRetry).toBe(true);
    expect(after.retryAt).toBe(before.retryAt);
    const j = await waitFinal(r.jobId);
    setFlag('local-reason', false); setFlag('remote-reason', false);
    expect(j.phase).toBe('error');
    expect(j.willRetry).toBe(false);
    // bounded: the restart and the repeated sync did not reset the try count (at most one start per host per try)
    const total = starts(song).length;
    expect(total).toBeGreaterThanOrEqual(2);
    expect(total).toBeLessThanOrEqual(4);
  }, 90_000);
});

describe('rip farm: restart continuity', () => {
  it('a restart seeds the last now request time from the resumed now job', async () => {
    // work left queued by earlier tests would hold the hosts: let it drain first
    resetFlags();
    await until(async () => { const s = await getJson('/status'); return s.queueLanes.now + s.queueLanes.ahead === 0 ? true : null; }, 90_000);
    await sleep(1500);
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const r = await postNow(S[36]);
    await until(() => starts(S[36]).length);
    const createdAt = readQueue(S[36]).createdAt;
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    await boot();
    const st = await getJson('/status');
    // the resumed now job is a recent now request (the quiet window). Resumed stem jobs may enqueue a rip of their own
    // after boot and move it later, so the check is: seeded, and no earlier than the resumed job's createdAt.
    expect(st.lastNowAt, serverLog).toBeGreaterThanOrEqual(createdAt);
    expect((await waitFinal(r.jobId)).phase).toBe('ready');
  }, 90_000);

  it('a restart keeps the job id, lane, order and missingOn of queued work', async () => {
    await quietOver();
    await waitLocalOpen();
    // iMac busy with a now job; the Air misses the song, so the song waits for the iMac (missingOn [air])
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const busyLocal = await postNow(S[20]);
    await until(() => starts(S[20]).length);
    setFlag('remote-hold', false);
    setFlag('remote-reason', true, 'no-match');
    const miss = await postNow(S[21]);               // S[20] holds the iMac; the Air says no-match
    await until(() => { try { return readQueue(S[21]).missingOn?.includes('air'); } catch { return false; } }, 20_000);
    setFlag('remote-reason', false);
    setFlag('remote-hold', true);
    const pl = await post('/rip-collection', { songIds: [S[22], S[23]], ahead: true }); // S[22] on air (held)
    await until(() => starts(S[22]).length);
    const q7 = readQueue(S[23]);
    expect(q7).toMatchObject({ lane: 'ahead', aheadWanted: true });
    const seq7 = q7.seq;
    const seq6 = readQueue(S[22]).seq;
    expect(seq6).toBeLessThan(seq7);                 // requested playlist order is persisted

    // kill the server mid-queue; release the held captures so the orphans finish
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    await boot();
    expect((await getStatus(`/jobs/${miss.jobId}`)), serverLog).toBe(200);
    expect((await getJson(`/jobs/${miss.jobId}`)).jobId).toBe(miss.jobId);
    expect((await getJson(`/jobs/${pl.results[1].jobId}`)).jobId).toBe(pl.results[1].jobId);
    expect(readQueue(S[23])).toMatchObject({ lane: 'ahead', aheadWanted: true, seq: seq7 });
    const done = await waitAll([busyLocal.jobId, miss.jobId, pl.results[0].jobId, pl.results[1].jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready', 'ready']);
    // the Air's library sync after the restart clears its miss, so the Air may take the song again (finding 8)
    expect(starts(S[21]).filter((e) => e.who === 'air').length).toBeLessThanOrEqual(2);
    expect(existsSync(queueFile(S[21]))).toBe(false);
  }, 120_000);
});

describe('rip farm: review fixes', () => {
  it('cancel with ahead:true never kills a now job a listener is waiting for', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const a = await postNow(S[24]);
    const b = await postNow(S[25]);
    await until(() => starts(S[24]).length && starts(S[25]).length);
    const c = await post('/rip-cancel', { songIds: [S[25]], ahead: true });
    expect(c.results[0].status).toBe('kept');
    setFlag('local-hold', false); setFlag('remote-hold', false);
    expect((await waitTerminal(b.jobId)).phase).toBe('ready');
    expect((await waitTerminal(a.jobId)).phase).toBe('ready');
  }, 60_000);

  it('an ahead request that joins a now job makes it a playlist job: a plain cancel demotes it', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const a = await postNow(S[26]);
    const b = await postNow(S[27]);
    await until(() => starts(S[26]).length && starts(S[27]).length);
    const n = await postNow(S[28]);                       // queued behind both
    const pl = await post('/rip-collection', { songIds: [S[28]], ahead: true });
    expect(pl.results[0].jobId).toBe(n.jobId);
    expect((await post('/rip-cancel', { songIds: [S[28]] })).results[0].status).toBe('demoted');
    setFlag('local-hold', false); setFlag('remote-hold', false);
    const done = await waitAll([a.jobId, b.jobId, n.jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready']);
  }, 60_000);

  it('a repeated ahead request adopts the new playlist order; running jobs are not disturbed', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const first = await post('/rip-collection', { songIds: [S[29], S[30]], ahead: true });   // both running
    await until(() => starts(S[29]).length && starts(S[30]).length);
    const second = await post('/rip-collection', { songIds: [S[31], S[32], S[33]], ahead: true });  // queued
    const replan = await post('/rip-collection', { songIds: [S[33], S[31], S[32]], ahead: true });
    expect(second.results?.length, JSON.stringify(second)).toBe(3);
    // the same queued jobs, re-ordered: no new jobs, no dropped jobs
    expect(replan.results.map((x) => x.jobId)).toEqual([second.results[2].jobId, second.results[0].jobId, second.results[1].jobId]);
    // an already-queued job is reported 'inflight' (queued or running), never a new job
    expect(replan.results.every((x) => x.status === 'inflight')).toBe(true);
    expect(replan.counts.inflight).toBe(3);
    setFlag('local-hold', false); setFlag('remote-hold', false);
    const done = await waitAll([...first.results.map((x) => x.jobId), ...replan.results.map((x) => x.jobId)]);
    expect(done.every((j) => j.phase === 'ready')).toBe(true);
    expect(starts(S[33])[0].t).toBeLessThan(starts(S[32])[0].t);
  }, 60_000);
});
