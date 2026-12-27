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

// Phase 2: live WebRTC SPACE_ZONE_COMMAND verification (host + unmodified reader + writer).
{
  const zoneServer = createSignalingServer({ iceServers: [] });
  const { port: zPort } = await zoneServer.start(0, '127.0.0.1');
  const zHost = spawn(process.argv[2], [String(zPort)], { stdio: ['pipe', 'pipe', 'inherit'] });
  const zLines = createInterface({ input: zHost.stdout })[Symbol.asyncIterator]();
  let reader;
  let writer;
  const zTimer = setTimeout(() => {
    zHost.kill();
    reader?.kill();
    writer?.kill();
  }, 30000);
  try {
    zHost.stdin.write('seed-zone-rtc\n');
    const { value: inviteLine } = await zLines.next();
    assert.ok(inviteLine);
    reader = spawn(process.argv[3], ['--zone-reader'], { stdio: ['pipe', 'pipe', 'inherit'] });
    const readerDone = once(reader, 'exit');
    const readerReady = new Promise((resolve, reject) => {
      let settled = false;
      const rl = createInterface({ input: reader.stdout });
      rl.on('line', line => {
        if (line === 'READER-READY') {
          if (!settled) { settled = true; resolve(); }
        } else console.log(line);
      });
      reader.once('exit', (code, signal) => {
        if (!settled) {
          settled = true;
          reject(new Error(`zone reader exited before READER-READY (code=${code}, signal=${signal})`));
        }
      });
    });
    reader.stdin.end(inviteLine + '\n');
    await readerReady;
    writer = spawn(process.argv[3], ['--zone-writer'], { stdio: ['pipe', 'pipe', 'inherit'] });
    const writerDone = once(writer, 'exit');
    createInterface({ input: writer.stdout }).on('line', line => console.log(line));
    writer.stdin.end(inviteLine + '\n');
    assert.equal((await writerDone)[0], 0);
    assert.equal((await readerDone)[0], 0);
    zHost.stdin.write('assert-zone-rtc\n');
    const { value: checkLine } = await zLines.next();
    assert.equal(JSON.parse(checkLine).ok, 'true');
  } finally {
    if (reader && reader.exitCode === null && !reader.signalCode) reader.kill();
    if (writer && writer.exitCode === null && !writer.signalCode) writer.kill();
    if (zHost.exitCode === null && !zHost.signalCode) {
      const stopped = once(zHost, 'exit');
      zHost.stdin.end('stop\n');
      await stopped;
    }
    clearTimeout(zTimer);
    await zoneServer.stop();
  }
}
