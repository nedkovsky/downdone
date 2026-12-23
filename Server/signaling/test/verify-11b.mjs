import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import dgram from 'node:dgram';
import http from 'node:http';
import net from 'node:net';
import { createSignalingServer } from '../src/server.mjs';
import { createStunServer } from '../src/stun-server.mjs';
import { SessionStore, sha256Buffer, computeHmacHex } from '../src/session-store.mjs';
import { computeSignalingInitialProof } from '../public/assets/share-crypto.js';
import { extractClientIp } from '../src/rate-limiter.mjs';

// ---------------------------------------------------------------------------
// Minimal RFC 6455 WebSocket Test Client (Node 20+ compatible, zero deps)
// ---------------------------------------------------------------------------
class TestWsClient {
  constructor(socket, initialBuf) {
    this.socket = socket;
    this.messages = [];
    this.waiters = [];
    this.pongs = [];
    this.pongWaiters = [];
    this.closed = false;
    this.closeInfo = null;
    this.closeWaiters = [];
    this._buf = Buffer.alloc(0);

    socket.on('data', (chunk) => this._onData(chunk));
    socket.on('error', () => this._onClose(1006, 'ERROR'));
    socket.on('close', () => this._onClose(1006, 'CLOSED'));

    if (initialBuf && initialBuf.length > 0) {
      this._onData(initialBuf);
    }
  }

