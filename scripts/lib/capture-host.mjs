// capture-host — a SECOND Apple Music capture host (Levi's MacBook Air) for the rip server.
//
// The rip server (iMac) owns the queue, the S3 manifest and every post-capture step. A remote
// capture host runs the WHOLE rip-one worker over ssh (capture → transcode → length guard →
// S3 upload) and prints its `RESULT {...}` line on stdout. The iMac parses that line and folds
// it exactly like a local RESULT. The remote NEVER reads or writes the manifest, never runs a
// rip server, and never gets a manifest path (see remoteRipOneCommand — there is no such arg).
//
// Everything that touches ssh/rsync/osascript for a remote host lives here so rip-one.mjs, the
// rip server and the e2e tests share one implementation. Binaries are env-overridable
// (POCKETDJ_SSH_BIN / POCKETDJ_RSYNC_BIN) so tests can substitute a local stub.
//
// Host config (env POCKETDJ_CAPTURE_HOSTS, else ~/.pocketdj/capture-hosts.json), a JSON array:
//   [{"name":"air","ssh":"enterprise@100.114.190.91","repo":"~/forges/levi/pocketdj",
//     "awsProfile":"pocketdj-rips-writer","libraryXml":"~/.pocketdj/capture/apple-music-library.xml",
//     "enabled":true}]
// No hosts configured ⇒ no remote slots (today's behaviour exactly).
import { spawn, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join, dirname, relative } from 'node:path';
import { homedir } from 'node:os';
import { ALIVE_SCRIPT } from './music-health.mjs';

