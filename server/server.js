'use strict';

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const net = require('net');
const path = require('path');
const tls = require('tls');
const { WebSocketServer, WebSocket } = require('ws');

const TLS_CERT_PATH = (process.env.TLS_CERT || '').trim();
const TLS_KEY_PATH = (process.env.TLS_KEY || '').trim();
const IS_HTTPS = Boolean(TLS_CERT_PATH && TLS_KEY_PATH);

const DEFAULT_PORT = IS_HTTPS ? 443 : 8080;
const PORT = parsePort(process.env.PORT, DEFAULT_PORT);
const HTTP_REDIRECT_PORT = parsePort(process.env.HTTP_REDIRECT_PORT, 0);

const ACME_WEBROOT = (process.env.ACME_WEBROOT || '').trim();
const PUBLIC_DOMAIN = (process.env.PUBLIC_DOMAIN || '').trim();
if (PUBLIC_DOMAIN && !validHostname(PUBLIC_DOMAIN)) {
  throw new Error('PUBLIC_DOMAIN must contain only a hostname, without a port or path');
}

const TURN_SECRET_FILE = (process.env.TURN_SECRET_FILE || '').trim();
const TURN_HOST_OVERRIDE = (process.env.TURN_HOST || '').trim();
const TURN_UDP_PORT = parsePort(process.env.TURN_UDP_PORT, 3478);
const TURN_TLS_PORT = parsePort(process.env.TURN_TLS_PORT, IS_HTTPS ? 443 : 5349);
const TURN_TLS_BACKUP_PORT = parsePort(process.env.TURN_TLS_BACKUP_PORT, 5349);
const TURN_INTERNAL_HOST = (process.env.TURN_INTERNAL_HOST || '127.0.0.1').trim();
const TURN_INTERNAL_TCP_PORT = parsePort(process.env.TURN_INTERNAL_TCP_PORT, 3478);
const TURN_CREDENTIAL_TTL_SEC = 12 * 3600;

const HOST = process.env.PHONECAST_BIND || '0.0.0.0';
const PUBLIC_INDEX_PATH = path.join(__dirname, 'public', 'index.html');
const HEARTBEAT_INTERVAL_MS = 25000;
const MAX_VIEWERS_PER_ROOM = 10;
const ALLOWED_CODECS = new Set(['h264', 'h265', 'vp9', 'vp8', 'av1']);

let turnSecret = loadTurnSecret();
let nextViewerSeq = 0;
let nextSessionSeq = 0;

const INVITE_LIFETIME_MS = 3_600_000;
const RECONNECT_GRACE_MS = 60_000;
const hostKey = (process.env.PHONECAST_HOST_KEY_FILE
  ? fs.readFileSync(process.env.PHONECAST_HOST_KEY_FILE, 'utf8')
  : process.env.PHONECAST_HOST_KEY || '').trim();
if (hostKey.length < 24 || hostKey.length > 128) {
  throw new Error('Configure a 24–128 character PHONECAST_HOST_KEY or PHONECAST_HOST_KEY_FILE');
}
const attempts = new Map();
const rooms = new Map();

function validHostname(name) {
  return name.length <= 253 && name.split('.').every(label =>
    /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label)
  );
}

function parsePort(raw, fallback) {
  const trimmed = (raw || '').trim();
  if (!trimmed) return fallback;
  const parsed = Number.parseInt(trimmed, 10);
  return Number.isInteger(parsed) && parsed >= 1 && parsed <= 65535 ? parsed : fallback;
}

function log(level, message) {
  const ts = new Date().toISOString();
  console.log(`[${ts}] [${level}] ${message}`);
}

function loadTlsCredentials() {
  return {
    cert: fs.readFileSync(TLS_CERT_PATH),
    key: fs.readFileSync(TLS_KEY_PATH),
  };
}

function loadTurnSecret() {
  const inline = (process.env.TURN_SECRET || '').trim();
  if (inline) return inline;
  if (TURN_SECRET_FILE) {
    try {
      const fromFile = fs.readFileSync(TURN_SECRET_FILE, 'utf8').trim();
      if (fromFile) return fromFile;
    } catch (err) {
      log('WARN', `Unable to read TURN_SECRET_FILE (${TURN_SECRET_FILE}): ${err.message}`);
    }
  }
  return '';
}

function normalizePolicy(raw, fallback = { p2p: true, udp: true, tcp: true }) {
  if (!raw || typeof raw !== 'object') {
    return { ...fallback };
  }
  return {
    p2p: typeof raw.p2p === 'boolean' ? raw.p2p : fallback.p2p,
    udp: typeof raw.udp === 'boolean' ? raw.udp : fallback.udp,
    tcp: typeof raw.tcp === 'boolean' ? raw.tcp : fallback.tcp,
  };
}

