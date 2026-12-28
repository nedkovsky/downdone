import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac, randomBytes } from 'node:crypto';
import { on, EventEmitter } from 'node:events';
import { createSignalingServer } from '../../../../Server/signaling/src/server.mjs';
import { joinSpaceGuest } from '../src/p2p/spaceGuest.ts';

const secret = randomBytes(32);
const spaceId = 'space-loopback';
const link = `https://dd.denbych.com/space/${spaceId}?i=test#${secret.toString('base64url')}`;

test('guest rejects invalid origins, query PINs and malformed codes before connecting', () => {
  const open = () => assert.fail('unexpected socket');
  for (const input of [link.replace('https:', 'http:'), link.replace('dd.denbych.com', 'example.org'),
    link.replace('?i', '?pin=1234&i')]) {
    assert.throws(() => joinSpaceGuest(input, 'Alex', '1234', () => {}, open), /Invalid space/);
  }
  assert.throws(() => joinSpaceGuest(link, 'Alex', '123', () => {}, open), /Invalid join/);
});

test('reject TURN before admission', async () => {
  const events = [];
  const socket = {
    close() {},
    send(raw) {
      const req = JSON.parse(raw);
      socket.onmessage({ data: JSON.stringify({ type: 'SPACE_JOIN_PENDING', peerId: req.deviceId,
        iceServers: [{ urls: 'turn:example.org' }] }) });
    },
  };
  await new Promise(resolve => {
    joinSpaceGuest(link, 'Alex', '0021', event => { events.push(event); resolve(); }, () => socket);
    socket.onmessage({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '0'.repeat(64) }) });
  });
  assert.deepEqual(events, [{ type: 'ended', code: 'INVALID_MESSAGE' }]);
});

test('Windows temporary guest → local signaling: PIN, manual approval, SDP and pause', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const room = `http://127.0.0.1:${port}/api/v1/spaces`;
  const endpoint = `ws://127.0.0.1:${port}/ws/v1/spaces`;
  let guest, host;
  t.after(async () => { guest?.close(); host?.close(); await server.stop(); });
  const response = await fetch(room, { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ spaceId, organizerDeviceId: 'host-test', organizerPublicKeyB64: randomBytes(65).toString('base64url') }) });
  assert.equal(response.status, 201);
  const { hostToken } = await response.json();
  host = new WebSocket(endpoint);
  const messages = on(host, 'message');
  const receive = async () => JSON.parse((await messages.next()).value[0].data);
  const { nonce } = await receive();
  host.send(JSON.stringify({ type: 'SPACE_AUTH_HOST', spaceId, proof:
    createHmac('sha256', createHash('sha256').update(hostToken).digest())
      .update(`dd-space-host-v1:${spaceId}:${nonce}`).digest('hex') }));
  assert.equal((await receive()).type, 'SPACE_HOST_OK');
  const queue = new EventEmitter();
  const events = on(queue, 'event');
  const next = async () => (await events.next()).value[0];
  guest = joinSpaceGuest(link, 'Alex', '0021', event => queue.emit('event', event), url => {
    assert.equal(url, 'wss://dd.denbych.com/ws/v1/spaces');
    return new WebSocket(endpoint);
  });
  assert.throws(() => guest.answer('v=0'), /Not admitted/);
  const request = await receive();
  assert.equal(request.type, 'SPACE_JOIN_REQUEST');
  assert.equal(request.isGuest, true);
  const { requestId, peerId, publicKeyB64 } = request;
  const proof = Buffer.from(request.proof, 'base64url');
  const key = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['decrypt']);
  const additionalData = Buffer.from(`dd-space-pin-v1:${spaceId}:test:${requestId}:${peerId}:${publicKeyB64}`);
  const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: proof.subarray(0, 12), additionalData }, key, proof.subarray(12));
  assert.equal(Buffer.from(plain).toString(), '0021');
  assert.equal((await next()).type, 'checking');
  host.send(JSON.stringify({ type: 'SPACE_APPROVAL_PENDING', peerId, requestId }));
  assert.equal((await next()).type, 'waitingForApproval');
  host.send(JSON.stringify({ type: 'SPACE_ADMIT_PEER', role: 'viewer', peerId, requestId }));
  const admitted = await next();
  assert.equal(admitted.type, 'admitted');
  assert.equal(admitted.role, 'viewer');
  assert.equal(admitted.signingKey.extractable, false);
  host.send(JSON.stringify({ type: 'SPACE_OFFER', toPeerId: peerId, sdp: 'v=0' }));
  assert.deepEqual(await next(), { type: 'offer', sdp: 'v=0' });
  await guest.answer('v=0');
  const answer = await receive();
  assert.equal(answer.type, 'SPACE_ANSWER');
  const signingKey = await crypto.subtle.importKey('raw', Buffer.from(publicKeyB64, 'base64url'),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  const signed = Buffer.from(`dd-space-answer-v1:${spaceId}:${requestId}:${peerId}:v=0`);
  assert.ok(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, signingKey,
    Buffer.from(answer.signature, 'base64url'), signed));
  const paused = await fetch(room + '/' + spaceId + '/pause', { method: 'POST', headers: { Authorization: 'Bearer ' + hostToken } });
  assert.equal(paused.status, 200);
  assert.deepEqual(await next(), { type: 'ended', code: 'SPACE_PAUSED' });
  assert.throws(() => guest.answer('v=0'), /Not admitted/);
});

