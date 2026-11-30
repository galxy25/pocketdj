// node --test scripts/lambda/youtube-search/test/youtube-search.test.mjs
import { test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { handler, setStore, setFetch, isoSeconds, artistFromChannel, matchScore, bestMatch } from '../index.mjs';

class MemStore {
  constructor() { this.m = new Map(); }
  async get(k) { return this.m.has(k) ? structuredClone(this.m.get(k)) : null; }
  async put(k, v) { this.m.set(k, structuredClone(v)); }
}

const DEV = 'device-aaaa-1111';
const NOW = Date.UTC(2026, 10, 28, 12);
let st, calls, searchItems, status;

const item = (id, title, channel) => ({ id: { videoId: id }, snippet: { title, channelTitle: channel, thumbnails: { medium: { url: `https://i.ytimg.com/vi/${id}/m.jpg` } } } });

beforeEach(() => {
  st = new MemStore(); setStore(st);
  calls = []; status = 200;
  searchItems = [
    item('aaaaaaaaaa1', 'Outta Time (feat. Drake)', 'Bryson Tiller - Topic'),
    item('aaaaaaaaaa2', 'Bryson Tiller - Outta Time (Live)', 'Some Fan'),
    item('aaaaaaaaaa3', 'Outta Time &amp; More', 'Bryson Tiller'),
    item('aaaaaaaaaa4', 'Outta Time karaoke', 'Karaoke Co'),
    item('aaaaaaaaaa5', 'Other Song', 'Bryson Tiller - Topic'),
  ];
  setFetch(async (u) => {
    calls.push(u.pathname.split('/').pop());
    if (status !== 200) return { ok: false, status, json: async () => ({}) };
    if (u.pathname.endsWith('/search')) return { ok: true, status: 200, json: async () => ({ items: searchItems }) };
    return { ok: true, status: 200, json: async () => ({ items: u.searchParams.get('id').split(',').map((id, i) => ({ id, contentDetails: { duration: i === 0 ? 'PT3M44S' : 'PT5M10S' } })) }) };
  });
  process.env.YT_API_KEY = 'k';
  delete process.env.DAILY_UNIT_BUDGET; delete process.env.DEVICE_DAILY_SEARCHES;
});

const call = (path, query, { device = DEV, now = NOW, method = 'GET' } = {}) =>
  handler({ rawPath: path, requestContext: { http: { method } }, headers: device ? { 'x-pocketdj-device': device } : {}, queryStringParameters: query }, now)
    .then((r) => ({ status: r.statusCode, body: JSON.parse(r.body) }));

test('helpers', () => {
  assert.equal(isoSeconds('PT3M44S'), 224);
  assert.equal(isoSeconds('PT1H'), 3600);
  assert.equal(isoSeconds('bogus'), null);
  assert.equal(artistFromChannel('Bryson Tiller - Topic'), 'Bryson Tiller');
});

test('a Lambda context object as the 2nd argument is not taken for the clock', async () => {
  const r = await handler({ rawPath: '/search', requestContext: { http: { method: 'GET' } }, headers: { 'x-pocketdj-device': DEV }, queryStringParameters: { q: 'ctx' } }, { functionName: 'x' });
  assert.equal(r.statusCode, 200);
});

test('health needs no device', async () => {
  assert.deepEqual(await call('/health', {}, { device: '' }), { status: 200, body: { ok: true } });
});

test('device header and GET required, unknown route 404', async () => {
  assert.equal((await call('/search', { q: 'x' }, { device: '' })).status, 400);
  assert.equal((await call('/search', { q: 'x' }, { method: 'POST' })).status, 405);
  assert.equal((await call('/nope', {})).status, 404);
  assert.equal((await call('/search', {})).status, 400);
});

test('no key configured -> web fallback', async () => {
  delete process.env.YT_API_KEY;
  assert.deepEqual((await call('/search', { q: 'x' })).body.fallback, 'web');
});

test('search maps results, decodes entities, strips "- Topic", adds durations', async () => {
  const r = await call('/search', { q: 'outta time' });
  assert.equal(r.status, 200);
  assert.equal(r.body.cached, false);
  const [a, , c] = r.body.results;
  assert.deepEqual(a, { videoId: 'aaaaaaaaaa1', title: 'Outta Time (feat. Drake)', artist: 'Bryson Tiller', channel: 'Bryson Tiller - Topic', thumb: 'https://i.ytimg.com/vi/aaaaaaaaaa1/m.jpg', durationS: 224 });
  assert.equal(c.title, 'Outta Time & More');
  assert.deepEqual(calls, ['search', 'videos']);
});

test('thin music-category result retries without the category', async () => {
  searchItems = searchItems.slice(0, 2);
  await call('/search', { q: 'rare' });
  assert.deepEqual(calls, ['search', 'search', 'videos']);
});

test('the same query (any case/spacing) is served from cache for 30 days, then refetched', async () => {
  await call('/search', { q: 'Outta  Time' });
  const hit = await call('/search', { q: 'outta time' }, { now: NOW + 29 * 86400e3 });
  assert.equal(hit.body.cached, true);
  assert.equal(calls.length, 2);
  const stale = await call('/search', { q: 'outta time' }, { now: NOW + 31 * 86400e3 });
  assert.equal(stale.body.cached, false);
});

test('per-device daily limit returns 429 with the web fallback; cache hits stay free', async () => {
  process.env.DEVICE_DAILY_SEARCHES = '2';
  await call('/search', { q: 'one' }); await call('/search', { q: 'two' });
  const r = await call('/search', { q: 'three' });
  assert.equal(r.status, 429); assert.equal(r.body.fallback, 'web');
  assert.equal((await call('/search', { q: 'one' })).status, 200);
  assert.equal((await call('/search', { q: 'three' }, { device: 'device-bbbb-2222' })).status, 200);
  assert.equal((await call('/search', { q: 'four' }, { now: NOW + 86400e3 })).status, 200); // next day
});

test('global unit budget stops calls before Google does', async () => {
  process.env.DAILY_UNIT_BUDGET = '150';
  await call('/search', { q: 'one' });
  const r = await call('/search', { q: 'two' }, { device: 'device-cccc-3333' });
  assert.equal(r.status, 503); assert.equal(r.body.fallback, 'web');
});

test('YouTube 403 quota -> 503 web fallback', async () => {
  status = 403;
  const r = await call('/search', { q: 'x' });
  assert.equal(r.status, 503); assert.equal(r.body.fallback, 'web');
});

test('match prefers the Topic upload with the right artist and length; noise loses', () => {
  const vids = [
    { videoId: 'live', title: 'Bryson Tiller - Outta Time (Live)', artist: 'Some Fan', channel: 'Some Fan', durationS: 230 },
    { videoId: 'topic', title: 'Outta Time (feat. Drake)', artist: 'Bryson Tiller', channel: 'Bryson Tiller - Topic', durationS: 224 },
    { videoId: 'kar', title: 'Outta Time karaoke', artist: 'Karaoke Co', channel: 'Karaoke Co', durationS: 224 },
  ];
  const song = { artist: 'Bryson Tiller', title: 'Outta Time', durationS: 225 };
  assert.equal(bestMatch(vids, song).videoId, 'topic');
  assert.equal(matchScore(vids[2], song) < matchScore(vids[1], song), true);
  assert.equal(bestMatch([{ videoId: 'x', title: 'Different', artist: 'A', channel: 'A', durationS: 1 }], song), null);
  assert.equal(bestMatch([vids[0]], { ...song, title: 'Outta Time (Live)' })?.videoId, 'live');
});

test('match: noise inside brackets counts; the VEVO channel is official (real 2026-11-28 results)', () => {
  const song = { artist: 'Bryson Tiller', title: 'Outta Time', durationS: 224 };
  const vids = [
    { videoId: 'slow', title: 'bryson tiller & drake - outta time (slowed + reverb)', artist: 'slerb', channel: 'slerb', durationS: 233 },
    { videoId: 'lyr', title: 'Bryson Tiller - Outta Time (Lyrics) ft. Drake', artist: 'Vibe Music', channel: 'Vibe Music', durationS: 199 },
    { videoId: 'vevo', title: 'Bryson Tiller - Outta Time (Visualizer) ft. Drake', artist: 'BrysonTillerVEVO', channel: 'BrysonTillerVEVO', durationS: 200 },
  ];
  assert.equal(bestMatch(vids, song).videoId, 'vevo');
});

test('/match caches by songId (hit and miss), so the second asker costs nothing', async () => {
  const q = { songId: 'am:123', artist: 'Bryson Tiller', title: 'Outta Time', durationS: '225' };
  const r = await call('/match', q);
  assert.equal(r.body.video.videoId, 'aaaaaaaaaa1');
  assert.equal(r.body.cached, false);
  const again = await call('/match', q, { device: 'device-dddd-4444' });
  assert.equal(again.body.cached, true);
  assert.deepEqual(again.body.video, { videoId: 'aaaaaaaaaa1' }); // only the id outlives YouTube's 30 days
  assert.equal(calls.length, 2);
  const miss = await call('/match', { songId: 'am:999', artist: 'Nobody', title: 'Zzzz' });
  assert.equal(miss.body.video, null);
  assert.equal((await call('/match', { songId: 'am:999', artist: 'Nobody', title: 'Zzzz' })).body.cached, true);
  assert.equal((await call('/match', { songId: 'bad id!', title: 'x' })).status, 400);
});

test('songsFirst puts Topic uploads, then official channels, first; keeps order within a group', async () => {
  const { songsFirst } = await import('../index.mjs');
  const vs = [{ videoId: 'a', channel: 'Fan Uploads' }, { videoId: 'b', channel: 'ArtistVEVO' },
    { videoId: 'c', channel: 'Artist - Topic' }, { videoId: 'd', channel: 'Other' }, { videoId: 'e', channel: 'Band - Topic' }];
  assert.deepEqual(songsFirst(vs).map((v) => v.videoId), ['c', 'e', 'b', 'a', 'd']);
});
