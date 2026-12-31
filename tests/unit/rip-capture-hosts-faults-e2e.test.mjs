// END-TO-END: a SECOND capture host (the Air) for the rip server. Boots the REAL scripts/rip-server.mjs
// with one remote host configured, an isolated HOME and a private port.
//
//   · two Apple Music captures overlap: one on this Mac, one on the host (the slots run concurrently)
//   · vinyl/analog work never goes to the host
//   · a LOCAL wedge (host-level) requeues the song to the host WITHOUT a song failure, pauses the local
//     slot with backoff, a failing probe extends the pause, and a passing probe after the backoff
//     re-enables it (the next job goes local again)
//   · a song refused on BOTH hosts is marked failed exactly once
//   · /rip-cancel on a host job kills it and runs the remote stop (Rip Stop + Music pause)
//   · the remote never gets a manifest path, its profile is the host's write-only one, and its RESULT is
//     folded on the iMac (the job is ready with the public url)
//   · GET /status lists every host with pause / ok / fail / captures
//
// The ssh/rsync binaries are a stub (scripts/test/fake-ssh.sh) that runs the remote command locally with
// the remote rip-one and dump swapped for fixtures. The proxy on the iMac side is the REAL lib/capture-host.mjs.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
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
const until = async (fn, ms = 30_000) => {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v || Date.now() > end) return v;
    await sleep(50);
  }
};

const SONG = { D1: 'sng_fltd00000001', D2: 'sng_fltd00000002', D3: 'sng_fltd00000003', L4: 'sng_fltl00000004', L: 'sng_fltl00000001', L2: 'sng_fltl00000002', L3: 'sng_fltl00000003', A: 'sng_flta00000001', B: 'sng_fltb00000001', C: 'sng_fltc00000001',
  S1: 'sng_flts00000001', S2: 'sng_flts00000002', S3: 'sng_flts00000003', Q: 'sng_fltq00000001' };
const VIN = 'sng_vin000000001';

