// UNIT: the host/song failure classifier, the remote trust boundary, and the job-scoped remote stop.
// These drive the REAL functions in scripts/lib/capture-host.mjs. The reason literals are read from the
// real scripts/rip-one.mjs, so a renamed reason fails here instead of silently becoming a song failure.
import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  isHostLevelFailure, APPLEEVENT_RE, KNOWN_REMOTE_REASONS, validateRemoteResult,
  remoteStopCommand, normalizeHost, CAPTURE_JOB_MARK,
} from '../../scripts/lib/capture-host.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const riponeSrc = readFileSync(resolve(REPO, 'scripts/rip-one.mjs'), 'utf8');

describe('failure classification uses the real reason strings', () => {
  it('every reason rip-one can emit for a host problem is host-level', () => {
    for (const reason of ['play-not-started', 'ah-not-recording', 'host-applescript-timeout', 'host-unreachable']) {
      expect(isHostLevelFailure(reason), reason).toBe(true);
    }
  });

  it('rip-one emits host-applescript-timeout, and the classifier accepts it', () => {
    expect(riponeSrc).toMatch(/'host-applescript-timeout'/);
    expect(isHostLevelFailure('host-applescript-timeout')).toBe(true);
  });

  it('the AppleEvent pattern matches the skill error texts that mean a dead Music layer', () => {
    // osascript error text as the rip skill surfaces it
    for (const err of [
      'execution error: Music got an error: AppleEvent timed out. (-1712)',
      'execution error: Music got an error: The operation couldn’t be completed. (-1743)',
      'spawnSync osascript ETIMEDOUT',
    ]) {
      expect(APPLEEVENT_RE.test(err), err).toBe(true);
    }
    expect(APPLEEVENT_RE.test('no matching track in the library')).toBe(false);
  });

  it('song-level reasons are NOT host-level', () => {
    for (const reason of ['no-match', 'wrong-track', 'unplayable-row', 'short-capture', 'long-capture', 'system', 'no-matching-edition']) {
      expect(isHostLevelFailure(reason), reason).toBe(false);
    }
  });

  it('every host-level reason rip-one can emit is also a known remote reason', () => {
    for (const reason of ['play-not-started', 'ah-not-recording', 'host-applescript-timeout']) {
      expect(KNOWN_REMOTE_REASONS.has(reason), reason).toBe(true);
    }
  });
});

describe('the remote RESULT is validated before it is folded', () => {
  const song = 'sng_capa00000001';
  const good = { ok: true, key: `rips/${song}.mp3`, bytes: 2000, durationMs: 60000, measuredMs: 60000, lengthVerdict: 'ok' };

  it('accepts a result that names this job’s song, and keeps only whitelisted fields', () => {
    const v = validateRemoteResult({ ...good, phase: 'searching', songId: 'sng_other', manifest: 'x' }, song);
    expect(v.ok).toBe(true);
    expect(v.fields.key).toBe(`rips/${song}.mp3`);
    expect(v.fields).not.toHaveProperty('phase');
    expect(v.fields).not.toHaveProperty('songId');
    expect(v.fields).not.toHaveProperty('manifest');
  });

  it('rejects a result for another song', () => {
    const v = validateRemoteResult({ ...good, key: 'rips/sng_capb00000001.mp3' }, song);
    expect(v.ok).toBe(false);
  });

  it('rejects a result without a byte count, and a non-success', () => {
    expect(validateRemoteResult({ ...good, bytes: 0 }, song).ok).toBe(false);
    expect(validateRemoteResult({ ...good, ok: false }, song).ok).toBe(false);
    expect(validateRemoteResult(null, song).ok).toBe(false);
  });
});

describe('the remote stop is scoped to the job it owns', () => {
  it('a job-scoped stop targets only that job marker, never the broad rip-one or rip.mjs patterns', () => {
    const jobId = '3b929edc-0000-4000-8000-000000000001';
    const cmd = remoteStopCommand(jobId);
    expect(cmd).toContain(`[-]-capture-job ${jobId}`);
    expect(cmd).not.toMatch(/rip-one\.mjs/);
    expect(cmd).not.toMatch(/rip\/rip\.mjs/);
    expect(cmd).toMatch(/Rip Stop/);
    expect(cmd).toMatch(/tell application "Music" to pause/);
    expect(cmd).toMatch(/echo STOPPED/);
  });

  it('a boot-time stop (no job id) matches only the owned marker prefix', () => {
    const cmd = remoteStopCommand(null);
    expect(cmd).toContain('[-]-capture-job ');
    expect(cmd).toMatch(/^sh -c /);   // every remote command goes through sh -c
  });

  it('refuses a job id that could inject a pattern', () => {
    expect(() => remoteStopCommand("x'; rm -rf ~; '")).toThrow();
  });

  it('rip-one passes the marker through to the rip skill', () => {
    expect(CAPTURE_JOB_MARK).toBe('--capture-job');
    expect(riponeSrc).toMatch(/CAPTURE_JOB_MARK, CAPTURE_JOB/);
  });
});

describe('host config validation', () => {
  it('rejects an ssh target that starts with a dash (ssh option injection)', () => {
    expect(() => normalizeHost({ name: 'air', ssh: '-oProxyCommand=evil', repo: '~/forges/levi/pocketdj' })).toThrow();
  });
  it('rejects a bare / or ~ as the repo', () => {
    expect(() => normalizeHost({ name: 'air', ssh: 'enterprise@h', repo: '/' })).toThrow();
    expect(() => normalizeHost({ name: 'air', ssh: 'enterprise@h', repo: '~' })).toThrow();
  });
  it('accepts a normal host', () => {
    expect(normalizeHost({ name: 'air', ssh: 'enterprise@100.114.190.91', repo: '~/forges/levi/pocketdj' }).name).toBe('air');
  });
});
