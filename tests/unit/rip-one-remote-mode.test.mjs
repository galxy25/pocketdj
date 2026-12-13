// UNIT-LEVEL (real process): scripts/rip-one.mjs in REMOTE mode (--capture-host). The ssh call goes to the
// fake-ssh stub, which runs the fake remote worker (scripts/test/fake-remote-rip-one.mjs) on this machine. No
// Music, no Audio Hijack, no real ssh. Asserts the status file the server reads: reason mapping (whitelist only
// for reasons the host reported), the trust boundary, cleanupScratch, and the job marker in the remote argv.
import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, chmodSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..');
const SONG = 'sng_remotemode01';
const JOB = '3b929edc-0000-4000-8000-0000000000bb';
let work, flags, fakeLog, sshLog, tmpDir, host;
let n = 0;

beforeAll(() => {
  work = mkdtempSync(join(tmpdir(), 'pdj-rip-one-remote-'));
  flags = join(work, 'flags'); mkdirSync(flags);
  fakeLog = join(work, 'fake.ndjson');
  sshLog = join(work, 'ssh.log');
  tmpDir = join(work, 'tmp'); mkdirSync(tmpDir);
  const repo = join(work, 'remote-repo'); mkdirSync(repo);
  mkdirSync(join(work, 'stub-shims'));
  chmodSync(join(REPO, 'scripts/test/fake-ssh.sh'), 0o755);
  host = { name: 'air', ssh: 'air.test', repo, awsProfile: 'test-writer', libraryXml: '~/.pocketdj/capture/apple-music-library.xml', enabled: true };
});
afterAll(() => { try { rmSync(work, { recursive: true, force: true }); } catch { /* ignore */ } });

// Runs the real worker once. Each run gets its own status file and the flags it names.
function runRemote({ flagsOn = [], scratch = false } = {}) {
  for (const f of ['ssh-down', 'remote-reason', 'remote-foreign-key']) { try { rmSync(join(flags, f)); } catch { /* absent */ } }
  for (const f of flagsOn) writeFileSync(join(flags, f.name), f.content ?? '1');
  const status = join(work, `status-${++n}.json`);
  if (scratch) writeFileSync(join(tmpDir, `${SONG}.mp3`), 'scratch');
  const r = spawnSync(process.execPath, [join(REPO, 'scripts/rip-one.mjs'),
    '--song-id', SONG, '--artist', 'Remote Mode', '--title', 'Remote Track', '--album', 'Remote Album',
    '--length-ms', '60000', '--length-source', 'catalog', '--source-type', 'digital',
    '--bucket', 'pocketdj-test-bucket', '--region', 'us-west-2', '--profile', 'test-writer',
    '--tmp', tmpDir, '--cleanup', '--status', status, '--capture-job', JOB,
    '--capture-host', JSON.stringify(host)],
    { encoding: 'utf8', env: { ...process.env, HOME: work, POCKETDJ_SSH_BIN: join(REPO, 'scripts/test/fake-ssh.sh'),
      FAKE_REMOTE_DIR: join(REPO, 'scripts/test'), FAKE_FLAGS: flags, FAKE_LOG: fakeLog, FAKE_SSH_LOG: sshLog,
      FAKE_SHIM_DIR: join(work, 'stub-shims'), FAKE_CAPTURE_MS: '50' } });
  const st = existsSync(status) ? JSON.parse(readFileSync(status, 'utf8')) : null;
  const resultLine = (r.stdout || '').split('\n').filter((l) => l.startsWith('RESULT ')).pop();
  return { code: r.status, st, result: resultLine ? JSON.parse(resultLine.slice(7)) : null, stderr: r.stderr };
}

describe('rip-one in remote mode (real worker, fake ssh)', () => {
  it('ssh down: the reason is host-unreachable (a HOST failure, not system)', () => {
    const r = runRemote({ flagsOn: [{ name: 'ssh-down' }] });
    expect(r.code).not.toBe(0);
    expect(r.st.reason).toBe('host-unreachable');
  }, 60_000);

  it('a reason the host reports (no-match) is kept by the whitelist', () => {
    const r = runRemote({ flagsOn: [{ name: 'remote-reason', content: 'no-match' }] });
    expect(r.st.reason).toBe('no-match');
  }, 60_000);

  it('a reason the host reports that is NOT whitelisted is replaced by system', () => {
    const r = runRemote({ flagsOn: [{ name: 'remote-reason', content: 'host-unreachable' }] });
    expect(r.st.reason).toBe('system');
  }, 60_000);

  it('a host-applescript-timeout the host reports is kept (it is a host-level reason)', () => {
    const r = runRemote({ flagsOn: [{ name: 'remote-reason', content: 'host-applescript-timeout' }] });
    expect(r.st.reason).toBe('host-applescript-timeout');
  }, 60_000);

  it('a RESULT naming another song is rejected as host-protocol-error (trust boundary)', () => {
    const r = runRemote({ flagsOn: [{ name: 'remote-foreign-key' }] });
    expect(r.st.reason).toBe('host-protocol-error');
    expect(r.st.phase).toBe('error');
  }, 60_000);

  it('a good RESULT is folded: status uploaded with the job’s own key, and the local scratch is cleaned', () => {
    const r = runRemote({ scratch: true });
    expect(r.code).toBe(0);
    expect(r.st.phase).toBe('uploaded');
    expect(r.result).toMatchObject({ ok: true, key: `rips/${SONG}.mp3` });
    expect(existsSync(join(tmpDir, `${SONG}.mp3`))).toBe(false);   // cleanupScratch ran
  }, 60_000);

  it('the remote argv carries the job marker, and never a manifest path', () => {
    runRemote();
    const remote = readFileSync(fakeLog, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e.who === 'remote-argv').pop();
    expect(remote.argv).toContain(`--capture-job ${JOB}`);
    expect(remote.argv).not.toMatch(/manifest/i);
    expect(remote.manifestEnv).toEqual([]);
  }, 60_000);
});
