#!/usr/bin/env node
// pdj-diag — remote-debug CLI for PocketDJ TestFlight/DEBUG installs.
// Design: docs/design/remote-diag-requests.md. App side: apple/PocketDJ/Support/DiagRemoteDebug.swift.
//
//   node scripts/pdj-diag.mjs list                              devices + recent responses/incidents
//   node scripts/pdj-diag.mjs request <device> <type> [opts]    queue a signed request (inbox)
//   node scripts/pdj-diag.mjs push <device> <type> [opts]       queue it AND wake the app (silent push)
//   node scripts/pdj-diag.mjs incidents [device] [--last N] [--latest | --key K]
//   node scripts/pdj-diag.mjs deadair <device> [--days N]       per-day sums of uploaded [deadair] lines
//   node scripts/pdj-diag.mjs inbox <device>                    pending (unanswered) requests
//   node scripts/pdj-diag.mjs get <s3-key>                      print any diag object
//
// types: flush | state | settings | history | storage | verbose | deadair
// opts:  --wait  --timeout <s> (default 300)  --ttl <hours> (default 24)
//        history: --n <N>   verbose: --lane <lane|*> --minutes <M>   deadair: --days <N>
//
// AWS profile `llc` (override AWS_PROFILE). The request MAC key derives from the diag-writer
// secret, read from Secrets Manager pocketdj/green/pocketdj-diag-writer (override with
// PDJ_DIAG_KEY_FILE=<key file>); it is never printed.
import { execFileSync } from 'node:child_process';
import { readFileSync, existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { awsEnv } from './lib/aws-env.mjs';
import {
  REQUEST_TYPES, parseKeyFile, buildRequest, mergeInbox, responseId, resolveDevice, sumDeadAir, pushPayload,
} from './lib/pdj-diag-core.mjs';

const ENV = awsEnv();
const PROFILE = process.env.AWS_PROFILE || ENV.profile || 'llc';
const BUCKET = process.env.PDJ_DIAG_BUCKET || ENV.buckets.logs;
const KEY_FILE = process.env.PDJ_DIAG_KEY_FILE || join(homedir(), '.config/pocketdj/diag-writer-key.txt');
const SECRET_ID = process.env.PDJ_DIAG_SECRET_ID || `pocketdj/${ENV.name}/pocketdj-diag-writer`;
// APNs provider key (token auth, team-scoped, Sandbox+Production) — the same key the jukebox
// broker uses (scripts/launchd/com.pocketdj.jukeboxserver.plist).
const APNS = {
  keyFile: process.env.APNS_KEY_FILE || join(homedir(), '.config/pocketdj/AuthKey_6XU68NMCHJ.p8'),
  keyId: process.env.APNS_KEY_ID || '6XU68NMCHJ',
  teamId: process.env.APNS_TEAM_ID || 'EC27UF79GL',
};

function die(msg, code = 1) { console.error(`pdj-diag: ${msg}`); process.exit(code); }

function aws(args, input) {
  return execFileSync('aws', [...args, '--profile', PROFILE], {
    input, encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, stdio: ['pipe', 'pipe', 'pipe'],
  });
}

function getObject(key) {
  try { return aws(['s3', 'cp', `s3://${BUCKET}/${key}`, '-']); } catch { return null; }
}

function putJSON(key, obj) {
  aws(['s3', 'cp', '-', `s3://${BUCKET}/${key}`, '--content-type', 'application/json'], JSON.stringify(obj, null, 2));
}

function listKeys(prefix) {
  const out = aws(['s3api', 'list-objects-v2', '--bucket', BUCKET, '--prefix', prefix, '--output', 'json']);
  const j = out.trim() ? JSON.parse(out) : {};
  return (j.Contents ?? []).map((c) => ({ key: c.Key, at: c.LastModified, size: c.Size }));
}

function devices() {
  const out = aws(['s3api', 'list-objects-v2', '--bucket', BUCKET, '--prefix', 'diag/', '--delimiter', '/', '--output', 'json']);
  const j = out.trim() ? JSON.parse(out) : {};
  return (j.CommonPrefixes ?? []).map((p) => p.Prefix.replace(/^diag\//, '').replace(/\/$/, '')).filter(Boolean);
}

/// The diag-writer secret the app holds (its MAC key derives from it). Source of truth is
/// Secrets Manager (`pocketdj/green/pocketdj-diag-writer` — the key export-diag-key.sh ships to
/// devices). PDJ_DIAG_KEY_FILE forces a file instead. NOTE 2026-12-15: the old
/// ~/.config/pocketdj/diag-writer-key.txt holds the RETIRED blue key; a MAC made with it is
/// rejected by every green install (badSignature), so the file is only a last resort.
let cachedSecret = null;
function secret() {
  if (cachedSecret) return cachedSecret;
  if (!process.env.PDJ_DIAG_KEY_FILE) {
    try {
      const sm = JSON.parse(aws(['secretsmanager', 'get-secret-value', '--secret-id', SECRET_ID, '--query', 'SecretString', '--output', 'text']));
      if (sm.SecretAccessKey) return (cachedSecret = sm.SecretAccessKey);
    } catch { /* fall through to the file */ }
    console.error(`pdj-diag: Secrets Manager ${SECRET_ID} unreadable — falling back to ${KEY_FILE} (may be the retired blue key)`);
  }
  if (!existsSync(KEY_FILE)) die(`diag key file not found: ${KEY_FILE}`);
  return (cachedSecret = parseKeyFile(readFileSync(KEY_FILE, 'utf8')).secret);
}

function parseOpts(argv) {
  const opts = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      const k = a.slice(2);
      const next = argv[i + 1];
      if (next === undefined || next.startsWith('--')) opts[k] = true; else { opts[k] = next; i++; }
    } else opts._.push(a);
  }
  return opts;
}

function argsFor(type, o) {
  // Clamped to the app's own ranges (the app clamps too) — never send NaN or huge numbers.
  const clampInt = (v, lo, hi, dflt) => {
    const n = Math.round(Number(v));
    return Number.isFinite(n) ? Math.min(Math.max(n, lo), hi) : dflt;
  };
  const a = {};
  if (type === 'history' && o.n) a.n = clampInt(o.n, 1, 500, 50);
  if (type === 'verbose') { a.lane = o.lane ? String(o.lane) : '*'; a.minutes = clampInt(o.minutes ?? 15, 1, 180, 15); }
  if (type === 'deadair' && o.days) a.days = clampInt(o.days, 1, 60, 7);
  return a;
}

function answeredIds(device) {
  return new Set(listKeys(`diag/${device}/resp-`).map((k) => responseId(k.key)).filter(Boolean));
}

/// Write the signed request into the device inbox (pruning answered/expired entries).
function enqueue(device, type, o) {
  const ttlMs = Math.round(Number(o.ttl ?? 24) * 3600 * 1000);
  const built = buildRequest({ device, type, args: argsFor(type, o), secret: secret(), ttlMs });
  const inboxKey = `diag-req/${device}/inbox.json`;
  let inbox = null;
  const raw = getObject(inboxKey);
  if (raw) { try { inbox = JSON.parse(raw); } catch { inbox = null; } }
  const next = mergeInbox(inbox, built.signed, { answeredIds: answeredIds(device) });
  putJSON(inboxKey, next);
  console.error(`queued ${type} id=${built.id} for ${device} (inbox now ${next.requests.length} pending)`);
  return built;
}

async function waitFor(device, id, timeoutS) {
  const deadline = Date.now() + timeoutS * 1000;
  let announced = false;
  while (Date.now() < deadline) {
    const hit = listKeys(`diag/${device}/resp-${id}-`)[0];
    if (hit) {
      const body = getObject(hit.key);
      console.error(`response ${hit.key}`);
      console.log(body);
      // Prune the answered request from the inbox right away (the app also remembers it).
      const inboxKey = `diag-req/${device}/inbox.json`;
      const raw = getObject(inboxKey);
      if (raw) { try { putJSON(inboxKey, mergeInbox(JSON.parse(raw), null, { answeredIds: new Set([id]) })); } catch { /* keep */ } }
      return true;
    }
    if (!announced) {
      console.error(`waiting up to ${timeoutS}s (the app polls every ~60 s while active or playing, on foreground, and on errors)…`);
      announced = true;
    }
    await new Promise((r) => setTimeout(r, 5000));
  }
  console.error(`no response within ${timeoutS}s — the request stays queued until it expires; is the app open with Remote telemetry on?`);
  return false;
}

async function cmdRequest(o, { push }) {
  const [, devIn, type] = o._;
  if (!devIn || !type) die(`usage: ${push ? 'push' : 'request'} <device> <type>   (types: ${REQUEST_TYPES.join(', ')})`);
  const device = resolveDevice(devIn, devices());
  const built = enqueue(device, type, o);
  if (push) await sendPush(device, type, built.signed);
  if (o.wait || (push && !o['no-wait'])) {
    const ok = await waitFor(device, built.id, Number(o.timeout ?? 300));
    process.exit(ok ? 0 : 2);
  }
  console.log(built.id);
}

async function sendPush(device, type, signed) {
  if (!existsSync(APNS.keyFile)) {
    die(`no APNs auth key at ${APNS.keyFile}. Create one in the Apple Developer portal ` +
      '(Certificates, IDs & Profiles ▸ Keys ▸ + ▸ Apple Push Notifications service), save the .p8 there, ' +
      'and set APNS_KEY_ID / APNS_TEAM_ID. The request is still queued in the inbox.', 3);
  }
  const raw = getObject(`diag/${device}/apns-token.json`);
  if (!raw) {
    die(`no diag/${device}/apns-token.json yet — the app uploads it on launch/foreground once Remote telemetry is on ` +
      '(TestFlight/DEBUG build with the remote-notification mode). The request is still queued in the inbox.', 3);
  }
  const tok = JSON.parse(raw);
  process.env.APNS_KEY_FILE = APNS.keyFile;
  process.env.APNS_KEY_ID = APNS.keyId;
  process.env.APNS_TEAM_ID = APNS.teamId;
  process.env.APNS_TOPIC = tok.topic || 'com.levi.pocketdj';
  process.env.APNS_ENV = tok.env === 'sandbox' ? 'sandbox' : 'production';
  const apns = await import(join(dirname(fileURLToPath(import.meta.url)), 'apns.mjs'));
  const res = await apns.send(tok.token, pushPayload(type, signed), { pushType: 'background', priority: 5 });
  if (res.ok) console.error(`silent push sent (${process.env.APNS_ENV}, token updated ${tok.updatedAt})`);
  else if (res.gone) console.error('APNs says the token is gone (app reinstalled / notifications reset) — waiting on the inbox poll instead');
  else console.error(`APNs push failed: ${res.error ?? res.status ?? 'unknown'} — waiting on the inbox poll instead`);
}

function cmdList(o) {
  const devs = devices();
  if (!devs.length) { console.log('no devices'); return; }
  for (const d of devs) {
    const keys = listKeys(`diag/${d}/`);
    const logs = keys.filter((k) => k.key.endsWith('.log'));
    const lastLog = logs.map((k) => k.at).sort().pop() ?? '-';
    const extra = keys.filter((k) => /\/(resp|incident)-/.test(k.key)).sort((a, b) => b.at.localeCompare(a.at));
    const hasToken = keys.some((k) => k.key.endsWith('/apns-token.json'));
    console.log(`${d}  logs=${logs.length} last=${lastLog}  push=${hasToken ? 'yes' : 'no'}`);
    for (const k of extra.slice(0, Number(o.last ?? 5))) console.log(`   ${k.at}  ${k.key.split('/').pop()}  ${k.size}B`);
  }
}

function cmdIncidents(o) {
  const devs = o._[1] ? [resolveDevice(o._[1], devices())] : devices();
  if (o.key) { console.log(getObject(o.key) ?? die(`no object ${o.key}`)); return; }
  const all = devs.flatMap((d) => listKeys(`diag/${d}/incident-`)).sort((a, b) => b.at.localeCompare(a.at));
  if (!all.length) { console.log('no incidents'); return; }
  if (o.latest || o.print) {
    const n = o.print === true || o.latest ? 1 : Number(o.print);
    for (const k of all.slice(0, n)) { console.error(`== ${k.key}`); console.log(getObject(k.key)); }
    return;
  }
  for (const k of all.slice(0, Number(o.last ?? 20))) console.log(`${k.at}  ${k.key}  ${k.size}B`);
}

function cmdDeadAir(o) {
  if (!o._[1]) die('usage: deadair <device> [--days N]');
  const device = resolveDevice(o._[1], devices());
  const days = Number(o.days ?? 7);
  const cutoff = new Date(Date.now() - days * 86400000).toISOString().slice(0, 10);
  const logs = listKeys(`diag/${device}/`).filter((k) => k.key.endsWith('.log') && k.at.slice(0, 10) >= cutoff);
  console.error(`scanning ${logs.length} log part(s) since ${cutoff}…`);
  const rows = sumDeadAir(logs.map((k) => getObject(k.key) ?? '')).filter((r) => r.day >= cutoff);
  if (o.json) { console.log(JSON.stringify(rows, null, 2)); return; }
  console.log('day         transitions  gapSum(s)  longest(s)  ≥3s  ≥10s  abandoned  supervisorDead(s)  meter(active/dead/ratio)');
  for (const r of rows) {
    const m = r.meter ? `${r.meter.activeS}s/${r.meter.deadS}s/${r.meter.ratioPct}%` : '-';
    console.log(`${r.day}  ${String(r.transitions).padStart(11)}  ${String(r.gapSeconds).padStart(9)}  ${String(r.longestGapS).padStart(10)}  ` +
      `${String(r.gapsOver3s).padStart(3)}  ${String(r.gapsOver10s).padStart(4)}  ${String(r.abandoned).padStart(9)}  ${String(r.supervisorDeadS).padStart(17)}  ${m}`);
  }
}

function cmdInbox(o) {
  if (!o._[1]) die('usage: inbox <device>');
  const device = resolveDevice(o._[1], devices());
  const raw = getObject(`diag-req/${device}/inbox.json`);
  if (!raw) { console.log('empty'); return; }
  const inbox = JSON.parse(raw);
  const answered = answeredIds(device);
  for (const s of inbox.requests ?? []) {
    const r = JSON.parse(s.payload);
    console.log(`${r.id}  ${r.type}  expires=${new Date(r.expiresAt).toISOString()}  ${answered.has(r.id) ? 'ANSWERED' : 'pending'}`);
  }
}

const o = parseOpts(process.argv.slice(2));
const cmd = o._[0];
try {
  switch (cmd) {
    case 'list': cmdList(o); break;
    case 'request': await cmdRequest(o, { push: false }); break;
    case 'push': await cmdRequest(o, { push: true }); break;
    case 'incidents': cmdIncidents(o); break;
    case 'deadair': cmdDeadAir(o); break;
    case 'inbox': cmdInbox(o); break;
    case 'get': console.log(getObject(o._[1]) ?? die(`no object ${o._[1]}`)); break;
    default:
      console.log(readFileSync(fileURLToPath(import.meta.url), 'utf8').split("\n").slice(1, 19).map((l) => l.replace(/^\/\/ ?/, '')).join('\n'));
      process.exit(cmd ? 64 : 0);
  }
} catch (e) {
  die(e.stderr ? String(e.stderr).trim() : e.message);
}
