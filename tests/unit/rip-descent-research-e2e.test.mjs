// END-TO-END: POST /descent-research (the Black-artists-only switch's research request).
//
// Boots the REAL scripts/rip-server.mjs with an isolated HOME, a private port, the fake `aws`, and
// temp SESSION_TASKS / ARTIST_DESCENT_MASTER / DESCENT_CTO_MUSIC_DIR so nothing under the real
// ~/.africanintellect or ~/.pocketdj is read or written.
//
//   · no user token → 401, and nothing is queued
//   · only unknown, undecided, not-yet-queued names become ONE inbox task (black, not_black,
//     manual/verified and already-sent names are skipped); the task is in the CTO's format
//   · more than 200 names → only the first 200 are considered
//   · "Constructor" is a normal name (no prototype collision in the dedupe)
//   · a corrupt state file → 500 and the file is left byte-for-byte alone
//   · blank task-texts instructions → 500, nothing queued
//   · the daily cap → 429 past 1000 names a UTC day (and a partial fill up to it)
//   · the master file's bytes and mtime are unchanged by a request
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { spawn, execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, chmodSync, readdirSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { freePort } from './helpers/free-port.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const USER_TOKEN = 'test-user-token';
const AUTH = { authorization: `Bearer ${USER_TOKEN}`, 'content-type': 'application/json' };

let work, srv, base, serverLog = '', tasksDir, masterFile, ctoMusic;
const today = new Date().toISOString().slice(0, 10);
const stateFile = () => join(tasksDir, 'cao-descent-backfill-state.json');
const readStateObj = () => JSON.parse(readFileSync(stateFile(), 'utf8'));
const writeStateObj = (o) => writeFileSync(stateFile(), JSON.stringify(o, null, 1) + '\n');
const writeArtistResearch = (instr) => writeFileSync(join(ctoMusic, 'artist_research.py'),
  'BIRTHPLACE_RULE = "BIRTH RULE. "\n'
  + `TASK_INSTRUCTIONS = """${instr}""" + BIRTHPLACE_RULE + """TAIL."""\n`);

const post = (body, headers = AUTH) => fetch(base + '/descent-research', {
  method: 'POST', headers, body: JSON.stringify(body),
}).then(async (r) => ({ status: r.status, body: await r.json().catch(() => null) }));

const inboxTasks = () => (existsSync(join(tasksDir, 'inbox'))
  ? readdirSync(join(tasksDir, 'inbox')).filter((f) => f.startsWith('cao-music-artist-descent-app-'))
  : []);
const readState = () => JSON.parse(readFileSync(join(tasksDir, 'cao-descent-backfill-state.json'), 'utf8'));

const entry = (artist, blackArtist, basis, verified) => ({
  artist, variants: [artist], blackArtist, basis, verified,
  evidence: { note: 'fixture', checked_at: '2026-01-01T00:00:00Z' }, decided_by: 'test', decided_at: '2026-01-01T00:00:00Z',
});

beforeAll(async () => {
  work = mkdtempSync(join(tmpdir(), 'pdj-descent-research-e2e-'));
  const shimDir = join(work, 'bin');
  const sqsDir = join(work, 'sqs');
  tasksDir = join(work, 'session-tasks');
  ctoMusic = join(work, 'cto-music');
  for (const d of [shimDir, sqsDir, tasksDir, ctoMusic, join(work, 'home')]) mkdirSync(d, { recursive: true });

  // Fake aws: keeps the rip server's S3 manifest load off the network.
  writeFileSync(join(shimDir, 'aws'),
    `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`);
  chmodSync(join(shimDir, 'aws'), 0o755);

  // Tiny master. Keys are artist_descent norm() keys ("jill scott", ...).
  masterFile = join(work, 'artist-descent.json');
  writeFileSync(masterFile, JSON.stringify({
    schema: 2, updated_at: null, norm_source: 'cto',
    artists: {
      'jill scott': entry('Jill Scott', true, 'web', true),           // black + verified → skipped
      'taylor swift': entry('Taylor Swift', false, 'web', true),      // not_black + verified → skipped
      'manual pick': entry('Manual Pick', false, 'manual', false),    // manual decision → skipped
    },
  }));

  // CTO research texts, stubbed (re-read per request, so a test can blank them). TASK_INSTRUCTIONS
  // concatenates BIRTHPLACE_RULE the way the real one does.
  writeArtistResearch('FAKE TASK INSTRUCTIONS. ');
  // A fake norm module, so the keys do not depend on the machine's CTO runtime. Its source is "cto".
  const normPy = join(work, 'fake-norm.py');
  writeFileSync(normPy, 'def norm(s):\n    return " ".join((s or "").lower().split())\n');
  const generator = join(work, 'descent_backfill.py');
  writeFileSync(generator, 'NATIONALITY_RULE = "NAT RULE."\nWIKI_HINT = ("wiki " "hint.")\n');

  // A state file that already queued one key.
  writeFileSync(join(tasksDir, 'cao-descent-backfill-state.json'),
    JSON.stringify({ sent: { 'old queued': 'music-artist-descent-backfill-202612121917-001' }, tasks: [] }));

  const env = {
    ...process.env,
    PATH: `${shimDir}:${dirname(process.execPath)}:${process.env.PATH || '/usr/bin:/bin'}`,
    HOME: join(work, 'home'),
    RIP_BUCKET: 'pocketdj-test-bucket',
    RIP_SOURCES: join(work, 'none.json'),
    RIP_PUBLIC_FOLD: '0',
    RIP_TOKEN: USER_TOKEN,
    POCKETDJ_LIBRARY_XML: join(work, 'none.xml'),
    POCKETDJ_ANALOG_BASE: join(work, 'analog'),
    FAKE_AWS_SQS_DIR: sqsDir,
    SESSION_TASKS: tasksDir,
    ARTIST_DESCENT_MASTER: masterFile,
    ARTIST_DESCENT_EXPORT: join(work, 'export.json'),
    DESCENT_CTO_MUSIC_DIR: ctoMusic,
    ARTIST_DESCENT_NORM_PY: normPy,
    DESCENT_BACKFILL_PY: generator,
    ARTIST_DESCENT_NO_PUBLISH: '1',   // never start the real black-credits S3 publish from a test
  };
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
  try { srv?.kill('SIGTERM'); } catch { /* gone */ }
  try { rmSync(work, { recursive: true, force: true }); } catch { /* best effort */ }
});

describe('POST /descent-research', () => {
  it('refuses a request without the user token and queues nothing', async () => {
    const r = await post({ artists: ['Unknown Band'] }, { 'content-type': 'application/json' });
    expect(r.status).toBe(401);
    expect(inboxTasks()).toEqual([]);
    expect(existsSync(join(tasksDir, 'inputs', 'music'))).toBe(false);
  });

  it('queues one task with only the unknown, undecided, not-yet-queued names', async () => {
    const r = await post({ artists: [
      'Jill Scott',                  // black → skipped
      'Unknown Band',                // unknown → queued
      'Mystery\u0001 Singer  ',      // control char stripped, trimmed → "Mystery Singer", queued
      'Taylor Swift',                // not_black + verified → skipped
      'Old Queued',                  // already in state "sent" → skipped
      'unknown  band',               // same key as Unknown Band → skipped
      'Manual Pick',                 // manual decision → skipped
      '',                            // empty → dropped before counting
    ] });
    expect(r.status).toBe(200);
    expect(r.body.queued).toBe(2);
    expect(r.body.skipped).toBe(5);
    expect(r.body.task).toMatch(/^music-artist-descent-app-\d{14}$/);
    expect(serverLog).toContain('POST /descent-research names=8 → queued=2 skipped=5');

    const files = inboxTasks();
    expect(files).toEqual([`cao-${r.body.task}.json`]);
    // the task went through .pending/ and was renamed into inbox/: nothing is left behind
    expect(existsSync(join(tasksDir, '.pending')) ? readdirSync(join(tasksDir, '.pending')) : []).toEqual([]);
    const task = JSON.parse(readFileSync(join(tasksDir, 'inbox', files[0]), 'utf8'));
    expect(task.from).toBe('cao');
    expect(task.reply_to).toBe('aic-apps-f8');
    expect(task.model).toBe('haiku');
    expect(task.instructions).toContain('FAKE TASK INSTRUCTIONS. BIRTH RULE. TAIL.');
    expect(task.instructions).toContain('NAT RULE.');
    expect(task.instructions).toContain('wiki hint.');
    expect(task.output).toBe(join(tasksDir, 'results', 'music', `${r.body.task}.json`));

    const rows = readFileSync(task.inputs[0], 'utf8').trim().split('\n').map((l) => JSON.parse(l));
    expect(rows.map((x) => x.name)).toEqual(['Unknown Band', 'Mystery Singer']);
    expect(rows.map((x) => x.key)).toEqual(['unknown band', 'mystery singer']);
    expect(rows[0]).toMatchObject({ variants: ['Unknown Band'], context: {}, prior: { decision: null } });

    const state = readState();
    expect(state.sent['unknown band']).toBe(r.body.task);
    expect(state.sent['mystery singer']).toBe(r.body.task);
    expect(state.sent['old queued']).toBe('music-artist-descent-backfill-202612121917-001');
    expect(state.tasks.at(-1)).toMatchObject({ slug: r.body.task, artists: 2, source: 'app' });
    expect(state.appQueuedByDay[today]).toBe(2);
  });

  it('asks for nothing when every name is already decided or queued', async () => {
    const r = await post({ artists: ['Unknown Band', 'Jill Scott'] });
    expect(r.status).toBe(200);
    expect(r).toMatchObject({ body: { queued: 0, skipped: 2, task: null } });
    expect(inboxTasks()).toHaveLength(1);
  });

  it('caps the request at 200 names', async () => {
    const names = Array.from({ length: 250 }, (_, i) => `Band ${String(i).padStart(3, '0')}`);
    const r = await post({ artists: names });
    expect(r.status).toBe(200);
    expect(r.body.queued + r.body.skipped).toBe(200);
    expect(r.body.queued).toBe(200);
    const task = JSON.parse(readFileSync(join(tasksDir, 'inbox', `cao-${r.body.task}.json`), 'utf8'));
    const rows = readFileSync(task.inputs[0], 'utf8').trim().split('\n');
    expect(rows).toHaveLength(200);
    expect(JSON.parse(rows[199]).name).toBe('Band 199');
  });
  it('treats "Constructor" as a normal name (no prototype collision)', async () => {
    const first = await post({ artists: ['Constructor'] });
    expect(first.status).toBe(200);
    expect(first.body.queued).toBe(1);
    expect(Object.hasOwn(readStateObj().sent, 'constructor')).toBe(true);
    const again = await post({ artists: ['Constructor'] });
    expect(again.body).toMatchObject({ queued: 0, skipped: 1, task: null });
  });

  it('leaves the master file byte- and mtime-identical after a request', async () => {
    const before = { bytes: readFileSync(masterFile), mtime: statSync(masterFile).mtimeMs };
    const r = await post({ artists: ['Master Probe Band'] });
    expect(r.status).toBe(200);
    expect(readFileSync(masterFile).equals(before.bytes)).toBe(true);
    expect(statSync(masterFile).mtimeMs).toBe(before.mtime);
  });

  it('answers 500 when the task-texts instructions are blank, and queues nothing', async () => {
    const before = readFileSync(stateFile());
    // Whole-file blank: no concatenated rule, so the instructions really are empty.
    writeFileSync(join(ctoMusic, 'artist_research.py'), 'TASK_INSTRUCTIONS = \n');
    try {
      const r = await post({ artists: ['Blank Texts Band'] });
      expect(r.status).toBe(500);
    } finally {
      writeArtistResearch('FAKE TASK INSTRUCTIONS. ');
    }
    expect(readFileSync(stateFile()).equals(before)).toBe(true);
    expect(readStateObj().sent['blank texts band']).toBeUndefined();
  });

  it('answers 500 on a corrupt state file and leaves it untouched', async () => {
    const good = readFileSync(stateFile());
    const corrupt = Buffer.from('{"sent": {not json');
    writeFileSync(stateFile(), corrupt);
    try {
      const r = await post({ artists: ['Corrupt State Band'] });
      expect(r.status).toBe(500);
      expect(readFileSync(stateFile()).equals(corrupt)).toBe(true);
    } finally {
      writeFileSync(stateFile(), good);
    }
  });

  it('answers 429 once the day has reached the 1000-name cap', async () => {
    const st = readStateObj();
    st.appQueuedByDay[today] = 1000;
    writeStateObj(st);
    const before = readFileSync(stateFile());
    const r = await post({ artists: ['Capped Band'] });
    expect(r.status).toBe(429);
    expect(readFileSync(stateFile()).equals(before)).toBe(true);
  });

  it('fills only up to the daily cap when a request crosses it', async () => {
    const st = readStateObj();
    st.appQueuedByDay[today] = 999;
    writeStateObj(st);
    const r = await post({ artists: ['Last Band One', 'Last Band Two'] });
    expect(r.status).toBe(200);
    expect(r.body).toMatchObject({ queued: 1, skipped: 1 });
    expect(readStateObj().appQueuedByDay[today]).toBe(1000);
  });
});
