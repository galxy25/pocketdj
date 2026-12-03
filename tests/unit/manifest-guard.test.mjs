import { describe, it, expect } from 'vitest';
import { parseS3Listing, findOrphans, buildAdoptions, durationFromBytes } from '../../scripts/lib/manifest-reconcile.mjs';
import { shrinkVerdict, backupsToPrune, backupNameFor } from '../../scripts/lib/manifest-guard.mjs';
import { buildStatus } from '../../scripts/lib/server-status.mjs';

const L = (size, key, d = '2026-10-12 17:12:44') => `${d} ${String(size).padStart(10)} ${key}`;
const listing = (rows) => parseS3Listing(rows.join('\n'));
const song = (len) => ({ albumId: 'alb_1', length: len });
const MB = (sec) => Math.round((sec * 256000) / 8); // bytes for `sec` of 256 kbps

describe('parseS3Listing / findOrphans', () => {
  it('parses sizes, keys with spaces-free names, ignores junk', () => {
    const f = listing([L(5, 'rips/sng_aa.mp3'), 'garbage', L(9, 'rips/stems/sng_aa/vocals.mp3')]);
    expect(f.size).toBe(2); expect(f.get('rips/sng_aa.mp3').bytes).toBe(5);
  });
  it('orphans = top-level mp3 not in manifest', () => {
    const f = listing([L(5, 'rips/sng_aa.mp3'), L(5, 'rips/sng_bb.mp3'), L(5, 'rips/stems/sng_cc/bass.mp3'), L(5, 'rips/manifest.json')]);
    expect(findOrphans(f, { sng_aa: {} })).toEqual(['sng_bb']);
  });
});

describe('buildAdoptions', () => {
  const look = (m) => (id) => m[id];
  it('adopts a good-length rip with stems/lyrics/timbre/waveform sidecars', () => {
    const rows = [L(MB(200), 'rips/sng_a1.mp3'), ...['vocals', 'drums', 'bass', 'other'].map((n) => L(MB(200), `rips/stems/sng_a1/${n}.mp3`)),
      L(10, 'rips/lyrics/sng_a1.json'), L(10, 'rips/timbre/v1/sng_a1.json'), L(10, 'rips/waveforms/sng_a1.png'), L(10, 'rips/analysis/sng_a1.json')];
    const r = buildAdoptions(listing(rows), {}, look({ sng_a1: song(199_000) }), { analyses: new Map([['sng_a1', { version: 1, beatGridBpm: 122.6, firstBeatMs: 100 }]]) });
    const e = r.add.sng_a1;
    expect(e.durationMs).toBe(durationFromBytes(MB(200)));
    expect(Object.keys(e.stems)).toEqual(['vocals', 'drums', 'bass', 'other']);
    expect(e.bpm).toBe(123); expect(e.analyzed).toBe(true); expect(e.timbre).toBe('rips/timbre/v1/sng_a1.json'); expect(e.waveform).toBeTruthy();
  });
  it('skips short, long and unknown songs; never adopts them', () => {
    const rows = [L(MB(60), 'rips/sng_5e.mp3'), L(MB(500), 'rips/sng_1e.mp3'), L(MB(200), 'rips/sng_0b.mp3'), L(MB(200), 'rips/sng_0a.mp3')];
    const r = buildAdoptions(listing(rows), {}, look({ sng_5e: song(300_000), sng_1e: song(250_000), sng_0a: song(201_000) }));
    expect(Object.keys(r.add)).toEqual(['sng_0a']);
    expect(r.skipped).toEqual({ short: ['sng_5e'], long: ['sng_1e'], noSong: ['sng_0b'] });
  });
  it('leaves already-registered songs alone', () => {
    const r = buildAdoptions(listing([L(MB(200), 'rips/sng_a.mp3')]), { sng_a: { key: 'x' } }, look({ sng_a: song(200_000) }));
    expect(r.add).toEqual({});
  });
});

describe('shrinkVerdict', () => {
  it('blocks the catastrophic shrink that caused the 2026-11-28 loss', () => expect(shrinkVerdict(6411, 1258).ok).toBe(false));
  it('allows normal growth, small drops, and tiny manifests', () => {
    expect(shrinkVerdict(6411, 6411).ok).toBe(true); expect(shrinkVerdict(6411, 6400).ok).toBe(true);
    expect(shrinkVerdict(50, 0).ok).toBe(true); expect(shrinkVerdict(0, 10).ok).toBe(true);
  });
  it('prunes daily backups beyond keep, ignoring other names', () => {
    const names = ['manifest-20261101.json', 'manifest-20261102.json', 'manifest-20261103.json', 'other.json'];
    expect(backupsToPrune(names, 2)).toEqual(['manifest-20261101.json']);
    expect(backupNameFor(new Date(2026, 11, 2))).toBe('manifest-20261202.json');
  });
});

describe('buildStatus', () => {
  const base = () => ({ manifest: { loaded: true, count: 5907 }, orphans: { sweptAt: Date.now(), adoptable: 0, skipped: 0 },
    queue: { depth: 2, active: true, oldestQueuedAgeMs: 60_000 }, recent: [{ ok: true }, { ok: true }], aws: {}, timbre: { outstanding: 0, failed: 0 } });
  it('healthy → ok, no repairs', () => { const s = buildStatus(base()); expect(s.level).toBe('ok'); expect(s.repairs).toEqual([]); expect(s.summary).toBe('Healthy'); });
  it('unloaded manifest → action with reload repair', () => {
    const f = base(); f.manifest = { loaded: false, loadError: 'boom' };
    const s = buildStatus(f); expect(s.level).toBe('action'); expect(s.repairs[0].action).toBe('reload-manifest'); expect(s.ok).toBe(false);
  });
  it('orphans → action with reconcile repair', () => {
    const f = base(); f.orphans.adoptable = 4600; const s = buildStatus(f);
    expect(s.level).toBe('action'); expect(s.repairs[0].action).toBe('reconcile-manifest');
  });
  it('capture failing streak → action; permanent failures do not count', () => {
    const f = base(); f.recent = Array(5).fill({ ok: false, reason: 'Audio Hijack wrote no file' });
    expect(buildStatus(f).checks.find((c) => c.id === 'capture').status).toBe('action');
    f.recent = Array(5).fill({ ok: false, permanent: true });
    expect(buildStatus(f).checks.find((c) => c.id === 'capture').status).toBe('ok');
  });
  it('stuck queue and recent aws error are warnings', () => {
    const f = base(); f.queue.oldestQueuedAgeMs = 45 * 60_000; f.aws = { lastErrorAt: Date.now() - 60_000, lastError: 'Throttling' };
    const s = buildStatus(f); expect(s.level).toBe('warn'); expect(s.ok).toBe(true);
  });
});
