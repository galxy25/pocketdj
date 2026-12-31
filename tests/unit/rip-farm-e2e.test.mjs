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
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, chmodSync, unlinkSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname, basename } from 'node:path';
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

const DIAG_DIR = join(tmpdir(), 'pdj-rip-farm-diag');   // diagnostics that outlive the work dir
const S = Array.from({ length: 80 }, (_, i) => `sng_farm${String(i + 1).padStart(8, '0')}`);
const FLAG_NAMES = ['local-hold', 'remote-hold', 'local-wedge', 'remote-reason', 'local-reason', 'local-probe-fail', 'ssh-down'];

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
// Earlier tests can leave queued work behind; a test that holds the slots must start from an empty queue,
// or the held slot takes an old job first and the test's own job waits behind it.
const drainQueue = async (ms = 90_000) => {
  const ok = await until(async () => {
    const st = await getJson('/status');
    return st.queueLanes.now === 0 && st.queueLanes.ahead === 0 && st.captureHosts.every((h) => !h.busy) ? st : null;
  }, ms);
  expect(ok, 'queue did not drain before the test').toBeTruthy();
};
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
// What is on disk and what the server said, for a failing restart assertion (the queue folder is per test run)
const diag = (songId) => {
  const dir = join(home, '.pocketdj', 'rips', 'queue');
  let listing = [];
  try { listing = readdirSync(dir).map((n) => { const t = readFileSync(join(dir, n), 'utf8'); return n + ' => ' + t.slice(0, 300); }); } catch (e) { listing = [String(e)]; }
  return `\n--- queue folder ---\n${listing.join('\n')}\n--- queue file ${songId} ---\n${(() => { try { return readQueue(songId) && JSON.stringify(readQueue(songId)); } catch (e) { return String(e); } })()}\n--- server log ---\n${serverLog}`;
};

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
    expect(j.willRetry).toBeFalsy();                                       // final: no try left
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
  it('during the retry backoff the origin reads error; a re-post answers the retry id (queued, willRetry, retryAt); the good retry reads ready', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[34];
    const r = await postNow(song);
    expect(await inBackoff(r.jobId), serverLog).toBeTruthy();
    expect((await getJson('/jobs/' + r.jobId)).phase).toBe('error');   // the origin keeps its error
    const re = await postNow(song);                                    // a re-post joins the retry
    expect(re.jobId).not.toBe(r.jobId);
    expect(re.phase, JSON.stringify(re)).toBe('queued');
    expect(re.willRetry).toBe(true);
    expect(typeof re.retryAt).toBe('number');
    const st = await getJson('/status/' + song);          // GET /status/:songId during the backoff answers the retry id
    expect(st.job.jobId, JSON.stringify(st)).toBe(re.jobId);
    expect(st.job.phase).toBe('queued');
    const during = await getJson('/jobs/' + re.jobId);
    expect(during.phase).toBe('queued');
    expect(during.willRetry).toBe(true);
    expect(during.retryAt).toBe(re.retryAt);
    expect(during.error).toBeNull();
    setFlag('local-reason', false); setFlag('remote-reason', false);   // the next try finds it
    const j = await waitFinal(re.jobId);
    expect(j.phase).toBe('ready');
    expect(j.error).toBeNull();
    expect(j.willRetry).toBeUndefined();
    expect(j.retryAt).toBeUndefined();
  }, 60_000);

  it('a restart during the backoff keeps the retry id, retryAt and try count; a song missing on every host still stops at the cap', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[35];
    const r = await postNow(song);
    expect(await inBackoff(r.jobId), serverLog).toBeTruthy();
    const re = await postNow(song);                       // the retry's own id, as the app holds it now
    const before = await getJson('/jobs/' + re.jobId);
    expect(before.willRetry).toBe(true);
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    await boot();                          // the Air's library sync on boot clears its miss (finding 8), flags stay on
    const after = await getJson('/jobs/' + re.jobId);
    expect(after.jobId).toBe(re.jobId);
    expect(after.willRetry).toBe(true);
    expect(after.retryAt).toBe(before.retryAt);
    const j = await waitFinal(re.jobId);
    setFlag('local-reason', false); setFlag('remote-reason', false);
    expect(j.phase).toBe('error');
    expect(j.willRetry).toBe(false);
    // bounded: the restart and the repeated sync did not reset the try count (at most one start per host per try)
    const total = starts(song).length;
    expect(total).toBeGreaterThanOrEqual(2);
    expect(total).toBeLessThanOrEqual(4);
  }, 90_000);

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
    await drainQueue();
    // iMac busy with a now job; the Air misses the song, so the song waits for the iMac (missingOn [air])
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const busyLocal = await postNow(S[20]);
    const startedNow = await until(() => starts(S[20]).length);
    expect(startedNow, `POST said ${JSON.stringify(busyLocal)}\nSTATUS ${JSON.stringify(await getJson('/status'))}\n${diag(S[20])}\n${serverLog}`).toBeTruthy();
    setFlag('remote-hold', false);
    setFlag('remote-reason', true, 'no-match');
    const miss = await postNow(S[21]);               // S[20] holds the iMac; the Air says no-match
    expect(await until(() => { try { return readQueue(S[21]).missingOn?.includes('air'); } catch { return false; } }, 20_000), diag(S[21])).toBe(true);
    setFlag('remote-reason', false);
    setFlag('remote-hold', true);
    const pl = await post('/rip-collection', { songIds: [S[22], S[23]], ahead: true }); // S[22] on air (held)
    expect(await until(() => starts(S[22]).length), diag(S[22])).toBeTruthy();
    mkdirSync(DIAG_DIR, { recursive: true });
    writeFileSync(join(DIAG_DIR, `${basename(work)}-pre-kill-S21.txt`), diag(S[21]));   // the queue as it is at the kill (kept)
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
    expect((await getStatus(`/jobs/${miss.jobId}`)), `POST said ${JSON.stringify(miss)}` + diag(S[21])).toBe(200);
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

