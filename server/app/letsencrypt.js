'use strict';

const { X509Certificate } = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const https = require('node:https');
const net = require('node:net');
const path = require('node:path');
const tls = require('node:tls');

const ROOT = '/run/panel-tls';

function validateHost(host, port) {
  const validDomain = host.length <= 253 && host.includes('.') && /[a-z]/.test(host.split('.').at(-1))
    && host.split('.').every((part) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part));
  if (!net.isIPv4(host) && !validDomain) {
    throw new Error('LETSENCRYPT_HOST must be an IPv4 address or lowercase DNS name without a port');
  }
  if (!Number.isInteger(port) || port < 1 || port > 65535 || port === 80) {
    throw new Error('Use a valid HTTPS port other than TCP 80, which is reserved for HTTP-01');
  }
}

function challengeHandler(root, host, port, handle) {
  const origin = 'https://' + host + (port === 443 ? '' : ':' + port);
  return (req, res) => {
    if (req.method !== 'GET' && req.method !== 'HEAD') return res.writeHead(405).end();
    if (req.url === '/api/health' && req.socket.remoteAddress === '127.0.0.1') return handle(req, res);
    if (!req.url.startsWith('/.well-known/acme-challenge/')) {
      return res.writeHead(308, { Location: origin + '/' }).end();
    }
    const token = req.url.match(/^\/\.well-known\/acme-challenge\/([A-Za-z0-9_-]{1,255})$/);
    if (!token || req.headers.host?.split(':')[0].toLowerCase() !== host) return res.writeHead(404).end();
    fs.readFile(path.join(root, '.well-known/acme-challenge', token[1]), (error, data) => {
      if (error) return res.writeHead(404).end();
      res.writeHead(200, { 'Content-Type': 'text/plain', 'Cache-Control': 'no-store' }).end(data);
    });
  };
}

function readCertificate(file, host) {
  const pem = fs.readFileSync(file);
  const cert = new X509Certificate(pem);
  const matches = net.isIPv4(host) ? cert.checkIP(host) : cert.checkHost(host, { wildcards: false });
  if (!matches || Date.parse(cert.validFrom) > Date.now() || Date.parse(cert.validTo) <= Date.now()) {
    throw new Error('Invalid certificate identity or validity period');
  }
  const options = { cert: pem, key: pem, minVersion: 'TLSv1.2' };
  tls.createSecureContext(options); // Validate the chain/key pair before replacing a live context.
  return options;
}

// Keep VPN and HTTP-01 available during first issuance and CA outages.
function startManagedUI({ host, port, handle, options, root = ROOT, interval = 30000 }) {
  validateHost(host, port);
  const file = path.join(root, host + '.pem');
  const challenge = http.createServer(options, challengeHandler(root, host, port, handle));
  challenge.maxConnections = 128;
  challenge.listen(80, '0.0.0.0');
  let server;
  let previous;
  let problem;
  function refresh() {
    try {
      const stat = fs.statSync(file);
      if (stat.ino === previous?.ino && stat.mtimeMs === previous.mtimeMs) return;
      const certificate = readCertificate(file, host);
      if (server) {
        server.setSecureContext(certificate);
        console.log('[awg-chain-easy] Reloaded Web UI certificate');
      } else {
        server = https.createServer({ ...options, ...certificate }, handle);
        server.maxConnections = 128;
        server.listen(port, '0.0.0.0', () => console.log('[awg-chain-easy] HTTPS Web UI listening on port ' + port));
      }
      previous = stat;
      problem = null;
    } catch (error) {
      const message = error.code === 'ENOENT' ? 'Waiting for the Web UI certificate' : 'Cannot load Web UI certificate';
      if (message !== problem) console.error('[awg-chain-easy] ' + message);
      problem = message;
    }
  }
  refresh();
  const timer = setInterval(refresh, interval);
  return {
    close() {
      clearInterval(timer);
      server?.close();
      challenge.close();
    },
  };
}

if (require.main === module) {
  const { LETSENCRYPT_HOST: host, PORT: port } = process.env;
  if (!host) throw new Error('Managed HTTPS is not active in this container');
  const socket = tls.connect({
    host: '127.0.0.1', port: Number(port), servername: net.isIPv4(host) ? undefined : host,
    checkServerIdentity: (_, cert) => tls.checkServerIdentity(host, cert),
  }, () => {
    const cert = socket.getPeerCertificate();
    console.log(`https://${host}:${port}/ is serving a trusted certificate from ${cert.issuer.CN} until ${cert.valid_to}`);
    socket.end();
  });
  socket.setTimeout(5000, () => socket.destroy(new Error('TLS timeout')));
  socket.on('error', (error) => {
    console.error(`HTTPS is not ready (${error.code || 'TLS error'}). Check ./manage.sh letsencrypt logs`);
    process.exitCode = 1;
  });
}

module.exports = { validateHost, challengeHandler, readCertificate, startManagedUI };
