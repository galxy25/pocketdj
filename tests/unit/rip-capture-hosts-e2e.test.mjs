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

const SONG = { A: 'sng_capa00000001', B: 'sng_capb00000001', C: 'sng_capc00000001', D: 'sng_capd00000001',
  E: 'sng_cape00000001', F1: 'sng_capf00000001', F2: 'sng_capf00000002' };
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
  for (const f of ['local-hold', 'remote-hold', 'local-wedge', 'remote-reason', 'local-probe-fail']) setFlag(f, false);
  try { srv?.kill('SIGKILL'); } catch { /* gone */ }
  try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ }
});

describe('second capture host (the Air)', () => {
  it('the host is synced (code + library export) and reports ready in GET /status', async () => {
    const h = await until(async () => { const r = await hostRow('air'); return r && r.ready ? r : null; });
    expect(h, serverLog).toBeTruthy();
    expect(h.enabled).toBe(true);
    expect(await logMatch(/capture-sync air ok \(library exported\)/), serverLog).toBe(true);
    expect(existsSync(join(work, 'remote', 'scripts', 'rip-one.mjs'))).toBe(true);
  }, 40_000);

  it('two Apple Music captures run concurrently: one on this Mac, one on the host', async () => {
    // Hold BOTH captures open until both have started. Without the holds the local capture can finish
    // before the host's ssh round-trip starts, and the two runs serialise by timing alone.
    setFlag('local-hold', true); setFlag('remote-hold', true);
    const a = await post('/rip', { songId: SONG.A });
    const b = await post('/rip', { songId: SONG.B });
    await until(async () => (events().filter((e) => e.event === 'start').length >= 2 ? true : null));
    setFlag('local-hold', false); setFlag('remote-hold', false);
    const [ja, jb] = await Promise.all([waitTerminal(a.jobId), waitTerminal(b.jobId)]);
    expect(ja.phase, serverLog).toBe('ready');
    expect(jb.phase, serverLog).toBe('ready');
    // the host's RESULT was folded on the iMac: the job carries the public url of the key the host uploaded
    expect(jb.url).toMatch(new RegExp(`rips/${SONG.B}\\.mp3$`));
    const span = (song) => {
      const ev = events().filter((e) => e.song === song);
      const s = ev.find((e) => e.event === 'start');
      const e = ev.find((x) => x.event === 'end');
      return { who: s?.who, start: s?.t, end: e?.t };
    };
    const sa = span(SONG.A), sb = span(SONG.B);
    expect([sa.who, sb.who].sort(), JSON.stringify(events())).toEqual(['air', 'local']);
    expect(Math.max(sa.start, sb.start)).toBeLessThan(Math.min(sa.end, sb.end));   // overlapping
    expect(await logMatch(new RegExp(`dispatch ${SONG.B} → host air`)), serverLog).toBe(true);
  }, 60_000);

  it('vinyl/analog work never goes to the host', async () => {
    const r = await post('/rip', { songId: VIN });
    await waitTerminal(r.jobId);
    expect(await logMatch(new RegExp(`dispatch ${VIN} → host air`), 300), serverLog).toBe(false);
  }, 40_000);

  it('a LOCAL wedge requeues to the host without a song failure, pauses local, and a failing probe extends the pause', async () => {
    expect(await waitLocalOpen()).toBe(true);
    // the local probe fails from the start, so every pause after the wedge is a probe-extended one
    setFlag('local-probe-fail', true);
    setFlag('local-wedge', true);
    const r = await post('/rip', { songId: SONG.C });
    const j = await waitTerminal(r.jobId);
    await sleep(1500); // let the server's stderr pipe drain before the log is inspected
    expect(j.phase, JSON.stringify(j) + serverLog).toBe('ready');   // the song is NOT failed
    expect(await logMatch(new RegExp(`failover ${SONG.C} off local`)), serverLog).toBe(true);
    expect(await logMatch(new RegExp(`dispatch ${SONG.C} → host air`)), serverLog).toBe(true);
    // the wedge paused local with the play-not-started reason (first backoff, 1.5s in the test)
    expect(await logMatch(/host local PAUSED \d+s \(play-not-started/), serverLog).toBe(true);
    // its probe then fails, so the pause is extended with the probe reason (second backoff)
    const extended = await until(async () => { const l = await hostRow('local'); return l && /^probe:/.test(l.pauseReason || '') ? l : null; }, 20_000);
    expect(extended, serverLog).toBeTruthy();
    expect(extended.pausedUntil).toBeTruthy();
    expect(await logMatch(/PAUSED \d+s \(probe:/), serverLog).toBe(true);
  }, 60_000);

  it('after the backoff and a passing probe, the local slot is re-enabled and takes work again', async () => {
    setFlag('local-wedge', false);
    setFlag('local-probe-fail', false);
    const cleared = await until(async () => { const l = await hostRow('local'); return l && !l.pausedUntil ? l : null; }, 30_000);
    expect(cleared, serverLog).toBeTruthy();
    expect(await logMatch(/host local probe passed.*re-enabled/), serverLog).toBe(true);
    const r = await post('/rip', { songId: SONG.D });
    const j = await waitTerminal(r.jobId);
    expect(j.phase).toBe('ready');
    expect(events().filter((e) => e.song === SONG.D && e.event === 'start').map((e) => e.who)).toEqual(['local']);
  }, 60_000);

  it('a song refused on BOTH hosts is marked failed exactly once', async () => {
    setFlag('local-wedge', true);
    setFlag('remote-reason', true, 'wrong-track');
    const r = await post('/rip', { songId: SONG.E });
    const j = await waitTerminal(r.jobId);
    await sleep(1500);
    expect(j.phase).toBe('error');
    expect(j.error, serverLog).toMatch(/remote says wrong-track/);
    expect(await logMatch(new RegExp(`failover ${SONG.E} off local`)), serverLog).toBe(true);
    const terminal = new RegExp(`✗ wrong-track ${SONG.E} \\(terminal, not retried\\)`, 'g');
    await until(() => count(terminal) >= 1);
    expect(count(terminal)).toBe(1);
    setFlag('local-wedge', false);
    setFlag('remote-reason', false);
    expect(await waitLocalOpen()).toBe(true);
  }, 60_000);

  it('/rip-cancel on a host job kills it and runs the remote stop (Rip Stop + Music pause)', async () => {
    expect(await waitLocalOpen()).toBe(true);
    setFlag('local-hold', true);
    setFlag('remote-hold', true);
    const f1 = await post('/rip', { songId: SONG.F1 });
    const f2 = await post('/rip', { songId: SONG.F2 });
    const started = await until(() => events().some((e) => e.who === 'air' && e.event === 'start' && e.song === SONG.F2));
    expect(started, serverLog).toBeTruthy();
    const c = await post('/rip-cancel', { songIds: [SONG.F2] });
    expect(c.results[0].status).toBe('canceled');
    const stopped = await until(() => sshText().includes('Rip Stop'));
    expect(stopped, 'remote stop ran over ssh').toBeTruthy();
    expect(sshText()).toMatch(/tell application "Music" to pause/);
    // the stop names THIS job only: pkill's pattern carries the job's own --capture-job marker
    expect(await until(() => sshText().includes(`[-]-capture-job ${f2.jobId}`)), sshText()).toBeTruthy();
    const j2 = await waitTerminal(f2.jobId);
    expect(j2.phase).toBe('error');
    expect(j2.error).toBe('canceled');
    // the slot is freed only after the stop was confirmed: the air row is idle, not busy, when the job settles
    expect((await hostRow('air')).busy).toBe(false);
    setFlag('remote-hold', false);
    setFlag('local-hold', false);
    const j1 = await waitTerminal(f1.jobId);
    expect(j1.phase).toBe('ready');
  }, 60_000);

  it('the remote never receives a manifest path; it uses the host write-only profile', async () => {
    const argvs = events().filter((e) => e.who === 'remote-argv');
    expect(argvs.length).toBeGreaterThan(0);
    for (const a of argvs) {
      expect(a.argv).not.toMatch(/manifest/i);
      expect(a.manifestEnv).toEqual([]);
    }
    expect(sshText()).not.toMatch(/manifest/i);
    expect(sshText()).toMatch(/AWS_PROFILE=test-writer/);
    expect(sshText()).toMatch(/--profile .{1,8}test-writer/);   // inside the sh -c quoting
  }, 20_000);

  it('GET /status lists every host with its health fields', async () => {
    const st = await getJson('/status');
    expect(st.captureHosts.map((h) => h.host)).toEqual(expect.arrayContaining(['local', 'air']));
    for (const h of st.captureHosts) {
      for (const k of ['enabled', 'busy', 'pausedUntil', 'pauseReason', 'lastOk', 'lastFail', 'capturesLastHour']) {
        expect(h).toHaveProperty(k);
      }
    }
    const air = st.captureHosts.find((h) => h.host === 'air');
    expect(air.capturesLastHour).toBeGreaterThan(0);
  }, 20_000);
});
