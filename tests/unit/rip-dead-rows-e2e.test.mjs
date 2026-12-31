// A library row whose downloaded file is gone (2026-12-30): Rihanna's explicit rip was swapped onto the
// clean twin, whose missing file raised Music's "Locate" alert, and six attempts were reported as
// "required explicit edition not in the library". Drives the REAL rip-one.mjs and rip skill against
// the fake rig; no real Music.app is touched, except that osacompile checks the scripts' syntax.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { playByIdScript, searchPlayScript, DISMISS_LOCATE_SCRIPT, COUNT_DIALOGS_SCRIPT } from '../../scripts/lib/music-play-scripts.mjs';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const SONG = 'sng_deadrow';
let work, binDir;

beforeAll(() => {
  work = mkdtempSync(join(tmpdir(), 'pdj-dead-rows-'));
  binDir = join(work, 'bin'); mkdirSync(binDir);
  for (const name of ['osascript', 'shortcuts']) {
    const p = join(binDir, name);
    writeFileSync(p, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(join(REPO, 'scripts/test/fake-music-rig.mjs'))} "$@"\n`);
    chmodSync(p, 0o755);
  }
  const lib = (explicit) => `<plist><dict><dict>
<key>Persistent ID</key><string>AAAABBBBCCCC1111</string>
<key>Name</key><string>Fake Song</string>
<key>Artist</key><string>Fake Artist</string>
${explicit ? '<key>Explicit</key><true/>\n' : ''}</dict></dict></plist>`;
  writeFileSync(join(work, 'explicit.xml'), lib(true));
  writeFileSync(join(work, 'clean.xml'), lib(false));
});
afterAll(() => { try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ } });

function rip(name, { edition = 'explicit', library = 'explicit.xml', env = {} } = {}) {
  const ahDir = join(work, `ah-${name}`); mkdirSync(ahDir);
  const log = join(work, `${name}.log`); writeFileSync(log, '');
  const r = spawnSync(process.execPath, [join(REPO, 'scripts/rip-one.mjs'),
    '--song-id', SONG, '--artist', 'Fake Artist', '--title', 'Fake Song', '--no-hls',
    ...(edition ? ['--explicitness', edition] : []),
    '--library-xml', join(work, library), '--tmp', join(work, `tmp-${name}`), '--ah-recordings-dir', ahDir,
  ], { cwd: REPO, encoding: 'utf8', timeout: 60_000, env: { ...process.env,
    PATH: `${binDir}:${dirname(process.execPath)}:/usr/bin:/bin`,
    PDJ_FAKE_MODE: 'wedged', PDJ_FAKE_LOG: log, PDJ_FAKE_AH_DIR: ahDir, PDJ_FAKE_COUNTER: join(work, `c-${name}`),
    RIP_TEST_SETTLE_MS: '20', RIP_TEST_TAIL_MS: '20', RIP_TEST_PLAY_START_MS: '600', RIP_TEST_PLAY_MS: '1500', ...env } });
  return { result: JSON.parse((r.stdout.match(/^RESULT (.*)$/m) || [])[1] || '{}'), log: readFileSync(log, 'utf8') };
}

describe('edition-required rips report what really happened', () => {
  it('an unplayable row is terminal, and search never supplies another edition', () => {
    const { result, log } = rip('unplayable', { env: { PDJ_FAKE_PLAY_OUT: 'UNPLAYABLE' } });
    expect(result).toMatchObject({ ok: false, reason: 'unplayable-row' });
    expect(log).toContain('play-by-id');
    expect(log).not.toContain('play-accepted'); // what the fake logs when a search play goes through
  }, 60_000);

  it('a play blocked by the Locate alert cancels it and blames the row', () => {
    const { result, log } = rip('locate', { env: { PDJ_FAKE_PLAY_HANG: '1', PDJ_FAKE_DIALOG: 'DISMISSED' } });
    expect(result.reason).toBe('unplayable-row');
    expect(result.error).toMatch(/pop-up was cancelled/);
    expect(log).toContain('dismiss');
  }, 60_000);

  it('a play blocked by anything else is a host failure, not "edition not in the library"', () => {
    for (const d of ['NONE', 'OTHER']) {
      const { result } = rip(`blocked-${d}`, { env: { PDJ_FAKE_PLAY_HANG: '1', PDJ_FAKE_DIALOG: d } });
      expect(result.reason).toBe('host-applescript-timeout');
      expect(/needs a person/.test(result.error)).toBe(d === 'OTHER');
    }
  }, 60_000);

  it('a wedged player still says play-not-started, so the server can heal it', () => {
    expect(rip('wedge', { env: { PDJ_FAKE_PLAY_OUT: '180|AAAABBBBCCCC1111|ok' } }).result.reason).toBe('play-not-started');
  }, 60_000);

  it('a retired row that never starts is the row, not a wedge', () => {
    const { result } = rip('retired', { env: { PDJ_FAKE_PLAY_OUT: '180|AAAABBBBCCCC1111|retired' } });
    expect(result.reason).toBe('unplayable-row');
    expect(result.error).toMatch(/no longer available/);
  }, 60_000);

  it('an edition that really is absent keeps no-matching-edition', () => {
    expect(rip('absent', { library: 'clean.xml' }).result.reason).toBe('no-matching-edition');
  }, 60_000);
});

describe('ordinary rips', () => {
  it('still fall back to the search when the named row is unplayable', () => {
    const { log } = rip('ordinary', { edition: null, env: { PDJ_FAKE_PLAY_OUT: 'UNPLAYABLE' } });
    expect(log).toContain('play-accepted');
  }, 60_000);

  it('do not search after a blocked play', () => {
    const { result, log } = rip('ordinary-blocked', { edition: null, env: { PDJ_FAKE_PLAY_HANG: '1', PDJ_FAKE_DIALOG: 'DISMISSED' } });
    expect(result.reason).toBe('unplayable-row');
    expect(log).not.toContain('play-accepted');
  }, 60_000);
});

describe('a Mac that refuses fileless rows', () => {
  it('reports the row without playing, searching or needing an alert cancelled', () => {
    for (const edition of ['explicit', null]) {
      const { result, log } = rip(`refuse-${edition}`, { edition, env: { RIP_REFUSE_FILELESS: '1', PDJ_FAKE_PLAY_OUT: 'MISSINGFILE' } });
      expect(result.reason).toBe('unplayable-row');
      expect(log).toContain('refuses-fileless');
      expect(log).not.toContain('play-accepted');
      expect(log).not.toMatch(/^dismiss/m);
    }
  }, 60_000);

  it('checks the row it is about to play, after any swap and before the play', () => {
    for (const s of [playByIdScript('A', { expectedSec: 219, refuseFileless: true }), playByIdScript('A', { strictEdition: true, refuseFileless: true }), searchPlayScript('A', 'B', { refuseFileless: true })]) {
      const at = s.indexOf('return "MISSINGFILE"');
      expect(at).toBeGreaterThan(s.lastIndexOf('set t to '));
      expect(at).toBeLessThan(s.lastIndexOf('play t'));
    }
  });
});

describe('the AppleScript itself', () => {
  it('never refuses a row just because its file is missing: many of those still stream', () => {
    for (const s of [playByIdScript('A', { expectedSec: 219 }), playByIdScript('A', { strictEdition: true }), searchPlayScript('A', 'B')]) {
      expect(s).not.toMatch(/return "(?!UNPLAYABLE|NONE)[A-Z]+"/);
    }
  });

  it('a strict-edition script never looks at other rows', () => {
    const s = playByIdScript('AAAABBBBCCCC1111', { expectedSec: 219, baseTitle: 'X', strictEdition: true });
    expect(s).not.toMatch(/every track of library playlist 1 whose name is nm/);
    expect(s).toContain('set want to 0.0');
  });

  it.runIf(process.platform === 'darwin')('compiles', () => {
    const q = 'He said "hi" \\ there';
    const all = { strict: playByIdScript('AAAABBBBCCCC1111', { strictEdition: true }),
      swap: playByIdScript('AAAABBBBCCCC1111', { expectedSec: 219.3, baseTitle: q }),
      refuse: playByIdScript('AAAABBBBCCCC1111', { expectedSec: 219.3, baseTitle: q, refuseFileless: true }),
      refuseSearch: searchPlayScript(q, q, { expectedSec: 219, refuseFileless: true }),
      search: searchPlayScript(q, q, { expectedSec: 219 }), dismiss: DISMISS_LOCATE_SCRIPT, count: COUNT_DIALOGS_SCRIPT };
    for (const [n, src] of Object.entries(all)) {
      const r = spawnSync('/usr/bin/osacompile', ['-o', join(work, `${n}.scpt`), '-e', src], { encoding: 'utf8' });
      expect(r.stderr, n).toBe('');
      expect(r.status, n).toBe(0);
    }
  }, 60_000);
});
