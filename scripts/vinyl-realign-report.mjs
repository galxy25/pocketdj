#!/usr/bin/env node
// READ-ONLY: which vinyl songs point at the wrong stretch of their record, and where they really
// are (see .claude/skills/analog-indexer/lib/align-segments.mjs). Writes nothing but --out.
//
//   node scripts/vinyl-realign-report.mjs [--index public/current-index.json]
//     [--album alb_x[,alb_y]] [--audio <dir of <albumId>.mp3 or rips_<albumId>.mp3>] [--out proposal.json]
//
// --audio looks for the quietest moment within 10 s of each estimated start.
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { songSegments } from '../.claude/skills/analog-indexer/lib/align-segments.mjs';

const arg = (f, d) => { const i = process.argv.indexOf(f); return i >= 0 ? process.argv[i + 1] : d; };
const idx = JSON.parse(readFileSync(arg('--index', 'public/current-index.json'), 'utf8'));
const only = arg('--album', '')?.split(',').filter(Boolean);
const audioDir = arg('--audio');
const songs = new Map(idx.songs.map((s) => [s.id, s]));

/** Quietest 0.5 s within 10 s of `ms`, when it is a real dip (8 dB under the stretch's median). */
function refiner(file) {
  if (!file) return undefined;
  return (ms) => {
    const from = Math.max(0, ms / 1000 - 10), rate = 8000, hop = rate / 10;
    const r = spawnSync('ffmpeg', ['-v', 'error', '-ss', String(from), '-t', '20', '-i', file, '-ac', '1',
      '-ar', String(rate), '-af', 'highpass=f=80', '-f', 's16le', '-'], { maxBuffer: 1 << 26 });
    if (r.status !== 0) return ms;
    const pcm = new Int16Array(r.stdout.buffer, r.stdout.byteOffset, r.stdout.length >> 1);
    const e = [];
    for (let i = 0; i + hop <= pcm.length; i += hop) {
      let sum = 0;
      for (let k = i; k < i + hop; k++) sum += pcm[k] * pcm[k];
      e.push(sum / hop + 1e-3);
    }
    let best = Infinity, at = -1;
    for (let i = 0; i + 5 <= e.length; i++) {
      const m = (e[i] + e[i + 1] + e[i + 2] + e[i + 3] + e[i + 4]) / 5;
      if (m < best) { best = m; at = i; }
    }
    const median = [...e].sort((a, b) => a - b)[e.length >> 1];
    if (at < 0 || 10 * Math.log10(best / median) > -8) return ms;
    return (from + (at + 5) / 10) * 1000;
  };
}

const out = {};
let albums = 0;
for (const a of idx.albums) {
  if (only.length && !only.includes(a.id)) continue;
  const tl = (a.trackList || []).filter((id) => songs.has(id));
  if (!a.audioTracks?.length || !tl.length) continue;
  const file = audioDir && [`${a.id}.mp3`, `rips_${a.id}.mp3`].map((f) => join(audioDir, f)).find(existsSync);
  const segs = songSegments(tl.map((id) => songs.get(id).length), a.audioTracks, { refineStart: refiner(file) });
  if (!segs) { if (only.length) console.log(`${a.id} ${a.name}: no certain answer`); continue; }
  albums++;
  console.log(`${a.id} ${a.name}`);
  tl.forEach((id, i) => {
    const s = songs.get(id), p = s.pointer || {}, was = p.startMs;
    out[id] = { albumId: a.id, startMs: segs[i].startMs, endMs: segs[i].endMs, wasStartMs: was ?? null, estimated: !!segs[i].estimated };
    console.log(`  ${s.name}: ${was == null ? '-' : (was / 1000).toFixed(1)} -> ${(segs[i].startMs / 1000).toFixed(1)}–${(segs[i].endMs / 1000).toFixed(1)}${segs[i].estimated ? ' (estimated)' : ''}`);
  });
}
console.log(`${albums} albums, ${Object.keys(out).length} songs`);
if (arg('--out')) writeFileSync(arg('--out'), JSON.stringify(out, null, 1));
