import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import assert from 'node:assert/strict';
import { createSignalingServer } from '../src/server.mjs';

const server = createSignalingServer({ iceServers: [] });
const { port } = await server.start(0, '127.0.0.1');
const host = spawn(process.argv[2], [String(port)], { stdio: ['pipe', 'pipe', 'inherit'] });
const lines = createInterface({ input: host.stdout })[Symbol.asyncIterator]();
let guest;
const timer = setTimeout(() => { host.kill(); guest?.kill(); }, 30000);
try {
  host.stdin.write('seed\n');
  const { value } = await lines.next();
  assert.ok(value);
  guest = spawn(process.argv[3], ['--webrtc'], { stdio: ['pipe', 'inherit', 'inherit'] });
  const done = once(guest, 'exit');
  guest.stdin.end(value + '\n');
  assert.equal((await done)[0], 0);
} finally {
  if (host.exitCode === null && !host.signalCode) {
    const stopped = once(host, 'exit');
    host.stdin.end('stop\n');
    await stopped;
  }
  clearTimeout(timer);
  await server.stop();
}
