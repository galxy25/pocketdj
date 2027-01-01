// @vitest-environment node
// LEFTOVER AUDIO (2026-12-31): a busy Mac missed one state check, the capture of "Circus Circus
// Free$tyle" was ended at 125 s, the pause after it went unanswered, Music played on, and 30 s of it
// became the start of "Higher Ground". These tests replay that on a fake clock and a fake rig.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { mkdtempSync, mkdirSync, writeFileSync, chmodSync, readFileSync, existsSync, readdirSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import { ensureQuiet, watchToEnd, PROBE_SCRIPT, PAUSE_SCRIPT } from '../../scripts/lib/music-health.mjs';

const REPO = resolve(__dirname, '../..');

// Music on a fake clock. `answer(t)` is the reply to a state check at t ms; null = it timed out.
function fakeMusic(answer) {
  let t = 0; const sent = [];
  return { sent, now: () => t, sleep: async (ms) => { t += ms; },
    osa: async (script, timeout) => {
      sent.push(script);
      const out = script === PROBE_SCRIPT ? answer(t) : '';
      if (out == null) { t += timeout; return { ok: false, out: '', err: 'ETIMEDOUT' }; }
      t += 50; return { ok: true, out, err: '' };
    } };
}
const pos = (t) => `playing|${(t / 1000).toFixed(1)}`;

describe('watchToEnd', () => {
  it('a missed state check is not the end of the song', async () => {
    const m = fakeMusic((t) => (t > 120_000 && t < 150_000 ? null : pos(t)));
    const r = await watchToEnd({ ...m, durationSec: 292, capMs: 301_000 });
    expect(r.end).toBe('finished');
    expect(r.unanswered).toBeGreaterThan(0);
    expect(r.positionSec).toBeGreaterThan(291);
  });
  it('a stop Music reports partway is a fragment', async () => {
    const m = fakeMusic((t) => (t > 120_000 ? 'paused|120.0' : pos(t)));
    const r = await watchToEnd({ ...m, durationSec: 292, capMs: 301_000 });
    expect(r).toMatchObject({ end: 'stopped-early', positionSec: 120 });
  });
  it('a stop seen after missed checks at the very end is a normal ending', async () => {
    const m = fakeMusic((t) => (t > 200_000 && t < 219_000 ? null : t >= 219_000 ? 'stopped|missing value' : pos(t)));
    expect((await watchToEnd({ ...m, durationSec: 218, capMs: 227_000 })).end).toBe('finished');
  });
  it('position 0 as the song ends is the end, not a stop at 2 s', async () => {
    for (const wrap of ['playing|0.0', 'paused|0.5']) {
      const m = fakeMusic((t) => (t >= 490_500 ? 'stopped|missing value' : t >= 488_000 ? wrap : pos(t)));
      const r = await watchToEnd({ ...m, durationSec: 488.6, capMs: 498_000 });
      expect(r.end).toBe('finished');
      expect(r.positionSec).toBeGreaterThan(480);
    }
  });
  it('going back to the start partway is still a fragment', async () => {
    const m = fakeMusic((t) => (t > 102_000 ? 'stopped|missing value' : t > 100_000 ? 'playing|0.0' : pos(t)));
    expect((await watchToEnd({ ...m, durationSec: 488.6, capMs: 498_000 })).end).toBe('stopped-early');
  });
  it('Music never answering again is not a finished song', async () => {
    const m = fakeMusic((t) => (t > 30_000 ? null : pos(t)));
    expect(await watchToEnd({ ...m, durationSec: 292, capMs: 301_000 })).toMatchObject({ end: 'stopped-early', lost: true });
  });
});

describe('ensureQuiet', () => {
  it('asks again until Music says it is paused', async () => {
    let n = 0;
    const m = fakeMusic((t) => (++n < 3 ? null : n < 5 ? pos(t) : 'paused|12.0'));
    expect((await ensureQuiet({ ...m, timeoutMs: 120_000 })).quiet).toBe(true);
    expect(m.sent.filter((s) => s === PAUSE_SCRIPT).length).toBe(5);
  });
  it('no answer and still playing both mean NOT quiet', async () => {
    expect((await ensureQuiet({ ...fakeMusic(() => null), timeoutMs: 60_000 })).quiet).toBe(false);
    expect((await ensureQuiet({ ...fakeMusic(pos), timeoutMs: 60_000 })).quiet).toBe(false);
  });
});

