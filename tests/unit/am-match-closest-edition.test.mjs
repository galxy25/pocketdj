// findInLibrary + expectedMs: several library rows can share one exact key (album cut,
// compilation re-release, radio edit, DJ-mix segment). The rip must capture the edition whose
// length matches the catalog, not whichever row Library.xml listed first. 2026-12-11: 33 of
// 45 Dec-2 re-rips were the wrong edition (Madonna "Borderline" 3:58 Celebration vs 5:21 album).
import { describe, it, expect } from 'vitest';
import { indexLibrary, findInLibrary, closestEdition } from '../../scripts/lib/am-match.mjs';

const row = (pid, title, lengthMs, extra = {}) =>
  ({ persistentID: pid, artist: 'Madonna', title, album: 'x', lengthMs, kind: 'Apple Music AAC audio file', ...extra });

describe('findInLibrary edition by expected length', () => {
  const lib = indexLibrary([
    row('CELEB', 'Borderline', 238360),
    row('ALBUM', 'Borderline', 320893),
  ]);

  it('keeps first-in-wins when no expected length is given', () => {
    expect(findInLibrary(lib, 'Madonna', 'Borderline').hit.persistentID).toBe('CELEB');
  });

  it('picks the row closest to the expected length', () => {
    expect(findInLibrary(lib, 'Madonna', 'Borderline', { expectedMs: 320900 }).hit.persistentID).toBe('ALBUM');
    expect(findInLibrary(lib, 'Madonna', 'Borderline', { expectedMs: 240000 }).hit.persistentID).toBe('CELEB');
  });

  it('prefers a playable row over a placeholder even if the placeholder is closer', () => {
    const l2 = indexLibrary([
      row('PLACE', 'Borderline', 320900, { kind: undefined }),
      row('PLAY', 'Borderline', 318000),
    ]);
    expect(findInLibrary(l2, 'Madonna', 'Borderline', { expectedMs: 320900 }).hit.persistentID).toBe('PLAY');
  });

  it('falls back to the closest row when none is playable', () => {
    const l3 = indexLibrary([
      row('A', 'Borderline', 100000, { kind: undefined }),
      row('B', 'Borderline', 320000, { kind: undefined }),
    ]);
    expect(findInLibrary(l3, 'Madonna', 'Borderline', { expectedMs: 321000 }).hit.persistentID).toBe('B');
  });

  it('still honours a required explicitness, choosing by length within it', () => {
    const l4 = indexLibrary([
      row('CLEAN_LONG', 'Song', 300000, { explicit: false }),
      row('EXPL_SHORT', 'Song', 200000, { explicit: true }),
      row('EXPL_LONG', 'Song', 301000, { explicit: true }),
    ]);
    expect(findInLibrary(l4, 'Madonna', 'Song', { explicitness: 'explicit', expectedMs: 300000 }).hit.persistentID).toBe('EXPL_LONG');
    expect(findInLibrary(l4, 'Madonna', 'Song', { explicitness: 'clean', expectedMs: 200000 }).hit.persistentID).toBe('CLEAN_LONG');
  });

  it('ignores rows without a length, and is a no-op for empty lists', () => {
    expect(closestEdition([], 1000)).toBe(null);
    expect(closestEdition([{ persistentID: 'X' }], 1000)).toBe(null);
    const l5 = indexLibrary([row('NOLEN', 'Borderline', undefined), row('LEN', 'Borderline', 238000)]);
    expect(findInLibrary(l5, 'Madonna', 'Borderline', { expectedMs: 320000 }).hit.persistentID).toBe('LEN');
  });

  it('prefers a real file over an HLS stream row, HLS over a placeholder', () => {
    const l7 = indexLibrary([
      row('HLS', 'Quiet Storm', 468300, { kind: 'HLS media' }),
      row('AAC', 'Quiet Storm', 468000),
    ]);
    expect(findInLibrary(l7, 'Madonna', 'Quiet Storm', { expectedMs: 468300 }).hit.persistentID).toBe('AAC');
    const l8 = indexLibrary([
      row('PH', 'Quiet Storm', 468300, { kind: undefined }),
      row('HLS', 'Quiet Storm', 468000, { kind: 'HLS media' }),
    ]);
    expect(findInLibrary(l8, 'Madonna', 'Quiet Storm', { expectedMs: 468300 }).hit.persistentID).toBe('HLS');
  });

  it('keeps library order on ties', () => {
    const l6 = indexLibrary([row('FIRST', 'Borderline', 300000), row('SECOND', 'Borderline', 300000)]);
    expect(findInLibrary(l6, 'Madonna', 'Borderline', { expectedMs: 300000 }).hit.persistentID).toBe('FIRST');
  });
});