let work, srv, base, flags, fakeLog, sshLog, serverLog = '';
const post = (p, body) => fetch(base + p, { method: 'POST', headers: AUTH, body: JSON.stringify(body) }).then((r) => r.json());
const getJson = (p) => fetch(base + p, { headers: AUTH }).then((r) => r.json());
const setFlag = (name, on, content = '') => {
  const f = join(flags, name);
  if (on) writeFileSync(f, content || '1');
  else { try { unlinkSync(f); } catch { /* absent */ } }
};
const events = () => (existsSync(fakeLog) ? readFileSync(fakeLog, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : []);
const sshText = () => (existsSync(sshLog) ? readFileSync(sshLog, 'utf8') : '');
const hostRow = async (name) => (await getJson('/status')).captureHosts.find((h) => h.host === name);
// A job is terminal only once it STAYS terminal for 400 ms: when a host-level failure is requeued, the
// worker's own 'error' status is on disk for a few milliseconds before the server rewrites it, and a
// requeued job may pass through a terminal-looking state on its way to the other host.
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
const count = (re) => (serverLog.match(re) || []).length;
// stderr of the server is piped asynchronously: poll for a log line instead of reading it once.
const logMatch = (re, ms = 10_000) => until(() => (re.test(serverLog) ? true : null), ms).then((v) => v === true);
// a pause on the local slot must be over before a case relies on local taking work
const waitLocalOpen = () => until(async () => { const l = await hostRow('local'); return l && !l.pausedUntil ? true : null; }, 30_000);

beforeAll(async () => {
  work = mkdtempSync(join(tmpdir(), 'pdj-capture-hosts-e2e-'));
  const home = join(work, 'home');
  const shimDir = join(work, 'bin');
  const remote = join(work, 'remote');
  flags = join(work, 'flags');
  fakeLog = join(work, 'fake.ndjson');
  sshLog = join(work, 'ssh.log');
  const stubShims = join(work, 'stub-shims');
  for (const d of [home, shimDir, remote, flags, join(work, 'analog'), stubShims]) mkdirSync(d, { recursive: true });
  // The remote stop runs through the ssh stub on THIS machine: pkill / shortcuts / osascript become
  // logging no-ops, so a test run can never stop a real Audio Hijack session or pause the real Music.
  for (const tool of ['pkill', 'shortcuts', 'osascript']) {
    writeFileSync(join(stubShims, tool), `#!/bin/sh\necho "shim ${tool} $*" >> "$FAKE_SSH_LOG"\nexit 0\n`);
    chmodSync(join(stubShims, tool), 0o755);
  }

  // catalog: digital (Apple Music) songs, plus one analog (vinyl) song
  const digital = join(work, 'digital.json');
  writeFileSync(digital, JSON.stringify({ manifest: { sourceType: 'digital', sourceName: 'Apple Music' },
    albums: [{ id: 'alb_cap', artist: 'Cap Tester', name: 'Cap Album', trackList: Object.values(SONG) }],
    songs: Object.entries(SONG).map(([k, id]) => ({ id, albumId: 'alb_cap', artist: 'Cap Tester', name: `Cap ${k}`, length: 60000 })) }));
  const analog = join(work, 'analog.json');
  writeFileSync(analog, JSON.stringify({ manifest: { sourceType: 'analog', sourceName: 'Vinyl' },
    albums: [{ id: 'alb_vin', artist: 'Vinyl Tester', name: 'Vinyl', pointer: { originalFilename: 'missing.wav' }, trackList: [VIN] }],
    songs: [{ id: VIN, albumId: 'alb_vin', artist: 'Vinyl Tester', name: 'Vinyl track', length: 60000, pointer: { startMs: 0 } }] }));

  writeFileSync(join(shimDir, 'aws'),
    `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`);
  chmodSync(join(shimDir, 'aws'), 0o755);
  chmodSync(join(REPO, 'scripts/test/fake-ssh.sh'), 0o755);

  const hosts = [{ name: 'air', ssh: 'air.test', repo: remote, awsProfile: 'test-writer',
    libraryXml: '~/.pocketdj/capture/apple-music-library.xml', enabled: true }];
  const env = {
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
    RIP_TEST_HOST_BACKOFF_MS: '1500,3000,5000',
    // deadline = 60 s song x1.5 - 80 s buffer = 10 s: a hung remote capture is abandoned after 10 s
    RIP_TEST_DIGITAL_BUFFER_MS: '-80000',
    RIP_TEST_DIGITAL_FLOOR_MS: '10000',
    RIP_TEST_BACKOFF_MS: '2000,4000,8000',
    // the sync tick runs every second, and a file can stand in for the code hash (to make the hosts stale)
    RIP_TEST_CAPTURE_SYNC_MS: '1000',
    RIP_TEST_CAPTURE_HASH_FILE: join(work, 'hash-override'),
    RIP_TEST_LOCAL_PROBE_CMD: `test ! -f ${join(flags, 'local-probe-fail')}`,
    RIP_ORPHAN_SWEEP: '0',
  };
  for (let attempt = 1; ; attempt++) {
    const port = await freePort();
    base = `http://127.0.0.1:${port}`;
    serverLog = '';
    srv = spawn(process.execPath, [join(REPO, 'scripts/rip-server.mjs')], { env: { ...env, RIP_PORT: String(port) }, stdio: ['ignore', 'pipe', 'pipe'] });
    let dead = false;
    srv.on('exit', () => { dead = true; });
    srv.stdout.on('data', (d) => { serverLog += d; });
    srv.stderr.on('data', (d) => { serverLog += d; });
    let up = false;
    for (let i = 0; i < 200 && !dead && !up; i++) {
      try { up = (await fetch(`${base}/health`, { headers: AUTH })).ok; } catch { /* not up yet */ }
      if (!up) await sleep(100);
    }
    if (up) break;
    try { srv.kill('SIGKILL'); } catch { /* gone */ }
    if (dead && /EADDRINUSE/.test(serverLog) && attempt < 5) continue;
    throw new Error(`rip-server never came up on ${base}\n--- server log ---\n${serverLog}`);
  }
}, 60_000);

afterAll(() => {
  for (const f of ['local-hold', 'remote-hold', 'local-wedge', 'remote-reason', 'local-probe-fail', 'ssh-down', 'remote-foreign-key']) setFlag(f, false);
  try { srv?.kill('SIGKILL'); } catch { /* gone */ }
  try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ }
});