function normalizeMeta(raw, prev = { source: 'android', codec: 'h264', fps: 30, audio: true, width: 0, height: 0 }) {
  if (!raw || typeof raw !== 'object') {
    return { ...prev };
  }
  const source = raw.source === 'web'
    ? 'web'
    : raw.source === 'android'
      ? 'android'
      : (prev.source === 'web' ? 'web' : 'android');
  const rawCodec = typeof raw.codec === 'string' ? raw.codec.trim().toLowerCase() : '';
  const codec = ALLOWED_CODECS.has(rawCodec) ? rawCodec : (prev.codec || 'h264');
  const parsedFps = Number(raw.fps);
  const fps = Number.isFinite(parsedFps) && parsedFps >= 1
    ? Math.min(120, Math.max(1, Math.round(parsedFps)))
    : (prev.fps || 30);
  const audio = typeof raw.audio === 'boolean'
    ? raw.audio
    : typeof raw.hasAudio === 'boolean'
      ? raw.hasAudio
      : Boolean(prev.audio);
  const parsedW = Number(raw.width);
  const parsedH = Number(raw.height);
  const width = Number.isFinite(parsedW) && parsedW >= 0 ? Math.round(parsedW) : (prev.width || 0);
  const height = Number.isFinite(parsedH) && parsedH >= 0 ? Math.round(parsedH) : (prev.height || 0);
  return { source, codec, fps, audio, width, height };
}

function parseBoolParam(val, fallback) {
  if (val === null || val === undefined || val === '') return fallback;
  const lower = String(val).trim().toLowerCase();
  if (lower === '1' || lower === 'true' || lower === 'yes' || lower === 'on') return true;
  if (lower === '0' || lower === 'false' || lower === 'no' || lower === 'off') return false;
  return fallback;
}

function intersectPolicy(a, b) {
  return {
    p2p: Boolean(a.p2p && b.p2p),
    udp: Boolean(a.udp && b.udp),
    tcp: Boolean(a.tcp && b.tcp),
  };
}

function samePolicy(a, b) {
  if (!a || !b) return false;
  return a.p2p === b.p2p && a.udp === b.udp && a.tcp === b.tcp;
}

function hasAnyTransport(policy) {
  return Boolean(policy && (policy.p2p || policy.udp || policy.tcp));
}

function policyLabel(policy) {
  const parts = [];
  if (policy.p2p) parts.push('P2P');
  if (policy.udp) parts.push('UDP');
  if (policy.tcp) parts.push('TCP');
  return parts.length > 0 ? parts.join('>') : 'NONE';
}

function resolveTurnHost(requestHostHeader) {
  if (TURN_HOST_OVERRIDE) return TURN_HOST_OVERRIDE;
  if (PUBLIC_DOMAIN) return PUBLIC_DOMAIN;
  const host = String(requestHostHeader || '').trim();
  if (!host) return '127.0.0.1';
  if (host.startsWith('[')) {
    const end = host.indexOf(']');
    return end > 0 ? host.slice(0, end + 1) : host;
  }
  return host.split(':')[0];
}

function generateTurnCredentials(identity) {
  const expires = Math.floor(Date.now() / 1000) + TURN_CREDENTIAL_TTL_SEC;
  const safeId = String(identity || 'peer').replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 32) || 'peer';
  const username = `${expires}:${safeId}`;
  const credential = crypto.createHmac('sha1', turnSecret).update(username).digest('base64');
  return { username, credential, ttlSeconds: TURN_CREDENTIAL_TTL_SEC };
}

function buildIceConfig(effectivePolicy, identity, requestHostHeader) {
  const turnHost = resolveTurnHost(requestHostHeader);
  const iceTransportPolicy = effectivePolicy.p2p ? 'all' : 'relay';
  const iceServers = [];
  const hasTurn = Boolean(turnSecret);

  if (effectivePolicy.p2p) {
    iceServers.push({
      urls: [`stun:${turnHost}:${TURN_UDP_PORT}`],
    });
  }

  if (hasTurn && (effectivePolicy.udp || effectivePolicy.tcp)) {
    const creds = generateTurnCredentials(identity);

    if (effectivePolicy.udp) {
      iceServers.push({
        urls: [`turn:${turnHost}:${TURN_UDP_PORT}?transport=udp`],
        username: creds.username,
        credential: creds.credential,
      });
    }

    if (effectivePolicy.tcp) {
      const tlsUrls = [];
      if (IS_HTTPS && TURN_TLS_PORT > 0) {
        tlsUrls.push(`turns:${turnHost}:${TURN_TLS_PORT}?transport=tcp`);
      }
      if (TURN_TLS_BACKUP_PORT > 0 && TURN_TLS_BACKUP_PORT !== TURN_TLS_PORT) {
        tlsUrls.push(`turns:${turnHost}:${TURN_TLS_BACKUP_PORT}?transport=tcp`);
      }
      if (tlsUrls.length === 0) {
        tlsUrls.push(`turn:${turnHost}:${TURN_UDP_PORT}?transport=tcp`);
      }
      iceServers.push({
        urls: tlsUrls,
        username: creds.username,
        credential: creds.credential,
      });
    }
  }

  return {
    iceTransportPolicy,
    iceServers,
    turnAvailable: hasTurn,
  };
}

