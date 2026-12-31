#!/usr/bin/env node
// PocketDJ rip-on-demand API (runs on the iMac). The PWA calls this over the LAN /
// Tailscale to rip a song/album that isn't yet in the public S3 rips cache.
//
// Phase 1: ANALOG fast path only — resolve the album's recording at
// $POCKETDJ_ANALOG_BASE/<originalFilename>, ffmpeg-transcode the WHOLE album to
// mp3 256k, upload to s3://<bucket>/rips/<albumId>.mp3, and register every song of
// that album in rips/manifest.json (each with its startMs for later auto-seek).
// Apple Music (real-time capture via the rip skill / Claude agent) is Phase 2.
//
// Poll model: POST /rip → {jobId}; GET /jobs/:id → {phase,progress,url,error};
// phases queued→searching→ripping→uploading→ready (or error). Single-flight per
// album/song, concurrency 1.
//
// CAPTURE LENGTH GUARD (scripts/lib/rip-length-guard.mjs). A real-time capture ends when Music.app
// stops playing, so a playback cascade used to upload a 54 s fragment of a 221 s song as `ok` and
// derive stems/analysis/lyrics/timbre from it. The worker (rip-one.mjs, which owns the upload)
// ffprobes the transcoded file BEFORE upload and holds it to the catalog length (else the ad-hoc
// lengthMs, else Music.app's own duration; analog catalog songs trust only Music.app's):
//   short  measured < expected − max(5 %, 5 s)          → fail `short-capture`, backoff retry
//   long   measured > expected + 20 s (after trimming)  → fail `long-capture`, backoff retry
//   ok     a smaller overrun keeps its music; only a SILENT tail past expected is trimmed
//   skip   no expected length / analog without a trusted one → accepted, logged
// Knobs: RIP_LENGTH_GUARD=0, RIP_LENGTH_UNDER_RATIO, RIP_LENGTH_UNDER_SLACK_MS,
// RIP_LENGTH_OVER_SLACK_MS, RIP_LENGTH_SILENCE_DB, RIP_LENGTH_SILENCE_MIN_MS, RIP_LENGTH_TRIM_PAD_MS.
// The manifest's durationMs is now the MEASURED length. Repair existing bad captures with the
// ADMIN endpoint POST /rip-repair {songIds?, apply?, all?, force?}: a dry-run audit by default;
// apply drops the entries, deletes rips/<id>.mp3 + stems/analysis/lyrics/timbre/waveform, and
// re-rips with the derived offloads' dedup OFF (state: <tmp>/repaired.json).
//
// Dependency-free: node:http + shells to `ffmpeg` and `aws` (profile levi).
//
//   POCKETDJ_ANALOG_BASE=~/Downloads RIP_TOKEN=secret node scripts/rip-server.mjs
//   curl localhost:8787/health
import http from 'node:http';
import { spawn, execFile, execFileSync } from 'node:child_process';
import { readFileSync, existsSync, mkdirSync, writeFileSync, statSync, rmSync, readdirSync, openSync, fstatSync, readSync, closeSync, renameSync, copyFileSync, createWriteStream } from 'node:fs';
import { randomUUID, createHash, createPrivateKey, sign as cryptoSign } from 'node:crypto';
import { homedir, hostname } from 'node:os';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { analyzeAudio, ANALYSIS_VERSION, TIMBRE_VERSION } from './lib/audio-analyze.mjs';
import { separateStems, STEMS_VERSION, STEMS_MODEL, STEM_NAMES } from './lib/audio-stem.mjs';
import { timbreKeyFor, wantTimbre, buildTimbreBatches, timbreHealth, readResultRows,
  reconcileTimbreStamps, crossesTimbreProvenance, cloudKindFor, timbreSrcRank } from './lib/timbre-jobs.mjs';
import { findInLibrary, loadLibraryXML, loadLibraryTSV, indexLibrary } from './lib/am-match.mjs';
import { runOsascriptAsync } from './lib/am-music.mjs';
import { captureWithHeal, createHealGate, healMusic, WEDGED_REASON } from './lib/music-health.mjs';
import { foldCloudReindex } from './lib/cloud-reindex-fold.mjs';
import { lengthGuardConfig, auditManifestLengths, repairTargetsFor, dropPreRepairRows } from './lib/rip-length-guard.mjs';
import { AWS_ENV } from './lib/aws-env.mjs';
import { parseS3Listing, findOrphans, buildAdoptions } from './lib/manifest-reconcile.mjs';
import { shrinkVerdict, backupsToPrune, backupNameFor } from './lib/manifest-guard.mjs';
import { buildStatus } from './lib/server-status.mjs';
import { pickQueueIndex, missAction, aheadQuietOver, advanceMissClock, clearMissOn } from './lib/rip-farm.mjs';
import { loadCaptureHosts, runOnCaptureHost, probeHost, probeMusicHere, remoteStop, syncCaptureHost, captureCodeHash, isHostLevelFailure } from './lib/capture-host.mjs';
import { artifactRoot as amArtifactRoot, snapshotDir as amSnapshotDir,
         ensureDirs as ensureArtifactDirs, pruneArtifacts } from './lib/am-artifacts.mjs';
const LYRICS_VERSION = 1;   // timed-lyrics sidecar version; keep in sync with LYRICS_VERSION in scripts/stem-worker.mjs

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO = resolve(__dirname, '..');

// Optional machine-local env file (~/.pocketdj/rip-server.env, chmod 600). The launchd
// plist is checked into the repo, so secrets (RIP_TOKEN / RIP_ADMIN_TOKEN) plus any
// optional flags (RIP_PUBLIC=0 opt-out, RIP_RATE_LIMIT=1) live here instead — the
// tokens are written by scripts/setup-rip-funnel.sh, and the file survives a plist
// reinstall. Real environment variables always win.
try {
  for (const line of readFileSync(join(homedir(), '.pocketdj', 'rip-server.env'), 'utf8').split('\n')) {
    const m = line.match(/^\s*([A-Z0-9_]+)\s*=\s*(.*?)\s*$/);
    if (m && !(m[1] in process.env)) process.env[m[1]] = m[2];
  }
} catch { /* no env file — tokenless defaults (public posture, auth off) */ }

const CFG = {
  port: parseInt(process.env.RIP_PORT || '8787', 10),
  token: process.env.RIP_TOKEN || '', // bearer; empty = no auth (local dev / Tailnet-only)
  // ADMIN tier: gates the endpoints that mutate the corpus at scale or drive this
  // machine's library tooling (backfills, ingest, analysis, am-sync). Unset ⇒ those
  // endpoints fall back to the global RIP_TOKEN gate (Tailnet-only deployments).
  adminToken: process.env.RIP_ADMIN_TOKEN || '',
  // PUBLIC (Tailscale Funnel) posture is the DEFAULT — beta doctrine: the server is
  // meant to be internet-reachable (scripts/setup-rip-funnel.sh mounts :10000 and
  // provisions the tokens). RIP_PUBLIC=0 opts a local experiment out. Public never
  // refuses to boot; missing/collapsed tokens warn loudly instead (high-trust beta,
  // simplicity first).
  public: process.env.RIP_PUBLIC !== '0',
  // Per-IP rate limiting is a FEATURE FLAG, default OFF (beta doctrine again: a handful
  // of high-trust testers should never see a 429). RIP_RATE_LIMIT=1 arms it.
  rateLimit: process.env.RIP_RATE_LIMIT === '1',
  // Browse ▸ Discover search proxy target (env-overridable so tests can stub it).
  searchBase: process.env.RIP_SEARCH_BASE || 'https://itunes.apple.com/search',
  // Browse ▸ Discover album-track expansion target (iTunes lookup — env-overridable for tests).
  lookupBase: process.env.RIP_LOOKUP_BASE || 'https://itunes.apple.com/lookup',
  // ---- Apple Music developer token (GET /musickit-token): the Android MusicKit SDK
  // needs an ES256 JWT signed by an Apple Music (MusicKit) key. Minted in-process from
  // the .p8 below (kid=iss defaults are Levi's, VERIFIED 200 against api.music.apple.com).
  // exp is capped at 6 months by Apple; default 150 d leaves headroom. Never ship the .p8.
  musicKitKeyPath: (process.env.MUSICKIT_P8
    || join(homedir(), '.appstoreconnect', 'private_keys', 'AuthKey_9JRN4H68X4.p8')).replace(/^~/, homedir()),
  musicKitKeyId: process.env.MUSICKIT_KID || '9JRN4H68X4',
  musicKitTeamId: process.env.MUSICKIT_TEAM || 'EC27UF79GL',
  musicKitTtlSec: parseInt(process.env.MUSICKIT_TTL_SEC || String(150 * 24 * 3600), 10), // 150 d ≤ 6 mo cap
  profile: process.env.AWS_PROFILE || AWS_ENV.profile,
  region: process.env.AWS_REGION || 'us-west-2',
  bucket: process.env.RIP_BUCKET || AWS_ENV.buckets.rips,
  analogBase: (process.env.POCKETDJ_ANALOG_BASE || join(homedir(), 'Downloads')).replace(/^~/, homedir()),
  libraryXml: (process.env.POCKETDJ_LIBRARY_XML || join(homedir(), 'Downloads', 'Library.xml')).replace(/^~/, homedir()),
  // ---- AM-sync (daily 04:00 + on-demand /am-sync): keep "Apple Music (Local)" in step ----
  // Read the AUTO-MAINTAINED shared Library.xml (Music ▸ Settings ▸ Advanced ▸ "Share Library
  // XML…" writes ~/Music/Music/Library.xml as the library changes — always fresh, plain file
  // read, no removable-volume TCC). Distinct from CFG.libraryXml (the ~/Downloads/Library.xml
  // that feeds the cloud-rip probe + the rip skill). Falls back to CFG.libraryXml at runtime
  // if this file doesn't exist (warned). The change-set OUTPUT goes to downloadsDir (overridable
  // to a temp dir for tests); the machine-local DETECTION cursor lives in amSyncStateDir (never
  // in the repo — the cron-agent owns a SEPARATE ship cursor in index-out/apple-music/state.json).
  amLibraryXml: (process.env.POCKETDJ_AM_LIBRARY_XML
    || join(homedir(), 'Music', 'Music', 'Library.xml')).replace(/^~/, homedir()),
  // LEGACY — no longer written to. The sync's snapshots and change-sets now live under
  // ~/Documents/PocketDJ (see scripts/lib/am-artifacts.mjs); this stays only so an installed
  // plist that still sets POCKETDJ_DOWNLOADS_DIR doesn't fail to parse. Note that
  // ~/Downloads/Library.xml is a DIFFERENT thing — the user's manual export, still read via
  // CFG.libraryXml / POCKETDJ_LIBRARY_XML above.
  downloadsDir: (process.env.POCKETDJ_DOWNLOADS_DIR
    || join(homedir(), 'Downloads')).replace(/^~/, homedir()),
  amSyncStateDir: (process.env.POCKETDJ_AM_STATE_DIR
    || join(homedir(), '.pocketdj', 'am-sync')).replace(/^~/, homedir()),
  ahRecDir: (process.env.POCKETDJ_AH_REC_DIR || join(homedir(), 'Music', 'Audio Hijack')).replace(/^~/, homedir()),
  useAgent: process.env.RIP_AGENT === '1', // Phase 2: run the rip skill via a headless Claude agent (adaptive)
  // SECOND CAPTURE HOST(S) (the Air). Env POCKETDJ_CAPTURE_HOSTS or ~/.pocketdj/capture-hosts.json; none
  // configured ⇒ local-only, exactly as before. A malformed config is logged and ignored (local-only).
  captureHosts: (() => { try { return loadCaptureHosts(); } catch (e) { console.error(`  capture hosts ignored: ${e.message}`); return []; } })(),
  worker: process.env.RIP_WORKER || join(REPO, 'scripts/rip-one.mjs'), // digital capture worker (swappable for tests)
  sources: (process.env.RIP_SOURCES || `${REPO}/public/current-index.json,${REPO}/public/apple-music-index.json,${REPO}/public/digital-index.json`)
    .split(',').map((s) => s.trim()).filter(Boolean),
  tmp: join(homedir(), '.pocketdj', 'rips'),
  // ITEM 10 (CRITIC-H): in-process cloud-analog -> public/current-index.json fold. The
  // ANALOG catalog file we fold INTO (cloud bpm/key/length precedence). Disable with
  // RIP_PUBLIC_FOLD=0. Defaults to the analog source in RIP_SOURCES (current-index.json).
  publicIndex: (process.env.RIP_PUBLIC_INDEX || `${REPO}/public/current-index.json`).replace(/^~/, homedir()),
  publicFold: process.env.RIP_PUBLIC_FOLD !== '0',
  // ---- Stemify (Demucs stem separation) — see docs/design/stems-demucs-stemify-spec.md ----
  // THE single model knob (must equal STEMS_MODEL in lib/audio-stem.mjs); v3 fallback:
  // POCKETDJ_DEMUCS_MODEL=hdemucs_mmi | mdx_extra. Runtime native(MPS, fast)|docker(CPU,portable).
  demucsModel: process.env.POCKETDJ_DEMUCS_MODEL || 'htdemucs',
  demucsDevice: process.env.POCKETDJ_DEMUCS_DEVICE || 'mps', // forced to cpu when runtime=docker
  demucsRuntime: process.env.POCKETDJ_DEMUCS_RUNTIME || 'native',
  stemImage: process.env.POCKETDJ_STEM_IMAGE || 'pocketdj-stems:latest',
  stemFormat: process.env.POCKETDJ_STEM_FORMAT || 'mp3',
  stemBitrate: process.env.POCKETDJ_STEM_BITRATE || '256', // integer kbps
  stemDeadlineMs: process.env.POCKETDJ_STEM_DEADLINE_MS ? parseInt(process.env.POCKETDJ_STEM_DEADLINE_MS, 10) : 30 * 60_000, // one value; watchdog = +30s
  stemCollectionCap: process.env.POCKETDJ_STEM_COLLECTION_CAP ? parseInt(process.env.POCKETDJ_STEM_COLLECTION_CAP, 10) : 60, // guard against an accidental huge job
  // OFFLOAD: manifest-song stems separate on cloud SQS workers (scripts/stem-worker.mjs) instead
  // of the in-process demucs path — frees the Mac from the CPU/thermal contention that made
  // realtimeCaptureActive() defer stems behind captures. Default ON. Uploaded custom audio
  // (/stemify-custom) still separates locally. Set POCKETDJ_STEM_OFFLOAD=0 to revert to in-process.
  stemOffload: process.env.POCKETDJ_STEM_OFFLOAD !== '0',
  // Offload DIGITAL-song audio analysis (bpm/key/beatgrid/waveform) to the same cloud workers,
  // replacing the local Docker/librosa pass (which bottlenecks + breaks when Docker is down).
  // Analog analysis stays local. Set POCKETDJ_ANALYSIS_OFFLOAD=0 to revert.
  analysisOffload: process.env.POCKETDJ_ANALYSIS_OFFLOAD !== '0',
  // Offload timed-lyrics transcription (faster-whisper over the vocals stem) to the same cloud
  // workers. Lyrics ride the results-fold pump, so this follows stemOffload by default (a lyrics
  // job needs stems, and the pump only runs when stemOffload is on). Set POCKETDJ_LYRICS_OFFLOAD=0/1 to override.
  lyricsOffload: process.env.POCKETDJ_LYRICS_OFFLOAD != null ? process.env.POCKETDJ_LYRICS_OFFLOAD !== '0' : process.env.POCKETDJ_STEM_OFFLOAD !== '0',
  // AUTO PIPELINE: every FRESH rip chases its full derived set by default — stems (→ the stems
  // fold auto-enqueues lyrics) alongside the analysis pass — so a newly ripped or demuxed song
  // arrives fully analyzed with zero taps. Follows stemOffload (the cloud fleet absorbs the
  // Demucs load; the local serial path would choke on bulk rips). POCKETDJ_AUTO_STEM_ON_RIP=0/1 overrides.
  autoStemOnRip: process.env.POCKETDJ_AUTO_STEM_ON_RIP != null ? process.env.POCKETDJ_AUTO_STEM_ON_RIP !== '0' : process.env.POCKETDJ_STEM_OFFLOAD !== '0',
  stemJobsQueue: process.env.POCKETDJ_STEM_JOBS_QUEUE || AWS_ENV.queues.stemJobs,
  stemResultsQueue: process.env.POCKETDJ_STEM_RESULTS_QUEUE || AWS_ENV.queues.stemResults,
  stemDlqQueue: process.env.POCKETDJ_STEM_DLQ_QUEUE || AWS_ENV.queues.stemDlq,
  // ---- Cloud TIMBRE offload (scripts/timbre-worker.mjs on the arm64 fleet) ----
  // The 14-axis recommendation vector. OWN queues, not the stem lane's: the stem fleet is x86_64
  // and cannot run the calibrated arm64 pocketdj-audio image, and a timbre job landing on the
  // stem queue would be claimed by a stem worker, produce nothing, and be DELETED — the job gone
  // with an empty DLQ and nothing looking wrong. See scripts/timbre-sqs-setup.mjs.
  timbreOffload: process.env.POCKETDJ_TIMBRE_OFFLOAD !== '0',
  // A timbre job is a BATCH of songs sharing one warm python fleet (93% of naive per-song cost is
  // warm-up), so the enqueue chunks rather than sending one message per song.
  timbreBatchSize: Number(process.env.POCKETDJ_TIMBRE_BATCH_SIZE || 50),
  // T3 backstop sweep interval. Lives IN THIS PROCESS — which is already running, already holds
  // the manifest, and already has credentials. scripts/install-rec-audio-nightly.sh's launchd job
  // is a no-op until ~/.pocketdj/rec-audio.env holds REC_ENGINE_BASE + REC_ENROLL_SECRET, which
  // that script cannot invent; a nightly gated on an empty credential file is exactly how the
  // corpus froze for 14 days. A sweep with nothing to sweep costs nothing.
  timbreSweepMs: Number(process.env.POCKETDJ_TIMBRE_SWEEP_MS || 6 * 60 * 60_000),
  timbreJobsQueue: process.env.POCKETDJ_TIMBRE_JOBS_QUEUE || AWS_ENV.queues.timbreJobs,
  timbreResultsQueue: process.env.POCKETDJ_TIMBRE_RESULTS_QUEUE || AWS_ENV.queues.timbreResults,
  timbreDlqQueue: process.env.POCKETDJ_TIMBRE_DLQ_QUEUE || AWS_ENV.queues.timbreDlq,
  // The DURABLE RESULT CORPUS — <results>/*.ndjson, where every vector this corpus has ever had
  // actually lives. The manifest stamp is the ongoing record; this is the historical one, and
  // the sweep MUST consult it or it re-runs 5,388 already-measured songs on EC2 forever.
  timbreResultsDir: process.env.POCKETDJ_TIMBRE_RESULTS
    || join(process.env.HOME || homedir(), '.pocketdj', 'timbre-batch', 'results'),
};
// PUBLIC posture always boots (simplicity wins during beta — setup-rip-funnel.sh
// provisions tokens before the Funnel port is ever mounted), but a missing or collapsed
// tier is still worth shouting about in the log:
if (CFG.public) {
  if (!CFG.token) {
    console.warn('⚠ public posture with NO RIP_TOKEN — every endpoint is open if the Funnel is mounted; run scripts/setup-rip-funnel.sh to provision tokens.');
  } else if (!CFG.adminToken) {
    console.warn('⚠ public posture with no RIP_ADMIN_TOKEN — admin endpoints fall back to the user token.');
  } else if (CFG.token === CFG.adminToken) {
    console.warn('⚠ RIP_TOKEN equals RIP_ADMIN_TOKEN — the tiers are collapsed; every beta-user token holder is admin.');
  }
}
// An armed rate limit exempts the admin tier via adminAuthed(), which deliberately
// falls back to the user token (or everyone, tokenless) when no distinct admin token
// exists — configs where the armed limiter is partially or fully inert. Warn rather
// than silently report rateLimit:true in /health while nothing limits.
if (CFG.rateLimit && (!CFG.token || !CFG.adminToken || CFG.token === CFG.adminToken)) {
  console.warn('⚠ RIP_RATE_LIMIT=1 needs BOTH tokens set and distinct to bite — in this config the admin-tier exemption covers ' +
    (CFG.token || CFG.adminToken ? 'every token holder' : 'everyone') + ', so the limiter is inert.');
}
// Capture length guard (lib/rip-length-guard.mjs). The CAPTURE-time check runs in the worker
// (rip-one.mjs owns the upload) with the same env knobs, which it inherits from this process;
// this copy drives the /rip-repair audit so both apply one rule.
const LENGTH_GUARD = lengthGuardConfig();
const PUBLIC_BASE = `https://${CFG.bucket}.s3.${CFG.region}.amazonaws.com`;
const publicUrl = (key) => `${PUBLIC_BASE}/${key}`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------------- self-healing: per-job watchdog + transient retry/backoff ----------------
// A capture that hangs (Music.app / Audio Hijack stuck) would otherwise leave `working`
// true forever and freeze the WHOLE queue. pump() races runJob against a DURATION-AWARE
// deadline; on the deadline we group-kill the active worker (the SAME kill /rip-cancel
// uses) and reject so the job fail()s and the queue advances. A transient failure (drive
// unmounted, network blip, watchdog timeout, spawn error) is REQUEUED with capped
// exponential backoff so a remount / blip self-heals; a permanent failure (unknown song,
// no analog reference, explicit cancel) is NOT retried.
// The test-override env vars (RIP_TEST_*) let the e2e shrink the timeouts/backoff so a
// hang/retry cycle runs in seconds; production uses the safe defaults.
const numEnv = (k, d) => (process.env[k] ? parseInt(process.env[k], 10) : d);
const SELFHEAL = {
  // digital/cloud real-time capture: (song length || default) * mult + buffer, floored/ceiled.
  digitalMult: 1.5,
  digitalBufferMs: numEnv('RIP_TEST_DIGITAL_BUFFER_MS', 90_000), // +90s for spawn/seek/upload slack
  digitalDefaultLenMs: 6 * 60_000, // unknown length → assume a 6-min song
  digitalFloorMs: numEnv('RIP_TEST_DIGITAL_FLOOR_MS', 90_000), // never kill a legit capture before this
  digitalCeilMs: 30 * 60_000,     // hard ceiling (a single track can't legitimately run 30 min)
  // analog ffmpeg transcode of a whole album + per-song cuts: a generous fixed cap (transcode
  // is fast; the cut pass adds a few ffmpeg+upload passes per song).
  analogCapMs: numEnv('RIP_TEST_ANALOG_CAP_MS', 20 * 60_000),
  // capped exponential backoff requeue for TRANSIENT failures. The longer tail is the
  // eventual-consistency window for the recognizer add-to-library flow: a just-added track
  // reaches the Mac's Music library via iCloud sync minutes later, so we keep retrying the
  // live-search capture (rip.mjs --search-fallback) until it lands. ~30s,2m,5m,10m,15m ≈ 32m.
  maxAttempts: numEnv('RIP_TEST_MAX_ATTEMPTS', 6), // total tries (attempt 1 = the original run)
  backoffMs: process.env.RIP_TEST_BACKOFF_MS
    ? process.env.RIP_TEST_BACKOFF_MS.split(',').map((s) => parseInt(s, 10))
    : [30_000, 120_000, 300_000, 600_000, 900_000], // index by attempt-1
};
function jobDeadlineMs(job, song) {
  const analog = song && song.sourceType === 'analog' && !job.preferCloud;
  if (analog) return SELFHEAL.analogCapMs;
  const lenMs = (song && song.length) || SELFHEAL.digitalDefaultLenMs;
  const d = lenMs * SELFHEAL.digitalMult + SELFHEAL.digitalBufferMs;
  return Math.min(SELFHEAL.digitalCeilMs, Math.max(SELFHEAL.digitalFloorMs, d));
}
// Permanent (never retry): not in catalog, no analog file reference, explicit cancel.
// Everything else (transient): drive/source missing, aws/s3/network, watchdog timeout,
// generic capture/ffmpeg spawn/exit errors → retry with backoff.
const TIMEOUT_MARK = 'watchdog timeout';
// Capture outcomes a retry can't change: Music.app plays a different track for this row, or the
// row has no playable asset. The library has to change first (re-add, rename), not the clock.
const TERMINAL_CAPTURE_REASONS = new Set(['wrong-track', 'unplayable-row']);
// LIBRARY MISSES: the song is not in THIS host's Music library (no matching edition, no match, or a row
// with no playable file). Recorded per host on the job (job.missingOn); the other hosts may have it.
const MISSING_REASONS = new Set(['no-matching-edition', 'no-match', 'unplayable-row']);
// How long a job waits for a host it has not missed on before it fails, naming what is missing.
const MISSING_WAIT_MS = numEnv('RIP_TEST_MISSING_WAIT_MS', 45 * 60_000);
const hostLabel = (id) => (id === 'local' ? 'the iMac' : id);
const songLabel = (job) => { const s = songById.get(job.songId); return s ? (s.name || s.id) : job.songId; };
function isTransient(job, msg) {
  if (job.canceled || msg === 'canceled') return false;
  if (job.terminalMissing) return false; // missing on every enabled host: retrying cannot help
  if (TERMINAL_CAPTURE_REASONS.has(job.reason)) return false;
  const m = String(msg || '');
  if (/unknown songId/.test(m)) return false;
  if (/no analog file reference/.test(m)) return false;
  return true; // analog source missing, s3/network, timeout, spawn/exit, generic capture failure
}

// ---------------- self-healing (2): a WEDGED Music.app playback engine ----------------
// The backoff ladder above retries the SAME command after waiting, which fixes transient
// EXTERNAL conditions (drive remount, iCloud sync latency, S3 blip). It cannot fix a
// persistent LOCAL one: on 2026-08-12 Music.app's playback engine wedged after ~25 days of
// uptime and every attempt failed identically for 38 hours — 6 attempts × 32 minutes of
// waiting changed nothing, because waiting was never the remedy. Restarting Music.app was,
// and no code path could reach it.
//
// So exactly one reason code — the worker's 'play-not-started', i.e. play was ACCEPTED but
// the player never reached state=playing — earns a quit/relaunch of Music.app and ONE retry.
// Bounded by createHealGate: a cooldown sets the rate and a CIRCUIT BREAKER sets the end, so a
// genuinely dead Mac degrades into the ordinary retry ladder instead of a quit/relaunch loop.
//
// TWO PROPERTIES THIS WIRING MUST PRESERVE, both easy to lose by accident:
//   · the heal must not block the event loop. This is an HTTP daemon; runOsascript is spawnSync
//     and would freeze status polling, HLS and — critically — /rip-cancel for the whole restart.
//     Hence runOsascriptAsync and an async pkill.
//   · the gate's counters must survive a RESTART of this process, or launchd's KeepAlive hands a
//     crash-looping server a fresh cooldown (and a fresh breaker) every respawn.
const HEAL = {
  enabled: process.env.RIP_MUSIC_HEAL !== '0',
  cooldownMs: numEnv('RIP_TEST_HEAL_COOLDOWN_MS', 20 * 60_000),
  maxPerHour: numEnv('RIP_TEST_HEAL_MAX_PER_HOUR', 3),
  // Consecutive heals that produce no successful capture before we stop restarting Music and
  // leave it to the retry ladder. 0 disables the breaker.
  maxIneffective: numEnv('RIP_TEST_HEAL_MAX_INEFFECTIVE', 3),
  quitTimeoutMs: numEnv('RIP_TEST_HEAL_QUIT_MS', 15_000),
  relaunchTimeoutMs: numEnv('RIP_TEST_HEAL_RELAUNCH_MS', 60_000),
};
// Small sidecar next to the durable queue; a torn/absent file just means "start clean".
const HEAL_STATE_FILE = join(CFG.tmp, 'heal-gate.json');
const healGate = createHealGate({
  cooldownMs: HEAL.cooldownMs, maxPerHour: HEAL.maxPerHour, maxIneffective: HEAL.maxIneffective,
  load: () => JSON.parse(readFileSync(HEAL_STATE_FILE, 'utf8')),
  save: (s) => { try { mkdirSync(CFG.tmp, { recursive: true }); writeFileSync(HEAL_STATE_FILE, JSON.stringify(s)); } catch { /* best effort */ } },
});
// Async: pkill is quick, but this runs inside the request-serving process and there is no
// reason for even a short synchronous stall in it.
const forceKillMusic = () => new Promise((res) => { execFile('pkill', ['-x', 'Music'], () => res()); });
async function healMusicApp() {
  // NEVER quit Music while audio is being captured. The queue is serial and this only runs
  // after the worker child closed, so this is a belt-and-braces assertion, not a race fix —
  // the real protection against a second capture landing on top of a heal is captureWithHeal's
  // canceled() re-check AFTER the heal returns.
  if (activeChild.p) {
    console.error('  HEAL-SKIPPED a capture child is still in flight — refusing to restart Music.app');
    return { healed: false, escalated: false, elapsedMs: 0, steps: ['refused-inflight'] };
  }
  return healMusic({
    osa: runOsascriptAsync, sleep, log: (m) => console.error('  ' + m), forceKill: forceKillMusic,
    quitTimeoutMs: HEAL.quitTimeoutMs, relaunchTimeoutMs: HEAL.relaunchTimeoutMs,
  });
}

// Bump when the server gains capabilities the app must detect. The app warns (banner)
// when a reachable server reports an older protocol than it needs.
//   1 = original rip-on-demand   ·   2 = live HLS streaming (/hls)
const RIP_PROTOCOL = 2;
mkdirSync(join(CFG.tmp, 'jobs'), { recursive: true });
const QUEUE_DIR = join(CFG.tmp, 'queue');
mkdirSync(QUEUE_DIR, { recursive: true });
const SYNC_JOBS_DIR = join(CFG.tmp, 'sync-jobs'); // AM-sync job state (survives a mid-poll restart)
mkdirSync(SYNC_JOBS_DIR, { recursive: true });

// ---------------- catalog (songId/albumId → metadata) ----------------
const songById = new Map();
const albumById = new Map();
const songsByAlbum = new Map();
function loadCatalog() {
  for (const f of CFG.sources) {
    if (!existsSync(f)) { console.warn('  source missing:', f); continue; }
    const idx = JSON.parse(readFileSync(f, 'utf8'));
    const sourceType = idx.manifest?.sourceType || 'analog';
    const sourceName = idx.manifest?.sourceName || idx.manifest?.source || 'unknown';
    for (const a of idx.albums || []) albumById.set(a.id, { ...a, sourceType, sourceName });
    for (const s of idx.songs || []) {
      const rec = { ...s, sourceType, sourceName };
      songById.set(s.id, rec);
      if (s.albumId) {
        if (!songsByAlbum.has(s.albumId)) songsByAlbum.set(s.albumId, []);
        songsByAlbum.get(s.albumId).push(rec);
      }
    }
    console.error(`  loaded ${f} (${(idx.albums || []).length} albums, ${(idx.songs || []).length} songs)`);
  }
}

// ---------------- Apple Music library index (cloud-rip accept-time probe) ----------------
// When ripFromCloud is on, an ANALOG song that EXACT-matches a library entry is captured
// from Apple Music instead of the vinyl file. The 161MB library plist is parsed once and
// cached OFF the request path (warmLibIndex runs on a setImmediate at startup); if a cloud
// rip arrives before the index is warm, hasExactAMMatch returns false → analog (benign,
// the next request after warm goes cloud). EXACT-only by design: a loose subset match can
// capture the WRONG track, and a cloud rip is indistinguishable from a real rip, so vinyl
// (always the correct cut) wins for loose matches.
let libIndex = null, libIndexLoading = false;
function warmLibIndex() {
  if (libIndex || libIndexLoading) return;
  libIndexLoading = true;
  setImmediate(() => {
    try {
      const xml = CFG.libraryXml;
      let entries = [];
      if (existsSync(xml)) entries = loadLibraryXML(xml);
      else { const tsv = xml.replace(/\.xml$/, '.tsv'); if (existsSync(tsv)) entries = loadLibraryTSV(tsv); }
      libIndex = indexLibrary(entries);
      console.error(`  library index: ${libIndex.count} tracks`);
    } catch (e) { console.error('  library index failed', e.message); libIndex = indexLibrary([]); }
    finally { libIndexLoading = false; }
  });
}
function hasExactAMMatch(song) {
  if (!libIndex) return false;
  try { return findInLibrary(libIndex, song.artist || '', song.name || '').match === 'exact'; }
  catch { return false; }
}

// ---------------- manifest (in-memory mirror of s3://.../rips/manifest.json) ----------------
let manifest = {};
function aws(args) {
  return new Promise((res, rej) => {
    execFile('aws', [...args, '--profile', CFG.profile, '--region', CFG.region], { maxBuffer: 64 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) { lastAwsError = { at: Date.now(), msg: String(stderr || err.message).split('\n')[0].slice(0, 200) }; rej(new Error(stderr || err.message)); } else res(stdout);
    });
  });
}
let lastAwsError = null; // surfaced by GET /status

