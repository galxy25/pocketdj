// Orphan detection + adoption for the rips manifest (s3://<rips>/rips/manifest.json).
//
// WHY THIS EXISTS (2026-12-02): the server once loaded the manifest as {} after a transient
// failure, re-registered only the 1,258 digital rows and SAVED, shrinking 6,411 entries to
// ~1,300. ~4,650 perfectly good rips stayed in S3 but no client could see them, so every app
// re-ripped (real-time, one lane) songs that were already on disk. The S3 objects are the
// durable truth; the manifest is an index over them. This module rebuilds that index entries
// from the listing — pure functions, no I/O, so they are unit-testable.
import { auditManifestLengths } from './rip-length-guard.mjs';

export const RIP_KBPS = 256; // every per-song capture is a 256 kbps CBR mp3 (rip-one.mjs)
const DERIVED = ['vocals', 'drums', 'bass', 'other'];

/// `aws s3 ls --recursive` text → Map(key → {bytes, mtimeMs}). The CLI prints LOCAL time.
export function parseS3Listing(text) {
  const out = new Map();
  for (const line of String(text || '').split('\n')) {
    const m = line.match(/^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})\s+(\d+)\s+(.+?)\s*$/);
    if (!m) continue;
    out.set(m[4], { bytes: parseInt(m[3], 10), mtimeMs: new Date(`${m[1]}T${m[2]}`).getTime() });
  }
  return out;
}

/// Song ids that have a top-level `rips/<id>.mp3` but no manifest entry.
export function findOrphans(files, manifest) {
  const ids = [];
  for (const k of files.keys()) {
    const m = k.match(/^rips\/(sng_[0-9a-f]+)\.mp3$/);
    if (m && !(manifest && manifest[m[1]])) ids.push(m[1]);
  }
  return ids;
}

/// Mp3 duration from size (CBR). Exact to a few frames; fine for the length guard.
export const durationFromBytes = (bytes, kbps = RIP_KBPS) => Math.round((bytes * 8) / (kbps * 1000) * 1000);

/// Build manifest entries for orphans, judged by the SAME length rule as /rip-repair
/// (lib/rip-length-guard). `analyses` is an optional Map(id → beat-grid json) the caller
/// pre-fetched; entries get beat-grid fields only when present.
/// Returns { add: {id: entry}, skipped: {short:[], long:[], noSong:[]}, orphans }.
export function buildAdoptions(files, manifest, lookupSong, { analyses = new Map(), ids = null, cfg } = {}) {
  const orphans = ids || findOrphans(files, manifest);
  const add = {};
  const skipped = { short: [], long: [], noSong: [] };
  for (const id of orphans) {
    const f = files.get(`rips/${id}.mp3`);
    if (!f) continue;
    const song = lookupSong ? lookupSong(id) : null;
    if (!song) { skipped.noSong.push(id); continue; }
    const e = { key: `rips/${id}.mp3`, ext: 'mp3', bytes: f.bytes, source: 'digital', albumId: song.albumId ?? null,
      startMs: null, durationMs: durationFromBytes(f.bytes), rippedAt: f.mtimeMs, adopted: true };
    const audit = auditManifestLengths({ [id]: e }, lookupSong, cfg ? { cfg } : undefined);
    const v = audit.violations[0];
    if (v) { (v.verdict === 'short' ? skipped.short : skipped.long).push(id); continue; }
    const st = DERIVED.map((n) => `rips/stems/${id}/${n}.mp3`);
    if (st.every((k) => files.has(k))) {
      Object.assign(e, { stems: Object.fromEntries(DERIVED.map((n, i) => [n, st[i]])), stemModel: 'htdemucs', stemVersion: 1,
        stemFormat: 'mp3', stemBytes: st.reduce((s, k) => s + files.get(k).bytes, 0), stemmedAt: Math.max(...st.map((k) => files.get(k).mtimeMs)) });
    }
    const a = analyses.get(id);
    if (a && a.beatGridBpm) {
      Object.assign(e, { beatgrid: `rips/analysis/${id}.json`, analysisVersion: a.version ?? 1, analyzed: true, bpm: Math.round(a.beatGridBpm) });
      for (const k of ['firstBeatMs', 'firstDownbeatMs', 'beatGridBpm', 'beatsPerBar', 'tempoConfidence', 'tempoVar', 'steady']) if (k in a) e[k] = a[k];
    }
    const lk = `rips/lyrics/${id}.json`; if (files.has(lk)) Object.assign(e, { lyrics: lk, lyricsVersion: 1, lyricsAt: files.get(lk).mtimeMs });
    const tk = `rips/timbre/v1/${id}.json`; if (files.has(tk)) Object.assign(e, { timbre: tk, timbreVersion: 1, timbreAt: files.get(tk).mtimeMs, timbreSrc: 's3-song' });
    const wk = `rips/waveforms/${id}.png`; if (files.has(wk)) e.waveform = wk;
    add[id] = e;
  }
  return { add, skipped, orphans };
}