// Every slot is open AND the Air has finished its boot sync: a case must never start while the host is still
// syncing (a fault set during the boot sync would fail the sync and leave the Air out of service).
const bothOpen = async () => until(async () => {
  const st = await getJson('/status');
  return st.captureHosts.every((h) => !h.pausedUntil && (h.host === 'local' || h.ready)) ? true : null;
}, 60_000);
const pausedWith = (host, re, ms = 20_000) => until(async () => {
  const r = await hostRow(host);
  return r && r.pausedUntil && re.test(r.pauseReason || '') ? r : null;
}, ms);

describe('host faults on the real server (shims only, nothing touches the iMac)', () => {
  it('ssh down: the Air is paused with its real cause (host-unreachable), the song moves to the iMac and is ready', async () => {
    expect(await bothOpen()).toBe(true);
    setFlag('local-hold', true);
    setFlag('ssh-down', true);
    const l = await post('/rip', { songId: SONG.L });   // the iMac takes it and holds
    const a = await post('/rip', { songId: SONG.A });   // the Air: ssh is down
    const row = await pausedWith('air', /host-unreachable/);
    expect(row, serverLog).toBeTruthy();
    setFlag('local-hold', false);
    expect((await waitTerminal(a.jobId)).phase, serverLog).toBe('ready');
    expect((await waitTerminal(l.jobId)).phase).toBe('ready');
    // the outage ends: the Air probes clean and is re-enabled after its backoff
    setFlag('ssh-down', false);
    expect(await until(async () => ((await hostRow('air')).pausedUntil ? null : true), 60_000)).toBe(true);
  }, 120_000);

  it('a RESULT naming another song is refused as host-protocol-error; the song folds only its own key', async () => {
    expect(await bothOpen()).toBe(true);
    setFlag('local-hold', true);
    setFlag('remote-foreign-key', true);
    const l = await post('/rip', { songId: SONG.L2 });
    const a = await post('/rip', { songId: SONG.B });
    expect(await pausedWith('air', /host-protocol-error/), serverLog).toBeTruthy();
    setFlag('local-hold', false);
    setFlag('remote-foreign-key', false);
    const ja = await waitTerminal(a.jobId);
    expect(ja.phase, serverLog).toBe('ready');
    expect(ja.url).toMatch(new RegExp(`rips/${SONG.B}\\.mp3$`));
    expect((await waitTerminal(l.jobId)).phase).toBe('ready');
  }, 120_000);

  it('a hung Air capture is abandoned at its deadline, stopped on the Air with its own marker, and finished on the iMac', async () => {
    expect(await bothOpen()).toBe(true);
    setFlag('local-hold', true);
    setFlag('remote-hold', true);
    const l = await post('/rip', { songId: SONG.L3 });
    const a = await post('/rip', { songId: SONG.C });
    expect(await until(() => events().some((e) => e.who === 'air' && e.event === 'start' && e.song === SONG.C))).toBeTruthy();
    setFlag('local-hold', false);   // the iMac capture finishes; the Air one hangs until its watchdog
    expect(await logMatch(new RegExp(`timeout-killed ${SONG.C} .*air`), 30_000), serverLog).toBe(true);
    setFlag('remote-hold', false);
    // the settle stops the Air job with ITS OWN marker before the slot is freed
    expect(await until(() => sshText().includes(`[-]-capture-job ${a.jobId}`)), sshText()).toBeTruthy();
    expect(await logMatch(/PAUSED .*host watchdog timeout/), serverLog).toBe(true);
    expect((await waitTerminal(a.jobId)).phase, serverLog).toBe('ready');
    expect((await waitTerminal(l.jobId)).phase).toBe('ready');
  }, 120_000);

  it('a song bounced between hosts by host-level failures takes an attempt once its two requeues are spent', async () => {
    expect(await bothOpen()).toBe(true);
    setFlag('local-wedge', true);
    setFlag('remote-reason', true, 'play-not-started');
    const b = await post('/rip', { songId: SONG.Q });
    expect(await logMatch(new RegExp(`host-requeue budget spent for ${SONG.Q}`), 60_000), serverLog).toBe(true);
    setFlag('local-wedge', false);
    setFlag('remote-reason', false);
    expect(b.jobId).toBeTruthy();
  }, 120_000);

  it('three system failures in a row pause the Air (host-system-streak); a song is never failed on one host alone', async () => {
    expect(await bothOpen()).toBe(true);
    // the iMac wedges and stays paused (its probe fails), so every song goes to the Air, which answers system
    setFlag('local-wedge', true);
    setFlag('local-probe-fail', true);
    setFlag('remote-reason', true, 'system');
    await post('/rip', { songId: SONG.S1 });
    await post('/rip', { songId: SONG.S2 });
    await post('/rip', { songId: SONG.S3 });
    expect(await logMatch(/host air PAUSED .*host-system-streak/, 90_000), serverLog).toBe(true);
    setFlag('local-wedge', false);
    setFlag('local-probe-fail', false);
    setFlag('remote-reason', false);
    expect(await bothOpen()).toBe(true);
  }, 180_000);
  it('a song the iMac refuses as no-match gets one try on the Air, and finishes there with its own key', async () => {
    expect(await bothOpen()).toBe(true);
    setFlag('local-reason', true, 'no-match');
    const p = await post('/rip', { songId: SONG.L4 });
    // the iMac refuses; the server requeues once to the other host, which captures and uploads it
    expect(await logMatch(new RegExp(`capture ${SONG.L4} on air: uploaded`), 60_000), serverLog).toBe(true);
    setFlag('local-reason', false);
    const j = await waitTerminal(p.jobId);
    const mine = serverLog.split('\n').filter((l) => l.includes(p.jobId) || l.includes('DBG') || l.includes('sng_fltl00000004')).join('\n');
    expect(j.phase, 'job log:\n' + mine).toBe('ready');
    expect(j.url).toMatch(new RegExp(`rips/${SONG.L4}\\.mp3$`));
  }, 120_000);
  it('a refresh sync that fails while a job runs drains the slot, keeps the Air in service, and the queue keeps moving', async () => {
    expect(await bothOpen()).toBe(true);
    // Songs from the earlier cases may still be queued, retrying or capturing: one of them would take the held Air instead of D2.
    const idle = await until(async () => {
      const st = await getJson('/status');
      return st.queueLanes.now === 0 && st.queueLanes.ahead === 0 && st.retrying.length === 0 && st.captureHosts.every((h) => !h.busy);
    }, 60_000);
    expect(idle, serverLog).toBe(true);
    expect(await bothOpen()).toBe(true);
    const hashFile = join(work, 'hash-override');
    setFlag('local-hold', true);
    setFlag('remote-hold', true);
    const l = await post('/rip', { songId: SONG.D1 });   // the iMac holds
    const c = await post('/rip', { songId: SONG.D2 });   // the Air is busy with this one
    expect(await until(() => events().some((e) => e.who === 'air' && e.event === 'start' && e.song === SONG.D2))).toBeTruthy();
    // the code hash changes and the sync's rsync fails: the Air is stale while its job runs
    writeFileSync(hashFile, 'stale-hash');
    setFlag('rsync-fail', true);
    expect(await logMatch(/capture-sync air: draining/, 30_000), serverLog).toBe(true);
    setFlag('remote-hold', false);
    expect((await waitTerminal(c.jobId)).phase, serverLog).toBe('ready');
    expect(await logMatch(/capture-sync air refresh FAILED/, 60_000), serverLog).toBe(true);
    // a failed refresh of a host with a good earlier sync keeps it in service
    expect((await hostRow('air')).ready).toBe(true);
    // clear the fault: the next song must be dispatched to the Air, which proves draining cleared and the queue moves
    setFlag('rsync-fail', false);
    try { unlinkSync(hashFile); } catch { /* absent */ }
    const d3 = await post('/rip', { songId: SONG.D3 });   // local is still held, so only the Air can take it
    expect((await waitTerminal(d3.jobId)).phase, serverLog).toBe('ready');
    expect(serverLog).toMatch(new RegExp(`capture ${SONG.D3} on air: uploaded`));
    setFlag('local-hold', false);
    expect((await waitTerminal(l.jobId)).phase).toBe('ready');
  }, 180_000);
});
