// node --test scripts/test-resolve-catalog.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { bestMatch, orderWork, strictRow } from './resolve-apple-music-catalog.mjs';

const row = (trackName, artistName, collectionName = 'Other', trackId = 1) => ({ trackName, artistName, collectionName, trackId });
const song = (name, artist = 'AJ McQueen') => ({ name, artist });

test('strict score accepts the same song and rejects a different one', () => {
  assert.equal(bestMatch(song('Muddle'), 'X', [row('Muddle', 'AJ McQueen')], 'clean', 85)?.storeId, '1');
  assert.equal(bestMatch(song('Hold On (feat. Erykah Badu)', 'Pharoahe Monch'), 'X', [row('Hold On', 'Pharoahe Monch')], 'clean', 85)?.storeId, '1');
  assert.equal(bestMatch(song('Muddle'), 'X', [row('Muddle', 'Someone Else')], 'clean', 85), null);
  assert.equal(bestMatch(song('Trust'), 'X', [row('Trust Issues', 'AJ McQueen')], 'clean', 85), null);
  assert.equal(bestMatch(song('Muddle'), 'X', [row('Muddle (Remix)', 'AJ McQueen')], 'clean', 85), null);
});

test('order: asked-for ids, then newest added, undated last', () => {
  const t = [{ id: 'u' }, { id: 'old', dateAdded: 1 }, { id: 'new', dateAdded: 9 }, { id: 'ask', dateAdded: 2 }];
  assert.deepEqual(orderWork(t, { newestFirst: true, first: new Set(['ask']) }).map((s) => s.id), ['ask', 'new', 'old', 'u']);
});

test('strict rows: version, length and explicitness must agree', () => {
  const s = { name: 'Danceteria', artist: 'Madonna', length: 200000, explicit: true };
  const r = { trackName: 'Danceteria', trackTimeMillis: 201000, trackExplicitness: 'explicit', collectionName: 'X' };
  assert.equal(strictRow(s, r), true);
  assert.equal(strictRow(s, { ...r, trackName: 'Danceteria (Instrumental)' }), false);
  assert.equal(strictRow(s, { ...r, trackTimeMillis: 210000 }), false);
  assert.equal(strictRow(s, { ...r, trackExplicitness: 'cleaned' }), false);
  assert.equal(strictRow({ ...s, explicit: false }, r), false);
  assert.equal(strictRow(s, { ...r, collectionName: 'NYE 2024 (DJ Mix)' }), false);
  assert.equal(strictRow({ ...s, length: undefined }, r), false);
});

test('nightly mode keeps ids it has and skips old loose cache hits', () => {
  const d = mkdtempSync(join(tmpdir(), 'amid-'));
  const songs = [{ id: 'has', name: 'a', artist: 'b', appleMusicId: '1' }, { id: 'loose', name: 'a', artist: 'b' }, { id: 'strict', name: 'a', artist: 'b' }];
  writeFileSync(join(d, 'i.json'), JSON.stringify({ songs, albums: [] }));
  writeFileSync(join(d, 'c.ndjson'), [{ id: 'has', storeId: '9', collectionId: '9' }, { id: 'loose', storeId: '8', collectionId: '8' },
    { id: 'strict', storeId: '7', collectionId: '7', strict: true }].map((x) => JSON.stringify(x)).join('\n') + '\n');
  // a fetch stub that finds nothing: no network in tests
  writeFileSync(join(d, 'stub.mjs'), "globalThis.fetch = async () => ({ status: 200, json: async () => ({ results: [] }) });");
  execFileSync(process.execPath, ['--import', join(d, 'stub.mjs'), fileURLToPath(new URL('./resolve-apple-music-catalog.mjs', import.meta.url)),
    '--index', join(d, 'i.json'), '--cache', join(d, 'c.ndjson'), '--only-missing-id', '--min-score', '85', '--delay-ms', '1'], { stdio: 'pipe' });
  const out = JSON.parse(readFileSync(join(d, 'i.json'), 'utf8')).songs.map((s) => s.appleMusicId);
  assert.deepEqual(out, ['1', undefined, '7']);
  rmSync(d, { recursive: true });
});
