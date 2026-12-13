'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const { chooseTransit } = require('../app/upstream-network');
const { probeUpstream } = require('../app/failover');
const { RoutingManager } = require('../app/routing');

test('upstream protocol detection rejects incomplete and mixed profiles', () => {
  const manager = new RoutingManager({ mtu: 1280 });
  const base = '[Interface]\nPrivateKey = placeholder\nAddress = 10.1.0.2/32\n';
  const peer = '\n[Peer]\nPublicKey = placeholder\nEndpoint = 192.0.2.1:51820\nAllowedIPs = 0.0.0.0/0\n';
  const awg = 'Jc = 4\nJmin = 15\nJmax = 55\nS1 = 16\nS2 = 17\nH1 = 11\nH2 = 12\nH3 = 13\nH4 = 14\n';
  const padding = 'S3 = 20\nS4 = 4\n';
  const detect = (extra) => manager.validateUpstreamConfig(base + extra + peer).protocol;
  assert.equal(detect(''), 'WG');
  assert.equal(detect(awg), 'AWG');
  assert.equal(detect(awg + padding), 'AWG2');
  assert.equal(detect(awg + 'S3 = 20\nS4 = 22\nHeaderProtectionKey = placeholder'), 'AWG3');
  assert.throws(() => detect('Jc = 4'), /Jmin/);
  assert.throws(() => detect(awg + 'S3 = 20'), /S4/);
  assert.throws(() => detect(awg + padding + 'RandomTrailers = 1'), /HeaderProtectionKey/);
  assert.throws(() => detect(awg + padding + 'HeaderProtectionKey = placeholder'), /S4/);
  assert.throws(() => detect('PostUp = forbidden'), /forbidden/);
});

test('fallback DNS is optional, distinct from the primary and restricted to IPv4 addresses', () => {
  const configure = (dnsFallback) => new RoutingManager({ dnsUpstream: '192.0.2.53', dnsFallback });
  assert.equal(configure().dnsFallback, null);
  assert.equal(configure('192.0.2.53').dnsFallback, null);
  assert.equal(configure('198.51.100.53').dnsFallback, '198.51.100.53');
  for (const invalid of ['resolver.test', '127.0.0.1:53', '::1', '999.11.22.33']) {
    assert.throws(() => configure(invalid), /DNS_FALLBACK/);
  }
});

test('transit allocation avoids imported prefixes, downstream pools, and already allocated links', () => {
  assert.deepEqual(chooseTransit(['10.8.3.0/24']), { network: '169.254.0.0/30', router: '169.254.0.1', tunnel: '169.254.0.2' });
  assert.equal(chooseTransit(['169.254.0.2/24']).network, '169.254.1.0/30');
  assert.equal(chooseTransit(['169.254.0.0/30', '169.254.0.4/30']).network, '169.254.0.8/30');
  assert.equal(chooseTransit(['169.254.0.0/16', '100.64.0.0/10']).network, '172.16.0.0/30');
  assert.equal(chooseTransit(['0.0.0.0/1']).network, '169.254.0.0/30');
  assert.throws(() => chooseTransit(['0.0.0.0/0']), /No non-overlapping/);
});

test('health checks never fall back to the router namespace when isolation is missing', async () => {
  assert.deepEqual(await probeUpstream({ interface: 'au0', mark: '0x201' }, { timeoutSeconds: 1, targets: ['https://example.com/'] }, '1.1.1.1'),
    { success: false, available: false });
});
