// END-TO-END: does POST /rip-collection {noAutoStem:true} keep an ANALOG album rip AUDIO-ONLY,
// and does the flag survive the durable queue?
//
// Boots the REAL scripts/rip-server.mjs with auto-stem ON (POCKETDJ_AUTO_STEM_ON_RIP=1), an
// isolated HOME, a private port, the fake `aws` (SQS bodies spool to disk, so the stem jobs are
// observable as actual messages), and a real analog source file that ffmpeg cuts for real.
//
//   · noAutoStem:true → the album reaches ready and NO stem is chased for any of its songs
//     (no stem-want record, no message on the stem-jobs queue)
//   · control (no flag) → the same setup DOES send stem jobs for the album's songs, which proves
//     the observables above can actually see a stem chase
//   · while the album is still queued the durable queue record carries "noAutoStem":true
//
// The analog ffmpeg is slowed by a shim (PATH-first `ffmpeg` that blocks while a HOLD file exists)
// so the queued state is observable deterministically instead of racing a sub-second transcode.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, chmodSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { freePort } from './helpers/free-port.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const USER_TOKEN = 'test-user-token';
const ADMIN_TOKEN = 'test-admin-token';
const AUTH = { authorization: `Bearer ${USER_TOKEN}`, 'content-type': 'application/json' };
const STEM_JOBS_Q = 'https://sqs.test/pocketdj-stem-jobs';

// Album A → noAutoStem case. Album B → control (no flag). Album C → queued-record case.
const ALB = { A: 'alb_noauto_a', B: 'alb_noauto_b', C: 'alb_noauto_c', D: 'alb_noauto_d', E: 'alb_noauto_e' };
const SONG = {
  A: ['sng_noauta000001', 'sng_noauta000002'],
  B: ['sng_noautb000001', 'sng_noautb000002'],
  C: ['sng_noautc000001', 'sng_noautc000002'],
  D: ['sng_noautd000001', 'sng_noautd000002'],
  E: ['sng_noaute000001', 'sng_noaute000002'],
};
const ALL_A = SONG.A;
const ORIG = { A: 'noauto-a.wav', B: 'noauto-b.wav', C: 'noauto-c.wav', D: 'noauto-d.wav', E: 'noauto-e.wav' };

let work, srv, base, sqsDir, holdFile, holdSeen, realFfmpeg, serverLog = '';

const post = (p, body) => fetch(base + p, { method: 'POST', headers: AUTH, body: JSON.stringify(body) }).then((r) => r.json());
const getJson = (p) => fetch(base + p, { headers: AUTH }).then((r) => r.json());
const spool = (q) => {
  const f = join(sqsDir, `${q}.ndjson`);
  return existsSync(f) ? readFileSync(f, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
};
const stemJobSongIds = () => spool('pocketdj-stem-jobs').map((m) => m.songId);
const stemWantDir = () => join(work, 'home', '.pocketdj', 'rips', 'stem-queue');
const stemWants = () => (existsSync(stemWantDir()) ? readdirSync(stemWantDir()).filter((f) => f.endsWith('.json')) : []);
const queueRecord = (songId) => {
  const f = join(work, 'home', '.pocketdj', 'rips', 'queue', `${songId}.json`);
  return existsSync(f) ? JSON.parse(readFileSync(f, 'utf8')) : null;
};

/// Poll a condition (no fixed sleeps) until it is truthy or the budget runs out.
const until = async (fn, ms = 20_000) => {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v || Date.now() > end) return v;
    await sleep(50);
  }
};
const waitReady = (jobId) => until(async () => {
  const j = await getJson(`/jobs/${encodeURIComponent(jobId)}`);
  return j.phase === 'ready' || j.phase === 'error' ? j : null;
}, 30_000);

