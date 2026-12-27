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
  for (const first of [true, false]) {
    guest = spawn(process.argv[3], first ? ['--webrtc', '--first-visit'] : ['--webrtc'],
      { stdio: ['pipe', 'pipe', 'inherit'] });
    const done = once(guest, 'exit');
    const commands = [];
    createInterface({ input: guest.stdout }).on('line', line => {
      const command = new Map([['MOVE-ZONE', 'move-zone'], ['DISSOLVE', 'dissolve'], ['READY', 'edit']]).get(line);
      if (command) {
        commands.push(command);
        host.stdin.write(command + '\n');
      } else console.log(line);
    });
    guest.stdin.end(value + '\n');
    assert.equal((await done)[0], 0);
    assert.deepEqual(commands, first ? ['move-zone'] : ['dissolve', 'edit']);
  }
} finally {
  if (host.exitCode === null && !host.signalCode) {
    const stopped = once(host, 'exit');
    host.stdin.end('stop\n');
    await stopped;
  }
  clearTimeout(timer);
  await server.stop();
}