// Phase 4 (re-review A-E). Songs S[40..55] are used by these tests only.
const HOLD_BOTH = () => { setFlag('local-hold', true); setFlag('remote-hold', true); };
const RELEASE_BOTH = () => { setFlag('local-hold', false); setFlag('remote-hold', false); };
const HASH_FILE_NAME = 'capture-hash';
let HASH_FILE = '';
// The backoff as /status lists it (the client's id is the origin id). A re-post answers the retry's own id.
const inBackoff = (originId, ms = 20_000) => until(async () => (await getJson('/status')).retrying.find((r) => r.jobId === originId) || null, ms);

describe('rip farm: re-review fixes (B, C, E)', () => {
  it('B: Stop during a retry backoff cancels the job: no further try starts', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const r = await postNow(S[40]);
    expect(await inBackoff(r.jobId)).toBeTruthy();
    const re = await postNow(S[40]);                     // the retry's own id
    const c = await post('/rip-cancel', { songIds: [S[40]] });
    setFlag('local-reason', false); setFlag('remote-reason', false);
    expect(c.results[0].status, JSON.stringify(c)).toBe('canceled');
    const before = starts(S[40]).length;
    await sleep(5500);                                   // past the 4 s backoff: no re-enqueue
    expect(starts(S[40]).length).toBe(before);
    const j = await getJson('/jobs/' + re.jobId);
    expect(j.phase).toBe('error');
    expect(j.error).toBe('canceled');
    expect(j.willRetry).toBeFalsy();
  }, 60_000);

  it('B: a playlist cancel (ahead:true) during a retry backoff cancels the job', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const pl = await post('/rip-collection', { songIds: [S[41]], ahead: true });
    const origin = pl.results[0].jobId;
    expect(await inBackoff(origin), serverLog).toBeTruthy();
    const re = (await post('/rip-collection', { songIds: [S[41]], ahead: true })).results[0];   // the retry's own id
    const c = await post('/rip-cancel', { songIds: [S[41]], ahead: true });
    setFlag('local-reason', false); setFlag('remote-reason', false);
    expect(c.results[0].status).toBe('canceled');
    const before = starts(S[41]).length;
    await sleep(5500);
    expect(starts(S[41]).length).toBe(before);
    expect((await getJson('/jobs/' + re.jobId)).error).toBe('canceled');
  }, 60_000);

  it('C: many re-posts during a retry backoff join the retry: no early try, the try count and the timer stay', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const song = S[42];
    const r = await postNow(song);
    const e0 = await inBackoff(r.jobId);
    expect(e0).toBeTruthy();
    const startsBefore = starts(song).length;
    const ids = new Set();
    for (let i = 0; i < 8; i++) {
      // half through /rip, half through a playlist re-post (no playlist id, so nothing is dropped)
      const row = i % 2 ? await postNow(song) : (await post('/rip-collection', { songIds: [song], ahead: true })).results[0];
      ids.add(row.jobId);
      expect(row.willRetry, JSON.stringify(row)).toBe(true);
      expect(row.retryAt).toBe(e0.retryAt);
      if (i % 2) expect(row.phase).toBe('queued');
    }
    expect(ids.size).toBe(1);
    expect([...ids][0]).not.toBe(r.jobId);
    const st = (await getJson('/status')).retrying.find((x) => x.jobId === r.jobId);
    expect(st?.attempt).toBe(e0.attempt);
    expect(st?.retryAt).toBe(e0.retryAt);
    expect(starts(song).length).toBe(startsBefore);     // nothing started early
    setFlag('local-reason', false); setFlag('remote-reason', false);
    const j = await waitFinal([...ids][0]);
    expect(j.phase).toBe('ready');
    expect(starts(song).length).toBeLessThanOrEqual(4);
  }, 60_000);

  it('E: a re-post of a playlist cancels the queued songs it dropped (they do not stay ahead)', async () => {
    await quietOver();
    await waitLocalOpen();
    HOLD_BOTH();
    const a = await postNow(S[43]);
    const b = await postNow(S[44]);
    await until(() => starts(S[43]).length && starts(S[44]).length);
    const pl = await post('/rip-collection', { songIds: [S[45], S[46], S[47]], ahead: true, playlistId: 'E1' });
    expect(pl.counts.queued).toBe(3);
    const re = await post('/rip-collection', { songIds: [S[46]], ahead: true, playlistId: 'E1' });
    expect(re.results[0].jobId).toBe(pl.results[1].jobId);
    const dropped = [pl.results[0].jobId, pl.results[2].jobId];
    const left = await Promise.all(dropped.map((id) => getJson('/jobs/' + id)));
    expect(left.map((j) => j.error)).toEqual(['canceled', 'canceled']);
    RELEASE_BOTH();
    const done = await waitAll([a.jobId, b.jobId, re.results[0].jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready']);
  }, 60_000);

  it('E: a re-post keeps the library misses and the miss clock of a waiting song', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true);                       // S[49] holds the iMac
    const dummyLocal = await postNow(S[49]);
    await until(() => starts(S[49]).length);
    setFlag('remote-hold', true);
    const dummyAir = await postNow(S[50]);             // the Air is busy with it
    await until(() => starts(S[50]).length);
    setFlag('local-reason', true, 'no-match');         // the iMac misses S[48]
    const waiting = await postNow(S[48]);              // queued: both hosts busy
    setFlag('local-hold', false);                      // S[49] ends; S[48] is taken by the iMac and misses there
    expect(await until(async () => (readQueue(S[48]).missingOn || []).length > 0 ? true : null, 20_000)).toBe(true);
    const before = readQueue(S[48]);
    const re = await post('/rip-collection', { songIds: [S[48]], ahead: true });
    expect(re.results[0].jobId).toBe(waiting.jobId);
    const after = readQueue(S[48]);
    expect(after.missingOn).toEqual(before.missingOn);  // not cleared by a re-post
    setFlag('local-reason', false);
    setFlag('remote-hold', false);                     // the Air is free: it takes the song
    const done = await waitTerminal(waiting.jobId);
    await waitTerminal(dummyLocal.jobId); await waitTerminal(dummyAir.jobId);
    expect(done.phase).toBe('ready');
    expect(starts(S[48]).some((e) => e.who === 'air')).toBe(true);
  }, 90_000);
});

