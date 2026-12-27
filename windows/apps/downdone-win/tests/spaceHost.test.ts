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

function createLocalTransport(port: number) {
  return {
    post: (url: string, init: RequestInit) => {
      assert.equal(url, 'https://dd.denbych.com/api/v1/spaces');
      return fetch('http://127.0.0.1:' + port + '/api/v1/spaces', init);
    },
    socket: (url: string) => {
      assert.equal(url, 'wss://dd.denbych.com/ws/v1/spaces');
      return new WebSocket('ws://127.0.0.1:' + port + '/ws/v1/spaces');
    },
  };
}

test('manual approval denial rejects pending guest without calling admit', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const transport = createLocalTransport(port);
  const hostEvents = inbox(), guestEvents = inbox();
  let storedToken = '', admissionCount = 0;
  let host: Awaited<ReturnType<typeof startSpaceHost>> | undefined;
  let guest: ReturnType<typeof joinSpaceGuest> | undefined;
  t.after(async () => { guest?.close(); host?.close(); await server.stop(); });

  host = await startSpaceHost(spaceId, {
    describe: async () => ({ ...descriptor, manualApproval: true }),
    proof: async (id, nonce, token) => {
      if (token) storedToken = token;
      return createHmac('sha256', createHash('sha256').update(storedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async () => { admissionCount++; return 'member'; },
    disconnect: async () => {},
  }, hostEvents.notify, transport);

  const ready = await hostEvents.next();
  assert.equal(ready.type, 'ready');
  guest = joinSpaceGuest(inviteUrl, 'New Guest', ready.pin, guestEvents.notify, transport.socket);
  assert.equal((await guestEvents.next()).type, 'checking');
  assert.equal((await guestEvents.next()).type, 'waitingForApproval');
  const pending = await hostEvents.next();
  assert.equal(pending.type, 'pending');
  await host.decide(pending.requestId, false);
  assert.deepEqual(await guestEvents.next(), { type: 'ended', code: 'SPACE_ACCESS_DENIED' });
  assert.equal(admissionCount, 0);
});

test('manual approval OFF admits valid guest automatically without pending prompt', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const transport = createLocalTransport(port);
  const hostEvents = inbox(), guestEvents = inbox();
  const admitCalls: Array<{ manual: boolean; inviteId: string }> = [];
  let storedToken = '';
  let host: Awaited<ReturnType<typeof startSpaceHost>> | undefined;
  let guest: ReturnType<typeof joinSpaceGuest> | undefined;
  t.after(async () => { guest?.close(); host?.close(); await server.stop(); });

  host = await startSpaceHost(spaceId, {
    describe: async () => ({ ...descriptor, manualApproval: false }),
    proof: async (id, nonce, token) => {
      if (token) storedToken = token;
      return createHmac('sha256', createHash('sha256').update(storedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async (_id, join, manual) => {
      admitCalls.push({ manual, inviteId: join.inviteId });
      return 'member';
    },
    disconnect: async () => {},
  }, hostEvents.notify, transport);

  const ready = await hostEvents.next();
  assert.equal(ready.type, 'ready');
  guest = joinSpaceGuest(inviteUrl, 'Auto Guest', ready.pin, guestEvents.notify, transport.socket);
  assert.equal((await guestEvents.next()).type, 'checking');
  const hostEvent = await hostEvents.next();
  assert.equal(hostEvent.type, 'admitted');
  const guestEvent = await guestEvents.next();
  assert.equal(guestEvent.type, 'admitted');
  assert.equal(guestEvent.role, 'member');
  assert.deepEqual(admitCalls, [{ manual: false, inviteId: 'sample' }]);
});

test('trusted resume bypasses manual approval when manualApproval is ON', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const transport = createLocalTransport(port);
  const hostEvents = inbox(), resumeEvents = inbox();
  const admitCalls: Array<{ manual: boolean; membership?: string; inviteId: string }> = [];
  let storedToken = '';
  let host: Awaited<ReturnType<typeof startSpaceHost>> | undefined;
  let ws: WebSocket | undefined;
  t.after(async () => { ws?.close(); host?.close(); await server.stop(); });

  host = await startSpaceHost(spaceId, {
    describe: async () => ({ ...descriptor, manualApproval: true }),
    proof: async (id, nonce, token) => {
      if (token) storedToken = token;
      return createHmac('sha256', createHash('sha256').update(storedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async (_id, join, manual) => {
      admitCalls.push({ manual, membership: join.membership, inviteId: join.inviteId });
      return 'viewer';
    },
    disconnect: async () => {},
  }, hostEvents.notify, transport);

  const ready = await hostEvents.next();
  assert.equal(ready.type, 'ready');

  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
  const pubRaw = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  const publicKeyB64 = Buffer.from(pubRaw).toString('base64url');
  const deviceId = 'trusted-device-1';
  ws = transport.socket('wss://dd.denbych.com/ws/v1/spaces');
  ws.onmessage = async ({ data }) => {
    const msg = JSON.parse(String(data));
    resumeEvents.notify(msg);
    if (msg.type === 'CHALLENGE') {
      const payload = `dd-space-device-v1:resume:${spaceId}:resume:${msg.nonce}:${deviceId}:${publicKeyB64}`;
      const sig = await crypto.subtle.sign(
        { name: 'ECDSA', hash: 'SHA-256' },
        pair.privateKey,
        new TextEncoder().encode(payload),
      );
      ws?.send(JSON.stringify({
        type: 'SPACE_JOIN',
        spaceId,
        inviteId: 'resume',
        deviceId,
        displayName: 'Trusted Device',
        isGuest: false,
        publicKeyB64,
        membership: 'resume',
        signature: Buffer.from(sig).toString('base64url'),
      }));
    }
  };

  assert.equal((await resumeEvents.next()).type, 'CHALLENGE');
  assert.equal((await resumeEvents.next()).type, 'SPACE_JOIN_PENDING');
  const admittedMsg = await resumeEvents.next();
  assert.equal(admittedMsg.type, 'SPACE_ADMITTED');
  assert.equal(admittedMsg.role, 'viewer');
  const hostEvent = await hostEvents.next();
  assert.equal(hostEvent.type, 'admitted');
  assert.equal(hostEvent.peerId, deviceId);
  assert.deepEqual(admitCalls, [{ manual: false, membership: 'resume', inviteId: 'resume' }]);
});

test('201 persists credential before WS opens, restart 409 does not overwrite, and 409 SPACE_CLOSED fails', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const transport = createLocalTransport(port);
  t.after(async () => { await server.stop(); });

  const order: string[] = [];
  let savedToken: string | null = null;
  let saveCalls = 0;
  const hostEvents = inbox();

  const firstHost = await startSpaceHost(spaceId, {
    describe: async () => ({ ...descriptor, manualApproval: true }),
    saveCredential: async (_id, origin, token) => {
      assert.equal(origin, 'https://dd.denbych.com');
      order.push('save');
      savedToken = token;
      saveCalls += 1;
    },
    proof: async (id, nonce) => {
      order.push('proof');
      assert.ok(savedToken);
      return createHmac('sha256', createHash('sha256').update(savedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async () => 'viewer',
    disconnect: async () => {},
  }, hostEvents.notify, {
    post: transport.post,
    socket: url => {
      order.push('socket');
      return transport.socket(url);
    },
  });

  const ready1 = await hostEvents.next();
  assert.equal(ready1.type, 'ready');
  assert.equal(ready1.hostControlAvailable, true);
  assert.deepEqual(order.slice(0, 3), ['save', 'socket', 'proof']);
  assert.equal(saveCalls, 1);
  hostEvents.notify({ type: 'marker' } as never);
  firstHost.close();
  await hostEvents.next(); // ended
  await hostEvents.next(); // marker

  // Simulate restart: server already has room -> 409 SPACE_EXISTS, must NOT call saveCredential.
  const secondHost = await startSpaceHost(spaceId, {
    describe: async () => ({ ...descriptor, manualApproval: true }),
    saveCredential: async () => {
      saveCalls += 1;
      throw new Error('must not overwrite existing credential on 409');
    },
    proof: async (id, nonce) => {
      assert.ok(savedToken);
      return createHmac('sha256', createHash('sha256').update(savedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex');
    },
    admit: async () => 'viewer',
    disconnect: async () => {},
  }, hostEvents.notify, transport);
  const ready2 = await hostEvents.next();
  assert.equal(ready2.type, 'ready');
  assert.equal(ready2.hostControlAvailable, false);
  assert.equal(saveCalls, 1);
  secondHost.close();

  // 409 SPACE_CLOSED is rejected instead of treating room as active.
  await assert.rejects(
    () => startSpaceHost(spaceId, {
      describe: async () => descriptor,
      proof: async () => 'unused',
      admit: async () => 'viewer',
      disconnect: async () => {},
    }, () => {}, {
      post: async () => Response.json({ error: 'SPACE_CLOSED' }, { status: 409 }),
      socket: () => { throw new Error('socket must not open'); },
    }),
    /SPACE_CLOSED/,
  );
});

test('missing key and secret store unavailable codes propagate distinctly from proof callback', async () => {
  for (const code of ['HOST_CREDENTIAL_MISSING', 'SECRET_STORE_UNAVAILABLE']) {
    const events = inbox();
    let socket!: { close(): void; onmessage?: (ev: { data: string }) => void; send(): void };
    socket = { close() {}, send() {} };
    await startSpaceHost(spaceId, {
      describe: async () => descriptor,
      register: async () => ({ outcome: 'existing', credentialState: 'missing' }),
      proof: async () => {
        const err = new Error('credential failure') as Error & { code: string };
        err.code = code;
        throw err;
      },
      admit: async () => 'viewer',
      disconnect: async () => {},
    }, events.notify, {
      post: async () => { throw new Error('transport.post must not run when register is provided'); },
      socket: () => socket as unknown as WebSocket,
    });
    socket.onmessage?.({ data: JSON.stringify({ type: 'CHALLENGE', nonce: '0'.repeat(64) }) });
    assert.deepEqual(await events.next(), { type: 'ended', code });
  }
});

test('local signaling lifecycle: 201 -> restart 409 -> pause -> save on pause -> reopen -> delete', { timeout: 10000 }, async t => {
  const server = createSignalingServer({ sweepIntervalMs: 0 });
  const { port } = await server.start(0, '127.0.0.1');
  const base = 'http://127.0.0.1:' + port;
  const transport = createLocalTransport(port);
  t.after(async () => { await server.stop(); });

  const boardId = 'win-lifecycle-board';
  const boardInvite = `https://dd.denbych.com/space/${boardId}?i=inv1#${randomBytes(32).toString('base64url')}`;
  const boardDesc = {
    spaceId: boardId,
    inviteUrl: boardInvite,
    organizerDeviceId: 'win-org',
    organizerPublicKeyB64: randomBytes(65).toString('base64url'),
    expiresAtMs: Date.now() + 86_400_000,
    manualApproval: false,
  };
  let storedToken = '';
  const hostEvents = inbox();
  const guestEvents = inbox();

  const makePolicy = () => ({
    describe: async () => boardDesc,
    saveCredential: async (_id: string, _origin: string, token: string) => {
      storedToken = token;
    },
    proof: async (id: string, nonce: string) =>
      createHmac('sha256', createHash('sha256').update(storedToken).digest())
        .update('dd-space-host-v1:' + id + ':' + nonce).digest('hex'),
    admit: async () => 'member' as const,
    disconnect: async () => {},
  });

  // 201 create + guest joins
  const h1 = await startSpaceHost(boardId, makePolicy(), hostEvents.notify, transport);
  const r1 = await hostEvents.next();
  assert.equal(r1.type, 'ready');
  assert.ok(storedToken.length === 43);
  const g1 = joinSpaceGuest(boardInvite, 'Guest', r1.pin, guestEvents.notify, transport.socket);
  assert.equal((await guestEvents.next()).type, 'checking');
  assert.equal((await guestEvents.next()).type, 'admitted');
  assert.equal((await hostEvents.next()).type, 'admitted');

  // Pause disconnects guest and host
  const pauseRes = await fetch(`${base}/api/v1/spaces/${boardId}/pause`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${storedToken}` },
  });
  assert.equal(pauseRes.status, 200);
  const pauseBody = await pauseRes.json();
  assert.equal(pauseBody.state, 'paused');
  assert.equal(pauseBody.expiresAtMs, boardDesc.expiresAtMs);
  assert.deepEqual(await guestEvents.next(), { type: 'ended', code: 'SPACE_PAUSED' });
  assert.deepEqual(await hostEvents.next(), { type: 'ended', code: 'SPACE_PAUSED' });
  g1.close();
  h1.close();

  // Save on pause removes expiry without reopening the room
  const saveRes = await fetch(`${base}/api/v1/spaces/${boardId}/save`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${storedToken}` },
  });
  assert.equal(saveRes.status, 200);
  assert.deepEqual(await saveRes.json(), { state: 'paused', expiresAtMs: null });

  // Reopen allows host to authenticate again with saved token (after 409)
  const reopenRes = await fetch(`${base}/api/v1/spaces/${boardId}/reopen`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${storedToken}` },
  });
  assert.equal(reopenRes.status, 200);
  assert.deepEqual(await reopenRes.json(), { state: 'active', expiresAtMs: null });

  const h2 = await startSpaceHost(boardId, {
    ...makePolicy(),
    saveCredential: async () => { throw new Error('must not overwrite on 409'); },
  }, hostEvents.notify, transport);
  const r2 = await hostEvents.next();
  assert.equal(r2.type, 'ready');

  // Delete terminates room permanently
  const delRes = await fetch(`${base}/api/v1/spaces/${boardId}`, {
    method: 'DELETE',
    headers: { Authorization: `Bearer ${storedToken}` },
  });
  assert.equal(delRes.status, 200);
  assert.deepEqual(await delRes.json(), { ok: true, state: 'closed' });
  assert.deepEqual(await hostEvents.next(), { type: 'ended', code: 'SPACE_CLOSED' });
  h2.close();

  // Closed room cannot be reopened (410 SPACE_CLOSED)
  const reopenAfterDel = await fetch(`${base}/api/v1/spaces/${boardId}/reopen`, {
    method: 'POST',
    headers: { Authorization: `Bearer ${storedToken}` },
  });
  assert.equal(reopenAfterDel.status, 410);
});
