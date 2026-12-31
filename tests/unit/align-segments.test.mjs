// Which stretch of a vinyl rip is which song (align-segments.mjs). Real numbers from the library.
import { describe, it, expect } from 'vitest';
import { alignBlocks, songSegments } from '../../.claude/skills/analog-indexer/lib/align-segments.mjs';

const seg = ([startMs, endMs], i) => ({ i, startMs, endMs, durationMs: endMs - startMs, bpm: 100 + i });

// Mariah Carey: 11 songs, 7 detected segments (the 1st holds two songs, the 5th two, the 6th three).
const mariah = {
  lengths: [208553, 292077, 287468, 246707, 251580, 282935, 250229, 230468, 243651, 262120, 228293],
  segs: [[4969, 509585], [519454, 804409], [806290, 1043969], [1060943, 1299273], [1342601, 1885878],
    [1886714, 2619118], [2623855, 2846302]].map(seg),
};
// Musiq, "Juslisen": the sides run in another order than the track list.
const musiq = {
  lengths: [31600, 226000, 207373, 240467, 254600, 210773, 254493, 312800, 240173, 125867, 267000, 278533,
    237240, 251667, 261000, 304427, 271867, 308000, 272000],
  segs: [[18924, 266960], [271882, 475916], [479144, 710345], [721630, 973172], [1046616, 1289102],
    [1304451, 1521975], [1523183, 1602339], [1615366, 1845615], [1854578, 1977342], [1980592, 2235687],
    [2286864, 2553800], [2565619, 2798097], [2802997, 3043811], [3054608, 3307892], [3369401, 3666779],
    [3673141, 3938569], [3945395, 4242913], [4253455, 4512496]].map(seg),
};

describe('align-segments', () => {
  it('gives every song of a record with merged songs its own stretch', () => {
    const out = songSegments(mariah.lengths, mariah.segs);
    expect(out).toHaveLength(11);
    expect(out[0].startMs).toBe(4969);
    expect(out[1].estimated).toBe(true);
    expect(Math.abs(out[1].startMs - 215_000)).toBeLessThan(8_000);
    // By order the 3rd song had the 3rd segment (806 s); it is really the 2nd one.
    expect([out[2].startMs, out[2].endMs]).toEqual([519454, 804409]);
    expect([out[10].startMs, out[10].endMs]).toEqual([2623855, 2846302]);
    out.forEach((s, i) => {
      expect(Math.abs(s.durationMs - mariah.lengths[i])).toBeLessThan(20_000);
      if (i) expect(s.startMs).toBeGreaterThanOrEqual(out[i - 1].endMs);
    });
  });

  it('joins a song the detector split at a pause', () => {
    const lengths = [200_000, 240_000, 180_000, 210_000, 230_000];
    const segs = [[0, 200_000], [203_000, 300_000], [306_000, 443_000], [446_000, 626_000], [629_000, 839_000],
      [842_000, 1_072_000]].map(seg);
    const out = songSegments(lengths, segs);
    expect(out.map((s) => [s.startMs, s.endMs])).toEqual([[0, 200_000], [203_000, 443_000], [446_000, 626_000],
      [629_000, 839_000], [842_000, 1_072_000]]);
  });

  it('leaves a record alone when by-order pairing already fits', () => {
    const lengths = [200_000, 240_000, 180_000];
    expect(songSegments(lengths, [[0, 202_000], [204_000, 441_000], [445_000, 624_000]].map(seg))).toBeNull();
  });

  it('gives no answer when the lengths do not prove one', () => {
    expect(songSegments(musiq.lengths, musiq.segs)).toBeNull();
    expect(alignBlocks([200_000, null], mariah.segs)).toBeNull();           // unknown length
    const l = [...mariah.lengths]; l[4] += 90_000;                          // one segment unexplained
    expect(songSegments(l, mariah.segs)).toBeNull();
  });

  it('refines only the estimated starts', () => {
    const asked = [];
    const out = songSegments(mariah.lengths, mariah.segs, { refineStart: (ms) => { asked.push(ms); return ms + 1000; } });
    expect(asked).toHaveLength(4);
    expect(out[0].endMs).toBe(out[1].startMs);
    expect(out[2].startMs).toBe(519454);
  });
});
