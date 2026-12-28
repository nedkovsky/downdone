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
      while (waiters.length) {
        const w = waiters.shift();
        clearTimeout(w.timer);
        w.reject(err);
      }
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
          let killTimer;
          await Promise.race([
            exited,
            new Promise(r => { killTimer = setTimeout(() => { proc.kill(); r(); }, 3000); }),
          ]);
          clearTimeout(killTimer);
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

    // Both channels must be open before the first lossy sample.
    async function cursorReady(client) {
      client.send('cursor-ready');
      assert.equal((await client.next(m => m.event === 'CURSOR-READY')).ok, true);
    }
    await Promise.all([cursorReady(writerA), cursorReady(writerB)]);
    const cursorAt = (client, id, x, y) => client.next(m =>
      m.event === 'CURSOR' && m.peerId === id && m.x === x && m.y === y, 4000);
    writerA.send('cursor 11.25 -15');
    writerB.send('cursor -9.5 71');
    const [fromA, fromB] = await Promise.all([
      cursorAt(writerB, readyA.deviceId, 11.25, -15),
      cursorAt(writerA, readyB.deviceId, -9.5, 71),
    ]);
    assert.equal(fromA.name, 'WriterA');
    assert.equal(fromB.name, 'WriterB');
    tHost.send('cursor');
    assert.equal((await tHost.next(m => m.cursor)).cursor, 'sent');
    await Promise.all([writerA, writerB].map(c => cursorAt(c, hostDeviceId, 72.25, -99)));
    writerB.send('cursor-hide');
    await writerA.next(m => m.event === 'CURSOR' && m.peerId === readyB.deviceId && m.hide);
    tHost.send('inspect-two-writers');
    const afterCursors = await tHost.next(m => m.opLogCount !== undefined);
    assert.equal(afterCursors.revision, seed.revision);
    assert.equal(Number(afterCursors.opLogCount), opLog0);
    console.log('PASS independent cursor channels, organizer, guest identity, hide and unchanged catalog');

    // Scenario 1: Same-base concurrent move_zone conflict via delayed notification (1 applied, 1 conflict, +1 rev, +1 opLog, no auto-retry).
    let curRev = rev0;
    let curOpLog = opLog0;
    let curZoneRev = zoneRev0;

    writerB.send('hold-changes on');
    await writerB.next(m => m.event === 'HOLD' && m.on === true);

    writerA.send('move-zone 220.5 180.25');
    writerB.send('cursor 12 24');
    await cursorAt(writerA, readyB.deviceId, 12, 24);
    const resA1 = await writerA.next(m => m.event === 'RESULT');
    assert.equal(resA1.status, 'applied');
    assert.equal(resA1.revision, String(curRev + 1n));
    assert.equal(resA1.synced, true);

    writerB.send('move-zone 340 210');
    const resB1 = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resB1.status, 'conflict');
    assert.equal(resB1.revision, String(curRev + 1n));

    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;

    writerB.send('hold-changes off');
    await writerB.next(m => m.event === 'HOLD' && m.on === false);
    writerB.send(`wait-rev ${curRev}`);
    const syncedB1 = await writerB.next(m => m.event === 'SYNCED');
    writerA.send('state');
    const stateA1 = await writerA.next(m => m.event === 'STATE');
    tHost.send('inspect-two-writers');
    const host1 = await tHost.next(m => m.opLogCount !== undefined);

    assert.equal(host1.revision, String(curRev));
    assert.equal(Number(host1.opLogCount), curOpLog);
    assert.equal(Number(host1.zoneX), 220.5);
    assert.equal(Number(host1.zoneY), 180.25);
    assert.equal(host1.zoneRev, String(curZoneRev));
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

    // Scenario 1b: Truly overlapping same-base writes (both held until ready, released simultaneously).
    writerA.send(`wait-rev ${curRev}`);
    await writerA.next(m => m.event === 'SYNCED');
    writerB.send(`wait-rev ${curRev}`);
    await writerB.next(m => m.event === 'SYNCED');

    writerA.send('hold-send on');
    writerB.send('hold-send on');
    await Promise.all([
      writerA.next(m => m.event === 'HOLD-SEND-ARMED'),
      writerB.next(m => m.event === 'HOLD-SEND-ARMED'),
    ]);

    writerA.send('move-zone 245.5 195.25');
    writerB.send('move-zone 255.25 185.75');
    await Promise.all([
      writerA.next(m => m.event === 'CMD-HELD'),
      writerB.next(m => m.event === 'CMD-HELD'),
    ]);

    // Release both without waiting for the first RESULT so both race onto the wire.
    writerA.send('release-send');
    writerB.send('release-send');
    const [raceA, raceB] = await Promise.all([
      writerA.next(m => m.event === 'RESULT'),
      writerB.next(m => m.event === 'RESULT'),
    ]);
    const raceStatuses = [raceA.status, raceB.status].sort();
    assert.deepEqual(raceStatuses, ['applied', 'conflict']);
    const expectedNextRev = curRev + 1n;
    assert.equal(raceA.revision, String(expectedNextRev));
    assert.equal(raceB.revision, String(expectedNextRev));
    const winnerCoords = raceA.status === 'applied' ? { x: 245.5, y: 195.25 } : { x: 255.25, y: 185.75 };
    const winnerRes = raceA.status === 'applied' ? raceA : raceB;
    assert.equal(winnerRes.synced, true);

    curRev = expectedNextRev;
    curOpLog += 1;
    curZoneRev += 1n;

    writerA.send(`wait-rev ${curRev}`);
    const syncedRaceA = await writerA.next(m => m.event === 'SYNCED');
    writerB.send(`wait-rev ${curRev}`);
    const syncedRaceB = await writerB.next(m => m.event === 'SYNCED');
    tHost.send('inspect-two-writers');
    const hostRace = await tHost.next(m => m.opLogCount !== undefined);

    assert.equal(hostRace.revision, String(curRev));
    assert.equal(Number(hostRace.opLogCount), curOpLog);
    assert.equal(Number(hostRace.zoneX), winnerCoords.x);
    assert.equal(Number(hostRace.zoneY), winnerCoords.y);
    assert.equal(hostRace.zoneRev, String(curZoneRev));
    assert.equal(Number(hostRace.childX), winnerCoords.x + 20);
    assert.equal(Number(hostRace.childY), winnerCoords.y + 30);
    assert.equal(hostRace.childRev, String(childRev0));
    assert.equal(hostRace.childAuthor, hostDeviceId);
    for (const s of [syncedRaceA, syncedRaceB]) {
      assert.equal(s.revision, hostRace.revision);
      assert.equal(Number(s.zoneX), winnerCoords.x);
      assert.equal(Number(s.zoneY), winnerCoords.y);
      assert.equal(s.zoneRev, String(curZoneRev));
      assert.equal(Number(s.childX), winnerCoords.x + 20);
      assert.equal(Number(s.childY), winnerCoords.y + 30);
      assert.equal(s.childRev, String(childRev0));
      assert.equal(s.childAuthor, hostDeviceId);
    }
    console.log(`PASS Phase 3.1b: truly overlapping same-base race (winner=${raceA.status === 'applied' ? 'A' : 'B'}, 1 applied, 1 conflict, converged)`);

    // Scenario 2: Post-refresh success + zero-snapshot zone_delta check (past 50 ms ACK timer) + zone-vs-child stale-base race + duplicate replay.
    writerA.send(`wait-rev ${curRev}`);
    await writerA.next(m => m.event === 'SYNCED');
    writerB.send(`wait-rev ${curRev}`);
    await writerB.next(m => m.event === 'SYNCED');

    writerA.send('stats');
    const preDeltaA = await writerA.next(m => m.event === 'STATS');
    writerB.send('stats');
    const preDeltaB = await writerB.next(m => m.event === 'STATS');

    writerB.send('move-zone 260 190');
    const resB2 = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resB2.status, 'applied');
    assert.equal(resB2.revision, String(curRev + 1n));
    assert.equal(resB2.synced, true);
    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;

    // Explicit barrier: WriterA must observe curRev via zone_delta before checking counters.
    writerA.send(`wait-rev ${curRev}`);
    const syncedA2 = await writerA.next(m => m.event === 'SYNCED');
    assert.equal(Number(syncedA2.zoneX), 260);
    assert.equal(Number(syncedA2.zoneY), 190);
    assert.equal(Number(syncedA2.childX), 280);
    assert.equal(Number(syncedA2.childY), 220);

    // Wait well past the 50 ms ACK fallback timer and confirm 0 SPACE_SYNC_REQUEST / 0 snapshot pages on BOTH guests.
    await new Promise(r => setTimeout(r, 130));
    writerA.send('stats');
    const postDeltaA = await writerA.next(m => m.event === 'STATS');
    writerB.send('stats');
    const postDeltaB = await writerB.next(m => m.event === 'STATS');
    assert.equal(postDeltaA.zoneDeltas - preDeltaA.zoneDeltas, 1, 'WriterA must receive exactly 1 zone_delta');
    assert.equal(postDeltaB.zoneDeltas - preDeltaB.zoneDeltas, 1, 'WriterB must receive exactly 1 zone_delta');
    assert.equal(postDeltaA.syncRequests - preDeltaA.syncRequests, 0, 'WriterA must send 0 SPACE_SYNC_REQUEST');
    assert.equal(postDeltaB.syncRequests - preDeltaB.syncRequests, 0, 'WriterB must send 0 SPACE_SYNC_REQUEST');
    assert.equal(postDeltaA.snapshotPages - preDeltaA.snapshotPages, 0, 'WriterA must receive 0 snapshot pages');
    assert.equal(postDeltaB.snapshotPages - preDeltaB.snapshotPages, 0, 'WriterB must receive 0 snapshot pages');
    console.log('PASS Phase 3.2-delta: normal move_zone delivered 1 zone_delta, 0 sync requests, 0 snapshot pages on A & B (past 50 ms timer)');

    // Lost-delta recovery: drop SPACE_CATALOG_CHANGED once on author -> 50 ms ACK timer fires -> full snapshot recovery.
    writerB.send('drop-next-change');
    await writerB.next(m => m.event === 'DROP-CHANGE-ARMED');
    writerB.send('stats');
    const preDropB = await writerB.next(m => m.event === 'STATS');
    writerB.send('move-zone 265 195');
    const resBDrop = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBDrop.status, 'applied');
    assert.equal(resBDrop.synced, true);
    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;
    writerB.send('stats');
    const postDropB = await writerB.next(m => m.event === 'STATS');
    assert.ok(postDropB.syncRequests - preDropB.syncRequests >= 1, 'dropped delta must trigger 50 ms ACK fallback refresh');
    writerA.send(`wait-rev ${curRev}`);
    await writerA.next(m => m.event === 'SYNCED');
    console.log('PASS Phase 3.2-drop: lost zone_delta recovered cleanly via 50 ms ACK timer');

    writerB.send('hold-changes on');
    await writerB.next(m => m.event === 'HOLD' && m.on === true);

    writerA.send('move-zone 300 200');
    const resA2 = await writerA.next(m => m.event === 'RESULT');
    assert.equal(resA2.status, 'applied');
    assert.equal(resA2.revision, String(curRev + 1n));
    assert.equal(resA2.synced, true);
    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;

    // WriterB still holds stale base (curRev - 1) when trying to move child-note -> conflict!
    writerB.send(`move-child ${childId} 350 250`);
    const resBChildConflict = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBChildConflict.status, 'conflict');
    assert.equal(resBChildConflict.revision, String(curRev));

    writerB.send('hold-changes off');
    await writerB.next(m => m.event === 'HOLD' && m.on === false);
    writerB.send(`wait-rev ${curRev}`);
    await writerB.next(m => m.event === 'SYNCED');

    writerB.send(`move-child ${childId} 350 250`);
    const resBChildOk = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBChildOk.status, 'applied');
    assert.equal(resBChildOk.revision, String(curRev + 1n));
    assert.equal(resBChildOk.synced, true);
    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;

    // Explicit duplicate replay of exact saved bytes & id produces duplicate and zero new opLog entries.
    writerB.send('retry-last');
    const resBDup = await writerB.next(m => m.event === 'RESULT');
    assert.equal(resBDup.status, 'duplicate');
    assert.equal(resBDup.revision, String(curRev));
    assert.equal(resBDup.synced, true);

    tHost.send('inspect-two-writers');
    const host2 = await tHost.next(m => m.opLogCount !== undefined);
    assert.equal(host2.revision, String(curRev));
    assert.equal(Number(host2.opLogCount), curOpLog);
    assert.equal(Number(host2.zoneX), 300);
    assert.equal(Number(host2.zoneY), 200);
    assert.equal(host2.zoneRev, String(curZoneRev));
    assert.equal(Number(host2.childX), 350);
    assert.equal(Number(host2.childY), 250);
    assert.equal(host2.childRev, String(childRev0 + 1n));
    assert.equal(host2.childZone, 'shared-zone');
    assert.equal(host2.childAuthor, hostDeviceId);
    assert.equal(host2.looseExists, 'true');
    console.log('PASS Phase 3.2: post-refresh move, zone-vs-child race, duplicate replay (zero extra opLog)');

    // Scenario 3a: Explicit barrier on both writers before WriterA's write + disconnect before ACK -> unknown.
    writerA.send(`wait-rev ${curRev}`);
    const preA3a = await writerA.next(m => m.event === 'SYNCED');
    writerB.send('state');
    const preB3a = await writerB.next(m => m.event === 'STATE');
    for (const s of [preA3a, preB3a]) {
      assert.equal(s.revision, String(curRev));
      assert.equal(Number(s.zoneX), 300);
      assert.equal(Number(s.zoneY), 200);
      assert.equal(Number(s.childX), 350);
      assert.equal(Number(s.childY), 250);
      assert.equal(s.childRev, String(childRev0 + 1n));
    }

    writerA.send('drop-incoming-after-send on');
    await writerA.next(m => m.event === 'DROP-ARMED');
    writerA.send('move-zone 410 275');
    await writerA.next(m => m.event === 'CMD-SENT');
    curRev += 1n;
    curOpLog += 1;
    curZoneRev += 1n;

    // Confirm host applied & WriterB synced curRev BEFORE dropping WriterA.
    writerB.send(`wait-rev ${curRev}`);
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
    writerB.send(`wait-rev ${readyA2.revision}`);
    await writerB.next(m => m.event === 'SYNCED');
    await cursorReady(writerA2);
    writerA2.send('cursor 14 28');
    await cursorAt(writerB, readyA2.deviceId, 14, 28);
    const hostA2 = await tHost.next(m => m.opLogCount !== undefined);
    assert.ok(BigInt(readyA2.revision) >= curRev);
    assert.equal(readyA2.revision, hostA2.revision);
    assert.equal(Number(hostA2.opLogCount), curOpLog);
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
    assert.ok(BigInt(hostRestart.revision) >= curRev);
    assert.equal(Number(hostRestart.opLogCount), curOpLog);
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

    // Scenario 3c: Revoke during pending write (after send) -> unknown + channel closed + cannot send further writes.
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

    // Scenario 3d: Hold command before revoke -> confirm revoke on Host -> zero write applied from revoked guest.
    const { client: writerHeld, ready: readyHeld } = await startWriter('WriterRevokeHeld', revokedReply.url, revokedReply.pin);
    writerHeld.send('hold-send on');
    await writerHeld.next(m => m.event === 'HOLD-SEND-ARMED');
    writerHeld.send('move-zone 430 290');
    await writerHeld.next(m => m.event === 'CMD-HELD');
    tHost.send('inspect-two-writers');
    const beforeRevoke = await tHost.next(m => m.opLogCount !== undefined);
    tHost.send(`revoke-device ${readyHeld.deviceId}`);
    const revokedHeldReply = await tHost.next(m => m.revoked === 'true');
    assert.equal(revokedHeldReply.revoked, 'true');
    writerHeld.send('release-send');
    const heldRes = await writerHeld.next(m => m.event === 'RESULT');
    assert.equal(heldRes.status, 'unknown');
    assert.equal(heldRes.synced, false);
    const heldEnded = await writerHeld.next(m => m.event === 'ENDED');
    assert.ok(heldEnded.code);
    writerHeld.send('can-send');
    const canSendHeld = await writerHeld.next(m => m.event === 'CAN-SEND');
    assert.equal(canSendHeld.value, false);
    await writerHeld.stop();
    tHost.send('inspect-two-writers');
    const afterRevoke = await tHost.next(m => m.opLogCount !== undefined);
    assert.equal(afterRevoke.opLogCount, beforeRevoke.opLogCount);
    assert.equal(afterRevoke.zoneX, beforeRevoke.zoneX);
    assert.equal(afterRevoke.zoneY, beforeRevoke.zoneY);
    assert.equal(afterRevoke.zoneRev, beforeRevoke.zoneRev);
    console.log('PASS Phase 3.3d: command held until revoke produces zero writes on Host');

    await tHost.stop();

    // Phase 4 uses a fresh room so that earlier revocations and revisions cannot
    // affect the three independent participants or the one-write assertion.
    phaseTimer.refresh();
    const dragHost = makeJsonClient(spawnTracked(process.argv[2], [String(tPort)]), 'drag-host');
    dragHost.send('seed-two-writers');
    const room = await dragHost.next(m => m.url && m.pin);
    const participants = [];
    for (const name of ['DragA', 'DragB', 'Observer']) {
      participants.push(await startWriter(name, room.url, room.pin));
    }
    const clients = participants.map(p => p.client);
    const [a, b, observer] = clients;
    const [first, second] = participants.map(p => p.ready);
    await Promise.all(clients.map(cursorReady));
    assert.ok(first.looseId && first.looseRev);
    const checkNote = (state, delta, x, y) => {
      assert.equal(state.revision, String(BigInt(room.revision) + delta));
      assert.equal(state.looseId, first.looseId);
      assert.equal(state.looseRev, String(BigInt(first.looseRev) + delta));
      assert.equal(state.looseAuthor, room.hostDeviceId);
      assert.deepEqual([state.looseX, state.looseY], [x, y]);
    };
    for (const { ready } of participants) checkNote(ready, 0n, 500, 100);
    const checkWrites = async delta => {
      dragHost.send('inspect-two-writers');
      const state = await dragHost.next(m => m.opLogCount !== undefined);
      assert.equal(BigInt(state.revision), BigInt(room.revision) + delta);
      assert.equal(BigInt(state.opLogCount), BigInt(room.opLogCount) + delta);
    };
    const dragEvent = (client, status) => client.next(m =>
      m.event === 'DRAG' && m.itemId === first.looseId && m.status === status, 6000);
    const broadcast = async (status, owner, expectedToken) => {
      const events = await Promise.all(clients.map(c => dragEvent(c, status)));
      const token = expectedToken ?? events[0].token;
      assert.match(token, /^[1-9][0-9]*$/);
      for (const event of events) {
        assert.equal(event.peerId, owner.deviceId);
        assert.equal(event.token, token);
      }
      return token;
    };
    const finish = async (client, token, status) => {
      client.send(`drag-finish ${token} 751.5 -88.25`);
      const sent = await client.next(m => m.event === 'MOVE-SENT');
      const result = await client.next(m => m.event === 'MOVE-RESULT' && m.id === sent.id);
      assert.equal(result.status, status);
    };

    a.send('drag-begin');
    const oldToken = await broadcast('granted', first);
    b.send('drag-begin');
    assert.equal((await dragEvent(b, 'denied')).token, '0');
    await finish(b, '-', 'denied'); // A normal SPACE_MOVE cannot bypass the lock.
    a.send(`drag-preview ${oldToken} -500.25 145.5`);
    assert.equal((await a.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    const preview = await dragEvent(observer, 'preview');
    assert.equal(preview.peerId, first.deviceId);
    assert.equal(preview.token, oldToken);
    assert.deepEqual([preview.x, preview.y], [-500.25, 145.5]);
    await checkWrites(0n);
    await broadcast('released', first, oldToken); // No cancel or finish, wait for host expiry.
    observer.send('state');
    checkNote(await observer.next(m => m.event === 'STATE'), 0n, 500, 100);

    b.send('drag-begin');
    const newToken = await broadcast('granted', second);
    assert.notEqual(newToken, oldToken);
    await finish(a, oldToken, 'denied');
    await checkWrites(0n);
    b.send(`drag-drop-preview ${newToken} 645 77`);
    assert.equal((await b.next(m => m.event === 'PREVIEW-SENT')).ok, true);
    await b.next(m => m.event === 'PREVIEW-DROPPED');
    await finish(b, newToken, 'applied');
    await broadcast('released', second, newToken);
    await Promise.all(clients.map(async client => {
      client.send(`wait-rev ${BigInt(room.revision) + 1n}`);
      checkNote(await client.next(m => m.event === 'SYNCED'), 1n, 751.5, -88.25);
    }));
    await checkWrites(1n);
    a.send('drag-begin');
    const cancelled = await broadcast('granted', first);
    a.send(`drag-cancel ${cancelled}`);
    await broadcast('released', first, cancelled);
    await checkWrites(1n);
    a.send('drag-begin');
    const disconnected = await broadcast('granted', first);
    await a.stop();
    for (const client of [b, observer]) {
      assert.equal((await dragEvent(client, 'released')).token, disconnected);
    }
    // A temporary member leaving bumps accessGeneration and catalogRevision,
    // without appending a move. Wait for signaling after the data channel closes.
    const leaveDeadline = Date.now() + 5000;
    for (;;) {
      dragHost.send('inspect-two-writers');
      const state = await dragHost.next(m => m.opLogCount !== undefined);
      assert.equal(BigInt(state.opLogCount), BigInt(room.opLogCount) + 1n);
      if (BigInt(state.revision) === BigInt(room.revision) + 2n) break;
      assert.equal(BigInt(state.revision), BigInt(room.revision) + 1n);
      assert.ok(Date.now() < leaveDeadline, 'missing temporary member departure');
      await new Promise(resolve => setTimeout(resolve, 25));
    }
    await Promise.all([b.stop(), observer.stop()]);
    await dragHost.stop();
    console.log('PASS Phase 4: LooseNote contention, observer preview, expiry, late finish denied, lost preview, one write, three guests converged');
  } finally {
    killAll();
    clearTimeout(phaseTimer);
    await twoServer.stop();
  }
}
