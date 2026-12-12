#!/usr/bin/env node
// Test fixture: a stand-in for scripts/rip-one.mjs for the capture-host e2e (selected via RIP_WORKER).
//   LOCAL (no --capture-host): simulates the iMac capture. Logs start/end with timestamps to FAKE_LOG,
//     holds while <FLAGS>/local-hold exists, and fails with play-not-started while <FLAGS>/local-wedge exists.
//   REMOTE (--capture-host <json>): runs the REAL proxy from lib/capture-host.mjs (ssh stub → fake remote
//     worker), folds the host's RESULT, writes the status file and prints RESULT exactly as rip-one does.
import { appendFileSync, existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { runOnCaptureHost } from '../lib/capture-host.mjs';

const a = {};
for (let i = 2; i < process.argv.length; i++) { const k = process.argv[i]; if (k.startsWith('--')) a[k.slice(2)] = process.argv[++i]; }
const SONG = a['song-id'];
const STATUS = a.status;
const FLAGS = process.env.FAKE_FLAGS;
const LOG = process.env.FAKE_LOG;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const logEv = (who, event) => { if (LOG) appendFileSync(LOG, JSON.stringify({ who, event, song: SONG, t: Date.now() }) + '\n'); };
const setStatus = (extra) => { if (STATUS) writeFileSync(STATUS, JSON.stringify({ songId: SONG, ...extra, updatedAt: Date.now() })); };
const fail = (msg, reason) => { setStatus({ phase: 'error', error: msg, reason }); console.log('RESULT ' + JSON.stringify({ ok: false, error: msg, reason })); process.exit(1); };
const holdWhile = async (file) => { while (existsSync(file)) await sleep(50); };

async function main() {
  if (a['capture-host']) {
    const host = JSON.parse(a['capture-host']);
    const workerArgs = ['--song-id', SONG, '--artist', a.artist || '', '--title', a.title || '', '--album', a.album || '',
      '--length-ms', a['length-ms'] || '0', '--length-source', a['length-source'] || 'catalog', '--source-type', a['source-type'] || 'digital'];
    setStatus({ phase: 'ripping', message: `recording on ${host.name}` });
    logEv(host.name, 'dispatch');
    const r = await runOnCaptureHost({ host, workerArgs, bucket: a.bucket, region: a.region });
    if (r.stderr) process.stderr.write(r.stderr);
    if (!r.ok) fail(r.error || 'remote failed', r.reason || 'system');
    const { ok, ...rest } = r.result;
    setStatus({ phase: 'uploaded', message: 'done', ...rest });
    console.log('RESULT ' + JSON.stringify(r.result));
    return;
  }
  logEv('local', 'start');
  setStatus({ phase: 'ripping', message: 'recording' });
  if (FLAGS) await holdWhile(join(FLAGS, 'local-hold'));
  await sleep(parseInt(process.env.FAKE_CAPTURE_MS || '800', 10));
  logEv('local', 'end');
  if (FLAGS && existsSync(join(FLAGS, 'local-wedge'))) fail('play accepted but Music never reached state=playing', 'play-not-started');
  // Fault hook: <FLAGS>/local-reason makes the iMac refuse the song with a song-level reason (e.g. no-match).
  if (FLAGS && existsSync(join(FLAGS, 'local-reason'))) {
    const why = readFileSync(join(FLAGS, 'local-reason'), 'utf8').trim();
    fail(`local says ${why}`, why);
  }
  const key = `rips/${SONG}.mp3`;
  setStatus({ phase: 'uploaded', message: 'done', key, bytes: 1000, measuredMs: 60000 });
  console.log('RESULT ' + JSON.stringify({ ok: true, key, bytes: 1000, durationMs: 60000 }));
}
main().catch((e) => fail(e.message, 'system'));
