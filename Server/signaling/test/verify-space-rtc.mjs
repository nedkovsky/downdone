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

// Phase 3: live WebRTC two-writer concurrent conflict, zone-vs-child race,
// duplicate replay, disconnect-after-write unknown, new-identity retry rejection,
// host restart persistence, and revoke during pending write.
{
  const twoServer = createSignalingServer({ iceServers: [] });
  const { port: tPort } = await twoServer.start(0, '127.0.0.1');
  const children = [];
  const spawnTracked = (bin, args) => {
    const proc = spawn(bin, args, { stdio: ['pipe', 'pipe', 'inherit'] });
    children.push(proc);
    return proc;
  };
  const killAll = () => {
    for (const proc of children) {
      if (proc.exitCode === null && !proc.signalCode) proc.kill();
    }
  };
  const phaseTimer = setTimeout(() => { killAll(); }, 45000);

  const makeJsonClient = (proc, label) => {
    const queue = [];
    const waiters = [];
    let closed = false;
    const failAll = err => {
      closed = true;
      while (waiters.length) waiters.shift().reject(err);
    };
    const rl = createInterface({ input: proc.stdout });
    rl.on('line', line => {
      let parsed;
      try { parsed = JSON.parse(line); } catch { console.log(`[${label}] ${line}`); return; }
      const idx = waiters.findIndex(w => w.pred(parsed));
      if (idx >= 0) {
        const w = waiters.splice(idx, 1)[0];
        clearTimeout(w.timer);
        w.resolve(parsed);
      } else {
        queue.push(parsed);
      }
    });
    proc.once('exit', (code, signal) => failAll(new Error(`${label} exited (code=${code}, signal=${signal})`)));
    return {
      proc,
      send: text => proc.stdin.write(text + '\n'),
      next(pred = () => true, timeoutMs = 15000) {
        const qIdx = queue.findIndex(pred);
        if (qIdx >= 0) return Promise.resolve(queue.splice(qIdx, 1)[0]);
        if (closed) return Promise.reject(new Error(`${label} already exited`));
        return new Promise((resolve, reject) => {
          const w = {
            pred, resolve, reject,
            timer: setTimeout(() => {
              const i = waiters.indexOf(w);
              if (i >= 0) waiters.splice(i, 1);
              reject(new Error(`${label} timed out waiting for event`));
            }, timeoutMs),
          };
          waiters.push(w);
        });
      },
      async stop() {
        if (proc.exitCode === null && !proc.signalCode) {
          const exited = once(proc, 'exit');
          try { proc.stdin.end('stop\n'); } catch {}
          await Promise.race([exited, new Promise(r => setTimeout(() => { proc.kill(); r(); }, 3000))]);
        }
      },
    };
  };

  try {
    const tHost = makeJsonClient(spawnTracked(process.argv[2], [String(tPort)]), 'two-host');
    tHost.send('seed-two-writers');
    const seed = await tHost.next(m => m.url && m.pin);
    const rev0 = BigInt(seed.revision);
    const opLog0 = Number(seed.opLogCount);
    const zoneRev0 = BigInt(seed.zoneRev);
    const childRev0 = BigInt(seed.childRev);
    const childId = seed.childId;
    const hostDeviceId = seed.hostDeviceId;

    const startWriter = async (name, inviteUrl, invitePin) => {
      const client = makeJsonClient(spawnTracked(process.argv[3], ['--two-writer']), name);
      client.send(JSON.stringify({ url: inviteUrl, pin: invitePin, name }));
      const ready = await client.next(m => m.event === 'READY');
      assert.equal(ready.supportsZoneCommands, true, `${name} must see zone_commands_version=1`);
      return { client, ready };
    };

    const { client: writerA, ready: readyA } = await startWriter('WriterA', seed.url, seed.pin);
    const { client: writerB, ready: readyB } = await startWriter('WriterB', seed.url, seed.pin);
    assert.equal(readyA.revision, seed.revision);
    assert.equal(readyB.revision, seed.revision);
    assert.equal(readyA.zoneRev, seed.zoneRev);
    assert.equal(readyB.zoneRev, seed.zoneRev);
    assert.equal(readyA.childRev, seed.childRev);
    assert.equal(readyB.childRev, seed.childRev);

    // Scenario 1: Same-base concurrent move_zone conflict (1 applied, 1 conflict, +1 rev, +1 opLog, no auto-retry).
    writerB.send('hold-changes on');
    await writerB.next(m => m.event === 'HOLD' && m.on === true);

    writerA.send('move-zone 220.5 180.25');
    const resA1 = await writerA.next(m => m.event === 'RESULT');
    assert.equal(resA1.status, 'applied');
    assert.equal(resA1.revision, String(rev0 + 1n));
    assert.equal(resA1.synced, true);

    writerB.send('move-zone 340 210');
    const resB1 = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resB1.status, 'conflict');
    assert.equal(resB1.revision, String(rev0 + 1n));

    writerB.send('hold-changes off');
    await writerB.next(m => m.event === 'HOLD' && m.on === false);
    writerB.send(`wait-rev ${rev0 + 1n}`);
    const syncedB1 = await writerB.next(m => m.event === 'SYNCED');
    writerA.send('state');
    const stateA1 = await writerA.next(m => m.event === 'STATE');
    tHost.send('inspect-two-writers');
    const host1 = await tHost.next(m => m.opLogCount !== undefined);

    assert.equal(host1.revision, String(rev0 + 1n));
    assert.equal(Number(host1.opLogCount), opLog0 + 1);
    assert.equal(Number(host1.zoneX), 220.5);
    assert.equal(Number(host1.zoneY), 180.25);
    assert.equal(host1.zoneRev, String(zoneRev0 + 1n));
    assert.equal(Number(host1.childX), 240.5);
    assert.equal(Number(host1.childY), 210.25);
    assert.equal(host1.childRev, String(childRev0));
    assert.equal(host1.childAuthor, hostDeviceId);
    assert.equal(stateA1.revision, host1.revision);
    assert.equal(syncedB1.revision, host1.revision);
    assert.equal(Number(stateA1.zoneX), 220.5);
    assert.equal(Number(syncedB1.zoneX), 220.5);
    assert.equal(Number(stateA1.childX), 240.5);
    assert.equal(Number(syncedB1.childX), 240.5);
    console.log('PASS Phase 3.1: same-base concurrent zone move (1 applied, 1 conflict, converged)');

    // Scenario 2: Post-refresh success + zone-vs-child stale-base race + duplicate replay.
    writerB.send('move-zone 260 190');
    const resB2 = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resB2.status, 'applied');
    assert.equal(resB2.revision, String(rev0 + 2n));
    assert.equal(resB2.synced, true);

    writerB.send('hold-changes on');
    await writerB.next(m => m.event === 'HOLD' && m.on === true);

    writerA.send('move-zone 300 200');
    const resA2 = await writerA.next(m => m.event === 'RESULT');
    assert.equal(resA2.status, 'applied');
    assert.equal(resA2.revision, String(rev0 + 3n));
    assert.equal(resA2.synced, true);

    // WriterB still holds stale base (rev0 + 2) when trying to move child-note -> conflict!
    writerB.send(`move-child ${childId} 350 250`);
    const resBChildConflict = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBChildConflict.status, 'conflict');
    assert.equal(resBChildConflict.revision, String(rev0 + 3n));

    writerB.send('hold-changes off');
    await writerB.next(m => m.event === 'HOLD' && m.on === false);
    writerB.send(`wait-rev ${rev0 + 3n}`);
    await writerB.next(m => m.event === 'SYNCED');

    writerB.send(`move-child ${childId} 350 250`);
    const resBChildOk = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBChildOk.status, 'applied');
    assert.equal(resBChildOk.revision, String(rev0 + 4n));
    assert.equal(resBChildOk.synced, true);

    // Explicit duplicate replay of exact saved bytes & id produces duplicate and zero new opLog entries.
    writerB.send('retry-last');
    const resBDup = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBDup.status, 'duplicate');
    assert.equal(resBDup.revision, String(rev0 + 4n));
    assert.equal(resBDup.synced, true);

    tHost.send('inspect-two-writers');
    const host2 = await tHost.next(m => m.opLogCount !== undefined);
    assert.equal(host2.revision, String(rev0 + 4n));
    assert.equal(Number(host2.opLogCount), opLog0 + 4);
    assert.equal(Number(host2.zoneX), 300);
    assert.equal(Number(host2.zoneY), 200);
    assert.equal(host2.zoneRev, String(zoneRev0 + 4n));
    assert.equal(Number(host2.childX), 350);
    assert.equal(Number(host2.childY), 250);
    assert.equal(host2.childRev, String(childRev0 + 1n));
    assert.equal(host2.childZone, 'shared-zone');
    assert.equal(host2.childAuthor, hostDeviceId);
    assert.equal(host2.looseExists, 'true');
    console.log('PASS Phase 3.2: post-refresh move, zone-vs-child race, duplicate replay (zero extra opLog)');

    // Scenario 3a: Disconnect after write before ACK -> unknown + new identity retry rejected.
    writerA.send('drop-incoming-after-send on');
    await writerA.next(m => m.event === 'DROP-ARMED');
    writerA.send('move-zone 410 275');
    await writerA.next(m => m.event === 'CMD-SENT');

    // Confirm host applied & WriterB synced rev0 + 5 BEFORE dropping WriterA.
    writerB.send(`wait-rev ${rev0 + 5n}`);
    const syncedB5 = await writerB.next(m => m.event === 'SYNCED');
    assert.equal(Number(syncedB5.zoneX), 410);
    assert.equal(Number(syncedB5.zoneY), 275);
    assert.equal(Number(syncedB5.childX), 460);
    assert.equal(Number(syncedB5.childY), 325);

    writerA.send('force-close');
    const resAUnk = await writerA.next(m => m.event === 'RESULT');
    assert.equal(resAUnk.status, 'unknown');
    assert.equal(resAUnk.synced, false);
    assert.ok(resAUnk.preparedB64);
    await writerA.stop();

    const { client: writerA2, ready: readyA2 } = await startWriter('WriterA2', seed.url, seed.pin);
    tHost.send('inspect-two-writers');
    const hostA2 = await tHost.next(m => m.opLogCount !== undefined);
    assert.ok(BigInt(readyA2.revision) >= rev0 + 5n);
    assert.equal(readyA2.revision, hostA2.revision);
    assert.equal(Number(hostA2.opLogCount), opLog0 + 5);
    assert.equal(Number(readyA2.zoneX), 410);
    assert.equal(Number(readyA2.childX), 460);
    writerA2.send(`retry-prepared ${resAUnk.preparedB64}`);
    await writerA2.next(m => m.event === 'RETRY-REJECTED');
    await writerA2.stop();
    await writerB.stop();
    console.log('PASS Phase 3.3a: disconnect before ACK -> unknown, recovery, new-identity retry rejected');

    // Scenario 3b: Host pause + save + restart on same temporary store preserves zones, positions, authorship, loose note.
    tHost.send('pause');
    const paused = await tHost.next(m => m.state === 'paused');
    assert.equal(paused.state, 'paused');
    tHost.send('save');
    const saved = await tHost.next(m => m.state === 'paused');
    assert.equal(saved.state, 'paused');
    tHost.send('restart');
    const restarted = await tHost.next(m => m.url && m.pin);
    tHost.send('inspect-two-writers');
    const hostRestart = await tHost.next(m => m.opLogCount !== undefined);
    assert.ok(BigInt(hostRestart.revision) >= rev0 + 5n);
    assert.equal(Number(hostRestart.opLogCount), opLog0 + 5);
    const { client: writerRestart, ready: readyRestart } = await startWriter('WriterRestart', restarted.url, restarted.pin);
    assert.equal(readyRestart.revision, hostRestart.revision);
    assert.equal(Number(readyRestart.zoneX), 410);
    assert.equal(Number(readyRestart.zoneY), 275);
    assert.equal(Number(readyRestart.childX), 460);
    assert.equal(Number(readyRestart.childY), 325);
    assert.equal(readyRestart.childAuthor, hostDeviceId);
    assert.equal(readyRestart.looseExists, true);
    await writerRestart.stop();
    console.log('PASS Phase 3.3b: host save and restart preserve canvas state and authorship');

    // Scenario 3c: Revoke during pending write -> unknown + SPACE_ACCESS_DENIED + cannot send further writes.
    const { client: writerRevoke, ready: readyRevoke } = await startWriter('WriterRevoke', restarted.url, restarted.pin);
    writerRevoke.send('drop-incoming-after-send on');
    await writerRevoke.next(m => m.event === 'DROP-ARMED');
    writerRevoke.send('move-zone 420 280');
    await writerRevoke.next(m => m.event === 'CMD-SENT');
    tHost.send(`revoke-device ${readyRevoke.deviceId}`);
    const revokedReply = await tHost.next(m => m.revoked === 'true');
    assert.equal(revokedReply.revoked, 'true');
    const revRes = await writerRevoke.next(m => m.event === 'RESULT');
    assert.equal(revRes.status, 'unknown');
    assert.equal(revRes.synced, false);
    const revEnded = await writerRevoke.next(m => m.event === 'ENDED');
    assert.ok(revEnded.code);
    writerRevoke.send('can-send');
    const canSendAfter = await writerRevoke.next(m => m.event === 'CAN-SEND');
    assert.equal(canSendAfter.value, false);
    await writerRevoke.stop();
    console.log('PASS Phase 3.3c: revoke during pending write resolves unknown and disables further sends');

    await tHost.stop();
  } finally {
    killAll();
    clearTimeout(phaseTimer);
    await twoServer.stop();
  }
}
