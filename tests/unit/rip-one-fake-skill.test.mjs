// END-TO-END (no Music, no Audio Hijack): the REAL scripts/rip-one.mjs with a FAKE rip skill (RIP_ONE_SKILL).
// Covers the worker's own argument parsing, the --capture-job marker reaching the skill, the length guard, the
// upload path (fake aws), and the host-level reason for a dead AppleEvent layer.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { spawnSync, execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, chmodSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const SONG = 'sng_fakeskill0001';
const JOB = '3b929edc-0000-4000-8000-0000000000aa';
let work;

// A fake skill: writes what the real one writes (an audio file in <out-base>/<n>_ripped and a rip-manifest),
// or a play-failed manifest for the AppleEvent case. It records its argv so the test can see the marker.
const fakeSkill = (mode) => `#!/usr/bin/env node
import { mkdirSync, writeFileSync, copyFileSync } from 'node:fs';
import { join } from 'node:path';
const argv = process.argv.slice(2);
const i = argv.indexOf('--out-base');
const outBase = argv[i + 1];
writeFileSync(process.env.FAKE_SKILL_ARGV, JSON.stringify(argv));
const dir = join(outBase, '1700000000_setlist_ripped');
mkdirSync(dir, { recursive: true });
if (${JSON.stringify(mode)} === 'applescript') {
  writeFileSync(join(dir, 'rip-manifest.json'), JSON.stringify({ tracks: [{ status: 'play-failed', err: 'execution error: Music got an error: AppleEvent timed out. (-1712)' }] }));
  process.exit(1);
}
copyFileSync(process.env.FAKE_SOURCE_AUDIO, join(dir, '01 - x.wav'));
writeFileSync(join(dir, 'rip-manifest.json'), JSON.stringify({ tracks: [{ status: 'ok', durationSec: 3 }] }));
process.exit(0);
`;

beforeAll(() => {
  work = mkdtempSync(join(tmpdir(), 'pdj-rip-one-fake-'));
  for (const d of ['bin', 'tmp', 'ah', 'home']) mkdirSync(join(work, d), { recursive: true });
  // a real 3-second source so the real ffmpeg transcode and the length guard run for real
  execFileSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=3', join(work, 'src.wav')]);
  writeFileSync(join(work, 'bin', 'aws'), `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-aws.mjs'))} "$@"\n`);
  chmodSync(join(work, 'bin', 'aws'), 0o755);
  writeFileSync(join(work, 'skill-ok.mjs'), fakeSkill('ok'));
  writeFileSync(join(work, 'skill-applescript.mjs'), fakeSkill('applescript'));
});
afterAll(() => { try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ } });

function runRipOne(skill, extraEnv = {}) {
  const argvFile = join(work, `argv-${Math.random().toString(36).slice(2)}.json`);
  const r = spawnSync(process.execPath, [join(REPO, 'scripts/rip-one.mjs'),
    '--song-id', SONG, '--artist', 'Fake Artist', '--title', 'Fake Title', '--album', 'Fake Album',
    '--length-ms', '3000', '--length-source', 'catalog', '--source-type', 'digital',
    '--library-xml', join(work, 'none.xml'), '--bucket', 'pocketdj-test-bucket', '--region', 'us-west-2',
    '--profile', 'test-writer', '--tmp', join(work, 'tmp'), '--ah-recordings-dir', join(work, 'ah'),
    '--no-hls', '--cleanup', '--capture-job', JOB],
    { encoding: 'utf8', env: { ...process.env, HOME: join(work, 'home'), RIP_ONE_SKILL: join(work, skill), FAKE_SKILL_ARGV: argvFile,
      FAKE_SOURCE_AUDIO: join(work, 'src.wav'), PATH: `${join(work, 'bin')}:${process.env.PATH}`, ...extraEnv } });
  const resultLine = (r.stdout || '').split('\n').filter((l) => l.startsWith('RESULT ')).pop();
  return { status: r.status, result: resultLine ? JSON.parse(resultLine.slice(7)) : null, argv: existsSync(argvFile) ? JSON.parse(readFileSync(argvFile, 'utf8')) : null };
}

describe('rip-one with a fake rip skill', () => {
  it('passes the capture-job marker to the skill, and uploads a real capture with its key', () => {
    const r = runRipOne('skill-ok.mjs');
    expect(r.argv).toBeTruthy();
    const i = r.argv.indexOf('--capture-job');
    expect(i).toBeGreaterThan(-1);
    expect(r.argv[i + 1]).toBe(JOB);
    expect(r.result, r.status).toBeTruthy();
    expect(r.result.ok).toBe(true);
    expect(r.result.key).toBe(`rips/${SONG}.mp3`);
  }, 60_000);

  it('a dead AppleEvent layer is reported as host-applescript-timeout (a host failure), not a song failure', () => {
    const r = runRipOne('skill-applescript.mjs');
    expect(r.result.ok).toBe(false);
    expect(r.result.reason).toBe('host-applescript-timeout');
  }, 60_000);
});
