'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { validateHost, challengeHandler } = require('../app/letsencrypt');

test('managed certificate identity is one IPv4 address or lowercase DNS name', () => {
  for (const host of ['192.0.2.10', 'panel.example.org', 'us-1.company.test']) {
    assert.doesNotThrow(() => validateHost(host, 443));
  }
  for (const host of ['', 'localhost', '1.2.3', '192.0.2.300', '01.2.3.4', '::1',
    'https://vpn.test', 'vpn.test/xyz', 'vpn.test:51821', 'VPN.test', 'vpn.test\n',
    'two..labels', '-flag.test', '*.test', 'foo-.test', '../secrets', 'a'.repeat(64) + '.test']) {
    assert.throws(() => validateHost(host, 51821), /LETSENCRYPT_HOST/);
  }
  for (const port of [0, 80, 443.5, 65536, NaN]) assert.throws(() => validateHost('panel.test', port), /PORT|port/);
});

test('HTTP-01 returns only exact tokens for the configured host and redirects to a fixed HTTPS origin', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'awg-acme-'));
  t.after(() => fs.rmSync(root, { force: true, recursive: true }));
  const dir = path.join(root, '.well-known', 'acme-challenge');
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'ab-c_D'), 'challenge');
  fs.writeFileSync(path.join(root, 'panel.test.pem'), 'restricted');
  const server = http.createServer(challengeHandler(root, 'panel.test', 51821, (req, res) => res.end('local')));
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => server.close());
  function request(url, host = 'panel.test', method = 'GET') {
    return new Promise((resolve, reject) => {
      const req = http.request({ host: '127.0.0.1', port: server.address().port, path: url, method, headers: { Host: host } }, (res) => {
        let body = '';
        res.on('data', (data) => { body += data; });
        res.on('end', () => resolve({ status: res.statusCode, body, location: res.headers.location }));
      });
      req.on('error', reject);
      req.end();
    });
  }
  const prefix = '/.well-known/acme-challenge/';
  assert.equal((await request(prefix + 'ab-c_D', 'PANEL.test:80')).body, 'challenge');
  assert.equal((await request(prefix + 'ab-c_D', 'other.test')).status, 404);
  for (const suffix of ['', 'missing', '../x', '../../panel.test.pem', '%2e%2e%2fpanel.test.pem', 'ab-c_D?x', 'ab-c_D/']) {
    assert.equal((await request(prefix + suffix)).status, 404);
  }
  assert.equal((await request('/api/session', 'panel.test', 'POST')).status, 405);
  assert.equal((await request('/api/health')).body, 'local');
  for (const url of ['/api/session', '/panel.test.pem', '//other.test/']) {
    assert.deepEqual(await request(url, 'other.test'), { status: 308, body: '', location: 'https://panel.test:51821/' });
  }
});

test('the public HTTP listener never forwards health or login to the management API', () => {
  const handler = challengeHandler('/unused', '192.0.2.10', 443, () => assert.fail('Unexpected API request'));
  for (const url of ['/api/session', '/api/health']) {
    const req = { method: 'GET', url, socket: { remoteAddress: '192.0.2.1' } };
    const res = { writeHead(code, headers) { assert.equal(code, 308); assert.equal(headers.Location, 'https://192.0.2.10/'); return this; }, end() {} };
    handler(req, res);
  }
});
