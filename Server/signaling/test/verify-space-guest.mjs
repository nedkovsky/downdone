import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash, createHmac, randomBytes } from 'node:crypto';
import { on, once } from 'node:events';
import { createSignalingServer } from '../src/server.mjs';

const server = createSignalingServer({ sweepIntervalMs: 0 });
const { port } = await server.start(0, '127.0.0.1');
const base = 'http://127.0.0.1:' + port;
const spaceId = 'swift-guest-test';
const inviteId = 'invite-001';
const secret = randomBytes(32);
let host, guest;
const deadline = setTimeout(() => {
  guest?.kill();
  host?.close();
  throw new Error('Guest signaling timed out');
}, 25000);

try {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
  const rawKey = await crypto.subtle.exportKey('raw', pair.publicKey);
  const response = await fetch(base + '/api/v1/spaces', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ spaceId, organizerDeviceId: 'test-host', organizerPublicKeyB64: Buffer.from(rawKey).toString('base64url') }),
  });
  assert.equal(response.status, 201);
  const { hostToken } = await response.json();
  host = new WebSocket('ws://127.0.0.1:' + port + '/ws/v1/spaces');
  const messages = on(host, 'message');
  const receive = async () => JSON.parse((await messages.next()).value[0].data);
  const { nonce } = await receive();
  const proof = createHmac('sha256', createHash('sha256').update(hostToken).digest())
    .update('dd-space-host-v1:' + spaceId + ':' + nonce).digest('hex');
  host.send(JSON.stringify({ type: 'SPACE_AUTH_HOST', spaceId, proof }));
  assert.equal((await receive()).type, 'SPACE_HOST_OK');
  guest = spawn(process.argv[2], [], { stdio: ['pipe', 'inherit', 'inherit'] });
  const exit = once(guest, 'exit');
  const url = base + '/space/' + spaceId + '?i=' + inviteId + '#' + secret.toString('base64url');
  guest.stdin.end(JSON.stringify({ url, pin: '0021' }) + '\n');
  const request = await receive();
  assert.equal(request.type, 'SPACE_JOIN_REQUEST');
  assert.equal(request.isGuest, true);
  const { peerId, requestId, publicKeyB64 } = request;
  const box = Buffer.from(request.proof, 'base64url');
  const key = await crypto.subtle.importKey('raw', secret, 'AES-GCM', false, ['decrypt']);
  const additionalData = Buffer.from(['dd-space-pin-v1', spaceId, inviteId, requestId, peerId, publicKeyB64].join(':'));
  const clear = await crypto.subtle.decrypt({ name: 'AES-GCM', iv: box.subarray(0, 12), additionalData }, key, box.subarray(12));
  assert.ok(Buffer.from(clear).equals(Buffer.from('0021')));
  host.send(JSON.stringify({ type: 'SPACE_APPROVAL_PENDING', peerId, requestId }));
  host.send(JSON.stringify({ type: 'SPACE_ADMIT_PEER', peerId, requestId, role: 'viewer' }));
  host.send(JSON.stringify({ type: 'SPACE_OFFER', toPeerId: peerId, sdp: 'v=0' }));
  const answer = await receive();
  assert.equal(answer.type, 'SPACE_ANSWER');
  const guestKey = await crypto.subtle.importKey('raw', Buffer.from(publicKeyB64, 'base64url'),
    { name: 'ECDSA', namedCurve: 'P-256' }, false, ['verify']);
  const signed = Buffer.from(['dd-space-answer-v1', spaceId, requestId, peerId, answer.sdp].join(':'));
  assert.ok(await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, guestKey,
    Buffer.from(answer.signature, 'base64url'), signed));
  host.send(JSON.stringify({ type: 'SPACE_ICE_CANDIDATE', toPeerId: peerId, candidate: 'test', sdpMid: '0', sdpMLineIndex: 0 }));
  const ice = await receive();
  assert.equal(ice.type, 'SPACE_ICE_CANDIDATE');
  assert.equal(ice.candidate, 'test');
  assert.equal(ice.sdpMLineIndex, 0);
  const pause = await fetch(base + '/api/v1/spaces/' + spaceId + '/pause', {
    method: 'POST', headers: { Authorization: 'Bearer ' + hostToken },
  });
  assert.equal(pause.status, 200);
  assert.equal((await exit)[0], 0);
} finally {
  clearTimeout(deadline);
  if (guest?.exitCode === null) guest.kill();
  host?.close();
  await server.stop();
}