function isRelayCandidate(candidateObj) {
  if (!candidateObj) return false;
  const line = typeof candidateObj === 'string'
    ? candidateObj
    : typeof candidateObj.candidate === 'string'
      ? candidateObj.candidate
      : '';
  // Empty candidate signals end-of-candidates.
  if (line === '') return true;
  return /\btyp\s+relay\b/i.test(line);
}

function matchesSecret(input, expected) {
  if (typeof input !== 'string' || !expected) return false;
  const value = Buffer.from(input);
  const secret = Buffer.from(expected);
  return value.length === secret.length && crypto.timingSafeEqual(value, secret);
}

function disconnectViewers(room) {
  for (const viewer of room.viewers.values()) {
    teardownViewerSession(room, viewer);
    viewer.ws.close(4004, 'Invitation revoked or room closed');
  }
  room.viewers.clear();
}

function rotateInvite(room) {
  room.invite = crypto.randomBytes(24).toString('base64url');
  room.expiresAt = Date.now() + INVITE_LIFETIME_MS;
  disconnectViewers(room);
}

function sendInvite(room) {
  safeSendText(room.sender.ws, {
    type: 'host_ready',
    resume: room.resume,
    invite: room.invite,
    expiresAt: room.expiresAt,
  });
}

function authenticate(ws, auth) {
  const { roomId, role } = ws;
  const room = rooms.get(roomId);
  if (role === 'viewer') {
    if (!room || Date.now() >= room.expiresAt || !matchesSecret(auth.invite, room.invite)) {
      ws.close(4003, 'Invalid or expired invitation');
      return;
    }
    return room;
  }
  if (auth.resume) {
    if (!room || !matchesSecret(auth.resume, room.resume)) {
      ws.close(4004, 'Room expired');
      return;
    }
    clearTimeout(room.cleanup);
    return room;
  }
  if (!matchesSecret(auth.key, hostKey)) {
    ws.close(4003, 'Invalid host key');
    return;
  }
  if (room || rooms.size >= 100) {
    ws.close(4001, 'Room unavailable');
    return;
  }
  const created = {
    sender: null,
    viewers: new Map(),
    resume: crypto.randomBytes(32).toString('base64url'),
  };
  rotateInvite(created);
  rooms.set(roomId, created);
  return created;
}

function safeSendText(ws, payloadObj) {
  if (!ws || ws.readyState !== WebSocket.OPEN) {
    return false;
  }
  try {
    ws.send(JSON.stringify(payloadObj));
    return true;
  } catch (err) {
    log('WARN', `Failed to send text frame: ${err.message}`);
    return false;
  }
}

function broadcastRoomStatus(roomId) {
  const room = rooms.get(roomId);
  if (!room) return;

  const senderOnline = Boolean(room.sender && room.sender.ws.readyState === WebSocket.OPEN);
  const payload = {
    type: 'status',
    senderOnline,
    viewers: room.viewers.size,
    senderPolicy: senderOnline ? room.sender.policy : null,
    meta: senderOnline ? room.sender.meta : null,
    turnAvailable: Boolean(turnSecret),
  };

  if (senderOnline) {
    safeSendText(room.sender.ws, payload);
  }
  for (const viewer of room.viewers.values()) {
    safeSendText(viewer.ws, payload);
  }
}

function teardownViewerSession(room, viewer, notifySender = true) {
  if (!viewer.sessionId) return;
  const oldSessionId = viewer.sessionId;
  viewer.sessionId = null;
  viewer.effectivePolicy = null;

  if (notifySender && room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
    safeSendText(room.sender.ws, {
      type: 'viewer_leave',
      viewerId: viewer.viewerId,
      sessionId: oldSessionId,
    });
  }
}

