// PocketDJ youtube-search Lambda: YouTube search and catalog matching for the apps, with the Data API key
// kept server-side and a cache shared by every user. Design: docs/design/youtube-source.md.
//
// Routes (API Gateway HTTP API $default catch-all -> rawPath):
//   GET /health                                         -> { ok:true }
//   GET /search?q=<text>                                -> { results:[Video], cached }
//   GET /match?songId=&artist=&title=[&durationS=]      -> { video: Video|null, cached }
//   Quota spent or YouTube unreachable                  -> 503 { error, fallback:"web" }
// Video = { videoId, title, artist, channel, thumb, durationS }
// Every route but /health needs `X-PocketDJ-Device: <install id>` (rate limits only, not auth).
//
// Quota (search.list = 100 units, videos.list = 1): uncached calls are capped per device per day
// (DEVICE_DAILY_SEARCHES) and in total (DAILY_UNIT_BUDGET, kept under Google's 10,000 default).
// Cache: search/<sha256(query)>.json for 30 days (YouTube's limit on keeping API data);
// match/<songId>.json kept indefinitely but holds the video id only (YouTube lets ids be kept; nothing else).
// Env: YT_API_KEY, CACHE_BUCKET, DAILY_UNIT_BUDGET (default 9000), DEVICE_DAILY_SEARCHES (default 40).

import { createHash } from 'node:crypto';

const SEARCH_TTL_MS = 30 * 24 * 3600 * 1000;
const SEARCH_COST = 101; // search.list + the videos.list for durations
const DEVICE_RE = /^[A-Za-z0-9-]{8,64}$/;
const SONG_RE = /^[A-Za-z0-9:_|.-]{1,128}$/;
const MAX_Q = 120;

// ── Store (S3 in prod, in-memory in tests) and fetch (injectable) ───────────────────────────────────
let _store = null;
let _fetch = (...a) => fetch(...a);
export function setStore(s) { _store = s; }
export function setFetch(f) { _fetch = f; }

async function s3Store() {
  const { S3Client, GetObjectCommand, PutObjectCommand } = await import('@aws-sdk/client-s3');
  const client = new S3Client({ region: process.env.AWS_REGION || 'us-west-2' });
  const Bucket = () => process.env.CACHE_BUCKET;
  return {
    async get(k) {
      try {
        const r = await client.send(new GetObjectCommand({ Bucket: Bucket(), Key: k }));
        return JSON.parse(await r.Body.transformToString());
      } catch (e) {
        if (e?.name === 'NoSuchKey' || e?.$metadata?.httpStatusCode === 404) return null;
        throw e;
      }
    },
    async put(k, v) {
      await client.send(new PutObjectCommand({ Bucket: Bucket(), Key: k, Body: JSON.stringify(v), ContentType: 'application/json' }));
    },
  };
}
async function store() { return (_store ??= await s3Store()); }

