// node --test scripts/test-resolve-catalog.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { bestMatch, orderWork } from './resolve-apple-music-catalog.mjs';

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
