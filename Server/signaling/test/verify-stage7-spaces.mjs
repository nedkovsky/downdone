import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createSignalingServer } from '../src/server.mjs';
import { sha256Buffer } from '../src/session-store.mjs';
import {
  computeGuestBoardBounds,
  computeGuestSelectionSummary,
  filterGuestCatalogItems,
  isSafeWebLinkUrl,
  isStunOnlyIceConfig,
  parseSpaceInviteLocation,
  renderSafeNoteText,
} from '../public/assets/space-app.js';

class SpaceWsClient {
  constructor(socket, initialBuf) {
    this.socket = socket;
    this.messages = [];
    this.waiters = [];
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

  static connect(port, wsPath = '/ws/v1/spaces', host = '127.0.0.1') {
    return new Promise((resolve, reject) => {
      const key = crypto.randomBytes(16).toString('base64');
      const socket = net.createConnection({ host, port }, () => {
        const req = [
          `GET ${wsPath} HTTP/1.1`,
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
        const statusCode = Number.parseInt(/^HTTP\/1\.1\s+(\d+)/.exec(statusLine)?.[1] ?? '0', 10);
        if (statusCode !== 101) {
          socket.destroy();
          const err = new Error(`WS upgrade failed: ${statusCode}`);
          err.statusCode = statusCode;
          reject(err);
          return;
        }
        resolve(new SpaceWsClient(socket, rest));
      };
      socket.on('data', onData);
      socket.once('error', reject);
    });
  }

  sendJson(obj) {
    const payload = Buffer.from(JSON.stringify(obj), 'utf8');
    const len = payload.length;
    const header =
      len < 126
        ? Buffer.from([0x81, 0x80 | len])
        : Buffer.from([0x81, 0x80 | 126, (len >> 8) & 0xff, len & 0xff]);
    const mask = crypto.randomBytes(4);
    const masked = Buffer.allocUnsafe(len);
    for (let i = 0; i < len; i += 1) {
      masked[i] = payload[i] ^ mask[i & 3];
    }
    this.socket.write(Buffer.concat([header, mask, masked]));
  }

  nextMessage(timeoutMs = 2500, label = '') {
    if (this.messages.length > 0) {
      return Promise.resolve(this.messages.shift());
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiters = this.waiters.filter((w) => w.resolve !== resolve);
        reject(new Error(`Timed out waiting for WS message${label ? ` (${label})` : ''}`));
      }, timeoutMs);
      this.waiters.push({
        resolve: (msg) => {
          clearTimeout(timer);
          resolve(msg);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      });
    });
  }

  waitClose(timeoutMs = 2500) {
    if (this.closed) return Promise.resolve(this.closeInfo);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('Timed out waiting for WS close')), timeoutMs);
      this.closeWaiters.push((info) => {
        clearTimeout(timer);
        resolve(info);
      });
    });
  }

  close() {
    this.socket.end();
  }

  _onClose(code, reason) {
    if (this.closed) return;
    this.closed = true;
    this.closeInfo = { code, reason };
    while (this.closeWaiters.length > 0) {
      this.closeWaiters.shift()(this.closeInfo);
    }
    while (this.waiters.length > 0) {
      this.waiters.shift().reject(new Error('Socket closed'));
    }
  }

  _onData(chunk) {
    this._buf = Buffer.concat([this._buf, chunk]);
    while (this._buf.length >= 2) {
      const b0 = this._buf[0];
      const b1 = this._buf[1];
      const opcode = b0 & 0x0f;
      let offset = 2;
      let len = b1 & 0x7f;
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
      if (opcode === 0x8) {
        const code = payload.length >= 2 ? payload.readUInt16BE(0) : 1005;
        const reason = payload.length > 2 ? payload.subarray(2).toString('utf8') : '';
        this.closeInfo = { code, reason };
        this.closed = true;
        this.socket.destroy();
        while (this.closeWaiters.length > 0) {
          this.closeWaiters.shift()(this.closeInfo);
        }
        return;
      }
      if (opcode === 0x1) {
        const msg = JSON.parse(payload.toString('utf8'));
        if (this.waiters.length > 0) {
          this.waiters.shift().resolve(msg);
        } else {
          this.messages.push(msg);
        }
      }
    }
  }
}

