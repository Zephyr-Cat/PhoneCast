'use strict';

const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { randomBytes } = require('node:crypto');
const { once } = require('node:events');
const net = require('node:net');
const test = require('node:test');
const WebSocket = require('ws');

test('only the host can resume or revoke viewing access', { timeout: 15000 }, async (t) => {
  const key = randomBytes(32).toString('hex');
  const listener = net.createServer().listen(0, '127.0.0.1');
  await once(listener, 'listening');
  const { port } = listener.address();
  listener.close();
  await once(listener, 'close');
  const server = spawn(process.execPath, [require.resolve('./server')], {
    env: {
      PHONECAST_BIND: '127.0.0.1',
      PHONECAST_HOST_KEY: key,
      TURN_SECRET: randomBytes(32).toString('hex'),
      PORT: String(port),
    },
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  const sockets = new Set();
  t.after(() => {
    for (const ws of sockets) ws.terminate();
    server.kill();
  });
  await once(server.stdout, 'data');
  server.stdout.resume();

  async function connect(role, auth, room = 'test') {
    const ws = new WebSocket('ws://127.0.0.1:' + port + '/ws?room=' + room + '&role=' + role);
    sockets.add(ws);
    await once(ws, 'open');
    const result = new Promise(resolve => {
      ws.once('message', data => resolve(JSON.parse(data)));
      ws.once('close', code => resolve({ code }));
    });
    ws.send(JSON.stringify({ type: 'auth', ...auth }));
    return { ws, first: await result };
  }

  assert.equal((await connect('sender', { key: 'wrong' })).first.code, 4003);
  const host = await connect('sender', { key });
  const { invite, resume } = host.first;
  assert.equal(host.first.type, 'host_ready');
  assert.ok(invite && resume && invite !== resume);
  assert.equal((await connect('sender', { key })).first.code, 4001);
  assert.equal((await connect('sender', { resume: invite })).first.code, 4004);
  assert.equal((await connect('viewer', { type: 'hello' })).first.code, 4003);
  assert.equal((await connect('viewer', { invite: resume })).first.code, 4003);
  assert.equal((await connect('viewer', { invite }, 'other')).first.code, 4003);

  const viewer = await connect('viewer', { invite });
  assert.equal(viewer.first.type, 'welcome');
  const disconnected = once(host.ws, 'close');
  host.ws.terminate();
  await disconnected;
  const resumed = await connect('sender', { resume });
  assert.equal(resumed.first.invite, invite);

  const rotated = new Promise(resolve => {
    resumed.ws.on('message', data => {
      const msg = JSON.parse(data);
      if (msg.type === 'host_ready') resolve(msg);
    });
  });
  const revoked = once(viewer.ws, 'close');
  resumed.ws.send(JSON.stringify({ type: 'rotate_invite' }));
  const next = await rotated;
  assert.notEqual(next.invite, invite);
  assert.equal((await revoked)[0], 4004);
  assert.equal((await connect('viewer', { invite })).first.code, 4003);
  const replacement = await connect('viewer', { invite: next.invite });
  assert.equal(replacement.first.type, 'welcome');
  const ended = once(replacement.ws, 'close');
  resumed.ws.close(1000);
  assert.equal((await ended)[0], 4004);
  assert.equal((await connect('sender', { resume })).first.code, 4004);
  assert.equal((await connect('viewer', { invite: next.invite })).first.code, 4003);
  assert.equal((await connect('sender', { key })).first.type, 'host_ready');
});