export const REMOTE_PATH = '/opt/homebrew/bin';
export const DEFAULT_AWS_PROFILE = 'pocketdj-rips-writer';
export const DEFAULT_REMOTE_REPO = '~/forges/levi/pocketdj';
export const DEFAULT_LIBRARY_XML = '~/.pocketdj/capture/apple-music-library.xml';
export const SSH_OPTS = ['-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'ServerAliveInterval=15'];
export const sshBin = () => process.env.POCKETDJ_SSH_BIN || 'ssh';
export const rsyncBin = () => process.env.POCKETDJ_RSYNC_BIN || 'rsync';

// Values that end up UNQUOTED in the remote shell (paths with ~) or as ssh targets are
// whitelisted, so a config typo can never inject a command.
const SAFE_NAME = /^[A-Za-z0-9_-]{1,32}$/;
// A leading '-' would be read by ssh as an option, so the target must start with an alphanumeric.
const SAFE_SSH = /^[A-Za-z0-9_.@:][A-Za-z0-9_.@:-]*$/;
const SAFE_PATH = /^[~A-Za-z0-9_./-]+$/;
const SAFE_PROFILE = /^[A-Za-z0-9_.-]+$/;

export const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

export function normalizeHost(raw, i = 0) {
  const h = raw || {};
  const name = String(h.name || '');
  if (!SAFE_NAME.test(name)) throw new Error(`capture host #${i}: bad name ${JSON.stringify(name)}`);
  const ssh = String(h.ssh || '');
  if (!SAFE_SSH.test(ssh)) throw new Error(`capture host ${name}: bad ssh target`);
  const repo = h.repo || DEFAULT_REMOTE_REPO;
  const libraryXml = h.libraryXml || DEFAULT_LIBRARY_XML;
  const awsProfile = h.awsProfile || DEFAULT_AWS_PROFILE;
  if (!SAFE_PATH.test(repo) || /^[~/]+\/?$/.test(repo)) throw new Error(`capture host ${name}: bad repo path (a bare / or ~ is not a checkout)`);
  if (!SAFE_PATH.test(libraryXml)) throw new Error(`capture host ${name}: bad libraryXml path`);
  if (!SAFE_PROFILE.test(awsProfile)) throw new Error(`capture host ${name}: bad awsProfile`);
  return { name, ssh, repo, libraryXml, awsProfile, enabled: h.enabled !== false };
}

// Env JSON wins over the file. Throws on a malformed config (the caller logs and runs local-only).
export function loadCaptureHosts({ env = process.env, file = join(homedir(), '.pocketdj', 'capture-hosts.json') } = {}) {
  let raw = null;
  if (env.POCKETDJ_CAPTURE_HOSTS) raw = env.POCKETDJ_CAPTURE_HOSTS;
  else if (existsSync(file)) raw = readFileSync(file, 'utf8');
  if (!raw || !raw.trim()) return [];
  const list = JSON.parse(raw);
  if (!Array.isArray(list)) throw new Error('capture hosts must be a JSON array');
  const hosts = list.map((h, i) => normalizeHost(h, i));
  const names = new Set();
  for (const h of hosts) { if (names.has(h.name)) throw new Error(`duplicate capture host ${h.name}`); names.add(h.name); }
  return hosts;
}

// The remote command for a full rip-one run. NOTE what is deliberately absent: no manifest path,
// no status file, no rip-server anything. AWS_PROFILE is the host's WRITE-ONLY profile.
// Every remote command is sent as `sh -c <quoted script>`: the remote login shell (zsh, fish, ...) never
// parses the script, only POSIX sh does. ~ still expands, because the inner sh parses it unquoted.
export const remoteSh = (script) => `sh -c ${shq(script)}`;
export function remoteRipOneCommand(host, workerArgs, { bucket, region }) {
  const args = [
    ...workerArgs.map(shq),
    '--bucket', shq(bucket), '--region', shq(region), '--profile', shq(host.awsProfile),
    '--library-xml', host.libraryXml,   // raw on purpose: ~ must expand in the remote shell
    '--no-hls', '--cleanup',
  ];
  return remoteSh(`export PATH=${REMOTE_PATH}:$PATH AWS_PROFILE=${host.awsProfile}; cd ${host.repo} && node scripts/rip-one.mjs ${args.join(' ')}`);
}

export function runSsh(host, remoteCmd, { timeoutMs = 120_000, onChild, extraArgs = [] } = {}) {
  return new Promise((resolve) => {
    const p = spawn(sshBin(), [...SSH_OPTS, ...extraArgs, host.ssh, remoteCmd], { stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { err += d; });
    if (onChild) onChild(p);
    const timer = setTimeout(() => { try { p.kill('SIGKILL'); } catch { /* gone */ } }, timeoutMs);
    timer.unref?.();
    p.on('error', (e) => { clearTimeout(timer); resolve({ code: -1, signal: null, stdout: out, stderr: err + e.message }); });
    p.on('close', (code, signal) => { clearTimeout(timer); resolve({ code: code ?? -1, signal, stdout: out, stderr: err }); });
  });
}

const lastLineJson = (text, tag) => {
  const lines = String(text || '').split('\n').filter((l) => l.startsWith(tag + ' '));
  if (!lines.length) return null;
  try { return JSON.parse(lines[lines.length - 1].slice(tag.length + 1)); } catch { return null; }
};
const tail = (s, n = 240) => String(s || '').trim().slice(-n);

// Failure classes. A HOST-level failure says the machine (Music, Audio Hijack, the link) is sick,
// not the song: the host is paused and the song is requeued elsewhere without spending a song
// attempt. Song-level reasons (no-match, wrong-track, unplayable-row, length guards, …) are the
// song's problem and go through the normal song retry rules.
// Reasons a host can emit. rip-one maps a skill error matching APPLEEVENT_RE to 'host-applescript-timeout'.
export const APPLEEVENT_RE = /AppleEvent|-1712|-1743|ETIMEDOUT/;
const HOST_LEVEL_REASONS = new Set(['play-not-started', 'ah-not-recording', 'host-unreachable',
  'host-applescript-timeout', 'host-protocol-error', 'host-watchdog-timeout', 'host-system-streak']);
export function isHostLevelFailure(reason) {
  return HOST_LEVEL_REASONS.has(reason);
}
// Reasons a REMOTE may legitimately report. Anything else is replaced by 'system' before it is trusted.
export const KNOWN_REMOTE_REASONS = new Set(['no-match', 'system', 'play-not-started', 'ah-not-recording',
  'host-applescript-timeout', 'wrong-track', 'unplayable-row', 'short-capture', 'long-capture',
  'no-matching-edition', 'play-failed']);
// Result fields a host may fold back. Nothing else from a RESULT reaches the manifest path.
export const RESULT_FIELDS = ['key', 'bytes', 'durationMs', 'measuredMs', 'expectedMs', 'expectedSource',
  'lengthVerdict', 'editionMs', 'trimmedFromMs'];
// Trust boundary: the RESULT must name the job's own song. Returns { ok, fields } or { ok:false, why }.
export function validateRemoteResult(result, songId) {
  if (!result || typeof result !== 'object') return { ok: false, why: 'no result object' };
  if (result.ok !== true) return { ok: false, why: 'not a success' };
  if (result.key !== `rips/${songId}.mp3`) return { ok: false, why: `key ${JSON.stringify(result.key)} is not rips/${songId}.mp3` };
  if (!Number.isFinite(Number(result.bytes)) || Number(result.bytes) <= 0) return { ok: false, why: 'bytes missing' };
  const fields = {};
  for (const k of RESULT_FIELDS) if (result[k] !== undefined) fields[k] = result[k];
  return { ok: true, fields };
}

// Run the worker on the host and return its verdict. A missing RESULT line is an infrastructure
// failure (ssh dropped, host asleep, remote crashed before printing) and is host-level.
export async function runOnCaptureHost({ host, workerArgs, bucket, region, timeoutMs = 60 * 60_000, onChild }) {
  const cmd = remoteRipOneCommand(host, workerArgs, { bucket, region });
  const r = await runSsh(host, cmd, { timeoutMs, onChild });
  const res = lastLineJson(r.stdout, 'RESULT');
  if (res && typeof res.ok === 'boolean') {
    // fromRemote: the reason was reported BY the host, so the caller may apply its whitelist to it.
    return { ok: res.ok, fromRemote: true, result: res, reason: res.ok ? null : (res.reason || 'system'), error: res.error || null, stderr: r.stderr };
  }
  const why = r.signal ? `killed by ${r.signal}` : `ssh exit ${r.code}`;
  return { ok: false, fromRemote: false, result: null, reason: 'host-unreachable', error: `no RESULT from ${host.name} (${why}): ${tail(r.stderr)}`, stderr: r.stderr };
}

// ---- health probe: is Music answering, and is no modal dialog up? ----
// The same library-liveness query the wedge heal uses (music-health.mjs), so there is one definition.
const ALIVE = ALIVE_SCRIPT;
// Sheets on Music's window are where the missing-file "Locate" dialogs live (see music-app-playback-wedge
// memory). Needs Accessibility for System Events; if that is unavailable the dialog check reports
// 'unavailable' rather than failing the probe, and the caller sees that in the result.
const DIALOGS = 'tell application "System Events" to tell process "Music" to return (count of sheets of windows) as text';

function osa(script, ms) {
  return new Promise((resolve) => {
    const p = spawn('osascript', ['-e', script], { stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { err += d; });
    const t = setTimeout(() => { try { p.kill('SIGKILL'); } catch { /* gone */ } resolve({ ok: false, out, err: 'timed out' }); }, ms);
    p.on('error', (e) => { clearTimeout(t); resolve({ ok: false, out, err: e.message }); });
    p.on('close', (code) => { clearTimeout(t); resolve({ ok: code === 0, out: out.trim(), err: err.trim() }); });
  });
}

// Runs HERE (the machine this process is on). Used by the iMac before re-enabling itself, and by
// the remote host through rip-one --probe-music.
export async function probeMusicHere() {
  const alive = await osa(ALIVE, 10_000);
  if (!alive.ok || !alive.out) return { ok: false, reason: `music-unresponsive: ${alive.err.slice(0, 160) || 'no answer'}` };
  const dlg = await osa(DIALOGS, 10_000);
  const n = parseInt(dlg.out, 10);
  if (dlg.ok && n > 0) return { ok: false, reason: `modal-dialog-up (${n} sheet${n === 1 ? '' : 's'})` };
  return { ok: true, reason: null, dialogCheck: dlg.ok ? 'clear' : 'unavailable' };
}

export async function probeHost(host) {
  const r = await runSsh(host, remoteSh(`export PATH=${REMOTE_PATH}:$PATH; cd ${host.repo} && node scripts/rip-one.mjs --probe-music`), { timeoutMs: 40_000 });
  const res = lastLineJson(r.stdout, 'PROBE');
  if (res) return res;
  return { ok: false, reason: `host-unreachable: probe ${r.signal ? `killed by ${r.signal}` : `ssh exit ${r.code}`} ${tail(r.stderr, 160)}` };
}

// Best-effort stop of whatever the remote is doing. Called when /rip-cancel hits a remote job:
// killing the local ssh child alone does not stop Audio Hijack or Music on the Air.
// The pkill patterns use the [r] trick so the remote shell running this line never matches itself.
// Every worker this server starts on a host carries `--capture-job <jobId>` (rip-one passes it on to the
// rip skill too), so a stop can target exactly the owned processes. No broad rip-one / rip.mjs patterns.
// The "[-]" in the pattern keeps the stop's own shell from matching itself.
export const CAPTURE_JOB_MARK = '--capture-job';
const SAFE_JOB = /^[A-Za-z0-9-]{8,64}$/;
export function remoteStopCommand(jobId = null) {
  if (jobId != null && !SAFE_JOB.test(String(jobId))) throw new Error('remoteStop: bad jobId');
  const pat = jobId ? `[-]-capture-job ${jobId}` : '[-]-capture-job ';
  return remoteSh(`export PATH=${REMOTE_PATH}:$PATH; pkill -f ${shq(pat)}; shortcuts run "Rip Stop"; osascript -e 'tell application "Music" to pause'; echo STOPPED`);
}
// Stop whatever this host is doing. ok only when ssh succeeded AND the stop script reached its last line.
// A failed stop (host unreachable) means a capture may still be running there: the caller keeps the slot out.
export async function remoteStop(host, jobId = null) {
  const r = await runSsh(host, remoteStopCommand(jobId), { timeoutMs: 45_000 });
  const ok = r.code === 0 && /STOPPED/.test(r.stdout);
  return { ok, stderr: tail(r.stderr, 160) || (ok ? '' : 'stop did not complete') };
}

// ---- code sync: ONLY what the remote worker needs. Never the whole repo (.claude has GBs of worktrees).
const walk = (dir, out = []) => {
  if (!existsSync(dir)) return out;
  for (const e of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.isFile()) out.push(p);
  }
  return out;
};
export const CAPTURE_SYNC_FILES = (repoRoot) => [
  join(repoRoot, 'scripts/rip-one.mjs'),
  join(repoRoot, 'scripts/dump-apple-music-library.mjs'),
  ...walk(join(repoRoot, 'scripts/lib')),
  ...walk(join(repoRoot, '.claude/skills/rip')),
  join(repoRoot, 'package.json'),
].filter((p) => existsSync(p)).sort();

export function captureCodeHash(repoRoot) {
  const h = createHash('sha256');
  for (const f of CAPTURE_SYNC_FILES(repoRoot)) {
    h.update(relative(repoRoot, f)); h.update('\0'); h.update(readFileSync(f)); h.update('\0');
  }
  return h.digest('hex');
}

const rsyncOnce = (args) => new Promise((resolve) => {
  const p = spawn(rsyncBin(), args, { stdio: ['ignore', 'pipe', 'pipe'] });
  let err = '';
  p.stderr.on('data', (d) => { err += d; });
  p.on('error', (e) => resolve({ ok: false, err: e.message }));
  p.on('close', (code) => resolve({ ok: code === 0, err: tail(err, 200) }));
});

// Mirror the worker's code into the remote repo. The --delete is scoped to the two directories
// whose whole contents we own (scripts/lib and .claude/skills/rip); single files never delete.
export async function syncCaptureCode(host, repoRoot) {
  const e = `${sshBin()} ${SSH_OPTS.join(' ')}`;
  const mk = await runSsh(host, `mkdir -p ${host.repo}/scripts/lib ${host.repo}/.claude/skills/rip`, { timeoutMs: 30_000 });
  if (mk.code !== 0) return { ok: false, err: `mkdir: ${tail(mk.stderr, 160)}` };
  const steps = [
    ['-a', '--delete', '-e', e, `${join(repoRoot, 'scripts/lib')}/`, `${host.ssh}:${host.repo}/scripts/lib/`],
    ['-a', '--delete', '-e', e, `${join(repoRoot, '.claude/skills/rip')}/`, `${host.ssh}:${host.repo}/.claude/skills/rip/`],
    ['-a', '-e', e, join(repoRoot, 'scripts/rip-one.mjs'), join(repoRoot, 'scripts/dump-apple-music-library.mjs'), `${host.ssh}:${host.repo}/scripts/`],
    ['-a', '-e', e, join(repoRoot, 'package.json'), `${host.ssh}:${host.repo}/`],
  ];
  for (const s of steps) {
    const r = await rsyncOnce(s);
    if (!r.ok) return { ok: false, err: `rsync: ${r.err}` };
  }
  return { ok: true };
}

// Air library export for the matcher. Exported ON THE AIR (persistent IDs differ between Macs; the
// rip skill matches by artist/title/duration when a PID is absent). Only when missing or >24h old.
// Library export on the host. Exactly ONE export may run per host: a lock dir (<outDir>/.export.lock) holds
// the owner's shell PID. A live owner, or any running dump-apple-music-library process, makes this BUSY:
// we never start a second export (two writers truncate the shared .am-raw.tsv). A dead owner's lock is
// reclaimed. A young lock with no PID yet counts as busy (the owner is between mkdir and writing its PID).
// The timeout is long on purpose: a full library export is well over 30 minutes.
// A full library export takes 6-7 h on a 96k-track library (30k tracks in 2 h), so the script runs with a
// 10 h timeout and the ssh wait is 10.5 h: the ssh timeout must always outlast the script's own.
export const EXPORT_SCRIPT_TIMEOUT_S = 36000;
export const EXPORT_TIMEOUT_MS = 10.5 * 3600_000;
export async function ensureCaptureLibrary(host) {
  const lib = host.libraryXml;
  const outDir = dirname(lib);
  const check = await runSsh(host, remoteSh(
    `if [ -f ${lib} ]; then if [ -z "$(find ${lib} -mmin +1440)" ]; then echo fresh; else echo stale; fi; else echo missing; fi`),
    { timeoutMs: 30_000 });
  if (/fresh/.test(check.stdout)) return { ok: true, exported: false };
  const existed = /stale/.test(check.stdout);
  const L = `${outDir}/.export.lock`;
  const script = remoteSh([
    `export PATH=${REMOTE_PATH}:$PATH`,
    `mkdir -p ${outDir}`,
    `if pgrep -f '[d]ump-apple-music-library' >/dev/null 2>&1; then echo BUSY; exit 0; fi`,
    `if ! mkdir ${L} 2>/dev/null; then`,
    `  P=$(cat ${L}/pid 2>/dev/null)`,
    `  if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then echo BUSY; exit 0; fi`,
    `  if [ -z "$P" ] && [ -n "$(find ${L} -maxdepth 0 -mmin -1)" ]; then echo BUSY; exit 0; fi`,
    `  rm -rf ${L}; mkdir ${L} 2>/dev/null || { echo BUSY; exit 0; }`,
    `fi`,
    `echo $$ > ${L}/pid`,
    // The daily refresh runs INCREMENTAL (no --refresh): the script takes that path whenever its TSV and state
    // file exist. Only a missing or old-layout TSV falls back to the full export.
    `cd ${host.repo} && node scripts/dump-apple-music-library.mjs --out-dir ${outDir} --timeout ${EXPORT_SCRIPT_TIMEOUT_S}; rc=$?`,
    `rm -rf ${L}; echo EXPORT_RC=$rc; exit $rc`,
  ].join('\n'));
  const r = await runSsh(host, script, { timeoutMs: EXPORT_TIMEOUT_MS });
  if (/BUSY/.test(r.stdout)) {
    // Another export owns the library: keep using the copy we have, or report that none exists yet.
    if (existed) return { ok: true, exported: false, warning: 'library export already running on host; using existing copy' };
    return { ok: false, err: 'library export already running on host and no library exists yet' };
  }
  if (r.code === 0) return { ok: true, exported: true };
  // A failed refresh of an EXISTING (stale) library keeps that copy usable: matching by artist/title still works.
  if (existed) return { ok: true, exported: false, warning: `library refresh failed, using the stale copy: ${tail(r.stderr, 160)}` };
  return { ok: false, err: `library export: ${tail(r.stderr, 200)}` };
}

// One sync: code (when the hash changed) + library export (when stale). Returns the new hash.
export async function syncCaptureHost(host, { repoRoot }) {
  const hash = captureCodeHash(repoRoot);
  const code = await syncCaptureCode(host, repoRoot);
  if (!code.ok) return { ok: false, hash, err: code.err };
  const lib = await ensureCaptureLibrary(host);
  if (!lib.ok) return { ok: false, hash, err: lib.err };
  return { ok: true, hash, libraryExported: lib.exported, syncedAt: Date.now() };
}

export const mtimeOf = (p) => { try { return statSync(p).mtimeMs; } catch { return 0; } };