describe('the recorder itself, against the fake rig', () => {
  let work, bin;
  beforeAll(() => {
    work = mkdtempSync(join(tmpdir(), 'pdj-leftover-')); bin = join(work, 'bin'); mkdirSync(bin);
    for (const n of ['osascript', 'shortcuts']) {
      writeFileSync(join(bin, n), `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-music-rig.mjs'))} "$@"\n`);
      chmodSync(join(bin, n), 0o755);
    }
    writeFileSync(join(work, 'library.xml'), `<plist><dict><dict>
<key>Persistent ID</key><string>AAAABBBBCCCC1111</string>
<key>Name</key><string>Fake Song</string>
<key>Artist</key><string>Fake Artist</string>
<key>Album</key><string>Fake Album</string>
</dict></dict></plist>`);
  });
  afterAll(() => rmSync(work, { recursive: true, force: true }));

  const rip = (name, env, extra = {}) => {
    const log = join(work, `${name}.log`), ah = join(work, `ah-${name}`), tmp = join(work, `tmp-${name}`); mkdirSync(ah);
    const r = spawnSync(process.execPath, [join(REPO, 'scripts/rip-one.mjs'), '--song-id', 'sng_aaaaaaaaaaaa', '--artist', 'Fake Artist',
      '--title', 'Fake Song', '--library-xml', join(work, 'library.xml'), '--tmp', tmp, '--ah-recordings-dir', ah], {
      cwd: REPO, encoding: 'utf8', timeout: 90_000,
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, PDJ_FAKE_MODE: 'healthy', PDJ_FAKE_LOG: log, PDJ_FAKE_AH_DIR: ah,
        PDJ_FAKE_COUNTER: join(work, `c-${name}`), RIP_TEST_SETTLE_MS: '20', RIP_TEST_TAIL_MS: '20', RIP_TEST_PLAY_START_MS: '5000',
        RIP_TEST_QUIET_MS: '1500', ...env },
    });
    const line = (r.stdout || '').split('\n').find((l) => l.startsWith('RESULT '));
    return { result: line ? JSON.parse(line.slice(7)) : null, log: existsSync(log) ? readFileSync(log, 'utf8') : '', left: readdirSync(ah), stderr: r.stderr, ...extra };
  };

  it('does not start recording while Music is still playing something else', () => {
    const { result, log, left } = rip('busy', { PDJ_FAKE_PAUSE_IGNORED: '1' });
    expect(result).toMatchObject({ ok: false, reason: 'host-applescript-timeout' });
    expect(log).toContain('music-pause');
    expect(log).not.toContain('run Rip Start');
    expect(log).not.toContain('play-accepted');
    expect(left).toEqual([]);
  }, 100_000);
  it('pauses Music BEFORE the recording starts', () => {
    const { log } = rip('order', { PDJ_FAKE_STOP_AT: '4' });
    expect(log.indexOf('music-pause')).toBeGreaterThan(-1);
    expect(log.indexOf('music-pause')).toBeLessThan(log.indexOf('run Rip Start'));
  }, 100_000);
  it('a stop partway is a short capture, and the fragment is thrown away', () => {
    const { result, left } = rip('fragment', { PDJ_FAKE_STOP_AT: '4' });
    expect(result).toMatchObject({ ok: false, reason: 'short-capture' });
    expect(result.error).toMatch(/Music stopped at/);
    expect(left).toEqual([]);
  }, 100_000);
  it('keeps recording through checks that get no answer', () => {
    const { result, stderr } = rip('unanswered', { PDJ_FAKE_NO_ANSWER: '4-6', PDJ_FAKE_STOP_AT: '8' });
    expect(stderr).toMatch(/did not answer 3 state check/);
    expect(result.reason).toBe('short-capture');
  }, 100_000);
});
