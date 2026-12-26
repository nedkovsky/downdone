import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { createSignalingServer } from '../src/server.mjs';
import { parseSpaceInviteLocation } from '../public/assets/space-app.js';
import { buildSpaceJoin, buildSpaceResume } from '../public/assets/space-join.js';

const server = createSignalingServer({ sweepIntervalMs: 0, rateLimits: { spaceJoin: { windowMs: 60000, max: 20 } } });
const { port } = await server.start(0, '127.0.0.1');
const host = spawn(process.argv[2], [String(port)], { stdio: ['pipe', 'pipe', 'inherit'] });
const lines = createInterface({ input: host.stdout })[Symbol.asyncIterator]();
const sockets = [];
const timeout = setTimeout(() => { host.kill(); for (const ws of sockets) ws.close(); }, 20000);
async function credentials(cmd = 'read') {
  host.stdin.write(cmd + '\n');
  const { value } = await lines.next();
  if (!value) throw new Error('Native host disconnected');
  const { url, pin, members, state } = JSON.parse(value);
  if (state) return state;
  const link = new URL(url);
  assert.match(pin, /^[0-9]{4}$/);
  const parsed = parseSpaceInviteLocation(link.pathname, link.search, link.hash);
  assert.equal(parsed.ok, true);
  return { ...parsed, pin, members };
}
async function join(invite, expected, replay, decision) {
  const ws = new WebSocket('ws://127.0.0.1:' + port + '/ws/v1/spaces');
  sockets.push(ws);
  let request, waited = false;
  await new Promise((resolve, reject) => {
    ws.onclose = () => reject(new Error('Closed before admission decision'));
    ws.onerror = () => reject(new Error('WebSocket error'));
    ws.onmessage = async ({ data }) => {
      try {
        const msg = JSON.parse(data);
        if (msg.type === 'CHALLENGE') {
          request = typeof replay === "function" ? await replay(msg.nonce) : replay ?? await buildSpaceJoin({ ...invite, nonce: msg.nonce, displayName: 'Guest' });
          ws.send(JSON.stringify(request));
        } else if (msg.type === 'SPACE_APPROVAL_PENDING') {
          waited = true;
          assert.ok(decision);
          await credentials(decision);
        } else if (msg.type !== 'SPACE_JOIN_PENDING') {
          if (decision) assert.ok(waited);
          assert.equal(msg.type, expected);
          if (expected === 'SPACE_ADMITTED') assert.equal(msg.role, 'member');
          resolve();
        }
      } catch (e) { reject(e); }
    };
  });
  return request;
}
try {
  const first = await credentials();
  const wrong = { ...first, pin: first.pin === '0000' ? '0001' : '0000' };
  await join(wrong, 'SPACE_ACCESS_DENIED');
  const stale = await buildSpaceJoin({ ...first, nonce: '0'.repeat(64), displayName: 'Guest' });
  await join(first, 'SPACE_ACCESS_DENIED', stale);
  assert.equal((await credentials()).members, '1');
  const accepted = await join({ ...first, remember: true }, 'SPACE_ADMITTED');
  await join(first, 'ERROR', accepted);
  const next = await credentials('rotate');
  assert.equal(next.members, '2');
  assert.ok(next.pin !== first.pin && next.secretB64 !== first.secretB64);
  await join(first, 'SPACE_ACCESS_DENIED');
  await join(next, 'SPACE_ADMITTED');
  assert.equal((await credentials()).members, '3');
  sockets.at(-1).close();
  for (let i = 0; i < 50 && (await credentials()).members !== '2'; i++) {
    await new Promise(resolve => setTimeout(resolve, 20));
  }
  assert.equal((await credentials()).members, '2');
  await credentials('manual');
  await join(next, 'SPACE_ACCESS_DENIED', null, 'deny');
  await join(next, 'SPACE_ADMITTED', null, 'approve');
  assert.equal(await credentials('pause'), 'paused');
  assert.equal(await credentials('save'), 'paused');
  const restored = await credentials('restart');
  assert.equal(restored.spaceId, first.spaceId);
  assert.equal(restored.members, '2');
  const resume = nonce => buildSpaceResume(accepted, nonce);
  await join(restored, 'SPACE_ACCESS_DENIED', await resume('0'.repeat(64)));
  const returned = await join(restored, 'SPACE_ADMITTED', resume);
  const returningSocket = sockets.at(-1);
  const closed = once(returningSocket, 'close');
  returningSocket.close();
  await closed;
  await join(restored, 'SPACE_ACCESS_DENIED', returned);
  await join(restored, 'SPACE_ADMITTED', resume);
  const revoked = once(sockets.at(-1), 'close');
  const fresh = await credentials('revoke');
  assert.equal((await revoked)[0].code, 4003);
  assert.ok(fresh.inviteId !== restored.inviteId);
  await join(restored, 'SPACE_ACCESS_DENIED');
  await join(restored, 'SPACE_ACCESS_DENIED', resume);
  console.log('PASS trusted return after rotation and reopen without PIN, rejected replay and revoked device');
  await join(next, 'SPACE_ACCESS_DENIED');
  await join(fresh, 'SPACE_ADMITTED', null, 'approve');
  await credentials('auto');
  await join(fresh, 'SPACE_ADMITTED');
  assert.equal(await credentials('delete'), 'deleted');
  console.log('PASS manual decisions, pause, save temporary board, manager restart, reopen, automatic join and delete');
  console.log('PASS Swift host + WebCrypto guest: wrong PIN, stale challenge, admission, duplicate device, rotation, stale link, guest disconnect');
} finally {
  for (const ws of sockets) ws.close();
  if (host.exitCode === null && !host.signalCode) {
    const exit = once(host, 'exit');
    host.stdin.end('stop\n');
    await exit;
  }
  clearTimeout(timeout);
  await server.stop();
}