// MANIFEST LOAD IS FAIL-CLOSED (2026-12-02 incident): this used to `catch { manifest = {} }`, so ONE
// transient aws failure at boot loaded an empty manifest, the server re-registered ~1.3k digital rows,
// SAVED, and silently destroyed a 6,411-entry index (~4,650 rips stranded in S3). Now: retry, and if
// it still fails, STAY UNLOADED — POST /rip is refused (503), saves are blocked, /status says
// "action", and a timer keeps retrying until S3 answers. Only a genuinely absent object (a fresh
// bucket) may start empty, and only when no high-water mark says it used to have entries.
let manifestLoaded = false;
let manifestLoadError = null;
let manifestBlockedReason = null;
const HIGHWATER_FILE = join(homedir(), '.pocketdj', 'manifest-highwater.json');
function readHighWater() { try { return JSON.parse(readFileSync(HIGHWATER_FILE, 'utf8')).count || 0; } catch { return 0; } }
function writeHighWater(count) {
  try { if (count > readHighWater()) writeFileSync(HIGHWATER_FILE, JSON.stringify({ count, at: Date.now() })); } catch { /* best effort */ }
}
async function loadManifest() {
  let lastErr = null;
  for (let i = 0; i < 3; i++) {
    try {
      const out = await aws(['s3', 'cp', `s3://${CFG.bucket}/rips/manifest.json`, '-']);
      const m = JSON.parse(out || '{}');
      if (!m || typeof m !== 'object' || Array.isArray(m)) throw new Error('manifest is not an object');
      manifest = m; manifestLoaded = true; manifestLoadError = null; manifestBlockedReason = null;
      writeHighWater(Object.keys(manifest).length);
      console.error(`  manifest: ${Object.keys(manifest).length} songs cached`);
      return true;
    } catch (e) {
      lastErr = e;
      if (/NoSuchKey|does not exist|404/i.test(String(e.message)) && readHighWater() < 100) {
        manifest = {}; manifestLoaded = true; manifestLoadError = null;
        console.error('  manifest: none in S3 yet — starting empty (no prior high-water mark)');
        return true;
      }
      if (i < 2) await new Promise((r) => setTimeout(r, 400 * (i + 1)));
    }
  }
  manifestLoaded = false;
  manifestLoadError = String(lastErr?.message || lastErr).split('\n')[0].slice(0, 200);
  console.error(`  ✗ MANIFEST LOAD FAILED (${manifestLoadError}) — rips paused + saves blocked until S3 answers; retrying every 60s`);
  return false;
}
let manifestRetryTimer = null;
function ensureManifestRetry() {
  if (manifestRetryTimer) return;
  manifestRetryTimer = setInterval(async () => {
    if (manifestLoaded) { clearInterval(manifestRetryTimer); manifestRetryTimer = null; return; }
    if (await loadManifest()) { clearInterval(manifestRetryTimer); manifestRetryTimer = null; console.error('  ✓ manifest recovered — rips resumed'); resumePending(); }
  }, numEnv('RIP_TEST_MANIFEST_RETRY_MS', 60_000));
  manifestRetryTimer.unref?.();
}
// Serialized so concurrent callers (a rip finishing while /ingest-digital or a backfill saves)
// can't interleave: two writers sharing the one temp file + out-of-order S3 uploads would drop
// updates. Each queued save re-serializes the LATEST in-memory manifest when it runs, so a save
// queued behind another still captures every mutation made meanwhile.
// Resolves true on a successful S3 upload, false on failure (never rejects) — callers that
// must not discard their trigger until the manifest is durable (pumpStemResults) check it.
let saveChain = Promise.resolve();
function saveManifest() {
  saveChain = saveChain.then(async () => {
    if (!manifestLoaded) { console.error('  saveManifest refused: manifest never loaded (would overwrite S3 with a partial index)'); return false; }
    const n = Object.keys(manifest).length;
    const v = process.env.RIP_MANIFEST_SHRINK_OK === '1' ? { ok: true } : shrinkVerdict(readHighWater(), n);
    if (!v.ok) { manifestBlockedReason = v.reason; console.error(`  ✗ saveManifest BLOCKED: ${v.reason}`); return false; }
    manifestBlockedReason = null;
    const tmp = join(CFG.tmp, 'manifest.json');
    writeFileSync(tmp, JSON.stringify(manifest));
    await aws(['s3', 'cp', tmp, `s3://${CFG.bucket}/rips/manifest.json`, '--content-type', 'application/json']);
    writeHighWater(n);
    backupManifestDaily(tmp).catch(() => {});
    return true;
  }).catch((e) => { console.error('  saveManifest failed:', e.message); return false; });
  return saveChain;
}

// Daily S3 copy of the manifest (bucket versioning is off, so a bad save was unrecoverable). Keeps 14.
let lastBackupDay = '';
async function backupManifestDaily(tmp) {
  const name = backupNameFor();
  if (name === lastBackupDay) return;
  lastBackupDay = name;
  const dir = `s3://${CFG.bucket}/rips/manifest-backups/`;
  await aws(['s3', 'cp', tmp, `${dir}${name}`, '--content-type', 'application/json']);
  try {
    const names = (await aws(['s3', 'ls', dir])).split('\n').map((l) => l.trim().split(/\s+/).pop()).filter(Boolean);
    for (const n of backupsToPrune(names, 14)) await aws(['s3', 'rm', `${dir}${n}`]);
  } catch { /* pruning is best effort */ }
}

// ORPHAN SWEEP: rips that exist in S3 but not in the manifest are invisible to every client (they
// re-rip in real time). Lists the bucket, adopts length-valid orphans (same rule as /rip-repair), and
// reports bad-length ones. Runs at boot, every 6h, and on demand (POST /repair reconcile-manifest).
const orphanState = { sweptAt: 0, adoptable: 0, skipped: 0, adopted: 0, running: false };
async function sweepOrphans({ apply = true } = {}) {
  if (!manifestLoaded || orphanState.running) return orphanState;
  orphanState.running = true;
  try {
    const files = parseS3Listing(await aws(['s3', 'ls', `s3://${CFG.bucket}/rips/`, '--recursive']));
    const ids = findOrphans(files, manifest);
    const analyses = new Map();
    const probe = buildAdoptions(files, manifest, (id) => findSongOrVariant(id), { ids });
    if (apply) {
      const want = Object.keys(probe.add).filter((id) => files.has(`rips/analysis/${id}.json`));
      for (let i = 0; i < want.length; i += 8) {
        await Promise.all(want.slice(i, i + 8).map(async (id) => {
          try { analyses.set(id, JSON.parse(await aws(['s3', 'cp', `s3://${CFG.bucket}/rips/analysis/${id}.json`, '-']))); } catch { /* adopt without grid */ }
        }));
      }
    }
    const r = apply ? buildAdoptions(files, manifest, (id) => findSongOrVariant(id), { ids, analyses }) : probe;
    const skipped = r.skipped.short.length + r.skipped.long.length;
    let adopted = 0;
    if (apply && Object.keys(r.add).length) {
      for (const [id, e] of Object.entries(r.add)) if (!manifest[id]) { manifest[id] = e; adopted++; }
      if (!(await saveManifest())) { for (const id of Object.keys(r.add)) delete manifest[id]; adopted = 0; }
    }
    Object.assign(orphanState, { sweptAt: Date.now(), adoptable: apply ? 0 : Object.keys(r.add).length, skipped, adopted, noSong: r.skipped.noSong.length,
      skippedIds: { short: r.skipped.short, long: r.skipped.long } });
    if (ids.length) console.error(`  orphan sweep: ${ids.length} unlisted rip(s) → ${apply ? `adopted ${adopted}` : `${Object.keys(r.add).length} adoptable`}, ${r.skipped.short.length} short, ${r.skipped.long.length} long, ${r.skipped.noSong.length} not in catalog`);
  } catch (e) { console.error('  orphan sweep failed:', e.message); }
  finally { orphanState.running = false; }
  return orphanState;
}

// Recent terminal rip outcomes (ring of 12) for /status. 'permanent' = not a capture-health signal.
const recentOutcomes = [];
function recordOutcome(job, phase) {
  if (!job || !job.songId || job.canceled || (phase !== 'ready' && phase !== 'error')) return;
  const reason = String(job.error || '');
  recentOutcomes.push({ ok: phase === 'ready', reason: reason.slice(0, 120), permanent: /unplayable-row|unknown song|no analog/i.test(reason), at: Date.now() });
  if (recentOutcomes.length > 12) recentOutcomes.shift();
}

// ---------------- jobs ----------------
const jobs = new Map();         // jobId -> job
const inflight = new Map();      // resourceKey -> jobId
const queue = [];
// Monotonic order stamp for queued jobs: resumePending re-enqueues in createdAt, then seq, so a playlist
// queued in one request keeps its requested order even when two jobs share a millisecond.
let queueSeq = 0;
// Last time a NOW Apple Music request was accepted: the iMac holds back AHEAD captures for a quiet window after it.
let lastNowAmAcceptAt = 0;
// CAPTURE SLOTS. The local Mac is one slot; each enabled remote host (the Air) is another. A slot runs
// ONE job at a time, so a host is never asked for two captures. Remote slots take only Apple Music
// real-time captures (runDigitalJob); analog/vinyl always stays on the iMac. Per-capture state (the
// child to kill, the job, the busy flag) lives on the slot. Host health (pause/backoff, probe, last ok/
// fail, captures in the last hour) also lives on the slot.
// Cancellation support (POST /rip-cancel): slot.child.p is the in-flight CAPTURE child (rip-one.mjs /
// ffmpeg) — the ONLY process /rip-cancel ever kills (never the aws s3 cp upload or saveManifest, which
// are idempotent and must finish). For a remote slot, cancel also stops the remote capture.
const makeSlot = (id, host) => ({ id, host, busy: false, jobId: null, child: { p: null },
  ready: !host, syncing: false, pause: null, pauseTimer: null, failStreak: 0,
  okAt: [], lastOk: null, lastFail: null, syncedAt: null, hash: null, lastUsableAt: Date.now() });
const slotLocal = makeSlot('local', null);
const captureSlots = [slotLocal, ...(CFG.useAgent ? [] : CFG.captureHosts.filter((h) => h.enabled)).map((h) => makeSlot(h.name, h))];
// Legacy alias: the local slot's child. The heal guard and the analog transcode use it.
const activeChild = slotLocal.child;
const slotById = (id) => captureSlots.find((s) => s.id === id) || slotLocal;
const slotForJob = (jobId) => captureSlots.find((s) => s.jobId === jobId) || null;
const slotOf = (job) => slotById(job && job.slotId);

// ---------------- AM-sync jobs (POST /am-sync → jobId · GET /am-sync/<id> → result set) ----------------
// A DEDICATED lightweight registry, NOT the capture `queue`/`pump`: jobView() strips
// everything except rip fields, so it can't carry the added/changed/removed result set the
// app + cron-agent consume. The sync job mirrors the SHAPE of a rip job (immediate jobId,
// poll-by-id) but owns its own map + on-disk mirror. Phases: queued → scanning → diffing →
// ready | error. Single-flight via amCheckRunning (mirrors backfillRunning).
const syncJobs = new Map();   // syncJobId -> { jobId, phase, message, error, result, createdAt, updatedAt }
let amCheckRunning = false;
const syncJobFile = (id) => join(SYNC_JOBS_DIR, `${id}.json`);
function setSyncPhase(job, phase, extra = {}) {
  Object.assign(job, { phase, ...extra, updatedAt: Date.now() });
  try { writeFileSync(syncJobFile(job.jobId), JSON.stringify(job)); } catch { /* ignore */ }
}
function readSyncJobFile(id) {
  try { return JSON.parse(readFileSync(syncJobFile(id), 'utf8')); } catch { return null; }
}
function newSyncJob() {
  const job = { jobId: randomUUID(), phase: 'queued', createdAt: Date.now(), message: null, error: null, result: null };
  syncJobs.set(job.jobId, job);
  setSyncPhase(job, 'queued');
  return job;
}

// Thin promise wrapper over spawn('node', …) resolving on a clean (code 0) exit — the house
// style for shelling to a node sub-script (mirrors runDigitalJob's detached spawn). Rejects
// with the tail of stderr on a non-zero exit so a diff failure surfaces in the sync job.
function spawnNode(args, opts = {}) {
  return new Promise((res, rej) => {
    const p = spawn('node', args, { cwd: REPO, ...opts });
    let err = '';
    p.stderr?.on('data', (d) => { err += d; if (err.length > 4000) err = err.slice(-4000); });
    p.stdout?.on('data', (d) => process.stderr.write(d)); // surface the indexer's progress
    p.on('error', rej);
    p.on('close', (code) => (code === 0 ? res() : rej(new Error(`node ${args[0]} exited ${code}: ${err.slice(-400)}`))));
  });
}

// Build the ~/Downloads change-set record (schema pocketdj-am-changeset/1). Self-sufficient:
// carries the EXACT library snapshot path + its sha256 so the cron-agent's full rebuild is
// deterministic + decoupled from Music's live state at cron time. Written only when added>0.
/**
 * The snapshot path for this run: an EXISTING snapshot whose content hash matches, or a fresh
 * copy when none does. Returns an absolute path (change-sets pin it absolutely, and consumers
 * hard-fail on a missing one). The `.sha256` sidecar makes the match an O(1) read instead of
 * re-hashing 157 MB per candidate.
 */
function reuseOrCopySnapshot(xml, digest, ms) {
  const dir = amSnapshotDir();
  for (const name of (existsSync(dir) ? readdirSync(dir) : [])) {
    if (!/^pocketdj-am-library-\d+\.xml$/.test(name)) continue;
    const candidate = join(dir, name);
    try {
      if (readFileSync(`${candidate}.sha256`, 'utf8').trim() === digest) {
        console.error(`  am-sync: snapshot unchanged — reusing ${name} (saved ${(statSync(candidate).size / 1e6).toFixed(0)} MB)`);
        return candidate;
      }
    } catch { /* no sidecar: fall through and treat as non-matching */ }
  }
  const snap = join(dir, `pocketdj-am-library-${ms}.xml`);
  copyFileSync(xml, snap);
  writeFileSync(`${snap}.sha256`, `${digest}\n`);
  return snap;
}

function buildChangeset(ms, snapshotPath, delta, added, counts, since) {
  let snapSha = null;
  try { snapSha = createHash('sha256').update(readFileSync(snapshotPath)).digest('hex'); } catch { /* best-effort */ }
  const albumNameById = new Map((delta.albums || []).map((a) => [a.id, a]));
  const addedFull = (delta.songs || []).map((s) => ({
    songId: s.id, albumId: s.albumId, title: s.name, artist: s.artist,
    album: albumNameById.get(s.albumId)?.name || null,
    trackNumber: s.trackNumber ?? null, appleMusicId: s.appleMusicId ?? null,
  }));
  return {
    schema: 'pocketdj-am-changeset/1',
    generatedAt: new Date(ms).toISOString(),
    ts: ms,
    source: { type: 'digital', sourceName: 'Apple Music (Local)' },
    librarySnapshot: snapshotPath,
    librarySnapshotSha256: snapSha,
    since: since || null,
    counts: { ...counts, albumsTouched: (delta.albums || []).length, playlists: (delta.playlists || []).length },
    added: addedFull,
    changed: [],
    removed: [],
  };
}

// The AM-check: read the (fresh) Library.xml, diff via the existing incremental indexer to a
// temp delta, harvest the ADDED set, and (when non-empty) write a change-set + an exact library
// snapshot to downloadsDir. Shared by the 04:00 timer and POST /am-sync. Single-flight.
//
// Cursor atomicity: run the indexer to a TEMP state file, and only rename(tmpState → stateFile)
// AFTER the change-set is durably written — so "change-set written" and "detection cursor
// advanced" are atomic. A crash before the rename re-detects the same set on the next call
// (no lost changeset); a crash after leaves a written changeset whose cursor already advanced.
async function runAmCheck(job) {
  // Single-flight: a check is a whole-library read + diff + cursor advance — two concurrent
  // runs would write duplicate change-sets for the same added set and race the renameSync of
  // the detection cursor. Early-out (the flag is cleared in finally ONLY for the run that owns
  // it — this throw happens BEFORE the try, so the in-flight run keeps the flag).
  if (amCheckRunning) {
    setSyncPhase(job, 'error', { error: 'another Apple Music check is already running' });
    throw new Error('a check is already running');
  }
  amCheckRunning = true;
  try {
    setSyncPhase(job, 'scanning');
    // SUPERSEDED PATH — the nightly catalog sync now runs scripts/am-sync-nightly.sh (launchd),
    // which diffs the LIVE Music library directly via scripts/am-incremental-sync.mjs (no
    // Library.xml needed) and ships in seconds. This change-set/full-XML detection remains only
    // for the manual POST /am-sync trigger; the 04:00 in-process scheduler is disabled (see
    // scheduleDailyAmCheck). It reads Music's shared Library.xml when present, else the static
    // ~/Downloads/Library.xml (which may be stale — the nightly job is the source of truth).
    const haveShared = existsSync(CFG.amLibraryXml);
    const xml = haveShared ? CFG.amLibraryXml : CFG.libraryXml;
    if (!haveShared) console.error(`  am-sync: ${CFG.amLibraryXml} not found — falling back to ${CFG.libraryXml} (stale; nightly job is authoritative)`);
    if (!existsSync(xml)) throw new Error(`no Library.xml to read (looked at ${CFG.amLibraryXml} and ${CFG.libraryXml})`);
    mkdirSync(CFG.amSyncStateDir, { recursive: true });
    ensureArtifactDirs();   // ~/Documents/PocketDJ — see scripts/lib/am-artifacts.mjs
    const stateFile = join(CFG.amSyncStateDir, 'state.json');
    const tmpState = join(CFG.amSyncStateDir, `state.next-${Date.now()}.json`);
    const firstRun = !existsSync(stateFile);
    // The indexer's `Date Added` boundary is INCLUSIVE (it emits tracks with added >= since, and
    // writes back lastDateAdded = maxDateAdded). Reusing the raw cursor as `since` would re-detect
    // the single track sitting exactly at the cursor on EVERY run — writing a spurious change-set
    // (and copying the whole ~160MB library snapshot into Downloads) daily even with no new music.
    // So we pass an EXCLUSIVE since = cursor + 1ms: the boundary track is skipped, genuinely newer
    // tracks still emit, and a no-change day is a true zero. (A track added in the SAME millisecond
    // as the previous max but only present in a later export is the sole edge it can miss — and the
    // cron-agent's FULL rebuild indexes the whole snapshot anyway, so the live catalog still gets it.)
    let cursorIso = null;
    if (!firstRun) { try { cursorIso = JSON.parse(readFileSync(stateFile, 'utf8')).lastDateAdded || null; } catch { /* ignore */ } }
    let sinceIso;
    if (firstRun) {
      // SEED the cursor to "now" so the first run does NOT emit the whole (~93k-track) library
      // as "added" — only genuinely new tracks from the next run forward are detected.
      sinceIso = new Date().toISOString();
    } else if (cursorIso) {
      const t = Date.parse(cursorIso);
      sinceIso = Number.isFinite(t) ? new Date(t + 1).toISOString() : cursorIso;
    } else {
      sinceIso = new Date().toISOString();
    }
    const tmpDelta = join(CFG.tmp, `am-delta-${Date.now()}.json`);

    setSyncPhase(job, 'diffing');
    const args = [join(REPO, 'scripts/index-apple-music.mjs'), '--xml', xml, '--out', tmpDelta,
                  '--state', tmpState, '--since', sinceIso];
    await spawnNode(args);

    const delta = JSON.parse(readFileSync(tmpDelta, 'utf8'));
    rmSync(tmpDelta, { force: true });
    const added = (delta.songs || []).map((s) => ({
      songId: s.id, albumId: s.albumId, title: s.name, artist: s.artist, change: 'added',
    }));
    // Retention runs BEFORE the write guard below, so the pile shrinks on every sync — including
    // the no-change runs, which are most of them.
    pruneArtifacts();

    const counts = { added: added.length, changed: 0, removed: 0 };

    let changeSetPath = null;
    if (added.length > 0) {
      const ms = Date.now();
      ensureArtifactDirs();
      // REUSE an identical snapshot instead of copying 157 MB again. Every sync used to copy
      // the whole export unconditionally, and the export only changes when the user re-runs
      // Music's Export Library — so this machine accumulated 17 snapshots that were all
      // byte-identical to each other AND to the export (2.6 GB for one file's worth of data).
      // Content-hash, not mtime: a re-export of unchanged content should still reuse.
      const digest = createHash('sha256').update(readFileSync(xml)).digest('hex');
      const snap = reuseOrCopySnapshot(xml, digest, ms);
      changeSetPath = join(amArtifactRoot(), `pocketdj-am-changeset-${ms}.json`);
      const cs = buildChangeset(ms, snap, delta, added, counts, sinceIso);
      writeFileSync(changeSetPath, JSON.stringify(cs, null, 2));
      console.error(`  am-sync: ${added.length} added → ${changeSetPath}`);
    } else {
      console.error('  am-sync: no new tracks (cursor advanced, no change-set written)');
    }
    // Advance the detection cursor ATOMICALLY only after the change-set is durable.
    renameSync(tmpState, stateFile);

    job.result = { added, changed: [], removed: [], counts, changeSetPath };
    setSyncPhase(job, 'ready');
    return job.result;
  } catch (e) {
    job.error = String(e?.message || e);
    setSyncPhase(job, 'error');
    throw e;
  } finally {
    amCheckRunning = false;
  }
}

function setPhase(job, phase, extra = {}) {
  Object.assign(job, { phase, ...extra, updatedAt: Date.now() });
  recordOutcome(job, phase);
  // A finished rip leaves no durable request behind: its queue record would otherwise resume on the next restart
  // (a song that is already ripped, or not yet in a manifest that failed to load, would run again).
  if (phase === 'ready' && !job.kind && job.songId) clearOwnQueueRecord(job);
  try { writeFileAtomic(join(CFG.tmp, 'jobs', `${job.jobId}.json`), JSON.stringify(job)); } catch { /* ignore */ }
}
// Drops the queue record of THIS job only (a retry or another job of the same song keeps its own record).
function clearOwnQueueRecord(job) {
  try {
    const rec = JSON.parse(readFileSync(queueFile(job.songId), 'utf8'));
    if (rec && rec.jobId === job.jobId) rmSync(queueFile(job.songId), { force: true });
  } catch { /* no record */ }
}
// The id a client was given: a retry is its own internal job (its own id), but the client keeps the origin's id.
const viewId = (job) => job.originId || job.jobId;
// origin job id -> the retry job now carrying it. GET /jobs/<origin> follows it; persisted via originId in the queue file.
const retryAlias = new Map();
function jobView(job) {
  if (!job) return null;
  const v = { jobId: viewId(job), songId: job.songId, phase: job.phase, message: job.message || null, url: job.url || null, error: job.error || null };
  // Custom (uploaded-audio) stem jobs have no manifest entry — the S3 stem keys ride the job.
  if (job.stems) v.stems = job.stems;
  if (job.stemFormat) v.stemFormat = job.stemFormat;
  const live = job.phase === 'ripping' || job.phase === 'streaming' || job.phase === 'stemming';
  if (live && job.realtime && job.ripStartedAt && job.totalMs) {
    const elapsedMs = Math.min(Date.now() - job.ripStartedAt, job.totalMs);
    v.progress = { elapsedMs, totalMs: job.totalMs, pct: Math.round((elapsedMs / job.totalMs) * 100) };
  } else if (live) {
    v.progress = { indeterminate: true };
  }
  // a live HLS playlist is available once the capture has produced its first segment
  if (job.streamReady && job.songId) v.streamUrl = `/hls/${encodeURIComponent(job.songId)}/index.m3u8`;
  // An error is final only when willRetry is false. During the retry backoff the job keeps its id and reads
  // error + willRetry true + retryAt (epoch ms); a good retry then reads queued/ready with no error fields.
  if (job.phase === 'error') { v.willRetry = !!job.willRetry; if (job.willRetry) v.retryAt = job.retryAt || null; }
  return v;
}
// What a POST answers for a job: during its retry backoff the request reads 'queued' with willRetry and retryAt (GET keeps 'error').
function postView(job) {
  const v = jobView(job);
  if (job && job.phase === 'error' && job.willRetry) return { ...v, phase: 'queued', error: null, willRetry: true, retryAt: job.retryAt || null };
  return v;
}
function fail(job, error) { job.error = error; setPhase(job, 'error'); if (job.resourceKey) inflight.delete(job.resourceKey); }

// ---- shared rip-accept logic (single-flight, idempotent, durable) ----
// Factored out of POST /rip so the batch endpoint (POST /rip-collection) reuses the
// EXACT accept path: manifest-cached skip, single-flight inflight join by resourceKey
// (albumId for analog, songId for digital), else create job + persistQueue + enqueue.
// Returns { job, status, url } — POST /rip translates this back to its existing
// jobView/ready response so its contract stays byte-identical.
//   status: 'unknown' (not in catalog) | 'ready' (already ripped) | 'inflight'
//           (joined an in-progress job, no new enqueue) | 'queued' (newly enqueued)
// AD-HOC rip ids the recognizer mints. STRICT shape (`amrec_<storeID>`) — the only ids
// for which acceptRip will synthesize a row, so an unvalidated/hostile songId (e.g. a
// `../../..` path-traversal attempt) can NEVER reach persistQueue/the worker through the
// ad-hoc branch: it won't match here and won't be in the catalog, so it 404s.
const ADHOC_ID = /^amrec_[A-Za-z0-9]+$/;
// PocketDJ STUDIO artifact ids (samples `smp_`, loops `lp_`, sequencer patterns `ptn_`,
// instrument takes `tk_`) — device-local user creations that ride collection songId
// arrays since collections schema v5. They must NEVER reach the rip/stem queues: this
// server is SHARED infrastructure across app versions, and an OLD build that resolves a
// studio row through its play-through-coordinator would otherwise fire a rip-on-demand
// here, live-search-capture some arbitrary Apple Music result, and upload it to the
// PUBLIC rips bucket under the studio id. Defense-in-depth twin of the client-side
// RipsStore skip (docs/design/performance-studio-spec.md §8) — reject at every enqueue
// door, same strict-shape philosophy as ADHOC_ID above.
const STUDIO_ID = /^(smp_|lp_|ptn_|tk_)/;
const isStudioId = (id) => STUDIO_ID.test(String(id || ''));
function adhocRow(songId, adhoc) {
  return {
    id: songId, name: adhoc.title, artist: adhoc.artist, albumId: null,
    sourceType: 'digital', appleMusicId: adhoc.appleMusicId || null,
    length: Number(adhoc.lengthMs) || 0,
  };
}
// VARIANT rip ids ("<baseId>_clean" | "<baseId>_explicit") — a distinct EDITION of a
// catalog song, keyed separately across the whole songId-keyed pipeline (S3 rips,
// stems, analysis, burns). STRICT shape like ADHOC_ID: only `sng_<12hex>` bases parse,
// and the base must exist in RIP_SOURCES, so a hostile id can't synthesize a row.
const VARIANT_ID = /^(sng_[0-9a-f]{12})_(clean|explicit)$/;
// Variant rip: synthesize a digital row from the base catalog song. appleMusicId MAY be
// null (capture is by artist+title with a REQUIRED edition — see --require-explicitness);
// the variant catalog id is used when the re-indexed source carries it. Registered in
// songById so every downstream lookup (runJob, cancel, status, stems) resolves it — the
// adhoc-row pattern. sourceType 'digital' routes runJob → runDigitalJob and makes the
// single-flight key per-VARIANT-songId; the manifest key is the variant id, so the S3
// object is rips/<baseId>_<variant>.mp3 and autoStemOnRip/analysis chase it under the
// variant id automatically.
function resolveVariantRow(songId) {
  const existing = songById.get(songId);
  if (existing) return existing;
  const m = VARIANT_ID.exec(String(songId || ''));
  if (!m) return null;
  const base = songById.get(m[1]);
  if (!base) return null;
  const amId = m[2] === 'clean' ? (base.appleMusicIdClean || null) : (base.appleMusicIdExplicit || null);
  const row = { ...base, id: songId, sourceType: 'digital', appleMusicId: amId, variant: m[2] };
  songById.set(songId, row);
  return row;
}
const findSongOrVariant = (id) => songById.get(id) || resolveVariantRow(id);

// opts.noAutoStem: bulk/content rips (e.g. the AIC vinyl feeder) want AUDIO ONLY — skip the
// AUTO PIPELINE stems(→lyrics) chase for this job (and, for an analog album rip, for every song
// it cuts). Persisted with the job so retries + restart-resume keep it. Explicit /stemify still works.
function acceptRip(songId, ripFromCloud = false, adhoc = null, opts = {}) {
  // opts.ahead: a playlist rip in advance (lane 'ahead'). A plain request is lane 'now' (someone is waiting).
  let song = songId && findSongOrVariant(songId);
  // AD-HOC rip: a freshly-recognized Apple Music track (PocketDJ recognizer "add to
  // Apple Music + burn") that isn't in any indexed source yet. The digital worker
  // captures by artist+title (it searches Music.app), so a synthesized digital row is
  // all runJob/runDigitalJob need. Register it in-memory keyed by the client's id so
  // every downstream lookup (runJob, cancel) resolves it. The `adhoc` descriptor is
  // ALSO persisted on the job so a restart mid-capture can re-synthesize the row (see
  // resumePending) instead of dropping the rip.
  let adhocDesc = null;
  if (!song && adhoc && adhoc.title && adhoc.artist && ADHOC_ID.test(songId)) {
    // Strip control chars (newlines etc.) from the client-supplied fields at the SOURCE so
    // they can't reach the worker args or the (RIP_AGENT) agent prompt; length-cap too.
    const clean = (s) => String(s).replace(/[\x00-\x1f]/g, ' ').slice(0, 200);
    adhocDesc = { title: clean(adhoc.title), artist: clean(adhoc.artist),
                  appleMusicId: adhoc.appleMusicId || null, lengthMs: Number(adhoc.lengthMs) || 0 };
    song = adhocRow(songId, adhocDesc);
    songById.set(songId, song);
  }
  if (!song) return { job: null, status: 'unknown', url: null };
  // POST /rip-repair is deleting this song's old capture right now; a rip started inside that
  // window would race the S3 deletes. The repair re-enqueues it itself a moment later.
  if (repairing.has(songId)) return { job: null, status: 'repairing', url: null };
  if (manifest[songId]) return { job: null, status: 'ready', url: publicUrl(manifest[songId].key) };
  // Probe the library ONCE, here. wantCloud is the RESOLVED preference (post-probe), not
  // the raw request flag — it is what we persist + route on so persist/resume can never
  // disagree (a track later deleted from the library doesn't flip the resourceKey; it just
  // resumes as a cloud job that Tier-2-falls-back at capture). Per-SONG single-flight for a
  // cloud rip (rips/<songId>.mp3), per-ALBUM for the analog vinyl path (rips/<albumId>.mp3).
  const wantCloud = !!ripFromCloud && song.sourceType === 'analog' && hasExactAMMatch(song);
  const perSong = wantCloud || song.sourceType !== 'analog';
  const resourceKey = perSong ? songId : song.albumId;
  const existingId = inflight.get(resourceKey);
  if (existingId && jobs.has(existingId)) {
    const job = jobs.get(existingId);
    // A normal (auto-pipeline) request joining an audio-only bulk job upgrades it: the user's
    // rip must still chase stems. Never the reverse (a bulk request can't strip a user's chase).
    // Only an explicit USER rip (/rip, or /rip-collection without the flag) upgrades — NOT acceptStem's
    // internal rip-first call: a one-song /stemify mid-album is already served by kickWantedStem at
    // album completion, and upgrading would auto-stem (and bill) every song on the album.
    if (job.noAutoStem && opts.userRip && !opts.noAutoStem) { job.noAutoStem = false; persistQueue(job); }
    // A playlist that asks for a song a listener already queued makes that job a playlist job too.
    if (opts.ahead && !job.aheadWanted) { job.aheadWanted = true; persistQueue(job); }
    // A repeated ahead request re-plans the queued (not running) ahead jobs to the new order: the playlist's
    // base time keeps its place among other playlists, and seq orders the songs inside it.
    if (opts.ahead && job.lane === 'ahead' && !slotForJob(job.jobId)) { job.createdAt = opts.planBase ?? job.createdAt; job.seq = ++queueSeq; persistQueue(job); }
    // A re-request of a job in its retry backoff starts the next try now (the client is answered 'queued', not 'error').
    // A re-request does NOT clear library misses or the miss clock: the wait stays bounded.
    if (job.willRetry && !job.canceled && !opts.ahead) fireRetryNow(job); // a playlist re-post never spends a try early
    if (opts.ahead && opts.planGroup && job.lane === 'ahead' && !(job.planGroups || []).includes(opts.planGroup)) { job.planGroups = [...(job.planGroups || []), opts.planGroup]; persistQueue(job); }
    // Someone now waits for a song the playlist queued in advance: promote it to the now lane.
    if (!opts.ahead && job.lane === 'ahead') {
      job.lane = 'now';
      persistQueue(job);
      if (isAmCapture(job)) lastNowAmAcceptAt = Date.now();
      pump();
    }
    return { job, status: 'inflight', url: job.url || null };
  }
  const lane = opts.ahead ? 'ahead' : 'now';
  const job = { jobId: randomUUID(), songId, resourceKey, preferCloud: wantCloud, phase: 'queued', createdAt: opts.planBase ?? Date.now(), attempt: 1, adhoc: adhocDesc, noAutoStem: !!opts.noAutoStem,
    lane, aheadWanted: !!opts.ahead, seq: ++queueSeq, planGroups: opts.ahead && opts.planGroup ? [opts.planGroup] : [] };
  if (lane === 'now' && isAmCapture(job)) lastNowAmAcceptAt = Date.now();
  jobs.set(job.jobId, job);
  inflight.set(resourceKey, job.jobId);
  persistQueue(job); // durable: survives a restart (retry budget included)
  setPhase(job, 'queued');
  enqueue(job);
  return { job, status: 'queued', url: null };
}

// Plan groups: a playlist is a group only when the client names it (playlistId). A re-post under the same id drops the
// ahead songs it no longer lists (queued or in a retry backoff); a song that several playlists list stays until every one
// of them has dropped it. No id (the apps today): nothing is ever dropped.
function dropUnlisted(group, ids) {
  if (!group) return;
  const hits = [...jobs.values()].filter((j) => j.lane === 'ahead' && !j.canceled && (j.phase === 'queued' || (j.phase === 'error' && j.willRetry))
    && (j.planGroups || []).includes(group) && !ids.includes(j.songId) && !slotForJob(j.jobId));
  for (const j of hits) {
    j.planGroups = j.planGroups.filter((g) => g !== group);
    if (j.planGroups.length) { persistQueue(j); continue; }
    cancelOne(j.songId, new Set(), { ahead: true });
  }
}

// The base time for an ahead request: the oldest queued ahead job it re-plans, else now. Running jobs are not re-planned.
function planBaseFor(ids) {
  let base = Infinity;
  for (const id of ids) {
    const jid = inflight.get(id);
    const j = jid && jobs.get(jid);
    if (j && j.lane === 'ahead' && !slotForJob(j.jobId)) base = Math.min(base, j.createdAt || Date.now());
  }
  return base === Infinity ? Date.now() : base;
}