describe('rip farm: re-review fixes (D, A), with a fast sync tick and a short lost-host window', () => {
  it('D: after a restart the iMac takes no ahead capture before a configured host has synced once', async () => {
    await quietOver();
    await waitLocalOpen();
    HOLD_BOTH();
    const nl = await postNow(S[51]);
    const na = await postNow(S[52]);
    await until(() => starts(S[51]).length && starts(S[52]).length);
    const pl = await post('/rip-collection', { songIds: [S[53]], ahead: true });   // queued, ahead-only
    expect(pl.results[0].status, JSON.stringify(pl)).toBe('queued');
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    setFlag('ssh-down', true);                         // the Air cannot sync after the restart
    envCache.RIP_TEST_CAPTURE_SYNC_MS = '1000';
    envCache.RIP_TEST_HOST_LOST_MS = '4000';
    HASH_FILE = join(work, HASH_FILE_NAME);
    envCache.RIP_TEST_CAPTURE_HASH_FILE = HASH_FILE;
    writeFileSync(HASH_FILE, 'h1');
    await boot();
    await sleep(QUIET_MS + 2500);                      // past the quiet window: the old rule would now take it
    expect(starts(S[53]).filter((e) => e.who === 'local').length, serverLog).toBe(0);
    setFlag('ssh-down', false);
    await until(async () => (await hostRow('air'))?.ready ? true : null, 30_000);
    const j = await waitTerminal(pl.results[0].jobId, 60_000);
    expect(j.phase).toBe('ready');
    await waitAll([nl.jobId, na.jobId].map((x) => x));
  }, 120_000);

  it('A: a sleeping or offline host does not hold a library miss for 45 minutes: the miss stands everywhere', async () => {
    await quietOver();
    await waitLocalOpen();
    await until(async () => (await hostRow('air'))?.ready ? true : null, 30_000);
    setFlag('ssh-down', true);                          // the Air goes dark
    writeFileSync(HASH_FILE, 'h2');                     // a changed code hash makes the next tick re-sync it: the stop fails, so it is unready
    expect(await until(async () => (await hostRow('air'))?.ready ? null : true, 15_000), serverLog).toBe(true);
    await sleep(4500);                                  // the Air has not been usable for longer than the lost window
    setFlag('local-reason', true, 'no-match');
    const t0 = Date.now();
    const r = await postNow(S[54]);
    const sawRetry = await until(async () => { const j = await getJson('/jobs/' + r.jobId); return j.willRetry || j.phase === 'error' ? j : null; }, 12_000);
    const took = Date.now() - t0;
    setFlag('local-reason', false);
    setFlag('ssh-down', false);
    expect(sawRetry, serverLog).toBeTruthy();
    expect(took).toBeLessThan(10_000);                  // not the 15 s bound of this server, and never the 45 min of the old rule
    const re = await postNow(S[54]);                   // a re-post joins the backoff: the retry's own id
    const j = await waitFinal(re.jobId);
    expect(j.phase).toBe('ready');
  }, 90_000);
});