  static connect(port, path = '/ws/v1/signal', host = '127.0.0.1') {
    return new Promise((resolve, reject) => {
      const key = crypto.randomBytes(16).toString('base64');
      const socket = net.createConnection({ host, port }, () => {
        const req = [
          `GET ${path} HTTP/1.1`,
          `Host: ${host}:${port}`,
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Key: ${key}`,
          'Sec-WebSocket-Version: 13',
          '',
          '',
        ].join('\r\n');
        socket.write(req);
      });

      let headerBuf = Buffer.alloc(0);
      const onData = (chunk) => {
        headerBuf = Buffer.concat([headerBuf, chunk]);
        const idx = headerBuf.indexOf('\r\n\r\n');
        if (idx === -1) return;

        socket.removeListener('data', onData);
        const headStr = headerBuf.subarray(0, idx).toString('utf8');
        const rest = headerBuf.subarray(idx + 4);
        const statusLine = headStr.split('\r\n')[0];
        const statusMatch = /^HTTP\/1\.1\s+(\d+)/.exec(statusLine);
        const statusCode = statusMatch ? Number.parseInt(statusMatch[1], 10) : 0;

        if (statusCode !== 101) {
          socket.destroy();
          const err = new Error(`WS upgrade failed with status ${statusCode}`);
          err.statusCode = statusCode;
          reject(err);
          return;
        }

        resolve(new TestWsClient(socket, rest));
      };

      socket.on('data', onData);
      socket.once('error', reject);
    });
  }

  sendRawFrame(opcode, payloadBuf, { fin = true, masked = true } = {}) {
    const payload = Buffer.isBuffer(payloadBuf) ? payloadBuf : Buffer.from(payloadBuf || '');
    const len = payload.length;
    const headerParts = [];
    const b0 = (fin ? 0x80 : 0x00) | (opcode & 0x0f);

    if (len < 126) {
      headerParts.push(Buffer.from([b0, (masked ? 0x80 : 0x00) | len]));
    } else if (len <= 0xffff) {
      const h = Buffer.allocUnsafe(4);
      h[0] = b0;
      h[1] = (masked ? 0x80 : 0x00) | 126;
      h.writeUInt16BE(len, 2);
      headerParts.push(h);
    } else {
      const h = Buffer.allocUnsafe(10);
      h[0] = b0;
      h[1] = (masked ? 0x80 : 0x00) | 127;
      h.writeUInt32BE(Math.floor(len / 0x100000000), 2);
      h.writeUInt32BE(len >>> 0, 6);
      headerParts.push(h);
    }

    if (masked) {
      const mask = crypto.randomBytes(4);
      const maskedPayload = Buffer.allocUnsafe(len);
      for (let i = 0; i < len; i += 1) {
        maskedPayload[i] = payload[i] ^ mask[i & 3];
      }
      headerParts.push(mask, maskedPayload);
    } else {
      headerParts.push(payload);
    }

    this.socket.write(Buffer.concat(headerParts));
  }

  sendText(text) {
    this.sendRawFrame(0x1, Buffer.from(text, 'utf8'));
  }

  sendJson(obj) {
    this.sendText(JSON.stringify(obj));
  }

  sendPing(payload = 'hi') {
    this.sendRawFrame(0x9, Buffer.from(payload, 'utf8'));
  }

  close(code = 1000, reason = '') {
    if (this.closed) return;
    const reasonBuf = Buffer.from(reason, 'utf8').subarray(0, 123);
    const payload = Buffer.allocUnsafe(2 + reasonBuf.length);
    payload.writeUInt16BE(code, 0);
    reasonBuf.copy(payload, 2);
    try {
      this.sendRawFrame(0x8, payload);
      this.socket.end();
    } catch {
      this.socket.destroy();
    }
  }

  nextJson(timeoutMs = 2000) {
    if (this.messages.length > 0) {
      return Promise.resolve(this.messages.shift());
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const idx = this.waiters.indexOf(entry);
        if (idx !== -1) this.waiters.splice(idx, 1);
        reject(new Error(`Timed out waiting for WS JSON message (${timeoutMs}ms)`));
      }, timeoutMs);
      const entry = {
        resolve: (val) => {
          clearTimeout(timer);
          resolve(val);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      };
      this.waiters.push(entry);
    });
  }

  nextPong(timeoutMs = 2000) {
    if (this.pongs.length > 0) {
      return Promise.resolve(this.pongs.shift());
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error('Timed out waiting for WS pong'));
      }, timeoutMs);
      this.pongWaiters.push((val) => {
        clearTimeout(timer);
        resolve(val);
      });
    });
  }

  waitClose(timeoutMs = 2000) {
    if (this.closed) return Promise.resolve(this.closeInfo);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error(`Timed out waiting for WS close (${timeoutMs}ms)`));
      }, timeoutMs);
      this.closeWaiters.push((info) => {
        clearTimeout(timer);
        resolve(info);
      });
    });
  }

  _onData(chunk) {
    this._buf = Buffer.concat([this._buf, chunk]);
    while (this._buf.length >= 2) {
      const b0 = this._buf[0];
      const b1 = this._buf[1];
      const opcode = b0 & 0x0f;
      let len = b1 & 0x7f;
      let offset = 2;
      if (len === 126) {
        if (this._buf.length < 4) return;
        len = this._buf.readUInt16BE(2);
        offset = 4;
      } else if (len === 127) {
        if (this._buf.length < 10) return;
        len = Number(this._buf.readBigUInt64BE(2));
        offset = 10;
      }
      if (this._buf.length < offset + len) return;
      const payload = this._buf.subarray(offset, offset + len);
      this._buf = this._buf.subarray(offset + len);

      if (opcode === 0x1) {
        const parsed = JSON.parse(payload.toString('utf8'));
        if (this.waiters.length > 0) {
          this.waiters.shift().resolve(parsed);
        } else {
          this.messages.push(parsed);
        }
      } else if (opcode === 0x8) {
        const code = payload.length >= 2 ? payload.readUInt16BE(0) : 1005;
        const reason = payload.length > 2 ? payload.subarray(2).toString('utf8') : '';
        this._onClose(code, reason);
        this.socket.end();
      } else if (opcode === 0x9) {
        this.sendRawFrame(0xa, payload);
      } else if (opcode === 0xa) {
        const str = payload.toString('utf8');
        if (this.pongWaiters.length > 0) {
          this.pongWaiters.shift()(str);
        } else {
          this.pongs.push(str);
        }
      }
    }
  }

  _onClose(code, reason) {
    if (this.closed) return;
    this.closed = true;
    this.closeInfo = { code, reason };
    while (this.closeWaiters.length > 0) {
      this.closeWaiters.shift()(this.closeInfo);
    }
    while (this.waiters.length > 0) {
      this.waiters.shift().reject(new Error(`WS closed (${code} ${reason}) while awaiting message`));
    }
  }
}

// ---------------------------------------------------------------------------
// HTTP Request Helper
// ---------------------------------------------------------------------------
function httpRequest(port, method, path, { headers = {}, body = null } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, method, path, headers }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const buf = Buffer.concat(chunks);
        resolve({
          status: res.statusCode,
          headers: res.headers,
          body: buf.toString('utf8'),
          raw: buf,
        });
      });
    });
    req.on('error', reject);
    if (body !== null) {
      req.write(body);
    }
    req.end();
  });
}

function senderProof(senderToken, nonce) {
  return computeHmacHex(sha256Buffer(senderToken), nonce);
}

function resumeProof(resumeAuthKeyHex, nonce) {
  return computeHmacHex(Buffer.from(resumeAuthKeyHex, 'hex'), nonce);
}

// ---------------------------------------------------------------------------
// Test Runner & Secret Redaction Collector
// ---------------------------------------------------------------------------
const capturedLogs = [];
const sensitiveValues = new Set();

function recordSecret(val) {
  if (typeof val === 'string' && val.length >= 8) {
    sensitiveValues.add(val);
  }
}

let virtualNow = Date.now();
const app = createSignalingServer({
  now: () => virtualNow,
  idleTTLMs: 24 * 60 * 60 * 1000,
  resumeWindowMs: 6 * 60 * 60 * 1000,
  pingIntervalMs: 0,
  sweepIntervalMs: 0,
  rateLimits: {
    sessionCreate: { windowMs: 60_000, max: 100 },
    rest: { windowMs: 60_000, max: 500 },
    wsConnect: { windowMs: 60_000, max: 500 },
    wsAuth: { windowMs: 60_000, max: 500 },
  },
  logger: (line) => capturedLogs.push(line),
});

let port;
let passed = 0;
let failed = 0;

async function runTest(name, fn) {
  try {
    await fn();
    passed += 1;
    console.log(`PASS  ${name}`);
  } catch (err) {
    failed += 1;
    console.error(`FAIL  ${name}`);
    console.error(`      ${err?.stack || err}`);
  }
}

async function createTestSession(body) {
  const res = await httpRequest(port, 'POST', '/api/v1/sessions', {
    body: body ? JSON.stringify(body) : null,
  });
  assert.equal(res.status, 201, `Expected 201 creating session, got ${res.status}`);
  const data = JSON.parse(res.body);
  assert.match(data.sessionId, /^[A-Za-z0-9_-]{22}$/);
  assert.match(data.senderToken, /^[A-Za-z0-9_-]{43}$/);
  assert.equal(data.resumeWindowSeconds, 21600);
  recordSecret(data.senderToken);
  recordSecret(data.sessionId);
  return data;
}

async function connectAndAuthSender(sessionId, token) {
  const ws = await TestWsClient.connect(port);
  const challenge = await ws.nextJson();
  assert.equal(challenge.type, 'CHALLENGE');
  assert.match(challenge.nonce, /^[0-9a-f]{64}$/);
  recordSecret(challenge.nonce);

  const proof = senderProof(token, challenge.nonce);
  recordSecret(proof);
  ws.sendJson({ type: 'AUTH_SENDER', sessionId, proof });
  const authOk = await ws.nextJson();
  assert.equal(authOk.type, 'AUTH_OK');
  assert.equal(authOk.role, 'sender');
  return ws;
}

// ---------------------------------------------------------------------------
// Execute All Stage 11B Acceptance Tests
// ---------------------------------------------------------------------------
await app.start(0, '127.0.0.1');
port = app.address().port;

try {
  // 1. Preview GET /s/<id> identical for valid & nonexistent IDs, headers, does NOT consume session
  await runTest('1. Preview GET /s/<id> returns identical 200 HTML with noindex+CSP and does not consume session', async () => {
    const sess = await createTestSession();
    const logsBefore = capturedLogs.length;
    const validRes = await httpRequest(port, 'GET', `/s/${sess.sessionId}`);
    const invalidRes = await httpRequest(port, 'GET', '/s/does-not-exist-preview-bot-123');
    assert.equal(capturedLogs.length, logsBefore, 'Unauthenticated GET /s/:id must not log to stdout');

    assert.equal(validRes.status, 200);
    assert.equal(invalidRes.status, 200);
    assert.equal(validRes.body, invalidRes.body, 'HTML body must be byte-identical for valid and invalid IDs');
    assert.ok(!validRes.body.includes(sess.sessionId), 'HTML must not echo sessionId');

    for (const r of [validRes, invalidRes]) {
      assert.equal(r.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
      assert.equal(r.headers['referrer-policy'], 'no-referrer');
      assert.equal(r.headers['x-content-type-options'], 'nosniff');
      const csp = r.headers['content-security-policy'];
      assert.ok(
        csp &&
          csp.includes("default-src 'none'") &&
          csp.includes("connect-src 'self'") &&
          !csp.includes('ws:') &&
          csp.includes("frame-ancestors 'none'"),
        `Strict CSP required without plaintext ws:, got: ${csp}`,
      );
    }

    // Verify session was NOT consumed by preview GET
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);
    const receiver = await TestWsClient.connect(port);
    await receiver.nextJson(); // CHALLENGE
    receiver.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    const recOk = await receiver.nextJson();
    assert.equal(recOk.type, 'AUTH_OK');
    assert.equal(recOk.mode, 'initial');
    const joined = await sender.nextJson();
    assert.equal(joined.type, 'PEER_JOINED');
    assert.match(joined.peerId, /^[0-9a-f]{32}$/);

    // Also verify WebSocket ping/pong works cleanly
    receiver.sendPing('ping-check');
    const pong = await receiver.nextPong();
    assert.equal(pong, 'ping-check');

    receiver.close();
    sender.close();
  });

  // 2. GET /robots.txt blocks all crawlers & GET /healthz leaks no internal state
  await runTest('2. GET /robots.txt blocks all crawlers and GET /healthz returns minimal { ok: true }', async () => {
    const robots = await httpRequest(port, 'GET', '/robots.txt');
    assert.equal(robots.status, 200);
    assert.equal(robots.body, 'User-agent: *\nDisallow: /\n');
    assert.equal(robots.headers['x-robots-tag'], 'noindex, nofollow, noarchive');

    const health = await httpRequest(port, 'GET', '/healthz');
    assert.equal(health.status, 200);
    assert.equal(health.headers['x-robots-tag'], 'noindex, nofollow, noarchive');
    assert.deepEqual(JSON.parse(health.body), { ok: true });
    assert.deepEqual(Object.keys(JSON.parse(health.body)), ['ok']);
  });

  // 3. Concurrent race: 2 receivers attempt initial simultaneously; post-CLAIM initial rejected
  await runTest('3. Concurrent initial receiver race (strictly 1 succeeds) & post-CLAIM rejection', async () => {
    const sess = await createTestSession();
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);

    const [r1, r2] = await Promise.all([
      TestWsClient.connect(port),
      TestWsClient.connect(port),
    ]);
    await Promise.all([r1.nextJson(), r2.nextJson()]); // CHALLENGEs

    // Fire both initial auth requests simultaneously
    r1.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    r2.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });

    const [res1, res2] = await Promise.all([r1.nextJson(), r2.nextJson()]);
    const results = [
      { ws: r1, msg: res1 },
      { ws: r2, msg: res2 },
    ];
    const winners = results.filter((x) => x.msg.type === 'AUTH_OK');
    const losers = results.filter((x) => x.msg.type === 'ERROR');

    assert.equal(winners.length, 1, 'Exactly one concurrent initial receiver must succeed');
    assert.equal(losers.length, 1, 'Exactly one concurrent initial receiver must be rejected');
    assert.ok(
      losers[0].msg.code === 'SESSION_BUSY' || losers[0].msg.code === 'SESSION_ALREADY_CLAIMED',
      `Unexpected loser error code: ${losers[0].msg.code}`,
    );
    await losers[0].ws.waitClose();
    const joined = await sender.nextJson(); // PEER_JOINED
    assert.equal(joined.type, 'PEER_JOINED');

    // Sender atomically claims session with peerId
    const resumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(resumeKey);
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: resumeKey, peerId: joined.peerId });
    const claimed = await sender.nextJson();
    assert.equal(claimed.type, 'CLAIMED');

    // Duplicate CLAIM must be rejected
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: crypto.randomBytes(32).toString('hex'), peerId: joined.peerId });
    const dupClaim = await sender.nextJson();
    assert.equal(dupClaim.type, 'ERROR');
    assert.equal(dupClaim.code, 'SESSION_ALREADY_CLAIMED');

    // New initial receiver after CLAIM must be permanently rejected with SESSION_ALREADY_CLAIMED
    const r3 = await TestWsClient.connect(port);
    await r3.nextJson(); // CHALLENGE
    r3.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    const r3Err = await r3.nextJson();
    assert.equal(r3Err.type, 'ERROR');
    assert.equal(r3Err.code, 'SESSION_ALREADY_CLAIMED');
    await r3.waitClose();

    winners[0].ws.close();
    sender.close();
  });

  // 4. Cross-session injection prevented & non-allowlisted types rejected; valid relay works
  await runTest('4. Cross-session injection prevented, non-allowlisted types rejected, allowlisted relay works', async () => {
    const sessA = await createTestSession();
    const sessB = await createTestSession();

    const senderA = await connectAndAuthSender(sessA.sessionId, sessA.senderToken);
    const senderB = await connectAndAuthSender(sessB.sessionId, sessB.senderToken);

    const recA = await TestWsClient.connect(port);
    await recA.nextJson();
    recA.sendJson({ type: 'AUTH_RECEIVER', sessionId: sessA.sessionId, mode: 'initial' });
    assert.equal((await recA.nextJson()).type, 'AUTH_OK');
    assert.equal((await senderA.nextJson()).type, 'PEER_JOINED');

    const recB = await TestWsClient.connect(port);
    await recB.nextJson();
    recB.sendJson({ type: 'AUTH_RECEIVER', sessionId: sessB.sessionId, mode: 'initial' });
    assert.equal((await recB.nextJson()).type, 'AUTH_OK');
    assert.equal((await senderB.nextJson()).type, 'PEER_JOINED');

    // Cross-session injection attempt: senderA tries targeting sessB
    const injectedSdp = 'v=0\r\no=attacker-sdp-unique-marker 1 1 IN IP4 127.0.0.1\r\n';
    recordSecret(injectedSdp);
    senderA.sendJson({ type: 'OFFER', sessionId: sessB.sessionId, sdp: injectedSdp });
    const crossErr = await senderA.nextJson();
    assert.equal(crossErr.type, 'ERROR');
    assert.equal(crossErr.code, 'CROSS_SESSION_FORBIDDEN');

    // Non-allowlisted message type rejected
    senderA.sendJson({ type: 'EXEC_SHELL', cmd: 'id' });
    const badTypeErr = await senderA.nextJson();
    assert.equal(badTypeErr.type, 'ERROR');
    assert.equal(badTypeErr.code, 'UNSUPPORTED_MESSAGE_TYPE');

    // Valid allowlisted relay within Session A works
    const validSdpOffer = 'v=0\r\no=downdone-offer-secret-sdp-999 42 2 IN IP4 127.0.0.1\r\n';
    const validSdpAnswer = 'v=0\r\no=downdone-answer-secret-sdp-888 43 2 IN IP4 127.0.0.1\r\n';
    const validIce = 'candidate:1 1 UDP 2122252543 192.0.2.1 54321 typ host';
    recordSecret(validSdpOffer);
    recordSecret(validSdpAnswer);
    recordSecret(validIce);

    senderA.sendJson({ type: 'OFFER', sdp: validSdpOffer });
    const gotOffer = await recA.nextJson();
    assert.deepEqual(gotOffer, { type: 'OFFER', sdp: validSdpOffer });

    recA.sendJson({ type: 'ANSWER', sdp: validSdpAnswer });
    const gotAnswer = await senderA.nextJson();
    assert.deepEqual(gotAnswer, { type: 'ANSWER', sdp: validSdpAnswer });

    senderA.sendJson({ type: 'ICE_CANDIDATE', candidate: validIce, sdpMid: '0', sdpMLineIndex: 0 });
    const gotIce = await recA.nextJson();
    assert.deepEqual(gotIce, { type: 'ICE_CANDIDATE', candidate: validIce, sdpMid: '0', sdpMLineIndex: 0 });

    recA.sendJson({ type: 'BYE', reason: 'done' });
    const gotBye = await senderA.nextJson();
    assert.deepEqual(gotBye, { type: 'BYE', reason: 'done' });

    // Confirm Session B received nothing injected
    assert.equal(recB.messages.length, 0, 'Session B receiver must not receive cross-session messages');
    assert.equal(senderB.messages.length, 0, 'Session B sender must not receive cross-session messages');

    recA.close();
    senderA.close();
    recB.close();
    senderB.close();
  });

  // 5. Oversized WS message (>16 KiB) disconnects offender immediately
  await runTest('5. Oversized WS message (>16 KiB) disconnects offender immediately (single & fragmented)', async () => {
    // 5a: Single frame > 16 KiB
    const ws1 = await TestWsClient.connect(port);
    await ws1.nextJson(); // CHALLENGE
    const bigPayload = JSON.stringify({ type: 'OFFER', sdp: 'A'.repeat(17 * 1024) });
    ws1.sendText(bigPayload);
    const close1 = await ws1.waitClose();
    assert.equal(close1.code, 1009, `Expected close code 1009 for oversized frame, got ${close1.code}`);

    // 5b: Fragmented message totaling > 16 KiB (two 9 KiB fragments)
    const ws2 = await TestWsClient.connect(port);
    await ws2.nextJson(); // CHALLENGE
    ws2.sendRawFrame(0x1, Buffer.alloc(9 * 1024, 0x61), { fin: false, masked: true });
    ws2.sendRawFrame(0x0, Buffer.alloc(9 * 1024, 0x62), { fin: true, masked: true });
    const close2 = await ws2.waitClose();
    assert.equal(close2.code, 1009, `Expected close code 1009 for oversized fragmented msg, got ${close2.code}`);

    // 5c: Unmasked client frame rejected with 1002
    const ws3 = await TestWsClient.connect(port);
    await ws3.nextJson(); // CHALLENGE
    ws3.sendRawFrame(0x1, Buffer.from('{"type":"PING"}'), { fin: true, masked: false });
    const close3 = await ws3.waitClose();
    assert.equal(close3.code, 1002, `Expected close code 1002 for unmasked client frame, got ${close3.code}`);
  });

  // 6. Wrong senderToken, wrong resume proof, and replayed resume proof across new challenge nonce
  await runTest('6. Wrong senderToken, wrong resume proof, and replayed resume proof are rejected', async () => {
    const sess = await createTestSession();

    // 6a: Wrong senderToken on REST DELETE
    const badDel = await httpRequest(port, 'DELETE', `/api/v1/sessions/${sess.sessionId}`, {
      headers: { Authorization: 'Bearer wrong-token-value-1234567890' },
    });
    assert.equal(badDel.status, 401);

    // 6b: Wrong senderToken on WS AUTH_SENDER
    const badSender = await TestWsClient.connect(port);
    const chBad = await badSender.nextJson();
    badSender.sendJson({
      type: 'AUTH_SENDER',
      sessionId: sess.sessionId,
      proof: senderProof('wrong-sender-token', chBad.nonce),
    });
    const badSenderErr = await badSender.nextJson();
    assert.equal(badSenderErr.type, 'ERROR');
    assert.equal(badSenderErr.code, 'INVALID_AUTH');
    await badSender.waitClose();

    // Setup claimed + interrupted session for resume proof tests
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);
    const rec1 = await TestWsClient.connect(port);
    await rec1.nextJson();
    rec1.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    assert.equal((await rec1.nextJson()).type, 'AUTH_OK');
    const joined6 = await sender.nextJson();
    assert.equal(joined6.type, 'PEER_JOINED');

    const resumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(resumeKey);
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: resumeKey, peerId: joined6.peerId });
    assert.equal((await sender.nextJson()).type, 'CLAIMED');
    sender.sendJson({ type: 'TRANSFER_STARTED' });
    assert.equal((await sender.nextJson()).type, 'STATE_CHANGED');

    // Receiver disconnects -> interrupted
    rec1.close();
    const disconn = await sender.nextJson();
    assert.equal(disconn.type, 'PEER_DISCONNECTED');
    assert.equal(disconn.state, 'interrupted');

    // 6c: Wrong resume proof
    const badResume = await TestWsClient.connect(port);
    const chWrong = await badResume.nextJson();
    const wrongResumeKey = crypto.randomBytes(32).toString('hex');
    badResume.sendJson({
      type: 'AUTH_RECEIVER',
      sessionId: sess.sessionId,
      mode: 'resume',
      proof: resumeProof(wrongResumeKey, chWrong.nonce),
    });
    const badResumeErr = await badResume.nextJson();
    assert.equal(badResumeErr.type, 'ERROR');
    assert.equal(badResumeErr.code, 'INVALID_AUTH');
    await badResume.waitClose();

    // 6d: Valid resume once to capture a real proof bound to nonce1, then disconnect & replay that exact proof on nonce2
    const goodResume = await TestWsClient.connect(port);
    const ch1 = await goodResume.nextJson();
    recordSecret(ch1.nonce);
    const capturedProof = resumeProof(resumeKey, ch1.nonce);
    recordSecret(capturedProof);
    goodResume.sendJson({
      type: 'AUTH_RECEIVER',
      sessionId: sess.sessionId,
      mode: 'resume',
      proof: capturedProof,
    });
    assert.equal((await goodResume.nextJson()).type, 'AUTH_OK');
    assert.equal((await sender.nextJson()).type, 'PEER_RESUMED');

    goodResume.close();
    const disconn2 = await sender.nextJson();
    assert.equal(disconn2.type, 'PEER_DISCONNECTED');
    assert.equal(disconn2.state, 'interrupted');

    // Replay capturedProof on a NEW WebSocket connection with fresh nonce2 -> MUST fail
    const replayClient = await TestWsClient.connect(port);
    const ch2 = await replayClient.nextJson();
    assert.notEqual(ch2.nonce, ch1.nonce, 'Each WS connection must receive a unique challenge nonce');
    replayClient.sendJson({
      type: 'AUTH_RECEIVER',
      sessionId: sess.sessionId,
      mode: 'resume',
      proof: capturedProof,
    });
    const replayErr = await replayClient.nextJson();
    assert.equal(replayErr.type, 'ERROR');
    assert.equal(replayErr.code, 'INVALID_AUTH');
    await replayClient.waitClose();

    sender.close();
  });

  // 7. Valid resume within window succeeds; resume AFTER resumeWindowMs expires -> SESSION_EXPIRED
  await runTest('7. Valid resume within window succeeds (interrupted -> transferring); expired resume -> SESSION_EXPIRED', async () => {
    const sess = await createTestSession();
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);
    const rec1 = await TestWsClient.connect(port);
    await rec1.nextJson();
    rec1.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    assert.equal((await rec1.nextJson()).type, 'AUTH_OK');
    const joined7 = await sender.nextJson();
    assert.equal(joined7.type, 'PEER_JOINED');

    const resumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(resumeKey);
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: resumeKey, peerId: joined7.peerId });
    assert.equal((await sender.nextJson()).type, 'CLAIMED');
    sender.sendJson({ type: 'TRANSFER_STARTED' });
    assert.equal((await sender.nextJson()).type, 'STATE_CHANGED');

    // Drop receiver -> interrupted
    rec1.close();
    const disc1 = await sender.nextJson();
    assert.equal(disc1.type, 'PEER_DISCONNECTED');
    assert.equal(disc1.state, 'interrupted');

    // Advance virtual clock 5h 59m (still within 6h window)
    virtualNow += 5 * 60 * 60 * 1000 + 59 * 60 * 1000;

    const rec2 = await TestWsClient.connect(port);
    const ch1 = await rec2.nextJson();
    const proof1 = resumeProof(resumeKey, ch1.nonce);
    recordSecret(proof1);
    rec2.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'resume', proof: proof1 });
    const rec2Ok = await rec2.nextJson();
    assert.equal(rec2Ok.type, 'AUTH_OK');
    assert.equal(rec2Ok.state, 'transferring');
    assert.equal((await sender.nextJson()).type, 'PEER_RESUMED');

    // Drop receiver again -> interrupted with fresh 6h window
    rec2.close();
    const disc2 = await sender.nextJson();
    assert.equal(disc2.type, 'PEER_DISCONNECTED');
    assert.equal(disc2.state, 'interrupted');

    // Advance virtual clock 6h + 1s (past resumeWindowMs)
    virtualNow += 6 * 60 * 60 * 1000 + 1000;

    const rec3 = await TestWsClient.connect(port);
    const ch2 = await rec3.nextJson();
    const proof2 = resumeProof(resumeKey, ch2.nonce);
    recordSecret(proof2);
    rec3.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'resume', proof: proof2 });
    const expiredErr = await rec3.nextJson();
    assert.equal(expiredErr.type, 'ERROR');
    assert.equal(expiredErr.code, 'SESSION_EXPIRED');
    await rec3.waitClose();

    // Sender socket should also be closed on expiration
    await sender.waitClose();
  });

  // 8. COMPLETE and DELETE (revoke) are terminal
  await runTest('8. COMPLETE and DELETE (revoke) are terminal — no further initial or resume connections accepted', async () => {
    // 8a: COMPLETE
    const sessComp = await createTestSession();
    const sComp = await connectAndAuthSender(sessComp.sessionId, sessComp.senderToken);
    const rComp = await TestWsClient.connect(port);
    await rComp.nextJson();
    rComp.sendJson({ type: 'AUTH_RECEIVER', sessionId: sessComp.sessionId, mode: 'initial' });
    assert.equal((await rComp.nextJson()).type, 'AUTH_OK');
    const joinedComp = await sComp.nextJson();
    assert.equal(joinedComp.type, 'PEER_JOINED');

    const compResumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(compResumeKey);
    sComp.sendJson({ type: 'CLAIM', resumeAuthKey: compResumeKey, peerId: joinedComp.peerId });
    assert.equal((await sComp.nextJson()).type, 'CLAIMED');

    sComp.sendJson({ type: 'COMPLETE' });
    assert.equal((await sComp.nextJson()).type, 'SESSION_COMPLETED');
    assert.equal((await rComp.nextJson()).type, 'SESSION_COMPLETED');
    await Promise.all([sComp.waitClose(), rComp.waitClose()]);

    // Neither initial nor resume nor sender reconnect accepted after COMPLETE
    for (const attempt of ['initial', 'resume', 'sender']) {
      const ws = await TestWsClient.connect(port);
      const ch = await ws.nextJson();
      if (attempt === 'initial') {
        ws.sendJson({ type: 'AUTH_RECEIVER', sessionId: sessComp.sessionId, mode: 'initial' });
      } else if (attempt === 'resume') {
        ws.sendJson({
          type: 'AUTH_RECEIVER',
          sessionId: sessComp.sessionId,
          mode: 'resume',
          proof: resumeProof(compResumeKey, ch.nonce),
        });
      } else {
        ws.sendJson({
          type: 'AUTH_SENDER',
          sessionId: sessComp.sessionId,
          proof: senderProof(sessComp.senderToken, ch.nonce),
        });
      }
      const err = await ws.nextJson();
      assert.equal(err.type, 'ERROR');
      assert.equal(err.code, 'SESSION_COMPLETED');
      await ws.waitClose();
    }

    // 8b: DELETE /api/v1/sessions/:id (revoke)
    const sessRev = await createTestSession();
    const sRev = await connectAndAuthSender(sessRev.sessionId, sessRev.senderToken);
    const rRev = await TestWsClient.connect(port);
    await rRev.nextJson();
    rRev.sendJson({ type: 'AUTH_RECEIVER', sessionId: sessRev.sessionId, mode: 'initial' });
    assert.equal((await rRev.nextJson()).type, 'AUTH_OK');
    const joinedRev = await sRev.nextJson();
    assert.equal(joinedRev.type, 'PEER_JOINED');

    const revResumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(revResumeKey);
    sRev.sendJson({ type: 'CLAIM', resumeAuthKey: revResumeKey, peerId: joinedRev.peerId });
    assert.equal((await sRev.nextJson()).type, 'CLAIMED');

    const delRes = await httpRequest(port, 'DELETE', `/api/v1/sessions/${sessRev.sessionId}`, {
      headers: { Authorization: `Bearer ${sessRev.senderToken}` },
    });
    assert.equal(delRes.status, 200);
    assert.deepEqual(JSON.parse(delRes.body), { ok: true, state: 'revoked' });

    assert.equal((await sRev.nextJson()).type, 'SESSION_REVOKED');
    assert.equal((await rRev.nextJson()).type, 'SESSION_REVOKED');
    await Promise.all([sRev.waitClose(), rRev.waitClose()]);

    // Neither initial nor resume nor second DELETE accepted after revoke
    for (const mode of ['initial', 'resume']) {
      const ws = await TestWsClient.connect(port);
      const ch = await ws.nextJson();
      ws.sendJson(
        mode === 'initial'
          ? { type: 'AUTH_RECEIVER', sessionId: sessRev.sessionId, mode: 'initial' }
          : {
              type: 'AUTH_RECEIVER',
              sessionId: sessRev.sessionId,
              mode: 'resume',
              proof: resumeProof(revResumeKey, ch.nonce),
            },
      );
      const err = await ws.nextJson();
      assert.equal(err.type, 'ERROR');
      assert.equal(err.code, 'SESSION_REVOKED');
      await ws.waitClose();
    }

    const delAgain = await httpRequest(port, 'DELETE', `/api/v1/sessions/${sessRev.sessionId}`, {
      headers: { Authorization: `Bearer ${sessRev.senderToken}` },
    });
    assert.equal(delAgain.status, 401, 'Auth hashes must be scrubbed on revoke');
  });

  // 9. Failed E2E auth counter (AUTH_REJECTED x5) auto-revokes session
  await runTest('9. AUTH_REJECTED x5 auto-revokes session and blocks further connections', async () => {
    const sess = await createTestSession();
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);

    for (let i = 1; i <= 4; i += 1) {
      sender.sendJson({ type: 'AUTH_REJECTED' });
      const ack = await sender.nextJson();
      assert.equal(ack.type, 'AUTH_REJECTED_ACK');
      assert.equal(ack.failedAttempts, i);
      assert.equal(ack.remainingAttempts, 5 - i);
    }

    // 5th AUTH_REJECTED triggers automatic revocation
    sender.sendJson({ type: 'AUTH_REJECTED' });
    const revNotice = await sender.nextJson();
    assert.equal(revNotice.type, 'SESSION_REVOKED');
    assert.equal(revNotice.reason, 'MAX_AUTH_FAILURES');
    const closeInfo = await sender.waitClose();
    assert.equal(closeInfo.code, 4003);

    // Further receiver attempt rejected with SESSION_REVOKED
    const ws = await TestWsClient.connect(port);
    await ws.nextJson();
    ws.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    const err = await ws.nextJson();
    assert.equal(err.type, 'ERROR');
    assert.equal(err.code, 'SESSION_REVOKED');
    await ws.waitClose();
  });

  // 10. Rate limiter triggers 429 / rejection when threshold exceeded
  await runTest('10. Rate limiter triggers 429 on REST session creation and WS upgrade', async () => {
    const rlLogs = [];
    const rlApp = createSignalingServer({
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      rateLimits: {
        sessionCreate: { windowMs: 60_000, max: 3 },
        rest: { windowMs: 60_000, max: 50 },
        wsConnect: { windowMs: 60_000, max: 2 },
        wsAuth: { windowMs: 60_000, max: 20 },
      },
      logger: (line) => rlLogs.push(line),
    });

    await rlApp.start(0, '127.0.0.1');
    const rlPort = rlApp.address().port;

    try {
      // 3 session creations succeed, 4th returns 429
      for (let i = 0; i < 3; i += 1) {
        const res = await httpRequest(rlPort, 'POST', '/api/v1/sessions');
        assert.equal(res.status, 201);
      }
      const res429 = await httpRequest(rlPort, 'POST', '/api/v1/sessions');
      assert.equal(res429.status, 429);
      assert.equal(JSON.parse(res429.body).error, 'RATE_LIMITED');
      assert.ok(Number(res429.headers['retry-after']) >= 1);

      // 2 WS connects succeed, 3rd returns 429
      const wsA = await TestWsClient.connect(rlPort);
      const wsB = await TestWsClient.connect(rlPort);
      let wsRejected = false;
      try {
        await TestWsClient.connect(rlPort);
      } catch (err) {
        wsRejected = err.statusCode === 429;
      }
      assert.equal(wsRejected, true, '3rd WS connect must be rejected with HTTP 429');

      wsA.close();
      wsB.close();
    } finally {
      await rlApp.stop();
    }
  });

  // 11. Sender reconnect while non-terminal, TRANSFER_INTERRUPTED, idle TTL expiry, and maxSessions cap
  await runTest('11. Sender reconnect, TRANSFER_INTERRUPTED, idle TTL expiry, and maxSessions capacity cap', async () => {
    const sess = await createTestSession();
    const sender1 = await connectAndAuthSender(sess.sessionId, sess.senderToken);
    const rec = await TestWsClient.connect(port);
    await rec.nextJson();
    rec.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    assert.equal((await rec.nextJson()).type, 'AUTH_OK');
    const joined11 = await sender1.nextJson();
    assert.equal(joined11.type, 'PEER_JOINED');

    const rKey = crypto.randomBytes(32).toString('hex');
    recordSecret(rKey);
    sender1.sendJson({ type: 'CLAIM', resumeAuthKey: rKey, peerId: joined11.peerId });
    assert.equal((await sender1.nextJson()).type, 'CLAIMED');

    // Sender disconnects and reconnects with a fresh challenge proof
    sender1.close();
    const peerDisc = await rec.nextJson();
    assert.equal(peerDisc.type, 'PEER_DISCONNECTED');
    assert.equal(peerDisc.role, 'sender');

    const sender2 = await connectAndAuthSender(sess.sessionId, sess.senderToken);
    const peerConn = await sender2.nextJson();
    assert.equal(peerConn.type, 'PEER_CONNECTED');

    // Sender explicitly marks transfer interrupted -> closes receiver, allows resume
    sender2.sendJson({ type: 'TRANSFER_INTERRUPTED' });
    const stateMsg = await sender2.nextJson();
    assert.equal(stateMsg.type, 'STATE_CHANGED');
    assert.equal(stateMsg.state, 'interrupted');
    await rec.waitClose();

    sender2.close();

    // Idle TTL expiration on unclaimed session
    const idleSess = await createTestSession();
    virtualNow += 24 * 60 * 60 * 1000 + 1000;
    const lateSender = await TestWsClient.connect(port);
    const lateCh = await lateSender.nextJson();
    lateSender.sendJson({
      type: 'AUTH_SENDER',
      sessionId: idleSess.sessionId,
      proof: senderProof(idleSess.senderToken, lateCh.nonce),
    });
    const lateErr = await lateSender.nextJson();
    assert.equal(lateErr.type, 'ERROR');
    assert.equal(lateErr.code, 'SESSION_EXPIRED');
    await lateSender.waitClose();

    // maxSessions capacity cap
    const capApp = createSignalingServer({
      maxSessions: 2,
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      logger: () => {},
    });
    await capApp.start(0, '127.0.0.1');
    const capPort = capApp.address().port;
    try {
      assert.equal((await httpRequest(capPort, 'POST', '/api/v1/sessions')).status, 201);
      assert.equal((await httpRequest(capPort, 'POST', '/api/v1/sessions')).status, 201);
      assert.equal(capApp.sessionStore.activeSessionCount(), 2);
      const capRes = await httpRequest(capPort, 'POST', '/api/v1/sessions');
      assert.equal(capRes.status, 503);
      assert.equal(JSON.parse(capRes.body).error, 'CAPACITY_EXCEEDED');
    } finally {
      await capApp.stop();
    }
  });

  // 12. Zero-byte continuation frame flood (>64 fragments -> 1009), 64-bit MSB -> 1002, reserved close code -> 1000
  await runTest('12. Zero-byte continuation frame flood (>64 -> 1009), 64-bit MSB (1002), reserved close code sanitized', async () => {
    // 12a: 65 zero-byte fragments (1 text + 64 continuations -> exceeds maxFragments=64)
    const wsFlood = await TestWsClient.connect(port);
    await wsFlood.nextJson(); // CHALLENGE
    wsFlood.sendRawFrame(0x1, Buffer.alloc(0), { fin: false, masked: true });
    for (let i = 0; i < 64; i += 1) {
      if (wsFlood.closed) break;
      wsFlood.sendRawFrame(0x0, Buffer.alloc(0), { fin: false, masked: true });
    }
    const floodClose = await wsFlood.waitClose();
    assert.equal(floodClose.code, 1009, `Expected 1009 for >64 continuation fragments, got ${floodClose.code}`);

    // 12b: 64-bit extended length with MSB=1 must fail with 1002 (RFC 6455 §5.2)
    const wsMsb = await TestWsClient.connect(port);
    await wsMsb.nextJson(); // CHALLENGE
    const msbFrame = Buffer.from([
      0x81, // FIN + text
      0xff, // MASK + len=127
      0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, // MSB=1
      0x11, 0x22, 0x33, 0x44, // mask
      0x00,
    ]);
    wsMsb.socket.write(msbFrame);
    const msbClose = await wsMsb.waitClose();
    assert.equal(msbClose.code, 1002, `Expected 1002 for 64-bit length MSB=1, got ${msbClose.code}`);

    // 12c: Client sending reserved close code (1005) must NOT be echoed back as 1005 (normalized to 1000)
    const wsResv = await TestWsClient.connect(port);
    await wsResv.nextJson(); // CHALLENGE
    const closePayload = Buffer.alloc(2);
    closePayload.writeUInt16BE(1005, 0);
    wsResv.sendRawFrame(0x8, closePayload, { fin: true, masked: true });
    const resvClose = await wsResv.waitClose();
    assert.equal(resvClose.code, 1000, `Expected sanitized close code 1000, got ${resvClose.code}`);
  });

  // 13. Receiver-swap TOCTOU: CLAIM with stale peerId rejected with PEER_MISMATCH
  await runTest('13. Receiver-swap TOCTOU prevented: CLAIM with stale peerId rejected (PEER_MISMATCH)', async () => {
    const sess = await createTestSession();
    const sender = await connectAndAuthSender(sess.sessionId, sess.senderToken);

    // Receiver 1 connects
    const rec1 = await TestWsClient.connect(port);
    await rec1.nextJson();
    rec1.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    assert.equal((await rec1.nextJson()).type, 'AUTH_OK');
    const joined1 = await sender.nextJson();
    assert.equal(joined1.type, 'PEER_JOINED');
    const stalePeerId = joined1.peerId;

    // Receiver 1 disconnects and Receiver 2 takes the slot before sender sends CLAIM
    rec1.close();
    const disc = await sender.nextJson();
    assert.equal(disc.type, 'PEER_DISCONNECTED');
    assert.equal(disc.state, 'created');

    const rec2 = await TestWsClient.connect(port);
    await rec2.nextJson();
    rec2.sendJson({ type: 'AUTH_RECEIVER', sessionId: sess.sessionId, mode: 'initial' });
    assert.equal((await rec2.nextJson()).type, 'AUTH_OK');
    const joined2 = await sender.nextJson();
    assert.equal(joined2.type, 'PEER_JOINED');
    assert.notEqual(joined2.peerId, stalePeerId);

    // Sender attempts CLAIM using stalePeerId -> MUST be rejected with PEER_MISMATCH
    const resumeKey = crypto.randomBytes(32).toString('hex');
    recordSecret(resumeKey);
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: resumeKey, peerId: stalePeerId });
    const mismatchErr = await sender.nextJson();
    assert.equal(mismatchErr.type, 'ERROR');
    assert.equal(mismatchErr.code, 'PEER_MISMATCH');

    // Sender claiming with current peerId succeeds
    sender.sendJson({ type: 'CLAIM', resumeAuthKey: resumeKey, peerId: joined2.peerId });
    const claimed = await sender.nextJson();
    assert.equal(claimed.type, 'CLAIMED');

    rec2.close();
    sender.close();
  });

  // 14. Tombstone FIFO cap + maxLifetimeMs absolute expiry across transferring state
  await runTest('14. Hard tombstone cap FIFO eviction and maxLifetimeMs expiry on active transferring session', async () => {
    let tNow = Date.now();
    const lifeApp = createSignalingServer({
      now: () => tNow,
      maxSessions: 5,
      maxTombstones: 3,
      idleTTLMs: 24 * 60 * 60 * 1000,
      resumeWindowMs: 6 * 60 * 60 * 1000,
      maxLifetimeMs: 48 * 60 * 60 * 1000,
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      logger: () => {},
    });
    await lifeApp.start(0, '127.0.0.1');
    const lifePort = lifeApp.address().port;

    try {
      // Create & revoke 5 sessions -> tombstone count must stay capped at 3 (FIFO)
      const createdIds = [];
      for (let i = 0; i < 5; i += 1) {
        const res = await httpRequest(lifePort, 'POST', '/api/v1/sessions');
        assert.equal(res.status, 201);
        const s = JSON.parse(res.body);
        createdIds.push(s.sessionId);
        const del = await httpRequest(lifePort, 'DELETE', `/api/v1/sessions/${s.sessionId}`, {
          headers: { Authorization: `Bearer ${s.senderToken}` },
        });
        assert.equal(del.status, 200);
      }
      assert.equal(lifeApp.sessionStore.activeSessionCount(), 0);
      assert.equal(lifeApp.sessionStore.tombstoneCount(), 3);
      assert.equal(lifeApp.sessionStore.sessions.size, 3);
      // Oldest 2 evicted, newest 3 retained
      assert.equal(lifeApp.sessionStore.sessions.has(createdIds[0]), false);
      assert.equal(lifeApp.sessionStore.sessions.has(createdIds[1]), false);
      assert.equal(lifeApp.sessionStore.sessions.has(createdIds[4]), true);

      // Active transferring session MUST expire once maxLifetimeMs (48h) elapses
      const activeRes = await httpRequest(lifePort, 'POST', '/api/v1/sessions');
      const activeSess = JSON.parse(activeRes.body);
      const sWs = await TestWsClient.connect(lifePort);
      const sCh = await sWs.nextJson();
      sWs.sendJson({
        type: 'AUTH_SENDER',
        sessionId: activeSess.sessionId,
        proof: senderProof(activeSess.senderToken, sCh.nonce),
      });
      assert.equal((await sWs.nextJson()).type, 'AUTH_OK');

      const rWs = await TestWsClient.connect(lifePort);
      await rWs.nextJson();
      rWs.sendJson({ type: 'AUTH_RECEIVER', sessionId: activeSess.sessionId, mode: 'initial' });
      assert.equal((await rWs.nextJson()).type, 'AUTH_OK');
      const pj = await sWs.nextJson();
      sWs.sendJson({ type: 'CLAIM', resumeAuthKey: crypto.randomBytes(32).toString('hex'), peerId: pj.peerId });
      assert.equal((await sWs.nextJson()).type, 'CLAIMED');
      sWs.sendJson({ type: 'TRANSFER_STARTED' });
      assert.equal((await sWs.nextJson()).type, 'STATE_CHANGED');
      assert.equal(lifeApp.sessionStore.activeSessionCount(), 1);

      // Advance clock past 48h ceiling while session is actively transferring
      tNow += 48 * 60 * 60 * 1000 + 1000;
      const swept = lifeApp.sessionStore.sweep(tNow);
      assert.equal(swept.expiredCount, 1);
      assert.equal(lifeApp.sessionStore.activeSessionCount(), 0);

      const sExp = await sWs.nextJson();
      const rExp = await rWs.nextJson();
      assert.equal(sExp.type, 'SESSION_EXPIRED');
      assert.equal(sExp.reason, 'MAX_LIFETIME_EXCEEDED');
      assert.equal(rExp.type, 'SESSION_EXPIRED');
      await Promise.all([sWs.waitClose(), rWs.waitClose()]);
    } finally {
      await lifeApp.stop();
    }
  });

  // 15. Post-auth WS message rate limit (4029), clean HTTP 413 on oversized Content-Length, rightmost XFF
  await runTest('15. Post-auth WS rate limit (4029), clean HTTP 413 on oversized Content-Length, rightmost XFF', async () => {
    // 15a: Verify rightmost X-Forwarded-For extraction when trustProxy=true
    const spoofedReq = {
      socket: { remoteAddress: '127.0.0.1' },
      headers: { 'x-forwarded-for': '1.2.3.4, 5.6.7.8, 198.51.100.42' },
    };
    assert.equal(extractClientIp(spoofedReq, { trustProxy: true }), '198.51.100.42');
    assert.equal(extractClientIp(spoofedReq, { trustProxy: false }), '127.0.0.1');

    // 15b: Clean HTTP 413 with Connection: close on oversized Content-Length
    const bigBody = JSON.stringify({ pad: 'X'.repeat(2048) });
    const res413 = await httpRequest(port, 'POST', '/api/v1/sessions', {
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': String(Buffer.byteLength(bigBody)),
      },
      body: bigBody,
    });
    assert.equal(res413.status, 413);
    assert.equal(JSON.parse(res413.body).error, 'PAYLOAD_TOO_LARGE');
    assert.equal(String(res413.headers.connection || '').toLowerCase(), 'close');

    // 15c: Post-auth WS per-connection message rate limit (4029 RATE_LIMITED)
    const msgRlApp = createSignalingServer({
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      wsMessageRateLimit: { windowMs: 10_000, max: 3 },
      logger: () => {},
    });
    await msgRlApp.start(0, '127.0.0.1');
    const msgRlPort = msgRlApp.address().port;

    try {
      const sRes = await httpRequest(msgRlPort, 'POST', '/api/v1/sessions');
      const sData = JSON.parse(sRes.body);
      const ws = await TestWsClient.connect(msgRlPort);
      const ch = await ws.nextJson();
      ws.sendJson({
        type: 'AUTH_SENDER',
        sessionId: sData.sessionId,
        proof: senderProof(sData.senderToken, ch.nonce),
      });
      assert.equal((await ws.nextJson()).type, 'AUTH_OK');

      // 3 post-auth messages allowed, 4th triggers 4029 RATE_LIMITED
      for (let i = 0; i < 3; i += 1) {
        ws.sendJson({ type: 'BYE' });
        const err = await ws.nextJson();
        assert.equal(err.type, 'ERROR');
        assert.equal(err.code, 'PEER_NOT_CONNECTED');
      }
      ws.sendJson({ type: 'BYE' });
      const rlErr = await ws.nextJson();
      assert.equal(rlErr.type, 'ERROR');
      assert.equal(rlErr.code, 'RATE_LIMITED');
      const closeInfo = await ws.waitClose();
      assert.equal(closeInfo.code, 4029);
    } finally {
      await msgRlApp.stop();
    }
  });

  // 16. Server-initiated close() genuinely force-destroys half-open peer socket after closeDestroyMs
  await runTest('16. Server-initiated close() force-destroys half-open TCP peer after timeout', async () => {
    const hoApp = createSignalingServer({
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      closeDestroyMs: 120,
      logger: () => {},
    });
    await hoApp.start(0, '127.0.0.1');
    const hoPort = hoApp.address().port;

    try {
      let serverConn = null;
      hoApp.wsServer.once('connection', (conn) => {
        serverConn = conn;
      });

      // Raw TCP client with allowHalfOpen=true that refuses to send FIN when server closes
      const rawSocket = await new Promise((resolve, reject) => {
        const key = crypto.randomBytes(16).toString('base64');
        const sock = net.createConnection({ host: '127.0.0.1', port: hoPort, allowHalfOpen: true }, () => {
          sock.write(
            [
              'GET /ws/v1/signal HTTP/1.1',
              `Host: 127.0.0.1:${hoPort}`,
              'Upgrade: websocket',
              'Connection: Upgrade',
              `Sec-WebSocket-Key: ${key}`,
              'Sec-WebSocket-Version: 13',
              '',
              '',
            ].join('\r\n'),
          );
        });
        let head = Buffer.alloc(0);
        const onData = (chunk) => {
          head = Buffer.concat([head, chunk]);
          if (head.includes('\r\n\r\n')) {
            sock.removeListener('data', onData);
            sock.resume();
            resolve(sock);
          }
        };
        sock.on('data', onData);
        sock.once('error', reject);
      });

      assert.ok(serverConn, 'Server WebSocketConnection should be registered');
      assert.equal(serverConn.socket.destroyed, false);

      const serverSocketClosed = new Promise((resolve) => {
        serverConn.socket.once('close', resolve);
      });

      const startedAt = Date.now();
      // Server initiates close; half-open client NEVER sends Close frame or TCP FIN
      serverConn.close(4003, 'FORCE_CLOSE_TEST');

      // Wait for underlying server socket to be genuinely force-destroyed by _destroyTimer
      await Promise.race([
        serverSocketClosed,
        new Promise((_, reject) =>
          setTimeout(() => reject(new Error('Half-open server socket was NOT force-destroyed!')), 1500),
        ),
      ]);
      const elapsed = Date.now() - startedAt;
      assert.equal(serverConn.socket.destroyed, true, 'Server TCP socket must be destroyed');
      assert.ok(elapsed >= 80, `Expected force-destroy timer (~120ms), got ${elapsed}ms`);

      rawSocket.destroy();
    } finally {
      await hoApp.stop();
    }
  });

  await runTest('Protected initial receiver proves possession before taking the slot', async () => {
    const secret = crypto.randomBytes(32);
    const key = crypto.createHash('sha256').update('downdone-p2p-v1-signal-initial').update(secret).digest('hex');
    recordSecret(key);
    const { sessionId, senderToken, initialReceiverAuth } = await createTestSession({ initialReceiverKey: key });
    assert.equal(initialReceiverAuth, true);
    const sender = await connectAndAuthSender(sessionId, senderToken);
    const rejected = await TestWsClient.connect(port);
    await rejected.nextJson();
    rejected.sendJson({ type: 'AUTH_RECEIVER', mode: 'initial', sessionId });
    assert.equal((await rejected.nextJson()).code, 'INVALID_AUTH');

    const receiver = await TestWsClient.connect(port);
    const { nonce } = await receiver.nextJson();
    const proof = await computeSignalingInitialProof(secret, nonce);
    recordSecret(proof);
    receiver.sendJson({ type: 'AUTH_RECEIVER', mode: 'initial', sessionId, proof });
    assert.equal((await receiver.nextJson()).type, 'AUTH_OK');
    assert.equal((await sender.nextJson()).type, 'PEER_JOINED');
    virtualNow += 60_001;
    app.sessionStore.sweep();
    assert.equal((await receiver.nextJson()).code, 'HANDSHAKE_TIMEOUT');
    assert.equal((await sender.nextJson()).type, 'PEER_DISCONNECTED');
    receiver.close();
    rejected.close();
    sender.close();
  });

  await runTest('Pending sessions expire and release their per-IP quota', () => {
    let now = 10_000;
    const store = new SessionStore({ maxSessionsPerIp: 1, pendingTTLMs: 100, now: () => now });
    const first = store.createSession({ clientIp: '192.0.2.1' });
    assert.equal(first.ok, true);
    assert.equal(store.createSession({ clientIp: '192.0.2.1' }).code, 'SESSION_QUOTA_EXCEEDED');
    const second = store.createSession({ clientIp: '192.0.2.2' });
    assert.equal(second.ok, true);
    const { sessionId, senderToken } = second.response;
    const socket = { close() {}, sendJson() {} };
    assert.equal(store.authenticateSender(sessionId, 'challenge', senderProof(senderToken, 'challenge'), socket).ok, true);
    now += 100;
    assert.equal(store.sweep().expiredCount, 1);
    assert.equal(store.createSession({ clientIp: '192.0.2.1' }).ok, true);
    assert.equal(store.createSession({ clientIp: '192.0.2.2' }).code, 'SESSION_QUOTA_EXCEEDED');
    store.shutdown();
  });

  await runTest('Windows app can create and revoke sessions from its WebView2 origin', async () => {
    const origin = 'http://tauri.localhost';
    const createPath = '/api/v1/sessions';
    const preflight = (path, method, header, requestOrigin = origin) =>
      httpRequest(port, 'OPTIONS', path, {
        headers: {
          Origin: requestOrigin,
          'Access-Control-Request-Method': method,
          'Access-Control-Request-Headers': header,
        },
      });

    const allowed = await preflight(createPath, 'POST', 'content-type');
    assert.equal(allowed.status, 204);
    assert.equal(allowed.headers['access-control-allow-origin'], origin);
    assert.equal(allowed.headers['access-control-allow-methods'], 'POST');
    assert.equal(allowed.headers['access-control-allow-headers'], 'Content-Type');
    assert.equal(allowed.headers.vary, 'Origin');
    const otherOrigin = await preflight(createPath, 'POST', 'content-type', 'https://example.org');
    assert.equal(otherOrigin.status, 405);
    assert.equal(otherOrigin.headers['access-control-allow-origin'], undefined);

    const created = await httpRequest(port, 'POST', createPath, {
      headers: { Origin: origin, 'Content-Type': 'application/json' },
      body: '{}',
    });
    assert.equal(created.status, 201);
    assert.equal(created.headers['access-control-allow-origin'], origin);
    const { sessionId, senderToken } = JSON.parse(created.body);
    const revokePath = createPath + '/' + sessionId;
    const revokePreflight = await preflight(revokePath, 'DELETE', 'authorization');
    assert.equal(revokePreflight.status, 204);
    assert.equal(revokePreflight.headers['access-control-allow-methods'], 'DELETE');
    assert.equal(revokePreflight.headers['access-control-allow-headers'], 'Authorization');
    const revoked = await httpRequest(port, 'DELETE', revokePath, {
      headers: { Origin: origin, Authorization: 'Bearer ' + senderToken },
    });
    assert.equal(revoked.status, 200);
    assert.equal(revoked.headers['access-control-allow-origin'], origin);
  });

  // 17. Captured server logs contain ZERO occurrences of senderToken, resumeAuthKey, proof, nonce, or SDP text
  await runTest('17. Captured server logs contain ZERO occurrences of secrets, proofs, or SDP text', async () => {
    assert.ok(capturedLogs.length > 0, 'Expected structured logs to be captured');
    assert.ok(sensitiveValues.size >= 15, `Expected many tracked secrets, got ${sensitiveValues.size}`);

    const joinedLogs = capturedLogs.join('\n');
    for (const secret of sensitiveValues) {
      assert.equal(
        joinedLogs.includes(secret),
        false,
        `Secret/SDP leaked into server logs! (length=${secret.length})`,
      );
    }

    // Also verify every log line is valid structured JSON without forbidden keys
    for (const line of capturedLogs) {
      const parsed = JSON.parse(line);
      assert.equal(typeof parsed.ts, 'string');
      assert.equal(typeof parsed.level, 'string');
      assert.equal(typeof parsed.event, 'string');
      for (const forbidden of ['senderToken', 'resumeAuthKey', 'proof', 'nonce', 'sdp', 'candidate']) {
        assert.equal(forbidden in parsed, false, `Forbidden key "${forbidden}" present in log entry`);
      }
    }
  });

  // 18. RFC 5389 STUN-only UDP responder returns XOR-MAPPED-ADDRESS and ignores malformed packets
  await runTest('18. RFC 5389 STUN-only responder returns XOR-MAPPED-ADDRESS', async () => {
    const stun = createStunServer();
    const stunAddr = await stun.start(0, '127.0.0.1');
    const client = dgram.createSocket('udp4');
    try {
      await new Promise((resolve) => client.bind(0, '127.0.0.1', resolve));
      const clientPort = client.address().port;

      const txId = crypto.randomBytes(12);
      const req = Buffer.alloc(20);
      req.writeUInt16BE(0x0001, 0); // Binding Request
      req.writeUInt16BE(0, 2);
      req.writeUInt32BE(0x2112a442, 4); // Magic cookie
      txId.copy(req, 8);

      const reply = await new Promise((resolve, reject) => {
        const t = setTimeout(() => reject(new Error('STUN timeout')), 2000);
        client.once('message', (msg) => {
          clearTimeout(t);
          resolve(msg);
        });
        client.send(req, stunAddr.port, '127.0.0.1');
      });

      assert.equal(reply.length, 32);
      assert.equal(reply.readUInt16BE(0), 0x0101); // Binding Success
      assert.equal(reply.readUInt16BE(2), 12);
      assert.equal(reply.readUInt32BE(4), 0x2112a442);
      assert.deepEqual(reply.subarray(8, 20), txId);
      assert.equal(reply.readUInt16BE(20), 0x0020); // XOR-MAPPED-ADDRESS
      assert.equal(reply.readUInt16BE(22), 8);
      assert.equal(reply[25], 0x01); // IPv4
      assert.equal(reply.readUInt16BE(26) ^ 0x2112, clientPort);
      const ipBytes = Buffer.from([
        reply[28] ^ 0x21,
        reply[29] ^ 0x12,
        reply[30] ^ 0xa4,
        reply[31] ^ 0x42,
      ]);
      assert.equal(ipBytes.join('.'), '127.0.0.1');
    } finally {
      await new Promise((resolve) => client.close(resolve));
      await stun.stop();
    }
  });

  await runTest('19. Custom durationHours (null=unlimited, N hours, invalid rejected)', async () => {
    const t0 = Date.now();
    let fakeNow = t0;
    const customApp = createSignalingServer({
      now: () => fakeNow,
      pingIntervalMs: 0,
      sweepIntervalMs: 0,
      logger: () => {},
    });
    await customApp.start(0, '127.0.0.1');
    const customPort = customApp.address().port;
    try {
      // Invalid durationHours -> 400 INVALID_DURATION_HOURS
      for (const bad of [0, -5, 1.5, 'abc', 100_000]) {
        const badRes = await httpRequest(customPort, 'POST', '/api/v1/sessions', {
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ durationHours: bad }),
        });
        assert.equal(badRes.status, 400, `Expected 400 for durationHours=${JSON.stringify(bad)}`);
        assert.equal(JSON.parse(badRes.body).error, 'INVALID_DURATION_HOURS');
      }

      // Unlimited session (durationHours: null) survives > 10 days until sender revokes
      const unlimRes = await httpRequest(customPort, 'POST', '/api/v1/sessions', {
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ durationHours: null }),
      });
      assert.equal(unlimRes.status, 201);
      const unlim = JSON.parse(unlimRes.body);
      assert.equal(unlim.unlimited, true);
      assert.equal(unlim.idleExpiresAt, null);
      assert.equal(unlim.resumeWindowSeconds, null);

      const sUnlim = await TestWsClient.connect(customPort);
      const chS = await sUnlim.nextJson();
      sUnlim.sendJson({ type: 'AUTH_SENDER', sessionId: unlim.sessionId, proof: senderProof(unlim.senderToken, chS.nonce) });
      const okS = await sUnlim.nextJson();
      assert.equal(okS.role, 'sender');

      const r1 = await TestWsClient.connect(customPort);
      await r1.nextJson();
      r1.sendJson({ type: 'AUTH_RECEIVER', sessionId: unlim.sessionId, mode: 'initial' });
      await r1.nextJson();
      const joined = await sUnlim.nextJson();
      const rKey = crypto.randomBytes(32).toString('hex');
      sUnlim.sendJson({ type: 'CLAIM', resumeAuthKey: rKey, peerId: joined.peerId });
      await sUnlim.nextJson();
      r1.close();
      await sUnlim.nextJson();

      // Advance clock 10 days — unlimited session MUST still resume
      fakeNow += 10 * 24 * 60 * 60 * 1000;
      const r2 = await TestWsClient.connect(customPort);
      const chR2 = await r2.nextJson();
      r2.sendJson({
        type: 'AUTH_RECEIVER',
        sessionId: unlim.sessionId,
        mode: 'resume',
        proof: resumeProof(rKey, chR2.nonce),
      });
      const okR2 = await r2.nextJson();
      assert.equal(okR2.role, 'receiver');
      r2.close();
      sUnlim.close();

      // Custom 72h session survives 48h, expires at 72h
      fakeNow = t0;
      const c72Res = await httpRequest(customPort, 'POST', '/api/v1/sessions', {
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ durationHours: 72 }),
      });
      assert.equal(c72Res.status, 201);
      const c72 = JSON.parse(c72Res.body);
      assert.equal(c72.unlimited, false);
      assert.equal(c72.resumeWindowSeconds, 72 * 3600);

      const s72 = await TestWsClient.connect(customPort);
      const ch72 = await s72.nextJson();
      s72.sendJson({ type: 'AUTH_SENDER', sessionId: c72.sessionId, proof: senderProof(c72.senderToken, ch72.nonce) });
      await s72.nextJson();

      fakeNow = t0 + 50 * 3600 * 1000;
      const s72b = await TestWsClient.connect(customPort);
      const ch72b = await s72b.nextJson();
      s72b.sendJson({ type: 'AUTH_SENDER', sessionId: c72.sessionId, proof: senderProof(c72.senderToken, ch72b.nonce) });
      const ok72b = await s72b.nextJson();
      assert.equal(ok72b.role, 'sender');
      s72b.close();

      fakeNow = t0 + 73 * 3600 * 1000;
      const s72c = await TestWsClient.connect(customPort);
      const ch72c = await s72c.nextJson();
      s72c.sendJson({ type: 'AUTH_SENDER', sessionId: c72.sessionId, proof: senderProof(c72.senderToken, ch72c.nonce) });
      const err72c = await s72c.nextJson();
      assert.equal(err72c.code, 'SESSION_EXPIRED');
      s72c.close();
      s72.close();
    } finally {
      await customApp.stop();
    }
  });
} finally {
  await app.stop();
}

console.log(`\nStage 11B Verification Summary: ${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