test('signMove attaches drag_token only in outer envelope and preserves canonical Swift signature bytes',
  { timeout: 5000 }, async t => {
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const { isDragToken } = await import('../src/p2p/spaceGuest.ts');
    const bus = new EventEmitter();
    const outgoing = on(bus, 'msg');
    const socket = { send: (raw: string) => bus.emit('msg', JSON.parse(raw)), close() {} };
    const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
      .onmessage({ data: JSON.stringify(msg) });
    const guest = joinSpaceGuest(link, 'Member', '0021', () => {}, () => socket as unknown as WebSocket);
    t.after(guest.close);
    incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
    const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
    incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
    incoming({ type: 'SPACE_ADMITTED', role: 'member', peerId: deviceId, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });

    const card = {
      item_id: 'loose-1',
      item_revision: '9007199254740993',
      access_generation: '18446744073709551615',
      board_x: 100,
      board_y: 200,
      board_width: 240,
      board_height: 120,
      board_z_index: 3,
    };
    assert.equal(isDragToken('1'), true);
    assert.equal(isDragToken('9007199254740991'), true);
    for (const bad of [undefined, null, '', '0', '01', '9007199254740992', 42, '1 ', '-1']) {
      assert.equal(isDragToken(bad), false);
    }

    const plain = await guest.signMove(card, 12.5, -4.25);
    const plainEnv = JSON.parse(new TextDecoder().decode(plain.frame));
    assert.equal(plainEnv.type, 'SPACE_MOVE');
    assert.equal('drag_token' in plainEnv, false);

    const dragged = await guest.signMove(card, -0, 321.5, '42');
    const dragEnv = JSON.parse(new TextDecoder().decode(dragged.frame));
    assert.equal(dragEnv.type, 'SPACE_MOVE');
    assert.equal(dragEnv.drag_token, '42');
    assert.match(dragEnv.operation, /"base_item_revision":9007199254740993,"access_generation":18446744073709551615}/);
    const op = JSON.parse(dragEnv.operation);
    assert.equal('drag_token' in op, false);
    assert.equal('sequence' in op, false);
    assert.deepEqual(JSON.parse(op.payload_json), {
      board_position: { x: 0, y: 321.5, width: 240, height: 120, z_index: 3 },
    });
    const canonical = await canonicalOperationBytes({
      ...op, base_item_revision: card.item_revision, access_generation: card.access_generation,
    });
    const pub = await crypto.subtle.importKey('raw', Buffer.from(publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
    assert.equal(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, pub,
      Buffer.from(op.signature_b64, 'base64url'), canonical), true);

    for (const [it, x, y, tok] of [
      [{ ...card, zone_id: 'z-1' }, 1, 2, '42'],
      [card, 1, 2, '0'],
      [card, 1, 2, '01'],
      [card, 1, 2, '9007199254740992'],
      [card, 10000001, 2, '42'],
      [card, 1, -10000001, '42'],
    ] as const) {
      await assert.rejects(() => guest.signMove(it, x, y, tok));
    }
  });
