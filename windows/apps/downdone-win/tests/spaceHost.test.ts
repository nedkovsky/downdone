import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac, randomBytes } from 'node:crypto';
import { EventEmitter, on } from 'node:events';
import { createSignalingServer } from '../../../../Server/signaling/src/server.mjs';
import { joinSpaceGuest } from '../src/p2p/spaceGuest.ts';
import { startSpaceHost } from '../src/p2p/spaceHost.ts';

function inbox() {
  const bus = new EventEmitter();
  const queue = on(bus, 'event');
  return { notify: event => bus.emit('event', event), next: async () => (await queue.next()).value[0] };
}

const spaceId = 'win-host-room';
const inviteUrl = 'https://dd.denbych.com/space/' + spaceId + '?i=sample#' + randomBytes(32).toString('base64url');
const descriptor = { spaceId, inviteUrl, organizerDeviceId: 'win-host',
  organizerPublicKeyB64: randomBytes(65).toString('base64url'), expiresAtMs: null, manualApproval: true };

test('Windows host and guest over local signaling: PIN, decisions, offer, answer and release', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const transport = {
    post: (url, init) => {
      assert.equal(url, 'https://dd.denbych.com/api/v1/spaces');
      assert.deepEqual(Object.keys(JSON.parse(init.body)).sort(), ['expiresAtMs', 'organizerDeviceId', 'organizerPublicKeyB64', 'spaceId']);
      return fetch('http://127.0.0.1:' + port + '/api/v1/spaces', init);
    },
    socket: url => {
      assert.equal(url, 'wss://dd.denbych.com/ws/v1/spaces');
      return new WebSocket('ws://127.0.0.1:' + port + '/ws/v1/spaces');
    },
  };
  const hostEvents = inbox(), guestEvents = inbox();
  const released = [];
  let storedToken, admissionCount = 0, host, guest;
  const policy = {
    describe: async () => descriptor,
    proof: async (id, nonce, token) => {
      if (token) storedToken = token;
      return createHmac('sha256', createHash('sha256').update(storedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async (_id, join, manual) => {
      assert.equal(manual, true);
      assert.equal(join.inviteId, 'sample');
      admissionCount++;
      return 'viewer';
    },
    disconnect: async (_id, peer) => { released.push(peer); },
  };
  t.after(async () => { guest?.close(); host?.close(); await server.stop(); });
  host = await startSpaceHost(spaceId, policy, hostEvents.notify, transport);
  const ready = await hostEvents.next();
  assert.equal(ready.type, 'ready');
  assert.match(ready.pin, /^[0-9]{4}$/);
  const connect = pin => joinSpaceGuest(inviteUrl, 'Guest', pin, guestEvents.notify, url => {
    const ws = transport.socket(url);
    const send = ws.send.bind(ws);
    ws.send = raw => {
      const msg = JSON.parse(raw);
      if (msg.type === 'SPACE_ANSWER') {
        send(JSON.stringify({ ...msg, sdp: 'v=0 retouched' }));
        send(JSON.stringify({ ...msg, signature: undefined }));
      }
      send(raw);
    };
    return ws;
  });
  guest = connect(ready.pin === '0000' ? '0001' : '0000');
  assert.equal((await guestEvents.next()).type, 'checking');
  assert.equal((await guestEvents.next()).code, 'SPACE_ACCESS_DENIED');
  assert.equal(admissionCount, 0);
  guest = connect(ready.pin);
  assert.equal((await guestEvents.next()).type, 'checking');
  assert.equal((await guestEvents.next()).type, 'waitingForApproval');
  const pending = await hostEvents.next();
  assert.equal(pending.type, 'pending');
  await host.decide(pending.requestId, true);
  await host.decide(pending.requestId, true);
  assert.equal(admissionCount, 1);
  const admitted = await hostEvents.next();
  assert.equal(admitted.type, 'admitted');
  assert.equal((await guestEvents.next()).role, 'viewer');
  host.offer(admitted.peerId, 'v=0');
  assert.equal((await guestEvents.next()).type, 'offer');
  await guest.answer('v=0');
  assert.deepEqual(await hostEvents.next(), { type: 'answer', peerId: admitted.peerId, sdp: 'v=0' });
  guest.close();
  assert.equal((await hostEvents.next()).type, 'left');
  assert.deepEqual(released, [admitted.peerId]);
  assert.throws(() => host.offer(admitted.peerId, 'v=0'), /Not admitted/);
  host.close();
  assert.equal((await hostEvents.next()).type, 'ended');
  host = await startSpaceHost(spaceId, policy, hostEvents.notify, transport);
  assert.equal((await hostEvents.next()).type, 'ready');
});

test('host refuses relay ICE and never advertises an invitation on failed authentication', async () => {
  const events = inbox();
  const socket = { close() {}, send() {
    socket.onmessage({ data: JSON.stringify({ ...descriptor, type: 'SPACE_HOST_OK', iceServers: [{ urls: 'turn:relay.invalid' }] }) });
  } };
  await startSpaceHost(spaceId, { describe: async () => descriptor, proof: async () => 'test' }, events.notify, {
    post: async () => Response.json({ spaceId, hostToken: randomBytes(32).toString('base64url') }, { status: 201 }),
    socket: () => socket,
  });
  socket.onmessage({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '0'.repeat(64) }) });
  assert.deepEqual(await events.next(), { type: 'ended', code: 'INVALID_MESSAGE' });
});
