// Wire-format pins for the remote-debug CLI (scripts/pdj-diag.mjs). The signature vector below is
// ALSO asserted by apple/Tests/Unit/DiagRemoteRequestsTests.swift — if either side changes the MAC
// derivation, both tests fail.
import { describe, it, expect } from 'vitest';
import {
  sign, parseKeyFile, buildRequest, mergeInbox, responseId, resolveDevice, sumDeadAir, pushPayload,
} from '../../scripts/lib/pdj-diag-core.mjs';

const VECTOR_PAYLOAD = '{"v":1,"id":"rvec-1","device":"ios-ABCD1234","type":"state","issuedAt":1765000000000,"expiresAt":1765086400000}';
const VECTOR_SIG = '9ba94aaebaa1925a4bf5da6d451229fc12380baa34c9effdc35eea1a8f64abb3';

describe('request signing', () => {
  it('matches the cross-language vector', () => {
    expect(sign(VECTOR_PAYLOAD, 'test-secret')).toBe(VECTOR_SIG);
  });
  it('builds a signed request whose payload is the exact signed string', () => {
    const b = buildRequest({ device: 'ios-ABCD1234', type: 'history', args: { n: 20 }, secret: 's', now: 1000, id: 'r1' });
    expect(JSON.parse(b.signed.payload)).toEqual({ v: 1, id: 'r1', device: 'ios-ABCD1234', type: 'history', issuedAt: 1000, expiresAt: 1000 + 86400000, args: { n: 20 } });
    expect(b.signed.sig).toBe(sign(b.signed.payload, 's'));
  });
  it('rejects unknown types, bad devices and over-long TTLs', () => {
    expect(() => buildRequest({ device: 'ios-A', type: 'nope', secret: 's' })).toThrow(/unknown type/);
    expect(() => buildRequest({ device: '../x', type: 'state', secret: 's' })).toThrow(/bad device/);
    expect(() => buildRequest({ device: 'ios-A', type: 'state', secret: 's', ttlMs: 8 * 86400000 })).toThrow(/7-day/);
  });
});

describe('key file', () => {
  it('parses the two-line form and the .pdjdiagkey JSON', () => {
    expect(parseKeyFile('Access key ID: AKIAXX\nSecret access key: abc/def+1\n')).toEqual({ accessKeyID: 'AKIAXX', secret: 'abc/def+1' });
    expect(parseKeyFile('{"type":"pocketdj-diag-key","accessKeyID":"AKIAYY","secret":"zz"}')).toEqual({ accessKeyID: 'AKIAYY', secret: 'zz' });
    expect(() => parseKeyFile('garbage')).toThrow();
  });
});

describe('inbox merge', () => {
  const mk = (id, expiresAt) => ({ payload: JSON.stringify({ v: 1, id, expiresAt }), sig: 'x' });
  it('drops expired, answered and malformed entries and appends the new one', () => {
    const inbox = { v: 1, requests: [mk('a', 500), mk('b', 5000), mk('c', 5000), { payload: '{', sig: '' }] };
    const out = mergeInbox(inbox, mk('d', 9000), { answeredIds: new Set(['c']), now: 1000 });
    expect(out.requests.map((s) => JSON.parse(s.payload).id)).toEqual(['b', 'd']);
  });
  it('extracts ids (which may contain dashes) from response keys', () => {
    expect(responseId('diag/ios-A/resp-rmj2k-0a1b2c-2026-12-15T07-12-03Z.json')).toBe('rmj2k-0a1b2c');
    expect(responseId('diag/ios-A/2026-12-15T07-12-03Z-b1.log')).toBeNull();
  });
});

describe('device resolution', () => {
  const f = ['ios-3712BFDE', 'tvos-AC11FAD6'];
  it('accepts full, suffix and prefix forms', () => {
    expect(resolveDevice('3712bfde', f)).toBe('ios-3712BFDE');
    expect(resolveDevice('tvos', f)).toBe('tvos-AC11FAD6');
    expect(() => resolveDevice('zzz', f)).toThrow(/no device/);
  });
});

describe('dead-air sums', () => {
  it('sums [deadair] gaps and abandons per day and takes the per-log supervisor max', () => {
    const log = [
      '2026-12-15T01:00:00Z [deadair] gap=0.50s from=burned to=burned cause=advance',
      '2026-12-15T01:05:00Z [deadair] gap=12.25s from=appleMusic to=burned cause=advance',
      '2026-12-15T01:06:00Z [deadair] abandoned cause=skip from=burned reason=paused',
      '2026-12-15T01:07:00Z [supervisor] dead-air total=9s last60=3s',
      '2026-12-15T01:09:00Z [supervisor] dead-air total=14s last60=5s',
      '2026-12-15T01:10:00Z [deadair] day=2026-12-15 active=600s dead=14s ratio=2.33% transitionDead=12s',
      '2026-12-16T01:00:00Z [deadair] gap=3.00s from=burned to=burned cause=skip',
      '2026-12-16T01:00:00Z [np] gap=99s not a deadair line',
    ].join('\n');
    const rows = sumDeadAir([log, '2026-12-15T09:00:00Z [supervisor] dead-air total=2s last60=2s']);
    expect(rows[0]).toMatchObject({ day: '2026-12-16', transitions: 1, gapsOver3s: 1, longestGapS: 3 });
    expect(rows[1]).toMatchObject({
      day: '2026-12-15', transitions: 2, gapSeconds: 12.75, longestGapS: 12.25, gapsOver3s: 1, gapsOver10s: 1,
      abandoned: 1, supervisorDeadS: 16, meter: { activeS: 600, deadS: 14, ratioPct: 2.33 },
    });
  });
});

describe('push payload', () => {
  it('is content-available with the signed request embedded', () => {
    const p = pushPayload('state', { payload: 'p', sig: 's' });
    expect(p).toEqual({ aps: { 'content-available': 1 }, pdjDiag: 'state', pdjReq: { payload: 'p', sig: 's' } });
    expect(p.aps.alert).toBeUndefined();
  });
});