function startViewerSession(roomId, room, viewer) {
  if (!room.sender || room.sender.ws.readyState !== WebSocket.OPEN) return;
  if (!viewer || viewer.ws.readyState !== WebSocket.OPEN) return;

  const now = Date.now();
  if (now >= viewer.resetAt) {
    viewer.resetAt = now + 60_000;
    viewer.negotiations = 0;
  }
  if (++viewer.negotiations > 30) {
    viewer.ws.close(4029, 'Too many negotiations');
    return;
  }
  const effective = intersectPolicy(room.sender.policy, viewer.policy);

  if (!hasAnyTransport(effective)) {
    teardownViewerSession(room, viewer, true);
    safeSendText(viewer.ws, {
      type: 'policy_mismatch',
      viewerId: viewer.viewerId,
      senderPolicy: room.sender.policy,
      viewerPolicy: viewer.policy,
      reason: '推流端与观看端没有共同开启的传输方式，请至少共同开启一项（P2P / 服务器 UDP / TCP 兜底）',
    });
    log('WARN', `Room "${roomId}" viewer ${viewer.viewerId} policy mismatch (sender=${policyLabel(room.sender.policy)}, viewer=${policyLabel(viewer.policy)})`);
    return;
  }

  if (!effective.p2p && !turnSecret) {
    teardownViewerSession(room, viewer, true);
    safeSendText(viewer.ws, {
      type: 'policy_mismatch',
      viewerId: viewer.viewerId,
      senderPolicy: room.sender.policy,
      viewerPolicy: viewer.policy,
      reason: '当前节点未配置 TURN 中转密钥，无法在关闭 P2P 时使用服务器中转',
    });
    return;
  }

  teardownViewerSession(room, viewer, true);

  const sessionId = `s_${++nextSessionSeq}`;
  viewer.sessionId = sessionId;
  viewer.effectivePolicy = effective;

  const senderIce = buildIceConfig(effective, `s_${roomId}_${viewer.viewerId}`, viewer.requestHost);
  const viewerIce = buildIceConfig(effective, `v_${roomId}_${viewer.viewerId}`, viewer.requestHost);

  log('INFO', `Room "${roomId}" starting WebRTC session ${sessionId} for viewer ${viewer.viewerId} policy=${policyLabel(effective)} icePolicy=${senderIce.iceTransportPolicy}`);

  safeSendText(viewer.ws, {
    type: 'rtc_prepare',
    viewerId: viewer.viewerId,
    sessionId,
    effectivePolicy: effective,
    senderPolicy: room.sender.policy,
    iceConfig: viewerIce,
    meta: room.sender.meta,
  });

  safeSendText(room.sender.ws, {
    type: 'viewer_join',
    viewerId: viewer.viewerId,
    sessionId,
    effectivePolicy: effective,
    viewerPolicy: viewer.policy,
    iceConfig: senderIce,
  });
}

function handleHttpRequest(req, res) {
  res.setHeader('X-Content-Type-Options', 'nosniff');
  res.setHeader('Referrer-Policy', 'no-referrer');
  res.setHeader('X-Frame-Options', 'DENY');
  if (IS_HTTPS) {
    res.setHeader('Strict-Transport-Security', 'max-age=31536000');
  }

  let pathname = '/';
  try {
    const parsed = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
    pathname = parsed.pathname;
  } catch {
    res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Bad Request');
    return;
  }

  if (pathname === '/healthz') {
    const body = JSON.stringify({
      status: 'ok',
      https: IS_HTTPS,
      turnConfigured: Boolean(turnSecret),
      mux443: Boolean(IS_HTTPS && turnSecret && TURN_INTERNAL_TCP_PORT > 0),
      rooms: rooms.size,
      uptimeSec: Math.round(process.uptime()),
    });
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
    });
    res.end(body);
    return;
  }

  if (pathname === '/' || pathname === '/index.html') {
    fs.readFile(PUBLIC_INDEX_PATH, (err, content) => {
      if (err) {
        log('ERROR', `Unable to read ${PUBLIC_INDEX_PATH}: ${err.message}`);
        res.writeHead(500, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end('Internal Server Error: index.html not found');
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-cache, no-store, must-revalidate',
        'Content-Security-Policy': "frame-ancestors 'none'; base-uri 'none'; object-src 'none'",
      });
      res.end(content);
    });
    return;
  }

  res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
  res.end('Not Found');
}

const httpServer = http.createServer(handleHttpRequest);

const wss = new WebSocketServer({
  noServer: true,
  maxPayload: 512 * 1024, // 512 KiB
  perMessageDeflate: false,
});

httpServer.on('upgrade', (req, socket, head) => {
  let parsed;
  try {
    parsed = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  } catch {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return;
  }

  if (parsed.pathname !== '/ws') {
    socket.write('HTTP/1.1 404 Not Found\r\n\r\n');
    socket.destroy();
    return;
  }

  const role = (parsed.searchParams.get('role') || '').trim().toLowerCase();
  const roomId = (parsed.searchParams.get('room') || '').trim();

  if ((role !== 'sender' && role !== 'viewer') || !roomId || roomId.length > 64 || /[\x00-\x1f\x7f]/.test(roomId)) {
    socket.write('HTTP/1.1 400 Bad Request\r\n\r\n');
    socket.destroy();
    return;
  }

  const initialPolicy = {
    p2p: parseBoolParam(parsed.searchParams.get('p2p'), true),
    udp: parseBoolParam(parsed.searchParams.get('udp'), true),
    tcp: parseBoolParam(parsed.searchParams.get('tcp'), true),
  };

  const initialSource = parsed.searchParams.get('source') === 'web' ? 'web' : 'android';

  wss.handleUpgrade(req, socket, head, (ws) => {
    ws.role = role;
    ws.roomId = roomId;
    ws.initialPolicy = initialPolicy;
    ws.initialSource = initialSource;
    ws.requestHost = req.headers.host || '';
    ws.isAlive = true;
    wss.emit('connection', ws, req);
  });
});

