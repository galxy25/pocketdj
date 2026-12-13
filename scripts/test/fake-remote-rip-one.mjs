#!/usr/bin/env node
// Test fixture standing in for scripts/rip-one.mjs ON THE AIR (the ssh stub swaps it in).
// Records what it was asked to do: its argv (must never name a manifest), start/end, and env keys
// that look like manifest paths. Honours <FLAGS>/remote-hold, <FLAGS>/remote-reason, <FLAGS>/remote-probe-fail.
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
const FLAGS = process.env.FAKE_FLAGS;
const LOG = process.env.FAKE_LOG;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const argv = process.argv.slice(2);
if (LOG) appendFileSync(LOG, JSON.stringify({ who: 'remote-argv', argv: argv.join(' '), manifestEnv: Object.keys(process.env).filter((k) => /manifest/i.test(k)) }) + '\n');
if (argv.includes('--probe-music')) {
  const bad = FLAGS && existsSync(join(FLAGS, 'remote-probe-fail'));
  console.log('PROBE ' + JSON.stringify(bad ? { ok: false, reason: 'modal-dialog-up (1 sheet)' } : { ok: true, reason: null, dialogCheck: 'clear' }));
  process.exit(0);
}
const song = argv[argv.indexOf('--song-id') + 1];
const ev = (event) => { if (LOG) appendFileSync(LOG, JSON.stringify({ who: 'air', event, song, t: Date.now() }) + '\n'); };
(async () => {
  ev('start');
  if (FLAGS) while (existsSync(join(FLAGS, 'remote-hold'))) await sleep(50);
  await sleep(parseInt(process.env.FAKE_CAPTURE_MS || '800', 10));
  ev('end');
  const reason = FLAGS && existsSync(join(FLAGS, 'remote-reason')) ? readFileSync(join(FLAGS, 'remote-reason'), 'utf8').trim() : '';
  if (reason) { console.log('RESULT ' + JSON.stringify({ ok: false, error: `remote says ${reason}`, reason })); process.exit(1); }
  // Fault hook: <FLAGS>/remote-foreign-key makes the host report ANOTHER song's key (trust-boundary test).
  const foreign = FLAGS && existsSync(join(FLAGS, 'remote-foreign-key'));
  const key = foreign ? 'rips/sng_foreign00001.mp3' : `rips/${song}.mp3`;
  console.log('RESULT ' + JSON.stringify({ ok: true, key, bytes: 2000, durationMs: 60000, measuredMs: 60000 }));
})();