beforeAll(async () => {
  work = mkdtempSync(join(tmpdir(), 'pdj-noautostem-e2e-'));
  const shimDir = join(work, 'bin');
  sqsDir = join(work, 'sqs');
  const analogBase = join(work, 'analog');
  for (const d of [shimDir, sqsDir, analogBase, join(work, 'home')]) mkdirSync(d, { recursive: true });

  // Real ffmpeg, resolved in the TEST process (the server gets a PATH that may not contain it).
  realFfmpeg = execFileSync('which', ['ffmpeg'], { encoding: 'utf8' }).trim();
  for (const k of Object.keys(ORIG)) {
    execFileSync(realFfmpeg, ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i',
      'sine=frequency=440:duration=14', join(analogBase, ORIG[k])]);
  }

  // `ffmpeg` shim: while HOLD exists, mark HOLDSEEN and block; then hand off to the real binary.
  // Only the test that wants to observe the queued state creates HOLD.
  holdFile = join(work, 'HOLD');
  holdSeen = join(work, 'HOLDSEEN');
  writeFileSync(join(shimDir, 'ffmpeg'),
    `#!/bin/sh\nwhile [ -f ${JSON.stringify(holdFile)} ]; do touch ${JSON.stringify(holdSeen)}; sleep 0.05; done\n` +
    `exec ${JSON.stringify(realFfmpeg)} "$@"\n`);
  chmodSync(join(shimDir, 'ffmpeg'), 0o755);

  writeFileSync(join(shimDir, 'aws'),
    `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`);
  chmodSync(join(shimDir, 'aws'), 0o755);

  // Catalog: three analog albums, two songs each, with cut boundaries so per-song cuts (and
  // therefore the stem chain) are real, not "album-only".
  const albums = Object.keys(ALB).map((k) => ({ id: ALB[k], artist: 'Vinyl Tester', name: `Album ${k}`,
    pointer: { originalFilename: ORIG[k] }, trackList: SONG[k] }));
  const songs = Object.keys(SONG).flatMap((k) => SONG[k].map((id, i) => ({
    id, albumId: ALB[k], artist: 'Vinyl Tester', name: `${k} track ${i + 1}`, length: 6000,
    pointer: { startMs: i * 6000 },
  })));
  const catalog = join(work, 'analog.json');
  writeFileSync(catalog, JSON.stringify({ manifest: { sourceType: 'analog', sourceName: 'Vinyl' }, albums, songs }));

  const env = {
    ...process.env,
    PATH: `${shimDir}:${dirname(process.execPath)}:/usr/bin:/bin`,
    HOME: join(work, 'home'),
    RIP_BUCKET: 'pocketdj-test-bucket',
    RIP_SOURCES: catalog,
    RIP_PUBLIC_FOLD: '0',
    RIP_TOKEN: USER_TOKEN,
    RIP_ADMIN_TOKEN: ADMIN_TOKEN,
    POCKETDJ_ANALOG_BASE: analogBase,
    POCKETDJ_LIBRARY_XML: join(work, 'none.xml'),
    // AUTO-STEM ON: the behaviour under test. Stem offload → SQS so chases are observable messages.
    POCKETDJ_AUTO_STEM_ON_RIP: '1',
    POCKETDJ_STEM_OFFLOAD: '1',
    POCKETDJ_STEM_JOBS_QUEUE: STEM_JOBS_Q,
    POCKETDJ_STEM_RESULTS_QUEUE: 'https://sqs.test/pocketdj-stem-results',
    POCKETDJ_STEM_DLQ_QUEUE: 'https://sqs.test/pocketdj-stem-dlq',
    POCKETDJ_ANALYSIS_OFFLOAD: '0',
    POCKETDJ_LYRICS_OFFLOAD: '0',
    POCKETDJ_TIMBRE_JOBS_QUEUE: 'https://sqs.test/pocketdj-timbre-jobs',
    POCKETDJ_TIMBRE_RESULTS_QUEUE: 'https://sqs.test/pocketdj-timbre-results',
    POCKETDJ_TIMBRE_DLQ_QUEUE: 'https://sqs.test/pocketdj-timbre-jobs-dlq',
    POCKETDJ_TIMBRE_SWEEP_MS: '86400000',
    FAKE_AWS_SQS_DIR: sqsDir,
  };
  // Boot until /health answers; re-boot on a fresh port only for a lost EADDRINUSE race.
  for (let attempt = 1; ; attempt++) {
    const port = await freePort();
    base = `http://127.0.0.1:${port}`;
    serverLog = '';
    srv = spawn(process.execPath, [join(REPO, 'scripts/rip-server.mjs')],
      { env: { ...env, RIP_PORT: String(port) }, stdio: ['ignore', 'pipe', 'pipe'] });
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
    try { srv.kill('SIGKILL'); } catch { /* already gone */ }
    if (dead && /EADDRINUSE/.test(serverLog) && attempt < 5) continue;
    throw new Error(`rip-server never came up on ${base}\n--- server log ---\n${serverLog}`);
  }
}, 60_000);

afterAll(() => {
  try { rmSync(holdFile, { force: true }); } catch { /* gone */ }
  try { srv?.kill('SIGKILL'); } catch { /* gone */ }
  try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ }
});