wss.on('connection', (ws, req) => {
  if (req && req.socket && typeof req.socket.setNoDelay === 'function') {
    req.socket.setNoDelay(true);
  }

  const ip = req.socket.remoteAddress;
  const now = Date.now();
  let bucket = attempts.get(ip);
  if (!bucket || now >= bucket.reset) {
    bucket = { count: 0, reset: now + 60_000 };
    attempts.set(ip, bucket);
  }
  ws.on('error', () => ws.terminate());
  if (++bucket.count > 60 || wss.clients.size > 512) {
    ws.close(4029, 'Too many attempts');
    return;
  }

  ws.on('pong', () => { ws.isAlive = true; });
  const timeout = setTimeout(() => ws.terminate(), 8000);
  ws.once('close', () => clearTimeout(timeout));
  ws.once('message', (data, binary) => {
    clearTimeout(timeout);
    if (ws.readyState !== WebSocket.OPEN) return;
    let auth;
    try {
      if (!binary && data.length <= 2048) auth = JSON.parse(data.toString());
    } catch {}
    if (auth?.type !== 'auth') {
      ws.close(4003, 'Authentication required');
      return;
    }
    const room = authenticate(ws, auth);
    if (room) joinRoom(ws, room, ip);
  });
});

function joinRoom(ws, room, remoteIp) {
  const { role, roomId, initialPolicy, initialSource, requestHost } = ws;
  if (role === 'sender') {
    // Allow the original host to resume while its old socket is still half-open.
    if (room.sender && room.sender.ws !== ws) {
      log('WARN', `Room "${roomId}": replacing existing sender with new sender (${remoteIp})`);
      const oldSender = room.sender.ws;
      for (const viewer of room.viewers.values()) {
        teardownViewerSession(room, viewer, false);
      }
      room.sender = null;
      try {
        oldSender.close(4001, 'Replaced by another sender');
      } catch {}
    }

    const senderObj = {
      ws,
      policy: normalizePolicy(initialPolicy),
      meta: { source: initialSource || 'android', codec: 'h264', fps: 30, audio: true, width: 0, height: 0 },
    };
    room.sender = senderObj;
    sendInvite(room);

    log('INFO', `Sender joined room "${roomId}" from ${remoteIp} policy=${policyLabel(senderObj.policy)} (viewers=${room.viewers.size})`);
    broadcastRoomStatus(roomId);

    for (const viewer of room.viewers.values()) {
      startViewerSession(roomId, room, viewer);
    }

    ws.on('message', (data, isBinary) => {
      if (isBinary) return; // Signaling frames are JSON text only.
      let msg;
      try {
        msg = JSON.parse(data.toString('utf8'));
      } catch {
        return;
      }
      if (!msg || typeof msg.type !== 'string') return;
      if (room.sender !== senderObj) return;

      switch (msg.type) {
        case 'rotate_invite':
          rotateInvite(room);
          sendInvite(room);
          broadcastRoomStatus(roomId);
          break;
        case 'hello':
        case 'policy_update': {
          const prevPolicy = senderObj.policy;
          if (msg.policy) {
            senderObj.policy = normalizePolicy(msg.policy, prevPolicy);
          }
          if (msg.meta && typeof msg.meta === 'object') {
            senderObj.meta = normalizeMeta(msg.meta, senderObj.meta);
          }
          if (!samePolicy(prevPolicy, senderObj.policy)) {
            log('INFO', `Room "${roomId}" sender policy updated: ${policyLabel(prevPolicy)} -> ${policyLabel(senderObj.policy)}`);
            broadcastRoomStatus(roomId);
            for (const viewer of room.viewers.values()) {
              const newEff = intersectPolicy(senderObj.policy, viewer.policy);
              if (!samePolicy(viewer.effectivePolicy, newEff)) {
                startViewerSession(roomId, room, viewer);
              }
            }
          } else {
            broadcastRoomStatus(roomId);
          }
          break;
        }

        case 'stream_meta': {
          senderObj.meta = normalizeMeta(msg.meta || msg, senderObj.meta);
          broadcastRoomStatus(roomId);
          break;
        }

        case 'rtc_offer': {
          const viewer = room.viewers.get(msg.viewerId);
          if (!viewer || !msg.sdp || viewer.sessionId !== msg.sessionId) return;
          safeSendText(viewer.ws, {
            type: 'rtc_offer',
            viewerId: viewer.viewerId,
            sessionId: msg.sessionId,
            sdp: msg.sdp,
          });
          break;
        }

        case 'rtc_ice': {
          const viewer = room.viewers.get(msg.viewerId);
          if (!viewer || viewer.sessionId !== msg.sessionId || !msg.candidate) return;
          if (viewer.effectivePolicy && !viewer.effectivePolicy.p2p && !isRelayCandidate(msg.candidate)) {
            // Drop non-relay candidates when P2P is disabled.
            return;
          }
          safeSendText(viewer.ws, {
            type: 'rtc_ice',
            viewerId: viewer.viewerId,
            sessionId: msg.sessionId,
            candidate: msg.candidate,
          });
          break;
        }

        default:
          break;
      }
    });

    ws.on('close', (code) => {
      if (room.sender === senderObj) {
        room.sender = null;
        for (const viewer of room.viewers.values()) {
          viewer.sessionId = null;
          viewer.effectivePolicy = null;
        }
        log('INFO', `Sender left room "${roomId}" (code=${code})`);
        broadcastRoomStatus(roomId);
        const expire = () => {
          if (room.sender || rooms.get(roomId) !== room) return;
          rooms.delete(roomId);
          disconnectViewers(room);
        };
        if (code === 1000) expire();
        else room.cleanup = setTimeout(expire, RECONNECT_GRACE_MS).unref();
      }
    });

    ws.on('error', (err) => {
      log('WARN', `Sender socket error in room "${roomId}": ${err.message}`);
    });
    return;
  }

  if (room.viewers.size >= MAX_VIEWERS_PER_ROOM) {
    safeSendText(ws, {
      type: 'error',
      message: `房间观看人数已达上限 (${MAX_VIEWERS_PER_ROOM})`,
    });
    ws.close(4002, 'Room viewer limit reached');
    return;
  }

  const viewerId = `v_${++nextViewerSeq}_${crypto.randomBytes(2).toString('hex')}`;
  const viewer = {
    ws,
    viewerId,
    policy: normalizePolicy(initialPolicy),
    effectivePolicy: null,
    sessionId: null,
    requestHost,
    resetAt: Date.now() + 60_000,
    negotiations: 0,
    nextRestart: 0,
  };
  room.viewers.set(viewerId, viewer);

  log('INFO', `Viewer ${viewerId} joined room "${roomId}" from ${remoteIp} policy=${policyLabel(viewer.policy)} (viewers=${room.viewers.size})`);

  safeSendText(ws, {
    type: 'welcome',
    viewerId,
    turnAvailable: Boolean(turnSecret),
  });
  broadcastRoomStatus(roomId);

  if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
    startViewerSession(roomId, room, viewer);
  }

  ws.on('message', (data, isBinary) => {
    if (isBinary || !room.viewers.has(viewerId)) return;
    let msg;
    try {
      msg = JSON.parse(data.toString('utf8'));
    } catch {
      return;
    }
    if (!msg || typeof msg.type !== 'string') return;

    switch (msg.type) {
      case 'hello':
      case 'policy_update': {
        const prevPolicy = viewer.policy;
        if (msg.policy) {
          viewer.policy = normalizePolicy(msg.policy, prevPolicy);
        }
        if (!samePolicy(prevPolicy, viewer.policy)) {
          log('INFO', `Room "${roomId}" viewer ${viewerId} policy updated: ${policyLabel(prevPolicy)} -> ${policyLabel(viewer.policy)}`);
          if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
            const newEff = intersectPolicy(room.sender.policy, viewer.policy);
            if (!samePolicy(viewer.effectivePolicy, newEff)) {
              startViewerSession(roomId, room, viewer);
            }
          }
        }
        break;
      }

      case 'rtc_answer': {
        if (!room.sender || !msg.sdp || viewer.sessionId !== msg.sessionId) return;
        safeSendText(room.sender.ws, {
          type: 'rtc_answer',
          viewerId,
          sessionId: msg.sessionId,
          sdp: msg.sdp,
        });
        break;
      }

      case 'rtc_ice': {
        if (!room.sender || viewer.sessionId !== msg.sessionId || !msg.candidate) return;
        if (viewer.effectivePolicy && !viewer.effectivePolicy.p2p && !isRelayCandidate(msg.candidate)) {
          return;
        }
        safeSendText(room.sender.ws, {
          type: 'rtc_ice',
          viewerId,
          sessionId: msg.sessionId,
          candidate: msg.candidate,
        });
        break;
      }

      case 'request_restart':
      case 'request_keyframe': {
        const now = Date.now();
        if (now < viewer.nextRestart) return;
        viewer.nextRestart = now + 3000;
        if (room.sender && room.sender.ws.readyState === WebSocket.OPEN) {
          log('INFO', `Room "${roomId}" viewer ${viewerId} requested stream restart/refresh`);
          startViewerSession(roomId, room, viewer);
        }
        break;
      }

      default:
        break;
    }
  });

  ws.on('close', (code) => {
    if (room.viewers.delete(viewerId)) {
      teardownViewerSession(room, viewer, true);
      log('INFO', `Viewer ${viewerId} left room "${roomId}" (code=${code}, viewers=${room.viewers.size})`);
      broadcastRoomStatus(roomId);
    }
  });

  ws.on('error', (err) => {
    log('WARN', `Viewer ${viewerId} socket error in room "${roomId}": ${err.message}`);
  });
}

