'use strict';

const assert = require('node:assert/strict');
const { execFileSync, spawn } = require('node:child_process');
const { randomBytes } = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const http = require('node:http');
const https = require('node:https');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

async function reservePort() {
  const socket = net.createServer().listen(0, '127.0.0.1');
  await once(socket, 'listening');
  return socket;
}

test('HTTPS redirects only use a configured or certified host', { timeout: 15000 }, async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'phonecast-redirect-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const cert = path.join(dir, 'cert.pem');
  const key = path.join(dir, 'key.pem');
  execFileSync('openssl', [
    'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-subj', '/CN=cast.example.com', '-addext', 'subjectAltName=DNS:cast.example.com',
    '-keyout', key, '-out', cert,
  ], { stdio: 'ignore' });
  const challenge = '.well-known/acme-challenge';
  fs.mkdirSync(path.join(dir, challenge), { recursive: true });
  fs.writeFileSync(path.join(dir, challenge, 'token'), 'challenge-response');

  for (const domain of ['cast.example.com', '']) {
    const [httpListener, tlsListener] = await Promise.all([reservePort(), reservePort()]);
    const port = httpListener.address().port;
    const tlsPort = tlsListener.address().port;
    httpListener.close();
    tlsListener.close();
    const child = spawn(process.execPath, [require.resolve('./server')], {
      env: {
        PHONECAST_BIND: '127.0.0.1', PHONECAST_HOST_KEY: randomBytes(24).toString('hex'),
        TLS_CERT: cert, TLS_KEY: key, ACME_WEBROOT: dir, PUBLIC_DOMAIN: domain,
        PORT: String(tlsPort), HTTP_REDIRECT_PORT: String(port),
      },
      stdio: ['ignore', 'pipe', 'inherit'],
    });
    t.after(() => child.kill());
    await once(child.stdout, 'data');

    async function get(host, requestPath = '/share?room=one') {
      const req = http.get({
        hostname: '127.0.0.1', port, path: requestPath, headers: { Host: host }, agent: false,
      });
      const [response] = await once(req, 'response');
      response.resume();
      return response;
    }

    const expected = 'https://cast.example.com:' + tlsPort + '/share?room=one';
    const valid = await get('cast.example.com:80');
    assert.equal(valid.statusCode, 301);
    assert.equal(valid.headers.location, expected);
    const other = await get('unrelated.example.com');
    assert.equal(other.statusCode, domain ? 301 : 400);
    assert.equal(other.headers.location, domain ? expected : undefined);
    assert.equal((await get('cast.example.com', '//unrelated.example.com')).statusCode, 400);
    assert.equal((await get('cast.example.com', '/' + challenge + '/token')).statusCode, 200);
    if (!domain) assert.equal((await get('cast.example.com:bad')).statusCode, 400);
    if (domain) {
      async function getHttps(requestPath) {
        const req = https.get({
          hostname: '127.0.0.1', port: tlsPort, path: requestPath,
          headers: { Host: 'cast.example.com' }, rejectUnauthorized: false, agent: false,
        });
        const [response] = await once(req, 'response');
        response.resume();
        return response;
      }
      const rootRes = await getHttps('/');
      assert.equal(rootRes.statusCode, 200);
      assert.equal(rootRes.headers['strict-transport-security'], 'max-age=31536000');
      assert.equal(rootRes.headers['x-content-type-options'], 'nosniff');
      assert.equal(rootRes.headers['referrer-policy'], 'no-referrer');
      assert.equal(rootRes.headers['x-frame-options'], 'DENY');
      assert.match(rootRes.headers['content-security-policy'], /frame-ancestors 'none'/);

      const healthRes = await getHttps('/healthz');
      assert.equal(healthRes.statusCode, 200);
      assert.equal(healthRes.headers['strict-transport-security'], 'max-age=31536000');
      assert.equal(healthRes.headers['x-content-type-options'], 'nosniff');
      assert.equal(healthRes.headers['referrer-policy'], 'no-referrer');
      assert.equal(healthRes.headers['x-frame-options'], 'DENY');
    }
    child.kill();
    await once(child, 'exit');
  }
});