describe('rip farm: plan groups and the lost-host grace (after review)', () => {
  it('a playlist that lists a song a listener already took is recorded: a plain cancel keeps it, and the other playlist drop does not cancel it', async () => {
    await quietOver();
    await waitLocalOpen();
    await drainQueue();
    HOLD_BOTH();
    await postNow(S[66]);
    await postNow(S[67]);                                // both slots busy, so x stays queued
    await until(() => starts(S[66]).length && starts(S[67]).length);
    const x = S[68];
    const b = await post('/rip-collection', { songIds: [x], ahead: true, playlistId: 'B' });
    const xid = b.results[0].jobId;
    const listener = await postNow(x);                   // a listener takes x: now lane, still queued
    expect(listener.jobId).toBe(xid);
    await post('/rip-collection', { songIds: [x], ahead: true, playlistId: 'A' });   // playlist A lists x too
    const cancel = await post('/rip-cancel', { songIds: [x] });                      // the listener cancels
    expect(cancel.results[0].status, JSON.stringify(cancel)).toBe('demoted');
    await post('/rip-collection', { songIds: [S[69]], ahead: true, playlistId: 'B' }); // B drops x
    const xj = await getJson('/jobs/' + xid);
    expect(xj.error, JSON.stringify(xj)).not.toBe('canceled');
    // x must still be queued: a 'searching' phase would mean a slot freed while both were meant to be held
    const dbg = JSON.stringify({ captureHosts: (await getJson('/status')).captureHosts, captureEvents: starts(x), B: starts(S[66]).length, A: starts(S[67]).length }) + diag(x);
    expect(xj.phase, dbg).toBe('queued');                // x survives for A
    RELEASE_BOTH();
    const done = await waitTerminal(xid);
    expect(done.phase).toBe('ready');
  }, 90_000);

  it('a quiet stretch longer than the lost-host window, then a short Air outage: a song the iMac cannot play waits for the Air instead of failing', async () => {
    await drainQueue();
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    envCache.RIP_TEST_CAPTURE_SYNC_MS = '1000';
    envCache.RIP_TEST_HOST_LOST_MS = '4000';
    HASH_FILE = join(work, HASH_FILE_NAME);
    envCache.RIP_TEST_CAPTURE_HASH_FILE = HASH_FILE;
    writeFileSync(HASH_FILE, 'g1');
    await boot();
    await waitLocalOpen();
    await until(async () => (await hostRow('air'))?.ready ? true : null, 30_000);
    await sleep(5500);                                   // quiet: longer than the 4 s window, nothing pumped
    setFlag('ssh-down', true);
    writeFileSync(HASH_FILE, 'g2');                      // the next sync tick cannot stop the Air: it goes out of service
    expect(await until(async () => (await hostRow('air'))?.ready ? null : true, 15_000), serverLog).toBe(true);
    setFlag('local-reason', true, 'no-match');           // the iMac cannot play it
    const r = await postNow(S[74]);
    await sleep(2000);
    const mid = await getJson('/jobs/' + r.jobId);
    expect(mid.phase, serverLog).not.toBe('error');      // the Air is out for a moment: the song waits for it
    setFlag('ssh-down', false);
    setFlag('local-reason', false);
    const j = await waitFinal(r.jobId);
    expect(j.phase).toBe('ready');
  }, 120_000);
});