// Drop half-open WebSocket connections and prune expired rate-limit buckets.
const heartbeatTimer = setInterval(() => {
  for (const [ip, bucket] of attempts) {
    if (Date.now() >= bucket.reset) attempts.delete(ip);
  }
  for (const ws of wss.clients) {
    if (ws.isAlive === false) {
      ws.terminate();
      continue;
    }
    ws.isAlive = false;
    try {
      ws.ping();
    } catch {
      ws.terminate();
    }
  }
}, HEARTBEAT_INTERVAL_MS);

// Demux HTTPS/WSS and TURN-over-TLS on the same TLS port via the STUN magic cookie (0x2112A442).
function isStunOrTurnHeader(buf) {
  return (
    buf.length >= 8 &&
    (buf[0] & 0xc0) === 0x00 &&
    buf[4] === 0x21 &&
    buf[5] === 0x12 &&
    buf[6] === 0xa4 &&
    buf[7] === 0x42
  );
}

function pipeToLocalTurn(tlsSocket, initialChunk) {
  const turnSocket = net.connect({
    host: TURN_INTERNAL_HOST,
    port: TURN_INTERNAL_TCP_PORT,
  });
  turnSocket.setNoDelay(true);

  const cleanup = () => {
    if (!tlsSocket.destroyed) tlsSocket.destroy();
    if (!turnSocket.destroyed) turnSocket.destroy();
  };

  turnSocket.on('error', cleanup);
  tlsSocket.on('error', cleanup);
  turnSocket.on('close', cleanup);
  tlsSocket.on('close', cleanup);

  turnSocket.write(initialChunk);
  tlsSocket.pipe(turnSocket);
  turnSocket.pipe(tlsSocket);
}