function httpRequest(port, method, reqPath, { headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { host: '127.0.0.1', port, method, path: reqPath, headers },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve({ status: res.statusCode, headers: res.headers, text });
        });
      },
    );
    req.on('error', reject);
    if (body !== undefined) {
      req.write(typeof body === 'string' ? body : JSON.stringify(body));
    }
    req.end();
  });
}

function makeHostProof(hostToken, spaceId, nonce) {
  return crypto
    .createHmac('sha256', sha256Buffer(hostToken))
    .update(`dd-space-host-v1:${spaceId}:${nonce}`, 'utf8')
    .digest('hex');
}

async function main() {
  const logs = [];
  let fakeNow = 1_765_700_000_000;
  const srv = createSignalingServer({
    now: () => fakeNow,
    sweepIntervalMs: 0,
    rateLimits: {
      spaceJoin: { windowMs: 60_000, max: 3 },
      spaceCreate: { windowMs: 60_000, max: 20 },
      wsConnect: { windowMs: 60_000, max: 100 },
      wsAuth: { windowMs: 60_000, max: 100 },
    },
    logger: (line) => logs.push(line),
  });

  const addr = await srv.start(0, '127.0.0.1');
  const port = addr.port;
  const fakePubOrg = crypto.randomBytes(65).toString('base64url');
  const fakePub1 = crypto.randomBytes(65).toString('base64url');
  const fakePub2 = crypto.randomBytes(65).toString('base64url');
  const fakePub3 = crypto.randomBytes(65).toString('base64url');

  try {
    // 1. Invite link fragment parser check (secret kept strictly in #fragment)
    const validSecret = crypto.randomBytes(32).toString('base64url');
    const parsedOk = parseSpaceInviteLocation('/space/space-room-001', '?i=inv-001', `#${validSecret}`);
    assert.equal(parsedOk.ok, true);
    assert.equal(parsedOk.spaceId, 'space-room-001');
    assert.equal(parsedOk.inviteId, 'inv-001');
    assert.equal(parsedOk.secretB64, validSecret);

    assert.equal(parseSpaceInviteLocation('/space/space-room-001', '?i=inv-001&secret=leak', `#${validSecret}`).ok, false);
    assert.equal(parseSpaceInviteLocation('/space/space-room-001', '?i=inv-001', '').ok, false);
    console.log('PASS  1. Guest space link parser strictly enforces fragment secret & rejects query secret');

    // 2. Capabilities header, strict CSP on /space/:id, and zero inline script/style
    const health = await httpRequest(port, 'GET', '/healthz');
    assert.equal(health.status, 200);
    assert.ok(String(health.headers['x-downdone-capabilities']).includes('spaces-v1'));

    const page = await httpRequest(port, 'GET', '/space/space-room-001');
    assert.equal(page.status, 200);
    assert.match(page.headers['content-security-policy'], /script-src 'self'/);
    assert.match(page.headers['referrer-policy'], /no-referrer/);
    const cursorModule = await httpRequest(port, 'GET', '/assets/space-cursor.js');
    assert.equal(cursorModule.status, 200);
    assert.match(cursorModule.headers['content-type'], /javascript/);
    const canvasModule = await httpRequest(port, 'GET', '/assets/space-canvas-commands.js');
    assert.equal(canvasModule.status, 200);
    assert.match(canvasModule.headers['content-type'], /javascript/);
    assert.match(canvasModule.text, /export function createSpaceCanvasCommands/);
    const dragModule = await httpRequest(port, 'GET', '/assets/space-drag.js');
    assert.equal(dragModule.status, 200);
    assert.match(dragModule.headers['content-type'], /javascript/);
    assert.match(dragModule.text, /export function createDragGuest/);
    const catalogModule = await httpRequest(port, 'GET', '/assets/space-catalog.js');
    assert.equal(catalogModule.status, 200);
    assert.match(catalogModule.headers['content-type'], /javascript/);
    assert.match(catalogModule.text, /export function createCatalogReader/);

    const spaceHtmlPath = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../public/space.html');
    const spaceHtmlRaw = fs.readFileSync(spaceHtmlPath, 'utf8');
    assert.equal(/<style\b|\bstyle\s*=|\bon[a-z]+\s*=/i.test(spaceHtmlRaw), false);
    console.log('PASS  2. Capabilities header, /space/:id strict CSP, no-referrer, and zero inline code verified');

    // 3. Create space room & verify organizer auth + 2 clients admitted + 3rd outsider blocked
    const createRes = await httpRequest(port, 'POST', '/api/v1/spaces', {
      headers: { 'Content-Type': 'application/json' },
      body: {
        spaceId: 'space-room-001',
        organizerDeviceId: 'dev-org-001',
        organizerPublicKeyB64: fakePubOrg,
        expiresAtMs: fakeNow + 3_600_000,
      },
    });
    assert.equal(createRes.status, 201);
    const created = JSON.parse(createRes.text);
    assert.equal(created.spaceId, 'space-room-001');
    assert.ok(created.hostToken);

    const statusBefore = JSON.parse((await httpRequest(port, 'GET', '/api/v1/spaces/space-room-001/status')).text);
    assert.deepEqual(statusBefore, { state: 'active', organizerOnline: false });

    const hostWs = await SpaceWsClient.connect(port);
    const hostCh = await hostWs.nextMessage();
    assert.equal(hostCh.type, 'CHALLENGE');
    hostWs.sendJson({
      type: 'SPACE_AUTH_HOST',
      spaceId: 'space-room-001',
      proof: makeHostProof(created.hostToken, 'space-room-001', hostCh.nonce),
    });
    const hostOk = await hostWs.nextMessage();
    assert.equal(hostOk.type, 'SPACE_HOST_OK');

    // Connect Client 1, Client 2, and Outsider 3
    const c1 = await SpaceWsClient.connect(port);
    await c1.nextMessage();
    c1.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-room-001',
      deviceId: 'dev-win-001',
      publicKeyB64: fakePub1,
      displayName: 'Рабочий ПК',
      inviteId: 'inv-001',
      isGuest: false,
    });
    assert.equal((await c1.nextMessage()).type, 'SPACE_JOIN_PENDING');
    const req1 = await hostWs.nextMessage();
    assert.equal(req1.type, 'SPACE_JOIN_REQUEST');
    assert.equal(req1.peerId, 'dev-win-001');

    const c2 = await SpaceWsClient.connect(port);
    await c2.nextMessage();
    c2.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-room-001',
      deviceId: 'dev-mac-002',
      publicKeyB64: fakePub2,
      displayName: 'Рабочий ПК',
      inviteId: 'inv-001',
      isGuest: false,
    });
    assert.equal((await c2.nextMessage()).type, 'SPACE_JOIN_PENDING');
    const req2 = await hostWs.nextMessage();
    assert.equal(req2.type, 'SPACE_JOIN_REQUEST');
    assert.equal(req2.peerId, 'dev-mac-002');

    // Before admission, Client 1 CANNOT relay to organizer or Client 2
    c1.sendJson({ type: 'SPACE_OFFER', toPeerId: 'dev-org-001', sdp: 'v=0' });
    const notAdmittedErr = await c1.nextMessage();
    assert.equal(notAdmittedErr.type, 'ERROR');
    assert.equal(notAdmittedErr.code, 'NOT_ADMITTED');

    // A delayed decision for a different request cannot admit or disconnect this socket.
    for (const type of ['SPACE_ADMIT_PEER', 'SPACE_DENY_PEER', 'SPACE_APPROVAL_PENDING']) {
      hostWs.sendJson({ type, peerId: req1.peerId, requestId: req2.requestId });
      assert.equal((await hostWs.nextMessage()).code, 'STALE_REQUEST');
    }

    const manual = { type: 'SPACE_APPROVAL_PENDING', peerId: req1.peerId, requestId: req1.requestId };
    c2.sendJson(manual);
    assert.equal((await c2.nextMessage()).code, 'FORBIDDEN');
    hostWs.sendJson(manual);
    assert.deepEqual(await c1.nextMessage(), { ...manual, spaceId: req1.spaceId });

    // Organizer admits Client 1 (member) and Client 2 (viewer)
    hostWs.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-win-001', requestId: req1.requestId, role: 'member' });
    const c1Admitted = await c1.nextMessage();
    assert.equal(c1Admitted.type, 'SPACE_ADMITTED');
    assert.equal(c1Admitted.role, 'member');

    hostWs.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-mac-002', requestId: req2.requestId, role: 'viewer' });
    const c2Admitted = await c2.nextMessage();
    assert.equal(c2Admitted.type, 'SPACE_ADMITTED');
    assert.equal(c2Admitted.role, 'viewer');
    const c1Notified = await c1.nextMessage();
    assert.equal(c1Notified.type, 'SPACE_PEER_JOINED');
    assert.equal(c1Notified.peerId, 'dev-mac-002');

    // Outsider 3 joins, stays pending -> cannot relay -> gets denied & closed; never sees admitted traffic
    const outsider = await SpaceWsClient.connect(port);
    await outsider.nextMessage();
    outsider.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-room-001',
      deviceId: 'dev-outsider-003',
      publicKeyB64: fakePub3,
      displayName: 'Посторонний',
      inviteId: 'inv-001',
      isGuest: true,
    });
    assert.equal((await outsider.nextMessage()).type, 'SPACE_JOIN_PENDING');
    const outsiderReq = await hostWs.nextMessage();
    assert.equal(outsiderReq.type, 'SPACE_JOIN_REQUEST');

    // Client 1 relays SPACE_OFFER directly to Client 2; outsider must NOT receive it
    c1.sendJson({ type: 'SPACE_OFFER', toPeerId: 'dev-mac-002', sdp: 'v=0\r\na=synthetic' });
    const relayedToC2 = await c2.nextMessage();
    assert.equal(relayedToC2.type, 'SPACE_OFFER');
    assert.equal(relayedToC2.fromPeerId, 'dev-win-001');

    // Client 1 attempts to target pending outsider -> rejected TARGET_NOT_ADMITTED
    c1.sendJson({ type: 'SPACE_OFFER', toPeerId: 'dev-outsider-003', sdp: 'v=0' });
    assert.equal((await c1.nextMessage()).code, 'TARGET_NOT_ADMITTED');

    // Non-host peer cannot admit or revoke
    c1.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-outsider-003', role: 'member' });
    assert.equal((await c1.nextMessage()).code, 'FORBIDDEN');

    // Host denies outsider -> outsider receives SPACE_ACCESS_DENIED + close(4003)
    hostWs.sendJson({ type: 'SPACE_DENY_PEER', peerId: 'dev-outsider-003', requestId: outsiderReq.requestId, reason: 'not_recognized' });
    const deniedMsg = await outsider.nextMessage();
    assert.equal(deniedMsg.type, 'SPACE_ACCESS_DENIED');
    const outsiderClose = await outsider.waitClose();
    assert.equal(outsiderClose.code, 4003);
    console.log('PASS  3. Two peers admitted & relayed; outsider blocked before admission and closed on deny');

    // 4. Join rate limit (limit = 3 -> 4th attempt returns RATE_LIMITED + 4029)
    const spammer = await SpaceWsClient.connect(port);
    await spammer.nextMessage();
    spammer.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-room-001',
      deviceId: 'dev-spam-004',
      publicKeyB64: fakePub3,
      displayName: 'Spam',
      inviteId: 'inv-001',
    });
    const rateErr = await spammer.nextMessage();
    assert.equal(rateErr.code, 'RATE_LIMITED');
    assert.equal((await spammer.waitClose()).code, 4029);
    console.log('PASS  4. Join attempt rate limit enforced cleanly');

    // 5. Close room terminates connected peers and blocks future re-entry
    const delRes = await httpRequest(port, 'DELETE', '/api/v1/spaces/space-room-001', {
      headers: { Authorization: `Bearer ${created.hostToken}` },
    });
    assert.equal(delRes.status, 200);
    assert.equal((await c1.nextMessage()).type, 'SPACE_CLOSED');
    assert.equal((await c2.nextMessage()).type, 'SPACE_CLOSED');
    assert.equal((await hostWs.nextMessage()).type, 'SPACE_CLOSED');

    const statusClosed = JSON.parse((await httpRequest(port, 'GET', '/api/v1/spaces/space-room-001/status')).text);
    assert.deepEqual(statusClosed, { state: 'closed', organizerOnline: false });

    const reentry = await httpRequest(port, 'POST', '/api/v1/spaces', {
      headers: { 'Content-Type': 'application/json' },
      body: {
        spaceId: 'space-room-001',
        organizerDeviceId: 'dev-org-001',
        organizerPublicKeyB64: fakePubOrg,
      },
    });
    assert.equal(reentry.status, 409);
    console.log('PASS  5. Space close broadcasts SPACE_CLOSED and blocks re-creation/re-entry');

    // 6. Expiration evaluated before servicing request
    const expRes = await httpRequest(port, 'POST', '/api/v1/spaces', {
      headers: { 'Content-Type': 'application/json' },
      body: {
        spaceId: 'space-exp-002',
        organizerDeviceId: 'dev-org-001',
        organizerPublicKeyB64: fakePubOrg,
        expiresAtMs: fakeNow + 1000,
      },
    });
    assert.equal(expRes.status, 201);
    fakeNow += 2000;
    const statusExp = JSON.parse((await httpRequest(port, 'GET', '/api/v1/spaces/space-exp-002/status')).text);
    assert.deepEqual(statusExp, { state: 'expired', organizerOnline: false });
    console.log('PASS  6. Expired room evaluated and rejected before servicing request');

    // 7. Zero secrets / tokens / public keys / SDP in captured server logs
    const joinedLogs = logs.join('\n');
    assert.equal(joinedLogs.includes(created.hostToken), false);
    assert.equal(joinedLogs.includes(validSecret), false);
    assert.equal(joinedLogs.includes(fakePubOrg), false);
    assert.equal(joinedLogs.includes('a=synthetic'), false);
    console.log('PASS  7. Captured server logs contain zero host tokens, secrets, public keys, or SDP');

    // 8. Stage 7.6 interactive web guest client CSP, STUN-only, safe links, notes, and board geometry
    const here = path.dirname(fileURLToPath(import.meta.url));
    const spaceAppJsRaw = fs.readFileSync(path.resolve(here, '../public/assets/space-app.js'), 'utf8');
    const spaceCssRaw = fs.readFileSync(path.resolve(here, '../public/assets/space.css'), 'utf8');
    assert.equal(/\binnerHTML\b|\binsertAdjacentHTML\b|document\.write\b/i.test(spaceAppJsRaw), false);
    assert.equal(/\bturn:|\bturns:/i.test(spaceAppJsRaw), false);
    assert.match(spaceCssRaw, /@media\s*\(max-width:\s*900px\)/);
    assert.match(spaceCssRaw, /@media\s*\(max-width:\s*600px\)/);

    const boardCasesPath = path.resolve(here, '../../../fixtures/stage7/board-and-web-cases.json');
    const boardCases = JSON.parse(fs.readFileSync(boardCasesPath, 'utf8'));
    assert.deepEqual(computeGuestBoardBounds(boardCases.board_cards), boardCases.expected_bounds);
    for (const okUrl of boardCases.safe_links) {
      assert.equal(isSafeWebLinkUrl(okUrl), true);
    }
    for (const badUrl of boardCases.unsafe_links) {
      assert.equal(isSafeWebLinkUrl(badUrl), false);
    }
    assert.equal(isStunOnlyIceConfig({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] }), true);
    assert.equal(isStunOnlyIceConfig({ iceServers: [{ urls: 'turn:relay.example.com:3478' }] }), false);
    assert.equal(isStunOnlyIceConfig({ iceServers: [{ urls: 'stun:stun.l.google.com:19302', credential: 'x' }] }), false);

    const fileCards = boardCases.board_cards.filter((c) => c.kind === 'file' && c.availability === 'available');
    assert.ok(fileCards.length >= 2);
    const singleSel = computeGuestSelectionSummary(boardCases.board_cards, [fileCards[0].item_id]);
    assert.equal(singleSel.downloadMode, 'direct');
    const multiSel = computeGuestSelectionSummary(boardCases.board_cards, [fileCards[0].item_id, fileCards[1].item_id]);
    assert.equal(multiSel.downloadMode, 'zip');

    const xssHits = filterGuestCatalogItems(boardCases.board_cards, '<script>alert(1)</script>');
    assert.ok(xssHits.length >= 1);
    assert.equal(renderSafeNoteText('<script>alert(1)</script>\0ok'), '<script>alert(1)</script>ok');
    console.log('PASS  8. Stage 7.6 web guest client CSP, STUN-only, safe links, notes, and board geometry verified');

    // 9. Stage 7.8 Multi-profile disconnect/reconnect + revoke isolation harness
    fakeNow += 120_000;
    const multiCreate = await httpRequest(port, 'POST', '/api/v1/spaces', {
      headers: { 'Content-Type': 'application/json' },
      body: {
        spaceId: 'space-multi-78',
        organizerDeviceId: 'dev-org-78',
        organizerPublicKeyB64: fakePubOrg,
        expiresAtMs: fakeNow + 3_600_000,
      },
    });
    assert.equal(multiCreate.status, 201);
    const mCreated = JSON.parse(multiCreate.text);

    const orgWsA = await SpaceWsClient.connect(port);
    const chA = await orgWsA.nextMessage(2500, 'orgWsA chA');
    orgWsA.sendJson({
      type: 'SPACE_AUTH_HOST',
      spaceId: 'space-multi-78',
      proof: makeHostProof(mCreated.hostToken, 'space-multi-78', chA.nonce),
    });
    assert.equal((await orgWsA.nextMessage(2500, 'orgWsA host ok')).type, 'SPACE_HOST_OK');

    const permPeer = await SpaceWsClient.connect(port);
    await permPeer.nextMessage(2500, 'permPeer challenge');
    permPeer.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-multi-78',
      deviceId: 'dev-perm-78',
      publicKeyB64: fakePub1,
      displayName: 'Studio Desktop',
      inviteId: 'inv-m78',
      isGuest: false,
    });
    assert.equal((await permPeer.nextMessage(2500, 'permPeer pending')).type, 'SPACE_JOIN_PENDING');
    const multi1 = await orgWsA.nextMessage(2500, 'orgWsA join req 1');
    assert.equal(multi1.type, 'SPACE_JOIN_REQUEST');

    const guestPeer = await SpaceWsClient.connect(port);
    await guestPeer.nextMessage(2500, 'guestPeer challenge');
    guestPeer.sendJson({
      type: 'SPACE_JOIN',
      spaceId: 'space-multi-78',
      deviceId: 'dev-guest-78',
      publicKeyB64: fakePub2,
      displayName: 'Safari Mobile',
      inviteId: 'inv-m78',
      isGuest: true,
    });
    assert.equal((await guestPeer.nextMessage(2500, 'guestPeer pending')).type, 'SPACE_JOIN_PENDING');
    const multi2 = await orgWsA.nextMessage(2500, 'orgWsA join req 2');
    assert.equal(multi2.type, 'SPACE_JOIN_REQUEST');

    orgWsA.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-perm-78', requestId: multi1.requestId, role: 'member' });
    assert.equal((await permPeer.nextMessage(2500, 'permPeer admitted')).type, 'SPACE_ADMITTED');
    orgWsA.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-guest-78', requestId: multi2.requestId, role: 'viewer' });
    assert.equal((await guestPeer.nextMessage(2500, 'guestPeer admitted')).type, 'SPACE_ADMITTED');
    assert.equal((await permPeer.nextMessage(2500, 'permPeer peer joined')).type, 'SPACE_PEER_JOINED');

    // Controlled organizer disconnect -> offline status broadcast to both peers
    orgWsA.socket.destroy();
    const permOffline = await permPeer.nextMessage(2500, 'permPeer offline');
    const guestOffline = await guestPeer.nextMessage(2500, 'guestPeer offline');
    assert.equal(permOffline.type, 'SPACE_ORGANIZER_STATUS');
    assert.equal(permOffline.online, false);
    assert.equal(guestOffline.type, 'SPACE_ORGANIZER_STATUS');
    assert.equal(guestOffline.online, false);

    // Organizer reconnect -> online status restored for both peers
    const orgWsB = await SpaceWsClient.connect(port);
    const chB = await orgWsB.nextMessage(2500, 'orgWsB chB');
    orgWsB.sendJson({
      type: 'SPACE_AUTH_HOST',
      spaceId: 'space-multi-78',
      proof: makeHostProof(mCreated.hostToken, 'space-multi-78', chB.nonce),
    });
    assert.equal((await orgWsB.nextMessage(2500, 'orgWsB host ok')).type, 'SPACE_HOST_OK');
    assert.equal((await permPeer.nextMessage(2500, 'permPeer online')).online, true);
    assert.equal((await guestPeer.nextMessage(2500, 'guestPeer online')).online, true);

    // Organizer revokes temporary guest -> guest kicked immediately, permanent peer keeps working
    orgWsB.sendJson({ type: 'SPACE_REVOKE_PEER', peerId: 'dev-guest-78', reason: 'space_saved' });
    const gRevoked = await guestPeer.nextMessage(2500, 'guestPeer denied');
    assert.equal(gRevoked.type, 'SPACE_ACCESS_DENIED');
    await guestPeer.waitClose();
    const pNotice = await permPeer.nextMessage(2500, 'permPeer revoked notice');
    assert.equal(pNotice.type, 'SPACE_PEER_REVOKED');
    assert.equal(pNotice.peerId, 'dev-guest-78');

    // Permanent peer still relays signaling cleanly to organizer after reconnect
    permPeer.sendJson({ type: 'SPACE_OFFER', toPeerId: 'dev-org-78', sdp: 'v=0\r\na=multi-ok' });
    const orgGotOffer = await orgWsB.nextMessage(2500, 'orgWsB offer');
    assert.equal(orgGotOffer.type, 'SPACE_OFFER');
    assert.equal(orgGotOffer.fromPeerId, 'dev-perm-78');

    assert.equal(logs.join('\n').includes(mCreated.hostToken), false);
    console.log('PASS  9. Stage 7.8 multi-profile disconnect/reconnect, revoke isolation, and log redaction verified');
    const control = (room, action, token = room.hostToken) => httpRequest(port,
      action === 'delete' ? 'DELETE' : 'POST',
      '/api/v1/spaces/' + room.spaceId + (action === 'delete' ? '' : '/' + action),
      { headers: { Authorization: 'Bearer ' + token } });
    const status = async room => JSON.parse((await httpRequest(port, 'GET', '/api/v1/spaces/' + room.spaceId + '/status')).text);
    const hostLogin = async (room, socket = challengedSocket()) => {
      const { client, nonce } = await socket;
      client.sendJson({
        type: 'SPACE_AUTH_HOST', spaceId: room.spaceId,
        proof: makeHostProof(room.hostToken, room.spaceId, nonce),
      });
      return { client, reply: await client.nextMessage() };
    };
    async function challengedSocket() {
      const client = await SpaceWsClient.connect(port);
      const { nonce } = await client.nextMessage();
      return { client, nonce };
    }

    for (const action of ['pause', 'reopen', 'save', 'delete']) {
      assert.equal((await control(mCreated, action, created.hostToken)).status, 401);
    }
    assert.deepEqual(await status(mCreated), { state: 'active', organizerOnline: true });
    const oldChallenge = await challengedSocket();
    const paused = await control(mCreated, 'pause');
    assert.equal(paused.status, 200);
    assert.deepEqual(JSON.parse(paused.text), { state: 'paused', expiresAtMs: mCreated.expiresAtMs });
    assert.equal((await control(mCreated, 'pause')).text, paused.text);
    assert.deepEqual(await status(mCreated), { state: 'paused', organizerOnline: false });
    for (const ws of [orgWsB, permPeer]) {
      assert.equal((await ws.nextMessage()).type, 'SPACE_PAUSED');
      assert.equal((await ws.waitClose()).code, 4011);
    }
    assert.equal((await hostLogin(mCreated)).reply.code, 'SPACE_PAUSED');
    const { client: blocked } = await challengedSocket();
    blocked.sendJson({ type: 'SPACE_JOIN', spaceId: mCreated.spaceId, deviceId: 'dev-perm-78',
      publicKeyB64: fakePub1, displayName: 'Test', inviteId: 'inv-old' });
    assert.equal((await blocked.nextMessage()).code, 'SPACE_PAUSED');
    const reopened = await control(mCreated, 'reopen');
    assert.deepEqual(JSON.parse(reopened.text), { state: 'active', expiresAtMs: mCreated.expiresAtMs });
    assert.equal((await hostLogin(mCreated, oldChallenge)).reply.code, 'STALE_SESSION');
    const fresh = await hostLogin(mCreated);
    assert.equal(fresh.reply.type, 'SPACE_HOST_OK');
    assert.deepEqual(fresh.reply.admittedPeers, []);
    assert.deepEqual(fresh.reply.pendingPeers, []);
    assert.equal((await control(mCreated, 'reopen')).text, reopened.text);
    assert.deepEqual(await status(mCreated), { state: 'active', organizerOnline: true });
    console.log('PASS 10. Authenticated pause/reopen fences old sessions and preserves room identity');

    fakeNow += 61_000;
    const request = async (room, host) => {
      const { client, nonce } = await challengedSocket();
      client.sendJson({ type: 'SPACE_JOIN', spaceId: room.spaceId, deviceId: 'dev-perm-78',
        publicKeyB64: fakePub1, displayName: 'Studio Desktop', inviteId: 'inv-new' });
      assert.equal((await client.nextMessage()).type, 'SPACE_JOIN_PENDING');
      const join = await host.nextMessage();
      assert.equal(join.requestId, nonce);
      return { client, nonce };
    };
    const cancelled = await request(mCreated, fresh.client);
    cancelled.client.socket.destroy();
    assert.deepEqual(await fresh.client.nextMessage(), {
      type: 'SPACE_PEER_LEFT', spaceId: mCreated.spaceId, peerId: 'dev-perm-78', requestId: cancelled.nonce,
    });
    const pending = await request(mCreated, fresh.client);
    fresh.client.sendJson({ type: 'SPACE_ADMIT_PEER', peerId: 'dev-perm-78', requestId: cancelled.nonce });
    assert.equal((await fresh.client.nextMessage()).code, 'STALE_REQUEST');
    const saved = await control(mCreated, 'save');
    assert.deepEqual(JSON.parse(saved.text), { state: 'active', expiresAtMs: null });
    for (const ws of [fresh.client, pending.client]) {
      assert.equal((await ws.nextMessage()).type, 'SPACE_SAVED');
      assert.equal((await ws.waitClose()).code, 4012);
    }
    fakeNow = mCreated.expiresAtMs + 1;
    const permanent = await hostLogin(mCreated);
    assert.equal(permanent.reply.type, 'SPACE_HOST_OK');
    assert.equal((await control(mCreated, 'save')).text, saved.text);
    assert.deepEqual(await status(mCreated), { state: 'active', organizerOnline: true });
    await control(mCreated, 'pause');
    assert.equal((await control(mCreated, 'delete')).status, 200);
    assert.equal((await control(mCreated, 'reopen')).status, 410);
    assert.equal((await control(mCreated, 'save')).status, 410);
    assert.deepEqual(await status(mCreated), { state: 'closed', organizerOnline: false });
    assert.equal(logs.join('\n').includes(mCreated.hostToken), false);
    console.log('PASS 11. Pending cancellation, save, retry, permanent deletion while paused');

    async function temporary(id) {
      const response = await httpRequest(port, 'POST', '/api/v1/spaces', {
        headers: { 'Content-Type': 'application/json' },
        body: { spaceId: id, organizerDeviceId: 'dev-org-78', organizerPublicKeyB64: fakePubOrg, expiresAtMs: fakeNow + 500 },
      });
      assert.equal(response.status, 201);
      const room = JSON.parse(response.text);
      assert.equal((await control(room, 'pause')).status, 200);
      return room;
    }
    const keep = await temporary('space-paused-keep');
    const expire = await temporary('space-paused-expire');
    assert.deepEqual(JSON.parse((await control(keep, 'save')).text), { state: 'paused', expiresAtMs: null });
    fakeNow += 501;
    assert.equal((await control(expire, 'save')).status, 410);
    assert.equal((await control(expire, 'reopen')).status, 404);
    assert.deepEqual(await status(keep), { state: 'paused', organizerOnline: false });
    assert.equal((await control(keep, 'reopen')).status, 200);
    console.log('PASS 12. Paused boards expire on time unless explicitly saved');
    console.log('\nStage 7 Signaling Verification Summary: 12 passed, 0 failed');
  } finally {
    await srv.stop();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
