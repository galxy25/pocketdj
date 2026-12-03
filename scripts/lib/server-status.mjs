// GET /status — one glance "is the rip server healthy, and if not what do I press?" for the app's
// Settings ▸ Rip server row. Pure: the server passes in the facts, this returns the verdict.
// level: 'ok' (all good) | 'warn' (degraded, will likely self-heal) | 'action' (needs a repair).
// Each check may carry `repair: {action, label}` — an action POST /repair accepts.
const MIN = 60_000;
const rank = { ok: 0, warn: 1, action: 2 };

export function buildStatus(f, now = Date.now()) {
  const checks = [];
  const add = (id, status, label, detail, repair) => checks.push({ id, status, label, detail, ...(repair ? { repair } : {}) });

  if (!f.manifest.loaded) {
    add('manifest', 'action', 'Rip index not loaded', f.manifest.loadError || 'The rip index could not be read from S3; rips are paused.', { action: 'reload-manifest', label: 'Reload rip index' });
  } else if (f.manifest.blockedReason) {
    add('manifest', 'action', 'Rip index save blocked', f.manifest.blockedReason, { action: 'reload-manifest', label: 'Reload rip index' });
  } else {
    add('manifest', 'ok', 'Rip index', `${f.manifest.count} songs`);
  }

  const o = f.orphans;
  if (o && o.sweptAt) {
    if (o.adoptable > 0) add('orphans', 'action', 'Ripped songs missing from the index', `${o.adoptable} rips are in storage but not in the index${o.skipped ? ` (+${o.skipped} with a bad length, need re-rip)` : ''}.`, { action: 'reconcile-manifest', label: 'Add them to the index' });
    else if (o.skipped > 0) add('orphans', 'warn', 'Bad-length rips in storage', `${o.skipped} rips have the wrong length vs the catalog; re-rip them.`);
    else add('orphans', 'ok', 'Index matches storage', `checked ${Math.round((now - o.sweptAt) / MIN)} min ago`);
  } else add('orphans', 'warn', 'Storage check pending', 'The first index-vs-storage check has not run yet.');

  const q = f.queue;
  const stuck = q.oldestQueuedAgeMs != null && q.oldestQueuedAgeMs > 30 * MIN;
  add('queue', stuck ? 'warn' : 'ok', 'Rip queue', `${q.depth} waiting${q.active ? ', 1 capturing' : ''}${q.oldestQueuedAgeMs != null ? `, oldest ${Math.round(q.oldestQueuedAgeMs / MIN)} min` : ''}`);

  const r = f.recent; // last N terminal rip outcomes: {ok, reason}[]
  const bad = r.filter((x) => !x.ok && !x.permanent);
  if (r.length >= 4 && bad.length / r.length >= 0.75) add('capture', 'action', 'Captures are failing', `${bad.length} of the last ${r.length} rips failed (${bad[bad.length - 1]?.reason || 'unknown'}). Check Music and Audio Hijack on the server Mac.`);
  else add('capture', 'ok', 'Capture', r.length ? `${r.length - bad.length} of the last ${r.length} rips succeeded` : 'no recent rips');

  if (f.aws.lastErrorAt && now - f.aws.lastErrorAt < 10 * MIN) add('aws', 'warn', 'Storage access errors', `${f.aws.lastError || 'AWS error'} (${Math.round((now - f.aws.lastErrorAt) / MIN)} min ago)`);
  else add('aws', 'ok', 'Storage access', 'ok');

  const t = f.timbre;
  if (t && t.failed > 0) add('timbre', 'warn', 'Sound analysis', `${t.failed} songs could not be analysed`);
  else if (t && t.outstanding > 0) add('timbre', 'warn', 'Sound analysis catching up', `${t.outstanding} songs outstanding`);
  else add('timbre', 'ok', 'Sound analysis', 'up to date');

  const level = checks.reduce((m, c) => (rank[c.status] > rank[m] ? c.status : m), 'ok');
  const need = checks.filter((c) => c.status === 'action');
  return { ok: level !== 'action', level, summary: level === 'ok' ? 'Healthy' : need.length ? need[0].label : checks.find((c) => c.status === 'warn').label, checks,
    repairs: need.filter((c) => c.repair).map((c) => c.repair) };
}
