// Pure helpers for scripts/pdj-diag.mjs (the remote-debug CLI). No I/O here, so
// tests/unit/pdj-diag-core.test.mjs can pin the wire format the app verifies
// (apple/PocketDJ/Support/DiagRequests.swift — same HMAC context, same payload-as-string rule).
import { createHmac, randomBytes } from 'node:crypto';

export const MAC_CONTEXT = 'pocketdj-diag-req-v1';
export const REQUEST_TYPES = ['flush', 'state', 'settings', 'history', 'storage', 'verbose', 'deadair'];
export const MAX_LIFETIME_MS = 7 * 24 * 3600 * 1000;

/// MAC key = HMAC-SHA256(secret, context); sig = HMAC-SHA256(macKey, payloadString) hex.
export function macKey(secret) {
  return createHmac('sha256', Buffer.from(secret, 'utf8')).update(MAC_CONTEXT, 'utf8').digest();
}

export function sign(payload, secret) {
  return createHmac('sha256', macKey(secret)).update(payload, 'utf8').digest('hex');
}

/// Parse the diag-writer key file: either the plain two-line form
///   Access key ID: AKIA…
///   Secret access key: …
/// or the `.pdjdiagkey` JSON (`{"type":"pocketdj-diag-key","accessKeyID":…,"secret":…}`).
export function parseKeyFile(text) {
  const t = String(text).trim();
  if (t.startsWith('{')) {
    const j = JSON.parse(t);
    if (j.accessKeyID && j.secret) return { accessKeyID: j.accessKeyID, secret: j.secret };
    throw new Error('key JSON lacks accessKeyID/secret');
  }
  const id = /Access key ID:\s*(\S+)/i.exec(t)?.[1];
  const secret = /Secret access key:\s*(\S+)/i.exec(t)?.[1];
  if (!id || !secret) throw new Error('unrecognised diag key file format');
  return { accessKeyID: id, secret };
}

export function newId(now = Date.now()) {
  return `r${now.toString(36)}-${randomBytes(3).toString('hex')}`;
}

/// Build + sign one request. `args` is a flat object (numbers/strings).
export function buildRequest({ device, type, args, secret, ttlMs = 24 * 3600 * 1000, now = Date.now(), id = newId(now) }) {
  if (!REQUEST_TYPES.includes(type)) throw new Error(`unknown type '${type}' (one of ${REQUEST_TYPES.join(', ')})`);
  if (!/^[a-z]+-[A-Za-z0-9]+$/.test(device)) throw new Error(`bad device folder '${device}'`);
  if (ttlMs > MAX_LIFETIME_MS) throw new Error('ttl exceeds the 7-day maximum the app accepts');
  const body = { v: 1, id, device, type, issuedAt: now, expiresAt: now + ttlMs };
  if (args && Object.keys(args).length) body.args = args;
  const payload = JSON.stringify(body);
  return { id, request: body, signed: { payload, sig: sign(payload, secret) } };
}

/// Merge a new signed request into an inbox, dropping entries that are expired, malformed,
/// or already answered (`answeredIds`). Returns the new inbox object.
export function mergeInbox(inbox, signed, { answeredIds = new Set(), now = Date.now() } = {}) {
  const keep = [];
  for (const s of inbox?.requests ?? []) {
    let r;
    try { r = JSON.parse(s.payload); } catch { continue; }
    if (!r || typeof r.expiresAt !== 'number' || r.expiresAt <= now) continue;
    if (answeredIds.has(r.id)) continue;
    keep.push(s);
  }
  if (signed) keep.push(signed);
  return { v: 1, requests: keep };
}

/// `resp-<id>-<stamp>.json` → id
export function responseId(key) {
  const m = /\/resp-([A-Za-z0-9_-]+?)-\d{4}-\d{2}-\d{2}T/.exec(key);
  return m ? m[1] : null;
}

/// Resolve a user-typed device ("3712BFDE", "ios-3712", "ios-3712BFDE") against folder names.
export function resolveDevice(input, folders) {
  if (folders.includes(input)) return input;
  const lc = input.toLowerCase();
  const hits = folders.filter((f) => f.toLowerCase() === lc || f.toLowerCase().endsWith(`-${lc}`) || f.toLowerCase().startsWith(lc));
  if (hits.length === 1) return hits[0];
  if (hits.length === 0) throw new Error(`no device matches '${input}' (known: ${folders.join(', ') || 'none'})`);
  throw new Error(`'${input}' is ambiguous: ${hits.join(', ')}`);
}

/// Sum `[deadair]` lines from log text into per-day rows (UTC day of each line's timestamp).
///   gap=1.23s from=… to=… cause=…     → transitions, gap seconds, max gap, ≥3 s / ≥10 s
///   abandoned …                        → abandoned
///   day=YYYY-MM-DD active=…s dead=…s … → the meter's own day summary (latest per day wins)
/// plus `[supervisor] dead-air total=Ns` (per-process running total; the max per log is summed).
export function sumDeadAir(logs) {
  const days = new Map();
  const day = (d) => {
    if (!days.has(d)) days.set(d, { day: d, transitions: 0, gapSeconds: 0, longestGapS: 0, gapsOver3s: 0, gapsOver10s: 0, abandoned: 0, supervisorDeadS: 0, meter: null });
    return days.get(d);
  };
  for (const text of logs) {
    const supMaxByDay = new Map();
    for (const line of String(text).split('\n')) {
      const m = /^(\d{4}-\d{2}-\d{2})T\S*\s+\[(deadair|supervisor)\]\s+(.*)$/.exec(line);
      if (!m) continue;
      const [, d, cat, msg] = m;
      if (cat === 'deadair') {
        const g = /^gap=([\d.]+)s/.exec(msg);
        if (g) {
          const s = parseFloat(g[1]);
          const r = day(d);
          r.transitions += 1; r.gapSeconds += s; r.longestGapS = Math.max(r.longestGapS, s);
          if (s >= 3) r.gapsOver3s += 1;
          if (s >= 10) r.gapsOver10s += 1;
        } else if (msg.startsWith('abandoned')) {
          day(d).abandoned += 1;
        } else {
          const sm = /^day=(\S+) active=(\d+)s dead=(\d+)s ratio=([\d.]+)%/.exec(msg);
          if (sm) day(sm[1]).meter = { activeS: +sm[2], deadS: +sm[3], ratioPct: +sm[4] };
        }
      } else {
        const t = /^dead-air total=(\d+)s/.exec(msg);
        if (t) supMaxByDay.set(d, Math.max(supMaxByDay.get(d) ?? 0, +t[1]));
      }
    }
    for (const [d, s] of supMaxByDay) day(d).supervisorDeadS += s;
  }
  return [...days.values()].sort((a, b) => b.day.localeCompare(a.day)).map((r) => ({ ...r, gapSeconds: Math.round(r.gapSeconds * 100) / 100 }));
}

/// The silent-push payload: wake + the signed request itself (the app verifies it exactly like
/// an inbox entry; an unsigned/invalid one only triggers an inbox poll).
export function pushPayload(type, signed) {
  return { aps: { 'content-available': 1 }, pdjDiag: type, pdjReq: signed };
}