describe('rip-collection noAutoStem — analog album stays audio-only', () => {
  it('noAutoStem:true → the album reaches ready and NO song of it is chased for stems', async () => {
    const r = await post('/rip-collection', { songIds: SONG.A, noAutoStem: true });
    expect(r.results.map((x) => x.status)).toEqual(['queued', 'inflight']);
    const job = await waitReady(r.results[0].jobId);
    expect(job.phase, serverLog).toBe('ready');
    // Ready is set in the same synchronous block as the auto-stem loop, so the decision is
    // already made by the time we see it. The stem-want record is written synchronously by
    // acceptStem, and the stem-jobs queue is where a chase would surface.
    expect(stemWants()).toEqual([]);
    expect(stemJobSongIds().filter((id) => ALL_A.includes(id))).toEqual([]);
  }, 40_000);

  it('CONTROL: the same setup WITHOUT the flag chases stems for every song of the album', async () => {
    const r = await post('/rip-collection', { songIds: SONG.B });
    expect(r.results.map((x) => x.status)).toEqual(['queued', 'inflight']);
    const job = await waitReady(r.results[0].jobId);
    expect(job.phase, serverLog).toBe('ready');
    // Stem messages go out asynchronously (aws child per send), so wait on the asserted condition.
    const sent = await until(() => {
      const ids = stemJobSongIds().filter((id) => SONG.B.includes(id));
      return ids.length === SONG.B.length ? ids : null;
    });
    expect(sent?.sort()).toEqual([...SONG.B].sort());
  }, 40_000);

  it('the durable queue record of a noAutoStem job carries "noAutoStem":true while it is queued', async () => {
    // Hold the transcode open so the album job sits in its queued/ripping window on disk.
    rmSync(holdSeen, { force: true });   // fresh signal for THIS hold, not a leftover
    writeFileSync(holdFile, '');
    let jobId;
    try {
      const r = await post('/rip-collection', { songIds: SONG.C, noAutoStem: true });
      expect(r.results[0].status).toBe('queued');
      jobId = r.results[0].jobId;
      const seen = await until(() => existsSync(holdSeen));
      expect(seen, 'ffmpeg shim reached the hold').toBe(true);
      const rec = queueRecord(SONG.C[0]);
      expect(rec, 'queue file exists while the album transcodes').not.toBeNull();
      expect(rec.jobId).toBe(jobId);
      expect(rec.noAutoStem).toBe(true);
    } finally {
      rmSync(holdFile, { force: true });   // always release the shim, even on a failed assertion
    }
    const job = await waitReady(jobId);
    expect(job.phase, serverLog).toBe('ready');
    expect(queueRecord(SONG.C[0])).toBeNull();   // terminal → durable record dropped
  }, 40_000);

  it('(a) /stemify of ONE song mid-album does NOT upgrade the bulk job: only that song is chased', async () => {
    // Album D is held in flight as a bulk (noAutoStem) job. A one-song stem request joins it
    // through acceptStem's internal rip-first call. That must NOT upgrade the job, or every song
    // on the album would be auto-stemmed.
    const [s0, s1] = SONG.D;
    let jobId;
    rmSync(holdSeen, { force: true });   // fresh signal for THIS hold, not a leftover
    writeFileSync(holdFile, '');
    try {
      const r = await post('/rip-collection', { songIds: [s0], noAutoStem: true });
      jobId = r.results[0].jobId;
      expect(await until(() => existsSync(holdSeen)), 'ffmpeg shim reached the hold').toBe(true);
      const st = await post('/stemify', { songId: s0 });
      expect(st.phase, JSON.stringify(st)).not.toBe('error');
      // Synchronous: an upgrade would have rewritten the durable record with noAutoStem:false.
      expect(queueRecord(s0).noAutoStem).toBe(true);
    } finally {
      rmSync(holdFile, { force: true });   // always release the shim, even on a failed assertion
    }
    const job = await waitReady(jobId);
    expect(job.phase, serverLog).toBe('ready');
    // The requested song's chase was kept by kickWantedStem / its own want; wait for its message.
    const sent = await until(() => stemJobSongIds().includes(s0) && s0);
    expect(sent).toBe(s0);
    // The other song got NO stem want (synchronous) and NO stem message.
    expect(stemWants().filter((f) => f === `${s1}.json`)).toEqual([]);
    expect(stemWants().filter((f) => f === `${s0}.json`)).toEqual([`${s0}.json`]);
    expect(stemJobSongIds().filter((id) => id === s1)).toEqual([]);
  }, 40_000);

  it('(b) a USER /rip of the other song mid-album UPGRADES the bulk job: both songs are chased', async () => {
    // Album E is held in flight as a bulk job for song E0. A user rip for E1 joins it. That
    // explicit user rip must upgrade the job, so both songs get stems when it completes.
    const [s0, s1] = SONG.E;
    let jobId;
    rmSync(holdSeen, { force: true });   // fresh signal for THIS hold, not a leftover
    writeFileSync(holdFile, '');
    try {
      const r = await post('/rip-collection', { songIds: [s0], noAutoStem: true });
      jobId = r.results[0].jobId;
      expect(await until(() => existsSync(holdSeen)), 'ffmpeg shim reached the hold').toBe(true);
      expect(queueRecord(s0).noAutoStem).toBe(true);
      const u = await post('/rip', { songId: s1 });
      expect(u.jobId, JSON.stringify(u)).toBe(jobId);     // joined the in-flight album job
      // Synchronous: the upgrade rewrites the durable record before the album finishes.
      expect(queueRecord(s0).noAutoStem).toBe(false);
    } finally {
      rmSync(holdFile, { force: true });   // always release the shim, even on a failed assertion
    }
    const job = await waitReady(jobId);
    expect(job.phase, serverLog).toBe('ready');
    const sent = await until(() => {
      const ids = stemJobSongIds();
      return SONG.E.every((id) => ids.includes(id)) ? ids : null;
    });
    expect(sent, serverLog).not.toBeNull();
    expect(SONG.E.every((id) => stemWants().includes(`${id}.json`))).toBe(true);
  }, 40_000);
});