// ---- cancel one song's rip (POST /rip-cancel) ----
// Idempotent. Returns 'alreadyDone' (already in the manifest), 'canceled' (a queued or
// running job for this song's resource was removed/killed), or 'notFound' (nothing to do).
// Mirrors acceptRip's single-flight key resolution: a job is keyed by songId (digital, or
// an analog cloud rip) OR by albumId (the analog vinyl path covers the whole album), so we
// probe inflight by BOTH candidate keys. canceledAlbums collects albumIds we canceled this
// request so /rip-cancel can fill 'canceled' for batch siblings of an analog album.
function cancelOne(songId, canceledAlbums, opts = {}) {
  const song = songId && songById.get(songId);
  if (!song) return 'notFound';
  if (manifest[songId]) return 'alreadyDone'; // already ripped (mirrors acceptRip 171)
  // digital/cloud uses songId; analog vinyl uses albumId — try both. EXCEPT variants:
  // a variant row spreads its base (an ANALOG song's variant keeps the base's albumId),
  // but acceptRip always keys variant jobs per-song (sourceType 'digital' → resourceKey
  // = songId) — so an albumId hit here would by construction be a DIFFERENT job (the
  // whole-album vinyl rip). Falling through would kill that unrelated capture when a
  // collection Stop carries a variant id whose own job already failed/canceled.
  const keys = song.albumId && !song.variant ? [songId, song.albumId] : [songId];
  let jobId = null;
  for (const k of keys) { const id = inflight.get(k); if (id && jobs.has(id)) { jobId = id; break; } }
  if (!jobId) return 'notFound';
  const job = jobs.get(jobId);

  // A playlist's ahead job (aheadWanted) is DEMOTED back to the ahead lane instead of deleted when a
  // now request is removed. A running one is never killed: it finishes, demoted. opts.ahead (the
  // playlist's own cancel) really cancels, and clears aheadWanted first.
  if (job.aheadWanted && !opts.ahead) {
    job.lane = 'ahead';
    persistQueue(job);
    return 'demoted';
  }
  if (opts.ahead) {
    // The playlist's own cancel: it no longer wants this song. Only an AHEAD-lane job is cancelled; a now job
    // a listener is waiting for is kept (it stays, and only loses the playlist's claim).
    job.aheadWanted = false;
    persistQueue(job);
    if (job.lane !== 'ahead') return 'kept';
  }

  // remember the album so batch siblings of an analog album also report canceled.
  if (job.resourceKey === song.albumId && song.albumId) canceledAlbums.add(song.albumId);

  // (A) the CURRENTLY-RUNNING job for this resource (on whichever slot holds it).
  const runningSlot = slotForJob(jobId);
  if (runningSlot) {
    job.canceled = true;
    if (job.phase === 'uploading') {
      // Refuse the hard kill mid-upload: the aws s3 cp + saveManifest are idempotent and
      // must finish; the terminal canceled-guard then cleans up (fail → inflight.delete).
    } else {
      // Group-kill (detached) to reap the worker's grandchildren (rip skill, tail, HLS
      // ffmpeg). Same kill the watchdog uses; a remote slot also gets its remote stop.
      killSlot(runningSlot);
    }
    // working stays true until runJob returns; pump() then drains the queue and the
    // terminal canceled-guard calls fail() → inflight.delete + clearQueue.
    return 'canceled';
  }

  // (B) a QUEUED job (not yet running) OR a job WAITING in a transient-retry backoff window
  // (inflight points at it, phase 'queued', but not yet in the run queue). Both cases: mark
  // canceled, drop any queue entry, release inflight + durable file. The backoff timer's
  // re-enqueue guards on job.canceled / the inflight pointer, so it becomes a no-op.
  const qi = queue.findIndex((q) => q.jobId === jobId);
  if (qi >= 0 || job.phase === 'queued' || job.willRetry) {
    job.canceled = true;
    const rt = retryTimers.get(jobId); if (rt) { clearTimeout(rt); retryTimers.delete(jobId); }
    job.willRetry = false; job.retryAt = undefined;
    if (qi >= 0) queue.splice(qi, 1);
    if (job.resourceKey) inflight.delete(job.resourceKey);
    clearQueue(job.songId);
    setPhase(job, 'error', { error: 'canceled' });
    return 'canceled';
  }
  // inflight points at a job that is neither active nor queued/pending (e.g. a finished/
  // errored job whose inflight entry lingers) → nothing to cancel.
  return 'notFound';
}

// ---- durable queue: a pending rip request survives a restart ----
// One file per songId; written on accept, deleted when the job finishes (ready/error).
// On startup any leftover files are re-enqueued (idempotent — skipped if already ripped).
const queueFile = (songId) => join(QUEUE_DIR, `${songId}.json`);
// Write-then-rename: a crash mid-write leaves the previous complete file, never a truncated one.
function writeFileAtomic(p, text) {
  const tmp = `${p}.${process.pid}.tmp`;
  writeFileSync(tmp, text);
  renameSync(tmp, p);
}
function persistQueue(job) {
  try { writeFileAtomic(queueFile(job.songId), JSON.stringify({ songId: job.songId, jobId: job.jobId, originId: job.originId || null, planGroups: job.planGroups || [], resourceKey: job.resourceKey, preferCloud: !!job.preferCloud, createdAt: job.createdAt, attempt: job.attempt || 1, adhoc: job.adhoc || null, noAutoStem: !!job.noAutoStem, hostRequeues: job.hostRequeues || 0, crossTried: !!job.crossTried,
    lane: job.lane === 'ahead' ? 'ahead' : 'now', aheadWanted: !!job.aheadWanted, seq: job.seq || 0,
    missingOn: job.missingOn || [], willRetry: !!job.willRetry, retryAt: job.willRetry ? (job.retryAt || null) : null, error: job.willRetry ? (job.error || null) : null })); } catch { /* ignore */ }
}
function clearQueue(songId) { try { rmSync(queueFile(songId)); } catch { /* not present */ } }

function enqueue(job) { queue.push(job); pump(); }

// ---- capture REPAIR state (POST /rip-repair) ----
// A repaired song's derived artifacts must be RE-COMPUTED from the fresh capture, and three dedup
// layers would otherwise hand back the partial's results: the stem worker's and the lyrics
// worker's skip-if-on-S3, the timbre worker's S3 skip, and the timbre reconcile, which re-stamps
// any song present in the durable local result corpus (~/.pocketdj/timbre-batch/results) — a
// corpus a repair cannot and should not rewrite. So a repair records, durably:
//   { at, rip, stems, lyrics, timbre }  — `at` filters pre-repair timbre rows forever; each lane
//   flag forces dedup:false on that lane's next offload and clears when its fresh result folds.
const repairing = new Set();                       // ids mid-repair (deletes in progress)
const REPAIRED_FILE = join(CFG.tmp, 'repaired.json');
let repaired = {};
try { repaired = JSON.parse(readFileSync(REPAIRED_FILE, 'utf8')) || {}; } catch { repaired = {}; }
function saveRepaired() {
  try { writeFileSync(REPAIRED_FILE, JSON.stringify(repaired)); } catch (e) { console.error('  repaired.json save failed:', e.message); }
}
const repairFlag = (id, lane) => !!(repaired[id] && repaired[id][lane]);
function clearRepairFlag(id, lane) {
  if (!repairFlag(id, lane)) return;
  repaired[id][lane] = false;
  saveRepaired();
}

// Group-kill the in-flight capture child — the SAME kill /rip-cancel uses (reaps the
// worker's grandchildren: rip skill, tail, HLS ffmpeg). Best-effort.
function killSlot(slot) {
  const p = slot.child.p;
  if (p) {
    try { process.kill(-p.pid, 'SIGKILL'); }
    catch { try { p.kill('SIGKILL'); } catch { /* already gone */ } }
  }
  // A remote capture keeps running on the Air after its ssh child dies. The stop for it is NOT fired here:
  // runOnSlot's settle awaits it (confirmHostStop) BEFORE the slot is freed, so an unscoped stop can never
  // land on the next job's capture.
}
function killActiveChild() { killSlot(slotLocal); }

// Schedule a TRANSIENT-failure retry of the same job WITHOUT holding the worker: the job
// is re-enqueued by a timer after the backoff so the next queued song runs meanwhile. The
// durable queue record carries the bumped attempt so a restart preserves the retry budget.
// A canceled job is never rescheduled (the caller already excludes it).
// The job file (GET /jobs/<id> reads it). Not setPhase: a backoff is not a new outcome to record.
function writeJobFile(job) {
  try { writeFileAtomic(join(CFG.tmp, 'jobs', `${job.jobId}.json`), JSON.stringify(job)); } catch { /* ignore */ }
}
// The backoff timer: when it fires, the job re-queues under the SAME id (willRetry false, no error fields).
function armRetry(retry, delay) {
  const t = setTimeout(() => {
    retryTimers.delete(retry.jobId);
    const stale = retry.canceled || !inflight.has(retry.resourceKey) || inflight.get(retry.resourceKey) !== retry.jobId;
    if (stale) { // canceled or superseded during the backoff: no longer a retry
      if (retry.canceled || !inflight.has(retry.resourceKey)) { retry.willRetry = false; retry.retryAt = undefined; writeJobFile(retry); }
      return;
    }
    retry.willRetry = false; retry.retryAt = undefined; retry.error = null;
    setPhase(retry, 'queued', { message: `retry ${retry.attempt}/${SELFHEAL.maxAttempts}` });
    enqueue(retry);
  }, delay);
  t.unref?.();
  retryTimers.set(retry.jobId, t);
}
// A re-request (or a cancel) must not leave a job waiting out its backoff: the next try starts now.
function fireRetryNow(job) {
  const t = retryTimers.get(job.jobId);
  if (t) { clearTimeout(t); retryTimers.delete(job.jobId); }
  job.willRetry = false; job.retryAt = undefined; job.error = null;
  setPhase(job, 'queued', { message: `retry ${job.attempt || 1}/${SELFHEAL.maxAttempts} (requested now)` });
  persistQueue(job);
  enqueue(job);
}
function scheduleRetry(job, prevMsg) {
  const next = (job.attempt || 1) + 1;
  const delay = SELFHEAL.backoffMs[Math.min(job.attempt - 1, SELFHEAL.backoffMs.length - 1)];
  console.error(`  retry-scheduled ${job.songId} attempt ${next}/${SELFHEAL.maxAttempts} in ${Math.round(delay / 1000)}s (was: ${prevMsg})`);
  const retry = {
    jobId: randomUUID(), originId: job.originId || job.jobId, songId: job.songId, resourceKey: job.resourceKey,
    preferCloud: !!job.preferCloud, phase: 'queued', createdAt: job.createdAt || Date.now(), attempt: next,
    adhoc: job.adhoc || null,  // carry the ad-hoc descriptor so a restart mid-retry can resume it
    noAutoStem: !!job.noAutoStem,  // audio-only bulk rip stays audio-only across retries
    hostRequeues: job.hostRequeues || 0, crossTried: !!job.crossTried, // host-failover budget survives retries
    lane: job.lane || 'now', aheadWanted: !!job.aheadWanted, seq: job.seq || 0, // the lane and order survive retries
    missingOn: [...(job.missingOn || [])], // library misses survive retries
    willRetry: true, retryAt: Date.now() + delay, error: prevMsg || null, planGroups: [...(job.planGroups || [])],
  };
  // A new internal job; the client keeps the origin id (viewId), which GET /jobs follows to this retry through retryAlias.
  // The try count is `attempt`, persisted in the queue file, so repeated syncs and restarts cannot reset it.
  jobs.set(retry.jobId, retry);
  retryAlias.set(retry.originId, retry.jobId);
  // keep single-flight: this resource stays inflight (pointing at the retry job) across the gap.
  inflight.set(retry.resourceKey, retry.jobId);
  persistQueue(retry); // durable: survives a restart with the bumped attempt and the retryAt
  Object.assign(retry, { phase: 'error', message: `retry ${next}/${SELFHEAL.maxAttempts} in ${Math.round(delay / 1000)}s`, updatedAt: Date.now() });
  writeJobFile(retry);
  armRetry(retry, delay);
}

// ---- dispatch: which slot may take which job ----
// Remote slots take ONLY Apple Music real-time captures (the Music/Audio Hijack rig). Vinyl/analog
// work (and the vinyl fallback of a cloud rip) is iMac-only.
function isAmCapture(job) {
  const song = songById.get(job.songId);
  return !!song && (song.sourceType !== 'analog' || (!!job.preferCloud && !job.analogFallback));
}
const slotUsable = (slot) => !slot.pause && !slot.syncing && slot.ready && !slot.draining;
// Healthy: it could take work once free (a busy host is healthy; a paused, unready, syncing or draining one is not).
const hostHealthy = (slot) => !slot.pause && slot.ready; // draining still finishes its job and syncs: healthy
// How long a job waits for a host it has NOT failed on before it may return to a host it did fail on.
const FAILOVER_WAIT_MS = Number(process.env.RIP_TEST_FAILOVER_WAIT_MS) || 120_000;
const deferTimers = new Map(); // jobId -> wake-up timer for a deferred failover
// Vinyl/analog work is iMac-only and is NOT gated by any Music slot's pause: only Apple Music captures
// are dispatched to slots. (An analog job on the local slot is a plain iMac job.)
// The iMac is the playback Mac: it takes an AHEAD Apple Music capture only after a quiet window with no
// NOW Apple Music request, unless no remote host is configured (then it is the only capture slot).
const AHEAD_LOCAL_QUIET_MS = numEnv('RIP_TEST_AHEAD_LOCAL_QUIET_MS', 2 * 60_000); // 2 min since the last now request
const HOST_LOST_MS = numEnv('RIP_TEST_HOST_LOST_MS', 2 * 60_000); // a host unusable this long: a library miss stands on every host
const FIRST_SYNC_GRACE_MS = numEnv('RIP_TEST_FIRST_SYNC_GRACE_MS', 3 * 60_000); // after boot, the iMac waits this long for each host's first sync
const BOOT_AT = Date.now();
const retryTimers = new Map(); // jobId -> the backoff timer of a job waiting to retry (cancel and a re-request clear it)
let aheadQuietTimer = null;
function localMayTakeAhead() {
  // Restart guard: a configured host that has not finished its first sync is not usable yet, and the iMac must not
  // take an ahead capture ahead of it. Bounded: after FIRST_SYNC_GRACE_MS the rules below apply as usual.
  if (Date.now() - BOOT_AT < FIRST_SYNC_GRACE_MS && captureSlots.some((s) => s.host && !s.syncedAt)) {
    if (!aheadQuietTimer) {
      aheadQuietTimer = setTimeout(() => { aheadQuietTimer = null; pump(); }, Math.max(0, BOOT_AT + FIRST_SYNC_GRACE_MS - Date.now()) + 50);
      aheadQuietTimer.unref?.();
    }
    return false;
  }
  const nowPending = queue.some((j) => j.lane !== 'ahead') || captureSlots.some((s) => s.busy && jobs.get(s.jobId)?.lane !== 'ahead');
  const remoteUsable = captureSlots.some((s) => s.host && slotUsable(s));
  const now = Date.now();
  if (aheadQuietOver({ now, lastNowAt: lastNowAmAcceptAt, quietMs: AHEAD_LOCAL_QUIET_MS, nowPending, remoteUsable })) return true;
  // Wake the queue when a time-only window ends (a pending now job wakes it by its own event).
  if (!nowPending && !aheadQuietTimer) {
    aheadQuietTimer = setTimeout(() => { aheadQuietTimer = null; pump(); }, Math.max(0, lastNowAmAcceptAt + AHEAD_LOCAL_QUIET_MS - now) + 50);
    aheadQuietTimer.unref?.();
  }
  return false;
}
function slotAccepts(slot, job) {
  if (slot.busy) return false;
  // Never offered back to a host that does not have the song while another host has not missed yet.
  if (job.missingOn && job.missingOn.includes(slot.id)) return false;
  if (!isAmCapture(job)) return slot === slotLocal;
  if (!slotUsable(slot)) return false;
  if (job.lane === 'ahead' && slot === slotLocal && !localMayTakeAhead()) return false;
  const failed = job.hostFailedOn || [];
  if (!failed.includes(slot.id)) return true;
  // A host this job failed on: wait only for a host it has NOT failed on (usable now or soon), up to the bound.
  const fresh = captureSlots.some((o) => o !== slot && !o.draining && slotUsable(o) && !failed.includes(o.id) && !(job.missingOn || []).includes(o.id));
  if (!fresh) return true;
  job.deferSince = job.deferSince || Date.now();
  if (Date.now() - job.deferSince >= FAILOVER_WAIT_MS) return true;
  // Wake the queue when the bound expires, even if no other event happens meanwhile. The timer lives in a
  // map, NOT on the job: a Timeout is circular and would make the job's durable record unserialisable.
  if (!deferTimers.has(job.jobId)) {
    const t = setTimeout(() => { deferTimers.delete(job.jobId); pump(); }, FAILOVER_WAIT_MS + 50);
    t.unref?.();
    deferTimers.set(job.jobId, t);
  }
  return false;
}
// Start every job that has a free slot. Local is preferred (it is first in captureSlots).
// A job that missed on every host it can use: it fails once, with what is missing, named.
function failMissing(job, why) {
  job.terminalMissing = true;
  fail(job, why);
  clearQueue(job.songId);
  if (wantStem(job.songId)) failDependentStem(job.songId, 'source unrippable');
  if (ADHOC_ID.test(job.songId)) songById.delete(job.songId);
}
const missingTimers = new Map(); // jobId -> wake-up timer for the library-miss wait bound
// The bound counts only time with NO open host usable (a busy, healthy host is waited for, not missed).
// job.missClock is in memory: a restart starts it at zero, and a dispatch resets it.
function openUsableFor(job) {
  return captureSlots.some((o) => !job.missingOn.includes(o.id) && slotUsable(o));
}
// A host is open for a missing job while it is usable now, or was usable within HOST_LOST_MS (a busy host is open).
function hostOpenFor(slot, now = Date.now()) {
  if (hostHealthy(slot)) { slot.lastUsableAt = now; return true; } // stamped when seen healthy, not only at pump
  return now - (slot.lastUsableAt || 0) < HOST_LOST_MS;
}
// No host is left to try (every open host is lost): the miss stands on every host, now. Vinyl, the retry ladder,
// or terminal, exactly as if every host had missed. The job is out of the queue when this runs.
function missEverywhere(job) {
  const song = songById.get(job.songId);
  const reason = job.reason || 'no-match';
  const where = (job.missingOn || []).map(hostLabel).join(' or ') || 'any host';
  const action = missAction({ reason, openCount: 0, analogCloud: !!job.preferCloud && song?.sourceType === 'analog' });
  job.missingOn = []; job.missClock = undefined; job.missingWait = false;
  if (action === 'vinyl') {
    job.analogFallback = true;
    persistQueue(job);
    console.error(`  library miss ${job.songId}: no host usable for ${Math.round(HOST_LOST_MS / 1000)}s; vinyl fallback`);
    queue.push(job);
    return;
  }
  const name = song?.name || job.songId;
  if (action === 'retry' && (job.attempt || 1) < SELFHEAL.maxAttempts) {
    console.error(`  library miss ${job.songId}: no host usable for ${Math.round(HOST_LOST_MS / 1000)}s; retry ladder`);
    setPhase(job, 'error', { error: `${name} not found in any host's library (no-match)` }); // the old job is not 'queued' any more
    scheduleRetry(job, `${name} not found in any host's library (no-match)`);
    return;
  }
  failMissing(job, action === 'retry' ? `${name} not found in any host's library (no-match)` : `${name} is not in the library on ${where} (${reason})`);
}
function expireMissingWaits(now = Date.now()) {
  // Every host the job has not missed on is lost: the miss stands everywhere, now (not after a 45 min wait).
  for (let i = queue.length - 1; i >= 0; i--) {
    const j = queue[i];
    if (!j.missingOn || !j.missingOn.length) continue;
    if (captureSlots.some((o) => !j.missingOn.includes(o.id) && hostOpenFor(o, now))) continue;
    queue.splice(i, 1);
    missEverywhere(j);
  }
  for (let i = queue.length - 1; i >= 0; i--) {
    const j = queue[i];
    if (!j.missingOn || !j.missingOn.length) continue;
    const waited = advanceMissClock((j.missClock ||= {}), now, openUsableFor(j));
    if (waited < MISSING_WAIT_MS) continue;
    queue.splice(i, 1);
    failMissing(j, `${songLabel(j)} is not in the library on ${j.missingOn.map(hostLabel).join(' or ')}, and no other host was free for ${Math.round(MISSING_WAIT_MS / 60_000)} min`);
  }
}
function armMissingWake(job) {
  if (!job.missingOn || !job.missingOn.length || missingTimers.has(job.jobId)) return;
  const remaining = Math.max(0, MISSING_WAIT_MS - ((job.missClock && job.missClock.waitedMs) || 0));
  // re-check every 30 s (or sooner when the miss bound or the lost window would end first)
  const t = setTimeout(() => { missingTimers.delete(job.jobId); pump(); }, Math.min(30_000, HOST_LOST_MS, remaining) + 50);
  t.unref?.();
  missingTimers.set(job.jobId, t);
}
// The first acceptable job in queue order: NOW before AHEAD, then the oldest (createdAt), then the lowest seq.
function pickJobFor(slot) {
  return pickQueueIndex(queue, (j) => slotAccepts(slot, j));
}
function pump() {
  if (!manifestLoaded) return; // nothing dispatches while the manifest is unavailable (saves are blocked then too)
  for (const s of captureSlots) if (hostHealthy(s)) s.lastUsableAt = Date.now(); // the lost-host clock (hostOpenFor)
  expireMissingWaits();
  for (const job of queue) if (job.missingOn && job.missingOn.length) armMissingWake(job);
  for (const slot of captureSlots) {
    if (slot.busy) continue;
    const i = pickJobFor(slot);
    if (i < 0) continue;
    const [job] = queue.splice(i, 1);
    delete job.missClock; // a dispatch restarts the miss clock
    if (slot.host) console.error(`  dispatch ${job.songId} → host ${slot.id}`);
    runOnSlot(slot, job);
  }
}

// ---- host health: stop first, pause with backoff, probe before re-enabling, cleared by a success ----
const HOST_BACKOFF_MS = process.env.RIP_TEST_HOST_BACKOFF_MS
  ? process.env.RIP_TEST_HOST_BACKOFF_MS.split(',').map((x) => parseInt(x, 10))
  : [2 * 60_000, 10 * 60_000, 30 * 60_000];
// A job may bounce between hosts this many times on host-level failures; then its next failure spends an attempt.
const HOST_REQUEUE_BUDGET = 2;
// Consecutive remote `system` failures that count as the host being sick.
const REMOTE_SYSTEM_STREAK_MAX = 3;

// Stop whatever this host is doing for this job (the worker, the rip skill, Audio Hijack, Music).
// ok=false means the host did not confirm the stop: the slot stays out of service until a stop succeeds.
async function stopHost(slot, jobId = null) {
  if (!slot.host) return true;
  const r = await remoteStop(slot.host, jobId).catch((e) => ({ ok: false, stderr: e.message }));
  if (!r.ok) console.error(`  remote-stop ${slot.id} NOT confirmed (${r.stderr || 'no detail'})`);
  return r.ok;
}
function noteSlotFailure(slot, reason, detail = '') {
  slot.failStreak = (slot.failStreak || 0) + 1;
  const why = String(reason).slice(0, 160);
  slot.lastFail = { at: Date.now(), reason: why };
  const delay = HOST_BACKOFF_MS[Math.min(slot.failStreak - 1, HOST_BACKOFF_MS.length - 1)];
  slot.pause = { until: Date.now() + delay, reason: why, level: slot.failStreak };
  console.error(`  host ${slot.id} PAUSED ${Math.round(delay / 1000)}s (${why}${detail ? ': ' + String(detail).slice(0, 120) : ''}); stop + probe before re-enable`);
  clearTimeout(slot.pauseTimer);
  slot.pauseTimer = setTimeout(() => reenableSlot(slot), delay);
  slot.pauseTimer.unref?.();
}
// Called ONLY on a successful capture: it is the one event that clears the failure streaks.
function noteSlotOk(slot) {
  slot.failStreak = 0;
  slot.systemStreak = 0;
  const now = Date.now();
  slot.lastOk = { at: now };
  slot.okAt.push(now);
  while (slot.okAt.length && slot.okAt[0] < now - 3600_000) slot.okAt.shift();
}
const probeSlot = (slot) => {
  if (slot.host) return probeHost(slot.host);
  if (process.env.RIP_TEST_LOCAL_PROBE_CMD) {   // test seam: exit 0 = healthy
    return new Promise((res) => {
      const p = spawn('sh', ['-c', process.env.RIP_TEST_LOCAL_PROBE_CMD]);
      p.on('close', (code) => res(code === 0 ? { ok: true, reason: null } : { ok: false, reason: 'local probe failed (test seam)' }));
      p.on('error', () => res({ ok: false, reason: 'local probe spawn failed' }));
    });
  }
  return probeMusicHere();
};
async function reenableSlot(slot) {
  if (!slot.pause || slot.busy) return;
  // A remote host must confirm its stop before it is probed or re-enabled: a capture left running
  // there would otherwise collide with the next one.
  if (!(await stopHost(slot))) { noteSlotFailure(slot, 'host stop not confirmed'); return; }
  const r = await probeSlot(slot).catch((e) => ({ ok: false, reason: e.message }));
  if (!slot.pause) return; // raced with another path that already cleared it
  if (r.ok) {
    slot.pause = null; slot.pauseTimer = null;
    console.error(`  host ${slot.id} probe passed${r.dialogCheck === 'unavailable' ? ' (dialog check unavailable)' : ''} — re-enabled`);
    pump();
  } else {
    noteSlotFailure(slot, `probe: ${r.reason}`);
  }
}

// Put a job back at the FRONT of the queue. It keeps its single-flight inflight entry, its attempt
// number, and its durable record (which now carries the requeue counters). No failure is recorded.
function requeueJob(slot, job, why) {
  job.hostFailedOn = [...new Set([...(job.hostFailedOn || []), slot.id])];
  job.slotId = null;
  job.deferSince = null; // a later failure starts its own bounded wait (the old one must not carry over)
  job.hostLevel = false; job.abandoned = false; job.reason = null; job.error = null; job.hostErr = null;
  console.error(`  failover ${job.songId} off ${slot.id} (${why}) — attempt ${job.attempt || 1} unchanged`);
  inflight.set(job.resourceKey, job.jobId);
  persistQueue(job);
  setPhase(job, 'queued', { message: `${slot.id}: ${why}; retrying on another host` });
  queue.unshift(job);
}

// One job on one slot: run it under the watchdog, then settle it (host failover, requeue, or the normal
// terminal/retry logic). The slot is released last, so the next job never starts mid-settle.
async function runOnSlot(slot, job) {
  slot.busy = true;
  slot.jobId = job.jobId;
  job.slotId = slot.id;
  let timedOut = false;
  try {
    const song = songById.get(job.songId);
    const deadline = jobDeadlineMs(job, song);
    let timer;
    const watchdog = new Promise((_, rej) => {
      timer = setTimeout(() => {
        timedOut = true;
        // A remote capture that blew its deadline is a host problem: abandon it (runDigitalJob will not
        // settle it) and stop it on the host before anything else happens.
        if (slot.host) job.abandoned = true;
        console.error(`  timeout-killed ${job.songId} after ${Math.round(deadline / 1000)}s (job ${job.jobId}, ${slot.id})`);
        killSlot(slot); // reuse the /rip-cancel group-kill so runJob's worker promise resolves
        rej(new Error(TIMEOUT_MARK));
      }, deadline);
      timer.unref?.();
    });
    try { await Promise.race([runJob(job), watchdog]); }
    finally { clearTimeout(timer); }
    // runJob set the terminal phase itself (ready/error). A watchdog win rejects → caught below.
    if (timedOut && !job.abandoned && job.phase !== 'error') fail(job, TIMEOUT_MARK);
  } catch (e) {
    // any throw (incl. the watchdog) → ensure the job is failed once and inflight is consistent.
    if (job.phase !== 'error' && !job.abandoned) fail(job, e.message || String(e));
  } finally {
    try { await settleJob(slot, job, timedOut); }
    catch (e) { console.error(`  settle ${job.songId} failed: ${e.message}`); }
    // ALWAYS release the slot so the queue advances, even on an unexpected throw above.
    slot.busy = false;
    slot.jobId = null;
    slot.child.p = null;
    if (slot.draining && slot.host) syncSlot(slot); // a pending resync runs before any new job here
    pump();
    pumpStems(); // a deferred stem may now run (the real-time capture just finished)
  }
}

// Awaited by settleJob before the slot is freed. An unconfirmed stop means a capture may still be running on
// that host: the caller pauses the slot with the reason (reenableSlot retries the stop before any re-enable).
async function confirmHostStop(slot, job) {
  if (!slot.host) return true;
  return stopHost(slot, job.jobId);
}

async function settleJob(slot, job, timedOut) {
  const hostFail = !job.canceled && (job.hostLevel || job.abandoned);
  // Any remote job that was killed (cancel, watchdog, host failure) is stopped on the host before the slot is
  // freed. A successful job has nothing left to stop.
  const stopped = (slot.host && (job.canceled || timedOut || job.abandoned || hostFail))
    ? await confirmHostStop(slot, job) : true;
  // ONE pause per settle, with the real cause. An unconfirmed stop is part of that reason, never a replacement.
  const cause = hostFail ? (job.abandoned ? 'host watchdog timeout' : (job.reason || 'host failure'))
    : (job.canceled ? 'canceled' : 'watchdog timeout');
  if (!stopped) noteSlotFailure(slot, `${cause}; host stop not confirmed`, job.hostErr || '');
  if (hostFail) {
    const why = job.abandoned ? 'host watchdog timeout' : (job.reason || 'host failure');
    const detail = job.hostErr || '';
    if (stopped) noteSlotFailure(slot, why, detail);
    if ((job.hostRequeues || 0) < HOST_REQUEUE_BUDGET) {
      job.hostRequeues = (job.hostRequeues || 0) + 1;
      requeueJob(slot, job, why);
      return;
    }
    // Budget spent: this song keeps bouncing between hosts. Its next failure is a SONG failure, and it
    // spends an attempt through the ordinary retry ladder below.
    console.error(`  host-requeue budget spent for ${job.songId} (${why}) — counting it as a song failure`);
    job.hostLevel = false; job.abandoned = false;
    fail(job, detail || why);
    job.reason = job.reason || why;
  } else if (job.missingWait && !job.canceled) {
    // Library miss on this host: back to the queue to wait for a host it has not missed on. No attempt is spent.
    job.missingWait = false;
    job.slotId = null;
    // the miss clock (job.missClock) is advanced by expireMissingWaits, not stamped here
    inflight.set(job.resourceKey, job.jobId);
    persistQueue(job);
    queue.push(job);
    return;
  } else if (job.requeue && !job.canceled) {
    // vinyl fallback of a cloud rip that ran on a remote host: it re-runs on the iMac.
    job.requeue = false;
    job.slotId = null;
    setPhase(job, 'queued', { message: 'vinyl fallback on the iMac' });
    queue.unshift(job);
    return;
  } else if (job.crossRequeue && !job.canceled) {
    // A remote song-level refusal: one retry on the other host before any attempt is spent.
    job.crossRequeue = false;
    job.hostFailedOn = [...new Set([...(job.hostFailedOn || []), slot.id])];
    job.slotId = null;
    job.deferSince = null;
    job.error = null;
    console.error(`  cross-host retry ${job.songId} (${job.reason} on ${slot.id}) — attempt ${job.attempt || 1} unchanged`);
    inflight.set(job.resourceKey, job.jobId);
    persistQueue(job);
    queue.unshift(job);
    return;
  }
  // Decide retry vs terminal from the job's terminal error. A TRANSIENT failure (and not a
  // cancel) within the attempt cap → schedule a backoff retry (which re-holds inflight);
  // otherwise this is terminal and we drop the durable request + release inflight.
  const errMsg = job.error || (timedOut ? TIMEOUT_MARK : '');
  const retryable = job.phase === 'error' && !job.canceled
    && isTransient(job, errMsg) && (job.attempt || 1) < SELFHEAL.maxAttempts;
  if (retryable) {
    // No clear here: scheduleRetry writes the retry's record over the same file (write-then-rename), so there is never a
    // moment with no record. A clear first left a window where a kill lost the request.
    scheduleRetry(job, errMsg); // re-holds inflight + re-persists the durable record (attempt+1)
  } else {
    if (job.phase === 'error' && !job.canceled && isTransient(job, errMsg)) {
      console.error(`  gave-up ${job.songId} after ${job.attempt || 1}/${SELFHEAL.maxAttempts} attempts (${errMsg})`);
    }
    clearQueue(job.songId); // terminal (ready or give-up) → drop the durable request
    // rip→stem dependency: a terminal rip FAILURE (gave up / unrippable) for a song a stem
    // is waiting on must fail the dependent stem, else its row loops ripping→fail forever.
    if (job.phase === 'error' && !job.canceled && !manifest[job.songId] && wantStem(job.songId)) {
      failDependentStem(job.songId, 'source unrippable');
    }
    // Evict the synthesized ad-hoc row HERE (terminal only — never between a transient
    // failure and its retry, which still needs the row) so a long-running server doesn't
    // accumulate dead amrec_ entries. The manifest is authoritative for a successful rip.
    if (ADHOC_ID.test(job.songId)) songById.delete(job.songId);
  }
}

