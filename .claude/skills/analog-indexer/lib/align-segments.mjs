// Which stretch of a vinyl rip is which song.
//
// The detector (audio_index.py) splits a rip at its quiet gaps. Songs that run into each other
// come out as ONE segment and a song with a pause in it as two, so pairing segment i with track i
// shifts every later title onto the wrong audio (Mariah Carey: "Vision Of Love" held two songs,
// so "There's Got To Be A Way" played the third). Song lengths tell which segment holds what.
//
// Deliberately strict, because a wrong re-pairing is worse than none. It answers only when
// pairing by order is clearly wrong, every length is known, EVERY segment is explained within
// tolerance, exactly ONE explanation fits, and most of it is plain one-song-one-segment. A record
// whose sides run in another order than the track list (Musiq, "Juslisen") gets no answer.

const MAX_MERGED = 4; // songs in one segment
const MAX_SPLIT = 3; // segments in one song
const BAD_MS = 30_000; // a by-order pair this far off is wrong
const tolerance = (ms) => Math.max(12_000, 0.07 * ms);
const span = (s) => s.endMs - s.startMs;

/** @returns {null | {songs:number, segs:number, song:number, seg:number}[]} blocks in order */
export function alignBlocks(lengthsMs, segments) {
  const N = lengthsMs.length, M = segments.length;
  if (!N || !M || lengthsMs.some((l) => !(l > 0))) return null;
  const shapes = [];
  for (let k = 1; k <= MAX_MERGED; k++) shapes.push([k, 1]);
  for (let q = 2; q <= MAX_SPLIT; q++) shapes.push([1, q]);
  // ways[i][j]: how many explanations cover songs < i with segments < j; from: the last block.
  const ways = Array.from({ length: N + 1 }, () => new Array(M + 1).fill(0));
  const from = Array.from({ length: N + 1 }, () => new Array(M + 1).fill(null));
  ways[0][0] = 1;
  for (let i = 0; i <= N; i++) {
    for (let j = 0; j <= M; j++) {
      if (!ways[i][j]) continue;
      for (const [k, q] of shapes) {
        if (i + k > N || j + q > M) continue;
        const want = lengthsMs.slice(i, i + k).reduce((a, b) => a + b, 0);
        const have = segments[j + q - 1].endMs - segments[j].startMs;
        if (Math.abs(have - want) > tolerance(want)) continue;
        ways[i + k][j + q] += ways[i][j];
        from[i + k][j + q] = { song: i, seg: j, songs: k, segs: q };
      }
    }
  }
  if (ways[N][M] !== 1) return null;
  const out = [];
  for (let i = N, j = M; i || j; ) {
    const b = from[i][j];
    out.unshift(b);
    i = b.song;
    j = b.seg;
  }
  return out;
}

/**
 * One segment per song, or null to keep the detector's segments as they are.
 * Songs inside a merged segment get estimated starts (`estimated: true`): the segment is shared
 * out by song length, which lands within a few seconds. `refineStart(ms)` may improve on it.
 */
export function songSegments(lengthsMs, segments, { refineStart = (ms) => ms } = {}) {
  const off = (i) => !segments[i] || Math.abs(span(segments[i]) - lengthsMs[i]) > BAD_MS;
  if (!lengthsMs.some((_, i) => off(i))) return null;
  const blocks = alignBlocks(lengthsMs, segments);
  if (!blocks) return null;
  const plain = blocks.filter((b) => b.songs === 1 && b.segs === 1).length;
  if (plain < 3 || plain * 2 < blocks.length || plain === blocks.length) return null;
  const out = [];
  for (const b of blocks) {
    const first = segments[b.seg];
    const endMs = segments[b.seg + b.segs - 1].endMs;
    if (b.songs === 1) {
      out.push({ ...first, endMs, durationMs: endMs - first.startMs });
      continue;
    }
    const lens = lengthsMs.slice(b.song, b.song + b.songs);
    const scale = span(first) / lens.reduce((a, x) => a + x, 0);
    let at = first.startMs;
    const starts = lens.map((l, n) => {
      const s = n ? Math.round(refineStart(at)) : at;
      at += l * scale;
      return s;
    });
    starts.forEach((s, n) => {
      const e = starts[n + 1] ?? endMs;
      out.push({ ...first, startMs: s, endMs: e, durationMs: e - s, ...(n ? { estimated: true } : {}) });
    });
  }
  return out;
}
