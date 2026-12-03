#!/usr/bin/env node
// E2E for the manifest safety net + GET /status + POST /repair (see lib/manifest-reconcile.mjs):
//   (a) a FAILED manifest load is fail-closed: /health says not loaded, /status says "action" with a
//       reload repair, POST /rip is refused 503, and NOTHING is written over the stored manifest.
//   (b) POST /repair reload-manifest recovers once S3 answers.
//   (c) POST /repair reconcile-manifest adopts a length-valid orphan (with its beat-grid) and reports,
//       but never adopts, a short rip.
//   (d) the shrink guard blocks a save that would drop the manifest below half its high-water mark.
//   node scripts/test/rip-manifest-guard-e2e.mjs
import { spawn } from 'node:child_process';
import { writeFileSync, mkdtempSync, mkdirSync, rmSync, chmodSync, existsSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const PORT = 8811; const base = `http://localhost:${PORT}`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let fail = 0; const ok = (c, m) => { console.log(`${c ? '  ✓' : '  ✗'} ${m}`); if (!c) fail++; };
const work = mkdtempSync(join(tmpdir(), 'pdj-mguard-'));
const MB = (sec) => Math.round(sec * 32000);

const cat = join(work, 'digital.json');
writeFileSync(cat, JSON.stringify({ manifest: { sourceType: 'digital', sourceName: 'T' },
  albums: [{ id: 'alb_t', artist: 'A', name: 'Alb', trackList: ['sng_a1', 'sng_b2', 'sng_c3', 'sng_d4'] }],
  songs: [{ id: 'sng_a1', albumId: 'alb_t', artist: 'A', name: 'Good', length: 200000 },
          { id: 'sng_b2', albumId: 'alb_t', artist: 'A', name: 'Short', length: 300000 },
          { id: 'sng_c3', albumId: 'alb_t', artist: 'A', name: 'Third', length: 180000 },
          { id: 'sng_d4', albumId: 'alb_t', artist: 'A', name: 'Fourth', length: 150000 }] }));
const shim = join(work, 'bin'); mkdirSync(shim, { recursive: true });
writeFileSync(join(shim, 'aws'), `#!/bin/sh\nexec node ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`); chmodSync(join(shim, 'aws'), 0o755);

const manifestFile = join(work, 'manifest.json');
const seed = { sng_d4: { key: 'rips/sng_d4.mp3', ext: 'mp3', bytes: MB(150), source: 'digital', durationMs: 150000, rippedAt: 1 } };
writeFileSync(manifestFile, JSON.stringify(seed));
const failFlag = join(work, 'load-fails'); writeFileSync(failFlag, '1');
const lsFile = join(work, 'ls.txt');
const L = (size, key) => `2026-10-12 17:12:44 ${String(size).padStart(10)} ${key}`;
writeFileSync(lsFile, [L(MB(200), 'rips/sng_a1.mp3'), L(MB(60), 'rips/sng_b2.mp3'), L(10, 'rips/waveforms/sng_a1.png'), L(10, 'rips/analysis/sng_a1.json')].join('\n'));
const anDir = join(work, 'an'); mkdirSync(anDir);
writeFileSync(join(anDir, 'sng_a1.json'), JSON.stringify({ version: 1, beatGridBpm: 122.6, firstBeatMs: 120, steady: true }));
mkdirSync(join(work, 'home', '.pocketdj'), { recursive: true });

const env = { ...process.env, PATH: `${shim}:${process.env.PATH}`, RIP_PORT: String(PORT), RIP_BUCKET: 'pocketdj-test-bucket', RIP_SOURCES: cat,
  HOME: join(work, 'home'), FAKE_AWS_MANIFEST: manifestFile, FAKE_AWS_LOAD_FAIL: failFlag, FAKE_AWS_LS: lsFile, FAKE_AWS_ANALYSIS_DIR: anDir,
  RIP_PUBLIC: '0', RIP_ORPHAN_SWEEP: '0', RIP_TOKEN: '', RIP_ADMIN_TOKEN: '' };
const srv = spawn('node', [join(REPO, 'scripts/rip-server.mjs')], { env, stdio: ['ignore', 'ignore', 'pipe'] });
let log = ''; srv.stderr.on('data', (d) => { log += d; });
const get = async (p) => (await fetch(`${base}${p}`)).json();
const post = async (p, b) => { const r = await fetch(`${base}${p}`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(b || {}) }); return { status: r.status, body: await r.json().catch(() => null) }; };
const up = async () => { for (let i = 0; i < 80; i++) { try { if ((await fetch(`${base}/health`)).ok) return true; } catch {} await sleep(250); } return false; };
const stored = () => JSON.parse(readFileSync(manifestFile, 'utf8'));
try {
  ok(await up(), 'server boots even though the manifest read fails');
  const h = await get('/health');
  ok(h.manifest && h.manifest.loaded === false, '(a) /health reports the manifest as NOT loaded');
  let st = await get('/status');
  ok(st.level === 'action' && st.repairs.some((r) => r.action === 'reload-manifest'), '(a) /status → action with a reload-manifest repair');
  const rip = await post('/rip', { songId: 'sng_a1' });
  ok(rip.status === 503, `(a) POST /rip refused while the index is unavailable (got ${rip.status})`);
  ok(Object.keys(stored()).join() === 'sng_d4', '(a) the stored manifest was NOT overwritten by a partial load');

  rmSync(failFlag);
  const re = await post('/repair', { action: 'reload-manifest' });
  ok(re.status === 200 && re.body.manifest.loaded && re.body.manifest.count === 1, '(b) reload-manifest recovers once S3 answers');
  st = await get('/status');
  ok(st.checks.find((c) => c.id === 'manifest').status === 'ok', '(b) /status manifest check is ok again');

  const rc = await post('/repair', { action: 'reconcile-manifest' });
  ok(rc.status === 200 && rc.body.adopted === 1, `(c) adopted exactly the length-valid orphan (adopted=${rc.body.adopted})`);
  ok(JSON.stringify(rc.body.skippedIds.short) === '["sng_b2"]', '(c) the short rip is reported, not adopted');
  const m = stored();
  ok(m.sng_a1 && m.sng_a1.adopted && m.sng_a1.bpm === 123 && m.sng_a1.analyzed && !m.sng_b2, '(c) adopted entry carries the beat-grid; the short one is absent');
  st = await get('/status');
  ok(st.checks.find((c) => c.id === 'orphans').status === 'warn', '(c) /status flags the bad-length rip as a warning');

  writeFileSync(join(work, 'home', '.pocketdj', 'manifest-highwater.json'), JSON.stringify({ count: 1000, at: Date.now() }));
  writeFileSync(lsFile, [L(MB(180), 'rips/sng_c3.mp3')].join('\n'));
  const rc2 = await post('/repair', { action: 'reconcile-manifest' });
  ok(rc2.body.adopted === 0 && !stored().sng_c3, '(d) shrink guard blocks a save below half the high-water mark; nothing written');
  st = await get('/status');
  const mc = st.checks.find((c) => c.id === 'manifest');
  ok(mc.status === 'action' && /high-water/.test(mc.detail), '(d) /status says the index save is blocked and why');
  ok((await post('/repair', { action: 'nope' })).status === 400, 'unknown repair actions are rejected');
} catch (e) { console.log('  ✗ test crashed:', e.message); fail++; }
srv.kill(); await sleep(300);
if (fail) { console.log('\n--- server log tail ---\n' + log.split('\n').slice(-25).join('\n')); }
rmSync(work, { recursive: true, force: true });
console.log(fail ? `\nFAILED (${fail})` : '\nOK'); process.exit(fail ? 1 : 0);
