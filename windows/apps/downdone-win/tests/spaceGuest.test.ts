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

test('signZoneCommand attaches drag_token only in outer envelope for move_zone and move_canvas_item',
  { timeout: 5000 }, async t => {
    const { readFileSync } = await import('node:fs');
    const { canonicalOperationBytes } = await import('../../../../Server/signaling/public/assets/space-join.js');
    const fixture = JSON.parse(readFileSync(
      new URL('../../../../fixtures/stage7/space-zone-drag-vectors.json', import.meta.url), 'utf8',
    ));
    const bus = new EventEmitter();
    const outgoing = on(bus, 'msg');
    const socket = { send: (raw: string) => bus.emit('msg', JSON.parse(raw)), close() {} };
    const incoming = (msg: unknown) => (socket as unknown as { onmessage: (e: { data: string }) => void })
      .onmessage({ data: JSON.stringify(msg) });
    const makeMember = async (role: 'member' | 'viewer' = 'member') => {
      const guest = joinSpaceGuest(link, 'ZoneDragMember', '0021', () => {}, () => socket as unknown as WebSocket);
      t.after(guest.close);
      incoming({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
      const { deviceId, publicKeyB64 } = (await outgoing.next()).value[0];
      incoming({ type: 'SPACE_JOIN_PENDING', peerId: deviceId, iceServers: [] });
      incoming({ type: 'SPACE_ADMITTED', role, peerId: deviceId, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
      return { guest, deviceId, publicKeyB64 };
    };

    const { guest, deviceId, publicKeyB64 } = await makeMember('member');
    const pub = await crypto.subtle.importKey('raw', Buffer.from(publicKeyB64, 'base64url'),
      { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);

    const zoneRev = '9007199254740995';
    const itemRev = '9007199254740997';
    const gen = '18446744073709551615';
    const catalog = {
      catalog_version: 2,
      zone_commands_version: 1,
      cursor_version: 1,
      drag_version: 1,
      zone_drag_version: 1,
      space_id: spaceId,
      access_generation: gen,
      zones: [
        { zone_id: 'zone-a', title: 'Alpha', revision: zoneRev, board_x: 100, board_y: 200, board_width: 400, board_height: 300, board_z_index: 1 },
        { zone_id: 'zone-b', title: 'Beta', revision: '5', board_x: 600, board_y: 200, board_width: 400, board_height: 300, board_z_index: 2 },
      ],
      items: [
        {
          item_id: 'card-1', zone_id: 'zone-a', item_revision: itemRev, access_generation: gen,
          board_x: 120, board_y: 230, board_width: 180, board_height: 90, board_z_index: 3,
        },
        {
          item_id: 'loose-1', item_revision: '4', access_generation: gen,
          board_x: 10, board_y: 20, board_width: 120, board_height: 80, board_z_index: 4,
        },
      ],
    };

    // Read-only cross-check of fixture zone_command_envelopes
    for (const vec of fixture.zone_command_envelopes) {
      const { isDragToken } = await import('../src/p2p/spaceGuest.ts');
      assert.equal(isDragToken(vec.envelope.drag_token), vec.dragTokenValid, vec.label);
      if (vec.dragTokenValid) {
        const parsedOp = JSON.parse(vec.envelope.operation);
        assert.equal('drag_token' in parsedOp, false, vec.label);
      }
    }

    // Untokenized move_zone omits drag_token
    const plainZone = await guest.signZoneCommand(
      catalog, { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } },
    );
    const plainEnv = JSON.parse(new TextDecoder().decode(plainZone.frame));
    assert.equal(plainEnv.type, 'SPACE_ZONE_COMMAND');
    assert.equal('drag_token' in plainEnv, false);

    // Tokenized move_zone preserves UInt64 bytes, normalizes -0 -> 0, and verifies ECDSA signature
    const zoneBuilt = await guest.signZoneCommand(
      catalog,
      { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: -0, y: -120.25 } },
      { dragToken: '2', expectedZoneRevision: zoneRev },
    );
    const zoneEnv = JSON.parse(new TextDecoder().decode(zoneBuilt.frame));
    assert.equal(zoneEnv.type, 'SPACE_ZONE_COMMAND');
    assert.equal(zoneEnv.drag_token, '2');
    assert.match(zoneEnv.operation, /"base_item_revision":9007199254740995,"access_generation":18446744073709551615}/);
    const zoneOp = JSON.parse(zoneEnv.operation);
    assert.equal(zoneOp.op_id, zoneBuilt.id);
    assert.equal(zoneOp.author_device_id, deviceId);
    assert.equal('drag_token' in zoneOp, false);
    assert.equal('sequence' in zoneOp, false);
    assert.match(zoneOp.payload_json, /"base_zone_revision":9007199254740995/);
    assert.deepEqual(JSON.parse(zoneOp.payload_json), {
      zone_id: 'zone-a', base_zone_revision: 9007199254740996, world_origin: { x: 0, y: -120.25 },
    });
    const zoneCanonical = await canonicalOperationBytes({
      ...zoneOp, base_item_revision: zoneRev, access_generation: gen,
    });
    assert.equal(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, pub,
      Buffer.from(zoneOp.signature_b64, 'base64url'), zoneCanonical), true);

    // Tokenized nested move_canvas_item preserves item + parent zone UInt64 revisions and verifies ECDSA
    const cardBuilt = await guest.signZoneCommand(
      catalog,
      { action: 'move_canvas_item', item_id: 'card-1', target_world_origin: { x: 60.5, y: -0 } },
      { dragToken: '3', expectedItemRevision: itemRev, expectedZoneId: 'zone-a', expectedZoneRevision: zoneRev },
    );
    const cardEnv = JSON.parse(new TextDecoder().decode(cardBuilt.frame));
    assert.equal(cardEnv.type, 'SPACE_ZONE_COMMAND');
    assert.equal(cardEnv.drag_token, '3');
    assert.match(cardEnv.operation, /"base_item_revision":9007199254740997,"access_generation":18446744073709551615}/);
    const cardOp = JSON.parse(cardEnv.operation);
    assert.equal('drag_token' in cardOp, false);
    assert.equal('sequence' in cardOp, false);
    assert.match(cardOp.payload_json, /"base_zone_revision":9007199254740995/);
    assert.match(cardOp.payload_json, /"expected_zone_id":"zone-a"/);
    assert.match(cardOp.payload_json, /"target_world_origin":\{"x":60\.5,"y":0\}/);
    const cardCanonical = await canonicalOperationBytes({
      ...cardOp, base_item_revision: itemRev, access_generation: gen,
    });
    assert.equal(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, pub,
      Buffer.from(cardOp.signature_b64, 'base64url'), cardCanonical), true);

    // Invalid tokens and non-object options rejected without fallback
    for (const badToken of ['', '0', '01', '9007199254740992', undefined, null, 2]) {
      await assert.rejects(() => guest.signZoneCommand(
        catalog,
        { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } },
        { dragToken: badToken as string },
      ));
    }
    await assert.rejects(() => guest.signZoneCommand(
      catalog,
      { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } },
      null as unknown as { dragToken: string },
    ));

    // All non-move zone actions rejected when drag options are passed
    for (const cmd of [
      { action: 'create_zone' as const, zone_id: 'z-new', title: 'New', board_position: { x: 0, y: 0, width: 100, height: 100, z_index: 1 } },
      { action: 'rename_zone' as const, zone_id: 'zone-a', title: 'Renamed' },
      { action: 'dissolve_zone' as const, zone_id: 'zone-a' },
      { action: 'put_item_in_zone' as const, item_id: 'loose-1', target_zone_id: 'zone-a' },
      { action: 'transfer_item_zone' as const, item_id: 'card-1', source_zone_id: 'zone-a', target_zone_id: 'zone-b' },
      { action: 'extract_item_from_zone' as const, item_id: 'card-1', source_zone_id: 'zone-a' },
    ]) {
      await assert.rejects(() => guest.signZoneCommand(catalog, cmd, { dragToken: '2' }));
    }

    // Coordinates outside ±1e7, stale revisions/parent, and missing capability flags rejected
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 10000001, y: 0 } }, { dragToken: '2' },
    ));
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_canvas_item', item_id: 'card-1', target_world_origin: { x: 0, y: -10000001 } }, { dragToken: '3' },
    ));
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } },
      { dragToken: '2', expectedZoneRevision: '9007199254740994' },
    ));
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_canvas_item', item_id: 'card-1', target_world_origin: { x: 1, y: 2 } },
      { dragToken: '3', expectedItemRevision: '9007199254740996' },
    ));
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_canvas_item', item_id: 'card-1', target_world_origin: { x: 1, y: 2 } },
      { dragToken: '3', expectedZoneId: 'zone-b' },
    ));
    await assert.rejects(() => guest.signZoneCommand(
      catalog, { action: 'move_canvas_item', item_id: 'card-1', target_world_origin: { x: 1, y: 2 } },
      { dragToken: '3', expectedZoneRevision: '9007199254740994' },
    ));
    for (const patch of [
      { cursor_version: undefined },
      { drag_version: undefined },
      { zone_drag_version: undefined },
      { zone_drag_version: '1' as unknown as number },
      { zone_drag_version: true as unknown as number },
      { zone_drag_version: 2 },
    ]) {
      await assert.rejects(() => guest.signZoneCommand(
        { ...catalog, ...patch },
        { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } },
        { dragToken: '2' },
      ));
    }

    // Disconnect during async signing rejects
    const origSign = crypto.subtle.sign.bind(crypto.subtle);
    let release!: () => void;
    const gate = new Promise<void>(resolve => { release = resolve; });
    const started = new Promise<void>(resolve => {
      crypto.subtle.sign = (async (...args: Parameters<typeof crypto.subtle.sign>) => {
        resolve();
        await gate;
        return origSign(...args);
      }) as typeof crypto.subtle.sign;
    });
    try {
      const p = guest.signZoneCommand(
        catalog, { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } }, { dragToken: '2' },
      );
      await started;
      guest.close();
      release();
      await assert.rejects(p);
    } finally {
      crypto.subtle.sign = origSign;
    }

    // Viewer role rejected
    const viewerBus = new EventEmitter();
    const viewerOut = on(viewerBus, 'msg');
    const viewerSock = { send: (raw: string) => viewerBus.emit('msg', JSON.parse(raw)), close() {} };
    const viewerIn = (msg: unknown) => (viewerSock as unknown as { onmessage: (e: { data: string }) => void })
      .onmessage({ data: JSON.stringify(msg) });
    const viewer = joinSpaceGuest(link, 'Viewer', '0021', () => {}, () => viewerSock as unknown as WebSocket);
    t.after(viewer.close);
    viewerIn({ type: 'CHALLENGE', nonce: '0'.repeat(64) });
    const vReq = (await viewerOut.next()).value[0];
    viewerIn({ type: 'SPACE_JOIN_PENDING', peerId: vReq.deviceId, iceServers: [] });
    viewerIn({ type: 'SPACE_ADMITTED', role: 'viewer', peerId: vReq.deviceId, organizerDeviceId: 'host', organizerPublicKeyB64: 'key' });
    await assert.rejects(() => viewer.signZoneCommand(
      catalog, { action: 'move_zone', zone_id: 'zone-a', world_origin: { x: 1, y: 2 } }, { dragToken: '2' },
    ));
  });
