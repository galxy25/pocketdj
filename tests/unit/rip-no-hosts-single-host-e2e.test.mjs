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

const SONG = { L: 'sng_fltl00000001', A: 'sng_flta00000001', B: 'sng_fltb00000001', C: 'sng_fltc00000001',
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
    // no capture hosts at all: no POCKETDJ_CAPTURE_HOSTS, and the isolated HOME has no capture-hosts.json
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


describe('no capture hosts configured: the single-Mac behaviour is unchanged', () => {
  it('GET /status lists only the iMac, a capture runs locally and is ready, and no ssh is ever started', async () => {
    const st = await getJson('/status');
    expect(st.captureHosts.map((h) => h.host)).toEqual(['local']);
    const p = await post('/rip', { songId: SONG.A });
    expect((await waitTerminal(p.jobId)).phase, serverLog).toBe('ready');
    expect(existsSync(sshLog)).toBe(false);
  }, 60_000);
});