function handleTlsSocket(tlsSocket) {
  tlsSocket.setNoDelay(true);
  tlsSocket.on('error', () => {
    if (!tlsSocket.destroyed) tlsSocket.destroy();
  });

  if (!turnSecret || TURN_INTERNAL_TCP_PORT <= 0) {
    httpServer.emit('connection', tlsSocket);
    return;
  }

  let buffered = Buffer.alloc(0);
  let decided = false;

  const peekTimer = setTimeout(() => {
    if (!decided) {
      decided = true;
      tlsSocket.removeListener('data', onFirstData);
      if (buffered.length > 0) {
        tlsSocket.unshift(buffered);
        httpServer.emit('connection', tlsSocket);
      } else {
        tlsSocket.destroy();
      }
    }
  }, 10000);

  function finishToHttp(chunk) {
    decided = true;
    clearTimeout(peekTimer);
    tlsSocket.removeListener('data', onFirstData);
    tlsSocket.pause();
    tlsSocket.unshift(chunk);
    httpServer.emit('connection', tlsSocket);
    tlsSocket.resume();
  }

  function finishToTurn(chunk) {
    decided = true;
    clearTimeout(peekTimer);
    tlsSocket.removeListener('data', onFirstData);
    pipeToLocalTurn(tlsSocket, chunk);
  }

  function onFirstData(chunk) {
    if (decided) return;
    buffered = buffered.length === 0 ? chunk : Buffer.concat([buffered, chunk]);

    // STUN/TURN headers always have 00 in the top two bits; HTTP requests start with ASCII letters.
    if ((buffered[0] & 0xc0) !== 0x00) {
      finishToHttp(buffered);
      return;
    }

    if (buffered.length < 8) {
      return; // wait for magic cookie bytes 4..7
    }

    if (isStunOrTurnHeader(buffered)) {
      finishToTurn(buffered);
    } else {
      finishToHttp(buffered);
    }
  }

  tlsSocket.on('data', onFirstData);
  tlsSocket.on('close', () => {
    clearTimeout(peekTimer);
  });
}