describe('rip farm: restart window (listener up, queue, manifest)', () => {
  it('a queued job is visible at once after a restart while S3 is unavailable, and runs once the manifest loads', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const r = await postNow(S[55]);
    await until(() => starts(S[55]).length);
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    const awsFail = join(flags, 'aws-load-fail');
    writeFileSync(awsFail, '1');                      // the manifest read fails like a dropped network
    envCache.FAKE_AWS_LOAD_FAIL = awsFail;
    envCache.RIP_TEST_MANIFEST_RETRY_MS = '1000';
    await boot();
    const res = await fetch(`${base}/jobs/${r.jobId}`, { headers: AUTH });
    const seen = await res.json().catch(() => ({}));
    expect(res.status, diag(S[55])).toBe(200);
    expect(seen.jobId).toBe(r.jobId);
    expect(seen.phase).toBe('queued');
    unlinkSync(awsFail);                              // S3 answers: the retry timer loads the manifest, then the job runs
    const j = await waitFinal(r.jobId, 60_000);
    delete envCache.FAKE_AWS_LOAD_FAIL;
    delete envCache.RIP_TEST_MANIFEST_RETRY_MS;
    expect(j.phase, diag(S[55])).toBe('ready');
  }, 120_000);

  it('a corrupt queue record is kept aside and reported on restart, never silently skipped', async () => {
    // the server is stopped before the bad record is written, so nothing can rewrite it first
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    await sleep(200);
    resetFlags();
    const bad = queueFile('sng_corrupt_probe');
    writeFileSync(bad, '{"songId": "sng_corrupt_probe", "jobI');
    await boot();
    expect(existsSync(`${bad}.corrupt`), diag('sng_corrupt_probe')).toBe(true);
    expect(existsSync(bad)).toBe(false);
    expect(serverLog).toMatch(/is unreadable/);
  }, 60_000);
});

