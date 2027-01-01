#!/usr/bin/env node
// rip-one — capture ONE Apple Music song to mp3 256 and upload it to the public S3
// rips bucket. The deterministic worker behind the rip server's digital (Phase 2)
// path. Drives the `rip` skill (real-time Audio Hijack capture), then transcodes +
// uploads. Writes phase updates to a status file the rip server polls.
//
//   node scripts/rip-one.mjs --song-id sng_… --artist "…" --title "…" \
//     --length-ms 225000 [--length-source catalog|adhoc] [--source-type digital|analog] \
//     --album "…" --status <jobfile.json> \
//     [--library-xml ~/Downloads/Library.xml] [--bucket …] [--region …] [--profile levi]
//
// Prints a final line: RESULT {"ok":true,"key":"rips/sng_….mp3","bytes":…}
import { spawn, execFileSync } from 'node:child_process';
import { readdirSync, statSync, writeFileSync, mkdirSync, existsSync, readFileSync, rmSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { AWS_ENV } from './lib/aws-env.mjs';
import { lengthGuardConfig, resolveExpectedLength, guardCaptureFile, describeVerdict } from './lib/rip-length-guard.mjs';
import { runOnCaptureHost, probeMusicHere, APPLEEVENT_RE, KNOWN_REMOTE_REASONS, validateRemoteResult, CAPTURE_JOB_MARK } from './lib/capture-host.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const a = {};
// Boolean flags take no value (otherwise `--no-hls --cleanup` would swallow the next flag).
const BOOL_FLAGS = new Set(['no-hls', 'cleanup', 'probe-music']);
for (let i = 2; i < process.argv.length; i++) {
  const k = process.argv[i];
  if (!k.startsWith('--')) continue;
  if (BOOL_FLAGS.has(k.slice(2))) a[k.slice(2)] = true; else a[k.slice(2)] = process.argv[++i];
}
if (a['probe-music']) {
  // `rip-one --probe-music` (run over ssh by the rip server): is Music answering, no modal dialog up?
  probeMusicHere().then((r) => { console.log('PROBE ' + JSON.stringify(r)); process.exit(0); });
}
// REMOTE CAPTURE HOST (the Air). The iMac passes the host config; this run is a PROXY: the whole
// capture → transcode → upload happens on the host (see lib/capture-host.mjs), and the host's
// RESULT is folded here exactly like a local one. The host never sees a manifest path.
const CAPTURE_HOST = a['capture-host'] ? JSON.parse(a['capture-host']) : null;
// The owning job's id. Passed to the rip skill too, so a host-side stop can pkill exactly this capture.
const CAPTURE_JOB = a['capture-job'] ? String(a['capture-job']) : null;
// Test seam: a fake rip skill (the real one drives Music and Audio Hijack).
const SKILL = process.env.RIP_ONE_SKILL || join(REPO, '.claude/skills/rip/rip.mjs');
const NO_HLS = !!a['no-hls'];          // remote runs: no live HLS (the iMac cannot reach the Air's segments)
const CLEANUP = !!a.cleanup;           // remote runs: delete scratch once the upload is done (or failed)
const SONG = a['song-id'], ARTIST = a.artist || '', TITLE = a.title || '', ALBUM = a.album || '';
const LENGTH_MS = parseInt(a['length-ms'] || '0', 10) || null;
// Where LENGTH_MS came from (the rip server passes it): 'catalog' | 'adhoc'. And the catalog
// row's source type — an ANALOG song captured from Apple Music has only a vinyl length, which
// the length guard must not hold an Apple Music edition to (see lib/rip-length-guard.mjs).
const LENGTH_SOURCE = a['length-source'] === 'adhoc' ? 'adhoc' : 'catalog';
const SOURCE_TYPE = a['source-type'] === 'analog' ? 'analog' : 'digital';
// Variant rip: require a specific EDITION ('clean' | 'explicit'). Threaded through to the
// rip skill as --require-explicitness, which disables its live-search fallback for the
// track — a variant key must never hold wrong-edition audio.
const EXPL = a.explicitness === 'clean' || a.explicitness === 'explicit' ? a.explicitness : null;
const LIBRARY_XML = (a['library-xml'] || join(homedir(), 'Downloads', 'Library.xml')).replace(/^~/, homedir());
const BUCKET = a.bucket || AWS_ENV.buckets.rips;
const REGION = a.region || 'us-west-2';
const PROFILE = a.profile || AWS_ENV.profile;
const STATUS = a.status;
const TMP = (a.tmp || join(homedir(), '.pocketdj', 'rips')).replace(/^~/, homedir());
const AH_REC_DIR = (a['ah-recordings-dir'] || join(homedir(), 'Music', 'Audio Hijack')).replace(/^~/, homedir());
const PREROLL = parseInt(process.env.RIP_STREAM_PREROLL_BYTES || '65536', 10); // bytes before live play (the rip server tails this file)
if (!SONG && !a['probe-music']) { console.error('--song-id required'); process.exit(2); }
// Scratch this run creates under TMP (removed on the remote host after the upload).
function cleanupScratch() {
  if (!CLEANUP || !SONG) return;
  for (const p of [join(TMP, `${SONG}.index.json`), join(TMP, `${SONG}.csv`), join(TMP, `${SONG}.mp3`), join(TMP, `out-${SONG}`), join(TMP, 'live', SONG)]) {
    try { rmSync(p, { recursive: true, force: true }); } catch { /* best effort */ }
  }
}
// Optional per-knob timing overrides passed through to the rip skill (tests only).
const RIP_TEST_TIMINGS = [
  ['RIP_TEST_SETTLE_MS', '--settle-ms'], ['RIP_TEST_TAIL_MS', '--tail-ms'],
  ['RIP_TEST_PLAY_START_MS', '--play-start-timeout-ms'], ['RIP_TEST_AH_FILE_MS', '--ah-file-timeout-ms'],
  ['RIP_TEST_MAX_SECONDS', '--max-seconds'], ['RIP_TEST_PLAY_MS', '--play-timeout-ms'], ['RIP_TEST_QUIET_MS', '--quiet-timeout-ms'],
].flatMap(([env, flag]) => (process.env[env] ? [flag, process.env[env]] : []));
mkdirSync(TMP, { recursive: true });

function status(phase, extra = {}) {
  if (!STATUS) return;
  try {
    const prev = existsSync(STATUS) ? JSON.parse(readFileSync(STATUS, 'utf8')) : {};
    writeFileSync(STATUS, JSON.stringify({ ...prev, songId: SONG, phase, ...extra, updatedAt: Date.now() }));
  } catch { /* ignore */ }
}
// reason: 'no-match' (track absent from the library → no audio captured) vs 'system'
// (rip skill / ffmpeg / aws failed). The rip server falls back to analog for BOTH on a
// preferCloud analog job, but logs a WARN for 'system' so a broken capture rig is visible.
const fail = (msg, reason) => { cleanupScratch(); status('error', { error: msg, ...(reason ? { reason } : {}) }); console.log('RESULT ' + JSON.stringify({ ok: false, error: msg, ...(reason ? { reason } : {}) })); process.exit(1); };

// Remote proxy: one ssh run does the whole capture + upload on the host; we fold its RESULT.
async function remoteMain() {
  status('ripping', { realtime: true, ripStartedAt: Date.now(), totalMs: LENGTH_MS, message: `recording on ${CAPTURE_HOST.name}` });
  const workerArgs = ['--song-id', SONG, '--artist', ARTIST, '--title', TITLE, '--album', ALBUM,
    '--length-ms', String(LENGTH_MS || 0), '--length-source', LENGTH_SOURCE, '--source-type', SOURCE_TYPE,
    ...(EXPL ? ['--explicitness', EXPL] : []),
    ...(CAPTURE_JOB ? [CAPTURE_JOB_MARK, CAPTURE_JOB] : [])];
  console.error(`  capture ${SONG} on host ${CAPTURE_HOST.name}`);
  const r = await runOnCaptureHost({ host: CAPTURE_HOST, workerArgs, bucket: BUCKET, region: REGION });
  if (r.stderr) process.stderr.write(r.stderr);
  if (!r.ok) {
    // Only a reason the HOST reported (a parsed RESULT) goes through the whitelist. A reason this side
    // derived (host-unreachable: no RESULT came back) is kept as is, so the server can pause the host.
    const reason = r.fromRemote
      ? (KNOWN_REMOTE_REASONS.has(r.reason) ? r.reason : 'system')
      : (r.reason || 'system');
    fail(r.error || `remote capture on ${CAPTURE_HOST.name} failed`, reason);
  }
  // TRUST BOUNDARY: the host's RESULT is folded only through a whitelist, and only when it names this
  // job's song. Phase and songId come from this process, never from the RESULT.
  const v = validateRemoteResult(r.result, SONG);
  if (!v.ok) fail(`host ${CAPTURE_HOST.name} returned an invalid result: ${v.why}`, 'host-protocol-error');
  cleanupScratch();
  status('uploaded', { message: 'done', ...v.fields });
  console.log('RESULT ' + JSON.stringify({ ok: true, ...v.fields }));
}

async function main() {
  if (CAPTURE_HOST) return remoteMain();
  status('searching', { message: 'locating track in Apple Music' });
  // minimal index + 1-row setlist so the rip skill resolves songId → artist/title
  const idxFile = join(TMP, `${SONG}.index.json`);
  const csvFile = join(TMP, `${SONG}.csv`);
  writeFileSync(idxFile, JSON.stringify({
    manifest: { sourceType: 'digital' },
    albums: [{ id: 'alb_x', artist: ARTIST, name: ALBUM, trackList: [SONG] }],
    // length lets the rip skill pick the library edition closest to the catalog length
    songs: [{ id: SONG, albumId: 'alb_x', artist: ARTIST, name: TITLE, ...(LENGTH_SOURCE === 'catalog' && LENGTH_MS ? { length: LENGTH_MS } : {}) }],
  }));
  writeFileSync(csvFile, `Song ID\n${SONG}\n`);

  const outBase = join(TMP, `out-${SONG}`);
  mkdirSync(outBase, { recursive: true });

  // real-time capture via the rip skill (drives Audio Hijack + Music)
  status('ripping', { realtime: true, ripStartedAt: Date.now(), totalMs: LENGTH_MS, message: 'recording from Apple Music' });

  // Live HLS watcher: Audio Hijack writes a growing MP3 into AH_REC_DIR as it records.
  // Detect that new file, then `tail -f` it into ffmpeg to produce a live HLS playlist
  // (2s AAC segments, EVENT type) under <tmp>/live/<songId>/. iOS Safari plays HLS
  // natively (a plain progressive MP3 stream does not), so the rip server serves these
  // segments. We flip to `streaming` once the first segment lands.
  const before = new Set(existsSync(AH_REC_DIR) ? readdirSync(AH_REC_DIR) : []);
  const hlsDir = join(TMP, 'live', SONG);
  // (NO_HLS: remote runs skip the live playlist; the Air's segments are not reachable from the iMac.)
  try { rmSync(hlsDir, { recursive: true, force: true }); } catch { /* ignore */ }
  mkdirSync(hlsDir, { recursive: true });
  let streamFile = null;
  let streamReady = false;
  let tailP = null;
  let ff = null;
  const startHls = (file) => {
    if (NO_HLS) return;
    tailP = spawn('tail', ['-c', '+1', '-f', file]);
    ff = spawn('ffmpeg', [
      '-hide_banner', '-loglevel', 'error', '-i', 'pipe:0',
      '-c:a', 'aac', '-b:a', '128k', '-ar', '44100',
      '-hls_time', '2', '-hls_playlist_type', 'event', '-hls_flags', 'independent_segments',
      '-hls_segment_filename', join(hlsDir, 'seg_%05d.ts'), join(hlsDir, 'index.m3u8'),
    ]);
    tailP.stdout.pipe(ff.stdin);
    tailP.on('error', () => {}); ff.on('error', () => {});
    ff.stdin.on('error', () => {}); // EPIPE when ffmpeg exits first
    ff.stderr.on('data', (d) => process.stderr.write(d));
  };
  const stopHls = async () => {
    try { if (tailP && !tailP.killed) tailP.kill('SIGTERM'); } catch { /* ignore */ }
    if (ff) await new Promise((res) => {
      const to = setTimeout(() => { try { ff.kill('SIGKILL'); } catch { /* ignore */ } res(); }, 5000);
      ff.on('close', () => { clearTimeout(to); res(); }); // ffmpeg finalizes index.m3u8 (+ENDLIST) on stdin EOF
    });
  };
  const watch = setInterval(() => {
    try {
      if (!streamFile) {
        const fresh = readdirSync(AH_REC_DIR)
          .filter((f) => !before.has(f) && !f.startsWith('.') && /\.mp3$/i.test(f))
          .map((f) => join(AH_REC_DIR, f))
          .sort((x, y) => statSync(y).mtimeMs - statSync(x).mtimeMs);
        if (fresh.length) { streamFile = fresh[0]; status('ripping', { streamFile, message: 'capturing + segmenting' }); startHls(streamFile); }
      }
      if (streamFile && !streamReady && existsSync(join(hlsDir, 'seg_00000.ts'))) {
        streamReady = true;
        status('streaming', { streamFile, streamReady: true, hls: true, message: 'streaming live (hls)' });
      }
    } catch { /* dir/file not ready yet */ }
  }, 300);

  let ripExit = 0;
  let ripErr = '';
  await new Promise((res) => {
    const p = spawn('node', [
      SKILL,
      '--setlist', csvFile, '--index', idxFile, '--library-xml', LIBRARY_XML,
      '--out-base', outBase, '--limit', '1', '--ah-recordings-dir', AH_REC_DIR,
      // single-track digital capture: if the song isn't in the frozen library export yet
      // (freshly added on another device, still iCloud-syncing), play it via a live search.
      // (--require-explicitness overrides the fallback inside the skill: an edition-
      // constrained capture must never live-search-play an unverifiable edition.)
      '--search-fallback',
      ...(EXPL ? ['--require-explicitness', EXPL] : []),
      ...(CAPTURE_JOB ? [CAPTURE_JOB_MARK, CAPTURE_JOB] : []),
      // Test seam (mirrors the rip server's RIP_TEST_* overrides): shrink the capture timings
      // so an e2e can drive the wedge/heal path in seconds against a fake rig. Unset in
      // production, where the skill's own safe defaults apply.
      ...RIP_TEST_TIMINGS,
    ], { cwd: REPO });
    p.stderr.on('data', (d) => { ripErr += d; });
    p.stdout.on('data', (d) => process.stderr.write(d)); // surface rip log to our stderr
    // A non-zero exit is NOT handled here any more. The rip skill writes a precise per-track
    // diagnosis (play-not-started / ah-not-recording / no-recording / play-failed) into
    // rip-manifest.json before it exits; rejecting on the exit code discarded that and
    // reported a generic 'system' failure instead. Read the manifest first, THEN decide.
    p.on('error', (e) => { ripErr += `spawn failed: ${e.message}\n`; });
    // null code = killed by a signal / never spawned → -1, NEVER 0: a signal death must not
    // read as a clean exit (that would demote a killed capture to a plain 'no-match').
    p.on('close', (code) => { ripExit = code == null ? -1 : code; res(); });
  });
  clearInterval(watch);
  await stopHls(); // capture done → stop tail so ffmpeg finalizes the HLS playlist

  // find the captured audio file — and the skill's own verdict — in the newest *_ripped folder
  let ripped = null;
  let ripTrack = null;
  try {
    const dirs = readdirSync(outBase).map((d) => join(outBase, d)).filter((d) => statSync(d).isDirectory() && d.endsWith('_ripped'));
    dirs.sort((x, y) => statSync(y).mtimeMs - statSync(x).mtimeMs);
    const files = dirs.length ? readdirSync(dirs[0]).filter((f) => /\.(m4a|aac|aiff|wav|mp3|caf|alac)$/i.test(f)) : [];
    if (files.length) ripped = join(dirs[0], files.sort()[0]);
    if (dirs.length) {
      const mf = JSON.parse(readFileSync(join(dirs[0], 'rip-manifest.json'), 'utf8'));
      ripTrack = (mf.tracks || [])[0] || null;
    }
  } catch { /* no manifest (skill crashed before writing one) — handled below */ }
  if (!ripped) {
    cleanupScratch();
    // Edition-required, and the skill judged NO track (it skipped the row): the required edition isn't
    // in the library export. When it did try a row, the real reason below wins: this check used to come
    // first for every variant rip and hid a blocked Music.app behind "not in the library" (2026-12-30).
    if (EXPL && !ripTrack && ripExit === 0) fail(`required ${EXPL} edition not in the library — nothing captured`, 'no-matching-edition');
    // PROPAGATE THE SKILL'S DIAGNOSIS. 'play-not-started' is the wedged-Music.app signature
    // (2026-08-12): the rip server heals on exactly this reason, so collapsing it into the
    // generic 'no-match' below would leave the remedy unreachable — which is what it did for
    // 38 hours. 'ah-not-recording' is the opposite cause with the identical symptom.
    if (ripTrack?.status === 'play-not-started') fail(ripTrack.err || 'Music never started playing', 'play-not-started');
    if (ripTrack?.status === 'ah-not-recording') fail(ripTrack.err || 'Audio Hijack recorded nothing', 'ah-not-recording');
    // Refusals that a retry minutes later cannot change: Music.app played a DIFFERENT track
    // (wrong-track), or the library row exists but has nothing playable (a greyed-out / pulled
    // row → 'unplayable-row'). Report them as themselves, never the generic 'no-match', so the
    // rip server treats them as terminal instead of re-playing the song 6 times in real time.
    // Any OTHER play-failed (e.g. the track isn't in the library yet: iCloud sync lag) stays
    // 'no-match' and keeps its retries.
    // Music stopped partway: a fragment, whatever its length adds up to. Retried like any short capture.
    if (ripTrack?.status === 'stopped-early') fail(`short-capture: ${ripTrack.err}`, 'short-capture');
    // Music would not confirm it had stopped, so nothing was recorded. A machine problem, not the song's.
    if (ripTrack?.status === 'music-not-quiet') fail(ripTrack.err, 'host-applescript-timeout');
    if (ripTrack?.status === 'wrong-track') fail(ripTrack.err || 'Music played a different track', 'wrong-track');
    if (ripTrack?.status === 'play-failed' && /no playable asset/.test(ripTrack.err || '')) fail(ripTrack.err, 'unplayable-row');
    // A dead Music/AppleEvent layer on this machine is a HOST failure (the server pauses the host and
    // requeues the song elsewhere), not a missing track. Shared regex: lib/capture-host.mjs APPLEEVENT_RE.
    if (ripTrack?.status === 'play-failed' && APPLEEVENT_RE.test(ripTrack.err || '')) fail(ripTrack.err, 'host-applescript-timeout');
    // Skill died before it could judge anything (crash/spawn failure) → a rig problem.
    if (ripExit !== 0 && !ripTrack) fail('rip skill failed: ' + (ripErr.slice(-300) || `exit ${ripExit}`), 'system');
    fail('no audio captured — is the track in the library and audio routed to system output?', 'no-match');
  }

  // transcode to mp3 256 and upload
  status('uploading', { message: 'transcoding + uploading' });
  const mp3 = join(TMP, `${SONG}.mp3`);
  try {
    execFileSync('ffmpeg', ['-y', '-i', ripped, '-map', '0:a:0', '-codec:a', 'libmp3lame', '-b:a', '256k', mp3], { stdio: 'ignore' });
  } catch (e) { fail('ffmpeg transcode failed: ' + e.message, 'system'); }
  // LENGTH GUARD — before the upload, so a partial capture never reaches S3, the manifest, or
  // the stem/analysis/lyrics/timbre offloads. A capture ends when Music.app stops playing, and
  // a playback cascade stops it EARLY: 54 s of a 221 s song used to be accepted as ok. Short /
  // grossly long ⇒ fail with a reason the rip server retries through its backoff ladder; a
  // small overrun whose tail is silent is trimmed (never music). See lib/rip-length-guard.mjs.
  const exp = resolveExpectedLength({
    catalogMs: LENGTH_SOURCE === 'catalog' ? LENGTH_MS : null,
    adhocMs: LENGTH_SOURCE === 'adhoc' ? LENGTH_MS : null,
    musicMs: ripTrack?.durationSec ? ripTrack.durationSec * 1000 : null,
    sourceType: SOURCE_TYPE,
  });
  // Music.app's own duration lets a complete capture of a shorter/longer Apple Music EDITION
  // pass (it would otherwise retry forever against the catalog length).
  const verdict = guardCaptureFile(mp3, { expectedMs: exp.expectedMs, analog: exp.analog, cfg: lengthGuardConfig(),
    musicMs: ripTrack?.durationSec ? ripTrack.durationSec * 1000 : null,
    log: (m) => console.error(`${m} (${SONG})`) });
  console.error(describeVerdict(SONG, verdict, exp.source) + (ripTrack?.durationSec ? ` [Music.app duration ${ripTrack.durationSec}s]` : ''));
  if (verdict.verdict === 'short' || verdict.verdict === 'long') {
    try { rmSync(mp3, { force: true }); } catch { /* best effort */ }
    fail(`${verdict.reason}: measured ${verdict.measuredMs} ms vs expected ${verdict.expectedMs} ms (${exp.source})`, verdict.reason);
  }
  const lengthInfo = { measuredMs: verdict.measuredMs ?? null, expectedMs: exp.expectedMs, expectedSource: exp.source,
    lengthVerdict: verdict.verdict === 'skip' ? `skip:${verdict.reason}` : (verdict.reason || verdict.verdict),
    ...(verdict.editionMs ? { editionMs: verdict.editionMs } : {}),
    ...(verdict.trimmedFromMs ? { trimmedFromMs: verdict.trimmedFromMs } : {}) };

  const key = `rips/${SONG}.mp3`;
  try {
    execFileSync('aws', ['s3', 'cp', mp3, `s3://${BUCKET}/${key}`, '--content-type', 'audio/mpeg', '--profile', PROFILE, '--region', REGION], { stdio: 'ignore' });
  } catch (e) { fail('s3 upload failed: ' + e.message, 'system'); }
  const bytes = statSync(mp3).size;

  cleanupScratch(); // remote: the upload is the last step that needs local scratch
  status('uploaded', { message: 'done', key, bytes, ...lengthInfo });
  console.log('RESULT ' + JSON.stringify({ ok: true, key, bytes, durationMs: lengthInfo.measuredMs ?? LENGTH_MS, ...lengthInfo }));
}
if (!a['probe-music']) main().catch((e) => fail(e.message, 'system'));