// A restarted job keeps the id its app is polling (GET /jobs/<id>), so the poll does not 404 across a restart.
// Only a well-formed UUID that no live job holds is reused; anything else gets a fresh id.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
function resumeJobId(rec) {
  const id = typeof rec?.jobId === 'string' ? rec.jobId.toLowerCase() : '';
  return UUID_RE.test(id) && !jobs.has(id) ? id : randomUUID();
}
// Re-enqueue requests left in the queue dir by a previous run (crash/restart safe).
function resumePending() {
  let resumed = 0, statusOnly = 0;
  let files = [];
  try { files = readdirSync(QUEUE_DIR).filter((f) => f.endsWith('.json')); } catch { return; }
  // Re-enqueue in the order they were asked for: createdAt, then the persisted seq (a playlist keeps its order).
  const recs = [];
  for (const f of files) {
    try { recs.push({ f, rec: JSON.parse(readFileSync(join(QUEUE_DIR, f), 'utf8')) }); }
    catch (e) {
      // Not silently skipped: the record is kept aside as .corrupt (for diagnosis) and the restore says so.
      try { renameSync(join(QUEUE_DIR, f), join(QUEUE_DIR, `${f}.corrupt`)); } catch { /* already gone */ }
      console.error(`  resume: queue file ${f} is unreadable (${e.message}); kept aside as ${f}.corrupt`);
    }
  }
  recs.sort((a, b) => ((a.rec?.createdAt || 0) - (b.rec?.createdAt || 0)) || ((a.rec?.seq || 0) - (b.rec?.seq || 0)));
  for (const { f, rec } of recs) {
    const songId = rec?.songId;
    // A record restored earlier while the manifest was unavailable (status only, not queued yet): on the
    // manifest load it is queued, or dropped if the song is already ripped. Never restored twice.
    const prior = typeof rec?.jobId === 'string' ? jobs.get(rec.jobId.toLowerCase()) : null;
    if (prior && prior.awaitingManifest) {
      if (!manifestLoaded) continue;
      prior.awaitingManifest = false;
      if (manifest[songId]) { console.error(`  resume: ${songId} already in the manifest; dropped`); clearQueue(songId); jobs.delete(prior.jobId); if (inflight.get(prior.resourceKey) === prior.jobId) inflight.delete(prior.resourceKey); continue; }
      queue.push(prior); resumed++;
      continue;
    }
    let song = songId && songById.get(songId);
    // Ad-hoc recognizer rip: the synthesized row is in-memory only and gone after a
    // restart. Re-synthesize it from the persisted descriptor (id shape re-validated)
    // so a rip captured/queued at crash time RESUMES instead of being dropped.
    if (!song && songId && rec.adhoc && rec.adhoc.title && rec.adhoc.artist && ADHOC_ID.test(songId)) {
      song = adhocRow(songId, rec.adhoc);
      songById.set(songId, song);
    }
    // Variant rip: re-synthesize from the base catalog row (mirrors the adhoc resume).
    if (!song && songId && VARIANT_ID.test(songId)) song = resolveVariantRow(songId);
    if (!song) { console.error(`  resume: ${songId || f} has no catalog row; dropped`); clearQueue(songId || f.replace('.json', '')); continue; }
    if (manifestLoaded && manifest[songId]) { console.error(`  resume: ${songId} already in the manifest; dropped`); clearQueue(songId); continue; } // already ripped while we were down
    // Reconstruct from the persisted RESOLVED preferCloud — do NOT re-probe the library
    // (re-probing could flip resourceKey between persist and resume if the library was
    // re-exported / the track deleted, mis-keying single-flight).
    const preferCloud = !!rec.preferCloud;
    const perSong = preferCloud || song.sourceType !== 'analog';
    const resourceKey = perSong ? songId : song.albumId;
    if (inflight.has(resourceKey)) { console.error(`  resume: ${songId} skipped, ${resourceKey} already in flight`); continue; }
    const job = { jobId: resumeJobId(rec), originId: typeof rec.originId === 'string' ? rec.originId : null, planGroups: Array.isArray(rec.planGroups) ? rec.planGroups.filter((g) => typeof g === 'string') : [], songId, resourceKey, preferCloud, phase: 'queued', createdAt: rec.createdAt || Date.now(), attempt: rec.attempt || 1, adhoc: rec.adhoc || null, noAutoStem: !!rec.noAutoStem, hostRequeues: rec.hostRequeues || 0, crossTried: !!rec.crossTried,
      lane: rec.lane === 'ahead' ? 'ahead' : 'now', aheadWanted: !!rec.aheadWanted, seq: Number(rec.seq) || 0,
      missingOn: Array.isArray(rec.missingOn) ? rec.missingOn.filter((s) => typeof s === 'string') : [] };
    if (job.originId) retryAlias.set(job.originId, job.jobId); // the client's id (the origin) follows the retry after a restart
    if (job.lane !== 'ahead' && isAmCapture(job)) lastNowAmAcceptAt = Math.max(lastNowAmAcceptAt, job.createdAt); // a resumed now job is a recent now request
    queueSeq = Math.max(queueSeq, job.seq);
    // A job that was in its retry backoff when the server stopped keeps waiting out the backoff (same id, same try count).
    const left = Number(rec.retryAt) - Date.now();
    if (rec.willRetry && left > 0) {
      Object.assign(job, { phase: 'error', error: rec.error || null, willRetry: true, retryAt: Number(rec.retryAt), message: `retry ${job.attempt}/${SELFHEAL.maxAttempts}` });
      jobs.set(job.jobId, job);
      inflight.set(resourceKey, job.jobId);
      writeJobFile(job);
      armRetry(job, left);
      resumed++;
      continue;
    }
    jobs.set(job.jobId, job);
    inflight.set(resourceKey, job.jobId);
    setPhase(job, 'queued');
    if (!manifestLoaded) { job.awaitingManifest = true; statusOnly++; continue; } // visible to GET /jobs now; queued once the manifest loads
    console.error(`  resumed ${songId} as ${job.jobId}`);
    queue.push(job);   // all jobs first, then one pump (below): the order is the queue's, not the order of arrival
    resumed++;
  }
  if (resumed) console.error(`  resumed ${resumed} pending rip(s) from the queue`);
  if (statusOnly) console.error(`  ${statusOnly} pending rip(s) visible now; queued when the manifest loads`);
  pump();
}

const jobFile = (jobId) => join(CFG.tmp, 'jobs', `${jobId}.json`);

// (Removed: legacy live progressive-MP3 streaming — activeJobForSong/streamStatus,
// the streamLive tailer, and the /stream/<id>.mp3 route. The client only streams via
// live HLS now: the job view emits streamUrl=/hls/<id>/index.m3u8, and the worker
// still publishes streamFile/streamReady to drive the HLS pipeline below.)

// ---- live HLS serving ----
// The worker writes a live HLS playlist + AAC/TS segments to <tmp>/live/<songId>/.
// iOS Safari plays HLS natively (a chunked progressive MP3 does not), so this is the
// live delivery path. The m3u8's segment URIs are rewritten to carry ?token= so the
// player's segment fetches authenticate (a native <audio> can't add an auth header).
const HLS_DIR = join(CFG.tmp, 'live');
function serveHls(res, songId, file) {
  if (!/^index\.m3u8$/.test(file) && !/^seg_\d+\.ts$/.test(file)) return send(res, 404, { error: 'not found' });
  const fp = join(HLS_DIR, songId, file);
  if (!existsSync(fp)) return send(res, 404, { error: 'not found' });
  const cors = { 'Access-Control-Allow-Origin': '*', 'Cache-Control': 'no-store' };
  if (file.endsWith('.m3u8')) {
    let body = readFileSync(fp, 'utf8');
    if (CFG.token) body = body.replace(/^(seg_\d+\.ts)\s*$/gm, `$1?token=${encodeURIComponent(CFG.token)}`);
    res.writeHead(200, { 'Content-Type': 'application/vnd.apple.mpegurl', ...cors });
    return res.end(body);
  }
  const buf = readFileSync(fp); // a segment is only listed once ffmpeg has finished writing it
  res.writeHead(200, { 'Content-Type': 'video/mp2t', 'Content-Length': buf.length, ...cors });
  return res.end(buf);
}

async function runJob(job) {
  // Pre-spawn cancel guard: a /rip-cancel that landed in the shift→spawn gap (activeJobId
  // set, activeChild.p still null) short-circuits here before any worker starts.
  if (job.canceled) return fail(job, 'canceled');
  setPhase(job, 'searching');
  const song = songById.get(job.songId);
  if (!song) return fail(job, 'unknown songId');
  // Digital songs always capture from Apple Music; an analog song does too when its job
  // resolved to a cloud rip (preferCloud, set at accept time on an exact library match).
  if (song.sourceType !== 'analog' || (job.preferCloud && !job.analogFallback)) return runDigitalJob(job, song);
  return runAnalogJob(job, song);
}

// ANALOG vinyl path (also the Tier-2 fallback target when a cloud capture fails). Owns its
// own terminal inflight.delete so it can be invoked both from runJob and from
// runDigitalJob's fallback branch.
async function runAnalogJob(job, song) {
  if (job.canceled) return fail(job, 'canceled'); // pre-spawn guard (also the Tier-2 fallback entry)
  const album = albumById.get(song.albumId);
  if (!album?.pointer?.originalFilename) return fail(job, 'no analog file reference for this album');
  const src = join(CFG.analogBase, album.pointer.originalFilename);
  if (!existsSync(src)) return fail(job, `analog file not found: ${src}`);

  // transcode the WHOLE album to mp3 256 (user seeks; startMs recorded for auto-seek)
  setPhase(job, 'ripping', { realtime: false, message: 'transcoding album' });
  const out = join(CFG.tmp, `${album.id}.mp3`);
  await new Promise((res, rej) => {
    // detached → own process group so /rip-cancel can group-kill the transcode child.
    const ff = spawn('ffmpeg', ['-y', '-i', src, '-map', '0:a:0', '-codec:a', 'libmp3lame', '-b:a', '256k', out], { detached: true });
    activeChild.p = ff;
    let err = '';
    ff.stderr.on('data', (d) => { err += d; });
    ff.on('close', (code) => {
      activeChild.p = null;
      if (code === 0) return res();
      // The non-zero close of a KILLED ffmpeg (watchdog timeout or /rip-cancel) would reject
      // an ALREADY-SETTLED runAnalogJob promise (the watchdog won the race in pump()), surfacing
      // as an unhandled rejection. The job already terminated (phase 'error' on timeout) or is
      // canceled, so swallow it (resolve); the canceled-guard below / pump() handle the outcome.
      if (job.phase === 'error' || job.canceled) return res();
      rej(new Error('ffmpeg failed: ' + err.slice(-300)));
    });
  });

  // Orphaned-continuation guard (mirrors runDigitalJob): on a WATCHDOG TIMEOUT pump() already
  // failed the job + scheduled the retry (re-holding inflight); the killed ffmpeg's swallowed
  // close LATER resumes here. Bail without uploading the partial transcode or touching inflight.
  if (job.phase === 'error') return;
  if (job.canceled) return fail(job, 'canceled'); // killed mid-transcode → don't upload
  setPhase(job, 'uploading', { message: 'uploading to S3' });
  const key = `rips/${album.id}.mp3`;
  await aws(['s3', 'cp', out, `s3://${CFG.bucket}/${key}`, '--content-type', 'audio/mpeg']);
  const bytes = statSync(out).size;

  // register EVERY song of the album (one upload makes the whole album playable) — but
  // SKIP any song that already has a per-song cloud rip (source!=='analog', key
  // rips/<songId>.mp3) so a sibling-triggered album re-rip preserves prior cloud entries.
  const rippedAt = Date.now();
  for (const s of songsByAlbum.get(album.id) || []) {
    const ex = manifest[s.id];
    if (ex && ex.source !== 'analog' && ex.key === `rips/${s.id}.mp3`) continue;
    manifest[s.id] = {
      key, ext: 'mp3', bytes, source: 'analog', albumId: album.id,
      startMs: s.pointer?.startMs ?? null, durationMs: s.length ?? null, rippedAt,
    };
  }
  // PER-SONG CUTS (burn-only): cut each song's chunk out of the album mp3 and upload it as
  // cuts/<songId>.mp3, so a Burn can include the individual track (for other DJ software's
  // "full song list" view) ALONGSIDE the whole-album backcase. Playback still uses the album +
  // startMs seek — `cutKey` is consumed only by the burn. A per-song cut failure is NON-FATAL
  // (the album entry alone still works). The album mp3 (`out`) is still in tmp here.
  for (const s of songsByAlbum.get(album.id) || []) {
    if (job.phase === 'error' || job.canceled) break;
    const e = manifest[s.id];
    if (!e || e.source !== 'analog' || e.albumId !== album.id) continue;   // skip cloud-rip songs
    const startMs = s.pointer?.startMs ?? e.startMs;
    const durMs = cutDurationMs(s, e);
    if (startMs == null || !durMs) continue;                               // no cut points → album-only
    const cutOut = join(CFG.tmp, `${s.id}.cut.mp3`);
    try {
      setPhase(job, 'ripping', { realtime: false, message: `cutting ${s.name || s.id}` });
      await new Promise((res, rej) => {
        const ff = spawn('ffmpeg', ['-y', '-ss', String(startMs / 1000), '-i', out,
          '-t', String(durMs / 1000), '-map', '0:a:0', '-codec:a', 'libmp3lame', '-b:a', '256k',
          '-metadata', `title=${s.name || ''}`, '-metadata', `artist=${s.artist || ''}`,
          '-metadata', `album=${album.name || ''}`, '-id3v2_version', '3', cutOut],
          { detached: true });
        activeChild.p = ff;
        let err = '';
        ff.stderr.on('data', (d) => { err += d; });
        ff.on('close', (code) => {
          activeChild.p = null;
          if (code === 0) return res();
          if (job.phase === 'error' || job.canceled) return res();        // killed → swallow
          rej(new Error('cut ffmpeg failed: ' + err.slice(-200)));
        });
      });
      if (job.phase === 'error' || job.canceled) { rmSync(cutOut, { force: true }); break; }
      // Under the PUBLIC `rips/` prefix (the bucket policy only makes rips/* public) and
      // distinct from a per-song cloud rip's `rips/<songId>.mp3` (the `.cut.` infix).
      const cutKey = `rips/${s.id}.cut.mp3`;
      await aws(['s3', 'cp', cutOut, `s3://${CFG.bucket}/${cutKey}`, '--content-type', 'audio/mpeg']);
      e.cutKey = cutKey;
      e.cutBytes = statSync(cutOut).size;
      e.cutRippedAt = Date.now();
      if (e.durationMs == null) e.durationMs = durMs;   // persist the derived length too
    } catch (err) {
      console.error(`  cut failed for ${s.id}: ${err.message}`);
    } finally {
      rmSync(cutOut, { force: true });
    }
  }
  await saveManifest();
  // Scratch GC: the whole-album transcode (`out`) is done — the durable copy is on S3
  // (`key`) and re-cuts read the original from analogBase, so nothing re-reads it. Drop it
  // now (the periodic sweep is the backstop for a watchdog-killed rip that skips this).
  try { rmSync(out, { force: true }); } catch { /* best-effort */ }

  job.url = publicUrl(key);
  setPhase(job, 'ready', { message: `album ${album.name} ready` });
  inflight.delete(job.resourceKey);
  enqueueAnalysis(song.id); // background: album waveform (per-song bpm/key kept from catalog)
  // ON-CUT: an ANALOG song's timbre needs its per-song cutKey, which the cut pass above wrote —
  // it does not exist at capture time. Hanging the trigger here is why analog rips get a vector
  // at all; the T3 sweep is the backstop for anything cut outside this path.
  offloadTimbre((songsByAlbum.get(album.id) || []).map((x) => x.id));
  // rip→stem chain: the cut pass above wrote each cutKey, so any song of this album that a
  // stem is waiting on can now separate (gated on the durable wantStem set).
  for (const s of songsByAlbum.get(album.id) || []) kickWantedStem(s.id);
  // AUTO PIPELINE: freshly cut album songs chase stems (→ lyrics) unprompted. acceptStem is
  // idempotent (fresh-version skip, inflight dedup, cutImpossible → ineligible), so already-
  // stemmed and boundary-less songs fall out for free.
  if (CFG.autoStemOnRip && !job.noAutoStem) for (const s of songsByAlbum.get(album.id) || []) acceptStem(s.id);
}

const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

// The cut duration (ms) for an analog song: the catalog `length`, else the manifest
// `durationMs`, else DERIVED from the segment boundaries (`pointer.endMs - startMs`) — many
// analog tracks carry start/end boundaries but a null `length`. Returns null when there's no
// usable duration (→ that song stays album-only, can't be cut).
function cutDurationMs(s, e) {
  let d = (s && s.length) ?? (e && e.durationMs);
  if (d == null && s?.pointer?.startMs != null && s?.pointer?.endMs != null) {
    d = s.pointer.endMs - s.pointer.startMs;
  }
  return d != null && d > 0 ? d : null;
}

// BACKFILL: slice a per-song cut for every analog manifest entry missing one, straight from the
// raw album source (no whole-album re-transcode), and add `cutKey` to the entry. Lets albums
// ripped before the cut feature gain the per-song burn export retroactively. Single-flight via
// `backfillRunning`. Runs OUTSIDE the job queue (its own ffmpeg passes); shares the in-memory
// `manifest` object so a concurrent rip's saveManifest won't drop these cutKeys.
let backfillRunning = false;
// Cut per-song chunks (MISSING a cut) out of analog album sources, TAGGED with title/artist/
// album ID3 metadata, and upload them. Single-flight via `backfillRunning`; runs OUTSIDE the job
// queue and shares the in-memory `manifest` so a concurrent rip's save won't drop these cutKeys.
async function backfillCuts() {
  const label = 'backfill-cuts';
  let done = 0, failed = 0, skipped = 0;
  const want = (e) => e.source === 'analog' && e.albumId && !e.cutKey;
  const albumIds = new Set();
  for (const e of Object.values(manifest)) if (want(e)) albumIds.add(e.albumId);
  console.error(`  ${label}: scanning ${albumIds.size} albums`);
  for (const albumId of albumIds) {
    const album = albumById.get(albumId);
    if (!album?.pointer?.originalFilename) { skipped++; continue; }
    const src = join(CFG.analogBase, album.pointer.originalFilename);
    if (!existsSync(src)) { console.error(`  ${label} skip ${albumId}: src missing ${src}`); skipped++; continue; }
    for (const s of songsByAlbum.get(albumId) || []) {
      const e = manifest[s.id];
      if (!e || !want(e)) continue;
      const startMs = s.pointer?.startMs ?? e.startMs;
      const durMs = cutDurationMs(s, e);
      if (startMs == null || !durMs) continue;
      const cutOut = join(CFG.tmp, `${s.id}.cut.mp3`);
      try {
        await new Promise((res, rej) => {
          const ff = spawn('ffmpeg', ['-y', '-ss', String(startMs / 1000), '-i', src,
            '-t', String(durMs / 1000), '-map', '0:a:0', '-codec:a', 'libmp3lame', '-b:a', '256k',
            '-metadata', `title=${s.name || ''}`, '-metadata', `artist=${s.artist || ''}`,
            '-metadata', `album=${album.name || ''}`, '-id3v2_version', '3', cutOut]);
          let err = ''; ff.stderr.on('data', (d) => { err += d; });
          ff.on('close', (code) => (code === 0 ? res() : rej(new Error(err.slice(-200)))));
        });
        const cutKey = `rips/${s.id}.cut.mp3`;
        await aws(['s3', 'cp', cutOut, `s3://${CFG.bucket}/${cutKey}`, '--content-type', 'audio/mpeg']);
        e.cutKey = cutKey; e.cutBytes = statSync(cutOut).size; e.cutRippedAt = Date.now();
        if (e.durationMs == null) e.durationMs = durMs;
        kickWantedStem(s.id); // cut→stem chain: a stem waiting on this cut can now separate
        offloadTimbre(s.id);  // cut→timbre chain: the song now has audio of its own to analyse
        done++;
        if (done % 10 === 0) await saveManifest();
      } catch (err) {
        failed++; console.error(`  ${label} failed ${s.id}: ${err.message}`);
      } finally {
        rmSync(cutOut, { force: true });
      }
    }
    await saveManifest();
    console.error(`  ${label}: ${album.name} done (${done} done, ${failed} failed so far)`);
  }
  await saveManifest();
  console.error(`  ${label} DONE: ${done} cuts, ${failed} failed, ${skipped} albums skipped`);
}

// RETAG (tag-only): rewrite title/artist/album ID3 tags on EVERY existing analog cut WITHOUT
// re-cutting — download the cut, remux with `-c copy` (no re-encode, no source/drive needed),
// re-upload. Bumps cutRippedAt so the app's S3-timestamp auto-repull pulls the re-tagged file.
async function retagCuts() {
  let done = 0, failed = 0;
  const entries = Object.entries(manifest).filter(([, e]) => e.source === 'analog' && e.cutKey);
  console.error(`  retag-cuts: ${entries.length} cuts to re-tag`);
  for (const [id, e] of entries) {
    const s = songById.get(id);
    if (!s) continue;
    const album = albumById.get(e.albumId) || albumById.get(s.albumId);
    const inF = join(CFG.tmp, `${id}.in.mp3`);
    const outF = join(CFG.tmp, `${id}.tagged.mp3`);
    try {
      await aws(['s3', 'cp', `s3://${CFG.bucket}/${e.cutKey}`, inF]);
      await new Promise((res, rej) => {
        const ff = spawn('ffmpeg', ['-y', '-i', inF, '-map', '0:a:0', '-c', 'copy',
          '-map_metadata', '-1',
          '-metadata', `title=${s.name || ''}`, '-metadata', `artist=${s.artist || ''}`,
          '-metadata', `album=${album?.name || ''}`, '-id3v2_version', '3', outF]);
        let err = ''; ff.stderr.on('data', (d) => { err += d; });
        ff.on('close', (code) => (code === 0 ? res() : rej(new Error(err.slice(-200)))));
      });
      await aws(['s3', 'cp', outF, `s3://${CFG.bucket}/${e.cutKey}`, '--content-type', 'audio/mpeg']);
      e.cutBytes = statSync(outF).size; e.cutRippedAt = Date.now();
      done++;
      if (done % 10 === 0) await saveManifest();
    } catch (err) {
      failed++; console.error(`  retag failed ${id}: ${err.message}`);
    } finally {
      rmSync(inF, { force: true }); rmSync(outF, { force: true });
    }
  }
  await saveManifest();
  console.error(`  retag-cuts DONE: ${done} re-tagged, ${failed} failed`);
}