// Playlist ids, backoff phases and the worker's on-disk error window (re-review items 2-5).
describe('rip farm: playlists, backoff phases and the on-disk error window', () => {
  it('two playlists: a re-post drops only its own songs, and a song listed by both stays until both drop it', async () => {
    await quietOver();
    await waitLocalOpen();
    HOLD_BOTH();
    const a = await postNow(S[43]);
    const b = await postNow(S[44]);
    await until(() => starts(S[43]).length && starts(S[44]).length);
    const pA = await post('/rip-collection', { songIds: [S[56], S[57], S[58]], ahead: true, playlistId: 'A' });
    const pB = await post('/rip-collection', { songIds: [S[56], S[59]], ahead: true, playlistId: 'B' });   // a second playlist, a second device
    expect(pB.results[0].jobId).toBe(pA.results[0].jobId);                                             // the same song, not a new job
    await post('/rip-collection', { songIds: [S[56]], ahead: true, playlistId: 'A' });               // A drops S[57], S[58]
    const dropped = await Promise.all([pA.results[1].jobId, pA.results[2].jobId].map((id) => getJson('/jobs/' + id)));
    expect(dropped.map((j) => j.error)).toEqual(['canceled', 'canceled']);
    const stillB = await getJson('/jobs/' + pB.results[1].jobId);
    expect(stillB.phase, 'S[59] is still listed by B').toBe('queued');
    expect((await getJson('/jobs/' + pA.results[0].jobId)).phase, 'S[56] is listed by B too').toBe('queued');
    await post('/rip-collection', { songIds: [S[59]], ahead: true, playlistId: 'B' });              // B drops S[56]
    expect((await getJson('/jobs/' + pA.results[0].jobId)).phase, 'S[56] is still listed by A').toBe('queued');
    RELEASE_BOTH();
    const done = await waitAll([a.jobId, b.jobId, pA.results[0].jobId, pB.results[1].jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready', 'ready']);
  }, 90_000);

  it('no playlist id (today\'s apps): a re-post never drops anything', async () => {
    await quietOver();
    await waitLocalOpen();
    await drainQueue();
    HOLD_BOTH();
    const a = await postNow(S[70]);
    const b = await postNow(S[71]);
    expect(a.jobId, JSON.stringify(a)).toBeTruthy();
    expect(b.jobId, JSON.stringify(b)).toBeTruthy();
    await until(() => starts(S[70]).length && starts(S[71]).length);
    const first = await post('/rip-collection', { songIds: [S[72], S[73]], ahead: true });
    expect(first.results[1].jobId, JSON.stringify(first)).toBeTruthy();
    await post('/rip-collection', { songIds: [S[72]], ahead: true });
    // not dropped: the song is still wanted (it may already be searching or ripping by now)
    expect((await getJson('/jobs/' + first.results[1].jobId)).error).not.toBe('canceled');
    RELEASE_BOTH();
    const done = await waitAll([a.jobId, b.jobId, first.results[0].jobId, first.results[1].jobId]);
    expect(done.map((j) => j.phase)).toEqual(['ready', 'ready', 'ready', 'ready']);
  }, 90_000);

  it('a re-post drops a song in a retry backoff; the re-post answers the retry id (queued, willRetry); the origin reads error; /status uses the client id', async () => {
    await quietOver();
    setFlag('local-reason', true, 'no-match');
    setFlag('remote-reason', true, 'no-match');
    const pl = await post('/rip-collection', { songIds: [S[62], S[63]], ahead: true, playlistId: 'C' });
    const origin = pl.results[0].jobId;
    expect(await inBackoff(origin), serverLog).toBeTruthy();
    const again = await post('/rip-collection', { songIds: [S[62]], ahead: true, playlistId: 'C' });  // S[63] is dropped
    const row = again.results[0];
    expect(row.jobId).not.toBe(origin);                   // the retry's own id
    expect(row.willRetry).toBe(true);
    expect(typeof row.retryAt).toBe('number');
    const rj = await getJson('/jobs/' + row.jobId);
    expect(rj.phase).toBe('queued');
    expect(rj.willRetry).toBe(true);
    expect((await getJson('/jobs/' + origin)).phase).toBe('error');   // the origin keeps its error
    const st = await getJson('/status');
    expect(st.retrying.find((r) => r.songId === S[62])?.jobId).toBe(origin);
    expect(st.retrying.find((r) => r.songId === S[63])).toBeUndefined();  // the dropped song's retry is gone
    const beforeStarts = starts(S[62]).length;
    setFlag('local-reason', false); setFlag('remote-reason', false);
    const ok = await waitFinal(row.jobId);
    expect(ok.phase).toBe('ready');
    expect(starts(S[62]).length).toBeGreaterThan(beforeStarts);
  }, 90_000);

  it('a worker\'s on-disk error is not final while its slot still holds the job', async () => {
    await quietOver();
    await waitLocalOpen();
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const r = await postNow(S[64]);
    await until(() => starts(S[64]).length);
    // what a worker writes when it fails, before the server has decided on a retry
    const dir = join(home, '.pocketdj', 'rips', 'jobs');
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, `${r.jobId}.json`), JSON.stringify({ jobId: r.jobId, songId: S[64], phase: 'error', error: 'capture failed' }));
    const mid = await getJson('/jobs/' + r.jobId);
    expect(mid.phase, JSON.stringify(mid)).not.toBe('error');
    RELEASE_BOTH();
    const done = await waitTerminal(r.jobId);
    expect(done.phase).toBe('ready');
  }, 60_000);
});