// Fallback to certificate hostnames when PUBLIC_DOMAIN is not set.
let redirectCertificate;
function redirectHostname(header) {
  if (PUBLIC_DOMAIN) return PUBLIC_DOMAIN;
  const match = /^([a-z0-9.-]+)(?::([0-9]{1,5}))?$/i.exec(header || '');
  if (!match || !validHostname(match[1])) return null;
  const [, host, port] = match;
  if (port && (Number(port) < 1 || Number(port) > 65535)) return null;
  if (net.isIPv4(host)) return redirectCertificate.checkIP(host) ? host : null;
  return redirectCertificate.checkHost(host, { wildcards: false }) ? host : null;
}

let primaryServer;
if (IS_HTTPS) {
  const credentials = loadTlsCredentials();
  if (!PUBLIC_DOMAIN) redirectCertificate = new crypto.X509Certificate(credentials.cert);
  primaryServer = tls.createServer(
    {
      ...credentials,
      minVersion: 'TLSv1.2',
    },
    handleTlsSocket
  );
  primaryServer.on('tlsClientError', (err) => {
    log('WARN', `TLS handshake error: ${err.message}`);
  });
} else {
  primaryServer = httpServer;
}

// Serve ACME HTTP-01 challenges on HTTP_REDIRECT_PORT and redirect everything else to HTTPS.
let redirectServer = null;
if (IS_HTTPS && HTTP_REDIRECT_PORT > 0 && HTTP_REDIRECT_PORT !== PORT) {
  redirectServer = http.createServer((req, res) => {
    if (!req.url.startsWith('/') || req.url.startsWith('//') || req.url.includes('\\')) {
      res.writeHead(400);
      res.end('Bad Request');
      return;
    }

    const pathname = req.url.split('?', 1)[0];
    if (ACME_WEBROOT && pathname.startsWith('/.well-known/acme-challenge/')) {
      const token = pathname.slice('/.well-known/acme-challenge/'.length);
      if (/^[A-Za-z0-9_-]{1,128}$/.test(token)) {
        const challengeFile = path.join(ACME_WEBROOT, '.well-known', 'acme-challenge', token);
        fs.readFile(challengeFile, (err, data) => {
          if (err) {
            res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
            res.end('Challenge Not Found');
            return;
          }
          res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
          res.end(data);
        });
        return;
      }
    }

    const hostname = redirectHostname(req.headers.host);
    if (!hostname) {
      res.writeHead(400);
      res.end('Invalid Host');
      return;
    }
    const portSuffix = PORT === 443 ? '' : `:${PORT}`;
    const target = `https://${hostname}${portSuffix}${req.url}`;
    res.writeHead(301, { Location: target });
    res.end();
  });

  redirectServer.listen(HTTP_REDIRECT_PORT, HOST, () => {
    log('INFO', `HTTP ACME/Redirect listener running on http://${HOST}:${HTTP_REDIRECT_PORT}`);
  });
}

// Reload TLS cert and TURN secret on SIGHUP.
process.on('SIGHUP', () => {
  turnSecret = loadTurnSecret();
  if (!IS_HTTPS) {
    log('INFO', `SIGHUP: reloaded TURN secret (configured=${Boolean(turnSecret)})`);
    return;
  }
  try {
    const credentials = loadTlsCredentials();
    primaryServer.setSecureContext(credentials);
    if (!PUBLIC_DOMAIN) redirectCertificate = new crypto.X509Certificate(credentials.cert);
    log('INFO', `SIGHUP: hot-reloaded TLS cert & TURN secret (configured=${Boolean(turnSecret)})`);
  } catch (err) {
    log('ERROR', `SIGHUP: failed to reload TLS credentials: ${err.message}`);
  }
});

function shutdown(signal) {
  log('INFO', `Received ${signal}, shutting down PhoneCast signaling server...`);
  clearInterval(heartbeatTimer);
  for (const ws of wss.clients) {
    try {
      ws.close(1001, 'Server shutting down');
    } catch {
      ws.terminate();
    }
  }
  if (redirectServer) {
    redirectServer.close();
  }
  primaryServer.close(() => {
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 2500).unref();
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));

primaryServer.listen(PORT, HOST, () => {
  const scheme = IS_HTTPS ? 'https' : 'http';
  const wsScheme = IS_HTTPS ? 'wss' : 'ws';
  const muxNote = IS_HTTPS && turnSecret ? ` + TURN-TLS mux -> ${TURN_INTERNAL_HOST}:${TURN_INTERNAL_TCP_PORT}` : '';
  log('INFO', `PhoneCast WebRTC signaling server listening on ${scheme}://${HOST}:${PORT}${muxNote}`);
  log('INFO', `WebSocket endpoint: ${wsScheme}://<server-host>:${PORT}/ws?role=<sender|viewer>&room=<roomId>`);
  log('INFO', `TURN configured: ${Boolean(turnSecret)} (UDP ${TURN_UDP_PORT}, TLS ${TURN_TLS_PORT}/${TURN_TLS_BACKUP_PORT})`);
});