// Phase 2: Apple Music real-time capture via the `rip` skill (rip-one.mjs worker).
// Default: run the worker directly (deterministic). RIP_AGENT=1: run it via a headless
// Claude agent that can adaptively add a missing track to the library + retry.
async function runDigitalJob(job, song) {
  const album = albumById.get(song.albumId);
  const sf = jobFile(job.jobId);
  const slot = slotOf(job);   // the slot this capture runs on (local Mac, or a remote host)
  const args = [
    '--song-id', song.id, '--artist', song.artist || '', '--title', song.name || '',
    '--album', album?.name || '', '--length-ms', String(song.length || 0),
    // LENGTH GUARD inputs (lib/rip-length-guard.mjs): where --length-ms came from, and whether the
    // CATALOG row is analog (a vinyl length the Apple Music edition must not be held to).
    '--length-source', job.adhoc ? 'adhoc' : 'catalog',
    '--source-type', catalogSourceType(song),
    '--status', sf, '--library-xml', CFG.libraryXml,
    '--bucket', CFG.bucket, '--region', CFG.region, '--profile', CFG.profile, '--tmp', CFG.tmp,
    '--ah-recordings-dir', CFG.ahRecDir,
  ];
  // Variant rip: require the edition at capture (the worker fails with
  // no-matching-edition rather than uploading wrong-edition audio under a variant key).
  if (song.variant) args.push('--explicitness', song.variant);
  if (job.canceled) return fail(job, 'canceled'); // pre-spawn guard
  // ONE capture attempt: spawn the worker, wait for it to close, read the status file it
  // wrote. Factored out so the wedged-Music heal below can run it a second time.
  const runCapture = async (attempt) => {
    // never re-read attempt 1's verdict: a stale status file would make a healed retry look
    // like it failed the same way (or, worse, like it succeeded).
    if (attempt > 1) { try { rmSync(sf, { force: true }); } catch { /* nothing to clear */ } }
    await new Promise((res) => {
      let p;
      // detached → own process group so /rip-cancel can group-kill the worker AND its
      // grandchildren (rip skill, `tail -f`, the HLS ffmpeg). stdio stays inherited/piped
      // (detached only makes the child a group leader) so the stderr surfacing below works.
      if (CFG.useAgent) {
        const cmd = 'node scripts/rip-one.mjs ' + args.map(shq).join(' ');
        // Ad-hoc song fields can be client-supplied (recognizer path) — strip quotes /
        // newlines / control chars and length-cap before embedding in the (permission-
        // skipped) agent prompt so they can't inject instructions.
        const safe = (s) => String(s || '').replace(/[`"'\n\r\x00-\x1f]/g, ' ').slice(0, 120);
        const prompt =
          `Rip one Apple Music song for PocketDJ. Run this command exactly:\n\n${cmd}\n\n` +
          `When it prints a line starting with RESULT {"ok":true …} you are done — stop. ` +
          `If it fails because the track isn't in the Apple Music library, add "${safe(song.artist)} — ${safe(song.name)}" ` +
          `to the library (search Music.app), then re-run the command once. Do nothing else.`;
        p = spawn('claude', ['-p', prompt, '--dangerously-skip-permissions'], { cwd: REPO, detached: true });
      } else {
        // A remote slot runs the same worker with --capture-host: the worker proxies the whole
        // capture (capture, transcode, upload) to the host and folds its RESULT. Local: unchanged.
        // --capture-job names this capture on the host so a stop can target exactly it (no broad pkill).
        const hostArgs = slot.host ? ['--capture-host', JSON.stringify(slot.host), '--capture-job', job.jobId] : [];
        p = spawn('node', [CFG.worker, ...args, ...hostArgs], { cwd: REPO, detached: true });
      }
      slot.child.p = p;
      p.stdout.on('data', (d) => process.stderr.write(d));
      p.stderr.on('data', (d) => process.stderr.write(d));
      // Only clear the handle if it is still THIS child: an orphaned close must not blank a newer job's child.
      p.on('close', () => { if (slot.child.p === p) slot.child.p = null; res(); });
    });
    let stA = {};
    try { stA = JSON.parse(readFileSync(sf, 'utf8')); } catch { /* ignore */ }
    return stA;
  };

  // AUTO-HEAL a wedged Music.app: 'play-not-started' (play accepted, player never started)
  // → quit + relaunch Music, then retry this capture exactly ONCE. Any other failure falls
  // through untouched to the existing backoff ladder in pump().
  const cap = await captureWithHeal({
    runCapture,
    gate: healGate,
    heal: healMusicApp,
    log: (m) => console.error('  ' + m),
    songId: song.id,
    canceled: () => !!job.canceled || job.phase === 'error',
    // Heal is a LOCAL remedy (quit/relaunch of this Mac's Music). A wedged remote host is a host-level
    // failure: the slot is paused and the song goes to the other host.
    needsHeal: (s) => !slot.host && HEAL.enabled && !!(s && s.reason === WEDGED_REASON),
  });
  // Orphaned-continuation guard (mirrors the job.canceled guard below): on a WATCHDOG
  // TIMEOUT the race already rejected, pump() called fail(job, TIMEOUT) and scheduleRetry()
  // re-held inflight for the retry job. The killed worker's close event LATER resolves this
  // promise; that orphaned continuation must NOT run the terminal fail()/inflight.delete a
  // second time (it would wipe the retry's inflight.set and silently drop the retry). The
  // job has already terminated (phase 'error'), so bail without touching inflight.
  if (job.phase === 'error') return;
  // The watchdog abandoned this capture (remote deadline): the job is already being settled elsewhere.
  if (job.abandoned) return;
  // the worker wrote phases to the status file; read its final state (post-heal if it healed)
  const st = cap.st || {};
  // Only a heal that actually RETRIED has a result to report. A heal abandoned mid-way because
  // the job was canceled/timed out has no second verdict, and printing attempt 1's as if it were
  // the post-restart one would misreport the remedy as ineffective.
  if (cap.retried) console.error(`  HEAL-RESULT ${song.id} after Music.app restart: ${st.phase === 'uploaded' ? 'captured' : `still failing (${st.reason || st.error || 'unknown'})`}`);
  // Terminal section with explicit PER-BRANCH inflight cleanup (NOT a trailing
  // unconditional delete) so Tier-2 fallback works: runAnalogJob owns the inflight.delete
  // when we fall back, and fail() already deletes inflight for a genuine failure.
  // Canceled mid-capture: do NOT fall back to ripping the vinyl (that's not what cancel
  // means) and do NOT register the partial capture. fail() clears inflight.
  if (job.canceled) return fail(job, 'canceled');
  const ok = st.phase === 'uploaded' && st.key;
  console.error(`  capture ${song.id} on ${slot.id}: ${ok ? 'uploaded' : (st.reason || st.phase || 'no status')}`);
  // TRUST BOUNDARY (remote): a successful result must name THIS job's song. Anything else is a host
  // protocol failure: no manifest write, and the host is paused.
  if (ok && slot.host && st.key !== `rips/${song.id}.mp3`) {
    console.error(`  REJECTED host result for ${song.id}: key ${JSON.stringify(st.key)} does not name this song`);
    job.hostLevel = true;
    job.reason = 'host-protocol-error';
    job.hostErr = 'host result names another song';
    setPhase(job, 'queued', { message: `${slot.id} returned a foreign result; retrying on another host` });
    return;
  }
  // Library misses are per host (see MISSING_REASONS). Wait for a host that has not missed; when every enabled
  // host has missed, the job fails now, once: no attempt is retried, because the libraries will not change.
  if (!ok && MISSING_REASONS.has(st.reason)) {
    job.missingOn = [...new Set([...(job.missingOn || []), slot.id])];
    job.reason = st.reason;
    job.hostErr = st.error || null;
    const open = captureSlots.filter((o) => !job.missingOn.includes(o.id) && hostOpenFor(o)).map((o) => o.id);
    const action = missAction({ reason: st.reason, openCount: open.length, analogCloud: !!job.preferCloud && song.sourceType === 'analog' });
    if (action === 'vinyl') {
      // Every host missed a cloud rip of an analog song: the vinyl copy is the song (the Tier-2 fallback).
      job.missingOn = []; job.missClock = undefined; job.missingWait = false; job.analogFallback = true;
      persistQueue(job);
      console.error(`  library miss ${song.id} on every host (${st.reason}); vinyl fallback`);
      if (slot.host) { job.requeue = true; return; }  // the vinyl transcode runs on the iMac
      return runAnalogJob(job, song);
    }
    if (action === 'retry') {
      // no-match on every host: a just-added song may not have synced yet. The normal retry ladder runs,
      // with no host misses carried into the retry.
      job.missingOn = []; job.missClock = undefined;
      persistQueue(job);
      console.error(`  library miss ${song.id}: no-match on every host; retry ladder`);
      fail(job, `${song.name || song.id} not found in any host's library (no-match)`);
      return;
    }
    if (action === 'terminal') {
      job.terminalMissing = true;
      persistQueue(job);
      // unplayable-row keeps its established terminal line and error text (dead-row behaviour)
      if (TERMINAL_CAPTURE_REASONS.has(st.reason)) {
        console.error(`  ✗ ${st.reason} ${song.id} (terminal, not retried): ${st.error}`);
        fail(job, st.error || 'rip failed');
      } else {
        console.error(`  ✗ ${st.reason} ${song.id} (missing on every host, not retried): ${st.error || ''}`);
        fail(job, `${song.name || song.id} is not in the library on ${job.missingOn.map(hostLabel).join(' or ')} (${st.error || st.reason})`);
      }
      return;
    }
    job.missingWait = true;
    persistQueue(job);
    console.error(`  library miss ${song.id} on ${slot.id} (${st.reason}); waiting for ${open.map(hostLabel).join(' or ')}`);
    setPhase(job, 'queued', { message: `${hostLabel(slot.id)}: ${st.reason}; waiting for ${open.map(hostLabel).join(' or ')}` });
    return;
  }
  // Song-level refusals (no-match, system, unplayable-row: which files exist differs per Mac) from EITHER host get one retry on the other usable host before an
  // attempt is spent: a song fails only when it fails on both hosts. A remote `system` also feeds a streak:
  // 3 in a row mean the host itself is sick (host-level).
  if (!ok && (st.reason === 'no-match' || st.reason === 'system' || st.reason === 'unplayable-row')) {
    if (slot.host && st.reason === 'system') {
      slot.systemStreak = (slot.systemStreak || 0) + 1;
      if (slot.systemStreak >= REMOTE_SYSTEM_STREAK_MAX) {
        slot.systemStreak = 0;
        job.hostLevel = true;
        job.reason = 'host-system-streak';
        job.hostErr = st.error || null;
        setPhase(job, 'queued', { message: `${slot.id}: repeated system failures; retrying on another host` });
        return;
      }
    }
    const other = captureSlots.some((o) => o !== slot && !o.draining && slotUsable(o));
    if (!job.crossTried && other) {
      job.crossTried = true;
      job.crossRequeue = true;
      job.reason = st.reason;
      job.hostErr = st.error || null;
      setPhase(job, 'queued', { message: `${slot.id}: ${st.reason}; trying the other host` });
      return;
    }
  }
  // HOST-level failure (Music wedged, Audio Hijack dead, ssh dropped): not the song's fault. Leave the
  // job non-terminal; runOnSlot pauses this slot and requeues the song to the other host. Only with a
  // second capture host configured: a single-Mac setup keeps the heal + retry ladder exactly as before.
  if (!ok && captureSlots.length > 1 && isHostLevelFailure(st.reason)) {
    job.hostLevel = true;
    job.reason = st.reason;
    job.hostErr = st.error || null;
    // Overwrite the worker's terminal 'error' status NOW: GET /jobs reads the on-disk status file, and
    // it must not show a failure that is about to be retried on another host.
    setPhase(job, 'queued', { message: `${slot.id} unavailable (${st.reason}); retrying on another host` });
    return;
  }
  // Only a SUCCESS clears a host's failure streaks; a song-level refusal does not.
  if (ok) noteSlotOk(slot);
  if (ok) {
    manifest[song.id] = {
      key: st.key, ext: 'mp3', bytes: st.bytes || 0, source: 'digital',
      // MEASURED by the worker's length guard (ffprobe of the uploaded file) when it reports one;
      // the catalog length only as a fallback for an older worker.
      albumId: song.albumId, startMs: null, durationMs: st.measuredMs ?? song.length ?? null, rippedAt: Date.now(),
      ...(st.trimmedFromMs ? { trimmedFromMs: st.trimmedFromMs } : {}),
      // Apple Music served a different-length edition than the catalog row (Music.app's own
      // duration); the /rip-repair audit judges this capture against it, not the catalog.
      ...(st.editionMs ? { editionMs: st.editionMs } : {}),
    };
    await saveManifest();
    job.url = publicUrl(st.key);
    setPhase(job, 'ready', { message: `${song.name} ready` });
    if (repairFlag(song.id, 'rip')) { clearRepairFlag(song.id, 'rip'); console.error(`  REPAIR re-ripped ${song.id} (${st.measuredMs ?? '?'} ms) — derived artifacts re-offload with dedup off`); }
    enqueueAnalysis(song.id); // background: bpm/key/camelot + waveform for this song
    // ON-CAPTURE: freshly ripped audio gets its rec vector, no human in the loop. A REPAIRED song
    // forces (dedup:false) so the worker's skip-if-on-S3 can never resurrect the partial's vector.
    offloadTimbre(song.id, { force: repairFlag(song.id, 'timbre') });
    kickWantedStem(song.id);  // rip→stem chain: a waiting stem can now separate this mp3
    if (CFG.autoStemOnRip && !job.noAutoStem) acceptStem(song.id);  // AUTO PIPELINE: stems (→ lyrics) unprompted
    inflight.delete(job.resourceKey);
  } else if (job.preferCloud && song.sourceType === 'analog') {
    // Tier-2 fallback: an exact-match analog cloud rip that didn't capture → vinyl. Fall
    // back for BOTH a no-match (stale library) and a system failure (broken rig) so the
    // user always gets a playable song, but WARN on system so the operator sees it.
    if (st.reason === 'system') console.error(`  WARN cloud capture system failure for ${song.id} (${st.error}); falling back to analog`);
    // The vinyl transcode runs on the iMac: a job on a remote slot is requeued for a local run.
    if (slot.host) { job.analogFallback = true; job.requeue = true; return; }
    return runAnalogJob(job, song); // runAnalogJob owns inflight.delete — do NOT touch it here
  } else {
    // LENGTH GUARD rejection (short-capture / long-capture): nothing was uploaded. One clear line,
    // then the ordinary transient path in pump() retries it with backoff.
    if (st.reason === 'short-capture' || st.reason === 'long-capture') {
      job.reason = st.reason;
      console.error(`  ✗ ${st.reason} ${song.id} attempt ${job.attempt || 1}/${SELFHEAL.maxAttempts}: ${st.error}`);
    }
    // TERMINAL refusals (wrong-track / unplayable-row): a retry replays the same library row and
    // gets the same answer, so isTransient() ends the job here instead of 6 real-time replays.
    if (TERMINAL_CAPTURE_REASONS.has(st.reason)) {
      job.reason = st.reason;
      console.error(`  ✗ ${st.reason} ${song.id} (terminal, not retried): ${st.error}`);
    }
    fail(job, st.error || 'rip failed'); // fail() deletes inflight
  }
}

// The CATALOG row's source type. A variant row is synthesized as 'digital', but its length is
// the BASE row's — a vinyl length when the base is analog — so ask the base.
function catalogSourceType(song) {
  const m = song && song.variant ? VARIANT_ID.exec(String(song.id || '')) : null;
  const base = m ? songById.get(m[1]) : song;
  return base && base.sourceType === 'analog' ? 'analog' : 'digital';
}

// ---------------- background audio analysis (bpm/key + waveform) ----------------
// Keyed by the AUDIO FILE (a digital song's mp3, or an album's mp3 shared by its
// songs). Concurrency 1 (the Docker librosa run is heavy). The manifest is the
// durable state: entries without `analyzed` are resumed on startup.
const analysisQ = [];
let analyzing = false;
// Bounded-concurrency dispatcher for offload SQS sends (stems + digital analysis). A backfill/resume
// can enqueue thousands of jobs; firing every `aws sqs send-message` at once would fork thousands of
// processes (OOM). This caps CONCURRENT sends only — it does NOT limit total throughput or how many
// workers run: the cloud fleet still scales to POCKETDJ_STEM_MAX_WORKERS, pulling from SQS in
// parallel. Raise it only if a very large fleet outpaces the enqueue rate.
const DISPATCH_CONC = Number(process.env.POCKETDJ_OFFLOAD_DISPATCH_CONC || 12);
const dispatchQ = [];
let dispatchActive = 0;
function dispatchSend(body, queue = CFG.stemJobsQueue) {
  return new Promise((resolve) => { dispatchQ.push({ body, queue, resolve }); dispatchPump(); });
}
function dispatchPump() {
  while (dispatchActive < DISPATCH_CONC && dispatchQ.length) {
    const { body, queue, resolve } = dispatchQ.shift();
    dispatchActive++;
    aws(['sqs', 'send-message', '--queue-url', queue, '--message-body', body])
      .then(() => resolve(true)).catch((e) => { console.error('  offload send failed:', e.message); resolve(false); })
      .finally(() => { dispatchActive--; dispatchPump(); });
  }
}

// Digital analysis offloads to the cloud via the bounded dispatcher; analog stays on the local
// conc-1 Docker path (heavy, and it keeps the catalog's per-song bpm/key).
function enqueueAnalysis(songId) {
  const e = manifest[songId];
  if (CFG.analysisOffload && e && e.source === 'digital' && e.key) { offloadAnalysis(songId); return; }
  if (songId && !analysisQ.includes(songId)) analysisQ.push(songId);
  pumpAnalysis();
}
async function offloadAnalysis(songId) {
  const e = manifest[songId];
  if (!e || !e.key) return;
  if (await dispatchSend(JSON.stringify({ songId, srcKey: e.key, tasks: ['analysis'] })))
    console.error(`  → offloaded analysis ${songId} (${e.key}) to SQS`);
}
// ---------------- CLOUD TIMBRE offload (the recommendation vector) ----------------
// The 14-axis timbre vector the rec engine scores against. Unlike stems/lyrics NOTHING about it
// is per-song interactive, so there is no job object, no inflight map and no reap: the S3 sidecar
// (rips/timbre/v<N>/<id>.json) is the durable artifact and the manifest stamp is a pointer to it.
//
// IDEMPOTENCE, five independent layers (the stem lane's, followed rather than reinvented):
//   0. the PROVENANCE GATE + the durable result corpus — a song already measured (in the manifest
//      stamp OR in <results>/*.ndjson) is never re-enqueued, and an analog song measured from its
//      raw album file is never re-measured from the burned cut, even under `force`.
//   1. wantTimbre() here — an already-analysed song at the current version is never enqueued.
//   2. worker-side dedup — one S3 prefix listing per batch skips anything already on S3.
//   3. the SQS claim — a crashed/scaled-in worker's message redelivers; sidecars upload per song
//      as each finishes, so redelivery re-runs only what was actually in flight.
//   4. fold-timbre's provenance-ranked LWW — a re-analysis replaces, never accumulates, and a
//      lower-provenance row never replaces a higher one.
// So "adding an already-analysed song" is a no-op at every layer, not just the first.
// timbreKeyFor / wantTimbre / buildTimbreBatches / timbreHealth are pure — they live in
// scripts/lib/timbre-jobs.mjs so tests can import them (this file listens on a port at import).

/// Enqueue timbre analysis for a set of song ids. Cheap, idempotent, non-blocking, deduped by
/// song id, and batched through the SAME bounded dispatcher the stem/analysis offloads use — a
/// backfill must never fork thousands of `aws` processes. Returns the number of songs enqueued.
async function offloadTimbre(songIds, { force = false } = {}) {
  try { return await offloadTimbreInner(songIds, force); }
  // Every caller is FIRE-AND-FORGET (the capture hot path, the cut pass, the add route), so an
  // unhandled rejection here would take the whole rip server down over a recommendation vector.
  // Nothing about timbre is worth failing a capture for.
  catch (e) { console.error('  timbre offload failed:', e.message); return 0; }
}
async function offloadTimbreInner(songIds, force) {
  if (!CFG.timbreOffload) return 0;
  const ids = (Array.isArray(songIds) ? songIds : [songIds]).filter(Boolean);
  const entries = [];
  let held = 0;
  for (const id of ids) {
    const e = manifest[id];
    if (!e) continue;                                   // no audio yet — the on-capture hook covers it
    if (!force && !wantTimbre(e)) continue;             // already analysed at this version: NO-OP
    // LAYER 0: the PROVENANCE GATE. An analog song already measured from its raw album file
    // (vinyl-cut) must never be re-measured from the burned cut mp3 (s3-cut) — different bytes,
    // a calibration the parity gate has never compared, and fold-timbre's LWW would replace the
    // good row with it. Held even under `force`, which is about re-measuring the SAME audio.
    if (crossesTimbreProvenance(e, timbreDone.get(id))) { held += 1; continue; }
    const key = timbreKeyFor(e);
    if (key) entries.push([id, key, e.source]);
  }
  if (held) console.error(`  timbre: held ${held} song(s) whose vector came from different audio (provenance gate)`);
  if (!entries.length) return 0;
  const batches = buildTimbreBatches(entries, { size: CFG.timbreBatchSize, dedup: !force });
  let sent = 0;
  await Promise.all(batches.map(async (b) => {
    if (await dispatchSend(JSON.stringify(b), CFG.timbreJobsQueue)) sent += b.songs.length;
  }));
  if (sent) console.error(`  → offloaded timbre for ${sent} song(s) in ${batches.length} batch(es)`);
  return sent;
}

// BACKFILL timbre + the T3 BACKSTOP SWEEP. Idempotent and gated by wantTimbre, so it costs
// nothing when there is nothing to do. This runs on an interval INSIDE the rip server rather than
// as a launchd nightly precisely because the nightly that was supposed to do this has been a
// no-op since it was written — it needs a credential file the installer cannot create.
let timbreBackfillRunning = false;
// The durable result corpus, loaded once at boot and refreshed by reconcileTimbre(). The sweep
// filters against it as well as the manifest stamp, so a song measured before stamps existed —
// or measured locally after this process started — is never re-run in the cloud.
let timbreDone = new Map();
const timbreCandidates = () => Object.entries(manifest)
  .filter(([id, e]) => wantTimbre(e) && !timbreDone.has(id))
  .map(([id]) => id);

// Fold the durable corpus into the manifest as stamps. Without this the 15,489 vectors measured
// before the stamp existed read as outstanding forever: the sweep would enqueue 500 of them every
// 6 h (~66 h of pointless fleet spin-ups), /health would report a permanent 5,388-song backlog,
// and the staleness warning would fire nightly on a corpus that is in fact complete.
async function reconcileTimbre() {
  if (!CFG.timbreOffload) return { stamped: 0, failed: 0 };
  try {
    timbreDone = readResultRows(CFG.timbreResultsDir);
    // A row measured before a /rip-repair describes deleted audio — never a stamp for the re-rip.
    const dropped = dropPreRepairRows(timbreDone, repaired);
    if (dropped) console.error(`  timbre: ignoring ${dropped} pre-repair result row(s)`);
    if (!timbreDone.size) {
      console.error(`  ⚠ timbre: no result corpus at ${CFG.timbreResultsDir} — sweeping on manifest stamps alone`);
      return { stamped: 0, failed: 0 };
    }
    const r = reconcileTimbreStamps(manifest, timbreDone);
    if (r.stamped || r.failed) {
      if (!(await saveManifest())) { console.error('  ⚠ timbre reconcile: manifest save failed — will retry next sweep'); return r; }
      console.error(`  ✓ timbre reconcile: stamped ${r.stamped} already-measured song(s) `
        + `${JSON.stringify(r.bySrc)}${r.failed ? `, ${r.failed} permanently-unanalysable` : ''}`);
    }
    return r;
  } catch (e) { console.error('  timbre reconcile failed:', e.message); return { stamped: 0, failed: 0 }; }
}
async function backfillTimbre({ cap = Infinity } = {}) {
  const ids = timbreCandidates().slice(0, cap);
  if (!ids.length) return 0;
  console.error(`  backfill-timbre: enqueueing ${ids.length} un-analysed song(s)`);
  return offloadTimbre(ids);
}
function sweepTimbre() {
  if (timbreBackfillRunning || !CFG.timbreOffload) return;
  timbreBackfillRunning = true;
  // Reconcile FIRST: the local driver may have added rows since the last sweep, and re-running
  // them in the cloud costs money and (for analog) crosses provenance.
  reconcileTimbre()
    .then(() => backfillTimbre({ cap: 500 }))
    .catch((e) => console.error('  timbre sweep failed:', e.message))
    .finally(() => { timbreBackfillRunning = false; });
}

// STALENESS SIGNAL — the thing whose absence let the corpus freeze silently for 14 days. Surfaced
// on /health and logged when the backlog goes stale, so silence is never mistaken for health.
function logTimbreStaleness() {
  const h = timbreHealth(manifest);
  if (h.outstanding && h.oldestOutstandingAgeMs != null && h.oldestOutstandingAgeMs > 24 * 60 * 60_000) {
    console.error(`  ⚠ timbre backlog ${h.outstanding} song(s), oldest ${Math.round(h.oldestOutstandingAgeMs / 86400000)}d`);
  }
}

// Consume timbre results and stamp the manifest. Its own pump, NOT a branch of pumpStemResults:
// a timbre result posted to the stem results queue would set no `changed` flag, skip the
// durability guard, and be DELETED with nothing folded. Copies the GOOD half of that function —
// delete only after saveManifest() resolves true.
async function pumpTimbreResults() {
  if (!CFG.timbreOffload) return;
  try {
    const out = await aws(['sqs', 'receive-message', '--queue-url', CFG.timbreResultsQueue,
      '--max-number-of-messages', '10', '--wait-time-seconds', '20', '--visibility-timeout', '60', '--output', 'json']);
    const msgs = (JSON.parse(out || '{}').Messages) || [];
    for (const m of msgs) {
      try {
        const r = JSON.parse(m.Body);
        let changed = false; let ok = 0; let miss = 0;
        for (const song of r.songs || []) {
          const e = song && song.id && manifest[song.id];
          if (!e) { miss += 1; continue; }
          if (!song.ok || !song.key) continue;                  // failures stay un-stamped → re-swept
          e.timbre = song.key; e.timbreVersion = r.timbreVersion ?? TIMBRE_VERSION; e.timbreAt = Date.now();
          // RECORD WHICH AUDIO PRODUCED IT. A stamp that says only "analysed at v1" cannot answer
          // the question that matters later — raw album file or re-encoded cut? — and a corpus
          // whose provenance is unrecoverable is exactly the state this lane exists to avoid.
          // Never downgrade an existing higher-provenance stamp: the fold would hold the new row
          // anyway, and the manifest must not claim a swap the corpus refused.
          const kind = cloudKindFor(e);
          if (timbreSrcRank(kind) >= timbreSrcRank(e.timbreSrc)) e.timbreSrc = kind;
          clearRepairFlag(song.id, 'timbre');
          changed = true; ok += 1;
        }
        // A result whose songs are ALL unknown to this manifest must not be deleted with nothing
        // folded — the entry can be legitimately-and-briefly missing (a restart raced a rip's
        // save). Leave it for redelivery; queue retention bounds a truly stray result.
        if (!changed && miss) { console.error(`  ⚠ timbre result ${r.batchId} for ${miss} unknown song(s) — left on queue`); continue; }
        if (changed && !(await saveManifest())) {
          console.error(`  ⚠ manifest save failed after folding timbre ${r.batchId} — left on queue for redelivery`);
          continue;
        }
        if (ok) console.error(`  ✓ folded cloud timbre ${r.batchId}: ${ok} song(s) (${r.workerSeconds}s, ${r.instanceId || '?'})`);
        await aws(['sqs', 'delete-message', '--queue-url', CFG.timbreResultsQueue, '--receipt-handle', m.ReceiptHandle]);
      } catch (err) { console.error('  timbre-result fold error:', err.message); }
    }
  } catch (e) { logStemPumpErr('timbre-results', e); }
  setTimeout(pumpTimbreResults, 500);
}

// Drain the timbre dead-letter queue. A dead-lettered batch has no per-song job state to fail —
// it just needs to be VISIBLE, and left for the next sweep (the manifest was never stamped, so
// wantTimbre still returns true and the backstop re-enqueues it).
async function pumpTimbreDlq() {
  if (!CFG.timbreOffload) return;
  try {
    const out = await aws(['sqs', 'receive-message', '--queue-url', CFG.timbreDlqQueue,
      '--max-number-of-messages', '10', '--visibility-timeout', '30', '--output', 'json']);
    for (const m of (JSON.parse(out || '{}').Messages) || []) {
      try {
        const b = JSON.parse(m.Body);
        console.error(`  ✗ timbre batch dead-lettered ${b.batchId} (${(b.songs || []).length} song(s)) — will be re-swept`);
        await aws(['sqs', 'delete-message', '--queue-url', CFG.timbreDlqQueue, '--receipt-handle', m.ReceiptHandle]);
      } catch (err) { console.error('  timbre-dlq drain error:', err.message); }
    }
  } catch (e) { logStemPumpErr('timbre-dlq', e); }
  setTimeout(pumpTimbreDlq, 30_000);
}

// Fire-and-forget lyrics offload (modeled on offloadAnalysis): the worker transcribes the vocals
// stem and posts a result the results pump folds. No job object / inflight tracking / reap — the
// manifest is the only state, and a dropped job is caught by /backfill-lyrics.
//
// dedup:false rides along when the caller FORCES (/lyricsify force:true) or when the manifest's
// sidecar is version-STALE — otherwise the worker's existingLyrics skip would re-stamp the old
// sidecar as current-version without re-transcribing and the song could never be regenerated
// (the offloadStem dedup:!stale contract, mirrored).
async function offloadLyrics(songId, { force = false } = {}) {
  const e = manifest[songId];
  if (!e || !e.key) return;
  const stale = !!e.lyrics && (e.lyricsVersion ?? 0) < LYRICS_VERSION;
  if (repairFlag(songId, 'lyrics')) force = true;   // repaired: never reuse the partial's sidecar
  const body = { songId, srcKey: e.key, tasks: ['lyrics'] };
  if (force || stale) body.dedup = false;
  if (await dispatchSend(JSON.stringify(body)))
    console.error(`  → offloaded lyrics ${songId} to SQS${force || stale ? ' (dedup off)' : ''}`);
}
async function pumpAnalysis() {
  if (analyzing) return;
  const songId = analysisQ.shift();
  if (!songId) return;
  analyzing = true;
  try { await analyzeManifestSong(songId); } catch (e) { console.error('  analysis failed', songId, e.message); }
  analyzing = false;
  pumpAnalysis();
}
async function analyzeManifestSong(songId) {
  const e = manifest[songId];
  if (!e || !e.key) return;
  const audioBase = e.key.replace(/^rips\//, '').replace(/\.mp3$/, ''); // albumId (analog) | songId (digital)
  const withKey = e.source !== 'analog'; // analog plays the whole album → keep the catalog's per-song bpm/key
  const local = join(CFG.tmp, `${audioBase}.dl.mp3`);
  try { await aws(['s3', 'cp', `s3://${CFG.bucket}/${e.key}`, local]); } catch { return; }
  console.error(`  analyzing ${audioBase} (key=${withKey})…`);
  // Digital: the file IS the song, so compute the beat grid in the SAME pass (no 2nd download).
  // Analog: the shared album side is the wrong timeline for the grid — it runs on the per-song
  // cut below, so the beat grid is skipped here.
  const a = await analyzeAudio({ file: local, songId: audioBase, bucket: CFG.bucket, region: CFG.region, profile: CFG.profile, tmp: CFG.tmp, withKey, withBeatgrid: withKey });
  try { rmSync(local); } catch { /* ignore */ }
  // apply to every manifest entry that shares this audio file
  for (const ent of Object.values(manifest)) {
    if (ent.key !== e.key) continue;
    if (a.waveform) ent.waveform = a.waveform;
    if (withKey) { ent.bpm = a.bpm; ent.musicalKey = a.musicalKey; ent.camelot = a.camelot; if (a.durationSec) ent.durationMs = Math.round(a.durationSec * 1000); }
    if (a.beatgrid) applyBeatgrid(ent, a);
    ent.analyzed = true;
  }
  await saveManifest();
  console.error(`  ✓ analyzed ${audioBase}: bpm=${a.bpm} key=${a.musicalKey} wave=${!!a.waveform} grid=${a.beatgrid ? a.beatgrid.beatGridBpm : '-'}`);
  // Analog: grid the per-song CUT (cut-relative downbeat == the burned file the deck opens), not
  // the shared album side. Couples to /backfill-cuts (no cut yet → skipped, re-run after cuts).
  if (e.source === 'analog' && e.cutKey) {
    try { if (await analyzeBeatgridForSong(songId)) { await saveManifest(); console.error(`  ✓ beatgrid ${songId} (cut)`); } }
    catch (err) { console.error('  beatgrid failed', songId, err.message); }
  }
  // ITEM 10: a cloud (digital) rip just got analyzed → fold its bpm/key/length into the
  // public analog catalog (debounced, in-process, never deploys). Analog rips keep the
  // catalog's per-song values, so they don't trigger a fold.
  if (withKey && isCloudAnalogEntry(songId)) requestPublicFold();
}

// Write a beat-grid result onto a manifest entry: the scalars the app reads directly + the lazy
// sidecar key + the analysisVersion stamp that makes /backfill-beatgrids idempotent/resumable.
function applyBeatgrid(e, a) {
  if (!a || !a.beatgrid) return false;
  const g = a.beatgrid;
  e.firstBeatMs = g.firstBeatMs; e.firstDownbeatMs = g.firstDownbeatMs;
  e.beatGridBpm = g.beatGridBpm; e.beatsPerBar = g.beatsPerBar;
  e.tempoConfidence = g.tempoConfidence; e.tempoVar = g.tempoVar; e.steady = g.steady;
  if (a.beatgridKey) e.beatgrid = a.beatgridKey;
  e.analysisVersion = ANALYSIS_VERSION;
  return true;
}

// Run the beat grid for ONE song on the burned file the deck opens (digital → its mp3; analog →
// its per-song cut), writing the scalars + sidecar key + analysisVersion onto its entry. Returns
// true on success. No-op for an analog song with no cut yet (needs /backfill-cuts first).
async function analyzeBeatgridForSong(songId) {
  const e = manifest[songId];
  if (!e) return false;
  const gridKey = e.source === 'analog' ? e.cutKey : e.key;
  if (!gridKey) return false;
  const local = join(CFG.tmp, `${songId}.grid.mp3`);
  try { await aws(['s3', 'cp', `s3://${CFG.bucket}/${gridKey}`, local]); } catch { return false; }
  try {
    const a = await analyzeAudio({ file: local, songId, bucket: CFG.bucket, region: CFG.region,
      profile: CFG.profile, tmp: CFG.tmp, withKey: false, withWaveform: false, withBeatgrid: true });
    return applyBeatgrid(e, a);
  } finally { try { rmSync(local); } catch { /* ignore */ } }
}

// BACKFILL: compute a beat grid for every already-ripped song that lacks a current one
// (analysisVersion < ANALYSIS_VERSION). Digital → its mp3; analog → its per-song cut (analog
// without a cut yet is skipped — run /backfill-cuts first). Mirrors backfillCuts: single-flight
// via `backfillRunning`, shares the in-memory `manifest` (so a concurrent rip's save can't drop
// the grids), saves periodically, and is resumable — a restart re-scans and skips done entries.
async function backfillBeatgrids() {
  const label = 'backfill-beatgrids';
  const eligible = (e) => (e.source === 'digital' && e.key) || (e.source === 'analog' && e.cutKey);
  const want = (e) => eligible(e) && (e.analysisVersion ?? 0) < ANALYSIS_VERSION;
  const ids = Object.entries(manifest).filter(([, e]) => want(e)).map(([id]) => id);
  let done = 0, failed = 0, skipped = 0;
  console.error(`  ${label}: ${ids.length} songs need a beat grid (version < ${ANALYSIS_VERSION})`);
  for (const songId of ids) {
    if (!want(manifest[songId] || {})) continue;     // a concurrent rip may have just done it
    try {
      if (await analyzeBeatgridForSong(songId)) {
        done++;
        if (done % 5 === 0) { await saveManifest(); console.error(`  ${label}: ${done}/${ids.length}`); }
      } else { skipped++; }
    } catch (err) { failed++; console.error(`  ${label} failed ${songId}: ${err.message}`); }
  }
  await saveManifest();
  console.error(`  ${label} DONE: ${done} gridded, ${failed} failed, ${skipped} skipped`);
}
function resumeAnalysis() {
  const seen = new Set();
  let n = 0;
  for (const [songId, e] of Object.entries(manifest)) {
    if (e.analyzed || seen.has(e.key)) continue;
    seen.add(e.key); enqueueAnalysis(songId); n++;
  }
  if (n) console.error(`  queued ${n} pending analysis job(s)`);
}

// ================= Stemify: Demucs stem separation queue =================
// On-demand, PER-SONG (analog ⇒ the per-song cut, never the album side). A SEPARATE
// concurrency-1 queue (Demucs is minutes/song) that DEFERS while a real-time capture runs,
// with a durable per-songId intent (user intent isn't re-derivable from the manifest), an
// async-spawn child the watchdog/cancel can group-kill, and an attempt cap for poison inputs.
// Mirrors the rip queue's durability + the analysis queue's off-critical-path shape.
// CUSTOM (uploaded-audio) stem jobs — the Demuxer's "stem ANY audio" path. The app STREAMS
// the device-local file (imported audio / studio sample / loop / instrumental) to
// /stemify-custom; Demucs runs here and the 4 stems upload to the public bucket under
// `rips/stems/<id>/` exactly like song stems — but NOTHING is stamped into the manifest
// (custom ids aren't songs; the S3 keys ride the JOB, see jobView). One shot, no durable
// want (a crashed upload is simply re-sent by the app). STRICT id shape — these ids become
// S3 key path segments and a tmp filename, so no dot/slash can ever ride through
// (the amrec_ ADHOC_ID doctrine; hyphens allowed — studio ids carry UUIDs).
const CUSTOM_STEM_ID = /^(?:dmx|smp|lp|ptn|tk|slc)_[A-Za-z0-9-]+$/;
const customStemSrc = new Map();      // id -> uploaded local file (deleted after the run)
const CUSTOM_STEM_MAX_BYTES = 512 * 1024 * 1024;   // generous: lossless captures upload too

/// Stream a request body to `dest`, rejecting past `maxBytes` (never buffer audio in RAM).
function readBodyToFile(req, dest, maxBytes) {
  return new Promise((resolve, reject) => {
    const out = createWriteStream(dest);
    let bytes = 0;
    req.on('data', (c) => {
      bytes += c.length;
      if (bytes > maxBytes) { req.destroy(); out.destroy(); reject(new Error(`body over ${maxBytes} bytes`)); }
    });
    req.pipe(out);
    out.on('finish', () => resolve(bytes));
    out.on('error', reject);
    req.on('error', reject);
  });
}

const stemQ = [];                     // songIds queued for separation
let stemming = false;                 // conc-1 guard
const stemInflight = new Map();       // songId -> stemJobId (ALWAYS per-songId)
let activeStemJobId = null;
const activeStemChild = { p: null };  // the live demucs child (registered by separateStems)
const stemAttempts = new Map();       // songId -> int (max-attempt cap; poison-input guard)
const STEM_MAX_ATTEMPTS = 3;

const STEM_WANT_DIR = join(CFG.tmp, 'stem-queue'); // durable intent (mirror QUEUE_DIR)
mkdirSync(STEM_WANT_DIR, { recursive: true });
const stemWantFile = (songId) => join(STEM_WANT_DIR, `${songId}.json`);
const wantStem = (songId) => existsSync(stemWantFile(songId));
function persistStemWant(songId, job) {
  try { writeFileSync(stemWantFile(songId), JSON.stringify(
    { songId, jobId: job.jobId, ripFromCloud: !!job.ripFromCloud, createdAt: job.createdAt })); } catch { /* ignore */ }
}
function clearStemWant(songId) { try { rmSync(stemWantFile(songId)); } catch { /* not present */ } }
function killActiveStemChild() {       // mirror killActiveChild
  const p = activeStemChild.p; if (!p) return;
  try { process.kill(-p.pid, 'SIGKILL'); } catch { try { p.kill('SIGKILL'); } catch { /* already gone */ } }
}

// Write the stem result onto a manifest entry (additive — only after all 4 stems uploaded).
function applyStems(e, r) {
  if (!r || !r.ok || !r.stems) return false;
  e.stems = r.stems;                       // {vocals,drums,bass,other} S3 keys
  e.stemModel = r.model || CFG.demucsModel; // == STEMS_MODEL
  e.stemVersion = STEMS_VERSION;
  e.stemFormat = r.format || CFG.stemFormat;
  e.stemmedAt = Date.now();
  if (r.stemBytes) e.stemBytes = r.stemBytes;
  return true;
}
// Re-stem predicate (consumed by /backfill-stems + resumeStems). An analog song needs its
// per-song cut first (not eligible until cutKey exists). Stale = old version OR a model swap.
const stemEligible = (e) => (e.source === 'digital' && e.key) || (e.source === 'analog' && e.cutKey);
const wantStems = (e) => stemEligible(e) && ((e.stemVersion ?? 0) < STEMS_VERSION || e.stemModel !== CFG.demucsModel);

// Source-state classification for the rip/cut→stem dependency chain.
function stemSourceReady(e) { return !!e && (e.source === 'analog' ? !!e.cutKey : !!e.key); }
function hasCutBoundaries(songId, e) { // analog: a per-song cut is derivable (startMs + a duration)
  if (!e || e.source !== 'analog') return false;
  const s = songById.get(songId);
  const startMs = s?.pointer?.startMs ?? e.startMs;
  return startMs != null && cutDurationMs(s, e) != null;
}
function cutPending(songId, e) { return e?.source === 'analog' && !e.cutKey && hasCutBoundaries(songId, e); }
function cutImpossible(songId, e) { return e?.source === 'analog' && !e.cutKey && !hasCutBoundaries(songId, e); }

// Kick the existing per-song-cut backfill (single-flight) so a cutPending analog song gains
// its cut; backfillCuts calls kickWantedStem per cut written, completing the cut→stem chain.
function kickBackfillCuts() {
  if (!backfillRunning) { backfillRunning = true; backfillCuts().finally(() => { backfillRunning = false; }); }
}

// status: 'unknown'|'ready'|'inflight'|'queued'|'ripping'|'needsCut'|'ineligible'
function acceptStem(songId, ripFromCloud = false) {
  // findSongOrVariant: a stem request for a VARIANT id works before any rip exists
  // (the synthesized row lets the not-ripped → acceptRip fallthrough enqueue it).
  const song = songId && findSongOrVariant(songId);
  const e = songId ? manifest[songId] : undefined;
  // AD-HOC stem: a completed Discover/recognizer rip's synthesized row is evicted at
  // rip-terminal (runJob), so a later /stemify for the amrec_ id used to 404 even though
  // the manifest — authoritative for a successful rip — has the audio. The stem chain
  // only needs the manifest entry (stemManifestSong; digital entries always carry `key`,
  // so stemSourceReady passes and the acceptRip fallthrough is unreachable). With no
  // manifest entry there's nothing to re-rip from (the descriptor died with the row) —
  // that stays 'unknown'.
  if (!song && !(e && ADHOC_ID.test(songId || ''))) return { job: null, status: 'unknown' };
  if (e && (e.stemVersion ?? 0) >= STEMS_VERSION && e.stemModel === CFG.demucsModel)
    return { job: null, status: 'ready' };                       // idempotent skip (mandatory)
  if (e && cutImpossible(songId, e)) { clearStemWant(songId); return { job: null, status: 'ineligible' }; }
  const existingId = stemInflight.get(songId);
  if (existingId && jobs.has(existingId)) return { job: jobs.get(existingId), status: 'inflight' };

  const job = { jobId: randomUUID(), songId, kind: 'stem', phase: 'queued', createdAt: Date.now(), ripFromCloud: !!ripFromCloud };
  jobs.set(job.jobId, job);
  stemInflight.set(songId, job.jobId);
  persistStemWant(songId, job);
  setPhase(job, 'queued');

  if (stemSourceReady(e)) { enqueueStem(songId); return { job, status: 'queued' }; }
  if (e && cutPending(songId, e)) {                               // ripped, boundaries exist, no cut yet
    kickBackfillCuts();                                          // auto-kick cuts; chain resumes via hook
    setPhase(job, 'queued', { message: 'cutting before stemming' });
    return { job, status: 'needsCut' };
  }
  acceptRip(songId, ripFromCloud);                               // not ripped → rip first (idempotent)
  setPhase(job, 'ripping', { message: 'ripping before stemming' });
  return { job, status: 'ripping' };
}

function enqueueStem(songId) {
  if (!stemInflight.has(songId)) return;
  if (CFG.stemOffload && !customStemSrc.has(songId)) { offloadStem(songId); return; } // manifest song → cloud
  if (!stemQ.includes(songId)) stemQ.push(songId);                                     // uploaded custom audio → local demucs
  pumpStems();
}

// Offload a manifest song's separation to the SQS jobs queue (cloud stem workers). The worker
// posts its result to the results queue; pumpStemResults folds it into the manifest. The send is
// cheap and non-blocking, so — unlike the local demucs path — there is NO realtimeCaptureActive
// gate: decoupling stems from the capture rig is the entire point.
async function offloadStem(songId) {
  const job = jobs.get(stemInflight.get(songId));
  if (job?.canceled) return;
  const e = manifest[songId];
  const srcKey = e && (e.source === 'analog' ? e.cutKey : e.key);   // analog audio is the per-song CUT
  if (!srcKey) { if (job && job.phase !== 'error') setPhase(job, 'error', { error: 'no source audio to stem' }); return; }
  // Force a re-separation (bypass the worker's skip-if-exists dedup) when the manifest already has
  // stems of a STALE model/version — else the worker would re-stamp the new model name onto the OLD
  // model's audio. A fresh song has no stems, so dedup:true is harmless there.
  const stale = !!(e.stems && ((e.stemVersion ?? 0) < STEMS_VERSION || e.stemModel !== CFG.demucsModel));
  // A REPAIRED song (POST /rip-repair) also forces: its old stems were computed from a partial
  // capture, and a straggler upload must never be "deduped" back onto the fresh rip.
  const force = stale || repairFlag(songId, 'stems');
  if (await dispatchSend(JSON.stringify({ songId, srcKey, tasks: ['stems'], dedup: !force }))) {
    if (job) { job.offloadedAt = Date.now(); if (job.phase !== 'error') setPhase(job, 'stemming', { message: 'separating stems (cloud)' }); }
    console.error(`  → offloaded stem ${songId} (${srcKey}) to SQS`);
  } else if (job && job.phase !== 'error') {
    setPhase(job, 'error', { error: 'stem enqueue failed' });   // keep the want; resumeStems / a re-request retries
  }
}

// Tombstone: a song whose stem was canceled after it was offloaded. pumpStemResults consults this
// so a late cloud result doesn't silently re-stamp (and "un-cancel") the manifest.
const stemCanceled = new Set();
// Throttled logging for the pump receive loops so a persistent SQS/IAM misconfig is visible
// without spamming (the loops otherwise fast-fail + reschedule every ~500ms).
let lastPumpErrLog = 0;
function logStemPumpErr(which, e) {
  const now = Date.now();
  if (now - lastPumpErrLog > 30_000) { lastPumpErrLog = now; console.error(`  stem-${which} pump receive error: ${e.message}`); }
}
// Reap offloaded jobs stuck in 'stemming' (e.g. the autoscaler/fleet never picked the job up so it
// never reaches the DLQ). Generous deadline; a late worker result can still re-stamp the manifest.
const STEM_OFFLOAD_STALE_MS = 60 * 60_000;
function reapStaleOffloadStems() {
  if (!CFG.stemOffload) return;
  const now = Date.now();
  for (const [songId, jobId] of stemInflight) {
    const job = jobs.get(jobId);
    if (job && job.kind === 'stem' && job.offloadedAt && job.phase === 'stemming' && now - job.offloadedAt > STEM_OFFLOAD_STALE_MS) {
      setPhase(job, 'error', { error: 'stem timed out (no worker result)' });
      stemInflight.delete(songId); stemAttempts.delete(songId); clearStemWant(songId);
      console.error(`  ✗ reaped stale offloaded stem ${songId}`);
    }
  }
}

// Never start a stem while a real-time digital/cloud capture is in flight (CPU/RAM/thermal
// contention with a latency-sensitive capture). A fast analog transcode is not gated harder
// than the existing single rip queue already serializes. The rip pump re-pumps stems on drain.
function realtimeCaptureActive() {
  return captureSlots.some((slot) => {
    const job = slot.busy && jobs.get(slot.jobId);
    if (!job) return false;
    const song = songById.get(job.songId);
    const analog = song && song.sourceType === 'analog' && !job.preferCloud;
    return !analog;                                              // a real-time worker capture is running (on any slot)
  });
}

async function pumpStems() {
  if (stemming) return;
  if (realtimeCaptureActive()) return;                           // defer; rip-completion re-pumps
  const songId = stemQ.shift();
  if (!songId) return;
  stemming = true;
  activeStemJobId = stemInflight.get(songId);
  let timer;
  try {
    const watchdog = new Promise((_, rej) => {
      timer = setTimeout(() => { killActiveStemChild(); rej(new Error('stem watchdog timeout')); },
        CFG.stemDeadlineMs + 30_000);                            // > the lib budget; never fights it
      timer.unref?.();
    });
    await Promise.race([
      customStemSrc.has(songId) ? stemCustomAudio(songId) : stemManifestSong(songId),
      watchdog]);
  } catch (e) {
    const n = (stemAttempts.get(songId) || 0) + 1;
    stemAttempts.set(songId, n);
    const job = jobs.get(activeStemJobId);
    if (n >= STEM_MAX_ATTEMPTS) {                                // poison input: stop re-attempting
      if (job && job.phase !== 'error') setPhase(job, 'error', { error: `failed ${n}× — giving up` });
      clearStemWant(songId);
    } else if (job && job.phase !== 'error') setPhase(job, 'error', { error: e.message }); // keep the want
  } finally {
    clearTimeout(timer);
    stemInflight.delete(songId); activeStemChild.p = null; activeStemJobId = null; stemming = false;
    pumpStems();
  }
}

async function stemManifestSong(songId) {
  const e = manifest[songId];
  if (!e) { clearStemWant(songId); return; }
  if ((e.stemVersion ?? 0) >= STEMS_VERSION && e.stemModel === CFG.demucsModel) {
    clearStemWant(songId); finishStem(songId); return;           // a concurrent backfill won
  }
  const srcKey = e.source === 'analog' ? e.cutKey : e.key;       // mirror analyzeBeatgridForSong
  if (!srcKey) {                                                 // analog, no cut yet
    if (cutImpossible(songId, e)) { clearStemWant(songId); setIneligible(songId); }
    return;                                                      // cutPending: keep want; /backfill-cuts chain re-drives
  }
  const job = jobs.get(stemInflight.get(songId));
  if (job?.canceled) return;
  if (job) setPhase(job, 'stemming', { message: 'separating stems' });

  const local = join(CFG.tmp, `${songId}.stem.mp3`);            // download to CFG.tmp (no ~/Downloads TCC)
  try { await aws(['s3', 'cp', `s3://${CFG.bucket}/${srcKey}`, local]); }
  catch { throw new Error('source download failed'); }
  try {
    const r = await separateStems({                             // async spawn; registers activeStemChild
      file: local, songId, bucket: CFG.bucket, region: CFG.region, profile: CFG.profile,
      model: CFG.demucsModel, runtime: CFG.demucsRuntime, device: CFG.demucsDevice,
      image: CFG.stemImage, format: CFG.stemFormat, bitrate: CFG.stemBitrate,
      tmp: CFG.tmp, child: activeStemChild,
    });
    if (job?.canceled || job?.phase === 'error') return;        // orphaned-continuation guard
    if (!r.ok) throw new Error('demucs failed');
    applyStems(e, r);                                           // ADDITIVE write — only AFTER all 4 uploaded
    await saveManifest();                                       // stamp = source of truth; partials orphan harmlessly
    stemAttempts.delete(songId); clearStemWant(songId); finishStem(songId);
    console.error(`  ✓ stemmed ${songId} (${r.model}, ${r.stemBytes || '?'} bytes)`);
  } finally { try { rmSync(local); } catch { /* ignore */ } }
}

// Separate an UPLOADED custom-audio file (see CUSTOM_STEM_ID). Mirrors stemManifestSong
// minus the manifest: the source is the uploaded temp file (no S3 download), and on success
// the stem keys ride the JOB — nothing is stamped anywhere. One shot: the upload is deleted
// win or lose (a failure surfaces on the job; the app re-uploads to retry).
async function stemCustomAudio(id) {
  const job = jobs.get(stemInflight.get(id));
  const local = customStemSrc.get(id);
  try {
    if (!local || !existsSync(local)) { if (job) setPhase(job, 'error', { error: 'uploaded audio missing' }); return; }
    if (job?.canceled) return;
    if (job) setPhase(job, 'stemming', { message: 'separating stems' });
    const r = await separateStems({                               // async spawn; watchdog-killable
      file: local, songId: id, bucket: CFG.bucket, region: CFG.region, profile: CFG.profile,
      model: CFG.demucsModel, runtime: CFG.demucsRuntime, device: CFG.demucsDevice,
      image: CFG.stemImage, format: CFG.stemFormat, bitrate: CFG.stemBitrate,
      tmp: CFG.tmp, child: activeStemChild,
    });
    if (job?.canceled || job?.phase === 'error') return;          // orphaned-continuation guard
    if (!r.ok) throw new Error('demucs failed');
    stemAttempts.delete(id);
    if (job) {
      job.stems = r.stems;                                        // rides jobView (no manifest entry)
      job.stemFormat = r.format || CFG.stemFormat;
      setPhase(job, 'ready', { message: 'stems ready' });
    }
    console.error(`  ✓ stemmed custom ${id} (${r.model}, ${r.stemBytes || '?'} bytes)`);
  } finally {
    customStemSrc.delete(id);
    if (local) { try { rmSync(local); } catch { /* ignore */ } }
  }
}

function finishStem(songId) {
  const job = jobs.get(stemInflight.get(songId)); if (job) setPhase(job, 'ready', { message: 'stems ready' });
}
function setIneligible(songId) {
  const job = jobs.get(stemInflight.get(songId)); if (job) setPhase(job, 'ineligible', { error: 'no per-song cut — cannot stem' });
}

// Rip→stem / cut→stem chaining: stems must NOT auto-run for every rip (Demucs is heavy), so
// gate on the durable wantStem set. Called from the rip/cut completion hooks.
function kickWantedStem(songId) {
  if (!wantStem(songId)) return;
  if (stemInflight.has(songId)) enqueueStem(songId); else acceptStem(songId);
}
// Terminal rip failure for a song a stem is waiting on → fail the dependent stem (don't loop).
function failDependentStem(songId, why) {
  if (!wantStem(songId)) return;
  const job = jobs.get(stemInflight.get(songId));
  if (job && job.phase !== 'error') setPhase(job, 'error', { error: why });
  stemInflight.delete(songId); stemAttempts.delete(songId); clearStemWant(songId);
}

// Cancel one song's stem (POST /stemify-cancel): tear down the chained rip too, kill a live child.
function cancelStemOne(songId, canceledAlbums) {
  const song = songId && songById.get(songId); if (!song) return 'notFound';
  const e = manifest[songId];
  if (e && (e.stemVersion ?? 0) >= STEMS_VERSION && e.stemModel === CFG.demucsModel) return 'alreadyDone';
  cancelOne(songId, canceledAlbums);                            // tears down a chained rip (idempotent)
  const jobId = stemInflight.get(songId);
  if (!jobId || !jobs.has(jobId)) { clearStemWant(songId); return 'notFound'; }
  const job = jobs.get(jobId);
  if (activeStemJobId === jobId) { job.canceled = true; killActiveStemChild(); } // kill the live child
  const qi = stemQ.indexOf(songId); if (qi >= 0) stemQ.splice(qi, 1);
  if (job.offloadedAt) stemCanceled.add(songId);                 // a late cloud result must not re-stamp
  stemInflight.delete(songId); stemAttempts.delete(songId); clearStemWant(songId);
  setPhase(job, 'error', { error: 'canceled' });
  return 'canceled';
}

// BACKFILL: re-stem stale entries (version OR model mismatch). Seeds the durable queue (via
// acceptStem) so each separation gets the conc-1 watchdog + durable-resume protection. Single-
// flight via stemBackfillRunning (NOT the shared backfillRunning). Candidate-capped at the
// router so it can never silently kick a full-corpus run.
let stemBackfillRunning = false;
async function backfillStems() {
  const ids = Object.entries(manifest).filter(([, e]) => wantStems(e)).map(([id]) => id);
  console.error(`  backfill-stems: enqueueing ${ids.length} stale song(s)`);
  for (const id of ids) { if (wantStems(manifest[id] || {})) acceptStem(id); } // idempotent; drains via pumpStems
}

// BACKFILL analysis: a DIGITAL ripped song that has no bpm yet — never analyzed, OR "analyzed"
// while the local Docker was down (analyzeManifestSong stamps analyzed=true even on a null bpm).
// enqueueAnalysis offloads each to the cloud workers (or runs locally if offload is off). Analog
// keeps the catalog's per-song bpm/key, so it's excluded.
const wantAnalysis = (e) => e.source === 'digital' && !!e.key && (!e.analyzed || e.bpm == null);
let analysisBackfillRunning = false;
async function backfillAnalysis() {
  const ids = Object.entries(manifest).filter(([, e]) => wantAnalysis(e)).map(([id]) => id);
  console.error(`  backfill-analysis: enqueueing ${ids.length} un-analyzed digital song(s)`);
  for (const id of ids) { if (wantAnalysis(manifest[id] || {})) enqueueAnalysis(id); }
}

// BACKFILL lyrics: a song that HAS a vocals stem but no (or a stale) timed-lyrics sidecar. Gated on
// e.stems.vocals — lyrics is downstream of stems, so a song must be stemmed first (/stemify). Any
// songId (digital or analog cut) qualifies once it has vocals. offloadLyrics fires each to the cloud.
const wantLyrics = (e) => !!(e.stems && e.stems.vocals) && (!e.lyrics || (e.lyricsVersion ?? 0) < LYRICS_VERSION);
let lyricsBackfillRunning = false;
async function backfillLyrics() {
  const ids = Object.entries(manifest).filter(([, e]) => wantLyrics(e)).map(([id]) => id);
  console.error(`  backfill-lyrics: enqueueing ${ids.length} stemmed song(s) without fresh lyrics`);
  for (const id of ids) { if (wantLyrics(manifest[id] || {})) offloadLyrics(id); }
}

// Resume durable stem intents after a restart (read the intent dir, NOT the manifest). A fresh
// process has an empty stemInflight, so acceptStem re-enqueues / re-rips / re-cuts as needed.
function resumeStems() {
  let files = [];
  try { files = readdirSync(STEM_WANT_DIR).filter((f) => f.endsWith('.json')); } catch { return; }
  let n = 0;
  for (const f of files) {
    const songId = f.replace(/\.json$/, '');
    const e = manifest[songId];
    if (e && (e.stemVersion ?? 0) >= STEMS_VERSION && e.stemModel === CFG.demucsModel) { clearStemWant(songId); continue; }
    if (!songById.get(songId)) { clearStemWant(songId); continue; }
    let ripFromCloud = false;
    try { ripFromCloud = !!JSON.parse(readFileSync(stemWantFile(songId), 'utf8')).ripFromCloud; } catch { /* ignore */ }
    const r = acceptStem(songId, ripFromCloud);
    if (r.status !== 'unknown' && r.status !== 'ineligible') n++;
  }
  if (n) console.error(`  resumed ${n} pending stem job(s)`);
}

// Consume worker results from the SQS results queue and fold them into the manifest (the same
// stamp applyStems writes). Long-polls (20s) so it's cheap when idle; self-reschedules. Idempotent:
// a duplicate result just re-stamps the same S3 keys. Survives restarts — a result for a song whose
// in-memory job died with a previous process still stamps the manifest (finishStem no-ops).
async function pumpStemResults() {
  // Any offload family keeps the fold alive: lyrics/analysis results must fold even when the
  // stems path is reverted to local (POCKETDJ_STEM_OFFLOAD=0) — else queued cloud results rot
  // in the results queue and the manifest never learns about them.
  if (!CFG.stemOffload && !CFG.analysisOffload && !CFG.lyricsOffload) return;
  try {
    const out = await aws(['sqs', 'receive-message', '--queue-url', CFG.stemResultsQueue,
      '--max-number-of-messages', '10', '--wait-time-seconds', '20', '--visibility-timeout', '60', '--output', 'json']);
    const msgs = (JSON.parse(out || '{}').Messages) || [];
    for (const m of msgs) {
      try {
        const r = JSON.parse(m.Body);
        const e = r.songId && manifest[r.songId];
        // A DERIVED-ARTIFACT result (stems/lyrics/analysis uploaded to S3) for a song this
        // process's manifest doesn't know must NOT be deleted-with-nothing-folded — that
        // permanently orphans the S3 artifacts (the exact sng_2ab1d3de5692/sng_3be2079ad5e3/
        // sng_9fdce3817845 incident: complete stems on S3, no manifest stamp, invisible to the
        // app). The entry can be missing legitimately-and-briefly: a restart raced the rip's
        // saveManifest, or loadManifest fell back to {}. Leave the message invisible; the
        // visibility timeout redelivers it once the entry exists, and queue retention bounds
        // a truly-stray result.
        if (!e && r.songId && r.ok !== false && (r.stems || r.lyrics || r.analysis)) {
          console.error(`  ⚠ result for unknown song ${r.songId} — left on queue for redelivery`);
          continue;
        }
        const ok = e && r.ok !== false;
        // STEMS: only stamp on a genuine success for a known, NOT-canceled song. finishStem +
        // state-clear gate on the SAME condition so a failed/stray/canceled result can't flip a
        // job to 'ready' or drop a want with nothing folded.
        const stemsOk = !!(ok && r.stems && !stemCanceled.has(r.songId));
        let changed = false;
        if (stemsOk) {
          e.stems = r.stems; e.stemModel = r.stemModel || CFG.demucsModel;
          e.stemVersion = r.stemVersion ?? STEMS_VERSION; e.stemFormat = r.stemFormat || CFG.stemFormat;
          e.stemmedAt = r.stemmedAt || Date.now(); if (r.stemBytes) e.stemBytes = r.stemBytes;
          changed = true;
          console.error(`  ✓ folded cloud stems ${r.songId} (${e.stemModel}${r.deduped ? ', dedup' : ''}, ${r.stemBytes || '?'} bytes)`);
        }
        // ANALYSIS (digital): fold bpm/key/camelot/length/waveform + beat grid, mirroring the local
        // analyzeManifestSong stamp via applyBeatgrid.
        if (ok && r.analysis) {
          const a = r.analysis;
          if (a.waveform) e.waveform = a.waveform;
          if (a.bpm != null) e.bpm = a.bpm;
          if (a.musicalKey != null) e.musicalKey = a.musicalKey;
          if (a.camelot != null) e.camelot = a.camelot;
          if (a.durationSec) e.durationMs = Math.round(a.durationSec * 1000);
          if (a.beatgrid) applyBeatgrid(e, { beatgrid: a.beatgrid, beatgridKey: a.beatgridKey });
          e.analyzed = true;
          changed = true;
          console.error(`  ✓ folded cloud analysis ${r.songId} (bpm=${a.bpm} key=${a.musicalKey} grid=${a.beatgrid ? a.beatgrid.beatGridBpm : '-'})`);
          if (isCloudAnalogEntry(r.songId)) requestPublicFold();   // ITEM 10: fold cloud bpm/key into public catalog
        }
        // LYRICS: fold the timed-word sidecar KEY + model/version (words live in the S3 sidecar,
        // not the SQS result). Independent of the stems state-clear below. A worker DEDUP
        // result carries no model — keep the previously-folded one (idempotent re-fold).
        if (ok && r.lyrics && r.lyrics.lyrics) {
          e.lyrics = r.lyrics.lyrics;
          e.lyricsModel = r.lyrics.lyricsModel ?? e.lyricsModel;
          e.lyricsVersion = r.lyrics.lyricsVersion ?? e.lyricsVersion ?? LYRICS_VERSION;
          e.lyricsAt = Date.now();
          changed = true;
          console.error(`  ✓ folded cloud lyrics ${r.songId} (${e.lyricsModel || '?'}${r.lyrics.deduped ? ', dedup' : ''})`);
        }
        // Stems-fold auto-chase, AFTER the lyrics fold: a combined ['stems','lyrics'] result
        // (or an SQS redelivery) must see its OWN lyrics stamp before wantLyrics decides —
        // else every combined result would enqueue a guaranteed-redundant lyrics job.
        if (stemsOk && CFG.lyricsOffload && wantLyrics(e)) offloadLyrics(r.songId);
        // The message may only be deleted once the fold is DURABLE. saveManifest swallows
        // its own errors (resolves false); deleting on a failed save left the stamp
        // in-memory-only, and a crash before the next successful save lost it forever
        // (stems on S3, manifest never learns). Leave the message for redelivery instead —
        // the fold is idempotent, so a re-stamp is harmless.
        if (changed && !(await saveManifest())) {
          console.error(`  ⚠ manifest save failed after folding ${r.songId} — left on queue for redelivery`);
          continue;
        }
        if (r.stems && r.songId) stemCanceled.delete(r.songId);   // a STEM result clears its OWN cancel tombstone (analysis results don't)
        if (stemsOk) { stemAttempts.delete(r.songId); clearStemWant(r.songId); finishStem(r.songId); stemInflight.delete(r.songId); }
        // A repaired song's lane is satisfied once a FRESH (non-dedup) result folds.
        if (stemsOk && !r.deduped) clearRepairFlag(r.songId, 'stems');
        if (ok && r.lyrics && r.lyrics.lyrics && !r.lyrics.deduped) clearRepairFlag(r.songId, 'lyrics');
        await aws(['sqs', 'delete-message', '--queue-url', CFG.stemResultsQueue, '--receipt-handle', m.ReceiptHandle]);
      } catch (err) { console.error('  stem-result fold error:', err.message); }
    }
  } catch (e) { logStemPumpErr('results', e); }
  setTimeout(pumpStemResults, 500);
}

// Drain the dead-letter queue: a job that failed maxReceiveCount times never posts a result, so
// mark the dependent stem job errored and release its durable want (don't leave it 'stemming' forever).
async function pumpStemDlq() {
  if (!CFG.stemOffload) return;
  try {
    const out = await aws(['sqs', 'receive-message', '--queue-url', CFG.stemDlqQueue,
      '--max-number-of-messages', '10', '--visibility-timeout', '30', '--output', 'json']);
    const msgs = (JSON.parse(out || '{}').Messages) || [];
    for (const m of msgs) {
      try {
        const b = JSON.parse(m.Body); const songId = b.songId;
        const tasks = Array.isArray(b.tasks) && b.tasks.length ? b.tasks : ['stems'];
        if (tasks.includes('stems') && songId) {           // only a STEM dead-letter fails the stem job + want
          const job = jobs.get(stemInflight.get(songId));
          if (job && job.phase !== 'error') setPhase(job, 'error', { error: 'stem failed (dead-letter)' });
          stemInflight.delete(songId); stemAttempts.delete(songId); clearStemWant(songId);
          console.error(`  ✗ stem dead-lettered ${songId}`);
        } else { console.error(`  ✗ analysis dead-lettered ${songId}`); }  // no stem state to touch
        await aws(['sqs', 'delete-message', '--queue-url', CFG.stemDlqQueue, '--receipt-handle', m.ReceiptHandle]);
      } catch (err) { console.error('  stem-dlq drain error:', err.message); }
    }
  } catch (e) { logStemPumpErr('dlq', e); }
  setTimeout(pumpStemDlq, 30_000);
}

// ---------------- ITEM 10 (CRITIC-H): cloud-analog analysis -> public/current-index.json ----------------
// The runtime manifest overlay covers the row UI, but the SHIPPED analog catalog
// (public/current-index.json) still carries the suspect librosa bpm/key/length for songs
// that have since been cloud-ripped + analyzed (source 'digital', analyzed, EXACT am-match
// to an analog catalog song). When such an entry finishes analysis we fold the cloud
// bpm/key/camelot/length into public/current-index.json — IN-PROCESS (no detached node),
// inside the analysis single-flight, debounced to a single trailing run, atomic write,
// idempotent, cloud-precedence, provenance-stamped. NEVER deploys / invalidates CloudFront
// (logs a publish hint). Guards against clobbering uncommitted NON-reindex working-tree
// changes to the file (a human edit / a different content change is never overwritten).

// Is this a CLOUD-ANALOG entry worth a public fold? A digital+analyzed manifest entry whose
// matched catalog song lives in the ANALOG public index (so its catalog bpm/key is suspect).
// We do NOT require the song's own id to key the manifest — a separately-ripped DIGITAL copy
// of the matched Apple Music track (derived am songId) also qualifies; foldCloudReindex
// resolves both. The cheap gate here is just "an analyzed digital rip exists", which is the
// only kind of entry analysis ever produces for a digital/cloud rip.
function isCloudAnalogEntry(songId) {
  const e = manifest[songId];
  return !!e && e.source === 'digital' && e.analyzed === true;
}

// Structural guard: is the working-tree public index DIRTY with a change that is NOT a prior
// cloud-reindex fold? We compare the committed (HEAD) JSON to the working-tree JSON and
// require every difference to live ONLY in fold-owned fields: per-song length/bpm/key/
// camelot/cloudReindex, and index.manifest.cloudReindex. Any other delta (a re-index of a
// different field, a human edit, an albums change, a song add/remove) => NOT safe to clobber.
const FOLD_SONG_FIELDS = new Set(['length', 'bpm', 'key', 'camelot', 'cloudReindex']);
function headIndexJson(path) {
  // `git show HEAD:<repo-relative path>` — returns null if not tracked / no git.
  try {
    const rel = path.startsWith(REPO + '/') ? path.slice(REPO.length + 1) : path;
    const out = execFileSyncQuiet('git', ['-C', REPO, 'show', `HEAD:${rel}`]);
    return out == null ? null : JSON.parse(out);
  } catch { return null; }
}
function execFileSyncQuiet(cmd, args) {
  // tiny sync exec helper that returns stdout string or null (never throws). Used only for
  // the git working-tree guard, off the hot path (runs once per debounced fold).
  try {
    return execFileSync(cmd, args, { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'] });
  } catch { return null; }
}
// Returns true iff the only differences between `head` and `work` are fold-owned fields.
function isFoldOnlyDiff(head, work) {
  if (!head || !work) return false;
  // manifest: only cloudReindex may differ.
  const hm = { ...(head.manifest || {}) }; const wm = { ...(work.manifest || {}) };
  delete hm.cloudReindex; delete wm.cloudReindex;
  if (JSON.stringify(hm) !== JSON.stringify(wm)) return false;
  // albums + any other top-level key must be byte-identical.
  for (const k of new Set([...Object.keys(head), ...Object.keys(work)])) {
    if (k === 'songs' || k === 'manifest') continue;
    if (JSON.stringify(head[k]) !== JSON.stringify(work[k])) return false;
  }
  // songs: same count + order; each song may differ ONLY in fold-owned fields.
  const hs = head.songs || []; const ws = work.songs || [];
  if (hs.length !== ws.length) return false;
  for (let i = 0; i < hs.length; i++) {
    const a = hs[i]; const b = ws[i];
    if (a.id !== b.id) return false;
    for (const k of new Set([...Object.keys(a), ...Object.keys(b)])) {
      if (FOLD_SONG_FIELDS.has(k)) continue;
      if (JSON.stringify(a[k]) !== JSON.stringify(b[k])) return false;
    }
  }
  return true;
}

let foldQueued = false;   // a fold is requested (trailing-debounce flag)
let foldRunning = false;  // a fold is executing (single-flight)
let foldTimer = null;
const FOLD_DEBOUNCE_MS = numEnv('RIP_TEST_FOLD_DEBOUNCE_MS', 1500);
// Request a public-index fold. Debounced to a SINGLE trailing run: rapid back-to-back
// analyses (a collection rip) coalesce into one fold. Safe to call from anywhere.
function requestPublicFold() {
  if (!CFG.publicFold) return;
  foldQueued = true;
  if (foldTimer) return;
  foldTimer = setTimeout(() => { foldTimer = null; runPublicFoldOnce(); }, FOLD_DEBOUNCE_MS);
  foldTimer.unref?.();
}
async function runPublicFoldOnce() {
  if (foldRunning) { return; } // a run is in flight; the trailing foldQueued flag re-fires it below
  if (!foldQueued) return;
  foldQueued = false;
  foldRunning = true;
  try { foldPublicIndex(); }
  catch (e) { console.error('  public-fold failed:', e.message); }
  finally {
    foldRunning = false;
    if (foldQueued) requestPublicFold(); // a request arrived mid-run → one more trailing run
  }
}
// The actual fold (synchronous, fast: it's a metadata pass over the in-memory catalog).
function foldPublicIndex() {
  const path = CFG.publicIndex;
  if (!existsSync(path)) { console.error(`  public-fold skipped: index not found ${path}`); return; }
  if (!libIndex) { console.error('  public-fold skipped: library index not warm yet'); return; }
  const index = JSON.parse(readFileSync(path, 'utf8'));
  if ((index.manifest?.sourceType) !== 'analog') {
    console.error(`  public-fold skipped: ${path} sourceType is '${index.manifest?.sourceType}', expected 'analog'`);
    return;
  }
  // Working-tree guard: if the file is DIRTY vs HEAD and the dirt is NOT a prior fold, do
  // NOT clobber it. (A clean file, or one whose only delta is a prior cloudReindex fold, is
  // safe.) If there's no git/HEAD baseline we proceed (nothing to protect).
  const head = headIndexJson(path);
  if (head && !isFoldOnlyDiff(head, index)) {
    console.error(`  public-fold skipped: ${path} has uncommitted NON-reindex changes — refusing to clobber`);
    return;
  }

  const report = foldCloudReindex(index, libIndex, manifest, {});
  if (report.changed === 0) {
    // idempotent no-op: nothing to write (re-run after the values are already folded).
    return;
  }
  // stamp provenance (audit) — wall-clock here is fine (the file is NOT byte-idempotent in
  // the server context; we gate the WRITE on report.changed, not on byte-equality).
  index.manifest = index.manifest || {};
  index.manifest.cloudReindex = {
    generatedAt: new Date().toISOString(),
    source: 'rip-server in-process',
    matched: report.matched,
    lengthUpdated: report.lengthUpdated,
    bpmKeyUpdatedFromCloud: report.bpmKeyUpdatedFromCloud,
    changed: report.changed,
  };
  // ATOMIC write: temp file in the SAME dir + rename (rename is atomic on the same fs).
  const tmp = `${path}.fold-${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(index));
  renameSync(tmp, path);
  console.error(`  ✓ public-fold: ${report.changed} song(s) updated in ${path} (matched=${report.matched}, length=${report.lengthUpdated}, bpm/key=${report.bpmKeyUpdatedFromCloud})`);
  console.error(`  ⚠ public-fold did NOT deploy — run \`bash scripts/deploy.sh dev\` (or prod) to publish the updated catalog.`);
}

// ---------------- HTTP ----------------
function send(res, status, body) {
  const payload = typeof body === 'string' ? body : JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': typeof body === 'string' ? 'text/plain' : 'application/json',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'authorization,content-type',
    'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  });
  res.end(payload);
}
function bearerOf(req) {
  const h = req.headers['authorization'] || '';
  return h.startsWith('Bearer ') ? h.slice(7) : '';
}
// USER tier: the global gate. The admin token is a superset credential — a client
// configured with it (Levi's own devices) passes every gate. FAIL CLOSED under public
// posture (CFG.public): a missing token denies rather than opens every endpoint to the
// internet. Only a genuinely local/Tailnet-only deployment (CFG.public === false) keeps
// the tokenless-dev convenience.
function statusFacts() {
  const now = Date.now();
  const queued = queue.map((j) => j.createdAt || j.updatedAt || now).filter(Boolean);
  return {
    manifest: { loaded: manifestLoaded, loadError: manifestLoadError, blockedReason: manifestBlockedReason, count: Object.keys(manifest).length },
    orphans: orphanState.sweptAt ? { sweptAt: orphanState.sweptAt, adoptable: orphanState.adoptable, skipped: orphanState.skipped } : null,
    queue: { depth: queue.length, active: captureSlots.some((sl) => sl.busy), oldestQueuedAgeMs: queued.length ? now - Math.min(...queued) : null },
    recent: recentOutcomes, aws: { lastErrorAt: lastAwsError?.at || null, lastError: lastAwsError?.msg || null },
    timbre: timbreHealth(manifest),
  };
}
// Per-host health for GET /status (one row per host; disabled hosts are listed so they are visible).
function captureHostsStatus() {
  const hour = Date.now() - 3600_000;
  const iso = (t) => (t ? new Date(t).toISOString() : null);
  const rows = captureSlots.map((sl) => ({
    host: sl.id, enabled: true, ready: sl.ready, busy: sl.busy, syncing: sl.syncing,
    syncedAt: iso(sl.syncedAt),
    pausedUntil: sl.pause ? iso(sl.pause.until) : null,
    pauseReason: sl.pause ? sl.pause.reason : null,
    lastOk: iso(sl.lastOk?.at), lastFail: sl.lastFail ? { at: iso(sl.lastFail.at), reason: sl.lastFail.reason } : null,
    capturesLastHour: sl.okAt.filter((t) => t > hour).length,
  }));
  for (const h of CFG.captureHosts.filter((h) => !h.enabled)) rows.push({ host: h.name, enabled: false, ready: false, busy: false, pausedUntil: null, pauseReason: null, lastOk: null, lastFail: null, capturesLastHour: 0 });
  return rows;
}

// ---- capture-host code sync: at boot, when the worker's code hash changes, and once a day (library export) ----
const CAPTURE_SYNC_EVERY_MS = numEnv('RIP_TEST_CAPTURE_SYNC_MS', 5 * 60_000);
// A failed sync. A host that already had a good sync stays in service on the code it last synced: the
// failed refresh is logged and the next tick retries it. Only a host that was never synced is taken out.
function syncFailed(slot, err) {
  if (slot.syncedAt) {
    console.error(`  capture-sync ${slot.id} refresh FAILED (keeping the last good sync in service; retry next tick): ${err}`);
  } else {
    slot.ready = false;
    console.error(`  capture-sync ${slot.id} FAILED: ${err}`);
  }
}
async function syncSlot(slot) {
  if (slot.syncing || slot.busy) return;
  slot.syncing = true;
  try {
    // Boot / resync: stop anything this host left running from a previous server BEFORE it can take work.
    // An unconfirmed stop keeps the host out of service; the periodic tick retries it.
    if (!(await stopHost(slot))) { slot.ready = false; console.error(`  capture-sync ${slot.id}: stop not confirmed; host stays out of service`); return; }
    const r = await syncCaptureHost(slot.host, { repoRoot: REPO });
    if (r.ok) {
      slot.ready = true; slot.syncedAt = Date.now(); slot.hash = r.hash;
      // This host has now seen the library: its earlier library misses no longer hold queued songs.
      for (const j of queue) if (clearMissOn(j, slot.id)) { if (!j.missingOn.length) j.missClock = undefined; persistQueue(j); }
      console.error(`  capture-sync ${slot.id} ok${r.libraryExported ? ' (library exported)' : ''}`);
    } else syncFailed(slot, r.err);
  } catch (e) {
    syncFailed(slot, e.message);
  } finally {
    slot.syncing = false;
    slot.draining = false;
    pump();
  }
}
function startCaptureSync() {
  const remotes = captureSlots.filter((sl) => sl.host);
  if (!remotes.length) return;
  for (const sl of remotes) syncSlot(sl);
  // Test seam: a file whose contents stand in for the code hash, so a test can make the hosts stale.
  const hashNow = () => (process.env.RIP_TEST_CAPTURE_HASH_FILE && existsSync(process.env.RIP_TEST_CAPTURE_HASH_FILE)
    ? readFileSync(process.env.RIP_TEST_CAPTURE_HASH_FILE, 'utf8').trim() : captureCodeHash(REPO));
  const tick = () => {
    const hash = hashNow();
    for (const sl of remotes) {
      if (sl.syncing) continue;
      const stale = !sl.syncedAt || Date.now() - sl.syncedAt > 24 * 3600_000;
      if (!sl.ready || sl.hash !== hash || stale) {
        // A busy slot is drained: no new dispatch, and the sync runs as soon as the current job settles.
        if (sl.busy) {
          if (!sl.draining) console.error(`  capture-sync ${sl.id}: draining (sync after the current job)`);
          sl.draining = true;
        } else syncSlot(sl);
      }
    }
  };
  setInterval(tick, CAPTURE_SYNC_EVERY_MS).unref?.();
}

function authed(req) {
  if (!CFG.token) return !CFG.public;
  const t = bearerOf(req);
  return t === CFG.token || (!!CFG.adminToken && t === CFG.adminToken);
}
// ADMIN tier: corpus-scale mutation + library tooling. With no dedicated admin token
// this collapses to the global gate (Tailnet-only deployments keep today's behavior).
// Same fail-closed rule as authed() under public posture.
function adminAuthed(req) {
  const admin = CFG.adminToken || CFG.token;
  if (!admin) return !CFG.public;
  return bearerOf(req) === admin;
}
// Per-IP sliding-window rate limiting — FEATURE-FLAGGED, default OFF (RIP_RATE_LIMIT=1
// arms it; beta doctrine: high-trust testers, no 429s). When armed it applies only to
// user-tier requests (admin automation like the nightly indexers is exempt). GETs are
// chatty by design (HLS segments + 2s job polls) so they get a much wider window than
// POSTs, which enqueue real capture/transcode work on this machine. Env-tunable so the
// auth e2e can shrink them.
const RL = {
  windowMs: parseInt(process.env.RIP_RL_WINDOW_MS || '60000', 10),
  getMax: parseInt(process.env.RIP_RL_GET_MAX || '600', 10),
  postMax: parseInt(process.env.RIP_RL_POST_MAX || '30', 10),
};
const rlHits = new Map(); // `${ip} ${get|post}` → [timestamps]
function rateLimited(req) {
  const ip = String(req.headers['x-forwarded-for'] || req.socket.remoteAddress || '')
    .split(',')[0].trim();
  const kind = req.method === 'GET' ? 'get' : 'post';
  const key = `${ip} ${kind}`;
  const now = Date.now();
  const hits = (rlHits.get(key) || []).filter((t) => now - t < RL.windowMs);
  hits.push(now);
  if (rlHits.size > 10_000) rlHits.clear(); // memory backstop under IP churn
  rlHits.set(key, hits);
  return hits.length > (kind === 'get' ? RL.getMax : RL.postMax);
}
// Endpoints behind the ADMIN tier. Everything else (rip/rip-collection/stemify/cancel/
// status/jobs/hls) is a first-class app feature beta users are meant to reach. GET
// /am-sync/<id> stays user-tier (read-only poll; ids are unguessable job handles).
const ADMIN_PATHS = new Set(['/backfill-cuts', '/retag-cuts', '/backfill-beatgrids', '/rip-repair',
  // NOTE: /lyricsify is deliberately NOT here — it's user-tier like /stemify (the app/public can
  // trigger a single song's lyrics tokenlessly); only the batch backfills stay admin.
  '/stemify-collection', '/backfill-stems', '/backfill-analysis', '/backfill-lyrics', '/backfill-timbre',
  '/analysis', '/ingest-digital', '/am-sync']);
// ---- Apple Music developer token (ES256 JWT) minting for GET /musickit-token ----
// Dependency-free (node:crypto). base64url without padding, JOSE-style.
function b64url(buf) {
  return Buffer.from(buf).toString('base64').replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
}
let _mkCache = null; // { token, exp }  in-process, rotates when < 7 days remain
function mintMusicKitToken() {
  const now = Math.floor(Date.now() / 1000);
  // Re-use the cached token until it has < 7 days of life, then rotate.
  if (_mkCache && _mkCache.exp - now > 7 * 24 * 3600) return _mkCache;
  const exp = now + CFG.musicKitTtlSec;
  const header = { alg: 'ES256', kid: CFG.musicKitKeyId, typ: 'JWT' };
  const payload = { iss: CFG.musicKitTeamId, iat: now, exp };
  const signingInput = `${b64url(JSON.stringify(header))}.${b64url(JSON.stringify(payload))}`;
  const key = createPrivateKey(readFileSync(CFG.musicKitKeyPath));
  // ES256 = ECDSA P-256 / SHA-256 with a JOSE raw (r‖s) signature — NOT DER, or Apple 401s.
  const sig = cryptoSign('sha256', Buffer.from(signingInput), { key, dsaEncoding: 'ieee-p1363' });
  _mkCache = { token: `${signingInput}.${b64url(sig)}`, exp };
  return _mkCache;
}

// ---- POST /descent-research: app-requested African-descent research ----------------------
// The "Black artists only" switch (docs/design/black-artists-only.md). An app that meets catalog
// artists the master has not decided yet POSTs their names. Each unknown, undecided name becomes
// one COO session task in the CTO's research format (same shape as descent_backfill.py writes);
// the CTO's pipeline applies results through artist_descent.py. Nothing here writes the master.
//
// SECURITY: names are UNTRUSTED prompt text. They are copied verbatim into the research task's input
// rows, which the research agent reads. The mitigation is downstream: apply-results re-fetches every
// quote from its URL, so a name cannot by itself bring in an unverified decision. Keep names out of
// any other pipeline that trusts them.
const DESCENT_CAP = 200;              // names per request
const DESCENT_NAME_MAX = 200;         // code points per name
const DESCENT_BODY_MAX = 64 * 1024;   // request body bytes
const DESCENT_DAILY_CAP = 1000;       // names queued per UTC day through this endpoint
const DESCENT_PY = join(REPO, 'scripts', 'artist_descent.py');
const SESSION_TASKS_DIR = (process.env.SESSION_TASKS || join(homedir(), '.africanintellect', 'session-tasks')).replace(/^~/, homedir());
const DESCENT_STATE_FILE = join(SESSION_TASKS_DIR, 'cao-descent-backfill-state.json');
// Task files are written here first and renamed into inbox/, so the CTO never sees a half-written file.
const DESCENT_PENDING_DIR = join(SESSION_TASKS_DIR, '.pending');

// The task text is the CTO's TASK_INSTRUCTIONS + descent_backfill.py's NATIONALITY_RULE and WIKI_HINT,
// all read at request time by `artist_descent.py task-texts`, so nothing here can drift from the CTO's copy.

class DescentHttpError extends Error {
  constructor(status, body) { super(body.error); this.status = status; this.body = body; }
}

// Control characters become spaces, whitespace collapses, then trim, length-cap (by code point), dedupe.
function cleanDescentNames(raw) {
  const seen = new Set();
  const out = [];
  for (const v of raw) {
    if (typeof v !== 'string') continue;
    const s = Array.from(v.replace(/[\u0000-\u001f\u007f-\u009f]/g, ' ').replace(/\s+/g, ' ').trim())
      .slice(0, DESCENT_NAME_MAX).join('').trim();
    if (!s || seen.has(s)) continue;
    seen.add(s);
    out.push(s);
    if (out.length >= DESCENT_CAP) break;
  }
  return out;
}
function runDescentPy(args, stdin) {
  return new Promise((resolveP, reject) => {
    const child = execFile('python3', [DESCENT_PY, ...args], { timeout: 60_000, maxBuffer: 16 * 1024 * 1024 },
      (err, stdout, stderr) => {
        if (err) return reject(new Error(`artist_descent ${args[0]} failed: ${String(stderr || err.message).trim().slice(0, 300)}`));
        try { resolveP(JSON.parse(stdout)); } catch { reject(new Error(`artist_descent ${args[0]} printed bad JSON`)); }
      });
    // A child that exits before reading stdin raises EPIPE here; with no listener it would crash the server.
    child.stdin.on('error', (e) => console.error(`  ✗ artist_descent ${args[0]} stdin: ${e.code || e.message}`));
    child.stdin.end(stdin);
  });
}
// The state file is the dedupe memory. A missing file is a fresh start. A corrupt one is an error, and
// nothing is written over it (rewriting it would forget every queued key).
function readDescentState() {
  let raw;
  try { raw = readFileSync(DESCENT_STATE_FILE, 'utf8'); } catch (e) {
    if (e.code === 'ENOENT') return { sent: {}, tasks: [], appQueuedByDay: {} };
    throw e;
  }
  const st = JSON.parse(raw);
  if (!st || typeof st !== 'object' || Array.isArray(st)) throw new Error('descent state file is not an object');
  if (!st.sent || typeof st.sent !== 'object' || Array.isArray(st.sent)) throw new Error('descent state file: sent is not an object');
  st.tasks = Array.isArray(st.tasks) ? st.tasks : [];
  if (!st.appQueuedByDay || typeof st.appQueuedByDay !== 'object' || Array.isArray(st.appQueuedByDay)) st.appQueuedByDay = {};
  return st;
}
function writeJsonAtomic(file, obj) {
  mkdirSync(dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${randomUUID()}.tmp`;
  writeFileSync(tmp, JSON.stringify(obj, null, 1) + '\n');
  renameSync(tmp, file);
}
// Undo a state write whose task file could not be published. Best effort: a failure is logged, and the
// keys stay recorded (they are never re-queued silently, which is the safer failure).
function rollbackDescentState(slug, keys, day, n) {
  try {
    const st = readDescentState();
    for (const k of keys) if (Object.hasOwn(st.sent, k) && st.sent[k] === slug) delete st.sent[k];
    st.tasks = st.tasks.filter((t) => t?.slug !== slug);
    const left = (st.appQueuedByDay[day] || 0) - n;
    if (left > 0) st.appQueuedByDay[day] = left; else delete st.appQueuedByDay[day];
    writeJsonAtomic(DESCENT_STATE_FILE, st);
  } catch (e) {
    console.error(`  ✗ descent state rollback failed for ${slug}: ${e.message}`);
  }
}
// Serialize queueing: two requests must not both read the state before either records its keys.
let descentChain = Promise.resolve();
function withDescentLock(fn) {
  const run = descentChain.then(fn);
  descentChain = run.catch(() => {});
  return run;
}
function utcStamp(d = new Date()) {
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getUTCFullYear()}${p(d.getUTCMonth() + 1)}${p(d.getUTCDate())}${p(d.getUTCHours())}${p(d.getUTCMinutes())}${p(d.getUTCSeconds())}`;
}
function utcDay(d = new Date()) { return d.toISOString().slice(0, 10); }

async function queueDescentResearch(rawNames) {
  const names = cleanDescentNames(rawNames);
  const keyed = await runDescentPy(['keys'], JSON.stringify(names));
  const texts = await runDescentPy(['task-texts'], '');
  const instructions = String(texts?.instructions ?? '').trim();
  if (!instructions) throw new Error('task-texts instructions are blank');

  // Candidates from this request. Duplicates and decided names are skipped here; queued keys are
  // checked against a fresh state read below, right before anything is written.
  const seenKeys = new Set();
  let rows = [];
  let skipped = 0;
  for (const k of keyed) {
    if (!k.key || seenKeys.has(k.key)) { skipped++; continue; }
    seenKeys.add(k.key);
    if (k.status === 'black' || k.status === 'not_black' || k.decided) { skipped++; continue; }
    rows.push(k);
  }

  // From here to the writes there is no await, so this read is the freshest state the writes can see.
  const st = readDescentState();
  const day = utcDay();
  const usedToday = st.appQueuedByDay[day] || 0;
  const undone = rows.filter((r) => !Object.hasOwn(st.sent, r.key));
  skipped += rows.length - undone.length;
  rows = undone;
  if (!rows.length) return { queued: 0, skipped, task: null };
  const remaining = DESCENT_DAILY_CAP - usedToday;
  if (remaining <= 0) throw new DescentHttpError(429, { error: 'daily research cap reached', cap: DESCENT_DAILY_CAP, queuedToday: usedToday });
  if (rows.length > remaining) { skipped += rows.length - remaining; rows = rows.slice(0, remaining); }

  const n = rows.length;
  const base = `music-artist-descent-app-${utcStamp()}`;
  let slug = base;
  for (let i = 2; existsSync(join(SESSION_TASKS_DIR, 'inbox', `cao-${slug}.json`)) || existsSync(join(DESCENT_PENDING_DIR, `cao-${slug}.json`)); i++) {
    slug = `${base}-${i}`;
  }
  const inputPath = join(SESSION_TASKS_DIR, 'inputs', 'music', `${slug}.jsonl`);
  const outputPath = join(SESSION_TASKS_DIR, 'results', 'music', `${slug}.json`);
  const taskPath = join(SESSION_TASKS_DIR, 'inbox', `cao-${slug}.json`);
  const pendingPath = join(DESCENT_PENDING_DIR, `cao-${slug}.json`);
  const task = {
    from: 'cao', reply_to: 'aic-apps-f8',
    title: `Music backfill (app request): African-descent evidence for ${n} artist${n === 1 ? '' : 's'}`,
    model: 'haiku',
    instructions: `${instructions}\n\n${texts.nationality_rule || ''}\n\n${texts.wiki_hint || ''}\n`,
    inputs: [inputPath], output: outputPath, batch_hint: 25,
    notes: 'PocketDJ app request (Black artists only switch) via POST /descent-research. Apply with '
      + 'artist_research.py apply-results <output> (quotes re-fetched; writes through artist_descent.py). '
      + 'Please also tell the CAO (PocketDJ session) when it lands.',
  };

  // 1. input rows (not in inbox, so the CTO cannot pick them up alone)
  mkdirSync(dirname(inputPath), { recursive: true });
  writeFileSync(inputPath, rows.map((r) => JSON.stringify({
    key: r.key, name: r.name, variants: [r.name], context: {},
    prior: { decision: r.prior_decision ?? null, note: '', needs_browser: [] },
  })).join('\n') + '\n');
  // 2. state first: the keys are recorded before the task can be seen
  for (const r of rows) st.sent[r.key] = slug;
  st.appQueuedByDay[day] = usedToday + n;
  st.tasks.push({ slug, task: taskPath, output: outputPath, artists: n, source: 'app' });
  try {
    writeJsonAtomic(DESCENT_STATE_FILE, st);
  } catch (e) {
    rmSync(inputPath, { force: true });
    throw e;
  }
  // 3. task file: written under .pending/, then renamed into inbox/
  try {
    mkdirSync(DESCENT_PENDING_DIR, { recursive: true });
    mkdirSync(dirname(taskPath), { recursive: true });
    writeFileSync(pendingPath, JSON.stringify(task, null, 1) + '\n');
    renameSync(pendingPath, taskPath);
  } catch (e) {
    rollbackDescentState(slug, rows.map((r) => r.key), day, n);
    rmSync(inputPath, { force: true });
    rmSync(pendingPath, { force: true });
    throw e;
  }
  return { queued: n, skipped, task: slug };
}

async function readJson(req, maxBytes = 32 * 1024 * 1024) {
  return new Promise((res) => {
    let b = ''; let over = false;
    req.on('data', (c) => { if (over) return; b += c; if (b.length > maxBytes) { over = true; b = ''; } });
    req.on('end', () => { try { res(!over && b ? JSON.parse(b) : {}); } catch { res({}); } });
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  let path = url.pathname;
  // Clients whose configured base URL carries a `/rip` path prefix (the film-room TV was
  // pointed at https://<host>/rip while a tailscale-serve path mount existed on 443; the
  // mount is gone — it STRIPPED the prefix in transit, which rewrote root-base clients'
  // POST /rip into POST / and 404'd every single-song rip, 2026-09-12) dispatch here with
  // the prefix intact. Strip ONE leading /rip segment, mirroring jukebox-server's /jukebox
  // strip, so both base styles work against the plain root mount. Only `/rip/<more>` is a
  // mount artifact — bare `/rip` IS the rip endpoint itself and must never be stripped
  // (and `/rips/...`, `/rip-collection`, `/rip-cancel` don't match `/rip/`).
  if (path.startsWith('/rip/')) path = path.slice('/rip'.length);
  // Every non-2xx answer logs one line. The 2026-09-12 "Rip failed" incident cost a day
  // because the failing requests left ZERO server-side trace (the fallback 404 below is
  // silent) — a refused request must be as visible as a failed job. 2xx stays quiet
  // (HLS segments + 2s job polls are chatty by design).
  res.on('finish', () => {
    if (res.statusCode >= 300) {
      const ip = String(req.headers['x-forwarded-for'] || req.socket.remoteAddress || '?').split(',')[0].trim();
      console.error(`  ✗ ${res.statusCode} ${req.method} ${path} ip=${ip} ua=${String(req.headers['user-agent'] || '-').slice(0, 60)}`);
    }
  });
  if (req.method === 'OPTIONS') return send(res, 204, '');
  if (CFG.rateLimit && !adminAuthed(req) && rateLimited(req)) return send(res, 429, { error: 'rate limited' });

  if (path === '/health') {
    return send(res, 200, { ok: true, host: hostname(), version: RIP_PROTOCOL, hls: true, stems: true, analogBase: CFG.analogBase, bucket: CFG.bucket,
      lengthGuard: LENGTH_GUARD,
      catalog: { songs: songById.size, albums: albumById.size }, cached: Object.keys(manifest).length, auth: !!CFG.token, public: CFG.public, rateLimit: CFG.rateLimit,
      // The FREEZE SIGNAL: a corpus that stops growing is invisible without a number that says so.
      manifest: { loaded: manifestLoaded, blocked: !!manifestBlockedReason },
      timbre: { ...timbreHealth(manifest), offload: CFG.timbreOffload } });
  }
  // GET /status — user-facing health verdict for the app's Settings ▸ Rip server row: level
  // ok|warn|action, per-check detail, and the `repairs` the app may trigger via POST /repair.
  if (path === '/status' && req.method === 'GET') {
    if (!authed(req)) return send(res, 401, { error: 'unauthorized' });
    // queueLanes: jobs waiting in the run queue, by lane (now = someone is waiting; ahead = a playlist in advance).
    const queueLanes = { now: queue.filter((j) => j.lane !== "ahead").length, ahead: queue.filter((j) => j.lane === "ahead").length };
    // retrying: jobs in their backoff (error + willRetry). lastNowAt: the last now AM request (seeded on restart).
    const retrying = [...jobs.values()].filter((j) => j.phase === 'error' && j.willRetry)
      .map((j) => ({ jobId: viewId(j), songId: j.songId, attempt: j.attempt || 1, retryAt: j.retryAt || null }));
    return send(res, 200, { ...buildStatus(statusFacts()), host: hostname(), version: RIP_PROTOCOL, uptimeSec: Math.round(process.uptime()), captureHosts: captureHostsStatus(), queueLanes, retrying, lastNowAt: lastNowAmAcceptAt || null });
  }
  // POST /repair {action} — the SAFE, idempotent self-heal actions /status offers (no deletes):
  //   reconcile-manifest  adopt rips present in S3 but missing from the manifest (length-checked)
  //   reload-manifest     re-read the manifest from S3 (recovers a failed/blocked load)
  if (path === '/repair' && req.method === 'POST') {
    if (!authed(req)) return send(res, 401, { error: 'unauthorized' });
    const body = await readJson(req).catch(() => ({}));
    if (body.action === 'reload-manifest') {
      const ok = await loadManifest();
      if (ok) resumePending(); else ensureManifestRetry();
      return send(res, ok ? 200 : 502, { ok, action: body.action, manifest: { loaded: manifestLoaded, count: Object.keys(manifest).length, error: manifestLoadError } });
    }
    if (body.action === 'reconcile-manifest') {
      if (!manifestLoaded) return send(res, 503, { error: 'manifest not loaded — run reload-manifest first' });
      const r = await sweepOrphans({ apply: true });
      return send(res, 200, { ok: true, action: body.action, adopted: r.adopted, skipped: r.skipped, notInCatalog: r.noSong, skippedIds: r.skippedIds });
    }
    return send(res, 400, { error: 'unknown action', actions: ['reload-manifest', 'reconcile-manifest'] });
  }
  // GET /hls/<songId>/<index.m3u8|seg_N.ts> — live HLS (iOS-native). Same ?token= auth.
  const hm = path.match(/^\/hls\/([^/]+)\/([A-Za-z0-9_.-]+)$/);
  if (hm && req.method === 'GET') {
    const qt = url.searchParams.get('token');
    const qok = !CFG.token || qt === CFG.token || (!!CFG.adminToken && qt === CFG.adminToken);
    if (!authed(req) && !qok) return send(res, 401, { error: 'unauthorized' });
    return serveHls(res, decodeURIComponent(hm[1]), hm[2]);
  }

  if (!authed(req)) return send(res, 401, { error: 'unauthorized' });

  // GET /rips/presign?songId=&ttl= — short-TTL presigned S3 URL for an already-cached
  // song's durable mp3 (MUST-1: the rips bucket is private now, so a client can no
  // longer build a playable URL itself from ripsBase + manifest key — it must ask this
  // gate first). ttl is seconds, clamped [60, 21600]; default 3600 covers normal
  // playback, BurnStore's background download queue passes a longer one since a queued
  // item can sit a while before its turn.
  if (path === '/rips/presign' && req.method === 'GET') {
    const songId = url.searchParams.get('songId') || '';
    const entry = manifest[songId];
    if (!entry) return send(res, 404, { error: 'not cached' });
    const ttl = Math.min(Math.max(parseInt(url.searchParams.get('ttl') || '3600', 10) || 3600, 60), 21600);
    try {
      const out = await aws(['s3', 'presign', `s3://${CFG.bucket}/${entry.key}`, '--expires-in', String(ttl)]);
      return send(res, 200, { url: out.trim(), expiresAt: Date.now() + ttl * 1000 });
    } catch (e) {
      return send(res, 500, { error: 'presign failed' });
    }
  }

  // GET /musickit-token — mint (or serve cached) an ES256 Apple Music developer token
  // for the Android MusicKit SDK. User-tier (same posture as every app feature): tokened
  // servers require the bearer above; tokenless servers answer. 500 if the .p8 is absent
  // on this host (set MUSICKIT_P8). See specs/applemusic.md §4.
  if (path === '/musickit-token' && req.method === 'GET') {
    try {
      const { token, exp } = mintMusicKitToken();
      return send(res, 200, { token, expiresAt: exp * 1000, ttlSec: CFG.musicKitTtlSec });
    } catch (e) {
      return send(res, 500, { error: 'musickit key unavailable' });
    }
  }

  // ADMIN tier — corpus-scale mutation (mass backfills, manifest ingest/analysis) and
  // this machine's library tooling (am-sync). 403 (not 401): the caller IS authenticated,
  // just at the wrong tier.
  if (ADMIN_PATHS.has(path) && !adminAuthed(req)) return send(res, 403, { error: 'admin token required' });

  // GET /status/:songId
  let m = path.match(/^\/status\/(.+)$/);
  if (m && req.method === 'GET') {
    const songId = decodeURIComponent(m[1]);
    if (manifest[songId]) return send(res, 200, { ready: true, url: publicUrl(manifest[songId].key), entry: manifest[songId] });
    // a job in its retry backoff is still active (error with willRetry); its view says so, with retryAt
    const active = [...jobs.values()].find((j) => j.songId === songId && j.phase !== 'ready' && (j.phase !== 'error' || j.willRetry));
    return send(res, 200, { ready: false, job: jobView(active) });
  }
  // GET /jobs/:id — prefer the on-disk status file (a digital worker writes its live
  // phases there) merged over the in-memory job (which carries the final url).
  m = path.match(/^\/jobs\/(.+)$/);
  if (m && req.method === 'GET') {
    const id = decodeURIComponent(m[1]);
    const realId = retryAlias.get(id) || id;  // a retried job: the client's id follows the job to its current try
    const job = jobs.get(realId);
    if (!job) return send(res, 404, { error: 'no such job' });
    let st = job;
    try {
      const onDisk = JSON.parse(readFileSync(jobFile(realId), 'utf8'));
      // The worker writes its own 'error' before the server decides on a retry: while its slot still holds the job, it is ripping.
      if (slotForJob(realId) && onDisk.phase === 'error') { const { phase, error, ...rest } = onDisk; st = { ...job, ...rest, phase: 'ripping', error: null }; }
      else st = { ...job, ...onDisk };
    } catch { /* in-memory only */ }
    return send(res, 200, jobView(st));
  }
  // GET /search?q=&limit= — Apple-Music catalog search (iTunes Search API proxy) for the
  // app's Browse ▸ Discover mode. The iMac proxies so beta clients need ONE base URL +
  // token, and so results are annotated against the live rip manifest: each hit carries
  // the amrec_ songId the add flow would rip under (see ADHOC_ID / the recognizer flow)
  // plus ripped/url when that capture already happened. Adding = the existing POST /rip
  // with the ad-hoc descriptor — it rides the durable conc-1 FIFO queue, so multiple
  // beta users are served fairly by arrival order.
  if (path === '/search' && req.method === 'GET') {
    const q = (url.searchParams.get('q') || '').trim();
    if (!q) return send(res, 400, { error: 'q required' });
    // `entity` selects the result shape. DEFAULT 'song' keeps every OLD app build (which
    // omits the param) getting the exact song envelope it always did — do not change that.
    // 'album' proxies iTunes' album search and maps the collection shape for Discover ▸ Albums.
    const entity = (url.searchParams.get('entity') || 'song').trim() === 'album' ? 'album' : 'song';
    const limit = Math.min(Math.max(parseInt(url.searchParams.get('limit') || '25', 10) || 25, 1), 50);
    try {
      const it = new URL(CFG.searchBase);
      it.searchParams.set('term', q);
      it.searchParams.set('entity', entity);
      it.searchParams.set('limit', String(limit));
      const r = await fetch(it, { signal: AbortSignal.timeout(10_000) });
      if (!r.ok) return send(res, 502, { error: `itunes search ${r.status}` });
      const data = await r.json();
      if (entity === 'album') {
        // Album hits carry the collectionId (the appleMusicId the add flow synthesizes a
        // provisional catalog album + per-track amrec_ rips under). No ripped/url — an album
        // is a bag of per-track rips, so ripped-state is tracked per song, not per album.
        const results = (data.results || []).filter((t) => t.collectionId).map((t) => {
          const cid = String(t.collectionId);
          const year = t.releaseDate ? (Number(String(t.releaseDate).slice(0, 4)) || null) : null;
          return {
            appleMusicId: cid,
            albumId: `amrec_album_${cid}`,
            title: t.collectionName || '',
            artist: t.artistName || '',
            artworkUrl: t.artworkUrl100 || null,
            trackCount: t.trackCount || null,
            year,
            url: t.collectionViewUrl || null,
          };
        });
        return send(res, 200, { results });
      }
      const results = (data.results || []).filter((t) => t.trackId).map((t) => {
        const songId = `amrec_${t.trackId}`;
        const entry = manifest[songId];
        return {
          appleMusicId: String(t.trackId),
          title: t.trackName || '',
          artist: t.artistName || '',
          album: t.collectionName || '',
          artworkUrl: t.artworkUrl100 || null,
          durationMs: t.trackTimeMillis || null,
          songId,
          ripped: !!entry,
          url: entry ? publicUrl(entry.key) : null,
          // iTunes trackExplicitness → tri-state: explicit / clean ('cleaned'/'notExplicit')
          // / null (unclassified). Drives the app's Discover edition badge + re-rank.
          explicit: t.trackExplicitness === 'explicit' ? true : (t.trackExplicitness ? false : null),
          // ADDITIVE (old clients ignore unknown keys): the album's IDENTITY, not just its
          // name. Without collectionId a ＋Add lands a catalog song with no album — no cover
          // art, no "Album" row, and no album to tap. The name alone can't be looked up.
          albumAppleMusicId: t.collectionId ? String(t.collectionId) : null,
          albumArtworkUrl: t.artworkUrl100 || null,
          trackNumber: t.trackNumber || null,
          discNumber: t.discNumber || null,
          year: t.releaseDate ? (Number(String(t.releaseDate).slice(0, 4)) || null) : null,
        };
      });
      return send(res, 200, { results });
    } catch (e) {
      return send(res, 502, { error: `search failed: ${String(e?.message || e)}` });
    }
  }
  // GET /album-tracks?id=<collectionId> — expand an Apple-Music album into its ordered
  // tracks via the iTunes lookup API (`?id=<collectionId>&entity=song`). This lets album
  // "＋ Add" fan out per-track amrec_ rips WITHOUT an Apple Music subscription (the MusicKit
  // albumTracks path needs auth; testers without it fall back to this proxy). The first
  // lookup row is the collection itself (wrapperType 'collection') — dropped; tracks follow.
  if (path === '/album-tracks' && req.method === 'GET') {
    const id = (url.searchParams.get('id') || '').trim();
    if (!id) return send(res, 400, { error: 'id required' });
    try {
      const it = new URL(CFG.lookupBase);
      it.searchParams.set('id', id);
      it.searchParams.set('entity', 'song');
      const r = await fetch(it, { signal: AbortSignal.timeout(10_000) });
      if (!r.ok) return send(res, 502, { error: `itunes lookup ${r.status}` });
      const data = await r.json();
      const tracks = (data.results || [])
        .filter((t) => t.wrapperType === 'track' && t.kind === 'song' && t.trackId)
        .map((t) => ({
          id: String(t.trackId),
          title: t.trackName || '',
          artist: t.artistName || '',
          discNumber: t.discNumber || null,
          trackNumber: t.trackNumber || null,
          durationMs: t.trackTimeMillis || null,
        }))
        // Multi-disc albums must order disc-major then track — a trackNumber-only sort
        // interleaves disc 1 and disc 2 (both start at track 1). discNumber leads.
        .sort((a, b) => (a.discNumber || 0) - (b.discNumber || 0)
                     || (a.trackNumber || 0) - (b.trackNumber || 0));
      // ADDITIVE: also hand back the COLLECTION row (the lookup's first result, previously
      // dropped) in the same shape /search?entity=album emits. That lets the app build an
      // album PREVIEW — cover, title, artist, year, deep link — from a collectionId alone,
      // with no Apple Music subscription. Old clients ignore the extra key.
      const c = (data.results || []).find((t) => t.wrapperType === 'collection' && t.collectionId);
      const album = c ? {
        appleMusicId: String(c.collectionId),
        albumId: `amrec_album_${c.collectionId}`,
        title: c.collectionName || '',
        artist: c.artistName || '',
        artworkUrl: c.artworkUrl100 || null,
        trackCount: c.trackCount || tracks.length || null,
        year: c.releaseDate ? (Number(String(c.releaseDate).slice(0, 4)) || null) : null,
        // Full ISO date: the app rechecks a pre-release album's track list on this day.
        releaseDate: c.releaseDate || null,
        url: c.collectionViewUrl || null,
      } : null;
      return send(res, 200, { id, album, tracks });
    } catch (e) {
      return send(res, 502, { error: `album-tracks failed: ${String(e?.message || e)}` });
    }
  }
  // POST /rip {songId} — single-song rip-on-demand (also the F1 stream-through
  // fire-and-forget target: idempotent + durable + non-blocking). Response shape is
  // unchanged: it goes through acceptRip() but translates the result back to the
  // exact jobView/ready/404 contract the app's RipsStore.Job decoder expects.
  if ((path === '/rip' || path === '/rip-collection') && req.method === 'POST' && !manifestLoaded) {
    return send(res, 503, { error: 'rip index unavailable — the server is recovering; try again shortly', retryAfterSec: 60 });
  }
  if (path === '/rip' && req.method === 'POST') {
    const { songId, ripFromCloud, title, artist, appleMusicId, lengthMs } = await readJson(req);
    // Studio artifacts are device-local — never rippable (see STUDIO_ID). 400, not 404:
    // the id's SHAPE is the problem, so "unknown" would invite retries.
    if (isStudioId(songId)) {
      console.error(`  rip: rejected studio id ${songId} (device-local artifact, never ripped)`);
      return send(res, 400, { error: 'studio ids are device-local (not rippable)' });
    }
    // Optional ad-hoc descriptor: lets a freshly-recognized track (not in any indexed
    // source) be captured by artist+title. Ignored when the songId is already known.
    const adhoc = (title && artist) ? { title, artist, appleMusicId, lengthMs } : null;
    const r = acceptRip(songId, ripFromCloud, adhoc, { userRip: true, explicit: true });
    // One line per request, whatever the outcome: a 2xx that creates no job must never be
    // invisible (the Sep 2026 outage was a silent 200 refusal on every passive rip).
    console.log(`  POST /rip ${songId} → ${r.status}${r.job ? ` job=${r.job.jobId.slice(0, 8)}` : ''}`);
    if (r.status === 'unknown') return send(res, 404, { error: 'unknown songId' });
    if (r.status === 'ready') return send(res, 200, { jobId: null, songId, phase: 'ready', url: r.url });
    // Mid-/rip-repair (a few seconds): the repair enqueues the re-rip itself.
    if (r.status === 'repairing') return send(res, 200, { jobId: null, songId, phase: 'queued', message: 'repair in progress', url: null, error: null });
    return send(res, 200, postView(r.job));
  }
  // POST /rip-collection {songIds:[...]} — Feature 2 RIP. Batch-enqueue every song in
  // a collection to be ripped + uploaded to S3, reusing the EXACT same durable queue,
  // single-flight dedup and concurrency-1 worker as /rip (via acceptRip). Returns a
  // per-song outcome array for partial-success UI. Same auth as /rip (the authed() gate
  // above — public when no token is configured). No length limit: it is async and the
  // durable queue scales out as needed.
  if (path === '/rip-collection' && req.method === 'POST') {
    const { songIds, ripFromCloud, noAutoStem, ahead, playlistId } = await readJson(req);
    const all = Array.isArray(songIds) ? [...new Set(songIds)] : [];
    // Studio artifacts are device-local — SKIP them (with a logged reason) and continue,
    // so one studio row in a mixed collection never fails the whole batch (see STUDIO_ID).
    const studio = all.filter(isStudioId);
    if (studio.length) console.error(`  rip-collection: skipped ${studio.length} studio id(s) (device-local artifacts): ${studio.join(', ')}`);
    const ids = all.filter((id) => !isStudioId(id));
    const planBase = ahead ? planBaseFor(ids) : undefined;
    // A playlist is one plan group. A re-post drops the queued songs the new list no longer has (they are cancelled,
    // not left ahead of the new order). Running jobs are never touched.
    const planGroup = ahead && typeof playlistId === 'string' && playlistId.trim() ? `pl:${playlistId.trim().slice(0, 120)}` : null;
    if (ahead) dropUnlisted(planGroup, ids);
    const results = ids.map((id) => {
      const r = acceptRip(id, ripFromCloud, null, { noAutoStem: !!noAutoStem, userRip: !noAutoStem, ahead: !!ahead, planBase, planGroup, explicit: true });
      const retry = r.job && r.job.phase === 'error' ? { willRetry: !!r.job.willRetry, retryAt: r.job.willRetry ? (r.job.retryAt || null) : null } : {};
      return { songId: id, status: r.status, jobId: r.job ? viewId(r.job) : null, url: r.url || (r.job && r.job.url) || null, ...retry };
    });
    const counts = results.reduce((c, r) => { c[r.status] = (c[r.status] || 0) + 1; c.total++; return c; },
      { ready: 0, queued: 0, inflight: 0, unknown: 0, total: 0 });
    console.log(`  POST /rip-collection → ${JSON.stringify(counts)}`);
    return send(res, 200, { results, counts });
  }
  // POST /descent-research {artists:[...]} — the Black-artists-only switch asks for research on
  // artists the master has not decided. User tier, like /rip. See queueDescentResearch above.
  if (path === '/descent-research' && req.method === 'POST') {
    if (!authed(req)) return send(res, 401, { error: 'unauthorized' });
    const body = await readJson(req, DESCENT_BODY_MAX);
    if (!Array.isArray(body?.artists)) return send(res, 400, { error: 'artists must be an array of names' });
    try {
      const r = await withDescentLock(() => queueDescentResearch(body.artists));
      console.log(`  POST /descent-research names=${body.artists.length} → queued=${r.queued} skipped=${r.skipped}${r.task ? ` task=${r.task}` : ''}`);
      return send(res, 200, r);
    } catch (e) {
      if (e instanceof DescentHttpError) {
        console.error(`  ✗ POST /descent-research ${e.status}: ${e.message}`);
        return send(res, e.status, e.body);
      }
      console.error(`  ✗ POST /descent-research failed: ${e.message}`);
      return send(res, 500, { error: 'descent research queue failed' });
    }
  }
  // POST /backfill-cuts — slice a per-song cut chunk for EVERY analog manifest entry that lacks
  // one (`cutKey`), straight from the raw album source (NO whole-album re-transcode), so albums
  // ripped before the cut feature gain the per-song burn export retroactively. Runs in the
  // BACKGROUND (returns the candidate count immediately); progress + the final tally go to the
  // log. Idempotent + single-flight (a 2nd call while running is a no-op).
  if (path === '/backfill-cuts' && req.method === 'POST') {
    const candidates = Object.values(manifest).filter((e) => e.source === 'analog' && !e.cutKey).length;
    if (!backfillRunning) { backfillRunning = true; backfillCuts().finally(() => { backfillRunning = false; }); }
    return send(res, 200, { ok: true, candidates, running: backfillRunning });
  }
  // POST /retag-cuts — rewrite title/artist/album ID3 tags on every existing analog cut
  // (tag-only, no re-cut) + bump cutRippedAt so the app auto-repulls the re-tagged files.
  if (path === '/retag-cuts' && req.method === 'POST') {
    const cuts = Object.values(manifest).filter((e) => e.source === 'analog' && e.cutKey).length;
    if (!backfillRunning) { backfillRunning = true; retagCuts().finally(() => { backfillRunning = false; }); }
    return send(res, 200, { ok: true, cuts, running: backfillRunning });
  }
  // POST /backfill-beatgrids — compute a beat grid (firstDownbeatMs/beatGridBpm/steady + lazy
  // sidecar) for EVERY already-ripped song whose analysisVersion is stale (digital mp3 / analog
  // per-song cut). Background, idempotent + single-flight; resumable across restarts. Feeds the
  // Mix tab's beat-matching (docs/design/mix-ondevice-tempo-pitch-beatmatch-spec.md §3).
  if (path === '/backfill-beatgrids' && req.method === 'POST') {
    const candidates = Object.values(manifest).filter((e) =>
      ((e.source === 'digital' && e.key) || (e.source === 'analog' && e.cutKey))
      && (e.analysisVersion ?? 0) < ANALYSIS_VERSION).length;
    if (!backfillRunning) { backfillRunning = true; backfillBeatgrids().finally(() => { backfillRunning = false; }); }
    return send(res, 200, { ok: true, candidates, version: ANALYSIS_VERSION, running: backfillRunning });
  }
  // POST /stemify {songId, ripFromCloud?} — separate ONE song into 4 stems (analog ⇒ its
  // per-song cut). Rips/cuts first if needed (the chain is baked into acceptStem). Response is
  // jobView-shaped so the app reuses its job decoder; idempotent (a stemmed song returns ready).
  if (path === '/stemify' && req.method === 'POST') {
    const { songId, ripFromCloud } = await readJson(req);
    // Studio artifacts are device-local — never stemmable (a stem job would chain into a
    // rip; see STUDIO_ID). 400, mirroring /rip.
    if (isStudioId(songId)) {
      console.error(`  stemify: rejected studio id ${songId} (device-local artifact, never stemmed)`);
      return send(res, 400, { error: 'studio ids are device-local (not stemmable)' });
    }
    const r = acceptStem(songId, ripFromCloud);
    if (r.status === 'unknown') return send(res, 404, { error: 'unknown songId' });
    if (r.status === 'ineligible') return send(res, 200, { jobId: null, songId, phase: 'ineligible' });
    if (r.status === 'ready') return send(res, 200, { jobId: null, songId, phase: 'ready', stems: manifest[songId].stems });
    return send(res, 200, jobView(r.job));
  }
  // POST /lyricsify {songId, force?} — transcribe ONE stemmed song's vocals into timed lyrics
  // (fire-and-forget cloud job). Refuses a song with no manifest entry (404) or no vocals stem
  // (400 — Stemify first); returns already-done for fresh lyrics unless force:true; else queues.
  if (path === '/lyricsify' && req.method === 'POST') {
    const { songId, force } = await readJson(req).catch(() => ({}));
    const e = songId && manifest[songId];
    if (!e) return send(res, 404, { error: 'unknown songId' });
    if (!e.stems || !e.stems.vocals) return send(res, 400, { error: 'no vocals stem — stemify first' });
    if (!force && e.lyrics && (e.lyricsVersion ?? 0) >= LYRICS_VERSION)
      return send(res, 200, { ok: true, alreadyDone: true, songId, lyrics: e.lyrics, lyricsModel: e.lyricsModel, lyricsVersion: e.lyricsVersion });
    if (!CFG.lyricsOffload) return send(res, 503, { error: 'lyrics offload is disabled (POCKETDJ_LYRICS_OFFLOAD=0)' });
    offloadLyrics(songId, { force: !!force });
    return send(res, 200, { ok: true, queued: true, songId });
  }
  // POST /stemify-custom?id=<dmx_|smp_|lp_|ptn_|tk_|slc_...>&ext=<m4a|...> (raw audio body) —
  // separate DEVICE-LOCAL audio the catalog has never seen (the Demuxer's imported files +
  // performance media). The body streams to a temp file (size-capped), the job rides the
  // SAME conc-1 stem queue (defers behind live captures), and the stems land on the public
  // bucket under rips/stems/<id>/ with the keys returned ON THE JOB — no manifest stamp.
  // NOTE this deliberately BYPASSES the studio-id fence: that fence exists because /stemify
  // would chain into a rip (live-searching a garbage title); here the audio is uploaded, so
  // there is nothing to rip and studio ids are exactly the intended clients.
  if (path === '/stemify-custom' && req.method === 'POST') {
    const id = String(url.searchParams.get('id') || '');
    if (!CUSTOM_STEM_ID.test(id)) return send(res, 400, { error: 'bad custom stem id' });
    const extRaw = String(url.searchParams.get('ext') || 'm4a').toLowerCase();
    const ext = /^[a-z0-9]{1,5}$/.test(extRaw) ? extRaw : 'm4a';
    const existingId = stemInflight.get(id);
    if (existingId && jobs.has(existingId)) return send(res, 200, jobView(jobs.get(existingId)));
    const local = join(CFG.tmp, `custom-${id}.${ext}`);
    try { await readBodyToFile(req, local, CUSTOM_STEM_MAX_BYTES); }
    catch (e) { try { rmSync(local); } catch { /* ignore */ } return send(res, 413, { error: e.message }); }
    const job = { jobId: randomUUID(), songId: id, kind: 'stem-custom', phase: 'queued', createdAt: Date.now() };
    jobs.set(job.jobId, job);
    stemInflight.set(id, job.jobId);
    customStemSrc.set(id, local);
    setPhase(job, 'queued');
    enqueueStem(id);
    return send(res, 200, jobView(job));
  }
  // POST /stemify-collection {songIds:[...], ripFromCloud?, confirmLarge?} — batch Stemify,
  // mirroring /rip-collection with the rip/cut→stem chain in acceptStem. Size-capped (a Pocket
  // DAG or large playlist could otherwise enqueue a multi-day job); re-send with confirmLarge.
  if (path === '/stemify-collection' && req.method === 'POST') {
    const { songIds, ripFromCloud, confirmLarge } = await readJson(req);
    const all = Array.isArray(songIds) ? [...new Set(songIds)] : [];
    // Studio artifacts: skip + continue, mirroring /rip-collection (see STUDIO_ID).
    const studio = all.filter(isStudioId);
    if (studio.length) console.error(`  stemify-collection: skipped ${studio.length} studio id(s) (device-local artifacts): ${studio.join(', ')}`);
    const ids = all.filter((id) => !isStudioId(id));
    if (ids.length > CFG.stemCollectionCap && !confirmLarge)
      return send(res, 200, { needsConfirm: true, count: ids.length, cap: CFG.stemCollectionCap,
        message: `${ids.length} songs — this is a long job; re-send with confirmLarge:true` });
    const results = ids.map((id) => { const r = acceptStem(id, ripFromCloud);
      return { songId: id, status: r.status, jobId: r.job ? viewId(r.job) : null }; });
    const counts = results.reduce((c, r) => { c[r.status] = (c[r.status] || 0) + 1; c.total++; return c; },
      { ready: 0, queued: 0, inflight: 0, ripping: 0, needsCut: 0, ineligible: 0, unknown: 0, total: 0 });
    return send(res, 200, { results, counts });
  }
  // POST /stemify-cancel {songIds:[...]} — STOP. Cancels queued/active stem jobs AND routes the
  // chained rip through cancelOne so a stopped Stemify never leaves a rip capturing. Same
  // {canceled|notFound|alreadyDone} envelope as /rip-cancel.
  if (path === '/stemify-cancel' && req.method === 'POST') {
    const { songIds } = await readJson(req);
    const ids = Array.isArray(songIds) ? [...new Set(songIds)] : [];
    const canceledAlbums = new Set();
    const results = ids.map((songId) => ({ songId, status: cancelStemOne(songId, canceledAlbums) }));
    const counts = results.reduce((c, r) => { c[r.status] = (c[r.status] || 0) + 1; c.total++; return c; },
      { canceled: 0, notFound: 0, alreadyDone: 0, total: 0 });
    return send(res, 200, { results, counts });
  }
  // POST /backfill-stems {confirmLarge?} — re-stem STALE entries only (version < STEMS_VERSION
  // OR a model swap). Single-flight (its own stemBackfillRunning, not the cut backfill flag);
  // candidate-capped so it can never silently kick a full-corpus run (re-send with confirmLarge
  // to stem a whole large set — e.g. a full catalog backfill). Seeds the durable conc-1 queue.
  if (path === '/backfill-stems' && req.method === 'POST') {
    const { confirmLarge } = await readJson(req).catch(() => ({}));
    const candidates = Object.values(manifest).filter((e) => wantStems(e)).length;
    if (candidates > CFG.stemCollectionCap && !confirmLarge)
      return send(res, 200, { ok: false, needsConfirm: true, candidates, cap: CFG.stemCollectionCap,
        model: CFG.demucsModel, version: STEMS_VERSION });
    if (!stemBackfillRunning) { stemBackfillRunning = true; backfillStems().finally(() => { stemBackfillRunning = false; }); }
    return send(res, 200, { ok: true, candidates, model: CFG.demucsModel, version: STEMS_VERSION, running: stemBackfillRunning });
  }
  // POST /backfill-analysis {confirmLarge?} — analyze every DIGITAL ripped song that still lacks
  // bpm (never analyzed OR analyzed-with-null-bpm from a broken local Docker). Offloads to the
  // cloud workers. Candidate-capped; re-send with confirmLarge for a full-catalog sweep.
  if (path === '/backfill-analysis' && req.method === 'POST') {
    const { confirmLarge } = await readJson(req).catch(() => ({}));
    const candidates = Object.values(manifest).filter(wantAnalysis).length;
    if (candidates > CFG.stemCollectionCap && !confirmLarge)
      return send(res, 200, { ok: false, needsConfirm: true, candidates, cap: CFG.stemCollectionCap, offload: CFG.analysisOffload });
    if (!analysisBackfillRunning) { analysisBackfillRunning = true; backfillAnalysis().finally(() => { analysisBackfillRunning = false; }); }
    return send(res, 200, { ok: true, candidates, offload: CFG.analysisOffload, running: analysisBackfillRunning });
  }
  // POST|GET /backfill-timbre {confirmLarge?} — enqueue cloud timbre analysis for every song with
  // audio and no current-version vector. Candidate-capped exactly like /backfill-analysis so it
  // can never silently kick a full-corpus run.
  if (path === '/backfill-timbre' && (req.method === 'POST' || req.method === 'GET')) {
    const body = req.method === 'POST' ? await readJson(req).catch(() => ({})) : {};
    const confirmLarge = !!body.confirmLarge || url.searchParams.get('confirmLarge') === '1';
    if (!CFG.timbreOffload) return send(res, 503, { error: 'timbre offload is disabled (POCKETDJ_TIMBRE_OFFLOAD=0)' });
    const candidates = timbreCandidates().length;
    if (candidates > CFG.stemCollectionCap && !confirmLarge)
      return send(res, 200, { ok: false, needsConfirm: true, candidates, cap: CFG.stemCollectionCap });
    if (!timbreBackfillRunning) {
      timbreBackfillRunning = true;
      backfillTimbre({}).finally(() => { timbreBackfillRunning = false; });
    }
    return send(res, 200, { ok: true, candidates, running: timbreBackfillRunning, ...timbreHealth(manifest) });
  }
  // POST /analyze-timbre {songIds:[…], force?} — the EVENT-DRIVEN entry point the app calls when
  // songs are ADDED TO A COLLECTION. Cheap, idempotent, non-blocking, deduped by song id: ids that
  // are already analysed, or that have no audio yet, are a NO-OP (a no-audio song is covered by
  // the on-capture hook when it IS ripped, so a 500-song add can never trigger 500 captures).
  if (path === '/analyze-timbre' && req.method === 'POST') {
    const body = await readJson(req).catch(() => ({}));
    const ids = Array.isArray(body.songIds) ? body.songIds.slice(0, 5000) : [];
    if (!CFG.timbreOffload) return send(res, 503, { error: 'timbre offload is disabled' });
    // `force` IS AN ADMIN CAPABILITY, not a request parameter. wantTimbre-filtering is the ONLY
    // reason this route is safe to leave user-tier: it makes a 5,000-id post a no-op for anything
    // already analysed. `force` turns that off AND rides `dedup:false` through to the worker,
    // disabling the S3 skip too — one anonymous POST would then be 5,000 real re-analyses and a
    // three-instance fleet, on a server that is PUBLIC-BY-DEFAULT behind a tokenless Funnel.
    // Refuse it rather than silently downgrading, so a legitimate admin force is never a silent
    // no-op. (/backfill-timbre stays the admin-gated bulk path.)
    const force = !!body.force;
    if (force && !adminAuthed(req)) return send(res, 403, { error: 'force requires the admin token' });
    const eligible = ids.filter((id) => manifest[id] && (force || wantTimbre(manifest[id])));
    offloadTimbre(eligible, { force });                  // fire-and-forget: never block the add
    return send(res, 200, { ok: true, requested: ids.length, enqueued: eligible.length, force });
  }
  // GET|POST /backfill-lyrics {confirmLarge?} — transcribe every stemmed song that lacks fresh
  // timed lyrics (offloads to the cloud workers). Candidate-capped like /backfill-analysis; re-send
  // with confirmLarge (POST body or ?confirmLarge=1) for a full-corpus sweep. GET is curl-friendly.
  if (path === '/backfill-lyrics' && (req.method === 'POST' || req.method === 'GET')) {
    const body = req.method === 'POST' ? await readJson(req).catch(() => ({})) : {};
    const confirmLarge = !!body.confirmLarge || url.searchParams.get('confirmLarge') === '1' || url.searchParams.get('confirmLarge') === 'true';
    if (!CFG.lyricsOffload) return send(res, 503, { error: 'lyrics offload is disabled (POCKETDJ_LYRICS_OFFLOAD=0)' });
    const candidates = Object.values(manifest).filter(wantLyrics).length;
    if (candidates > CFG.stemCollectionCap && !confirmLarge)
      return send(res, 200, { ok: false, needsConfirm: true, candidates, cap: CFG.stemCollectionCap, offload: CFG.lyricsOffload });
    if (!lyricsBackfillRunning) { lyricsBackfillRunning = true; backfillLyrics().finally(() => { lyricsBackfillRunning = false; }); }
    return send(res, 200, { ok: true, candidates, offload: CFG.lyricsOffload, running: lyricsBackfillRunning });
  }
  // POST /rip-cancel {songIds:[...]} — Feature 1 STOP RIP. Cancels still-queued matching
  // jobs (splice queue + clear inflight + delete durable file) and KILLS the in-flight
  // capture child when a matching job is the currently-running one. Idempotent; returns a
  // per-song {canceled|notFound|alreadyDone} (same envelope shape as /rip-collection).
  // Resolves cancellations ALBUM-FIRST so every analog-album sibling in the batch reports
  // canceled (a single analog job covers every song of its album; the first sibling's
  // cancel removes the shared inflight entry, so subsequent siblings would otherwise miss).
  if (path === '/rip-cancel' && req.method === 'POST') {
    const { songIds, ahead } = await readJson(req);
    const ids = Array.isArray(songIds) ? [...new Set(songIds)] : [];
    const canceledAlbums = new Set(); // albumIds whose analog job we canceled this request
    const status = ids.map((songId) => cancelOne(songId, canceledAlbums, { ahead: !!ahead }));
    const results = ids.map((songId, i) => {
      let s = status[i];
      // Album-first fill: a sibling that missed its own lookup but whose album was canceled
      // in THIS request still reports canceled. `!song.variant`: a variant row inherits its
      // base's analog albumId but its jobs are per-song — it is never covered by an album
      // cancellation, so it must not report 'canceled' off one.
      if (s === 'notFound') {
        const song = songById.get(songId);
        if (song && !song.variant && !manifest[songId] && song.albumId && canceledAlbums.has(song.albumId)) s = 'canceled';
      }
      return { songId, status: s };
    });
    const counts = results.reduce((c, r) => { c[r.status] = (c[r.status] || 0) + 1; c.total++; return c; },
      { canceled: 0, demoted: 0, notFound: 0, alreadyDone: 0, total: 0 });
    return send(res, 200, { results, counts });
  }
  // POST /rip-repair {songIds?, apply?:false, all?:false, force?:false} — ADMIN. Repair captures
  // that were under/over-ripped (the length guard's rule applied to the manifest's MEASURED
  // durationMs vs the catalog length; see lib/rip-length-guard.mjs).
  //   audit (default, dry run): list the violating per-song captures (optionally only songIds).
  //   apply: for each target, drop the manifest entry (one save), delete the rip object and every
  //     derived artifact (stems/<id>/*, analysis + lyrics + timbre sidecars, waveform), then
  //     re-enqueue the rip via acceptRip. Targets = songIds that violate the rule (force:true
  //     takes songIds as-is), or — only with all:true — every audited violation.
  // Refuses ids with a rip/stem in flight or already mid-repair, analog/album entries, and ids
  // with no manifest entry. The re-rip's stems/lyrics/timbre offloads run with dedup OFF (see
  // the `repaired` state). Every action is logged.
  if (path === '/rip-repair' && req.method === 'POST') {
    const body = await readJson(req).catch(() => ({}));
    const songIds = Array.isArray(body.songIds) ? [...new Set(body.songIds.map(String))] : null;
    const audit = auditManifestLengths(manifest, (id) => findSongOrVariant(id), { cfg: LENGTH_GUARD, songIds });
    console.error(`  rip-repair audit: scanned ${audit.scanned}, ${audit.violations.length} violation(s) `
      + `${JSON.stringify(audit.skipped)}${songIds ? ` (ids: ${songIds.join(',')})` : ''}`);
    if (!body.apply) return send(res, 200, { ok: true, mode: 'audit', ...audit, guard: LENGTH_GUARD });

    if (!songIds && !body.all) return send(res, 400, { error: 'apply needs songIds (or all:true to repair every audited violation)' });
    const violating = new Set(audit.violations.map((v) => v.songId));
    const candidates = songIds || [...violating];
    const results = [];
    const targets = [];
    for (const id of candidates) {
      const e = manifest[id];
      let refused = null;
      if (!e) refused = 'not-in-manifest';
      else if (e.source === 'analog' || e.key !== `rips/${id}.mp3`) refused = 'not-a-per-song-capture';
      else if (repairing.has(id)) refused = 'repair-in-flight';
      else if (inflight.has(id) || stemInflight.has(id)) refused = 'in-flight';
      else if (!violating.has(id) && !body.force) refused = 'passes-length-guard';
      if (refused) { results.push({ songId: id, status: 'refused', reason: refused }); console.error(`  rip-repair refused ${id}: ${refused}`); continue; }
      targets.push(id);
    }
    if (!targets.length) return send(res, 200, { ok: true, mode: 'apply', results, audit: audit.violations });

    // 1. Drop the entries in ONE manifest save, so nothing points at the objects we delete next.
    const saved = {};
    const now = Date.now();
    for (const id of targets) {
      repairing.add(id);
      saved[id] = manifest[id];
      delete manifest[id];
      repaired[id] = { at: now, rip: true, stems: true, lyrics: true, timbre: true };
      timbreDone.delete(id);   // the in-memory corpus row describes the deleted audio too
      console.error(`  rip-repair ${id}: dropping manifest entry (durationMs ${saved[id].durationMs ?? '?'})`);
    }
    saveRepaired();
    if (!(await saveManifest())) {
      for (const id of targets) { manifest[id] = saved[id]; delete repaired[id]; repairing.delete(id); }
      saveRepaired();
      console.error('  rip-repair: manifest save FAILED — entries restored, nothing deleted');
      return send(res, 502, { error: 'manifest save failed; nothing changed' });
    }
    // 2. Delete the capture + every derived artifact; 3. re-enqueue the rip.
    for (const id of targets) {
      const { objects, prefixes } = repairTargetsFor(id, saved[id], { timbreVersions: [...new Set([1, TIMBRE_VERSION])] });
      const errors = [];
      await Promise.all([
        ...objects.map((k) => aws(['s3', 'rm', `s3://${CFG.bucket}/${k}`, '--only-show-errors'])
          .then(() => console.error(`  rip-repair ${id}: deleted s3://${CFG.bucket}/${k}`))
          .catch((err) => errors.push(`${k}: ${String(err.message).trim().slice(0, 200)}`))),
        ...prefixes.map((p) => aws(['s3', 'rm', `s3://${CFG.bucket}/${p}`, '--recursive', '--only-show-errors'])
          .then(() => console.error(`  rip-repair ${id}: deleted s3://${CFG.bucket}/${p}*`))
          .catch((err) => errors.push(`${p}*: ${String(err.message).trim().slice(0, 200)}`))),
      ]);
      for (const er of errors) console.error(`  ⚠ rip-repair ${id}: delete failed ${er}`);
      repairing.delete(id);
      const r = acceptRip(id);
      console.error(`  rip-repair ${id}: re-rip ${r.status}${r.job ? ` job=${r.job.jobId.slice(0, 8)}` : ''}`);
      results.push({ songId: id, status: 'repaired', rip: r.status, jobId: r.job ? r.job.jobId : null,
        deleted: [...objects, ...prefixes.map((p) => `${p}*`)], errors });
    }
    return send(res, 200, { ok: true, mode: 'apply', results, audit: audit.violations });
  }
  // POST /analysis {songId, key?, bpm, musicalKey, camelot, waveform, durationMs?, beatgrid?, beatgridKey?}
  // External analysis submission (the batch tool, for skill-ripped songs). Merges into
  // the manifest (creating the entry if a `key` is supplied for a freshly-uploaded mp3).
  if (path === '/analysis' && req.method === 'POST') {
    const a = await readJson(req);
    if (!a.songId) return send(res, 400, { error: 'songId required' });
    const e = manifest[a.songId] || (a.key ? { key: a.key, ext: 'mp3', source: a.source || 'digital', rippedAt: Date.now() } : null);
    if (!e) return send(res, 404, { error: 'unknown songId and no key to create it' });
    if (a.bpm != null) e.bpm = a.bpm;
    if (a.musicalKey != null) e.musicalKey = a.musicalKey;
    if (a.camelot != null) e.camelot = a.camelot;
    if (a.waveform) e.waveform = a.waveform;
    if (a.durationMs != null) e.durationMs = a.durationMs;
    // Beat-grid scalars (+ optional sidecar key) — stamps analysisVersion so /backfill-beatgrids skips it.
    if (a.beatgrid && typeof a.beatgrid === 'object') applyBeatgrid(e, { beatgrid: a.beatgrid, beatgridKey: a.beatgridKey });
    e.analyzed = true;
    manifest[a.songId] = e;
    await saveManifest();
    // ITEM 10: external analysis of a cloud (digital) rip → fold into the public catalog.
    if (isCloudAnalogEntry(a.songId)) requestPublicFold();
    return send(res, 200, { ok: true, songId: a.songId });
  }
  // POST /ingest-digital {entries:[{songId, key, source:'digital', albumId?, ext?, durationMs?,
  //   bytes?, rippedAt?, bpm?, musicalKey?, camelot?, waveform?, beatgrid?, beatgridKey?,
  //   name?, artist?}]} — the digital-files indexer's batch seed for PRE-RIPPED songs whose audio
  // is already uploaded to rips/<songId>.mp3. Upserts every entry into the live manifest (so the
  // app streams/burns them with zero rip step), stamps analysis fields, saves ONCE, and registers
  // a minimal songById/songsByAlbum record per song so /backfill-stems (acceptStem) can enqueue
  // WITHOUT a restart. Digital songs carry their OWN catalog (digital-index.json) so this never
  // triggers the cloud-analog public fold. This is the same endpoint the future in-app
  // "add digital source" trigger will call (see docs/design/digital-files-source.md §9).
  if (path === '/ingest-digital' && req.method === 'POST') {
    const body = await readJson(req);
    const entries = Array.isArray(body.entries) ? body.entries : [];
    let added = 0, updated = 0, skipped = 0;
    const toAnalyze = []; // digital entries that arrived WITHOUT analysis → self-heal via the cloud
    for (const a of entries) {
      if (!a.songId || !a.key) { skipped++; continue; }
      const existed = !!manifest[a.songId];
      const e = manifest[a.songId] || {};
      e.key = a.key;
      e.ext = a.ext || 'mp3';
      e.source = 'digital';
      e.startMs = null;                       // per-song file, not a windowed album cut
      if (a.albumId != null) e.albumId = a.albumId;
      if (a.durationMs != null) e.durationMs = a.durationMs;
      if (a.bytes != null) e.bytes = a.bytes;
      e.rippedAt = a.rippedAt || e.rippedAt || Date.now();
      if (a.bpm != null) e.bpm = a.bpm;
      if (a.musicalKey != null) e.musicalKey = a.musicalKey;
      if (a.camelot != null) e.camelot = a.camelot;
      if (a.waveform) e.waveform = a.waveform;
      if (a.beatgrid && typeof a.beatgrid === 'object') applyBeatgrid(e, { beatgrid: a.beatgrid, beatgridKey: a.beatgridKey });
      if (a.bpm != null || a.musicalKey != null || a.beatgrid) e.analyzed = true;
      manifest[a.songId] = e;
      existed ? updated++ : added++;
      // SELF-HEALING cloud analysis: the digital indexer now only stages+uploads the mp3 (no local
      // Docker/librosa pass), so an entry arrives with no bpm/beat grid. wantAnalysis flags it and
      // enqueueAnalysis offloads it to the cloud workers (offloadAnalysis → SQS); pumpStemResults
      // folds bpm/key/camelot/beat grid/waveform back into the manifest. An entry that ALREADY
      // carries analysis (bpm etc.) is skipped — same idempotent gate /backfill-analysis uses.
      if (wantAnalysis(e)) toAnalyze.push(a.songId);
      // Register/refresh a minimal catalog record so acceptStem (consumed by /backfill-stems) finds
      // the song this process lifetime; public/digital-index.json in RIP_SOURCES makes it durable
      // across restarts (loadCatalog). Refresh on EVERY ingest (not just first) so a re-ingest with
      // corrected metadata doesn't leave a stale in-memory record.
      const prev = songById.get(a.songId);
      const rec = { id: a.songId, albumId: a.albumId ?? prev?.albumId ?? null,
        name: a.name || prev?.name || '', artist: a.artist || prev?.artist || '',
        length: a.durationMs ?? prev?.length ?? null, sourceType: 'digital', sourceName: 'My Digital' };
      songById.set(a.songId, rec);
      if (rec.albumId) {
        if (!songsByAlbum.has(rec.albumId)) songsByAlbum.set(rec.albumId, []);
        const arr = songsByAlbum.get(rec.albumId);
        const i = arr.findIndex((x) => x.id === a.songId);
        if (i >= 0) arr[i] = rec; else arr.push(rec);   // replace in place — never duplicate
      }
    }
    if (added || updated) await saveManifest();
    for (const id of toAnalyze) enqueueAnalysis(id); // fire-and-forget: SQS offload (or local conc-1 if offload off)
    offloadTimbre(toAnalyze);                        // ON-INGEST: an imported digital file gets its rec vector too
    return send(res, 200, { ok: true, added, updated, skipped, total: entries.length, analysisQueued: toAnalyze.length, cached: Object.keys(manifest).length });
  }
  // POST /am-sync — kick an Apple Music (Local) library check and return IMMEDIATELY with a
  // jobId (mirrors POST /rip's accept-and-poll shape). The check runs fire-and-forget; the
  // app polls GET /am-sync/<id> for the result set. A 404 here ⇒ older server ⇒ the client
  // surfaces "Server too old".
  if (path === '/am-sync' && req.method === 'POST') {
    const job = newSyncJob();
    const phase = job.phase; // snapshot 'queued' BEFORE the kick (runAmCheck's sync prefix mutates it)
    runAmCheck(job).catch((e) => { job.error = String(e?.message || e); setSyncPhase(job, 'error'); });
    return send(res, 200, { jobId: job.jobId, phase });
  }
  // GET /am-sync/<id> — poll the sync job's full result set (the app/agent contract). Falls
  // back to the on-disk mirror so a mid-poll server restart still resolves the job.
  const sm = path.match(/^\/am-sync\/([^/]+)$/);
  if (sm && req.method === 'GET') {
    const id = decodeURIComponent(sm[1]);
    const st = syncJobs.get(id) || readSyncJobFile(id);
    if (!st) return send(res, 404, { error: 'unknown sync job' });
    return send(res, 200, {
      jobId: st.jobId, phase: st.phase, message: st.message || null, error: st.error || null,
      result: st.result || null,
    });
  }
  return send(res, 404, { error: 'not found' });
});

console.error('PocketDJ rip-server starting…');
loadCatalog();
warmLibIndex(); // parse the Apple Music library off the request path (cloud-rip probe)
if (!(await loadManifest())) ensureManifestRetry();
// The queue is restored BEFORE the listener opens, whatever the manifest state: a restarted job is visible to its
// app at once (status-only while the manifest is unavailable; queued when it loads). Analysis and stems need the manifest.
resumePending(); // re-enqueue any rip requests left pending by a previous run
if (manifestLoaded) {
resumeAnalysis(); // analyze any ripped songs that don't have bpm/key/waveform yet
resumeStems(); // re-drive any stem requests left pending by a previous run
}
// Index-vs-storage check: first pass shortly after boot, then every 6h (RIP_ORPHAN_SWEEP=0 disables).
if (process.env.RIP_ORPHAN_SWEEP !== '0') {
  setTimeout(() => sweepOrphans({ apply: process.env.RIP_ORPHAN_ADOPT !== '0' }), 90_000).unref?.();
  setInterval(() => sweepOrphans({ apply: process.env.RIP_ORPHAN_ADOPT !== '0' }), 6 * 3600_000).unref?.();
}
if (CFG.stemOffload || CFG.analysisOffload || CFG.lyricsOffload) { pumpStemResults(); pumpStemDlq(); setInterval(reapStaleOffloadStems, 5 * 60_000).unref?.(); } // consume results + dead-letters; reap stuck jobs (any offload family keeps the fold alive)
if (CFG.timbreOffload) {
  pumpTimbreResults(); pumpTimbreDlq();
  // RECONCILE BEFORE ANYTHING READS THE BACKLOG: both the staleness signal and the sweep are
  // wrong until the durable corpus has been folded into the manifest as stamps.
  await reconcileTimbre();
  logTimbreStaleness();
  sweepTimbre();                                          // T3 BACKSTOP: catch anything the event triggers missed
  setInterval(() => { logTimbreStaleness(); sweepTimbre(); }, CFG.timbreSweepMs).unref?.();
}
server.listen(CFG.port, () => {
  console.error(`✓ listening on http://localhost:${CFG.port}  (analogBase=${CFG.analogBase}, bucket=${CFG.bucket}, auth=${CFG.token ? 'on' : 'off'})`);
});
if (captureSlots.length > 1) console.error(`  capture slots: ${captureSlots.map((sl) => sl.id).join(', ')}`);
startCaptureSync();

// ---------------- scratch GC (reclaim leftover working files) ----------------
// The capture/transcode paths write scratch into CFG.tmp — whole-album transcodes
// (`<albumId>.mp3`), digital-capture dirs (`out-<songId>/`), HLS live segments
// (`live/<songId>/`), and analysis/stem work dirs (`ana-*` / `stem-*`). Nothing re-reads them
// once a rip completes (re-cuts read the original from analogBase; durable outputs live on S3),
// and a watchdog-killed rip leaks them entirely — so left unmanaged they pile up (this hit
// ~4 GB before the first manual sweep). Periodically delete scratch whose mtime is older than
// the TTL: a FRESH mtime means an in-flight rip/stream (skipped), as is the currently-active
// job's scratch. Durable state (queue/stem-queue/jobs/sync-jobs, manifest.json) is never touched.
const SCRATCH_TTL_MS = Math.max(5, parseInt(process.env.POCKETDJ_SCRATCH_TTL_MIN || '60', 10)) * 60_000;
const GC_KEEP_DIRS = new Set(['queue', 'stem-queue', 'jobs', 'sync-jobs', 'live']);
function sweepScratch() {
  const now = Date.now();
  const activeSongs = captureSlots.map((sl) => sl.busy && jobs.get(sl.jobId)?.songId).filter(Boolean);
  const stale = (p) => { try { return now - statSync(p).mtimeMs > SCRATCH_TTL_MS; } catch { return false; } };
  let n = 0;
  const drop = (p) => { try { rmSync(p, { recursive: true, force: true }); n++; } catch { /* best-effort */ } };
  let entries = [];
  try { entries = readdirSync(CFG.tmp, { withFileTypes: true }); } catch { return; }
  for (const d of entries) {
    const name = d.name, full = join(CFG.tmp, name);
    if (activeSongs.some((a) => name.includes(a))) continue;               // never an active job's scratch
    if (d.isDirectory()) {
      if (GC_KEEP_DIRS.has(name)) continue;                               // durable state / the live root
      if (/^(out-|ana-|stem-)/.test(name) && stale(full)) drop(full);     // capture + analysis/stem work dirs
    } else if (name !== 'manifest.json'
               && (name.endsWith('.mp3') || name.endsWith('.csv') || name.endsWith('.index.json'))
               && stale(full)) {
      drop(full);                                                         // album/cut/grid transcodes + worker scratch
    }
  }
  try {                                                                    // stale HLS live/<songId> dirs (keep the `live` root)
    for (const d of readdirSync(HLS_DIR, { withFileTypes: true }))
      if (d.isDirectory() && !activeSongs.includes(d.name) && stale(join(HLS_DIR, d.name))) drop(join(HLS_DIR, d.name));
  } catch { /* no live dir yet */ }
  if (n) console.error(`  scratch-gc: removed ${n} stale item(s) (older than ${Math.round(SCRATCH_TTL_MS / 60000)}min)`);
}
sweepScratch();                                        // reclaim leftovers from the previous run at startup
setInterval(sweepScratch, 30 * 60_000).unref();        // + steady-state sweep every 30 min (unref: never blocks exit)
// Same cadence for the Apple Music audit artifacts (snapshots + change-sets). Riding the
// existing sweep rather than adding a launchd job keeps the writer and the pruner in ONE
// process, so they can never disagree about which directory they are talking about.
pruneArtifacts();
setInterval(() => pruneArtifacts(), 30 * 60_000).unref();

// ---------------- daily 04:00 AM-sync scheduler (self-rearming setTimeout) ----------------
// The server is always up (Tailscale-exposed, externally supervised), so an in-process timer
// is the simplest scheduler — no launchd needed, matches house style (unref'd setTimeout).
// SELF-REARMING (recompute ms-to-next-04:00 on each fire) is DST- + missed-run-tolerant; a
// plain setInterval would drift. Idempotent: the amCheckRunning guard prevents overlap with a
// manual POST /am-sync, and re-arming just schedules the following 04:00 after a sleep/miss.
// The change-set it produces is consumed by the app (Settings button) + the cron Claude-agent.
function msUntilNext(hour = 4, now = new Date()) {
  const next = new Date(now);
  next.setHours(hour, 0, 0, 0);
  if (next <= now) next.setDate(next.getDate() + 1);
  return next - now;
}
function scheduleDailyAmCheck() {
  const t = setTimeout(async () => {
    try {
      if (!amCheckRunning) {
        const job = newSyncJob(); // internal (not exposed via an endpoint)
        console.error('  am-sync: 04:00 scheduled check starting…');
        await runAmCheck(job).catch((e) => console.error('  am-sync 04:00 check failed:', e.message));
      }
    } finally {
      scheduleDailyAmCheck(); // re-arm for the NEXT 04:00
    }
  }, msUntilNext(4));
  t.unref?.();
}
// DISABLED: the nightly Apple Music catalog sync now runs scripts/am-sync-nightly.sh (launchd
// timer at 04:00) via the fast incremental am-incremental-sync.mjs — see that script. The old
// in-process 04:00 scheduler would double-run (and the change-set/full-rebuild path it drove is
// retired). Opt back in for the legacy change-set flow only by setting POCKETDJ_ENABLE_LEGACY_AMCHECK=1.
if (process.env.POCKETDJ_ENABLE_LEGACY_AMCHECK === '1' && process.env.POCKETDJ_DISABLE_SCHEDULER !== '1') scheduleDailyAmCheck();