// ── Text helpers ───────────────────────────────────────────────────────────────────────────────
const ENTITIES = { '&amp;': '&', '&quot;': '"', '&#39;': "'", '&lt;': '<', '&gt;': '>', '&apos;': "'" };
export const decodeEntities = (s) => String(s ?? '').replace(/&(amp|quot|#39|lt|gt|apos);/g, (m) => ENTITIES[m]);
export const normalize = (s) => String(s ?? '').toLowerCase().normalize('NFKD').replace(/[̀-ͯ]/g, '')
  .replace(/\(.*?\)|\[.*?\]/g, ' ').replace(/[^a-z0-9]+/g, ' ').trim();
export const artistFromChannel = (c) => decodeEntities(c).replace(/\s*-\s*Topic$/i, '').trim();

/** ISO 8601 duration (PT1H2M3S) -> seconds, or null. */
export function isoSeconds(d) {
  const m = /^P(?:(\d+)D)?T?(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?$/.exec(d || '');
  if (!m) return null;
  return (+(m[1] || 0)) * 86400 + (+(m[2] || 0)) * 3600 + (+(m[3] || 0)) * 60 + (+(m[4] || 0));
}

const today = (now) => new Date(now).toISOString().slice(0, 10);
const sha = (s) => createHash('sha256').update(s).digest('hex');

// ── YouTube Data API ───────────────────────────────────────────────────────────────────────────
class QuotaError extends Error {}

async function yt(path, params) {
  const u = new URL(`https://www.googleapis.com/youtube/v3/${path}`);
  for (const [k, v] of Object.entries({ ...params, key: process.env.YT_API_KEY })) u.searchParams.set(k, v);
  let r;
  try { r = await _fetch(u, { signal: AbortSignal.timeout(8000) }); } catch { throw new QuotaError('unreachable'); }
  if (r.status === 403 || r.status === 429) throw new QuotaError('quota');
  if (!r.ok) throw new QuotaError(`youtube ${r.status}`);
  return r.json();
}

/** One search.list (music category first, all videos if that comes back thin) + durations. */
async function youtubeSearch(q) {
  const base = { part: 'snippet', type: 'video', videoEmbeddable: 'true', safeSearch: 'moderate', maxResults: '20', q };
  let s = await yt('search', { ...base, videoCategoryId: '10' });
  if ((s.items?.length ?? 0) < 5) s = await yt('search', base);
  const items = (s.items || []).filter((i) => i.id?.videoId);
  const ids = items.map((i) => i.id.videoId);
  const durations = {};
  if (ids.length) {
    const v = await yt('videos', { part: 'contentDetails', id: ids.join(',') });
    for (const x of v.items || []) durations[x.id] = isoSeconds(x.contentDetails?.duration);
  }
  return items.map((i) => {
    const sn = i.snippet || {}, t = sn.thumbnails || {};
    return {
      videoId: i.id.videoId,
      title: decodeEntities(sn.title),
      artist: artistFromChannel(sn.channelTitle),
      channel: decodeEntities(sn.channelTitle),
      thumb: t.medium?.url || t.high?.url || t.default?.url || `https://i.ytimg.com/vi/${i.id.videoId}/mqdefault.jpg`,
      durationS: durations[i.id.videoId] ?? null,
    };
  });
}

// ── Matching a catalog song to a video ─────────────────────────────────────────────────────────
const NOISE = ['live', 'cover', 'remix', 'karaoke', 'reaction', 'instrumental', 'sped up', 'slowed', 'reverb', 'nightcore', '8d', 'lyrics', 'tiktok'];

/** Higher is better; null when the video is clearly not the song. */
/** Lower-case words with brackets kept as text, so "(Slowed + Reverb)" still shows its noise words. */
const loose = (s) => String(s ?? '').toLowerCase().normalize('NFKD').replace(/[\u0300-\u036f]/g, '').replace(/[^a-z0-9]+/g, ' ').trim();
const squash = (s) => loose(s).replace(/ /g, '');

export function matchScore(v, { artist, title, durationS }) {
  const a = normalize(artist), t = normalize(title), vt = normalize(v.title), va = normalize(v.artist);
  if (!t || !vt.includes(t)) return null;
  let s = 2;
  // The artist's own channel: "Artist - Topic", "ArtistVEVO", "Artist Official".
  const ch = squash(v.channel).replace(/(vevo|official|music)$/, '');
  if (/ - topic$/i.test(v.channel)) s += va === a ? 4 : 1;
  else if (a && ch === squash(artist)) s += 4;
  else if (a && (va.includes(a) || vt.includes(a))) s += 2;
  if (durationS && v.durationS) {
    const d = Math.abs(durationS - v.durationS);
    s += d <= 5 ? 2 : d <= 15 ? 1 : d > 90 ? -3 : 0;
  }
  const lt = loose(v.title), ltitle = loose(title);
  for (const n of NOISE) if (lt.includes(n) && !ltitle.includes(n)) s -= 3;
  return s;
}

export function bestMatch(videos, song) {
  let best = null, bestS = 2; // must beat a bare title hit
  for (const v of videos) {
    const s = matchScore(v, song);
    if (s != null && s > bestS) { best = v; bestS = s; }
  }
  return best;
}

// ── Budgets ────────────────────────────────────────────────────────────────────────────────────
async function spend(device, now) {
  const st = await store(), day = today(now);
  const budget = +(process.env.DAILY_UNIT_BUDGET || 9000), perDevice = +(process.env.DEVICE_DAILY_SEARCHES || 40);
  const total = (await st.get(`budget/${day}.json`)) || { units: 0 };
  if (total.units + SEARCH_COST > budget) throw new QuotaError('daily budget');
  const dk = `budget/${day}/${sha(device).slice(0, 24)}.json`;
  const dev = (await st.get(dk)) || { searches: 0 };
  if (dev.searches >= perDevice) return false;
  await st.put(dk, { searches: dev.searches + 1 });
  await st.put(`budget/${day}.json`, { units: total.units + SEARCH_COST });
  return true;
}

// ── Handler ────────────────────────────────────────────────────────────────────────────────────
const json = (statusCode, body) => ({ statusCode, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' }, body: JSON.stringify(body) });

async function cachedSearch(q, device, now) {
  const st = await store(), key = `search/${sha(normalize(q))}.json`;
  const hit = await st.get(key);
  if (hit && now - hit.at < SEARCH_TTL_MS) return { results: hit.results, cached: true };
  if (!(await spend(device, now))) return { limited: true };
  const results = await youtubeSearch(q);
  await st.put(key, { at: now, results });
  return { results, cached: false };
}

/** YouTube Music's own tracks first (`songs=1`, the subscriber filter): "Artist - Topic" uploads, then official
 *  channels, then everything else, each group in YouTube's order. Pure. */
export function songsFirst(results) {
  const rank = (v) => (/\s-\s*topic$/i.test(v.channel || '') ? 0 : /(vevo|official)$/i.test((v.channel || '').replace(/\s+/g, '')) ? 1 : 2);
  return results.map((v, i) => [v, i]).sort((a, b) => rank(a[0]) - rank(b[0]) || a[1] - b[1]).map(([v]) => v);
}

// Lambda calls handler(event, context): the clock is only injectable as a number (tests).
export async function handler(event, clock) {
  const now = typeof clock === 'number' ? clock : Date.now();
  const path = event.rawPath || '/', qs = event.queryStringParameters || {};
  if (path === '/health') return json(200, { ok: true });
  const device = (event.headers || {})['x-pocketdj-device'] || '';
  if (!DEVICE_RE.test(device)) return json(400, { error: 'missing X-PocketDJ-Device' });
  if ((event.requestContext?.http?.method || 'GET') !== 'GET') return json(405, { error: 'GET only' });
  if (!process.env.YT_API_KEY) return json(503, { error: 'not configured', fallback: 'web' });
  try {
    if (path === '/search') {
      const q = String(qs.q || '').trim().slice(0, MAX_Q);
      if (!q) return json(400, { error: 'q required' });
      const r = await cachedSearch(q, device, now);
      if (r.limited) return json(429, { error: 'too many searches today', fallback: 'web' });
      return json(200, qs.songs === '1' ? { ...r, results: songsFirst(r.results) } : r);
    }
    if (path === '/match') {
      const songId = String(qs.songId || ''), artist = String(qs.artist || '').slice(0, MAX_Q), title = String(qs.title || '').slice(0, MAX_Q);
      if (!SONG_RE.test(songId) || !title) return json(400, { error: 'songId and title required' });
      const st = await store(), key = `match/${sha(songId)}.json`;
      const hit = await st.get(key);
      if (hit) { const id = hit.videoId !== undefined ? hit.videoId : hit.video?.videoId ?? null; return json(200, { video: id ? { videoId: id } : null, cached: true }); }
      const r = await cachedSearch(`${artist} ${title}`.trim(), device, now);
      if (r.limited) return json(429, { error: 'too many searches today', fallback: 'web' });
      const video = bestMatch(r.results, { artist, title, durationS: +qs.durationS || null });
      await st.put(key, { at: now, videoId: video?.videoId ?? null }); // a miss is remembered too, so nobody pays for it again
      return json(200, { video, cached: false });
    }
    return json(404, { error: 'not found' });
  } catch (e) {
    if (e instanceof QuotaError) return json(503, { error: e.message, fallback: 'web' });
    console.error(e);
    return json(500, { error: 'internal' });
  }
}
