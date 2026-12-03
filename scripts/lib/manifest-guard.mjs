// Guards so a bad load can never silently destroy the manifest again (see manifest-reconcile.mjs).

/// Refuse a save that would shrink the manifest catastrophically versus the high-water mark.
/// Small legit shrinkage (/rip-repair drops a few entries for a moment) always passes.
export function shrinkVerdict(highWater, nextCount, { ratio = 0.5, minPrev = 100 } = {}) {
  if (!(highWater >= minPrev)) return { ok: true };
  if (nextCount >= Math.floor(highWater * ratio)) return { ok: true };
  return { ok: false, reason: `refusing to save ${nextCount} entries over a high-water mark of ${highWater} (< ${Math.round(ratio * 100)}%)` };
}

/// Daily backup names (manifest-YYYYMMDD.json) beyond `keep` newest → names to delete.
export function backupsToPrune(names, keep = 14) {
  return names.filter((n) => /^manifest-\d{8}\.json$/.test(n)).sort().reverse().slice(keep);
}
export const backupNameFor = (d = new Date()) =>
  `manifest-${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, '0')}${String(d.getDate()).padStart(2, '0')}.json`;
